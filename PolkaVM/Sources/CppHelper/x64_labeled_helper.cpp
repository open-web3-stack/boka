// Label-based x86_64 JIT compilation for PolkaVM
// Single-pass compilation with lazy label creation for maximum performance

#include "helper.hh"
#include "jit_gas_costs.hh"
#include "jit_memory.hh"
#include "x64_registers.hh"
#include "jit_emission_errors.hh"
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
#include <stdio.h>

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

    if (!bitmask || bitmaskSize < (codeSize + 7) / 8) return 1;

    // Use the runtime from the context (owned by Swift)
    EmissionErrors errors;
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
    code.set_error_handler(&errors);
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

    // Create exit labels for different exit conditions
    Label exitLabel = a.new_label();       // Normal exit (halt) - eax = 0
    Label panicLabel = a.new_label();      // Panic exit (trap, address < 65536) - eax = -1
    Label pagefaultLabel = a.new_label();  // Page fault exit (address >= memory_size) - eax = 3
    Label secondPageFault = a.new_label();
    Label invalidDynamicJump = a.new_label();
    Label outOfGasLabel = a.new_label();   // Out of gas exit - eax = 1
    Label epilogueLabel = a.new_label();
    Label dynamicJump = a.new_label();
    Label jumpTable = a.new_label();
    if (!alignment || (alignment & (alignment - 1))) return 3;

    // === BUILD CONTROL FLOW GRAPH ===
    // Include the invocation entry point and valid dynamic jump targets.
    ControlFlowGraph cfg;
    cfg.build(codeBuffer, codeSize, skipTable, skipTableSize, bitmask, initialPC, targets, targetCount);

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
    a.jmp(labelManager.getOrCreateLabel(&a, initialPC, "x86_64"));

    // === MAIN COMPILATION PASS: ONLY COMPILE REACHABLE CODE ===
    // Iterate through PCs in sequential order to ensure fallthrough works correctly
    // Only compile PCs that are marked as reachable by the CFG
    const auto& reachablePCs = cfg.getReachablePCs();

    for (uint32_t pc = 0, instrSize = 0; pc < codeSize; pc += instrSize) {
        if (!reachablePCs.contains(pc)) {
            instrSize = 1;
            continue;
        }
        const auto opcode = codeBuffer[pc];
        instrSize = cfg.getInstrSize(pc);
        if (!instrSize) return 3;

        if (pc == initialPC || cfg.isJumpTarget(pc)) {
            labelManager.bindLabel(&a, pc, "x86_64");
        }

        // === GAS ACCOUNTING ===
        // Charge the pipeline cost once at each basic-block entry.
        // Check AFTER binding labels so jump targets don't double-deduct
        if (const auto cost = gasCosts.sequential(pc)) deductGas(cost);
        if (opcode == 2) continue; // unlikely is a metered no-op

        if (opcode == 1) {
            if (!gasCosts.at(pc + instrSize)) a.jmp(panicLabel);
            continue;
        }

        const bool conditional = isConditionalBranch(opcode);
        if (conditional || opcode_is(opcode, Opcode::Jump) || opcode_is(opcode, Opcode::LoadImmJump)) {
            StaticJump jump;
            if (!StaticJump::decode(codeBuffer + pc, pc, instrSize, jump)) return 3;
            const bool valid = gasCosts.at(jump.target) && (!conditional || gasCosts.at(pc + instrSize));
            const auto destination = valid ? labelManager.getOrCreateLabel(&a, jump.target, "x86_64") : panicLabel;
            if (opcode_is(opcode, Opcode::LoadImmJump)) {
                // The register write also takes effect when the target is invalid.
                const int64_t value = signedImmediate(codeBuffer + pc + 2, jump.immediateSize);
                jit_emit_load_imm_jump_labeled(&a, "x86_64", lowRegister(jump.packed), value, destination);
                continue;
            }
            if (!conditional || !valid) {
                a.jmp(destination);
                continue;
            }
            const auto reg = lowRegister(jump.packed);
            a.mov(rax, qword_ptr(rbx, reg * 8));
            if (opcode < 170) a.cmp(rax, signedImmediate(codeBuffer + pc + 2, jump.immediateSize));
            else a.cmp(rax, qword_ptr(rbx, std::min(jump.packed >> 4, 12) * 8));
            using C = x86::CondCode;
            static constexpr C immediate[] = {C::kE, C::kNE, C::kB, C::kBE, C::kAE, C::kA, C::kL, C::kLE, C::kGE, C::kG};
            static constexpr C registers[] = {C::kE, C::kNE, C::kB, C::kL, C::kAE, C::kGE};
            const auto condition = opcode < 170 ? immediate[opcode - 81] : registers[opcode - 170];
            a.j(condition, destination);
            continue;
        }

        if (opcode_is(opcode, Opcode::JumpInd) || opcode_is(opcode, Opcode::LoadImmJumpInd)) {
            DynamicJump jump;
            if (!DynamicJump::decode(codeBuffer + pc, instrSize, jump)) return 3;
            // Read the target before writing the destination, which can alias it.
            a.mov(eax, dword_ptr(rbx, jump.source * 8));
            if (jump.offset) a.add(eax, jump.offset);
            if (jump.load) {
                a.mov(rcx, jump.value);
                a.mov(qword_ptr(rbx, jump.destination * 8), rcx);
            }
            a.jmp(dynamicJump);
            continue;
        }

        if (opcode_is(opcode, Opcode::Ecalli)) {
            const auto call_index = uint32_t(signedImmediate(codeBuffer + pc + 1, instrSize - 1));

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

            // Zero resumes the guest. Any other status returns to the executor.
            a.test(eax, eax);
            a.jnz(epilogueLabel);

            continue;
        }

        if (opcode_is(opcode, Opcode::Trap)) {
            // Set return value to -1 (trap) in eax, then jump to epilogue
            a.mov(x86::eax, -1);
            a.jmp(epilogueLabel);
            continue;
        }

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
                a.cmp(eax, r13d);
                a.jae(pagefaultLabel);

                a.mov(r10, qword_ptr(rbp, mem.load ? offsetof(JITHostFunctionTable, readMap) : offsetof(JITHostFunctionTable, writeMap)));
                a.mov(edx, eax);
                a.shr(edx, 12);
                a.bt(dword_ptr(r10), edx);
                a.jnc(pagefaultLabel);
                if (mem.width > 1) {
                    Label samePage = a.new_label();
                    a.lea(rcx, ptr(rax, mem.width - 1));
                    a.mov(r11, rcx);
                    a.shr(r11, 12);
                    a.cmp(edx, r11d);
                    a.je(samePage);
                    a.cmp(rcx, r13);
                    a.jae(secondPageFault);
                    a.bt(dword_ptr(r10), r11d);
                    a.jnc(secondPageFault);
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
                continue;
            }
        }

        {
            RegisterOp op;
            if (RegisterOp::decode(codeBuffer + pc, instrSize, op)) {
                if (!emitRegisters(a, op)) return 3;
                continue;
            }
        }

        if (opcode_is(opcode, Opcode::LoadImm) || opcode_is(opcode, Opcode::LoadImmU64)) {
            uint64_t value;
            if (!loadImmediate(codeBuffer + pc, instrSize, value)) return 3;
            const auto dest = lowRegister(codeBuffer[pc + 1]);
            a.mov(rax, value);
            a.mov(qword_ptr(rbx, dest * 8), rax);
            continue;
        }

        // For all other instructions, use the existing dispatcher
        // but only for this single instruction
        if (!jit_emitter_emit_basic_block_instructions(&a, "x86_64", codeBuffer, pc, pc + instrSize)) {
            return 3; // Compilation error
        }

    }

    // Bind panic label
    a.bind(panicLabel);
    a.mov(x86::eax, -1);  // Exit code -1 = panic(.trap)
    a.jmp(epilogueLabel);

    a.bind(invalidDynamicJump);
    a.mov(eax, 4);
    a.jmp(epilogueLabel);

    // Return the first inaccessible page in the high word, preserving guest r0.
    a.bind(secondPageFault);
    a.mov(eax, ecx);
    a.bind(pagefaultLabel);
    a.and_(eax, 0xfffff000u);
    a.shl(rax, 32);
    a.or_(rax, 3);
    a.jmp(epilogueLabel);

    // Bind out-of-gas label
    a.bind(outOfGasLabel);
    a.mov(x86::eax, 1);   // Exit code 1 = outOfGas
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
            a.jnz(invalidDynamicJump);
            a.shr(eax, __builtin_ctz(alignment));
        }
        a.dec(eax);
        a.cmp(eax, uint32_t(targetCount));
        a.jae(invalidDynamicJump);
        a.lea(rcx, ptr(jumpTable));
        a.movsxd(rax, dword_ptr(rcx, rax, 2));
        a.add(rax, rcx);
        a.jmp(rax);
    } else {
        a.jmp(invalidDynamicJump);
    }
    a.bind(jumpTable);
    for (size_t i = 0; i < targetCount; ++i) {
        const Label target = labelManager.isLabelDefined(targets[i]) ? labelManager.getLabel(targets[i]) : invalidDynamicJump;
        if (a.embed_label_delta(target, jumpTable, 4) != kErrorOk) return 3;
    }

    // Generate the function code
    if (errors.first != kErrorOk || code.has_unresolved_fixups()) return 3;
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
