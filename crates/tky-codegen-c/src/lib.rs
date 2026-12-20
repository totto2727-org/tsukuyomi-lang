use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use tky_mir::*;
use tky_runtime::{runtime_include_dir, runtime_lib_path};
use tky_syntax::ast::{BinOp, UnOp};

#[derive(Debug, Clone)]
pub struct BuildOutput {
    pub c_header: PathBuf,
    pub c_source: PathBuf,
    pub binary_path: PathBuf,
    pub abi_header: Option<PathBuf>,
    pub static_archive: Option<PathBuf>,
}

pub fn emit_and_compile(
    program: &MirProgram,
    build_dir: &Path,
    bin_name: &str,
) -> Result<BuildOutput, String> {
    emit_and_compile_with_options(program, build_dir, bin_name, false)
}

pub fn emit_and_compile_with_options(
    program: &MirProgram,
    build_dir: &Path,
    bin_name: &str,
    emit_header: bool,
) -> Result<BuildOutput, String> {
    let c_dir = build_dir.join("c");
    fs::create_dir_all(&c_dir).map_err(|e| format!("failed to create {}: {}", c_dir.display(), e))?;

    let mod_stem = sanitize_ident(&program.module_name);
    let header_name = format!("{}.h", mod_stem);
    let c_name = format!("{}.c", mod_stem);
    let c_header = c_dir.join(&header_name);
    let c_source = c_dir.join(&c_name);
    let binary_path = build_dir.join(bin_name);

    let (hdr_code, src_code) = generate_c(program, &header_name);
    fs::write(&c_header, hdr_code).map_err(|e| format!("failed to write header: {}", e))?;
    fs::write(&c_source, src_code).map_err(|e| format!("failed to write C source: {}", e))?;

    let inc_dir = runtime_include_dir();
    let rt_lib = runtime_lib_path();
    let uses_ibex = !program.ts_foreign_decls.is_empty();
    let (ibex_inc_dir, ibex_lib_path) = if uses_ibex {
        let (inc, lib) = ensure_ibex_bridge_built()?;
        (Some(inc), Some(lib))
    } else {
        (None, None)
    };

    // Emit public TKY-ABI header & static archive when --emit-header is requested
    let (abi_header, static_archive) = if emit_header {
        let abi_hdr_path = c_dir.join(format!("{}_abi.h", mod_stem));
        let abi_hdr_code = generate_abi_header(program);
        fs::write(&abi_hdr_path, abi_hdr_code)
            .map_err(|e| format!("failed to write ABI header: {}", e))?;

        let mut obj_files = Vec::new();
        let main_obj = c_dir.join(format!("{}_lib.o", mod_stem));
        let mut compile_obj_cmd = Command::new("/usr/bin/clang");
        compile_obj_cmd
            .args([
                "-std=c11",
                "-O2",
                "-Wall",
                "-Wextra",
                "-Wno-unused-parameter",
                "-Werror=unused-variable",
                "-Werror=unused-label",
                "-Werror=unused-function",
                "-DTKY_BUILD_LIB",
                "-c",
            ])
            .arg(format!("-I{}", inc_dir.display()))
            .arg(format!("-I{}", c_dir.display()));
        if let Some(ibex_inc) = &ibex_inc_dir {
            compile_obj_cmd.arg(format!("-I{}", ibex_inc.display()));
        }
        let compile_obj = compile_obj_cmd
            .arg(&c_source)
            .arg("-o")
            .arg(&main_obj)
            .output()
            .map_err(|e| format!("failed to invoke /usr/bin/clang -c: {}", e))?;
        if !compile_obj.status.success() {
            return Err(format!(
                "clang object compilation failed:\n{}",
                String::from_utf8_lossy(&compile_obj.stderr)
            ));
        }
        obj_files.push(main_obj);

        for (i, csrc) in program.c_sources.iter().enumerate() {
            let obj = c_dir.join(format!("csrc_{}.o", i));
            let st = Command::new("/usr/bin/clang")
                .args(["-std=c11", "-O2", "-c"])
                .arg(format!("-I{}", inc_dir.display()))
                .arg(csrc)
                .arg("-o")
                .arg(&obj)
                .output()
                .map_err(|e| format!("failed to compile c_source {}: {}", csrc.display(), e))?;
            if !st.status.success() {
                return Err(format!(
                    "clang failed on c_source {}:\n{}",
                    csrc.display(),
                    String::from_utf8_lossy(&st.stderr)
                ));
            }
            obj_files.push(obj);
        }

        let archive_path = c_dir.join(format!("lib{}.a", mod_stem));
        let _ = fs::remove_file(&archive_path);
        let mut ar_cmd = Command::new("/usr/bin/ar");
        ar_cmd.arg("rcs").arg(&archive_path);
        for o in &obj_files {
            ar_cmd.arg(o);
        }
        let ar_out = ar_cmd
            .output()
            .map_err(|e| format!("failed to invoke /usr/bin/ar: {}", e))?;
        if !ar_out.status.success() {
            return Err(format!(
                "ar failed:\n{}",
                String::from_utf8_lossy(&ar_out.stderr)
            ));
        }
        (Some(abi_hdr_path), Some(archive_path))
    } else {
        (None, None)
    };

    // Build executable if entry_fn is present
    if !program.entry_fn.is_empty() {
        let mut cmd = Command::new("/usr/bin/clang");
        cmd.args([
            "-std=c11",
            "-O2",
            "-Wall",
            "-Wextra",
            "-Wno-unused-parameter",
            "-Werror=unused-variable",
            "-Werror=unused-label",
            "-Werror=unused-function",
        ])
            .arg(format!("-I{}", inc_dir.display()));
        if let Some(ibex_inc) = &ibex_inc_dir {
            cmd.arg(format!("-I{}", ibex_inc.display()));
        }
        cmd.arg(&c_source);
        for csrc in &program.c_sources {
            cmd.arg(csrc);
        }
        for nlib in &program.native_libs {
            cmd.arg(nlib);
        }
        if let Some(ibex_lib) = &ibex_lib_path {
            cmd.arg(ibex_lib);
        }
        cmd.arg(&rt_lib)
            .arg("-lpthread");
        if uses_ibex {
            cmd.arg("-lm").arg("-liconv");
        }
        cmd.arg("-o")
            .arg(&binary_path);

        let output = cmd
            .output()
            .map_err(|e| format!("failed to invoke /usr/bin/clang: {}", e))?;

        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            return Err(format!(
                "clang compilation failed for {}:\n{}",
                c_source.display(),
                stderr
            ));
        }
    }

    Ok(BuildOutput {
        c_header,
        c_source,
        binary_path,
        abi_header,
        static_archive,
    })
}

