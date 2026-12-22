//! Portable fixed-lane SIMD (`Simd T N`), target-width auto-splitting legalization,
//! and strip-mined loop lowering to Cranelift IR (`aarch64` NEON & `x86_64` SSE/AVX).

use crate::lower::{FnLower, TKY_TAG_BOOL, TKY_TAG_F32, TKY_TAG_F64, TKY_TAG_INT, TKY_TAG_UINT};
use crate::wire::{
    LocalId, WireSimdBinaryOp, WireSimdBufKind, WireSimdCmpOp, WireSimdConvertOp, WireSimdElem,
    WireSimdReduceOp, WireSimdShiftOp, WireSimdTestOp, WireSimdTy, WireSimdUnaryOp, WireStmt,
};
use cranelift_codegen::ir::condcodes::{FloatCC, IntCC};
use cranelift_codegen::ir::{
    types, ConstantData, Endianness, FuncRef, InstBuilder, MachMemFlags, StackSlotData,
    StackSlotKind, Type, Value,
};
use cranelift_frontend::FunctionBuilder;

fn vec_bitcast_flags() -> MachMemFlags {
    MachMemFlags::new().with_endianness(Endianness::Little)
}

pub(crate) fn bitcast_vec(builder: &mut FunctionBuilder<'_>, val: Value, target_ty: Type) -> Value {
    let cur_ty = builder.func.dfg.value_type(val);
    if cur_ty == target_ty {
        val
    } else {
        builder.ins().bitcast(target_ty, vec_bitcast_flags(), val)
    }
}

pub(crate) fn zero_i8x16(builder: &mut FunctionBuilder<'_>) -> Value {
    let z8 = builder.ins().iconst(types::I8, 0);
    builder.ins().splat(types::I8X16, z8)
}

pub(crate) fn zero_chunks(builder: &mut FunctionBuilder<'_>, ty: WireSimdTy) -> Vec<Value> {
    let z = zero_i8x16(builder);
    vec![z; ty.chunk_count()]
}

fn int_min_max_signed(elem: WireSimdElem) -> (i64, i64) {
    match elem {
        WireSimdElem::I8 => (i64::from(i8::MIN), i64::from(i8::MAX)),
        WireSimdElem::I16 => (i64::from(i16::MIN), i64::from(i16::MAX)),
        WireSimdElem::I32 => (i64::from(i32::MIN), i64::from(i32::MAX)),
        WireSimdElem::I64 => (i64::MIN, i64::MAX),
        _ => (0, 0),
    }
}

pub(crate) fn elem_tky_tag(elem: WireSimdElem) -> i64 {
    match elem {
        WireSimdElem::I8 | WireSimdElem::I16 | WireSimdElem::I32 | WireSimdElem::I64 => TKY_TAG_INT,
        WireSimdElem::U8 | WireSimdElem::U16 | WireSimdElem::U32 | WireSimdElem::U64 => {
            TKY_TAG_UINT
        }
        WireSimdElem::F32 => TKY_TAG_F32,
        WireSimdElem::F64 => TKY_TAG_F64,
    }
}

pub(crate) fn scalar_i64_to_lane(
    builder: &mut FunctionBuilder<'_>,
    elem: WireSimdElem,
    val_i64: Value,
) -> Value {
    match elem {
        WireSimdElem::I8 | WireSimdElem::U8 => builder.ins().ireduce(types::I8, val_i64),
        WireSimdElem::I16 | WireSimdElem::U16 => builder.ins().ireduce(types::I16, val_i64),
        WireSimdElem::I32 | WireSimdElem::U32 => builder.ins().ireduce(types::I32, val_i64),
        WireSimdElem::I64 | WireSimdElem::U64 => val_i64,
        WireSimdElem::F32 => {
            let bits32 = builder.ins().ireduce(types::I32, val_i64);
            builder
                .ins()
                .bitcast(types::F32, MachMemFlags::new(), bits32)
        }
        WireSimdElem::F64 => builder
            .ins()
            .bitcast(types::F64, MachMemFlags::new(), val_i64),
    }
}

pub(crate) fn lane_to_scalar_i64(
    builder: &mut FunctionBuilder<'_>,
    elem: WireSimdElem,
    lane_val: Value,
) -> Value {
    match elem {
        WireSimdElem::I8 | WireSimdElem::I16 | WireSimdElem::I32 => {
            builder.ins().sextend(types::I64, lane_val)
        }
        WireSimdElem::U8 | WireSimdElem::U16 | WireSimdElem::U32 => {
            builder.ins().uextend(types::I64, lane_val)
        }
        WireSimdElem::I64 | WireSimdElem::U64 => lane_val,
        WireSimdElem::F32 => {
            let bits32 = builder
                .ins()
                .bitcast(types::I32, MachMemFlags::new(), lane_val);
            builder.ins().uextend(types::I64, bits32)
        }
        WireSimdElem::F64 => builder
            .ins()
            .bitcast(types::I64, MachMemFlags::new(), lane_val),
    }
}

pub(crate) fn lane_to_elem_scalar(
    builder: &mut FunctionBuilder<'_>,
    elem: WireSimdElem,
    val: Value,
) -> Value {
    let cur = builder.func.dfg.value_type(val);
    let want = elem.cl_scalar_ty();
    if cur == want {
        return val;
    }
    if elem.is_float() {
        if elem == WireSimdElem::F32 {
            let b32 = if cur == types::I64 {
                builder.ins().ireduce(types::I32, val)
            } else {
                val
            };
            builder.ins().bitcast(types::F32, MachMemFlags::new(), b32)
        } else {
            builder.ins().bitcast(types::F64, MachMemFlags::new(), val)
        }
    } else if cur == types::F32 {
        let b32 = builder.ins().bitcast(types::I32, MachMemFlags::new(), val);
        match want {
            types::I8 | types::I16 => builder.ins().ireduce(want, b32),
            types::I32 => b32,
            _ => builder.ins().uextend(types::I64, b32),
        }
    } else if cur == types::F64 {
        let b64 = builder.ins().bitcast(types::I64, MachMemFlags::new(), val);
        if want == types::I64 {
            b64
        } else {
            builder.ins().ireduce(want, b64)
        }
    } else if want.bits() < cur.bits() {
        builder.ins().ireduce(want, val)
    } else if elem.is_signed() {
        builder.ins().sextend(want, val)
    } else {
        builder.ins().uextend(want, val)
    }
}

pub(crate) fn store_chunks_to_mem(
    builder: &mut FunctionBuilder<'_>,
    ty: WireSimdTy,
    chunks: &[Value],
    addr: Value,
    aligned: bool,
) {
    let tb = ty.total_bytes();
    let flags = if aligned && tb >= 16 {
        MachMemFlags::trusted()
    } else {
        MachMemFlags::new().with_notrap()
    };
    if tb < 16 {
        let c0 = chunks[0];
        match tb {
            1 => {
                let v = builder.ins().extractlane(c0, 0);
                builder.ins().store(flags, v, addr, 0);
            }
            2 => {
                let w = bitcast_vec(builder, c0, types::I16X8);
                let v = builder.ins().extractlane(w, 0);
                builder.ins().store(flags, v, addr, 0);
            }
            4 => {
                let w = bitcast_vec(builder, c0, types::I32X4);
                let v = builder.ins().extractlane(w, 0);
                builder.ins().store(flags, v, addr, 0);
            }
            8 => {
                let w = bitcast_vec(builder, c0, types::I64X2);
                let v = builder.ins().extractlane(w, 0);
                builder.ins().store(flags, v, addr, 0);
            }
            _ => {
                for b in 0..tb {
                    let v = builder.ins().extractlane(c0, b as u8);
                    builder.ins().store(flags, v, addr, i32::from(b));
                }
            }
        }
        return;
    }
    for (ci, &cv) in chunks.iter().enumerate() {
        let raw = bitcast_vec(builder, cv, types::I8X16);
        builder.ins().store(flags, raw, addr, (ci as i32) * 16);
    }
}

pub(crate) fn load_chunks_from_mem(
    builder: &mut FunctionBuilder<'_>,
    ty: WireSimdTy,
    addr: Value,
    aligned: bool,
) -> Vec<Value> {
    let tb = ty.total_bytes();
    let flags = if aligned && tb >= 16 {
        MachMemFlags::trusted()
    } else {
        MachMemFlags::new().with_notrap()
    };
    if tb < 16 {
        let z = zero_i8x16(builder);
        let c0 = match tb {
            1 => {
                let v = builder.ins().load(types::I8, flags, addr, 0);
                builder.ins().insertlane(z, v, 0)
            }
            2 => {
                let v = builder.ins().load(types::I16, flags, addr, 0);
                let zw = bitcast_vec(builder, z, types::I16X8);
                let rw = builder.ins().insertlane(zw, v, 0);
                bitcast_vec(builder, rw, types::I8X16)
            }
            4 => {
                let v = builder.ins().load(types::I32, flags, addr, 0);
                let zw = bitcast_vec(builder, z, types::I32X4);
                let rw = builder.ins().insertlane(zw, v, 0);
                bitcast_vec(builder, rw, types::I8X16)
            }
            8 => {
                let v = builder.ins().load(types::I64, flags, addr, 0);
                let zw = bitcast_vec(builder, z, types::I64X2);
                let rw = builder.ins().insertlane(zw, v, 0);
                bitcast_vec(builder, rw, types::I8X16)
            }
            _ => {
                let mut acc = z;
                for b in 0..tb {
                    let v = builder.ins().load(types::I8, flags, addr, i32::from(b));
                    acc = builder.ins().insertlane(acc, v, b as u8);
                }
                acc
            }
        };
        return vec![c0];
    }
    let k = ty.chunk_count();
    let mut out = Vec::with_capacity(k);
    for ci in 0..k {
        let raw = builder
            .ins()
            .load(types::I8X16, flags, addr, (ci as i32) * 16);
        out.push(raw);
    }
    out
}

pub(crate) fn spill_chunks_to_slot(
    builder: &mut FunctionBuilder<'_>,
    ptr_ty: Type,
    ty: WireSimdTy,
    chunks: &[Value],
) -> Value {
    let slot_bytes = u32::from(ty.total_bytes()).max(16).next_multiple_of(16);
    let slot = builder.create_sized_stack_slot(StackSlotData::new(
        StackSlotKind::ExplicitSlot,
        slot_bytes,
        4,
    ));
    let addr = builder.ins().stack_addr(ptr_ty, slot, 0);
    let z = builder.ins().iconst(types::I64, 0);
    if ty.total_bytes() < 16 {
        builder.ins().store(MachMemFlags::trusted(), z, addr, 0);
        builder.ins().store(MachMemFlags::trusted(), z, addr, 8);
    }
    store_chunks_to_mem(builder, ty, chunks, addr, false);
    addr
}

pub(crate) fn alloc_temp_simd_slot(
    builder: &mut FunctionBuilder<'_>,
    ptr_ty: Type,
    ty: WireSimdTy,
) -> Value {
    let slot_bytes = u32::from(ty.total_bytes()).max(16).next_multiple_of(16);
    let slot = builder.create_sized_stack_slot(StackSlotData::new(
        StackSlotKind::ExplicitSlot,
        slot_bytes,
        4,
    ));
    let addr = builder.ins().stack_addr(ptr_ty, slot, 0);
    let z = builder.ins().iconst(types::I64, 0);
    let mut off = 0i32;
    while (off as u32) < slot_bytes {
        builder.ins().store(MachMemFlags::trusted(), z, addr, off);
        builder
            .ins()
            .store(MachMemFlags::trusted(), z, addr, off + 8);
        off += 16;
    }
    addr
}

