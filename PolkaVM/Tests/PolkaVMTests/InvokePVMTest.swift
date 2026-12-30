import Foundation
@testable import PolkaVM
import Testing
import Utils

// standard programs
let empty = Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0])
let fibonacci = Data([
    0,
    0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 61, 0, 0, 0, 0, 0, 51, 128, 119, 0,
    51, 8, 1, 51, 9, 1, 40, 3, 0, 149, 119, 255, 81, 7, 12, 100, 138, 200,
    152, 8, 100, 169, 40, 243, 100, 135, 51, 8, 51, 9, 61, 7, 0, 0, 2, 0,
    51, 8, 4, 51, 7, 0, 0, 2, 0, 1, 50, 0, 73, 154, 148, 170, 130, 4, 3,
])
let sumToN = Data([
    0,
    0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 46, 0, 0, 0, 0, 0, 38, 128, 119, 0,
    51, 8, 0, 100, 121, 40, 3, 0, 200, 137, 8, 149, 153, 255, 86, 9, 250,
    61, 8, 0, 0, 2, 0, 51, 8, 4, 51, 7, 0, 0, 2, 0, 1, 50, 0, 73, 77, 18,
    36, 24,
])
let sumToNWithHostCall = Data([
    0,
    0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 48, 0, 0, 0, 0, 0, 40, 128, 119, 0,
    51, 8, 0, 100, 121, 40, 3, 0, 200, 137, 8, 149, 153, 255, 86, 9, 250,
    61, 8, 0, 0, 2, 0, 51, 8, 4, 51, 7, 0, 0, 2, 0, 10, 1, 1, 50, 0, 73,
    77, 18, 36, 104,
])

struct InvokePVMTests {
    @Test(arguments: [Data(), Data(repeating: 0, count: 15)])
    func invalidProgramConsumesNoGas(blob: Data) async {
        // A missing standard header and an empty program both fail before execution.
        for mode in [ExecutionMode(), .jit] {
            let (exit, used, output) = await invokePVM(
                config: DefaultPvmConfig(), executionMode: mode, blob: blob, pc: 0,
                gas: Gas(1000), argumentData: nil, ctx: nil,
            )
            #expect(exit == .panic(.trap))
            #expect(used == Gas(0))
            #expect(output == nil)
        }
    }

    @Test func overdrawnHostCallUsesEntireBudget() async {
        struct Context: InvocationContext {
            var context: Void = ()

            func dispatch(index _: UInt32, state: VMState) async -> ExecOutcome {
                state.consumeGas(Gas(1001))
                #expect(state.getGas() < GasInt(0))
                return .exit(.outOfGas)
            }
        }

        let blob = ProgramBlobBuilder.createStandardProgram(programCode: Data([0, 0, 4, 10, 7, 50, 0, 5]))
        for mode in [ExecutionMode(), .jit] {
            let (exit, used, _) = await invokePVM(config: DefaultPvmConfig(), executionMode: mode, blob: blob,
                                                pc: 0, gas: Gas(1000), argumentData: nil, ctx: Context())
            #expect(exit == .outOfGas)
            #expect(used == Gas(1000))
        }
    }

    @Test func unaffordableBlockPreservesRemainingGas() async throws {
        // fallthrough, jump_ind r0. Leave one unit after the first block.
        let code = Data([0, 0, 3, 1, 50, 0, 3])
        let first = try ProgramCode(code).getBlockGasCosts(pc: 0)
        let blob = ProgramBlobBuilder.createStandardProgram(programCode: code)
        for mode in [ExecutionMode(), .jit] {
            let (exit, used, _) = await invokePVM(config: DefaultPvmConfig(), executionMode: mode, blob: blob,
                                                pc: 0, gas: first + Gas(1), argumentData: nil, ctx: nil)
            #expect(exit == .outOfGas)
            #expect(used == first)
        }
    }

    @Test(arguments: [0, 1, 2, 4, 6])
    func dynamicJumpTable(_ address: UInt8) async {
        // load_imm r2, address, jump_ind r2, jump_ind r0. Only the first entry is a block start.
        let code = Data([2, 1, 7, 5, 1, 51, 2, address, 50, 2, 50, 0, 0x29])
        let blob = ProgramBlobBuilder.createStandardProgram(programCode: code)
        func run(_ mode: ExecutionMode) async -> (ExitReason, Gas, Data?) {
            await invokePVM(config: DefaultPvmConfig(), executionMode: mode, blob: blob, pc: 0,
                            gas: Gas(1000), argumentData: Data([42]), ctx: nil)
        }
        let reference = await run([])
        let result = await run(.jit)
        #expect((reference.0 == .halt) == (address == 2))
        #expect(result.0 == reference.0)
        #expect(result.1 == reference.1)
        #expect(result.2 == reference.2)
    }

