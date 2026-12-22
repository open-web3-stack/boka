// JIT compiler for PolkaVM

import CppHelper
import Foundation
import TracingUtils
import Utils

/// JIT compiler for PolkaVM
final class JITCompiler {
    private let logger = Logger(label: "JITCompiler")

    /// Runtime context wrapper for type-safe C++ interop
    /// Each JITCompiler instance has its own isolated RuntimeContext
    /// This makes C++ completely thread-agnostic - no global state, no locks needed
    private let runtimeContext: JITRuntimeContext

    init() {
        runtimeContext = JITRuntimeContext()
    }

    /// Errors that can occur during JIT compilation
    enum CompilationError: Error, Equatable {
        case invalidBlob
        case compilationFailed(Int32)
        case unsupportedArchitecture
        case allocationFailed
        case exportFailed(Int32)
        case metadataStorageFailed(Int32)

        /// Equatable conformance
        static func == (lhs: CompilationError, rhs: CompilationError) -> Bool {
            switch (lhs, rhs) {
            case (.invalidBlob, .invalidBlob),
                 (.unsupportedArchitecture, .unsupportedArchitecture),
                 (.allocationFailed, .allocationFailed):
                true
            case let (.compilationFailed(lhsCode), .compilationFailed(rhsCode)):
                lhsCode == rhsCode
            case let (.exportFailed(lhsCode), .exportFailed(rhsCode)):
                lhsCode == rhsCode
            case let (.metadataStorageFailed(lhsCode), .metadataStorageFailed(rhsCode)):
                lhsCode == rhsCode
            default:
                false
            }
        }
    }

    /// Compile the program while the code and instruction boundary buffers are pinned.
    func compile(
        program: ProgramCode,
        initialPC: UInt32,
        config: PvmConfig,
        targetArchitecture: JITPlatform,
        jitMemorySize: UInt32,
        skipTable: [UInt32],
        blockGasCosts: JITGasCosts,
    ) throws -> UnsafeMutableRawPointer {
        let blob = program.code
        let bitmask = program.bitmask
        guard !blob.isEmpty, skipTable.count == blob.count else { throw CompilationError.invalidBlob }
        for (pc, skip) in skipTable.enumerated() where skip >= blob.count - pc {
            throw CompilationError.invalidBlob
        }

        let width = Int(program.jumpTableEntrySize)
        var targets = [UInt32]()
        if width > 0 {
            targets.reserveCapacity(program.jumpTable.count / width)
            program.jumpTable.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                for start in stride(from: 0, to: bytes.count, by: width) {
                    var pc: UInt64 = 0
                    for i in 0 ..< width { pc |= UInt64(bytes[start + i]) << (8 * i) }
                    // An invalid entry traps only if selected by a dynamic jump.
                    let target = UInt32(clamping: pc)
                    targets.append(program.basicBlockIndices.contains(target) ? target : .max)
                }
            }
        }
        var compiledFuncPtr: UnsafeMutableRawPointer?
        let emit = targetArchitecture == .arm64 ? compilePolkaVMCode_a64_labeled : compilePolkaVMCode_x64_labeled
        let resultCode: Int32 = try blob.withUnsafeBytes { code in
            guard let base = code.baseAddress?.assumingMemoryBound(to: UInt8.self) else { throw CompilationError.invalidBlob }
            return bitmask.withUnsafeBytes { mask in
                emit(
                    runtimeContext.contextPointer, base, blob.count, initialPC, jitMemorySize,
                    skipTable, skipTable.count, mask.baseAddress?.assumingMemoryBound(to: UInt8.self), bitmask.count,
                    blockGasCosts.values, blockGasCosts.starts, blockGasCosts.starts.count,
                    targets, targets.count, UInt32(config.pvmDynamicAddressAlignmentFactor), &compiledFuncPtr,
                )
            }
        }

        // Check compilation result
        if resultCode != 0 {
            logger.error("JIT compilation failed with code: \(resultCode)")
            throw CompilationError.compilationFailed(resultCode)
        }

        // Ensure we have a valid function pointer
        guard let funcPtr = compiledFuncPtr else {
            logger.error("Failed to obtain compiled function pointer")
            throw CompilationError.allocationFailed
        }

        logger.debug("JIT compilation successful. Function pointer: \(funcPtr)")

        return funcPtr
    }

    /// Each compiled function owns its executable allocation through its runtime.
    /// An active invocation retains this object even if the cache evicts it.
    final class CompiledProgram {
        private let runtime: JITRuntimeContext
        let function: UnsafeMutableRawPointer
        let cost: Int

        fileprivate init(program: ProgramCode, initialPC: UInt32, config: PvmConfig, memorySize: UInt32) throws {
            let compiler = JITCompiler()
            function = try compiler.compile(
                program: program, initialPC: initialPC, config: config,
                targetArchitecture: JITPlatform.getCurrentTargetArchitecture(), jitMemorySize: memorySize,
                skipTable: program.skipValues, blockGasCosts: JITGasCosts(program: program),
            )
            runtime = compiler.runtimeContext
            cost = program.blob.count + jitReservedSize(runtime.contextPointer)
        }
    }
}

