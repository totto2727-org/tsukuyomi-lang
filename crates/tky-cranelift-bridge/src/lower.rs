use crate::fast_lower::{
    compile_fast_fn_and_wrapper, emit_bounds_check, emit_check_fuel_cancel, emit_checked_div_mod,
    emit_inline_safepoint_fuel, fast_fn_sig_types, fast_ret_uses_sret,
};
use crate::obj_emit::NativeObjectEmitter;
use crate::simd_lower::{
    alloc_temp_simd_slot, load_chunks_from_mem, spill_chunks_to_slot, zero_i8x16,
};
use crate::wire::{
    LocalId, MirWireClosureFn as MirClosureFn, MirWireFn as MirFn, MirWireProgram as MirProgram,
    MirWireTsCapKind, MirWireTsForeignDecl, WireBinOp as BinOp, WireBoxKind as BoxKind,
    WireBuiltinOp as BuiltinOp, WireForeignArg, WireForeignTy as ForeignTy, WireNumTy as NumTy,
    WirePatCond as MirPatCond, WirePlace as MirPlace, WireSimdLocalTy, WireSimdTy,
    WireStmt as MirStmt, WireUnOp as UnOp, WireValTy as ValTy,
};
use cranelift_codegen::control::ControlPlane;
use cranelift_codegen::ir::condcodes::{FloatCC, IntCC};
use cranelift_codegen::ir::{
    types, AbiParam, Block, ExtFuncData, ExternalName, FuncRef, GlobalValueData, InstBuilder,
    MachMemFlags, Signature, StackSlot, StackSlotData, StackSlotKind, Type, UserExternalName,
    UserExternalNameRef, Value,
};
use cranelift_codegen::isa::{CallConv, OwnedTargetIsa};
use cranelift_codegen::Context;
use cranelift_frontend::{FunctionBuilder, FunctionBuilderContext, Variable};
use std::collections::{BTreeMap, BTreeSet};

const NS_INTERNAL_FN: u32 = 0;
const NS_EXTERN_FN: u32 = 1;
const NS_DATA: u32 = 2;

const VAL_SIZE: u32 = 16;
const ENV_SIZE: u32 = 256 * 16;

pub(crate) const TKY_TAG_UNIT: i64 = 0;
pub(crate) const TKY_TAG_INT: i64 = 1;
pub(crate) const TKY_TAG_BOOL: i64 = 2;
pub(crate) const TKY_TAG_OBJ: i64 = 3;
pub(crate) const TKY_TAG_F64: i64 = 4;
pub(crate) const TKY_TAG_F32: i64 = 5;
pub(crate) const TKY_TAG_UINT: i64 = 6;

pub(crate) const TKY_DONE_OK: i64 = 0;
const TKY_DONE_ERR: i64 = 1;
pub(crate) const TKY_DONE_CANCELLED: i64 = 2;

#[derive(Debug, Clone)]
pub(crate) struct FastFnSig {
    pub(crate) fast_sym: String,
    pub(crate) param_tys: Vec<ValTy>,
    pub(crate) ret_ty: ValTy,
    pub(crate) local_tys: Vec<ValTy>,
    pub(crate) invariant_obj_params: Vec<bool>,
    pub(crate) borrowed_param: Vec<i32>,
}

fn is_fast_sig_ty(t: ValTy) -> bool {
    match t {
        ValTy::Val => false,
        ValTy::Simd(sty) => sty.chunk_count() <= 4,
        _ => true,
    }
}

fn foreign_ty_code(ft: ForeignTy) -> u32 {
    match ft {
        ForeignTy::Int => 0,
        ForeignTy::Bool => 1,
        ForeignTy::String => 2,
        ForeignTy::Unit => 3,
        ForeignTy::SlabInt => 4,
        ForeignTy::Val => 5,
        ForeignTy::MutBuf => 6,
    }
}

pub struct ProgramCompiler<'a> {
    isa: &'a OwnedTargetIsa,
    call_conv: CallConv,
    pub(crate) ptr_ty: Type,
    pub(crate) arch: target_lexicon::Architecture,
    obj: &'a mut NativeObjectEmitter,
    user_symbols: BTreeMap<(u32, u32), String>,
    fn_indices: BTreeMap<String, (u32, u32)>,
    defined_syms: BTreeSet<String>,
    ts_foreign_decls: Vec<MirWireTsForeignDecl>,
    fast_fns: BTreeMap<String, FastFnSig>,
    next_internal_id: u32,
    next_extern_id: u32,
}

impl<'a> ProgramCompiler<'a> {
    pub fn new(isa: &'a OwnedTargetIsa, obj: &'a mut NativeObjectEmitter) -> Self {
        let call_conv = isa.default_call_conv();
        let ptr_ty = isa.pointer_type();
        let arch = isa.triple().architecture;
        Self {
            isa,
            call_conv,
            ptr_ty,
            arch,
            obj,
            user_symbols: BTreeMap::new(),
            fn_indices: BTreeMap::new(),
            defined_syms: BTreeSet::new(),
            ts_foreign_decls: Vec::new(),
            fast_fns: BTreeMap::new(),
            next_internal_id: 0,
            next_extern_id: 0,
        }
    }

    pub(crate) fn fast_sig(&self, sym: &str) -> Option<&FastFnSig> {
        self.fast_fns.get(sym)
    }

    pub(crate) fn isa_frontend_config(&self) -> cranelift_codegen::isa::TargetFrontendConfig {
        self.isa.frontend_config()
    }

    pub(crate) fn import_extern_func(
        &mut self,
        builder: &mut FunctionBuilder<'_>,
        name: &str,
        params: &[Type],
        ret: Option<Type>,
    ) -> FuncRef {
        let (ns, idx) = self.register_extern_fn(name);
        let sig = self.make_sig(params, ret);
        let sig_ref = builder.import_signature(sig);
        let user_ref = builder
            .func
            .declare_imported_user_function(UserExternalName::new(ns, idx));
        builder.import_function(ExtFuncData {
            name: ExternalName::User(user_ref),
            signature: sig_ref,
            colocated: false,
            patchable: false,
        })
    }

    pub(crate) fn import_internal_func_multi(
        &mut self,
        builder: &mut FunctionBuilder<'_>,
        name: &str,
        params: &[Type],
        rets: &[Type],
    ) -> FuncRef {
        let (ns, idx) = self.register_internal_fn(name);
        let sig = self.make_sig_multi(params, rets);
        let sig_ref = builder.import_signature(sig);
        let user_ref = builder
            .func
            .declare_imported_user_function(UserExternalName::new(ns, idx));
        let colocated = self.defined_syms.contains(name);
        builder.import_function(ExtFuncData {
            name: ExternalName::User(user_ref),
            signature: sig_ref,
            colocated,
            patchable: false,
        })
    }

    pub(crate) fn intern_str_lit_ptr(
        &mut self,
        builder: &mut FunctionBuilder<'_>,
        s: &str,
    ) -> Value {
        let (ns, idx) = self.intern_string_symbol(s);
        let user_ref = builder
            .func
            .declare_imported_user_function(UserExternalName::new(ns, idx));
        let gv = builder.create_global_value(GlobalValueData::Symbol {
            name: ExternalName::User(user_ref),
            offset: 0.into(),
            colocated: true,
            tls: false,
        });
        let p = self.ptr_ty;
        builder.ins().symbol_value(p, gv)
    }

    pub(crate) fn emit_compiled_func(
        &mut self,
        symbol: &str,
        ctx: &mut Context,
        ctrl_plane: &mut ControlPlane,
    ) -> Result<(), String> {
        let user_named = snapshot_user_named(&ctx.func);
        let compiled = ctx
            .compile(self.isa.as_ref(), ctrl_plane)
            .map_err(|e| format!("Cranelift compile error in `{}`: {:?}", symbol, e))?;
        self.obj
            .define_function(symbol, &user_named, compiled, &self.user_symbols, self.isa)
    }

    fn register_internal_fn(&mut self, name: &str) -> (u32, u32) {
        if let Some(&pair) = self.fn_indices.get(name) {
            return pair;
        }
        let id = self.next_internal_id;
        self.next_internal_id += 1;
        let pair = (NS_INTERNAL_FN, id);
        self.fn_indices.insert(name.to_string(), pair);
        self.user_symbols.insert(pair, name.to_string());
        pair
    }

    fn register_extern_fn(&mut self, name: &str) -> (u32, u32) {
        if let Some(&pair) = self.fn_indices.get(name) {
            return pair;
        }
        let id = self.next_extern_id;
        self.next_extern_id += 1;
        let pair = (NS_EXTERN_FN, id);
        self.fn_indices.insert(name.to_string(), pair);
        self.user_symbols.insert(pair, name.to_string());
        pair
    }

    fn intern_string_symbol(&mut self, value: &str) -> (u32, u32) {
        let (id, sym_name) = self.obj.intern_string(value);
        let pair = (NS_DATA, id);
        self.user_symbols.insert(pair, sym_name);
        pair
    }

    pub fn compile_program(&mut self, program: &MirProgram) -> Result<(), String> {
        self.ts_foreign_decls = program.ts_foreign_decls.clone();
        self.fast_fns.clear();
        self.defined_syms.clear();
        for ef in &program.extern_fast_sigs {
            if is_fast_sig_ty(ef.ret_ty) && ef.param_tys.iter().all(|t| is_fast_sig_ty(*t)) {
                let fast_sym = format!("{}_fast", ef.symbol);
                self.register_extern_fn(&ef.symbol);
                self.register_extern_fn(&fast_sym);
                self.fast_fns.insert(
                    ef.symbol.clone(),
                    FastFnSig {
                        fast_sym,
                        param_tys: ef.param_tys.clone(),
                        ret_ty: ef.ret_ty,
                        local_tys: Vec::new(),
                        invariant_obj_params: Vec::new(),
                        borrowed_param: Vec::new(),
                    },
                );
            }
        }
        for c in &program.closures {
            self.defined_syms.insert(c.symbol.clone());
            self.register_internal_fn(&c.symbol);
        }
        for f in &program.functions {
            self.defined_syms.insert(f.symbol.clone());
            self.register_internal_fn(&f.symbol);
            if f.is_fast
                && f.param_tys.len() == f.params.len()
                && f.local_tys.len() == f.locals_count
                && is_fast_sig_ty(f.ret_ty)
                && f.param_tys.iter().all(|t| is_fast_sig_ty(*t))
            {
                let fast_sym = format!("{}_fast", f.symbol);
                self.defined_syms.insert(fast_sym.clone());
                self.register_internal_fn(&fast_sym);
                self.fast_fns.insert(
                    f.symbol.clone(),
                    FastFnSig {
                        fast_sym,
                        param_tys: f.param_tys.clone(),
                        ret_ty: f.ret_ty,
                        local_tys: f.local_tys.clone(),
                        invariant_obj_params: f.invariant_obj_params.clone(),
                        borrowed_param: f.borrowed_param.clone(),
                    },
                );
            }
        }
        for ff in &program.foreign_decls {
            self.register_extern_fn(&ff.c_symbol);
        }

        let mut fb_ctx = FunctionBuilderContext::new();
        let mut ctx = Context::new();
        let mut ctrl_plane = ControlPlane::default();

        for c in &program.closures {
            self.compile_closure(c, &mut ctx, &mut fb_ctx, &mut ctrl_plane)?;
        }
        for f in &program.functions {
            if let Some(sig) = self.fast_fns.get(&f.symbol).cloned() {
                compile_fast_fn_and_wrapper(self, f, &sig, &mut ctx, &mut fb_ctx, &mut ctrl_plane)?;
            } else {
                self.compile_fn(f, &mut ctx, &mut fb_ctx, &mut ctrl_plane)?;
            }
        }
        if !program.entry_fn.is_empty() {
            self.compile_main_entry(&program.entry_fn, &mut ctx, &mut fb_ctx, &mut ctrl_plane)?;
        }

        Ok(())
    }

    pub(crate) fn make_sig(&self, params: &[Type], ret: Option<Type>) -> Signature {
        let mut sig = Signature::new(self.call_conv);
        for &t in params {
            sig.params.push(AbiParam::new(t));
        }
        if let Some(r) = ret {
            sig.returns.push(AbiParam::new(r));
        }
        sig
    }

    pub(crate) fn make_sig_multi(&self, params: &[Type], rets: &[Type]) -> Signature {
        let mut sig = Signature::new(self.call_conv);
        for &t in params {
            sig.params.push(AbiParam::new(t));
        }
        for &r in rets {
            sig.returns.push(AbiParam::new(r));
        }
        sig
    }

    fn compile_main_entry(
        &mut self,
        entry_fn: &str,
        ctx: &mut Context,
        fb_ctx: &mut FunctionBuilderContext,
        ctrl_plane: &mut ControlPlane,
    ) -> Result<(), String> {
        ctx.clear();
        ctx.func.signature = self.make_sig(&[types::I32, self.ptr_ty], Some(types::I32));

        let entry_pair = self.register_internal_fn(entry_fn);
        let cl_main_pair = self.register_extern_fn("tky_cl_main");

        let entry_sig = self.make_sig(&[self.ptr_ty, self.ptr_ty, self.ptr_ty], Some(types::I32));
        let entry_sig_ref = ctx.func.import_signature(entry_sig);
        let entry_name_ref = ctx
            .func
            .declare_imported_user_function(UserExternalName::new(entry_pair.0, entry_pair.1));
        let entry_fref = ctx.func.import_function(ExtFuncData {
            name: ExternalName::User(entry_name_ref),
            signature: entry_sig_ref,
            colocated: self.defined_syms.contains(entry_fn),
            patchable: false,
        });

        let cl_main_sig = self.make_sig(&[types::I32, self.ptr_ty, self.ptr_ty], Some(types::I32));
        let cl_main_sig_ref = ctx.func.import_signature(cl_main_sig);
        let cl_main_name_ref = ctx
            .func
            .declare_imported_user_function(UserExternalName::new(cl_main_pair.0, cl_main_pair.1));
        let cl_main_fref = ctx.func.import_function(ExtFuncData {
            name: ExternalName::User(cl_main_name_ref),
            signature: cl_main_sig_ref,
            colocated: false,
            patchable: false,
        });

        {
            let mut builder = FunctionBuilder::new(&mut ctx.func, fb_ctx);
            let block = builder.create_block();
            builder.append_block_params_for_function_params(block);
            builder.switch_to_block(block);
            builder.seal_block(block);

            let argc = builder.block_params(block)[0];
            let argv = builder.block_params(block)[1];
            let entry_addr = builder.ins().func_addr(self.ptr_ty, entry_fref);
            let call = builder.ins().call(cl_main_fref, &[argc, argv, entry_addr]);
            let rc = builder.inst_results(call)[0];
            builder.ins().return_(&[rc]);
            builder.finalize(self.isa.frontend_config());
        }

        let user_named = snapshot_user_named(&ctx.func);
        let compiled = ctx
            .compile(self.isa.as_ref(), ctrl_plane)
            .map_err(|e| format!("Cranelift compile error in `main`: {:?}", e))?;
        self.obj
            .define_function("main", &user_named, compiled, &self.user_symbols, self.isa)
    }

    fn compile_fn(
        &mut self,
        f: &MirFn,
        ctx: &mut Context,
        fb_ctx: &mut FunctionBuilderContext,
        ctrl_plane: &mut ControlPlane,
    ) -> Result<(), String> {
        ctx.clear();
        let mut param_tys = Vec::with_capacity(f.params.len() + 3);
        param_tys.push(self.ptr_ty); // ctx
        param_tys.push(self.ptr_ty); // env
        for _ in &f.params {
            param_tys.push(self.ptr_ty); // arg_i: *const TkyVal
        }
        param_tys.push(self.ptr_ty); // out: *mut TkyOutcome
        ctx.func.signature = self.make_sig(&param_tys, Some(types::I32));

        let mut builder = FunctionBuilder::new(&mut ctx.func, fb_ctx);
        let entry_block = builder.create_block();
        builder.append_block_params_for_function_params(entry_block);
        builder.switch_to_block(entry_block);
        builder.seal_block(entry_block);

        let bparams = builder.block_params(entry_block).to_vec();
        let ctx_val = bparams[0];
        let env_val = bparams[1];
        let param_ptrs: Vec<Value> = bparams[2..2 + f.params.len()].to_vec();
        let out_ptr = bparams[2 + f.params.len()];

        {
            let meta = FnMeta {
                locals_count: f.locals_count,
                simd_locals_count: f.simd_locals_count,
                simd_local_tys: f.simd_local_tys.clone(),
                fn_sym: Some(f.symbol.clone()),
                param_count: f.params.len(),
            };
            let mut fl = FnLower::new(
                self,
                &mut builder,
                ctx_val,
                env_val,
                out_ptr,
                FnKind::TopLevel { param_ptrs },
                meta,
            );
            fl.lower_body(&f.body, f.ret_local)?;
        }

        builder.finalize(self.isa.frontend_config());
        let user_named = snapshot_user_named(&ctx.func);
        let compiled = ctx
            .compile(self.isa.as_ref(), ctrl_plane)
            .map_err(|e| format!("Cranelift compile error in `{}`: {:?}", f.symbol, e))?;
        self.obj.define_function(
            &f.symbol,
            &user_named,
            compiled,
            &self.user_symbols,
            self.isa,
        )
    }

    fn compile_closure(
        &mut self,
        c: &MirClosureFn,
        ctx: &mut Context,
        fb_ctx: &mut FunctionBuilderContext,
        ctrl_plane: &mut ControlPlane,
    ) -> Result<(), String> {
        ctx.clear();
        let param_tys = [
            self.ptr_ty, // ctx
            self.ptr_ty, // env
            self.ptr_ty, // captures
            types::I32,  // argc
            self.ptr_ty, // argv
            self.ptr_ty, // out
        ];
        ctx.func.signature = self.make_sig(&param_tys, Some(types::I32));

        let mut builder = FunctionBuilder::new(&mut ctx.func, fb_ctx);
        let entry_block = builder.create_block();
        builder.append_block_params_for_function_params(entry_block);
        builder.switch_to_block(entry_block);
        builder.seal_block(entry_block);

        let bparams = builder.block_params(entry_block).to_vec();
        let ctx_val = bparams[0];
        let env_val = bparams[1];
        let captures_ptr = bparams[2];
        let argv_ptr = bparams[4];
        let out_ptr = bparams[5];

        {
            let meta = FnMeta {
                locals_count: c.locals_count,
                simd_locals_count: c.simd_locals_count,
                simd_local_tys: c.simd_local_tys.clone(),
                fn_sym: None,
                param_count: 0,
            };
            let mut fl = FnLower::new(
                self,
                &mut builder,
                ctx_val,
                env_val,
                out_ptr,
                FnKind::Closure {
                    captures_ptr,
                    argv_ptr,
                },
                meta,
            );
            fl.lower_body(&c.body, c.ret_local)?;
        }

        builder.finalize(self.isa.frontend_config());
        let user_named = snapshot_user_named(&ctx.func);
        let compiled = ctx
            .compile(self.isa.as_ref(), ctrl_plane)
            .map_err(|e| format!("Cranelift compile error in closure `{}`: {:?}", c.symbol, e))?;
        self.obj.define_function(
            &c.symbol,
            &user_named,
            compiled,
            &self.user_symbols,
            self.isa,
        )
    }
}

fn snapshot_user_named(
    func: &cranelift_codegen::ir::Function,
) -> BTreeMap<UserExternalNameRef, UserExternalName> {
    func.params
        .user_named_funcs()
        .iter()
        .map(|(k, v)| (k, v.clone()))
        .collect()
}

enum FnKind {
    TopLevel {
        param_ptrs: Vec<Value>,
    },
    Closure {
        captures_ptr: Value,
        argv_ptr: Value,
    },
}

fn find_boxed_tail_idx(stmts: &[MirStmt], target: LocalId) -> Option<(usize, LocalId)> {
    let mut cur_target = target;
    let mut i = stmts.len();
    while i > 0 {
        i -= 1;
        match &stmts[i] {
            MirStmt::Release { .. } => {}
            MirStmt::AssignCopy {
                dst,
                src: MirPlace::Local { index: src },
            } if *dst == cur_target => {
                cur_target = *src;
            }
            _ => return Some((i, cur_target)),
        }
    }
    None
}

fn stmts_have_boxed_self_tail_call(stmts: &[MirStmt], target: LocalId, fn_sym: &str) -> bool {
    let Some((idx, eff_target)) = find_boxed_tail_idx(stmts, target) else {
        return false;
    };
    match &stmts[idx] {
        MirStmt::CallDirect {
            dst,
            symbol,
            env_var,
            ..
        } => *dst == eff_target && symbol == fn_sym && env_var.is_none(),
        MirStmt::If {
            dst,
            then_body,
            then_val,
            else_body,
            else_val,
            ..
        } => {
            *dst == eff_target
                && (stmts_have_boxed_self_tail_call(then_body, *then_val, fn_sym)
                    || stmts_have_boxed_self_tail_call(else_body, *else_val, fn_sym))
        }
        MirStmt::Match { dst, arms, .. } => {
            *dst == eff_target
                && arms
                    .iter()
                    .any(|arm| stmts_have_boxed_self_tail_call(&arm.body, arm.result_val, fn_sym))
        }
        _ => false,
    }
}

pub(crate) struct FnLower<'a, 'b, 'c> {
    pub(crate) compiler: &'a mut ProgramCompiler<'b>,
    pub(crate) builder: &'a mut FunctionBuilder<'c>,
    pub(crate) ctx_val: Value,
    env_val: Value,
    out_ptr: Value,
    kind: FnKind,
    fn_sym: Option<String>,
    param_count: usize,
    locals_count: usize,
    locals_slot: StackSlot,
    tmp_out_slot: StackSlot,
    tail_loop_blk: Option<Block>,
    tail_reset_blk: Option<Block>,
    used_tail_loop: bool,
    param_ptr_vars: Vec<Variable>,
    cur_params_slot: Option<StackSlot>,
    tail_args_slot: Option<StackSlot>,
    st_var: Variable,
    pub(crate) simd_locals: BTreeMap<LocalId, (WireSimdTy, Vec<Variable>)>,
    pub(crate) legacy_simd_vars: Vec<Variable>,
    pub(crate) legacy_simd_mode: bool,
    cleanup_block: Block,
    catch_stack: Vec<(Block, LocalId)>,
    env_map: BTreeMap<String, Value>,
    func_refs: BTreeMap<String, FuncRef>,
    pub(crate) terminated: bool,
}

