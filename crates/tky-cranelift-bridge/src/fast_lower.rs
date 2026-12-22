use crate::lower::{
    FastFnSig, ProgramCompiler, TKY_DONE_CANCELLED, TKY_DONE_OK, TKY_TAG_BOOL, TKY_TAG_F32,
    TKY_TAG_F64, TKY_TAG_INT, TKY_TAG_OBJ,
};
use crate::wire::{
    LocalId, MirWireFn as MirFn, WireBinOp as BinOp, WireBoxKind as BoxKind,
    WireBuiltinOp as BuiltinOp, WirePatCond as MirPatCond, WirePlace as MirPlace,
    WireStmt as MirStmt, WireUnOp as UnOp, WireValTy as ValTy,
};
use cranelift_codegen::ir::condcodes::IntCC;
use cranelift_codegen::ir::{
    types, Block, FuncRef, InstBuilder, MachMemFlags, StackSlot, StackSlotData, StackSlotKind,
    Type, Value,
};
use cranelift_frontend::{FunctionBuilder, Variable};
use std::collections::BTreeMap;

const VAL_SIZE: u32 = 16;

pub(crate) fn val_ty_cranelift(vt: ValTy, ptr_ty: Type) -> Type {
    match vt {
        ValTy::Int => types::I64,
        ValTy::Bool => types::I8,
        ValTy::Unit => types::I32,
        ValTy::Obj => ptr_ty,
        ValTy::Val => ptr_ty,
        ValTy::I8 | ValTy::U8 => types::I8,
        ValTy::I16 | ValTy::U16 => types::I16,
        ValTy::I32 | ValTy::U32 => types::I32,
        ValTy::U64 => types::I64,
        ValTy::F32 => types::F32,
        ValTy::F64 => types::F64,
    }
}

pub(crate) fn val_ret_cranelift(vt: ValTy, ptr_ty: Type) -> Option<Type> {
    match vt {
        ValTy::Unit => None,
        ValTy::Int | ValTy::U64 => Some(types::I64),
        ValTy::Bool | ValTy::I8 | ValTy::U8 => Some(types::I8),
        ValTy::I16 | ValTy::U16 => Some(types::I16),
        ValTy::I32 | ValTy::U32 => Some(types::I32),
        ValTy::F32 => Some(types::F32),
        ValTy::F64 => Some(types::F64),
        ValTy::Obj => Some(ptr_ty),
        ValTy::Val => Some(ptr_ty),
    }
}

pub(crate) fn emit_inline_safepoint_fuel(
    builder: &mut FunctionBuilder<'_>,
    ctx_val: Value,
    slow_fref: FuncRef,
    cancel_block: Block,
) {
    let fuel = builder
        .ins()
        .load(types::I32, MachMemFlags::trusted(), ctx_val, 24);
    let next = builder.ins().iadd_imm_s(fuel, -1);
    builder
        .ins()
        .store(MachMemFlags::trusted(), next, ctx_val, 24);
    let need_slow = builder
        .ins()
        .icmp_imm_s(IntCC::SignedLessThanOrEqual, next, 0);
    let slow_blk = builder.create_block();
    let cont_blk = builder.create_block();
    builder.ins().brif(need_slow, slow_blk, &[], cont_blk, &[]);

    builder.switch_to_block(slow_blk);
    builder.seal_block(slow_blk);
    let call = builder.ins().call(slow_fref, &[ctx_val]);
    let st = builder.inst_results(call)[0];
    let ok = builder.ins().icmp_imm_s(IntCC::Equal, st, TKY_DONE_OK);
    builder.ins().brif(ok, cont_blk, &[], cancel_block, &[]);

    builder.switch_to_block(cont_blk);
    builder.seal_block(cont_blk);
}

pub(crate) fn emit_checked_div_mod(
    builder: &mut FunctionBuilder<'_>,
    trap_fref: FuncRef,
    lhs: Value,
    rhs: Value,
    is_div: bool,
    is_safe: bool,
) -> Value {
    if !is_safe {
        let is_zero = builder.ins().icmp_imm_s(IntCC::Equal, rhs, 0);
        let trap_blk = builder.create_block();
        let ok_blk = builder.create_block();
        builder.ins().brif(is_zero, trap_blk, &[], ok_blk, &[]);
        builder.switch_to_block(trap_blk);
        builder.seal_block(trap_blk);
        builder.ins().call(trap_fref, &[]);
        builder
            .ins()
            .trap(cranelift_codegen::ir::TrapCode::user(1).unwrap());
        builder.switch_to_block(ok_blk);
        builder.seal_block(ok_blk);
    }
    let is_min = builder.ins().icmp_imm_s(IntCC::Equal, lhs, i64::MIN);
    let is_neg1 = builder.ins().icmp_imm_s(IntCC::Equal, rhs, -1);
    let is_ovf = builder.ins().band(is_min, is_neg1);
    let ovf_blk = builder.create_block();
    let compute_blk = builder.create_block();
    let done_blk = builder.create_block();
    builder.append_block_param(done_blk, types::I64);
    builder.ins().brif(is_ovf, ovf_blk, &[], compute_blk, &[]);

    builder.switch_to_block(ovf_blk);
    builder.seal_block(ovf_blk);
    let ovf_v = if is_div {
        builder.ins().iconst(types::I64, i64::MIN)
    } else {
        builder.ins().iconst(types::I64, 0)
    };
    builder.ins().jump(done_blk, &[ovf_v.into()]);

    builder.switch_to_block(compute_blk);
    builder.seal_block(compute_blk);
    let res = if is_div {
        builder.ins().sdiv(lhs, rhs)
    } else {
        builder.ins().srem(lhs, rhs)
    };
    builder.ins().jump(done_blk, &[res.into()]);

    builder.switch_to_block(done_blk);
    builder.seal_block(done_blk);
    builder.block_params(done_blk)[0]
}

pub(crate) fn emit_bounds_check(
    builder: &mut FunctionBuilder<'_>,
    trap_fref: FuncRef,
    kind_ptr: Value,
    idx: Value,
    len: Value,
) {
    let oob = builder
        .ins()
        .icmp(IntCC::UnsignedGreaterThanOrEqual, idx, len);
    let trap_blk = builder.create_block();
    let ok_blk = builder.create_block();
    builder.ins().brif(oob, trap_blk, &[], ok_blk, &[]);
    builder.switch_to_block(trap_blk);
    builder.seal_block(trap_blk);
    builder.ins().call(trap_fref, &[kind_ptr, idx, len]);
    builder
        .ins()
        .trap(cranelift_codegen::ir::TrapCode::user(2).unwrap());
    builder.switch_to_block(ok_blk);
    builder.seal_block(ok_blk);
}

pub(crate) fn emit_retain_obj_inline(
    builder: &mut FunctionBuilder<'_>,
    obj: Value,
    shared_retain_fref: FuncRef,
) {
    let not_null = builder.ins().icmp_imm_s(IntCC::NotEqual, obj, 0);
    let check_blk = builder.create_block();
    let local_blk = builder.create_block();
    let non_local_blk = builder.create_block();
    let shared_blk = builder.create_block();
    let cont_blk = builder.create_block();
    builder.ins().brif(not_null, check_blk, &[], cont_blk, &[]);

    builder.switch_to_block(check_blk);
    builder.seal_block(check_blk);
    let shared = builder
        .ins()
        .load(types::I8, MachMemFlags::trusted(), obj, -16);
    let is_local = builder.ins().icmp_imm_s(IntCC::Equal, shared, 0);
    builder
        .ins()
        .brif(is_local, local_blk, &[], non_local_blk, &[]);

    builder.switch_to_block(local_blk);
    builder.seal_block(local_blk);
    let rc = builder
        .ins()
        .load(types::I64, MachMemFlags::trusted(), obj, 0);
    let next = builder.ins().iadd_imm_s(rc, 1);
    builder.ins().store(MachMemFlags::trusted(), next, obj, 0);
    builder.ins().jump(cont_blk, &[]);

    builder.switch_to_block(non_local_blk);
    builder.seal_block(non_local_blk);
    let is_atomic = builder.ins().icmp_imm_s(IntCC::Equal, shared, 1);
    builder
        .ins()
        .brif(is_atomic, shared_blk, &[], cont_blk, &[]);

    builder.switch_to_block(shared_blk);
    builder.seal_block(shared_blk);
    builder.ins().call(shared_retain_fref, &[obj]);
    builder.ins().jump(cont_blk, &[]);

    builder.switch_to_block(cont_blk);
    builder.seal_block(cont_blk);
}

pub(crate) fn emit_release_obj_inline(
    builder: &mut FunctionBuilder<'_>,
    obj: Value,
    drop_fref: FuncRef,
    shared_release_fref: FuncRef,
) {
    let not_null = builder.ins().icmp_imm_s(IntCC::NotEqual, obj, 0);
    let check_blk = builder.create_block();
    let local_blk = builder.create_block();
    let non_local_blk = builder.create_block();
    let drop_blk = builder.create_block();
    let shared_blk = builder.create_block();
    let cont_blk = builder.create_block();
    builder.ins().brif(not_null, check_blk, &[], cont_blk, &[]);

    builder.switch_to_block(check_blk);
    builder.seal_block(check_blk);
    let shared = builder
        .ins()
        .load(types::I8, MachMemFlags::trusted(), obj, -16);
    let is_local = builder.ins().icmp_imm_s(IntCC::Equal, shared, 0);
    builder
        .ins()
        .brif(is_local, local_blk, &[], non_local_blk, &[]);

    builder.switch_to_block(local_blk);
    builder.seal_block(local_blk);
    let rc = builder
        .ins()
        .load(types::I64, MachMemFlags::trusted(), obj, 0);
    let next = builder.ins().iadd_imm_s(rc, -1);
    builder.ins().store(MachMemFlags::trusted(), next, obj, 0);
    let is_zero = builder.ins().icmp_imm_s(IntCC::Equal, next, 0);
    builder.ins().brif(is_zero, drop_blk, &[], cont_blk, &[]);

    builder.switch_to_block(drop_blk);
    builder.seal_block(drop_blk);
    builder.ins().call(drop_fref, &[obj]);
    builder.ins().jump(cont_blk, &[]);

    builder.switch_to_block(non_local_blk);
    builder.seal_block(non_local_blk);
    let is_atomic = builder.ins().icmp_imm_s(IntCC::Equal, shared, 1);
    builder
        .ins()
        .brif(is_atomic, shared_blk, &[], cont_blk, &[]);

    builder.switch_to_block(shared_blk);
    builder.seal_block(shared_blk);
    builder.ins().call(shared_release_fref, &[obj]);
    builder.ins().jump(cont_blk, &[]);

    builder.switch_to_block(cont_blk);
    builder.seal_block(cont_blk);
}

pub(crate) fn emit_check_fuel_cancel(
    builder: &mut FunctionBuilder<'_>,
    ctx_val: Value,
    cancel_block: Block,
    on_cancel_release: Option<(Value, FuncRef, FuncRef)>,
) {
    let fuel = builder
        .ins()
        .load(types::I32, MachMemFlags::trusted(), ctx_val, 24);
    let neg = builder.ins().icmp_imm_s(IntCC::SignedLessThan, fuel, 0);
    let bad_blk = builder.create_block();
    let ok_blk = builder.create_block();
    builder.ins().brif(neg, bad_blk, &[], ok_blk, &[]);
    builder.switch_to_block(bad_blk);
    builder.seal_block(bad_blk);
    if let Some((obj, drop_f, rel_f)) = on_cancel_release {
        emit_release_obj_inline(builder, obj, drop_f, rel_f);
    }
    builder.ins().jump(cancel_block, &[]);
    builder.switch_to_block(ok_blk);
    builder.seal_block(ok_blk);
}

pub(crate) struct FastFnLower<'a, 'b, 'c> {
    compiler: &'a mut ProgramCompiler<'b>,
    builder: &'a mut FunctionBuilder<'c>,
    ctx_val: Value,
    param_vals: Vec<Value>,
    param_vars: Vec<Variable>,
    param_tys: Vec<ValTy>,
    invariant_obj_params: Vec<bool>,
    variant_obj_params: Vec<bool>,
    ret_ty: ValTy,
    local_tys: Vec<ValTy>,
    borrowed_param: Vec<i32>,
    local_vars: Vec<Option<Variable>>,
    val_slots: Vec<Option<StackSlot>>,
    fn_sym: String,
    tail_loop_blk: Option<Block>,
    tmp_slot: Option<StackSlot>,
    has_owned_obj_locals: bool,
    needs_cleanup: bool,
    cleanup_block: Block,
    ret_var: Option<Variable>,
    func_refs: BTreeMap<String, FuncRef>,
    terminated: bool,
}

