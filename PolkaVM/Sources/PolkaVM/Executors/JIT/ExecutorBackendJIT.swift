// JIT compilation backend for PolkaVM executor

import CppHelper
import Foundation
import TracingUtils
import Utils

/// Static C-callable trampoline that calls the instance method.
/// Must be defined before JITExecutionContext so it can be referenced in init.
private func dispatchHostCall_C_Trampoline(
    opaqueOwnerContext: UnsafeMutableRawPointer?,
    hostCallIndex: UInt32,
    guestRegistersPtr: UnsafeMutablePointer<UInt64>,
    guestMemoryBasePtr: UnsafeMutablePointer<UInt8>,
    guestMemorySize: UInt32,
    guestGasPtr: UnsafeMutablePointer<UInt64>,
    invocationContextPtr _: UnsafeMutableRawPointer?,
) -> UInt32 {
    guard let ownerCtxPtr = opaqueOwnerContext else {
        return JITHostCallError.internalErrorInvalidContext.rawValue
    }
    let context = Unmanaged<JITExecutionContext>.fromOpaque(ownerCtxPtr).takeUnretainedValue()
    guard let handler = context.syncHostCallHandler else {
        return JITHostCallError.internalErrorInvalidContext.rawValue
    }
    // The metered block pays for ecalli. The host function charges its own gas.
    return handler(hostCallIndex, guestRegistersPtr, guestMemoryBasePtr, guestMemorySize, guestGasPtr)
}

// ⚠️ CRITICAL: ExecutorBackendJIT Concurrency Model
//
// This class is designed for **single-threaded execution only** and is NOT
// thread-safe for concurrent `execute()` calls on the same instance.
//
// ## Thread Safety Model
//
// ✅ **SAFE**:
// - Single-threaded execution of one instance
// - Multiple instances (each accessed from different thread)
// - Concurrent `execute()` calls on different instances
//
// ❌ **UNSAFE**:
// - Concurrent calls to `execute()` on the same instance
// - Shared access to `context.syncHostCallHandler`
//
// ## Concurrency Architecture
//
// The JIT executor uses a hybrid approach to support async host functions:
//
// 1. **Async entry point**: `execute()` is `async` and offloads JIT execution
//    to `DispatchQueue.global()` to avoid blocking Swift concurrency pool threads
//
// 2. **Sync JIT execution**: The actual JIT code runs synchronously on the
//    DispatchQueue thread, which is **outside** the Swift concurrency pool
//
// 3. **Host call bridge**: When JIT code needs to call an async Swift function,
//    it uses `semaphore.wait()` to block the DispatchQueue thread while the
//    async operation runs on the Swift concurrency pool
//
// 4. **Multi-program execution**: The blockchain node can run multiple PVM programs
//    concurrently by spawning multiple ExecutorBackendJIT instances (one per program)
//
// ## Why DispatchQueue Offloading?
//
// Without DispatchQueue offloading, the `semaphore.wait()` in the host call bridge
// would block Swift concurrency pool threads, potentially deadlocking when:
// - Multiple executions run concurrently
// - The thread pool has insufficient threads
//
// By offloading to DispatchQueue.global(), we ensure:
// - Swift concurrency pool threads remain free for async operations
// - Only dedicated non-pool threads are blocked by semaphore.wait()
// - Multiple PVM programs can run concurrently at the node level
//
// ## Usage Pattern for Node
//
// ```swift
// // Node spawns one executor instance per PVM program
// let executor1 = ExecutorBackendJIT()  // Program 1
// let executor2 = ExecutorBackendJIT()  // Program 2
//
// // These run concurrently without blocking each other
// async let result1 = executor1.execute(...)
// async let result2 = executor2.execute(...)
// ```
//
// ## Internal State Safety
//
// ✅ FIXED: Thread-safe via JITExecutionContext - each execution has isolated state

/// Execution context that holds all mutable state for a single JIT execution.
/// Each call to executeSynchronous creates its own context instance, isolating state
/// between concurrent executions and eliminating race conditions.
private final class JITExecutionContext {
    /// Host function table (heap-allocated for C++ interop)
    let jitHostFunctionTablePtr: UnsafeMutablePointer<JITHostFunctionTable>

    // Memory protection bitmaps (128KB each for 2^20 bits)
    private static let bitmapSize = (1 << 20) / 8
    let readMapBitmap = UnsafeMutablePointer<UInt8>.allocate(capacity: bitmapSize)
    let writeMapBitmap = UnsafeMutablePointer<UInt8>.allocate(capacity: bitmapSize)