fn lower_chunk_mul_i8x16(
    builder: &mut FunctionBuilder<'_>,
    is_aarch64: bool,
    lhs: Value,
    rhs: Value,
) -> Value {
    if is_aarch64 {
        return builder.ins().imul(lhs, rhs);
    }
    // Safe x86_64 lowering: widen to i16x8, multiply, repack even bytes.
    let a_lo = builder.ins().uwiden_low(lhs);
    let b_lo = builder.ins().uwiden_low(rhs);
    let p_lo = builder.ins().imul(a_lo, b_lo);
    let a_hi = builder.ins().uwiden_high(lhs);
    let b_hi = builder.ins().uwiden_high(rhs);
    let p_hi = builder.ins().imul(a_hi, b_hi);
    let p_lo_b = bitcast_vec(builder, p_lo, types::I8X16);
    let p_hi_b = bitcast_vec(builder, p_hi, types::I8X16);
    let mask_bytes: [u8; 16] = [0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30];
    let imm = builder
        .func
        .dfg
        .immediates
        .push(ConstantData::from(mask_bytes.as_slice()));
    builder.ins().shuffle(p_lo_b, p_hi_b, imm)
}

fn lower_chunk_sat_32_64(
    builder: &mut FunctionBuilder<'_>,
    is_aarch64: bool,
    elem: WireSimdElem,
    op: WireSimdBinaryOp,
    lhs: Value,
    rhs: Value,
) -> Value {
    if is_aarch64 {
        return match (op, elem.is_signed()) {
            (WireSimdBinaryOp::AddSat, true) => builder.ins().sadd_sat(lhs, rhs),
            (WireSimdBinaryOp::AddSat, false) => builder.ins().uadd_sat(lhs, rhs),
            (WireSimdBinaryOp::SubSat, true) => builder.ins().ssub_sat(lhs, rhs),
            (WireSimdBinaryOp::SubSat, false) => builder.ins().usub_sat(lhs, rhs),
            _ => unreachable!(),
        };
    }
    let vty = elem.cl_chunk_ty();
    let scalar_ty = elem.cl_scalar_ty();
    let zero_s = builder.ins().iconst(scalar_ty, 0);
    let zero_v = builder.ins().splat(vty, zero_s);
    let is_add = matches!(op, WireSimdBinaryOp::AddSat);

    if elem.is_signed() {
        let (min_c, max_c) = int_min_max_signed(elem);
        let min_s = builder.ins().iconst(scalar_ty, min_c);
        let max_s = builder.ins().iconst(scalar_ty, max_c);
        let min_v = builder.ins().splat(vty, min_s);
        let max_v = builder.ins().splat(vty, max_s);

        let res_raw = if is_add {
            builder.ins().iadd(lhs, rhs)
        } else {
            builder.ins().isub(lhs, rhs)
        };
        let xor_ab = builder.ins().bxor(lhs, rhs);
        let sign_cond = if is_add {
            builder
                .ins()
                .icmp(IntCC::SignedGreaterThanOrEqual, xor_ab, zero_v)
        } else {
            builder.ins().icmp(IntCC::SignedLessThan, xor_ab, zero_v)
        };
        let xor_ar = builder.ins().bxor(lhs, res_raw);
        let flipped = builder.ins().icmp(IntCC::SignedLessThan, xor_ar, zero_v);
        let overflow = builder.ins().band(sign_cond, flipped);
        let lhs_neg = builder.ins().icmp(IntCC::SignedLessThan, lhs, zero_v);
        let sat_val = builder.ins().bitselect(lhs_neg, min_v, max_v);
        builder.ins().bitselect(overflow, sat_val, res_raw)
    } else if is_add {
        let ones_s = builder.ins().iconst(scalar_ty, -1);
        let ones_v = builder.ins().splat(vty, ones_s);
        let sum = builder.ins().iadd(lhs, rhs);
        let overflow = builder.ins().icmp(IntCC::UnsignedLessThan, sum, lhs);
        builder.ins().bitselect(overflow, ones_v, sum)
    } else {
        let diff = builder.ins().isub(lhs, rhs);
        let underflow = builder.ins().icmp(IntCC::UnsignedLessThan, lhs, rhs);
        builder.ins().bitselect(underflow, zero_v, diff)
    }
}

fn lower_chunk_int_div(
    builder: &mut FunctionBuilder<'_>,
    elem: WireSimdElem,
    active_lanes: u16,
    lhs: Value,
    rhs: Value,
) -> Value {
    let vty = elem.cl_chunk_ty();
    let sty = elem.cl_scalar_ty();
    let zero_s = builder.ins().iconst(sty, 0);
    let one_s = builder.ins().iconst(sty, 1);
    let (min_c, _) = int_min_max_signed(elem);
    let min_v = builder.ins().iconst(sty, min_c);
    let mut out = builder.ins().splat(vty, zero_s);
    for lane in 0..(active_lanes as u8) {
        let a = builder.ins().extractlane(lhs, lane);
        let b = builder.ins().extractlane(rhs, lane);
        let b_zero = builder.ins().icmp_imm_s(IntCC::Equal, b, 0);
        let safe_b = builder.ins().select(b_zero, one_s, b);
        let q = if elem.is_signed() {
            let a_min = builder.ins().icmp_imm_s(IntCC::Equal, a, min_c);
            let b_neg1 = builder.ins().icmp_imm_s(IntCC::Equal, safe_b, -1);
            let is_ov = builder.ins().band(a_min, b_neg1);
            let ov_b = builder.ins().select(is_ov, one_s, safe_b);
            let raw_q = builder.ins().sdiv(a, ov_b);
            builder.ins().select(is_ov, min_v, raw_q)
        } else {
            builder.ins().udiv(a, safe_b)
        };
        let final_q = builder.ins().select(b_zero, zero_s, q);
        out = builder.ins().insertlane(out, final_q, lane);
    }
    out
}

pub(crate) fn lower_multi_splat(
    builder: &mut FunctionBuilder<'_>,
    ty: WireSimdTy,
    lane_val: Value,
) -> Vec<Value> {
    let elem_vty = ty.elem.cl_chunk_ty();
    let scalar = lane_to_elem_scalar(builder, ty.elem, lane_val);
    let v = builder.ins().splat(elem_vty, scalar);
    let raw = bitcast_vec(builder, v, types::I8X16);
    vec![raw; ty.chunk_count()]
}

pub(crate) fn lower_multi_unary(
    builder: &mut FunctionBuilder<'_>,
    ty: WireSimdTy,
    unop: WireSimdUnaryOp,
    src_chunks: &[Value],
) -> Result<Vec<Value>, String> {
    let vty = ty.elem.cl_chunk_ty();
    let mut out = Vec::with_capacity(src_chunks.len());
    for &raw in src_chunks {
        let v = bitcast_vec(builder, raw, vty);
        let res = match unop {
            WireSimdUnaryOp::Neg => {
                if ty.is_float() {
                    builder.ins().fneg(v)
                } else {
                    builder.ins().ineg(v)
                }
            }
            WireSimdUnaryOp::Abs => {
                if ty.is_float() {
                    builder.ins().fabs(v)
                } else if ty.is_signed() {
                    builder.ins().iabs(v)
                } else {
                    v
                }
            }
            WireSimdUnaryOp::Sqrt => {
                if !ty.is_float() {
                    return Err("Sqrt requires F32 or F64 SIMD type".to_string());
                }
                builder.ins().sqrt(v)
            }
            WireSimdUnaryOp::Not => {
                let b = bitcast_vec(builder, v, types::I8X16);
                builder.ins().bnot(b)
            }
        };
        out.push(bitcast_vec(builder, res, types::I8X16));
    }
    Ok(out)
}

pub(crate) fn lower_multi_binary(
    builder: &mut FunctionBuilder<'_>,
    ptr_ty: Type,
    is_aarch64: bool,
    ty: WireSimdTy,
    op: WireSimdBinaryOp,
    lhs_chunks: &[Value],
    rhs_chunks: &[Value],
) -> Result<Vec<Value>, String> {
    let vty = ty.elem.cl_chunk_ty();
    let active_lanes = ty.chunk_lanes();
    let mut out = Vec::with_capacity(lhs_chunks.len());
    for (&lr, &rr) in lhs_chunks.iter().zip(rhs_chunks.iter()) {
        let lhs = bitcast_vec(builder, lr, vty);
        let rhs = bitcast_vec(builder, rr, vty);
        let res = match op {
            WireSimdBinaryOp::Add => {
                if ty.is_float() {
                    builder.ins().fadd(lhs, rhs)
                } else {
                    builder.ins().iadd(lhs, rhs)
                }
            }
            WireSimdBinaryOp::Sub => {
                if ty.is_float() {
                    builder.ins().fsub(lhs, rhs)
                } else {
                    builder.ins().isub(lhs, rhs)
                }
            }
            WireSimdBinaryOp::Mul => {
                if ty.is_float() {
                    builder.ins().fmul(lhs, rhs)
                } else if matches!(ty.elem, WireSimdElem::I8 | WireSimdElem::U8) {
                    lower_chunk_mul_i8x16(builder, is_aarch64, lhs, rhs)
                } else {
                    builder.ins().imul(lhs, rhs)
                }
            }
            WireSimdBinaryOp::Div => {
                if ty.is_float() {
                    builder.ins().fdiv(lhs, rhs)
                } else {
                    lower_chunk_int_div(builder, ty.elem, active_lanes, lhs, rhs)
                }
            }
            WireSimdBinaryOp::AddSat => match ty.elem {
                WireSimdElem::I8 | WireSimdElem::I16 => builder.ins().sadd_sat(lhs, rhs),
                WireSimdElem::U8 | WireSimdElem::U16 => builder.ins().uadd_sat(lhs, rhs),
                WireSimdElem::I32 | WireSimdElem::U32 | WireSimdElem::I64 | WireSimdElem::U64 => {
                    lower_chunk_sat_32_64(builder, is_aarch64, ty.elem, op, lhs, rhs)
                }
                WireSimdElem::F32 | WireSimdElem::F64 => {
                    return Err("AddSat is not valid for float SIMD types".to_string());
                }
            },
            WireSimdBinaryOp::SubSat => match ty.elem {
                WireSimdElem::I8 | WireSimdElem::I16 => builder.ins().ssub_sat(lhs, rhs),
                WireSimdElem::U8 | WireSimdElem::U16 => builder.ins().usub_sat(lhs, rhs),
                WireSimdElem::I32 | WireSimdElem::U32 | WireSimdElem::I64 | WireSimdElem::U64 => {
                    lower_chunk_sat_32_64(builder, is_aarch64, ty.elem, op, lhs, rhs)
                }
                WireSimdElem::F32 | WireSimdElem::F64 => {
                    return Err("SubSat is not valid for float SIMD types".to_string());
                }
            },
            WireSimdBinaryOp::Min => {
                if ty.is_float() {
                    builder.ins().fmin(lhs, rhs)
                } else if ty.is_signed() {
                    builder.ins().smin(lhs, rhs)
                } else {
                    builder.ins().umin(lhs, rhs)
                }
            }
            WireSimdBinaryOp::Max => {
                if ty.is_float() {
                    builder.ins().fmax(lhs, rhs)
                } else if ty.is_signed() {
                    builder.ins().smax(lhs, rhs)
                } else {
                    builder.ins().umax(lhs, rhs)
                }
            }
            WireSimdBinaryOp::And => {
                let a = bitcast_vec(builder, lhs, types::I8X16);
                let b = bitcast_vec(builder, rhs, types::I8X16);
                builder.ins().band(a, b)
            }
            WireSimdBinaryOp::Or => {
                let a = bitcast_vec(builder, lhs, types::I8X16);
                let b = bitcast_vec(builder, rhs, types::I8X16);
                builder.ins().bor(a, b)
            }
            WireSimdBinaryOp::Xor => {
                let a = bitcast_vec(builder, lhs, types::I8X16);
                let b = bitcast_vec(builder, rhs, types::I8X16);
                builder.ins().bxor(a, b)
            }
            WireSimdBinaryOp::Swizzle => {
                if !matches!(ty.elem, WireSimdElem::I8 | WireSimdElem::U8) {
                    return Err("Swizzle requires I8 or U8 SIMD type".to_string());
                }
                if ty.lanes == 16 {
                    builder.ins().swizzle(lr, rr)
                } else {
                    return lower_multi_swizzle_general(
                        builder, ptr_ty, ty, lhs_chunks, rhs_chunks,
                    );
                }
            }
        };
        out.push(bitcast_vec(builder, res, types::I8X16));
    }
    Ok(out)
}