    @Test func hostCallResumesWithGuestRegistersAndGas() async {
        struct Context: InvocationContext {
            var context: Void = ()

            func dispatch(index: UInt32, state: VMState) async -> ExecOutcome {
                #expect(index == 7)
                state.consumeGas(Gas(17))
                state.writeRegister(Registers.Index(raw: 8), 1)
                return .continued
            }
        }

        // ecalli 7, fallthrough, jump_ind r0
        let blob = ProgramBlobBuilder.createStandardProgram(programCode: Data([0, 0, 5, 10, 7, 1, 50, 0, 13]))
        func run(_ mode: ExecutionMode) async -> (ExitReason, Gas, Data?) {
            await invokePVM(config: DefaultPvmConfig(), executionMode: mode, blob: blob, pc: 0,
                            gas: Gas(1000), argumentData: Data([42, 43]), ctx: Context())
        }
        let reference = await run([])
        let result = await run(.jit)
        #expect(reference.0 == .halt)
        #expect(result.0 == .halt)
        #expect(result.1 == reference.1)
        #expect(result.2 == Data([42]))
    }

    @Test func aliasedDynamicJumpUsesOriginalRegister() async {
        // r8 starts at the input length. Jump via 3 - 1, then return one byte.
        let code = Data([1, 1, 7, 5, 180, 0x88, 1, 1, 0xff, 50, 0, 0x21])
        let blob = ProgramBlobBuilder.createStandardProgram(programCode: code)
        func run(_ mode: ExecutionMode) async -> (ExitReason, Gas, Data?) {
            await invokePVM(config: DefaultPvmConfig(), executionMode: mode, blob: blob, pc: 0,
                            gas: Gas(1000), argumentData: Data([42, 43, 44]), ctx: nil)
        }
        let reference = await run([])
        let result = await run(.jit)
        #expect(reference.0 == .halt)
        #expect(result.0 == reference.0)
        #expect(result.1 == reference.1)
        #expect(result.2 == Data([42]))
    }

    @Test(arguments: [
        // Read a byte of input into r8, which sets the return length.
        ([124, 0x78], true),
        // Store into the read-only input, or load from the guard page before it.
        ([120, 0x78], false),
        ([124, 0x78, 0xff], false),
        // An eight-byte load starting at the last byte of the input page.
        ([130, 0x78, 0xff, 0x0f], false),
    ])
    func argumentPageAccess(_ test: (instruction: [UInt8], readable: Bool)) async {
        let count = test.instruction.count
        let code = [0, 0, UInt8(count + 2)] + test.instruction + [50, 0, 1 | (1 << count)]
        let blob = ProgramBlobBuilder.createStandardProgram(programCode: Data(code))
        for mode in [ExecutionMode(), .jit] {
            let (reason, _, output) = await invokePVM(
                config: DefaultPvmConfig(), executionMode: mode, blob: blob, pc: 0,
                gas: Gas(1000), argumentData: Data([1, 2]), ctx: nil,
            )
            #expect(reason == (test.readable ? .halt : .panic(.trap)))
            #expect(output == (test.readable ? Data([1]) : nil))
        }
    }

    @Test(arguments: [1, 4096, 4097])
    func haltReturnsInitialArguments(length: Int) async {
        // jump_ind r0 leaves r7 and r8 pointing to the original input.
        let blob = ProgramBlobBuilder.createStandardProgram(programCode: Data([0, 0, 2, 50, 0, 1]))
        let input = Data(repeating: 0xA5, count: length)
        for mode in [ExecutionMode(), .jit] {
            let (reason, _, output) = await invokePVM(
                config: DefaultPvmConfig(), executionMode: mode, blob: blob, pc: 0,
                gas: Gas(1000), argumentData: input, ctx: nil,
            )
            #expect(reason == .halt)
            #expect(output == input)
        }
    }

