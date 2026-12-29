#pragma once

#include <asmjit/core.h>
#include <cstdio>

namespace JIT {

// AsmJit reports out-of-range label fixups through the emitter. Never install
// a partially assembled function, even when the runtime would accept it.
struct EmissionErrors final : asmjit::ErrorHandler {
    asmjit::Error first = asmjit::kErrorOk;

    void handle_error(asmjit::Error error, const char* message, asmjit::BaseEmitter*) override {
        if (first == asmjit::kErrorOk) {
            first = error;
            std::fprintf(stderr, "JIT assembly failed: %s\n", message);
        }
    }
};

} // namespace JIT
