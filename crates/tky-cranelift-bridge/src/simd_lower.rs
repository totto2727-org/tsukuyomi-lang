//! 128-bit SIMD and strip-mined loop lowering to Cranelift IR (`aarch64` NEON & `x86_64` SSE/AVX).

use crate::lower::{FnLower, TKY_TAG_BOOL, TKY_TAG_INT};
use crate::wire::{
    LocalId, SimdLocalId, WireSimdBinaryOp, WireSimdBufKind, WireSimdCmpOp, WireSimdConvertOp,
    WireSimdReduceOp, WireSimdShiftOp, WireSimdTestOp, WireSimdTy, WireSimdUnaryOp, WireStmt,
};
use cranelift_codegen::ir::condcodes::{FloatCC, IntCC};
use cranelift_codegen::ir::{
    types, ConstantData, Endianness, InstBuilder, MachMemFlags, Type, Value,
};
use target_lexicon::Architecture;

fn vec_bitcast_flags() -> MachMemFlags {
    MachMemFlags::new().with_endianness(Endianness::Little)
}

pub(crate) fn simd_cl_type(ty: WireSimdTy) -> Type {
    match ty {
        WireSimdTy::I8x16 | WireSimdTy::U8x16 => types::I8X16,
        WireSimdTy::I16x8 | WireSimdTy::U16x8 => types::I16X8,
        WireSimdTy::I32x4 | WireSimdTy::U32x4 => types::I32X4,
        WireSimdTy::I64x2 | WireSimdTy::U64x2 => types::I64X2,
        WireSimdTy::F32x4 => types::F32X4,
        WireSimdTy::F64x2 => types::F64X2,
    }
}

fn lane_int_vec_type(ty: WireSimdTy) -> Type {
    match ty {
        WireSimdTy::I8x16 | WireSimdTy::U8x16 => types::I8X16,
        WireSimdTy::I16x8 | WireSimdTy::U16x8 => types::I16X8,
        WireSimdTy::I32x4 | WireSimdTy::U32x4 | WireSimdTy::F32x4 => types::I32X4,
        WireSimdTy::I64x2 | WireSimdTy::U64x2 | WireSimdTy::F64x2 => types::I64X2,
    }
}

fn lane_scalar_type(ty: WireSimdTy) -> Type {
    match ty {
        WireSimdTy::I8x16 | WireSimdTy::U8x16 => types::I8,
        WireSimdTy::I16x8 | WireSimdTy::U16x8 => types::I16,
        WireSimdTy::I32x4 | WireSimdTy::U32x4 => types::I32,
        WireSimdTy::I64x2 | WireSimdTy::U64x2 => types::I64,
        WireSimdTy::F32x4 => types::F32,
        WireSimdTy::F64x2 => types::F64,
    }
}

fn int_min_max_signed(ty: WireSimdTy) -> (i64, i64) {
    match ty {
        WireSimdTy::I8x16 => (i64::from(i8::MIN), i64::from(i8::MAX)),
        WireSimdTy::I16x8 => (i64::from(i16::MIN), i64::from(i16::MAX)),
        WireSimdTy::I32x4 => (i64::from(i32::MIN), i64::from(i32::MAX)),
        WireSimdTy::I64x2 => (i64::MIN, i64::MAX),
        _ => (0, 0),
    }
}

impl<'a, 'b, 'c> FnLower<'a, 'b, 'c> {
    fn is_aarch64(&self) -> bool {
        matches!(self.compiler.arch, Architecture::Aarch64(_))
    }

    fn bitcast_vec(&mut self, val: Value, target_ty: Type) -> Value {
        let cur_ty = self.builder.func.dfg.value_type(val);
        if cur_ty == target_ty {
            val
        } else {
            self.builder
                .ins()
                .bitcast(target_ty, vec_bitcast_flags(), val)
        }
    }

    fn use_simd(&mut self, id: SimdLocalId, ty: Type) -> Result<Value, String> {
        let var = *self
            .simd_vars
            .get(id)
            .ok_or_else(|| format!("SIMD local index {} out of bounds", id))?;
        let raw = self.builder.use_var(var);
        Ok(self.bitcast_vec(raw, ty))
    }

    fn def_simd(&mut self, id: SimdLocalId, val: Value) -> Result<(), String> {
        let var = *self
            .simd_vars
            .get(id)
            .ok_or_else(|| format!("SIMD local index {} out of bounds", id))?;
        let raw = self.bitcast_vec(val, types::I8X16);
        self.builder.def_var(var, raw);
        Ok(())
    }

    fn scalar_i64_to_lane(&mut self, ty: WireSimdTy, val_i64: Value) -> Value {
        match ty {
            WireSimdTy::I8x16 | WireSimdTy::U8x16 => self.builder.ins().ireduce(types::I8, val_i64),
            WireSimdTy::I16x8 | WireSimdTy::U16x8 => {
                self.builder.ins().ireduce(types::I16, val_i64)
            }
            WireSimdTy::I32x4 | WireSimdTy::U32x4 => {
                self.builder.ins().ireduce(types::I32, val_i64)
            }
            WireSimdTy::I64x2 | WireSimdTy::U64x2 => val_i64,
            WireSimdTy::F32x4 => {
                let bits32 = self.builder.ins().ireduce(types::I32, val_i64);
                self.builder
                    .ins()
                    .bitcast(types::F32, MachMemFlags::new(), bits32)
            }
            WireSimdTy::F64x2 => {
                self.builder
                    .ins()
                    .bitcast(types::F64, MachMemFlags::new(), val_i64)
            }
        }
    }