    /// Host function handler (bridge from sync JIT to async Swift)
    var syncHostCallHandler: ((
        UInt32,
        UnsafeMutablePointer<UInt64>,
        UnsafeMutablePointer<UInt8>,
        UInt32,
        UnsafeMutablePointer<UInt64>,
    ) -> UInt32)?

    init(trampolineFn: @convention(c) (
        UnsafeMutableRawPointer?,
        UInt32,
        UnsafeMutablePointer<UInt64>,
        UnsafeMutablePointer<UInt8>,
        UInt32,
        UnsafeMutablePointer<UInt64>,
        UnsafeMutableRawPointer?,
    ) -> UInt32) {
        // Allocate host function table on heap as C-compatible struct
        // This avoids passing Swift object headers to C++ code
        jitHostFunctionTablePtr = UnsafeMutablePointer<JITHostFunctionTable>.allocate(capacity: 1)

        // The execution owns this table for the duration of the synchronous native call.
        jitHostFunctionTablePtr.initialize(to: JITHostFunctionTable(
            dispatchHostCall: unsafeBitCast(trampolineFn, to: JITHostFunctionFn.self),
            ownerContext: Unmanaged.passUnretained(self).toOpaque(),
            invocationContext: nil,
            jumpTableData: nil,
            jumpTableSize: 0,
            jumpTableEntrySize: 0,
            jumpTableEntriesCount: 0,
            alignmentFactor: 0,
            dispatcherJumpTable: nil,
            dispatcherJumpTableSize: 0,
            heapEnd: 0, // Will be set from StandardMemory before execution
            readMap: readMapBitmap,
            writeMap: writeMapBitmap,
        ))
    }

    func prepareMemory(layout: JITMemoryLayout, pageSize: UInt32) {
        jitHostFunctionTablePtr.pointee.heapEnd = layout.memory.heapEnd
        readMapBitmap.initialize(repeating: 0, count: Self.bitmapSize)
        writeMapBitmap.initialize(repeating: 0, count: Self.bitmapSize)
        for zone in layout.zones where zone.size > 0 {
            let first = zone.originalBase / pageSize
            let last = (zone.originalBase + zone.size - 1) / pageSize
            for page in first ... last {
                let byte = Int(page / 8)
                let bit = UInt8(1 << (page % 8))
                readMapBitmap[byte] |= bit
                if zone.writable { writeMapBitmap[byte] |= bit }
            }
        }
    }

    deinit {
        // Cleanup all resources
        syncHostCallHandler = nil
        readMapBitmap.deallocate()
        writeMapBitmap.deallocate()
        jitHostFunctionTablePtr.deinitialize(count: 1)
        jitHostFunctionTablePtr.deallocate()
    }
}

/// ## Internal State Safety
///
/// ✅ Thread-safe via per-instance isolation
/// Each ExecutorBackendJIT instance owns a JITCompiler with its own RuntimeContext
/// Multiple instances can execute concurrently with no shared state and no locks
/// C++ code is completely thread-agnostic - it receives context as parameter
final class ExecutorBackendJIT {
    private let logger = Logger(label: "ExecutorBackendJIT")

    // Each instance has its own JITCompiler with its own RuntimeContext
    // This makes C++ completely thread-agnostic - no global locks needed
    // Multiple ExecutorBackendJIT instances can execute concurrently without any serialization
    private let jitCompiler = JITCompiler()
    private let jitExecutor = JITExecutor()