fn lower_multi_swizzle_general(
    builder: &mut FunctionBuilder<'_>,
    ptr_ty: Type,
    ty: WireSimdTy,
    lhs_chunks: &[Value],
    rhs_chunks: &[Value],
) -> Result<Vec<Value>, String> {
    let a_addr = spill_chunks_to_slot(builder, ptr_ty, ty, lhs_chunks);
    let b_addr = spill_chunks_to_slot(builder, ptr_ty, ty, rhs_chunks);
    let r_addr = alloc_temp_simd_slot(builder, ptr_ty, ty);
    let zero8 = builder.ins().iconst(types::I8, 0);
    let lanes = i64::from(ty.lanes);
    for k in 0..ty.lanes {
        let idx = builder.ins().load(
            types::I8,
            MachMemFlags::new().with_notrap(),
            b_addr,
            i32::from(k),
        );
        let idx64 = builder.ins().uextend(types::I64, idx);
        let inb = builder
            .ins()
            .icmp_imm_s(IntCC::UnsignedLessThan, idx64, lanes);
        let z64 = builder.ins().iconst(types::I64, 0);
        let safe_idx = builder.ins().select(inb, idx64, z64);
        let src_p = builder.ins().iadd(a_addr, safe_idx);
        let loaded = builder
            .ins()
            .load(types::I8, MachMemFlags::new().with_notrap(), src_p, 0);
        let val = builder.ins().select(inb, loaded, zero8);
        builder
            .ins()
            .store(MachMemFlags::new().with_notrap(), val, r_addr, i32::from(k));
    }
    Ok(load_chunks_from_mem(builder, ty, r_addr, false))
}

pub(crate) fn lower_multi_fma(
    builder: &mut FunctionBuilder<'_>,
    is_aarch64: bool,
    ty: WireSimdTy,
    a_chunks: &[Value],
    b_chunks: &[Value],
    c_chunks: &[Value],
) -> Result<Vec<Value>, String> {
    if !ty.is_float() {
        return Err("SimdFma requires F32 or F64 SIMD type".to_string());
    }
    let vty = ty.elem.cl_chunk_ty();
    let mut out = Vec::with_capacity(a_chunks.len());
    for i in 0..a_chunks.len() {
        let av = bitcast_vec(builder, a_chunks[i], vty);
        let bv = bitcast_vec(builder, b_chunks[i], vty);
        let cv = bitcast_vec(builder, c_chunks[i], vty);
        let rv = if is_aarch64 {
            builder.ins().fma(av, bv, cv)
        } else {
            let prod = builder.ins().fmul(av, bv);
            builder.ins().fadd(prod, cv)
        };
        out.push(bitcast_vec(builder, rv, types::I8X16));
    }
    Ok(out)
}

pub(crate) fn lower_multi_shift(
    builder: &mut FunctionBuilder<'_>,
    ty: WireSimdTy,
    shiftop: WireSimdShiftOp,
    chunks: &[Value],
    amt_i32: Value,
) -> Result<Vec<Value>, String> {
    if ty.is_float() {
        return Err("SimdShift is not valid for float SIMD types".to_string());
    }
    let vty = ty.elem.cl_chunk_ty();
    let mut out = Vec::with_capacity(chunks.len());
    for &raw in chunks {
        let v = bitcast_vec(builder, raw, vty);
        let res = match shiftop {
            WireSimdShiftOp::Shl => builder.ins().ishl(v, amt_i32),
            WireSimdShiftOp::Sshr => builder.ins().sshr(v, amt_i32),
            WireSimdShiftOp::Ushr => builder.ins().ushr(v, amt_i32),
        };
        out.push(bitcast_vec(builder, res, types::I8X16));
    }
    Ok(out)
}

pub(crate) fn lower_multi_bitselect(
    builder: &mut FunctionBuilder<'_>,
    mask_chunks: &[Value],
    on_true_chunks: &[Value],
    on_false_chunks: &[Value],
) -> Vec<Value> {
    let mut out = Vec::with_capacity(mask_chunks.len());
    for i in 0..mask_chunks.len() {
        let r = builder
            .ins()
            .bitselect(mask_chunks[i], on_true_chunks[i], on_false_chunks[i]);
        out.push(r);
    }
    out
}

pub(crate) fn lower_multi_cmp(
    builder: &mut FunctionBuilder<'_>,
    ty: WireSimdTy,
    cmpop: WireSimdCmpOp,
    lhs_chunks: &[Value],
    rhs_chunks: &[Value],
) -> Vec<Value> {
    let vty = ty.elem.cl_chunk_ty();
    let mut out = Vec::with_capacity(lhs_chunks.len());
    for (&lr, &rr) in lhs_chunks.iter().zip(rhs_chunks.iter()) {
        let lv = bitcast_vec(builder, lr, vty);
        let rv = bitcast_vec(builder, rr, vty);
        let mask = if ty.is_float() {
            let cc = match cmpop {
                WireSimdCmpOp::Eq => FloatCC::Equal,
                WireSimdCmpOp::Ne => FloatCC::NotEqual,
                WireSimdCmpOp::Lt => FloatCC::LessThan,
                WireSimdCmpOp::Le => FloatCC::LessThanOrEqual,
                WireSimdCmpOp::Gt => FloatCC::GreaterThan,
                WireSimdCmpOp::Ge => FloatCC::GreaterThanOrEqual,
            };
            builder.ins().fcmp(cc, lv, rv)
        } else {
            let signed = ty.is_signed();
            let cc = match cmpop {
                WireSimdCmpOp::Eq => IntCC::Equal,
                WireSimdCmpOp::Ne => IntCC::NotEqual,
                WireSimdCmpOp::Lt if signed => IntCC::SignedLessThan,
                WireSimdCmpOp::Lt => IntCC::UnsignedLessThan,
                WireSimdCmpOp::Le if signed => IntCC::SignedLessThanOrEqual,
                WireSimdCmpOp::Le => IntCC::UnsignedLessThanOrEqual,
                WireSimdCmpOp::Gt if signed => IntCC::SignedGreaterThan,
                WireSimdCmpOp::Gt => IntCC::UnsignedGreaterThan,
                WireSimdCmpOp::Ge if signed => IntCC::SignedGreaterThanOrEqual,
                WireSimdCmpOp::Ge => IntCC::UnsignedGreaterThanOrEqual,
            };
            builder.ins().icmp(cc, lv, rv)
        };
        out.push(bitcast_vec(builder, mask, types::I8X16));
    }
    out
}

pub(crate) fn lower_multi_test(
    builder: &mut FunctionBuilder<'_>,
    ty: WireSimdTy,
    testop: WireSimdTestOp,
    chunks: &[Value],
) -> Value {
    let tb = ty.total_bytes();
    let int_vty = ty.elem.cl_int_chunk_ty();
    let chunk_lanes = ty.chunk_lanes();
    match testop {
        WireSimdTestOp::Bitmask => {
            let mut acc = builder.ins().iconst(types::I64, 0);
            for (ci, &raw) in chunks.iter().enumerate() {
                let iv = bitcast_vec(builder, raw, int_vty);
                let hb32 = builder.ins().vhigh_bits(types::I32, iv);
                let mut hb64 = builder.ins().uextend(types::I64, hb32);
                if chunk_lanes < ty.elem.native128_lanes() {
                    let mask = (1i64 << chunk_lanes) - 1;
                    hb64 = builder.ins().band_imm_s(hb64, mask);
                }
                let shift = (ci as i64) * i64::from(ty.elem.native128_lanes());
                let shifted = if shift == 0 {
                    hb64
                } else {
                    builder.ins().ishl_imm_s(hb64, shift)
                };
                acc = builder.ins().bor(acc, shifted);
            }
            acc
        }
        WireSimdTestOp::AnyTrue => {
            let mut acc = builder.ins().iconst(types::I8, 0);
            for &raw in chunks {
                let masked = if tb < 16 {
                    let mut mb = [0u8; 16];
                    for m in mb.iter_mut().take(usize::from(tb)) {
                        *m = 0xFF;
                    }
                    let c = builder
                        .func
                        .dfg
                        .constants
                        .insert(ConstantData::from(mb.as_slice()));
                    let mv = builder.ins().vconst(types::I8X16, c);
                    builder.ins().band(raw, mv)
                } else {
                    raw
                };
                let b = builder.ins().vany_true(masked);
                acc = builder.ins().bor(acc, b);
            }
            acc
        }
        WireSimdTestOp::AllTrue => {
            let mut acc = builder.ins().iconst(types::I8, 1);
            for &raw in chunks {
                let masked = if tb < 16 {
                    let mut mb = [0xFFu8; 16];
                    for m in mb.iter_mut().take(usize::from(tb)) {
                        *m = 0x00;
                    }
                    let c = builder
                        .func
                        .dfg
                        .constants
                        .insert(ConstantData::from(mb.as_slice()));
                    let mv = builder.ins().vconst(types::I8X16, c);
                    builder.ins().bor(raw, mv)
                } else {
                    raw
                };
                let iv = bitcast_vec(builder, masked, int_vty);
                let b = builder.ins().vall_true(iv);
                acc = builder.ins().band(acc, b);
            }
            acc
        }
    }
}

pub(crate) fn lower_multi_shuffle(
    builder: &mut FunctionBuilder<'_>,
    ptr_ty: Type,
    ty: WireSimdTy,
    a_chunks: &[Value],
    b_chunks: &[Value],
    idx_chunks: &[Value],
) -> Vec<Value> {
    if matches!(ty.elem, WireSimdElem::I8 | WireSimdElem::U8) && ty.lanes == 16 {
        let a = a_chunks[0];
        let b = b_chunks[0];
        let idx = idx_chunks[0];
        let lo = builder.ins().swizzle(a, idx);
        let c16 = builder.ins().iconst(types::I8, 16);
        let v16 = builder.ins().splat(types::I8X16, c16);
        let idx_sub = builder.ins().isub(idx, v16);
        let hi = builder.ins().swizzle(b, idx_sub);
        return vec![builder.ins().bor(lo, hi)];
    }
    let idx_ty = WireSimdTy::new(WireSimdElem::U8, ty.lanes);
    let a_addr = spill_chunks_to_slot(builder, ptr_ty, ty, a_chunks);
    let b_addr = spill_chunks_to_slot(builder, ptr_ty, ty, b_chunks);
    let idx_addr = spill_chunks_to_slot(builder, ptr_ty, idx_ty, idx_chunks);
    let r_addr = alloc_temp_simd_slot(builder, ptr_ty, ty);
    let sty = ty.elem.cl_scalar_ty();
    let ebytes = i64::from(ty.elem_bytes());
    let lanes = i64::from(ty.lanes);
    let two_lanes = lanes * 2;
    let zero_s = if ty.is_float() {
        let zi = builder.ins().iconst(
            if ty.elem == WireSimdElem::F32 {
                types::I32
            } else {
                types::I64
            },
            0,
        );
        builder.ins().bitcast(sty, MachMemFlags::new(), zi)
    } else {
        builder.ins().iconst(sty, 0)
    };
    let flags = MachMemFlags::new().with_notrap();
    for k in 0..ty.lanes {
        let ix8 = builder.ins().load(types::I8, flags, idx_addr, i32::from(k));
        let ix = builder.ins().uextend(types::I64, ix8);
        let in_a = builder.ins().icmp_imm_s(IntCC::UnsignedLessThan, ix, lanes);
        let in_b = builder
            .ins()
            .icmp_imm_s(IntCC::UnsignedLessThan, ix, two_lanes);
        let ix_b = builder.ins().iadd_imm_s(ix, -lanes);
        let z64 = builder.ins().iconst(types::I64, 0);
        let safe_a = builder.ins().select(in_a, ix, z64);
        let safe_b = builder.ins().select(in_b, ix_b, z64);
        let safe_b = builder.ins().select(in_a, z64, safe_b);
        let off_a = builder.ins().imul_imm_s(safe_a, ebytes);
        let off_b = builder.ins().imul_imm_s(safe_b, ebytes);
        let pa = builder.ins().iadd(a_addr, off_a);
        let pb = builder.ins().iadd(b_addr, off_b);
        let va = builder.ins().load(sty, flags, pa, 0);
        let vb = builder.ins().load(sty, flags, pb, 0);
        let pick_b = builder.ins().select(in_b, vb, zero_s);
        let val = builder.ins().select(in_a, va, pick_b);
        builder.ins().store(
            flags,
            val,
            r_addr,
            (i32::from(k)) * (i32::from(ty.elem_bytes())),
        );
    }
    load_chunks_from_mem(builder, ty, r_addr, false)
}

