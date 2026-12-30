import Foundation
@testable import PolkaVM
import Testing
import Utils

@Suite(.serialized)
struct JITOperandTests {
    @Test(arguments: [
        // Load from the guard page, store to read-only input, then cross the input boundary.
        ([124, 0x72, 0xff], -4096),
        ([120, 0x72, 7], 0),
        ([130, 0x72, 0xff, 0x0f], 4096),
        ([123, 0x72, 0xff, 0x0f], 0),
    ])
    func faultPreservesRegisters(_ test: (instruction: [UInt8], pageOffset: Int)) async throws {
        let count = test.instruction.count
        let code = [0, 0, UInt8(count + 2)] + test.instruction + [50, 0, 1 | (1 << count)]
        let blob = ProgramBlobBuilder.createStandardProgram(programCode: Data(code))
        let config = DefaultPvmConfig()
        let input = Data([1, 2])
        let state = try VMStateInterpreter(standardProgramBlob: blob, pc: 0, gas: Gas(1000), argumentData: input)
        let exit = await Engine(config: config).execute(state: state)
        let result = await Executor(config: config).execute(blob: blob, pc: 0, gas: Gas(1000), argumentData: input, ctx: nil)
        #expect(exit == .pageFault(UInt32(config.pvmProgramInitInputStartAddress + test.pageOffset)))
        #expect(result.exitReason == exit)
        #expect(result.finalRegisters == state.getRegisters())
        #expect(result.gasUsed == Gas(1000) - Gas(state.getGas()))
    }

    @Test(arguments: [ExitReason.panic(.trap), .panic(.invalidBranch), .pageFault(0x10000)])
    func hostExit(_ reason: ExitReason) async {
        struct Context: InvocationContext {
            var context: Void = ()
            let reason: ExitReason

            func dispatch(index _: UInt32, state _: VMState) async -> ExecOutcome {
                .exit(reason)
            }
        }

        let blob = ProgramBlobBuilder.createStandardProgram(programCode: Data([0, 0, 4, 10, 7, 50, 0, 5]))
        let result = await Executor(config: DefaultPvmConfig()).execute(
            blob: blob, pc: 0, gas: Gas(1000), argumentData: nil, ctx: Context(reason: reason),
        )
        #expect(result.exitReason == reason)
    }

    @Test(arguments: [0, 1, 2, 4])
    func invalidDynamicJump(address: UInt8) async {
        // The single table entry points inside load_imm.
        let code = Data([1, 1, 5, 1, 51, 2, address, 50, 2, 9])
        let blob = ProgramBlobBuilder.createStandardProgram(programCode: code)
        let result = await Executor(config: DefaultPvmConfig()).execute(blob: blob, pc: 0, gas: Gas(1000), argumentData: nil, ctx: nil)
        #expect(result.exitReason == .panic(.invalidDynamicJump))
    }

    @discardableResult
    private func compare(_ instructions: [[UInt8]]) async throws -> Registers {
        let bytes = instructions.flatMap { $0 }
        var mask = Data(count: (bytes.count + 7) / 8)
        var pc = 0
        for instruction in instructions {
            mask[pc / 8] |= 1 << (pc % 8)
            pc += instruction.count
        }
        let code = Data([0, 0, UInt8(bytes.count)]) + Data(bytes) + mask
        let blob = ProgramBlobBuilder.createStandardProgram(programCode: code)
        let config = DefaultPvmConfig()
        let gas = Gas(100_000)
        let state = try VMStateInterpreter(standardProgramBlob: blob, pc: 0, gas: gas, argumentData: nil)
        let exit = await Engine(config: config, invocationContext: nil).execute(state: state)
        let result = await Executor(config: config).execute(blob: blob, pc: 0, gas: gas, argumentData: nil, ctx: nil)
        #expect(result.exitReason == exit)
        #expect(result.gasUsed == gas - Gas(state.getGas()))
        let registers = state.getRegisters()
        #expect(result.finalRegisters == registers)
        return registers
    }

