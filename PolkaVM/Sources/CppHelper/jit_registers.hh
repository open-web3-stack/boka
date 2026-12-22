#pragma once

#include "jit_memory.hh"

namespace JIT {

inline uint8_t lowRegister(uint8_t packed) {
    return std::min(packed & 15, 12);
}

// Shared by the two native emitters. In two-register forms the low nibble
// is the destination. In three-register forms both packed operands are inputs.
struct RegisterOp {
    PVM::Opcode opcode;
    unsigned dest;
    unsigned left;
    unsigned right;
    int64_t value;
    bool immediate;
    bool unary;

    bool signExtendsWord() const {
        using PVM::Opcode;
        return (opcode >= Opcode::Add32 && opcode <= Opcode::SharR32) || opcode == Opcode::AddImm32 ||
            opcode == Opcode::MulImm32 || (opcode >= Opcode::ShloLImm32 && opcode <= Opcode::NegAddImm32) ||
            (opcode >= Opcode::ShloLImmAlt32 && opcode <= Opcode::SharRImmAlt32) || opcode == Opcode::RotL32 ||
            opcode == Opcode::RotR32 || opcode == Opcode::RotR32Imm || opcode == Opcode::RotR32ImmAlt;
    }

    static bool decode(const uint8_t* code, unsigned size, RegisterOp& out) {
        const unsigned op = code[0];
        const bool unary = op >= 100 && op <= 110;
        const bool immediate = op >= 131 && op <= 161;
        const bool triple = op >= 190 && op <= 230;
        if (!unary && !immediate && !triple) return false;
        if (size < (triple ? 3u : 2u)) return false;
        const unsigned low = lowRegister(code[1]);
        const unsigned high = std::min<unsigned>(code[1] >> 4, 12);
        out = {PVM::opcode_from_u8(op), triple ? std::min<unsigned>(code[2], 12) : low,
               triple ? low : high, high, immediate ? signedImmediate(code + 2, size - 2) : 0, immediate, unary};
        return true;
    }
};

} // namespace JIT