impl<'a, 'b, 'c> FastFnLower<'a, 'b, 'c> {
    pub(crate) fn new(
        compiler: &'a mut ProgramCompiler<'b>,
        builder: &'a mut FunctionBuilder<'c>,
        ctx_val: Value,
        param_vals: Vec<Value>,
        sig: &FastFnSig,
        locals_count: usize,
    ) -> Self {
        let p = compiler.ptr_ty;
        let mut local_tys = sig.local_tys.clone();
        while local_tys.len() < locals_count {
            local_tys.push(ValTy::Val);
        }
        let mut borrowed_param = sig.borrowed_param.clone();
        if borrowed_param.len() < locals_count {
            borrowed_param.resize(locals_count, -1);
        }
        for i in 0..locals_count {
            let bp = borrowed_param[i];
            if bp >= 0 && ((bp as usize) >= param_vals.len() || local_tys[i] != ValTy::Obj) {
                borrowed_param[i] = -1;
            }
        }
        let mut invariant_obj_params = sig.invariant_obj_params.clone();
        if invariant_obj_params.len() < sig.param_tys.len() {
            invariant_obj_params.resize(sig.param_tys.len(), false);
        }
        let has_owned_obj_locals = (0..locals_count)
            .any(|i| borrowed_param[i] < 0 && matches!(local_tys[i], ValTy::Obj | ValTy::Val));

        let mut param_vars = Vec::with_capacity(param_vals.len());
        for (j, &pt) in sig.param_tys.iter().enumerate() {
            let pv = builder.declare_var(val_ty_cranelift(pt, p));
            builder.def_var(pv, param_vals[j]);
            param_vars.push(pv);
        }

        let mut local_vars = Vec::with_capacity(locals_count);
        let mut val_slots = Vec::with_capacity(locals_count);
        let zero64 = builder.ins().iconst(types::I64, 0);
        let zero32 = builder.ins().iconst(types::I32, 0);
        let zero8 = builder.ins().iconst(types::I8, 0);
        let zero_p = builder.ins().iconst(p, 0);

        for (i, &lt) in local_tys[..locals_count].iter().enumerate() {
            let bp = borrowed_param[i];
            if bp >= 0 {
                local_vars.push(Some(param_vars[bp as usize]));
                val_slots.push(None);
                continue;
            }
            match lt {
                ValTy::Int => {
                    let v = builder.declare_var(types::I64);
                    builder.def_var(v, zero64);
                    local_vars.push(Some(v));
                    val_slots.push(None);
                }
                ValTy::Bool => {
                    let v = builder.declare_var(types::I8);
                    builder.def_var(v, zero8);
                    local_vars.push(Some(v));
                    val_slots.push(None);
                }
                ValTy::Unit => {
                    let v = builder.declare_var(types::I32);
                    builder.def_var(v, zero32);
                    local_vars.push(Some(v));
                    val_slots.push(None);
                }
                ValTy::Obj => {
                    let v = builder.declare_var(p);
                    builder.def_var(v, zero_p);
                    local_vars.push(Some(v));
                    val_slots.push(None);
                }
                _ => {
                    let slot = builder.create_sized_stack_slot(StackSlotData::new(
                        StackSlotKind::ExplicitSlot,
                        VAL_SIZE,
                        3,
                    ));
                    builder.ins().stack_store(p, zero64, slot, 0);
                    builder.ins().stack_store(p, zero64, slot, 8);
                    local_vars.push(None);
                    val_slots.push(Some(slot));
                }
            }
        }

        let cleanup_block = builder.create_block();
        let ret_var = val_ret_cranelift(sig.ret_ty, p).map(|rty| {
            let rv = builder.declare_var(rty);
            let z = if rty == types::I64 {
                zero64
            } else if rty == types::I8 {
                zero8
            } else if rty == types::I32 {
                zero32
            } else {
                zero_p
            };
            builder.def_var(rv, z);
            rv
        });

        let variant_obj_params = vec![false; sig.param_tys.len()];
        Self {
            compiler,
            builder,
            ctx_val,
            param_vals,
            param_vars,
            param_tys: sig.param_tys.clone(),
            invariant_obj_params,
            variant_obj_params,
            ret_ty: sig.ret_ty,
            local_tys,
            borrowed_param,
            local_vars,
            val_slots,
            fn_sym: String::new(),
            tail_loop_blk: None,
            tmp_slot: None,
            has_owned_obj_locals,
            needs_cleanup: has_owned_obj_locals,
            cleanup_block,
            ret_var,
            func_refs: BTreeMap::new(),
            terminated: false,
        }
    }

    fn is_borrowed(&self, id: LocalId) -> bool {
        id < self.borrowed_param.len() && self.borrowed_param[id] >= 0
    }

    fn ptr_ty(&self) -> Type {
        self.compiler.ptr_ty
    }

    fn get_extern(&mut self, name: &str, params: &[Type], ret: Option<Type>) -> FuncRef {
        if let Some(&f) = self.func_refs.get(name) {
            return f;
        }
        let f = self
            .compiler
            .import_extern_func(self.builder, name, params, ret);
        self.func_refs.insert(name.to_string(), f);
        f
    }

    fn get_internal(&mut self, name: &str, params: &[Type], ret: Option<Type>) -> FuncRef {
        if let Some(&f) = self.func_refs.get(name) {
            return f;
        }
        let f = self
            .compiler
            .import_internal_func(self.builder, name, params, ret);
        self.func_refs.insert(name.to_string(), f);
        f
    }

    fn str_lit(&mut self, s: &str) -> Value {
        self.compiler.intern_str_lit_ptr(self.builder, s)
    }

    fn emit_retain_obj(&mut self, obj: Value) {
        let p = self.ptr_ty();
        let f = self.get_extern("tky_rt_retain_obj_shared", &[p], None);
        emit_retain_obj_inline(self.builder, obj, f);
    }

    fn emit_release_obj(&mut self, obj: Value) {
        let p = self.ptr_ty();
        let d = self.get_extern("tky_obj_drop_slow", &[p], None);
        let r = self.get_extern("tky_rt_release_obj_shared", &[p], None);
        emit_release_obj_inline(self.builder, obj, d, r);
    }

    fn emit_release_val_slot(&mut self, slot_ptr: Value) {
        let tag = self
            .builder
            .ins()
            .load(types::I32, MachMemFlags::trusted(), slot_ptr, 0);
        let is_obj = self
            .builder
            .ins()
            .icmp_imm_s(IntCC::Equal, tag, TKY_TAG_OBJ);
        let rel_blk = self.builder.create_block();
        let cont_blk = self.builder.create_block();
        self.builder.ins().brif(is_obj, rel_blk, &[], cont_blk, &[]);
        self.builder.switch_to_block(rel_blk);
        self.builder.seal_block(rel_blk);
        let p = self.ptr_ty();
        let obj = self
            .builder
            .ins()
            .load(p, MachMemFlags::trusted(), slot_ptr, 8);
        self.emit_release_obj(obj);
        self.builder.ins().jump(cont_blk, &[]);
        self.builder.switch_to_block(cont_blk);
        self.builder.seal_block(cont_blk);
    }

    fn zero_slot(&mut self, ptr: Value) {
        let z = self.builder.ins().iconst(types::I64, 0);
        self.builder.ins().store(MachMemFlags::trusted(), z, ptr, 0);
        self.builder.ins().store(MachMemFlags::trusted(), z, ptr, 8);
    }

    fn load_i64(&mut self, id: LocalId) -> Value {
        let p = self.ptr_ty();
        match self.local_tys[id] {
            ValTy::Int => self.builder.use_var(self.local_vars[id].unwrap()),
            ValTy::Val => {
                let s = self.val_slots[id].unwrap();
                self.builder.ins().stack_load(p, types::I64, s, 8)
            }
            ValTy::Bool => {
                let b = self.builder.use_var(self.local_vars[id].unwrap());
                self.builder.ins().uextend(types::I64, b)
            }
            ValTy::Obj => {
                let o = self.builder.use_var(self.local_vars[id].unwrap());
                if self.ptr_ty() == types::I64 {
                    o
                } else {
                    self.builder.ins().uextend(types::I64, o)
                }
            }
            ValTy::Unit => self.builder.ins().iconst(types::I64, 0),
            _ => {
                let s = self.val_slots[id].unwrap();
                self.builder.ins().stack_load(p, types::I64, s, 8)
            }
        }
    }

