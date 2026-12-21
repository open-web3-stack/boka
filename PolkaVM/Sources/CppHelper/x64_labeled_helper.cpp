// Label-based x86_64 JIT compilation for PolkaVM
// Single-pass compilation with lazy label creation for maximum performance

#include "helper.hh"
#include "jit_gas_costs.hh"
#include "jit_memory.hh"
#include "runtime_context_internal.hh"
#include "jit_label_manager.hh"
#include "jit_control_flow.hh"
#include "jit_cfg_helper.hh"
#include "opcodes.hh"
#include <asmjit/x86.h>
#include <asmjit/core.h>
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <stdio.h>
#include <vector>
#include <unordered_map>
#include <mutex>
#include <memory>

using namespace asmjit;
using namespace asmjit::x86;
using namespace JIT;
using namespace PVM;

// Export function to create a new RuntimeContext (called from Swift)
extern "C" void* _Nonnull createRuntimeContext() noexcept {
    return new RuntimeContext();
}

// Export function to destroy a RuntimeContext (called from Swift)
extern "C" void destroyRuntimeContext(void* _Nonnull context) noexcept {
    delete static_cast<RuntimeContext*>(context);
}

// Export function to get dispatcher table for a function
extern "C" void* _Nullable * _Nullable getDispatcherTable(
    void* _Nonnull context,
    void* _Nonnull funcPtr,
    size_t* _Nonnull outSize) noexcept {
    auto* ctx = static_cast<RuntimeContext*>(context);
    auto& tables = ctx->dispatcherTables;
    auto it = tables.find(funcPtr);
    if (it != tables.end()) {
        *outSize = it->second.second;
        return it->second.first;
    }
    *outSize = 0;
    return nullptr;
}

// Export function to set dispatcher table for a function (called from Swift)
extern "C" void setDispatcherTable(
    void* _Nonnull context,
    void* _Nonnull funcPtr,
    void* _Nullable * _Nullable table,
    size_t size) noexcept {
    auto* ctx = static_cast<RuntimeContext*>(context);
    ctx->dispatcherTables[funcPtr] = {table, size};
}

// External declaration for the instruction emitter
extern "C" bool jit_emitter_emit_basic_block_instructions(
    void* _Nonnull assembler,
    const char* _Nonnull target_arch,
    const uint8_t* _Nonnull bytecode,
    uint32_t start_pc,
    uint32_t end_pc);

static inline uint32_t clamp_imm_len(uint32_t len) {
    return (len > 4) ? 4 : len;
}

static inline uint32_t second_immediate_len(uint32_t instr_size, uint32_t prefix_len, uint32_t first_immediate_len) {
    if (instr_size <= prefix_len + first_immediate_len) {
        return 0;
    }
    return clamp_imm_len(instr_size - prefix_len - first_immediate_len);
}

static inline uint64_t decode_immediate_raw(
    const uint8_t* bytecode,
    uint32_t offset,
    uint32_t len,
    uint32_t max_size)
{
    if (len == 0 || offset >= max_size || offset + len > max_size) {
        return 0;
    }
    uint64_t value = 0;
    for (uint32_t i = 0; i < len; ++i) {
        value |= uint64_t(bytecode[offset + i]) << (8 * i);
    }
    return value;
}

static inline int64_t decode_immediate_signed(
    const uint8_t* bytecode,
    uint32_t offset,
    uint32_t len,
    uint32_t max_size)
{
    if (len == 0) {
        return 0;
    }
    uint64_t value = decode_immediate_raw(bytecode, offset, len, max_size);
    if (len < 8) {
        const uint64_t sign_bit = uint64_t(1) << (len * 8 - 1);
        if (value & sign_bit) {
            value |= (~uint64_t(0)) << (len * 8);
        }
    }
    return static_cast<int64_t>(value);
}

static inline bool is_variable_length_opcode(uint8_t opcode) {
    switch (static_cast<Opcode>(opcode)) {
        case Opcode::Jump:
        case Opcode::Ecalli:
        case Opcode::StoreImmU8:
        case Opcode::StoreImmU16:
        case Opcode::StoreImmU32:
        case Opcode::StoreImmU64:
        case Opcode::LoadImm:
        case Opcode::LoadImmJump:
        case Opcode::LoadImmJumpInd:
        case Opcode::BranchEqImm:
        case Opcode::BranchNeImm:
        case Opcode::BranchLtUImm:
        case Opcode::BranchLeUImm:
        case Opcode::BranchGeUImm:
        case Opcode::BranchGtUImm:
        case Opcode::BranchLtSImm:
        case Opcode::BranchLeSImm:
        case Opcode::BranchGeSImm:
        case Opcode::BranchGtSImm:
        case Opcode::StoreImmIndU8:
        case Opcode::StoreImmIndU16:
        case Opcode::StoreImmIndU32:
        case Opcode::StoreImmIndU64:
        case Opcode::AddImm32:
        case Opcode::AndImm:
        case Opcode::XorImm:
        case Opcode::OrImm:
        case Opcode::MulImm32:
        case Opcode::SetLtUImm:
        case Opcode::SetLtSImm:
        case Opcode::ShloLImm32:
        case Opcode::ShloRImm32:
        case Opcode::SharRImm32:
        case Opcode::NegAddImm32:
        case Opcode::SetGtUImm:
        case Opcode::SetGtSImm:
        case Opcode::ShloLImmAlt32:
        case Opcode::ShloRImmAlt32:
        case Opcode::SharRImmAlt32:
        case Opcode::CmovIzImm:
        case Opcode::CmovNzImm:
            return true;
        default:
            return false;
    }
}

// Helper to get instruction size
static uint32_t getInstructionSize(const uint8_t* bytecode, uint32_t pc, size_t bytecode_size) {
    return get_instruction_size(bytecode, pc, bytecode_size);
}