    @Test func thirdRegisterUsesLowNibble() async throws {
        let result = try await compare([[51, 2, 21], [190, 0x22, 0xF2], [50, 0]])
        #expect(result[Registers.Index(raw: 2)] == 42)
    }

    private static let destinations: [(instruction: [UInt8], register: UInt8)] = [
        ([51, 0x92, 42], 2),
        ([51, 0x0d, 42], 12),
        ([20, 0x93, 42, 0, 0, 0, 0, 0, 0, 0], 3),
        ([20, 0x0e, 42, 0, 0, 0, 0, 0, 0, 0], 12),
        ([80, 0x1f, 42, 4], 12),
    ]

    @Test(arguments: destinations)
    func immediateDestination(_ test: (instruction: [UInt8], register: UInt8)) async throws {
        let registers = try await compare([test.instruction, [50, 0]])
        #expect(registers[Registers.Index(raw: test.register)] == 42)
    }

    @Test(arguments: [1, 2, 3, 4])
    func signedJumpImmediate(width: Int) async throws {
        // Set the sign bit of each compact width. The static jump targets jump_ind r0.
        let value = Array(repeating: UInt8(0), count: width - 1) + [0x80]
        let expected = UInt64.max << (8 * width - 1)
        let direct: [UInt8] = [80, UInt8(width << 4) | 2] + value + [UInt8(width + 3)]
        let indirect: [UInt8] = [180, 2, UInt8(width)] + value
        let a = try await compare([direct, [50, 0]])
        let b = try await compare([indirect])
        #expect(a[Registers.Index(raw: 2)] == expected)
        #expect(b[Registers.Index(raw: 2)] == expected)
    }

    @Test func paddedJumpOffset() async throws {
        // The fifth byte after the loaded value is padding beyond the four-byte offset.
        let registers = try await compare([[80, 0x12, 42, 8, 0, 0, 0, 0xff], [50, 0]])
        #expect(registers[Registers.Index(raw: 2)] == 42)
    }

    @Test(arguments: Array(100 ... 110) + Array(131 ... 161) + Array(190 ... 230))
    func packedOperands(opcode: Int) async throws {
        for rhs in [UInt8(0), 3, 0xff] {
            let op = UInt8(opcode)
            let operands: [UInt8] = opcode < 111 ? [op, 0x23] : opcode < 190 ? [op, 0x23, rhs] : [op, 0x32, 2]
            try await compare([[51, 2, 0x85], [51, 3, rhs], operands, [50, 0]])
        }
    }

    @Test(arguments: [147, 148, 218, 219])
    func conditionalMove(opcode: UInt8) async throws {
        for condition in [UInt8(0), 1] {
            let move: [UInt8] = opcode < 190 ? [opcode, 0x34, 42] : [opcode, 0x32, 4]
            try await compare([[51, 2, 42], [51, 3, condition], [51, 4, 7], move, [50, 0]])
        }
    }

    @Test(arguments: [194, 196, 204, 206])
    func signedDivisionOverflow(opcode: Int) async throws {
        let value: UInt64 = opcode < 200 ? 1 << 31 : 1 << 63
        let load = [UInt8(20), 2] + withUnsafeBytes(of: value.littleEndian) { Array($0) }
        try await compare([load, [51, 3, 0xff], [UInt8(opcode), 0x32, 2], [50, 0]])
    }

    @Test(arguments: Array(81 ... 90) + Array(170 ... 175))
    func conditionalBranches(opcode: UInt8) async throws {
        for rhs in [UInt8(0xff), 0, 1, 3] {
            let branch: [UInt8] = opcode < 170 ? [opcode, 0x12, rhs, 9] : [opcode, 0x32, 8]
            try await compare([[51, 2, 1], [51, 3, rhs], branch, [51, 4, 41], [50, 0], [51, 4, 42], [50, 0]])
        }
    }
}
