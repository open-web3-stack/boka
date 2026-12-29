#pragma once

#include "jit_registers.hh"
#include <asmjit/a64.h>

namespace JIT {

inline bool emitRegisters(asmjit::a64::Assembler& a, const RegisterOp& op) {
    using namespace asmjit::a64;
    using PVM::Opcode;
    const auto dest = ptr(x19, op.dest * 8);
    a.ldr(x0, ptr(x19, op.left * 8));
    if (op.immediate) a.mov(x1, op.value);
    else if (!op.unary) a.ldr(x1, ptr(x19, op.right * 8));

    switch (op.opcode) {
        case Opcode::MoveReg: break;
        case Opcode::CountSetBits32:
        case Opcode::CountSetBits64:
            if (op.opcode == Opcode::CountSetBits32) a.mov(w0, w0);
            a.fmov(d0, x0);
            a.cnt(v0.b8(), v0.b8());
            a.addv(b0, v0.b8());
            a.umov(w0, v0.b(0));
            break;
        case Opcode::LeadingZeroBits64: a.clz(x0, x0); break;
        case Opcode::LeadingZeroBits32: a.clz(w0, w0); break;
        case Opcode::TrailingZeroBits64: a.rbit(x0, x0); a.clz(x0, x0); break;
        case Opcode::TrailingZeroBits32: a.rbit(w0, w0); a.clz(w0, w0); break;
        case Opcode::SignExtend8: a.sxtb(x0, w0); break;
        case Opcode::SignExtend16: a.sxth(x0, w0); break;
        case Opcode::ZeroExtend16: a.uxth(w0, w0); break;
        case Opcode::ReverseBytes: a.rev(x0, x0); break;
        case Opcode::AddImm32: case Opcode::Add32:
        case Opcode::AddImm64: case Opcode::Add64: a.add(x0, x0, x1); break;
        case Opcode::Sub32: case Opcode::Sub64: a.sub(x0, x0, x1); break;
        case Opcode::NegAddImm32: case Opcode::NegAddImm64: a.sub(x0, x1, x0); break;
        case Opcode::MulImm32: case Opcode::Mul32:
        case Opcode::MulImm64: case Opcode::Mul64: a.mul(x0, x0, x1); break;
        case Opcode::AndImm: case Opcode::And: a.and_(x0, x0, x1); break;
        case Opcode::XorImm: case Opcode::Xor: a.eor(x0, x0, x1); break;
        case Opcode::OrImm: case Opcode::Or: a.orr(x0, x0, x1); break;
        case Opcode::AndInv: a.bic(x0, x0, x1); break;
        case Opcode::OrInv: a.orn(x0, x0, x1); break;
        case Opcode::Xnor: a.eon(x0, x0, x1); break;
        case Opcode::SetLtUImm: case Opcode::SetLtU: a.cmp(x0, x1); a.cset(x0, CondCode::kLO); break;
        case Opcode::SetLtSImm: case Opcode::SetLtS: a.cmp(x0, x1); a.cset(x0, CondCode::kLT); break;
        case Opcode::SetGtUImm: a.cmp(x0, x1); a.cset(x0, CondCode::kHI); break;
        case Opcode::SetGtSImm: a.cmp(x0, x1); a.cset(x0, CondCode::kGT); break;
        case Opcode::ShloLImm32: case Opcode::ShloL32: a.lslv(w0, w0, w1); break;
        case Opcode::ShloRImm32: case Opcode::ShloR32: a.lsrv(w0, w0, w1); break;
        case Opcode::SharRImm32: case Opcode::SharR32: a.asrv(w0, w0, w1); break;
        case Opcode::ShloLImmAlt32: a.lslv(w0, w1, w0); break;
        case Opcode::ShloRImmAlt32: a.lsrv(w0, w1, w0); break;
        case Opcode::SharRImmAlt32: a.asrv(w0, w1, w0); break;
        case Opcode::ShloLImm64: case Opcode::ShloL64: a.lslv(x0, x0, x1); break;
        case Opcode::ShloRImm64: case Opcode::ShloR64: a.lsrv(x0, x0, x1); break;
        case Opcode::SharRImm64: case Opcode::SharR64: a.asrv(x0, x0, x1); break;
        case Opcode::ShloLImmAlt64: a.lslv(x0, x1, x0); break;
        case Opcode::ShloRImmAlt64: a.lsrv(x0, x1, x0); break;
        case Opcode::SharRImmAlt64: a.asrv(x0, x1, x0); break;
        case Opcode::RotL64: a.neg(x1, x1); a.rorv(x0, x0, x1); break;
        case Opcode::RotL32: a.neg(w1, w1); a.rorv(w0, w0, w1); break;
        case Opcode::RotR64Imm: case Opcode::RotR64: a.rorv(x0, x0, x1); break;
        case Opcode::RotR32Imm: case Opcode::RotR32: a.rorv(w0, w0, w1); break;
        case Opcode::RotR64ImmAlt: a.rorv(x0, x1, x0); break;
        case Opcode::RotR32ImmAlt: a.rorv(w0, w1, w0); break;
        case Opcode::CmovIzImm: case Opcode::CmovNzImm:
        case Opcode::CmovIz: case Opcode::CmovNz: {
            const bool zero = op.opcode == Opcode::CmovIz || op.opcode == Opcode::CmovIzImm;
            a.ldr(x2, dest);
            a.cmp(op.immediate ? x0 : x1, 0);
            a.csel(x0, op.immediate ? x1 : x0, x2, zero ? CondCode::kEQ : CondCode::kNE);
            break;
        }
        case Opcode::DivU32: case Opcode::DivS32: case Opcode::RemU32: case Opcode::RemS32:
        case Opcode::DivU64: case Opcode::DivS64: case Opcode::RemU64: case Opcode::RemS64: {
            const bool narrow = op.opcode <= Opcode::RemS32;
            const auto lhs = narrow ? w0 : x0;
            const auto rhs = narrow ? w1 : x1;
            const auto quotient = narrow ? w2 : x2;
            if (op.opcode == Opcode::DivS32 || op.opcode == Opcode::DivS64 ||
                op.opcode == Opcode::RemS32 || op.opcode == Opcode::RemS64) a.sdiv(quotient, lhs, rhs);
            else a.udiv(quotient, lhs, rhs);
            // ARM division by zero yields zero, so msub already gives the dividend.
            if (op.opcode == Opcode::RemS32 || op.opcode == Opcode::RemU32 ||
                op.opcode == Opcode::RemS64 || op.opcode == Opcode::RemU64) a.msub(lhs, quotient, rhs, lhs);
            else {
                a.cmp(rhs, 0);
                a.csinv(lhs, quotient, narrow ? wzr : xzr, CondCode::kNE);
            }
            break;
        }
        case Opcode::MulUpperSS: a.smulh(x0, x0, x1); break;
        case Opcode::MulUpperUU: a.umulh(x0, x0, x1); break;
        case Opcode::MulUpperSU:
            a.umulh(x2, x0, x1);
            a.asr(x0, x0, 63);
            a.and_(x0, x0, x1);
            a.sub(x0, x2, x0);
            break;
        case Opcode::Max: a.cmp(x0, x1); a.csel(x0, x0, x1, CondCode::kGT); break;
        case Opcode::MaxU: a.cmp(x0, x1); a.csel(x0, x0, x1, CondCode::kHI); break;
        case Opcode::Min: a.cmp(x0, x1); a.csel(x0, x0, x1, CondCode::kLT); break;
        case Opcode::MinU: a.cmp(x0, x1); a.csel(x0, x0, x1, CondCode::kLO); break;
        default: return false;
    }
    if (op.signExtendsWord()) a.sxtw(x0, w0);
    a.str(x0, dest);
    return true;
}

} // namespace JIT