// Helper to extract jump target from instruction
// Returns the target PC for branch instructions, or fallthrough PC for non-branches
static uint32_t getJumpTarget(const uint8_t* bytecode, uint32_t pc, uint32_t instrSize, size_t bytecodeSize) {
    uint8_t opcode = bytecode[pc];

    // Jump: opcode followed by a signed variable-width relative offset.
    if (opcode_is(opcode, Opcode::Jump)) {
        return pc + uint32_t(decode_immediate_signed(bytecode, pc + 1, clamp_imm_len(instrSize - 1), uint32_t(bytecodeSize)));
    }

    // Register branches: opcode, packed registers, signed relative offset.
    if (opcode_is(opcode, Opcode::BranchEq) ||
        opcode_is(opcode, Opcode::BranchNe) ||
        opcode_is(opcode, Opcode::BranchLtU) ||
        opcode_is(opcode, Opcode::BranchLtS) ||
        opcode_is(opcode, Opcode::BranchGeU) ||
        opcode_is(opcode, Opcode::BranchGeS))
    {
        const uint32_t length = instrSize > 2 ? clamp_imm_len(instrSize - 2) : 0;
        return pc + uint32_t(decode_immediate_signed(bytecode, pc + 2, length, uint32_t(bytecodeSize)));
    }

    // Branch immediate instructions:
    // [opcode][packed_rA_lX][immed_X][immed_Y]
    if (opcode_is(opcode, Opcode::BranchEqImm) ||
        opcode_is(opcode, Opcode::BranchNeImm) ||
        opcode_is(opcode, Opcode::BranchLtUImm) ||
        opcode_is(opcode, Opcode::BranchLeUImm) ||
        opcode_is(opcode, Opcode::BranchGeUImm) ||
        opcode_is(opcode, Opcode::BranchGtUImm) ||
        opcode_is(opcode, Opcode::BranchLtSImm) ||
        opcode_is(opcode, Opcode::BranchLeSImm) ||
        opcode_is(opcode, Opcode::BranchGeSImm) ||
        opcode_is(opcode, Opcode::BranchGtSImm))
    {
        if (instrSize < 2 || pc + instrSize > bytecodeSize) {
            return pc + instrSize;
        }
        uint8_t packed = bytecode[pc + 1];
        uint32_t l_X = clamp_imm_len((packed >> 4) & 0x07);
        if (instrSize < (2 + l_X)) {
            return pc + instrSize;
        }
        const uint32_t l_Y = second_immediate_len(instrSize, 2, l_X);
        int32_t offset = static_cast<int32_t>(decode_immediate_signed(bytecode, pc + 2 + l_X, l_Y, static_cast<uint32_t>(bytecodeSize)));
        return pc + uint32_t(offset);
    }

    // LoadImmJump: [opcode][r_A | l_X][immed_X (l_X bytes)][immed_Y (l_Y bytes)]
    // CRITICAL: Use actual instruction size (from skip table) to calculate l_Y
    // Format: [opcode][r_A|l_X][immed_X (l_X bytes)][immed_Y (l_Y bytes)]
    // Size = 2 + l_X + l_Y, therefore: l_Y = instrSize - 2 - l_X
    if (opcode_is(opcode, Opcode::LoadImmJump)) {
        if (pc + 1 >= bytecodeSize) return pc + instrSize;

        uint8_t byte1 = bytecode[pc + 1];
        uint32_t l_X = (byte1 >> 4) & 0x07;
        if (l_X > 4) l_X = 4;

        if (instrSize < (2 + l_X)) {
            // Invalid instruction, return fallthrough
            return pc + instrSize;
        }
        const uint32_t l_Y = second_immediate_len(instrSize, 2, l_X);

        // Format: [opcode][byte1][immed_X (l_X bytes)][immed_Y (l_Y bytes)]
        // immed_Y (jump offset) starts at: pc + 2 + l_X
        uint32_t offsetPos = pc + 2 + l_X;

        // Bounds check for offset read
        if (offsetPos + l_Y > bytecodeSize) {
            return pc + instrSize;
        }

        int32_t jumpOffset = static_cast<int32_t>(decode_immediate_signed(bytecode, offsetPos, l_Y, static_cast<uint32_t>(bytecodeSize)));
        return pc + uint32_t(jumpOffset);
    }

    return pc + instrSize; // Fallthrough
}