fn lower_chunk_reduce_add_i64(
    builder: &mut FunctionBuilder<'_>,
    elem: WireSimdElem,
    vec: Value,
) -> Value {
    match elem {
        WireSimdElem::I8 => {
            let lo16 = builder.ins().swiden_low(vec);
            let hi16 = builder.ins().swiden_high(vec);
            let s16 = builder.ins().iadd(lo16, hi16);
            let lo32 = builder.ins().swiden_low(s16);
            let hi32 = builder.ins().swiden_high(s16);
            let s32 = builder.ins().iadd(lo32, hi32);
            let lo64 = builder.ins().swiden_low(s32);
            let hi64 = builder.ins().swiden_high(s32);
            let s64 = builder.ins().iadd(lo64, hi64);
            let l0 = builder.ins().extractlane(s64, 0);
            let l1 = builder.ins().extractlane(s64, 1);
            builder.ins().iadd(l0, l1)
        }
        WireSimdElem::U8 => {
            let lo16 = builder.ins().uwiden_low(vec);
            let hi16 = builder.ins().uwiden_high(vec);
            let s16 = builder.ins().iadd(lo16, hi16);
            let lo32 = builder.ins().uwiden_low(s16);
            let hi32 = builder.ins().uwiden_high(s16);
            let s32 = builder.ins().iadd(lo32, hi32);
            let lo64 = builder.ins().uwiden_low(s32);
            let hi64 = builder.ins().uwiden_high(s32);
            let s64 = builder.ins().iadd(lo64, hi64);
            let l0 = builder.ins().extractlane(s64, 0);
            let l1 = builder.ins().extractlane(s64, 1);
            builder.ins().iadd(l0, l1)
        }
        WireSimdElem::I16 => {
            let lo32 = builder.ins().swiden_low(vec);
            let hi32 = builder.ins().swiden_high(vec);
            let s32 = builder.ins().iadd(lo32, hi32);
            let lo64 = builder.ins().swiden_low(s32);
            let hi64 = builder.ins().swiden_high(s32);
            let s64 = builder.ins().iadd(lo64, hi64);
            let l0 = builder.ins().extractlane(s64, 0);
            let l1 = builder.ins().extractlane(s64, 1);
            builder.ins().iadd(l0, l1)
        }
        WireSimdElem::U16 => {
            let lo32 = builder.ins().uwiden_low(vec);
            let hi32 = builder.ins().uwiden_high(vec);
            let s32 = builder.ins().iadd(lo32, hi32);
            let lo64 = builder.ins().uwiden_low(s32);
            let hi64 = builder.ins().uwiden_high(s32);
            let s64 = builder.ins().iadd(lo64, hi64);
            let l0 = builder.ins().extractlane(s64, 0);
            let l1 = builder.ins().extractlane(s64, 1);
            builder.ins().iadd(l0, l1)
        }
        WireSimdElem::I32 => {
            let lo64 = builder.ins().swiden_low(vec);
            let hi64 = builder.ins().swiden_high(vec);
            let s64 = builder.ins().iadd(lo64, hi64);
            let l0 = builder.ins().extractlane(s64, 0);
            let l1 = builder.ins().extractlane(s64, 1);
            builder.ins().iadd(l0, l1)
        }
        WireSimdElem::U32 => {
            let lo64 = builder.ins().uwiden_low(vec);
            let hi64 = builder.ins().uwiden_high(vec);
            let s64 = builder.ins().iadd(lo64, hi64);
            let l0 = builder.ins().extractlane(s64, 0);
            let l1 = builder.ins().extractlane(s64, 1);
            builder.ins().iadd(l0, l1)
        }
        WireSimdElem::I64 | WireSimdElem::U64 => {
            let l0 = builder.ins().extractlane(vec, 0);
            let l1 = builder.ins().extractlane(vec, 1);
            builder.ins().iadd(l0, l1)
        }
        WireSimdElem::F32 => {
            let l0 = builder.ins().extractlane(vec, 0);
            let l1 = builder.ins().extractlane(vec, 1);
            let l2 = builder.ins().extractlane(vec, 2);
            let l3 = builder.ins().extractlane(vec, 3);
            let s01 = builder.ins().fadd(l0, l1);
            let s23 = builder.ins().fadd(l2, l3);
            let sum = builder.ins().fadd(s01, s23);
            let bits32 = builder.ins().bitcast(types::I32, MachMemFlags::new(), sum);
            builder.ins().uextend(types::I64, bits32)
        }
        WireSimdElem::F64 => {
            let l0 = builder.ins().extractlane(vec, 0);
            let l1 = builder.ins().extractlane(vec, 1);
            let sum = builder.ins().fadd(l0, l1);
            builder.ins().bitcast(types::I64, MachMemFlags::new(), sum)
        }
    }
}

fn lower_chunk_dot_legacy(
    builder: &mut FunctionBuilder<'_>,
    elem: WireSimdElem,
    lhs: Value,
    rhs: Value,
) -> Value {
    match elem {
        WireSimdElem::I8 => {
            let al = builder.ins().swiden_low(lhs);
            let bl = builder.ins().swiden_low(rhs);
            let pl = builder.ins().imul(al, bl);
            let ah = builder.ins().swiden_high(lhs);
            let bh = builder.ins().swiden_high(rhs);
            let ph = builder.ins().imul(ah, bh);
            let pl_l = builder.ins().swiden_low(pl);
            let pl_h = builder.ins().swiden_high(pl);
            let ph_l = builder.ins().swiden_low(ph);
            let ph_h = builder.ins().swiden_high(ph);
            let s0 = builder.ins().iadd(pl_l, pl_h);
            let s1 = builder.ins().iadd(ph_l, ph_h);
            let s32 = builder.ins().iadd(s0, s1);
            lower_chunk_reduce_add_i64(builder, WireSimdElem::I32, s32)
        }
        WireSimdElem::U8 => {
            let al = builder.ins().uwiden_low(lhs);
            let bl = builder.ins().uwiden_low(rhs);
            let pl = builder.ins().imul(al, bl);
            let ah = builder.ins().uwiden_high(lhs);
            let bh = builder.ins().uwiden_high(rhs);
            let ph = builder.ins().imul(ah, bh);
            let pl_l = builder.ins().uwiden_low(pl);
            let pl_h = builder.ins().uwiden_high(pl);
            let ph_l = builder.ins().uwiden_low(ph);
            let ph_h = builder.ins().uwiden_high(ph);
            let s0 = builder.ins().iadd(pl_l, pl_h);
            let s1 = builder.ins().iadd(ph_l, ph_h);
            let s32 = builder.ins().iadd(s0, s1);
            lower_chunk_reduce_add_i64(builder, WireSimdElem::U32, s32)
        }
        WireSimdElem::I16 => {
            let al = builder.ins().swiden_low(lhs);
            let bl = builder.ins().swiden_low(rhs);
            let pl = builder.ins().imul(al, bl);
            let ah = builder.ins().swiden_high(lhs);
            let bh = builder.ins().swiden_high(rhs);
            let ph = builder.ins().imul(ah, bh);
            let s32 = builder.ins().iadd(pl, ph);
            lower_chunk_reduce_add_i64(builder, WireSimdElem::I32, s32)
        }
        WireSimdElem::U16 => {
            let al = builder.ins().uwiden_low(lhs);
            let bl = builder.ins().uwiden_low(rhs);
            let pl = builder.ins().imul(al, bl);
            let ah = builder.ins().uwiden_high(lhs);
            let bh = builder.ins().uwiden_high(rhs);
            let ph = builder.ins().imul(ah, bh);
            let pl_l = builder.ins().uwiden_low(pl);
            let pl_h = builder.ins().uwiden_high(pl);
            let ph_l = builder.ins().uwiden_low(ph);
            let ph_h = builder.ins().uwiden_high(ph);
            let s0 = builder.ins().iadd(pl_l, pl_h);
            let s1 = builder.ins().iadd(ph_l, ph_h);
            let s64 = builder.ins().iadd(s0, s1);
            lower_chunk_reduce_add_i64(builder, WireSimdElem::U64, s64)
        }
        WireSimdElem::I32 => {
            let al = builder.ins().swiden_low(lhs);
            let bl = builder.ins().swiden_low(rhs);
            let pl = builder.ins().imul(al, bl);
            let ah = builder.ins().swiden_high(lhs);
            let bh = builder.ins().swiden_high(rhs);
            let ph = builder.ins().imul(ah, bh);
            let s64 = builder.ins().iadd(pl, ph);
            lower_chunk_reduce_add_i64(builder, WireSimdElem::I64, s64)
        }
        WireSimdElem::U32 => {
            let al = builder.ins().uwiden_low(lhs);
            let bl = builder.ins().uwiden_low(rhs);
            let pl = builder.ins().imul(al, bl);
            let ah = builder.ins().uwiden_high(lhs);
            let bh = builder.ins().uwiden_high(rhs);
            let ph = builder.ins().imul(ah, bh);
            let s64 = builder.ins().iadd(pl, ph);
            lower_chunk_reduce_add_i64(builder, WireSimdElem::U64, s64)
        }
        WireSimdElem::I64 | WireSimdElem::U64 => {
            let prod = builder.ins().imul(lhs, rhs);
            lower_chunk_reduce_add_i64(builder, elem, prod)
        }
        WireSimdElem::F32 | WireSimdElem::F64 => {
            let prod = builder.ins().fmul(lhs, rhs);
            lower_chunk_reduce_add_i64(builder, elem, prod)
        }
    }
}

#[derive(Clone, Copy)]
pub(crate) struct MultiReduceOpts {
    pub(crate) ptr_ty: Type,
    pub(crate) is_aarch64: bool,
    pub(crate) legacy: bool,
}

