import Foundation
@testable import PolkaVM
import Testing
import Utils

@Suite(.serialized)
struct JITOperandTests {
    private func compare(_ instructions: [[UInt8]]) async throws {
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
        for index in UInt8(0) ..< 13 {
            let reg = Registers.Index(raw: index)
            #expect(result.finalRegisters[reg] == registers[reg])
        }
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
