// Label-based AArch64 JIT compilation for PolkaVM
// Single-pass compilation with lazy label creation for maximum performance

#include "helper.hh"
#include "jit_gas_costs.hh"
#include "jit_memory.hh"
#include "a64_registers.hh"
#include "jit_emission_errors.hh"
#include "runtime_context_internal.hh"
#include "jit_label_manager.hh"
#include "jit_control_flow.hh"
#include "jit_cfg_helper.hh"
#include "opcodes.hh"
#include <asmjit/a64.h>
#include <asmjit/core.h>
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <stdio.h>
#include <vector>

using namespace asmjit;
using namespace asmjit::a64;
using namespace JIT;
using namespace PVM;

// External declaration for the instruction emitter
extern "C" bool jit_emitter_emit_basic_block_instructions(
    void* _Nonnull assembler,
    const char* _Nonnull target_arch,
    const uint8_t* _Nonnull bytecode,
    uint32_t start_pc,
    uint32_t end_pc);

// Main compilation function with labels for ARM64
extern "C" int32_t compilePolkaVMCode_a64_labeled(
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
    JITGasCostView gasCosts(blockGasCosts, blockStarts, blockStartCount, codeSize);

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
        fprintf(stderr, "[JIT ARM64] Failed to initialize CodeHolder: %d\n", err);
        return int32_t(err);
    }

    // Validate runtime state before creating assembler
    if (!ctx->runtime) {
        fprintf(stderr, "[JIT ARM64] Runtime context is null\n");
        return 5; // Compilation error
    }

    // Create ARM64 assembler
    code.set_error_handler(&errors);
    a64::Assembler a(&code);

    // Prologue: save callee-saved registers
    // ARM64 callee-saved: x19-x28, x29 (fp), x30 (lr)
    a.sub(a64::sp, a64::sp, 16 * 10); // Allocate stack space
    a.stp(x19, x20, ptr(a64::sp, 0));
    a.stp(x21, x22, ptr(a64::sp, 16));
    a.stp(x23, x24, ptr(a64::sp, 32));
    a.stp(x25, x26, ptr(a64::sp, 48));
    a.stp(x27, x28, ptr(a64::sp, 64));
    a.stp(x29, x30, ptr(a64::sp, 80));

    // Setup VM environment registers (per AArch64 ABI)
    // x0 = registers_ptr, x1 = memory_base_ptr, w2 = memory_size
    // x3 = gas_ptr, w4 = initial_pvm_pc, x5 = invocation_context_ptr
    a.mov(a64::x19, a64::x0);  // registers_ptr -> x19
    a.mov(a64::x20, a64::x1);  // memory_base_ptr -> x20
    a.mov(a64::w21, a64::w2);  // memory_size -> w21
    a.mov(a64::x22, a64::x3);  // gas_ptr -> x22
    a.mov(a64::w23, a64::w4);  // initial_pvm_pc -> w23 (PC)
    a.mov(a64::x24, a64::x5);  // invocation_context_ptr -> x24

    // Create label manager
    LabelManager labelManager;

    // Create exit labels for different exit conditions
    Label exitLabel = a.new_label();       // Normal exit (halt) - w0 = 0
    Label panicLabel = a.new_label();      // Panic exit (trap, address < 65536) - w0 = -1
    Label pagefaultLabel = a.new_label();  // Page fault exit (address >= memory_size) - w0 = 3
    Label secondPageFault = a.new_label();
    Label invalidDynamicJump = a.new_label();
    Label outOfGasLabel = a.new_label();   // Out of gas exit - w0 = 1
    Label epilogueLabel = a.new_label();   // Epilogue (restore registers and return)

    // Conditional branches reach ±1 MiB. Redirect them through local exits in
    // long functions, keeping the common path to one conditional instruction.
    size_t exitStart = a.offset();
    auto localPanic = a.new_label();
    auto localFault = a.new_label();
    auto localGas = a.new_label();
    auto localReturn = a.new_label();
    auto bindExits = [&] {
        a.bind(localPanic); a.b(panicLabel);
        a.bind(localFault); a.b(pagefaultLabel);
        a.bind(localGas); a.b(outOfGasLabel);
        a.bind(localReturn); a.b(epilogueLabel);
    };

    Label dynamicJump = a.new_label();
    Label jumpTable = a.new_label();
    if (!alignment || (alignment & (alignment - 1))) return 3;

    // === BUILD CONTROL FLOW GRAPH ===
    // Compile code reachable from this invocation's entry point.
    ControlFlowGraph cfg;
    cfg.build(codeBuffer, codeSize, skipTable, skipTableSize, bitmask, initialPC, targets, targetCount);

    // === GAS ACCOUNTING HELPER ===
    // Lambda to deduct gas and check for exhaustion
    auto deductGas = [&](uint64_t gasCost) -> void {
        // Load current gas value from x22 (VM_GAS_PTR)
        a.ldr(a64::x0, a64::ptr(a64::x22));
        // Subtract gas cost and set flags
        a.mov(a64::x1, gasCost);
        a.subs(x0, x0, a64::x1);
        a.b_lo(localGas);
        a.str(x0, a64::ptr(a64::x22));
    };

    // A mid-block invocation pays once here, not whenever execution crosses its entry PC.
    if (!gasCosts.at(initialPC)) {
        deductGas(gasCosts.containing(initialPC));
    }
    a.b(labelManager.getOrCreateLabel(&a, initialPC, "aarch64"));

    // === MAIN COMPILATION PASS: ONLY COMPILE REACHABLE CODE ===
    // Iterate in ascending PC order so fallthrough semantics match bytecode order.
    const auto& reachablePCs = cfg.getReachablePCs();
    std::vector<uint32_t> orderedReachablePCs(reachablePCs.begin(), reachablePCs.end());
    std::sort(orderedReachablePCs.begin(), orderedReachablePCs.end());

    for (uint32_t pc : orderedReachablePCs) {
        if (a.offset() - exitStart >= 512 * 1024) {
            const Label resume = a.new_label();
            a.b(resume);
            bindExits();
            a.bind(resume);
            localPanic = a.new_label();
            localFault = a.new_label();
            localGas = a.new_label();
            localReturn = a.new_label();
            exitStart = a.offset();
        }
        const auto opcode = codeBuffer[pc];
        const auto instrSize = cfg.getInstrSize(pc);
        if (!instrSize) return 3;

        // Bind the entry and all jump targets before charging block gas.
        if (pc == initialPC || cfg.isJumpTarget(pc)) {
            labelManager.bindLabel(&a, pc, "aarch64");
        }

        // === GAS ACCOUNTING ===
        // Charge the pipeline cost once at each basic-block entry.
        // Check AFTER binding labels so jump targets don't double-deduct
        if (const auto cost = gasCosts.sequential(pc)) deductGas(cost);
        if (opcode == 2) continue; // unlikely is a metered no-op

        if (opcode == 1) {
            if (!gasCosts.at(pc + instrSize)) a.b(panicLabel);
            continue;
        }

        const bool conditional = isConditionalBranch(opcode);
        if (conditional || opcode_is(opcode, Opcode::Jump) || opcode_is(opcode, Opcode::LoadImmJump)) {
            StaticJump jump;
            if (!StaticJump::decode(codeBuffer + pc, pc, instrSize, jump)) return 3;
            const bool valid = gasCosts.at(jump.target) && (!conditional || gasCosts.at(pc + instrSize));
            const auto destination = valid ? labelManager.getOrCreateLabel(&a, jump.target, "aarch64") : panicLabel;
            if (opcode_is(opcode, Opcode::LoadImmJump)) {
                // The register write also takes effect when the target is invalid.
                const int64_t value = signedImmediate(codeBuffer + pc + 2, jump.immediateSize);
                jit_emit_load_imm_jump_labeled(&a, "aarch64", lowRegister(jump.packed), value, destination);
                continue;
            }
            if (!conditional || !valid) {
                a.b(destination);
                continue;
            }
            const auto reg = lowRegister(jump.packed);
            a.ldr(x0, ptr(x19, reg * 8));
            if (opcode < 170) a.mov(x1, int64_t(signedImmediate(codeBuffer + pc + 2, jump.immediateSize)));
            else a.ldr(x1, ptr(x19, std::min(jump.packed >> 4, 12) * 8));
            a.cmp(x0, x1);
            using C = a64::CondCode;
            static constexpr C immediate[] = {C::kEQ, C::kNE, C::kLO, C::kLS, C::kHS, C::kHI, C::kLT, C::kLE, C::kGE, C::kGT};
            static constexpr C registers[] = {C::kEQ, C::kNE, C::kLO, C::kLT, C::kHS, C::kGE};
            const auto condition = opcode < 170 ? immediate[opcode - 81] : registers[opcode - 170];
            // A conditional branch has a smaller range than an unconditional branch.
            const auto next = a.new_label();
            a.b(negate_cond(condition), next);
            a.b(destination);
            a.bind(next);
            continue;
        }

        if (opcode_is(opcode, Opcode::JumpInd) || opcode_is(opcode, Opcode::LoadImmJumpInd)) {
            DynamicJump jump;
            if (!DynamicJump::decode(codeBuffer + pc, instrSize, jump)) return 3;
            // Read the target before writing the destination, which can alias it.
            a.ldr(w0, ptr(x19, jump.source * 8));
            if (jump.offset) {
                a.mov(w1, uint32_t(jump.offset));
                a.add(w0, w0, w1);
            }
            if (jump.load) {
                a.mov(x1, jump.value);
                a.str(x1, ptr(x19, jump.destination * 8));
            }
            a.b(dynamicJump);
            continue;
        }

        if (opcode_is(opcode, Opcode::Ecalli)) {
            const auto call_index = uint32_t(signedImmediate(codeBuffer + pc + 1, instrSize - 1));

            // Emit host call using the pvm_host_call_trampoline
            // ARM64 calling convention:
            // x0 = context (x24), x1 = func_idx, x2 = registers (x19),
            // x3 = memory (x20), x4 = memory_size (w21), x5 = gas (x22)
            a.mov(a64::x0, a64::x24);       // context pointer
            a.mov(a64::w1, call_index);      // function index
            a.mov(a64::x2, a64::x19);        // registers pointer
            a.mov(a64::x3, a64::x20);        // memory pointer
            a.mov(a64::w4, a64::w21);        // memory size
            a.mov(a64::x5, a64::x22);        // gas pointer

            // Call the trampoline
            a.mov(a64::x9, reinterpret_cast<uint64_t>(&pvm_host_call_trampoline));
            a.blr(a64::x9);

            // Host functions update guest registers directly. The return value is an exit status.
            a.cbnz(w0, localReturn);

            continue;
        }

        if (opcode_is(opcode, Opcode::Trap)) {
            // Set return value to -1 (trap) in w0, then jump to epilogue
            a.mov(a64::w0, -1);
            a.b(epilogueLabel);
            continue;
        }

        MemoryOp mem;
        if (MemoryOp::decode(codeBuffer + pc, instrSize, mem)) {
            // Address arithmetic wraps at 32 bits. The final byte must fit as well.
            if (mem.indirect) {
                a.ldr(w0, ptr(x19, mem.base * 8));
                if (mem.offset != 0) {
                    a.mov(w1, uint32_t(mem.offset));
                    a.add(w0, w0, w1);
                }
            } else {
                a.mov(w0, uint32_t(mem.offset));
            }
            a.cmp(w0, 65536);
            a.b_lo(localPanic);
            a.cmp(w0, w21);
            a.b_hs(localFault);

            // Check one permission bit per touched 4 KiB page. x0 remains the guest address.
            a.ldr(x2, ptr(x24, mem.load ? offsetof(JITHostFunctionTable, readMap) : offsetof(JITHostFunctionTable, writeMap)));
            auto checkPage = [&](const Gp& address, const Label& fault) {
                a.lsr(x3, address, 15);
                a.ldrb(w3, ptr(x2, x3));
                a.ubfx(x4, address, 12, 3);
                a.lsrv(w3, w3, w4);
                // Test-and-branch has a 32 KiB reach. Keep its target local even for large services.
                Label permitted = a.new_label();
                a.tbnz(w3, 0, permitted);
                a.b(fault);
                a.bind(permitted);
            };
            checkPage(x0, pagefaultLabel);
            if (mem.width > 1) {
                Label samePage = a.new_label();
                a.add(x1, x0, mem.width - 1);
                a.eor(w3, w0, w1);
                a.tbz(w3, 12, samePage);
                // Check the second page only after the first has been permitted.
                Label inBounds = a.new_label();
                a.cmp(x1, x21);
                a.b_lo(inBounds);
                a.b(secondPageFault);
                a.bind(inBounds);
                checkPage(x1, secondPageFault);
                a.bind(samePage);
            }

            const auto address = ptr(x20, x0);
            if (mem.load) {
                switch (mem.width) {
                    case 1: if (mem.signExtend) a.ldrsb(x1, address); else a.ldrb(w1, address); break;
                    case 2: if (mem.signExtend) a.ldrsh(x1, address); else a.ldrh(w1, address); break;
                    case 4: if (mem.signExtend) a.ldrsw(x1, address); else a.ldr(w1, address); break;
                    case 8: a.ldr(x1, address); break;
                }
                a.str(x1, ptr(x19, mem.reg * 8));
            } else {
                if (mem.immediate) a.mov(x1, int64_t(mem.value));
                else a.ldr(x1, ptr(x19, mem.reg * 8));
                switch (mem.width) {
                    case 1: a.strb(w1, address); break;
                    case 2: a.strh(w1, address); break;
                    case 4: a.str(w1, address); break;
                    case 8: a.str(x1, address); break;
                }
            }
            continue;
        }

        RegisterOp op;
        if (RegisterOp::decode(codeBuffer + pc, instrSize, op)) {
            if (!emitRegisters(a, op)) return 3;
            continue;
        }

        if (opcode_is(opcode, Opcode::LoadImm) || opcode_is(opcode, Opcode::LoadImmU64)) {
            uint64_t value;
            if (!loadImmediate(codeBuffer + pc, instrSize, value)) return 3;
            const auto dest = lowRegister(codeBuffer[pc + 1]);
            a.mov(x0, value);
            a.str(x0, ptr(x19, dest * 8));
            continue;
        }

        // For all other instructions, use the existing dispatcher
        if (!jit_emitter_emit_basic_block_instructions(&a, "aarch64", codeBuffer, pc, pc + instrSize)) {
            return 3; // Compilation error
        }

    }

    // A fallthrough at the end of code is a trap.
    bindExits();

    // Bind panic label
    a.bind(panicLabel);
    a.mov(a64::w0, -1);  // Exit code -1 = panic(.trap)
    a.b(epilogueLabel);

    a.bind(invalidDynamicJump);
    a.mov(w0, 4);
    a.b(epilogueLabel);

    // Return the first inaccessible page in the high word, preserving guest r0.
    a.bind(secondPageFault);
    a.mov(x0, x1);
    a.bind(pagefaultLabel);
    a.and_(w0, w0, 0xfffff000u);
    a.lsl(x0, x0, 32);
    a.orr(x0, x0, 3);
    a.b(epilogueLabel);

    // Bind out-of-gas label
    a.bind(outOfGasLabel);
    a.mov(a64::w0, 1);   // Exit code 1 = outOfGas
    a.b(epilogueLabel);

    // Bind exit label
    a.bind(exitLabel);

    // Set return value to 0 (halt) in w0
    a.mov(a64::w0, 0);

    // Bind epilogue label (for Trap - already has w0=-1 set)
    a.bind(epilogueLabel);

    // Epilogue: restore callee-saved registers and return
    a.ldp(x29, x30, ptr(a64::sp, 80));
    a.ldp(x27, x28, ptr(a64::sp, 64));
    a.ldp(x25, x26, ptr(a64::sp, 48));
    a.ldp(x23, x24, ptr(a64::sp, 32));
    a.ldp(x21, x22, ptr(a64::sp, 16));
    a.ldp(x19, x20, ptr(a64::sp, 0));
    a.add(a64::sp, a64::sp, 16 * 10);
    a.ret(x30);

    // Use one relative native offset per PVM jump-table entry. Invalid entries
    // point at the panic path and cannot select the middle of a basic block.
    a.bind(dynamicJump);
    a.mov(w1, 0xffff0000u);
    a.cmp(w0, w1);
    a.b_eq(exitLabel);
    if (targetCount) {
        if (alignment > 1) {
            a.tst(w0, alignment - 1);
            a.b_ne(invalidDynamicJump);
            a.lsr(w0, w0, __builtin_ctz(alignment));
        }
        a.sub(w0, w0, 1);
        a.mov(w1, uint32_t(targetCount));
        a.cmp(w0, w1);
        a.b_hs(invalidDynamicJump);
        a.adr(x1, jumpTable);
        a.lsl(x0, x0, 2);
        a.ldrsw(x0, ptr(x1, x0));
        a.add(x0, x1, x0);
        a.br(x0);
    } else {
        a.b(invalidDynamicJump);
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