/// Returns `(tky_tag, i64_bits_or_val)`.
pub(crate) fn lower_multi_reduce(
    builder: &mut FunctionBuilder<'_>,
    opts: MultiReduceOpts,
    ty: WireSimdTy,
    reduceop: WireSimdReduceOp,
    lhs_chunks: &[Value],
    rhs_chunks: Option<&[Value]>,
) -> Result<(i64, Value), String> {
    let MultiReduceOpts {
        ptr_ty,
        is_aarch64,
        legacy,
    } = opts;
    let vty = ty.elem.cl_chunk_ty();
    let chunk_lanes = ty.chunk_lanes();
    if legacy {
        let lv = bitcast_vec(builder, lhs_chunks[0], vty);
        let out = match reduceop {
            WireSimdReduceOp::ReduceAdd | WireSimdReduceOp::ReduceAddI64 => {
                lower_chunk_reduce_add_i64(builder, ty.elem, lv)
            }
            WireSimdReduceOp::Dot | WireSimdReduceOp::DotI64 => {
                let rc = rhs_chunks.ok_or_else(|| "SimdReduce::Dot requires rhs".to_string())?;
                let rv = bitcast_vec(builder, rc[0], vty);
                lower_chunk_dot_legacy(builder, ty.elem, lv, rv)
            }
        };
        return Ok((TKY_TAG_INT, out));
    }

    match reduceop {
        WireSimdReduceOp::ReduceAddI64 => {
            let mut acc = builder.ins().iconst(types::I64, 0);
            for &raw in lhs_chunks {
                let v = bitcast_vec(builder, raw, vty);
                if chunk_lanes < ty.elem.native128_lanes() {
                    for l in 0..(chunk_lanes as u8) {
                        let lv = builder.ins().extractlane(v, l);
                        let ext = lane_to_scalar_i64(builder, ty.elem, lv);
                        acc = builder.ins().iadd(acc, ext);
                    }
                } else if !ty.is_float() {
                    let s = lower_chunk_reduce_add_i64(builder, ty.elem, v);
                    acc = builder.ins().iadd(acc, s);
                } else {
                    for l in 0..(chunk_lanes as u8) {
                        let lv = builder.ins().extractlane(v, l);
                        let ext = builder.ins().fcvt_to_sint_sat(types::I64, lv);
                        acc = builder.ins().iadd(acc, ext);
                    }
                }
            }
            Ok((TKY_TAG_INT, acc))
        }
        WireSimdReduceOp::DotI64 => {
            let rc = rhs_chunks.ok_or_else(|| "SimdReduce::DotI64 requires rhs".to_string())?;
            let mut acc = builder.ins().iconst(types::I64, 0);
            for (&lr, &rr) in lhs_chunks.iter().zip(rc.iter()) {
                let lv = bitcast_vec(builder, lr, vty);
                let rv = bitcast_vec(builder, rr, vty);
                for l in 0..(chunk_lanes as u8) {
                    let a = builder.ins().extractlane(lv, l);
                    let b = builder.ins().extractlane(rv, l);
                    let ae = if ty.is_float() {
                        builder.ins().fcvt_to_sint_sat(types::I64, a)
                    } else {
                        lane_to_scalar_i64(builder, ty.elem, a)
                    };
                    let be = if ty.is_float() {
                        builder.ins().fcvt_to_sint_sat(types::I64, b)
                    } else {
                        lane_to_scalar_i64(builder, ty.elem, b)
                    };
                    let p = builder.ins().imul(ae, be);
                    acc = builder.ins().iadd(acc, p);
                }
            }
            Ok((TKY_TAG_INT, acc))
        }
        WireSimdReduceOp::ReduceAdd | WireSimdReduceOp::Dot => {
            let prod_chunks = if matches!(reduceop, WireSimdReduceOp::Dot) {
                let rc = rhs_chunks.ok_or_else(|| "SimdReduce::Dot requires rhs".to_string())?;
                lower_multi_binary(
                    builder,
                    ptr_ty,
                    is_aarch64,
                    ty,
                    WireSimdBinaryOp::Mul,
                    lhs_chunks,
                    rc,
                )?
            } else {
                lhs_chunks.to_vec()
            };
            if ty.is_float() {
                let mut acc_v = bitcast_vec(builder, prod_chunks[0], vty);
                for &raw in &prod_chunks[1..] {
                    let cv = bitcast_vec(builder, raw, vty);
                    acc_v = builder.ins().fadd(acc_v, cv);
                }
                let sum_bits = if chunk_lanes < ty.elem.native128_lanes() {
                    let mut s = builder.ins().extractlane(acc_v, 0);
                    for l in 1..(chunk_lanes as u8) {
                        let lv = builder.ins().extractlane(acc_v, l);
                        s = builder.ins().fadd(s, lv);
                    }
                    lane_to_scalar_i64(builder, ty.elem, s)
                } else {
                    lower_chunk_reduce_add_i64(builder, ty.elem, acc_v)
                };
                Ok((elem_tky_tag(ty.elem), sum_bits))
            } else {
                let mut acc_v = bitcast_vec(builder, prod_chunks[0], vty);
                for &raw in &prod_chunks[1..] {
                    let cv = bitcast_vec(builder, raw, vty);
                    acc_v = builder.ins().iadd(acc_v, cv);
                }
                let mut sum_s = builder.ins().extractlane(acc_v, 0);
                for l in 1..(chunk_lanes as u8) {
                    let lv = builder.ins().extractlane(acc_v, l);
                    sum_s = builder.ins().iadd(sum_s, lv);
                }
                let ext = lane_to_scalar_i64(builder, ty.elem, sum_s);
                Ok((elem_tky_tag(ty.elem), ext))
            }
        }
    }
}

fn convert_scalar_lane(
    builder: &mut FunctionBuilder<'_>,
    src_elem: WireSimdElem,
    dst_elem: WireSimdElem,
    val: Value,
) -> Value {
    if src_elem == dst_elem {
        return val;
    }
    match (src_elem.is_float(), dst_elem.is_float()) {
        (true, true) => {
            if src_elem == WireSimdElem::F32 {
                builder.ins().fpromote(types::F64, val)
            } else {
                builder.ins().fdemote(types::F32, val)
            }
        }
        (false, true) => {
            let dst_ty = dst_elem.cl_scalar_ty();
            let wide = if src_elem.cl_scalar_ty() == types::I64 {
                val
            } else if src_elem.is_signed() {
                builder.ins().sextend(types::I64, val)
            } else {
                builder.ins().uextend(types::I64, val)
            };
            if src_elem.is_signed() {
                builder.ins().fcvt_from_sint(dst_ty, wide)
            } else {
                builder.ins().fcvt_from_uint(dst_ty, wide)
            }
        }
        (true, false) => {
            let dst_ty = dst_elem.cl_scalar_ty();
            let target_32_64 = if dst_ty == types::I64 {
                types::I64
            } else {
                types::I32
            };
            let sat = if dst_elem.is_signed() {
                builder.ins().fcvt_to_sint_sat(target_32_64, val)
            } else {
                builder.ins().fcvt_to_uint_sat(target_32_64, val)
            };
            match dst_elem {
                WireSimdElem::I8 => {
                    let lo = builder.ins().iconst(types::I32, -128);
                    let hi = builder.ins().iconst(types::I32, 127);
                    let c_lo = builder.ins().icmp(IntCC::SignedLessThan, sat, lo);
                    let t1 = builder.ins().select(c_lo, lo, sat);
                    let c_hi = builder.ins().icmp(IntCC::SignedGreaterThan, t1, hi);
                    let t2 = builder.ins().select(c_hi, hi, t1);
                    builder.ins().ireduce(types::I8, t2)
                }
                WireSimdElem::I16 => {
                    let lo = builder.ins().iconst(types::I32, -32768);
                    let hi = builder.ins().iconst(types::I32, 32767);
                    let c_lo = builder.ins().icmp(IntCC::SignedLessThan, sat, lo);
                    let t1 = builder.ins().select(c_lo, lo, sat);
                    let c_hi = builder.ins().icmp(IntCC::SignedGreaterThan, t1, hi);
                    let t2 = builder.ins().select(c_hi, hi, t1);
                    builder.ins().ireduce(types::I16, t2)
                }
                WireSimdElem::U8 => {
                    let hi = builder.ins().iconst(types::I32, 255);
                    let c_hi = builder.ins().icmp(IntCC::UnsignedGreaterThan, sat, hi);
                    let t2 = builder.ins().select(c_hi, hi, sat);
                    builder.ins().ireduce(types::I8, t2)
                }
                WireSimdElem::U16 => {
                    let hi = builder.ins().iconst(types::I32, 65535);
                    let c_hi = builder.ins().icmp(IntCC::UnsignedGreaterThan, sat, hi);
                    let t2 = builder.ins().select(c_hi, hi, sat);
                    builder.ins().ireduce(types::I16, t2)
                }
                _ => sat,
            }
        }
        (false, false) => {
            let src_ty = src_elem.cl_scalar_ty();
            let dst_ty = dst_elem.cl_scalar_ty();
            if src_ty.bits() == dst_ty.bits() {
                val
            } else if dst_ty.bits() < src_ty.bits() {
                builder.ins().ireduce(dst_ty, val)
            } else if src_elem.is_signed() {
                builder.ins().sextend(dst_ty, val)
            } else {
                builder.ins().uextend(dst_ty, val)
            }
        }
    }
}

pub(crate) fn resolve_convert_tys(
    cvtop: WireSimdConvertOp,
    src_ty: Option<WireSimdTy>,
    dst_ty: Option<WireSimdTy>,
) -> Result<(WireSimdTy, WireSimdTy, WireSimdConvertOp), String> {
    match cvtop {
        WireSimdConvertOp::Cast
        | WireSimdConvertOp::WidenLo
        | WireSimdConvertOp::WidenHi
        | WireSimdConvertOp::NarrowPair => {
            let s = src_ty.ok_or_else(|| "SimdConvert missing src_ty".to_string())?;
            let d = dst_ty.ok_or_else(|| "SimdConvert missing dst_ty".to_string())?;
            Ok((s, d, cvtop))
        }
        WireSimdConvertOp::I32x4ToF32x4 => Ok((
            WireSimdTy::new(WireSimdElem::I32, 4),
            WireSimdTy::new(WireSimdElem::F32, 4),
            WireSimdConvertOp::Cast,
        )),
        WireSimdConvertOp::U32x4ToF32x4 => Ok((
            WireSimdTy::new(WireSimdElem::U32, 4),
            WireSimdTy::new(WireSimdElem::F32, 4),
            WireSimdConvertOp::Cast,
        )),
        WireSimdConvertOp::F32x4ToI32x4Sat => Ok((
            WireSimdTy::new(WireSimdElem::F32, 4),
            WireSimdTy::new(WireSimdElem::I32, 4),
            WireSimdConvertOp::Cast,
        )),
        WireSimdConvertOp::F32x4ToU32x4Sat => Ok((
            WireSimdTy::new(WireSimdElem::F32, 4),
            WireSimdTy::new(WireSimdElem::U32, 4),
            WireSimdConvertOp::Cast,
        )),
        WireSimdConvertOp::I8x16WidenLowToI16x8 => Ok((
            WireSimdTy::new(WireSimdElem::I8, 16),
            WireSimdTy::new(WireSimdElem::I16, 8),
            WireSimdConvertOp::WidenLo,
        )),
        WireSimdConvertOp::I8x16WidenHighToI16x8 => Ok((
            WireSimdTy::new(WireSimdElem::I8, 16),
            WireSimdTy::new(WireSimdElem::I16, 8),
            WireSimdConvertOp::WidenHi,
        )),
        WireSimdConvertOp::U8x16WidenLowToU16x8 => Ok((
            WireSimdTy::new(WireSimdElem::U8, 16),
            WireSimdTy::new(WireSimdElem::U16, 8),
            WireSimdConvertOp::WidenLo,
        )),
        WireSimdConvertOp::U8x16WidenHighToU16x8 => Ok((
            WireSimdTy::new(WireSimdElem::U8, 16),
            WireSimdTy::new(WireSimdElem::U16, 8),
            WireSimdConvertOp::WidenHi,
        )),
        WireSimdConvertOp::I16x8WidenLowToI32x4 => Ok((
            WireSimdTy::new(WireSimdElem::I16, 8),
            WireSimdTy::new(WireSimdElem::I32, 4),
            WireSimdConvertOp::WidenLo,
        )),
        WireSimdConvertOp::I16x8WidenHighToI32x4 => Ok((
            WireSimdTy::new(WireSimdElem::I16, 8),
            WireSimdTy::new(WireSimdElem::I32, 4),
            WireSimdConvertOp::WidenHi,
        )),
        WireSimdConvertOp::U16x8WidenLowToU32x4 => Ok((
            WireSimdTy::new(WireSimdElem::U16, 8),
            WireSimdTy::new(WireSimdElem::U32, 4),
            WireSimdConvertOp::WidenLo,
        )),
        WireSimdConvertOp::U16x8WidenHighToU32x4 => Ok((
            WireSimdTy::new(WireSimdElem::U16, 8),
            WireSimdTy::new(WireSimdElem::U32, 4),
            WireSimdConvertOp::WidenHi,
        )),
        WireSimdConvertOp::I32x4WidenLowToI64x2 => Ok((
            WireSimdTy::new(WireSimdElem::I32, 4),
            WireSimdTy::new(WireSimdElem::I64, 2),
            WireSimdConvertOp::WidenLo,
        )),
        WireSimdConvertOp::I32x4WidenHighToI64x2 => Ok((
            WireSimdTy::new(WireSimdElem::I32, 4),
            WireSimdTy::new(WireSimdElem::I64, 2),
            WireSimdConvertOp::WidenHi,
        )),
        WireSimdConvertOp::U32x4WidenLowToU64x2 => Ok((
            WireSimdTy::new(WireSimdElem::U32, 4),
            WireSimdTy::new(WireSimdElem::U64, 2),
            WireSimdConvertOp::WidenLo,
        )),
        WireSimdConvertOp::U32x4WidenHighToU64x2 => Ok((
            WireSimdTy::new(WireSimdElem::U32, 4),
            WireSimdTy::new(WireSimdElem::U64, 2),
            WireSimdConvertOp::WidenHi,
        )),
    }
}