// Main compilation function with labels
extern "C" int32_t compilePolkaVMCode_x64_labeled(
    void* _Nonnull context,
    const uint8_t* _Nonnull codeBuffer,
    size_t codeSize,
    uint32_t initialPC,
    uint32_t jitMemorySize,
    const uint32_t* _Nullable skipTable,
    size_t skipTableSize,
    const uint8_t* _Nullable bitmask,
    size_t bitmaskSize,
    const uint64_t* _Nonnull blockGasCosts,
    const uint32_t* _Nullable blockStarts,
    size_t blockStartCount,
    const uint32_t* _Nullable targets,
    size_t targetCount,
    uint32_t alignment,
    void* _Nullable * _Nonnull funcOut)
{
    auto* ctx = static_cast<RuntimeContext*>(context);

    // Validate inputs
    if (!codeBuffer || codeSize == 0) {
        return 1; // Invalid input
    }

    if (!funcOut) {
        return 2; // Invalid output parameter
    }

    // Helper lambda to check if a PC is at an instruction boundary using bitmask
    // Per spec pvm.tex, instruction boundaries have bitmask bit 0 set
    auto isInstructionBoundary = [&](uint32_t pc) -> bool {
        if (!bitmask || pc >= codeSize) {
            return false;
        }
        uint32_t byteIndex = pc / 8;
        uint32_t bitIndex = pc % 8;
        if (byteIndex >= bitmaskSize) {
            return false;
        }
        return (bitmask[byteIndex] & (1 << bitIndex)) != 0;
    };

    // Create lambda to get instruction size using skip table.
    // Variable-length opcodes must use skip/bitmask rather than local re-decoding.
    auto getInstrSize = [&](uint32_t pc) -> uint32_t {
        if (pc >= codeSize) {
            return 0;
        }
        uint8_t opcode = codeBuffer[pc];
        const bool variableOpcode = is_variable_length_opcode(opcode);

        if (skipTable != nullptr && pc < skipTableSize) {
            uint32_t skip = skipTable[pc];
            if (pc + skip + 1 > codeSize) {
                uint32_t maxSkip = codeSize - pc - 1;
                fprintf(stderr, "[JIT] Invalid skip value %u at PC %u (max: %u)\n", skip, pc, maxSkip);
                return 0;
            }
            return skip + 1;
        }

        if (variableOpcode && bitmask != nullptr) {
            for (uint32_t nextPC = pc + 1; nextPC < codeSize; ++nextPC) {
                if (bitmask[nextPC / 8] & (1 << (nextPC % 8))) {
                    return nextPC - pc;
                }
            }
            return codeSize - pc;
        }

        uint32_t fixedSize = getInstructionSize(codeBuffer, pc, codeSize);
        if (fixedSize > 0 && fixedSize <= 16) {
            return fixedSize;
        }

        // Fallback: if caller supplied skip table but opcode wasn't classified above,
        // use it as a last resort for robustness.
        if (skipTable != nullptr && pc < skipTableSize) {
            uint32_t skip = skipTable[pc];
            if (pc + skip + 1 > codeSize) {
                uint32_t maxSkip = codeSize - pc - 1;
                fprintf(stderr, "[JIT] Invalid skip value %u at PC %u (max: %u), using fallback\n", skip, pc, maxSkip);
                return fixedSize;
            }
            return skip + 1;
        }

        return fixedSize;
    };

    // Use the runtime from the context (owned by Swift)
    CodeHolder code;
    Error err = code.init(ctx->runtime->environment());
    if (err != kErrorOk) {
        fprintf(stderr, "[JIT] Failed to initialize CodeHolder: %d\n", err);
        return int32_t(err);
    }

    // Validate runtime state before creating assembler
    if (!ctx->runtime) {
        fprintf(stderr, "[JIT] Runtime context is null\n");
        return 5; // Compilation error
    }

    // Create x86 assembler
    x86::Assembler a(&code);

    // Prologue: save callee-saved registers
    a.push(rbx);
    a.push(rbp);
    a.push(r12);
    a.push(r13);
    a.push(r14);
    a.push(r15);

    // Setup VM environment registers
    a.mov(rbx, rdi);  // registers_ptr -> rbx
    a.mov(r12, rsi);  // memory_base_ptr -> r12
    a.mov(x86::r13d, x86::edx);  // memory_size -> r13 (zero-extends)
    a.mov(r14, rcx);  // gas_ptr -> r14
    a.mov(r15d, r8d); // initial_pvm_pc -> r15d (PC)
    a.mov(rbp, r9);   // invocation_context_ptr -> rbp

    // Create label manager
    LabelManager labelManager;

    // We'll build the dispatcher table after compilation, using labels that get created
    // during the normal compilation process (via labelManager)

    // Create exit labels for different exit conditions
    Label exitLabel = a.new_label();       // Normal exit (halt) - eax = 0
    Label panicLabel = a.new_label();      // Panic exit (trap, address < 65536) - eax = -1
    Label pagefaultLabel = a.new_label();  // Page fault exit (address >= memory_size) - eax = 3
    Label outOfGasLabel = a.new_label();   // Out of gas exit - eax = 1
    Label unsupportedLabel = a.new_label();// Unsupported instruction - exit to interpreter - eax = 2
    Label epilogueLabel = a.new_label();
    Label dynamicJump = a.new_label();
    Label jumpTable = a.new_label();
    if (!alignment || (alignment & (alignment - 1))) return 3;

    // === BUILD CONTROL FLOW GRAPH ===
    // CFG analysis ensures we only compile code reachable from entry point (PC=0)
    // This matches interpreter behavior and reduces semantic differences
    ControlFlowGraph cfg;
    cfg.build(codeBuffer, codeSize, skipTable, skipTableSize, bitmask, initialPC, targets, targetCount);

    fprintf(stderr, "[JIT CFG] Found %zu reachable PCs out of %zu total PCs\n",
            cfg.getReachablePCs().size(), static_cast<size_t>(codeSize));

    // Transfer CFG jump targets to label manager
    // The CFG correctly identifies jump targets using bitmask scanning for variable-length instructions
    // We need to inform the label manager about these targets so jump instructions can find them
    for (uint32_t pc = 0; pc < codeSize; pc++) {
        if (cfg.isJumpTarget(pc)) {
            labelManager.markJumpTarget(pc);
        }
    }

    // === GAS ACCOUNTING HELPER ===
    // Lambda to deduct gas and check for exhaustion
    // Returns true if gas was deducted successfully, false if out of gas
    auto deductGas = [&](uint64_t gasCost) -> void {
        // Load current gas value from r14 (VM_GAS_PTR)
        a.mov(x86::rax, x86::qword_ptr(x86::r14));
        // Subtract gas cost (sets CF if borrow/underflow occurred)
        a.sub(x86::rax, gasCost);
        a.jb(outOfGasLabel);
        a.mov(x86::qword_ptr(x86::r14), x86::rax);
    };

    // A mid-block invocation pays once here, not whenever execution crosses its entry PC.
    JITGasCostView gasCosts(blockGasCosts, blockStarts, blockStartCount, codeSize);
    if (!gasCosts.at(initialPC)) {
        deductGas(gasCosts.containing(initialPC));
    }
    labelManager.markJumpTarget(initialPC);
    a.jmp(labelManager.getOrCreateLabel(&a, initialPC, "x86_64"));

    // === MAIN COMPILATION PASS: ONLY COMPILE REACHABLE CODE ===
    // Iterate through PCs in sequential order to ensure fallthrough works correctly
    // Only compile PCs that are marked as reachable by the CFG
    const auto& reachablePCs = cfg.getReachablePCs();

    uint32_t pc = 0;
    uint8_t opcode;
    uint32_t instrSize;
    bool instructionHandled;

    while (pc < codeSize) {
        // Skip PCs that are not reachable
        if (!reachablePCs.contains(pc)) {
            pc++;
            continue;
        }

        opcode = codeBuffer[pc];
        instrSize = getInstrSize(pc);



        if (instrSize == 0) {
            // Unknown opcode - skip even in reachable code
            // This shouldn't happen in valid reachable code, but handle gracefully
            fprintf(stderr, "[JIT] Unknown opcode %d (0x%02X) at reachable PC %u, skipping\n", opcode, opcode, pc);
            pc++;
            continue;
        }

        if (labelManager.isMarkedTarget(pc) || labelManager.isJumpTarget(pc) || cfg.isJumpTarget(pc)) {
            labelManager.bindLabel(&a, pc, "x86_64");
        }

        // === GAS ACCOUNTING ===
        // Charge the pipeline cost once at each basic-block entry.
        // Check AFTER binding labels so jump targets don't double-deduct
        if (const auto cost = gasCosts.sequential(pc)) deductGas(cost);
        if (opcode == 2) {
            pc += instrSize;
            continue;
        }

        {
            const bool conditional = (opcode >= 81 && opcode <= 90) || (opcode >= 170 && opcode <= 175);
            const bool staticJump = opcode == 40;
            if (conditional || staticJump || opcode == 1) {
                const uint32_t target = opcode == 1 ? pc + instrSize : getJumpTarget(codeBuffer, pc, instrSize, codeSize);
                if (!gasCosts.at(target) || (conditional && !gasCosts.at(pc + instrSize))) {
                    a.jmp(panicLabel);
                    pc += instrSize;
                    continue;
                }
            }
        }

        // Variable to track if we handled this instruction (for PC advancement)
        instructionHandled = false;

        // Handle control flow instructions with labels
        if (opcode_is(opcode, Opcode::Jump)) {
            uint32_t targetPC = getJumpTarget(codeBuffer, pc, instrSize, codeSize);

            // CRITICAL: Only compile jump if target was validated in pre-pass
            // If target is beyond code size or not a jump target, fall through
            if (targetPC >= codeSize || !cfg.isJumpTarget(targetPC)) {
                a.jmp(panicLabel);
                goto next_instruction;
            }

            Label targetLabel = labelManager.getOrCreateLabel(&a, targetPC, "x86_64");
            jit_emit_jump_labeled(&a, "x86_64", targetLabel);
            goto next_instruction;
        }

        if (opcode_is(opcode, Opcode::BranchEq)) {
            const uint8_t packed = instrSize > 1 ? codeBuffer[pc + 1] : 0;
            uint8_t reg1 = std::min(uint8_t(packed & 15), uint8_t(12));
            uint8_t reg2 = std::min(uint8_t(packed >> 4), uint8_t(12));
            uint32_t targetPC = getJumpTarget(codeBuffer, pc, instrSize, codeSize);

            // CRITICAL: Only compile branch if target was validated in pre-pass
            if (targetPC >= codeSize || !cfg.isJumpTarget(targetPC)) {
                a.jmp(panicLabel);
                goto next_instruction;
            }

            Label targetLabel = labelManager.getOrCreateLabel(&a, targetPC, "x86_64");
            jit_emit_branch_eq_labeled(&a, "x86_64", reg1, reg2, targetLabel);

            goto next_instruction;
        }

        if (opcode_is(opcode, Opcode::BranchNe)) {
            const uint8_t packed = instrSize > 1 ? codeBuffer[pc + 1] : 0;
            uint8_t reg1 = std::min(uint8_t(packed & 15), uint8_t(12));
            uint8_t reg2 = std::min(uint8_t(packed >> 4), uint8_t(12));
            uint32_t targetPC = getJumpTarget(codeBuffer, pc, instrSize, codeSize);

            // CRITICAL: Only compile branch if target was validated in pre-pass
            if (targetPC >= codeSize || !cfg.isJumpTarget(targetPC)) {
                a.jmp(panicLabel);
                goto next_instruction;
            }

            Label targetLabel = labelManager.getOrCreateLabel(&a, targetPC, "x86_64");
            jit_emit_branch_ne_labeled(&a, "x86_64", reg1, reg2, targetLabel);

            goto next_instruction;
        }

        if (opcode_is(opcode, Opcode::LoadImmJump)) {
            fprintf(stderr, "[JIT] LoadImmJump at PC %u: opcode=0x%02x, byte1=0x%02x\n", pc, opcode, codeBuffer[pc + 1]);

            // Per spec pvm.tex section 5.10: [opcode][r_A | l_X][immed_X (l_X bytes)][immed_Y (l_Y bytes)]
            uint8_t byte1 = codeBuffer[pc + 1];
            uint8_t destReg = byte1 & 0x0F;  // r_A (lower 4 bits)
            uint32_t l_X = (byte1 >> 4) & 0x07;  // Length of immed_X (bits 4-6)

            fprintf(stderr, "[JIT] LoadImmJump: destReg=%u, l_X=%u, instrSize=%u\n", destReg, l_X, instrSize);

            // Safety: limit l_X to reasonable range
            if (l_X > 4) l_X = 4;

            // CRITICAL: Calculate l_Y from actual instruction size (from skip table)
            // Format: [opcode][r_A|l_X][immed_X (l_X bytes)][immed_Y (l_Y bytes)]
            // Size = 2 + l_X + l_Y, therefore: l_Y = instrSize - 2 - l_X
            uint32_t l_Y = instrSize - 2 - l_X;

            // Validate l_Y is in valid range (0-4 per spec)
            if (l_Y > 4 || (instrSize < 2 + l_X)) {
                fprintf(stderr, "[JIT] Invalid LoadImmJump at PC %u: l_X=%u, l_Y=%u, instrSize=%u (skiptable=%u)\n",
                        pc, l_X, l_Y, instrSize, skipTable ? skipTable[pc] : 0);
                return 3; // Compilation error
            }

            // Decode immed_X (l_X bytes, little-endian)
            uint64_t immediate = 0;
            for (uint32_t i = 0; i < l_X; i++) {
                if (pc + 2 + i >= codeSize) return 3;  // Bounds check
                immediate |= (uint64_t)codeBuffer[pc + 2 + i] << (8 * i);
            }
            // Sign-extend if needed (for signed values)
            if (l_X > 0 && l_X < 8) {
                uint64_t signBit = 1ULL << (l_X * 8 - 1);
                if (immediate & signBit) {
                    // Sign-extend to 64-bit
                    immediate |= (~0ULL) << (l_X * 8);
                }
            }

            // Decode immed_Y (jump offset, l_Y bytes)
            uint64_t jumpOffset = 0;
            for (uint32_t i = 0; i < l_Y; i++) {
                if (pc + 2 + l_X + i >= codeSize) return 3;  // Bounds check
                jumpOffset |= (uint64_t)codeBuffer[pc + 2 + l_X + i] << (8 * i);
            }

            fprintf(stderr, "[JIT] LoadImmJump: jumpOffset=%lu (0x%lx), l_Y=%u\n", (unsigned long)jumpOffset, (unsigned long)jumpOffset, l_Y);

            // Sign-extend offset
            if (l_Y > 0 && l_Y < 8) {
                uint64_t signBit = 1ULL << (l_Y * 8 - 1);
                if (jumpOffset & signBit) {
                    jumpOffset |= (~0ULL) << (l_Y * 8);
                }
            }

            uint32_t targetPC = pc + uint32_t(int32_t(jumpOffset));  // Offset is relative

            // CRITICAL: Only compile jump if target is within bounds and was validated
            if (!gasCosts.at(targetPC) || !cfg.isJumpTarget(targetPC)) {
                jit_emit_load_imm_jump_labeled(&a, "x86_64", destReg, immediate, panicLabel);
                goto next_instruction;
            }

            Label targetLabel = labelManager.getOrCreateLabel(&a, targetPC, "x86_64");
            jit_emit_load_imm_jump_labeled(&a, "x86_64", destReg, immediate, targetLabel);

            goto next_instruction;
        }

        if (opcode == 50 || opcode == 180) {
            const bool load = opcode == 180;
            const unsigned prefix = load ? 3 : 2;
            if (instrSize < prefix) return 3;
            const unsigned packed = codeBuffer[pc + 1];
            const unsigned src = std::min(load ? packed >> 4 : packed & 15, 12u);
            const unsigned len = load ? std::min(codeBuffer[pc + 2] & 7, 4) : 0;
            if (prefix + len > instrSize) return 3;
            const auto* args = codeBuffer + pc + prefix;
            const auto offset = signedImmediate(args + len, instrSize - prefix - len);
            // Read the target before writing the destination, which can alias it.
            a.mov(eax, dword_ptr(rbx, src * 8));
            if (offset) a.add(eax, offset);
            if (load) {
                a.mov(ecx, uint32_t(signedImmediate(args, len)));
                a.mov(qword_ptr(rbx, std::min(packed & 15, 12u) * 8), rcx);
            }
            a.jmp(dynamicJump);
            goto next_instruction;
        }

        // === Ecalli (Host Call) ===
        // Ecalli format: [opcode][immed_X]
        if (opcode == 10) {  // Ecalli opcode is 10
            if (instrSize < 1 || pc + instrSize > codeSize) {
                fprintf(stderr, "[JIT] Ecalli instruction truncated at PC %u (size=%u, codeSize=%zu)\n", pc, instrSize, codeSize);
                return 3;
            }

            const uint32_t l_X = clamp_imm_len(instrSize - 1);
            const uint32_t call_index = static_cast<uint32_t>(
                decode_immediate_signed(codeBuffer, pc + 1, l_X, static_cast<uint32_t>(codeSize))
            );

            // Emit host call using the pvm_host_call_trampoline
            // x86_64 calling convention:
            // rdi = context (rbp), rsi = func_idx, rdx = registers (rbx),
            // rcx = memory (r12), r8d = memory_size (r13d), r9 = gas (r14)
            a.mov(x86::rdi, x86::rbp);      // context pointer
            a.mov(x86::rsi, call_index);    // function index
            a.mov(x86::rdx, x86::rbx);      // registers pointer
            a.mov(x86::rcx, x86::r12);      // memory pointer
            a.mov(x86::r8d, x86::r13d);     // memory size
            a.mov(x86::r9, x86::r14);       // gas pointer

            // Call the trampoline
            a.mov(x86::rax, reinterpret_cast<uint64_t>(&pvm_host_call_trampoline));
            // Six saved registers leave rsp eight bytes short of SysV call alignment.
            a.sub(rsp, 8);
            a.call(x86::rax);
            a.add(rsp, 8);

            // Check result (eax contains error code or return value)
            // Any value >= 0xFFFF_FFFA is an error (hostRequestedHalt, pageFault, gasExhausted,
            // internalError, hostFunctionNotFound, hostFunctionThrewError, etc.)
            a.cmp(x86::eax, 0xFFFFFFFA);
            // Jump directly to epilogue to preserve error code in eax
            // This allows specific error codes to propagate:
            // - 0xFFFFFFFA (4294967290) = hostRequestedHalt
            // - 0xFFFFFFFB (4294967291) = pageFault
            // - 0xFFFFFFFC (4294967292) = gasExhausted
            // - 0xFFFFFFFD (4294967293) = internalError
            // - 0xFFFFFFFE (4294967294) = hostFunctionNotFound
            // - 0xFFFFFFFF (4294967295) = hostFunctionThrewError
            a.jae(epilogueLabel);  // Jump if above or equal (error range) - preserves eax

            goto next_instruction;
        }

        if (opcode_is(opcode, Opcode::Trap)) {
            // Set return value to -1 (trap) in eax, then jump to epilogue
            a.mov(x86::eax, -1);
            a.jmp(epilogueLabel);
            goto next_instruction;
        }

        // Opcode 1 (Halt/Fallthrough) is handled as normal instruction - just continues execution
        // Per spec, executing past program end will hit implicit Trap instructions

        {
            MemoryOp mem;
            if (MemoryOp::decode(codeBuffer + pc, instrSize, mem)) {
                if (mem.indirect) {
                    a.mov(eax, dword_ptr(rbx, mem.base * 8));
                    if (mem.offset != 0) a.add(eax, mem.offset);
                } else {
                    a.mov(eax, uint32_t(mem.offset));
                }
                a.cmp(eax, 65536);
                a.jb(panicLabel);
                if (mem.width > 1) a.lea(rcx, ptr(rax, mem.width - 1));
                a.cmp(mem.width > 1 ? rcx : rax, r13);
                a.jae(pagefaultLabel);

                a.mov(r10, qword_ptr(rbp, mem.load ? offsetof(JITHostFunctionTable, readMap) : offsetof(JITHostFunctionTable, writeMap)));
                a.mov(edx, eax);
                a.shr(edx, 12);
                a.bt(dword_ptr(r10), edx);
                a.jnc(pagefaultLabel);
                if (mem.width > 1) {
                    Label samePage = a.new_label();
                    a.shr(ecx, 12);
                    a.cmp(edx, ecx);
                    a.je(samePage);
                    a.bt(dword_ptr(r10), ecx);
                    a.jnc(pagefaultLabel);
                    a.bind(samePage);
                }
                if (mem.load) {
                    switch (mem.width) {
                        case 1: if (mem.signExtend) a.movsx(rcx, byte_ptr(r12, rax)); else a.movzx(ecx, byte_ptr(r12, rax)); break;
                        case 2: if (mem.signExtend) a.movsx(rcx, word_ptr(r12, rax)); else a.movzx(ecx, word_ptr(r12, rax)); break;
                        case 4: if (mem.signExtend) a.movsxd(rcx, dword_ptr(r12, rax)); else a.mov(ecx, dword_ptr(r12, rax)); break;
                        case 8: a.mov(rcx, qword_ptr(r12, rax)); break;
                    }
                    a.mov(qword_ptr(rbx, mem.reg * 8), rcx);
                } else {
                    if (mem.immediate) a.mov(rcx, int64_t(mem.value));
                    else a.mov(rcx, qword_ptr(rbx, mem.reg * 8));
                    switch (mem.width) {
                        case 1: a.mov(byte_ptr(r12, rax), cl); break;
                        case 2: a.mov(word_ptr(r12, rax), cx); break;
                        case 4: a.mov(dword_ptr(r12, rax), ecx); break;
                        case 8: a.mov(qword_ptr(r12, rax), rcx); break;
                    }
                }
                goto next_instruction;
            }
        }

        // === Division Instructions with Zero-Check and Overflow-Check ===
        // Division by zero causes hardware exception - must check explicitly
        // Signed division overflow (INT_MIN / -1) causes hardware exception - must check explicitly
        // Format: [opcode][dest_reg][src_reg] = 3 bytes
        if (opcode_is(opcode, Opcode::DivU32) ||
            opcode_is(opcode, Opcode::DivS32) ||
            opcode_is(opcode, Opcode::RemU32) ||
            opcode_is(opcode, Opcode::RemS32) ||
            opcode_is(opcode, Opcode::DivU64) ||
            opcode_is(opcode, Opcode::DivS64) ||
            opcode_is(opcode, Opcode::RemU64) ||
            opcode_is(opcode, Opcode::RemS64)) {
            // Decode instruction: [opcode][ra | (rb << 4)][rd]
            uint8_t ra = codeBuffer[pc + 1] & 0x0F;           // ra (lower 4 bits)
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;    // rb (upper 4 bits)
            uint8_t rd = codeBuffer[pc + 2];                  // rd

            // Label to skip all division handling and continue
            Label divisionDone = a.new_label();

            // Load divisor (rb) into rcx
            a.mov(x86::rcx, x86::qword_ptr(x86::rbx, rb * 8));

            // For remainder instructions, check if divisor is zero and return dividend
            if (opcode_is(opcode, Opcode::RemU32) || opcode_is(opcode, Opcode::RemU64) ||
                opcode_is(opcode, Opcode::RemS32) || opcode_is(opcode, Opcode::RemS64)) {
                Label divisorNotZero = a.new_label();

                a.test(x86::rcx, x86::rcx);
                a.jnz(divisorNotZero);  // If divisor != 0, continue with division

                // Division by zero case for remainder: return dividend (ra)
                if (opcode_is(opcode, Opcode::RemU32) || opcode_is(opcode, Opcode::RemS32)) {
                    a.mov(x86::eax, x86::dword_ptr(x86::rbx, ra * 8));
                    a.movsxd(x86::rax, x86::eax);
                    a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);
                } else {
                    // RemU64/RemS64
                    a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));
                    a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);
                }
                a.jmp(divisionDone);  // Skip all division handling and continue

                a.bind(divisorNotZero);
                // Continue with normal division below
            }

            // For signed division, check if divisor is zero and return UInt64.max
            if (opcode_is(opcode, Opcode::DivS32) || opcode_is(opcode, Opcode::DivS64)) {
                Label divisorNotZero = a.new_label();

                a.test(x86::rcx, x86::rcx);
                a.jnz(divisorNotZero);  // If divisor != 0, continue with division

                // Division by zero case: return UInt64.max
                a.mov(x86::rax, 0xFFFFFFFFFFFFFFFFULL);
                a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);
                a.jmp(divisionDone);  // Skip all division handling and continue

                a.bind(divisorNotZero);
                // Continue with normal division below
            }

            // For unsigned division (DivU32/DivU64), check if divisor is zero and return UInt64.max
            if (opcode_is(opcode, Opcode::DivU32) || opcode_is(opcode, Opcode::DivU64)) {
                Label divisorNotZero = a.new_label();

                a.test(x86::rcx, x86::rcx);
                a.jnz(divisorNotZero);  // If divisor != 0, continue with division

                // Division by zero case: return UInt64.max
                a.mov(x86::rax, 0xFFFFFFFFFFFFFFFFULL);
                a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);
                a.jmp(divisionDone);  // Skip all division handling and continue

                a.bind(divisorNotZero);
                // Continue with normal division below
            }

            // Handle Signed Division Overflow
            if (opcode_is(opcode, Opcode::DivS32) || opcode_is(opcode, Opcode::RemS32)) {
                Label noOverflow = a.new_label();
                Label divDone = a.new_label();
                
                // Check divisor == -1 (in ecx)
                a.cmp(x86::ecx, -1);
                a.jne(noOverflow);
                
                // Load dividend (ra) into eax
                a.mov(x86::eax, x86::dword_ptr(x86::rbx, ra * 8));

                // Check dividend == INT32_MIN (0x80000000)
                a.cmp(x86::eax, 0x80000000);
                a.jne(noOverflow);

                // Overflow case detected
                if (opcode_is(opcode, Opcode::DivS32)) {
                    // Result is INT32_MIN (already in eax). Sign-extend to 64-bit and store.
                    a.movsxd(x86::rax, x86::eax);
                    a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);
                } else {
                    // RemS32: Result is 0
                    a.mov(x86::qword_ptr(x86::rbx, rd * 8), 0);
                }
                a.jmp(divDone);

                a.bind(noOverflow);
                // Normal division
                // Load dividend (ra) into eax again (in case we skipped the load above)
                a.mov(x86::eax, x86::dword_ptr(x86::rbx, ra * 8));
                a.cdq(); // Sign extend eax -> edx:eax
                a.idiv(x86::ecx);

                // Store result
                if (opcode_is(opcode, Opcode::DivS32)) {
                    a.movsxd(x86::rax, x86::eax); // Sign extend result
                    a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);
                } else {
                    a.movsxd(x86::rax, x86::edx); // Sign extend remainder
                    a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);
                }

                a.bind(divDone);
            } else if (opcode_is(opcode, Opcode::DivS64) || opcode_is(opcode, Opcode::RemS64)) {
                Label noOverflow = a.new_label();
                Label divDone = a.new_label();

                // Check divisor == -1 (in rcx)
                a.cmp(x86::rcx, -1);
                a.jne(noOverflow);

                // Load dividend (ra) into rax
                a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));

                // Check dividend == INT64_MIN (0x8000000000000000)
                // We can't use 64-bit immediate with cmp directly if it doesn't fit in 32-bit signed
                a.mov(x86::rdx, 0x8000000000000000);
                a.cmp(x86::rax, x86::rdx);
                a.jne(noOverflow);

                // Overflow case detected
                if (opcode_is(opcode, Opcode::DivS64)) {
                    // Result is INT64_MIN (already in rax). Store it.
                    a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);
                } else {
                    // RemS64: Result is 0
                    a.mov(x86::qword_ptr(x86::rbx, rd * 8), 0);
                }
                a.jmp(divDone);

                a.bind(noOverflow);
                // Normal division
                a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));
                a.cqo(); // Sign extend rax -> rdx:rax
                a.idiv(x86::rcx);

                // Store result
                if (opcode_is(opcode, Opcode::DivS64)) {
                    a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);
                } else {
                    a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rdx);
                }

                a.bind(divDone);
            } else {
                // Unsigned Division (DivU32, RemU32, DivU64, RemU64)
                // No overflow check needed for unsigned
                
                if (opcode_is(opcode, Opcode::DivU32) || opcode_is(opcode, Opcode::RemU32)) {
                    a.mov(x86::eax, x86::dword_ptr(x86::rbx, ra * 8));  // Load dividend (ra)
                    a.xor_(x86::edx, x86::edx); // Zero extend
                    a.div(x86::ecx);

                    if (opcode_is(opcode, Opcode::DivU32)) {
                        a.mov(x86::ecx, x86::eax); // Zero extend result
                        a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rcx);
                    } else {
                        a.mov(x86::ecx, x86::edx); // Zero extend remainder
                        a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rcx);
                    }
                } else {
                    // 64-bit unsigned
                    a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));  // Load dividend (ra)
                    a.xor_(x86::edx, x86::edx); // Zero extend
                    a.div(x86::rcx);

                    if (opcode_is(opcode, Opcode::DivU64)) {
                        a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);
                    } else {
                        a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rdx);
                    }
                }
            }

            a.bind(divisionDone);

            goto next_instruction;
        }

        // LoadImm: Load 32-bit immediate into register
        if (opcode_is(opcode, Opcode::LoadImm)) {
            // Per spec pvm.tex lines 327-334:
            // Format: [opcode][reg_index][immed_X (l_X bytes)]
            // where:
            //   ℓ = instruction length in bytes (from skip table)
            //   l_X = min(4, ℓ - 1)
            //   immed_X is sign-extended from l_X bytes to 64 bits
            //
            // Examples:
            //   ℓ=3 → l_X=2 → [opcode][reg][imm16] (3 bytes total)
            //   ℓ=4 → l_X=3 → [opcode][reg][imm24] (4 bytes total)
            //   ℓ=5+ → l_X=4 → [opcode][reg][imm32] (5+ bytes total)
            //
            // CRITICAL: ℓ comes from skip table, NOT from remaining bytecode length!

            // Get instruction length from skip table
            uint32_t instrLen = getInstrSize(pc);

            // Validate minimum length (opcode + register byte)
            if (instrLen < 2) {
                fprintf(stderr, "[JIT] LoadImm instruction too short at PC %u (length=%u)\n", pc, instrLen);
                return 3; // Compilation error
            }

            // Validate we have the full instruction in bytecode
            if (pc + instrLen > codeSize) {
                fprintf(stderr, "[JIT] LoadImm instruction truncated at PC %u (need %u bytes, have %zu)\n",
                        pc, instrLen, codeSize);
                return 3; // Compilation error
            }

            uint8_t destReg = codeBuffer[pc + 1];

            // Calculate l_X from instruction length per spec
            uint32_t l_X = (instrLen > 2) ? clamp_imm_len(instrLen - 2) : 0;

            // Validate we have enough bytes for the immediate
            if (pc + 2 + l_X > codeSize) {
                fprintf(stderr, "[JIT] LoadImm immediate truncated at PC %u (l_X=%u)\n", pc, l_X);
                return 3; // Compilation error
            }

            // Load immediate value with l_X bytes
            uint32_t immediate = 0;
            memcpy(&immediate, &codeBuffer[pc + 2], l_X);

            // Sign-extend based on l_X
            if (l_X == 1) {
                immediate = int32_t(int8_t(immediate));
            } else if (l_X == 2) {
                immediate = int32_t(int16_t(immediate));
            } else if (l_X == 3) {
                // Sign-extend 24-bit to 32-bit
                if (immediate & 0x800000) {
                    immediate |= 0xFF000000;
                }
            }
            // l_X == 4: no sign-extension needed (already 32-bit)

            // LoadImm loads signed values and sign-extends to 64-bit
            a.mov(x86::eax, immediate);
            a.movsxd(x86::rax, x86::eax);  // Sign-extend eax to rax
            a.mov(x86::qword_ptr(x86::rbx, destReg * 8), x86::rax);

            pc += instrLen;
            instructionHandled = true;
            goto next_instruction;
        }

        // LoadImmU64: Load 64-bit immediate into register
        if (opcode_is(opcode, Opcode::LoadImmU64)) {
            // LoadImmU64: [opcode][reg_index][value_64bit] = 10 bytes
            uint8_t destReg = codeBuffer[pc + 1];

            // Load 64-bit immediate value from bytecode
            uint64_t immediate;
            memcpy(&immediate, &codeBuffer[pc + 2], 8);

            // Load immediate into rax and store to VM register
            a.mov(x86::rax, immediate);
            a.mov(x86::qword_ptr(x86::rbx, destReg * 8), x86::rax);

            goto next_instruction;
        }

        // Add64: 64-bit addition
        if (opcode_is(opcode, Opcode::Add64)) {
            // Add64: [opcode][ra|rb<<4][rd] = 4 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;
            uint8_t rd = codeBuffer[pc + 2];

            // Load ra and rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));
            a.mov(x86::rcx, x86::qword_ptr(x86::rbx, rb * 8));

            // Add
            a.add(x86::rax, x86::rcx);

            // Store to rd
            a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);

            goto next_instruction;
        }

        // Add32: 32-bit addition
        if (opcode_is(opcode, Opcode::Add32)) {
            // Add32: [opcode][ra|rb<<4][rd] = 4 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;
            uint8_t rd = codeBuffer[pc + 2];

            // Load ra and rb as 32-bit values
            a.mov(x86::eax, x86::dword_ptr(x86::rbx, ra * 8));
            a.mov(x86::ecx, x86::dword_ptr(x86::rbx, rb * 8));

            // Add (32-bit with truncation on overflow)
            a.add(x86::eax, x86::ecx);

            // Sign-extend result to 64-bit
            a.movsxd(x86::rax, x86::eax);

            // Store to rd
            a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);

            goto next_instruction;
        }

        // Sub64: 64-bit subtraction
        if (opcode_is(opcode, Opcode::Sub64)) {
            // Sub64: [opcode][ra|rb<<4][rd] = 4 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;
            uint8_t rd = codeBuffer[pc + 2];

            // Load ra and rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));
            a.mov(x86::rcx, x86::qword_ptr(x86::rbx, rb * 8));

            // Subtract
            a.sub(x86::rax, x86::rcx);

            // Store to rd
            a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);

            goto next_instruction;
        }

        // AddImm64: Add 64-bit immediate to register
        if (opcode_is(opcode, Opcode::AddImm64)) {
            // AddImm64: [opcode][packed_ra_rb][value_le32] = 6 bytes
            // where packed_ra_rb = (rb << 4) | ra
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;  // dest register
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;  // source register

            // Decode 32-bit little-endian immediate and sign-extend to 64-bit
            int32_t imm32;
            memcpy(&imm32, &codeBuffer[pc + 2], 4);

            // Load rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, rb * 8));

            // Add sign-extended 32-bit immediate (add with sign-extension is automatic)
            a.add(x86::rax, imm32);

            // Store to ra
            a.mov(x86::qword_ptr(x86::rbx, ra * 8), x86::rax);

            goto next_instruction;
        }

        // MulImm64: Multiply 64-bit immediate with register
        if (opcode_is(opcode, Opcode::MulImm64)) {
            // MulImm64: [opcode][packed_ra_rb][value_le32] = 6 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;  // dest register
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;  // source register

            // Decode 32-bit little-endian immediate and sign-extend to 64-bit
            int32_t imm32;
            memcpy(&imm32, &codeBuffer[pc + 2], 4);

            // Load rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, rb * 8));

            // Multiply with sign-extended 32-bit immediate
            // imul r64, imm32 sign-extends the immediate
            a.imul(x86::rax, imm32);

            // Store to ra
            a.mov(x86::qword_ptr(x86::rbx, ra * 8), x86::rax);

            goto next_instruction;
        }

        // ShloLImm64: Shift left by immediate
        if (opcode_is(opcode, Opcode::ShloLImm64)) {
            // ShloLImm64: [opcode][packed_ra_rb][value_le32] = 6 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;  // dest register
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;  // source register

            // Decode 32-bit little-endian immediate and sign-extend to 64-bit
            int32_t imm32;
            memcpy(&imm32, &codeBuffer[pc + 2], 4);
            int64_t imm64 = imm32;  // Sign-extend

            // Load rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, rb * 8));

            // Shift left by immediate (modulo 64)
            a.mov(x86::rcx, imm64);
            a.and_(x86::rcx, 63);  // Mask to 0-63
            a.shl(x86::rax, x86::cl);

            // Store to ra
            a.mov(x86::qword_ptr(x86::rbx, ra * 8), x86::rax);

            goto next_instruction;
        }

        // ShloRImm64: Shift right logical by immediate
        if (opcode_is(opcode, Opcode::ShloRImm64)) {
            // ShloRImm64: [opcode][packed_ra_rb][value_le32] = 6 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;  // dest register
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;  // source register

            // Decode 32-bit little-endian immediate and sign-extend to 64-bit
            int32_t imm32;
            memcpy(&imm32, &codeBuffer[pc + 2], 4);
            int64_t imm64 = imm32;  // Sign-extend

            // Load rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, rb * 8));

            // Shift right logical by immediate (modulo 64)
            a.mov(x86::rcx, imm64);
            a.and_(x86::rcx, 63);  // Mask to 0-63
            a.shr(x86::rax, x86::cl);

            // Store to ra
            a.mov(x86::qword_ptr(x86::rbx, ra * 8), x86::rax);

            goto next_instruction;
        }

        // SharRImm64: Shift right arithmetic by immediate
        if (opcode_is(opcode, Opcode::SharRImm64)) {
            // SharRImm64: [opcode][packed_ra_rb][value_le32] = 6 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;  // dest register
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;  // source register

            // Decode 32-bit little-endian immediate and sign-extend to 64-bit
            int32_t imm32;
            memcpy(&imm32, &codeBuffer[pc + 2], 4);
            int64_t imm64 = imm32;  // Sign-extend

            // Load rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, rb * 8));

            // Shift right arithmetic by immediate (modulo 64)
            a.mov(x86::rcx, imm64);
            a.and_(x86::rcx, 63);  // Mask to 0-63
            a.sar(x86::rax, x86::cl);

            // Store to ra
            a.mov(x86::qword_ptr(x86::rbx, ra * 8), x86::rax);

            goto next_instruction;
        }

        // ShloL64: Shift left by register (3-register format)
        if (opcode_is(opcode, Opcode::ShloL64)) {
            // ShloL64: [opcode][ra|rb<<4][rd] = 3 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;
            uint8_t rd = codeBuffer[pc + 2];

            // Load ra and shift amount rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));
            a.mov(x86::rcx, x86::qword_ptr(x86::rbx, rb * 8));

            // Mask shift amount to 0-63
            a.and_(x86::rcx, 63);

            // Shift left
            a.shl(x86::rax, x86::cl);

            // Store to rd
            a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);

            goto next_instruction;
        }

        // ShloR64: Shift right logical by register
        if (opcode_is(opcode, Opcode::ShloR64)) {
            // ShloR64: [opcode][ra|rb<<4][rd] = 3 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;
            uint8_t rd = codeBuffer[pc + 2];

            // Load ra and shift amount rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));
            a.mov(x86::rcx, x86::qword_ptr(x86::rbx, rb * 8));

            // Mask shift amount to 0-63
            a.and_(x86::rcx, 63);

            // Shift right logical
            a.shr(x86::rax, x86::cl);

            // Store to rd
            a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);

            goto next_instruction;
        }

        // SharR64: Shift right arithmetic by register
        if (opcode_is(opcode, Opcode::SharR64)) {
            // SharR64: [opcode][ra|rb<<4][rd] = 3 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;
            uint8_t rd = codeBuffer[pc + 2];

            // Load ra and shift amount rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));
            a.mov(x86::rcx, x86::qword_ptr(x86::rbx, rb * 8));

            // Mask shift amount to 0-63
            a.and_(x86::rcx, 63);

            // Shift right arithmetic (preserves sign)
            a.sar(x86::rax, x86::cl);

            // Store to rd
            a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);

            goto next_instruction;
        }

        // And: Bitwise AND
        if (opcode_is(opcode, Opcode::And)) {
            // And: [opcode][ra|rb<<4][rd] = 3 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;
            uint8_t rd = codeBuffer[pc + 2];

            // Load ra and rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));
            a.mov(x86::rcx, x86::qword_ptr(x86::rbx, rb * 8));

            // Bitwise AND
            a.and_(x86::rax, x86::rcx);

            // Store to rd
            a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);

            goto next_instruction;
        }

        // Or: Bitwise OR
        if (opcode_is(opcode, Opcode::Or)) {
            // Or: [opcode][ra|rb<<4][rd] = 3 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;
            uint8_t rd = codeBuffer[pc + 2];

            // Load ra and rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));
            a.mov(x86::rcx, x86::qword_ptr(x86::rbx, rb * 8));

            // Bitwise OR
            a.or_(x86::rax, x86::rcx);

            // Store to rd
            a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);

            goto next_instruction;
        }

        // Xor: Bitwise XOR
        if (opcode_is(opcode, Opcode::Xor)) {
            // Xor: [opcode][ra|rb<<4][rd] = 3 bytes
            uint8_t ra = (codeBuffer[pc + 1] >> 0) & 0x0F;
            uint8_t rb = (codeBuffer[pc + 1] >> 4) & 0x0F;
            uint8_t rd = codeBuffer[pc + 2];

            // Load ra and rb
            a.mov(x86::rax, x86::qword_ptr(x86::rbx, ra * 8));
            a.mov(x86::rcx, x86::qword_ptr(x86::rbx, rb * 8));

            // Bitwise XOR
            a.xor_(x86::rax, x86::rcx);

            // Store to rd
            a.mov(x86::qword_ptr(x86::rbx, rd * 8), x86::rax);

            goto next_instruction;
        }

        // For all other instructions, use the existing dispatcher
        // but only for this single instruction
        if (!jit_emitter_emit_basic_block_instructions(&a, "x86_64", codeBuffer, pc, pc + instrSize)) {
            return 3; // Compilation error
        }

    next_instruction:
        // Advance to next instruction if not already handled by jump/branch
        if (!instructionHandled) {
            pc += instrSize;
        }
    }

    // Bind panic label
    a.bind(panicLabel);
    a.mov(x86::eax, -1);  // Exit code -1 = panic(.trap)
    a.jmp(epilogueLabel);

    // Bind pagefault label
    // Note: Faulting address should be in eax (from bounds checking code)
    // Save it to VM register R0 before setting exit code
    a.bind(pagefaultLabel);
    a.mov(x86::qword_ptr(x86::rbx, 0), x86::rax);  // Save faulting address to VM R0
    a.mov(x86::eax, 3);   // Exit code 3 = pageFault
    a.jmp(epilogueLabel);

    // Bind out-of-gas label
    a.bind(outOfGasLabel);
    a.mov(x86::eax, 1);   // Exit code 1 = outOfGas
    a.jmp(epilogueLabel);

    // Bind unsupported label
    a.bind(unsupportedLabel);
    a.mov(x86::eax, 2);   // Exit code 2 = fallback to interpreter
    a.jmp(epilogueLabel);

    // Bind exit label
    a.bind(exitLabel);

    // Set return value to 0 (halt) in eax
    a.xor_(x86::eax, x86::eax);
    // Fall through to epilogue

    // Bind epilogue label (for Trap - already has eax=-1 set)
    a.bind(epilogueLabel);

    // Epilogue: restore callee-saved registers and return
    a.pop(r15);
    a.pop(r14);
    a.pop(r13);
    a.pop(r12);
    a.pop(rbp);
    a.pop(rbx);
    a.ret();

    // Use one relative native offset per PVM jump-table entry. Invalid entries
    // point at the panic path and cannot select the middle of a basic block.
    a.bind(dynamicJump);
    a.cmp(eax, 0xffff0000u);
    a.je(exitLabel);
    if (targetCount) {
        if (alignment > 1) {
            a.test(eax, alignment - 1);
            a.jnz(panicLabel);
            a.shr(eax, __builtin_ctz(alignment));
        }
        a.dec(eax);
        a.cmp(eax, uint32_t(targetCount));
        a.jae(panicLabel);
        a.lea(rcx, ptr(jumpTable));
        a.movsxd(rax, dword_ptr(rcx, rax, 2));
        a.add(rax, rcx);
        a.jmp(rax);
    } else {
        a.jmp(panicLabel);
    }
    a.bind(jumpTable);
    for (size_t i = 0; i < targetCount; ++i) {
        const Label target = labelManager.isLabelDefined(targets[i]) ? labelManager.getLabel(targets[i]) : panicLabel;
        if (a.embed_label_delta(target, jumpTable, 4) != kErrorOk) return 3;
    }

    // Generate the function code
    Error addErr = ctx->runtime->add(funcOut, &code);
    if (addErr != kErrorOk) {
        return int32_t(addErr);
    }

    return 0; // Success
}