    fn load_bool(&mut self, id: LocalId) -> Value {
        let p = self.ptr_ty();
        match self.local_tys[id] {
            ValTy::Bool => self.builder.use_var(self.local_vars[id].unwrap()),
            ValTy::Val => {
                let s = self.val_slots[id].unwrap();
                let b = self.builder.ins().stack_load(p, types::I8, s, 8);
                self.builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0)
            }
            _ => self.builder.ins().iconst(types::I8, 0),
        }
    }

    fn load_obj(&mut self, id: LocalId) -> Value {
        let p = self.ptr_ty();
        match self.local_tys[id] {
            ValTy::Obj => self.builder.use_var(self.local_vars[id].unwrap()),
            ValTy::Val => {
                let s = self.val_slots[id].unwrap();
                self.builder.ins().stack_load(p, p, s, 8)
            }
            _ => self.builder.ins().iconst(p, 0),
        }
    }

    fn ensure_tmp_slot(&mut self) -> StackSlot {
        if let Some(s) = self.tmp_slot {
            s
        } else {
            let s = self.builder.create_sized_stack_slot(StackSlotData::new(
                StackSlotKind::ExplicitSlot,
                VAL_SIZE * 4,
                3,
            ));
            self.tmp_slot = Some(s);
            s
        }
    }

    fn zeroed_out_ptr(&mut self) -> Value {
        let p = self.ptr_ty();
        let slot = self.ensure_tmp_slot();
        let addr = self.builder.ins().stack_addr(p, slot, 48);
        self.zero_slot(addr);
        addr
    }

    fn val_ptr_for_local(&mut self, id: LocalId, slot_off: i32) -> Value {
        let p = self.ptr_ty();
        match self.local_tys[id] {
            ValTy::Val => self
                .builder
                .ins()
                .stack_addr(p, self.val_slots[id].unwrap(), 0),
            lt => {
                let slot = self.ensure_tmp_slot();
                let addr = self.builder.ins().stack_addr(p, slot, slot_off);
                self.store_local_into_tkyval(id, lt, addr);
                addr
            }
        }
    }

    fn store_local_into_tkyval(&mut self, id: LocalId, lt: ValTy, dst: Value) {
        let zero32 = self.builder.ins().iconst(types::I32, 0);
        match lt {
            ValTy::Int => {
                let t = self.builder.ins().iconst(types::I32, TKY_TAG_INT);
                let v = self.builder.use_var(self.local_vars[id].unwrap());
                self.builder.ins().store(MachMemFlags::trusted(), t, dst, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), zero32, dst, 4);
                self.builder.ins().store(MachMemFlags::trusted(), v, dst, 8);
            }
            ValTy::Bool => {
                let t = self.builder.ins().iconst(types::I32, TKY_TAG_BOOL);
                let b = self.builder.use_var(self.local_vars[id].unwrap());
                let v = self.builder.ins().uextend(types::I64, b);
                self.builder.ins().store(MachMemFlags::trusted(), t, dst, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), zero32, dst, 4);
                self.builder.ins().store(MachMemFlags::trusted(), v, dst, 8);
            }
            ValTy::Unit => {
                self.zero_slot(dst);
            }
            ValTy::Obj => {
                let t = self.builder.ins().iconst(types::I32, TKY_TAG_OBJ);
                let o = self.builder.use_var(self.local_vars[id].unwrap());
                self.builder.ins().store(MachMemFlags::trusted(), t, dst, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), zero32, dst, 4);
                self.builder.ins().store(MachMemFlags::trusted(), o, dst, 8);
            }
            _ => {
                let p = self.ptr_ty();
                let sp = self
                    .builder
                    .ins()
                    .stack_addr(p, self.val_slots[id].unwrap(), 0);
                let lo = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), sp, 0);
                let hi = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), sp, 8);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), lo, dst, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), hi, dst, 8);
            }
        }
    }

    fn assign_int(&mut self, dst: LocalId, val: Value) {
        let p = self.ptr_ty();
        match self.local_tys[dst] {
            ValTy::Int => self.builder.def_var(self.local_vars[dst].unwrap(), val),
            ValTy::Val => {
                let addr = self
                    .builder
                    .ins()
                    .stack_addr(p, self.val_slots[dst].unwrap(), 0);
                self.emit_release_val_slot(addr);
                let t = self.builder.ins().iconst(types::I32, TKY_TAG_INT);
                let z = self.builder.ins().iconst(types::I32, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), t, addr, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), z, addr, 4);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), val, addr, 8);
            }
            ValTy::Bool => {
                let b = self.builder.ins().icmp_imm_s(IntCC::NotEqual, val, 0);
                self.builder.def_var(self.local_vars[dst].unwrap(), b);
            }
            _ => {}
        }
    }

    fn assign_bool(&mut self, dst: LocalId, val: Value) {
        let p = self.ptr_ty();
        match self.local_tys[dst] {
            ValTy::Bool => self.builder.def_var(self.local_vars[dst].unwrap(), val),
            ValTy::Val => {
                let addr = self
                    .builder
                    .ins()
                    .stack_addr(p, self.val_slots[dst].unwrap(), 0);
                self.emit_release_val_slot(addr);
                let t = self.builder.ins().iconst(types::I32, TKY_TAG_BOOL);
                let z = self.builder.ins().iconst(types::I32, 0);
                let ext = self.builder.ins().uextend(types::I64, val);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), t, addr, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), z, addr, 4);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), ext, addr, 8);
            }
            _ => {}
        }
    }

    fn assign_unit(&mut self, dst: LocalId) {
        let p = self.ptr_ty();
        match self.local_tys[dst] {
            ValTy::Unit => {
                let z = self.builder.ins().iconst(types::I32, 0);
                self.builder.def_var(self.local_vars[dst].unwrap(), z);
            }
            ValTy::Obj => {
                let old = self.builder.use_var(self.local_vars[dst].unwrap());
                self.emit_release_obj(old);
                let z = self.builder.ins().iconst(p, 0);
                self.builder.def_var(self.local_vars[dst].unwrap(), z);
            }
            ValTy::Val => {
                let addr = self
                    .builder
                    .ins()
                    .stack_addr(p, self.val_slots[dst].unwrap(), 0);
                self.emit_release_val_slot(addr);
                self.zero_slot(addr);
            }
            _ => {}
        }
    }

    fn assign_obj_owned(&mut self, dst: LocalId, obj: Value) {
        let p = self.ptr_ty();
        match self.local_tys[dst] {
            ValTy::Obj => {
                let old = self.builder.use_var(self.local_vars[dst].unwrap());
                self.emit_release_obj(old);
                self.builder.def_var(self.local_vars[dst].unwrap(), obj);
            }
            ValTy::Val => {
                let addr = self
                    .builder
                    .ins()
                    .stack_addr(p, self.val_slots[dst].unwrap(), 0);
                self.emit_release_val_slot(addr);
                let t = self.builder.ins().iconst(types::I32, TKY_TAG_OBJ);
                let z = self.builder.ins().iconst(types::I32, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), t, addr, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), z, addr, 4);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), obj, addr, 8);
            }
            _ => {
                self.emit_release_obj(obj);
            }
        }
    }

    fn assign_val_slot_owned(&mut self, dst: LocalId, src_ptr: Value) {
        let p = self.ptr_ty();
        match self.local_tys[dst] {
            ValTy::Int => {
                let v = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), src_ptr, 8);
                self.builder.def_var(self.local_vars[dst].unwrap(), v);
            }
            ValTy::Bool => {
                let v = self
                    .builder
                    .ins()
                    .load(types::I8, MachMemFlags::trusted(), src_ptr, 8);
                let b = self.builder.ins().icmp_imm_s(IntCC::NotEqual, v, 0);
                self.builder.def_var(self.local_vars[dst].unwrap(), b);
            }
            ValTy::Unit => {
                self.emit_release_val_slot(src_ptr);
                self.zero_slot(src_ptr);
            }
            ValTy::Obj => {
                let obj = self
                    .builder
                    .ins()
                    .load(p, MachMemFlags::trusted(), src_ptr, 8);
                self.zero_slot(src_ptr);
                self.assign_obj_owned(dst, obj);
            }
            _ => {
                let dst_ptr = self
                    .builder
                    .ins()
                    .stack_addr(p, self.val_slots[dst].unwrap(), 0);
                let f = self.get_extern("tky_cl_move_into", &[p, p], None);
                self.builder.ins().call(f, &[dst_ptr, src_ptr]);
            }
        }
    }

    fn assign_f64(&mut self, dst: LocalId, val: Value) {
        let p = self.ptr_ty();
        let bits = self
            .builder
            .ins()
            .bitcast(types::I64, MachMemFlags::new(), val);
        match self.local_tys[dst] {
            ValTy::Int => self.builder.def_var(self.local_vars[dst].unwrap(), bits),
            ValTy::Bool | ValTy::Unit | ValTy::Obj => {}
            _ => {
                let addr = self
                    .builder
                    .ins()
                    .stack_addr(p, self.val_slots[dst].unwrap(), 0);
                self.emit_release_val_slot(addr);
                let t = self.builder.ins().iconst(types::I32, TKY_TAG_F64);
                let z = self.builder.ins().iconst(types::I32, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), t, addr, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), z, addr, 4);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), bits, addr, 8);
            }
        }
    }

    fn assign_f32(&mut self, dst: LocalId, val: Value) {
        let p = self.ptr_ty();
        let bits32 = self
            .builder
            .ins()
            .bitcast(types::I32, MachMemFlags::new(), val);
        let bits64 = self.builder.ins().uextend(types::I64, bits32);
        match self.local_tys[dst] {
            ValTy::Int => self.builder.def_var(self.local_vars[dst].unwrap(), bits64),
            ValTy::Bool | ValTy::Unit | ValTy::Obj => {}
            _ => {
                let addr = self
                    .builder
                    .ins()
                    .stack_addr(p, self.val_slots[dst].unwrap(), 0);
                self.emit_release_val_slot(addr);
                let t = self.builder.ins().iconst(types::I32, TKY_TAG_F32);
                let z = self.builder.ins().iconst(types::I32, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), t, addr, 0);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), z, addr, 4);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), bits64, addr, 8);
            }
        }
    }

    fn assign_from_val_slot_borrowed(&mut self, dst: LocalId, slot: Value) {
        let p = self.ptr_ty();
        match self.local_tys[dst] {
            ValTy::Int => {
                let v = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), slot, 8);
                self.assign_int(dst, v);
            }
            ValTy::Bool => {
                let b = self
                    .builder
                    .ins()
                    .load(types::I8, MachMemFlags::trusted(), slot, 8);
                let bv = self.builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0);
                self.assign_bool(dst, bv);
            }
            ValTy::Obj => {
                let child = self.builder.ins().load(p, MachMemFlags::trusted(), slot, 8);
                self.emit_retain_obj(child);
                self.assign_obj_owned(dst, child);
            }
            ValTy::Unit => self.assign_unit(dst),
            _ => {
                let dp = self
                    .builder
                    .ins()
                    .stack_addr(p, self.val_slots[dst].unwrap(), 0);
                let f = self.get_extern("tky_cl_retain_into", &[p, p], None);
                self.builder.ins().call(f, &[dp, slot]);
            }
        }
    }

    fn copy_local_retained(&mut self, dst: LocalId, src: LocalId) {
        let p = self.ptr_ty();
        match self.local_tys[src] {
            ValTy::Int => {
                let v = self.builder.use_var(self.local_vars[src].unwrap());
                self.assign_int(dst, v);
            }
            ValTy::Bool => {
                let v = self.builder.use_var(self.local_vars[src].unwrap());
                self.assign_bool(dst, v);
            }
            ValTy::Unit => self.assign_unit(dst),
            ValTy::Obj => {
                let obj = self.builder.use_var(self.local_vars[src].unwrap());
                self.emit_retain_obj(obj);
                self.assign_obj_owned(dst, obj);
            }
            _ => {
                let sp = self
                    .builder
                    .ins()
                    .stack_addr(p, self.val_slots[src].unwrap(), 0);
                match self.local_tys[dst] {
                    ValTy::Obj => {
                        let obj = self.builder.ins().load(p, MachMemFlags::trusted(), sp, 8);
                        self.emit_retain_obj(obj);
                        self.assign_obj_owned(dst, obj);
                    }
                    ValTy::Int => {
                        let v = self
                            .builder
                            .ins()
                            .load(types::I64, MachMemFlags::trusted(), sp, 8);
                        self.assign_int(dst, v);
                    }
                    ValTy::Bool => {
                        let b = self
                            .builder
                            .ins()
                            .load(types::I8, MachMemFlags::trusted(), sp, 8);
                        let bv = self.builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0);
                        self.assign_bool(dst, bv);
                    }
                    ValTy::Unit => self.assign_unit(dst),
                    _ => {
                        let dp = self
                            .builder
                            .ins()
                            .stack_addr(p, self.val_slots[dst].unwrap(), 0);
                        let f = self.get_extern("tky_cl_retain_into", &[p, p], None);
                        self.builder.ins().call(f, &[dp, sp]);
                    }
                }
            }
        }
    }

    fn stmt_no_call_or_trap(stmt: &MirStmt) -> bool {
        match stmt {
            MirStmt::AssignCopy { .. }
            | MirStmt::Release { .. }
            | MirStmt::ConstInt { .. }
            | MirStmt::ConstBool { .. }
            | MirStmt::ConstUnit { .. }
            | MirStmt::Unary { .. } => true,
            MirStmt::Binary { binop, .. } | MirStmt::BinarySafe { binop, .. } => {
                !matches!(binop, BinOp::Div | BinOp::Mod)
            }
            _ => false,
        }
    }

    fn stmts_no_later_call_or_trap(stmts: &[MirStmt]) -> bool {
        stmts.iter().all(Self::stmt_no_call_or_trap)
    }

    fn find_tail_call_idx(stmts: &[MirStmt], mut target: LocalId) -> (Option<usize>, LocalId) {
        let mut i = stmts.len();
        while i > 0 {
            i -= 1;
            match &stmts[i] {
                MirStmt::Release { .. } => continue,
                MirStmt::AssignCopy {
                    dst,
                    src: MirPlace::Local { index },
                } if *dst == target => {
                    target = *index;
                    continue;
                }
                _ => return (Some(i), target),
            }
        }
        (None, target)
    }

    fn find_trailing_call_idx(stmts: &[MirStmt], before: usize) -> Option<usize> {
        let mut i = before;
        while i > 0 {
            i -= 1;
            match &stmts[i] {
                MirStmt::CallDirect { .. } => {
                    return if Self::stmts_no_later_call_or_trap(&stmts[i + 1..]) {
                        Some(i)
                    } else {
                        None
                    };
                }
                s if Self::stmt_no_call_or_trap(s) => continue,
                _ => return None,
            }
        }
        None
    }

    fn stmts_have_self_tail_call(fn_sym: &str, stmts: &[MirStmt], target: LocalId) -> bool {
        let (Some(tail_idx), eff_target) = Self::find_tail_call_idx(stmts, target) else {
            return false;
        };
        match &stmts[tail_idx] {
            MirStmt::CallDirect { dst, symbol, .. } => *dst == eff_target && symbol == fn_sym,
            MirStmt::If {
                dst,
                then_body,
                then_val,
                else_body,
                else_val,
                ..
            } => {
                *dst == eff_target
                    && (Self::stmts_have_self_tail_call(fn_sym, then_body, *then_val)
                        || Self::stmts_have_self_tail_call(fn_sym, else_body, *else_val))
            }
            MirStmt::Match { dst, arms, .. } => {
                *dst == eff_target
                    && arms
                        .iter()
                        .any(|a| Self::stmts_have_self_tail_call(fn_sym, &a.body, a.result_val))
            }
            _ => false,
        }
    }

    fn lower_call_direct(
        &mut self,
        dst: LocalId,
        symbol: &str,
        args: &[LocalId],
        skip_cancel: bool,
    ) -> Result<(), String> {
        let p = self.ptr_ty();
        let sig = self
            .compiler
            .fast_sig(symbol)
            .cloned()
            .ok_or_else(|| format!("fast callee `{}` missing signature", symbol))?;
        let mut sig_tys = Vec::with_capacity(args.len() + 1);
        sig_tys.push(p);
        let mut call_vals = Vec::with_capacity(args.len() + 1);
        call_vals.push(self.ctx_val);
        for (i, &aid) in args.iter().enumerate() {
            let pt = sig.param_tys[i];
            sig_tys.push(val_ty_cranelift(pt, p));
            let v = match pt {
                ValTy::Int => self.load_i64(aid),
                ValTy::Bool => self.load_bool(aid),
                ValTy::Unit => self.builder.ins().iconst(types::I32, 0),
                ValTy::Obj => self.load_obj(aid),
                _ => self.val_ptr_for_local(aid, 0),
            };
            call_vals.push(v);
        }
        let ret_cty = val_ret_cranelift(sig.ret_ty, p);
        let fref = self.get_internal(&sig.fast_sym, &sig_tys, ret_cty);
        let call = self.builder.ins().call(fref, &call_vals);
        if !skip_cancel {
            let rel_opt = if sig.ret_ty == ValTy::Obj {
                let obj = self.builder.inst_results(call)[0];
                let d = self.get_extern("tky_obj_drop_slow", &[p], None);
                let r = self.get_extern("tky_rt_release_obj_shared", &[p], None);
                Some((obj, d, r))
            } else {
                None
            };
            emit_check_fuel_cancel(self.builder, self.ctx_val, self.cleanup_block, rel_opt);
        }
        match sig.ret_ty {
            ValTy::Int => {
                let res = self.builder.inst_results(call)[0];
                self.assign_int(dst, res);
            }
            ValTy::Bool => {
                let res = self.builder.inst_results(call)[0];
                self.assign_bool(dst, res);
            }
            ValTy::Unit => self.assign_unit(dst),
            ValTy::Obj => {
                let res = self.builder.inst_results(call)[0];
                self.assign_obj_owned(dst, res);
            }
            _ => {
                let res = self.builder.inst_results(call)[0];
                self.assign_val_slot_owned(dst, res);
            }
        }
        Ok(())
    }

    fn lower_stmts_tail(
        &mut self,
        stmts: &[MirStmt],
        target_local: LocalId,
    ) -> Result<bool, String> {
        let p = self.ptr_ty();
        let (Some(tail_idx), eff_target) = Self::find_tail_call_idx(stmts, target_local) else {
            for s in stmts {
                if self.terminated {
                    break;
                }
                self.lower_stmt(s)?;
            }
            return Ok(self.terminated);
        };
        let trailing_call =
            if !self.needs_cleanup && !matches!(self.ret_ty, ValTy::Obj | ValTy::Val) {
                Self::find_trailing_call_idx(stmts, tail_idx)
            } else {
                None
            };
        for (idx, s) in stmts[..tail_idx].iter().enumerate() {
            if self.terminated {
                return Ok(true);
            }
            if trailing_call == Some(idx) {
                if let MirStmt::CallDirect {
                    dst, symbol, args, ..
                } = s
                {
                    self.lower_call_direct(*dst, symbol, args, true)?;
                    continue;
                }
            }
            self.lower_stmt(s)?;
        }
        if self.terminated {
            return Ok(true);
        }
        match &stmts[tail_idx] {
            MirStmt::CallDirect {
                dst, symbol, args, ..
            } if *dst == eff_target && (self.tail_loop_blk.is_some() || !self.needs_cleanup) => {
                let sig = self
                    .compiler
                    .fast_sig(symbol)
                    .cloned()
                    .ok_or_else(|| format!("fast callee `{}` missing signature", symbol))?;
                if symbol == &self.fn_sym {
                    if let Some(loop_blk) = self.tail_loop_blk {
                        let mut new_vals: Vec<(usize, Value)> = Vec::with_capacity(args.len());
                        for (i, &aid) in args.iter().enumerate() {
                            let pt = sig.param_tys[i];
                            if pt == ValTy::Obj && self.invariant_obj_params[i] {
                                continue;
                            }
                            let v = match pt {
                                ValTy::Int => self.load_i64(aid),
                                ValTy::Bool => self.load_bool(aid),
                                ValTy::Unit => self.builder.ins().iconst(types::I32, 0),
                                ValTy::Obj => {
                                    let o = self.load_obj(aid);
                                    if self.variant_obj_params[i] {
                                        self.emit_retain_obj(o);
                                    }
                                    o
                                }
                                _ => self.val_ptr_for_local(aid, 0),
                            };
                            new_vals.push((i, v));
                        }
                        if self.needs_cleanup {
                            let zero_p = self.builder.ins().iconst(p, 0);
                            for k in 0..self.local_tys.len().min(self.local_vars.len()) {
                                if self.is_borrowed(k) {
                                    continue;
                                }
                                match self.local_tys[k] {
                                    ValTy::Obj => {
                                        let v = self.local_vars[k].unwrap();
                                        let obj = self.builder.use_var(v);
                                        self.emit_release_obj(obj);
                                        self.builder.def_var(v, zero_p);
                                    }
                                    ValTy::Val => {
                                        let addr = self.builder.ins().stack_addr(
                                            p,
                                            self.val_slots[k].unwrap(),
                                            0,
                                        );
                                        self.emit_release_val_slot(addr);
                                        self.zero_slot(addr);
                                    }
                                    _ => {}
                                }
                            }
                            for j in 0..self.variant_obj_params.len() {
                                if self.variant_obj_params[j] {
                                    let old = self.builder.use_var(self.param_vars[j]);
                                    self.emit_release_obj(old);
                                }
                            }
                        }
                        for (i, v) in new_vals {
                            self.builder.def_var(self.param_vars[i], v);
                        }
                        self.builder.ins().jump(loop_blk, &[]);
                        self.terminated = true;
                        return Ok(true);
                    }
                }
                if !self.needs_cleanup
                    && sig.ret_ty == self.ret_ty
                    && !matches!(self.ret_ty, ValTy::Obj | ValTy::Val)
                {
                    let mut sig_tys = Vec::with_capacity(args.len() + 1);
                    sig_tys.push(p);
                    let mut call_vals = Vec::with_capacity(args.len() + 1);
                    call_vals.push(self.ctx_val);
                    for (i, &aid) in args.iter().enumerate() {
                        let pt = sig.param_tys[i];
                        sig_tys.push(val_ty_cranelift(pt, p));
                        let v = match pt {
                            ValTy::Int => self.load_i64(aid),
                            ValTy::Bool => self.load_bool(aid),
                            ValTy::Unit => self.builder.ins().iconst(types::I32, 0),
                            ValTy::Obj => self.load_obj(aid),
                            _ => self.val_ptr_for_local(aid, 0),
                        };
                        call_vals.push(v);
                    }
                    let ret_cty = val_ret_cranelift(sig.ret_ty, p);
                    let fref = self.get_internal(&sig.fast_sym, &sig_tys, ret_cty);
                    let call = self.builder.ins().call(fref, &call_vals);
                    if ret_cty.is_some() {
                        let res = self.builder.inst_results(call)[0];
                        self.builder.ins().return_(&[res]);
                    } else {
                        self.builder.ins().return_(&[]);
                    }
                    self.terminated = true;
                    return Ok(true);
                }
                self.lower_stmt(&stmts[tail_idx])?;
            }
            MirStmt::If {
                cond,
                then_body,
                else_body,
                dst,
                then_val,
                else_val,
            } if *dst == eff_target && (self.tail_loop_blk.is_some() || !self.needs_cleanup) => {
                let cb = self.load_bool(*cond);
                let then_blk = self.builder.create_block();
                let else_blk = self.builder.create_block();
                let merge_blk = self.builder.create_block();
                self.builder.ins().brif(cb, then_blk, &[], else_blk, &[]);

                self.builder.switch_to_block(then_blk);
                self.builder.seal_block(then_blk);
                self.terminated = false;
                let then_term = self.lower_stmts_tail(then_body, *then_val)?;
                if !then_term {
                    self.copy_local_retained(*dst, *then_val);
                    self.builder.ins().jump(merge_blk, &[]);
                }

                self.builder.switch_to_block(else_blk);
                self.builder.seal_block(else_blk);
                self.terminated = false;
                let else_term = self.lower_stmts_tail(else_body, *else_val)?;
                if !else_term {
                    self.copy_local_retained(*dst, *else_val);
                    self.builder.ins().jump(merge_blk, &[]);
                }

                self.builder.switch_to_block(merge_blk);
                self.builder.seal_block(merge_blk);
                self.terminated = then_term && else_term;
            }
            MirStmt::Match {
                scrutinee,
                arms,
                dst,
            } if *dst == eff_target && (self.tail_loop_blk.is_some() || !self.needs_cleanup) => {
                self.lower_match(*scrutinee, arms, *dst, true)?;
            }
            _ => self.lower_stmt(&stmts[tail_idx])?,
        }
        for s in &stmts[tail_idx + 1..] {
            if self.terminated {
                break;
            }
            self.lower_stmt(s)?;
        }
        Ok(self.terminated)
    }

    fn lower_match(
        &mut self,
        scrutinee: LocalId,
        arms: &[crate::wire::WireMatchArm],
        dst: LocalId,
        in_tail: bool,
    ) -> Result<(), String> {
        let p = self.ptr_ty();
        let done_blk = self.builder.create_block();
        let mut any_reaches = false;
        let mut fallthrough = true;
        for arm in arms {
            let arm_blk = self.builder.create_block();
            let next_blk = self.builder.create_block();
            match &arm.cond {
                MirPatCond::Always => {
                    self.builder.ins().jump(arm_blk, &[]);
                    fallthrough = false;
                }
                MirPatCond::IntEq { value } => {
                    let sv = self.load_i64(scrutinee);
                    let m = self.builder.ins().icmp_imm_s(IntCC::Equal, sv, *value);
                    self.builder.ins().brif(m, arm_blk, &[], next_blk, &[]);
                }
                MirPatCond::BoolEq { value } => {
                    let sb = self.load_bool(scrutinee);
                    let m =
                        self.builder
                            .ins()
                            .icmp_imm_s(IntCC::Equal, sb, if *value { 1 } else { 0 });
                    self.builder.ins().brif(m, arm_blk, &[], next_blk, &[]);
                }
                MirPatCond::StrEq { value } => {
                    let sp = self.val_ptr_for_local(scrutinee, 0);
                    let lp = self.str_lit(value);
                    let f = self.get_extern("tky_cl_str_eq_lit", &[p, p], Some(types::I8));
                    let call = self.builder.ins().call(f, &[sp, lp]);
                    let eq = self.builder.inst_results(call)[0];
                    let m = self.builder.ins().icmp_imm_s(IntCC::NotEqual, eq, 0);
                    self.builder.ins().brif(m, arm_blk, &[], next_blk, &[]);
                }
                MirPatCond::TagEq { tag } => {
                    let obj = self.load_obj(scrutinee);
                    let not_null = self.builder.ins().icmp_imm_s(IntCC::NotEqual, obj, 0);
                    let nz_blk = self.builder.create_block();
                    let z_blk = self.builder.create_block();
                    self.builder.ins().brif(not_null, nz_blk, &[], z_blk, &[]);
                    self.builder.switch_to_block(nz_blk);
                    self.builder.seal_block(nz_blk);
                    let t = self
                        .builder
                        .ins()
                        .load(types::I32, MachMemFlags::trusted(), obj, 12);
                    let m = self
                        .builder
                        .ins()
                        .icmp_imm_s(IntCC::Equal, t, i64::from(*tag));
                    self.builder.ins().brif(m, arm_blk, &[], next_blk, &[]);
                    self.builder.switch_to_block(z_blk);
                    self.builder.seal_block(z_blk);
                    if *tag == 0 {
                        self.builder.ins().jump(arm_blk, &[]);
                    } else {
                        self.builder.ins().jump(next_blk, &[]);
                    }
                }
            }
            self.builder.switch_to_block(arm_blk);
            self.builder.seal_block(arm_blk);
            self.terminated = false;
            for bind in &arm.binds {
                if bind.path.is_empty() {
                    self.copy_local_retained(bind.local, scrutinee);
                } else if bind.path.len() == 1 {
                    self.lower_stmt(&MirStmt::BoxGet {
                        dst: bind.local,
                        target: scrutinee,
                        index: bind.path[0],
                    })?;
                } else {
                    let cur_slot = self.builder.create_sized_stack_slot(StackSlotData::new(
                        StackSlotKind::ExplicitSlot,
                        VAL_SIZE,
                        3,
                    ));
                    let cur = self.builder.ins().stack_addr(p, cur_slot, 0);
                    let rf = self.get_extern("tky_cl_retain_into", &[p, p], None);
                    let sp = self.val_ptr_for_local(scrutinee, 0);
                    self.zero_slot(cur);
                    self.builder.ins().call(rf, &[cur, sp]);
                    let gf = self.get_extern("tky_cl_box_get", &[p, p, types::I32], None);
                    for &step in &bind.path {
                        let sv = self.builder.ins().iconst(types::I32, i64::from(step));
                        self.builder.ins().call(gf, &[cur, cur, sv]);
                    }
                    self.assign_val_slot_owned(bind.local, cur);
                }
            }
            if in_tail {
                self.terminated = self.lower_stmts_tail(&arm.body, arm.result_val)?;
            } else {
                for s in &arm.body {
                    if self.terminated {
                        break;
                    }
                    self.lower_stmt(s)?;
                }
            }
            if !self.terminated {
                self.copy_local_retained(dst, arm.result_val);
                self.builder.ins().jump(done_blk, &[]);
                any_reaches = true;
            }
            self.builder.switch_to_block(next_blk);
            self.builder.seal_block(next_blk);
            if !fallthrough {
                break;
            }
        }
        if fallthrough {
            self.builder.ins().jump(done_blk, &[]);
            any_reaches = true;
        }
        self.builder.switch_to_block(done_blk);
        self.builder.seal_block(done_blk);
        self.terminated = !any_reaches;
        Ok(())
    }

    pub(crate) fn lower_body(
        &mut self,
        fn_sym: &str,
        body: &[MirStmt],
        ret_local: LocalId,
    ) -> Result<(), String> {
        let p = self.ptr_ty();
        self.fn_sym = fn_sym.to_string();
        let use_self_loop = Self::stmts_have_self_tail_call(fn_sym, body, ret_local);
        if use_self_loop {
            for j in 0..self.param_tys.len() {
                if self.param_tys[j] == ValTy::Obj && !self.invariant_obj_params[j] {
                    self.variant_obj_params[j] = true;
                    self.emit_retain_obj(self.param_vals[j]);
                    self.builder.def_var(self.param_vars[j], self.param_vals[j]);
                }
            }
            self.needs_cleanup =
                self.has_owned_obj_locals || self.variant_obj_params.iter().any(|&v| v);
            let loop_blk = self.builder.create_block();
            self.builder.ins().jump(loop_blk, &[]);
            self.builder.switch_to_block(loop_blk);
            self.tail_loop_blk = Some(loop_blk);
        }

        if use_self_loop || !self.needs_cleanup {
            let _ = self.lower_stmts_tail(body, ret_local)?;
        } else {
            for stmt in body {
                if self.terminated {
                    break;
                }
                self.lower_stmt(stmt)?;
            }
        }
        if let Some(loop_blk) = self.tail_loop_blk {
            self.builder.seal_block(loop_blk);
        }

        if !self.terminated {
            if let Some(rv) = self.ret_var {
                let val = match self.ret_ty {
                    ValTy::Int => self.load_i64(ret_local),
                    ValTy::Bool => self.load_bool(ret_local),
                    ValTy::Obj => {
                        let o = self.load_obj(ret_local);
                        if !self.is_borrowed(ret_local) {
                            if self.local_tys[ret_local] == ValTy::Obj {
                                let z = self.builder.ins().iconst(p, 0);
                                self.builder.def_var(self.local_vars[ret_local].unwrap(), z);
                            } else if self.local_tys[ret_local] == ValTy::Val {
                                let s = self.builder.ins().stack_addr(
                                    p,
                                    self.val_slots[ret_local].unwrap(),
                                    0,
                                );
                                self.zero_slot(s);
                            }
                        }
                        o
                    }
                    _ => self.builder.ins().iconst(p, 0),
                };
                self.builder.def_var(rv, val);
            }
            self.builder.ins().jump(self.cleanup_block, &[]);
        }

        self.builder.switch_to_block(self.cleanup_block);
        self.builder.seal_block(self.cleanup_block);
        if self.needs_cleanup {
            for i in 0..self.local_tys.len().min(self.local_vars.len()) {
                if self.is_borrowed(i) {
                    continue;
                }
                match self.local_tys[i] {
                    ValTy::Obj => {
                        let obj = self.builder.use_var(self.local_vars[i].unwrap());
                        self.emit_release_obj(obj);
                    }
                    ValTy::Val => {
                        let addr = self
                            .builder
                            .ins()
                            .stack_addr(p, self.val_slots[i].unwrap(), 0);
                        self.emit_release_val_slot(addr);
                    }
                    _ => {}
                }
            }
            for j in 0..self.variant_obj_params.len() {
                if self.variant_obj_params[j] {
                    let obj = self.builder.use_var(self.param_vars[j]);
                    self.emit_release_obj(obj);
                }
            }
        }
        if let Some(rv) = self.ret_var {
            let ret = self.builder.use_var(rv);
            self.builder.ins().return_(&[ret]);
        } else {
            self.builder.ins().return_(&[]);
        }
        Ok(())
    }

    fn lower_stmt(&mut self, stmt: &MirStmt) -> Result<(), String> {
        let p = self.ptr_ty();
        match stmt {
            MirStmt::Safepoint => {
                let slow = self.get_extern("tky_safepoint_slow", &[p], Some(types::I32));
                emit_inline_safepoint_fuel(self.builder, self.ctx_val, slow, self.cleanup_block);
            }
            MirStmt::AssignCopy { dst, src } => match src {
                MirPlace::Local { index } => self.copy_local_retained(*dst, *index),
                MirPlace::Param { index } => {
                    if self.is_borrowed(*dst) {
                        return Ok(());
                    }
                    let pv = self.builder.use_var(self.param_vars[*index]);
                    match self.param_tys[*index] {
                        ValTy::Int => self.assign_int(*dst, pv),
                        ValTy::Bool => self.assign_bool(*dst, pv),
                        ValTy::Unit => self.assign_unit(*dst),
                        ValTy::Obj => {
                            self.emit_retain_obj(pv);
                            self.assign_obj_owned(*dst, pv);
                        }
                        _ => {
                            let f = self.get_extern("tky_cl_retain_into", &[p, p], None);
                            let dp =
                                self.builder
                                    .ins()
                                    .stack_addr(p, self.val_slots[*dst].unwrap(), 0);
                            self.builder.ins().call(f, &[dp, pv]);
                        }
                    }
                }
                MirPlace::Capture { .. } => {
                    return Err("Capture in fast function".to_string());
                }
            },
            MirStmt::Release { local } => {
                if !self.is_borrowed(*local) {
                    self.assign_unit(*local);
                }
            }
            MirStmt::ConstInt { dst, value } => {
                let v = self.builder.ins().iconst(types::I64, *value);
                self.assign_int(*dst, v);
            }
            MirStmt::ConstBool { dst, value } => {
                let b = self
                    .builder
                    .ins()
                    .iconst(types::I8, if *value { 1 } else { 0 });
                self.assign_bool(*dst, b);
            }
            MirStmt::ConstString { dst, value } => {
                let tmp = self.zeroed_out_ptr();
                let sp = self.str_lit(value);
                let len = self.builder.ins().iconst(p, value.len() as i64);
                let f = self.get_extern("tky_cl_str_new", &[p, p, p], None);
                self.builder.ins().call(f, &[tmp, sp, len]);
                self.assign_val_slot_owned(*dst, tmp);
            }
            MirStmt::ConstUnit { dst } => self.assign_unit(*dst),
            MirStmt::ConstNum { .. }
            | MirStmt::NumUnary { .. }
            | MirStmt::NumBinary { .. }
            | MirStmt::NumCast { .. } => {
                return Err("numeric stmt unsupported in fast function".to_string());
            }
            MirStmt::Unary { dst, unop, operand } => match unop {
                UnOp::Neg => {
                    let v = self.load_i64(*operand);
                    let r = self.builder.ins().ineg(v);
                    self.assign_int(*dst, r);
                }
                UnOp::Not => {
                    let b = self.load_bool(*operand);
                    let one = self.builder.ins().iconst(types::I8, 1);
                    let r = self.builder.ins().bxor(b, one);
                    self.assign_bool(*dst, r);
                }
            },
            MirStmt::Binary {
                dst,
                binop,
                lhs,
                rhs,
            } => self.lower_binary(*dst, *binop, *lhs, *rhs, false),
            MirStmt::BinarySafe {
                dst,
                binop,
                lhs,
                rhs,
            } => self.lower_binary(*dst, *binop, *lhs, *rhs, true),
            MirStmt::MakeBox {
                dst,
                kind,
                tag,
                fields,
            } => {
                if *kind == BoxKind::Adt && fields.is_empty() && *tag < 64 {
                    let tv = self.builder.ins().iconst(types::I32, i64::from(*tag));
                    let f = self.get_extern("tky_adt_unit_obj", &[types::I32], Some(p));
                    let call = self.builder.ins().call(f, &[tv]);
                    let obj = self.builder.inst_results(call)[0];
                    self.assign_obj_owned(*dst, obj);
                } else {
                    let kind_val: i64 = match kind {
                        BoxKind::Record => 2,
                        BoxKind::Adt => 3,
                        BoxKind::Tuple => 4,
                        BoxKind::Error => 8,
                    };
                    let arr_ptr = if fields.is_empty() {
                        self.builder.ins().iconst(p, 0)
                    } else {
                        let slot = self.builder.create_sized_stack_slot(StackSlotData::new(
                            StackSlotKind::ExplicitSlot,
                            (fields.len() as u32) * VAL_SIZE,
                            3,
                        ));
                        for (i, &fid) in fields.iter().enumerate() {
                            let addr = self.builder.ins().stack_addr(
                                p,
                                slot,
                                (i as i32) * (VAL_SIZE as i32),
                            );
                            let ft = self.local_tys[fid];
                            self.store_local_into_tkyval(fid, ft, addr);
                        }
                        self.builder.ins().stack_addr(p, slot, 0)
                    };
                    let kv = self.builder.ins().iconst(types::I32, kind_val);
                    let tv = self.builder.ins().iconst(types::I32, i64::from(*tag));
                    let nf = self.builder.ins().iconst(types::I32, fields.len() as i64);
                    let f = self.get_extern(
                        "tky_box_new_obj",
                        &[types::I32, types::I32, types::I32, p],
                        Some(p),
                    );
                    let call = self.builder.ins().call(f, &[kv, tv, nf, arr_ptr]);
                    let obj = self.builder.inst_results(call)[0];
                    self.assign_obj_owned(*dst, obj);
                }
            }
            MirStmt::BoxGet { dst, target, index } => {
                let obj = self.load_obj(*target);
                let not_null = self.builder.ins().icmp_imm_s(IntCC::NotEqual, obj, 0);
                let chk_blk = self.builder.create_block();
                let hit_blk = self.builder.create_block();
                let miss_blk = self.builder.create_block();
                let done_blk = self.builder.create_block();
                self.builder
                    .ins()
                    .brif(not_null, chk_blk, &[], miss_blk, &[]);

                self.builder.switch_to_block(chk_blk);
                self.builder.seal_block(chk_blk);
                let len = self
                    .builder
                    .ins()
                    .load(types::I32, MachMemFlags::trusted(), obj, 24);
                let inb = self.builder.ins().icmp_imm_s(
                    IntCC::UnsignedGreaterThan,
                    len,
                    i64::from(*index),
                );
                self.builder.ins().brif(inb, hit_blk, &[], miss_blk, &[]);

                self.builder.switch_to_block(hit_blk);
                self.builder.seal_block(hit_blk);
                let off = 32 + (*index as i32) * 16;
                match self.local_tys[*dst] {
                    ValTy::Int => {
                        let v = self.builder.ins().load(
                            types::I64,
                            MachMemFlags::trusted(),
                            obj,
                            off + 8,
                        );
                        self.assign_int(*dst, v);
                    }
                    ValTy::Bool => {
                        let b = self.builder.ins().load(
                            types::I8,
                            MachMemFlags::trusted(),
                            obj,
                            off + 8,
                        );
                        let bv = self.builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0);
                        self.assign_bool(*dst, bv);
                    }
                    ValTy::Obj => {
                        let child =
                            self.builder
                                .ins()
                                .load(p, MachMemFlags::trusted(), obj, off + 8);
                        self.emit_retain_obj(child);
                        self.assign_obj_owned(*dst, child);
                    }
                    ValTy::Val => {
                        let sp = self.builder.ins().iadd_imm_s(obj, i64::from(off));
                        let dp = self
                            .builder
                            .ins()
                            .stack_addr(p, self.val_slots[*dst].unwrap(), 0);
                        let f = self.get_extern("tky_cl_retain_into", &[p, p], None);
                        self.builder.ins().call(f, &[dp, sp]);
                    }
                    ValTy::Unit => self.assign_unit(*dst),
                    _ => self.assign_unit(*dst),
                }
                self.builder.ins().jump(done_blk, &[]);

                self.builder.switch_to_block(miss_blk);
                self.builder.seal_block(miss_blk);
                self.assign_unit(*dst);
                self.builder.ins().jump(done_blk, &[]);

                self.builder.switch_to_block(done_blk);
                self.builder.seal_block(done_blk);
            }
            MirStmt::BoxTag { dst, target } => {
                let obj = self.load_obj(*target);
                let not_null = self.builder.ins().icmp_imm_s(IntCC::NotEqual, obj, 0);
                let nz_blk = self.builder.create_block();
                let z_blk = self.builder.create_block();
                let done_blk = self.builder.create_block();
                self.builder.append_block_param(done_blk, types::I64);
                self.builder.ins().brif(not_null, nz_blk, &[], z_blk, &[]);
                self.builder.switch_to_block(nz_blk);
                self.builder.seal_block(nz_blk);
                let t32 = self
                    .builder
                    .ins()
                    .load(types::I32, MachMemFlags::trusted(), obj, 12);
                let t64 = self.builder.ins().uextend(types::I64, t32);
                self.builder.ins().jump(done_blk, &[t64.into()]);
                self.builder.switch_to_block(z_blk);
                self.builder.seal_block(z_blk);
                let zero = self.builder.ins().iconst(types::I64, 0);
                self.builder.ins().jump(done_blk, &[zero.into()]);
                self.builder.switch_to_block(done_blk);
                self.builder.seal_block(done_blk);
                let res = self.builder.block_params(done_blk)[0];
                self.assign_int(*dst, res);
            }
            MirStmt::MakeList { dst, elems } => {
                let arr_ptr = if elems.is_empty() {
                    self.builder.ins().iconst(p, 0)
                } else {
                    let slot = self.builder.create_sized_stack_slot(StackSlotData::new(
                        StackSlotKind::ExplicitSlot,
                        (elems.len() as u32) * VAL_SIZE,
                        3,
                    ));
                    for (i, &eid) in elems.iter().enumerate() {
                        let addr =
                            self.builder
                                .ins()
                                .stack_addr(p, slot, (i as i32) * (VAL_SIZE as i32));
                        let et = self.local_tys[eid];
                        self.store_local_into_tkyval(eid, et, addr);
                    }
                    self.builder.ins().stack_addr(p, slot, 0)
                };
                let tmp = self.zeroed_out_ptr();
                let len = self.builder.ins().iconst(types::I32, elems.len() as i64);
                let f = self.get_extern("tky_cl_list_new", &[p, types::I32, p], None);
                self.builder.ins().call(f, &[tmp, len, arr_ptr]);
                self.assign_val_slot_owned(*dst, tmp);
            }
            MirStmt::CallDirect {
                dst,
                symbol,
                args,
                env_var: _,
            } => self.lower_call_direct(*dst, symbol, args, false)?,
            MirStmt::CallBuiltin {
                dst, builtin, args, ..
            } => self.lower_builtin(*dst, *builtin, args, false)?,
            MirStmt::CallBuiltinUnchecked {
                dst, builtin, args, ..
            } => self.lower_builtin(*dst, *builtin, args, true)?,
            MirStmt::If {
                cond,
                then_body,
                else_body,
                dst,
                then_val,
                else_val,
            } => {
                let cb = self.load_bool(*cond);
                let then_blk = self.builder.create_block();
                let else_blk = self.builder.create_block();
                let merge_blk = self.builder.create_block();
                self.builder.ins().brif(cb, then_blk, &[], else_blk, &[]);

                self.builder.switch_to_block(then_blk);
                self.builder.seal_block(then_blk);
                self.terminated = false;
                for s in then_body {
                    if self.terminated {
                        break;
                    }
                    self.lower_stmt(s)?;
                }
                let then_term = self.terminated;
                if !then_term {
                    self.copy_local_retained(*dst, *then_val);
                    self.builder.ins().jump(merge_blk, &[]);
                }

                self.builder.switch_to_block(else_blk);
                self.builder.seal_block(else_blk);
                self.terminated = false;
                for s in else_body {
                    if self.terminated {
                        break;
                    }
                    self.lower_stmt(s)?;
                }
                let else_term = self.terminated;
                if !else_term {
                    self.copy_local_retained(*dst, *else_val);
                    self.builder.ins().jump(merge_blk, &[]);
                }

                self.builder.switch_to_block(merge_blk);
                self.builder.seal_block(merge_blk);
                self.terminated = then_term && else_term;
            }
            MirStmt::Match {
                scrutinee,
                arms,
                dst,
            } => self.lower_match(*scrutinee, arms, *dst, false)?,
            _ => {
                return Err(format!("unexpected statement in fast function: {:?}", stmt));
            }
        }
        Ok(())
    }

    fn lower_binary(&mut self, dst: LocalId, op: BinOp, lhs: LocalId, rhs: LocalId, safe: bool) {
        let p = self.ptr_ty();
        match op {
            BinOp::Add | BinOp::Sub | BinOp::Mul => {
                let l = self.load_i64(lhs);
                let r = self.load_i64(rhs);
                let res = match op {
                    BinOp::Add => self.builder.ins().iadd(l, r),
                    BinOp::Sub => self.builder.ins().isub(l, r),
                    BinOp::Mul => self.builder.ins().imul(l, r),
                    _ => unreachable!(),
                };
                self.assign_int(dst, res);
            }
            BinOp::Div | BinOp::Mod => {
                let l = self.load_i64(lhs);
                let r = self.load_i64(rhs);
                let trap = self.get_extern("tky_div_zero_trap", &[], None);
                let res =
                    emit_checked_div_mod(self.builder, trap, l, r, matches!(op, BinOp::Div), safe);
                self.assign_int(dst, res);
            }
            BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => {
                let l = self.load_i64(lhs);
                let r = self.load_i64(rhs);
                let cc = match op {
                    BinOp::Lt => IntCC::SignedLessThan,
                    BinOp::Le => IntCC::SignedLessThanOrEqual,
                    BinOp::Gt => IntCC::SignedGreaterThan,
                    BinOp::Ge => IntCC::SignedGreaterThanOrEqual,
                    _ => unreachable!(),
                };
                let b = self.builder.ins().icmp(cc, l, r);
                self.assign_bool(dst, b);
            }
            BinOp::And | BinOp::Or => {
                let l = self.load_bool(lhs);
                let r = self.load_bool(rhs);
                let b = match op {
                    BinOp::And => self.builder.ins().band(l, r),
                    BinOp::Or => self.builder.ins().bor(l, r),
                    _ => unreachable!(),
                };
                self.assign_bool(dst, b);
            }
            BinOp::Eq | BinOp::Neq => {
                let lt = self.local_tys[lhs];
                let rt = self.local_tys[rhs];
                let cc = if matches!(op, BinOp::Eq) {
                    IntCC::Equal
                } else {
                    IntCC::NotEqual
                };
                if lt == ValTy::Int && rt == ValTy::Int {
                    let l = self.load_i64(lhs);
                    let r = self.load_i64(rhs);
                    let b = self.builder.ins().icmp(cc, l, r);
                    self.assign_bool(dst, b);
                } else if lt == ValTy::Bool && rt == ValTy::Bool {
                    let l = self.load_bool(lhs);
                    let r = self.load_bool(rhs);
                    let b = self.builder.ins().icmp(cc, l, r);
                    self.assign_bool(dst, b);
                } else {
                    let lp = self.val_ptr_for_local(lhs, 0);
                    let rp = self.val_ptr_for_local(rhs, 16);
                    let f = self.get_extern("tky_cl_val_eq", &[p, p], Some(types::I8));
                    let call = self.builder.ins().call(f, &[lp, rp]);
                    let eq = self.builder.inst_results(call)[0];
                    let res = if matches!(op, BinOp::Neq) {
                        let one = self.builder.ins().iconst(types::I8, 1);
                        self.builder.ins().bxor(eq, one)
                    } else {
                        eq
                    };
                    self.assign_bool(dst, res);
                }
            }
            BinOp::Concat => {
                let lp = self.val_ptr_for_local(lhs, 0);
                let rp = self.val_ptr_for_local(rhs, 16);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_str_concat", &[p, p, p], None);
                self.builder.ins().call(f, &[tmp, lp, rp]);
                self.assign_val_slot_owned(dst, tmp);
            }
        }
    }

    fn lower_builtin(
        &mut self,
        dst: LocalId,
        builtin: BuiltinOp,
        args: &[LocalId],
        unchecked: bool,
    ) -> Result<(), String> {
        let p = self.ptr_ty();
        match builtin {
            BuiltinOp::SlabLen => {
                let obj = self.load_obj(args[0]);
                let len = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), obj, 32);
                self.assign_int(dst, len);
            }
            BuiltinOp::SlabGet | BuiltinOp::SlabUnsafeGet => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 32);
                    let kp = self.str_lit("Slab");
                    let trap =
                        self.get_extern("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let off = self.builder.ins().imul_imm_s(idx, 8);
                let base = self.builder.ins().iadd_imm_s(obj, 64);
                let addr = self.builder.ins().iadd(base, off);
                let v = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), addr, 0);
                self.assign_int(dst, v);
            }
            BuiltinOp::StrLen => {
                let obj = self.load_obj(args[0]);
                let len = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), obj, 24);
                self.assign_int(dst, len);
            }
            BuiltinOp::StrByteAt => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                if unchecked {
                    let addr = self.builder.ins().iadd(obj, idx);
                    let b8 = self
                        .builder
                        .ins()
                        .load(types::I8, MachMemFlags::trusted(), addr, 32);
                    let b64 = self.builder.ins().uextend(types::I64, b8);
                    self.assign_int(dst, b64);
                } else {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let inb = self.builder.ins().icmp(IntCC::UnsignedLessThan, idx, len);
                    let in_blk = self.builder.create_block();
                    let oob_blk = self.builder.create_block();
                    let cont_blk = self.builder.create_block();
                    self.builder.ins().brif(inb, in_blk, &[], oob_blk, &[]);
                    self.builder.switch_to_block(in_blk);
                    self.builder.seal_block(in_blk);
                    let addr = self.builder.ins().iadd(obj, idx);
                    let b8 = self
                        .builder
                        .ins()
                        .load(types::I8, MachMemFlags::trusted(), addr, 32);
                    let b64 = self.builder.ins().uextend(types::I64, b8);
                    self.assign_int(dst, b64);
                    self.builder.ins().jump(cont_blk, &[]);
                    self.builder.switch_to_block(oob_blk);
                    self.builder.seal_block(oob_blk);
                    let neg1 = self.builder.ins().iconst(types::I64, -1);
                    self.assign_int(dst, neg1);
                    self.builder.ins().jump(cont_blk, &[]);
                    self.builder.switch_to_block(cont_blk);
                    self.builder.seal_block(cont_blk);
                }
            }
            BuiltinOp::MutBufSetByte => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                let val = self.load_i64(args[2]);
                if unchecked {
                    let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                    let addr = self.builder.ins().iadd(data, idx);
                    let b8 = self.builder.ins().ireduce(types::I8, val);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), b8, addr, 0);
                } else {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let inb = self.builder.ins().icmp(IntCC::UnsignedLessThan, idx, len);
                    let in_blk = self.builder.create_block();
                    let cont_blk = self.builder.create_block();
                    self.builder.ins().brif(inb, in_blk, &[], cont_blk, &[]);
                    self.builder.switch_to_block(in_blk);
                    self.builder.seal_block(in_blk);
                    let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                    let addr = self.builder.ins().iadd(data, idx);
                    let b8 = self.builder.ins().ireduce(types::I8, val);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), b8, addr, 0);
                    self.builder.ins().jump(cont_blk, &[]);
                    self.builder.switch_to_block(cont_blk);
                    self.builder.seal_block(cont_blk);
                }
                self.assign_unit(dst);
            }
            BuiltinOp::MutBufLen => {
                let obj = self.load_obj(args[0]);
                let len = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), obj, 24);
                self.assign_int(dst, len);
            }
            BuiltinOp::MutBufIndexOfByte => {
                let obj = self.load_obj(args[0]);
                let bval = self.load_i64(args[1]);
                let from = self.load_i64(args[2]);
                let f = self.get_extern(
                    "tky_cl_mut_buf_index_of_byte_obj",
                    &[p, types::I64, types::I64],
                    Some(types::I64),
                );
                let call = self.builder.ins().call(f, &[obj, bval, from]);
                let res = self.builder.inst_results(call)[0];
                self.assign_int(dst, res);
            }
            BuiltinOp::MutBufByteAt => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                if unchecked {
                    let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                    let addr = self.builder.ins().iadd(data, idx);
                    let b8 = self
                        .builder
                        .ins()
                        .load(types::I8, MachMemFlags::trusted(), addr, 0);
                    let b64 = self.builder.ins().uextend(types::I64, b8);
                    self.assign_int(dst, b64);
                } else {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let inb = self.builder.ins().icmp(IntCC::UnsignedLessThan, idx, len);
                    let in_blk = self.builder.create_block();
                    let oob_blk = self.builder.create_block();
                    let cont_blk = self.builder.create_block();
                    self.builder.ins().brif(inb, in_blk, &[], oob_blk, &[]);
                    self.builder.switch_to_block(in_blk);
                    self.builder.seal_block(in_blk);
                    let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                    let addr = self.builder.ins().iadd(data, idx);
                    let b8 = self
                        .builder
                        .ins()
                        .load(types::I8, MachMemFlags::trusted(), addr, 0);
                    let b64 = self.builder.ins().uextend(types::I64, b8);
                    self.assign_int(dst, b64);
                    self.builder.ins().jump(cont_blk, &[]);
                    self.builder.switch_to_block(oob_blk);
                    self.builder.seal_block(oob_blk);
                    let z = self.builder.ins().iconst(types::I64, 0);
                    self.assign_int(dst, z);
                    self.builder.ins().jump(cont_blk, &[]);
                    self.builder.switch_to_block(cont_blk);
                    self.builder.seal_block(cont_blk);
                }
            }
            BuiltinOp::MutBufPushByte => {
                let obj = self.load_obj(args[0]);
                let byte = self.load_i64(args[1]);
                let len = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), obj, 24);
                let cap = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), obj, 32);
                let fast = self.builder.ins().icmp(IntCC::UnsignedLessThan, len, cap);
                let fast_blk = self.builder.create_block();
                let slow_blk = self.builder.create_block();
                let cont_blk = self.builder.create_block();
                self.builder.ins().brif(fast, fast_blk, &[], slow_blk, &[]);
                self.builder.switch_to_block(fast_blk);
                self.builder.seal_block(fast_blk);
                let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                let addr = self.builder.ins().iadd(data, len);
                let b8 = self.builder.ins().ireduce(types::I8, byte);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), b8, addr, 0);
                let next = self.builder.ins().iadd_imm_s(len, 1);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), next, obj, 24);
                self.builder.ins().jump(cont_blk, &[]);
                self.builder.switch_to_block(slow_blk);
                self.builder.seal_block(slow_blk);
                let sf = self.get_extern("tky_mut_buf_push_byte_slow", &[p, types::I64], None);
                self.builder.ins().call(sf, &[obj, byte]);
                self.builder.ins().jump(cont_blk, &[]);
                self.builder.switch_to_block(cont_blk);
                self.builder.seal_block(cont_blk);
                self.assign_unit(dst);
            }
            BuiltinOp::ArrayLen | BuiltinOp::MutArrayLen => {
                let obj = self.load_obj(args[0]);
                let len = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), obj, 24);
                self.assign_int(dst, len);
            }
            BuiltinOp::ArrayGet | BuiltinOp::MutArrayGet => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                let cont_opt = if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let inb = self.builder.ins().icmp(IntCC::UnsignedLessThan, idx, len);
                    let in_blk = self.builder.create_block();
                    let oob_blk = self.builder.create_block();
                    let cont_blk = self.builder.create_block();
                    self.builder.ins().brif(inb, in_blk, &[], oob_blk, &[]);
                    self.builder.switch_to_block(oob_blk);
                    self.builder.seal_block(oob_blk);
                    match self.local_tys[dst] {
                        ValTy::Int => {
                            let z = self.builder.ins().iconst(types::I64, 0);
                            self.assign_int(dst, z);
                        }
                        ValTy::Bool => {
                            let z = self.builder.ins().iconst(types::I8, 0);
                            self.assign_bool(dst, z);
                        }
                        _ => self.assign_unit(dst),
                    }
                    self.builder.ins().jump(cont_blk, &[]);
                    self.builder.switch_to_block(in_blk);
                    self.builder.seal_block(in_blk);
                    Some(cont_blk)
                } else {
                    None
                };
                let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                let off = self.builder.ins().imul_imm_s(idx, 16);
                let slot = self.builder.ins().iadd(data, off);
                match self.local_tys[dst] {
                    ValTy::Int => {
                        let v =
                            self.builder
                                .ins()
                                .load(types::I64, MachMemFlags::trusted(), slot, 8);
                        self.assign_int(dst, v);
                    }
                    ValTy::Bool => {
                        let b =
                            self.builder
                                .ins()
                                .load(types::I8, MachMemFlags::trusted(), slot, 8);
                        let bv = self.builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0);
                        self.assign_bool(dst, bv);
                    }
                    ValTy::Obj => {
                        let child = self.builder.ins().load(p, MachMemFlags::trusted(), slot, 8);
                        self.emit_retain_obj(child);
                        self.assign_obj_owned(dst, child);
                    }
                    ValTy::Val => {
                        let dp = self
                            .builder
                            .ins()
                            .stack_addr(p, self.val_slots[dst].unwrap(), 0);
                        let f = self.get_extern("tky_cl_retain_into", &[p, p], None);
                        self.builder.ins().call(f, &[dp, slot]);
                    }
                    ValTy::Unit => self.assign_unit(dst),
                    _ => self.assign_unit(dst),
                }
                if let Some(cont_blk) = cont_opt {
                    self.builder.ins().jump(cont_blk, &[]);
                    self.builder.switch_to_block(cont_blk);
                    self.builder.seal_block(cont_blk);
                }
            }
            BuiltinOp::MutArraySet => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                let cont_opt = if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let inb = self.builder.ins().icmp(IntCC::UnsignedLessThan, idx, len);
                    let in_blk = self.builder.create_block();
                    let cont_blk = self.builder.create_block();
                    self.builder.ins().brif(inb, in_blk, &[], cont_blk, &[]);
                    self.builder.switch_to_block(in_blk);
                    self.builder.seal_block(in_blk);
                    Some(cont_blk)
                } else {
                    None
                };
                if self.local_tys[args[2]] == ValTy::Int {
                    let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                    let off = self.builder.ins().imul_imm_s(idx, 16);
                    let slot = self.builder.ins().iadd(data, off);
                    self.emit_release_val_slot(slot);
                    let t = self.builder.ins().iconst(types::I32, TKY_TAG_INT);
                    let z = self.builder.ins().iconst(types::I32, 0);
                    let v = self.load_i64(args[2]);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), t, slot, 0);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), z, slot, 4);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), v, slot, 8);
                } else {
                    let a0 = self.val_ptr_for_local(args[0], 0);
                    let a2 = self.val_ptr_for_local(args[2], 16);
                    let f = self.get_extern("tky_cl_mut_array_set", &[p, types::I64, p], None);
                    self.builder.ins().call(f, &[a0, idx, a2]);
                }
                if let Some(cont_blk) = cont_opt {
                    self.builder.ins().jump(cont_blk, &[]);
                    self.builder.switch_to_block(cont_blk);
                    self.builder.seal_block(cont_blk);
                }
                self.assign_unit(dst);
            }
            BuiltinOp::MutArrayPush => {
                let obj = self.load_obj(args[0]);
                if self.local_tys[args[1]] == ValTy::Int {
                    let v = self.load_i64(args[1]);
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let cap = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 32);
                    let fast = self.builder.ins().icmp(IntCC::UnsignedLessThan, len, cap);
                    let fast_blk = self.builder.create_block();
                    let slow_blk = self.builder.create_block();
                    let cont_blk = self.builder.create_block();
                    self.builder.ins().brif(fast, fast_blk, &[], slow_blk, &[]);
                    self.builder.switch_to_block(fast_blk);
                    self.builder.seal_block(fast_blk);
                    let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                    let off = self.builder.ins().imul_imm_s(len, 16);
                    let slot = self.builder.ins().iadd(data, off);
                    let t = self.builder.ins().iconst(types::I32, TKY_TAG_INT);
                    let z = self.builder.ins().iconst(types::I32, 0);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), t, slot, 0);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), z, slot, 4);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), v, slot, 8);
                    let next = self.builder.ins().iadd_imm_s(len, 1);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), next, obj, 24);
                    self.builder.ins().jump(cont_blk, &[]);
                    self.builder.switch_to_block(slow_blk);
                    self.builder.seal_block(slow_blk);
                    let a0 = self.val_ptr_for_local(args[0], 0);
                    let a1 = self.val_ptr_for_local(args[1], 16);
                    let sf = self.get_extern("tky_cl_mut_array_push", &[p, p], None);
                    self.builder.ins().call(sf, &[a0, a1]);
                    self.builder.ins().jump(cont_blk, &[]);
                    self.builder.switch_to_block(cont_blk);
                    self.builder.seal_block(cont_blk);
                } else {
                    let a0 = self.val_ptr_for_local(args[0], 0);
                    let a1 = self.val_ptr_for_local(args[1], 16);
                    let sf = self.get_extern("tky_cl_mut_array_push", &[p, p], None);
                    self.builder.ins().call(sf, &[a0, a1]);
                }
                self.assign_unit(dst);
            }
            BuiltinOp::MutArrayWithCapacity => {
                let cap = self.load_i64(args[0]);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_array_with_capacity", &[p, types::I64], None);
                self.builder.ins().call(f, &[tmp, cap]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::MutArrayNew => {
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_array_new", &[p], None);
                self.builder.ins().call(f, &[tmp]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::MutArrayToArray => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_array_to_array", &[p, p], None);
                self.builder.ins().call(f, &[tmp, a0]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::IntToString => {
                let x = self.load_i64(args[0]);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_int_to_string", &[p, types::I64], None);
                self.builder.ins().call(f, &[tmp, x]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::StrConcat => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let tmp = self.builder.create_sized_stack_slot(StackSlotData::new(
                    StackSlotKind::ExplicitSlot,
                    VAL_SIZE,
                    3,
                ));
                let tp = self.builder.ins().stack_addr(p, tmp, 0);
                let f = self.get_extern("tky_cl_str_concat", &[p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ListLen => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let f = self.get_extern("tky_cl_list_len", &[p], Some(types::I64));
                let c = self.builder.ins().call(f, &[a0]);
                self.assign_int(dst, self.builder.inst_results(c)[0]);
            }
            BuiltinOp::ListGet => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_list_get", &[p, p, types::I64], None);
                self.builder.ins().call(f, &[tmp, a0, idx]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::MutBufNew => {
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_buf_new", &[p], None);
                self.builder.ins().call(f, &[tmp]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::MutBufWithCapacity => {
                let cap = self.load_i64(args[0]);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_buf_with_capacity", &[p, types::I64], None);
                self.builder.ins().call(f, &[tmp, cap]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::MutBufToString => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_buf_to_string", &[p, p], None);
                self.builder.ins().call(f, &[tmp, a0]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::MutBufFromString => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_buf_from_string", &[p, p], None);
                self.builder.ins().call(f, &[tmp, a0]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::MutArrayClear => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let f = self.get_extern("tky_cl_mut_array_clear", &[p], None);
                self.builder.ins().call(f, &[a0]);
                self.assign_unit(dst);
            }
            BuiltinOp::MutBufClear => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let f = self.get_extern("tky_cl_mut_buf_clear", &[p], None);
                self.builder.ins().call(f, &[a0]);
                self.assign_unit(dst);
            }
            BuiltinOp::MutBufPushStr => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let f = self.get_extern("tky_cl_mut_buf_push_str", &[p, p], None);
                self.builder.ins().call(f, &[a0, a1]);
                self.assign_unit(dst);
            }
            BuiltinOp::SlabFromList => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_slab_from_list", &[p, p], None);
                self.builder.ins().call(f, &[tmp, a0]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::ArrayEmpty => {
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_array_empty", &[p], None);
                self.builder.ins().call(f, &[tmp]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::ArrayFromList => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_array_from_list", &[p, p], None);
                self.builder.ins().call(f, &[tmp, a0]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::ArrayToList => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_array_to_list", &[p, p], None);
                self.builder.ins().call(f, &[tmp, a0]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::MutArrayFromArray => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_array_from_array", &[p, p], None);
                self.builder.ins().call(f, &[tmp, a0]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::MutArrayToList => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_array_to_list", &[p, p], None);
                self.builder.ins().call(f, &[tmp, a0]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::MutArrayFromList => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tmp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_array_from_list", &[p, p], None);
                self.builder.ins().call(f, &[tmp, a0]);
                self.assign_val_slot_owned(dst, tmp);
            }
            BuiltinOp::StrSlice => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let start = self.load_i64(args[1]);
                let end = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_str_slice", &[p, p, types::I64, types::I64], None);
                self.builder.ins().call(f, &[tp, a0, start, end]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::StrFromByte => {
                let b = self.load_i64(args[0]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_str_from_byte", &[p, types::I64], None);
                self.builder.ins().call(f, &[tp, b]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::StrParseInt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let f = self.get_extern("tky_cl_str_parse_int", &[p], Some(types::I64));
                let c = self.builder.ins().call(f, &[a0]);
                self.assign_int(dst, self.builder.inst_results(c)[0]);
            }
            BuiltinOp::StrContains => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let f = self.get_extern("tky_cl_str_contains", &[p, p], Some(types::I8));
                let c = self.builder.ins().call(f, &[a0, a1]);
                let b = self.builder.inst_results(c)[0];
                let bv = self.builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0);
                self.assign_bool(dst, bv);
            }
            BuiltinOp::StrStartsWith => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let f = self.get_extern("tky_cl_str_starts_with", &[p, p], Some(types::I8));
                let c = self.builder.ins().call(f, &[a0, a1]);
                let b = self.builder.inst_results(c)[0];
                let bv = self.builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0);
                self.assign_bool(dst, bv);
            }
            BuiltinOp::StrEndsWith => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let f = self.get_extern("tky_cl_str_ends_with", &[p, p], Some(types::I8));
                let c = self.builder.ins().call(f, &[a0, a1]);
                let b = self.builder.inst_results(c)[0];
                let bv = self.builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0);
                self.assign_bool(dst, bv);
            }
            BuiltinOp::StrTrim => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_str_trim", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::StrSplit => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_str_split", &[p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ArrayGetOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_array_get_opt", &[p, p, types::I64], None);
                self.builder.ins().call(f, &[tp, a0, idx]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ArrayPush => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_array_push", &[p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ArraySet => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let a2 = self.val_ptr_for_local(args[2], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_array_set", &[p, p, types::I64, p], None);
                self.builder.ins().call(f, &[tp, a0, idx, a2]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ArraySlice => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f =
                    self.get_extern("tky_cl_array_slice", &[p, p, types::I64, types::I64], None);
                self.builder.ins().call(f, &[tp, a0, s, e]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ArrayConcat => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_array_concat", &[p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ImapEmpty => {
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_imap_empty", &[p], None);
                self.builder.ins().call(f, &[tp]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ImapLen => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let f = self.get_extern("tky_cl_imap_len", &[p], Some(types::I64));
                let c = self.builder.ins().call(f, &[a0]);
                self.assign_int(dst, self.builder.inst_results(c)[0]);
            }
            BuiltinOp::ImapHas => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let f = self.get_extern("tky_cl_imap_has", &[p, p], Some(types::I8));
                let c = self.builder.ins().call(f, &[a0, a1]);
                let b = self.builder.inst_results(c)[0];
                let bv = self.builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0);
                self.assign_bool(dst, bv);
            }
            BuiltinOp::ImapGetOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_imap_get_opt", &[p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ImapGetOr => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let a2 = self.val_ptr_for_local(args[2], 32);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_imap_get_or", &[p, p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1, a2]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ImapSet => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let a2 = self.val_ptr_for_local(args[2], 32);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_imap_set", &[p, p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1, a2]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ImapRemove => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_imap_remove", &[p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ImapKeys => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_imap_keys", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ImapValues => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_imap_values", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ImapEntries => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_imap_entries", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ImapFromList => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_imap_from_list", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ImapToList => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_imap_to_list", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::SetEmpty => {
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_set_empty", &[p], None);
                self.builder.ins().call(f, &[tp]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::SetLen => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let f = self.get_extern("tky_cl_set_len", &[p], Some(types::I64));
                let c = self.builder.ins().call(f, &[a0]);
                self.assign_int(dst, self.builder.inst_results(c)[0]);
            }
            BuiltinOp::SetHas => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let f = self.get_extern("tky_cl_set_has", &[p, p], Some(types::I8));
                let c = self.builder.ins().call(f, &[a0, a1]);
                let b = self.builder.inst_results(c)[0];
                let bv = self.builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0);
                self.assign_bool(dst, bv);
            }
            BuiltinOp::SetAdd => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_set_add", &[p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::SetRemove => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_set_remove", &[p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::SetUnion => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_set_union", &[p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::SetDiff => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_set_diff", &[p, p, p], None);
                self.builder.ins().call(f, &[tp, a0, a1]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::SetFromList => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_set_from_list", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::SetToList => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_set_to_list", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::SetToArray => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_set_to_array", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::MutArrayPop => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_array_pop", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::MutBufSlice => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_mut_buf_slice",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, s, e]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ArrayUnsafeGet | BuiltinOp::MutArrayUnsafeGet => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let ks = if matches!(builtin, BuiltinOp::ArrayUnsafeGet) {
                        "Array"
                    } else {
                        "MutableArray"
                    };
                    let kp = self.str_lit(ks);
                    let trap =
                        self.get_extern("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                let off = self.builder.ins().imul_imm_s(idx, 16);
                let slot = self.builder.ins().iadd(data, off);
                self.assign_from_val_slot_borrowed(dst, slot);
            }
            BuiltinOp::ListUnsafeGet => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len32 =
                        self.builder
                            .ins()
                            .load(types::I32, MachMemFlags::trusted(), obj, 24);
                    let len = self.builder.ins().uextend(types::I64, len32);
                    let kp = self.str_lit("List");
                    let trap =
                        self.get_extern("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let off = self.builder.ins().imul_imm_s(idx, 16);
                let base = self.builder.ins().iadd_imm_s(obj, 32);
                let slot = self.builder.ins().iadd(base, off);
                self.assign_from_val_slot_borrowed(dst, slot);
            }
            BuiltinOp::MutArrayUnsafeSet => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let kp = self.str_lit("MutableArray");
                    let trap =
                        self.get_extern("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                if self.local_tys[args[2]] == ValTy::Int {
                    let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                    let off = self.builder.ins().imul_imm_s(idx, 16);
                    let slot = self.builder.ins().iadd(data, off);
                    let v = self.load_i64(args[2]);
                    self.emit_release_val_slot(slot);
                    let t = self.builder.ins().iconst(types::I32, TKY_TAG_INT);
                    let z = self.builder.ins().iconst(types::I32, 0);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), t, slot, 0);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), z, slot, 4);
                    self.builder
                        .ins()
                        .store(MachMemFlags::trusted(), v, slot, 8);
                } else {
                    let a0 = self.val_ptr_for_local(args[0], 0);
                    let a2 = self.val_ptr_for_local(args[2], 16);
                    let f = self.get_extern("tky_cl_mut_array_set", &[p, types::I64, p], None);
                    self.builder.ins().call(f, &[a0, idx, a2]);
                }
                self.assign_unit(dst);
            }
            BuiltinOp::MutBufUnsafeByteAt => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let kp = self.str_lit("MutableBuffer");
                    let trap =
                        self.get_extern("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                let addr = self.builder.ins().iadd(data, idx);
                let b8 = self
                    .builder
                    .ins()
                    .load(types::I8, MachMemFlags::trusted(), addr, 0);
                let b64 = self.builder.ins().uextend(types::I64, b8);
                self.assign_int(dst, b64);
            }
            BuiltinOp::MutBufUnsafeSetByte => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                let val = self.load_i64(args[2]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let kp = self.str_lit("MutableBuffer");
                    let trap =
                        self.get_extern("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                let addr = self.builder.ins().iadd(data, idx);
                let b8 = self.builder.ins().ireduce(types::I8, val);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), b8, addr, 0);
                self.assign_unit(dst);
            }
            BuiltinOp::StrUnsafeByteAt => {
                let obj = self.load_obj(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let kp = self.str_lit("String");
                    let trap =
                        self.get_extern("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let addr = self.builder.ins().iadd(obj, idx);
                let b8 = self
                    .builder
                    .ins()
                    .load(types::I8, MachMemFlags::trusted(), addr, 32);
                let b64 = self.builder.ins().uextend(types::I64, b8);
                self.assign_int(dst, b64);
            }
            BuiltinOp::ArrayGetOr => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let a2 = self.val_ptr_for_local(args[2], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_array_get_or", &[p, p, types::I64, p], None);
                self.builder.ins().call(f, &[tp, a0, idx, a2]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ArraySetOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let a2 = self.val_ptr_for_local(args[2], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_array_set_opt", &[p, p, types::I64, p], None);
                self.builder.ins().call(f, &[tp, a0, idx, a2]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ArrayUnsafeSet => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let a2 = self.val_ptr_for_local(args[2], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_array_unsafe_set", &[p, p, types::I64, p], None);
                self.builder.ins().call(f, &[tp, a0, idx, a2]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ArraySliceOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_array_slice_opt",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, s, e]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ArraySliceClamped => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_array_slice_clamped",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, s, e]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ArrayUnsafeSlice => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_array_unsafe_slice",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, s, e]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ListGetOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_list_get_opt", &[p, p, types::I64], None);
                self.builder.ins().call(f, &[tp, a0, idx]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::ListGetOr => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let a2 = self.val_ptr_for_local(args[2], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_list_get_or", &[p, p, types::I64, p], None);
                self.builder.ins().call(f, &[tp, a0, idx, a2]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::SlabGetOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_slab_get_opt", &[p, p, types::I64], None);
                self.builder.ins().call(f, &[tp, a0, idx]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::SlabGetOr => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let def = self.load_i64(args[2]);
                let f = self.get_extern(
                    "tky_cl_slab_get_or",
                    &[p, types::I64, types::I64],
                    Some(types::I64),
                );
                let c = self.builder.ins().call(f, &[a0, idx, def]);
                self.assign_int(dst, self.builder.inst_results(c)[0]);
            }
            BuiltinOp::MutArrayGetOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_array_get_opt", &[p, p, types::I64], None);
                self.builder.ins().call(f, &[tp, a0, idx]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::MutArrayGetOr => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let a2 = self.val_ptr_for_local(args[2], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_array_get_or", &[p, p, types::I64, p], None);
                self.builder.ins().call(f, &[tp, a0, idx, a2]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::MutArraySetOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let a2 = self.val_ptr_for_local(args[2], 16);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_array_set_opt", &[p, p, types::I64, p], None);
                self.builder.ins().call(f, &[tp, a0, idx, a2]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::MutMapWithCapacity => {
                let cap = self.load_i64(args[0]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_map_with_capacity", &[p, types::I64], None);
                self.builder.ins().call(f, &[tp, cap]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::MutSetWithCapacity => {
                let cap = self.load_i64(args[0]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_set_with_capacity", &[p, types::I64], None);
                self.builder.ins().call(f, &[tp, cap]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::MutBufByteAtOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_mut_buf_byte_at_opt", &[p, p, types::I64], None);
                self.builder.ins().call(f, &[tp, a0, idx]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::MutBufByteAtOr => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let def = self.load_i64(args[2]);
                let f = self.get_extern(
                    "tky_cl_mut_buf_byte_at_or",
                    &[p, types::I64, types::I64],
                    Some(types::I64),
                );
                let c = self.builder.ins().call(f, &[a0, idx, def]);
                self.assign_int(dst, self.builder.inst_results(c)[0]);
            }
            BuiltinOp::MutBufSetByteOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let val = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_mut_buf_set_byte_opt",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, idx, val]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::MutBufSliceOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_mut_buf_slice_opt",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, s, e]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::MutBufSliceClamped => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_mut_buf_slice_clamped",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, s, e]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::MutBufUnsafeSlice => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_mut_buf_unsafe_slice",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, s, e]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::StrByteAtOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_str_byte_at_opt", &[p, p, types::I64], None);
                self.builder.ins().call(f, &[tp, a0, idx]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::StrByteAtOr => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let idx = self.load_i64(args[1]);
                let def = self.load_i64(args[2]);
                let f = self.get_extern(
                    "tky_cl_str_byte_at_or",
                    &[p, types::I64, types::I64],
                    Some(types::I64),
                );
                let c = self.builder.ins().call(f, &[a0, idx, def]);
                self.assign_int(dst, self.builder.inst_results(c)[0]);
            }
            BuiltinOp::StrSliceOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let start = self.load_i64(args[1]);
                let end = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_str_slice_opt",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, start, end]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::StrSliceClamped => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let start = self.load_i64(args[1]);
                let end = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_str_slice_clamped",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, start, end]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::StrUnsafeSlice => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let start = self.load_i64(args[1]);
                let end = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_str_unsafe_slice",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, start, end]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::StrParseIntOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_str_parse_int_opt", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::StrParseIntOr => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let def = self.load_i64(args[1]);
                let f = self.get_extern(
                    "tky_cl_str_parse_int_or",
                    &[p, types::I64],
                    Some(types::I64),
                );
                let c = self.builder.ins().call(f, &[a0, def]);
                self.assign_int(dst, self.builder.inst_results(c)[0]);
            }
            BuiltinOp::StrUnsafeParseInt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let f = self.get_extern("tky_cl_str_unsafe_parse_int", &[p], Some(types::I64));
                let c = self.builder.ins().call(f, &[a0]);
                self.assign_int(dst, self.builder.inst_results(c)[0]);
            }
            BuiltinOp::F64ParseOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_f64_parse_opt", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::F64UnsafeParse => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let f = self.get_extern("tky_cl_f64_unsafe_parse", &[p], Some(types::F64));
                let c = self.builder.ins().call(f, &[a0]);
                self.assign_f64(dst, self.builder.inst_results(c)[0]);
            }
            BuiltinOp::F32ParseOpt => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_f32_parse_opt", &[p, p], None);
                self.builder.ins().call(f, &[tp, a0]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::F32UnsafeParse => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let f = self.get_extern("tky_cl_f32_unsafe_parse", &[p], Some(types::F32));
                let c = self.builder.ins().call(f, &[a0]);
                self.assign_f32(dst, self.builder.inst_results(c)[0]);
            }
            BuiltinOp::IntWrappingShl => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let shift = self.load_i64(args[1]);
                let mode = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_int_wrapping_shl",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, shift, mode]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::IntWrappingShr => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let shift = self.load_i64(args[1]);
                let mode = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern(
                    "tky_cl_int_wrapping_shr",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(f, &[tp, a0, shift, mode]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::IntUnsafeDiv => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let mode = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_int_unsafe_div", &[p, p, p, types::I64], None);
                self.builder.ins().call(f, &[tp, a0, a1, mode]);
                self.assign_val_slot_owned(dst, tp);
            }
            BuiltinOp::IntUnsafeMod => {
                let a0 = self.val_ptr_for_local(args[0], 0);
                let a1 = self.val_ptr_for_local(args[1], 16);
                let mode = self.load_i64(args[2]);
                let tp = self.zeroed_out_ptr();
                let f = self.get_extern("tky_cl_int_unsafe_mod", &[p, p, p, types::I64], None);
                self.builder.ins().call(f, &[tp, a0, a1, mode]);
                self.assign_val_slot_owned(dst, tp);
            }
            _ => {
                return Err(format!(
                    "unsupported builtin in fast function: {:?}",
                    builtin
                ));
            }
        }
        Ok(())
    }
}

pub(crate) fn compile_fast_fn_and_wrapper(
    compiler: &mut ProgramCompiler<'_>,
    f: &MirFn,
    sig: &FastFnSig,
    ctx: &mut cranelift_codegen::Context,
    fb_ctx: &mut cranelift_frontend::FunctionBuilderContext,
    ctrl_plane: &mut cranelift_codegen::control::ControlPlane,
) -> Result<(), String> {
    let p = compiler.ptr_ty;
    // 1. `<sym>_fast(ctx, unboxed params...) -> unboxed ret`
    ctx.clear();
    let mut fast_param_tys = Vec::with_capacity(sig.param_tys.len() + 1);
    fast_param_tys.push(p);
    for &pt in &sig.param_tys {
        fast_param_tys.push(val_ty_cranelift(pt, p));
    }
    let fast_ret_ty = val_ret_cranelift(sig.ret_ty, p);
    ctx.func.signature = compiler.make_sig(&fast_param_tys, fast_ret_ty);

    {
        let mut builder = FunctionBuilder::new(&mut ctx.func, fb_ctx);
        let entry = builder.create_block();
        builder.append_block_params_for_function_params(entry);
        builder.switch_to_block(entry);
        builder.seal_block(entry);
        let bparams = builder.block_params(entry).to_vec();
        let ctx_val = bparams[0];
        let param_vals = bparams[1..].to_vec();
        let mut fl = FastFnLower::new(
            compiler,
            &mut builder,
            ctx_val,
            param_vals,
            sig,
            f.locals_count,
        );
        fl.lower_body(&f.symbol, &f.body, f.ret_local)?;
        builder.finalize(compiler.isa_frontend_config());
    }
    compiler.emit_compiled_func(&sig.fast_sym, ctx, ctrl_plane)?;

    // 2. Thin `<sym>(ctx, env, arg_ptrs..., out) -> TkyStatus` wrapper
    ctx.clear();
    let mut wrap_params = Vec::with_capacity(f.params.len() + 3);
    wrap_params.push(p);
    wrap_params.push(p);
    for _ in &f.params {
        wrap_params.push(p);
    }
    wrap_params.push(p);
    ctx.func.signature = compiler.make_sig(&wrap_params, Some(types::I32));
    {
        let mut builder = FunctionBuilder::new(&mut ctx.func, fb_ctx);
        let entry = builder.create_block();
        builder.append_block_params_for_function_params(entry);
        builder.switch_to_block(entry);
        builder.seal_block(entry);
        let bparams = builder.block_params(entry).to_vec();
        let ctx_val = bparams[0];
        let out_ptr = bparams[2 + f.params.len()];
        let mut call_args = Vec::with_capacity(sig.param_tys.len() + 1);
        call_args.push(ctx_val);
        for (i, &pt) in sig.param_tys.iter().enumerate() {
            let ap = bparams[2 + i];
            let v = match pt {
                ValTy::Int => builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), ap, 8),
                ValTy::Bool => {
                    let b = builder
                        .ins()
                        .load(types::I8, MachMemFlags::trusted(), ap, 8);
                    builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0)
                }
                ValTy::Unit => builder.ins().iconst(types::I32, 0),
                ValTy::Obj => builder.ins().load(p, MachMemFlags::trusted(), ap, 8),
                _ => ap,
            };
            call_args.push(v);
        }
        let fast_fref = compiler.import_internal_func(
            &mut builder,
            &sig.fast_sym,
            &fast_param_tys,
            fast_ret_ty,
        );
        let call = builder.ins().call(fast_fref, &call_args);

        let fuel = builder
            .ins()
            .load(types::I32, MachMemFlags::trusted(), ctx_val, 24);
        let cancelled = builder.ins().icmp_imm_s(IntCC::SignedLessThan, fuel, 0);
        let cancel_blk = builder.create_block();
        let ok_blk = builder.create_block();
        builder.ins().brif(cancelled, cancel_blk, &[], ok_blk, &[]);

        builder.switch_to_block(cancel_blk);
        builder.seal_block(cancel_blk);
        if sig.ret_ty == ValTy::Obj {
            let obj = builder.inst_results(call)[0];
            let d = compiler.import_extern_func(&mut builder, "tky_obj_drop_slow", &[p], None);
            let r =
                compiler.import_extern_func(&mut builder, "tky_rt_release_obj_shared", &[p], None);
            emit_release_obj_inline(&mut builder, obj, d, r);
        }
        let c_st = builder.ins().iconst(types::I32, TKY_DONE_CANCELLED);
        builder.ins().return_(&[c_st]);

        builder.switch_to_block(ok_blk);
        builder.seal_block(ok_blk);
        let zero32 = builder.ins().iconst(types::I32, 0);
        match sig.ret_ty {
            ValTy::Unit => {
                let z = builder.ins().iconst(types::I64, 0);
                builder.ins().store(MachMemFlags::trusted(), z, out_ptr, 0);
                builder.ins().store(MachMemFlags::trusted(), z, out_ptr, 8);
            }
            ValTy::Int => {
                let t = builder.ins().iconst(types::I32, TKY_TAG_INT);
                let v = builder.inst_results(call)[0];
                builder.ins().store(MachMemFlags::trusted(), t, out_ptr, 0);
                builder
                    .ins()
                    .store(MachMemFlags::trusted(), zero32, out_ptr, 4);
                builder.ins().store(MachMemFlags::trusted(), v, out_ptr, 8);
            }
            ValTy::Bool => {
                let t = builder.ins().iconst(types::I32, TKY_TAG_BOOL);
                let b = builder.inst_results(call)[0];
                let v = builder.ins().uextend(types::I64, b);
                builder.ins().store(MachMemFlags::trusted(), t, out_ptr, 0);
                builder
                    .ins()
                    .store(MachMemFlags::trusted(), zero32, out_ptr, 4);
                builder.ins().store(MachMemFlags::trusted(), v, out_ptr, 8);
            }
            ValTy::Obj => {
                let t = builder.ins().iconst(types::I32, TKY_TAG_OBJ);
                let obj = builder.inst_results(call)[0];
                builder.ins().store(MachMemFlags::trusted(), t, out_ptr, 0);
                builder
                    .ins()
                    .store(MachMemFlags::trusted(), zero32, out_ptr, 4);
                builder
                    .ins()
                    .store(MachMemFlags::trusted(), obj, out_ptr, 8);
            }
            _ => {
                let sp = builder.inst_results(call)[0];
                let lo = builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), sp, 0);
                let hi = builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), sp, 8);
                builder.ins().store(MachMemFlags::trusted(), lo, out_ptr, 0);
                builder.ins().store(MachMemFlags::trusted(), hi, out_ptr, 8);
            }
        }
        let ok_st = builder.ins().iconst(types::I32, TKY_DONE_OK);
        builder.ins().return_(&[ok_st]);
        builder.finalize(compiler.isa_frontend_config());
    }
    compiler.emit_compiled_func(&f.symbol, ctx, ctrl_plane)
}
