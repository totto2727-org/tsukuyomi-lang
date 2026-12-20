//! Direct MIR-to-Wasm binary compiler (zero LLVM).

use crate::runtime::*;
use crate::runtime_stdlib::detect_stdlib_features;
use crate::wasm_enc::{BlockType, ExportKind, FuncBody, ValType, WasmModule};
use std::collections::HashMap;
use tky_mir::*;
use tky_syntax::ast::{BinOp, UnOp};

/// Compiled Wasm binary + symbol metadata.
pub struct CompiledWasm {
    pub wasm_bytes: Vec<u8>,
    pub exported_fns: Vec<String>,
}

pub fn compile_mir_to_wasm(program: &MirProgram) -> CompiledWasm {
    // 1. Intern all static string literals starting at memory offset 64
    let mut interner = StringInterner::new(64);
    for c in &program.closures {
        interner.scan_stmts(&c.body);
    }
    for f in &program.functions {
        interner.scan_stmts(&f.body);
    }

    let static_end = 64 + interner.buf.len() as u32;
    let heap_base = (static_end + 63) & !63; // 64-byte aligned

    // Initial memory: 64 pages = 4 MiB (growable dynamically)
    let mut m = WasmModule::new(64);
    if !interner.buf.is_empty() {
        m.add_data(64, interner.buf.clone());
    }

    // 2. Declare runtime imports, globals, and helper functions
    let stdlib_feat = detect_stdlib_features(program);
    let rt = RuntimeIdx::declare_all(&mut m, heap_base, stdlib_feat);

    // 3. Declare all closure functions (and add them to funcref table)
    let mut closure_table_idx: HashMap<String, u32> = HashMap::new();
    let mut closure_func_idx: Vec<u32> = Vec::with_capacity(program.closures.len());
    for c in &program.closures {
        let fidx = m.declare_func(
            vec![
                ValType::I32, // ctx
                ValType::I32, // env
                ValType::I32, // captures_ptr
                ValType::I32, // argc
                ValType::I32, // argv_ptr
                ValType::I32, // out_ptr
            ],
            vec![ValType::I32],
        );
        let tidx = m.add_table_func(fidx);
        closure_table_idx.insert(c.symbol.clone(), tidx);
        closure_func_idx.push(fidx);
    }

    // 4. Declare all top-level MIR functions and export them
    let mut fn_func_idx: HashMap<String, u32> = HashMap::new();
    let mut fn_indices: Vec<u32> = Vec::with_capacity(program.functions.len());
    let mut exported_fns = Vec::new();
    for f in &program.functions {
        let mut params = vec![ValType::I32, ValType::I32]; // ctx, env
        for _ in &f.params {
            params.push(ValType::I32); // arg_tag
            params.push(ValType::I64); // arg_val
        }
        params.push(ValType::I32); // out_ptr
        let fidx = m.declare_func(params, vec![ValType::I32]);
        fn_func_idx.insert(f.symbol.clone(), fidx);
        fn_indices.push(fidx);
        m.add_export(&f.symbol, ExportKind::Func, fidx);
        exported_fns.push(f.symbol.clone());
    }

    // 5. Emit runtime function bodies
    rt.emit_all(&mut m);

    // 6. Emit all closure function bodies
    let emit_ctx = MirEmitContext {
        rt: &rt,
        interner: &interner,
        fn_func_idx: &fn_func_idx,
        closure_table_idx: &closure_table_idx,
    };
    for (c, &fidx) in program.closures.iter().zip(&closure_func_idx) {
        let body = emit_mir_body(
            &emit_ctx,
            &MirBodySpec {
                is_closure: true,
                fn_param_count: 0,
                locals_count: c.locals_count,
                stmts: &c.body,
                ret_local: c.ret_local,
            },
        );
        m.define_func_body(fidx, body);
    }

    // 7. Emit all top-level function bodies
    for (f, &fidx) in program.functions.iter().zip(&fn_indices) {
        let body = emit_mir_body(
            &emit_ctx,
            &MirBodySpec {
                is_closure: false,
                fn_param_count: f.params.len(),
                locals_count: f.locals_count,
                stmts: &f.body,
                ret_local: f.ret_local,
            },
        );
        m.define_func_body(fidx, body);
    }

    CompiledWasm {
        wasm_bytes: m.encode(),
        exported_fns,
    }
}

struct StringInterner {
    base: u32,
    buf: Vec<u8>,
    map: HashMap<String, (u32, u32)>,
}

impl StringInterner {
    fn new(base: u32) -> Self {
        Self {
            base,
            buf: Vec::new(),
            map: HashMap::new(),
        }
    }

    fn intern(&mut self, s: &str) -> (u32, u32) {
        if let Some(&entry) = self.map.get(s) {
            return entry;
        }
        let ptr = self.base + self.buf.len() as u32;
        let len = s.len() as u32;
        self.buf.extend_from_slice(s.as_bytes());
        self.buf.push(0);
        self.map.insert(s.to_string(), (ptr, len));
        (ptr, len)
    }

    fn get(&self, s: &str) -> (u32, u32) {
        self.map[s]
    }

    fn scan_stmts(&mut self, stmts: &[MirStmt]) {
        for s in stmts {
            match s {
                MirStmt::ConstString { value, .. } => {
                    self.intern(value);
                }
                MirStmt::WithLayerEnv { body, .. } => self.scan_stmts(body),
                MirStmt::If {
                    then_body,
                    else_body,
                    ..
                } => {
                    self.scan_stmts(then_body);
                    self.scan_stmts(else_body);
                }
                MirStmt::Catch { try_body, arms, .. } => {
                    self.scan_stmts(try_body);
                    for a in arms {
                        self.scan_stmts(&a.body);
                    }
                }
                MirStmt::Match { arms, .. } => {
                    for a in arms {
                        if let MirPatCond::StrEq(lit) = &a.cond {
                            self.intern(lit);
                        }
                        self.scan_stmts(&a.body);
                    }
                }
                _ => {}
            }
        }
    }
}

struct FramePlan {
    tmp_out_off: u32,
    scratch_off: u32,
    env_offsets: HashMap<String, u32>,
    total_size: u32,
}

impl FramePlan {
    fn compute(stmts: &[MirStmt]) -> Self {
        let mut env_names = Vec::new();
        let mut max_arr = 0usize;
        Self::scan(stmts, &mut env_names, &mut max_arr);
        let tmp_out_off = 0u32;
        let scratch_off = 16u32;
        let mut cursor = scratch_off + (max_arr as u32) * 16;
        let mut env_offsets = HashMap::new();
        for name in env_names {
            if let std::collections::hash_map::Entry::Vacant(e) = env_offsets.entry(name) {
                e.insert(cursor);
                cursor += TKY_ENV_SIZE as u32;
            }
        }
        let total_size = (cursor + 15) & !15;
        Self {
            tmp_out_off,
            scratch_off,
            env_offsets,
            total_size,
        }
    }