// ============================================================================
// MARK: - Export/Import API for Persistent Caching
// ============================================================================

/// Export compiled code metadata for serialization
/// Returns information needed to serialize compiled code
///
/// NOTE: This is a simplified version that returns basic metadata
/// Full code serialization would require deeper AsmJit integration
///
/// @param funcPtr Compiled function pointer from compilePolkaVMCode_x64_labeled
/// @param dispatcherTableOut Output: dispatcher table pointer (if exists)
/// @param dispatcherTableSizeOut Output: size of dispatcher table in entries
/// @param hasDispatcherTableOut Output: 1 if function has dispatcher table, 0 otherwise
/// @return 0 on success, error code on failure
extern "C" int32_t getCompiledCodeInfo(
    void* _Nonnull context,
    void* _Nonnull funcPtr,
    void* _Nullable * _Nullable * _Nonnull dispatcherTableOut,
    size_t* _Nonnull dispatcherTableSizeOut,
    int* _Nonnull hasDispatcherTableOut) noexcept
{
    auto* ctx = static_cast<RuntimeContext*>(context);
    if (!ctx || !funcPtr || !dispatcherTableOut || !dispatcherTableSizeOut || !hasDispatcherTableOut) {
        return -1;  // Invalid parameters
    }

    auto it = ctx->dispatcherTables.find(funcPtr);

    if (it != ctx->dispatcherTables.end()) {
        // Function has a dispatcher table
        *dispatcherTableOut = it->second.first;
        *dispatcherTableSizeOut = it->second.second;
        *hasDispatcherTableOut = 1;
    } else {
        // Function doesn't have a dispatcher table (no JumpInd)
        *dispatcherTableOut = nullptr;
        *dispatcherTableSizeOut = 0;
        *hasDispatcherTableOut = 0;
    }

    return 0;  // Success
}