pub fn generate_abi_header(program: &MirProgram) -> String {
    let mut hdr = String::new();
    let mod_stem = sanitize_ident(&program.module_name);
    let guard = format!("TKY_ABI_{}_H", mod_stem.to_uppercase());
    let _ = writeln!(hdr, "#ifndef {}", guard);
    let _ = writeln!(hdr, "#define {}", guard);
    let _ = writeln!(hdr, "#include \"tky_rt.h\"");
    if !program.ts_foreign_decls.is_empty() {
        let _ = writeln!(hdr, "#include \"tky_ibex_bridge.h\"");
    }
    let _ = writeln!(hdr);
    let _ = writeln!(hdr, "#ifdef __cplusplus");
    let _ = writeln!(hdr, "extern \"C\" {{");
    let _ = writeln!(hdr, "#endif\n");
    let _ = writeln!(hdr, "/* Exported Tsukuyomi TKY-ABI functions for module `{}` */", program.module_name);
    for exp in &program.exports {
        let _ = write!(hdr, "TkyStatus {}(TkyFiberCtx* ctx, const TkyEnv* env", exp.c_symbol);
        for i in 0..exp.param_count {
            let _ = write!(hdr, ", TkyVal arg_{}", i);
        }
        let _ = writeln!(hdr, ", TkyOutcome* out);");
        // Also provide a clean `tky_export_<fn_name>` inline wrapper for ergonomic C/Rust host calls
        let alias = format!("tky_export_{}", sanitize_ident(&exp.fn_name));
        let _ = write!(hdr, "static inline TkyStatus {}(TkyFiberCtx* ctx, const TkyEnv* env", alias);
        for i in 0..exp.param_count {
            let _ = write!(hdr, ", TkyVal arg_{}", i);
        }
        let _ = writeln!(hdr, ", TkyOutcome* out) {{");
        let _ = write!(hdr, "    return {}(ctx, env", exp.c_symbol);
        for i in 0..exp.param_count {
            let _ = write!(hdr, ", arg_{}", i);
        }
        let _ = writeln!(hdr, ", out);");
        let _ = writeln!(hdr, "}}\n");
    }
    let _ = writeln!(hdr, "#ifdef __cplusplus");
    let _ = writeln!(hdr, "}}");
    let _ = writeln!(hdr, "#endif\n");
    let _ = writeln!(hdr, "#endif /* {} */", guard);
    hdr
}

fn ensure_ibex_bridge_built() -> Result<(PathBuf, PathBuf), String> {
    let bridge_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .ok_or_else(|| "cannot resolve crates/ directory for tky-ibex-bridge".to_string())?
        .join("tky-ibex-bridge");
    let inc_dir = bridge_dir.join("include");
    let lib_path = bridge_dir.join("target").join("release").join("libtky_ibex.a");
    if !lib_path.is_file() {
        let manifest = bridge_dir.join("Cargo.toml");
        let output = Command::new("cargo")
            .args(["build", "--release", "--manifest-path"])
            .arg(&manifest)
            .output()
            .map_err(|e| format!("failed to build tky-ibex-bridge: {}", e))?;
        if !output.status.success() {
            return Err(format!(
                "cargo build --release failed for tky-ibex-bridge:\n{}",
                String::from_utf8_lossy(&output.stderr)
            ));
        }
    }
    Ok((inc_dir, lib_path))
}

fn foreign_ty_ibex_code(ty: ForeignTy) -> u32 {
    match ty {
        ForeignTy::Int => 0,
        ForeignTy::Bool => 1,
        ForeignTy::String => 2,
        ForeignTy::Unit => 3,
        ForeignTy::SlabInt => 4,
        ForeignTy::Val => 5,
    }
}

fn foreign_ty_c(ty: ForeignTy) -> &'static str {
    match ty {
        ForeignTy::Int => "int64_t",
        ForeignTy::Bool => "bool",
        ForeignTy::String => "const char*",
        ForeignTy::Unit => "void",
        ForeignTy::SlabInt => "const TkySlab*",
        ForeignTy::Val => "TkyVal",
    }
}

pub fn generate_c(program: &MirProgram, header_name: &str) -> (String, String) {
    let mut hdr = String::new();
    let guard = format!("TKY_GEN_{}_H", sanitize_ident(&program.module_name).to_uppercase());
    let _ = writeln!(hdr, "#ifndef {}", guard);
    let _ = writeln!(hdr, "#define {}", guard);
    let _ = writeln!(hdr, "#include \"tky_rt.h\"");
    if !program.ts_foreign_decls.is_empty() {
        let _ = writeln!(hdr, "#include \"tky_ibex_bridge.h\"");
    }
    let _ = writeln!(hdr);

    for f in &program.functions {
        let _ = write!(hdr, "TkyStatus {}(TkyFiberCtx* ctx, const TkyEnv* env", f.symbol);
        for p in &f.params {
            let _ = write!(hdr, ", TkyVal {}", p);
        }
        let _ = writeln!(hdr, ", TkyOutcome* out);");
    }
    for c in &program.closures {
        let _ = writeln!(
            hdr,
            "TkyStatus {}(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* captures, uint32_t argc, const TkyVal* argv, TkyOutcome* out);",
            c.symbol
        );
    }
    for ff in &program.foreign_decls {
        let _ = write!(hdr, "extern {} {}(", foreign_ty_c(ff.ret), ff.c_symbol);
        if ff.params.is_empty() {
            let _ = write!(hdr, "void");
        } else {
            for (i, p) in ff.params.iter().enumerate() {
                if i > 0 {
                    let _ = write!(hdr, ", ");
                }
                let _ = write!(hdr, "{}", foreign_ty_c(*p));
            }
        }
        let _ = writeln!(hdr, ");");
    }
    let _ = writeln!(hdr, "\n#endif /* {} */", guard);

    let mut src = String::new();
    let _ = writeln!(src, "#include \"{}\"", header_name);
    let _ = writeln!(src, "#include <stdio.h>");
    let _ = writeln!(src, "#include <stdlib.h>");
    let _ = writeln!(src, "#include <string.h>");
    let _ = writeln!(src, "#include <inttypes.h>\n");

    for ts in &program.ts_foreign_decls {
        let esc_src = escape_c_str(&ts.ts_source);
        let _ = writeln!(src, "static const char tky_ts_src_{}[] = \"{}\";", ts.id, esc_src);
        let non_unit_params: Vec<ForeignTy> = ts
            .params
            .iter()
            .copied()
            .filter(|p| *p != ForeignTy::Unit)
            .collect();
        if !non_unit_params.is_empty() {
            let codes: Vec<String> = non_unit_params
                .iter()
                .map(|p| foreign_ty_ibex_code(*p).to_string())
                .collect();
            let _ = writeln!(
                src,
                "static const uint32_t tky_ts_arg_tys_{}[] = {{ {} }};",
                ts.id,
                codes.join(", ")
            );
        }
        for (ci, cap) in ts.allowed_caps.iter().enumerate() {
            if let MirTsCapKind::User { ops, .. } = &cap.kind {
                for (oi, op) in ops.iter().enumerate() {
                    if !op.param_tys.is_empty() {
                        let codes: Vec<String> = op
                            .param_tys
                            .iter()
                            .map(|p| foreign_ty_ibex_code(*p).to_string())
                            .collect();
                        let _ = writeln!(
                            src,
                            "static const uint32_t tky_ts_cap_op_tys_{}_{}_{}[] = {{ {} }};",
                            ts.id,
                            ci,
                            oi,
                            codes.join(", ")
                        );
                    }
                }
                if !ops.is_empty() {
                    let _ = writeln!(
                        src,
                        "static const TkyIbexCapOpDesc tky_ts_cap_ops_{}_{}[] = {{",
                        ts.id, ci
                    );
                    for (oi, op) in ops.iter().enumerate() {
                        let ptys_ptr = if op.param_tys.is_empty() {
                            "NULL".to_string()
                        } else {
                            format!("tky_ts_cap_op_tys_{}_{}_{}", ts.id, ci, oi)
                        };
                        let _ = writeln!(
                            src,
                            "    {{ \"{}\", {}, {}, {}, {} }},",
                            escape_c_str(&op.name),
                            op.op_idx,
                            op.param_tys.len(),
                            ptys_ptr,
                            foreign_ty_ibex_code(op.ret_ty)
                        );
                    }
                    let _ = writeln!(src, "}};");
                }
            }
        }
        if !ts.allowed_caps.is_empty() {
            let _ = writeln!(src, "static const TkyIbexCapDesc tky_ts_caps_{}[] = {{", ts.id);
            for (ci, cap) in ts.allowed_caps.iter().enumerate() {
                match &cap.kind {
                    MirTsCapKind::User { cap_slot, ops } => {
                        let ops_ptr = if ops.is_empty() {
                            "NULL".to_string()
                        } else {
                            format!("tky_ts_cap_ops_{}_{}", ts.id, ci)
                        };
                        let _ = writeln!(
                            src,
                            "    {{ \"{}\", TKY_IBEX_CAP_USER, {}, {}, {} }},",
                            escape_c_str(&cap.name),
                            cap_slot,
                            ops.len(),
                            ops_ptr
                        );
                    }
                    MirTsCapKind::BuiltinClock => {
                        let _ = writeln!(
                            src,
                            "    {{ \"Clock\", TKY_IBEX_CAP_CLOCK, 0, 0, NULL }},",
                        );
                    }
                    MirTsCapKind::BuiltinIo => {
                        let _ = writeln!(
                            src,
                            "    {{ \"Io\", TKY_IBEX_CAP_IO, 0, 0, NULL }},",
                        );
                    }
                }
            }
            let _ = writeln!(src, "}};");
        }
        let _ = writeln!(src);
    }

    let mut emitter = CEmitter {
        out: &mut src,
        ts_decls: &program.ts_foreign_decls,
        next_label: 0,
        catch_stack: Vec::new(),
        is_closure: false,
    };

    for c in &program.closures {
        emitter.emit_closure(c);
    }
    for f in &program.functions {
        emitter.emit_fn(f);
    }

    // Standard C main entry point with automatic Perceus RC zero-leak verification
    if !program.entry_fn.is_empty() {
        let _ = writeln!(src, "#ifndef TKY_BUILD_LIB");
        let _ = writeln!(src, "int main(int argc, char** argv) {{");
        let _ = writeln!(src, "    tky_set_args(argc, argv);");
        let _ = writeln!(src, "    int rc = tky_runtime_run({});", program.entry_fn);
        let _ = writeln!(src, "    int64_t leaks = tky_live_allocations();");
        let _ = writeln!(src, "    if (rc == 0 && leaks != 0) {{");
        let _ = writeln!(src, "        fprintf(stderr, \"PERCEUS RC LEAK DETECTED: %\" PRId64 \" live allocations remaining\\n\", leaks);");
        let _ = writeln!(src, "        return 2;");
        let _ = writeln!(src, "    }}");
        let _ = writeln!(src, "    return rc;");
        let _ = writeln!(src, "}}");
        let _ = writeln!(src, "#endif /* TKY_BUILD_LIB */");
    }

    (hdr, src)
}

