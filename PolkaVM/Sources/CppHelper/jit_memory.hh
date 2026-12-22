#pragma once

#include "jit_operands.hh"

namespace JIT {

struct MemoryOp {
    bool load;
    bool signExtend;
    bool indirect;
    bool immediate;
    unsigned width;
    unsigned reg;
    unsigned base;
    int32_t offset;
    int32_t value;

    // Decode once during compilation. The access width and permission map are
    // constants in the generated code, including for register-relative loads.
    static bool decode(const uint8_t* code, uint32_t size, MemoryOp& out) {
        if (size < 2) return false;
        const unsigned op = code[0];
        const bool load = (op >= 52 && op <= 58) || (op >= 124 && op <= 130);
        const bool immediate = (op >= 30 && op <= 33) || (op >= 70 && op <= 73);
        if (!load && !immediate && !(op >= 59 && op <= 62) && !(op >= 120 && op <= 123)) return false;
        const bool indirect = op >= 70;
        const unsigned kind = load ? op - (indirect ? 124 : 52)
            : immediate ? op - (indirect ? 70 : 30) : op - (indirect ? 120 : 59);
        const unsigned packed = code[1];
        const unsigned reg = lowRegister(packed);
        const unsigned base = immediate ? reg : std::min(packed >> 4, 12u);
        const unsigned first = immediate ? std::min((packed >> (indirect ? 4 : 0)) & 7, 4u) : size - 2;
        if (first > size - 2) return false;
        out = {load, load && (kind & 1), indirect, immediate, 1u << (load ? kind / 2 : kind), reg, base,
               signedImmediate(code + 2, first), immediate ? signedImmediate(code + 2 + first, size - 2 - first) : 0};
        return true;
    }
};

} // namespace JIT
