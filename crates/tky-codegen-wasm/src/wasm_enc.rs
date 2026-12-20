//! Pure-Rust WebAssembly binary format encoder (zero external dependencies).
//! Emits valid Wasm MVP + sign-extension binary modules with LEB128 encoding.

use std::collections::HashMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum ValType {
    I32 = 0x7F,
    I64 = 0x7E,
    F32 = 0x7D,
    F64 = 0x7C,
    FuncRef = 0x70,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum BlockType {
    Empty = 0x40,
    I32 = 0x7F,
    I64 = 0x7E,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct FuncType {
    pub params: Vec<ValType>,
    pub results: Vec<ValType>,
}

#[derive(Debug, Clone)]
pub struct ImportEntry {
    pub module: String,
    pub name: String,
    pub type_idx: u32,
}

#[derive(Debug, Clone)]
pub struct GlobalEntry {
    pub val_type: ValType,
    pub mutable: bool,
    pub init_expr: Vec<u8>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum ExportKind {
    Func = 0x00,
    Table = 0x01,
    Memory = 0x02,
    Global = 0x03,
}

#[derive(Debug, Clone)]
pub struct ExportEntry {
    pub name: String,
    pub kind: ExportKind,
    pub index: u32,
}

#[derive(Debug, Clone)]
pub struct DataSegment {
    pub offset: u32,
    pub bytes: Vec<u8>,
}

pub struct WasmModule {
    types: Vec<FuncType>,
    type_map: HashMap<FuncType, u32>,
    imports: Vec<ImportEntry>,
    func_types: Vec<u32>,
    func_bodies: Vec<Vec<u8>>,
    globals: Vec<GlobalEntry>,
    exports: Vec<ExportEntry>,
    table_funcs: Vec<u32>,
    data_segments: Vec<DataSegment>,
    initial_memory_pages: u32,
}

impl WasmModule {
    pub fn new(initial_memory_pages: u32) -> Self {
        Self {
            types: Vec::new(),
            type_map: HashMap::new(),
            imports: Vec::new(),
            func_types: Vec::new(),
            func_bodies: Vec::new(),
            globals: Vec::new(),
            exports: Vec::new(),
            table_funcs: Vec::new(),
            data_segments: Vec::new(),
            initial_memory_pages,
        }
    }

    pub fn intern_type(&mut self, params: Vec<ValType>, results: Vec<ValType>) -> u32 {
        let ft = FuncType { params, results };
        if let Some(&idx) = self.type_map.get(&ft) {
            return idx;
        }
        let idx = self.types.len() as u32;
        self.types.push(ft.clone());
        self.type_map.insert(ft, idx);
        idx
    }

    /// Add an imported function. All imports must be added before defining local functions.
    pub fn add_import_func(
        &mut self,
        module: &str,
        name: &str,
        params: Vec<ValType>,
        results: Vec<ValType>,
    ) -> u32 {
        assert!(
            self.func_types.is_empty(),
            "all imports must be registered before defined functions"
        );
        let type_idx = self.intern_type(params, results);
        let func_idx = self.imports.len() as u32;
        self.imports.push(ImportEntry {
            module: module.to_string(),
            name: name.to_string(),
            type_idx,
        });
        func_idx
    }

    /// Reserve a defined function slot (returns its global function index).
    pub fn declare_func(&mut self, params: Vec<ValType>, results: Vec<ValType>) -> u32 {
        let type_idx = self.intern_type(params, results);
        let func_idx = (self.imports.len() + self.func_types.len()) as u32;
        self.func_types.push(type_idx);
        self.func_bodies.push(Vec::new());
        func_idx
    }

    /// Fill in the body bytes of a previously declared function.
    pub fn define_func_body(&mut self, func_idx: u32, body: FuncBody) {
        let local_idx = (func_idx as usize)
            .checked_sub(self.imports.len())
            .expect("cannot define body for imported function");
        self.func_bodies[local_idx] = body.finish();
    }

    pub fn add_global_i32(&mut self, mutable: bool, init: i32) -> u32 {
        let idx = self.globals.len() as u32;
        let mut init_expr = Vec::new();
        init_expr.push(0x41); // i32.const
        write_sleb128_i32(&mut init_expr, init);
        init_expr.push(0x0B); // end
        self.globals.push(GlobalEntry {
            val_type: ValType::I32,
            mutable,
            init_expr,
        });
        idx
    }

    pub fn add_global_i64(&mut self, mutable: bool, init: i64) -> u32 {
        let idx = self.globals.len() as u32;
        let mut init_expr = Vec::new();
        init_expr.push(0x42); // i64.const
        write_sleb128_i64(&mut init_expr, init);
        init_expr.push(0x0B); // end
        self.globals.push(GlobalEntry {
            val_type: ValType::I64,
            mutable,
            init_expr,
        });
        idx
    }

    pub fn add_export(&mut self, name: &str, kind: ExportKind, index: u32) {
        self.exports.push(ExportEntry {
            name: name.to_string(),
            kind,
            index,
        });
    }

    /// Add a function to the indirect call table, returning its table index.
    pub fn add_table_func(&mut self, func_idx: u32) -> u32 {
        let tidx = self.table_funcs.len() as u32;
        self.table_funcs.push(func_idx);
        tidx
    }

    pub fn add_data(&mut self, offset: u32, bytes: Vec<u8>) {
        self.data_segments.push(DataSegment { offset, bytes });
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::new();
        // Magic & version 1
        out.extend_from_slice(&[0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]);

        // 1. Type section
        if !self.types.is_empty() {
            let mut sec = Vec::new();
            write_uleb128(&mut sec, self.types.len() as u32);
            for ft in &self.types {
                sec.push(0x60);
                write_uleb128(&mut sec, ft.params.len() as u32);
                for p in &ft.params {
                    sec.push(*p as u8);
                }
                write_uleb128(&mut sec, ft.results.len() as u32);
                for r in &ft.results {
                    sec.push(*r as u8);
                }
            }
            write_section(&mut out, 1, &sec);
        }

        // 2. Import section
        if !self.imports.is_empty() {
            let mut sec = Vec::new();
            write_uleb128(&mut sec, self.imports.len() as u32);
            for imp in &self.imports {
                write_name(&mut sec, &imp.module);
                write_name(&mut sec, &imp.name);
                sec.push(0x00); // func import
                write_uleb128(&mut sec, imp.type_idx);
            }
            write_section(&mut out, 2, &sec);
        }

        // 3. Function section
        if !self.func_types.is_empty() {
            let mut sec = Vec::new();
            write_uleb128(&mut sec, self.func_types.len() as u32);
            for &tidx in &self.func_types {
                write_uleb128(&mut sec, tidx);
            }
            write_section(&mut out, 3, &sec);
        }

        // 4. Table section (funcref table for closures)
        {
            let table_min = self.table_funcs.len().max(1) as u32;
            let mut sec = Vec::new();
            write_uleb128(&mut sec, 1); // 1 table
            sec.push(ValType::FuncRef as u8);
            sec.push(0x00); // limits: min only
            write_uleb128(&mut sec, table_min);
            write_section(&mut out, 4, &sec);
        }

        // 5. Memory section
        {
            let mut sec = Vec::new();
            write_uleb128(&mut sec, 1); // 1 memory
            sec.push(0x00); // limits: min only (growable)
            write_uleb128(&mut sec, self.initial_memory_pages);
            write_section(&mut out, 5, &sec);
        }

        // 6. Global section
        if !self.globals.is_empty() {
            let mut sec = Vec::new();
            write_uleb128(&mut sec, self.globals.len() as u32);
            for g in &self.globals {
                sec.push(g.val_type as u8);
                sec.push(if g.mutable { 0x01 } else { 0x00 });
                sec.extend_from_slice(&g.init_expr);
            }
            write_section(&mut out, 6, &sec);
        }

        // 7. Export section
        if !self.exports.is_empty() {
            let mut sec = Vec::new();
            write_uleb128(&mut sec, self.exports.len() as u32);
            for e in &self.exports {
                write_name(&mut sec, &e.name);
                sec.push(e.kind as u8);
                write_uleb128(&mut sec, e.index);
            }
            write_section(&mut out, 7, &sec);
        }

        // 9. Element section (populate funcref table starting at 0)
        if !self.table_funcs.is_empty() {
            let mut sec = Vec::new();
            write_uleb128(&mut sec, 1); // 1 element segment
            sec.push(0x00); // active segment for table 0
            sec.push(0x41); // i32.const 0
            write_sleb128_i32(&mut sec, 0);
            sec.push(0x0B); // end
            write_uleb128(&mut sec, self.table_funcs.len() as u32);
            for &fidx in &self.table_funcs {
                write_uleb128(&mut sec, fidx);
            }
            write_section(&mut out, 9, &sec);
        }

        // 10. Code section
        if !self.func_bodies.is_empty() {
            let mut sec = Vec::new();
            write_uleb128(&mut sec, self.func_bodies.len() as u32);
            for body in &self.func_bodies {
                assert!(!body.is_empty(), "declared function missing body");
                write_uleb128(&mut sec, body.len() as u32);
                sec.extend_from_slice(body);
            }
            write_section(&mut out, 10, &sec);
        }

        // 11. Data section
        if !self.data_segments.is_empty() {
            let mut sec = Vec::new();
            write_uleb128(&mut sec, self.data_segments.len() as u32);
            for seg in &self.data_segments {
                sec.push(0x00); // active segment for memory 0
                sec.push(0x41); // i32.const offset
                write_sleb128_i32(&mut sec, seg.offset as i32);
                sec.push(0x0B); // end
                write_uleb128(&mut sec, seg.bytes.len() as u32);
                sec.extend_from_slice(&seg.bytes);
            }
            write_section(&mut out, 11, &sec);
        }

        out
    }
}

pub struct FuncBody {
    param_count: u32,
    locals: Vec<ValType>,
    code: Vec<u8>,
    pub depth: u32,
}

impl FuncBody {
    pub fn new(param_count: u32) -> Self {
        Self {
            param_count,
            locals: Vec::new(),
            code: Vec::new(),
            depth: 0,
        }
    }

    pub fn add_local(&mut self, ty: ValType) -> u32 {
        let idx = self.param_count + self.locals.len() as u32;
        self.locals.push(ty);
        idx
    }

    pub fn finish(self) -> Vec<u8> {
        assert_eq!(self.depth, 0, "unbalanced Wasm control blocks in function");
        let mut out = Vec::new();
        // Run-length encode locals
        let mut groups: Vec<(u32, ValType)> = Vec::new();
        for &ty in &self.locals {
            if let Some(last) = groups.last_mut() {
                if last.1 == ty {
                    last.0 += 1;
                    continue;
                }
            }
            groups.push((1, ty));
        }
        write_uleb128(&mut out, groups.len() as u32);
        for (count, ty) in groups {
            write_uleb128(&mut out, count);
            out.push(ty as u8);
        }
        out.extend_from_slice(&self.code);
        out.push(0x0B); // function end
        out
    }

    // ---- Control Flow ----
    pub fn unreachable(&mut self) { self.code.push(0x00); }
    pub fn nop(&mut self) { self.code.push(0x01); }

    /// Opens a block and returns its depth level (used with `br_to(target_depth)`).
    pub fn block(&mut self, bt: BlockType) -> u32 {
        self.code.push(0x02);
        self.code.push(bt as u8);
        self.depth += 1;
        self.depth
    }

    pub fn loop_(&mut self, bt: BlockType) -> u32 {
        self.code.push(0x03);
        self.code.push(bt as u8);
        self.depth += 1;
        self.depth
    }

    pub fn if_(&mut self, bt: BlockType) -> u32 {
        self.code.push(0x04);
        self.code.push(bt as u8);
        self.depth += 1;
        self.depth
    }

    pub fn else_(&mut self) {
        self.code.push(0x05);
    }

    pub fn end(&mut self) {
        assert!(self.depth > 0, "extra end() instruction");
        self.depth -= 1;
        self.code.push(0x0B);
    }

    pub fn br(&mut self, rel_depth: u32) {
        self.code.push(0x0C);
        write_uleb128(&mut self.code, rel_depth);
    }

    pub fn br_to(&mut self, target_depth: u32) {
        assert!(self.depth >= target_depth, "invalid br_to target");
        self.br(self.depth - target_depth);
    }

    pub fn br_if(&mut self, rel_depth: u32) {
        self.code.push(0x0D);
        write_uleb128(&mut self.code, rel_depth);
    }

    pub fn br_if_to(&mut self, target_depth: u32) {
        assert!(self.depth >= target_depth, "invalid br_if_to target");
        self.br_if(self.depth - target_depth);
    }

    pub fn return_(&mut self) { self.code.push(0x0F); }

    pub fn call(&mut self, func_idx: u32) {
        self.code.push(0x10);
        write_uleb128(&mut self.code, func_idx);
    }

    pub fn call_indirect(&mut self, type_idx: u32) {
        self.code.push(0x11);
        write_uleb128(&mut self.code, type_idx);
        self.code.push(0x00); // table 0
    }

    pub fn drop_val(&mut self) { self.code.push(0x1A); }

    // ---- Locals & Globals ----
    pub fn local_get(&mut self, idx: u32) {
        self.code.push(0x20);
        write_uleb128(&mut self.code, idx);
    }

    pub fn local_set(&mut self, idx: u32) {
        self.code.push(0x21);
        write_uleb128(&mut self.code, idx);
    }

    pub fn local_tee(&mut self, idx: u32) {
        self.code.push(0x22);
        write_uleb128(&mut self.code, idx);
    }

    pub fn global_get(&mut self, idx: u32) {
        self.code.push(0x23);
        write_uleb128(&mut self.code, idx);
    }

    pub fn global_set(&mut self, idx: u32) {
        self.code.push(0x24);
        write_uleb128(&mut self.code, idx);
    }

    // ---- Memory ----
    pub fn i32_load(&mut self, align_log2: u32, offset: u32) {
        self.code.push(0x28);
        write_uleb128(&mut self.code, align_log2);
        write_uleb128(&mut self.code, offset);
    }

    pub fn i64_load(&mut self, align_log2: u32, offset: u32) {
        self.code.push(0x29);
        write_uleb128(&mut self.code, align_log2);
        write_uleb128(&mut self.code, offset);
    }

    pub fn i32_load8_u(&mut self, offset: u32) {
        self.code.push(0x2D);
        write_uleb128(&mut self.code, 0);
        write_uleb128(&mut self.code, offset);
    }

    pub fn i32_store(&mut self, align_log2: u32, offset: u32) {
        self.code.push(0x36);
        write_uleb128(&mut self.code, align_log2);
        write_uleb128(&mut self.code, offset);
    }

    pub fn i64_store(&mut self, align_log2: u32, offset: u32) {
        self.code.push(0x37);
        write_uleb128(&mut self.code, align_log2);
        write_uleb128(&mut self.code, offset);
    }

    pub fn i32_store8(&mut self, offset: u32) {
        self.code.push(0x3A);
        write_uleb128(&mut self.code, 0);
        write_uleb128(&mut self.code, offset);
    }

    pub fn memory_size(&mut self) {
        self.code.push(0x3F);
        self.code.push(0x00);
    }

    pub fn memory_grow(&mut self) {
        self.code.push(0x40);
        self.code.push(0x00);
    }

    // ---- Constants ----
    pub fn i32_const(&mut self, v: i32) {
        self.code.push(0x41);
        write_sleb128_i32(&mut self.code, v);
    }

    pub fn i64_const(&mut self, v: i64) {
        self.code.push(0x42);
        write_sleb128_i64(&mut self.code, v);
    }

    // ---- i32 comparisons & arithmetic ----
    pub fn i32_eqz(&mut self) { self.code.push(0x45); }
    pub fn i32_eq(&mut self) { self.code.push(0x46); }
    pub fn i32_ne(&mut self) { self.code.push(0x47); }
    pub fn i32_lt_s(&mut self) { self.code.push(0x48); }
    pub fn i32_lt_u(&mut self) { self.code.push(0x49); }
    pub fn i32_gt_s(&mut self) { self.code.push(0x4A); }
    pub fn i32_gt_u(&mut self) { self.code.push(0x4B); }
    pub fn i32_le_s(&mut self) { self.code.push(0x4C); }
    pub fn i32_le_u(&mut self) { self.code.push(0x4D); }
    pub fn i32_ge_s(&mut self) { self.code.push(0x4E); }
    pub fn i32_ge_u(&mut self) { self.code.push(0x4F); }

    pub fn i32_add(&mut self) { self.code.push(0x6A); }
    pub fn i32_sub(&mut self) { self.code.push(0x6B); }
    pub fn i32_mul(&mut self) { self.code.push(0x6C); }
    pub fn i32_div_s(&mut self) { self.code.push(0x6D); }
    pub fn i32_div_u(&mut self) { self.code.push(0x6E); }
    pub fn i32_rem_u(&mut self) { self.code.push(0x70); }
    pub fn i32_and(&mut self) { self.code.push(0x71); }
    pub fn i32_or(&mut self) { self.code.push(0x72); }
    pub fn i32_xor(&mut self) { self.code.push(0x73); }
    pub fn i32_shl(&mut self) { self.code.push(0x74); }
    pub fn i32_shr_u(&mut self) { self.code.push(0x76); }
    pub fn i64_shl(&mut self) { self.code.push(0x86); }

    // ---- i64 comparisons & arithmetic ----
    pub fn i64_eqz(&mut self) { self.code.push(0x50); }
    pub fn i64_eq(&mut self) { self.code.push(0x51); }
    pub fn i64_ne(&mut self) { self.code.push(0x52); }
    pub fn i64_lt_s(&mut self) { self.code.push(0x53); }
    pub fn i64_lt_u(&mut self) { self.code.push(0x54); }
    pub fn i64_gt_s(&mut self) { self.code.push(0x55); }
    pub fn i64_le_s(&mut self) { self.code.push(0x57); }
    pub fn i64_ge_s(&mut self) { self.code.push(0x59); }

    pub fn i64_add(&mut self) { self.code.push(0x7C); }
    pub fn i64_sub(&mut self) { self.code.push(0x7D); }
    pub fn i64_mul(&mut self) { self.code.push(0x7E); }
    pub fn i64_div_s(&mut self) { self.code.push(0x7F); }
    pub fn i64_div_u(&mut self) { self.code.push(0x80); }
    pub fn i64_rem_s(&mut self) { self.code.push(0x81); }
    pub fn i64_rem_u(&mut self) { self.code.push(0x82); }

    // ---- Conversions ----
    pub fn i32_wrap_i64(&mut self) { self.code.push(0xA7); }
    pub fn i64_extend_i32_s(&mut self) { self.code.push(0xAC); }
    pub fn i64_extend_i32_u(&mut self) { self.code.push(0xAD); }
}

pub fn write_uleb128(out: &mut Vec<u8>, mut val: u32) {
    loop {
        let mut byte = (val & 0x7F) as u8;
        val >>= 7;
        if val != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if val == 0 {
            break;
        }
    }
}

pub fn write_sleb128_i32(out: &mut Vec<u8>, mut val: i32) {
    loop {
        let byte = (val & 0x7F) as u8;
        val >>= 7;
        let done = (val == 0 && (byte & 0x40) == 0) || (val == -1 && (byte & 0x40) != 0);
        if done {
            out.push(byte);
            break;
        } else {
            out.push(byte | 0x80);
        }
    }
}

pub fn write_sleb128_i64(out: &mut Vec<u8>, mut val: i64) {
    loop {
        let byte = (val & 0x7F) as u8;
        val >>= 7;
        let done = (val == 0 && (byte & 0x40) == 0) || (val == -1 && (byte & 0x40) != 0);
        if done {
            out.push(byte);
            break;
        } else {
            out.push(byte | 0x80);
        }
    }
}

fn write_name(out: &mut Vec<u8>, name: &str) {
    write_uleb128(out, name.len() as u32);
    out.extend_from_slice(name.as_bytes());
}

fn write_section(out: &mut Vec<u8>, section_id: u8, payload: &[u8]) {
    out.push(section_id);
    write_uleb128(out, payload.len() as u32);
    out.extend_from_slice(payload);
}