/// Store compiled code metadata for a function
/// This allows tracking which bytecode corresponds to which compiled function
///
/// @param bytecodeHash Hash of the bytecode (for cache key)
/// @param funcPtr Compiled function pointer
/// @param codeSize Size of the compiled code in bytes (if known)
/// @return 0 on success, error code on failure
extern "C" int32_t setCompiledCodeMetadata(
    uint64_t bytecodeHash,
    void* _Nonnull funcPtr,
    size_t codeSize) noexcept
{
    if (!funcPtr) {
        return -1;  // Invalid parameter
    }

    // For now, this is a placeholder
    // In a full implementation, we would store this mapping in a global cache
    // This allows looking up functions by bytecode hash later

    return 0;  // Success
}

// ============================================================================
// MARK: - Memory Management (Dispatcher Table Cleanup)
// ============================================================================

/// Free the dispatcher table associated with a JIT-compiled function (x64 version)
/// This prevents memory leaks from accumulating dispatcher tables
///
/// @param context Runtime context owning the dispatcher table
/// @param funcPtr Function pointer returned by compilePolkaVMCode_x64_labeled
/// @note Safe to call with nullptr or function pointers that don't have tables
extern "C" void freeDispatcherTable_x64(
    void* _Nonnull context,
    void* _Nullable funcPtr) noexcept {
    auto* ctx = static_cast<RuntimeContext*>(context);
    if (!ctx || !funcPtr) {
        return;  // Nothing to free
    }

    auto it = ctx->dispatcherTables.find(funcPtr);

    if (it != ctx->dispatcherTables.end()) {
        // Free the dispatcher table array
        void** table = it->second.first;
        free(table);  // Use free() since it was allocated with malloc/calloc

        // Remove from map
        ctx->dispatcherTables.erase(it);
    }
}

