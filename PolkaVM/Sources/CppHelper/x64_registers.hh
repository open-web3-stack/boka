#pragma once

#include "jit_registers.hh"
#include <asmjit/x86.h>

namespace JIT {

inline bool emitRegisters(asmjit::x86::Assembler& a, const RegisterOp& op) {
    using namespace asmjit::x86;
    using PVM::Opcode;
    const auto dest = qword_ptr(rbx, op.dest * 8);
    a.mov(rax, qword_ptr(rbx, op.left * 8));
    if (op.immediate) a.mov(rcx, op.value);
    else if (!op.unary) a.mov(rcx, qword_ptr(rbx, op.right * 8));

    switch (op.opcode) {
        case Opcode::MoveReg: break;
        case Opcode::CountSetBits64: a.popcnt(rax, rax); break;
        case Opcode::CountSetBits32: a.popcnt(eax, eax); break;
        case Opcode::LeadingZeroBits32: case Opcode::LeadingZeroBits64:
        case Opcode::TrailingZeroBits32: case Opcode::TrailingZeroBits64: {
            const bool narrow = op.opcode == Opcode::LeadingZeroBits32 || op.opcode == Opcode::TrailingZeroBits32;
            const bool leading = op.opcode == Opcode::LeadingZeroBits32 || op.opcode == Opcode::LeadingZeroBits64;
            const auto input = narrow ? eax : rax;
            const auto width = narrow ? 32 : 64;
            a.mov(ecx, leading ? 2 * width - 1 : width);
            if (leading) a.bsr(input, input);
            else a.bsf(input, input);
            a.cmovz(eax, ecx);
            if (leading) a.xor_(eax, width - 1);
            break;
        }
        case Opcode::SignExtend8: a.movsx(rax, al); break;
        case Opcode::SignExtend16: a.movsx(rax, ax); break;
        case Opcode::ZeroExtend16: a.movzx(eax, ax); break;
        case Opcode::ReverseBytes: a.bswap(rax); break;
        case Opcode::AddImm32: case Opcode::Add32:
        case Opcode::AddImm64: case Opcode::Add64: a.add(rax, rcx); break;
        case Opcode::Sub32: case Opcode::Sub64: a.sub(rax, rcx); break;
        case Opcode::NegAddImm32: case Opcode::NegAddImm64: a.neg(rax); a.add(rax, rcx); break;
        case Opcode::MulImm32: case Opcode::Mul32:
        case Opcode::MulImm64: case Opcode::Mul64: a.imul(rax, rcx); break;
        case Opcode::AndImm: case Opcode::And: a.and_(rax, rcx); break;
        case Opcode::XorImm: case Opcode::Xor: a.xor_(rax, rcx); break;
        case Opcode::OrImm: case Opcode::Or: a.or_(rax, rcx); break;
        case Opcode::AndInv: a.not_(rcx); a.and_(rax, rcx); break;
        case Opcode::OrInv: a.not_(rcx); a.or_(rax, rcx); break;
        case Opcode::Xnor: a.xor_(rax, rcx); a.not_(rax); break;
        case Opcode::SetLtUImm: case Opcode::SetLtU: a.cmp(rax, rcx); a.setb(al); a.movzx(eax, al); break;
        case Opcode::SetLtSImm: case Opcode::SetLtS: a.cmp(rax, rcx); a.setl(al); a.movzx(eax, al); break;
        case Opcode::SetGtUImm: a.cmp(rax, rcx); a.seta(al); a.movzx(eax, al); break;
        case Opcode::SetGtSImm: a.cmp(rax, rcx); a.setg(al); a.movzx(eax, al); break;
        case Opcode::ShloLImm32: case Opcode::ShloL32: a.shl(eax, cl); break;
        case Opcode::ShloRImm32: case Opcode::ShloR32: a.shr(eax, cl); break;
        case Opcode::SharRImm32: case Opcode::SharR32: a.sar(eax, cl); break;
        case Opcode::ShloLImmAlt32: a.xchg(eax, ecx); a.shl(eax, cl); break;
        case Opcode::ShloRImmAlt32: a.xchg(eax, ecx); a.shr(eax, cl); break;
        case Opcode::SharRImmAlt32: a.xchg(eax, ecx); a.sar(eax, cl); break;
        case Opcode::ShloLImm64: case Opcode::ShloL64: a.shl(rax, cl); break;
        case Opcode::ShloRImm64: case Opcode::ShloR64: a.shr(rax, cl); break;
        case Opcode::SharRImm64: case Opcode::SharR64: a.sar(rax, cl); break;
        case Opcode::ShloLImmAlt64: a.xchg(rax, rcx); a.shl(rax, cl); break;
        case Opcode::ShloRImmAlt64: a.xchg(rax, rcx); a.shr(rax, cl); break;
        case Opcode::SharRImmAlt64: a.xchg(rax, rcx); a.sar(rax, cl); break;
        case Opcode::RotL64: a.rol(rax, cl); break;
        case Opcode::RotL32: a.rol(eax, cl); break;
        case Opcode::RotR64Imm: case Opcode::RotR64: a.ror(rax, cl); break;
        case Opcode::RotR32Imm: case Opcode::RotR32: a.ror(eax, cl); break;
        case Opcode::RotR64ImmAlt: a.xchg(rax, rcx); a.ror(rax, cl); break;
        case Opcode::RotR32ImmAlt: a.xchg(eax, ecx); a.ror(eax, cl); break;
        case Opcode::CmovIzImm: case Opcode::CmovNzImm:
        case Opcode::CmovIz: case Opcode::CmovNz: {
            const bool zero = op.opcode == Opcode::CmovIz || op.opcode == Opcode::CmovIzImm;
            if (op.immediate) a.xchg(rax, rcx);
            a.test(rcx, rcx);
            if (zero) a.cmovnz(rax, dest);
            else a.cmovz(rax, dest);
            break;
        }
        case Opcode::DivU32: case Opcode::DivS32: case Opcode::RemU32: case Opcode::RemS32:
        case Opcode::DivU64: case Opcode::DivS64: case Opcode::RemU64: case Opcode::RemS64: {
            const bool narrow = op.opcode <= Opcode::RemS32;
            const bool remainder = op.opcode == Opcode::RemS32 || op.opcode == Opcode::RemU32 ||
                op.opcode == Opcode::RemS64 || op.opcode == Opcode::RemU64;
            const bool isSigned = op.opcode == Opcode::DivS32 || op.opcode == Opcode::DivS64 ||
                op.opcode == Opcode::RemS32 || op.opcode == Opcode::RemS64;
            const auto divisor = narrow ? ecx : rcx;
            auto nonzero = a.new_label();
            auto done = a.new_label();
            a.test(divisor, divisor);
            a.jnz(nonzero);
            if (!remainder) a.mov(rax, -1);
            a.jmp(done);
            a.bind(nonzero);
            if (isSigned) {
                // Negation wraps at INT_MIN. IDIV would trap on INT_MIN / -1.
                auto divide = a.new_label();
                a.cmp(divisor, -1);
                a.jne(divide);
                if (remainder) a.xor_(eax, eax);
                else a.neg(rax);
                a.jmp(done);
                a.bind(divide);
                if (narrow) a.cdq(); else a.cqo();
                a.idiv(divisor);
            } else {
                a.xor_(edx, edx);
                a.div(divisor);
            }
            if (remainder) a.mov(rax, rdx);
            a.bind(done);
            break;
        }
        case Opcode::MulUpperSS: a.imul(rcx); a.mov(rax, rdx); break;
        case Opcode::MulUpperUU: a.mul(rcx); a.mov(rax, rdx); break;
        case Opcode::MulUpperSU:
            a.mov(r8, rax);
            a.sar(r8, 63);
            a.and_(r8, rcx);
            a.mul(rcx);
            a.mov(rax, rdx);
            a.sub(rax, r8);
            break;
        case Opcode::Max: a.cmp(rax, rcx); a.cmovl(rax, rcx); break;
        case Opcode::MaxU: a.cmp(rax, rcx); a.cmovb(rax, rcx); break;
        case Opcode::Min: a.cmp(rax, rcx); a.cmovg(rax, rcx); break;
        case Opcode::MinU: a.cmp(rax, rcx); a.cmova(rax, rcx); break;
        default: return false;
    }
    if (op.signExtendsWord()) a.movsxd(rax, eax);
    a.mov(dest, rax);
    return true;
}

} // namespace JIT