    fn scan(stmts: &[MirStmt], env_names: &mut Vec<String>, max_arr: &mut usize) {
        for s in stmts {
            match s {
                MirStmt::MakeBox { fields, .. } => *max_arr = (*max_arr).max(fields.len()),
                MirStmt::MakeList { elems, .. } => *max_arr = (*max_arr).max(elems.len()),
                MirStmt::MakeClosure { captures, .. } => *max_arr = (*max_arr).max(captures.len()),
                MirStmt::CallClosure { args, .. } => *max_arr = (*max_arr).max(args.len()),
                MirStmt::WithLayerEnv { env_name, body, .. } => {
                    env_names.push(env_name.clone());
                    Self::scan(body, env_names, max_arr);
                }
                MirStmt::If {
                    then_body,
                    else_body,
                    ..
                } => {
                    Self::scan(then_body, env_names, max_arr);
                    Self::scan(else_body, env_names, max_arr);
                }
                MirStmt::Catch { try_body, arms, .. } => {
                    Self::scan(try_body, env_names, max_arr);
                    for a in arms {
                        Self::scan(&a.body, env_names, max_arr);
                    }
                }
                MirStmt::Match { arms, .. } => {
                    for a in arms {
                        Self::scan(&a.body, env_names, max_arr);
                    }
                }
                _ => {}
            }
        }
    }
}

struct MirEmitContext<'a> {
    rt: &'a RuntimeIdx,
    interner: &'a StringInterner,
    fn_func_idx: &'a HashMap<String, u32>,
    closure_table_idx: &'a HashMap<String, u32>,
}

struct MirBodySpec<'a> {
    is_closure: bool,
    fn_param_count: usize,
    locals_count: usize,
    stmts: &'a [MirStmt],
    ret_local: LocalId,
}

fn emit_mir_body(emit_ctx: &MirEmitContext<'_>, spec: &MirBodySpec<'_>) -> FuncBody {
    let rt = emit_ctx.rt;
    let interner = emit_ctx.interner;
    let fn_func_idx = emit_ctx.fn_func_idx;
    let closure_table_idx = emit_ctx.closure_table_idx;
    let is_closure = spec.is_closure;
    let fn_param_count = spec.fn_param_count;
    let locals_count = spec.locals_count;
    let stmts = spec.stmts;
    let ret_local = spec.ret_local;

    let param_count = if is_closure {
        6u32
    } else {
        (2 + fn_param_count * 2 + 1) as u32
    };
    let out_ptr_param = if is_closure { 5u32 } else { param_count - 1 };

    let frame = FramePlan::compute(stmts);
    let mut b = FuncBody::new(param_count);

    let st_local = b.add_local(ValType::I32);
    let frame_ptr = b.add_local(ValType::I32);
    let nv_tag = b.add_local(ValType::I32);
    let nv_val = b.add_local(ValType::I64);
    let tmp_i32 = b.add_local(ValType::I32);
    let cur_t = b.add_local(ValType::I32);
    let cur_v = b.add_local(ValType::I64);

    let mut v_tag = Vec::with_capacity(locals_count);
    let mut v_val = Vec::with_capacity(locals_count);
    for _ in 0..locals_count {
        v_tag.push(b.add_local(ValType::I32));
        v_val.push(b.add_local(ValType::I64));
    }

    // Allocate per-fiber shadow stack frame: frame_ptr = ctx->sp; ctx->sp += frame.total_size
    b.local_get(0); // ctx
    b.i32_load(2, 16);
    b.local_set(frame_ptr);
    b.local_get(0);
    b.local_get(frame_ptr);
    b.i32_const(frame.total_size as i32);
    b.i32_add();
    b.i32_store(2, 16);

    // Zero tmp_out
    b.local_get(frame_ptr);
    b.i32_const(0);
    b.i32_store(2, frame.tmp_out_off);
    b.local_get(frame_ptr);
    b.i64_const(0);
    b.i64_store(3, frame.tmp_out_off + 8);

    // st = TKY_DONE_OK (0)
    b.i32_const(TKY_DONE_OK);
    b.local_set(st_local);

    let cleanup_depth = b.block(BlockType::Empty);

    let mut emitter = FnEmitter {
        rt,
        interner,
        fn_func_idx,
        closure_table_idx,
        is_closure,
        out_ptr_param,
        st_local,
        frame_ptr,
        frame: &frame,
        nv_tag,
        nv_val,
        tmp_i32,
        cur_t,
        cur_v,
        v_tag: &v_tag,
        v_val: &v_val,
        cleanup_depth,
        catch_stack: Vec::new(),
        b: &mut b,
    };

    for s in stmts {
        emitter.emit_stmt(s);
    }

    // Normal return: move v[ret_local] into out_ptr, clear v[ret_local] to unit
    emitter.b.local_get(out_ptr_param);
    emitter.b.local_get(v_tag[ret_local]);
    emitter.b.i32_store(2, 0);
    emitter.b.local_get(out_ptr_param);
    emitter.b.local_get(v_val[ret_local]);
    emitter.b.i64_store(3, 8);
    emitter.b.i32_const(TKY_TAG_UNIT);
    emitter.b.local_set(v_tag[ret_local]);
    emitter.b.i64_const(0);
    emitter.b.local_set(v_val[ret_local]);

    emitter.b.end(); // end $cleanup block

    // Cleanup: release all locals v0..v{N-1}
    for i in 0..locals_count {
        b.local_get(v_tag[i]);
        b.local_get(v_val[i]);
        b.call(rt.release);
    }

    // Restore ctx->sp = frame_ptr
    b.local_get(0);
    b.local_get(frame_ptr);
    b.i32_store(2, 16);

    // Return st
    b.local_get(st_local);
    b
}

struct FnEmitter<'a> {
    rt: &'a RuntimeIdx,
    interner: &'a StringInterner,
    fn_func_idx: &'a HashMap<String, u32>,
    closure_table_idx: &'a HashMap<String, u32>,
    is_closure: bool,
    out_ptr_param: u32,
    st_local: u32,
    frame_ptr: u32,
    frame: &'a FramePlan,
    nv_tag: u32,
    nv_val: u32,
    tmp_i32: u32,
    cur_t: u32,
    cur_v: u32,
    v_tag: &'a [u32],
    v_val: &'a [u32],
    cleanup_depth: u32,
    catch_stack: Vec<(u32, LocalId)>,
    b: &'a mut FuncBody,
}

impl<'a> FnEmitter<'a> {
    fn emit_env_ptr(&mut self, env_var: &Option<String>) {
        if let Some(name) = env_var {
            let off = self.frame.env_offsets[name];
            self.b.local_get(self.frame_ptr);
            self.b.i32_const(off as i32);
            self.b.i32_add();
        } else {
            self.b.local_get(1); // env param
        }
    }

    fn emit_tmp_out_ptr(&mut self) {
        self.b.local_get(self.frame_ptr);
        if self.frame.tmp_out_off != 0 {
            self.b.i32_const(self.frame.tmp_out_off as i32);
            self.b.i32_add();
        }
    }

    fn emit_scratch_ptr(&mut self) {
        self.b.local_get(self.frame_ptr);
        self.b.i32_const(self.frame.scratch_off as i32);
        self.b.i32_add();
    }

