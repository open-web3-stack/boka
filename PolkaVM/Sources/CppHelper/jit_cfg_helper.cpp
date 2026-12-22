#include "jit_cfg_helper.hh"
#include "jit_operands.hh"
#include <stdio.h>

using namespace PVM;

void ControlFlowGraph::build(
    const uint8_t* codeBuffer,
    uint32_t codeSize,
    const uint32_t* skipTable,
    uint32_t skipTableSize,
    const uint8_t* bitmask,
    uint32_t entryPC,
    const uint32_t* targets,
    size_t targetCount
) {
    clear();

    // Cache pointers
    this->codeBuffer = codeBuffer;
    this->codeSize = codeSize;
    this->skipTable = skipTable;
    this->skipTableSize = skipTableSize;
    this->bitmask = bitmask;

    // Start CFG analysis from entry point (usually PC=0)
    std::queue<uint32_t> worklist;
    worklist.push(entryPC);
    for (size_t i = 0; i < targetCount; ++i) {
        if (targets[i] < codeSize && jumpTargets.insert(targets[i]).second) worklist.push(targets[i]);
    }

    while (!worklist.empty()) {
        uint32_t pc = worklist.front();
        worklist.pop();

        // Skip if already processed
        if (reachablePCs.contains(pc)) {
            continue;
        }

        // Bounds check
        if (pc >= codeSize) {
            continue;
        }

        // Must be at instruction boundary
        if (!isInstructionBoundary(pc)) {
            fprintf(stderr, "[CFG] PC %u NOT at instruction boundary, skipping\n", pc);
            continue;
        }

        // Mark as reachable
        reachablePCs.insert(pc);

        // Process instruction and add successors
        processInstruction(pc, worklist);
    }
}

void ControlFlowGraph::processInstruction(uint32_t pc, std::queue<uint32_t>& worklist) {
    const auto opcode = codeBuffer[pc];
    const auto size = getInstrSize(pc);
    if (!size || opcode_is(opcode, Opcode::Trap)) return;

    // Dynamic targets are seeded from the jump table in build().
    if (opcode_is(opcode, Opcode::JumpInd) || opcode_is(opcode, Opcode::LoadImmJumpInd)) return;
    const bool conditional = JIT::isConditionalBranch(opcode);
    if (conditional || opcode_is(opcode, Opcode::Jump) || opcode_is(opcode, Opcode::LoadImmJump)) {
        JIT::StaticJump jump;
        if (!JIT::StaticJump::decode(codeBuffer + pc, pc, size, jump)) return;
        if (isInstructionBoundary(jump.target) && jumpTargets.insert(jump.target).second && !isReachable(jump.target)) {
            worklist.push(jump.target);
        }
        if (!conditional) return;
    }

    // Successful host calls and conditional branches can continue at the next instruction.
    const auto next = pc + size;
    if (next < codeSize && !isReachable(next)) worklist.push(next);
}

uint32_t ControlFlowGraph::getInstrSize(uint32_t pc) const {
    if (pc >= codeSize) {
        return 0;
    }

    if (skipTable && pc < skipTableSize) {
        const auto skip = skipTable[pc];
        return skip < codeSize - pc ? skip + 1 : 0;
    }

    if (!bitmask) return 0;
    // Scan forward from pc+1 to find the next instruction boundary
    // The current instruction size is the distance to the next boundary
    for (uint32_t nextPC = pc + 1; nextPC < codeSize; nextPC++) {
        if (isInstructionBoundary(nextPC)) {
            return nextPC - pc;
        }
    }

    // No more instruction boundaries found - size is to end of code
    return codeSize - pc;
}

bool ControlFlowGraph::isInstructionBoundary(uint32_t pc) const {
    if (!bitmask || pc >= codeSize) {
        return false;
    }
    uint32_t byteIndex = pc / 8;
    uint32_t bitIndex = pc % 8;
    return (bitmask[byteIndex] & (1 << bitIndex)) != 0;
}

bool ControlFlowGraph::isReachable(uint32_t pc) const {
    return reachablePCs.contains(pc);
}

bool ControlFlowGraph::isJumpTarget(uint32_t pc) const {
    return jumpTargets.contains(pc);
}

const std::unordered_set<uint32_t>& ControlFlowGraph::getReachablePCs() const {
    return reachablePCs;
}

void ControlFlowGraph::clear() {
    reachablePCs.clear();
    jumpTargets.clear();
    codeBuffer = nullptr;
    codeSize = 0;
    skipTable = nullptr;
    skipTableSize = 0;
    bitmask = nullptr;
}