pub(crate) fn lower_multi_convert(
    builder: &mut FunctionBuilder<'_>,
    ptr_ty: Type,
    src_ty: WireSimdTy,
    dst_ty: WireSimdTy,
    kind: WireSimdConvertOp,
    lhs_chunks: &[Value],
    rhs_chunks: Option<&[Value]>,
) -> Result<Vec<Value>, String> {
    // Fast native single-instruction paths for 128-bit chunks
    if kind == WireSimdConvertOp::Cast
        && src_ty.lanes == dst_ty.lanes
        && lhs_chunks.len() == dst_ty.chunk_count()
    {
        match (src_ty.elem, dst_ty.elem) {
            (WireSimdElem::I32, WireSimdElem::F32) => {
                return Ok(lhs_chunks
                    .iter()
                    .map(|&c| {
                        let v = bitcast_vec(builder, c, types::I32X4);
                        let r = builder.ins().fcvt_from_sint(types::F32X4, v);
                        bitcast_vec(builder, r, types::I8X16)
                    })
                    .collect());
            }
            (WireSimdElem::U32, WireSimdElem::F32) => {
                return Ok(lhs_chunks
                    .iter()
                    .map(|&c| {
                        let v = bitcast_vec(builder, c, types::I32X4);
                        let r = builder.ins().fcvt_from_uint(types::F32X4, v);
                        bitcast_vec(builder, r, types::I8X16)
                    })
                    .collect());
            }
            (WireSimdElem::F32, WireSimdElem::I32) => {
                return Ok(lhs_chunks
                    .iter()
                    .map(|&c| {
                        let v = bitcast_vec(builder, c, types::F32X4);
                        let r = builder.ins().fcvt_to_sint_sat(types::I32X4, v);
                        bitcast_vec(builder, r, types::I8X16)
                    })
                    .collect());
            }
            (WireSimdElem::F32, WireSimdElem::U32) => {
                return Ok(lhs_chunks
                    .iter()
                    .map(|&c| {
                        let v = bitcast_vec(builder, c, types::F32X4);
                        let r = builder.ins().fcvt_to_uint_sat(types::I32X4, v);
                        bitcast_vec(builder, r, types::I8X16)
                    })
                    .collect());
            }
            _ => {}
        }
    }
    if (kind == WireSimdConvertOp::WidenLo || kind == WireSimdConvertOp::WidenHi)
        && src_ty.total_bytes() == 16
        && dst_ty.total_bytes() == 16
        && src_ty.elem_bytes() * 2 == dst_ty.elem_bytes()
        && !src_ty.is_float()
        && !dst_ty.is_float()
        && src_ty.is_signed() == dst_ty.is_signed()
    {
        let v = bitcast_vec(builder, lhs_chunks[0], src_ty.elem.cl_chunk_ty());
        let r = match (kind, src_ty.is_signed()) {
            (WireSimdConvertOp::WidenLo, true) => builder.ins().swiden_low(v),
            (WireSimdConvertOp::WidenHi, true) => builder.ins().swiden_high(v),
            (WireSimdConvertOp::WidenLo, false) => builder.ins().uwiden_low(v),
            (WireSimdConvertOp::WidenHi, false) => builder.ins().uwiden_high(v),
            _ => unreachable!(),
        };
        return Ok(vec![bitcast_vec(builder, r, types::I8X16)]);
    }

    // General portable stack-slot conversion across arbitrary widths & element types.
    let s_addr = spill_chunks_to_slot(builder, ptr_ty, src_ty, lhs_chunks);
    let r_addr = alloc_temp_simd_slot(builder, ptr_ty, dst_ty);
    let s_sty = src_ty.elem.cl_scalar_ty();
    let s_eb = i32::from(src_ty.elem_bytes());
    let d_eb = i32::from(dst_ty.elem_bytes());
    let flags = MachMemFlags::new().with_notrap();

    match kind {
        WireSimdConvertOp::Cast | WireSimdConvertOp::WidenLo => {
            for k in 0..dst_ty.lanes {
                let sv = builder
                    .ins()
                    .load(s_sty, flags, s_addr, i32::from(k) * s_eb);
                let dv = convert_scalar_lane(builder, src_ty.elem, dst_ty.elem, sv);
                builder.ins().store(flags, dv, r_addr, i32::from(k) * d_eb);
            }
        }
        WireSimdConvertOp::WidenHi => {
            let half = i32::from(dst_ty.lanes);
            for k in 0..dst_ty.lanes {
                let sv = builder
                    .ins()
                    .load(s_sty, flags, s_addr, (i32::from(k) + half) * s_eb);
                let dv = convert_scalar_lane(builder, src_ty.elem, dst_ty.elem, sv);
                builder.ins().store(flags, dv, r_addr, i32::from(k) * d_eb);
            }
        }
        WireSimdConvertOp::NarrowPair => {
            let rc = rhs_chunks.ok_or_else(|| "NarrowPair requires rhs vector".to_string())?;
            let r_in_addr = spill_chunks_to_slot(builder, ptr_ty, src_ty, rc);
            let half = i32::from(src_ty.lanes);
            for k in 0..src_ty.lanes {
                let sv_a = builder
                    .ins()
                    .load(s_sty, flags, s_addr, i32::from(k) * s_eb);
                let dv_a = convert_scalar_lane(builder, src_ty.elem, dst_ty.elem, sv_a);
                builder
                    .ins()
                    .store(flags, dv_a, r_addr, i32::from(k) * d_eb);

                let sv_b = builder
                    .ins()
                    .load(s_sty, flags, r_in_addr, i32::from(k) * s_eb);
                let dv_b = convert_scalar_lane(builder, src_ty.elem, dst_ty.elem, sv_b);
                builder
                    .ins()
                    .store(flags, dv_b, r_addr, (i32::from(k) + half) * d_eb);
            }
        }
        _ => unreachable!(),
    }
    Ok(load_chunks_from_mem(builder, dst_ty, r_addr, false))
}

pub(crate) fn lower_multi_from_lanes(
    builder: &mut FunctionBuilder<'_>,
    ty: WireSimdTy,
    lane_vals: &[Value],
) -> Vec<Value> {
    let vty = ty.elem.cl_chunk_ty();
    let chunk_lanes = ty.chunk_lanes();
    let mut chunks = zero_chunks(builder, ty);
    for (idx, &raw_val) in lane_vals.iter().enumerate() {
        if idx >= usize::from(ty.lanes) {
            break;
        }
        let ci = idx / usize::from(chunk_lanes);
        let li = (idx % usize::from(chunk_lanes)) as u8;
        let cv = bitcast_vec(builder, chunks[ci], vty);
        let lv = lane_to_elem_scalar(builder, ty.elem, raw_val);
        let nv = builder.ins().insertlane(cv, lv, li);
        chunks[ci] = bitcast_vec(builder, nv, types::I8X16);
    }
    chunks
}

pub(crate) fn lower_multi_extract_lane(
    builder: &mut FunctionBuilder<'_>,
    ty: WireSimdTy,
    chunks: &[Value],
    lane: u8,
) -> Result<Value, String> {
    if u16::from(lane) >= ty.lanes {
        return Err(format!(
            "SimdExtractLane index {} out of range for {:?}",
            lane, ty
        ));
    }
    let chunk_lanes = ty.chunk_lanes();
    let ci = usize::from(lane) / usize::from(chunk_lanes);
    let li = (usize::from(lane) % usize::from(chunk_lanes)) as u8;
    let cv = bitcast_vec(builder, chunks[ci], ty.elem.cl_chunk_ty());
    Ok(builder.ins().extractlane(cv, li))
}

pub(crate) fn lower_multi_insert_lane(
    builder: &mut FunctionBuilder<'_>,
    ty: WireSimdTy,
    chunks: &[Value],
    lane: u8,
    raw_val: Value,
) -> Result<Vec<Value>, String> {
    if u16::from(lane) >= ty.lanes {
        return Err(format!(
            "SimdInsertLane index {} out of range for {:?}",
            lane, ty
        ));
    }
    let mut out = chunks.to_vec();
    let chunk_lanes = ty.chunk_lanes();
    let ci = usize::from(lane) / usize::from(chunk_lanes);
    let li = (usize::from(lane) % usize::from(chunk_lanes)) as u8;
    let cv = bitcast_vec(builder, out[ci], ty.elem.cl_chunk_ty());
    let lv = lane_to_elem_scalar(builder, ty.elem, raw_val);
    let nv = builder.ins().insertlane(cv, lv, li);
    out[ci] = bitcast_vec(builder, nv, types::I8X16);
    Ok(out)
}

pub(crate) fn lower_multi_extract_lane_dyn(
    builder: &mut FunctionBuilder<'_>,
    ptr_ty: Type,
    check_fref: FuncRef,
    ty: WireSimdTy,
    chunks: &[Value],
    lane_i64: Value,
) -> Value {
    let lanes_v = builder.ins().iconst(types::I64, i64::from(ty.lanes));
    let one = builder.ins().iconst(types::I64, 1);
    let zero8 = builder.ins().iconst(types::I8, 0);
    builder
        .ins()
        .call(check_fref, &[lane_i64, one, lanes_v, zero8]);
    let slot_addr = spill_chunks_to_slot(builder, ptr_ty, ty, chunks);
    let off = builder.ins().imul_imm_s(lane_i64, ty.lane_bytes());
    let ea = builder.ins().iadd(slot_addr, off);
    builder.ins().load(
        ty.elem.cl_scalar_ty(),
        MachMemFlags::new().with_notrap(),
        ea,
        0,
    )
}

pub(crate) fn lower_multi_insert_lane_dyn(
    builder: &mut FunctionBuilder<'_>,
    ptr_ty: Type,
    check_fref: FuncRef,
    ty: WireSimdTy,
    chunks: &[Value],
    lane_i64: Value,
    raw_val: Value,
) -> Vec<Value> {
    let lanes_v = builder.ins().iconst(types::I64, i64::from(ty.lanes));
    let one = builder.ins().iconst(types::I64, 1);
    let zero8 = builder.ins().iconst(types::I8, 0);
    builder
        .ins()
        .call(check_fref, &[lane_i64, one, lanes_v, zero8]);
    let slot_addr = spill_chunks_to_slot(builder, ptr_ty, ty, chunks);
    let off = builder.ins().imul_imm_s(lane_i64, ty.lane_bytes());
    let ea = builder.ins().iadd(slot_addr, off);
    let lv = lane_to_elem_scalar(builder, ty.elem, raw_val);
    builder
        .ins()
        .store(MachMemFlags::new().with_notrap(), lv, ea, 0);
    load_chunks_from_mem(builder, ty, slot_addr, false)
}

impl<'a, 'b, 'c> FnLower<'a, 'b, 'c> {
    pub(crate) fn use_simd_chunks(&mut self, id: LocalId) -> Result<Vec<Value>, String> {
        if let Some((_, vars)) = self.simd_locals.get(&id) {
            let vs = vars.clone();
            return Ok(vs.into_iter().map(|v| self.builder.use_var(v)).collect());
        }
        if self.legacy_simd_mode {
            let var = *self
                .legacy_simd_vars
                .get(id)
                .ok_or_else(|| format!("SIMD local index {} out of bounds", id))?;
            return Ok(vec![self.builder.use_var(var)]);
        }
        Err(format!("SIMD local {} not found in simd_locals", id))
    }

    pub(crate) fn def_simd_chunks(&mut self, id: LocalId, chunks: &[Value]) -> Result<(), String> {
        if let Some((_, vars)) = self.simd_locals.get(&id) {
            let vs = vars.clone();
            for (v, &cv) in vs.iter().zip(chunks.iter()) {
                let raw = bitcast_vec(self.builder, cv, types::I8X16);
                self.builder.def_var(*v, raw);
            }
            return Ok(());
        }
        if self.legacy_simd_mode {
            let var = *self
                .legacy_simd_vars
                .get(id)
                .ok_or_else(|| format!("SIMD local index {} out of bounds", id))?;
            let raw = bitcast_vec(self.builder, chunks[0], types::I8X16);
            self.builder.def_var(var, raw);
            return Ok(());
        }
        Err(format!("SIMD local {} not found in simd_locals", id))
    }

    fn load_simd_scalar_arg(&mut self, elem: WireSimdElem, local: LocalId) -> Value {
        let raw_i64 = self.load_i64(local);
        scalar_i64_to_lane(self.builder, elem, raw_i64)
    }