struct CEmitter<'a> {
    out: &'a mut String,
    ts_decls: &'a [MirTsForeignDecl],
    next_label: usize,
    catch_stack: Vec<(usize, LocalId)>,
    is_closure: bool,
}

impl<'a> CEmitter<'a> {
    fn fresh_id(&mut self) -> usize {
        let id = self.next_label;
        self.next_label += 1;
        id
    }

    fn emit_fn(&mut self, f: &MirFn) {
        self.is_closure = false;
        self.catch_stack.clear();
        let mut body_buf = String::new();
        {
            let mut body_emitter = CEmitter {
                out: &mut body_buf,
                ts_decls: self.ts_decls,
                next_label: self.next_label,
                catch_stack: Vec::new(),
                is_closure: false,
            };
            for stmt in &f.body {
                body_emitter.emit_stmt(stmt, "    ");
            }
            self.next_label = body_emitter.next_label;
        }
        let uses_tmp_out = body_buf.contains("tmp_out");
        let uses_cleanup = body_buf.contains("goto cleanup;");

        let _ = write!(self.out, "TkyStatus {}(TkyFiberCtx* ctx, const TkyEnv* env", f.symbol);
        for p in &f.params {
            let _ = write!(self.out, ", TkyVal {}", p);
        }
        let _ = writeln!(self.out, ", TkyOutcome* out) {{");
        let _ = writeln!(self.out, "    TkyStatus st = TKY_DONE_OK;");
        if uses_tmp_out {
            let _ = writeln!(self.out, "    TkyOutcome tmp_out = {{ tky_unit() }};");
        }
        if f.locals_count > 0 {
            let _ = writeln!(self.out, "    TkyVal v[{}] = {{0}};", f.locals_count);
        }
        self.out.push_str(&body_buf);
        let _ = writeln!(self.out, "    out->value = v[{}];", f.ret_local);
        let _ = writeln!(self.out, "    v[{}] = tky_unit();", f.ret_local);
        if uses_cleanup {
            let _ = writeln!(self.out, "cleanup:");
        }
        if f.locals_count > 0 {
            let _ = writeln!(self.out, "    for (size_t _i = 0; _i < {}; _i++) tky_release(v[_i]);", f.locals_count);
        }
        let _ = writeln!(self.out, "    return st;");
        let _ = writeln!(self.out, "}}\n");
    }

    fn emit_closure(&mut self, c: &MirClosureFn) {
        self.is_closure = true;
        self.catch_stack.clear();
        let mut body_buf = String::new();
        {
            let mut body_emitter = CEmitter {
                out: &mut body_buf,
                ts_decls: self.ts_decls,
                next_label: self.next_label,
                catch_stack: Vec::new(),
                is_closure: true,
            };
            for stmt in &c.body {
                body_emitter.emit_stmt(stmt, "    ");
            }
            self.next_label = body_emitter.next_label;
        }
        let uses_tmp_out = body_buf.contains("tmp_out");
        let uses_cleanup = body_buf.contains("goto cleanup;");

        let _ = writeln!(
            self.out,
            "TkyStatus {}(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* captures, uint32_t argc, const TkyVal* argv, TkyOutcome* out) {{",
            c.symbol
        );
        let _ = writeln!(self.out, "    (void)captures; (void)argc; (void)argv;");
        let _ = writeln!(self.out, "    TkyStatus st = TKY_DONE_OK;");
        if uses_tmp_out {
            let _ = writeln!(self.out, "    TkyOutcome tmp_out = {{ tky_unit() }};");
        }
        if c.locals_count > 0 {
            let _ = writeln!(self.out, "    TkyVal v[{}] = {{0}};", c.locals_count);
        }
        self.out.push_str(&body_buf);
        let _ = writeln!(self.out, "    out->value = v[{}];", c.ret_local);
        let _ = writeln!(self.out, "    v[{}] = tky_unit();", c.ret_local);
        if uses_cleanup {
            let _ = writeln!(self.out, "cleanup:");
        }
        if c.locals_count > 0 {
            let _ = writeln!(self.out, "    for (size_t _i = 0; _i < {}; _i++) tky_release(v[_i]);", c.locals_count);
        }
        let _ = writeln!(self.out, "    return st;");
        let _ = writeln!(self.out, "}}\n");
    }

