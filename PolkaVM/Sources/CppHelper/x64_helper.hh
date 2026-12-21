// x86_64-specific JIT compilation for PolkaVM

#pragma once

#include <cstdint>
#include <cstddef>

// - 0: Success
// - 1: Invalid input (null buffer or zero size)
// - 2: Invalid output parameter
// - Other: AsmJit error codes
//
// Function parameters (System V ABI):
// - rdi: registers_ptr (guest VM registers array)
// - rsi: memory_base_ptr (guest VM memory)
// - edx: memory_size (guest VM memory size)
// - rcx: gas_ptr (guest VM gas counter)
// - r8d: initial_pvm_pc (starting program counter)
// - r9: invocation_context_ptr (JITHostFunctionTable)
//
// Static register allocation (x86_64):
// - rbx: VM_REGISTERS_PTR - Guest VM registers array
// - r12: VM_MEMORY_PTR - Guest VM memory base
// - r13d: VM_MEMORY_SIZE - Guest VM memory size
// - r14: VM_GAS_PTR - Guest VM gas counter
// - r15d: VM_PC - Guest VM program counter
// - rbp: VM_CONTEXT_PTR - Invocation context pointer
// - rax, r10, r11: Temporary registers for computation
// - rdi, rsi, rdx, rcx, r8, r9: Parameter passing for function calls
// - rax: Return value register

// Label-based compilation with direct jumps for maximum performance
// Uses single-pass compilation with lazy label creation
// Same interface as compilePolkaVMCode_x64 but uses labels for control flow
//
// NEW: skipTable provides instruction sizes from Swift's ProgramCode.skip(pc)
// This is required for variable-length encoded instructions (LoadImmJump, BranchImm, etc.)
// skipTable[pc] = number of additional bytes after opcode (instruction size = skip + 1)
// NEW: bitmask provides instruction boundary markers for branch validation
// bitmask[pc/8] has bit 0 set if pc is an instruction boundary (per spec pvm.tex)
extern "C" int32_t compilePolkaVMCode_x64_labeled(
    void* _Nonnull context,      // NEW: Swift-owned runtime context
    const uint8_t* _Nonnull codeBuffer,
    size_t codeSize,
    uint32_t initialPC,
    uint32_t jitMemorySize,
    const uint32_t* _Nullable skipTable,   // instruction skip values
    size_t skipTableSize,                   // skip table size
    const uint8_t* _Nullable bitmask,      // bitmask for instruction boundaries
    size_t bitmaskSize,                    // bitmask size
    const uint64_t* _Nonnull blockGasCosts,
    const uint32_t* _Nullable blockStarts,
    size_t blockStartCount,
    const uint32_t* _Nullable targets,
    size_t targetCount,
    uint32_t alignment,
    void* _Nullable * _Nonnull funcOut);