    @Test(arguments: [
        (207_072, 32, 32),
        (4_295_174_368, 32, 0),
        (207_072, 4_294_967_328, 0),
        (207_072, UInt64.max, 0),
        (0, 32, 0),
    ])
    func haltOutputRange(_ range: (address: UInt64, length: UInt64, expectedCount: Int)) async {
        // load_imm_64 r7, address; load_imm_64 r8, length; jump_ind r0
        var code = Data([0, 0, 22, 20, 7])
        withUnsafeBytes(of: range.address.littleEndian) { code.append(contentsOf: $0) }
        code.append(contentsOf: [20, 8])
        withUnsafeBytes(of: range.length.littleEndian) { code.append(contentsOf: $0) }
        code.append(contentsOf: [50, 0, 1, 4, 16])
        let blob = ProgramBlobBuilder.createStandardProgram(programCode: code, heapPages: 20)
        for mode in [ExecutionMode(), .jit] {
            let (reason, _, output) = await invokePVM(
                config: DefaultPvmConfig(), executionMode: mode, blob: blob, pc: 0,
                gas: Gas(1_000_000), argumentData: Data(), ctx: nil,
            )
            #expect(reason == .halt)
            #expect(output == Data(count: range.expectedCount))
        }
    }

    @Test func emptyProgram() async {
        let config = DefaultPvmConfig()
        let (exitReason, _, output) = await invokePVM(
            config: config,
            executionMode: [],
            blob: empty,
            pc: 0,
            gas: Gas(1_000_000),
            argumentData: Data(),
            ctx: nil,
        )
        #expect(exitReason == .panic(.trap))
        #expect(output == nil)
    }

    @Test(arguments: [
        (2, 2, 999_980),
        (8, 34, 999_944),
        (9, 55, 999_938),
    ])
    func testFibonacci(testCase: (input: UInt8, output: UInt8, gas: UInt64)) async {
        let config = DefaultPvmConfig()
        let (exitReason, _, output) = await invokePVM(
            config: config,
            executionMode: [],
            blob: fibonacci,
            pc: 0,
            gas: Gas(1_000_000),
            argumentData: Data([testCase.input]),
            ctx: nil,
        )

        let value = output?.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } ?? 0

        switch exitReason {
        case .halt:
            #expect(value == testCase.output)
        default:
            Issue.record("Expected halt, got \(exitReason)")
        }
    }

    @Test(arguments: [
        (1, 1, 999_988),
        (4, 10, 999_979),
        (5, 15, 999_976),
    ])
    func testSumToN(testCase: (input: UInt8, output: UInt8, gas: UInt64)) async {
        let config = DefaultPvmConfig()
        let (exitReason, _, output) = await invokePVM(
            config: config,
            executionMode: [],
            blob: sumToN,
            pc: 0,
            gas: Gas(1_000_000),
            argumentData: Data([testCase.input]),
            ctx: nil,
        )

        let value = output?.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } ?? 0

        switch exitReason {
        case .halt:
            #expect(value == testCase.output)
        default:
            Issue.record("Expected halt, got \(exitReason)")
        }
    }

    @Test func invocationContext() async {
        let config = DefaultPvmConfig()

        struct TestInvocationContext: InvocationContext {
            public typealias ContextType = Void

            public var context: ContextType = ()

            public func dispatch(index _: UInt32, state: VMState) async -> ExecOutcome {
                // perform output * 2
                do {
                    let (ouputAddr, len): (UInt32, UInt32) = state.readRegister(Registers.Index(raw: 7), Registers.Index(raw: 8))
                    let output = try state.readMemory(address: ouputAddr, length: Int(len))
                    let value = output.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                    let newOutput = withUnsafeBytes(of: value << 1) { Data($0) }
                    try state.writeMemory(address: ouputAddr, values: newOutput)
                    return .continued
                } catch {
                    return .exit(.panic(.trap))
                }
            }
        }

        let (exitReason, _, output) = await invokePVM(
            config: config,
            executionMode: [],
            blob: sumToNWithHostCall,
            pc: 0,
            gas: Gas(1_000_000),
            argumentData: Data([5]),
            ctx: TestInvocationContext(),
        )

        let value = output?.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } ?? 0

        switch exitReason {
        case .halt:
            #expect(value == 30)
        default:
            Issue.record("Expected halt, got \(exitReason)")
        }
    }
}