    fn emit_set_local(&mut self, indent: &str, dst: LocalId, rhs_expr: &str) {
        let _ = writeln!(self.out, "{}{{ TkyVal _nv = {}; tky_release(v[{}]); v[{}] = _nv; }}", indent, rhs_expr, dst, dst);
    }

    fn emit_check_status(&mut self, indent: &str, dst: Option<LocalId>) {
        if let Some(&(cid, err_local)) = self.catch_stack.last() {
            let _ = writeln!(self.out, "{}if (st == TKY_DONE_ERR) {{", indent);
            let _ = writeln!(self.out, "{}    tky_release(v[{}]); v[{}] = tmp_out.value; tmp_out.value = tky_unit();", indent, err_local, err_local);
            let _ = writeln!(self.out, "{}    st = TKY_DONE_OK; goto catch_{};", indent, cid);
            let _ = writeln!(self.out, "{}}}", indent);
            let _ = writeln!(self.out, "{}if (st != TKY_DONE_OK) {{ tky_release(tmp_out.value); tmp_out.value = tky_unit(); goto cleanup; }}", indent);
        } else {
            let _ = writeln!(self.out, "{}if (st != TKY_DONE_OK) {{ out->value = tmp_out.value; tmp_out.value = tky_unit(); goto cleanup; }}", indent);
        }
        if let Some(d) = dst {
            let _ = writeln!(self.out, "{}tky_release(v[{}]); v[{}] = tmp_out.value; tmp_out.value = tky_unit();", indent, d, d);
        } else {
            let _ = writeln!(self.out, "{}tky_release(tmp_out.value); tmp_out.value = tky_unit();", indent);
        }
    }