    /// Store `(nv_tag, nv_val)` into `dst`, releasing old `v[dst]`.
    fn emit_commit_nv(&mut self, dst: LocalId) {
        self.b.local_get(self.v_tag[dst]);
        self.b.local_get(self.v_val[dst]);
        self.b.call(self.rt.release);
        self.b.local_get(self.nv_tag);
        self.b.local_set(self.v_tag[dst]);
        self.b.local_get(self.nv_val);
        self.b.local_set(self.v_val[dst]);
    }

    /// Set `v[dst]` to an already-owned object pointer on top of stack (i32).
    fn emit_set_obj_from_stack(&mut self, dst: LocalId) {
        self.b.i64_extend_i32_u();
        self.b.local_set(self.nv_val);
        self.b.i32_const(TKY_TAG_OBJ);
        self.b.local_set(self.nv_tag);
        self.emit_commit_nv(dst);
    }

    /// Set `v[dst]` to an i64 int on top of stack.
    fn emit_set_int_from_stack(&mut self, dst: LocalId) {
        self.b.local_set(self.nv_val);
        self.b.i32_const(TKY_TAG_INT);
        self.b.local_set(self.nv_tag);
        self.emit_commit_nv(dst);
    }

    /// Set `v[dst]` to an i32 bool (0/1) on top of stack.
    fn emit_set_bool_from_stack(&mut self, dst: LocalId) {
        self.b.i64_extend_i32_u();
        self.b.local_set(self.nv_val);
        self.b.i32_const(TKY_TAG_BOOL);
        self.b.local_set(self.nv_tag);
        self.emit_commit_nv(dst);
    }

    /// Set `v[dst]` to unit.
    fn emit_set_unit(&mut self, dst: LocalId) {
        self.b.local_get(self.v_tag[dst]);
        self.b.local_get(self.v_val[dst]);
        self.b.call(self.rt.release);
        self.b.i32_const(TKY_TAG_UNIT);
        self.b.local_set(self.v_tag[dst]);
        self.b.i64_const(0);
        self.b.local_set(self.v_val[dst]);
    }

    /// Move `tmp_out` into `dst` (releasing old `dst`) and reset `tmp_out` to unit.
    fn emit_move_tmp_out_to_local(&mut self, dst: LocalId) {
        self.b.local_get(self.frame_ptr);
        self.b.i32_load(2, self.frame.tmp_out_off);
        self.b.local_set(self.nv_tag);
        self.b.local_get(self.frame_ptr);
        self.b.i64_load(3, self.frame.tmp_out_off + 8);
        self.b.local_set(self.nv_val);
        self.b.local_get(self.frame_ptr);
        self.b.i32_const(0);
        self.b.i32_store(2, self.frame.tmp_out_off);
        self.b.local_get(self.frame_ptr);
        self.b.i64_const(0);
        self.b.i64_store(3, self.frame.tmp_out_off + 8);
        self.emit_commit_nv(dst);
    }

    fn emit_retain_local_into(&mut self, dst: LocalId, src: LocalId) {
        self.b.local_get(self.v_tag[src]);
        self.b.local_tee(self.nv_tag);
        self.b.local_get(self.v_val[src]);
        self.b.local_tee(self.nv_val);
        self.b.call(self.rt.retain);
        self.emit_commit_nv(dst);
    }

    /// Write a slice of MIR locals into `scratch_arr[0..locals.len()]`.
    fn emit_write_scratch_arr(&mut self, locals: &[LocalId]) {
        for (i, &lid) in locals.iter().enumerate() {
            let off = self.frame.scratch_off + (i as u32) * 16;
            self.b.local_get(self.frame_ptr);
            self.b.local_get(self.v_tag[lid]);
            self.b.i32_store(2, off);
            self.b.local_get(self.frame_ptr);
            self.b.local_get(self.v_val[lid]);
            self.b.i64_store(3, off + 8);
        }
    }

    /// Check `st_local` after a fallible call whose result is in `tmp_out`.
    fn emit_check_status(&mut self, dst: Option<LocalId>) {
        if let Some(&(catch_depth, err_local)) = self.catch_stack.last() {
            // if st == TKY_DONE_ERR -> move tmp_out to err_local, st = OK, br catch_handler
            self.b.local_get(self.st_local);
            self.b.i32_const(TKY_DONE_ERR);
            self.b.i32_eq();
            self.b.if_(BlockType::Empty);
            self.emit_move_tmp_out_to_local(err_local);
            self.b.i32_const(TKY_DONE_OK);
            self.b.local_set(self.st_local);
            self.b.br_to(catch_depth);
            self.b.end();

            // if st != TKY_DONE_OK (e.g. CANCELLED) -> release tmp_out, br cleanup
            self.b.local_get(self.st_local);
            self.b.i32_const(TKY_DONE_OK);
            self.b.i32_ne();
            self.b.if_(BlockType::Empty);
            self.b.local_get(self.frame_ptr);
            self.b.i32_load(2, self.frame.tmp_out_off);
            self.b.local_get(self.frame_ptr);
            self.b.i64_load(3, self.frame.tmp_out_off + 8);
            self.b.call(self.rt.release);
            self.b.local_get(self.frame_ptr);
            self.b.i32_const(0);
            self.b.i32_store(2, self.frame.tmp_out_off);
            self.b.local_get(self.frame_ptr);
            self.b.i64_const(0);
            self.b.i64_store(3, self.frame.tmp_out_off + 8);
            self.b.br_to(self.cleanup_depth);
            self.b.end();
        } else {
            // if st != TKY_DONE_OK -> move tmp_out to out_ptr, br cleanup
            self.b.local_get(self.st_local);
            self.b.i32_const(TKY_DONE_OK);
            self.b.i32_ne();
            self.b.if_(BlockType::Empty);
            self.b.local_get(self.out_ptr_param);
            self.b.local_get(self.frame_ptr);
            self.b.i32_load(2, self.frame.tmp_out_off);
            self.b.i32_store(2, 0);
            self.b.local_get(self.out_ptr_param);
            self.b.local_get(self.frame_ptr);
            self.b.i64_load(3, self.frame.tmp_out_off + 8);
            self.b.i64_store(3, 8);
            self.b.local_get(self.frame_ptr);
            self.b.i32_const(0);
            self.b.i32_store(2, self.frame.tmp_out_off);
            self.b.local_get(self.frame_ptr);
            self.b.i64_const(0);
            self.b.i64_store(3, self.frame.tmp_out_off + 8);
            self.b.br_to(self.cleanup_depth);
            self.b.end();
        }

        if let Some(d) = dst {
            self.emit_move_tmp_out_to_local(d);
        } else {
            self.b.local_get(self.frame_ptr);
            self.b.i32_load(2, self.frame.tmp_out_off);
            self.b.local_get(self.frame_ptr);
            self.b.i64_load(3, self.frame.tmp_out_off + 8);
            self.b.call(self.rt.release);
            self.b.local_get(self.frame_ptr);
            self.b.i32_const(0);
            self.b.i32_store(2, self.frame.tmp_out_off);
            self.b.local_get(self.frame_ptr);
            self.b.i64_const(0);
            self.b.i64_store(3, self.frame.tmp_out_off + 8);
        }
    }