/// Free ALL dispatcher tables (x64 version)
/// Useful for process cleanup or memory pressure situations
///
/// @param context Runtime context whose dispatcher tables should be freed
extern "C" void freeAllDispatcherTables_x64(void* _Nonnull context) noexcept {
    auto* ctx = static_cast<RuntimeContext*>(context);
    if (!ctx) {
        return;
    }

    for (auto& entry : ctx->dispatcherTables) {
        void** table = entry.second.first;
        free(table);  // Use free() since it was allocated with malloc/calloc
    }

    ctx->dispatcherTables.clear();
}

/// Release JIT-compiled code memory (x64 version)
/// This frees the machine code allocated by AsmJit's JitRuntime
///
/// @param context Runtime context owning the JIT runtime
/// @param funcPtr Function pointer to release
/// @note Safe to call with nullptr
/// @warning After calling this, the function pointer becomes invalid and must not be called
extern "C" void releaseJITFunction_x64(
    void* _Nonnull context,
    void* _Nullable funcPtr) noexcept {
    auto* ctx = static_cast<RuntimeContext*>(context);
    if (!ctx || !funcPtr) {
        return;  // Nothing to release
    }

    // Release the function memory
    ctx->runtime->release((uint8_t*)funcPtr);

    #ifdef DEBUG_JIT
    fprintf(stderr, "[JIT x64] Released JIT function %p\n", funcPtr);
    #endif
}