    fn store_simd_scalar_dst(&mut self, dst: LocalId, elem: WireSimdElem, lane_val: Value) {
        let bits = lane_to_scalar_i64(self.builder, elem, lane_val);
        let tag = if self.legacy_simd_mode {
            TKY_TAG_INT
        } else {
            elem_tky_tag(elem)
        };
        self.store_primitive(dst, tag, bits);
    }

    fn buffer_ptr_and_len(&mut self, kind: WireSimdBufKind, buf_local: LocalId) -> (Value, Value) {
        let p = self.ptr_ty();
        let bp = self.local_ptr(buf_local);
        let (ptr_sym, len_sym) = match kind {
            WireSimdBufKind::Slab => ("tky_cl_slab_bytes_ptr", "tky_cl_slab_byte_len"),
            WireSimdBufKind::MutBuf => ("tky_cl_mut_buf_bytes_ptr", "tky_cl_mut_buf_byte_len"),
        };
        let ptr_fref = self.get_extern_fref(ptr_sym, &[p], Some(p));
        let ptr_call = self.builder.ins().call(ptr_fref, &[bp]);
        let base_ptr = self.builder.inst_results(ptr_call)[0];
        let len_fref = self.get_extern_fref(len_sym, &[p], Some(types::I64));
        let len_call = self.builder.ins().call(len_fref, &[bp]);
        let byte_len = self.builder.inst_results(len_call)[0];
        (base_ptr, byte_len)
    }

    fn emit_bounds_checked_addr(
        &mut self,
        kind: WireSimdBufKind,
        buf_local: LocalId,
        byte_offset_local: LocalId,
        access_bytes: i64,
        aligned: bool,
    ) -> Value {
        let p = self.ptr_ty();
        let (base_ptr, byte_len) = self.buffer_ptr_and_len(kind, buf_local);
        let off = self.load_i64(byte_offset_local);

        let non_null = self.builder.ins().icmp_imm_s(IntCC::NotEqual, base_ptr, 0);
        let len_ok =
            self.builder
                .ins()
                .icmp_imm_s(IntCC::SignedGreaterThanOrEqual, byte_len, access_bytes);
        let max_off = self.builder.ins().iadd_imm_s(byte_len, -access_bytes);
        let off_nonneg = self
            .builder
            .ins()
            .icmp_imm_s(IntCC::SignedGreaterThanOrEqual, off, 0);
        let off_in_range = self
            .builder
            .ins()
            .icmp(IntCC::SignedLessThanOrEqual, off, max_off);

        let ok1 = self.builder.ins().band(non_null, len_ok);
        let ok2 = self.builder.ins().band(off_nonneg, off_in_range);
        let mut all_ok = self.builder.ins().band(ok1, ok2);
        if aligned && access_bytes > 1 {
            let align_mask = self.builder.ins().iconst(types::I64, access_bytes - 1);
            let rem = self.builder.ins().band(off, align_mask);
            let aligned_ok = self.builder.ins().icmp_imm_s(IntCC::Equal, rem, 0);
            all_ok = self.builder.ins().band(all_ok, aligned_ok);
        }

        let ok_block = self.builder.create_block();
        let err_block = self.builder.create_block();
        self.builder
            .ins()
            .brif(all_ok, ok_block, &[], err_block, &[]);

        self.builder.switch_to_block(err_block);
        self.builder.seal_block(err_block);
        let tmp_out = self.tmp_out_ptr();
        let acc_v = self.builder.ins().iconst(types::I64, access_bytes);
        let err_fref = self.get_extern_fref(
            "tky_cl_simd_bounds_error",
            &[p, types::I64, types::I64, types::I64],
            Some(types::I32),
        );
        let err_call = self
            .builder
            .ins()
            .call(err_fref, &[tmp_out, off, acc_v, byte_len]);
        let st = self.builder.inst_results(err_call)[0];
        self.emit_check_status(st, None);
        self.builder.ins().jump(ok_block, &[]);

        self.builder.switch_to_block(ok_block);
        self.builder.seal_block(ok_block);
        self.builder.ins().iadd(base_ptr, off)
    }