    fn lane_to_scalar_i64(&mut self, ty: WireSimdTy, lane_val: Value) -> Value {
        match ty {
            WireSimdTy::I8x16 | WireSimdTy::I16x8 | WireSimdTy::I32x4 => {
                self.builder.ins().sextend(types::I64, lane_val)
            }
            WireSimdTy::U8x16 | WireSimdTy::U16x8 | WireSimdTy::U32x4 => {
                self.builder.ins().uextend(types::I64, lane_val)
            }
            WireSimdTy::I64x2 | WireSimdTy::U64x2 => lane_val,
            WireSimdTy::F32x4 => {
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), lane_val);
                self.builder.ins().uextend(types::I64, bits32)
            }
            WireSimdTy::F64x2 => {
                self.builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), lane_val)
            }
        }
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
        let all_ok = self.builder.ins().band(ok1, ok2);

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

    fn lower_simd_mul_i8x16(&mut self, lhs: Value, rhs: Value) -> Value {
        if self.is_aarch64() {
            return self.builder.ins().imul(lhs, rhs);
        }
        // Safe x86_64 lowering: widen to i16x8, multiply, repack even bytes.
        let a_lo = self.builder.ins().uwiden_low(lhs);
        let b_lo = self.builder.ins().uwiden_low(rhs);
        let p_lo = self.builder.ins().imul(a_lo, b_lo);
        let a_hi = self.builder.ins().uwiden_high(lhs);
        let b_hi = self.builder.ins().uwiden_high(rhs);
        let p_hi = self.builder.ins().imul(a_hi, b_hi);
        let p_lo_b = self.bitcast_vec(p_lo, types::I8X16);
        let p_hi_b = self.bitcast_vec(p_hi, types::I8X16);
        let mask_bytes: [u8; 16] = [0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30];
        let imm = self
            .builder
            .func
            .dfg
            .immediates
            .push(ConstantData::from(mask_bytes.as_slice()));
        self.builder.ins().shuffle(p_lo_b, p_hi_b, imm)
    }

    fn lower_simd_sat_32_64(
        &mut self,
        ty: WireSimdTy,
        op: WireSimdBinaryOp,
        lhs: Value,
        rhs: Value,
    ) -> Value {
        let vty = simd_cl_type(ty);
        if self.is_aarch64() {
            return match (op, ty.is_signed()) {
                (WireSimdBinaryOp::AddSat, true) => self.builder.ins().sadd_sat(lhs, rhs),
                (WireSimdBinaryOp::AddSat, false) => self.builder.ins().uadd_sat(lhs, rhs),
                (WireSimdBinaryOp::SubSat, true) => self.builder.ins().ssub_sat(lhs, rhs),
                (WireSimdBinaryOp::SubSat, false) => self.builder.ins().usub_sat(lhs, rhs),
                _ => unreachable!(),
            };
        }

        let scalar_ty = lane_scalar_type(ty);
        let zero_s = self.builder.ins().iconst(scalar_ty, 0);
        let zero_v = self.builder.ins().splat(vty, zero_s);
        let is_add = matches!(op, WireSimdBinaryOp::AddSat);

        if ty.is_signed() {
            let (min_c, max_c) = int_min_max_signed(ty);
            let min_s = self.builder.ins().iconst(scalar_ty, min_c);
            let max_s = self.builder.ins().iconst(scalar_ty, max_c);
            let min_v = self.builder.ins().splat(vty, min_s);
            let max_v = self.builder.ins().splat(vty, max_s);

            let res_raw = if is_add {
                self.builder.ins().iadd(lhs, rhs)
            } else {
                self.builder.ins().isub(lhs, rhs)
            };
            let xor_ab = self.builder.ins().bxor(lhs, rhs);
            let sign_cond = if is_add {
                self.builder
                    .ins()
                    .icmp(IntCC::SignedGreaterThanOrEqual, xor_ab, zero_v)
            } else {
                self.builder
                    .ins()
                    .icmp(IntCC::SignedLessThan, xor_ab, zero_v)
            };
            let xor_ar = self.builder.ins().bxor(lhs, res_raw);
            let flipped = self
                .builder
                .ins()
                .icmp(IntCC::SignedLessThan, xor_ar, zero_v);
            let overflow = self.builder.ins().band(sign_cond, flipped);
            let lhs_neg = self.builder.ins().icmp(IntCC::SignedLessThan, lhs, zero_v);
            let sat_val = self.builder.ins().bitselect(lhs_neg, min_v, max_v);
            self.builder.ins().bitselect(overflow, sat_val, res_raw)
        } else if is_add {
            let ones_s = self.builder.ins().iconst(scalar_ty, -1);
            let ones_v = self.builder.ins().splat(vty, ones_s);
            let sum = self.builder.ins().iadd(lhs, rhs);
            let overflow = self.builder.ins().icmp(IntCC::UnsignedLessThan, sum, lhs);
            self.builder.ins().bitselect(overflow, ones_v, sum)
        } else {
            let diff = self.builder.ins().isub(lhs, rhs);
            let underflow = self.builder.ins().icmp(IntCC::UnsignedLessThan, lhs, rhs);
            self.builder.ins().bitselect(underflow, zero_v, diff)
        }
    }

    fn lower_simd_int_div(&mut self, ty: WireSimdTy, lhs: Value, rhs: Value) -> Value {
        let vty = simd_cl_type(ty);
        let sty = lane_scalar_type(ty);
        let zero_s = self.builder.ins().iconst(sty, 0);
        let one_s = self.builder.ins().iconst(sty, 1);
        let (min_c, _) = int_min_max_signed(ty);
        let min_v = self.builder.ins().iconst(sty, min_c);
        let mut out = self.builder.ins().splat(vty, zero_s);
        for lane in 0..ty.lanes() {
            let a = self.builder.ins().extractlane(lhs, lane);
            let b = self.builder.ins().extractlane(rhs, lane);
            let b_zero = self.builder.ins().icmp_imm_s(IntCC::Equal, b, 0);
            let safe_b = self.builder.ins().select(b_zero, one_s, b);
            let q = if ty.is_signed() {
                let a_min = self.builder.ins().icmp_imm_s(IntCC::Equal, a, min_c);
                let b_neg1 = self.builder.ins().icmp_imm_s(IntCC::Equal, safe_b, -1);
                let is_ov = self.builder.ins().band(a_min, b_neg1);
                let ov_b = self.builder.ins().select(is_ov, one_s, safe_b);
                let raw_q = self.builder.ins().sdiv(a, ov_b);
                self.builder.ins().select(is_ov, min_v, raw_q)
            } else {
                self.builder.ins().udiv(a, safe_b)
            };
            let final_q = self.builder.ins().select(b_zero, zero_s, q);
            out = self.builder.ins().insertlane(out, final_q, lane);
        }
        out
    }

    fn lower_simd_binary(
        &mut self,
        ty: WireSimdTy,
        op: WireSimdBinaryOp,
        lhs: Value,
        rhs: Value,
    ) -> Result<Value, String> {
        let res = match op {
            WireSimdBinaryOp::Add => {
                if ty.is_float() {
                    self.builder.ins().fadd(lhs, rhs)
                } else {
                    self.builder.ins().iadd(lhs, rhs)
                }
            }
            WireSimdBinaryOp::Sub => {
                if ty.is_float() {
                    self.builder.ins().fsub(lhs, rhs)
                } else {
                    self.builder.ins().isub(lhs, rhs)
                }
            }
            WireSimdBinaryOp::Mul => {
                if ty.is_float() {
                    self.builder.ins().fmul(lhs, rhs)
                } else if matches!(ty, WireSimdTy::I8x16 | WireSimdTy::U8x16) {
                    self.lower_simd_mul_i8x16(lhs, rhs)
                } else {
                    self.builder.ins().imul(lhs, rhs)
                }
            }
            WireSimdBinaryOp::Div => {
                if ty.is_float() {
                    self.builder.ins().fdiv(lhs, rhs)
                } else {
                    self.lower_simd_int_div(ty, lhs, rhs)
                }
            }
            WireSimdBinaryOp::AddSat => match ty {
                WireSimdTy::I8x16 | WireSimdTy::I16x8 => self.builder.ins().sadd_sat(lhs, rhs),
                WireSimdTy::U8x16 | WireSimdTy::U16x8 => self.builder.ins().uadd_sat(lhs, rhs),
                WireSimdTy::I32x4 | WireSimdTy::U32x4 | WireSimdTy::I64x2 | WireSimdTy::U64x2 => {
                    self.lower_simd_sat_32_64(ty, op, lhs, rhs)
                }
                WireSimdTy::F32x4 | WireSimdTy::F64x2 => {
                    return Err("AddSat is not valid for float SIMD types".to_string());
                }
            },
            WireSimdBinaryOp::SubSat => match ty {
                WireSimdTy::I8x16 | WireSimdTy::I16x8 => self.builder.ins().ssub_sat(lhs, rhs),
                WireSimdTy::U8x16 | WireSimdTy::U16x8 => self.builder.ins().usub_sat(lhs, rhs),
                WireSimdTy::I32x4 | WireSimdTy::U32x4 | WireSimdTy::I64x2 | WireSimdTy::U64x2 => {
                    self.lower_simd_sat_32_64(ty, op, lhs, rhs)
                }
                WireSimdTy::F32x4 | WireSimdTy::F64x2 => {
                    return Err("SubSat is not valid for float SIMD types".to_string());
                }
            },
            WireSimdBinaryOp::Min => {
                if ty.is_float() {
                    self.builder.ins().fmin(lhs, rhs)
                } else if ty.is_signed() {
                    self.builder.ins().smin(lhs, rhs)
                } else {
                    self.builder.ins().umin(lhs, rhs)
                }
            }
            WireSimdBinaryOp::Max => {
                if ty.is_float() {
                    self.builder.ins().fmax(lhs, rhs)
                } else if ty.is_signed() {
                    self.builder.ins().smax(lhs, rhs)
                } else {
                    self.builder.ins().umax(lhs, rhs)
                }
            }
            WireSimdBinaryOp::And => {
                let a = self.bitcast_vec(lhs, types::I8X16);
                let b = self.bitcast_vec(rhs, types::I8X16);
                let r = self.builder.ins().band(a, b);
                self.bitcast_vec(r, simd_cl_type(ty))
            }
            WireSimdBinaryOp::Or => {
                let a = self.bitcast_vec(lhs, types::I8X16);
                let b = self.bitcast_vec(rhs, types::I8X16);
                let r = self.builder.ins().bor(a, b);
                self.bitcast_vec(r, simd_cl_type(ty))
            }
            WireSimdBinaryOp::Xor => {
                let a = self.bitcast_vec(lhs, types::I8X16);
                let b = self.bitcast_vec(rhs, types::I8X16);
                let r = self.builder.ins().bxor(a, b);
                self.bitcast_vec(r, simd_cl_type(ty))
            }
            WireSimdBinaryOp::Swizzle => {
                if !matches!(ty, WireSimdTy::I8x16 | WireSimdTy::U8x16) {
                    return Err("Swizzle requires I8x16 or U8x16".to_string());
                }
                self.builder.ins().swizzle(lhs, rhs)
            }
        };
        Ok(res)
    }

    fn lower_simd_reduce_add(&mut self, ty: WireSimdTy, vec: Value) -> Value {
        match ty {
            WireSimdTy::I8x16 => {
                let lo16 = self.builder.ins().swiden_low(vec);
                let hi16 = self.builder.ins().swiden_high(vec);
                let s16 = self.builder.ins().iadd(lo16, hi16);
                let lo32 = self.builder.ins().swiden_low(s16);
                let hi32 = self.builder.ins().swiden_high(s16);
                let s32 = self.builder.ins().iadd(lo32, hi32);
                let lo64 = self.builder.ins().swiden_low(s32);
                let hi64 = self.builder.ins().swiden_high(s32);
                let s64 = self.builder.ins().iadd(lo64, hi64);
                let l0 = self.builder.ins().extractlane(s64, 0);
                let l1 = self.builder.ins().extractlane(s64, 1);
                self.builder.ins().iadd(l0, l1)
            }
            WireSimdTy::U8x16 => {
                let lo16 = self.builder.ins().uwiden_low(vec);
                let hi16 = self.builder.ins().uwiden_high(vec);
                let s16 = self.builder.ins().iadd(lo16, hi16);
                let lo32 = self.builder.ins().uwiden_low(s16);
                let hi32 = self.builder.ins().uwiden_high(s16);
                let s32 = self.builder.ins().iadd(lo32, hi32);
                let lo64 = self.builder.ins().uwiden_low(s32);
                let hi64 = self.builder.ins().uwiden_high(s32);
                let s64 = self.builder.ins().iadd(lo64, hi64);
                let l0 = self.builder.ins().extractlane(s64, 0);
                let l1 = self.builder.ins().extractlane(s64, 1);
                self.builder.ins().iadd(l0, l1)
            }
            WireSimdTy::I16x8 => {
                let lo32 = self.builder.ins().swiden_low(vec);
                let hi32 = self.builder.ins().swiden_high(vec);
                let s32 = self.builder.ins().iadd(lo32, hi32);
                let lo64 = self.builder.ins().swiden_low(s32);
                let hi64 = self.builder.ins().swiden_high(s32);
                let s64 = self.builder.ins().iadd(lo64, hi64);
                let l0 = self.builder.ins().extractlane(s64, 0);
                let l1 = self.builder.ins().extractlane(s64, 1);
                self.builder.ins().iadd(l0, l1)
            }
            WireSimdTy::U16x8 => {
                let lo32 = self.builder.ins().uwiden_low(vec);
                let hi32 = self.builder.ins().uwiden_high(vec);
                let s32 = self.builder.ins().iadd(lo32, hi32);
                let lo64 = self.builder.ins().uwiden_low(s32);
                let hi64 = self.builder.ins().uwiden_high(s32);
                let s64 = self.builder.ins().iadd(lo64, hi64);
                let l0 = self.builder.ins().extractlane(s64, 0);
                let l1 = self.builder.ins().extractlane(s64, 1);
                self.builder.ins().iadd(l0, l1)
            }
            WireSimdTy::I32x4 => {
                let lo64 = self.builder.ins().swiden_low(vec);
                let hi64 = self.builder.ins().swiden_high(vec);
                let s64 = self.builder.ins().iadd(lo64, hi64);
                let l0 = self.builder.ins().extractlane(s64, 0);
                let l1 = self.builder.ins().extractlane(s64, 1);
                self.builder.ins().iadd(l0, l1)
            }
            WireSimdTy::U32x4 => {
                let lo64 = self.builder.ins().uwiden_low(vec);
                let hi64 = self.builder.ins().uwiden_high(vec);
                let s64 = self.builder.ins().iadd(lo64, hi64);
                let l0 = self.builder.ins().extractlane(s64, 0);
                let l1 = self.builder.ins().extractlane(s64, 1);
                self.builder.ins().iadd(l0, l1)
            }
            WireSimdTy::I64x2 | WireSimdTy::U64x2 => {
                let l0 = self.builder.ins().extractlane(vec, 0);
                let l1 = self.builder.ins().extractlane(vec, 1);
                self.builder.ins().iadd(l0, l1)
            }
            WireSimdTy::F32x4 => {
                let l0 = self.builder.ins().extractlane(vec, 0);
                let l1 = self.builder.ins().extractlane(vec, 1);
                let l2 = self.builder.ins().extractlane(vec, 2);
                let l3 = self.builder.ins().extractlane(vec, 3);
                let s01 = self.builder.ins().fadd(l0, l1);
                let s23 = self.builder.ins().fadd(l2, l3);
                let sum = self.builder.ins().fadd(s01, s23);
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), sum);
                self.builder.ins().uextend(types::I64, bits32)
            }
            WireSimdTy::F64x2 => {
                let l0 = self.builder.ins().extractlane(vec, 0);
                let l1 = self.builder.ins().extractlane(vec, 1);
                let sum = self.builder.ins().fadd(l0, l1);
                self.builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), sum)
            }
        }
    }

    fn lower_simd_dot(&mut self, ty: WireSimdTy, lhs: Value, rhs: Value) -> Value {
        match ty {
            WireSimdTy::I8x16 => {
                let al = self.builder.ins().swiden_low(lhs);
                let bl = self.builder.ins().swiden_low(rhs);
                let pl = self.builder.ins().imul(al, bl);
                let ah = self.builder.ins().swiden_high(lhs);
                let bh = self.builder.ins().swiden_high(rhs);
                let ph = self.builder.ins().imul(ah, bh);
                let pl_l = self.builder.ins().swiden_low(pl);
                let pl_h = self.builder.ins().swiden_high(pl);
                let ph_l = self.builder.ins().swiden_low(ph);
                let ph_h = self.builder.ins().swiden_high(ph);
                let s0 = self.builder.ins().iadd(pl_l, pl_h);
                let s1 = self.builder.ins().iadd(ph_l, ph_h);
                let s32 = self.builder.ins().iadd(s0, s1);
                self.lower_simd_reduce_add(WireSimdTy::I32x4, s32)
            }
            WireSimdTy::U8x16 => {
                let al = self.builder.ins().uwiden_low(lhs);
                let bl = self.builder.ins().uwiden_low(rhs);
                let pl = self.builder.ins().imul(al, bl);
                let ah = self.builder.ins().uwiden_high(lhs);
                let bh = self.builder.ins().uwiden_high(rhs);
                let ph = self.builder.ins().imul(ah, bh);
                let pl_l = self.builder.ins().uwiden_low(pl);
                let pl_h = self.builder.ins().uwiden_high(pl);
                let ph_l = self.builder.ins().uwiden_low(ph);
                let ph_h = self.builder.ins().uwiden_high(ph);
                let s0 = self.builder.ins().iadd(pl_l, pl_h);
                let s1 = self.builder.ins().iadd(ph_l, ph_h);
                let s32 = self.builder.ins().iadd(s0, s1);
                self.lower_simd_reduce_add(WireSimdTy::U32x4, s32)
            }
            WireSimdTy::I16x8 => {
                let al = self.builder.ins().swiden_low(lhs);
                let bl = self.builder.ins().swiden_low(rhs);
                let pl = self.builder.ins().imul(al, bl);
                let ah = self.builder.ins().swiden_high(lhs);
                let bh = self.builder.ins().swiden_high(rhs);
                let ph = self.builder.ins().imul(ah, bh);
                let s32 = self.builder.ins().iadd(pl, ph);
                self.lower_simd_reduce_add(WireSimdTy::I32x4, s32)
            }
            WireSimdTy::U16x8 => {
                let al = self.builder.ins().uwiden_low(lhs);
                let bl = self.builder.ins().uwiden_low(rhs);
                let pl = self.builder.ins().imul(al, bl);
                let ah = self.builder.ins().uwiden_high(lhs);
                let bh = self.builder.ins().uwiden_high(rhs);
                let ph = self.builder.ins().imul(ah, bh);
                let pl_l = self.builder.ins().uwiden_low(pl);
                let pl_h = self.builder.ins().uwiden_high(pl);
                let ph_l = self.builder.ins().uwiden_low(ph);
                let ph_h = self.builder.ins().uwiden_high(ph);
                let s0 = self.builder.ins().iadd(pl_l, pl_h);
                let s1 = self.builder.ins().iadd(ph_l, ph_h);
                let s64 = self.builder.ins().iadd(s0, s1);
                self.lower_simd_reduce_add(WireSimdTy::U64x2, s64)
            }
            WireSimdTy::I32x4 => {
                let al = self.builder.ins().swiden_low(lhs);
                let bl = self.builder.ins().swiden_low(rhs);
                let pl = self.builder.ins().imul(al, bl);
                let ah = self.builder.ins().swiden_high(lhs);
                let bh = self.builder.ins().swiden_high(rhs);
                let ph = self.builder.ins().imul(ah, bh);
                let s64 = self.builder.ins().iadd(pl, ph);
                self.lower_simd_reduce_add(WireSimdTy::I64x2, s64)
            }
            WireSimdTy::U32x4 => {
                let al = self.builder.ins().uwiden_low(lhs);
                let bl = self.builder.ins().uwiden_low(rhs);
                let pl = self.builder.ins().imul(al, bl);
                let ah = self.builder.ins().uwiden_high(lhs);
                let bh = self.builder.ins().uwiden_high(rhs);
                let ph = self.builder.ins().imul(ah, bh);
                let s64 = self.builder.ins().iadd(pl, ph);
                self.lower_simd_reduce_add(WireSimdTy::U64x2, s64)
            }
            WireSimdTy::I64x2 | WireSimdTy::U64x2 => {
                let prod = self.builder.ins().imul(lhs, rhs);
                self.lower_simd_reduce_add(ty, prod)
            }
            WireSimdTy::F32x4 => {
                let prod = self.builder.ins().fmul(lhs, rhs);
                self.lower_simd_reduce_add(WireSimdTy::F32x4, prod)
            }
            WireSimdTy::F64x2 => {
                let prod = self.builder.ins().fmul(lhs, rhs);
                self.lower_simd_reduce_add(WireSimdTy::F64x2, prod)
            }
        }
    }

    pub(crate) fn lower_simd_stmt(&mut self, stmt: &WireStmt) -> Result<(), String> {
        let p = self.ptr_ty();
        match stmt {
            WireStmt::SimdSplat { dst, ty, scalar } => {
                let s_i64 = self.load_i64(*scalar);
                let lane = self.scalar_i64_to_lane(*ty, s_i64);
                let v = self.builder.ins().splat(simd_cl_type(*ty), lane);
                self.def_simd(*dst, v)?;
            }
            WireStmt::SimdConst { dst, ty, bytes } => {
                let c = self
                    .builder
                    .func
                    .dfg
                    .constants
                    .insert(ConstantData::from(bytes.as_slice()));
                let v = self.builder.ins().vconst(simd_cl_type(*ty), c);
                self.def_simd(*dst, v)?;
            }
            WireStmt::SimdExtractLane { dst, ty, vec, lane } => {
                if *lane >= ty.lanes() {
                    return Err(format!(
                        "SimdExtractLane index {} out of range for {:?}",
                        lane, ty
                    ));
                }
                let v = self.use_simd(*vec, simd_cl_type(*ty))?;
                let lv = self.builder.ins().extractlane(v, *lane);
                let s_i64 = self.lane_to_scalar_i64(*ty, lv);
                self.store_primitive(*dst, TKY_TAG_INT, s_i64);
            }
            WireStmt::SimdInsertLane {
                dst,
                ty,
                vec,
                scalar,
                lane,
            } => {
                if *lane >= ty.lanes() {
                    return Err(format!(
                        "SimdInsertLane index {} out of range for {:?}",
                        lane, ty
                    ));
                }
                let v = self.use_simd(*vec, simd_cl_type(*ty))?;
                let s_i64 = self.load_i64(*scalar);
                let lv = self.scalar_i64_to_lane(*ty, s_i64);
                let nv = self.builder.ins().insertlane(v, lv, *lane);
                self.def_simd(*dst, nv)?;
            }
            WireStmt::SimdLoad {
                dst,
                ty,
                buf_kind,
                buf,
                byte_offset,
                aligned,
            } => {
                let addr = self.emit_bounds_checked_addr(*buf_kind, *buf, *byte_offset, 16);
                let flags = if *aligned {
                    MachMemFlags::trusted()
                } else {
                    MachMemFlags::new().with_notrap()
                };
                let v = self.builder.ins().load(simd_cl_type(*ty), flags, addr, 0);
                self.def_simd(*dst, v)?;
            }
            WireStmt::SimdStore {
                ty,
                buf_kind,
                buf,
                byte_offset,
                src,
                aligned,
            } => {
                let addr = self.emit_bounds_checked_addr(*buf_kind, *buf, *byte_offset, 16);
                let v = self.use_simd(*src, simd_cl_type(*ty))?;
                let flags = if *aligned {
                    MachMemFlags::trusted()
                } else {
                    MachMemFlags::new().with_notrap()
                };
                self.builder.ins().store(flags, v, addr, 0);
            }
            WireStmt::SimdScalarLoad {
                dst,
                ty,
                buf_kind,
                buf,
                byte_offset,
            } => {
                let addr =
                    self.emit_bounds_checked_addr(*buf_kind, *buf, *byte_offset, ty.lane_bytes());
                let sty = lane_scalar_type(*ty);
                let lv = self
                    .builder
                    .ins()
                    .load(sty, MachMemFlags::new().with_notrap(), addr, 0);
                let s_i64 = self.lane_to_scalar_i64(*ty, lv);
                self.store_primitive(*dst, TKY_TAG_INT, s_i64);
            }
            WireStmt::SimdScalarStore {
                ty,
                buf_kind,
                buf,
                byte_offset,
                src,
            } => {
                let addr =
                    self.emit_bounds_checked_addr(*buf_kind, *buf, *byte_offset, ty.lane_bytes());
                let s_i64 = self.load_i64(*src);
                let lv = self.scalar_i64_to_lane(*ty, s_i64);
                self.builder
                    .ins()
                    .store(MachMemFlags::new().with_notrap(), lv, addr, 0);
            }
            WireStmt::SimdUnary { dst, ty, unop, src } => {
                let vty = simd_cl_type(*ty);
                let v = self.use_simd(*src, vty)?;
                let res = match unop {
                    WireSimdUnaryOp::Neg => {
                        if ty.is_float() {
                            self.builder.ins().fneg(v)
                        } else {
                            self.builder.ins().ineg(v)
                        }
                    }
                    WireSimdUnaryOp::Abs => {
                        if ty.is_float() {
                            self.builder.ins().fabs(v)
                        } else if ty.is_signed() {
                            self.builder.ins().iabs(v)
                        } else {
                            v
                        }
                    }
                    WireSimdUnaryOp::Sqrt => {
                        if !ty.is_float() {
                            return Err("Sqrt requires F32x4 or F64x2".to_string());
                        }
                        self.builder.ins().sqrt(v)
                    }
                    WireSimdUnaryOp::Not => {
                        let b = self.bitcast_vec(v, types::I8X16);
                        let nb = self.builder.ins().bnot(b);
                        self.bitcast_vec(nb, vty)
                    }
                };
                self.def_simd(*dst, res)?;
            }
            WireStmt::SimdBinary {
                dst,
                ty,
                binop,
                lhs,
                rhs,
            } => {
                let vty = simd_cl_type(*ty);
                let lv = self.use_simd(*lhs, vty)?;
                let rv = self.use_simd(*rhs, vty)?;
                let res = self.lower_simd_binary(*ty, *binop, lv, rv)?;
                self.def_simd(*dst, res)?;
            }
            WireStmt::SimdShift {
                dst,
                ty,
                shiftop,
                vec,
                shift,
            } => {
                if ty.is_float() {
                    return Err("SimdShift is not valid for float SIMD types".to_string());
                }
                let vty = simd_cl_type(*ty);
                let v = self.use_simd(*vec, vty)?;
                let amt_i64 = self.load_i64(*shift);
                let amt_i32 = self.builder.ins().ireduce(types::I32, amt_i64);
                let res = match shiftop {
                    WireSimdShiftOp::Shl => self.builder.ins().ishl(v, amt_i32),
                    WireSimdShiftOp::Sshr => self.builder.ins().sshr(v, amt_i32),
                    WireSimdShiftOp::Ushr => self.builder.ins().ushr(v, amt_i32),
                };
                self.def_simd(*dst, res)?;
            }
            WireStmt::SimdBitselect {
                dst,
                ty,
                mask,
                on_true,
                on_false,
            } => {
                let mv = self.use_simd(*mask, types::I8X16)?;
                let tv = self.use_simd(*on_true, types::I8X16)?;
                let fv = self.use_simd(*on_false, types::I8X16)?;
                let res = self.builder.ins().bitselect(mv, tv, fv);
                let typed = self.bitcast_vec(res, simd_cl_type(*ty));
                self.def_simd(*dst, typed)?;
            }
            WireStmt::SimdCmp {
                dst,
                ty,
                cond,
                lhs,
                rhs,
            } => {
                let vty = simd_cl_type(*ty);
                let lv = self.use_simd(*lhs, vty)?;
                let rv = self.use_simd(*rhs, vty)?;
                let mask = if ty.is_float() {
                    let cc = match cond {
                        WireSimdCmpOp::Eq => FloatCC::Equal,
                        WireSimdCmpOp::Ne => FloatCC::NotEqual,
                        WireSimdCmpOp::Lt => FloatCC::LessThan,
                        WireSimdCmpOp::Le => FloatCC::LessThanOrEqual,
                        WireSimdCmpOp::Gt => FloatCC::GreaterThan,
                        WireSimdCmpOp::Ge => FloatCC::GreaterThanOrEqual,
                    };
                    self.builder.ins().fcmp(cc, lv, rv)
                } else {
                    let signed = ty.is_signed();
                    let cc = match cond {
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
                    self.builder.ins().icmp(cc, lv, rv)
                };
                self.def_simd(*dst, mask)?;
            }
            WireStmt::SimdTest {
                dst,
                ty,
                testop,
                src,
            } => match testop {
                WireSimdTestOp::Bitmask => {
                    let v = self.use_simd(*src, lane_int_vec_type(*ty))?;
                    let bits32 = self.builder.ins().vhigh_bits(types::I32, v);
                    let bits64 = self.builder.ins().uextend(types::I64, bits32);
                    self.store_primitive(*dst, TKY_TAG_INT, bits64);
                }
                WireSimdTestOp::AnyTrue => {
                    let v = self.use_simd(*src, types::I8X16)?;
                    let b = self.builder.ins().vany_true(v);
                    let ext = self.builder.ins().uextend(types::I64, b);
                    self.store_primitive(*dst, TKY_TAG_BOOL, ext);
                }
                WireSimdTestOp::AllTrue => {
                    let v = self.use_simd(*src, lane_int_vec_type(*ty))?;
                    let b = self.builder.ins().vall_true(v);
                    let ext = self.builder.ins().uextend(types::I64, b);
                    self.store_primitive(*dst, TKY_TAG_BOOL, ext);
                }
            },
            WireStmt::SimdReduce {
                dst,
                ty,
                reduceop,
                lhs,
                rhs,
            } => {
                let vty = simd_cl_type(*ty);
                let lv = self.use_simd(*lhs, vty)?;
                let out_i64 = match reduceop {
                    WireSimdReduceOp::ReduceAdd => self.lower_simd_reduce_add(*ty, lv),
                    WireSimdReduceOp::Dot => {
                        let rhs_id =
                            rhs.ok_or_else(|| "SimdReduce::Dot requires rhs vector".to_string())?;
                        let rv = self.use_simd(rhs_id, vty)?;
                        self.lower_simd_dot(*ty, lv, rv)
                    }
                };
                self.store_primitive(*dst, TKY_TAG_INT, out_i64);
            }
            WireStmt::SimdConvert { dst, cvtop, src } => {
                let res = match cvtop {
                    WireSimdConvertOp::I32x4ToF32x4 => {
                        let v = self.use_simd(*src, types::I32X4)?;
                        self.builder.ins().fcvt_from_sint(types::F32X4, v)
                    }
                    WireSimdConvertOp::U32x4ToF32x4 => {
                        let v = self.use_simd(*src, types::I32X4)?;
                        self.builder.ins().fcvt_from_uint(types::F32X4, v)
                    }
                    WireSimdConvertOp::F32x4ToI32x4Sat => {
                        let v = self.use_simd(*src, types::F32X4)?;
                        self.builder.ins().fcvt_to_sint_sat(types::I32X4, v)
                    }
                    WireSimdConvertOp::F32x4ToU32x4Sat => {
                        let v = self.use_simd(*src, types::F32X4)?;
                        self.builder.ins().fcvt_to_uint_sat(types::I32X4, v)
                    }
                    WireSimdConvertOp::I8x16WidenLowToI16x8 => {
                        let v = self.use_simd(*src, types::I8X16)?;
                        self.builder.ins().swiden_low(v)
                    }
                    WireSimdConvertOp::I8x16WidenHighToI16x8 => {
                        let v = self.use_simd(*src, types::I8X16)?;
                        self.builder.ins().swiden_high(v)
                    }
                    WireSimdConvertOp::U8x16WidenLowToU16x8 => {
                        let v = self.use_simd(*src, types::I8X16)?;
                        self.builder.ins().uwiden_low(v)
                    }
                    WireSimdConvertOp::U8x16WidenHighToU16x8 => {
                        let v = self.use_simd(*src, types::I8X16)?;
                        self.builder.ins().uwiden_high(v)
                    }
                    WireSimdConvertOp::I16x8WidenLowToI32x4 => {
                        let v = self.use_simd(*src, types::I16X8)?;
                        self.builder.ins().swiden_low(v)
                    }
                    WireSimdConvertOp::I16x8WidenHighToI32x4 => {
                        let v = self.use_simd(*src, types::I16X8)?;
                        self.builder.ins().swiden_high(v)
                    }
                    WireSimdConvertOp::U16x8WidenLowToU32x4 => {
                        let v = self.use_simd(*src, types::I16X8)?;
                        self.builder.ins().uwiden_low(v)
                    }
                    WireSimdConvertOp::U16x8WidenHighToU32x4 => {
                        let v = self.use_simd(*src, types::I16X8)?;
                        self.builder.ins().uwiden_high(v)
                    }
                    WireSimdConvertOp::I32x4WidenLowToI64x2 => {
                        let v = self.use_simd(*src, types::I32X4)?;
                        self.builder.ins().swiden_low(v)
                    }
                    WireSimdConvertOp::I32x4WidenHighToI64x2 => {
                        let v = self.use_simd(*src, types::I32X4)?;
                        self.builder.ins().swiden_high(v)
                    }
                    WireSimdConvertOp::U32x4WidenLowToU64x2 => {
                        let v = self.use_simd(*src, types::I32X4)?;
                        self.builder.ins().uwiden_low(v)
                    }
                    WireSimdConvertOp::U32x4WidenHighToU64x2 => {
                        let v = self.use_simd(*src, types::I32X4)?;
                        self.builder.ins().uwiden_high(v)
                    }
                };
                self.def_simd(*dst, res)?;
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
