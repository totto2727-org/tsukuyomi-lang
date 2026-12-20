//! In-Wasm linear memory implementations for self-hosting stdlib:
//! `@str`, `@buf`, `@vec`, and `@map` (all Perceus RC leak-free).

use crate::runtime::{
    RuntimeIdx, TKY_OBJ_BUF, TKY_OBJ_LIST, TKY_OBJ_MAP, TKY_OBJ_VEC, TKY_TAG_OBJ, TKY_TAG_UNIT,
};
use crate::wasm_enc::{BlockType, FuncBody, ValType, WasmModule};
use tky_mir::{BuiltinOp, MirProgram, MirStmt};

#[derive(Debug, Clone, Copy, Default)]
pub struct WasmStdlibFeatures {
    pub uses_stdio: bool,
    pub uses_fs: bool,
    pub uses_env: bool,
    pub uses_proc: bool,
    pub uses_fiber_race: bool,
    pub uses_clock_timeout: bool,
    pub uses_sync: bool,
}

fn scan_stmts_features(stmts: &[MirStmt], f: &mut WasmStdlibFeatures) {
    for s in stmts {
        match s {
            MirStmt::CallBuiltin { builtin, .. } => match builtin {
                BuiltinOp::IoPrint
                | BuiltinOp::IoEprintln
                | BuiltinOp::IoReadLine
                | BuiltinOp::IoReadBytes => f.uses_stdio = true,
                BuiltinOp::FsReadFile
                | BuiltinOp::FsWriteFile
                | BuiltinOp::FsWriteBuf
                | BuiltinOp::FsListDir
                | BuiltinOp::FsIsDir
                | BuiltinOp::FsExists
                | BuiltinOp::FsMkdirAll => f.uses_fs = true,
                BuiltinOp::EnvArgs | BuiltinOp::EnvGetOr => f.uses_env = true,
                BuiltinOp::ProcRun | BuiltinOp::ProcCapture => f.uses_proc = true,
                BuiltinOp::FiberRace => f.uses_fiber_race = true,
                BuiltinOp::ClockTimeout => f.uses_clock_timeout = true,
                BuiltinOp::DeferredMake
                | BuiltinOp::DeferredSucceed
                | BuiltinOp::DeferredAwait
                | BuiltinOp::QueueBounded
                | BuiltinOp::QueueUnbounded
                | BuiltinOp::QueueOffer
                | BuiltinOp::QueueTake
                | BuiltinOp::QueueSize
                | BuiltinOp::SemaphoreMake
                | BuiltinOp::SemaphoreWithPermits => f.uses_sync = true,
                _ => {}
            },
            MirStmt::WithLayerEnv { body, .. } => scan_stmts_features(body, f),
            MirStmt::If {
                then_body,
                else_body,
                ..
            } => {
                scan_stmts_features(then_body, f);
                scan_stmts_features(else_body, f);
            }
            MirStmt::Catch { try_body, arms, .. } => {
                scan_stmts_features(try_body, f);
                for a in arms {
                    scan_stmts_features(&a.body, f);
                }
            }
            MirStmt::Match { arms, .. } => {
                for a in arms {
                    scan_stmts_features(&a.body, f);
                }
            }
            _ => {}
        }
    }
}

pub fn detect_stdlib_features(program: &MirProgram) -> WasmStdlibFeatures {
    let mut f = WasmStdlibFeatures::default();
    for func in &program.functions {
        scan_stmts_features(&func.body, &mut f);
    }
    for clos in &program.closures {
        scan_stmts_features(&clos.body, &mut f);
    }
    f
}

impl RuntimeIdx {
    pub fn emit_stdlib_all(&self, m: &mut WasmModule) {
        self.emit_str_len(m);
        self.emit_str_byte_at(m);
        self.emit_str_slice(m);
        self.emit_str_from_byte(m);
        self.emit_str_parse_int(m);
        self.emit_str_contains(m);
        self.emit_str_starts_with(m);
        self.emit_str_ends_with(m);
        self.emit_str_trim(m);
        self.emit_str_split(m);
        self.emit_buf_new(m);
        self.emit_buf_reserve(m);
        self.emit_buf_push_str(m);
        self.emit_buf_push_byte(m);
        self.emit_buf_len(m);
        self.emit_buf_to_string(m);
        self.emit_vec_new(m);
        self.emit_vec_push(m);
        self.emit_vec_get(m);
        self.emit_vec_set(m);
        self.emit_vec_len(m);
        self.emit_vec_to_list(m);
        self.emit_str_hash(m);
        self.emit_str_cmp(m);
        self.emit_map_new(m);
        self.emit_map_rehash(m);
        self.emit_map_set(m);
        self.emit_map_get_or(m);
        self.emit_map_has(m);
        self.emit_map_remove(m);
        self.emit_map_keys(m);
    }

    // ---- str_len(tag: i32, val: i64) -> i64 ----
    fn emit_str_len(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let ptr = b.add_local(ValType::I32);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(ptr);
        b.i32_load(2, 16);
        b.i64_extend_i32_u();
        b.return_();
        b.end();
        b.end();
        b.i64_const(0);
        m.define_func_body(self.str_len, b);
    }

    // ---- str_byte_at(tag: i32, val: i64, idx: i64) -> i64 ----
    fn emit_str_byte_at(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(3);
        let ptr = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I64);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i64_const(-1);
        b.return_();
        b.end();

        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i64_const(-1);
        b.return_();
        b.end();

        b.local_get(ptr);
        b.i32_load(2, 16);
        b.i64_extend_i32_u();
        b.local_set(len);

        b.local_get(2);
        b.i64_const(0);
        b.i64_lt_s();
        b.local_get(2);
        b.local_get(len);
        b.i64_ge_s();
        b.i32_or();
        b.if_(BlockType::Empty);
        b.i64_const(-1);
        b.return_();
        b.end();

