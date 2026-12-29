// JIT Exit Codes
//
// This file provides Swift enum values that match the C++ JIT exit codes.

import Foundation

/// Exit codes returned by the JIT-compiled code
enum JITExitCode: Int32 {
    case halt = 0
    case outOfGas = 1
    case fallback = 2 // Deprecated
    case pageFault = 3
    case invalidDynamicJump = 4
    case trap = -1
    // Host call errors (high bits set)
    // These match JITHostCallError values when cast to Int32
    case hostExit = -6 // 0xFFFFFFFA
    case hostFunctionThrewError = -3 // 0xFFFFFFFD
    case hostFunctionNotFound = -2 // 0xFFFFFFFE
    // Note: internalError (0xFFFFFFFF) collides with trap (-1)
}