/// Only immutable native code is shared. Registers, memory and callbacks belong to each invocation.
final class JITCodeCache: @unchecked Sendable {
    static let shared = JITCodeCache(byteLimit: 16 * 1024 * 1024)

    private struct Key: Hashable {
        // The complete program blob includes the instruction mask and jump table.
        let blob: Data
        let initialPC: UInt32
        let alignment: Int
        let memorySize: UInt32
    }

    private let lock = ReadWriteLock()
    private let byteLimit: Int
    private var entries: [Key: JITCompiler.CompiledProgram] = [:]
    private var order: [Key] = []
    private var bytes = 0

    init(byteLimit: Int) {
        self.byteLimit = byteLimit
    }

    func compiled(program: ProgramCode, initialPC: UInt32, config: PvmConfig, memorySize: UInt32) throws -> JITCompiler.CompiledProgram {
        let key = Key(blob: program.blob, initialPC: initialPC, alignment: config.pvmDynamicAddressAlignmentFactor, memorySize: memorySize)
        if let hit = lock.withReadLock({ entries[key] }) { return hit }

        // Compile outside the lock so unrelated services can proceed concurrently.
        let compiled = try JITCompiler.CompiledProgram(program: program, initialPC: initialPC, config: config, memorySize: memorySize)
        guard compiled.cost <= byteLimit else { return compiled }
        return lock.withWriteLock {
            if let hit = entries[key] { return hit }
            while bytes + compiled.cost > byteLimit {
                let oldest = order.removeFirst()
                if let evicted = entries.removeValue(forKey: oldest) { bytes -= evicted.cost }
            }
            entries[key] = compiled
            order.append(key)
            bytes += compiled.cost
            return compiled
        }
    }
}

// MARK: - Export/Import API for Persistent Caching

extension JITCompiler {
    /// Compiled code information for export
    struct CompiledCodeInfo {
        let functionPtr: UnsafeRawPointer
        let dispatcherTable: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
        let dispatcherTableSize: Int
        let hasDispatcherTable: Bool

        init(
            functionPtr: UnsafeRawPointer,
            dispatcherTable: UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
            dispatcherTableSize: Int,
            hasDispatcherTable: Bool,
        ) {
            self.functionPtr = functionPtr
            self.dispatcherTable = dispatcherTable
            self.dispatcherTableSize = dispatcherTableSize
            self.hasDispatcherTable = hasDispatcherTable
        }
    }

    /// Get compiled code information
    /// Retrieves metadata about compiled code needed for caching
    ///
    /// - Parameter context: Runtime context wrapper from JITCompiler
    /// - Parameter functionPtr: Compiled function pointer
    /// - Returns: CompiledCodeInfo containing metadata
    /// - Throws: CompilationError if info cannot be retrieved
    static func getCompiledCodeInfo(
        context: JITRuntimeContext,
        functionPtr: UnsafeRawPointer,
    ) throws -> CompiledCodeInfo {
        var dispatcherTable: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
        var dispatcherTableSize: size_t = 0
        var hasDispatcherTable: Int32 = 0

        let result = CppHelper.getCompiledCodeInfo(
            context.contextPointer,
            UnsafeMutableRawPointer(mutating: functionPtr),
            &dispatcherTable,
            &dispatcherTableSize,
            &hasDispatcherTable,
        )

        guard result == 0 else {
            throw CompilationError.exportFailed(result)
        }

        return CompiledCodeInfo(
            functionPtr: functionPtr,
            dispatcherTable: dispatcherTable,
            dispatcherTableSize: Int(dispatcherTableSize),
            hasDispatcherTable: hasDispatcherTable != 0,
        )
    }

    /// Store compiled code metadata
    /// Associates bytecode hash with compiled function for cache lookup
    ///
    /// - Parameters:
    ///   - bytecodeHash: Hash of the bytecode (for cache key)
    ///   - functionPtr: Compiled function pointer
    ///   - codeSize: Size of compiled code
    /// - Throws: CompilationError if metadata cannot be stored
    static func setCompiledCodeMetadata(
        bytecodeHash: UInt64,
        functionPtr: UnsafeRawPointer,
        codeSize: Int,
    ) throws {
        let result = CppHelper.setCompiledCodeMetadata(
            bytecodeHash,
            UnsafeMutableRawPointer(mutating: functionPtr),
            size_t(codeSize),
        )

        guard result == 0 else {
            throw CompilationError.metadataStorageFailed(result)
        }
    }

    // NOTE: Full export/import of compiled machine code requires deeper AsmJit integration
    // This is a placeholder for future implementation
    // For now, users can:
    // 1. Store bytecode hash -> function pointer mapping
    // 2. Serialize bytecode to disk
    // 3. Load bytecode and recompile on next run
    //
    // This provides most of the caching benefit (avoiding recompilation)
    // while avoiding the complexity of serializing machine code
}
