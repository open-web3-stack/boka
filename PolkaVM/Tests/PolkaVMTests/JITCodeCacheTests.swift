import Foundation
@testable import PolkaVM
import Testing
import Utils

struct JITCodeCacheTests {
    @Test func distinguishesCompilationInputs() throws {
        let cache = JITCodeCache(byteLimit: 4 * 1024 * 1024)
        let config = DefaultPvmConfig()
        // Same instruction bytes with different table entries or instruction boundaries.
        let original = try ProgramCode(Data([1, 1, 4, 2, 1, 2, 50, 0, 7]))
        let table = try ProgramCode(Data([1, 1, 4, 0, 1, 2, 50, 0, 7]))
        let mask = try ProgramCode(Data([1, 1, 4, 2, 1, 2, 50, 0, 5]))
        let first = try cache.compiled(program: original, initialPC: 0, config: config, memorySize: 4096)
        let copy = ProgramCode(copying: original)
        #expect(try cache.compiled(program: copy, initialPC: 0, config: config, memorySize: 4096) === first)
        #expect(try cache.compiled(program: table, initialPC: 0, config: config, memorySize: 4096) !== first)
        #expect(try cache.compiled(program: mask, initialPC: 0, config: config, memorySize: 4096) !== first)
        #expect(try cache.compiled(program: original, initialPC: 1, config: config, memorySize: 4096) !== first)
        #expect(try cache.compiled(program: original, initialPC: 0, config: config, memorySize: 8192) !== first)
    }

    @Test func evictionKeepsActiveCodeAlive() throws {
        let config = DefaultPvmConfig()
        let program = try ProgramCode(Data([0, 0, 2, 0, 0, 3]))
        let probe = try JITCodeCache(byteLimit: 0).compiled(program: program, initialPC: 0, config: config, memorySize: 4096)
        let cache = JITCodeCache(byteLimit: probe.cost)
        let first = try cache.compiled(program: program, initialPC: 0, config: config, memorySize: 4096)
        defer { withExtendedLifetime(first) {} }
        #expect(try cache.compiled(program: program, initialPC: 0, config: config, memorySize: 4096) === first)
        _ = try cache.compiled(program: program, initialPC: 1, config: config, memorySize: 4096)
        #expect(try cache.compiled(program: program, initialPC: 0, config: config, memorySize: 4096) !== first)
        var registers = Registers()
        var gas = Gas(1000)
        let (exit, memory) = try JITExecutor().execute(
            functionPtr: first.function, registers: &registers, jitMemorySize: 4096,
            gas: &gas, initialPC: 0, invocationContext: nil,
        )
        memory.deallocate()
        #expect(exit == .panic(.trap))
        #expect(gas == Gas(1000) - program.getBlockGasCosts(pc: 0))
    }

    @Test func concurrentCallsHaveIndependentInputs() async {
        let blob = ProgramBlobBuilder.createStandardProgram(programCode: Data([0, 0, 2, 50, 0, 1]))
        await withTaskGroup(of: Void.self) { group in
            for value in UInt8(1) ... 16 {
                group.addTask {
                    let input = Data(repeating: value, count: Int(value))
                    let (exit, _, output) = await invokePVM(
                        config: DefaultPvmConfig(), executionMode: .jit, blob: blob, pc: 0,
                        gas: Gas(1000), argumentData: input, ctx: nil,
                    )
                    #expect(exit == .halt)
                    #expect(output == input)
                }
            }
        }
    }
}