    func execute(
        config: PvmConfig,
        blob: Data,
        pc: UInt32,
        gas: Gas,
        argumentData: Data?,
        ctx: (any InvocationContext)?,
    ) async -> VMExecutionResult {
        logger.debug("JIT execution request. PC: \(pc), Gas: \(gas.value), Blob size: \(blob.count) bytes.")

        // ⚠️ CRITICAL: Offload JIT execution to DispatchQueue to avoid blocking Swift concurrency pool
        // The semaphore.wait() in host call bridge blocks the thread, which can exhaust
        // the Swift concurrency pool and cause deadlocks when multiple executions run concurrently.
        // By offloading to DispatchQueue.global(), we use non-pool threads for blocking operations.
        //
        // We use UncheckedSendableBox to safely pass non-Sendable values across concurrency boundary.
        // This is safe because:
        // 1. Each execute() call creates its own boxed values
        // 2. The DispatchQueue.async closure captures these boxes exclusively
        // 3. No shared mutable state is accessed concurrently
        let boxedSelf = UncheckedSendableBox(self)
        let boxedConfig = UncheckedSendableBox(config)
        let boxedCtx = UncheckedSendableBox(ctx)
        let boxedBlob = UncheckedSendableBox(blob)
        let boxedArgumentData = UncheckedSendableBox(argumentData)

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                // No lock needed! Each ExecutorBackendJIT instance has its own RuntimeContext
                // Multiple executions can run concurrently with complete isolation
                var result: VMExecutionResult?
                var error: Error?

                do {
                    result = try boxedSelf.value.executeSynchronous(
                        config: boxedConfig.value,
                        blob: boxedBlob.value,
                        pc: pc,
                        gas: gas,
                        argumentData: boxedArgumentData.value,
                        ctx: boxedCtx.value,
                    )
                } catch let e {
                    error = e
                }

                // Resume continuation with result or error
                if let r = result {
                    continuation.resume(returning: r)
                } else if let e = error {
                    let mappedError: VMExecutionResult = if let jitError = e as? JITError {
                        .init(
                            exitReason: jitError.toExitReason(),
                            gasUsed: gas,
                            outputData: nil,
                        )
                    } else {
                        .init(
                            exitReason: .panic(.trap),
                            gasUsed: gas,
                            outputData: nil,
                        )
                    }
                    continuation.resume(returning: mappedError)
                }
            }
        }
    }

    /// Synchronous JIT execution (runs on DispatchQueue, not Swift concurrency pool)
    private func executeSynchronous(
        config: PvmConfig,
        blob: Data,
        pc: UInt32,
        gas: Gas,
        argumentData: Data?,
        ctx: (any InvocationContext)?,
    ) throws -> VMExecutionResult {
        var currentGas = gas // Mutable copy for JIT execution

        do {
            let targetArchitecture = JITPlatform.getCurrentTargetArchitecture()
            logger.debug("Target architecture for JIT: \(targetArchitecture)")

            // CRITICAL FIX: Parse as StandardProgram to get proper memory layout
            // This is required to match interpreter behavior and avoid extra state writes
            let standardProgram: StandardProgram
            do {
                standardProgram = try StandardProgram(blob: blob, argumentData: argumentData)
            } catch {
                logger.error("Failed to create StandardProgram: \(error)")
                return VMExecutionResult(
                    exitReason: .panic(.invalidInstructionIndex),
                    gasUsed: gas,
                    outputData: nil,
                    finalRegisters: Registers(),
                    finalPC: 0,
                )
            }

            guard (try? standardProgram.code.validate(pc: pc)) != nil else {
                return VMExecutionResult(
                    exitReason: .panic(.trap),
                    gasUsed: Gas(0),
                    outputData: nil,
                    finalRegisters: standardProgram.initialRegisters,
                    finalPC: pc,
                )
            }

            // Native loads and stores use original guest addresses. The read-only input
            // starts one zone above the stack, so include its page-aligned end in mmap.
            let memoryLayout = try JITMemoryLayout(standardProgram: standardProgram)
            let totalMemorySize = memoryLayout.mappedSize

            let programCode = standardProgram.code
            let initialMemory = memoryLayout.memory
            // Dynamic jump targets are embedded in the native function. Its lifetime
            // is one invocation, including all synchronous calls back into Swift.
            let compiledFuncPtr = try jitCompiler.compile(
                program: programCode,
                initialPC: pc,
                config: config,
                targetArchitecture: targetArchitecture,
                jitMemorySize: totalMemorySize,
                skipTable: programCode.skipValues,
                blockGasCosts: JITGasCosts(program: programCode),
            )
            defer { jitCompiler.getRuntimeContext().releaseFunction(functionPtr: compiledFuncPtr) }

            let context = JITExecutionContext(trampolineFn: dispatchHostCall_C_Trampoline)
            // The C trampoline holds an unretained reference to the context.
            defer { withExtendedLifetime(context) {} }
            var registers: Registers = standardProgram.initialRegisters

            // Log initial register values for debugging
            logger
                .debug(
                    "Initial registers: R0=\(registers[Registers.Index(raw: 0)]), R1=\(registers[Registers.Index(raw: 1)]), R7=\(registers[Registers.Index(raw: 7)]), R8=\(registers[Registers.Index(raw: 8)])",
                )

            // Set up the synchronous handler that will bridge to async context if invoked
            // We're capturing the invocationContext into a closure that will be called synchronously
            if let invocationContext = ctx {
                context.syncHostCallHandler = { [unowned context, logger] hostCallIndex, guestRegistersPtr, guestMemoryBasePtr, guestMemorySize, guestGasPtr -> UInt32 in
                    // Create a VMStateJIT adapter
                    // NOTE: PC is tracked internally by JIT-compiled code, not exposed to host calls.
                    // Using 0 as initialPC. The PC value is typically not needed by host functions,
                    // but if it is, the C++ JIT code needs to be modified to pass it.
                    let vmState = VMStateJIT(
                        jitMemoryBasePtr: guestMemoryBasePtr,
                        jitMemorySize: guestMemorySize,
                        jitRegistersPtr: guestRegistersPtr,
                        jitGasPtr: guestGasPtr,
                        programCode: programCode,
                        initialPC: 0,
                        standardMemory: initialMemory,
                        heapGrowth: { previous, current in
                            for page in previous ..< current {
                                let byte = Int(page / 8)
                                let bit = UInt8(1 << (page % 8))
                                context.readMapBitmap[byte] |= bit
                                context.writeMapBitmap[byte] |= bit
                            }
                            context.jitHostFunctionTablePtr.pointee.heapEnd = current * UInt32(config.pvmMemoryPageSize)
                        },
                    )

                    // Convert async operation to sync using semaphore + lock
                    let semaphore = DispatchSemaphore(value: 0)

                    // Thread-safe result box using class wrapper (required for escaping closure)
                    final class ResultBox: @unchecked Sendable {
                        private let lock = Utils.ReadWriteLock()
                        private var _value: ExecOutcome?

                        func set(_ value: ExecOutcome) {
                            lock.withWriteLock { _value = value }
                        }

                        func get() -> ExecOutcome? {
                            lock.withReadLock { _value }
                        }
                    }

                    let resultBox = ResultBox()

                    // ⚠️ Thread-safety requirement: InvocationContext must be thread-safe
                    // The context is passed to a detached task that may run on a different thread.
                    // Implementations MUST ensure:
                    // 1. Context is NOT shared across concurrent executions (use separate instances)
                    // 2. Context internally synchronizes access to mutable state (locks/actors)
                    // 3. Context does NOT rely on thread-local storage
                    //
                    // The UncheckedSendableBox wrapper allows passing non-Sendable contexts
                    // across concurrency boundaries, but safety depends on proper implementation.
                    let boxedCtx = UncheckedSendableBox(invocationContext)

                    // Kick off the async operation on a detached task
                    Task.detached(priority: Task.currentPriority) {
                        let r = await boxedCtx.value.dispatch(index: hostCallIndex, state: vmState)
                        resultBox.set(r)
                        semaphore.signal()
                    }

                    // Block until async operation completes
                    // ✅ SAFE: This blocks the DispatchQueue thread (NOT Swift concurrency pool)
                    //
                    // The execute() method offloads JIT execution to DispatchQueue.global(),
                    // so this semaphore.wait() blocks a dedicated non-pool thread.
                    // The Swift concurrency pool remains free for the detached task to run.
                    //
                    // This architecture allows:
                    // - Multiple PVM programs to run concurrently (different executor instances)
                    // - Host functions to use async/await without deadlocking the pool
                    semaphore.wait()

                    // Process the result
                    guard let result = resultBox.get() else {
                        logger.error("No result from async host function call")
                        return JITHostCallError.hostFunctionThrewError.rawValue
                    }

                    switch result {
                    case .continued:
                        return 0
                    case let .exit(reason):
                        switch reason {
                        case .halt:
                            return JITHostCallError.hostRequestedHalt.rawValue
                        case .outOfGas:
                            // Host charges can overdraw the signed counter. Ψ_M caps usage at the budget.
                            if vmState.getGas() < GasInt(0) { guestGasPtr.pointee = 0 }
                            return JITHostCallError.gasExhausted.rawValue
                        case let .hostCall(nestedIndex):
                            logger.error("Nested host calls not supported: \(nestedIndex)")
                            return JITHostCallError.hostFunctionThrewError.rawValue
                        case let .pageFault(address):
                            logger.error("Page fault at address \(address)")
                            return JITHostCallError.pageFault.rawValue
                        case .panic:
                            return JITHostCallError.hostFunctionThrewError.rawValue
                        }
                    }
                }
            }

            context.prepareMemory(layout: memoryLayout, pageSize: UInt32(config.pvmMemoryPageSize))
            let (exitReason, memoryInfo) = try jitExecutor.execute(
                functionPtr: compiledFuncPtr,
                registers: &registers,
                jitMemorySize: totalMemorySize,
                gas: &currentGas,
                initialPC: pc,
                invocationContext: UnsafeMutableRawPointer(context.jitHostFunctionTablePtr),
                memoryLayout: memoryLayout,
            )
            defer { memoryInfo.deallocate() }
            let memoryBuffer = memoryInfo.pointer

            // A block that cannot be paid for leaves the gas counter unchanged.
            let gasUsed = gas - currentGas

            // Get output data from JIT memory (only on halt, following invokePVM pattern)
            let outputData: Data?
            switch exitReason {
            case .halt:
                // Ψ_M returns an empty blob on halt if any part of the range is unreadable.
                let address = registers[Registers.Index(raw: 7)]
                let length = registers[Registers.Index(raw: 8)]
                if length > 0, address < totalMemorySize, length <= UInt64(totalMemorySize) - address {
                    let readMap = context.readMapBitmap
                    let pageSize = config.pvmMemoryPageSize
                    let pages = Int(address) / pageSize ... Int(address + length - 1) / pageSize
                    let readable = pages.allSatisfy { readMap[$0 / 8] & (1 << ($0 % 8)) != 0 }
                    outputData = readable ? Data(bytes: memoryBuffer.advanced(by: Int(address)), count: Int(length)) : Data()
                } else {
                    outputData = Data()
                }
            default:
                outputData = nil
            }

            logger.debug("JIT execution finished. Reason: \(exitReason). Gas used: \(gasUsed.value)")
            // Note: PC is not tracked by JIT execution (only exit reason matters)
            return VMExecutionResult(
                exitReason: exitReason,
                gasUsed: gasUsed,
                outputData: outputData,
                finalRegisters: registers,
                finalPC: 0, // JIT doesn't track final PC - only exit reason
            )

        } catch let error as JITCompiler.CompilationError {
            logger.error("JIT compilation failed: \(error)")
            // Convert compilation errors to appropriate JIT errors
            let jitError: JITError
            if case .compilationFailed(4) = error {
                // Error code 4 = invalid branch target (not at instruction boundary)
                jitError = .invalidBranchTarget
            } else {
                // For other compilation errors, extract the error code if available
                var errorCode: Int32 = -1
                if case let .compilationFailed(code) = error {
                    errorCode = code
                }
                jitError = .compilationFailed(errorCode)
            }
            return VMExecutionResult(
                exitReason: jitError.toExitReason(),
                gasUsed: gas,
                outputData: nil,
                finalRegisters: Registers(),
                finalPC: 0,
            )
        } catch let error as JITError {
            logger.error("JIT execution failed with JITError: \(error)")
            return VMExecutionResult(
                exitReason: error.toExitReason(),
                gasUsed: gas,
                outputData: nil,
                finalRegisters: Registers(),
                finalPC: 0,
            )
        } catch {
            logger.error("JIT execution failed with an unexpected error: \(error)")
            return VMExecutionResult(
                exitReason: .panic(.trap),
                gasUsed: gas,
                outputData: nil,
                finalRegisters: Registers(),
                finalPC: 0,
            )
        }
    }
}

// Defines standardized error codes for JIT host function calls.
// These raw values are returned by the host call C trampoline to the JIT-compiled code.
// The JIT-compiled code must check if the returned UInt32 matches any of these error codes.
// If it does, the JIT code should treat it as a VM-level error (e.g., trigger a panic).
// Otherwise, the returned UInt32 is the successful result from the host function.
// These values are chosen to be at the high end of the UInt32 range to minimize
// collision with legitimate success values returned by host functions.

enum JITHostCallError: UInt32 {
    /// Indicates an internal error within the JIT host call mechanism,
    /// such as the owner context being nil.
    case internalErrorInvalidContext = 0xFFFF_FFFF

    /// Indicates that no host function was found registered for the given index.
    case hostFunctionNotFound = 0xFFFF_FFFE

    /// Indicates that the registered host function was called but threw a Swift error during its execution.
    case hostFunctionThrewError = 0xFFFF_FFFD

    /// Indicates that the VM ran out of gas during host function execution
    case gasExhausted = 0xFFFF_FFFC

    /// Indicates that a page fault occurred during host function execution
    case pageFault = 0xFFFF_FFFB

    /// Indicates that the host function requested the VM to halt
    case hostRequestedHalt = 0xFFFF_FFFA
}