    pub(crate) fn lower_simd_stmt(&mut self, stmt: &WireStmt) -> Result<(), String> {
        let p = self.ptr_ty();
        let is_a64 = self.is_aarch64();
        match stmt {
            WireStmt::SimdSplat { dst, ty, scalar } => {
                let lv = self.load_simd_scalar_arg(ty.elem, *scalar);
                let chunks = lower_multi_splat(self.builder, *ty, lv);
                self.def_simd_chunks(*dst, &chunks)?;
            }
            WireStmt::SimdZero { dst, ty } => {
                let chunks = zero_chunks(self.builder, *ty);
                self.def_simd_chunks(*dst, &chunks)?;
            }
            WireStmt::SimdFromLanes { dst, ty, lanes } => {
                let mut vals = Vec::with_capacity(lanes.len());
                for &lid in lanes {
                    vals.push(self.load_simd_scalar_arg(ty.elem, lid));
                }
                let chunks = lower_multi_from_lanes(self.builder, *ty, &vals);
                self.def_simd_chunks(*dst, &chunks)?;
            }
            WireStmt::SimdFromArray { dst, ty, arr } => {
                let arr_p = self.local_ptr(*arr);
                let slot_addr = alloc_temp_simd_slot(self.builder, p, *ty);
                let ec = self
                    .builder
                    .ins()
                    .iconst(types::I32, i64::from(ty.elem_code()));
                let lc = self.builder.ins().iconst(types::I32, i64::from(ty.lanes));
                let fref = self.get_extern_fref(
                    "tky_cl_simd_from_array",
                    &[p, types::I32, types::I32, p],
                    None,
                );
                self.builder.ins().call(fref, &[arr_p, ec, lc, slot_addr]);
                let chunks = load_chunks_from_mem(self.builder, *ty, slot_addr, false);
                self.def_simd_chunks(*dst, &chunks)?;
            }
            WireStmt::SimdFromList { dst, ty, list } => {
                let list_p = self.local_ptr(*list);
                let slot_addr = alloc_temp_simd_slot(self.builder, p, *ty);
                let ec = self
                    .builder
                    .ins()
                    .iconst(types::I32, i64::from(ty.elem_code()));
                let lc = self.builder.ins().iconst(types::I32, i64::from(ty.lanes));
                let fref = self.get_extern_fref(
                    "tky_cl_simd_from_list",
                    &[p, types::I32, types::I32, p],
                    None,
                );
                self.builder.ins().call(fref, &[list_p, ec, lc, slot_addr]);
                let chunks = load_chunks_from_mem(self.builder, *ty, slot_addr, false);
                self.def_simd_chunks(*dst, &chunks)?;
            }
            WireStmt::SimdToArray { dst, ty, vec } => {
                let chunks = self.use_simd_chunks(*vec)?;
                let slot_addr = spill_chunks_to_slot(self.builder, p, *ty, &chunks);
                let dst_p = self.local_ptr(*dst);
                let ec = self
                    .builder
                    .ins()
                    .iconst(types::I32, i64::from(ty.elem_code()));
                let lc = self.builder.ins().iconst(types::I32, i64::from(ty.lanes));
                let fref = self.get_extern_fref(
                    "tky_cl_simd_to_array",
                    &[p, p, types::I32, types::I32],
                    None,
                );
                self.builder.ins().call(fref, &[dst_p, slot_addr, ec, lc]);
            }
            WireStmt::SimdConst { dst, ty, bytes } => {
                let c = self
                    .builder
                    .func
                    .dfg
                    .constants
                    .insert(ConstantData::from(bytes.as_slice()));
                let v = self.builder.ins().vconst(ty.cl_chunk_ty(), c);
                let raw = bitcast_vec(self.builder, v, types::I8X16);
                self.def_simd_chunks(*dst, &[raw])?;
            }
            WireStmt::SimdExtractLane { dst, ty, vec, lane } => {
                let chunks = self.use_simd_chunks(*vec)?;
                let lv = lower_multi_extract_lane(self.builder, *ty, &chunks, *lane)?;
                self.store_simd_scalar_dst(*dst, ty.elem, lv);
            }
            WireStmt::SimdExtractLaneDyn { dst, ty, vec, lane } => {
                let chunks = self.use_simd_chunks(*vec)?;
                let lane_v = self.load_i64(*lane);
                let chk = self.get_extern_fref(
                    "tky_cl_simd_check_bounds",
                    &[types::I64, types::I64, types::I64, types::I8],
                    None,
                );
                let lv = lower_multi_extract_lane_dyn(self.builder, p, chk, *ty, &chunks, lane_v);
                self.store_simd_scalar_dst(*dst, ty.elem, lv);
            }
            WireStmt::SimdInsertLane {
                dst,
                ty,
                vec,
                val,
                lane,
            } => {
                let chunks = self.use_simd_chunks(*vec)?;
                let lv = self.load_simd_scalar_arg(ty.elem, *val);
                let nv = lower_multi_insert_lane(self.builder, *ty, &chunks, *lane, lv)?;
                self.def_simd_chunks(*dst, &nv)?;
            }
            WireStmt::SimdInsertLaneDyn {
                dst,
                ty,
                vec,
                lane,
                val,
            } => {
                let chunks = self.use_simd_chunks(*vec)?;
                let lane_v = self.load_i64(*lane);
                let lv = self.load_simd_scalar_arg(ty.elem, *val);
                let chk = self.get_extern_fref(
                    "tky_cl_simd_check_bounds",
                    &[types::I64, types::I64, types::I64, types::I8],
                    None,
                );
                let nv =
                    lower_multi_insert_lane_dyn(self.builder, p, chk, *ty, &chunks, lane_v, lv);
                self.def_simd_chunks(*dst, &nv)?;
            }
            WireStmt::SimdLoad {
                dst,
                ty,
                buf_kind,
                buf,
                byte_offset,
                aligned,
            } => {
                let tb = i64::from(ty.total_bytes());
                let addr =
                    self.emit_bounds_checked_addr(*buf_kind, *buf, *byte_offset, tb, *aligned);
                let chunks = load_chunks_from_mem(self.builder, *ty, addr, *aligned);
                self.def_simd_chunks(*dst, &chunks)?;
            }
            WireStmt::SimdStore {
                ty,
                buf_kind,
                buf,
                byte_offset,
                src,
                aligned,
            } => {
                let tb = i64::from(ty.total_bytes());
                let addr =
                    self.emit_bounds_checked_addr(*buf_kind, *buf, *byte_offset, tb, *aligned);
                let chunks = self.use_simd_chunks(*src)?;
                store_chunks_to_mem(self.builder, *ty, &chunks, addr, *aligned);
            }
            WireStmt::SimdStoreSlab {
                dst,
                ty,
                slab,
                byte_offset,
                src,
                aligned,
            } => {
                let chunks = self.use_simd_chunks(*src)?;
                let slot_addr = spill_chunks_to_slot(self.builder, p, *ty, &chunks);
                let dst_p = self.local_ptr(*dst);
                let slab_p = self.local_ptr(*slab);
                let off_v = self.load_i64(*byte_offset);
                let tb_v = self
                    .builder
                    .ins()
                    .iconst(types::I32, i64::from(ty.total_bytes()));
                let al_v = self
                    .builder
                    .ins()
                    .iconst(types::I8, if *aligned { 1 } else { 0 });
                let fref = self.get_extern_fref(
                    "tky_cl_simd_store_slab",
                    &[p, p, types::I64, p, types::I32, types::I8],
                    None,
                );
                self.builder
                    .ins()
                    .call(fref, &[dst_p, slab_p, off_v, slot_addr, tb_v, al_v]);
            }
            WireStmt::SimdScalarLoad {
                dst,
                ty,
                buf_kind,
                buf,
                byte_offset,
            } => {
                let addr = self.emit_bounds_checked_addr(
                    *buf_kind,
                    *buf,
                    *byte_offset,
                    ty.lane_bytes(),
                    false,
                );
                let sty = ty.elem.cl_scalar_ty();
                let lv = self
                    .builder
                    .ins()
                    .load(sty, MachMemFlags::new().with_notrap(), addr, 0);
                self.store_simd_scalar_dst(*dst, ty.elem, lv);
            }
            WireStmt::SimdScalarStore {
                ty,
                buf_kind,
                buf,
                byte_offset,
                src,
            } => {
                let addr = self.emit_bounds_checked_addr(
                    *buf_kind,
                    *buf,
                    *byte_offset,
                    ty.lane_bytes(),
                    false,
                );
                let lv = self.load_simd_scalar_arg(ty.elem, *src);
                self.builder
                    .ins()
                    .store(MachMemFlags::new().with_notrap(), lv, addr, 0);
            }
            WireStmt::SimdUnary { dst, ty, unop, src } => {
                let chunks = self.use_simd_chunks(*src)?;
                let res = lower_multi_unary(self.builder, *ty, *unop, &chunks)?;
                self.def_simd_chunks(*dst, &res)?;
            }
            WireStmt::SimdBinary {
                dst,
                ty,
                binop,
                lhs,
                rhs,
            } => {
                let lc = self.use_simd_chunks(*lhs)?;
                let rc = self.use_simd_chunks(*rhs)?;
                let res = lower_multi_binary(self.builder, p, is_a64, *ty, *binop, &lc, &rc)?;
                self.def_simd_chunks(*dst, &res)?;
            }
            WireStmt::SimdFma { dst, ty, a, b, c } => {
                let ac = self.use_simd_chunks(*a)?;
                let bc = self.use_simd_chunks(*b)?;
                let cc = self.use_simd_chunks(*c)?;
                let res = lower_multi_fma(self.builder, is_a64, *ty, &ac, &bc, &cc)?;
                self.def_simd_chunks(*dst, &res)?;
            }
            WireStmt::SimdShift {
                dst,
                ty,
                shiftop,
                vec,
                shift,
            } => {
                let chunks = self.use_simd_chunks(*vec)?;
                let amt_i64 = self.load_i64(*shift);
                let amt_i32 = self.builder.ins().ireduce(types::I32, amt_i64);
                let res = lower_multi_shift(self.builder, *ty, *shiftop, &chunks, amt_i32)?;
                self.def_simd_chunks(*dst, &res)?;
            }
            WireStmt::SimdBitselect {
                dst,
                ty: _,
                mask,
                on_true,
                on_false,
            } => {
                let mc = self.use_simd_chunks(*mask)?;
                let tc = self.use_simd_chunks(*on_true)?;
                let fc = self.use_simd_chunks(*on_false)?;
                let res = lower_multi_bitselect(self.builder, &mc, &tc, &fc);
                self.def_simd_chunks(*dst, &res)?;
            }
            WireStmt::SimdCmp {
                dst,
                ty,
                cmpop,
                lhs,
                rhs,
            } => {
                let lc = self.use_simd_chunks(*lhs)?;
                let rc = self.use_simd_chunks(*rhs)?;
                let res = lower_multi_cmp(self.builder, *ty, *cmpop, &lc, &rc);
                self.def_simd_chunks(*dst, &res)?;
            }
            WireStmt::SimdTest {
                dst,
                ty,
                testop,
                vec,
            } => {
                let chunks = self.use_simd_chunks(*vec)?;
                let out = lower_multi_test(self.builder, *ty, *testop, &chunks);
                match testop {
                    WireSimdTestOp::Bitmask => {
                        self.store_primitive(*dst, TKY_TAG_INT, out);
                    }
                    WireSimdTestOp::AnyTrue | WireSimdTestOp::AllTrue => {
                        let ext = self.builder.ins().uextend(types::I64, out);
                        self.store_primitive(*dst, TKY_TAG_BOOL, ext);
                    }
                }
            }
            WireStmt::SimdShuffle { dst, ty, a, b, idx } => {
                let ac = self.use_simd_chunks(*a)?;
                let bc = self.use_simd_chunks(*b)?;
                let ic = self.use_simd_chunks(*idx)?;
                let res = lower_multi_shuffle(self.builder, p, *ty, &ac, &bc, &ic);
                self.def_simd_chunks(*dst, &res)?;
            }
            WireStmt::SimdReduce {
                dst,
                ty,
                reduceop,
                lhs,
                rhs,
            } => {
                let lc = self.use_simd_chunks(*lhs)?;
                let rc = match rhs {
                    Some(rid) => Some(self.use_simd_chunks(*rid)?),
                    None => None,
                };
                let (tag, out) = lower_multi_reduce(
                    self.builder,
                    MultiReduceOpts {
                        ptr_ty: p,
                        is_aarch64: is_a64,
                        legacy: self.legacy_simd_mode,
                    },
                    *ty,
                    *reduceop,
                    &lc,
                    rc.as_deref(),
                )?;
                self.store_primitive(*dst, tag, out);
            }
            WireStmt::SimdConvert {
                dst,
                src_ty,
                dst_ty,
                cvtop,
                lhs,
                rhs,
            } => {
                let (sty, dty, kind) = resolve_convert_tys(*cvtop, *src_ty, *dst_ty)?;
                let lc = self.use_simd_chunks(*lhs)?;
                let rc = match rhs {
                    Some(rid) => Some(self.use_simd_chunks(*rid)?),
                    None => None,
                };
                let res = lower_multi_convert(self.builder, p, sty, dty, kind, &lc, rc.as_deref())?;
                self.def_simd_chunks(*dst, &res)?;
            }
            WireStmt::SimdBox { dst, ty, src } => {
                let chunks = self.use_simd_chunks(*src)?;
                let slot_addr = spill_chunks_to_slot(self.builder, p, *ty, &chunks);
                let dst_p = self.local_ptr(*dst);
                let ec = self
                    .builder
                    .ins()
                    .iconst(types::I32, i64::from(ty.elem_code()));
                let lc = self.builder.ins().iconst(types::I32, i64::from(ty.lanes));
                let tb = self
                    .builder
                    .ins()
                    .iconst(types::I32, i64::from(ty.total_bytes()));
                let fref = self.get_extern_fref(
                    "tky_cl_simd_box",
                    &[p, types::I32, types::I32, p, types::I32],
                    None,
                );
                self.builder
                    .ins()
                    .call(fref, &[dst_p, ec, lc, slot_addr, tb]);
            }
            WireStmt::SimdUnbox { dst, ty, src } => {
                let src_p = self.local_ptr(*src);
                let ec = self
                    .builder
                    .ins()
                    .iconst(types::I32, i64::from(ty.elem_code()));
                let lc = self.builder.ins().iconst(types::I32, i64::from(ty.lanes));
                let tb = self
                    .builder
                    .ins()
                    .iconst(types::I32, i64::from(ty.total_bytes()));
                let fref = self.get_extern_fref(
                    "tky_cl_simd_unbox_ptr",
                    &[p, types::I32, types::I32, types::I32],
                    Some(p),
                );
                let call = self.builder.ins().call(fref, &[src_p, ec, lc, tb]);
                let data_p = self.builder.inst_results(call)[0];
                let chunks = load_chunks_from_mem(self.builder, *ty, data_p, false);
                self.def_simd_chunks(*dst, &chunks)?;
            }
            WireStmt::SimdCheckOverlap {
                dst,
                buf_a_kind,
                buf_a,
                offset_a,
                len_a,
                buf_b_kind,
                buf_b,
                offset_b,
                len_b,
            } => {
                let (base_a, _) = self.buffer_ptr_and_len(*buf_a_kind, *buf_a);
                let (base_b, _) = self.buffer_ptr_and_len(*buf_b_kind, *buf_b);
                let off_a = self.load_i64(*offset_a);
                let off_b = self.load_i64(*offset_b);
                let la = self.load_i64(*len_a);
                let lb = self.load_i64(*len_b);
                let zero_p = self.builder.ins().iconst(p, 0);
                let a_null = self.builder.ins().icmp_imm_s(IntCC::Equal, base_a, 0);
                let b_null = self.builder.ins().icmp_imm_s(IntCC::Equal, base_b, 0);
                let a_plus = self.builder.ins().iadd(base_a, off_a);
                let b_plus = self.builder.ins().iadd(base_b, off_b);
                let ptr_a = self.builder.ins().select(a_null, zero_p, a_plus);
                let ptr_b = self.builder.ins().select(b_null, zero_p, b_plus);
                let fref = self.get_extern_fref(
                    "tky_cl_ranges_overlap",
                    &[p, types::I64, p, types::I64],
                    Some(types::I8),
                );
                let call = self.builder.ins().call(fref, &[ptr_a, la, ptr_b, lb]);
                let ov = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, ov);
                self.store_primitive(*dst, TKY_TAG_BOOL, ext);
            }
            WireStmt::StripMinedLoop {
                index_local,
                start,
                end,
                step,
                chunk_elems,
                body,
            } => {
                if *step <= 0 {
                    return Err(format!("StripMinedLoop requires step > 0, got {}", step));
                }
                if *chunk_elems <= 0 {
                    return Err(format!(
                        "StripMinedLoop requires chunk_elems > 0, got {}",
                        chunk_elems
                    ));
                }
                let start_v = self.load_i64(*start);
                let end_v = self.load_i64(*end);
                let idx_ptr = self.local_ptr(*index_local);
                self.call_release(idx_ptr);

                let outer_hdr = self.builder.create_block();
                let outer_idx_param = self.builder.append_block_param(outer_hdr, types::I64);
                let outer_body = self.builder.create_block();
                let inner_hdr = self.builder.create_block();
                let inner_idx_param = self.builder.append_block_param(inner_hdr, types::I64);
                let inner_body = self.builder.create_block();
                let outer_latch = self.builder.create_block();
                let after_loop = self.builder.create_block();

                self.builder.ins().jump(outer_hdr, &[start_v.into()]);

                self.builder.switch_to_block(outer_hdr);
                let ocond = self
                    .builder
                    .ins()
                    .icmp(IntCC::SignedLessThan, outer_idx_param, end_v);
                self.builder
                    .ins()
                    .brif(ocond, outer_body, &[], after_loop, &[]);

                self.builder.switch_to_block(outer_body);
                self.builder.seal_block(outer_body);
                let sf_fref = self.get_extern_fref("tky_cl_safepoint", &[p], Some(types::I32));
                let sf_call = self.builder.ins().call(sf_fref, &[self.ctx_val]);
                let sf_st = self.builder.inst_results(sf_call)[0];
                self.emit_check_unit_status(sf_st);
                let chunk_limit = self.builder.ins().iadd_imm_s(outer_idx_param, *chunk_elems);
                let chunk_end = self.builder.ins().smin(chunk_limit, end_v);
                self.builder
                    .ins()
                    .jump(inner_hdr, &[outer_idx_param.into()]);

                self.builder.switch_to_block(inner_hdr);
                let icond =
                    self.builder
                        .ins()
                        .icmp(IntCC::SignedLessThan, inner_idx_param, chunk_end);
                self.builder
                    .ins()
                    .brif(icond, inner_body, &[], outer_latch, &[]);

                self.builder.switch_to_block(inner_body);
                self.builder.seal_block(inner_body);
                let ip = self.local_ptr(*index_local);
                let tag_v = self.builder.ins().iconst(types::I32, TKY_TAG_INT);
                let zero32 = self.builder.ins().iconst(types::I32, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), tag_v, ip, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), zero32, ip, 4);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), inner_idx_param, ip, 8);
                self.terminated = false;
                for s in body {
                    if self.terminated {
                        break;
                    }
                    self.lower_stmt(s)?;
                }
                if !self.terminated {
                    let next_inner = self.builder.ins().iadd_imm_s(inner_idx_param, *step);
                    self.builder.ins().jump(inner_hdr, &[next_inner.into()]);
                }
                self.builder.seal_block(inner_hdr);

                self.builder.switch_to_block(outer_latch);
                self.builder.seal_block(outer_latch);
                self.builder
                    .ins()
                    .jump(outer_hdr, &[inner_idx_param.into()]);
                self.builder.seal_block(outer_hdr);

                self.builder.switch_to_block(after_loop);
                self.builder.seal_block(after_loop);
                self.terminated = false;
            }
            _ => {
                return Err("internal error: non-SIMD stmt passed to lower_simd_stmt".to_string());
            }
        }
        Ok(())
    }
}