    fn emit_stmt(&mut self, stmt: &MirStmt, indent: &str) {
        match stmt {
            MirStmt::Safepoint => {
                let _ = writeln!(self.out, "{}st = tky_safepoint(ctx);", indent);
                let _ = writeln!(self.out, "{}if (st != TKY_DONE_OK) {{ goto cleanup; }}", indent);
            }
            MirStmt::AssignCopy { dst, src } => {
                let src_expr = match src {
                    MirPlace::Local(id) => format!("tky_retain(v[{}])", id),
                    MirPlace::Param(idx) => {
                        if self.is_closure {
                            format!("tky_retain(argv[{}])", idx)
                        } else {
                            format!("tky_retain(arg_{})", idx)
                        }
                    }
                    MirPlace::Capture(idx) => format!("tky_retain(captures[{}])", idx),
                };
                self.emit_set_local(indent, *dst, &src_expr);
            }
            MirStmt::Release(id) => {
                let _ = writeln!(self.out, "{}tky_release(v[{}]); v[{}] = tky_unit();", indent, id, id);
            }
            MirStmt::ConstInt { dst, value } => {
                self.emit_set_local(indent, *dst, &format!("tky_int({}LL)", value));
            }
            MirStmt::ConstBool { dst, value } => {
                self.emit_set_local(indent, *dst, &format!("tky_bool({})", if *value { "true" } else { "false" }));
            }
            MirStmt::ConstString { dst, value } => {
                let esc = escape_c_str(value);
                self.emit_set_local(indent, *dst, &format!("tky_str_new(\"{}\", {})", esc, value.len()));
            }
            MirStmt::ConstUnit { dst } => {
                self.emit_set_local(indent, *dst, "tky_unit()");
            }
            MirStmt::Unary { dst, op, operand } => {
                let expr = match op {
                    UnOp::Neg => format!("tky_int(-v[{}].i64)", operand),
                    UnOp::Not => format!("tky_bool(!v[{}].b)", operand),
                };
                self.emit_set_local(indent, *dst, &expr);
            }
            MirStmt::Binary { dst, op, lhs, rhs } => {
                let expr = match op {
                    BinOp::Add => format!("tky_int(v[{}].i64 + v[{}].i64)", lhs, rhs),
                    BinOp::Sub => format!("tky_int(v[{}].i64 - v[{}].i64)", lhs, rhs),
                    BinOp::Mul => format!("tky_int(v[{}].i64 * v[{}].i64)", lhs, rhs),
                    BinOp::Div => format!("tky_int(v[{}].i64 / v[{}].i64)", lhs, rhs),
                    BinOp::Mod => format!("tky_int(v[{}].i64 % v[{}].i64)", lhs, rhs),
                    BinOp::Eq => format!("tky_bool(tky_val_eq(v[{}], v[{}]))", lhs, rhs),
                    BinOp::Neq => format!("tky_bool(!tky_val_eq(v[{}], v[{}]))", lhs, rhs),
                    BinOp::Lt => format!("tky_bool(v[{}].i64 < v[{}].i64)", lhs, rhs),
                    BinOp::Le => format!("tky_bool(v[{}].i64 <= v[{}].i64)", lhs, rhs),
                    BinOp::Gt => format!("tky_bool(v[{}].i64 > v[{}].i64)", lhs, rhs),
                    BinOp::Ge => format!("tky_bool(v[{}].i64 >= v[{}].i64)", lhs, rhs),
                    BinOp::And => format!("tky_bool(v[{}].b && v[{}].b)", lhs, rhs),
                    BinOp::Or => format!("tky_bool(v[{}].b || v[{}].b)", lhs, rhs),
                    BinOp::Concat => format!("tky_str_concat(v[{}], v[{}])", lhs, rhs),
                };
                self.emit_set_local(indent, *dst, &expr);
            }
            MirStmt::MakeBox { dst, kind, tag, fields } => {
                let kind_c = match kind {
                    BoxKind::Record => "TKY_OBJ_RECORD",
                    BoxKind::Adt => "TKY_OBJ_ADT",
                    BoxKind::Tuple => "TKY_OBJ_TUPLE",
                    BoxKind::Error => "TKY_OBJ_ERROR",
                };
                if fields.is_empty() {
                    self.emit_set_local(indent, *dst, &format!("tky_box_new({}, {}, 0, NULL)", kind_c, tag));
                } else {
                    let id = self.fresh_id();
                    let args_s: Vec<String> = fields.iter().map(|f| format!("v[{}]", f)).collect();
                    let _ = writeln!(self.out, "{}TkyVal _bf_{}[] = {{ {} }};", indent, id, args_s.join(", "));
                    self.emit_set_local(indent, *dst, &format!("tky_box_new({}, {}, {}, _bf_{})", kind_c, tag, fields.len(), id));
                }
            }
            MirStmt::BoxGet { dst, target, index } => {
                self.emit_set_local(indent, *dst, &format!("tky_box_get(v[{}], {})", target, index));
            }
            MirStmt::BoxTag { dst, target } => {
                self.emit_set_local(indent, *dst, &format!("tky_int((int64_t)tky_box_tag(v[{}]))", target));
            }
            MirStmt::MakeList { dst, elems } => {
                if elems.is_empty() {
                    self.emit_set_local(indent, *dst, "tky_list_new(0, NULL)");
                } else {
                    let id = self.fresh_id();
                    let args_s: Vec<String> = elems.iter().map(|e| format!("v[{}]", e)).collect();
                    let _ = writeln!(self.out, "{}TkyVal _ls_{}[] = {{ {} }};", indent, id, args_s.join(", "));
                    self.emit_set_local(indent, *dst, &format!("tky_list_new({}, _ls_{})", elems.len(), id));
                }
            }
            MirStmt::MakeClosure { dst, fn_symbol, captures } => {
                if captures.is_empty() {
                    self.emit_set_local(indent, *dst, &format!("tky_closure_new({}, 0, NULL)", fn_symbol));
                } else {
                    let id = self.fresh_id();
                    let args_s: Vec<String> = captures.iter().map(|c| format!("v[{}]", c)).collect();
                    let _ = writeln!(self.out, "{}TkyVal _cp_{}[] = {{ {} }};", indent, id, args_s.join(", "));
                    self.emit_set_local(indent, *dst, &format!("tky_closure_new({}, {}, _cp_{})", fn_symbol, captures.len(), id));
                }
            }
            MirStmt::CallDirect { dst, symbol, args, env_var } => {
                let env_ptr = env_var.as_deref().map(|s| format!("&{}", s)).unwrap_or_else(|| "env".to_string());
                let _ = write!(self.out, "{}st = {}(ctx, {}", indent, symbol, env_ptr);
                for a in args {
                    let _ = write!(self.out, ", v[{}]", a);
                }
                let _ = writeln!(self.out, ", &tmp_out);");
                self.emit_check_status(indent, Some(*dst));
            }
            MirStmt::CallClosure { dst, closure, args, env_var } => {
                let env_ptr = env_var.as_deref().map(|s| format!("&{}", s)).unwrap_or_else(|| "env".to_string());
                if args.is_empty() {
                    let _ = writeln!(
                        self.out,
                        "{}st = tky_closure_call(ctx, {}, v[{}], 0, NULL, &tmp_out);",
                        indent, env_ptr, closure
                    );
                } else {
                    let id = self.fresh_id();
                    let args_s: Vec<String> = args.iter().map(|a| format!("v[{}]", a)).collect();
                    let _ = writeln!(self.out, "{}TkyVal _ca_{}[] = {{ {} }};", indent, id, args_s.join(", "));
                    let _ = writeln!(
                        self.out,
                        "{}st = tky_closure_call(ctx, {}, v[{}], {}, _ca_{}, &tmp_out);",
                        indent, env_ptr, closure, args.len(), id
                    );
                }
                self.emit_check_status(indent, Some(*dst));
            }
            MirStmt::CallBuiltin { dst, builtin, args, env_var } => {
                let env_ptr = env_var.as_deref().map(|s| format!("&{}", s)).unwrap_or_else(|| "env".to_string());
                match builtin {
                    BuiltinOp::IoPrintln => {
                        let _ = writeln!(self.out, "{}tky_io_println(v[{}]);", indent, args[0]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::IoPrint => {
                        let _ = writeln!(self.out, "{}tky_io_print(v[{}]);", indent, args[0]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::IoEprintln => {
                        let _ = writeln!(self.out, "{}tky_io_eprintln(v[{}]);", indent, args[0]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::IoReadLine => {
                        let _ = writeln!(self.out, "{}st = tky_io_read_line(&tmp_out);", indent);
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::IoReadBytes => {
                        let _ = writeln!(self.out, "{}st = tky_io_read_bytes(v[{}].i64, &tmp_out);", indent, args[0]);
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::ClockSleepMs => {
                        let _ = writeln!(self.out, "{}st = tky_clock_sleep_ms(ctx, v[{}].i64);", indent, args[0]);
                        let _ = writeln!(self.out, "{}if (st != TKY_DONE_OK) {{ goto cleanup; }}", indent);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::ClockNowMs => {
                        self.emit_set_local(indent, *dst, "tky_int(tky_clock_now_ms())");
                    }
                    BuiltinOp::FiberYieldNow => {
                        let _ = writeln!(self.out, "{}st = tky_fiber_yield_now(ctx);", indent);
                        let _ = writeln!(self.out, "{}if (st != TKY_DONE_OK) {{ goto cleanup; }}", indent);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::FiberWorkerId => {
                        self.emit_set_local(indent, *dst, "tky_int(tky_fiber_worker_id(ctx))");
                    }
                    BuiltinOp::FiberFork => {
                        let _ = writeln!(self.out, "{}st = tky_fiber_fork(ctx, {}, v[{}], &tmp_out);", indent, env_ptr, args[0]);
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::FiberJoin => {
                        let _ = writeln!(self.out, "{}st = tky_fiber_join(ctx, v[{}], &tmp_out);", indent, args[0]);
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::FiberZip => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_fiber_zip(ctx, {}, v[{}], v[{}], &tmp_out);",
                            indent, env_ptr, args[0], args[1]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::FiberAll => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_fiber_all(ctx, {}, v[{}], &tmp_out);",
                            indent, env_ptr, args[0]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::ScopeAcquireRelease => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_scope_acquire_release(ctx, {}, v[{}], v[{}], v[{}], &tmp_out);",
                            indent, env_ptr, args[0], args[1], args[2]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::SlabFromList => {
                        self.emit_set_local(indent, *dst, &format!("tky_slab_from_list(v[{}])", args[0]));
                    }
                    BuiltinOp::SlabLen => {
                        self.emit_set_local(indent, *dst, &format!("tky_int(tky_slab_len(v[{}]))", args[0]));
                    }
                    BuiltinOp::SlabGet => {
                        self.emit_set_local(indent, *dst, &format!("tky_int(tky_slab_get(v[{}], v[{}].i64))", args[0], args[1]));
                    }
                    BuiltinOp::IntToString => {
                        self.emit_set_local(indent, *dst, &format!("tky_int_to_string(v[{}].i64)", args[0]));
                    }
                    BuiltinOp::StrConcat => {
                        self.emit_set_local(indent, *dst, &format!("tky_str_concat(v[{}], v[{}])", args[0], args[1]));
                    }
                    BuiltinOp::StrLen => {
                        self.emit_set_local(indent, *dst, &format!("tky_int(tky_str_len_i64(v[{}]))", args[0]));
                    }
                    BuiltinOp::StrByteAt => {
                        self.emit_set_local(indent, *dst, &format!("tky_int(tky_str_byte_at(v[{}], v[{}].i64))", args[0], args[1]));
                    }
                    BuiltinOp::StrSlice => {
                        self.emit_set_local(indent, *dst, &format!("tky_str_slice(v[{}], v[{}].i64, v[{}].i64)", args[0], args[1], args[2]));
                    }
                    BuiltinOp::StrFromByte => {
                        self.emit_set_local(indent, *dst, &format!("tky_str_from_byte(v[{}].i64)", args[0]));
                    }
                    BuiltinOp::StrParseInt => {
                        self.emit_set_local(indent, *dst, &format!("tky_int(tky_str_parse_int(v[{}]))", args[0]));
                    }
                    BuiltinOp::StrContains => {
                        self.emit_set_local(indent, *dst, &format!("tky_bool(tky_str_contains(v[{}], v[{}]))", args[0], args[1]));
                    }
                    BuiltinOp::StrStartsWith => {
                        self.emit_set_local(indent, *dst, &format!("tky_bool(tky_str_starts_with(v[{}], v[{}]))", args[0], args[1]));
                    }
                    BuiltinOp::StrEndsWith => {
                        self.emit_set_local(indent, *dst, &format!("tky_bool(tky_str_ends_with(v[{}], v[{}]))", args[0], args[1]));
                    }
                    BuiltinOp::StrTrim => {
                        self.emit_set_local(indent, *dst, &format!("tky_str_trim(v[{}])", args[0]));
                    }
                    BuiltinOp::StrSplit => {
                        self.emit_set_local(indent, *dst, &format!("tky_str_split(v[{}], v[{}])", args[0], args[1]));
                    }
                    BuiltinOp::BufNew => {
                        self.emit_set_local(indent, *dst, "tky_buf_new()");
                    }
                    BuiltinOp::BufPushStr => {
                        let _ = writeln!(self.out, "{}tky_buf_push_str(v[{}], v[{}]);", indent, args[0], args[1]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::BufPushByte => {
                        let _ = writeln!(self.out, "{}tky_buf_push_byte(v[{}], v[{}].i64);", indent, args[0], args[1]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::BufLen => {
                        self.emit_set_local(indent, *dst, &format!("tky_int(tky_buf_len(v[{}]))", args[0]));
                    }
                    BuiltinOp::BufToString => {
                        self.emit_set_local(indent, *dst, &format!("tky_buf_to_string(v[{}])", args[0]));
                    }
                    BuiltinOp::VecNew => {
                        self.emit_set_local(indent, *dst, "tky_vec_new()");
                    }
                    BuiltinOp::VecPush => {
                        let _ = writeln!(self.out, "{}tky_vec_push(v[{}], v[{}]);", indent, args[0], args[1]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::VecGet => {
                        self.emit_set_local(indent, *dst, &format!("tky_vec_get(v[{}], v[{}].i64)", args[0], args[1]));
                    }
                    BuiltinOp::VecSet => {
                        let _ = writeln!(self.out, "{}tky_vec_set(v[{}], v[{}].i64, v[{}]);", indent, args[0], args[1], args[2]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::VecLen => {
                        self.emit_set_local(indent, *dst, &format!("tky_int(tky_vec_len(v[{}]))", args[0]));
                    }
                    BuiltinOp::VecToList => {
                        self.emit_set_local(indent, *dst, &format!("tky_vec_to_list(v[{}])", args[0]));
                    }
                    BuiltinOp::MapNew => {
                        self.emit_set_local(indent, *dst, "tky_map_new()");
                    }
                    BuiltinOp::MapSet => {
                        let _ = writeln!(self.out, "{}tky_map_set(v[{}], v[{}], v[{}]);", indent, args[0], args[1], args[2]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::MapGetOr => {
                        self.emit_set_local(indent, *dst, &format!("tky_map_get_or(v[{}], v[{}], v[{}])", args[0], args[1], args[2]));
                    }
                    BuiltinOp::MapHas => {
                        self.emit_set_local(indent, *dst, &format!("tky_bool(tky_map_has(v[{}], v[{}]))", args[0], args[1]));
                    }
                    BuiltinOp::MapRemove => {
                        let _ = writeln!(self.out, "{}tky_map_remove(v[{}], v[{}]);", indent, args[0], args[1]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::MapKeys => {
                        self.emit_set_local(indent, *dst, &format!("tky_map_keys(v[{}])", args[0]));
                    }
                    BuiltinOp::FsReadFile => {
                        let _ = writeln!(self.out, "{}st = tky_fs_read_file(v[{}], &tmp_out);", indent, args[0]);
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::FsWriteFile => {
                        let _ = writeln!(self.out, "{}st = tky_fs_write_file(v[{}], v[{}], &tmp_out);", indent, args[0], args[1]);
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::FsWriteBuf => {
                        let _ = writeln!(self.out, "{}st = tky_fs_write_buf(v[{}], v[{}], &tmp_out);", indent, args[0], args[1]);
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::FsListDir => {
                        let _ = writeln!(self.out, "{}st = tky_fs_list_dir(v[{}], &tmp_out);", indent, args[0]);
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::FsIsDir => {
                        self.emit_set_local(indent, *dst, &format!("tky_bool(tky_fs_is_dir(v[{}]))", args[0]));
                    }
                    BuiltinOp::FsExists => {
                        self.emit_set_local(indent, *dst, &format!("tky_bool(tky_fs_exists(v[{}]))", args[0]));
                    }
                    BuiltinOp::FsMkdirAll => {
                        let _ = writeln!(self.out, "{}st = tky_fs_mkdir_all(v[{}], &tmp_out);", indent, args[0]);
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::EnvArgs => {
                        self.emit_set_local(indent, *dst, "tky_env_args()");
                    }
                    BuiltinOp::EnvGetOr => {
                        self.emit_set_local(indent, *dst, &format!("tky_env_get_or(v[{}], v[{}])", args[0], args[1]));
                    }
                    BuiltinOp::ProcRun => {
                        let _ = writeln!(self.out, "{}st = tky_proc_run(v[{}], v[{}], &tmp_out);", indent, args[0], args[1]);
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::ProcCapture => {
                        let _ = writeln!(self.out, "{}st = tky_proc_capture(v[{}], v[{}], &tmp_out);", indent, args[0], args[1]);
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::ListLen => {
                        self.emit_set_local(indent, *dst, &format!("tky_int(tky_list_len(v[{}]))", args[0]));
                    }
                    BuiltinOp::ListGet => {
                        self.emit_set_local(indent, *dst, &format!("tky_list_get(v[{}], v[{}].i64)", args[0], args[1]));
                    }
                    BuiltinOp::ListMap => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_list_map(ctx, {}, v[{}], v[{}], &tmp_out);",
                            indent, env_ptr, args[0], args[1]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::ListFold => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_list_fold(ctx, {}, v[{}], v[{}], v[{}], &tmp_out);",
                            indent, env_ptr, args[0], args[1], args[2]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::TestAssertEq => {
                        let _ = writeln!(self.out, "{}tky_test_assert_eq(v[{}], v[{}]);", indent, args[0], args[1]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::TestAssertTrue => {
                        let _ = writeln!(self.out, "{}tky_test_assert_true(v[{}].b);", indent, args[0]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::RtLiveAllocations => {
                        self.emit_set_local(indent, *dst, "tky_int(tky_live_allocations())");
                    }
                    BuiltinOp::RefNew => {
                        self.emit_set_local(indent, *dst, &format!("tky_ref_new(v[{}].i64)", args[0]));
                    }
                    BuiltinOp::RefGet => {
                        self.emit_set_local(indent, *dst, &format!("tky_int(tky_ref_get(v[{}]))", args[0]));
                    }
                    BuiltinOp::RefSet => {
                        let _ = writeln!(self.out, "{}tky_ref_set(v[{}], v[{}].i64);", indent, args[0], args[1]);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::RefInc => {
                        self.emit_set_local(indent, *dst, &format!("tky_int(tky_ref_inc(v[{}]))", args[0]));
                    }
                    BuiltinOp::FiberRace => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_fiber_race(ctx, {}, v[{}], v[{}], &tmp_out);",
                            indent, env_ptr, args[0], args[1]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::ClockTimeout => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_clock_timeout(ctx, {}, v[{}].i64, v[{}], &tmp_out);",
                            indent, env_ptr, args[0], args[1]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::ScopeEnsuring => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_scope_ensuring(ctx, {}, v[{}], v[{}], &tmp_out);",
                            indent, env_ptr, args[0], args[1]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::ScopeOnInterrupt => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_scope_on_interrupt(ctx, {}, v[{}], v[{}], &tmp_out);",
                            indent, env_ptr, args[0], args[1]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::LayerProvide => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_layer_provide(ctx, {}, v[{}], v[{}], &tmp_out);",
                            indent, env_ptr, args[0], args[1]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::ScheduleRecurs => {
                        self.emit_set_local(indent, *dst, &format!("tky_schedule_recurs(v[{}].i64)", args[0]));
                    }
                    BuiltinOp::ScheduleSpaced => {
                        self.emit_set_local(indent, *dst, &format!("tky_schedule_spaced(v[{}].i64)", args[0]));
                    }
                    BuiltinOp::ScheduleExponential => {
                        self.emit_set_local(indent, *dst, &format!("tky_schedule_exponential(v[{}].i64)", args[0]));
                    }
                    BuiltinOp::ScheduleMaxRetries => {
                        self.emit_set_local(indent, *dst, &format!("tky_schedule_max_retries(v[{}].i64, v[{}])", args[0], args[1]));
                    }
                    BuiltinOp::ScheduleRetry => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_schedule_retry(ctx, {}, v[{}], v[{}], &tmp_out);",
                            indent, env_ptr, args[0], args[1]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::DeferredMake => {
                        self.emit_set_local(indent, *dst, "tky_deferred_make()");
                    }
                    BuiltinOp::DeferredSucceed => {
                        self.emit_set_local(indent, *dst, &format!("tky_bool(tky_deferred_succeed(v[{}], v[{}]))", args[0], args[1]));
                    }
                    BuiltinOp::DeferredAwait => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_deferred_await(ctx, v[{}], &tmp_out);",
                            indent, args[0]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::QueueBounded => {
                        self.emit_set_local(indent, *dst, &format!("tky_queue_bounded(v[{}].i64)", args[0]));
                    }
                    BuiltinOp::QueueUnbounded => {
                        self.emit_set_local(indent, *dst, "tky_queue_unbounded()");
                    }
                    BuiltinOp::QueueOffer => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_queue_offer(ctx, v[{}], v[{}]);",
                            indent, args[0], args[1]
                        );
                        self.emit_check_status(indent, None);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    BuiltinOp::QueueTake => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_queue_take(ctx, v[{}], &tmp_out);",
                            indent, args[0]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                    BuiltinOp::QueueSize => {
                        self.emit_set_local(indent, *dst, &format!("tky_int(tky_queue_size(v[{}]))", args[0]));
                    }
                    BuiltinOp::SemaphoreMake => {
                        self.emit_set_local(indent, *dst, &format!("tky_semaphore_make(v[{}].i64)", args[0]));
                    }
                    BuiltinOp::SemaphoreWithPermits => {
                        let _ = writeln!(
                            self.out,
                            "{}st = tky_semaphore_with_permits(ctx, {}, v[{}], v[{}].i64, v[{}], &tmp_out);",
                            indent, env_ptr, args[0], args[1], args[2]
                        );
                        self.emit_check_status(indent, Some(*dst));
                    }
                }
            }
            MirStmt::CallForeign { dst, c_symbol, args, ret } => {
                let mut call_args = Vec::new();
                for (alocal, fty) in args {
                    let expr = match fty {
                        ForeignTy::Int => format!("v[{}].i64", alocal),
                        ForeignTy::Bool => format!("v[{}].b", alocal),
                        ForeignTy::String => format!("tky_str_cstr(v[{}])", alocal),
                        ForeignTy::Unit => continue,
                        ForeignTy::SlabInt => format!("(const TkySlab*)v[{}].obj", alocal),
                        ForeignTy::Val => format!("v[{}]", alocal),
                    };
                    call_args.push(expr);
                }
                let call_expr = format!("{}({})", c_symbol, call_args.join(", "));
                match ret {
                    ForeignTy::Int => self.emit_set_local(indent, *dst, &format!("tky_int({})", call_expr)),
                    ForeignTy::Bool => self.emit_set_local(indent, *dst, &format!("tky_bool({})", call_expr)),
                    ForeignTy::String => self.emit_set_local(indent, *dst, &format!("tky_str_from_cstr({})", call_expr)),
                    ForeignTy::Unit => {
                        let _ = writeln!(self.out, "{}{};", indent, call_expr);
                        self.emit_set_local(indent, *dst, "tky_unit()");
                    }
                    ForeignTy::SlabInt | ForeignTy::Val => self.emit_set_local(indent, *dst, &call_expr),
                }
            }
            MirStmt::CallForeignTs { dst, decl_id, args, ret, env_var } => {
                let ts = self
                    .ts_decls
                    .iter()
                    .find(|d| d.id == *decl_id)
                    .expect("reachable MirTsForeignDecl must exist");
                let env_ptr = env_var
                    .as_deref()
                    .map(|s| format!("&{}", s))
                    .unwrap_or_else(|| "env".to_string());
                let non_unit_args: Vec<LocalId> = args
                    .iter()
                    .filter(|(_, fty)| *fty != ForeignTy::Unit)
                    .map(|(alocal, _)| *alocal)
                    .collect();
                let (argv_expr, arg_tys_expr) = if non_unit_args.is_empty() {
                    ("NULL".to_string(), "NULL".to_string())
                } else {
                    let id = self.fresh_id();
                    let vals: Vec<String> = non_unit_args.iter().map(|l| format!("v[{}]", l)).collect();
                    let _ = writeln!(self.out, "{}TkyVal _tsa_{}[] = {{ {} }};", indent, id, vals.join(", "));
                    (format!("_tsa_{}", id), format!("tky_ts_arg_tys_{}", ts.id))
                };
                let caps_expr = if ts.allowed_caps.is_empty() {
                    "NULL".to_string()
                } else {
                    format!("tky_ts_caps_{}", ts.id)
                };
                let _ = writeln!(
                    self.out,
                    "{}st = tky_ibex_call(ctx, {}, \"{}\", tky_ts_src_{}, \"{}\", {}, {}, {}, {}, {}, {}, {}, &tmp_out);",
                    indent,
                    env_ptr,
                    escape_c_str(&ts.filename),
                    ts.id,
                    escape_c_str(&ts.export_name),
                    non_unit_args.len(),
                    argv_expr,
                    arg_tys_expr,
                    foreign_ty_ibex_code(*ret),
                    ts.allowed_caps.len(),
                    caps_expr,
                    ts.ts_eval_error_tag
                );
                self.emit_check_status(indent, Some(*dst));
            }
            MirStmt::CapGetOp { dst, cap_slot, op_idx, env_var } => {
                let env_ptr = env_var.as_deref().map(|s| format!("&{}", s)).unwrap_or_else(|| "env".to_string());
                self.emit_set_local(indent, *dst, &format!("tky_env_get_cap_op({}, {}, {})", env_ptr, cap_slot, op_idx));
            }
            MirStmt::MakeLayerSingle { dst, cap_slot, vtable } => {
                self.emit_set_local(indent, *dst, &format!("tky_layer_single({}, v[{}])", cap_slot, vtable));
            }
            MirStmt::MakeLayerEffect { dst, cap_slot, build_fn } => {
                self.emit_set_local(indent, *dst, &format!("tky_layer_effect({}, v[{}])", cap_slot, build_fn));
            }
            MirStmt::MakeLayerScoped { dst, cap_slot, acquire_fn, release_fn, make_fn } => {
                self.emit_set_local(
                    indent,
                    *dst,
                    &format!(
                        "tky_layer_scoped({}, v[{}], v[{}], v[{}])",
                        cap_slot, acquire_fn, release_fn, make_fn
                    ),
                );
            }
            MirStmt::LayerMerge { dst, base, other } => {
                self.emit_set_local(indent, *dst, &format!("tky_layer_merge(v[{}], v[{}])", base, other));
            }
            MirStmt::WithLayerEnv { env_name, parent_env, layer, body } => {
                let parent_ptr = parent_env.as_deref().map(|s| format!("&{}", s)).unwrap_or_else(|| "env".to_string());
                let _ = writeln!(self.out, "{}TkyEnv {};", indent, env_name);
                let _ = writeln!(self.out, "{}tky_env_apply_layer(&{}, {}, v[{}]);", indent, env_name, parent_ptr, layer);
                for s in body {
                    self.emit_stmt(s, indent);
                }
            }
            MirStmt::Raise { err } => {
                if let Some(&(cid, err_local)) = self.catch_stack.last() {
                    let _ = writeln!(self.out, "{}tky_release(v[{}]); v[{}] = tky_retain(v[{}]); goto catch_{};", indent, err_local, err_local, err, cid);
                } else {
                    let _ = writeln!(self.out, "{}out->value = tky_retain(v[{}]); st = TKY_DONE_ERR; goto cleanup;", indent, err);
                }
            }
            MirStmt::If { cond, then_body, else_body, dst, then_val, else_val } => {
                let inner_indent = format!("{}    ", indent);
                let _ = writeln!(self.out, "{}if (v[{}].b) {{", indent, cond);
                for s in then_body {
                    self.emit_stmt(s, &inner_indent);
                }
                self.emit_set_local(&inner_indent, *dst, &format!("tky_retain(v[{}])", then_val));
                let _ = writeln!(self.out, "{}}} else {{", indent);
                for s in else_body {
                    self.emit_stmt(s, &inner_indent);
                }
                self.emit_set_local(&inner_indent, *dst, &format!("tky_retain(v[{}])", else_val));
                let _ = writeln!(self.out, "{}}}", indent);
            }
            MirStmt::Catch { try_body, try_val, err_local, arms, dst } => {
                let cid = self.fresh_id();
                let done_id = self.fresh_id();
                self.catch_stack.push((cid, *err_local));
                for s in try_body {
                    self.emit_stmt(s, indent);
                }
                self.catch_stack.pop();
                self.emit_set_local(indent, *dst, &format!("tky_retain(v[{}])", try_val));
                let _ = writeln!(self.out, "{}goto catch_done_{};", indent, done_id);
                let _ = writeln!(self.out, "catch_{}: {{", cid);
                let inner = format!("{}    ", indent);
                let _ = writeln!(self.out, "{}uint32_t _etag_{} = tky_box_tag(v[{}]);", inner, cid, err_local);
                for (i, arm) in arms.iter().enumerate() {
                    let kw = if i == 0 { "if" } else { "else if" };
                    match arm.error_tag {
                        Some(tag) => {
                            let _ = writeln!(self.out, "{}{} (_etag_{} == {}) {{", inner, kw, cid, tag);
                        }
                        None => {
                            let _ = writeln!(self.out, "{}{} (true) {{", inner, kw);
                        }
                    }
                    let arm_ind = format!("{}    ", inner);
                    if let Some(eb) = arm.err_bind {
                        self.emit_set_local(&arm_ind, eb, &format!("tky_retain(v[{}])", err_local));
                    }
                    for (fidx, bl) in &arm.field_binds {
                        self.emit_set_local(&arm_ind, *bl, &format!("tky_box_get(v[{}], {})", err_local, fidx));
                    }
                    for s in &arm.body {
                        self.emit_stmt(s, &arm_ind);
                    }
                    self.emit_set_local(&arm_ind, *dst, &format!("tky_retain(v[{}])", arm.result_val));
                    let _ = writeln!(self.out, "{}}}", inner);
                }
                // Unmatched error -> re-raise to outer catch or cleanup!
                let _ = writeln!(self.out, "{}else {{", inner);
                if let Some(&(outer_cid, outer_err)) = self.catch_stack.last() {
                    let _ = writeln!(self.out, "{}    tky_release(v[{}]); v[{}] = tky_retain(v[{}]); goto catch_{};", inner, outer_err, outer_err, err_local, outer_cid);
                } else {
                    let _ = writeln!(self.out, "{}    out->value = tky_retain(v[{}]); st = TKY_DONE_ERR; goto cleanup;", inner, err_local);
                }
                let _ = writeln!(self.out, "{}}}", inner);
                let _ = writeln!(self.out, "{}}}", indent);
                let _ = writeln!(self.out, "catch_done_{}: ;", done_id);
            }
            MirStmt::Match { scrutinee, arms, dst } => {
                let inner = format!("{}    ", indent);
                for (i, arm) in arms.iter().enumerate() {
                    let kw = if i == 0 { "if" } else { "else if" };
                    match &arm.cond {
                        MirPatCond::Always => {
                            let _ = writeln!(self.out, "{}{} (true) {{", indent, kw);
                        }
                        MirPatCond::IntEq(v) => {
                            let _ = writeln!(self.out, "{}{} (v[{}].i64 == {}LL) {{", indent, kw, scrutinee, v);
                        }
                        MirPatCond::BoolEq(b) => {
                            let _ = writeln!(self.out, "{}{} (v[{}].b == {}) {{", indent, kw, scrutinee, if *b { "true" } else { "false" });
                        }
                        MirPatCond::StrEq(s) => {
                            let esc = escape_c_str(s);
                            let _ = writeln!(self.out, "{}{} (strcmp(tky_str_cstr(v[{}]), \"{}\") == 0) {{", indent, kw, scrutinee, esc);
                        }
                        MirPatCond::TagEq(t) => {
                            let _ = writeln!(self.out, "{}{} (tky_box_tag(v[{}]) == {}) {{", indent, kw, scrutinee, t);
                        }
                    }
                    for (path, bl) in &arm.binds {
                        if path.is_empty() {
                            self.emit_set_local(&inner, *bl, &format!("tky_retain(v[{}])", scrutinee));
                        } else if path.len() == 1 {
                            self.emit_set_local(&inner, *bl, &format!("tky_box_get(v[{}], {})", scrutinee, path[0]));
                        } else {
                            let _ = writeln!(self.out, "{}{{ TkyVal _cur = tky_retain(v[{}]);", inner, scrutinee);
                            for idx in path {
                                let _ = writeln!(self.out, "{}  TkyVal _nxt = tky_box_get(_cur, {}); tky_release(_cur); _cur = _nxt;", inner, idx);
                            }
                            let _ = writeln!(self.out, "{}  tky_release(v[{}]); v[{}] = _cur; }}", inner, bl, bl);
                        }
                    }
                    for s in &arm.body {
                        self.emit_stmt(s, &inner);
                    }
                    self.emit_set_local(&inner, *dst, &format!("tky_retain(v[{}])", arm.result_val));
                    let _ = writeln!(self.out, "{}}}", indent);
                }
            }
        }
    }
}

fn escape_c_str(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out
}
