#pragma once

#include "opcodes.hh"
#include <algorithm>
#include <cstdint>
#include <cstring>

namespace JIT {

inline uint8_t lowRegister(uint8_t packed) {
    return std::min(packed & 15, 12);
}

// PVM compact immediates are signed and use at most four octets.
inline int32_t signedImmediate(const uint8_t* bytes, uint32_t length) {
    length = std::min(length, 4u);
    if (!length) return 0;
    uint32_t value = 0;
    for (uint32_t i = 0; i < length; ++i) value |= uint32_t(bytes[i]) << (8 * i);
    const uint32_t shift = 32 - 8 * length;
    return int32_t(value << shift) >> shift;
}

inline bool loadImmediate(const uint8_t* code, uint32_t size, uint64_t& value) {
    if (size < 2) return false;
    if (PVM::opcode_is(code[0], PVM::Opcode::LoadImmU64)) {
        if (size < 10) return false;
        std::memcpy(&value, code + 2, sizeof(value));
    } else {
        value = uint64_t(signedImmediate(code + 2, size - 2));
    }
    return true;
}

inline bool isConditionalBranch(uint8_t opcode) {
    return (opcode >= 81 && opcode <= 90) || (opcode >= 170 && opcode <= 175);
}

// The CFG and both emitters must agree on where the relative offset begins.
struct StaticJump {
    uint32_t target;
    uint8_t packed;
    uint8_t immediateSize;

    static bool decode(const uint8_t* code, uint32_t pc, uint32_t size, StaticJump& out) {
        if (!size) return false;
        const bool jump = PVM::opcode_is(code[0], PVM::Opcode::Jump);
        if (!jump && size < 2) return false;
        const uint8_t packed = jump ? 0 : code[1];
        const uint8_t length = code[0] >= 80 && code[0] <= 90 ? std::min((packed >> 4) & 7, 4) : 0;
        const unsigned prefix = jump ? 1 : 2 + length;
        if (prefix > size) return false;
        out = {pc + uint32_t(signedImmediate(code + prefix, size - prefix)), packed, length};
        return true;
    }
};

struct DynamicJump {
    unsigned source;
    unsigned destination;
    int32_t offset;
    int64_t value;
    bool load;

    static bool decode(const uint8_t* code, uint32_t size, DynamicJump& out) {
        const bool load = PVM::opcode_is(code[0], PVM::Opcode::LoadImmJumpInd);
        const unsigned prefix = load ? 3 : 2;
        if (size < prefix) return false;
        const unsigned length = load ? std::min(code[2] & 7, 4) : 0;
        if (prefix + length > size) return false;
        const auto* args = code + prefix;
        const unsigned low = lowRegister(code[1]);
        out = {load ? std::min(unsigned(code[1] >> 4), 12u) : low, low,
               signedImmediate(args + length, size - prefix - length), signedImmediate(args, length), load};
        return true;
    }
};

} // namespace JIT