struct FnMeta {
    locals_count: usize,
    simd_locals_count: usize,
    simd_local_tys: Vec<WireSimdLocalTy>,
    fn_sym: Option<String>,
    param_count: usize,
}

impl<'a, 'b, 'c> FnLower<'a, 'b, 'c> {
    fn new(
        compiler: &'a mut ProgramCompiler<'b>,
        builder: &'a mut FunctionBuilder<'c>,
        ctx_val: Value,
        env_val: Value,
        out_ptr: Value,
        kind: FnKind,
        meta: FnMeta,
    ) -> Self {
        let FnMeta {
            locals_count,
            simd_locals_count,
            simd_local_tys,
            fn_sym,
            param_count,
        } = meta;
        let locals_bytes = (locals_count.max(1) as u32) * VAL_SIZE;
        let locals_slot = builder.create_sized_stack_slot(StackSlotData::new(
            StackSlotKind::ExplicitSlot,
            locals_bytes,
            3,
        ));
        let tmp_out_slot = builder.create_sized_stack_slot(StackSlotData::new(
            StackSlotKind::ExplicitSlot,
            VAL_SIZE,
            3,
        ));

        let st_var = builder.declare_var(types::I32);
        let ok = builder.ins().iconst(types::I32, TKY_DONE_OK);
        builder.def_var(st_var, ok);

        let p = compiler.ptr_ty;
        let zero64 = builder.ins().iconst(types::I64, 0);
        for i in 0..locals_count {
            let off = (i as i32) * (VAL_SIZE as i32);
            builder.ins().stack_store(p, zero64, locals_slot, off);
            builder.ins().stack_store(p, zero64, locals_slot, off + 8);
        }
        builder.ins().stack_store(p, zero64, tmp_out_slot, 0);
        builder.ins().stack_store(p, zero64, tmp_out_slot, 8);

        let mut simd_locals = BTreeMap::new();
        let mut legacy_simd_vars = Vec::new();
        let legacy_simd_mode = simd_local_tys.is_empty() && simd_locals_count > 0;
        if !simd_local_tys.is_empty() || legacy_simd_mode {
            let zero_vec = zero_i8x16(builder);
            for entry in &simd_local_tys {
                let k = entry.ty.chunk_count();
                let mut vars = Vec::with_capacity(k);
                for _ in 0..k {
                    let sv = builder.declare_var(types::I8X16);
                    builder.def_var(sv, zero_vec);
                    vars.push(sv);
                }
                simd_locals.insert(entry.local, (entry.ty, vars));
            }
            if legacy_simd_mode {
                legacy_simd_vars.reserve(simd_locals_count);
                for _ in 0..simd_locals_count {
                    let sv = builder.declare_var(types::I8X16);
                    builder.def_var(sv, zero_vec);
                    legacy_simd_vars.push(sv);
                }
            }
        }

        let cleanup_block = builder.create_block();

        Self {
            compiler,
            builder,
            ctx_val,
            env_val,
            out_ptr,
            kind,
            fn_sym,
            param_count,
            locals_count,
            locals_slot,
            tmp_out_slot,
            tail_loop_blk: None,
            tail_reset_blk: None,
            used_tail_loop: false,
            param_ptr_vars: Vec::new(),
            cur_params_slot: None,
            tail_args_slot: None,
            st_var,
            simd_locals,
            legacy_simd_vars,
            legacy_simd_mode,
            cleanup_block,
            catch_stack: Vec::new(),
            env_map: BTreeMap::new(),
            func_refs: BTreeMap::new(),
            terminated: false,
        }
    }

    pub(crate) fn is_aarch64(&self) -> bool {
        matches!(self.compiler.arch, target_lexicon::Architecture::Aarch64(_))
    }

    pub(crate) fn ptr_ty(&self) -> Type {
        self.compiler.ptr_ty
    }

    pub(crate) fn local_ptr(&mut self, id: LocalId) -> Value {
        let p = self.ptr_ty();
        let off = (id as i32) * (VAL_SIZE as i32);
        self.builder.ins().stack_addr(p, self.locals_slot, off)
    }

    pub(crate) fn tmp_out_ptr(&mut self) -> Value {
        let p = self.ptr_ty();
        self.builder.ins().stack_addr(p, self.tmp_out_slot, 0)
    }

    fn env_ptr(&self, env_var: &Option<String>) -> Value {
        match env_var {
            Some(name) => *self.env_map.get(name).unwrap_or(&self.env_val),
            None => self.env_val,
        }
    }

    pub(crate) fn get_extern_fref(
        &mut self,
        name: &str,
        params: &[Type],
        ret: Option<Type>,
    ) -> FuncRef {
        if let Some(&fref) = self.func_refs.get(name) {
            return fref;
        }
        let (ns, idx) = self.compiler.register_extern_fn(name);
        let sig = self.compiler.make_sig(params, ret);
        let sig_ref = self.builder.import_signature(sig);
        let user_ref = self
            .builder
            .func
            .declare_imported_user_function(UserExternalName::new(ns, idx));
        let fref = self.builder.import_function(ExtFuncData {
            name: ExternalName::User(user_ref),
            signature: sig_ref,
            colocated: false,
            patchable: false,
        });
        self.func_refs.insert(name.to_string(), fref);
        fref
    }

    fn get_internal_fref_multi(&mut self, name: &str, params: &[Type], rets: &[Type]) -> FuncRef {
        if let Some(&fref) = self.func_refs.get(name) {
            return fref;
        }
        let (ns, idx) = self.compiler.register_internal_fn(name);
        let sig = self.compiler.make_sig_multi(params, rets);
        let sig_ref = self.builder.import_signature(sig);
        let user_ref = self
            .builder
            .func
            .declare_imported_user_function(UserExternalName::new(ns, idx));
        let colocated = self.compiler.defined_syms.contains(name);
        let fref = self.builder.import_function(ExtFuncData {
            name: ExternalName::User(user_ref),
            signature: sig_ref,
            colocated,
            patchable: false,
        });
        self.func_refs.insert(name.to_string(), fref);
        fref
    }

    fn box_simd_into_ptr(&mut self, dst_ptr: Value, ty: WireSimdTy, chunks: &[Value]) {
        let p = self.ptr_ty();
        let slot_addr = spill_chunks_to_slot(self.builder, p, ty, chunks);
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
            .call(fref, &[dst_ptr, ec, lc, slot_addr, tb]);
    }

    fn unbox_ptr_into_simd(
        &mut self,
        dst: LocalId,
        ty: WireSimdTy,
        src_ptr: Value,
    ) -> Result<(), String> {
        let p = self.ptr_ty();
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
        let call = self.builder.ins().call(fref, &[src_ptr, ec, lc, tb]);
        let data_p = self.builder.inst_results(call)[0];
        let chunks = load_chunks_from_mem(self.builder, ty, data_p, false);
        self.def_simd_chunks(dst, &chunks)
    }

    fn copy_local_option_a(&mut self, dst: LocalId, src: LocalId) -> Result<(), String> {
        let dst_simd = self.simd_locals.get(&dst).map(|(t, _)| *t);
        let src_simd = self.simd_locals.get(&src).map(|(t, _)| *t);
        match (dst_simd, src_simd) {
            (Some(_), Some(_)) => {
                let chunks = self.use_simd_chunks(src)?;
                self.def_simd_chunks(dst, &chunks)
            }
            (Some(dty), None) => {
                let sp = self.local_ptr(src);
                self.unbox_ptr_into_simd(dst, dty, sp)
            }
            (None, Some(sty)) => {
                let chunks = self.use_simd_chunks(src)?;
                let dp = self.local_ptr(dst);
                self.box_simd_into_ptr(dp, sty, &chunks);
                Ok(())
            }
            (None, None) => {
                let d = self.local_ptr(dst);
                let v = self.local_ptr(src);
                self.call_retain_into(d, v);
                Ok(())
            }
        }
    }

    fn load_fast_arg(&mut self, local: LocalId, pt: ValTy) -> Result<Vec<Value>, String> {
        let p = self.ptr_ty();
        match pt {
            ValTy::Int | ValTy::U64 => Ok(vec![self.load_i64(local)]),
            ValTy::Bool => Ok(vec![self.load_bool(local)]),
            ValTy::Unit => Ok(vec![self.builder.ins().iconst(types::I32, 0)]),
            ValTy::Obj => Ok(vec![self.load_i64(local)]),
            ValTy::I8 | ValTy::U8 => {
                let r = self.load_i64(local);
                Ok(vec![self.builder.ins().ireduce(types::I8, r)])
            }
            ValTy::I16 | ValTy::U16 => {
                let r = self.load_i64(local);
                Ok(vec![self.builder.ins().ireduce(types::I16, r)])
            }
            ValTy::I32 | ValTy::U32 => {
                let r = self.load_i64(local);
                Ok(vec![self.builder.ins().ireduce(types::I32, r)])
            }
            ValTy::F32 => Ok(vec![self.load_f32(local)]),
            ValTy::F64 => Ok(vec![self.load_f64(local)]),
            ValTy::Simd(sty) => {
                if self.simd_locals.contains_key(&local) {
                    self.use_simd_chunks(local)
                } else {
                    let sp = self.local_ptr(local);
                    let ec = self
                        .builder
                        .ins()
                        .iconst(types::I32, i64::from(sty.elem_code()));
                    let lc = self.builder.ins().iconst(types::I32, i64::from(sty.lanes));
                    let tb = self
                        .builder
                        .ins()
                        .iconst(types::I32, i64::from(sty.total_bytes()));
                    let fref = self.get_extern_fref(
                        "tky_cl_simd_unbox_ptr",
                        &[p, types::I32, types::I32, types::I32],
                        Some(p),
                    );
                    let call = self.builder.ins().call(fref, &[sp, ec, lc, tb]);
                    let data_p = self.builder.inst_results(call)[0];
                    Ok(load_chunks_from_mem(self.builder, sty, data_p, false))
                }
            }
            ValTy::Val => Ok(vec![self.local_ptr(local)]),
        }
    }