    fn emit_stmt(&mut self, stmt: &MirStmt) {
        match stmt {
            MirStmt::Safepoint => {
                self.b.local_get(0); // ctx
                self.b.call(self.rt.safepoint);
                self.b.local_tee(self.st_local);
                self.b.i32_const(TKY_DONE_OK);
                self.b.i32_ne();
                self.b.if_(BlockType::Empty);
                self.b.br_to(self.cleanup_depth);
                self.b.end();
            }
            MirStmt::AssignCopy { dst, src } => {
                match src {
                    MirPlace::Local(id) => {
                        self.b.local_get(self.v_tag[*id]);
                        self.b.local_set(self.nv_tag);
                        self.b.local_get(self.v_val[*id]);
                        self.b.local_set(self.nv_val);
                    }
                    MirPlace::Param(idx) => {
                        if self.is_closure {
                            // argv_ptr is param 4
                            let off = (*idx as u32) * 16;
                            self.b.local_get(4);
                            self.b.i32_load(2, off);
                            self.b.local_set(self.nv_tag);
                            self.b.local_get(4);
                            self.b.i64_load(3, off + 8);
                            self.b.local_set(self.nv_val);
                        } else {
                            let p_tag = (2 + idx * 2) as u32;
                            let p_val = (2 + idx * 2 + 1) as u32;
                            self.b.local_get(p_tag);
                            self.b.local_set(self.nv_tag);
                            self.b.local_get(p_val);
                            self.b.local_set(self.nv_val);
                        }
                    }
                    MirPlace::Capture(idx) => {
                        // captures_ptr is param 2
                        let off = (*idx as u32) * 16;
                        self.b.local_get(2);
                        self.b.i32_load(2, off);
                        self.b.local_set(self.nv_tag);
                        self.b.local_get(2);
                        self.b.i64_load(3, off + 8);
                        self.b.local_set(self.nv_val);
                    }
                }
                self.b.local_get(self.nv_tag);
                self.b.local_get(self.nv_val);
                self.b.call(self.rt.retain);
                self.emit_commit_nv(*dst);
            }
            MirStmt::Release(id) => {
                self.emit_set_unit(*id);
            }
            MirStmt::ConstInt { dst, value } => {
                self.b.i64_const(*value);
                self.emit_set_int_from_stack(*dst);
            }
            MirStmt::ConstBool { dst, value } => {
                self.b.i32_const(if *value { 1 } else { 0 });
                self.emit_set_bool_from_stack(*dst);
            }
            MirStmt::ConstString { dst, value } => {
                let (ptr, len) = self.interner.get(value);
                self.b.i32_const(ptr as i32);
                self.b.i32_const(len as i32);
                self.b.call(self.rt.str_new);
                self.emit_set_obj_from_stack(*dst);
            }
            MirStmt::ConstUnit { dst } => {
                self.emit_set_unit(*dst);
            }
            MirStmt::Unary { dst, op, operand } => match op {
                UnOp::Neg => {
                    self.b.i64_const(0);
                    self.b.local_get(self.v_val[*operand]);
                    self.b.i64_sub();
                    self.emit_set_int_from_stack(*dst);
                }
                UnOp::Not => {
                    self.b.local_get(self.v_val[*operand]);
                    self.b.i64_eqz();
                    self.emit_set_bool_from_stack(*dst);
                }
            },
            MirStmt::Binary { dst, op, lhs, rhs } => match op {
                BinOp::Add => {
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.i64_add();
                    self.emit_set_int_from_stack(*dst);
                }
                BinOp::Sub => {
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.i64_sub();
                    self.emit_set_int_from_stack(*dst);
                }
                BinOp::Mul => {
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.i64_mul();
                    self.emit_set_int_from_stack(*dst);
                }
                BinOp::Div => {
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.i64_div_s();
                    self.emit_set_int_from_stack(*dst);
                }
                BinOp::Mod => {
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.i64_rem_s();
                    self.emit_set_int_from_stack(*dst);
                }
                BinOp::Eq => {
                    self.b.local_get(self.v_tag[*lhs]);
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_tag[*rhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.call(self.rt.val_eq);
                    self.emit_set_bool_from_stack(*dst);
                }
                BinOp::Neq => {
                    self.b.local_get(self.v_tag[*lhs]);
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_tag[*rhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.call(self.rt.val_eq);
                    self.b.i32_eqz();
                    self.emit_set_bool_from_stack(*dst);
                }
                BinOp::Lt => {
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.i64_lt_s();
                    self.emit_set_bool_from_stack(*dst);
                }
                BinOp::Le => {
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.i64_le_s();
                    self.emit_set_bool_from_stack(*dst);
                }
                BinOp::Gt => {
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.i64_gt_s();
                    self.emit_set_bool_from_stack(*dst);
                }
                BinOp::Ge => {
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.i64_ge_s();
                    self.emit_set_bool_from_stack(*dst);
                }
                BinOp::And => {
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.i32_wrap_i64();
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.i32_wrap_i64();
                    self.b.i32_and();
                    self.emit_set_bool_from_stack(*dst);
                }
                BinOp::Or => {
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.i32_wrap_i64();
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.i32_wrap_i64();
                    self.b.i32_or();
                    self.emit_set_bool_from_stack(*dst);
                }
                BinOp::Concat => {
                    self.b.local_get(self.v_tag[*lhs]);
                    self.b.local_get(self.v_val[*lhs]);
                    self.b.local_get(self.v_tag[*rhs]);
                    self.b.local_get(self.v_val[*rhs]);
                    self.b.call(self.rt.str_concat);
                    self.emit_set_obj_from_stack(*dst);
                }
            },
            MirStmt::MakeBox {
                dst,
                kind,
                tag,
                fields,
            } => {
                let kind_i32 = match kind {
                    BoxKind::Record => TKY_OBJ_RECORD,
                    BoxKind::Adt => TKY_OBJ_ADT,
                    BoxKind::Tuple => TKY_OBJ_TUPLE,
                    BoxKind::Error => TKY_OBJ_ERROR,
                };
                self.emit_write_scratch_arr(fields);
                self.b.i32_const(kind_i32);
                self.b.i32_const(*tag as i32);
                self.b.i32_const(fields.len() as i32);
                if fields.is_empty() {
                    self.b.i32_const(0);
                } else {
                    self.emit_scratch_ptr();
                }
                self.b.call(self.rt.box_new);
                self.emit_set_obj_from_stack(*dst);
            }
            MirStmt::BoxGet { dst, target, index } => {
                self.b.local_get(self.v_tag[*target]);
                self.b.local_get(self.v_val[*target]);
                self.b.i32_const(*index as i32);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.box_get);
                self.emit_move_tmp_out_to_local(*dst);
            }
            MirStmt::BoxTag { dst, target } => {
                self.b.local_get(self.v_tag[*target]);
                self.b.local_get(self.v_val[*target]);
                self.b.call(self.rt.box_tag);
                self.b.i64_extend_i32_u();
                self.emit_set_int_from_stack(*dst);
            }
            MirStmt::MakeList { dst, elems } => {
                self.emit_write_scratch_arr(elems);
                self.b.i32_const(TKY_OBJ_LIST);
                self.b.i32_const(0);
                self.b.i32_const(elems.len() as i32);
                if elems.is_empty() {
                    self.b.i32_const(0);
                } else {
                    self.emit_scratch_ptr();
                }
                self.b.call(self.rt.box_new);
                self.emit_set_obj_from_stack(*dst);
            }
            MirStmt::MakeClosure {
                dst,
                fn_symbol,
                captures,
            } => {
                let tidx = self.closure_table_idx[fn_symbol];
                self.emit_write_scratch_arr(captures);
                self.b.i32_const(tidx as i32);
                self.b.i32_const(captures.len() as i32);
                if captures.is_empty() {
                    self.b.i32_const(0);
                } else {
                    self.emit_scratch_ptr();
                }
                self.b.call(self.rt.closure_new);
                self.emit_set_obj_from_stack(*dst);
            }
            MirStmt::CallDirect {
                dst,
                symbol,
                args,
                env_var,
            } => {
                let fidx = self.fn_func_idx[symbol];
                self.b.local_get(0); // ctx
                self.emit_env_ptr(env_var);
                for &a in args {
                    self.b.local_get(self.v_tag[a]);
                    self.b.local_get(self.v_val[a]);
                }
                self.emit_tmp_out_ptr();
                self.b.call(fidx);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(*dst));
            }
            MirStmt::CallClosure {
                dst,
                closure,
                args,
                env_var,
            } => {
                self.emit_write_scratch_arr(args);
                self.b.local_get(0); // ctx
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[*closure]);
                self.b.local_get(self.v_val[*closure]);
                self.b.i32_const(args.len() as i32);
                if args.is_empty() {
                    self.b.i32_const(0);
                } else {
                    self.emit_scratch_ptr();
                }
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.closure_call);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(*dst));
            }
            MirStmt::CallBuiltin {
                dst,
                builtin,
                args,
                env_var,
            } => self.emit_builtin(*dst, *builtin, args, env_var),
            MirStmt::CallForeign { .. } | MirStmt::CallForeignTs { .. } => {
                self.b.unreachable();
            }
            MirStmt::CapGetOp {
                dst,
                cap_slot,
                op_idx,
                env_var,
            } => {
                self.emit_env_ptr(env_var);
                self.b.i32_const(*cap_slot as i32);
                self.b.i32_const(*op_idx as i32);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.env_get_cap_op);
                self.emit_move_tmp_out_to_local(*dst);
            }
            MirStmt::MakeLayerSingle {
                dst,
                cap_slot,
                vtable,
            } => {
                self.b.i32_const(*cap_slot as i32);
                self.b.local_get(self.v_tag[*vtable]);
                self.b.local_get(self.v_val[*vtable]);
                self.b.call(self.rt.layer_single);
                self.emit_set_obj_from_stack(*dst);
            }
            MirStmt::MakeLayerEffect {
                dst,
                cap_slot,
                build_fn,
            } => {
                self.b.i32_const(*cap_slot as i32);
                self.b.local_get(self.v_tag[*build_fn]);
                self.b.local_get(self.v_val[*build_fn]);
                self.b.call(self.rt.layer_effect);
                self.emit_set_obj_from_stack(*dst);
            }
            MirStmt::MakeLayerScoped {
                dst,
                cap_slot,
                acquire_fn,
                release_fn,
                make_fn,
            } => {
                self.b.i32_const(*cap_slot as i32);
                self.b.local_get(self.v_tag[*acquire_fn]);
                self.b.local_get(self.v_val[*acquire_fn]);
                self.b.local_get(self.v_tag[*release_fn]);
                self.b.local_get(self.v_val[*release_fn]);
                self.b.local_get(self.v_tag[*make_fn]);
                self.b.local_get(self.v_val[*make_fn]);
                self.b.call(self.rt.layer_scoped);
                self.emit_set_obj_from_stack(*dst);
            }
            MirStmt::LayerMerge { dst, base, other } => {
                self.b.local_get(self.v_tag[*base]);
                self.b.local_get(self.v_val[*base]);
                self.b.local_get(self.v_tag[*other]);
                self.b.local_get(self.v_val[*other]);
                self.b.call(self.rt.layer_merge);
                self.emit_set_obj_from_stack(*dst);
            }
            MirStmt::WithLayerEnv {
                env_name,
                parent_env,
                layer,
                body,
            } => {
                let dst_off = self.frame.env_offsets[env_name];
                self.b.local_get(self.frame_ptr);
                self.b.i32_const(dst_off as i32);
                self.b.i32_add();
                self.emit_env_ptr(parent_env);
                self.b.local_get(self.v_tag[*layer]);
                self.b.local_get(self.v_val[*layer]);
                self.b.call(self.rt.env_apply_layer);
                for s in body {
                    self.emit_stmt(s);
                }
            }
            MirStmt::Raise { err } => {
                if let Some(&(catch_depth, err_local)) = self.catch_stack.last() {
                    self.emit_retain_local_into(err_local, *err);
                    self.b.br_to(catch_depth);
                } else {
                    self.b.local_get(self.v_tag[*err]);
                    self.b.local_get(self.v_val[*err]);
                    self.b.call(self.rt.retain);
                    self.b.local_get(self.out_ptr_param);
                    self.b.local_get(self.v_tag[*err]);
                    self.b.i32_store(2, 0);
                    self.b.local_get(self.out_ptr_param);
                    self.b.local_get(self.v_val[*err]);
                    self.b.i64_store(3, 8);
                    self.b.i32_const(TKY_DONE_ERR);
                    self.b.local_set(self.st_local);
                    self.b.br_to(self.cleanup_depth);
                }
            }
            MirStmt::If {
                cond,
                then_body,
                else_body,
                dst,
                then_val,
                else_val,
            } => {
                self.b.local_get(self.v_val[*cond]);
                self.b.i32_wrap_i64();
                self.b.if_(BlockType::Empty);
                for s in then_body {
                    self.emit_stmt(s);
                }
                self.emit_retain_local_into(*dst, *then_val);
                self.b.else_();
                for s in else_body {
                    self.emit_stmt(s);
                }
                self.emit_retain_local_into(*dst, *else_val);
                self.b.end();
            }
            MirStmt::Catch {
                try_body,
                try_val,
                err_local,
                arms,
                dst,
            } => {
                let catch_done = self.b.block(BlockType::Empty);
                let catch_handler = self.b.block(BlockType::Empty);
                self.catch_stack.push((catch_handler, *err_local));
                for s in try_body {
                    self.emit_stmt(s);
                }
                self.catch_stack.pop();
                self.emit_retain_local_into(*dst, *try_val);
                self.b.br_to(catch_done);
                self.b.end(); // end $catch_handler

                // Compute error tag into tmp_i32
                self.b.local_get(self.v_tag[*err_local]);
                self.b.local_get(self.v_val[*err_local]);
                self.b.call(self.rt.box_tag);
                self.b.local_set(self.tmp_i32);

                for arm in arms {
                    match arm.error_tag {
                        Some(tag) => {
                            self.b.local_get(self.tmp_i32);
                            self.b.i32_const(tag as i32);
                            self.b.i32_eq();
                            self.b.if_(BlockType::Empty);
                        }
                        None => {
                            self.b.i32_const(1);
                            self.b.if_(BlockType::Empty);
                        }
                    }
                    if let Some(eb) = arm.err_bind {
                        self.emit_retain_local_into(eb, *err_local);
                    }
                    for &(fidx, bl) in &arm.field_binds {
                        self.b.local_get(self.v_tag[*err_local]);
                        self.b.local_get(self.v_val[*err_local]);
                        self.b.i32_const(fidx as i32);
                        self.emit_tmp_out_ptr();
                        self.b.call(self.rt.box_get);
                        self.emit_move_tmp_out_to_local(bl);
                    }
                    for s in &arm.body {
                        self.emit_stmt(s);
                    }
                    self.emit_retain_local_into(*dst, arm.result_val);
                    self.b.br_to(catch_done);
                    self.b.end();
                }

                // Unmatched error: re-raise to outer catch or cleanup
                if let Some(&(outer_handler, outer_err)) = self.catch_stack.last() {
                    self.emit_retain_local_into(outer_err, *err_local);
                    self.b.br_to(outer_handler);
                } else {
                    self.b.local_get(self.v_tag[*err_local]);
                    self.b.local_get(self.v_val[*err_local]);
                    self.b.call(self.rt.retain);
                    self.b.local_get(self.out_ptr_param);
                    self.b.local_get(self.v_tag[*err_local]);
                    self.b.i32_store(2, 0);
                    self.b.local_get(self.out_ptr_param);
                    self.b.local_get(self.v_val[*err_local]);
                    self.b.i64_store(3, 8);
                    self.b.i32_const(TKY_DONE_ERR);
                    self.b.local_set(self.st_local);
                    self.b.br_to(self.cleanup_depth);
                }

                self.b.end(); // end $catch_done
            }
            MirStmt::Match {
                scrutinee,
                arms,
                dst,
            } => {
                let match_done = self.b.block(BlockType::Empty);
                for arm in arms {
                    match &arm.cond {
                        MirPatCond::Always => {
                            self.b.i32_const(1);
                        }
                        MirPatCond::IntEq(v) => {
                            self.b.local_get(self.v_val[*scrutinee]);
                            self.b.i64_const(*v);
                            self.b.i64_eq();
                        }
                        MirPatCond::BoolEq(bv) => {
                            self.b.local_get(self.v_val[*scrutinee]);
                            self.b.i64_const(if *bv { 1 } else { 0 });
                            self.b.i64_eq();
                        }
                        MirPatCond::StrEq(s) => {
                            let (ptr, len) = self.interner.get(s);
                            self.b.i32_const(ptr as i32);
                            self.b.i32_const(len as i32);
                            self.b.call(self.rt.str_new);
                            self.b.local_set(self.tmp_i32);

                            self.b.local_get(self.v_tag[*scrutinee]);
                            self.b.local_get(self.v_val[*scrutinee]);
                            self.b.i32_const(TKY_TAG_OBJ);
                            self.b.local_get(self.tmp_i32);
                            self.b.i64_extend_i32_u();
                            self.b.call(self.rt.val_eq);
                            // Release temporary literal string
                            self.b.i32_const(TKY_TAG_OBJ);
                            self.b.local_get(self.tmp_i32);
                            self.b.i64_extend_i32_u();
                            self.b.call(self.rt.release);
                        }
                        MirPatCond::TagEq(t) => {
                            self.b.local_get(self.v_tag[*scrutinee]);
                            self.b.local_get(self.v_val[*scrutinee]);
                            self.b.call(self.rt.box_tag);
                            self.b.i32_const(*t as i32);
                            self.b.i32_eq();
                        }
                    }

                    self.b.if_(BlockType::Empty);
                    for (path, bl) in &arm.binds {
                        if path.is_empty() {
                            self.emit_retain_local_into(*bl, *scrutinee);
                        } else if path.len() == 1 {
                            self.b.local_get(self.v_tag[*scrutinee]);
                            self.b.local_get(self.v_val[*scrutinee]);
                            self.b.i32_const(path[0] as i32);
                            self.emit_tmp_out_ptr();
                            self.b.call(self.rt.box_get);
                            self.emit_move_tmp_out_to_local(*bl);
                        } else {
                            // Multi-hop path through nested boxes
                            self.b.local_get(self.v_tag[*scrutinee]);
                            self.b.local_tee(self.cur_t);
                            self.b.local_get(self.v_val[*scrutinee]);
                            self.b.local_tee(self.cur_v);
                            self.b.call(self.rt.retain);
                            for &idx in path {
                                self.b.local_get(self.cur_t);
                                self.b.local_get(self.cur_v);
                                self.b.i32_const(idx as i32);
                                self.emit_tmp_out_ptr();
                                self.b.call(self.rt.box_get);
                                self.b.local_get(self.cur_t);
                                self.b.local_get(self.cur_v);
                                self.b.call(self.rt.release);
                                self.b.local_get(self.frame_ptr);
                                self.b.i32_load(2, self.frame.tmp_out_off);
                                self.b.local_set(self.cur_t);
                                self.b.local_get(self.frame_ptr);
                                self.b.i64_load(3, self.frame.tmp_out_off + 8);
                                self.b.local_set(self.cur_v);
                            }
                            self.b.local_get(self.cur_t);
                            self.b.local_set(self.nv_tag);
                            self.b.local_get(self.cur_v);
                            self.b.local_set(self.nv_val);
                            self.emit_commit_nv(*bl);
                        }
                    }
                    for s in &arm.body {
                        self.emit_stmt(s);
                    }
                    self.emit_retain_local_into(*dst, arm.result_val);
                    self.b.br_to(match_done);
                    self.b.end();
                }
                self.b.end(); // end $match_done
            }
        }
    }

    fn emit_push_str_ptr_len(&mut self, local: LocalId) {
        self.b.i32_const(0);
        self.b.local_set(self.cur_t);
        self.b.i32_const(0);
        self.b.local_set(self.tmp_i32);
        self.b.local_get(self.v_tag[local]);
        self.b.i32_const(TKY_TAG_OBJ);
        self.b.i32_eq();
        self.b.if_(BlockType::Empty);
        self.b.local_get(self.v_val[local]);
        self.b.i32_wrap_i64();
        self.b.local_tee(self.tmp_i32);
        self.b.i32_const(0);
        self.b.i32_ne();
        self.b.if_(BlockType::Empty);
        self.b.local_get(self.tmp_i32);
        self.b.i32_const(20);
        self.b.i32_add();
        self.b.local_set(self.cur_t);
        self.b.local_get(self.tmp_i32);
        self.b.i32_load(2, 16);
        self.b.local_set(self.tmp_i32);
        self.b.end();
        self.b.end();
        self.b.local_get(self.cur_t);
        self.b.local_get(self.tmp_i32);
    }

    fn emit_builtin(
        &mut self,
        dst: LocalId,
        builtin: BuiltinOp,
        args: &[LocalId],
        env_var: &Option<String>,
    ) {
        match builtin {
            BuiltinOp::IoPrintln => {
                // If args[0] is a String obj: ptr = obj + 20, len = i32.load(obj + 16)
                self.b.local_get(self.v_tag[args[0]]);
                self.b.i32_const(TKY_TAG_OBJ);
                self.b.i32_eq();
                self.b.if_(BlockType::Empty);
                self.b.local_get(self.v_val[args[0]]);
                self.b.i32_wrap_i64();
                self.b.local_tee(self.tmp_i32);
                self.b.i32_const(20);
                self.b.i32_add();
                self.b.local_get(self.tmp_i32);
                self.b.i32_load(2, 16);
                self.b.call(self.rt.host_io_println);
                self.b.else_();
                self.b.i32_const(0);
                self.b.i32_const(0);
                self.b.call(self.rt.host_io_println);
                self.b.end();
                self.emit_set_unit(dst);
            }
            BuiltinOp::IoPrint => {
                self.emit_push_str_ptr_len(args[0]);
                self.b.call(self.rt.host_io_print.unwrap());
                self.emit_set_unit(dst);
            }
            BuiltinOp::IoEprintln => {
                self.emit_push_str_ptr_len(args[0]);
                self.b.call(self.rt.host_io_eprintln.unwrap());
                self.emit_set_unit(dst);
            }
            BuiltinOp::IoReadLine => {
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_io_read_line.unwrap());
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::IoReadBytes => {
                self.b.local_get(self.v_val[args[0]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_io_read_bytes.unwrap());
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::ClockSleepMs => {
                // Check cancelled before sleeping
                self.b.local_get(0);
                self.b.i32_load(2, 4);
                self.b.i32_const(0);
                self.b.i32_ne();
                self.b.if_(BlockType::Empty);
                self.b.i32_const(TKY_DONE_CANCELLED);
                self.b.local_set(self.st_local);
                self.b.br_to(self.cleanup_depth);
                self.b.end();

                self.b.local_get(0); // ctx
                self.b.local_get(self.v_val[args[0]]); // ms: i64
                self.b.call(self.rt.host_clock_sleep_ms);

                // Re-check cancelled after resume!
                self.b.local_get(0);
                self.b.i32_load(2, 4);
                self.b.i32_const(0);
                self.b.i32_ne();
                self.b.if_(BlockType::Empty);
                self.b.i32_const(TKY_DONE_CANCELLED);
                self.b.local_set(self.st_local);
                self.b.br_to(self.cleanup_depth);
                self.b.end();
                self.emit_set_unit(dst);
            }
            BuiltinOp::ClockNowMs => {
                self.b.call(self.rt.host_clock_now_ms);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::FiberYieldNow => {
                self.b.local_get(0);
                self.b.call(self.rt.host_safepoint_yield);
                self.b.local_get(0);
                self.b.i32_load(2, 4);
                self.b.i32_const(0);
                self.b.i32_ne();
                self.b.if_(BlockType::Empty);
                self.b.i32_const(TKY_DONE_CANCELLED);
                self.b.local_set(self.st_local);
                self.b.br_to(self.cleanup_depth);
                self.b.end();
                self.emit_set_unit(dst);
            }
            BuiltinOp::FiberWorkerId => {
                self.b.local_get(0);
                self.b.i32_load(2, 8);
                self.b.i64_extend_i32_s();
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::FiberFork => {
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_fiber_fork);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::FiberJoin => {
                self.b.local_get(0);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_fiber_join);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::FiberZip => {
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_fiber_zip);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::FiberAll => {
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_fiber_all);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::ScopeAcquireRelease => {
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.local_get(self.v_tag[args[2]]);
                self.b.local_get(self.v_val[args[2]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.scope_acquire_release);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::SlabFromList => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.slab_from_list);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::SlabLen => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.slab_len);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::SlabGet => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.slab_get);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::IntToString => {
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.int_to_string);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::StrConcat => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.str_concat);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::StrLen => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.str_len);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::StrByteAt => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.str_byte_at);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::StrSlice => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.local_get(self.v_val[args[2]]);
                self.b.call(self.rt.str_slice);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::StrFromByte => {
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.str_from_byte);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::StrParseInt => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.str_parse_int);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::StrContains => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.str_contains);
                self.emit_set_bool_from_stack(dst);
            }
            BuiltinOp::StrStartsWith => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.str_starts_with);
                self.emit_set_bool_from_stack(dst);
            }
            BuiltinOp::StrEndsWith => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.str_ends_with);
                self.emit_set_bool_from_stack(dst);
            }
            BuiltinOp::StrTrim => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.str_trim);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::StrSplit => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.str_split);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::BufNew => {
                self.b.call(self.rt.buf_new);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::BufPushStr => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.buf_push_str);
                self.emit_set_unit(dst);
            }
            BuiltinOp::BufPushByte => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.buf_push_byte);
                self.emit_set_unit(dst);
            }
            BuiltinOp::BufLen => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.buf_len);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::BufToString => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.buf_to_string);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::VecNew => {
                self.b.call(self.rt.vec_new);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::VecPush => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.vec_push);
                self.emit_set_unit(dst);
            }
            BuiltinOp::VecGet => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_val[args[1]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.vec_get);
                self.emit_move_tmp_out_to_local(dst);
            }
            BuiltinOp::VecSet => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.local_get(self.v_tag[args[2]]);
                self.b.local_get(self.v_val[args[2]]);
                self.b.call(self.rt.vec_set);
                self.emit_set_unit(dst);
            }
            BuiltinOp::VecLen => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.vec_len);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::VecToList => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.vec_to_list);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::MapNew => {
                self.b.call(self.rt.map_new);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::MapSet => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.local_get(self.v_tag[args[2]]);
                self.b.local_get(self.v_val[args[2]]);
                self.b.call(self.rt.map_set);
                self.emit_set_unit(dst);
            }
            BuiltinOp::MapGetOr => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.local_get(self.v_tag[args[2]]);
                self.b.local_get(self.v_val[args[2]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.map_get_or);
                self.emit_move_tmp_out_to_local(dst);
            }
            BuiltinOp::MapHas => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.map_has);
                self.emit_set_bool_from_stack(dst);
            }
            BuiltinOp::MapRemove => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.map_remove);
                self.emit_set_unit(dst);
            }
            BuiltinOp::MapKeys => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.map_keys);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::FsReadFile => {
                self.emit_push_str_ptr_len(args[0]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_fs_read_file.unwrap());
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::FsWriteFile => {
                self.emit_push_str_ptr_len(args[0]);
                self.emit_push_str_ptr_len(args[1]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_fs_write_file.unwrap());
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::FsWriteBuf => {
                self.emit_push_str_ptr_len(args[0]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.i32_wrap_i64();
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_fs_write_buf.unwrap());
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::FsListDir => {
                self.emit_push_str_ptr_len(args[0]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_fs_list_dir.unwrap());
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::FsIsDir => {
                self.emit_push_str_ptr_len(args[0]);
                self.b.call(self.rt.host_fs_is_dir.unwrap());
                self.emit_set_bool_from_stack(dst);
            }
            BuiltinOp::FsExists => {
                self.emit_push_str_ptr_len(args[0]);
                self.b.call(self.rt.host_fs_exists.unwrap());
                self.emit_set_bool_from_stack(dst);
            }
            BuiltinOp::FsMkdirAll => {
                self.emit_push_str_ptr_len(args[0]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_fs_mkdir_all.unwrap());
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::EnvArgs => {
                self.b.call(self.rt.host_env_args.unwrap());
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::EnvGetOr => {
                self.emit_push_str_ptr_len(args[0]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_env_get_or.unwrap());
                self.emit_move_tmp_out_to_local(dst);
            }
            BuiltinOp::ProcRun => {
                self.emit_push_str_ptr_len(args[0]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.i32_wrap_i64();
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_proc_run.unwrap());
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::ProcCapture => {
                self.emit_push_str_ptr_len(args[0]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.i32_wrap_i64();
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.host_proc_capture.unwrap());
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::ListLen => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.box_len);
                self.b.i64_extend_i32_u();
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::ListGet => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.i32_wrap_i64();
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.box_get);
                self.emit_move_tmp_out_to_local(dst);
            }
            BuiltinOp::ListMap => {
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.list_map);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::ListFold => {
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.local_get(self.v_tag[args[2]]);
                self.b.local_get(self.v_val[args[2]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.list_fold);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::TestAssertEq => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.test_assert_eq);
                self.emit_set_unit(dst);
            }
            BuiltinOp::TestAssertTrue => {
                self.b.local_get(self.v_val[args[0]]);
                self.b.i32_wrap_i64();
                self.b.call(self.rt.test_assert_true);
                self.emit_set_unit(dst);
            }
            BuiltinOp::RtLiveAllocations => {
                self.b.call(self.rt.live_allocations);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::RefNew => {
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.ref_new);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::RefGet => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.ref_get);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::RefSet => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.ref_set);
                self.emit_set_unit(dst);
            }
            BuiltinOp::RefInc => {
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.ref_inc);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::FiberRace => {
                let host_fn = self
                    .rt
                    .host_fiber_race
                    .expect("uses_fiber_race feature detected");
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.emit_tmp_out_ptr();
                self.b.call(host_fn);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::ClockTimeout => {
                let host_fn = self
                    .rt
                    .host_clock_timeout
                    .expect("uses_clock_timeout feature detected");
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.emit_tmp_out_ptr();
                self.b.call(host_fn);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::ScopeEnsuring => {
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.scope_ensuring);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::ScopeOnInterrupt => {
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.scope_on_interrupt);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::LayerProvide => {
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.layer_provide);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::ScheduleRecurs => {
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.schedule_recurs);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::ScheduleSpaced => {
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.schedule_spaced);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::ScheduleExponential => {
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(self.rt.schedule_exponential);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::ScheduleMaxRetries => {
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(self.rt.schedule_max_retries);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::ScheduleRetry => {
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.emit_tmp_out_ptr();
                self.b.call(self.rt.schedule_retry);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::DeferredMake => {
                let make_fn = self.rt.host_deferred_make.expect("uses_sync");
                let wrap_fn = self.rt.make_sync_handle.expect("uses_sync");
                self.b.i32_const(TKY_OBJ_DEFERRED);
                self.b.call(make_fn);
                self.b.call(wrap_fn);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::DeferredSucceed => {
                let host_fn = self.rt.host_deferred_succeed.expect("uses_sync");
                self.b.local_get(self.v_val[args[0]]);
                self.b.i32_wrap_i64();
                self.b.i32_load(2, 16);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(host_fn);
                self.emit_set_bool_from_stack(dst);
            }
            BuiltinOp::DeferredAwait => {
                let host_fn = self.rt.host_deferred_await.expect("uses_sync");
                self.b.local_get(0);
                self.b.local_get(self.v_val[args[0]]);
                self.b.i32_wrap_i64();
                self.b.i32_load(2, 16);
                self.emit_tmp_out_ptr();
                self.b.call(host_fn);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::QueueBounded => {
                let make_fn = self.rt.host_queue_bounded.expect("uses_sync");
                let wrap_fn = self.rt.make_sync_handle.expect("uses_sync");
                self.b.i32_const(TKY_OBJ_QUEUE);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(make_fn);
                self.b.call(wrap_fn);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::QueueUnbounded => {
                let make_fn = self.rt.host_queue_unbounded.expect("uses_sync");
                let wrap_fn = self.rt.make_sync_handle.expect("uses_sync");
                self.b.i32_const(TKY_OBJ_QUEUE);
                self.b.call(make_fn);
                self.b.call(wrap_fn);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::QueueOffer => {
                let host_fn = self.rt.host_queue_offer.expect("uses_sync");
                self.b.local_get(0);
                self.b.local_get(self.v_val[args[0]]);
                self.b.i32_wrap_i64();
                self.b.i32_load(2, 16);
                self.b.local_get(self.v_tag[args[1]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.call(host_fn);
                self.b.local_set(self.st_local);
                self.emit_check_status(None);
                self.emit_set_unit(dst);
            }
            BuiltinOp::QueueTake => {
                let host_fn = self.rt.host_queue_take.expect("uses_sync");
                self.b.local_get(0);
                self.b.local_get(self.v_val[args[0]]);
                self.b.i32_wrap_i64();
                self.b.i32_load(2, 16);
                self.emit_tmp_out_ptr();
                self.b.call(host_fn);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
            BuiltinOp::QueueSize => {
                let host_fn = self.rt.host_queue_size.expect("uses_sync");
                self.b.local_get(self.v_val[args[0]]);
                self.b.i32_wrap_i64();
                self.b.i32_load(2, 16);
                self.b.call(host_fn);
                self.emit_set_int_from_stack(dst);
            }
            BuiltinOp::SemaphoreMake => {
                let make_fn = self.rt.host_semaphore_make.expect("uses_sync");
                let wrap_fn = self.rt.make_sync_handle.expect("uses_sync");
                self.b.i32_const(TKY_OBJ_SEMAPHORE);
                self.b.local_get(self.v_val[args[0]]);
                self.b.call(make_fn);
                self.b.call(wrap_fn);
                self.emit_set_obj_from_stack(dst);
            }
            BuiltinOp::SemaphoreWithPermits => {
                let fn_idx = self.rt.semaphore_with_permits.expect("uses_sync");
                self.b.local_get(0);
                self.emit_env_ptr(env_var);
                self.b.local_get(self.v_tag[args[0]]);
                self.b.local_get(self.v_val[args[0]]);
                self.b.local_get(self.v_val[args[1]]);
                self.b.local_get(self.v_tag[args[2]]);
                self.b.local_get(self.v_val[args[2]]);
                self.emit_tmp_out_ptr();
                self.b.call(fn_idx);
                self.b.local_set(self.st_local);
                self.emit_check_status(Some(dst));
            }
        }
    }
}