        b.local_get(ptr);
        b.i32_const(20);
        b.i32_add();
        b.local_get(2);
        b.i32_wrap_i64();
        b.i32_add();
        b.i32_load8_u(0);
        b.i64_extend_i32_u();
        m.define_func_body(self.str_byte_at, b);
    }

    // ---- str_slice(tag: i32, val: i64, start: i64, end: i64) -> i32 ----
    fn emit_str_slice(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let ptr = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I64);
        let s = b.add_local(ValType::I64);
        let e = b.add_local(ValType::I64);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.i32_const(0);
        b.call(self.str_new);
        b.return_();
        b.end();

        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.i32_const(0);
        b.call(self.str_new);
        b.return_();
        b.end();

        b.local_get(ptr);
        b.i32_load(2, 16);
        b.i64_extend_i32_u();
        b.local_set(len);

        b.local_get(2);
        b.local_set(s);
        b.local_get(3);
        b.local_set(e);

        b.local_get(s);
        b.i64_const(0);
        b.i64_lt_s();
        b.if_(BlockType::Empty);
        b.i64_const(0);
        b.local_set(s);
        b.end();

        b.local_get(e);
        b.i64_const(0);
        b.i64_lt_s();
        b.if_(BlockType::Empty);
        b.i64_const(0);
        b.local_set(e);
        b.end();

        b.local_get(s);
        b.local_get(len);
        b.i64_gt_s();
        b.if_(BlockType::Empty);
        b.local_get(len);
        b.local_set(s);
        b.end();

        b.local_get(e);
        b.local_get(len);
        b.i64_gt_s();
        b.if_(BlockType::Empty);
        b.local_get(len);
        b.local_set(e);
        b.end();

        b.local_get(s);
        b.local_get(e);
        b.i64_ge_s();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.i32_const(0);
        b.call(self.str_new);
        b.return_();
        b.end();

        b.local_get(ptr);
        b.i32_const(20);
        b.i32_add();
        b.local_get(s);
        b.i32_wrap_i64();
        b.i32_add();
        b.local_get(e);
        b.local_get(s);
        b.i64_sub();
        b.i32_wrap_i64();
        b.call(self.str_new);
        m.define_func_body(self.str_slice, b);
    }

    // ---- str_from_byte(byte: i64) -> i32 ----
    fn emit_str_from_byte(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let obj = b.add_local(ValType::I32);
        b.i32_const(0);
        b.i32_const(1);
        b.call(self.str_new);
        b.local_tee(obj);
        b.local_get(0);
        b.i32_wrap_i64();
        b.i32_store8(20);
        b.local_get(obj);
        m.define_func_body(self.str_from_byte, b);
    }

    // ---- str_parse_int(tag: i32, val: i64) -> i64 ----
    fn emit_str_parse_int(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let ptr = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let neg = b.add_local(ValType::I32);
        let acc = b.add_local(ValType::I64);
        let ch = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i64_const(0);
        b.return_();
        b.end();

        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i64_const(0);
        b.return_();
        b.end();

        b.local_get(ptr);
        b.i32_load(2, 16);
        b.local_set(len);

        // Skip leading whitespace
        let ws_done = b.block(BlockType::Empty);
        let ws_lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(len);
        b.i32_ge_u();
        b.br_if_to(ws_done);
        b.local_get(ptr);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.local_set(ch);
        b.local_get(ch);
        b.i32_const(32);
        b.i32_eq();
        b.local_get(ch);
        b.i32_const(9);
        b.i32_eq();
        b.i32_or();
        b.local_get(ch);
        b.i32_const(10);
        b.i32_eq();
        b.i32_or();
        b.local_get(ch);
        b.i32_const(13);
        b.i32_eq();
        b.i32_or();
        b.i32_eqz();
        b.br_if_to(ws_done);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(ws_lp);
        b.end();
        b.end();

        // Optional sign
        b.local_get(i);
        b.local_get(len);
        b.i32_lt_u();
        b.if_(BlockType::Empty);
        b.local_get(ptr);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.local_set(ch);
        b.local_get(ch);
        b.i32_const(45); // '-'
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.i32_const(1);
        b.local_set(neg);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.else_();
        b.local_get(ch);
        b.i32_const(43); // '+'
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.end();
        b.end();
        b.end();

        // Digits
        let dg_done = b.block(BlockType::Empty);
        let dg_lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(len);
        b.i32_ge_u();
        b.br_if_to(dg_done);
        b.local_get(ptr);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.local_set(ch);
        b.local_get(ch);
        b.i32_const(48);
        b.i32_lt_u();
        b.local_get(ch);
        b.i32_const(57);
        b.i32_gt_u();
        b.i32_or();
        b.br_if_to(dg_done);
        b.local_get(acc);
        b.i64_const(10);
        b.i64_mul();
        b.local_get(ch);
        b.i32_const(48);
        b.i32_sub();
        b.i64_extend_i32_u();
        b.i64_add();
        b.local_set(acc);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(dg_lp);
        b.end();
        b.end();

        b.local_get(neg);
        b.if_(BlockType::Empty);
        b.i64_const(0);
        b.local_get(acc);
        b.i64_sub();
        b.return_();
        b.end();
        b.local_get(acc);
        m.define_func_body(self.str_parse_int, b);
    }

    // ---- str_contains(ht, hv, nt, nv) -> i32 ----
    fn emit_str_contains(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let hp = b.add_local(ValType::I32);
        let np = b.add_local(ValType::I32);
        let hl = b.add_local(ValType::I32);
        let nl = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let j = b.add_local(ValType::I32);
        let matched = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(hp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(hp);
        b.i32_load(2, 16);
        b.local_set(hl);
        b.end();
        b.end();

        b.local_get(2);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(3);
        b.i32_wrap_i64();
        b.local_tee(np);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(np);
        b.i32_load(2, 16);
        b.local_set(nl);
        b.end();
        b.end();

        b.local_get(nl);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(1);
        b.return_();
        b.end();

        b.local_get(nl);
        b.local_get(hl);
        b.i32_gt_u();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();

        let outer_done = b.block(BlockType::Empty);
        let outer_lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(hl);
        b.local_get(nl);
        b.i32_sub();
        b.i32_gt_u();
        b.br_if_to(outer_done);

        b.i32_const(1);
        b.local_set(matched);
        b.i32_const(0);
        b.local_set(j);
        let inner_done = b.block(BlockType::Empty);
        let inner_lp = b.loop_(BlockType::Empty);
        b.local_get(j);
        b.local_get(nl);
        b.i32_ge_u();
        b.br_if_to(inner_done);
        b.local_get(hp);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.local_get(j);
        b.i32_add();
        b.i32_load8_u(0);
        b.local_get(np);
        b.i32_const(20);
        b.i32_add();
        b.local_get(j);
        b.i32_add();
        b.i32_load8_u(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.local_set(matched);
        b.br_to(inner_done);
        b.end();
        b.local_get(j);
        b.i32_const(1);
        b.i32_add();
        b.local_set(j);
        b.br_to(inner_lp);
        b.end();
        b.end();

        b.local_get(matched);
        b.if_(BlockType::Empty);
        b.i32_const(1);
        b.return_();
        b.end();

        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(outer_lp);
        b.end();
        b.end();

        b.i32_const(0);
        m.define_func_body(self.str_contains, b);
    }

    // ---- str_starts_with(st, sv, pt, pv) -> i32 ----
    fn emit_str_starts_with(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let sp = b.add_local(ValType::I32);
        let pp = b.add_local(ValType::I32);
        let sl = b.add_local(ValType::I32);
        let pl = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(sp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(sp);
        b.i32_load(2, 16);
        b.local_set(sl);
        b.end();
        b.end();

        b.local_get(2);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(3);
        b.i32_wrap_i64();
        b.local_tee(pp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(pp);
        b.i32_load(2, 16);
        b.local_set(pl);
        b.end();
        b.end();

        b.local_get(pl);
        b.local_get(sl);
        b.i32_gt_u();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();

        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(pl);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(sp);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.local_get(pp);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        b.i32_const(1);
        m.define_func_body(self.str_starts_with, b);
    }

    // ---- str_ends_with(st, sv, suft, sufv) -> i32 ----
    fn emit_str_ends_with(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let sp = b.add_local(ValType::I32);
        let pp = b.add_local(ValType::I32);
        let sl = b.add_local(ValType::I32);
        let pl = b.add_local(ValType::I32);
        let off = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(sp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(sp);
        b.i32_load(2, 16);
        b.local_set(sl);
        b.end();
        b.end();

        b.local_get(2);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(3);
        b.i32_wrap_i64();
        b.local_tee(pp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(pp);
        b.i32_load(2, 16);
        b.local_set(pl);
        b.end();
        b.end();

        b.local_get(pl);
        b.local_get(sl);
        b.i32_gt_u();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();

        b.local_get(sl);
        b.local_get(pl);
        b.i32_sub();
        b.local_set(off);

        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(pl);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(sp);
        b.i32_const(20);
        b.i32_add();
        b.local_get(off);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.local_get(pp);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        b.i32_const(1);
        m.define_func_body(self.str_ends_with, b);
    }

    // ---- str_trim(st, sv) -> i32 ----
    fn emit_str_trim(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let ptr = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I32);
        let start = b.add_local(ValType::I32);
        let end = b.add_local(ValType::I32);
        let ch = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.i32_const(0);
        b.call(self.str_new);
        b.return_();
        b.end();

        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.i32_const(0);
        b.call(self.str_new);
        b.return_();
        b.end();

        b.local_get(ptr);
        b.i32_load(2, 16);
        b.local_tee(len);
        b.local_set(end);

        let d1 = b.block(BlockType::Empty);
        let l1 = b.loop_(BlockType::Empty);
        b.local_get(start);
        b.local_get(len);
        b.i32_ge_u();
        b.br_if_to(d1);
        b.local_get(ptr);
        b.i32_const(20);
        b.i32_add();
        b.local_get(start);
        b.i32_add();
        b.i32_load8_u(0);
        b.local_set(ch);
        b.local_get(ch);
        b.i32_const(32);
        b.i32_eq();
        b.local_get(ch);
        b.i32_const(9);
        b.i32_eq();
        b.i32_or();
        b.local_get(ch);
        b.i32_const(10);
        b.i32_eq();
        b.i32_or();
        b.local_get(ch);
        b.i32_const(13);
        b.i32_eq();
        b.i32_or();
        b.i32_eqz();
        b.br_if_to(d1);
        b.local_get(start);
        b.i32_const(1);
        b.i32_add();
        b.local_set(start);
        b.br_to(l1);
        b.end();
        b.end();

        let d2 = b.block(BlockType::Empty);
        let l2 = b.loop_(BlockType::Empty);
        b.local_get(end);
        b.local_get(start);
        b.i32_le_u();
        b.br_if_to(d2);
        b.local_get(ptr);
        b.i32_const(20);
        b.i32_add();
        b.local_get(end);
        b.i32_const(1);
        b.i32_sub();
        b.i32_add();
        b.i32_load8_u(0);
        b.local_set(ch);
        b.local_get(ch);
        b.i32_const(32);
        b.i32_eq();
        b.local_get(ch);
        b.i32_const(9);
        b.i32_eq();
        b.i32_or();
        b.local_get(ch);
        b.i32_const(10);
        b.i32_eq();
        b.i32_or();
        b.local_get(ch);
        b.i32_const(13);
        b.i32_eq();
        b.i32_or();
        b.i32_eqz();
        b.br_if_to(d2);
        b.local_get(end);
        b.i32_const(1);
        b.i32_sub();
        b.local_set(end);
        b.br_to(l2);
        b.end();
        b.end();

        b.local_get(ptr);
        b.i32_const(20);
        b.i32_add();
        b.local_get(start);
        b.i32_add();
        b.local_get(end);
        b.local_get(start);
        b.i32_sub();
        b.call(self.str_new);
        m.define_func_body(self.str_trim, b);
    }

    // ---- str_split(st, sv, sept, sepv) -> i32 (list obj ptr) ----
    fn emit_str_split(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let sp = b.add_local(ValType::I32);
        let pp = b.add_local(ValType::I32);
        let sl = b.add_local(ValType::I32);
        let pl = b.add_local(ValType::I32);
        let vec_ptr = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let start = b.add_local(ValType::I32);
        let j = b.add_local(ValType::I32);
        let matched = b.add_local(ValType::I32);
        let part = b.add_local(ValType::I32);
        let list_ptr = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(sp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(sp);
        b.i32_load(2, 16);
        b.local_set(sl);
        b.end();
        b.end();

        b.local_get(2);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(3);
        b.i32_wrap_i64();
        b.local_tee(pp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(pp);
        b.i32_load(2, 16);
        b.local_set(pl);
        b.end();
        b.end();

        b.call(self.vec_new);
        b.local_set(vec_ptr);

        b.local_get(pl);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        let ed = b.block(BlockType::Empty);
        let el = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(sl);
        b.i32_ge_u();
        b.br_if_to(ed);
        b.local_get(sp);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_const(1);
        b.call(self.str_new);
        b.local_set(part);
        b.i32_const(TKY_TAG_OBJ);
        b.local_get(vec_ptr);
        b.i64_extend_i32_u();
        b.i32_const(TKY_TAG_OBJ);
        b.local_get(part);
        b.i64_extend_i32_u();
        b.call(self.vec_push);
        b.i32_const(TKY_TAG_OBJ);
        b.local_get(part);
        b.i64_extend_i32_u();
        b.call(self.release);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(el);
        b.end();
        b.end();
        b.else_();
        let od = b.block(BlockType::Empty);
        let ol = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(pl);
        b.i32_add();
        b.local_get(sl);
        b.i32_gt_u();
        b.br_if_to(od);

        b.i32_const(1);
        b.local_set(matched);
        b.i32_const(0);
        b.local_set(j);
        let id = b.block(BlockType::Empty);
        let il = b.loop_(BlockType::Empty);
        b.local_get(j);
        b.local_get(pl);
        b.i32_ge_u();
        b.br_if_to(id);
        b.local_get(sp);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.local_get(j);
        b.i32_add();
        b.i32_load8_u(0);
        b.local_get(pp);
        b.i32_const(20);
        b.i32_add();
        b.local_get(j);
        b.i32_add();
        b.i32_load8_u(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.local_set(matched);
        b.br_to(id);
        b.end();
        b.local_get(j);
        b.i32_const(1);
        b.i32_add();
        b.local_set(j);
        b.br_to(il);
        b.end();
        b.end();

        b.local_get(matched);
        b.if_(BlockType::Empty);
        b.local_get(sp);
        b.i32_const(20);
        b.i32_add();
        b.local_get(start);
        b.i32_add();
        b.local_get(i);
        b.local_get(start);
        b.i32_sub();
        b.call(self.str_new);
        b.local_set(part);
        b.i32_const(TKY_TAG_OBJ);
        b.local_get(vec_ptr);
        b.i64_extend_i32_u();
        b.i32_const(TKY_TAG_OBJ);
        b.local_get(part);
        b.i64_extend_i32_u();
        b.call(self.vec_push);
        b.i32_const(TKY_TAG_OBJ);
        b.local_get(part);
        b.i64_extend_i32_u();
        b.call(self.release);
        b.local_get(i);
        b.local_get(pl);
        b.i32_add();
        b.local_tee(i);
        b.local_set(start);
        b.else_();
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.end();
        b.br_to(ol);
        b.end();
        b.end();

        // Final tail part
        b.local_get(sp);
        b.i32_const(20);
        b.i32_add();
        b.local_get(start);
        b.i32_add();
        b.local_get(sl);
        b.local_get(start);
        b.i32_sub();
        b.call(self.str_new);
        b.local_set(part);
        b.i32_const(TKY_TAG_OBJ);
        b.local_get(vec_ptr);
        b.i64_extend_i32_u();
        b.i32_const(TKY_TAG_OBJ);
        b.local_get(part);
        b.i64_extend_i32_u();
        b.call(self.vec_push);
        b.i32_const(TKY_TAG_OBJ);
        b.local_get(part);
        b.i64_extend_i32_u();
        b.call(self.release);
        b.end();

        b.i32_const(TKY_TAG_OBJ);
        b.local_get(vec_ptr);
        b.i64_extend_i32_u();
        b.call(self.vec_to_list);
        b.local_set(list_ptr);

        b.i32_const(TKY_TAG_OBJ);
        b.local_get(vec_ptr);
        b.i64_extend_i32_u();
        b.call(self.release);

        b.local_get(list_ptr);
        m.define_func_body(self.str_split, b);
    }

    // ---- buf_new() -> i32 ----
    // Layout: [0..16] hdr, [16] len: i32, [20] cap: i32, [24] data_ptr: i32
    fn emit_buf_new(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(0);
        let obj = b.add_local(ValType::I32);
        b.i32_const(32);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_BUF);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_tee(obj);
        b.i32_const(0);
        b.i32_store(2, 16);
        b.local_get(obj);
        b.i32_const(0);
        b.i32_store(2, 20);
        b.local_get(obj);
        b.i32_const(0);
        b.i32_store(2, 24);
        b.local_get(obj);
        m.define_func_body(self.buf_new, b);
    }

    // ---- buf_reserve(buf_ptr: i32, extra: i32) ----
    fn emit_buf_reserve(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let len = b.add_local(ValType::I32);
        let cap = b.add_local(ValType::I32);
        let need = b.add_local(ValType::I32);
        let ncap = b.add_local(ValType::I32);
        let old_data = b.add_local(ValType::I32);
        let new_data = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_load(2, 16);
        b.local_set(len);
        b.local_get(0);
        b.i32_load(2, 20);
        b.local_set(cap);
        b.local_get(len);
        b.local_get(1);
        b.i32_add();
        b.local_tee(need);
        b.local_get(cap);
        b.i32_le_u();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(cap);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(64);
        b.local_set(ncap);
        b.else_();
        b.local_get(cap);
        b.i32_const(2);
        b.i32_mul();
        b.local_set(ncap);
        b.end();

        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(ncap);
        b.local_get(need);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(ncap);
        b.i32_const(2);
        b.i32_mul();
        b.local_set(ncap);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(ncap);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(new_data);

        b.local_get(0);
        b.i32_load(2, 24);
        b.local_tee(old_data);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(len);
        b.i32_const(0);
        b.i32_gt_u();
        b.if_(BlockType::Empty);
        b.local_get(new_data);
        b.local_get(old_data);
        b.local_get(len);
        b.call(self.memcpy);
        b.end();
        b.local_get(old_data);
        b.call(self.free_raw);
        b.end();

        b.local_get(0);
        b.local_get(ncap);
        b.i32_store(2, 20);
        b.local_get(0);
        b.local_get(new_data);
        b.i32_store(2, 24);
        m.define_func_body(self.buf_reserve, b);
    }

    // ---- buf_push_str(bt, bv, st, sv) ----
    fn emit_buf_push_str(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let bp = b.add_local(ValType::I32);
        let sp = b.add_local(ValType::I32);
        let sl = b.add_local(ValType::I32);
        let bl = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.local_get(2);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.i32_or();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(bp);
        b.i32_eqz();
        b.local_get(3);
        b.i32_wrap_i64();
        b.local_tee(sp);
        b.i32_eqz();
        b.i32_or();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(sp);
        b.i32_load(2, 16);
        b.local_tee(sl);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(bp);
        b.local_get(sl);
        b.call(self.buf_reserve);

        b.local_get(bp);
        b.i32_load(2, 16);
        b.local_set(bl);

        b.local_get(bp);
        b.i32_load(2, 24);
        b.local_get(bl);
        b.i32_add();
        b.local_get(sp);
        b.i32_const(20);
        b.i32_add();
        b.local_get(sl);
        b.call(self.memcpy);

        b.local_get(bp);
        b.local_get(bl);
        b.local_get(sl);
        b.i32_add();
        b.i32_store(2, 16);
        m.define_func_body(self.buf_push_str, b);
    }

    // ---- buf_push_byte(bt, bv, byte: i64) ----
    fn emit_buf_push_byte(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(3);
        let bp = b.add_local(ValType::I32);
        let bl = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(bp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(bp);
        b.i32_const(1);
        b.call(self.buf_reserve);

        b.local_get(bp);
        b.i32_load(2, 16);
        b.local_set(bl);

        b.local_get(bp);
        b.i32_load(2, 24);
        b.local_get(bl);
        b.i32_add();
        b.local_get(2);
        b.i32_wrap_i64();
        b.i32_store8(0);

        b.local_get(bp);
        b.local_get(bl);
        b.i32_const(1);
        b.i32_add();
        b.i32_store(2, 16);
        m.define_func_body(self.buf_push_byte, b);
    }

    // ---- buf_len(bt, bv) -> i64 ----
    fn emit_buf_len(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let bp = b.add_local(ValType::I32);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(bp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(bp);
        b.i32_load(2, 16);
        b.i64_extend_i32_u();
        b.return_();
        b.end();
        b.end();
        b.i64_const(0);
        m.define_func_body(self.buf_len, b);
    }

    // ---- buf_to_string(bt, bv) -> i32 ----
    fn emit_buf_to_string(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let bp = b.add_local(ValType::I32);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(bp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(bp);
        b.i32_load(2, 24);
        b.local_get(bp);
        b.i32_load(2, 16);
        b.call(self.str_new);
        b.return_();
        b.end();
        b.end();
        b.i32_const(0);
        b.i32_const(0);
        b.call(self.str_new);
        m.define_func_body(self.buf_to_string, b);
    }

    // ---- vec_new() -> i32 ----
    // Layout: [0..16] hdr, [16] len: i32, [20] cap: i32, [24] data_ptr: i32 (elems 16B each)
    fn emit_vec_new(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(0);
        let obj = b.add_local(ValType::I32);
        b.i32_const(32);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_VEC);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_tee(obj);
        b.i32_const(0);
        b.i32_store(2, 16);
        b.local_get(obj);
        b.i32_const(0);
        b.i32_store(2, 20);
        b.local_get(obj);
        b.i32_const(0);
        b.i32_store(2, 24);
        b.local_get(obj);
        m.define_func_body(self.vec_new, b);
    }

    // ---- vec_push(vt, vv, et, ev) ----
    fn emit_vec_push(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let vp = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I32);
        let cap = b.add_local(ValType::I32);
        let ncap = b.add_local(ValType::I32);
        let old_d = b.add_local(ValType::I32);
        let new_d = b.add_local(ValType::I32);
        let slot = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(vp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(vp);
        b.i32_load(2, 16);
        b.local_set(len);
        b.local_get(vp);
        b.i32_load(2, 20);
        b.local_set(cap);

        b.local_get(len);
        b.local_get(cap);
        b.i32_ge_u();
        b.if_(BlockType::Empty);
        b.local_get(cap);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(8);
        b.local_set(ncap);
        b.else_();
        b.local_get(cap);
        b.i32_const(2);
        b.i32_mul();
        b.local_set(ncap);
        b.end();

        b.local_get(ncap);
        b.i32_const(16);
        b.i32_mul();
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(new_d);

        b.local_get(vp);
        b.i32_load(2, 24);
        b.local_tee(old_d);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(len);
        b.i32_const(0);
        b.i32_gt_u();
        b.if_(BlockType::Empty);
        b.local_get(new_d);
        b.local_get(old_d);
        b.local_get(len);
        b.i32_const(16);
        b.i32_mul();
        b.call(self.memcpy);
        b.end();
        b.local_get(old_d);
        b.call(self.free_raw);
        b.end();

        b.local_get(vp);
        b.local_get(ncap);
        b.i32_store(2, 20);
        b.local_get(vp);
        b.local_get(new_d);
        b.i32_store(2, 24);
        b.end();

        // Retain elem and store
        b.local_get(2);
        b.local_get(3);
        b.call(self.retain);

        b.local_get(vp);
        b.i32_load(2, 24);
        b.local_get(len);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(slot);
        b.local_get(2);
        b.i32_store(2, 0);
        b.local_get(slot);
        b.local_get(3);
        b.i64_store(3, 8);

        b.local_get(vp);
        b.local_get(len);
        b.i32_const(1);
        b.i32_add();
        b.i32_store(2, 16);
        m.define_func_body(self.vec_push, b);
    }

    // ---- vec_get(vt, vv, idx: i64, out_ptr: i32) ----
    fn emit_vec_get(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let vp = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I64);
        let slot = b.add_local(ValType::I32);
        let et = b.add_local(ValType::I32);
        let ev = b.add_local(ValType::I64);

        b.local_get(3);
        b.i32_const(TKY_TAG_UNIT);
        b.i32_store(2, 0);
        b.local_get(3);
        b.i64_const(0);
        b.i64_store(3, 8);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(vp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(vp);
        b.i32_load(2, 16);
        b.i64_extend_i32_u();
        b.local_set(len);

        b.local_get(2);
        b.i64_const(0);
        b.i64_lt_s();
        b.local_get(2);
        b.local_get(len);
        b.i64_ge_s();
        b.i32_or();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(vp);
        b.i32_load(2, 24);
        b.local_get(2);
        b.i32_wrap_i64();
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(slot);
        b.i32_load(2, 0);
        b.local_set(et);
        b.local_get(slot);
        b.i64_load(3, 8);
        b.local_set(ev);

        b.local_get(et);
        b.local_get(ev);
        b.call(self.retain);

        b.local_get(3);
        b.local_get(et);
        b.i32_store(2, 0);
        b.local_get(3);
        b.local_get(ev);
        b.i64_store(3, 8);
        m.define_func_body(self.vec_get, b);
    }

    // ---- vec_set(vt, vv, idx: i64, et, ev) ----
    fn emit_vec_set(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(5);
        let vp = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I64);
        let slot = b.add_local(ValType::I32);
        let ot = b.add_local(ValType::I32);
        let ov = b.add_local(ValType::I64);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(vp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(vp);
        b.i32_load(2, 16);
        b.i64_extend_i32_u();
        b.local_set(len);

        b.local_get(2);
        b.i64_const(0);
        b.i64_lt_s();
        b.local_get(2);
        b.local_get(len);
        b.i64_ge_s();
        b.i32_or();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(3);
        b.local_get(4);
        b.call(self.retain);

        b.local_get(vp);
        b.i32_load(2, 24);
        b.local_get(2);
        b.i32_wrap_i64();
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(slot);
        b.i32_load(2, 0);
        b.local_set(ot);
        b.local_get(slot);
        b.i64_load(3, 8);
        b.local_set(ov);

        b.local_get(slot);
        b.local_get(3);
        b.i32_store(2, 0);
        b.local_get(slot);
        b.local_get(4);
        b.i64_store(3, 8);

        b.local_get(ot);
        b.local_get(ov);
        b.call(self.release);
        m.define_func_body(self.vec_set, b);
    }

    // ---- vec_len(vt, vv) -> i64 ----
    fn emit_vec_len(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let vp = b.add_local(ValType::I32);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(vp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(vp);
        b.i32_load(2, 16);
        b.i64_extend_i32_u();
        b.return_();
        b.end();
        b.end();
        b.i64_const(0);
        m.define_func_body(self.vec_len, b);
    }

    // ---- vec_to_list(vt, vv) -> i32 ----
    fn emit_vec_to_list(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let vp = b.add_local(ValType::I32);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(vp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(TKY_OBJ_LIST);
        b.i32_const(0);
        b.local_get(vp);
        b.i32_load(2, 16);
        b.local_get(vp);
        b.i32_load(2, 24);
        b.call(self.box_new);
        b.return_();
        b.end();
        b.end();
        b.i32_const(TKY_OBJ_LIST);
        b.i32_const(0);
        b.i32_const(0);
        b.i32_const(0);
        b.call(self.box_new);
        m.define_func_body(self.vec_to_list, b);
    }

    // ---- str_hash(str_ptr: i32) -> i32 (FNV-1a) ----
    fn emit_str_hash(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let h = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);

        b.i32_const(2166136261u32 as i32);
        b.local_set(h);

        b.local_get(0);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.local_get(h);
        b.return_();
        b.end();

        b.local_get(0);
        b.i32_load(2, 16);
        b.local_set(len);

        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(len);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(h);
        b.local_get(0);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.i32_xor();
        b.i32_const(16777619);
        b.i32_mul();
        b.local_set(h);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(h);
        m.define_func_body(self.str_hash, b);
    }

    // ---- str_cmp(a_ptr: i32, b_ptr: i32) -> i32 (<0, 0, >0) ----
    fn emit_str_cmp(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let la = b.add_local(ValType::I32);
        let lb = b.add_local(ValType::I32);
        let minl = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let ca = b.add_local(ValType::I32);
        let cb = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.i32_load(2, 16);
        b.local_set(la);
        b.end();

        b.local_get(1);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_load(2, 16);
        b.local_set(lb);
        b.end();

        b.local_get(la);
        b.local_get(lb);
        b.i32_lt_u();
        b.if_(BlockType::Empty);
        b.local_get(la);
        b.local_set(minl);
        b.else_();
        b.local_get(lb);
        b.local_set(minl);
        b.end();

        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(minl);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(0);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.local_set(ca);
        b.local_get(1);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.local_set(cb);
        b.local_get(ca);
        b.local_get(cb);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(ca);
        b.local_get(cb);
        b.i32_sub();
        b.return_();
        b.end();
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(la);
        b.local_get(lb);
        b.i32_sub();
        m.define_func_body(self.str_cmp, b);
    }

    // ---- map_new() -> i32 ----
    // Layout: [0..16] hdr, [16] len: i32, [20] used: i32, [24] cap: i32, [28] slots_ptr: i32
    // Slot (40B): [0] state: i32 (0=empty,1=occ,2=tomb), [8] k_tag: i32, [16] k_val: i64, [24] v_tag: i32, [32] v_val: i64
    fn emit_map_new(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(0);
        let obj = b.add_local(ValType::I32);
        b.i32_const(32);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_MAP);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_tee(obj);
        b.i32_const(0);
        b.i32_store(2, 16);
        b.local_get(obj);
        b.i32_const(0);
        b.i32_store(2, 20);
        b.local_get(obj);
        b.i32_const(0);
        b.i32_store(2, 24);
        b.local_get(obj);
        b.i32_const(0);
        b.i32_store(2, 28);
        b.local_get(obj);
        m.define_func_body(self.map_new, b);
    }

    // ---- map_rehash(mp: i32, new_cap: i32) ----
    fn emit_map_rehash(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let old_cap = b.add_local(ValType::I32);
        let old_slots = b.add_local(ValType::I32);
        let new_slots = b.add_local(ValType::I32);
        let mask = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let src = b.add_local(ValType::I32);
        let idx = b.add_local(ValType::I32);
        let dst = b.add_local(ValType::I32);

        b.local_get(1);
        b.i32_const(40);
        b.i32_mul();
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(new_slots);

        b.local_get(new_slots);
        b.local_get(1);
        b.i32_const(40);
        b.i32_mul();
        b.call(self.memzero);

        b.local_get(0);
        b.i32_load(2, 24);
        b.local_set(old_cap);
        b.local_get(0);
        b.i32_load(2, 28);
        b.local_set(old_slots);
        b.local_get(1);
        b.i32_const(1);
        b.i32_sub();
        b.local_set(mask);

        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(old_cap);
        b.i32_ge_u();
        b.br_if_to(done);

        b.local_get(old_slots);
        b.local_get(i);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.local_tee(src);
        b.i32_load(2, 0);
        b.i32_const(1);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(src);
        b.i64_load(3, 16);
        b.i32_wrap_i64();
        b.call(self.str_hash);
        b.local_get(mask);
        b.i32_and();
        b.local_set(idx);

        let pd = b.block(BlockType::Empty);
        let pl = b.loop_(BlockType::Empty);
        b.local_get(new_slots);
        b.local_get(idx);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.local_tee(dst);
        b.i32_load(2, 0);
        b.i32_eqz();
        b.br_if_to(pd);
        b.local_get(idx);
        b.i32_const(1);
        b.i32_add();
        b.local_get(mask);
        b.i32_and();
        b.local_set(idx);
        b.br_to(pl);
        b.end();
        b.end();

        b.local_get(dst);
        b.local_get(src);
        b.i32_const(40);
        b.call(self.memcpy);
        b.end();

        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(old_slots);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(old_slots);
        b.call(self.free_raw);
        b.end();

        b.local_get(0);
        b.local_get(0);
        b.i32_load(2, 16);
        b.i32_store(2, 20); // used = len
        b.local_get(0);
        b.local_get(1);
        b.i32_store(2, 24); // cap = new_cap
        b.local_get(0);
        b.local_get(new_slots);
        b.i32_store(2, 28);
        m.define_func_body(self.map_rehash, b);
    }

    // ---- map_set(mt, mv, kt, kv, vt, vv) ----
    fn emit_map_set(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(6);
        let mp = b.add_local(ValType::I32);
        let cap = b.add_local(ValType::I32);
        let used = b.add_local(ValType::I32);
        let slots = b.add_local(ValType::I32);
        let mask = b.add_local(ValType::I32);
        let idx = b.add_local(ValType::I32);
        let first_tomb = b.add_local(ValType::I32);
        let sp = b.add_local(ValType::I32);
        let st = b.add_local(ValType::I32);
        let target = b.add_local(ValType::I32);
        let ot = b.add_local(ValType::I32);
        let ov = b.add_local(ValType::I64);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(mp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(mp);
        b.i32_load(2, 24);
        b.local_set(cap);
        b.local_get(mp);
        b.i32_load(2, 20);
        b.local_set(used);

        b.local_get(cap);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.local_get(mp);
        b.i32_const(16);
        b.call(self.map_rehash);
        b.else_();
        b.local_get(used);
        b.i32_const(1);
        b.i32_add();
        b.i32_const(10);
        b.i32_mul();
        b.local_get(cap);
        b.i32_const(7);
        b.i32_mul();
        b.i32_ge_u();
        b.if_(BlockType::Empty);
        b.local_get(mp);
        b.local_get(cap);
        b.i32_const(2);
        b.i32_mul();
        b.call(self.map_rehash);
        b.end();
        b.end();

        b.local_get(mp);
        b.i32_load(2, 24);
        b.local_tee(cap);
        b.i32_const(1);
        b.i32_sub();
        b.local_set(mask);
        b.local_get(mp);
        b.i32_load(2, 28);
        b.local_set(slots);

        b.local_get(3);
        b.i32_wrap_i64();
        b.call(self.str_hash);
        b.local_get(mask);
        b.i32_and();
        b.local_set(idx);
        b.i32_const(-1);
        b.local_set(first_tomb);

        let lp = b.loop_(BlockType::Empty);
        b.local_get(slots);
        b.local_get(idx);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.local_tee(sp);
        b.i32_load(2, 0);
        b.local_set(st);

        b.local_get(st);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.local_get(first_tomb);
        b.i32_const(-1);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(slots);
        b.local_get(first_tomb);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.local_set(target);
        b.else_();
        b.local_get(sp);
        b.local_set(target);
        b.local_get(mp);
        b.local_get(mp);
        b.i32_load(2, 20);
        b.i32_const(1);
        b.i32_add();
        b.i32_store(2, 20);
        b.end();

        b.local_get(2);
        b.local_get(3);
        b.call(self.retain);
        b.local_get(4);
        b.local_get(5);
        b.call(self.retain);

        b.local_get(target);
        b.i32_const(1);
        b.i32_store(2, 0);
        b.local_get(target);
        b.local_get(2);
        b.i32_store(2, 8);
        b.local_get(target);
        b.local_get(3);
        b.i64_store(3, 16);
        b.local_get(target);
        b.local_get(4);
        b.i32_store(2, 24);
        b.local_get(target);
        b.local_get(5);
        b.i64_store(3, 32);

        b.local_get(mp);
        b.local_get(mp);
        b.i32_load(2, 16);
        b.i32_const(1);
        b.i32_add();
        b.i32_store(2, 16);
        b.return_();
        b.end();

        b.local_get(st);
        b.i32_const(2);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(first_tomb);
        b.i32_const(-1);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(idx);
        b.local_set(first_tomb);
        b.end();
        b.else_();
        b.local_get(sp);
        b.i64_load(3, 16);
        b.i32_wrap_i64();
        b.local_get(3);
        b.i32_wrap_i64();
        b.call(self.str_cmp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.local_get(4);
        b.local_get(5);
        b.call(self.retain);
        b.local_get(sp);
        b.i32_load(2, 24);
        b.local_set(ot);
        b.local_get(sp);
        b.i64_load(3, 32);
        b.local_set(ov);
        b.local_get(sp);
        b.local_get(4);
        b.i32_store(2, 24);
        b.local_get(sp);
        b.local_get(5);
        b.i64_store(3, 32);
        b.local_get(ot);
        b.local_get(ov);
        b.call(self.release);
        b.return_();
        b.end();
        b.end();

        b.local_get(idx);
        b.i32_const(1);
        b.i32_add();
        b.local_get(mask);
        b.i32_and();
        b.local_set(idx);
        b.br_to(lp);
        b.end();
        m.define_func_body(self.map_set, b);
    }

    // ---- map_get_or(mt, mv, kt, kv, dt, dv, out_ptr) ----
    fn emit_map_get_or(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(7);
        let mp = b.add_local(ValType::I32);
        let cap = b.add_local(ValType::I32);
        let slots = b.add_local(ValType::I32);
        let mask = b.add_local(ValType::I32);
        let idx = b.add_local(ValType::I32);
        let sp = b.add_local(ValType::I32);
        let st = b.add_local(ValType::I32);
        let vt = b.add_local(ValType::I32);
        let vv = b.add_local(ValType::I64);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(mp);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(mp);
        b.i32_load(2, 24);
        b.local_tee(cap);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(cap);
        b.i32_const(1);
        b.i32_sub();
        b.local_set(mask);
        b.local_get(mp);
        b.i32_load(2, 28);
        b.local_set(slots);
        b.local_get(3);
        b.i32_wrap_i64();
        b.call(self.str_hash);
        b.local_get(mask);
        b.i32_and();
        b.local_set(idx);

        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(slots);
        b.local_get(idx);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.local_tee(sp);
        b.i32_load(2, 0);
        b.local_tee(st);
        b.i32_eqz();
        b.br_if_to(done);

        b.local_get(st);
        b.i32_const(1);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(sp);
        b.i64_load(3, 16);
        b.i32_wrap_i64();
        b.local_get(3);
        b.i32_wrap_i64();
        b.call(self.str_cmp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.local_get(sp);
        b.i32_load(2, 24);
        b.local_set(vt);
        b.local_get(sp);
        b.i64_load(3, 32);
        b.local_set(vv);
        b.local_get(vt);
        b.local_get(vv);
        b.call(self.retain);
        b.local_get(6);
        b.local_get(vt);
        b.i32_store(2, 0);
        b.local_get(6);
        b.local_get(vv);
        b.i64_store(3, 8);
        b.return_();
        b.end();
        b.end();

        b.local_get(idx);
        b.i32_const(1);
        b.i32_add();
        b.local_get(mask);
        b.i32_and();
        b.local_set(idx);
        b.br_to(lp);
        b.end();
        b.end();
        b.end();
        b.end();
        b.end();

        // Return default
        b.local_get(4);
        b.local_get(5);
        b.call(self.retain);
        b.local_get(6);
        b.local_get(4);
        b.i32_store(2, 0);
        b.local_get(6);
        b.local_get(5);
        b.i64_store(3, 8);
        m.define_func_body(self.map_get_or, b);
    }

    // ---- map_has(mt, mv, kt, kv) -> i32 ----
    fn emit_map_has(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let mp = b.add_local(ValType::I32);
        let cap = b.add_local(ValType::I32);
        let slots = b.add_local(ValType::I32);
        let mask = b.add_local(ValType::I32);
        let idx = b.add_local(ValType::I32);
        let sp = b.add_local(ValType::I32);
        let st = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(mp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();
        b.local_get(mp);
        b.i32_load(2, 24);
        b.local_tee(cap);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();

        b.local_get(cap);
        b.i32_const(1);
        b.i32_sub();
        b.local_set(mask);
        b.local_get(mp);
        b.i32_load(2, 28);
        b.local_set(slots);
        b.local_get(3);
        b.i32_wrap_i64();
        b.call(self.str_hash);
        b.local_get(mask);
        b.i32_and();
        b.local_set(idx);

        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(slots);
        b.local_get(idx);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.local_tee(sp);
        b.i32_load(2, 0);
        b.local_tee(st);
        b.i32_eqz();
        b.br_if_to(done);

        b.local_get(st);
        b.i32_const(1);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(sp);
        b.i64_load(3, 16);
        b.i32_wrap_i64();
        b.local_get(3);
        b.i32_wrap_i64();
        b.call(self.str_cmp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(1);
        b.return_();
        b.end();
        b.end();

        b.local_get(idx);
        b.i32_const(1);
        b.i32_add();
        b.local_get(mask);
        b.i32_and();
        b.local_set(idx);
        b.br_to(lp);
        b.end();
        b.end();

        b.i32_const(0);
        m.define_func_body(self.map_has, b);
    }

    // ---- map_remove(mt, mv, kt, kv) ----
    fn emit_map_remove(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let mp = b.add_local(ValType::I32);
        let cap = b.add_local(ValType::I32);
        let slots = b.add_local(ValType::I32);
        let mask = b.add_local(ValType::I32);
        let idx = b.add_local(ValType::I32);
        let sp = b.add_local(ValType::I32);
        let st = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(mp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();
        b.local_get(mp);
        b.i32_load(2, 24);
        b.local_tee(cap);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(cap);
        b.i32_const(1);
        b.i32_sub();
        b.local_set(mask);
        b.local_get(mp);
        b.i32_load(2, 28);
        b.local_set(slots);
        b.local_get(3);
        b.i32_wrap_i64();
        b.call(self.str_hash);
        b.local_get(mask);
        b.i32_and();
        b.local_set(idx);

        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(slots);
        b.local_get(idx);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.local_tee(sp);
        b.i32_load(2, 0);
        b.local_tee(st);
        b.i32_eqz();
        b.br_if_to(done);

        b.local_get(st);
        b.i32_const(1);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(sp);
        b.i64_load(3, 16);
        b.i32_wrap_i64();
        b.local_get(3);
        b.i32_wrap_i64();
        b.call(self.str_cmp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.local_get(sp);
        b.i32_load(2, 8);
        b.local_get(sp);
        b.i64_load(3, 16);
        b.call(self.release);
        b.local_get(sp);
        b.i32_load(2, 24);
        b.local_get(sp);
        b.i64_load(3, 32);
        b.call(self.release);
        b.local_get(sp);
        b.i32_const(2);
        b.i32_store(2, 0);
        b.local_get(sp);
        b.i32_const(TKY_TAG_UNIT);
        b.i32_store(2, 8);
        b.local_get(sp);
        b.i64_const(0);
        b.i64_store(3, 16);
        b.local_get(sp);
        b.i32_const(TKY_TAG_UNIT);
        b.i32_store(2, 24);
        b.local_get(sp);
        b.i64_const(0);
        b.i64_store(3, 32);
        b.local_get(mp);
        b.local_get(mp);
        b.i32_load(2, 16);
        b.i32_const(1);
        b.i32_sub();
        b.i32_store(2, 16);
        b.return_();
        b.end();
        b.end();

        b.local_get(idx);
        b.i32_const(1);
        b.i32_add();
        b.local_get(mask);
        b.i32_and();
        b.local_set(idx);
        b.br_to(lp);
        b.end();
        b.end();
        m.define_func_body(self.map_remove, b);
    }

    // ---- map_keys(mt, mv) -> i32 (sorted List String) ----
    fn emit_map_keys(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let mp = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I32);
        let cap = b.add_local(ValType::I32);
        let slots = b.add_local(ValType::I32);
        let arr = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let k = b.add_local(ValType::I32);
        let j = b.add_local(ValType::I32);
        let sp = b.add_local(ValType::I32);
        let cur_t = b.add_local(ValType::I32);
        let cur_v = b.add_local(ValType::I64);
        let prev_v = b.add_local(ValType::I64);
        let list_ptr = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(TKY_OBJ_LIST);
        b.i32_const(0);
        b.i32_const(0);
        b.i32_const(0);
        b.call(self.box_new);
        b.return_();
        b.end();
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(mp);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(TKY_OBJ_LIST);
        b.i32_const(0);
        b.i32_const(0);
        b.i32_const(0);
        b.call(self.box_new);
        b.return_();
        b.end();

        b.local_get(mp);
        b.i32_load(2, 16);
        b.local_tee(len);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(TKY_OBJ_LIST);
        b.i32_const(0);
        b.i32_const(0);
        b.i32_const(0);
        b.call(self.box_new);
        b.return_();
        b.end();

        b.local_get(len);
        b.i32_const(16);
        b.i32_mul();
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(arr);

        b.local_get(mp);
        b.i32_load(2, 24);
        b.local_set(cap);
        b.local_get(mp);
        b.i32_load(2, 28);
        b.local_set(slots);

        // Collect all keys into arr
        let cd = b.block(BlockType::Empty);
        let cl = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(cap);
        b.i32_ge_u();
        b.br_if_to(cd);
        b.local_get(slots);
        b.local_get(i);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.local_tee(sp);
        b.i32_load(2, 0);
        b.i32_const(1);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(arr);
        b.local_get(k);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_get(sp);
        b.i32_load(2, 8);
        b.i32_store(2, 0);
        b.local_get(arr);
        b.local_get(k);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_get(sp);
        b.i64_load(3, 16);
        b.i64_store(3, 8);
        b.local_get(k);
        b.i32_const(1);
        b.i32_add();
        b.local_set(k);
        b.end();
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(cl);
        b.end();
        b.end();

        // Insertion sort arr[0..k] lexicographically
        b.i32_const(1);
        b.local_set(i);
        let sd = b.block(BlockType::Empty);
        let sl = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(k);
        b.i32_ge_u();
        b.br_if_to(sd);

        b.local_get(arr);
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(sp);
        b.i32_load(2, 0);
        b.local_set(cur_t);
        b.local_get(sp);
        b.i64_load(3, 8);
        b.local_set(cur_v);

        b.local_get(i);
        b.local_set(j);
        let id = b.block(BlockType::Empty);
        let il = b.loop_(BlockType::Empty);
        b.local_get(j);
        b.i32_eqz();
        b.br_if_to(id);
        b.local_get(arr);
        b.local_get(j);
        b.i32_const(1);
        b.i32_sub();
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.i64_load(3, 8);
        b.local_set(prev_v);

        b.local_get(prev_v);
        b.i32_wrap_i64();
        b.local_get(cur_v);
        b.i32_wrap_i64();
        b.call(self.str_cmp);
        b.i32_const(0);
        b.i32_le_s();
        b.br_if_to(id);

        // arr[j] = arr[j-1]
        b.local_get(arr);
        b.local_get(j);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(sp);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_store(2, 0);
        b.local_get(sp);
        b.local_get(prev_v);
        b.i64_store(3, 8);

        b.local_get(j);
        b.i32_const(1);
        b.i32_sub();
        b.local_set(j);
        b.br_to(il);
        b.end();
        b.end();

        b.local_get(arr);
        b.local_get(j);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(sp);
        b.local_get(cur_t);
        b.i32_store(2, 0);
        b.local_get(sp);
        b.local_get(cur_v);
        b.i64_store(3, 8);

        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(sl);
        b.end();
        b.end();

        b.i32_const(TKY_OBJ_LIST);
        b.i32_const(0);
        b.local_get(k);
        b.local_get(arr);
        b.call(self.box_new);
        b.local_set(list_ptr);

        b.local_get(arr);
        b.call(self.free_raw);

        b.local_get(list_ptr);
        m.define_func_body(self.map_keys, b);
    }
}
