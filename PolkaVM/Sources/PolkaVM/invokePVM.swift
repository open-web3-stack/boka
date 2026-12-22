import Foundation
import TracingUtils
import Utils

private let logger = Logger(label: "InvokePVM")

/// common PVM program-argument invocation function
public func invokePVM(
    config: PvmConfig,
    executionMode: ExecutionMode = .jit,
    blob: Data,
    pc: UInt32,
    gas: Gas,
    argumentData: Data?,
    ctx: (any InvocationContext)?,
) async -> (ExitReason, Gas, Data?) {
    do {
        // Use JIT/Executor by default; callers can pass [] for the interpreter.
        if executionMode.contains(.jit) {
            let executor = Executor(config: config)
            let result = await executor.execute(
                blob: blob,
                pc: pc,
                gas: gas,
                argumentData: argumentData,
                ctx: ctx,
            )

            switch result.exitReason {
            case .pageFault, .panic(.invalidDynamicJump), .panic(.invalidBranch):
                return (.panic(.trap), result.gasUsed, nil)
            default:
                return (result.exitReason, result.gasUsed, result.outputData)
            }
        } else {
            let state = try VMStateInterpreter(standardProgramBlob: blob, pc: pc, gas: gas, argumentData: argumentData)
            let engine = Engine(config: config, invocationContext: ctx)
            let exitReason = await engine.execute(state: state)

            let postGas = state.getGas()
            let gasUsed = postGas >= GasInt(0) ? gas - Gas(postGas) : gas

            logger.debug("invokePVM: exitReason=\(exitReason), gasUsed=\(gasUsed)")

            switch exitReason {
            case .outOfGas:
                return (.outOfGas, gasUsed, nil)
            case .halt:
                // Ψ_M uses the full register values for the return range.
                let (addr, len): (UInt64, UInt64) = state.readRegister(Registers.Index(raw: 7), Registers.Index(raw: 8))
                guard let address = UInt32(exactly: addr), len <= UInt32.max, addr + len <= 1 << 32 else {
                    return (.halt, gasUsed, Data())
                }
                let output = try? state.readMemory(address: address, length: Int(len))
                return (.halt, gasUsed, output ?? Data())
            case .panic(.trap):
                return (.panic(.trap), gasUsed, nil)
            default:
                logger.trace("invokePVM: Unhandled exit reason: \(exitReason)")
                return (.panic(.trap), gasUsed, nil)
            }
        }
    } catch let e as StandardProgram.Error {
        logger.trace("standard program initialization failed: \(e)")
        return (.panic(.trap), Gas(0), nil)
    } catch let e {
        logger.trace("unknown error: \(e)")
        return (.panic(.trap), Gas(0), nil)
    }
}