    fn store_fast_ret(
        &mut self,
        dst: LocalId,
        ret_ty: ValTy,
        results: &[Value],
    ) -> Result<(), String> {
        match ret_ty {
            ValTy::Int => self.store_primitive(dst, TKY_TAG_INT, results[0]),
            ValTy::U64 => self.store_primitive(dst, TKY_TAG_UINT, results[0]),
            ValTy::I8 | ValTy::I16 | ValTy::I32 => {
                let ext = self.builder.ins().sextend(types::I64, results[0]);
                self.store_primitive(dst, TKY_TAG_INT, ext);
            }
            ValTy::U8 | ValTy::U16 | ValTy::U32 => {
                let ext = self.builder.ins().uextend(types::I64, results[0]);
                self.store_primitive(dst, TKY_TAG_UINT, ext);
            }
            ValTy::F32 => {
                let b32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), results[0]);
                let b64 = self.builder.ins().uextend(types::I64, b32);
                self.store_primitive(dst, TKY_TAG_F32, b64);
            }
            ValTy::F64 => {
                let b64 = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), results[0]);
                self.store_primitive(dst, TKY_TAG_F64, b64);
            }
            ValTy::Bool => {
                let ext = self.builder.ins().uextend(types::I64, results[0]);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            ValTy::Unit => self.store_unit(dst),
            ValTy::Obj => self.store_primitive(dst, TKY_TAG_OBJ, results[0]),
            ValTy::Simd(sty) => {
                if self.simd_locals.contains_key(&dst) {
                    self.def_simd_chunks(dst, results)?;
                } else {
                    let dp = self.local_ptr(dst);
                    self.box_simd_into_ptr(dp, sty, results);
                }
            }
            ValTy::Val => {
                let dp = self.local_ptr(dst);
                self.call_move_into(dp, results[0]);
            }
        }
        Ok(())
    }

    fn emit_check_status_simd(
        &mut self,
        st: Value,
        dst: LocalId,
        dty: WireSimdTy,
    ) -> Result<(), String> {
        self.builder.def_var(self.st_var, st);
        let tmp_ptr = self.tmp_out_ptr();

        if let Some(&(catch_block, err_local)) = self.catch_stack.last() {
            let is_err = self
                .builder
                .ins()
                .icmp_imm_s(IntCC::Equal, st, TKY_DONE_ERR);
            let on_err = self.builder.create_block();
            let not_err = self.builder.create_block();
            self.builder.ins().brif(is_err, on_err, &[], not_err, &[]);

            self.builder.switch_to_block(on_err);
            self.builder.seal_block(on_err);
            let err_ptr = self.local_ptr(err_local);
            self.call_move_into(err_ptr, tmp_ptr);
            let ok = self.builder.ins().iconst(types::I32, TKY_DONE_OK);
            self.builder.def_var(self.st_var, ok);
            self.builder.ins().jump(catch_block, &[]);

            self.builder.switch_to_block(not_err);
            self.builder.seal_block(not_err);
            let is_ok = self.builder.ins().icmp_imm_s(IntCC::Equal, st, TKY_DONE_OK);
            let ok_block = self.builder.create_block();
            let cancel_block = self.builder.create_block();
            self.builder
                .ins()
                .brif(is_ok, ok_block, &[], cancel_block, &[]);

            self.builder.switch_to_block(cancel_block);
            self.builder.seal_block(cancel_block);
            self.call_release(tmp_ptr);
            self.builder.ins().jump(self.cleanup_block, &[]);

            self.builder.switch_to_block(ok_block);
            self.builder.seal_block(ok_block);
        } else {
            let is_ok = self.builder.ins().icmp_imm_s(IntCC::Equal, st, TKY_DONE_OK);
            let ok_block = self.builder.create_block();
            let fail_block = self.builder.create_block();
            self.builder
                .ins()
                .brif(is_ok, ok_block, &[], fail_block, &[]);

            self.builder.switch_to_block(fail_block);
            self.builder.seal_block(fail_block);
            self.copy_val_raw(self.out_ptr, tmp_ptr);
            self.zero_val_raw(tmp_ptr);
            self.builder.ins().jump(self.cleanup_block, &[]);

            self.builder.switch_to_block(ok_block);
            self.builder.seal_block(ok_block);
        }

        self.unbox_ptr_into_simd(dst, dty, tmp_ptr)?;
        self.call_release(tmp_ptr);
        self.zero_val_raw(tmp_ptr);
        Ok(())
    }

    fn get_internal_fref(&mut self, name: &str, params: &[Type], ret: Option<Type>) -> FuncRef {
        if let Some(&fref) = self.func_refs.get(name) {
            return fref;
        }
        let (ns, idx) = self.compiler.register_internal_fn(name);
        let sig = self.compiler.make_sig(params, ret);
        let sig_ref = self.builder.import_signature(sig);
        let user_ref = self
            .builder
            .func
            .declare_imported_user_function(UserExternalName::new(ns, idx));
        let colocated = self.compiler.defined_syms.contains(name);
        let fref = self.builder.import_function(ExtFuncData {
            name: ExternalName::User(user_ref),
            signature: sig_ref,
            colocated,
            patchable: false,
        });
        self.func_refs.insert(name.to_string(), fref);
        fref
    }

    fn string_literal_ptr(&mut self, s: &str) -> Value {
        let (ns, idx) = self.compiler.intern_string_symbol(s);
        let user_ref = self
            .builder
            .func
            .declare_imported_user_function(UserExternalName::new(ns, idx));
        let gv = self.builder.create_global_value(GlobalValueData::Symbol {
            name: ExternalName::User(user_ref),
            offset: 0.into(),
            colocated: true,
            tls: false,
        });
        let p = self.ptr_ty();
        self.builder.ins().symbol_value(p, gv)
    }

    pub(crate) fn call_release(&mut self, val_ptr: Value) {
        let tag = self
            .builder
            .ins()
            .load(types::I32, MachMemFlags::trusted(), val_ptr, 0);
        let is_obj = self
            .builder
            .ins()
            .icmp_imm_s(IntCC::Equal, tag, TKY_TAG_OBJ);
        let rel_block = self.builder.create_block();
        let cont_block = self.builder.create_block();
        self.builder
            .ins()
            .brif(is_obj, rel_block, &[], cont_block, &[]);

        self.builder.switch_to_block(rel_block);
        self.builder.seal_block(rel_block);
        let p = self.ptr_ty();
        let fref = self.get_extern_fref("tky_cl_release", &[p], None);
        self.builder.ins().call(fref, &[val_ptr]);
        self.builder.ins().jump(cont_block, &[]);

        self.builder.switch_to_block(cont_block);
        self.builder.seal_block(cont_block);
    }

    fn call_retain_into(&mut self, dst: Value, src: Value) {
        let p = self.ptr_ty();
        let fref = self.get_extern_fref("tky_cl_retain_into", &[p, p], None);
        self.builder.ins().call(fref, &[dst, src]);
    }

    fn call_move_into(&mut self, dst: Value, src: Value) {
        let p = self.ptr_ty();
        let fref = self.get_extern_fref("tky_cl_move_into", &[p, p], None);
        self.builder.ins().call(fref, &[dst, src]);
    }

    pub(crate) fn store_primitive(&mut self, dst: LocalId, tag: i64, payload: Value) {
        let dst_ptr = self.local_ptr(dst);
        self.call_release(dst_ptr);
        let tag_v = self.builder.ins().iconst(types::I32, tag);
        let zero32 = self.builder.ins().iconst(types::I32, 0);
        self.builder
            .ins()
            .store(MachMemFlags::trusted(), tag_v, dst_ptr, 0);
        self.builder
            .ins()
            .store(MachMemFlags::trusted(), zero32, dst_ptr, 4);
        self.builder
            .ins()
            .store(MachMemFlags::trusted(), payload, dst_ptr, 8);
    }

    fn store_unit(&mut self, dst: LocalId) {
        let zero64 = self.builder.ins().iconst(types::I64, 0);
        self.store_primitive(dst, TKY_TAG_UNIT, zero64);
    }

    pub(crate) fn load_i64(&mut self, local: LocalId) -> Value {
        let p = self.ptr_ty();
        let off = (local as i32) * (VAL_SIZE as i32) + 8;
        self.builder
            .ins()
            .stack_load(p, types::I64, self.locals_slot, off)
    }

    fn load_bool(&mut self, local: LocalId) -> Value {
        let p = self.ptr_ty();
        let off = (local as i32) * (VAL_SIZE as i32) + 8;
        let b = self
            .builder
            .ins()
            .stack_load(p, types::I8, self.locals_slot, off);
        self.builder.ins().icmp_imm_s(IntCC::NotEqual, b, 0)
    }

    fn copy_val_raw(&mut self, dst_ptr: Value, src_ptr: Value) {
        let lo = self
            .builder
            .ins()
            .load(types::I64, MachMemFlags::trusted(), src_ptr, 0);
        let hi = self
            .builder
            .ins()
            .load(types::I64, MachMemFlags::trusted(), src_ptr, 8);
        self.builder
            .ins()
            .store(MachMemFlags::trusted(), lo, dst_ptr, 0);
        self.builder
            .ins()
            .store(MachMemFlags::trusted(), hi, dst_ptr, 8);
    }

    fn zero_val_raw(&mut self, ptr: Value) {
        let zero = self.builder.ins().iconst(types::I64, 0);
        self.builder
            .ins()
            .store(MachMemFlags::trusted(), zero, ptr, 0);
        self.builder
            .ins()
            .store(MachMemFlags::trusted(), zero, ptr, 8);
    }

    fn pack_locals_array(&mut self, locals: &[LocalId]) -> Value {
        let p = self.ptr_ty();
        if locals.is_empty() {
            return self.builder.ins().iconst(p, 0);
        }
        let slot = self.builder.create_sized_stack_slot(StackSlotData::new(
            StackSlotKind::ExplicitSlot,
            (locals.len() as u32) * VAL_SIZE,
            3,
        ));
        for (i, &loc) in locals.iter().enumerate() {
            let src_off = (loc as i32) * (VAL_SIZE as i32);
            let dst_off = (i as i32) * (VAL_SIZE as i32);
            let lo = self
                .builder
                .ins()
                .stack_load(p, types::I64, self.locals_slot, src_off);
            let hi = self
                .builder
                .ins()
                .stack_load(p, types::I64, self.locals_slot, src_off + 8);
            self.builder.ins().stack_store(p, lo, slot, dst_off);
            self.builder.ins().stack_store(p, hi, slot, dst_off + 8);
        }
        self.builder.ins().stack_addr(p, slot, 0)
    }

    fn emit_tail_jump(&mut self, args: &[LocalId]) -> Result<(), String> {
        let p = self.ptr_ty();
        let tail_args_slot = self.tail_args_slot.expect("tail_args_slot");
        let tail_reset_blk = self.tail_reset_blk.expect("tail_reset_blk");
        for (i, &a) in args.iter().enumerate() {
            let dst_ptr =
                self.builder
                    .ins()
                    .stack_addr(p, tail_args_slot, (i as i32) * (VAL_SIZE as i32));
            if let Some(sty) = self.simd_locals.get(&a).map(|(t, _)| *t) {
                let chunks = self.use_simd_chunks(a)?;
                self.box_simd_into_ptr(dst_ptr, sty, &chunks);
            } else {
                let src_ptr = self.local_ptr(a);
                self.call_retain_into(dst_ptr, src_ptr);
            }
        }
        self.used_tail_loop = true;
        self.builder.ins().jump(tail_reset_blk, &[]);
        self.terminated = true;
        Ok(())
    }

    fn lower_stmts_tail(&mut self, stmts: &[MirStmt], target_local: LocalId) -> Result<(), String> {
        let Some(ref fn_sym) = self.fn_sym.clone() else {
            for s in stmts {
                if self.terminated {
                    break;
                }
                self.lower_stmt(s)?;
            }
            return Ok(());
        };
        let Some((tail_idx, eff_target)) = find_boxed_tail_idx(stmts, target_local) else {
            for s in stmts {
                if self.terminated {
                    break;
                }
                self.lower_stmt(s)?;
            }
            return Ok(());
        };
        for s in &stmts[..tail_idx] {
            if self.terminated {
                return Ok(());
            }
            self.lower_stmt(s)?;
        }
        if self.terminated {
            return Ok(());
        }
        let p = self.ptr_ty();
        match &stmts[tail_idx] {
            MirStmt::CallDirect {
                dst,
                symbol,
                args,
                env_var,
            } if self.catch_stack.is_empty()
                && env_var.is_none()
                && *dst == eff_target
                && symbol == fn_sym
                && args.len() == self.param_count =>
            {
                self.emit_tail_jump(args)?;
                return Ok(());
            }
            MirStmt::If {
                cond,
                then_body,
                else_body,
                dst,
                then_val,
                else_val,
            } if self.catch_stack.is_empty() && *dst == eff_target => {
                let cond_b = self.load_bool(*cond);
                let then_block = self.builder.create_block();
                let else_block = self.builder.create_block();
                let merge_block = self.builder.create_block();
                self.builder
                    .ins()
                    .brif(cond_b, then_block, &[], else_block, &[]);

                self.builder.switch_to_block(then_block);
                self.builder.seal_block(then_block);
                self.terminated = false;
                self.lower_stmts_tail(then_body, *then_val)?;
                let then_term = self.terminated;
                if !then_term {
                    let d = self.local_ptr(*dst);
                    let v = self.local_ptr(*then_val);
                    self.call_retain_into(d, v);
                    self.builder.ins().jump(merge_block, &[]);
                }

                self.builder.switch_to_block(else_block);
                self.builder.seal_block(else_block);
                self.terminated = false;
                self.lower_stmts_tail(else_body, *else_val)?;
                let else_term = self.terminated;
                if !else_term {
                    let d = self.local_ptr(*dst);
                    let v = self.local_ptr(*else_val);
                    self.call_retain_into(d, v);
                    self.builder.ins().jump(merge_block, &[]);
                }

                if !(then_term && else_term) {
                    self.builder.switch_to_block(merge_block);
                }
                self.builder.seal_block(merge_block);
                self.terminated = then_term && else_term;
            }
            MirStmt::Match {
                scrutinee,
                arms,
                dst,
            } if self.catch_stack.is_empty() && *dst == eff_target => {
                let done_block = self.builder.create_block();
                let mut any_reaches_done = false;
                let mut fallthrough_reachable = true;

                for arm in arms {
                    let arm_block = self.builder.create_block();
                    let next_block = self.builder.create_block();
                    match &arm.cond {
                        MirPatCond::Always => {
                            self.builder.ins().jump(arm_block, &[]);
                            fallthrough_reachable = false;
                        }
                        MirPatCond::IntEq { value: v } => {
                            let sv = self.load_i64(*scrutinee);
                            let matched = self.builder.ins().icmp_imm_s(IntCC::Equal, sv, *v);
                            self.builder
                                .ins()
                                .brif(matched, arm_block, &[], next_block, &[]);
                        }
                        MirPatCond::BoolEq { value: b } => {
                            let sb = self.load_bool(*scrutinee);
                            let matched = self.builder.ins().icmp_imm_s(
                                IntCC::Equal,
                                sb,
                                if *b { 1 } else { 0 },
                            );
                            self.builder
                                .ins()
                                .brif(matched, arm_block, &[], next_block, &[]);
                        }
                        MirPatCond::StrEq { value: s } => {
                            let sp = self.local_ptr(*scrutinee);
                            let lit_p = self.string_literal_ptr(s);
                            let fref =
                                self.get_extern_fref("tky_cl_str_eq_lit", &[p, p], Some(types::I8));
                            let call = self.builder.ins().call(fref, &[sp, lit_p]);
                            let eq = self.builder.inst_results(call)[0];
                            let matched = self.builder.ins().icmp_imm_s(IntCC::NotEqual, eq, 0);
                            self.builder
                                .ins()
                                .brif(matched, arm_block, &[], next_block, &[]);
                        }
                        MirPatCond::TagEq { tag: t } => {
                            let sp = self.local_ptr(*scrutinee);
                            let fref =
                                self.get_extern_fref("tky_cl_box_tag", &[p], Some(types::I32));
                            let call = self.builder.ins().call(fref, &[sp]);
                            let tag = self.builder.inst_results(call)[0];
                            let matched =
                                self.builder
                                    .ins()
                                    .icmp_imm_s(IntCC::Equal, tag, i64::from(*t));
                            self.builder
                                .ins()
                                .brif(matched, arm_block, &[], next_block, &[]);
                        }
                    }

                    self.builder.switch_to_block(arm_block);
                    self.builder.seal_block(arm_block);
                    self.terminated = false;

                    let sp = self.local_ptr(*scrutinee);
                    for bind in &arm.binds {
                        let path = &bind.path;
                        let bl = &bind.local;
                        let blp = self.local_ptr(*bl);
                        if path.is_empty() {
                            self.call_retain_into(blp, sp);
                        } else if path.len() == 1 {
                            let iv = self.builder.ins().iconst(types::I32, i64::from(path[0]));
                            let fref =
                                self.get_extern_fref("tky_cl_box_get", &[p, p, types::I32], None);
                            self.builder.ins().call(fref, &[blp, sp, iv]);
                        } else {
                            let cur_slot = self.builder.create_sized_stack_slot(
                                StackSlotData::new(StackSlotKind::ExplicitSlot, VAL_SIZE, 3),
                            );
                            let cur_ptr = self.builder.ins().stack_addr(p, cur_slot, 0);
                            self.zero_val_raw(cur_ptr);
                            self.call_retain_into(cur_ptr, sp);
                            let fref =
                                self.get_extern_fref("tky_cl_box_get", &[p, p, types::I32], None);
                            for &idx in path {
                                let iv = self.builder.ins().iconst(types::I32, i64::from(idx));
                                self.builder.ins().call(fref, &[cur_ptr, cur_ptr, iv]);
                            }
                            self.call_move_into(blp, cur_ptr);
                        }
                    }

                    self.lower_stmts_tail(&arm.body, arm.result_val)?;
                    if !self.terminated {
                        self.copy_local_option_a(*dst, arm.result_val)?;
                        self.builder.ins().jump(done_block, &[]);
                        any_reaches_done = true;
                    }

                    self.builder.switch_to_block(next_block);
                    self.builder.seal_block(next_block);
                    if !fallthrough_reachable {
                        break;
                    }
                }

                if fallthrough_reachable {
                    self.builder.ins().jump(done_block, &[]);
                    any_reaches_done = true;
                }

                if any_reaches_done {
                    self.builder.switch_to_block(done_block);
                }
                self.builder.seal_block(done_block);
                self.terminated = !any_reaches_done;
            }
            stmt => {
                self.lower_stmt(stmt)?;
            }
        }
        for s in &stmts[tail_idx + 1..] {
            if self.terminated {
                break;
            }
            self.lower_stmt(s)?;
        }
        Ok(())
    }

    fn lower_body(&mut self, body: &[MirStmt], ret_local: LocalId) -> Result<(), String> {
        let p = self.ptr_ty();
        let has_tco = match (&self.kind, &self.fn_sym) {
            (FnKind::TopLevel { .. }, Some(sym)) => {
                stmts_have_boxed_self_tail_call(body, ret_local, sym)
            }
            _ => false,
        };
        if has_tco {
            let zero64 = self.builder.ins().iconst(types::I64, 0);
            let param_ptrs = match &self.kind {
                FnKind::TopLevel { param_ptrs } => param_ptrs.clone(),
                FnKind::Closure { .. } => Vec::new(),
            };
            let mut vars = Vec::with_capacity(self.param_count);
            for &pp in &param_ptrs {
                let v = self.builder.declare_var(p);
                self.builder.def_var(v, pp);
                vars.push(v);
            }
            let slot_bytes = (self.param_count.max(1) as u32) * VAL_SIZE;
            let cur_slot = self.builder.create_sized_stack_slot(StackSlotData::new(
                StackSlotKind::ExplicitSlot,
                slot_bytes,
                3,
            ));
            let args_slot = self.builder.create_sized_stack_slot(StackSlotData::new(
                StackSlotKind::ExplicitSlot,
                slot_bytes,
                3,
            ));
            for i in 0..self.param_count {
                let off = (i as i32) * (VAL_SIZE as i32);
                self.builder.ins().stack_store(p, zero64, cur_slot, off);
                self.builder.ins().stack_store(p, zero64, cur_slot, off + 8);
                self.builder.ins().stack_store(p, zero64, args_slot, off);
                self.builder
                    .ins()
                    .stack_store(p, zero64, args_slot, off + 8);
            }
            let loop_blk = self.builder.create_block();
            let reset_blk = self.builder.create_block();
            self.param_ptr_vars = vars;
            self.cur_params_slot = Some(cur_slot);
            self.tail_args_slot = Some(args_slot);
            self.tail_loop_blk = Some(loop_blk);
            self.tail_reset_blk = Some(reset_blk);
            self.builder.ins().jump(loop_blk, &[]);
            self.builder.switch_to_block(loop_blk);
            self.lower_stmts_tail(body, ret_local)?;
        } else {
            for stmt in body {
                if self.terminated {
                    break;
                }
                self.lower_stmt(stmt)?;
            }
        }

        if !self.terminated {
            if let Some(sty) = self.simd_locals.get(&ret_local).map(|(t, _)| *t) {
                let chunks = self.use_simd_chunks(ret_local)?;
                self.zero_val_raw(self.out_ptr);
                self.box_simd_into_ptr(self.out_ptr, sty, &chunks);
            } else {
                let ret_ptr = self.local_ptr(ret_local);
                self.copy_val_raw(self.out_ptr, ret_ptr);
                self.zero_val_raw(ret_ptr);
            }
            self.builder.ins().jump(self.cleanup_block, &[]);
        }

        if has_tco {
            let loop_blk = self.tail_loop_blk.expect("tail_loop_blk");
            let reset_blk = self.tail_reset_blk.expect("tail_reset_blk");
            let cur_slot = self.cur_params_slot.expect("cur_params_slot");
            let args_slot = self.tail_args_slot.expect("tail_args_slot");
            if self.used_tail_loop {
                self.builder.switch_to_block(reset_blk);
                self.builder.seal_block(reset_blk);
                for i in 0..self.locals_count {
                    if self.simd_locals.contains_key(&i) {
                        continue;
                    }
                    let ptr = self.local_ptr(i);
                    self.call_release(ptr);
                    self.zero_val_raw(ptr);
                }
                for i in 0..self.param_count {
                    let off = (i as i32) * (VAL_SIZE as i32);
                    let cur_p = self.builder.ins().stack_addr(p, cur_slot, off);
                    let arg_p = self.builder.ins().stack_addr(p, args_slot, off);
                    self.call_move_into(cur_p, arg_p);
                    self.builder.def_var(self.param_ptr_vars[i], cur_p);
                }
                let slow_fref = self.get_extern_fref("tky_safepoint_slow", &[p], Some(types::I32));
                let cancel_blk = self.builder.create_block();
                emit_inline_safepoint_fuel(self.builder, self.ctx_val, slow_fref, cancel_blk);
                self.builder.ins().jump(loop_blk, &[]);
                self.builder.switch_to_block(cancel_blk);
                self.builder.seal_block(cancel_blk);
                let st_c = self.builder.ins().iconst(types::I32, TKY_DONE_CANCELLED);
                self.builder.def_var(self.st_var, st_c);
                self.builder.ins().jump(self.cleanup_block, &[]);
            } else {
                self.builder.seal_block(reset_blk);
            }
            self.builder.seal_block(loop_blk);
        }

        self.builder.switch_to_block(self.cleanup_block);
        self.builder.seal_block(self.cleanup_block);
        for i in 0..self.locals_count {
            if self.simd_locals.contains_key(&i) {
                continue;
            }
            let ptr = self.local_ptr(i);
            self.call_release(ptr);
        }
        if has_tco {
            let cur_slot = self.cur_params_slot.expect("cur_params_slot");
            for i in 0..self.param_count {
                let off = (i as i32) * (VAL_SIZE as i32);
                let cur_p = self.builder.ins().stack_addr(p, cur_slot, off);
                self.call_release(cur_p);
            }
        }
        let ret_st = self.builder.use_var(self.st_var);
        self.builder.ins().return_(&[ret_st]);
        Ok(())
    }

    pub(crate) fn emit_check_status(&mut self, st: Value, dst: Option<LocalId>) {
        self.builder.def_var(self.st_var, st);
        let tmp_ptr = self.tmp_out_ptr();

        if let Some(&(catch_block, err_local)) = self.catch_stack.last() {
            let is_err = self
                .builder
                .ins()
                .icmp_imm_s(IntCC::Equal, st, TKY_DONE_ERR);
            let on_err = self.builder.create_block();
            let not_err = self.builder.create_block();
            self.builder.ins().brif(is_err, on_err, &[], not_err, &[]);

            self.builder.switch_to_block(on_err);
            self.builder.seal_block(on_err);
            let err_ptr = self.local_ptr(err_local);
            self.call_move_into(err_ptr, tmp_ptr);
            let ok = self.builder.ins().iconst(types::I32, TKY_DONE_OK);
            self.builder.def_var(self.st_var, ok);
            self.builder.ins().jump(catch_block, &[]);

            self.builder.switch_to_block(not_err);
            self.builder.seal_block(not_err);
            let is_ok = self.builder.ins().icmp_imm_s(IntCC::Equal, st, TKY_DONE_OK);
            let ok_block = self.builder.create_block();
            let cancel_block = self.builder.create_block();
            self.builder
                .ins()
                .brif(is_ok, ok_block, &[], cancel_block, &[]);

            self.builder.switch_to_block(cancel_block);
            self.builder.seal_block(cancel_block);
            self.call_release(tmp_ptr);
            self.builder.ins().jump(self.cleanup_block, &[]);

            self.builder.switch_to_block(ok_block);
            self.builder.seal_block(ok_block);
        } else {
            let is_ok = self.builder.ins().icmp_imm_s(IntCC::Equal, st, TKY_DONE_OK);
            let ok_block = self.builder.create_block();
            let fail_block = self.builder.create_block();
            self.builder
                .ins()
                .brif(is_ok, ok_block, &[], fail_block, &[]);

            self.builder.switch_to_block(fail_block);
            self.builder.seal_block(fail_block);
            self.copy_val_raw(self.out_ptr, tmp_ptr);
            self.zero_val_raw(tmp_ptr);
            self.builder.ins().jump(self.cleanup_block, &[]);

            self.builder.switch_to_block(ok_block);
            self.builder.seal_block(ok_block);
        }

        if let Some(d) = dst {
            let dst_ptr = self.local_ptr(d);
            self.call_move_into(dst_ptr, tmp_ptr);
        } else {
            self.call_release(tmp_ptr);
        }
    }

    pub(crate) fn emit_check_unit_status(&mut self, st: Value) {
        self.builder.def_var(self.st_var, st);
        let is_ok = self.builder.ins().icmp_imm_s(IntCC::Equal, st, TKY_DONE_OK);
        let ok_block = self.builder.create_block();
        self.builder
            .ins()
            .brif(is_ok, ok_block, &[], self.cleanup_block, &[]);
        self.builder.switch_to_block(ok_block);
        self.builder.seal_block(ok_block);
    }

    pub(crate) fn lower_stmt(&mut self, stmt: &MirStmt) -> Result<(), String> {
        let p = self.ptr_ty();
        match stmt {
            MirStmt::Safepoint => {
                let slow_fref = self.get_extern_fref("tky_safepoint_slow", &[p], Some(types::I32));
                let cancel_blk = self.builder.create_block();
                let ok_blk = self.builder.create_block();
                emit_inline_safepoint_fuel(self.builder, self.ctx_val, slow_fref, cancel_blk);
                self.builder.ins().jump(ok_blk, &[]);
                self.builder.switch_to_block(cancel_blk);
                self.builder.seal_block(cancel_blk);
                let st_c = self.builder.ins().iconst(types::I32, TKY_DONE_CANCELLED);
                self.builder.def_var(self.st_var, st_c);
                self.builder.ins().jump(self.cleanup_block, &[]);
                self.builder.switch_to_block(ok_blk);
                self.builder.seal_block(ok_blk);
            }
            MirStmt::AssignCopy { dst, src } => {
                if let MirPlace::Local { index: id } = src {
                    self.copy_local_option_a(*dst, *id)?;
                } else {
                    let src_ptr = match src {
                        MirPlace::Param { index: idx } => match &self.kind {
                            FnKind::TopLevel { param_ptrs } => {
                                if !self.param_ptr_vars.is_empty() {
                                    self.builder.use_var(self.param_ptr_vars[*idx])
                                } else {
                                    param_ptrs[*idx]
                                }
                            }
                            FnKind::Closure { argv_ptr, .. } => {
                                let off = (*idx as i64) * i64::from(VAL_SIZE);
                                self.builder.ins().iadd_imm_s(*argv_ptr, off)
                            }
                        },
                        MirPlace::Capture { index: idx } => match &self.kind {
                            FnKind::Closure { captures_ptr, .. } => {
                                let off = (*idx as i64) * i64::from(VAL_SIZE);
                                self.builder.ins().iadd_imm_s(*captures_ptr, off)
                            }
                            FnKind::TopLevel { .. } => {
                                return Err(
                                    "WirePlace::Capture used in top-level function".to_string()
                                );
                            }
                        },
                        MirPlace::Local { .. } => unreachable!(),
                    };
                    if let Some(dty) = self.simd_locals.get(dst).map(|(t, _)| *t) {
                        self.unbox_ptr_into_simd(*dst, dty, src_ptr)?;
                    } else {
                        let dst_ptr = self.local_ptr(*dst);
                        self.call_retain_into(dst_ptr, src_ptr);
                    }
                }
            }
            MirStmt::Release { local: id } => {
                if !self.simd_locals.contains_key(id) {
                    let ptr = self.local_ptr(*id);
                    self.call_release(ptr);
                    self.zero_val_raw(ptr);
                }
            }
            MirStmt::ConstInt { dst, value } => {
                let v = self.builder.ins().iconst(types::I64, *value);
                self.store_primitive(*dst, TKY_TAG_INT, v);
            }
            MirStmt::ConstBool { dst, value } => {
                let v = self
                    .builder
                    .ins()
                    .iconst(types::I64, if *value { 1 } else { 0 });
                self.store_primitive(*dst, TKY_TAG_BOOL, v);
            }
            MirStmt::ConstString { dst, value } => {
                let dst_ptr = self.local_ptr(*dst);
                let str_ptr = self.string_literal_ptr(value);
                let len_v = self.builder.ins().iconst(p, value.len() as i64);
                let fref = self.get_extern_fref("tky_cl_str_new", &[p, p, p], None);
                self.builder.ins().call(fref, &[dst_ptr, str_ptr, len_v]);
            }
            MirStmt::ConstUnit { dst } => {
                self.store_unit(*dst);
            }
            MirStmt::ConstNum { dst, num_ty, bits } => {
                let (tag, payload) = match num_ty {
                    NumTy::I8 => {
                        let v = self.builder.ins().iconst(types::I64, (*bits as i8) as i64);
                        (TKY_TAG_INT, v)
                    }
                    NumTy::I16 => {
                        let v = self.builder.ins().iconst(types::I64, (*bits as i16) as i64);
                        (TKY_TAG_INT, v)
                    }
                    NumTy::I32 => {
                        let v = self.builder.ins().iconst(types::I64, (*bits as i32) as i64);
                        (TKY_TAG_INT, v)
                    }
                    NumTy::I64 => {
                        let v = self.builder.ins().iconst(types::I64, *bits);
                        (TKY_TAG_INT, v)
                    }
                    NumTy::U8 => {
                        let v = self.builder.ins().iconst(types::I64, (*bits as u8) as i64);
                        (TKY_TAG_UINT, v)
                    }
                    NumTy::U16 => {
                        let v = self.builder.ins().iconst(types::I64, (*bits as u16) as i64);
                        (TKY_TAG_UINT, v)
                    }
                    NumTy::U32 => {
                        let v = self.builder.ins().iconst(types::I64, (*bits as u32) as i64);
                        (TKY_TAG_UINT, v)
                    }
                    NumTy::U64 => {
                        let v = self.builder.ins().iconst(types::I64, *bits);
                        (TKY_TAG_UINT, v)
                    }
                    NumTy::F32 => {
                        let v = self.builder.ins().iconst(types::I64, (*bits as u32) as i64);
                        (TKY_TAG_F32, v)
                    }
                    NumTy::F64 => {
                        let v = self.builder.ins().iconst(types::I64, *bits);
                        (TKY_TAG_F64, v)
                    }
                };
                self.store_primitive(*dst, tag, payload);
            }
            MirStmt::NumUnary {
                dst,
                num_ty,
                unop,
                operand,
            } => self.lower_num_unary(*dst, *num_ty, *unop, *operand),
            MirStmt::NumBinary {
                dst,
                num_ty,
                binop,
                lhs,
                rhs,
            } => self.lower_num_binary(*dst, *num_ty, *binop, *lhs, *rhs),
            MirStmt::NumCast {
                dst,
                src_ty,
                dst_ty,
                operand,
            } => self.lower_num_cast(*dst, *src_ty, *dst_ty, *operand),
            MirStmt::Unary {
                dst,
                unop: op,
                operand,
            } => match op {
                UnOp::Neg => {
                    let v = self.load_i64(*operand);
                    let res = self.builder.ins().ineg(v);
                    self.store_primitive(*dst, TKY_TAG_INT, res);
                }
                UnOp::Not => {
                    let b = self.load_bool(*operand);
                    let one = self.builder.ins().iconst(types::I8, 1);
                    let not_b = self.builder.ins().bxor(b, one);
                    let ext = self.builder.ins().uextend(types::I64, not_b);
                    self.store_primitive(*dst, TKY_TAG_BOOL, ext);
                }
            },
            MirStmt::Binary {
                dst,
                binop: op,
                lhs,
                rhs,
            } => match op {
                BinOp::Add | BinOp::Sub | BinOp::Mul | BinOp::Div | BinOp::Mod => {
                    let lv = self.load_i64(*lhs);
                    let rv = self.load_i64(*rhs);
                    let res = match op {
                        BinOp::Add => self.builder.ins().iadd(lv, rv),
                        BinOp::Sub => self.builder.ins().isub(lv, rv),
                        BinOp::Mul => self.builder.ins().imul(lv, rv),
                        BinOp::Div | BinOp::Mod => {
                            let trap = self.get_extern_fref("tky_div_zero_trap", &[], None);
                            emit_checked_div_mod(
                                self.builder,
                                trap,
                                lv,
                                rv,
                                matches!(op, BinOp::Div),
                                false,
                            )
                        }
                        _ => unreachable!(),
                    };
                    self.store_primitive(*dst, TKY_TAG_INT, res);
                }
                BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => {
                    let lv = self.load_i64(*lhs);
                    let rv = self.load_i64(*rhs);
                    let cc = match op {
                        BinOp::Lt => IntCC::SignedLessThan,
                        BinOp::Le => IntCC::SignedLessThanOrEqual,
                        BinOp::Gt => IntCC::SignedGreaterThan,
                        BinOp::Ge => IntCC::SignedGreaterThanOrEqual,
                        _ => unreachable!(),
                    };
                    let cmp = self.builder.ins().icmp(cc, lv, rv);
                    let ext = self.builder.ins().uextend(types::I64, cmp);
                    self.store_primitive(*dst, TKY_TAG_BOOL, ext);
                }
                BinOp::And | BinOp::Or => {
                    let lb = self.load_bool(*lhs);
                    let rb = self.load_bool(*rhs);
                    let res = match op {
                        BinOp::And => self.builder.ins().band(lb, rb),
                        BinOp::Or => self.builder.ins().bor(lb, rb),
                        _ => unreachable!(),
                    };
                    let ext = self.builder.ins().uextend(types::I64, res);
                    self.store_primitive(*dst, TKY_TAG_BOOL, ext);
                }
                BinOp::Eq | BinOp::Neq => {
                    let lp = self.local_ptr(*lhs);
                    let rp = self.local_ptr(*rhs);
                    let fref = self.get_extern_fref("tky_cl_val_eq", &[p, p], Some(types::I8));
                    let call = self.builder.ins().call(fref, &[lp, rp]);
                    let eq = self.builder.inst_results(call)[0];
                    let res = if matches!(op, BinOp::Neq) {
                        let one = self.builder.ins().iconst(types::I8, 1);
                        self.builder.ins().bxor(eq, one)
                    } else {
                        eq
                    };
                    let ext = self.builder.ins().uextend(types::I64, res);
                    self.store_primitive(*dst, TKY_TAG_BOOL, ext);
                }
                BinOp::Concat => {
                    let dst_ptr = self.local_ptr(*dst);
                    let lp = self.local_ptr(*lhs);
                    let rp = self.local_ptr(*rhs);
                    let fref = self.get_extern_fref("tky_cl_str_concat", &[p, p, p], None);
                    self.builder.ins().call(fref, &[dst_ptr, lp, rp]);
                }
            },
            MirStmt::BinarySafe {
                dst,
                binop: op,
                lhs,
                rhs,
            } => match op {
                BinOp::Div | BinOp::Mod => {
                    let lv = self.load_i64(*lhs);
                    let rv = self.load_i64(*rhs);
                    let trap = self.get_extern_fref("tky_div_zero_trap", &[], None);
                    let res = emit_checked_div_mod(
                        self.builder,
                        trap,
                        lv,
                        rv,
                        matches!(op, BinOp::Div),
                        true,
                    );
                    self.store_primitive(*dst, TKY_TAG_INT, res);
                }
                _ => {
                    self.lower_stmt(&MirStmt::Binary {
                        dst: *dst,
                        binop: *op,
                        lhs: *lhs,
                        rhs: *rhs,
                    })?;
                }
            },
            MirStmt::MakeBox {
                dst,
                kind,
                tag,
                fields,
            } => {
                if *kind == BoxKind::Adt && fields.is_empty() && *tag < 64 {
                    let dst_ptr = self.local_ptr(*dst);
                    let tv = self.builder.ins().iconst(types::I32, i64::from(*tag));
                    let fref = self.get_extern_fref("tky_cl_adt_unit_obj", &[p, types::I32], None);
                    self.builder.ins().call(fref, &[dst_ptr, tv]);
                } else {
                    let kind_val: i64 = match kind {
                        BoxKind::Record => 2,
                        BoxKind::Adt => 3,
                        BoxKind::Tuple => 4,
                        BoxKind::Error => 8,
                    };
                    let arr_ptr = self.pack_locals_array(fields);
                    let dst_ptr = self.local_ptr(*dst);
                    let kv = self.builder.ins().iconst(types::I32, kind_val);
                    let tv = self.builder.ins().iconst(types::I32, i64::from(*tag));
                    let nf = self.builder.ins().iconst(types::I32, fields.len() as i64);
                    let fref = self.get_extern_fref(
                        "tky_cl_box_new",
                        &[p, types::I32, types::I32, types::I32, p],
                        None,
                    );
                    self.builder
                        .ins()
                        .call(fref, &[dst_ptr, kv, tv, nf, arr_ptr]);
                }
            }
            MirStmt::BoxGet { dst, target, index } => {
                let tgt_ptr = self.local_ptr(*target);
                let idx_v = self.builder.ins().iconst(types::I32, i64::from(*index));
                let fref = self.get_extern_fref("tky_cl_box_get", &[p, p, types::I32], None);
                if let Some(dty) = self.simd_locals.get(dst).map(|(t, _)| *t) {
                    let tmp_p = self.tmp_out_ptr();
                    self.zero_val_raw(tmp_p);
                    self.builder.ins().call(fref, &[tmp_p, tgt_ptr, idx_v]);
                    self.unbox_ptr_into_simd(*dst, dty, tmp_p)?;
                    self.call_release(tmp_p);
                    self.zero_val_raw(tmp_p);
                } else {
                    let dst_ptr = self.local_ptr(*dst);
                    self.builder.ins().call(fref, &[dst_ptr, tgt_ptr, idx_v]);
                }
            }
            MirStmt::BoxTag { dst, target } => {
                let tgt_ptr = self.local_ptr(*target);
                let fref = self.get_extern_fref("tky_cl_box_tag", &[p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[tgt_ptr]);
                let tag32 = self.builder.inst_results(call)[0];
                let tag64 = self.builder.ins().uextend(types::I64, tag32);
                self.store_primitive(*dst, TKY_TAG_INT, tag64);
            }
            MirStmt::MakeList { dst, elems } => {
                let arr_ptr = self.pack_locals_array(elems);
                let dst_ptr = self.local_ptr(*dst);
                let len_v = self.builder.ins().iconst(types::I32, elems.len() as i64);
                let fref = self.get_extern_fref("tky_cl_list_new", &[p, types::I32, p], None);
                self.builder.ins().call(fref, &[dst_ptr, len_v, arr_ptr]);
            }
            MirStmt::MakeClosure {
                dst,
                fn_symbol,
                captures,
            } => {
                let closure_fref = self.get_internal_fref(
                    fn_symbol,
                    &[p, p, p, types::I32, p, p],
                    Some(types::I32),
                );
                let fn_addr = self.builder.ins().func_addr(p, closure_fref);
                let arr_ptr = self.pack_locals_array(captures);
                let dst_ptr = self.local_ptr(*dst);
                let ncap = self.builder.ins().iconst(types::I32, captures.len() as i64);
                let fref = self.get_extern_fref("tky_cl_closure_new", &[p, p, types::I32, p], None);
                self.builder
                    .ins()
                    .call(fref, &[dst_ptr, fn_addr, ncap, arr_ptr]);
            }
            MirStmt::CallDirect {
                dst,
                symbol,
                args,
                env_var,
            } => {
                if env_var.is_none() {
                    if let Some(sig) = self.compiler.fast_sig(symbol).cloned() {
                        let (sig_tys, ret_ctys) = fast_fn_sig_types(&sig, p);
                        let sret_info = if fast_ret_uses_sret(sig.ret_ty) {
                            match sig.ret_ty {
                                ValTy::Simd(sty) => {
                                    Some((sty, alloc_temp_simd_slot(self.builder, p, sty)))
                                }
                                _ => None,
                            }
                        } else {
                            None
                        };
                        let mut call_args = Vec::with_capacity(args.len() + 2);
                        call_args.push(self.ctx_val);
                        if let Some((_, sret_addr)) = sret_info {
                            call_args.push(sret_addr);
                        }
                        for (i, &a) in args.iter().enumerate() {
                            let pt = sig.param_tys[i];
                            call_args.extend(self.load_fast_arg(a, pt)?);
                        }
                        let fref = self.get_internal_fref_multi(&sig.fast_sym, &sig_tys, &ret_ctys);
                        let call = self.builder.ins().call(fref, &call_args);
                        let results = self.builder.inst_results(call).to_vec();
                        let rel_opt = if sig.ret_ty == ValTy::Obj {
                            let obj = results[0];
                            let d = self.get_extern_fref("tky_obj_drop_slow", &[p], None);
                            let r = self.get_extern_fref("tky_rt_release_obj_shared", &[p], None);
                            Some((obj, d, r))
                        } else {
                            None
                        };
                        let cancel_blk = self.builder.create_block();
                        let ok_blk = self.builder.create_block();
                        emit_check_fuel_cancel(self.builder, self.ctx_val, cancel_blk, rel_opt);
                        self.builder.ins().jump(ok_blk, &[]);
                        self.builder.switch_to_block(cancel_blk);
                        self.builder.seal_block(cancel_blk);
                        let st_c = self.builder.ins().iconst(types::I32, TKY_DONE_CANCELLED);
                        self.builder.def_var(self.st_var, st_c);
                        self.builder.ins().jump(self.cleanup_block, &[]);
                        self.builder.switch_to_block(ok_blk);
                        self.builder.seal_block(ok_blk);
                        let final_results = if let Some((sty, sret_addr)) = sret_info {
                            load_chunks_from_mem(self.builder, sty, sret_addr, true)
                        } else {
                            results
                        };
                        self.store_fast_ret(*dst, sig.ret_ty, &final_results)?;
                        return Ok(());
                    }
                }
                let env_p = self.env_ptr(env_var);
                let mut sig_tys = Vec::with_capacity(args.len() + 3);
                sig_tys.push(p);
                sig_tys.push(p);
                for _ in args {
                    sig_tys.push(p);
                }
                sig_tys.push(p);
                let fref = self.get_internal_fref(symbol, &sig_tys, Some(types::I32));
                let mut call_args = Vec::with_capacity(args.len() + 3);
                call_args.push(self.ctx_val);
                call_args.push(env_p);
                let mut temp_boxed_args = Vec::new();
                for &a in args {
                    if let Some(sty) = self.simd_locals.get(&a).map(|(t, _)| *t) {
                        let tmp_slot = self.builder.create_sized_stack_slot(StackSlotData::new(
                            StackSlotKind::ExplicitSlot,
                            VAL_SIZE,
                            3,
                        ));
                        let tmp_ptr = self.builder.ins().stack_addr(p, tmp_slot, 0);
                        self.zero_val_raw(tmp_ptr);
                        let chunks = self.use_simd_chunks(a)?;
                        self.box_simd_into_ptr(tmp_ptr, sty, &chunks);
                        call_args.push(tmp_ptr);
                        temp_boxed_args.push(tmp_ptr);
                    } else {
                        call_args.push(self.local_ptr(a));
                    }
                }
                call_args.push(self.tmp_out_ptr());
                let call = self.builder.ins().call(fref, &call_args);
                let st = self.builder.inst_results(call)[0];
                for tmp_p in temp_boxed_args {
                    self.call_release(tmp_p);
                }
                if let Some(dty) = self.simd_locals.get(dst).map(|(t, _)| *t) {
                    self.emit_check_status_simd(st, *dst, dty)?;
                } else {
                    self.emit_check_status(st, Some(*dst));
                }
            }
            MirStmt::CallClosure {
                dst,
                closure,
                args,
                env_var,
            } => {
                let env_p = self.env_ptr(env_var);
                let cls_ptr = self.local_ptr(*closure);
                let arr_ptr = self.pack_locals_array(args);
                let argc = self.builder.ins().iconst(types::I32, args.len() as i64);
                let tmp_ptr = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_closure_call",
                    &[p, p, p, types::I32, p, p],
                    Some(types::I32),
                );
                let call = self.builder.ins().call(
                    fref,
                    &[self.ctx_val, env_p, cls_ptr, argc, arr_ptr, tmp_ptr],
                );
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(*dst));
            }
            MirStmt::CallBuiltin {
                dst,
                builtin,
                args,
                env_var,
            } => {
                self.lower_builtin_opt(*dst, *builtin, args, env_var, false);
            }
            MirStmt::CallBuiltinUnchecked {
                dst,
                builtin,
                args,
                env_var,
            } => {
                self.lower_builtin_opt(*dst, *builtin, args, env_var, true);
            }
            MirStmt::CallForeign {
                dst,
                c_symbol,
                args,
                ret,
            } => {
                self.lower_foreign(*dst, c_symbol, args, *ret)?;
            }
            MirStmt::CallForeignTs {
                dst,
                decl_id,
                args,
                ret,
                env_var,
            } => {
                self.lower_foreign_ts(*dst, *decl_id, args, *ret, env_var)?;
            }
            MirStmt::CapGetOp {
                dst,
                cap_slot,
                op_idx,
                env_var,
            } => {
                let dst_ptr = self.local_ptr(*dst);
                let env_p = self.env_ptr(env_var);
                let cs = self.builder.ins().iconst(types::I32, i64::from(*cap_slot));
                let oi = self.builder.ins().iconst(types::I32, i64::from(*op_idx));
                let fref = self.get_extern_fref(
                    "tky_cl_env_get_cap_op",
                    &[p, p, types::I32, types::I32],
                    None,
                );
                self.builder.ins().call(fref, &[dst_ptr, env_p, cs, oi]);
            }
            MirStmt::MakeLayerSingle {
                dst,
                cap_slot,
                vtable,
            } => {
                let dst_ptr = self.local_ptr(*dst);
                let vt_ptr = self.local_ptr(*vtable);
                let cs = self.builder.ins().iconst(types::I32, i64::from(*cap_slot));
                let fref = self.get_extern_fref("tky_cl_layer_single", &[p, types::I32, p], None);
                self.builder.ins().call(fref, &[dst_ptr, cs, vt_ptr]);
            }
            MirStmt::MakeLayerEffect {
                dst,
                cap_slot,
                build_fn,
            } => {
                let dst_ptr = self.local_ptr(*dst);
                let bf_ptr = self.local_ptr(*build_fn);
                let cs = self.builder.ins().iconst(types::I32, i64::from(*cap_slot));
                let fref = self.get_extern_fref("tky_cl_layer_effect", &[p, types::I32, p], None);
                self.builder.ins().call(fref, &[dst_ptr, cs, bf_ptr]);
            }
            MirStmt::MakeLayerScoped {
                dst,
                cap_slot,
                acquire_fn,
                release_fn,
                make_fn,
            } => {
                let dst_ptr = self.local_ptr(*dst);
                let acq_ptr = self.local_ptr(*acquire_fn);
                let rel_ptr = self.local_ptr(*release_fn);
                let mk_ptr = self.local_ptr(*make_fn);
                let cs = self.builder.ins().iconst(types::I32, i64::from(*cap_slot));
                let fref =
                    self.get_extern_fref("tky_cl_layer_scoped", &[p, types::I32, p, p, p], None);
                self.builder
                    .ins()
                    .call(fref, &[dst_ptr, cs, acq_ptr, rel_ptr, mk_ptr]);
            }
            MirStmt::LayerMerge { dst, base, other } => {
                let dst_ptr = self.local_ptr(*dst);
                let bp = self.local_ptr(*base);
                let op = self.local_ptr(*other);
                let fref = self.get_extern_fref("tky_cl_layer_merge", &[p, p, p], None);
                self.builder.ins().call(fref, &[dst_ptr, bp, op]);
            }
            MirStmt::WithLayerEnv {
                env_name,
                parent_env,
                layer,
                body,
            } => {
                let env_slot = self.builder.create_sized_stack_slot(StackSlotData::new(
                    StackSlotKind::ExplicitSlot,
                    ENV_SIZE,
                    3,
                ));
                let child_env_ptr = self.builder.ins().stack_addr(p, env_slot, 0);
                let parent_p = self.env_ptr(parent_env);
                let layer_ptr = self.local_ptr(*layer);
                let fref = self.get_extern_fref("tky_cl_env_apply_layer", &[p, p, p], None);
                self.builder
                    .ins()
                    .call(fref, &[child_env_ptr, parent_p, layer_ptr]);

                let prev = self.env_map.insert(env_name.clone(), child_env_ptr);
                for s in body {
                    if self.terminated {
                        break;
                    }
                    self.lower_stmt(s)?;
                }
                if let Some(old) = prev {
                    self.env_map.insert(env_name.clone(), old);
                } else {
                    self.env_map.remove(env_name);
                }
            }
            MirStmt::Raise { err } => {
                let err_ptr = self.local_ptr(*err);
                if let Some(&(catch_block, err_local)) = self.catch_stack.last() {
                    let dst_err = self.local_ptr(err_local);
                    self.call_retain_into(dst_err, err_ptr);
                    self.builder.ins().jump(catch_block, &[]);
                } else {
                    self.zero_val_raw(self.out_ptr);
                    self.call_retain_into(self.out_ptr, err_ptr);
                    let st_err = self.builder.ins().iconst(types::I32, TKY_DONE_ERR);
                    self.builder.def_var(self.st_var, st_err);
                    self.builder.ins().jump(self.cleanup_block, &[]);
                }
                self.terminated = true;
            }
            MirStmt::If {
                cond,
                then_body,
                else_body,
                dst,
                then_val,
                else_val,
            } => {
                let cond_b = self.load_bool(*cond);
                let then_block = self.builder.create_block();
                let else_block = self.builder.create_block();
                let merge_block = self.builder.create_block();
                self.builder
                    .ins()
                    .brif(cond_b, then_block, &[], else_block, &[]);

                self.builder.switch_to_block(then_block);
                self.builder.seal_block(then_block);
                self.terminated = false;
                for s in then_body {
                    if self.terminated {
                        break;
                    }
                    self.lower_stmt(s)?;
                }
                let then_term = self.terminated;
                if !then_term {
                    self.copy_local_option_a(*dst, *then_val)?;
                    self.builder.ins().jump(merge_block, &[]);
                }

                self.builder.switch_to_block(else_block);
                self.builder.seal_block(else_block);
                self.terminated = false;
                for s in else_body {
                    if self.terminated {
                        break;
                    }
                    self.lower_stmt(s)?;
                }
                let else_term = self.terminated;
                if !else_term {
                    self.copy_local_option_a(*dst, *else_val)?;
                    self.builder.ins().jump(merge_block, &[]);
                }

                if !(then_term && else_term) {
                    self.builder.switch_to_block(merge_block);
                }
                self.builder.seal_block(merge_block);
                self.terminated = then_term && else_term;
            }
            MirStmt::Catch {
                try_body,
                try_val,
                err_local,
                arms,
                dst,
            } => {
                let catch_block = self.builder.create_block();
                let done_block = self.builder.create_block();
                let mut any_reaches_done = false;

                self.catch_stack.push((catch_block, *err_local));
                self.terminated = false;
                for s in try_body {
                    if self.terminated {
                        break;
                    }
                    self.lower_stmt(s)?;
                }
                self.catch_stack.pop();

                if !self.terminated {
                    self.copy_local_option_a(*dst, *try_val)?;
                    self.builder.ins().jump(done_block, &[]);
                    any_reaches_done = true;
                }

                self.builder.switch_to_block(catch_block);
                self.builder.seal_block(catch_block);
                self.terminated = false;

                let err_ptr = self.local_ptr(*err_local);
                let tag_fref = self.get_extern_fref("tky_cl_box_tag", &[p], Some(types::I32));
                let tag_call = self.builder.ins().call(tag_fref, &[err_ptr]);
                let etag = self.builder.inst_results(tag_call)[0];

                for arm in arms {
                    let arm_block = self.builder.create_block();
                    let next_block = self.builder.create_block();
                    match arm.error_tag {
                        Some(tag) => {
                            let matched =
                                self.builder
                                    .ins()
                                    .icmp_imm_s(IntCC::Equal, etag, i64::from(tag));
                            self.builder
                                .ins()
                                .brif(matched, arm_block, &[], next_block, &[]);
                        }
                        None => {
                            self.builder.ins().jump(arm_block, &[]);
                        }
                    }

                    self.builder.switch_to_block(arm_block);
                    self.builder.seal_block(arm_block);
                    self.terminated = false;
                    let ep = self.local_ptr(*err_local);
                    if let Some(eb) = arm.err_bind {
                        let ebp = self.local_ptr(eb);
                        self.call_retain_into(ebp, ep);
                    }
                    for bind in &arm.field_binds {
                        let fidx = bind.index;
                        let bl = bind.local;
                        let blp = self.local_ptr(bl);
                        let iv = self.builder.ins().iconst(types::I32, i64::from(fidx));
                        let fref =
                            self.get_extern_fref("tky_cl_box_get", &[p, p, types::I32], None);
                        self.builder.ins().call(fref, &[blp, ep, iv]);
                    }
                    for s in &arm.body {
                        if self.terminated {
                            break;
                        }
                        self.lower_stmt(s)?;
                    }
                    if !self.terminated {
                        self.copy_local_option_a(*dst, arm.result_val)?;
                        self.builder.ins().jump(done_block, &[]);
                        any_reaches_done = true;
                    }

                    self.builder.switch_to_block(next_block);
                    self.builder.seal_block(next_block);
                }

                // Unmatched error -> re-raise to outer catch or cleanup
                let ep = self.local_ptr(*err_local);
                if let Some(&(outer_cb, outer_err)) = self.catch_stack.last() {
                    let oep = self.local_ptr(outer_err);
                    self.call_retain_into(oep, ep);
                    self.builder.ins().jump(outer_cb, &[]);
                } else {
                    self.zero_val_raw(self.out_ptr);
                    self.call_retain_into(self.out_ptr, ep);
                    let st_err = self.builder.ins().iconst(types::I32, TKY_DONE_ERR);
                    self.builder.def_var(self.st_var, st_err);
                    self.builder.ins().jump(self.cleanup_block, &[]);
                }

                if any_reaches_done {
                    self.builder.switch_to_block(done_block);
                }
                self.builder.seal_block(done_block);
                self.terminated = !any_reaches_done;
            }
            MirStmt::Match {
                scrutinee,
                arms,
                dst,
            } => {
                let done_block = self.builder.create_block();
                let mut any_reaches_done = false;
                let mut fallthrough_reachable = true;

                for arm in arms {
                    let arm_block = self.builder.create_block();
                    let next_block = self.builder.create_block();
                    match &arm.cond {
                        MirPatCond::Always => {
                            self.builder.ins().jump(arm_block, &[]);
                            fallthrough_reachable = false;
                        }
                        MirPatCond::IntEq { value: v } => {
                            let sv = self.load_i64(*scrutinee);
                            let matched = self.builder.ins().icmp_imm_s(IntCC::Equal, sv, *v);
                            self.builder
                                .ins()
                                .brif(matched, arm_block, &[], next_block, &[]);
                        }
                        MirPatCond::BoolEq { value: b } => {
                            let sb = self.load_bool(*scrutinee);
                            let matched = self.builder.ins().icmp_imm_s(
                                IntCC::Equal,
                                sb,
                                if *b { 1 } else { 0 },
                            );
                            self.builder
                                .ins()
                                .brif(matched, arm_block, &[], next_block, &[]);
                        }
                        MirPatCond::StrEq { value: s } => {
                            let sp = self.local_ptr(*scrutinee);
                            let lit_p = self.string_literal_ptr(s);
                            let fref =
                                self.get_extern_fref("tky_cl_str_eq_lit", &[p, p], Some(types::I8));
                            let call = self.builder.ins().call(fref, &[sp, lit_p]);
                            let eq = self.builder.inst_results(call)[0];
                            let matched = self.builder.ins().icmp_imm_s(IntCC::NotEqual, eq, 0);
                            self.builder
                                .ins()
                                .brif(matched, arm_block, &[], next_block, &[]);
                        }
                        MirPatCond::TagEq { tag: t } => {
                            let sp = self.local_ptr(*scrutinee);
                            let fref =
                                self.get_extern_fref("tky_cl_box_tag", &[p], Some(types::I32));
                            let call = self.builder.ins().call(fref, &[sp]);
                            let tag = self.builder.inst_results(call)[0];
                            let matched =
                                self.builder
                                    .ins()
                                    .icmp_imm_s(IntCC::Equal, tag, i64::from(*t));
                            self.builder
                                .ins()
                                .brif(matched, arm_block, &[], next_block, &[]);
                        }
                    }

                    self.builder.switch_to_block(arm_block);
                    self.builder.seal_block(arm_block);
                    self.terminated = false;

                    let sp = self.local_ptr(*scrutinee);
                    for bind in &arm.binds {
                        let path = &bind.path;
                        let bl = &bind.local;
                        let blp = self.local_ptr(*bl);
                        if path.is_empty() {
                            self.call_retain_into(blp, sp);
                        } else if path.len() == 1 {
                            let iv = self.builder.ins().iconst(types::I32, i64::from(path[0]));
                            let fref =
                                self.get_extern_fref("tky_cl_box_get", &[p, p, types::I32], None);
                            self.builder.ins().call(fref, &[blp, sp, iv]);
                        } else {
                            let cur_slot = self.builder.create_sized_stack_slot(
                                StackSlotData::new(StackSlotKind::ExplicitSlot, VAL_SIZE, 3),
                            );
                            let cur_ptr = self.builder.ins().stack_addr(p, cur_slot, 0);
                            self.zero_val_raw(cur_ptr);
                            self.call_retain_into(cur_ptr, sp);
                            let fref =
                                self.get_extern_fref("tky_cl_box_get", &[p, p, types::I32], None);
                            for &idx in path {
                                let iv = self.builder.ins().iconst(types::I32, i64::from(idx));
                                self.builder.ins().call(fref, &[cur_ptr, cur_ptr, iv]);
                            }
                            self.call_move_into(blp, cur_ptr);
                        }
                    }

                    for s in &arm.body {
                        if self.terminated {
                            break;
                        }
                        self.lower_stmt(s)?;
                    }
                    if !self.terminated {
                        self.copy_local_option_a(*dst, arm.result_val)?;
                        self.builder.ins().jump(done_block, &[]);
                        any_reaches_done = true;
                    }

                    self.builder.switch_to_block(next_block);
                    self.builder.seal_block(next_block);
                    if !fallthrough_reachable {
                        break;
                    }
                }

                if fallthrough_reachable {
                    self.builder.ins().jump(done_block, &[]);
                    any_reaches_done = true;
                }

                if any_reaches_done {
                    self.builder.switch_to_block(done_block);
                }
                self.builder.seal_block(done_block);
                self.terminated = !any_reaches_done;
            }
            MirStmt::SimdSplat { .. }
            | MirStmt::SimdZero { .. }
            | MirStmt::SimdFromLanes { .. }
            | MirStmt::SimdFromArray { .. }
            | MirStmt::SimdFromList { .. }
            | MirStmt::SimdToArray { .. }
            | MirStmt::SimdConst { .. }
            | MirStmt::SimdExtractLane { .. }
            | MirStmt::SimdExtractLaneDyn { .. }
            | MirStmt::SimdInsertLane { .. }
            | MirStmt::SimdInsertLaneDyn { .. }
            | MirStmt::SimdLoad { .. }
            | MirStmt::SimdStore { .. }
            | MirStmt::SimdStoreSlab { .. }
            | MirStmt::SimdScalarLoad { .. }
            | MirStmt::SimdScalarStore { .. }
            | MirStmt::SimdUnary { .. }
            | MirStmt::SimdBinary { .. }
            | MirStmt::SimdFma { .. }
            | MirStmt::SimdShift { .. }
            | MirStmt::SimdBitselect { .. }
            | MirStmt::SimdCmp { .. }
            | MirStmt::SimdTest { .. }
            | MirStmt::SimdShuffle { .. }
            | MirStmt::SimdReduce { .. }
            | MirStmt::SimdConvert { .. }
            | MirStmt::SimdBox { .. }
            | MirStmt::SimdUnbox { .. }
            | MirStmt::SimdCheckOverlap { .. }
            | MirStmt::StripMinedLoop { .. } => {
                self.lower_simd_stmt(stmt)?;
            }
        }
        Ok(())
    }

    fn lower_builtin_opt(
        &mut self,
        dst: LocalId,
        builtin: BuiltinOp,
        args: &[LocalId],
        env_var: &Option<String>,
        unchecked: bool,
    ) {
        let p = self.ptr_ty();
        match builtin {
            BuiltinOp::SlabLen => {
                let obj = self.load_i64(args[0]);
                let len = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), obj, 32);
                self.store_primitive(dst, TKY_TAG_INT, len);
            }
            BuiltinOp::SlabGet | BuiltinOp::SlabUnsafeGet => {
                let obj = self.load_i64(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 32);
                    let kp = self.string_literal_ptr("Slab");
                    let trap =
                        self.get_extern_fref("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let off = self.builder.ins().imul_imm_s(idx, 8);
                let base = self.builder.ins().iadd_imm_s(obj, 64);
                let addr = self.builder.ins().iadd(base, off);
                let val = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), addr, 0);
                self.store_primitive(dst, TKY_TAG_INT, val);
            }
            BuiltinOp::MutBufLen => {
                let obj = self.load_i64(args[0]);
                let len = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), obj, 24);
                self.store_primitive(dst, TKY_TAG_INT, len);
            }
            BuiltinOp::MutBufByteAt | BuiltinOp::MutBufUnsafeByteAt => {
                let obj = self.load_i64(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let kp = self.string_literal_ptr("MutableBuffer");
                    let trap =
                        self.get_extern_fref("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                let addr = self.builder.ins().iadd(data, idx);
                let b8 = self
                    .builder
                    .ins()
                    .load(types::I8, MachMemFlags::trusted(), addr, 0);
                let b64 = self.builder.ins().uextend(types::I64, b8);
                self.store_primitive(dst, TKY_TAG_INT, b64);
            }
            BuiltinOp::StrByteAt | BuiltinOp::StrUnsafeByteAt => {
                let obj = self.load_i64(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let kp = self.string_literal_ptr("String");
                    let trap =
                        self.get_extern_fref("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let addr = self.builder.ins().iadd(obj, idx);
                let b8 = self
                    .builder
                    .ins()
                    .load(types::I8, MachMemFlags::trusted(), addr, 32);
                let b64 = self.builder.ins().uextend(types::I64, b8);
                self.store_primitive(dst, TKY_TAG_INT, b64);
            }
            BuiltinOp::MutBufSetByte | BuiltinOp::MutBufUnsafeSetByte => {
                let obj = self.load_i64(args[0]);
                let idx = self.load_i64(args[1]);
                let val = self.load_i64(args[2]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let kp = self.string_literal_ptr("MutableBuffer");
                    let trap =
                        self.get_extern_fref("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                let addr = self.builder.ins().iadd(data, idx);
                let b8 = self.builder.ins().ireduce(types::I8, val);
                self.builder
                    .ins()
                    .store(MachMemFlags::trusted(), b8, addr, 0);
                self.store_unit(dst);
            }
            BuiltinOp::ArrayLen | BuiltinOp::MutArrayLen => {
                let obj = self.load_i64(args[0]);
                let len = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), obj, 24);
                self.store_primitive(dst, TKY_TAG_INT, len);
            }
            BuiltinOp::ArrayGet
            | BuiltinOp::ArrayUnsafeGet
            | BuiltinOp::MutArrayGet
            | BuiltinOp::MutArrayUnsafeGet => {
                let obj = self.load_i64(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let ks = if matches!(builtin, BuiltinOp::ArrayGet | BuiltinOp::ArrayUnsafeGet) {
                        "Array"
                    } else {
                        "MutableArray"
                    };
                    let kp = self.string_literal_ptr(ks);
                    let trap =
                        self.get_extern_fref("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let data = self.builder.ins().load(p, MachMemFlags::trusted(), obj, 40);
                let off = self.builder.ins().imul_imm_s(idx, 16);
                let slot = self.builder.ins().iadd(data, off);
                let dp = self.local_ptr(dst);
                self.call_retain_into(dp, slot);
            }
            BuiltinOp::ListUnsafeGet => {
                let obj = self.load_i64(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len32 =
                        self.builder
                            .ins()
                            .load(types::I32, MachMemFlags::trusted(), obj, 24);
                    let len = self.builder.ins().uextend(types::I64, len32);
                    let kp = self.string_literal_ptr("List");
                    let trap =
                        self.get_extern_fref("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let off = self.builder.ins().imul_imm_s(idx, 16);
                let base = self.builder.ins().iadd_imm_s(obj, 32);
                let slot = self.builder.ins().iadd(base, off);
                let dp = self.local_ptr(dst);
                self.call_retain_into(dp, slot);
            }
            BuiltinOp::MutArraySet | BuiltinOp::MutArrayUnsafeSet => {
                let obj = self.load_i64(args[0]);
                let idx = self.load_i64(args[1]);
                if !unchecked {
                    let len = self
                        .builder
                        .ins()
                        .load(types::I64, MachMemFlags::trusted(), obj, 24);
                    let kp = self.string_literal_ptr("MutableArray");
                    let trap =
                        self.get_extern_fref("tky_bounds_trap", &[p, types::I64, types::I64], None);
                    emit_bounds_check(self.builder, trap, kp, idx, len);
                }
                let a0 = self.local_ptr(args[0]);
                let a2 = self.local_ptr(args[2]);
                let fref = self.get_extern_fref("tky_cl_mut_array_set", &[p, types::I64, p], None);
                self.builder.ins().call(fref, &[a0, idx, a2]);
                self.store_unit(dst);
            }
            _ => self.lower_builtin(dst, builtin, args, env_var),
        }
    }

    fn lower_foreign_ts(
        &mut self,
        dst: LocalId,
        decl_id: usize,
        args: &[WireForeignArg],
        ret: ForeignTy,
        env_var: &Option<String>,
    ) -> Result<(), String> {
        let p = self.ptr_ty();
        let decl = self
            .compiler
            .ts_foreign_decls
            .iter()
            .find(|d| d.id == decl_id)
            .cloned()
            .ok_or_else(|| format!("missing ts_foreign_decl id={}", decl_id))?;

        let non_unit: Vec<&WireForeignArg> =
            args.iter().filter(|a| a.ty != ForeignTy::Unit).collect();
        let argc = non_unit.len() as i64;
        let (argv_ptr, arg_tys_ptr) = if non_unit.is_empty() {
            let z = self.builder.ins().iconst(p, 0);
            (z, z)
        } else {
            let argv_slot = self.builder.create_sized_stack_slot(StackSlotData::new(
                StackSlotKind::ExplicitSlot,
                (non_unit.len() as u32) * VAL_SIZE,
                3,
            ));
            let tys_slot = self.builder.create_sized_stack_slot(StackSlotData::new(
                StackSlotKind::ExplicitSlot,
                (non_unit.len() as u32) * 4,
                2,
            ));
            for (i, a) in non_unit.iter().enumerate() {
                let sp = self.local_ptr(a.local);
                let lo = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), sp, 0);
                let hi = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), sp, 8);
                let off = (i as i32) * (VAL_SIZE as i32);
                self.builder.ins().stack_store(p, lo, argv_slot, off);
                self.builder.ins().stack_store(p, hi, argv_slot, off + 8);
                let tc = self
                    .builder
                    .ins()
                    .iconst(types::I32, i64::from(foreign_ty_code(a.ty)));
                self.builder
                    .ins()
                    .stack_store(p, tc, tys_slot, (i as i32) * 4);
            }
            (
                self.builder.ins().stack_addr(p, argv_slot, 0),
                self.builder.ins().stack_addr(p, tys_slot, 0),
            )
        };

        let cap_count = decl.allowed_caps.len() as i64;
        let caps_ptr = if decl.allowed_caps.is_empty() {
            self.builder.ins().iconst(p, 0)
        } else {
            let caps_slot = self.builder.create_sized_stack_slot(StackSlotData::new(
                StackSlotKind::ExplicitSlot,
                (decl.allowed_caps.len() as u32) * 32,
                3,
            ));
            for (ci, cap) in decl.allowed_caps.iter().enumerate() {
                let cname = self.string_literal_ptr(&cap.name);
                let (kind_code, ops_ptr, op_count): (i64, Value, i64) = match cap.kind {
                    MirWireTsCapKind::Clock => (1, self.builder.ins().iconst(p, 0), 0),
                    MirWireTsCapKind::Io => (2, self.builder.ins().iconst(p, 0), 0),
                    MirWireTsCapKind::User => {
                        if cap.ops.is_empty() {
                            (0, self.builder.ins().iconst(p, 0), 0)
                        } else {
                            let ops_slot =
                                self.builder.create_sized_stack_slot(StackSlotData::new(
                                    StackSlotKind::ExplicitSlot,
                                    (cap.ops.len() as u32) * 32,
                                    3,
                                ));
                            for (oi, op) in cap.ops.iter().enumerate() {
                                let oname = self.string_literal_ptr(&op.name);
                                let op_tys_ptr = if op.param_tys.is_empty() {
                                    self.builder.ins().iconst(p, 0)
                                } else {
                                    let ot_slot =
                                        self.builder.create_sized_stack_slot(StackSlotData::new(
                                            StackSlotKind::ExplicitSlot,
                                            (op.param_tys.len() as u32) * 4,
                                            2,
                                        ));
                                    for (ti, &pt) in op.param_tys.iter().enumerate() {
                                        let tc = self
                                            .builder
                                            .ins()
                                            .iconst(types::I32, i64::from(foreign_ty_code(pt)));
                                        self.builder.ins().stack_store(
                                            p,
                                            tc,
                                            ot_slot,
                                            (ti as i32) * 4,
                                        );
                                    }
                                    self.builder.ins().stack_addr(p, ot_slot, 0)
                                };
                                let ooff = (oi as i32) * 32;
                                let oidx =
                                    self.builder.ins().iconst(types::I32, i64::from(op.op_idx));
                                let opc = self
                                    .builder
                                    .ins()
                                    .iconst(types::I32, op.param_tys.len() as i64);
                                let ort = self
                                    .builder
                                    .ins()
                                    .iconst(types::I32, i64::from(foreign_ty_code(op.ret_ty)));
                                self.builder.ins().stack_store(p, oname, ops_slot, ooff);
                                self.builder.ins().stack_store(p, oidx, ops_slot, ooff + 8);
                                self.builder.ins().stack_store(p, opc, ops_slot, ooff + 12);
                                self.builder
                                    .ins()
                                    .stack_store(p, op_tys_ptr, ops_slot, ooff + 16);
                                self.builder.ins().stack_store(p, ort, ops_slot, ooff + 24);
                            }
                            (
                                0,
                                self.builder.ins().stack_addr(p, ops_slot, 0),
                                cap.ops.len() as i64,
                            )
                        }
                    }
                };
                let coff = (ci as i32) * 32;
                let kc = self.builder.ins().iconst(types::I32, kind_code);
                let cs = self
                    .builder
                    .ins()
                    .iconst(types::I32, i64::from(cap.cap_slot));
                let oc = self.builder.ins().iconst(types::I32, op_count);
                self.builder.ins().stack_store(p, cname, caps_slot, coff);
                self.builder.ins().stack_store(p, kc, caps_slot, coff + 8);
                self.builder.ins().stack_store(p, cs, caps_slot, coff + 12);
                self.builder.ins().stack_store(p, oc, caps_slot, coff + 16);
                self.builder
                    .ins()
                    .stack_store(p, ops_ptr, caps_slot, coff + 24);
            }
            self.builder.ins().stack_addr(p, caps_slot, 0)
        };

        let env_p = self.env_ptr(env_var);
        let fname_p = self.string_literal_ptr(&decl.filename);
        let src_p = self.string_literal_ptr(&decl.ts_source);
        let exp_p = self.string_literal_ptr(&decl.export_name);
        let argc_v = self.builder.ins().iconst(types::I32, argc);
        let ret_code = self
            .builder
            .ins()
            .iconst(types::I32, i64::from(foreign_ty_code(ret)));
        let cap_cnt_v = self.builder.ins().iconst(types::I32, cap_count);
        let err_tag = self
            .builder
            .ins()
            .iconst(types::I32, i64::from(decl.ts_eval_error_tag));
        let tmp_p = self.tmp_out_ptr();

        let fref = self.get_extern_fref(
            "tky_ibex_call",
            &[
                p,
                p,
                p,
                p,
                p,
                types::I32,
                p,
                p,
                types::I32,
                types::I32,
                p,
                types::I32,
                p,
            ],
            Some(types::I32),
        );
        let call = self.builder.ins().call(
            fref,
            &[
                self.ctx_val,
                env_p,
                fname_p,
                src_p,
                exp_p,
                argc_v,
                argv_ptr,
                arg_tys_ptr,
                ret_code,
                cap_cnt_v,
                caps_ptr,
                err_tag,
                tmp_p,
            ],
        );
        let st = self.builder.inst_results(call)[0];
        self.emit_check_status(st, Some(dst));
        Ok(())
    }

    fn lower_builtin(
        &mut self,
        dst: LocalId,
        builtin: BuiltinOp,
        args: &[LocalId],
        env_var: &Option<String>,
    ) {
        let p = self.ptr_ty();
        let env_p = self.env_ptr(env_var);
        match builtin {
            BuiltinOp::IoPrintln => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_io_println", &[p], None);
                self.builder.ins().call(fref, &[a0]);
                self.store_unit(dst);
            }
            BuiltinOp::IoPrint => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_io_print", &[p], None);
                self.builder.ins().call(fref, &[a0]);
                self.store_unit(dst);
            }
            BuiltinOp::IoEprintln => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_io_eprintln", &[p], None);
                self.builder.ins().call(fref, &[a0]);
                self.store_unit(dst);
            }
            BuiltinOp::RtTodoPanic => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_todo_panic", &[p], None);
                self.builder.ins().call(fref, &[a0]);
                self.store_unit(dst);
            }
            BuiltinOp::RtContractPanic => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_contract_panic", &[p], None);
                self.builder.ins().call(fref, &[a0]);
                self.store_unit(dst);
            }
            BuiltinOp::CovInit => {
                let n = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_cov_init", &[types::I64], None);
                self.builder.ins().call(fref, &[n]);
                self.store_unit(dst);
            }
            BuiltinOp::CovHit => {
                let id = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_cov_hit", &[types::I64], None);
                self.builder.ins().call(fref, &[id]);
                self.store_unit(dst);
            }
            BuiltinOp::CovDump => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_cov_dump", &[p], None);
                self.builder.ins().call(fref, &[a0]);
                self.store_unit(dst);
            }
            BuiltinOp::IoReadLine => {
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref("tky_cl_io_read_line", &[p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::IoReadBytes => {
                let n = self.load_i64(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_io_read_bytes",
                    &[types::I64, p],
                    Some(types::I32),
                );
                let call = self.builder.ins().call(fref, &[n, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::IoReadStdinBytes => {
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_io_read_stdin_bytes", &[p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::IoIsTty => {
                let fd = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_io_is_tty", &[types::I64], Some(types::I8));
                let call = self.builder.ins().call(fref, &[fd]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::IoWriteStdoutBytes => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_io_write_stdout_bytes", &[p], None);
                self.builder.ins().call(fref, &[a0]);
                self.store_unit(dst);
            }
            BuiltinOp::ClockSleepMs => {
                let ms = self.load_i64(args[0]);
                let fref =
                    self.get_extern_fref("tky_clock_sleep_ms", &[p, types::I64], Some(types::I32));
                let call = self.builder.ins().call(fref, &[self.ctx_val, ms]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_unit_status(st);
                self.store_unit(dst);
            }
            BuiltinOp::ClockNowMs => {
                let fref = self.get_extern_fref("tky_clock_now_ms", &[], Some(types::I64));
                let call = self.builder.ins().call(fref, &[]);
                let now = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, now);
            }
            BuiltinOp::FiberYieldNow => {
                let fref = self.get_extern_fref("tky_fiber_yield_now", &[p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[self.ctx_val]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_unit_status(st);
                self.store_unit(dst);
            }
            BuiltinOp::FiberWorkerId => {
                let fref = self.get_extern_fref("tky_fiber_worker_id", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[self.ctx_val]);
                let wid = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, wid);
            }
            BuiltinOp::FiberFork => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_fiber_fork", &[p, p, p, p], Some(types::I32));
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FiberJoin => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref("tky_cl_fiber_join", &[p, p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[self.ctx_val, a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FiberZip => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_fiber_zip", &[p, p, p, p, p], Some(types::I32));
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FiberAll => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_fiber_all", &[p, p, p, p], Some(types::I32));
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ScopeAcquireRelease => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let a2 = self.local_ptr(args[2]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_scope_acquire_release",
                    &[p, p, p, p, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, a2, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::SlabFromList => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_slab_from_list", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::SlabLen => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_slab_len", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let len = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, len);
            }
            BuiltinOp::SlabGet => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref =
                    self.get_extern_fref("tky_cl_slab_get", &[p, types::I64], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0, idx]);
                let val = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, val);
            }
            BuiltinOp::IntToString => {
                let d = self.local_ptr(dst);
                let x = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_int_to_string", &[p, types::I64], None);
                self.builder.ins().call(fref, &[d, x]);
            }
            BuiltinOp::StrConcat => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_str_concat", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::ListLen => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_list_len", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let len = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, len);
            }
            BuiltinOp::ListGet => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref = self.get_extern_fref("tky_cl_list_get", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::ListMap => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_list_map", &[p, p, p, p, p], Some(types::I32));
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ListFold => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let a2 = self.local_ptr(args[2]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_list_fold", &[p, p, p, p, p, p], Some(types::I32));
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, a2, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::TestAssertEq => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_test_assert_eq", &[p, p], None);
                self.builder.ins().call(fref, &[a0, a1]);
                self.store_unit(dst);
            }
            BuiltinOp::TestAssertTrue => {
                let b = self.load_bool(args[0]);
                let fref = self.get_extern_fref("tky_cl_test_assert_true", &[types::I8], None);
                self.builder.ins().call(fref, &[b]);
                self.store_unit(dst);
            }
            BuiltinOp::RtLiveAllocations => {
                let fref = self.get_extern_fref("tky_live_allocations", &[], Some(types::I64));
                let call = self.builder.ins().call(fref, &[]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::RefNew => {
                let d = self.local_ptr(dst);
                let init = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_ref_new", &[p, types::I64], None);
                self.builder.ins().call(fref, &[d, init]);
            }
            BuiltinOp::RefGet => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_ref_get", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let v = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, v);
            }
            BuiltinOp::RefSet => {
                let a0 = self.local_ptr(args[0]);
                let v = self.load_i64(args[1]);
                let fref = self.get_extern_fref("tky_cl_ref_set", &[p, types::I64], None);
                self.builder.ins().call(fref, &[a0, v]);
                self.store_unit(dst);
            }
            BuiltinOp::RefInc => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_ref_inc", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let v = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, v);
            }
            BuiltinOp::FiberRace => {
                let env_p = self.env_ptr(env_var);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_fiber_race", &[p, p, p, p, p], Some(types::I32));
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ClockTimeout => {
                let env_p = self.env_ptr(env_var);
                let ms = self.load_i64(args[0]);
                let thunk = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_clock_timeout",
                    &[p, p, types::I64, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, ms, thunk, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ScopeEnsuring => {
                let env_p = self.env_ptr(env_var);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_scope_ensuring",
                    &[p, p, p, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ScopeOnInterrupt => {
                let env_p = self.env_ptr(env_var);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_scope_on_interrupt",
                    &[p, p, p, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::LayerProvide => {
                let env_p = self.env_ptr(env_var);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_layer_provide",
                    &[p, p, p, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ScheduleRecurs => {
                let dst_ptr = self.local_ptr(dst);
                let n = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_schedule_recurs", &[p, types::I64], None);
                self.builder.ins().call(fref, &[dst_ptr, n]);
            }
            BuiltinOp::ScheduleSpaced => {
                let dst_ptr = self.local_ptr(dst);
                let ms = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_schedule_spaced", &[p, types::I64], None);
                self.builder.ins().call(fref, &[dst_ptr, ms]);
            }
            BuiltinOp::ScheduleExponential => {
                let dst_ptr = self.local_ptr(dst);
                let ms = self.load_i64(args[0]);
                let fref =
                    self.get_extern_fref("tky_cl_schedule_exponential", &[p, types::I64], None);
                self.builder.ins().call(fref, &[dst_ptr, ms]);
            }
            BuiltinOp::ScheduleMaxRetries => {
                let dst_ptr = self.local_ptr(dst);
                let n = self.load_i64(args[0]);
                let s = self.local_ptr(args[1]);
                let fref =
                    self.get_extern_fref("tky_cl_schedule_max_retries", &[p, types::I64, p], None);
                self.builder.ins().call(fref, &[dst_ptr, n, s]);
            }
            BuiltinOp::ScheduleRetry => {
                let env_p = self.env_ptr(env_var);
                let s = self.local_ptr(args[0]);
                let thunk = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_schedule_retry",
                    &[p, p, p, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, s, thunk, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::DeferredMake => {
                let dst_ptr = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_deferred_make", &[p], None);
                self.builder.ins().call(fref, &[dst_ptr]);
            }
            BuiltinOp::DeferredSucceed => {
                let d = self.local_ptr(args[0]);
                let v = self.local_ptr(args[1]);
                let fref =
                    self.get_extern_fref("tky_cl_deferred_succeed", &[p, p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[d, v]);
                let b = self.builder.inst_results(call)[0];
                let b64 = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, b64);
            }
            BuiltinOp::DeferredAwait => {
                let d = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_deferred_await", &[p, p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[self.ctx_val, d, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::QueueBounded => {
                let dst_ptr = self.local_ptr(dst);
                let cap = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_queue_bounded", &[p, types::I64], None);
                self.builder.ins().call(fref, &[dst_ptr, cap]);
            }
            BuiltinOp::QueueUnbounded => {
                let dst_ptr = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_queue_unbounded", &[p], None);
                self.builder.ins().call(fref, &[dst_ptr]);
            }
            BuiltinOp::QueueOffer => {
                let q = self.local_ptr(args[0]);
                let v = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_queue_offer", &[p, p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[self.ctx_val, q, v]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, None);
                self.store_unit(dst);
            }
            BuiltinOp::QueueTake => {
                let q = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref("tky_cl_queue_take", &[p, p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[self.ctx_val, q, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::QueueSize => {
                let q = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_queue_size", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[q]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::SemaphoreMake => {
                let dst_ptr = self.local_ptr(dst);
                let permits = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_semaphore_make", &[p, types::I64], None);
                self.builder.ins().call(fref, &[dst_ptr, permits]);
            }
            BuiltinOp::SemaphoreWithPermits => {
                let env_p = self.env_ptr(env_var);
                let sem = self.local_ptr(args[0]);
                let permits = self.load_i64(args[1]);
                let thunk = self.local_ptr(args[2]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_semaphore_with_permits",
                    &[p, p, p, types::I64, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, sem, permits, thunk, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::StrLen => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_str_len_i64", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let v = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, v);
            }
            BuiltinOp::StrByteAt => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref =
                    self.get_extern_fref("tky_cl_str_byte_at", &[p, types::I64], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0, idx]);
                let v = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, v);
            }
            BuiltinOp::StrSlice => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let start = self.load_i64(args[1]);
                let end = self.load_i64(args[2]);
                let fref =
                    self.get_extern_fref("tky_cl_str_slice", &[p, p, types::I64, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, start, end]);
            }
            BuiltinOp::StrFromByte => {
                let d = self.local_ptr(dst);
                let b = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_str_from_byte", &[p, types::I64], None);
                self.builder.ins().call(fref, &[d, b]);
            }
            BuiltinOp::StrParseInt => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_str_parse_int", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let v = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, v);
            }
            BuiltinOp::StrContains => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_str_contains", &[p, p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0, a1]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::StrStartsWith => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_str_starts_with", &[p, p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0, a1]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::StrEndsWith => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_str_ends_with", &[p, p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0, a1]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::StrTrim => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_str_trim", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::StrSplit => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_str_split", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::FsReadFile => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref("tky_cl_fs_read_file", &[p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FsWriteFile => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_fs_write_file", &[p, p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FsListDir => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref("tky_cl_fs_list_dir", &[p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FsIsDir => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_fs_is_dir", &[p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::FsExists => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_fs_exists", &[p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::FsMkdirAll => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref("tky_cl_fs_mkdir_all", &[p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::EnvArgs => {
                let d = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_env_args", &[p], None);
                self.builder.ins().call(fref, &[d]);
            }
            BuiltinOp::EnvGetOr => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_env_get_or", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::ProcRun => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref("tky_cl_proc_run", &[p, p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ProcCapture => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_proc_capture", &[p, p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FsWriteBuffer => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_fs_write_buffer", &[p, p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FsLstat => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_fs_lstat", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::FsStat => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_fs_stat", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::FsListDirTypes => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_fs_list_dir_types", &[p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FsListDirLstat => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_fs_list_dir_lstat", &[p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FsReadBytes => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref("tky_cl_fs_read_bytes", &[p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FsWriteBytes => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_fs_write_bytes", &[p, p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0, a1]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::FsAppendBytes => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_fs_append_bytes", &[p, p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0, a1]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::FsRemoveAll => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref("tky_cl_fs_remove_all", &[p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FsReadlink => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref("tky_cl_fs_readlink", &[p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FsChmod => {
                let a0 = self.local_ptr(args[0]);
                let mode = self.load_i64(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_fs_chmod", &[p, types::I64, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, mode, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::FsMkdtemp => {
                let a0 = self.local_ptr(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref("tky_cl_fs_mkdtemp", &[p, p], Some(types::I32));
                let call = self.builder.ins().call(fref, &[a0, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::EnvEntries => {
                let d = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_env_entries", &[p], None);
                self.builder.ins().call(fref, &[d]);
            }
            BuiltinOp::SysRandomBytes => {
                let count = self.load_i64(args[0]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_sys_random_bytes",
                    &[types::I64, p],
                    Some(types::I32),
                );
                let call = self.builder.ins().call(fref, &[count, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::SysUmask => {
                let fref = self.get_extern_fref("tky_cl_sys_umask", &[], Some(types::I64));
                let call = self.builder.ins().call(fref, &[]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::SysJobs => {
                let fref = self.get_extern_fref("tky_sys_jobs", &[], Some(types::I64));
                let call = self.builder.ins().call(fref, &[]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::ProcSetJobs => {
                let jobs = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_proc_set_jobs", &[types::I64], None);
                self.builder.ins().call(fref, &[jobs]);
                self.store_unit(dst);
            }
            BuiltinOp::SysUid => {
                let fref = self.get_extern_fref("tky_cl_sys_uid", &[], Some(types::I64));
                let call = self.builder.ins().call(fref, &[]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::SysExit => {
                let code = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_sys_exit", &[types::I64], Some(types::I32));
                let call = self.builder.ins().call(fref, &[code]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_unit_status(st);
            }
            BuiltinOp::ProcSetExitCode => {
                let code = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_proc_set_exit_code", &[types::I64], None);
                self.builder.ins().call(fref, &[code]);
                self.store_unit(dst);
            }
            BuiltinOp::RtCowReuses => {
                let fref = self.get_extern_fref("tky_cl_cow_reuses", &[], Some(types::I64));
                let call = self.builder.ins().call(fref, &[]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::RtHash => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_val_hash", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let h = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, h);
            }
            BuiltinOp::ArrayEmpty => {
                let d = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_array_empty", &[p], None);
                self.builder.ins().call(fref, &[d]);
            }
            BuiltinOp::ArrayFromList => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_array_from_list", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::ArrayToList => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_array_to_list", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::ArrayLen => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_array_len", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::ArrayGet => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref = self.get_extern_fref("tky_cl_array_get", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::ArrayGetOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref = self.get_extern_fref("tky_cl_array_get_opt", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::ArrayPush => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_array_push", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::ArraySet => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref = self.get_extern_fref("tky_cl_array_set", &[p, p, types::I64, p], None);
                self.builder.ins().call(fref, &[d, a0, idx, a2]);
            }
            BuiltinOp::ArraySlice => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_array_slice",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, s, e]);
            }
            BuiltinOp::ArrayConcat => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_array_concat", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::ArrayConcatChunks => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_array_concat_chunks", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::ArrayMap => {
                let env_p = self.env_ptr(env_var);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_array_map", &[p, p, p, p, p], Some(types::I32));
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ArrayFold => {
                let env_p = self.env_ptr(env_var);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let a2 = self.local_ptr(args[2]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_array_fold",
                    &[p, p, p, p, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, a2, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ArrayFilter => {
                let env_p = self.env_ptr(env_var);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref =
                    self.get_extern_fref("tky_cl_array_filter", &[p, p, p, p, p], Some(types::I32));
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ArrayTabulate => {
                let env_p = self.env_ptr(env_var);
                let n = self.load_i64(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_array_tabulate",
                    &[p, p, types::I64, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, n, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ArrayMapWithIndex => {
                let env_p = self.env_ptr(env_var);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_array_map_with_index",
                    &[p, p, p, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ArrayParallelFill => {
                let env_p = self.env_ptr(env_var);
                let n = self.load_i64(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_array_parallel_fill",
                    &[p, p, types::I64, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, n, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ArrayParallelMap => {
                let env_p = self.env_ptr(env_var);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_array_parallel_map",
                    &[p, p, p, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ArrayParallelMapWithIndex => {
                let env_p = self.env_ptr(env_var);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_array_parallel_map_with_index",
                    &[p, p, p, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, a0, a1, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ArrayParallelFillChunked => {
                let env_p = self.env_ptr(env_var);
                let cs = self.load_i64(args[0]);
                let n = self.load_i64(args[1]);
                let a2 = self.local_ptr(args[2]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_array_parallel_fill_chunked",
                    &[p, p, types::I64, types::I64, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, cs, n, a2, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ArrayParallelMapChunked => {
                let env_p = self.env_ptr(env_var);
                let cs = self.load_i64(args[0]);
                let a1 = self.local_ptr(args[1]);
                let a2 = self.local_ptr(args[2]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_array_parallel_map_chunked",
                    &[p, p, types::I64, p, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, cs, a1, a2, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ArrayParallelMapWithIndexChunked => {
                let env_p = self.env_ptr(env_var);
                let cs = self.load_i64(args[0]);
                let a1 = self.local_ptr(args[1]);
                let a2 = self.local_ptr(args[2]);
                let tmp = self.tmp_out_ptr();
                let fref = self.get_extern_fref(
                    "tky_cl_array_parallel_map_with_index_chunked",
                    &[p, p, types::I64, p, p, p],
                    Some(types::I32),
                );
                let call = self
                    .builder
                    .ins()
                    .call(fref, &[self.ctx_val, env_p, cs, a1, a2, tmp]);
                let st = self.builder.inst_results(call)[0];
                self.emit_check_status(st, Some(dst));
            }
            BuiltinOp::ImapEmpty => {
                let d = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_imap_empty", &[p], None);
                self.builder.ins().call(fref, &[d]);
            }
            BuiltinOp::ImapLen => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_imap_len", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::ImapHas => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_imap_has", &[p, p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0, a1]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::ImapGetOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_imap_get_opt", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::ImapGetOr => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref = self.get_extern_fref("tky_cl_imap_get_or", &[p, p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1, a2]);
            }
            BuiltinOp::ImapSet => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref = self.get_extern_fref("tky_cl_imap_set", &[p, p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1, a2]);
            }
            BuiltinOp::ImapRemove => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_imap_remove", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::ImapKeys => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_imap_keys", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::ImapValues => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_imap_values", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::ImapEntries => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_imap_entries", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::ImapFromList => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_imap_from_list", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::ImapToList => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_imap_to_list", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::SetEmpty => {
                let d = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_set_empty", &[p], None);
                self.builder.ins().call(fref, &[d]);
            }
            BuiltinOp::SetLen => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_set_len", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::SetHas => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_set_has", &[p, p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0, a1]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::SetAdd => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_set_add", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::SetRemove => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_set_remove", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::SetUnion => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_set_union", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::SetDiff => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_set_diff", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::SetFromList => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_set_from_list", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::SetToList => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_set_to_list", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::SetToArray => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_set_to_array", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutArrayNew => {
                let d = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_mut_array_new", &[p], None);
                self.builder.ins().call(fref, &[d]);
            }
            BuiltinOp::MutArrayWithCapacity => {
                let d = self.local_ptr(dst);
                let cap = self.load_i64(args[0]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_array_with_capacity", &[p, types::I64], None);
                self.builder.ins().call(fref, &[d, cap]);
            }
            BuiltinOp::MutArrayLen => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_array_len", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::MutArrayGet => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref = self.get_extern_fref("tky_cl_mut_array_get", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::MutArraySet => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref = self.get_extern_fref("tky_cl_mut_array_set", &[p, types::I64, p], None);
                self.builder.ins().call(fref, &[a0, idx, a2]);
                self.store_unit(dst);
            }
            BuiltinOp::MutArrayPush => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_mut_array_push", &[p, p], None);
                self.builder.ins().call(fref, &[a0, a1]);
                self.store_unit(dst);
            }
            BuiltinOp::MutArrayPop => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_array_pop", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutArrayClear => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_array_clear", &[p], None);
                self.builder.ins().call(fref, &[a0]);
                self.store_unit(dst);
            }
            BuiltinOp::MutArrayToArray => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_array_to_array", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutArrayFromArray => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_array_from_array", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutArrayToList => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_array_to_list", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutArrayFromList => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_array_from_list", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutMapNew => {
                let d = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_mut_map_new", &[p], None);
                self.builder.ins().call(fref, &[d]);
            }
            BuiltinOp::MutMapLen => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_map_len", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::MutMapHas => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_mut_map_has", &[p, p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0, a1]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::MutMapGetOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_mut_map_get_opt", &[p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1]);
            }
            BuiltinOp::MutMapGetOr => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref = self.get_extern_fref("tky_cl_mut_map_get_or", &[p, p, p, p], None);
                self.builder.ins().call(fref, &[d, a0, a1, a2]);
            }
            BuiltinOp::MutMapSet => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref = self.get_extern_fref("tky_cl_mut_map_set", &[p, p, p], None);
                self.builder.ins().call(fref, &[a0, a1, a2]);
                self.store_unit(dst);
            }
            BuiltinOp::MutMapRemove => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_mut_map_remove", &[p, p], None);
                self.builder.ins().call(fref, &[a0, a1]);
                self.store_unit(dst);
            }
            BuiltinOp::MutMapClear => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_map_clear", &[p], None);
                self.builder.ins().call(fref, &[a0]);
                self.store_unit(dst);
            }
            BuiltinOp::MutMapKeys => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_map_keys", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutMapValues => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_map_values", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutMapToMap => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_map_to_map", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutMapFromMap => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_map_from_map", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutSetNew => {
                let d = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_mut_set_new", &[p], None);
                self.builder.ins().call(fref, &[d]);
            }
            BuiltinOp::MutSetLen => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_set_len", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::MutSetHas => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_mut_set_has", &[p, p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0, a1]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::MutSetAdd => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_mut_set_add", &[p, p], None);
                self.builder.ins().call(fref, &[a0, a1]);
                self.store_unit(dst);
            }
            BuiltinOp::MutSetRemove => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_mut_set_remove", &[p, p], None);
                self.builder.ins().call(fref, &[a0, a1]);
                self.store_unit(dst);
            }
            BuiltinOp::MutSetClear => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_set_clear", &[p], None);
                self.builder.ins().call(fref, &[a0]);
                self.store_unit(dst);
            }
            BuiltinOp::MutSetToSet => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_set_to_set", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutSetFromSet => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_set_from_set", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutSetToList => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_set_to_list", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutBufNew => {
                let d = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_mut_buf_new", &[p], None);
                self.builder.ins().call(fref, &[d]);
            }
            BuiltinOp::MutBufWithCapacity => {
                let d = self.local_ptr(dst);
                let cap = self.load_i64(args[0]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_buf_with_capacity", &[p, types::I64], None);
                self.builder.ins().call(fref, &[d, cap]);
            }
            BuiltinOp::MutBufLen => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_buf_len", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::MutBufByteAt => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_byte_at",
                    &[p, types::I64],
                    Some(types::I64),
                );
                let call = self.builder.ins().call(fref, &[a0, idx]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::MutBufIndexOfByte => {
                let a0 = self.local_ptr(args[0]);
                let byte = self.load_i64(args[1]);
                let from = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_index_of_byte",
                    &[p, types::I64, types::I64],
                    Some(types::I64),
                );
                let call = self.builder.ins().call(fref, &[a0, byte, from]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::MutBufSetByte => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let val = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_set_byte",
                    &[p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[a0, idx, val]);
                self.store_unit(dst);
            }
            BuiltinOp::MutBufPushByte => {
                let a0 = self.local_ptr(args[0]);
                let b = self.load_i64(args[1]);
                let fref = self.get_extern_fref("tky_cl_mut_buf_push_byte", &[p, types::I64], None);
                self.builder.ins().call(fref, &[a0, b]);
                self.store_unit(dst);
            }
            BuiltinOp::MutBufPushStr => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let fref = self.get_extern_fref("tky_cl_mut_buf_push_str", &[p, p], None);
                self.builder.ins().call(fref, &[a0, a1]);
                self.store_unit(dst);
            }
            BuiltinOp::MutBufPushStrSlice => {
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let s = self.load_i64(args[2]);
                let e = self.load_i64(args[3]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_push_str_slice",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[a0, a1, s, e]);
                self.store_unit(dst);
            }
            BuiltinOp::MutBufPushInt => {
                let a0 = self.local_ptr(args[0]);
                let v = self.load_i64(args[1]);
                let fref = self.get_extern_fref("tky_cl_mut_buf_push_int", &[p, types::I64], None);
                self.builder.ins().call(fref, &[a0, v]);
                self.store_unit(dst);
            }
            BuiltinOp::MutBufSlice => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_slice",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, s, e]);
            }
            BuiltinOp::MutBufClear => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_buf_clear", &[p], None);
                self.builder.ins().call(fref, &[a0]);
                self.store_unit(dst);
            }
            BuiltinOp::MutBufToString => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_buf_to_string", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::MutBufFromString => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_mut_buf_from_string", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::SlabAllocBytes => {
                let d = self.local_ptr(dst);
                let n = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_slab_alloc_bytes", &[p, types::I64], None);
                self.builder.ins().call(fref, &[d, n]);
            }
            BuiltinOp::SlabAllocI64 => {
                let d = self.local_ptr(dst);
                let n = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_slab_alloc_i64", &[p, types::I64], None);
                self.builder.ins().call(fref, &[d, n]);
            }
            BuiltinOp::SlabByteLen => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_slab_byte_len", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let n = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, n);
            }
            BuiltinOp::SlabIsAligned64 => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_slab_is_aligned64", &[p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::MutBufResizeZero => {
                let a0 = self.local_ptr(args[0]);
                let n = self.load_i64(args[1]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_buf_resize_zero", &[p, types::I64], None);
                self.builder.ins().call(fref, &[a0, n]);
                self.store_unit(dst);
            }
            BuiltinOp::MutBufIsAligned64 => {
                let a0 = self.local_ptr(args[0]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_buf_is_aligned64", &[p], Some(types::I8));
                let call = self.builder.ins().call(fref, &[a0]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::U64ToString => {
                let d = self.local_ptr(dst);
                let x = self.load_i64(args[0]);
                let fref = self.get_extern_fref("tky_cl_u64_to_string", &[p, types::I64], None);
                self.builder.ins().call(fref, &[d, x]);
            }
            BuiltinOp::F64ToString => {
                let d = self.local_ptr(dst);
                let x = self.load_f64(args[0]);
                let fref = self.get_extern_fref("tky_cl_f64_to_string", &[p, types::F64], None);
                self.builder.ins().call(fref, &[d, x]);
            }
            BuiltinOp::F64ToJsonString => {
                let d = self.local_ptr(dst);
                let x = self.load_f64(args[0]);
                let fref =
                    self.get_extern_fref("tky_cl_f64_to_json_string", &[p, types::F64], None);
                self.builder.ins().call(fref, &[d, x]);
            }
            BuiltinOp::F64Parse => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_f64_parse", &[p], Some(types::F64));
                let call = self.builder.ins().call(fref, &[a0]);
                let v = self.builder.inst_results(call)[0];
                let bits = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), v);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            BuiltinOp::F64Sqrt => {
                let x = self.load_f64(args[0]);
                let r = self.builder.ins().sqrt(x);
                let bits = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), r);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            BuiltinOp::F64Floor => {
                let x = self.load_f64(args[0]);
                let r = self.builder.ins().floor(x);
                let bits = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), r);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            BuiltinOp::F64Ceil => {
                let x = self.load_f64(args[0]);
                let r = self.builder.ins().ceil(x);
                let bits = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), r);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            BuiltinOp::F64Round => {
                let x = self.load_f64(args[0]);
                let fref = self.get_extern_fref("tky_f64_round", &[types::F64], Some(types::F64));
                let call = self.builder.ins().call(fref, &[x]);
                let r = self.builder.inst_results(call)[0];
                let bits = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), r);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            BuiltinOp::F64Trunc => {
                let x = self.load_f64(args[0]);
                let r = self.builder.ins().trunc(x);
                let bits = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), r);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            BuiltinOp::F64Abs => {
                let x = self.load_f64(args[0]);
                let r = self.builder.ins().fabs(x);
                let bits = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), r);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            BuiltinOp::F64Min => {
                let a = self.load_f64(args[0]);
                let b = self.load_f64(args[1]);
                let fref = self.get_extern_fref(
                    "tky_f64_min",
                    &[types::F64, types::F64],
                    Some(types::F64),
                );
                let call = self.builder.ins().call(fref, &[a, b]);
                let r = self.builder.inst_results(call)[0];
                let bits = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), r);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            BuiltinOp::F64Max => {
                let a = self.load_f64(args[0]);
                let b = self.load_f64(args[1]);
                let fref = self.get_extern_fref(
                    "tky_f64_max",
                    &[types::F64, types::F64],
                    Some(types::F64),
                );
                let call = self.builder.ins().call(fref, &[a, b]);
                let r = self.builder.inst_results(call)[0];
                let bits = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), r);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            BuiltinOp::F64IsNaN => {
                let x = self.load_f64(args[0]);
                let b = self.builder.ins().fcmp(FloatCC::NotEqual, x, x);
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::F64IsInf => {
                let x = self.load_f64(args[0]);
                let fref = self.get_extern_fref("tky_f64_is_inf", &[types::F64], Some(types::I8));
                let call = self.builder.ins().call(fref, &[x]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::F64IsFinite => {
                let x = self.load_f64(args[0]);
                let fref =
                    self.get_extern_fref("tky_f64_is_finite", &[types::F64], Some(types::I8));
                let call = self.builder.ins().call(fref, &[x]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::F64ToBits => {
                let bits = self.load_i64(args[0]);
                self.store_primitive(dst, TKY_TAG_INT, bits);
            }
            BuiltinOp::F64FromBits => {
                let bits = self.load_i64(args[0]);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            BuiltinOp::F32ToString => {
                let d = self.local_ptr(dst);
                let x = self.load_f32(args[0]);
                let fref = self.get_extern_fref("tky_cl_f32_to_string", &[p, types::F32], None);
                self.builder.ins().call(fref, &[d, x]);
            }
            BuiltinOp::F32ToJsonString => {
                let d = self.local_ptr(dst);
                let x = self.load_f32(args[0]);
                let fref =
                    self.get_extern_fref("tky_cl_f32_to_json_string", &[p, types::F32], None);
                self.builder.ins().call(fref, &[d, x]);
            }
            BuiltinOp::F32Parse => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_f32_parse", &[p], Some(types::F32));
                let call = self.builder.ins().call(fref, &[a0]);
                let v = self.builder.inst_results(call)[0];
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), v);
                let bits64 = self.builder.ins().uextend(types::I64, bits32);
                self.store_primitive(dst, TKY_TAG_F32, bits64);
            }
            BuiltinOp::F32Sqrt => {
                let x = self.load_f32(args[0]);
                let r = self.builder.ins().sqrt(x);
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), r);
                let bits64 = self.builder.ins().uextend(types::I64, bits32);
                self.store_primitive(dst, TKY_TAG_F32, bits64);
            }
            BuiltinOp::F32Floor => {
                let x = self.load_f32(args[0]);
                let r = self.builder.ins().floor(x);
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), r);
                let bits64 = self.builder.ins().uextend(types::I64, bits32);
                self.store_primitive(dst, TKY_TAG_F32, bits64);
            }
            BuiltinOp::F32Ceil => {
                let x = self.load_f32(args[0]);
                let r = self.builder.ins().ceil(x);
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), r);
                let bits64 = self.builder.ins().uextend(types::I64, bits32);
                self.store_primitive(dst, TKY_TAG_F32, bits64);
            }
            BuiltinOp::F32Round => {
                let x = self.load_f32(args[0]);
                let fref = self.get_extern_fref("tky_f32_round", &[types::F32], Some(types::F32));
                let call = self.builder.ins().call(fref, &[x]);
                let r = self.builder.inst_results(call)[0];
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), r);
                let bits64 = self.builder.ins().uextend(types::I64, bits32);
                self.store_primitive(dst, TKY_TAG_F32, bits64);
            }
            BuiltinOp::F32Trunc => {
                let x = self.load_f32(args[0]);
                let r = self.builder.ins().trunc(x);
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), r);
                let bits64 = self.builder.ins().uextend(types::I64, bits32);
                self.store_primitive(dst, TKY_TAG_F32, bits64);
            }
            BuiltinOp::F32Abs => {
                let x = self.load_f32(args[0]);
                let r = self.builder.ins().fabs(x);
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), r);
                let bits64 = self.builder.ins().uextend(types::I64, bits32);
                self.store_primitive(dst, TKY_TAG_F32, bits64);
            }
            BuiltinOp::F32Min => {
                let a = self.load_f32(args[0]);
                let b = self.load_f32(args[1]);
                let fref = self.get_extern_fref(
                    "tky_f32_min",
                    &[types::F32, types::F32],
                    Some(types::F32),
                );
                let call = self.builder.ins().call(fref, &[a, b]);
                let r = self.builder.inst_results(call)[0];
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), r);
                let bits64 = self.builder.ins().uextend(types::I64, bits32);
                self.store_primitive(dst, TKY_TAG_F32, bits64);
            }
            BuiltinOp::F32Max => {
                let a = self.load_f32(args[0]);
                let b = self.load_f32(args[1]);
                let fref = self.get_extern_fref(
                    "tky_f32_max",
                    &[types::F32, types::F32],
                    Some(types::F32),
                );
                let call = self.builder.ins().call(fref, &[a, b]);
                let r = self.builder.inst_results(call)[0];
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), r);
                let bits64 = self.builder.ins().uextend(types::I64, bits32);
                self.store_primitive(dst, TKY_TAG_F32, bits64);
            }
            BuiltinOp::F32IsNaN => {
                let x = self.load_f32(args[0]);
                let b = self.builder.ins().fcmp(FloatCC::NotEqual, x, x);
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::F32IsInf => {
                let x = self.load_f32(args[0]);
                let fref = self.get_extern_fref("tky_f32_is_inf", &[types::F32], Some(types::I8));
                let call = self.builder.ins().call(fref, &[x]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::F32IsFinite => {
                let x = self.load_f32(args[0]);
                let fref =
                    self.get_extern_fref("tky_f32_is_finite", &[types::F32], Some(types::I8));
                let call = self.builder.ins().call(fref, &[x]);
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            BuiltinOp::F32ToBits => {
                let bits64 = self.load_i64(args[0]);
                let mask = self.builder.ins().iconst(types::I64, 0xFFFF_FFFF);
                let bits = self.builder.ins().band(bits64, mask);
                self.store_primitive(dst, TKY_TAG_INT, bits);
            }
            BuiltinOp::F32FromBits => {
                let bits64 = self.load_i64(args[0]);
                let mask = self.builder.ins().iconst(types::I64, 0xFFFF_FFFF);
                let bits = self.builder.ins().band(bits64, mask);
                self.store_primitive(dst, TKY_TAG_F32, bits);
            }
            BuiltinOp::ArrayGetOr => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref =
                    self.get_extern_fref("tky_cl_array_get_or", &[p, p, types::I64, p], None);
                self.builder.ins().call(fref, &[d, a0, idx, a2]);
            }
            BuiltinOp::ArrayUnsafeGet => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref =
                    self.get_extern_fref("tky_cl_array_unsafe_get", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::ArraySetOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref =
                    self.get_extern_fref("tky_cl_array_set_opt", &[p, p, types::I64, p], None);
                self.builder.ins().call(fref, &[d, a0, idx, a2]);
            }
            BuiltinOp::ArrayUnsafeSet => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref =
                    self.get_extern_fref("tky_cl_array_unsafe_set", &[p, p, types::I64, p], None);
                self.builder.ins().call(fref, &[d, a0, idx, a2]);
            }
            BuiltinOp::ArraySliceOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_array_slice_opt",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, s, e]);
            }
            BuiltinOp::ArraySliceClamped => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_array_slice_clamped",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, s, e]);
            }
            BuiltinOp::ArrayUnsafeSlice => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_array_unsafe_slice",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, s, e]);
            }
            BuiltinOp::ListGetOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref = self.get_extern_fref("tky_cl_list_get_opt", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::ListGetOr => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref = self.get_extern_fref("tky_cl_list_get_or", &[p, p, types::I64, p], None);
                self.builder.ins().call(fref, &[d, a0, idx, a2]);
            }
            BuiltinOp::ListUnsafeGet => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref =
                    self.get_extern_fref("tky_cl_list_unsafe_get", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::SlabGetOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref = self.get_extern_fref("tky_cl_slab_get_opt", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::SlabGetOr => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let def = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_slab_get_or",
                    &[p, types::I64, types::I64],
                    Some(types::I64),
                );
                let call = self.builder.ins().call(fref, &[a0, idx, def]);
                let val = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, val);
            }
            BuiltinOp::SlabUnsafeGet => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref = self.get_extern_fref(
                    "tky_cl_slab_unsafe_get",
                    &[p, types::I64],
                    Some(types::I64),
                );
                let call = self.builder.ins().call(fref, &[a0, idx]);
                let val = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, val);
            }
            BuiltinOp::MutArrayGetOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_array_get_opt", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::MutArrayGetOr => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_array_get_or", &[p, p, types::I64, p], None);
                self.builder.ins().call(fref, &[d, a0, idx, a2]);
            }
            BuiltinOp::MutArrayUnsafeGet => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_array_unsafe_get", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::MutArraySetOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_array_set_opt", &[p, p, types::I64, p], None);
                self.builder.ins().call(fref, &[d, a0, idx, a2]);
            }
            BuiltinOp::MutArrayUnsafeSet => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let a2 = self.local_ptr(args[2]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_array_unsafe_set", &[p, types::I64, p], None);
                self.builder.ins().call(fref, &[a0, idx, a2]);
                self.store_unit(dst);
            }
            BuiltinOp::MutMapWithCapacity => {
                let d = self.local_ptr(dst);
                let cap = self.load_i64(args[0]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_map_with_capacity", &[p, types::I64], None);
                self.builder.ins().call(fref, &[d, cap]);
            }
            BuiltinOp::MutSetWithCapacity => {
                let d = self.local_ptr(dst);
                let cap = self.load_i64(args[0]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_set_with_capacity", &[p, types::I64], None);
                self.builder.ins().call(fref, &[d, cap]);
            }
            BuiltinOp::MutBufByteAtOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref =
                    self.get_extern_fref("tky_cl_mut_buf_byte_at_opt", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::MutBufByteAtOr => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let def = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_byte_at_or",
                    &[p, types::I64, types::I64],
                    Some(types::I64),
                );
                let call = self.builder.ins().call(fref, &[a0, idx, def]);
                let val = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, val);
            }
            BuiltinOp::MutBufUnsafeByteAt => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_unsafe_byte_at",
                    &[p, types::I64],
                    Some(types::I64),
                );
                let call = self.builder.ins().call(fref, &[a0, idx]);
                let val = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, val);
            }
            BuiltinOp::MutBufSetByteOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let val = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_set_byte_opt",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, idx, val]);
            }
            BuiltinOp::MutBufUnsafeSetByte => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let val = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_unsafe_set_byte",
                    &[p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[a0, idx, val]);
                self.store_unit(dst);
            }
            BuiltinOp::MutBufSliceOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_slice_opt",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, s, e]);
            }
            BuiltinOp::MutBufSliceClamped => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_slice_clamped",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, s, e]);
            }
            BuiltinOp::MutBufUnsafeSlice => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let s = self.load_i64(args[1]);
                let e = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_mut_buf_unsafe_slice",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, s, e]);
            }
            BuiltinOp::StrByteAtOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref =
                    self.get_extern_fref("tky_cl_str_byte_at_opt", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, idx]);
            }
            BuiltinOp::StrByteAtOr => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let def = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_str_byte_at_or",
                    &[p, types::I64, types::I64],
                    Some(types::I64),
                );
                let call = self.builder.ins().call(fref, &[a0, idx, def]);
                let val = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, val);
            }
            BuiltinOp::StrUnsafeByteAt => {
                let a0 = self.local_ptr(args[0]);
                let idx = self.load_i64(args[1]);
                let fref = self.get_extern_fref(
                    "tky_cl_str_unsafe_byte_at",
                    &[p, types::I64],
                    Some(types::I64),
                );
                let call = self.builder.ins().call(fref, &[a0, idx]);
                let val = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, val);
            }
            BuiltinOp::StrSliceOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let start = self.load_i64(args[1]);
                let end = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_str_slice_opt",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, start, end]);
            }
            BuiltinOp::StrSliceClamped => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let start = self.load_i64(args[1]);
                let end = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_str_slice_clamped",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, start, end]);
            }
            BuiltinOp::StrUnsafeSlice => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let start = self.load_i64(args[1]);
                let end = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_str_unsafe_slice",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, start, end]);
            }
            BuiltinOp::StrParseIntOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_str_parse_int_opt", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::StrParseIntOr => {
                let a0 = self.local_ptr(args[0]);
                let def = self.load_i64(args[1]);
                let fref = self.get_extern_fref(
                    "tky_cl_str_parse_int_or",
                    &[p, types::I64],
                    Some(types::I64),
                );
                let call = self.builder.ins().call(fref, &[a0, def]);
                let val = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, val);
            }
            BuiltinOp::StrUnsafeParseInt => {
                let a0 = self.local_ptr(args[0]);
                let fref =
                    self.get_extern_fref("tky_cl_str_unsafe_parse_int", &[p], Some(types::I64));
                let call = self.builder.ins().call(fref, &[a0]);
                let val = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, val);
            }
            BuiltinOp::F64ParseOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_f64_parse_opt", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::F64UnsafeParse => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_f64_unsafe_parse", &[p], Some(types::F64));
                let call = self.builder.ins().call(fref, &[a0]);
                let v = self.builder.inst_results(call)[0];
                let bits = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), v);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            BuiltinOp::F32ParseOpt => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_f32_parse_opt", &[p, p], None);
                self.builder.ins().call(fref, &[d, a0]);
            }
            BuiltinOp::F32UnsafeParse => {
                let a0 = self.local_ptr(args[0]);
                let fref = self.get_extern_fref("tky_cl_f32_unsafe_parse", &[p], Some(types::F32));
                let call = self.builder.ins().call(fref, &[a0]);
                let v = self.builder.inst_results(call)[0];
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), v);
                let bits64 = self.builder.ins().uextend(types::I64, bits32);
                self.store_primitive(dst, TKY_TAG_F32, bits64);
            }
            BuiltinOp::IntWrappingShl => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let shift = self.load_i64(args[1]);
                let mode = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_int_wrapping_shl",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, shift, mode]);
            }
            BuiltinOp::IntWrappingShr => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let shift = self.load_i64(args[1]);
                let mode = self.load_i64(args[2]);
                let fref = self.get_extern_fref(
                    "tky_cl_int_wrapping_shr",
                    &[p, p, types::I64, types::I64],
                    None,
                );
                self.builder.ins().call(fref, &[d, a0, shift, mode]);
            }
            BuiltinOp::IntUnsafeDiv => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let mode = self.load_i64(args[2]);
                let fref =
                    self.get_extern_fref("tky_cl_int_unsafe_div", &[p, p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, a1, mode]);
            }
            BuiltinOp::IntUnsafeMod => {
                let d = self.local_ptr(dst);
                let a0 = self.local_ptr(args[0]);
                let a1 = self.local_ptr(args[1]);
                let mode = self.load_i64(args[2]);
                let fref =
                    self.get_extern_fref("tky_cl_int_unsafe_mod", &[p, p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, a0, a1, mode]);
            }
        }
    }

    fn load_f64(&mut self, local: LocalId) -> Value {
        let bits = self.load_i64(local);
        self.builder
            .ins()
            .bitcast(types::F64, MachMemFlags::new(), bits)
    }

    fn load_f32(&mut self, local: LocalId) -> Value {
        let bits64 = self.load_i64(local);
        let bits32 = self.builder.ins().ireduce(types::I32, bits64);
        self.builder
            .ins()
            .bitcast(types::F32, MachMemFlags::new(), bits32)
    }

    fn load_int_width(&mut self, local: LocalId, nt: NumTy) -> Value {
        let raw = self.load_i64(local);
        match nt {
            NumTy::I8 | NumTy::U8 => self.builder.ins().ireduce(types::I8, raw),
            NumTy::I16 | NumTy::U16 => self.builder.ins().ireduce(types::I16, raw),
            NumTy::I32 | NumTy::U32 => self.builder.ins().ireduce(types::I32, raw),
            NumTy::I64 | NumTy::U64 => raw,
            NumTy::F32 | NumTy::F64 => raw,
        }
    }

    fn store_num_int(&mut self, dst: LocalId, nt: NumTy, val: Value) {
        let (tag, payload) = match nt {
            NumTy::I8 | NumTy::I16 | NumTy::I32 => {
                (TKY_TAG_INT, self.builder.ins().sextend(types::I64, val))
            }
            NumTy::I64 => (TKY_TAG_INT, val),
            NumTy::U8 | NumTy::U16 | NumTy::U32 => {
                (TKY_TAG_UINT, self.builder.ins().uextend(types::I64, val))
            }
            NumTy::U64 => (TKY_TAG_UINT, val),
            NumTy::F32 | NumTy::F64 => (TKY_TAG_INT, val),
        };
        self.store_primitive(dst, tag, payload);
    }

    fn lower_num_unary(&mut self, dst: LocalId, nt: NumTy, unop: UnOp, operand: LocalId) {
        match (nt, unop) {
            (NumTy::F64, UnOp::Neg) => {
                let x = self.load_f64(operand);
                let r = self.builder.ins().fneg(x);
                let bits = self
                    .builder
                    .ins()
                    .bitcast(types::I64, MachMemFlags::new(), r);
                self.store_primitive(dst, TKY_TAG_F64, bits);
            }
            (NumTy::F32, UnOp::Neg) => {
                let x = self.load_f32(operand);
                let r = self.builder.ins().fneg(x);
                let bits32 = self
                    .builder
                    .ins()
                    .bitcast(types::I32, MachMemFlags::new(), r);
                let bits64 = self.builder.ins().uextend(types::I64, bits32);
                self.store_primitive(dst, TKY_TAG_F32, bits64);
            }
            (_, UnOp::Neg) => {
                let x = self.load_int_width(operand, nt);
                let r = self.builder.ins().ineg(x);
                self.store_num_int(dst, nt, r);
            }
            (_, UnOp::Not) => {
                let b = self.load_bool(operand);
                let one = self.builder.ins().iconst(types::I8, 1);
                let nb = self.builder.ins().bxor(b, one);
                let ext = self.builder.ins().uextend(types::I64, nb);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
        }
    }

    fn emit_num_div_trap(&mut self) {
        let trap_fref = self.get_extern_fref("tky_div_zero_trap", &[], None);
        self.builder.ins().call(trap_fref, &[]);
        self.builder
            .ins()
            .trap(cranelift_codegen::ir::TrapCode::user(1).unwrap());
    }

    fn lower_num_binary(
        &mut self,
        dst: LocalId,
        nt: NumTy,
        binop: BinOp,
        lhs: LocalId,
        rhs: LocalId,
    ) {
        match nt {
            NumTy::F64 => {
                let a = self.load_f64(lhs);
                let b = self.load_f64(rhs);
                match binop {
                    BinOp::Add | BinOp::Sub | BinOp::Mul | BinOp::Div => {
                        let r = match binop {
                            BinOp::Add => self.builder.ins().fadd(a, b),
                            BinOp::Sub => self.builder.ins().fsub(a, b),
                            BinOp::Mul => self.builder.ins().fmul(a, b),
                            _ => self.builder.ins().fdiv(a, b),
                        };
                        let bits = self
                            .builder
                            .ins()
                            .bitcast(types::I64, MachMemFlags::new(), r);
                        self.store_primitive(dst, TKY_TAG_F64, bits);
                    }
                    BinOp::Eq | BinOp::Neq | BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => {
                        let cc = match binop {
                            BinOp::Eq => FloatCC::Equal,
                            BinOp::Neq => FloatCC::NotEqual,
                            BinOp::Lt => FloatCC::LessThan,
                            BinOp::Le => FloatCC::LessThanOrEqual,
                            BinOp::Gt => FloatCC::GreaterThan,
                            _ => FloatCC::GreaterThanOrEqual,
                        };
                        let c = self.builder.ins().fcmp(cc, a, b);
                        let ext = self.builder.ins().uextend(types::I64, c);
                        self.store_primitive(dst, TKY_TAG_BOOL, ext);
                    }
                    _ => {}
                }
            }
            NumTy::F32 => {
                let a = self.load_f32(lhs);
                let b = self.load_f32(rhs);
                match binop {
                    BinOp::Add | BinOp::Sub | BinOp::Mul | BinOp::Div => {
                        let r = match binop {
                            BinOp::Add => self.builder.ins().fadd(a, b),
                            BinOp::Sub => self.builder.ins().fsub(a, b),
                            BinOp::Mul => self.builder.ins().fmul(a, b),
                            _ => self.builder.ins().fdiv(a, b),
                        };
                        let bits32 = self
                            .builder
                            .ins()
                            .bitcast(types::I32, MachMemFlags::new(), r);
                        let bits64 = self.builder.ins().uextend(types::I64, bits32);
                        self.store_primitive(dst, TKY_TAG_F32, bits64);
                    }
                    BinOp::Eq | BinOp::Neq | BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => {
                        let cc = match binop {
                            BinOp::Eq => FloatCC::Equal,
                            BinOp::Neq => FloatCC::NotEqual,
                            BinOp::Lt => FloatCC::LessThan,
                            BinOp::Le => FloatCC::LessThanOrEqual,
                            BinOp::Gt => FloatCC::GreaterThan,
                            _ => FloatCC::GreaterThanOrEqual,
                        };
                        let c = self.builder.ins().fcmp(cc, a, b);
                        let ext = self.builder.ins().uextend(types::I64, c);
                        self.store_primitive(dst, TKY_TAG_BOOL, ext);
                    }
                    _ => {}
                }
            }
            _ => {
                let is_signed = matches!(nt, NumTy::I8 | NumTy::I16 | NumTy::I32 | NumTy::I64);
                let a = self.load_int_width(lhs, nt);
                let b = self.load_int_width(rhs, nt);
                match binop {
                    BinOp::Add => {
                        let r = self.builder.ins().iadd(a, b);
                        self.store_num_int(dst, nt, r);
                    }
                    BinOp::Sub => {
                        let r = self.builder.ins().isub(a, b);
                        self.store_num_int(dst, nt, r);
                    }
                    BinOp::Mul => {
                        let r = self.builder.ins().imul(a, b);
                        self.store_num_int(dst, nt, r);
                    }
                    BinOp::Div | BinOp::Mod => {
                        let is_div = binop == BinOp::Div;
                        let (wty, aw, bw, min_val) = match nt {
                            NumTy::I8 => (
                                types::I32,
                                self.builder.ins().sextend(types::I32, a),
                                self.builder.ins().sextend(types::I32, b),
                                i64::from(i8::MIN),
                            ),
                            NumTy::I16 => (
                                types::I32,
                                self.builder.ins().sextend(types::I32, a),
                                self.builder.ins().sextend(types::I32, b),
                                i64::from(i16::MIN),
                            ),
                            NumTy::I32 => (types::I32, a, b, i64::from(i32::MIN)),
                            NumTy::I64 => (types::I64, a, b, i64::MIN),
                            NumTy::U8 => (
                                types::I32,
                                self.builder.ins().uextend(types::I32, a),
                                self.builder.ins().uextend(types::I32, b),
                                0,
                            ),
                            NumTy::U16 => (
                                types::I32,
                                self.builder.ins().uextend(types::I32, a),
                                self.builder.ins().uextend(types::I32, b),
                                0,
                            ),
                            NumTy::U32 => (types::I32, a, b, 0),
                            _ => (types::I64, a, b, 0),
                        };
                        let is_zero = self.builder.ins().icmp_imm_s(IntCC::Equal, bw, 0);
                        let trap_blk = self.builder.create_block();
                        let ok_blk = self.builder.create_block();
                        self.builder.ins().brif(is_zero, trap_blk, &[], ok_blk, &[]);
                        self.builder.switch_to_block(trap_blk);
                        self.builder.seal_block(trap_blk);
                        self.emit_num_div_trap();
                        self.builder.switch_to_block(ok_blk);
                        self.builder.seal_block(ok_blk);
                        let wide_res = if is_signed {
                            let is_min = self.builder.ins().icmp_imm_s(IntCC::Equal, aw, min_val);
                            let is_neg1 = self.builder.ins().icmp_imm_s(IntCC::Equal, bw, -1);
                            let is_ovf = self.builder.ins().band(is_min, is_neg1);
                            let ovf_blk = self.builder.create_block();
                            let cmp_blk = self.builder.create_block();
                            let done_blk = self.builder.create_block();
                            self.builder.append_block_param(done_blk, wty);
                            self.builder.ins().brif(is_ovf, ovf_blk, &[], cmp_blk, &[]);
                            self.builder.switch_to_block(ovf_blk);
                            self.builder.seal_block(ovf_blk);
                            let ovf_v = if is_div {
                                self.builder.ins().iconst(wty, min_val)
                            } else {
                                self.builder.ins().iconst(wty, 0)
                            };
                            self.builder.ins().jump(done_blk, &[ovf_v.into()]);
                            self.builder.switch_to_block(cmp_blk);
                            self.builder.seal_block(cmp_blk);
                            let q = if is_div {
                                self.builder.ins().sdiv(aw, bw)
                            } else {
                                self.builder.ins().srem(aw, bw)
                            };
                            self.builder.ins().jump(done_blk, &[q.into()]);
                            self.builder.switch_to_block(done_blk);
                            self.builder.seal_block(done_blk);
                            self.builder.block_params(done_blk)[0]
                        } else if is_div {
                            self.builder.ins().udiv(aw, bw)
                        } else {
                            self.builder.ins().urem(aw, bw)
                        };
                        let narrowed = match nt {
                            NumTy::I8 | NumTy::U8 => {
                                self.builder.ins().ireduce(types::I8, wide_res)
                            }
                            NumTy::I16 | NumTy::U16 => {
                                self.builder.ins().ireduce(types::I16, wide_res)
                            }
                            _ => wide_res,
                        };
                        self.store_num_int(dst, nt, narrowed);
                    }
                    BinOp::Eq | BinOp::Neq | BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => {
                        let cc = match (binop, is_signed) {
                            (BinOp::Eq, _) => IntCC::Equal,
                            (BinOp::Neq, _) => IntCC::NotEqual,
                            (BinOp::Lt, true) => IntCC::SignedLessThan,
                            (BinOp::Le, true) => IntCC::SignedLessThanOrEqual,
                            (BinOp::Gt, true) => IntCC::SignedGreaterThan,
                            (BinOp::Ge, true) => IntCC::SignedGreaterThanOrEqual,
                            (BinOp::Lt, false) => IntCC::UnsignedLessThan,
                            (BinOp::Le, false) => IntCC::UnsignedLessThanOrEqual,
                            (BinOp::Gt, false) => IntCC::UnsignedGreaterThan,
                            _ => IntCC::UnsignedGreaterThanOrEqual,
                        };
                        let c = self.builder.ins().icmp(cc, a, b);
                        let ext = self.builder.ins().uextend(types::I64, c);
                        self.store_primitive(dst, TKY_TAG_BOOL, ext);
                    }
                    _ => {}
                }
            }
        }
    }

    fn lower_num_cast(&mut self, dst: LocalId, src_ty: NumTy, dst_ty: NumTy, operand: LocalId) {
        if src_ty == dst_ty {
            let dp = self.local_ptr(dst);
            let sp = self.local_ptr(operand);
            self.call_retain_into(dp, sp);
            return;
        }
        let is_src_float = matches!(src_ty, NumTy::F32 | NumTy::F64);
        let is_dst_float = matches!(dst_ty, NumTy::F32 | NumTy::F64);
        let is_src_signed = matches!(src_ty, NumTy::I8 | NumTy::I16 | NumTy::I32 | NumTy::I64);
        match (is_src_float, is_dst_float) {
            (true, true) => {
                if src_ty == NumTy::F32 {
                    let x = self.load_f32(operand);
                    let r = self.builder.ins().fpromote(types::F64, x);
                    let bits = self
                        .builder
                        .ins()
                        .bitcast(types::I64, MachMemFlags::new(), r);
                    self.store_primitive(dst, TKY_TAG_F64, bits);
                } else {
                    let x = self.load_f64(operand);
                    let r = self.builder.ins().fdemote(types::F32, x);
                    let bits32 = self
                        .builder
                        .ins()
                        .bitcast(types::I32, MachMemFlags::new(), r);
                    let bits64 = self.builder.ins().uextend(types::I64, bits32);
                    self.store_primitive(dst, TKY_TAG_F32, bits64);
                }
            }
            (false, true) => {
                let raw = self.load_i64(operand);
                let val_for_cvt =
                    if matches!(src_ty, NumTy::I8 | NumTy::I16 | NumTy::U8 | NumTy::U16) {
                        let it = if matches!(src_ty, NumTy::I8 | NumTy::U8) {
                            types::I8
                        } else {
                            types::I16
                        };
                        let red = self.builder.ins().ireduce(it, raw);
                        if is_src_signed {
                            self.builder.ins().sextend(types::I64, red)
                        } else {
                            self.builder.ins().uextend(types::I64, red)
                        }
                    } else if matches!(src_ty, NumTy::I32) {
                        let red = self.builder.ins().ireduce(types::I32, raw);
                        self.builder.ins().sextend(types::I64, red)
                    } else if matches!(src_ty, NumTy::U32) {
                        let red = self.builder.ins().ireduce(types::I32, raw);
                        self.builder.ins().uextend(types::I64, red)
                    } else {
                        raw
                    };
                if dst_ty == NumTy::F64 {
                    let r = if is_src_signed {
                        self.builder.ins().fcvt_from_sint(types::F64, val_for_cvt)
                    } else {
                        self.builder.ins().fcvt_from_uint(types::F64, val_for_cvt)
                    };
                    let bits = self
                        .builder
                        .ins()
                        .bitcast(types::I64, MachMemFlags::new(), r);
                    self.store_primitive(dst, TKY_TAG_F64, bits);
                } else {
                    let r = if is_src_signed {
                        self.builder.ins().fcvt_from_sint(types::F32, val_for_cvt)
                    } else {
                        self.builder.ins().fcvt_from_uint(types::F32, val_for_cvt)
                    };
                    let bits32 = self
                        .builder
                        .ins()
                        .bitcast(types::I32, MachMemFlags::new(), r);
                    let bits64 = self.builder.ins().uextend(types::I64, bits32);
                    self.store_primitive(dst, TKY_TAG_F32, bits64);
                }
            }
            (true, false) => {
                let (fn_name, arg_ty, arg_val) = if src_ty == NumTy::F64 {
                    let x = self.load_f64(operand);
                    let name = match dst_ty {
                        NumTy::I64 => "tky_cl_f64_to_i64_sat",
                        NumTy::U64 => "tky_cl_f64_to_u64_sat",
                        NumTy::I8 | NumTy::I16 | NumTy::I32 => "tky_cl_f64_to_i32_sat",
                        _ => "tky_cl_f64_to_u32_sat",
                    };
                    (name, types::F64, x)
                } else {
                    let x = self.load_f32(operand);
                    let name = match dst_ty {
                        NumTy::I64 => "tky_cl_f32_to_i64_sat",
                        NumTy::U64 => "tky_cl_f32_to_u64_sat",
                        NumTy::I8 | NumTy::I16 | NumTy::I32 => "tky_cl_f32_to_i32_sat",
                        _ => "tky_cl_f32_to_u32_sat",
                    };
                    (name, types::F32, x)
                };
                let ret_ty = if matches!(dst_ty, NumTy::I64 | NumTy::U64) {
                    types::I64
                } else {
                    types::I32
                };
                let fref = self.get_extern_fref(fn_name, &[arg_ty], Some(ret_ty));
                let call = self.builder.ins().call(fref, &[arg_val]);
                let raw = self.builder.inst_results(call)[0];
                let clamped = match dst_ty {
                    NumTy::I8 => {
                        let lo = self.builder.ins().iconst(types::I32, -128);
                        let hi = self.builder.ins().iconst(types::I32, 127);
                        let is_lo = self.builder.ins().icmp(IntCC::SignedLessThan, raw, lo);
                        let t1 = self.builder.ins().select(is_lo, lo, raw);
                        let is_hi = self.builder.ins().icmp(IntCC::SignedGreaterThan, t1, hi);
                        let t2 = self.builder.ins().select(is_hi, hi, t1);
                        self.builder.ins().ireduce(types::I8, t2)
                    }
                    NumTy::I16 => {
                        let lo = self.builder.ins().iconst(types::I32, -32768);
                        let hi = self.builder.ins().iconst(types::I32, 32767);
                        let is_lo = self.builder.ins().icmp(IntCC::SignedLessThan, raw, lo);
                        let t1 = self.builder.ins().select(is_lo, lo, raw);
                        let is_hi = self.builder.ins().icmp(IntCC::SignedGreaterThan, t1, hi);
                        let t2 = self.builder.ins().select(is_hi, hi, t1);
                        self.builder.ins().ireduce(types::I16, t2)
                    }
                    NumTy::U8 => {
                        let hi = self.builder.ins().iconst(types::I32, 255);
                        let is_hi = self.builder.ins().icmp(IntCC::UnsignedGreaterThan, raw, hi);
                        let t2 = self.builder.ins().select(is_hi, hi, raw);
                        self.builder.ins().ireduce(types::I8, t2)
                    }
                    NumTy::U16 => {
                        let hi = self.builder.ins().iconst(types::I32, 65535);
                        let is_hi = self.builder.ins().icmp(IntCC::UnsignedGreaterThan, raw, hi);
                        let t2 = self.builder.ins().select(is_hi, hi, raw);
                        self.builder.ins().ireduce(types::I16, t2)
                    }
                    _ => raw,
                };
                self.store_num_int(dst, dst_ty, clamped);
            }
            (false, false) => {
                let raw = self.load_i64(operand);
                let src_bits = match src_ty {
                    NumTy::I8 | NumTy::U8 => 8,
                    NumTy::I16 | NumTy::U16 => 16,
                    NumTy::I32 | NumTy::U32 => 32,
                    _ => 64,
                };
                let dst_bits = match dst_ty {
                    NumTy::I8 | NumTy::U8 => 8,
                    NumTy::I16 | NumTy::U16 => 16,
                    NumTy::I32 | NumTy::U32 => 32,
                    _ => 64,
                };
                let narrowed_src = match src_bits {
                    8 => self.builder.ins().ireduce(types::I8, raw),
                    16 => self.builder.ins().ireduce(types::I16, raw),
                    32 => self.builder.ins().ireduce(types::I32, raw),
                    _ => raw,
                };
                let ext64 = if is_src_signed {
                    if src_bits == 64 {
                        narrowed_src
                    } else {
                        self.builder.ins().sextend(types::I64, narrowed_src)
                    }
                } else if src_bits == 64 {
                    narrowed_src
                } else {
                    self.builder.ins().uextend(types::I64, narrowed_src)
                };
                let dst_val = match dst_bits {
                    8 => self.builder.ins().ireduce(types::I8, ext64),
                    16 => self.builder.ins().ireduce(types::I16, ext64),
                    32 => self.builder.ins().ireduce(types::I32, ext64),
                    _ => ext64,
                };
                self.store_num_int(dst, dst_ty, dst_val);
            }
        }
    }

    fn lower_foreign(
        &mut self,
        dst: LocalId,
        c_symbol: &str,
        args: &[WireForeignArg],
        ret: ForeignTy,
    ) -> Result<(), String> {
        let p = self.ptr_ty();
        let mut sig_tys = Vec::new();
        let mut call_vals = Vec::new();
        for arg in args {
            let alocal = arg.local;
            let fty = arg.ty;
            match fty {
                ForeignTy::Int => {
                    sig_tys.push(types::I64);
                    call_vals.push(self.load_i64(alocal));
                }
                ForeignTy::Bool => {
                    sig_tys.push(types::I8);
                    call_vals.push(self.load_bool(alocal));
                }
                ForeignTy::String => {
                    sig_tys.push(p);
                    let lp = self.local_ptr(alocal);
                    let fref = self.get_extern_fref("tky_cl_str_cstr", &[p], Some(p));
                    let c = self.builder.ins().call(fref, &[lp]);
                    call_vals.push(self.builder.inst_results(c)[0]);
                }
                ForeignTy::Unit => {}
                ForeignTy::SlabInt => {
                    sig_tys.push(p);
                    let obj_ptr = self.load_i64(alocal);
                    call_vals.push(obj_ptr);
                }
                ForeignTy::MutBuf => {
                    sig_tys.push(p);
                    sig_tys.push(p);
                    let lp = self.local_ptr(alocal);
                    let fptr = self.get_extern_fref("tky_cl_mut_buf_bytes_ptr", &[p], Some(p));
                    let cp = self.builder.ins().call(fptr, &[lp]);
                    let bptr = self.builder.inst_results(cp)[0];
                    let flen =
                        self.get_extern_fref("tky_cl_mut_buf_byte_len", &[p], Some(types::I64));
                    let cl = self.builder.ins().call(flen, &[lp]);
                    let blen = self.builder.inst_results(cl)[0];
                    call_vals.push(bptr);
                    call_vals.push(blen);
                }
                ForeignTy::Val => {
                    return Err(format!(
                        "foreign function `{}` uses by-value TkyVal parameter not supported by pointer ABI",
                        c_symbol
                    ));
                }
            }
        }

        let is_mut_buf_ret = matches!(ret, ForeignTy::MutBuf);
        let mut out_ptr_addr = None;
        let mut out_len_addr = None;
        if is_mut_buf_ret {
            let sp = self.builder.create_sized_stack_slot(StackSlotData::new(
                StackSlotKind::ExplicitSlot,
                8,
                3,
            ));
            let sl = self.builder.create_sized_stack_slot(StackSlotData::new(
                StackSlotKind::ExplicitSlot,
                8,
                3,
            ));
            let zero = self.builder.ins().iconst(types::I64, 0);
            let p_addr = self.builder.ins().stack_addr(p, sp, 0);
            let l_addr = self.builder.ins().stack_addr(p, sl, 0);
            self.builder
                .ins()
                .store(MachMemFlags::trusted(), zero, p_addr, 0);
            self.builder
                .ins()
                .store(MachMemFlags::trusted(), zero, l_addr, 0);
            sig_tys.push(p);
            sig_tys.push(p);
            call_vals.push(p_addr);
            call_vals.push(l_addr);
            out_ptr_addr = Some(p_addr);
            out_len_addr = Some(l_addr);
        }

        let ret_ty = match ret {
            ForeignTy::Int => Some(types::I64),
            ForeignTy::Bool => Some(types::I8),
            ForeignTy::String => Some(p),
            ForeignTy::Unit => None,
            ForeignTy::MutBuf => Some(types::I32),
            ForeignTy::SlabInt | ForeignTy::Val => {
                return Err(format!(
                    "foreign function `{}` uses by-value TkyVal return not supported by pointer ABI",
                    c_symbol
                ));
            }
        };

        let fref = self.get_extern_fref(c_symbol, &sig_tys, ret_ty);
        let call = self.builder.ins().call(fref, &call_vals);
        match ret {
            ForeignTy::Int => {
                let v = self.builder.inst_results(call)[0];
                self.store_primitive(dst, TKY_TAG_INT, v);
            }
            ForeignTy::Bool => {
                let b = self.builder.inst_results(call)[0];
                let ext = self.builder.ins().uextend(types::I64, b);
                self.store_primitive(dst, TKY_TAG_BOOL, ext);
            }
            ForeignTy::String => {
                let cstr = self.builder.inst_results(call)[0];
                let d = self.local_ptr(dst);
                let fref = self.get_extern_fref("tky_cl_str_from_cstr", &[p, p], None);
                self.builder.ins().call(fref, &[d, cstr]);
            }
            ForeignTy::MutBuf => {
                let p_addr = out_ptr_addr.unwrap();
                let l_addr = out_len_addr.unwrap();
                let op = self
                    .builder
                    .ins()
                    .load(p, MachMemFlags::trusted(), p_addr, 0);
                let ol = self
                    .builder
                    .ins()
                    .load(types::I64, MachMemFlags::trusted(), l_addr, 0);
                let d = self.local_ptr(dst);
                let fref =
                    self.get_extern_fref("tky_cl_mut_buf_from_raw", &[p, p, types::I64], None);
                self.builder.ins().call(fref, &[d, op, ol]);
            }
            ForeignTy::Unit => {
                self.store_unit(dst);
            }
            ForeignTy::SlabInt | ForeignTy::Val => unreachable!(),
        }
        Ok(())
    }
}
