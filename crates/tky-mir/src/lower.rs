use crate::ir::*;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use tky_syntax::ast::*;
use tky_types::{
    CapId, CheckedWorkspace, DefId, FnInfo, PkgId, Ty, BUILTIN_IO_ERROR_TAG,
    BUILTIN_REFINEMENT_ERROR_TAG, BUILTIN_TIMEOUT_ERROR_TAG, BUILTIN_TS_EVAL_ERROR_TAG,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LowerMode {
    Main,
    MainAndExports,
    Test,
    Library,
}

pub fn sanitize_ident(s: &str) -> String {
    s.chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
        .collect()
}

pub fn fn_c_symbol(pkg: PkgId, name: &str) -> String {
    format!("tky_fn_p{}_{}", pkg, sanitize_ident(name))
}

pub fn decode_c_symbol(pkg: PkgId, name: &str) -> String {
    format!("tky_decode_p{}_{}", pkg, sanitize_ident(name))
}

pub fn layer_c_symbol(pkg: PkgId, name: &str) -> String {
    format!("tky_layer_p{}_{}", pkg, sanitize_ident(name))
}

fn ty_to_foreign(ty: &Ty) -> ForeignTy {
    match ty {
        Ty::Int => ForeignTy::Int,
        Ty::Bool => ForeignTy::Bool,
        Ty::String => ForeignTy::String,
        Ty::Unit => ForeignTy::Unit,
        Ty::Slab(_) => ForeignTy::SlabInt,
        Ty::Refined(_, inner) => ty_to_foreign(inner),
        _ => ForeignTy::Val,
    }
}

fn is_multishot_fn(ws: &CheckedWorkspace, finfo: &FnInfo) -> bool {
    finfo.effects.caps.iter().any(|c| match c {
        CapId::User(d) => ws.packages[d.pkg]
            .capabilities
            .get(&d.name)
            .map(|ci| ci.is_multishot)
            .unwrap_or(false),
        CapId::Builtin(_) => false,
    })
}

pub fn lower_workspace(ws: &CheckedWorkspace, mode: LowerMode) -> Result<MirProgram, String> {
    let mut ctx = WorkspaceLowerer {
        ws,
        functions: Vec::new(),
        closures: Vec::new(),
        next_closure_id: 0,
        next_env_id: 0,
        fn_wrappers: BTreeMap::new(),
        ts_foreign_map: BTreeMap::new(),
    };

    let mut foreign_decls = Vec::new();
    let mut ts_foreign_decls = Vec::new();
    let mut seen_foreign = BTreeSet::new();
    let mut c_sources = Vec::new();
    let mut native_libs = Vec::new();
    let mut exports = Vec::new();

    // 0. Collect foreign declarations, native sources/libs, and lower refinement boundary decoders
    for pkg in &ws.packages {
        c_sources.extend(pkg.c_sources.iter().cloned());
        native_libs.extend(pkg.native_libs.iter().cloned());
        for (fname, ff) in &pkg.foreign_fns {
            if ff.abi == ForeignAbi::Ts {
                let rel_path = ff.module_path.as_deref().unwrap_or("");
                let base_dir = ff.file.parent().unwrap_or(pkg.dir.as_path());
                let resolved_path = base_dir.join(rel_path);
                let ts_source = fs::read_to_string(&resolved_path).map_err(|e| {
                    format!(
                        "failed to read foreign ts module `{}` (resolved `{}`): {}",
                        rel_path,
                        resolved_path.display(),
                        e
                    )
                })?;
                let mut allowed_caps = Vec::new();
                for cap in &ff.effects.caps {
                    match cap {
                        CapId::Builtin(bname) if bname == "Clock" => {
                            allowed_caps.push(MirTsCapDesc {
                                name: "Clock".to_string(),
                                kind: MirTsCapKind::BuiltinClock,
                            });
                        }
                        CapId::Builtin(bname) if bname == "Io" => {
                            allowed_caps.push(MirTsCapDesc {
                                name: "Io".to_string(),
                                kind: MirTsCapKind::BuiltinIo,
                            });
                        }
                        CapId::Builtin(_) => {}
                        CapId::User(def_id) => {
                            let cinfo = &ws.packages[def_id.pkg].capabilities[&def_id.name];
                            let mut ops = Vec::new();
                            for (op_idx, (op_name, op_ty)) in cinfo.ops.iter().enumerate() {
                                let (param_tys, ret_ty) = match op_ty {
                                    Ty::Fn { params, ret, .. } => {
                                        let pts: Vec<ForeignTy> = params
                                            .iter()
                                            .filter(|p| !matches!(p, Ty::Unit))
                                            .map(ty_to_foreign)
                                            .collect();
                                        (pts, ty_to_foreign(ret))
                                    }
                                    other => (Vec::new(), ty_to_foreign(other)),
                                };
                                ops.push(MirTsCapOpDesc {
                                    name: op_name.clone(),
                                    op_idx: op_idx as u32,
                                    param_tys,
                                    ret_ty,
                                });
                            }
                            allowed_caps.push(MirTsCapDesc {
                                name: def_id.name.clone(),
                                kind: MirTsCapKind::User {
                                    cap_slot: cinfo.cap_slot,
                                    ops,
                                },
                            });
                        }
                    }
                }
                let ts_eval_error_tag = pkg
                    .errors
                    .get("TsEvalError")
                    .map(|e| e.tag)
                    .unwrap_or(BUILTIN_TS_EVAL_ERROR_TAG);
                let decl_id = ts_foreign_decls.len();
                ts_foreign_decls.push(MirTsForeignDecl {
                    id: decl_id,
                    filename: rel_path.to_string(),
                    ts_source,
                    export_name: ff.symbol.clone(),
                    params: ff.params.iter().map(ty_to_foreign).collect(),
                    ret: ty_to_foreign(&ff.ret),
                    allowed_caps,
                    ts_eval_error_tag,
                });
                ctx.ts_foreign_map.insert((pkg.pkg_id, fname.clone()), decl_id);
            } else if seen_foreign.insert(ff.symbol.clone()) {
                foreign_decls.push(MirForeignDecl {
                    c_symbol: ff.symbol.clone(),
                    params: ff.params.iter().map(ty_to_foreign).collect(),
                    ret: ty_to_foreign(&ff.ret),
                });
            }
        }
        // Generate boundary validation decoders `Amount.decode`
        for (rname, refi) in &pkg.refinements {
            let sym = decode_c_symbol(pkg.pkg_id, rname);
            let mut fl = FnLowerer::new(&mut ctx, Some(pkg.pkg_id), &pkg.imports, false);
            fl.vars.insert("self".to_string(), MirPlace::Param(0));
            let cond = fl.lower_expr(&refi.predicate, None)?;
            let dst = fl.alloc_local();
            let saved = std::mem::take(&mut fl.stmts);

            // then: return self
            let ok_val = fl.alloc_local();
            fl.emit(MirStmt::AssignCopy { dst: ok_val, src: MirPlace::Param(0) });
            let then_body = std::mem::take(&mut fl.stmts);

            // else: raise RefinementError { message = "..." }
            let msg = fl.alloc_local();
            fl.emit(MirStmt::ConstString {
                dst: msg,
                value: format!("refinement check failed for `{}`", rname),
            });
            let err_box = fl.alloc_local();
            fl.emit(MirStmt::MakeBox {
                dst: err_box,
                kind: BoxKind::Error,
                tag: BUILTIN_REFINEMENT_ERROR_TAG,
                fields: vec![msg],
            });
            fl.emit(MirStmt::Raise { err: err_box });
            let else_val = fl.alloc_local();
            fl.emit(MirStmt::ConstUnit { dst: else_val });
            let else_body = std::mem::replace(&mut fl.stmts, saved);

            fl.emit(MirStmt::If {
                cond,
                then_body,
                else_body,
                dst,
                then_val: ok_val,
                else_val,
            });
            let mir_fn = fl.finish_fn(sym, vec!["arg_0".to_string()], dst);
            ctx.functions.push(mir_fn);
        }
    }

    // 1. Lower all layer builders
    for pkg in &ws.packages {
        for (lname, linfo) in &pkg.layers {
            let cap_def = match &linfo.provides {
                CapId::User(d) => d.clone(),
                CapId::Builtin(_) => continue,
            };
            let cap_info = &ws.packages[cap_def.pkg].capabilities[&cap_def.name];
            let op_order: Vec<String> = cap_info.ops.iter().map(|(n, _)| n.clone()).collect();
            let mut fl = FnLowerer::new(&mut ctx, Some(pkg.pkg_id), &pkg.imports, false);
            fl.active_cap_op_order = Some(op_order);
            let layer_local = match &linfo.kind {
                LayerKind::Pure { ops } => {
                    let mut op_locals = Vec::new();
                    for (op_name, _) in &cap_info.ops {
                        let op_impl = ops.iter().find(|o| &o.name == op_name).unwrap();
                        let v = fl.lower_expr(&op_impl.body, None)?;
                        op_locals.push(v);
                    }
                    let vtable = fl.alloc_local();
                    fl.emit(MirStmt::MakeBox {
                        dst: vtable,
                        kind: BoxKind::Record,
                        tag: 0,
                        fields: op_locals,
                    });
                    let ll = fl.alloc_local();
                    fl.emit(MirStmt::MakeLayerSingle {
                        dst: ll,
                        cap_slot: cap_info.cap_slot,
                        vtable,
                    });
                    ll
                }
                LayerKind::Effect { body } => {
                    let thunk_expr = Expr::Lambda {
                        params: vec![Param {
                            name: "_".to_string(),
                            ty: Some(TypeExpr::Unit(body.span())),
                            span: body.span(),
                        }],
                        body: Box::new(body.clone()),
                        span: body.span(),
                    };
                    let build_fn = fl.lower_expr(&thunk_expr, None)?;
                    let ll = fl.alloc_local();
                    fl.emit(MirStmt::MakeLayerEffect {
                        dst: ll,
                        cap_slot: cap_info.cap_slot,
                        build_fn,
                    });
                    ll
                }
                LayerKind::Scoped {
                    acquire,
                    release,
                    make,
                } => {
                    let acq_thunk_expr = Expr::Lambda {
                        params: vec![Param {
                            name: "_".to_string(),
                            ty: Some(TypeExpr::Unit(acquire.span())),
                            span: acquire.span(),
                        }],
                        body: acquire.clone(),
                        span: acquire.span(),
                    };
                    let acquire_fn = fl.lower_expr(&acq_thunk_expr, None)?;
                    let release_fn = fl.lower_expr(release, None)?;
                    let make_fn = fl.lower_expr(make, None)?;
                    let ll = fl.alloc_local();
                    fl.emit(MirStmt::MakeLayerScoped {
                        dst: ll,
                        cap_slot: cap_info.cap_slot,
                        acquire_fn,
                        release_fn,
                        make_fn,
                    });
                    ll
                }
            };
            let mir_fn = fl.finish_fn(layer_c_symbol(pkg.pkg_id, lname), Vec::new(), layer_local);
            ctx.functions.push(mir_fn);
        }
    }

    // 2. Lower all regular functions (selective CPS for multishot functions!)
    let mut main_entry: Option<String> = None;
    for pkg in &ws.packages {
        for (fname, finfo) in &pkg.functions {
            let sym = fn_c_symbol(pkg.pkg_id, fname);
            let is_ms = is_multishot_fn(ws, finfo);
            if pkg.is_main && fname == "main" {
                main_entry = Some(sym.clone());
            }
            if !pkg.is_std && finfo.vis != Visibility::Private && !is_ms && fname != "main" {
                exports.push(MirExport {
                    pkg_path: pkg.path.clone(),
                    fn_name: fname.clone(),
                    c_symbol: sym.clone(),
                    param_count: finfo.params.len(),
                });
            }
            let mut fl = FnLowerer::new(&mut ctx, Some(pkg.pkg_id), &pkg.imports, false);
            let mut param_names = Vec::new();
            for (idx, (pname, pty)) in finfo.params.iter().enumerate() {
                param_names.push(format!("arg_{}", idx));
                if pname != "_" {
                    fl.vars.insert(pname.clone(), MirPlace::Param(idx));
                    fl.var_named_ty.insert(pname.clone(), pty.clone());
                }
            }
            fl.emit(MirStmt::Safepoint);
            let ret = if is_ms {
                let k_idx = finfo.params.len();
                param_names.push(format!("arg_{}", k_idx));
                let k_local = fl.alloc_local();
                fl.emit(MirStmt::AssignCopy { dst: k_local, src: MirPlace::Param(k_idx) });
                fl.lower_expr_cps(&finfo.body, k_local, None)?
            } else {
                fl.lower_expr(&finfo.body, None)?
            };
            let mir_fn = fl.finish_fn(sym, param_names, ret);
            ctx.functions.push(mir_fn);
        }
    }

    let entry_fn = match mode {
        LowerMode::Library => {
            // Library-only build: no main required
            String::new()
        }
        LowerMode::Main | LowerMode::MainAndExports => {
            let main_sym = main_entry.ok_or_else(|| "no `main` function found in an `is_main true` package".to_string())?;
            // Create standard 0-arg entry wrapper matching TkyMainFn
            let main_pkg = ws.packages.iter().find(|p| p.is_main && p.functions.contains_key("main")).unwrap();
            let main_params_len = main_pkg.functions["main"].params.len();
            let mut fl = FnLowerer::new(&mut ctx, Some(main_pkg.pkg_id), &main_pkg.imports, false);
            let mut call_args = Vec::new();
            if main_params_len == 1 {
                let u = fl.alloc_local();
                fl.emit(MirStmt::ConstUnit { dst: u });
                call_args.push(u);
            }
            let res = fl.alloc_local();
            fl.emit(MirStmt::CallDirect {
                dst: res,
                symbol: main_sym,
                args: call_args,
                env_var: None,
            });
            let entry_sym = "tky_entry_main".to_string();
            let mir_fn = fl.finish_fn(entry_sym.clone(), Vec::new(), res);
            ctx.functions.push(mir_fn);
            entry_sym
        }
        LowerMode::Test => {
            let mut test_syms = Vec::new();
            for (idx, t) in ws.tests.iter().enumerate() {
                let tsym = format!("tky_test_{}", idx);
                let cur_pkg = if t.is_blackbox { None } else { Some(t.pkg) };
                let mut fl = FnLowerer::new(&mut ctx, cur_pkg, &t.imports, false);
                fl.emit(MirStmt::Safepoint);
                let ret = fl.lower_expr(&t.body, None)?;
                let mir_fn = fl.finish_fn(tsym.clone(), Vec::new(), ret);
                ctx.functions.push(mir_fn);
                test_syms.push((tsym, t.name.clone(), t.is_blackbox));
            }

            let empty_imports = BTreeMap::new();
            let mut fl = FnLowerer::new(&mut ctx, None, &empty_imports, false);
            for (tsym, tname, is_bb) in test_syms {
                let r = fl.alloc_local();
                fl.emit(MirStmt::CallDirect {
                    dst: r,
                    symbol: tsym,
                    args: Vec::new(),
                    env_var: None,
                });
                fl.emit(MirStmt::Release(r));
                let kind_label = if is_bb { "blackbox" } else { "whitebox" };
                let msg = fl.alloc_local();
                fl.emit(MirStmt::ConstString {
                    dst: msg,
                    value: format!("PASS [{}] {}", kind_label, tname),
                });
                let p_res = fl.alloc_local();
                fl.emit(MirStmt::CallBuiltin {
                    dst: p_res,
                    builtin: BuiltinOp::IoPrintln,
                    args: vec![msg],
                    env_var: None,
                });
                fl.emit(MirStmt::Release(msg));
            }
            let done = fl.alloc_local();
            fl.emit(MirStmt::ConstUnit { dst: done });
            let entry_sym = "tky_entry_tests".to_string();
            let mir_fn = fl.finish_fn(entry_sym.clone(), Vec::new(), done);
            ctx.functions.push(mir_fn);
            entry_sym
        }
    };

    let mut program = MirProgram {
        module_name: ws.module_name.clone(),
        functions: ctx.functions,
        closures: ctx.closures,
        foreign_decls,
        ts_foreign_decls,
        exports,
        c_sources,
        native_libs,
        entry_fn,
    };
    let keep_exports = matches!(mode, LowerMode::Library | LowerMode::MainAndExports);
    crate::dce::eliminate_dead_code(&mut program, keep_exports);
    Ok(program)
}

struct WorkspaceLowerer<'a> {
    ws: &'a CheckedWorkspace,
    functions: Vec<MirFn>,
    closures: Vec<MirClosureFn>,
    next_closure_id: usize,
    next_env_id: usize,
    fn_wrappers: BTreeMap<(PkgId, String), String>,
    ts_foreign_map: BTreeMap<(PkgId, String), usize>,
}

impl<'a> WorkspaceLowerer<'a> {
    fn get_or_create_fn_wrapper(&mut self, pkg: PkgId, name: &str) -> String {
        let key = (pkg, name.to_string());
        if let Some(sym) = self.fn_wrappers.get(&key) {
            return sym.clone();
        }
        let finfo = &self.ws.packages[pkg].functions[name];
        let param_count = finfo.params.len();
        let wrap_sym = format!("tky_wrap_p{}_{}", pkg, sanitize_ident(name));
        let target_sym = fn_c_symbol(pkg, name);

        let mut body = Vec::new();
        let mut args = Vec::new();
        for i in 0..param_count {
            body.push(MirStmt::AssignCopy { dst: i, src: MirPlace::Param(i) });
            args.push(i);
        }
        let ret = param_count;
        body.push(MirStmt::CallDirect {
            dst: ret,
            symbol: target_sym,
            args,
            env_var: None,
        });

        self.closures.push(MirClosureFn {
            symbol: wrap_sym.clone(),
            capture_count: 0,
            param_count,
            locals_count: param_count + 1,
            body,
            ret_local: ret,
        });
        self.fn_wrappers.insert(key, wrap_sym.clone());
        wrap_sym
    }
}

struct FnLowerer<'a, 'b> {
    ctx: &'b mut WorkspaceLowerer<'a>,
    current_pkg: Option<PkgId>,
    imports: &'b BTreeMap<String, PkgId>,
    locals_count: usize,
    stmts: Vec<MirStmt>,
    vars: BTreeMap<String, MirPlace>,
    var_named_ty: BTreeMap<String, Ty>,
    active_cap_op_order: Option<Vec<String>>,
    _is_closure: bool,
}

impl<'a, 'b> FnLowerer<'a, 'b> {
    fn new(
        ctx: &'b mut WorkspaceLowerer<'a>,
        current_pkg: Option<PkgId>,
        imports: &'b BTreeMap<String, PkgId>,
        is_closure: bool,
    ) -> Self {
        Self {
            ctx,
            current_pkg,
            imports,
            locals_count: 0,
            stmts: Vec::new(),
            vars: BTreeMap::new(),
            var_named_ty: BTreeMap::new(),
            active_cap_op_order: None,
            _is_closure: is_closure,
        }
    }

    fn alloc_local(&mut self) -> LocalId {
        let id = self.locals_count;
        self.locals_count += 1;
        id
    }

    fn emit(&mut self, stmt: MirStmt) {
        self.stmts.push(stmt);
    }

    fn finish_fn(self, symbol: String, params: Vec<String>, ret_local: LocalId) -> MirFn {
        MirFn {
            symbol,
            params,
            locals_count: self.locals_count,
            body: self.stmts,
            ret_local,
        }
    }

    fn finish_closure(
        self,
        symbol: String,
        capture_count: usize,
        param_count: usize,
        ret_local: LocalId,
    ) -> MirClosureFn {
        MirClosureFn {
            symbol,
            capture_count,
            param_count,
            locals_count: self.locals_count,
            body: self.stmts,
            ret_local,
        }
    }

    fn find_adt_variant(&self, q: &QualifiedName) -> Option<(u32, Vec<Ty>)> {
        let mut pids = Vec::new();
        if let Some(pid) = self.resolve_pkg(q) {
            pids.push(pid);
        }
        if q.alias.is_none() {
            for alias in ["option", "result"] {
                if let Some(&spid) = self.imports.get(alias) {
                    if !pids.contains(&spid) {
                        pids.push(spid);
                    }
                }
            }
        }
        for pid in pids {
            for adt in self.ctx.ws.packages[pid].adts.values() {
                if let Some(v) = adt.variants.iter().find(|v| v.name == q.name) {
                    return Some((v.tag, v.fields.clone()));
                }
            }
        }
        None
    }

    fn resolve_pkg(&self, q: &QualifiedName) -> Option<PkgId> {
        if let Some(alias) = &q.alias {
            self.imports.get(alias).copied()
        } else {
            self.current_pkg
        }
    }

    fn lower_expr(&mut self, expr: &Expr, env_var: Option<&str>) -> Result<LocalId, String> {
        match expr {
            Expr::Int(v, _) => {
                let d = self.alloc_local();
                self.emit(MirStmt::ConstInt { dst: d, value: *v });
                Ok(d)
            }
            Expr::Bool(b, _) => {
                let d = self.alloc_local();
                self.emit(MirStmt::ConstBool { dst: d, value: *b });
                Ok(d)
            }
            Expr::String(s, _) => {
                let d = self.alloc_local();
                self.emit(MirStmt::ConstString { dst: d, value: s.clone() });
                Ok(d)
            }
            Expr::Unit(_) => {
                let d = self.alloc_local();
                self.emit(MirStmt::ConstUnit { dst: d });
                Ok(d)
            }
            Expr::Var(q) => {
                if q.alias.is_none() {
                    if let Some(place) = self.vars.get(&q.name).cloned() {
                        let d = self.alloc_local();
                        self.emit(MirStmt::AssignCopy { dst: d, src: place });
                        return Ok(d);
                    }
                }
                let pid = self.resolve_pkg(q).ok_or_else(|| format!("unresolved var `{}`", q.name))?;
                let pkg = &self.ctx.ws.packages[pid];

                // Layer value -> call layer builder
                if pkg.layers.contains_key(&q.name) {
                    let d = self.alloc_local();
                    self.emit(MirStmt::CallDirect {
                        dst: d,
                        symbol: layer_c_symbol(pid, &q.name),
                        args: Vec::new(),
                        env_var: env_var.map(|s| s.to_string()),
                    });
                    return Ok(d);
                }

                // Zero-arg error constructor
                if let Some(err) = pkg.errors.get(&q.name) {
                    let d = self.alloc_local();
                    self.emit(MirStmt::MakeBox {
                        dst: d,
                        kind: BoxKind::Error,
                        tag: err.tag,
                        fields: Vec::new(),
                    });
                    return Ok(d);
                }

                // Zero-arg ADT constructor
                if let Some((tag, fields)) = self.find_adt_variant(q) {
                    if fields.is_empty() {
                        let d = self.alloc_local();
                        self.emit(MirStmt::MakeBox {
                            dst: d,
                            kind: BoxKind::Adt,
                            tag,
                            fields: Vec::new(),
                        });
                        return Ok(d);
                    }
                }

                // First-class function value -> wrap as closure
                if pkg.functions.contains_key(&q.name) {
                    let wrap_sym = self.ctx.get_or_create_fn_wrapper(pid, &q.name);
                    let d = self.alloc_local();
                    self.emit(MirStmt::MakeClosure {
                        dst: d,
                        fn_symbol: wrap_sym,
                        captures: Vec::new(),
                    });
                    return Ok(d);
                }

                Err(format!("cannot lower var `{}`", q.name))
            }
            Expr::CapOp { cap, op, .. } => {
                let pid = self.resolve_pkg(cap).ok_or_else(|| format!("unresolved cap `{}`", cap.name))?;
                let cap_info = &self.ctx.ws.packages[pid].capabilities[&cap.name];
                let op_idx = cap_info.ops.iter().position(|(n, _)| n == op).unwrap() as u32;
                let d = self.alloc_local();
                self.emit(MirStmt::CapGetOp {
                    dst: d,
                    cap_slot: cap_info.cap_slot,
                    op_idx,
                    env_var: env_var.map(|s| s.to_string()),
                });
                Ok(d)
            }
            Expr::OpTable { ops, .. } => {
                let order = self
                    .active_cap_op_order
                    .clone()
                    .ok_or_else(|| "operation map `{ op = ... }` used outside layer context".to_string())?;
                let mut op_locals = Vec::with_capacity(order.len());
                for op_name in &order {
                    let op_impl = ops
                        .iter()
                        .find(|o| &o.name == op_name)
                        .ok_or_else(|| format!("missing operation `{}` in operation map", op_name))?;
                    let v = self.lower_expr(&op_impl.body, env_var)?;
                    op_locals.push(v);
                }
                let d = self.alloc_local();
                self.emit(MirStmt::MakeBox {
                    dst: d,
                    kind: BoxKind::Record,
                    tag: 0,
                    fields: op_locals,
                });
                Ok(d)
            }
            Expr::RecordLit { name, fields, .. } => {
                if name.alias.is_none()
                    && (name.name == "IoError"
                        || name.name == "RefinementError"
                        || name.name == "TsEvalError"
                        || name.name == "TimeoutError")
                {
                    let is_user_defined = self
                        .resolve_pkg(name)
                        .map(|pid| self.ctx.ws.packages[pid].errors.contains_key(&name.name))
                        .unwrap_or(false);
                    if !is_user_defined {
                        let tag = match name.name.as_str() {
                            "IoError" => BUILTIN_IO_ERROR_TAG,
                            "TsEvalError" => BUILTIN_TS_EVAL_ERROR_TAG,
                            "TimeoutError" => BUILTIN_TIMEOUT_ERROR_TAG,
                            _ => BUILTIN_REFINEMENT_ERROR_TAG,
                        };
                        let (_, fexpr) = fields.iter().find(|(n, _)| n == "message").unwrap();
                        let msg_local = self.lower_expr(fexpr, env_var)?;
                        let d = self.alloc_local();
                        self.emit(MirStmt::MakeBox {
                            dst: d,
                            kind: BoxKind::Error,
                            tag,
                            fields: vec![msg_local],
                        });
                        return Ok(d);
                    }
                }
                let pid = self.resolve_pkg(name).ok_or_else(|| format!("unresolved record/error `{}`", name.name))?;
                let pkg = &self.ctx.ws.packages[pid];
                if let Some(rec) = pkg.records.get(&name.name) {
                    let rec_fields: Vec<String> = rec.fields.iter().map(|(n, _)| n.clone()).collect();
                    let mut field_locals = Vec::new();
                    for fname in rec_fields {
                        let (_, fexpr) = fields.iter().find(|(n, _)| n == &fname).unwrap();
                        field_locals.push(self.lower_expr(fexpr, env_var)?);
                    }
                    let d = self.alloc_local();
                    self.emit(MirStmt::MakeBox {
                        dst: d,
                        kind: BoxKind::Record,
                        tag: 0,
                        fields: field_locals,
                    });
                    return Ok(d);
                }
                if let Some(err) = pkg.errors.get(&name.name) {
                    let tag = err.tag;
                    let err_fields: Vec<String> = err.fields.iter().map(|(n, _)| n.clone()).collect();
                    let mut field_locals = Vec::new();
                    for fname in err_fields {
                        let (_, fexpr) = fields.iter().find(|(n, _)| n == &fname).unwrap();
                        field_locals.push(self.lower_expr(fexpr, env_var)?);
                    }
                    let d = self.alloc_local();
                    self.emit(MirStmt::MakeBox {
                        dst: d,
                        kind: BoxKind::Error,
                        tag,
                        fields: field_locals,
                    });
                    return Ok(d);
                }
                Err(format!("unknown record/error `{}`", name.name))
            }
            Expr::FieldAccess { target, field, .. } => {
                let target_local = self.lower_expr(target, env_var)?;
                let idx = self.resolve_field_index(target, field)?;
                let d = self.alloc_local();
                self.emit(MirStmt::BoxGet { dst: d, target: target_local, index: idx });
                Ok(d)
            }
            Expr::Tuple(es, _) => {
                let mut locals = Vec::new();
                for e in es {
                    locals.push(self.lower_expr(e, env_var)?);
                }
                let d = self.alloc_local();
                self.emit(MirStmt::MakeBox {
                    dst: d,
                    kind: BoxKind::Tuple,
                    tag: 0,
                    fields: locals,
                });
                Ok(d)
            }
            Expr::List(es, _) => {
                let mut locals = Vec::new();
                for e in es {
                    locals.push(self.lower_expr(e, env_var)?);
                }
                let d = self.alloc_local();
                self.emit(MirStmt::MakeList { dst: d, elems: locals });
                Ok(d)
            }
            Expr::Block(stmts, _) => {
                let saved_vars = self.vars.clone();
                let saved_tys = self.var_named_ty.clone();
                let mut last = None;
                for stmt in stmts {
                    match stmt {
                        Stmt::Let { pat, value, .. } => {
                            let val_local = self.lower_expr(value, env_var)?;
                            let inferred_rec = self.infer_expr_record_ty(value);
                            self.bind_pattern_mir(pat, val_local, inferred_rec)?;
                            last = None;
                        }
                        Stmt::Expr(e) => {
                            last = Some(self.lower_expr(e, env_var)?);
                        }
                    }
                }
                self.vars = saved_vars;
                self.var_named_ty = saved_tys;
                match last {
                    Some(l) => Ok(l),
                    None => {
                        let d = self.alloc_local();
                        self.emit(MirStmt::ConstUnit { dst: d });
                        Ok(d)
                    }
                }
            }
            Expr::Lambda { params, body, .. } => {
                // Find free variables from outer `self.vars`
                let mut bound: BTreeSet<String> = params.iter().map(|p| p.name.clone()).collect();
                let mut free_names: Vec<String> = Vec::new();
                let mut seen_free: BTreeSet<String> = BTreeSet::new();
                collect_free_vars(body, &mut bound, &self.vars, &mut seen_free, &mut free_names);

                let mut cap_locals = Vec::new();
                let mut cap_tys = Vec::new();
                for name in &free_names {
                    let place = self.vars[name].clone();
                    let l = self.alloc_local();
                    self.emit(MirStmt::AssignCopy { dst: l, src: place });
                    cap_locals.push(l);
                    cap_tys.push(self.var_named_ty.get(name).cloned());
                }

                let cid = self.ctx.next_closure_id;
                self.ctx.next_closure_id += 1;
                let csym = format!("tky_lam_{}", cid);

                let cur_pkg = self.current_pkg;
                let imports = self.imports;
                let inherited_op_order = self.active_cap_op_order.clone();
                let mut cl = FnLowerer::new(self.ctx, cur_pkg, imports, true);
                cl.active_cap_op_order = inherited_op_order;
                for (i, name) in free_names.iter().enumerate() {
                    cl.vars.insert(name.clone(), MirPlace::Capture(i));
                    if let Some(Some(dt)) = cap_tys.get(i) {
                        cl.var_named_ty.insert(name.clone(), dt.clone());
                    }
                }
                for (i, p) in params.iter().enumerate() {
                    if p.name != "_" {
                        cl.vars.insert(p.name.clone(), MirPlace::Param(i));
                    }
                }
                cl.emit(MirStmt::Safepoint);
                let ret = cl.lower_expr(body, None)?;
                let closure_fn = cl.finish_closure(csym.clone(), free_names.len(), params.len(), ret);
                self.ctx.closures.push(closure_fn);

                let d = self.alloc_local();
                self.emit(MirStmt::MakeClosure {
                    dst: d,
                    fn_symbol: csym,
                    captures: cap_locals,
                });
                Ok(d)
            }
            Expr::App { callee, args, .. } => self.lower_app(callee, args, env_var),
            Expr::Unary { op, expr, .. } => {
                let v = self.lower_expr(expr, env_var)?;
                let d = self.alloc_local();
                self.emit(MirStmt::Unary { dst: d, op: *op, operand: v });
                Ok(d)
            }
            Expr::Binary { op, lhs, rhs, .. } => {
                let l = self.lower_expr(lhs, env_var)?;
                let r = self.lower_expr(rhs, env_var)?;
                let d = self.alloc_local();
                self.emit(MirStmt::Binary { dst: d, op: *op, lhs: l, rhs: r });
                Ok(d)
            }
            Expr::If { cond, then_branch, else_branch, .. } => {
                let c = self.lower_expr(cond, env_var)?;
                let dst = self.alloc_local();

                let saved = std::mem::take(&mut self.stmts);
                let then_val = self.lower_expr(then_branch, env_var)?;
                let then_body = std::mem::take(&mut self.stmts);

                let else_val = self.lower_expr(else_branch, env_var)?;
                let else_body = std::mem::replace(&mut self.stmts, saved);

                self.emit(MirStmt::If {
                    cond: c,
                    then_body,
                    else_body,
                    dst,
                    then_val,
                    else_val,
                });
                Ok(dst)
            }
            Expr::Raise { expr, .. } => {
                let e = self.lower_expr(expr, env_var)?;
                self.emit(MirStmt::Raise { err: e });
                let d = self.alloc_local();
                self.emit(MirStmt::ConstUnit { dst: d });
                Ok(d)
            }
            Expr::Catch { expr, arms, .. } => {
                let dst = self.alloc_local();
                let err_local = self.alloc_local();

                let saved = std::mem::take(&mut self.stmts);
                let try_val = self.lower_expr(expr, env_var)?;
                let try_body = std::mem::take(&mut self.stmts);

                let mut mir_arms = Vec::new();
                for arm in arms {
                    let saved_vars = self.vars.clone();
                    let (error_tag, err_bind, field_binds) = match &arm.pat {
                        Pattern::Wildcard(_) => (None, None, Vec::new()),
                        Pattern::Var(v, _) => {
                            let bl = self.alloc_local();
                            self.vars.insert(v.clone(), MirPlace::Local(bl));
                            (None, Some(bl), Vec::new())
                        }
                        Pattern::Record { name, fields, .. } => {
                            let (tag, einfo_fields) = if name.alias.is_none()
                                && (name.name == "RefinementError"
                                    || name.name == "IoError"
                                    || name.name == "TsEvalError"
                                    || name.name == "TimeoutError")
                            {
                                let builtin_tag = match name.name.as_str() {
                                    "IoError" => BUILTIN_IO_ERROR_TAG,
                                    "TsEvalError" => BUILTIN_TS_EVAL_ERROR_TAG,
                                    "TimeoutError" => BUILTIN_TIMEOUT_ERROR_TAG,
                                    _ => BUILTIN_REFINEMENT_ERROR_TAG,
                                };
                                if let Some(pid) = self.resolve_pkg(name) {
                                    if let Some(ei) = self.ctx.ws.packages[pid].errors.get(&name.name) {
                                        (ei.tag, ei.fields.clone())
                                    } else {
                                        (builtin_tag, vec![("message".to_string(), Ty::String)])
                                    }
                                } else {
                                    (builtin_tag, vec![("message".to_string(), Ty::String)])
                                }
                            } else {
                                let pid = self.resolve_pkg(name).unwrap();
                                let einfo = &self.ctx.ws.packages[pid].errors[&name.name];
                                (einfo.tag, einfo.fields.clone())
                            };
                            let mut fbinds = Vec::new();
                            for (fname, subpat) in fields {
                                let idx = einfo_fields.iter().position(|(n, _)| n == fname).unwrap() as u32;
                                let bl = self.alloc_local();
                                fbinds.push((idx, bl));
                                match subpat {
                                    Some(Pattern::Var(v, _)) => {
                                        self.vars.insert(v.clone(), MirPlace::Local(bl));
                                    }
                                    None => {
                                        self.vars.insert(fname.clone(), MirPlace::Local(bl));
                                    }
                                    _ => {}
                                }
                            }
                            (Some(tag), None, fbinds)
                        }
                        Pattern::Ctor { name, .. } => {
                            let tag = if name.alias.is_none()
                                && (name.name == "RefinementError"
                                    || name.name == "IoError"
                                    || name.name == "TsEvalError"
                                    || name.name == "TimeoutError")
                            {
                                let builtin_tag = match name.name.as_str() {
                                    "IoError" => BUILTIN_IO_ERROR_TAG,
                                    "TsEvalError" => BUILTIN_TS_EVAL_ERROR_TAG,
                                    "TimeoutError" => BUILTIN_TIMEOUT_ERROR_TAG,
                                    _ => BUILTIN_REFINEMENT_ERROR_TAG,
                                };
                                self.resolve_pkg(name)
                                    .and_then(|pid| self.ctx.ws.packages[pid].errors.get(&name.name))
                                    .map(|e| e.tag)
                                    .unwrap_or(builtin_tag)
                            } else {
                                let pid = self.resolve_pkg(name).unwrap();
                                self.ctx.ws.packages[pid].errors[&name.name].tag
                            };
                            (Some(tag), None, Vec::new())
                        }
                        _ => (None, None, Vec::new()),
                    };

                    let res_val = self.lower_expr(&arm.body, env_var)?;
                    let arm_body = std::mem::take(&mut self.stmts);
                    self.vars = saved_vars;
                    mir_arms.push(MirCatchArm {
                        error_tag,
                        err_bind,
                        field_binds,
                        body: arm_body,
                        result_val: res_val,
                    });
                }

                self.stmts = saved;
                self.emit(MirStmt::Catch {
                    try_body,
                    try_val,
                    err_local,
                    arms: mir_arms,
                    dst,
                });
                Ok(dst)
            }
            Expr::Match { scrutinee, arms, .. } => {
                let scrut_local = self.lower_expr(scrutinee, env_var)?;
                let dst = self.alloc_local();
                let saved = std::mem::take(&mut self.stmts);

                let mut mir_arms = Vec::new();
                for arm in arms {
                    let saved_vars = self.vars.clone();
                    let mut binds = Vec::new();
                    let cond = self.lower_match_pattern(&arm.pat, &mut binds)?;
                    let res_val = self.lower_expr(&arm.body, env_var)?;
                    let arm_body = std::mem::take(&mut self.stmts);
                    self.vars = saved_vars;
                    mir_arms.push(MirMatchArm {
                        cond,
                        binds,
                        body: arm_body,
                        result_val: res_val,
                    });
                }

                self.stmts = saved;
                self.emit(MirStmt::Match {
                    scrutinee: scrut_local,
                    arms: mir_arms,
                    dst,
                });
                Ok(dst)
            }
            Expr::Provide { layer, body, span } => {
                let layer_local = self.lower_expr(layer, env_var)?;
                let body_thunk_expr = Expr::Lambda {
                    params: vec![Param {
                        name: "_".to_string(),
                        ty: Some(TypeExpr::Unit(*span)),
                        span: *span,
                    }],
                    body: body.clone(),
                    span: *span,
                };
                let body_thunk = self.lower_expr(&body_thunk_expr, env_var)?;
                let dst = self.alloc_local();
                self.emit(MirStmt::CallBuiltin {
                    dst,
                    builtin: BuiltinOp::LayerProvide,
                    args: vec![layer_local, body_thunk],
                    env_var: env_var.map(|s| s.to_string()),
                });
                Ok(dst)
            }
            Expr::ProvideMerge { base, other, .. } => {
                let b = self.lower_expr(base, env_var)?;
                let o = self.lower_expr(other, env_var)?;
                let d = self.alloc_local();
                self.emit(MirStmt::LayerMerge { dst: d, base: b, other: o });
                Ok(d)
            }
            Expr::Handle { body, op_arms, return_arm, .. } => {
                self.lower_handle(body, op_arms, return_arm.as_ref(), env_var)
            }
        }
    }

    fn lower_handle(
        &mut self,
        body: &Expr,
        op_arms: &[HandleOpArm],
        return_arm: Option<&(String, Box<Expr>)>,
        env_var: Option<&str>,
    ) -> Result<LocalId, String> {
        // Group handler arms by capability DefId
        let mut by_cap: BTreeMap<DefId, Vec<&HandleOpArm>> = BTreeMap::new();
        for arm in op_arms {
            let pid = self.resolve_pkg(&arm.cap).ok_or_else(|| format!("unresolved cap `{}`", arm.cap.name))?;
            let cap_id = self.ctx.ws.packages[pid].capabilities[&arm.cap.name].id.clone();
            by_cap.entry(cap_id).or_default().push(arm);
        }

        // Build TkyLayer for each handled capability
        let mut combined_layer: Option<LocalId> = None;
        for (cap_id, arms) in by_cap {
            let cap_info = self.ctx.ws.packages[cap_id.pkg].capabilities[&cap_id.name].clone();
            let mut op_closures = Vec::new();
            for (op_name, _) in &cap_info.ops {
                let arm = arms
                    .iter()
                    .find(|a| &a.op == op_name)
                    .ok_or_else(|| format!("missing handle arm for `{}.{}`", cap_id.name, op_name))?;
                // Compile handler arm as a closure taking (params..., k_param)
                let mut bound: BTreeSet<String> = arm.params.iter().cloned().collect();
                bound.insert(arm.k_param.clone());
                let mut free_names = Vec::new();
                let mut seen = BTreeSet::new();
                collect_free_vars(&arm.body, &mut bound, &self.vars, &mut seen, &mut free_names);

                let mut cap_locals = Vec::new();
                let mut cap_tys = Vec::new();
                for name in &free_names {
                    let place = self.vars[name].clone();
                    let l = self.alloc_local();
                    self.emit(MirStmt::AssignCopy { dst: l, src: place });
                    cap_locals.push(l);
                    cap_tys.push(self.var_named_ty.get(name).cloned());
                }

                let cid = self.ctx.next_closure_id;
                self.ctx.next_closure_id += 1;
                let csym = format!("tky_hdl_{}", cid);

                let cur_pkg = self.current_pkg;
                let imports = self.imports;
                let inherited_op_order = self.active_cap_op_order.clone();
                let mut cl = FnLowerer::new(self.ctx, cur_pkg, imports, true);
                cl.active_cap_op_order = inherited_op_order;
                for (i, name) in free_names.iter().enumerate() {
                    cl.vars.insert(name.clone(), MirPlace::Capture(i));
                    if let Some(Some(dt)) = cap_tys.get(i) {
                        cl.var_named_ty.insert(name.clone(), dt.clone());
                    }
                }
                for (i, p) in arm.params.iter().enumerate() {
                    if p != "_" {
                        cl.vars.insert(p.clone(), MirPlace::Param(i));
                    }
                }
                let k_idx = arm.params.len();
                if arm.k_param != "_" {
                    cl.vars.insert(arm.k_param.clone(), MirPlace::Param(k_idx));
                }
                cl.emit(MirStmt::Safepoint);
                let ret = cl.lower_expr(&arm.body, None)?;
                let closure_fn = cl.finish_closure(csym.clone(), free_names.len(), k_idx + 1, ret);
                self.ctx.closures.push(closure_fn);

                let c_local = self.alloc_local();
                self.emit(MirStmt::MakeClosure {
                    dst: c_local,
                    fn_symbol: csym,
                    captures: cap_locals,
                });
                op_closures.push(c_local);
            }

            let vtable = self.alloc_local();
            self.emit(MirStmt::MakeBox {
                dst: vtable,
                kind: BoxKind::Record,
                tag: 0,
                fields: op_closures,
            });
            let layer_local = self.alloc_local();
            self.emit(MirStmt::MakeLayerSingle {
                dst: layer_local,
                cap_slot: cap_info.cap_slot,
                vtable,
            });
            combined_layer = Some(match combined_layer {
                None => layer_local,
                Some(prev) => {
                    let merged = self.alloc_local();
                    self.emit(MirStmt::LayerMerge { dst: merged, base: prev, other: layer_local });
                    merged
                }
            });
        }

        // Build initial return continuation `k_init`
        let k_init_local = {
            let cid = self.ctx.next_closure_id;
            self.ctx.next_closure_id += 1;
            let csym = format!("tky_kret_{}", cid);

            let (cap_locals, free_names, cap_tys) = if let Some((vname, rbody)) = return_arm {
                let mut bound = BTreeSet::new();
                bound.insert(vname.clone());
                let mut fns = Vec::new();
                let mut seen = BTreeSet::new();
                collect_free_vars(rbody, &mut bound, &self.vars, &mut seen, &mut fns);
                let mut clocs = Vec::new();
                let mut ctys = Vec::new();
                for name in &fns {
                    let place = self.vars[name].clone();
                    let l = self.alloc_local();
                    self.emit(MirStmt::AssignCopy { dst: l, src: place });
                    clocs.push(l);
                    ctys.push(self.var_named_ty.get(name).cloned());
                }
                (clocs, fns, ctys)
            } else {
                (Vec::new(), Vec::new(), Vec::new())
            };

            let cur_pkg = self.current_pkg;
            let imports = self.imports;
            let mut cl = FnLowerer::new(self.ctx, cur_pkg, imports, true);
            for (i, name) in free_names.iter().enumerate() {
                cl.vars.insert(name.clone(), MirPlace::Capture(i));
                if let Some(Some(dt)) = cap_tys.get(i) {
                    cl.var_named_ty.insert(name.clone(), dt.clone());
                }
            }
            let ret = if let Some((vname, rbody)) = return_arm {
                if vname != "_" {
                    cl.vars.insert(vname.clone(), MirPlace::Param(0));
                }
                cl.lower_expr(rbody, None)?
            } else {
                let r = cl.alloc_local();
                cl.emit(MirStmt::AssignCopy { dst: r, src: MirPlace::Param(0) });
                r
            };
            let closure_fn = cl.finish_closure(csym.clone(), free_names.len(), 1, ret);
            self.ctx.closures.push(closure_fn);

            let d = self.alloc_local();
            self.emit(MirStmt::MakeClosure {
                dst: d,
                fn_symbol: csym,
                captures: cap_locals,
            });
            d
        };

        let layer_local = combined_layer.ok_or_else(|| "handle requires at least one capability arm".to_string())?;
        let eid = self.ctx.next_env_id;
        self.ctx.next_env_id += 1;
        let env_name = format!("env_{}", eid);

        let saved = std::mem::take(&mut self.stmts);
        let body_res = self.lower_expr_cps(body, k_init_local, Some(&env_name))?;
        let body_stmts = std::mem::replace(&mut self.stmts, saved);

        self.emit(MirStmt::WithLayerEnv {
            env_name,
            parent_env: env_var.map(|s| s.to_string()),
            layer: layer_local,
            body: body_stmts,
        });
        Ok(body_res)
    }

    fn is_multishot_cap_op(&self, cap: &QualifiedName) -> bool {
        if let Some(pid) = self.resolve_pkg(cap) {
            if let Some(ci) = self.ctx.ws.packages[pid].capabilities.get(&cap.name) {
                return ci.is_multishot;
            }
        }
        false
    }

    fn is_multishot_fn_var(&self, q: &QualifiedName) -> bool {
        if q.alias.is_none() && self.vars.contains_key(&q.name) {
            return false;
        }
        if let Some(pid) = self.resolve_pkg(q) {
            if let Some(fi) = self.ctx.ws.packages[pid].functions.get(&q.name) {
                return is_multishot_fn(self.ctx.ws, fi);
            }
        }
        false
    }

    fn expr_may_multishot(&self, expr: &Expr) -> bool {
        match expr {
            Expr::App { callee, args, .. } => {
                if let Expr::CapOp { cap, .. } = callee.as_ref() {
                    if self.is_multishot_cap_op(cap) {
                        return true;
                    }
                }
                if let Expr::Var(q) = callee.as_ref() {
                    if self.is_multishot_fn_var(q) {
                        return true;
                    }
                }
                self.expr_may_multishot(callee) || args.iter().any(|a| self.expr_may_multishot(a))
            }
            Expr::Block(stmts, _) => stmts.iter().any(|s| match s {
                Stmt::Let { value, .. } => self.expr_may_multishot(value),
                Stmt::Expr(e) => self.expr_may_multishot(e),
            }),
            Expr::If { cond, then_branch, else_branch, .. } => {
                self.expr_may_multishot(cond)
                    || self.expr_may_multishot(then_branch)
                    || self.expr_may_multishot(else_branch)
            }
            Expr::Match { scrutinee, arms, .. } => {
                self.expr_may_multishot(scrutinee) || arms.iter().any(|a| self.expr_may_multishot(&a.body))
            }
            Expr::Binary { lhs, rhs, .. } => self.expr_may_multishot(lhs) || self.expr_may_multishot(rhs),
            Expr::Unary { expr, .. } | Expr::FieldAccess { target: expr, .. } | Expr::Raise { expr, .. } => {
                self.expr_may_multishot(expr)
            }
            Expr::Tuple(es, _) | Expr::List(es, _) => es.iter().any(|e| self.expr_may_multishot(e)),
            Expr::RecordLit { fields, .. } => fields.iter().any(|(_, e)| self.expr_may_multishot(e)),
            Expr::Provide { layer, body, .. } => self.expr_may_multishot(layer) || self.expr_may_multishot(body),
            Expr::Catch { expr, arms, .. } => {
                self.expr_may_multishot(expr) || arms.iter().any(|a| self.expr_may_multishot(&a.body))
            }
            _ => false,
        }
    }

    fn lower_expr_cps(&mut self, expr: &Expr, k_local: LocalId, env_var: Option<&str>) -> Result<LocalId, String> {
        if !self.expr_may_multishot(expr) {
            let v = self.lower_expr(expr, env_var)?;
            let d = self.alloc_local();
            self.emit(MirStmt::CallClosure {
                dst: d,
                closure: k_local,
                args: vec![v],
                env_var: env_var.map(|s| s.to_string()),
            });
            return Ok(d);
        }

        match expr {
            Expr::Block(stmts, _) => self.lower_stmts_cps(stmts, k_local, env_var),
            Expr::If { cond, then_branch, else_branch, .. } => {
                if self.expr_may_multishot(cond) {
                    let tmp_name = format!("__cps_cond_{}", self.ctx.next_closure_id);
                    let rest = Expr::If {
                        cond: Box::new(Expr::Var(QualifiedName {
                            alias: None,
                            name: tmp_name.clone(),
                            span: cond.span(),
                        })),
                        then_branch: then_branch.clone(),
                        else_branch: else_branch.clone(),
                        span: expr.span(),
                    };
                    let stmts = vec![
                        Stmt::Let {
                            pat: Pattern::Var(tmp_name, cond.span()),
                            ty: None,
                            value: cond.clone(),
                            span: cond.span(),
                        },
                        Stmt::Expr(rest),
                    ];
                    return self.lower_stmts_cps(&stmts, k_local, env_var);
                }
                let c = self.lower_expr(cond, env_var)?;
                let dst = self.alloc_local();
                let saved = std::mem::take(&mut self.stmts);
                let then_val = self.lower_expr_cps(then_branch, k_local, env_var)?;
                let then_body = std::mem::take(&mut self.stmts);
                let else_val = self.lower_expr_cps(else_branch, k_local, env_var)?;
                let else_body = std::mem::replace(&mut self.stmts, saved);
                self.emit(MirStmt::If {
                    cond: c,
                    then_body,
                    else_body,
                    dst,
                    then_val,
                    else_val,
                });
                Ok(dst)
            }
            Expr::Match { scrutinee, arms, .. } => {
                let scrut_local = self.lower_expr(scrutinee, env_var)?;
                let dst = self.alloc_local();
                let saved = std::mem::take(&mut self.stmts);
                let mut mir_arms = Vec::new();
                for arm in arms {
                    let saved_vars = self.vars.clone();
                    let mut binds = Vec::new();
                    let cond = self.lower_match_pattern(&arm.pat, &mut binds)?;
                    let res_val = self.lower_expr_cps(&arm.body, k_local, env_var)?;
                    let arm_body = std::mem::take(&mut self.stmts);
                    self.vars = saved_vars;
                    mir_arms.push(MirMatchArm {
                        cond,
                        binds,
                        body: arm_body,
                        result_val: res_val,
                    });
                }
                self.stmts = saved;
                self.emit(MirStmt::Match {
                    scrutinee: scrut_local,
                    arms: mir_arms,
                    dst,
                });
                Ok(dst)
            }
            Expr::App { callee, args, .. } => {
                // If any argument itself is multishot, ANF-lift it into a `let` first
                for (i, a) in args.iter().enumerate() {
                    if self.expr_may_multishot(a) {
                        let tmp_name = format!("__cps_arg_{}", self.ctx.next_closure_id);
                        let mut new_args = args.clone();
                        new_args[i] = Expr::Var(QualifiedName {
                            alias: None,
                            name: tmp_name.clone(),
                            span: a.span(),
                        });
                        let stmts = vec![
                            Stmt::Let {
                                pat: Pattern::Var(tmp_name, a.span()),
                                ty: None,
                                value: Box::new(a.clone()),
                                span: a.span(),
                            },
                            Stmt::Expr(Expr::App {
                                callee: callee.clone(),
                                args: new_args,
                                span: expr.span(),
                            }),
                        ];
                        return self.lower_stmts_cps(&stmts, k_local, env_var);
                    }
                }
                // Direct multishot capability op call: `Nondet.choose xs` -> invoke handler op with (xs..., k_local)
                if let Expr::CapOp { cap, op, .. } = callee.as_ref() {
                    if self.is_multishot_cap_op(cap) {
                        let pid = self.resolve_pkg(cap).ok_or_else(|| format!("unresolved cap `{}`", cap.name))?;
                        let cap_info = &self.ctx.ws.packages[pid].capabilities[&cap.name];
                        let cap_slot = cap_info.cap_slot;
                        let op_idx = cap_info.ops.iter().position(|(n, _)| n == op).unwrap() as u32;
                        let mut arg_locals = Vec::new();
                        for a in args {
                            arg_locals.push(self.lower_expr(a, env_var)?);
                        }
                        arg_locals.push(k_local);
                        let op_fn = self.alloc_local();
                        self.emit(MirStmt::CapGetOp {
                            dst: op_fn,
                            cap_slot,
                            op_idx,
                            env_var: env_var.map(|s| s.to_string()),
                        });
                        let d = self.alloc_local();
                        self.emit(MirStmt::CallClosure {
                            dst: d,
                            closure: op_fn,
                            args: arg_locals,
                            env_var: env_var.map(|s| s.to_string()),
                        });
                        return Ok(d);
                    }
                }
                // Direct multishot function call: `search ...` -> CallDirect with (args..., k_local)
                if let Expr::Var(q) = callee.as_ref() {
                    if self.is_multishot_fn_var(q) {
                        let pid = self.resolve_pkg(q).unwrap();
                        let mut arg_locals = Vec::new();
                        for a in args {
                            arg_locals.push(self.lower_expr(a, env_var)?);
                        }
                        arg_locals.push(k_local);
                        let d = self.alloc_local();
                        self.emit(MirStmt::CallDirect {
                            dst: d,
                            symbol: fn_c_symbol(pid, &q.name),
                            args: arg_locals,
                            env_var: env_var.map(|s| s.to_string()),
                        });
                        return Ok(d);
                    }
                }
                // Otherwise normal direct call then invoke k_local
                let v = self.lower_app(callee, args, env_var)?;
                let d = self.alloc_local();
                self.emit(MirStmt::CallClosure {
                    dst: d,
                    closure: k_local,
                    args: vec![v],
                    env_var: env_var.map(|s| s.to_string()),
                });
                Ok(d)
            }
            Expr::Binary { op, lhs, rhs, span } => {
                if self.expr_may_multishot(lhs) {
                    let tmp = format!("__cps_l_{}", self.ctx.next_closure_id);
                    let stmts = vec![
                        Stmt::Let {
                            pat: Pattern::Var(tmp.clone(), lhs.span()),
                            ty: None,
                            value: lhs.clone(),
                            span: lhs.span(),
                        },
                        Stmt::Expr(Expr::Binary {
                            op: *op,
                            lhs: Box::new(Expr::Var(QualifiedName { alias: None, name: tmp, span: lhs.span() })),
                            rhs: rhs.clone(),
                            span: *span,
                        }),
                    ];
                    return self.lower_stmts_cps(&stmts, k_local, env_var);
                }
                if self.expr_may_multishot(rhs) {
                    let tmp = format!("__cps_r_{}", self.ctx.next_closure_id);
                    let stmts = vec![
                        Stmt::Let {
                            pat: Pattern::Var(tmp.clone(), rhs.span()),
                            ty: None,
                            value: rhs.clone(),
                            span: rhs.span(),
                        },
                        Stmt::Expr(Expr::Binary {
                            op: *op,
                            lhs: lhs.clone(),
                            rhs: Box::new(Expr::Var(QualifiedName { alias: None, name: tmp, span: rhs.span() })),
                            span: *span,
                        }),
                    ];
                    return self.lower_stmts_cps(&stmts, k_local, env_var);
                }
                let v = self.lower_expr(expr, env_var)?;
                let d = self.alloc_local();
                self.emit(MirStmt::CallClosure {
                    dst: d,
                    closure: k_local,
                    args: vec![v],
                    env_var: env_var.map(|s| s.to_string()),
                });
                Ok(d)
            }
            _ => {
                let v = self.lower_expr(expr, env_var)?;
                let d = self.alloc_local();
                self.emit(MirStmt::CallClosure {
                    dst: d,
                    closure: k_local,
                    args: vec![v],
                    env_var: env_var.map(|s| s.to_string()),
                });
                Ok(d)
            }
        }
    }

    fn lower_stmts_cps(&mut self, stmts: &[Stmt], k_local: LocalId, env_var: Option<&str>) -> Result<LocalId, String> {
        let saved_vars = self.vars.clone();
        let saved_tys = self.var_named_ty.clone();
        for (idx, stmt) in stmts.iter().enumerate() {
            let is_last = idx + 1 == stmts.len();
            match stmt {
                Stmt::Let { pat, value, .. } => {
                    if !self.expr_may_multishot(value) {
                        let vl = self.lower_expr(value, env_var)?;
                        let rec_ty = self.infer_expr_record_ty(value);
                        self.bind_pattern_mir(pat, vl, rec_ty)?;
                    } else {
                        // Build Perceus-managed continuation closure for `stmts[idx + 1..]`!
                        let rest_stmts = &stmts[idx + 1..];
                        let k_next = self.build_cps_rest_closure(pat, rest_stmts, k_local)?;
                        let res = self.lower_expr_cps(value, k_next, env_var)?;
                        self.vars = saved_vars;
                        self.var_named_ty = saved_tys;
                        return Ok(res);
                    }
                }
                Stmt::Expr(e) => {
                    if is_last {
                        let res = self.lower_expr_cps(e, k_local, env_var)?;
                        self.vars = saved_vars;
                        self.var_named_ty = saved_tys;
                        return Ok(res);
                    } else if !self.expr_may_multishot(e) {
                        let _ = self.lower_expr(e, env_var)?;
                    } else {
                        let rest_stmts = &stmts[idx + 1..];
                        let k_next = self.build_cps_rest_closure(&Pattern::Wildcard(e.span()), rest_stmts, k_local)?;
                        let res = self.lower_expr_cps(e, k_next, env_var)?;
                        self.vars = saved_vars;
                        self.var_named_ty = saved_tys;
                        return Ok(res);
                    }
                }
            }
        }
        self.vars = saved_vars;
        self.var_named_ty = saved_tys;
        let u = self.alloc_local();
        self.emit(MirStmt::ConstUnit { dst: u });
        let d = self.alloc_local();
        self.emit(MirStmt::CallClosure {
            dst: d,
            closure: k_local,
            args: vec![u],
            env_var: env_var.map(|s| s.to_string()),
        });
        Ok(d)
    }

    fn build_cps_rest_closure(
        &mut self,
        pat: &Pattern,
        rest_stmts: &[Stmt],
        outer_k: LocalId,
    ) -> Result<LocalId, String> {
        let mut bound = BTreeSet::new();
        collect_pat_names(pat, &mut bound);
        let rest_block = Expr::Block(rest_stmts.to_vec(), Span::dummy());
        let mut free_names = Vec::new();
        let mut seen = BTreeSet::new();
        collect_free_vars(&rest_block, &mut bound, &self.vars, &mut seen, &mut free_names);

        let mut cap_locals = Vec::new();
        let mut cap_tys = Vec::new();
        for name in &free_names {
            let place = self.vars[name].clone();
            let l = self.alloc_local();
            self.emit(MirStmt::AssignCopy { dst: l, src: place });
            cap_locals.push(l);
            cap_tys.push(self.var_named_ty.get(name).cloned());
        }
        // Always capture outer continuation `k` as the last capture slot
        let k_cap_idx = cap_locals.len();
        cap_locals.push(outer_k);

        let cid = self.ctx.next_closure_id;
        self.ctx.next_closure_id += 1;
        let csym = format!("tky_cps_{}", cid);

        let cur_pkg = self.current_pkg;
        let imports = self.imports;
        let mut cl = FnLowerer::new(self.ctx, cur_pkg, imports, true);
        for (i, name) in free_names.iter().enumerate() {
            cl.vars.insert(name.clone(), MirPlace::Capture(i));
            if let Some(Some(dt)) = cap_tys.get(i) {
                cl.var_named_ty.insert(name.clone(), dt.clone());
            }
        }
        let inner_k = cl.alloc_local();
        cl.emit(MirStmt::AssignCopy { dst: inner_k, src: MirPlace::Capture(k_cap_idx) });
        let param_val = cl.alloc_local();
        cl.emit(MirStmt::AssignCopy { dst: param_val, src: MirPlace::Param(0) });
        cl.bind_pattern_mir(pat, param_val, None)?;
        cl.emit(MirStmt::Safepoint);
        let ret = cl.lower_stmts_cps(rest_stmts, inner_k, None)?;
        let closure_fn = cl.finish_closure(csym.clone(), cap_locals.len(), 1, ret);
        self.ctx.closures.push(closure_fn);

        let d = self.alloc_local();
        self.emit(MirStmt::MakeClosure {
            dst: d,
            fn_symbol: csym,
            captures: cap_locals,
        });
        Ok(d)
    }

    fn lower_app(&mut self, callee: &Expr, args: &[Expr], env_var: Option<&str>) -> Result<LocalId, String> {
        // Check refinement boundary decoder: `Amount.decode x`
        if let Expr::CapOp { cap, op, .. } = callee {
            if op == "decode" {
                if let Some(pid) = self.resolve_pkg(cap) {
                    if self.ctx.ws.packages[pid].refinements.contains_key(&cap.name) {
                        let mut arg_locals = Vec::new();
                        for a in args {
                            arg_locals.push(self.lower_expr(a, env_var)?);
                        }
                        let d = self.alloc_local();
                        self.emit(MirStmt::CallDirect {
                            dst: d,
                            symbol: decode_c_symbol(pid, &cap.name),
                            args: arg_locals,
                            env_var: env_var.map(|s| s.to_string()),
                        });
                        return Ok(d);
                    }
                }
            }
        }

        // Check builtins first
        if let Expr::Var(q) = callee {
            if let Some(alias) = &q.alias {
                if let Some(bop) = lookup_builtin_op(alias, &q.name) {
                    let mut arg_locals = Vec::new();
                    for a in args {
                        arg_locals.push(self.lower_expr(a, env_var)?);
                    }
                    let d = self.alloc_local();
                    self.emit(MirStmt::CallBuiltin {
                        dst: d,
                        builtin: bop,
                        args: arg_locals,
                        env_var: env_var.map(|s| s.to_string()),
                    });
                    return Ok(d);
                }
            }
            // Check direct ADT constructor or top-level function
            if q.alias.is_some() || !self.vars.contains_key(&q.name) {
                if let Some((tag, _)) = self.find_adt_variant(q) {
                    let mut field_locals = Vec::new();
                    for a in args {
                        field_locals.push(self.lower_expr(a, env_var)?);
                    }
                    let d = self.alloc_local();
                    self.emit(MirStmt::MakeBox {
                        dst: d,
                        kind: BoxKind::Adt,
                        tag,
                        fields: field_locals,
                    });
                    return Ok(d);
                }
                if let Some(pid) = self.resolve_pkg(q) {
                    let pkg = &self.ctx.ws.packages[pid];
                    // Foreign C / Rust / TypeScript function?
                    if let Some(ff) = pkg.foreign_fns.get(&q.name).cloned() {
                        let mut arg_pairs = Vec::new();
                        for (a, pty) in args.iter().zip(ff.params.iter()) {
                            let l = self.lower_expr(a, env_var)?;
                            arg_pairs.push((l, ty_to_foreign(pty)));
                        }
                        let d = self.alloc_local();
                        if ff.abi == ForeignAbi::Ts {
                            let decl_id = self.ctx.ts_foreign_map[&(pid, q.name.clone())];
                            self.emit(MirStmt::CallForeignTs {
                                dst: d,
                                decl_id,
                                args: arg_pairs,
                                ret: ty_to_foreign(&ff.ret),
                                env_var: env_var.map(|s| s.to_string()),
                            });
                        } else {
                            self.emit(MirStmt::CallForeign {
                                dst: d,
                                c_symbol: ff.symbol.clone(),
                                args: arg_pairs,
                                ret: ty_to_foreign(&ff.ret),
                            });
                        }
                        return Ok(d);
                    }
                    // Direct top-level function?
                    if pkg.functions.contains_key(&q.name) {
                        let mut arg_locals = Vec::new();
                        for a in args {
                            arg_locals.push(self.lower_expr(a, env_var)?);
                        }
                        let d = self.alloc_local();
                        self.emit(MirStmt::CallDirect {
                            dst: d,
                            symbol: fn_c_symbol(pid, &q.name),
                            args: arg_locals,
                            env_var: env_var.map(|s| s.to_string()),
                        });
                        return Ok(d);
                    }
                }
            }
        }

        // General closure / capability-op call
        let closure_local = self.lower_expr(callee, env_var)?;
        let mut arg_locals = Vec::new();
        for a in args {
            arg_locals.push(self.lower_expr(a, env_var)?);
        }
        let d = self.alloc_local();
        self.emit(MirStmt::CallClosure {
            dst: d,
            closure: closure_local,
            args: arg_locals,
            env_var: env_var.map(|s| s.to_string()),
        });
        Ok(d)
    }

    fn bind_pattern_mir(&mut self, pat: &Pattern, val_local: LocalId, rec_ty: Option<Ty>) -> Result<(), String> {
        match pat {
            Pattern::Wildcard(_) | Pattern::Unit(_) => Ok(()),
            Pattern::Var(name, _) => {
                self.vars.insert(name.clone(), MirPlace::Local(val_local));
                if let Some(rt) = rec_ty {
                    self.var_named_ty.insert(name.clone(), rt);
                }
                Ok(())
            }
            Pattern::Tuple(pats, _) => {
                let elem_tys = match rec_ty {
                    Some(Ty::Tuple(ts)) => Some(ts),
                    _ => None,
                };
                for (i, p) in pats.iter().enumerate() {
                    let elem = self.alloc_local();
                    self.emit(MirStmt::BoxGet { dst: elem, target: val_local, index: i as u32 });
                    let et = elem_tys.as_ref().and_then(|ts| ts.get(i).cloned());
                    self.bind_pattern_mir(p, elem, et)?;
                }
                Ok(())
            }
            Pattern::Record { name, fields, .. } => {
                let pid = self.resolve_pkg(name).unwrap();
                let rec_fields: Vec<(String, Ty)> = self.ctx.ws.packages[pid].records[&name.name].fields.clone();
                for (fname, subpat) in fields {
                    let idx = rec_fields.iter().position(|(n, _)| n == fname).unwrap();
                    let fty = rec_fields[idx].1.clone();
                    let fl = self.alloc_local();
                    self.emit(MirStmt::BoxGet { dst: fl, target: val_local, index: idx as u32 });
                    match subpat {
                        Some(p) => self.bind_pattern_mir(p, fl, Some(fty))?,
                        None => {
                            self.vars.insert(fname.clone(), MirPlace::Local(fl));
                            self.var_named_ty.insert(fname.clone(), fty);
                        }
                    }
                }
                Ok(())
            }
            _ => Ok(()),
        }
    }

    fn lower_match_pattern(
        &mut self,
        pat: &Pattern,
        binds: &mut Vec<(Vec<u32>, LocalId)>,
    ) -> Result<MirPatCond, String> {
        match pat {
            Pattern::Wildcard(_) | Pattern::Unit(_) => Ok(MirPatCond::Always),
            Pattern::Var(name, _) => {
                let l = self.alloc_local();
                self.vars.insert(name.clone(), MirPlace::Local(l));
                binds.push((Vec::new(), l));
                Ok(MirPatCond::Always)
            }
            Pattern::Int(v, _) => Ok(MirPatCond::IntEq(*v)),
            Pattern::Bool(b, _) => Ok(MirPatCond::BoolEq(*b)),
            Pattern::String(s, _) => Ok(MirPatCond::StrEq(s.clone())),
            Pattern::Ctor { name, args, .. } => {
                if let Some((tag, vfields)) = self.find_adt_variant(name) {
                    for (i, a) in args.iter().enumerate() {
                        let ft = vfields.get(i).cloned();
                        self.collect_pat_binds_typed(a, vec![i as u32], ft, binds);
                    }
                    return Ok(MirPatCond::TagEq(tag));
                }
                Err(format!("unknown constructor `{}` in match", name.name))
            }
            Pattern::Tuple(elems, _) => {
                for (i, e) in elems.iter().enumerate() {
                    self.collect_pat_binds(e, vec![i as u32], binds);
                }
                Ok(MirPatCond::Always)
            }
            Pattern::Record { name, fields, .. } => {
                let pid = self.resolve_pkg(name).unwrap();
                let rec_fields: Vec<String> = self.ctx.ws.packages[pid].records[&name.name]
                    .fields
                    .iter()
                    .map(|(n, _)| n.clone())
                    .collect();
                for (fname, subpat) in fields {
                    let idx = rec_fields.iter().position(|n| n == fname).unwrap() as u32;
                    match subpat {
                        Some(p) => self.collect_pat_binds(p, vec![idx], binds),
                        None => {
                            let l = self.alloc_local();
                            self.vars.insert(fname.clone(), MirPlace::Local(l));
                            binds.push((vec![idx], l));
                        }
                    }
                }
                Ok(MirPatCond::Always)
            }
        }
    }

    fn collect_pat_binds(&mut self, pat: &Pattern, path: Vec<u32>, binds: &mut Vec<(Vec<u32>, LocalId)>) {
        self.collect_pat_binds_typed(pat, path, None, binds);
    }

    fn collect_pat_binds_typed(
        &mut self,
        pat: &Pattern,
        path: Vec<u32>,
        ty: Option<Ty>,
        binds: &mut Vec<(Vec<u32>, LocalId)>,
    ) {
        match pat {
            Pattern::Var(name, _) => {
                let l = self.alloc_local();
                self.vars.insert(name.clone(), MirPlace::Local(l));
                if let Some(t) = ty {
                    self.var_named_ty.insert(name.clone(), t);
                }
                binds.push((path, l));
            }
            Pattern::Tuple(elems, _) => {
                let elem_tys = match ty {
                    Some(Ty::Tuple(ts)) => Some(ts),
                    _ => None,
                };
                for (i, e) in elems.iter().enumerate() {
                    let mut p = path.clone();
                    p.push(i as u32);
                    let et = elem_tys.as_ref().and_then(|ts| ts.get(i).cloned());
                    self.collect_pat_binds_typed(e, p, et, binds);
                }
            }
            _ => {}
        }
    }

    fn infer_expr_record_ty(&self, expr: &Expr) -> Option<Ty> {
        match expr {
            Expr::RecordLit { name, .. } => {
                let pid = self.resolve_pkg(name)?;
                if self.ctx.ws.packages[pid].records.contains_key(&name.name) {
                    Some(Ty::Named(DefId { pkg: pid, name: name.name.clone() }))
                } else {
                    None
                }
            }
            Expr::Var(q) if q.alias.is_none() => self.var_named_ty.get(&q.name).cloned(),
            Expr::Tuple(elems, _) => {
                let mut ts = Vec::with_capacity(elems.len());
                for e in elems {
                    ts.push(self.infer_expr_record_ty(e).unwrap_or(Ty::Unit));
                }
                Some(Ty::Tuple(ts))
            }
            Expr::FieldAccess { target, field, .. } => {
                if let Some(Ty::Named(def_id)) = self.infer_expr_record_ty(target) {
                    if let Some(rec) = self.ctx.ws.packages[def_id.pkg].records.get(&def_id.name) {
                        if let Some((_, fty)) = rec.fields.iter().find(|(n, _)| n == field) {
                            return Some(fty.clone());
                        }
                    }
                }
                None
            }
            Expr::App { callee, args, .. } => {
                if let Expr::Var(q) = callee.as_ref() {
                    if let Some(alias) = &q.alias {
                        if (alias == "list" || alias == "vec") && q.name == "get" && !args.is_empty() {
                            return match self.infer_expr_record_ty(&args[0]) {
                                Some(Ty::List(inner)) | Some(Ty::Vec(inner)) => Some(*inner),
                                _ => None,
                            };
                        }
                        if alias == "vec" && q.name == "toList" && !args.is_empty() {
                            return match self.infer_expr_record_ty(&args[0]) {
                                Some(Ty::Vec(inner)) => Some(Ty::List(inner)),
                                _ => None,
                            };
                        }
                        if alias == "map" && q.name == "getOr" && args.len() >= 3 {
                            if let Some(t) = self.infer_expr_record_ty(&args[2]) {
                                return Some(t);
                            }
                            return match self.infer_expr_record_ty(&args[0]) {
                                Some(Ty::Map(inner)) => Some(*inner),
                                _ => None,
                            };
                        }
                    }
                    let pid = self.resolve_pkg(q)?;
                    if let Some(f) = self.ctx.ws.packages[pid].functions.get(&q.name) {
                        return Some(f.ret.clone());
                    }
                }
                None
            }
            Expr::If { then_branch, else_branch, .. } => {
                self.infer_expr_record_ty(then_branch).or_else(|| self.infer_expr_record_ty(else_branch))
            }
            Expr::Block(stmts, _) => {
                if let Some(Stmt::Expr(e)) = stmts.last() {
                    self.infer_expr_record_ty(e)
                } else {
                    None
                }
            }
            Expr::Match { arms, .. } => arms.first().and_then(|a| self.infer_expr_record_ty(&a.body)),
            Expr::Catch { expr, .. } => self.infer_expr_record_ty(expr),
            Expr::Provide { body, .. } => self.infer_expr_record_ty(body),
            _ => None,
        }
    }

    fn resolve_field_index(&self, target: &Expr, field: &str) -> Result<u32, String> {
        if let Some(Ty::Named(def_id)) = self.infer_expr_record_ty(target) {
            if let Some(rec) = self.ctx.ws.packages[def_id.pkg].records.get(&def_id.name) {
                if let Some(idx) = rec.fields.iter().position(|(n, _)| n == field) {
                    return Ok(idx as u32);
                }
            }
        }
        // Fallback: search visible records
        for pkg in &self.ctx.ws.packages {
            for rec in pkg.records.values() {
                if let Some(idx) = rec.fields.iter().position(|(n, _)| n == field) {
                    return Ok(idx as u32);
                }
            }
        }
        Err(format!("cannot resolve field `{}` index", field))
    }
}

fn lookup_builtin_op(alias: &str, name: &str) -> Option<BuiltinOp> {
    match (alias, name) {
        ("io", "println") => Some(BuiltinOp::IoPrintln),
        ("io", "print") => Some(BuiltinOp::IoPrint),
        ("io", "eprintln") => Some(BuiltinOp::IoEprintln),
        ("io", "readLine") => Some(BuiltinOp::IoReadLine),
        ("io", "readBytes") => Some(BuiltinOp::IoReadBytes),
        ("clock", "sleepMs") => Some(BuiltinOp::ClockSleepMs),
        ("clock", "nowMs") => Some(BuiltinOp::ClockNowMs),
        ("fiber", "yieldNow") => Some(BuiltinOp::FiberYieldNow),
        ("fiber", "workerId") => Some(BuiltinOp::FiberWorkerId),
        ("fiber", "fork") => Some(BuiltinOp::FiberFork),
        ("fiber", "join") => Some(BuiltinOp::FiberJoin),
        ("fiber", "zip") => Some(BuiltinOp::FiberZip),
        ("fiber", "all") => Some(BuiltinOp::FiberAll),
        ("fiber", "race") => Some(BuiltinOp::FiberRace),
        ("clock", "timeout") => Some(BuiltinOp::ClockTimeout),
        ("scope", "acquireRelease") => Some(BuiltinOp::ScopeAcquireRelease),
        ("scope", "ensuring") => Some(BuiltinOp::ScopeEnsuring),
        ("scope", "onInterrupt") => Some(BuiltinOp::ScopeOnInterrupt),
        ("schedule", "recurs") => Some(BuiltinOp::ScheduleRecurs),
        ("schedule", "spaced") => Some(BuiltinOp::ScheduleSpaced),
        ("schedule", "exponential") => Some(BuiltinOp::ScheduleExponential),
        ("schedule", "maxRetries") => Some(BuiltinOp::ScheduleMaxRetries),
        ("schedule", "retry") => Some(BuiltinOp::ScheduleRetry),
        ("deferred", "make") => Some(BuiltinOp::DeferredMake),
        ("deferred", "succeed") => Some(BuiltinOp::DeferredSucceed),
        ("deferred", "await") => Some(BuiltinOp::DeferredAwait),
        ("queue", "bounded") => Some(BuiltinOp::QueueBounded),
        ("queue", "unbounded") => Some(BuiltinOp::QueueUnbounded),
        ("queue", "offer") => Some(BuiltinOp::QueueOffer),
        ("queue", "take") => Some(BuiltinOp::QueueTake),
        ("queue", "size") => Some(BuiltinOp::QueueSize),
        ("semaphore", "make") => Some(BuiltinOp::SemaphoreMake),
        ("semaphore", "withPermits") => Some(BuiltinOp::SemaphoreWithPermits),
        ("slab", "fromList") => Some(BuiltinOp::SlabFromList),
        ("slab", "len") => Some(BuiltinOp::SlabLen),
        ("slab", "get") => Some(BuiltinOp::SlabGet),
        ("int", "toString") => Some(BuiltinOp::IntToString),
        ("str", "concat") => Some(BuiltinOp::StrConcat),
        ("str", "len") => Some(BuiltinOp::StrLen),
        ("str", "byteAt") => Some(BuiltinOp::StrByteAt),
        ("str", "slice") => Some(BuiltinOp::StrSlice),
        ("str", "fromByte") => Some(BuiltinOp::StrFromByte),
        ("str", "parseInt") => Some(BuiltinOp::StrParseInt),
        ("str", "contains") => Some(BuiltinOp::StrContains),
        ("str", "startsWith") => Some(BuiltinOp::StrStartsWith),
        ("str", "endsWith") => Some(BuiltinOp::StrEndsWith),
        ("str", "trim") => Some(BuiltinOp::StrTrim),
        ("str", "split") => Some(BuiltinOp::StrSplit),
        ("buf", "new") => Some(BuiltinOp::BufNew),
        ("buf", "pushStr") => Some(BuiltinOp::BufPushStr),
        ("buf", "pushByte") => Some(BuiltinOp::BufPushByte),
        ("buf", "len") => Some(BuiltinOp::BufLen),
        ("buf", "toString") => Some(BuiltinOp::BufToString),
        ("vec", "new") => Some(BuiltinOp::VecNew),
        ("vec", "push") => Some(BuiltinOp::VecPush),
        ("vec", "get") => Some(BuiltinOp::VecGet),
        ("vec", "set") => Some(BuiltinOp::VecSet),
        ("vec", "len") => Some(BuiltinOp::VecLen),
        ("vec", "toList") => Some(BuiltinOp::VecToList),
        ("map", "new") => Some(BuiltinOp::MapNew),
        ("map", "set") => Some(BuiltinOp::MapSet),
        ("map", "getOr") => Some(BuiltinOp::MapGetOr),
        ("map", "has") => Some(BuiltinOp::MapHas),
        ("map", "remove") => Some(BuiltinOp::MapRemove),
        ("map", "keys") => Some(BuiltinOp::MapKeys),
        ("fs", "readFile") => Some(BuiltinOp::FsReadFile),
        ("fs", "writeFile") => Some(BuiltinOp::FsWriteFile),
        ("fs", "writeBuf") => Some(BuiltinOp::FsWriteBuf),
        ("fs", "listDir") => Some(BuiltinOp::FsListDir),
        ("fs", "isDir") => Some(BuiltinOp::FsIsDir),
        ("fs", "exists") => Some(BuiltinOp::FsExists),
        ("fs", "mkdirAll") => Some(BuiltinOp::FsMkdirAll),
        ("env", "args") => Some(BuiltinOp::EnvArgs),
        ("env", "getOr") => Some(BuiltinOp::EnvGetOr),
        ("proc", "run") => Some(BuiltinOp::ProcRun),
        ("proc", "capture") => Some(BuiltinOp::ProcCapture),
        ("list", "len") => Some(BuiltinOp::ListLen),
        ("list", "get") => Some(BuiltinOp::ListGet),
        ("list", "map") => Some(BuiltinOp::ListMap),
        ("list", "fold") => Some(BuiltinOp::ListFold),
        ("test", "assertEq") => Some(BuiltinOp::TestAssertEq),
        ("test", "assertTrue") => Some(BuiltinOp::TestAssertTrue),
        ("rt", "liveAllocations") => Some(BuiltinOp::RtLiveAllocations),
        ("ref", "new") => Some(BuiltinOp::RefNew),
        ("ref", "get") => Some(BuiltinOp::RefGet),
        ("ref", "set") => Some(BuiltinOp::RefSet),
        ("ref", "inc") => Some(BuiltinOp::RefInc),
        _ => None,
    }
}

fn collect_free_vars(
    expr: &Expr,
    bound: &mut BTreeSet<String>,
    outer: &BTreeMap<String, MirPlace>,
    seen: &mut BTreeSet<String>,
    out: &mut Vec<String>,
) {
    match expr {
        Expr::Var(q) if q.alias.is_none() => {
            if !bound.contains(&q.name) && outer.contains_key(&q.name) && seen.insert(q.name.clone()) {
                out.push(q.name.clone());
            }
        }
        Expr::OpTable { ops, .. } => {
            for op in ops {
                collect_free_vars(&op.body, bound, outer, seen, out);
            }
        }
        Expr::RecordLit { fields, .. } => {
            for (_, e) in fields {
                collect_free_vars(e, bound, outer, seen, out);
            }
        }
        Expr::FieldAccess { target, .. } => collect_free_vars(target, bound, outer, seen, out),
        Expr::Tuple(es, _) | Expr::List(es, _) => {
            for e in es {
                collect_free_vars(e, bound, outer, seen, out);
            }
        }
        Expr::Block(stmts, _) => {
            let mut local_bound = bound.clone();
            for s in stmts {
                match s {
                    Stmt::Let { pat, value, .. } => {
                        collect_free_vars(value, &mut local_bound, outer, seen, out);
                        collect_pat_names(pat, &mut local_bound);
                    }
                    Stmt::Expr(e) => collect_free_vars(e, &mut local_bound, outer, seen, out),
                }
            }
        }
        Expr::Lambda { params, body, .. } => {
            let mut local_bound = bound.clone();
            for p in params {
                local_bound.insert(p.name.clone());
            }
            collect_free_vars(body, &mut local_bound, outer, seen, out);
        }
        Expr::App { callee, args, .. } => {
            collect_free_vars(callee, bound, outer, seen, out);
            for a in args {
                collect_free_vars(a, bound, outer, seen, out);
            }
        }
        Expr::Unary { expr, .. } | Expr::Raise { expr, .. } => {
            collect_free_vars(expr, bound, outer, seen, out);
        }
        Expr::Binary { lhs, rhs, .. } => {
            collect_free_vars(lhs, bound, outer, seen, out);
            collect_free_vars(rhs, bound, outer, seen, out);
        }
        Expr::If { cond, then_branch, else_branch, .. } => {
            collect_free_vars(cond, bound, outer, seen, out);
            collect_free_vars(then_branch, bound, outer, seen, out);
            collect_free_vars(else_branch, bound, outer, seen, out);
        }
        Expr::Match { scrutinee, arms, .. } => {
            collect_free_vars(scrutinee, bound, outer, seen, out);
            for arm in arms {
                let mut local_bound = bound.clone();
                collect_pat_names(&arm.pat, &mut local_bound);
                collect_free_vars(&arm.body, &mut local_bound, outer, seen, out);
            }
        }
        Expr::Catch { expr, arms, .. } => {
            collect_free_vars(expr, bound, outer, seen, out);
            for arm in arms {
                let mut local_bound = bound.clone();
                collect_pat_names(&arm.pat, &mut local_bound);
                collect_free_vars(&arm.body, &mut local_bound, outer, seen, out);
            }
        }
        Expr::Provide { layer, body, .. } => {
            collect_free_vars(layer, bound, outer, seen, out);
            collect_free_vars(body, bound, outer, seen, out);
        }
        Expr::ProvideMerge { base, other, .. } => {
            collect_free_vars(base, bound, outer, seen, out);
            collect_free_vars(other, bound, outer, seen, out);
        }
        Expr::Handle { body, op_arms, return_arm, .. } => {
            collect_free_vars(body, bound, outer, seen, out);
            for arm in op_arms {
                let mut local_bound = bound.clone();
                for p in &arm.params {
                    local_bound.insert(p.clone());
                }
                local_bound.insert(arm.k_param.clone());
                collect_free_vars(&arm.body, &mut local_bound, outer, seen, out);
            }
            if let Some((vname, rbody)) = return_arm {
                let mut local_bound = bound.clone();
                local_bound.insert(vname.clone());
                collect_free_vars(rbody, &mut local_bound, outer, seen, out);
            }
        }
        _ => {}
    }
}

fn collect_pat_names(pat: &Pattern, bound: &mut BTreeSet<String>) {
    match pat {
        Pattern::Var(n, _) => {
            bound.insert(n.clone());
        }
        Pattern::Tuple(ps, _) | Pattern::Ctor { args: ps, .. } => {
            for p in ps {
                collect_pat_names(p, bound);
            }
        }
        Pattern::Record { fields, .. } => {
            for (fname, sub) in fields {
                match sub {
                    Some(p) => collect_pat_names(p, bound),
                    None => {
                        bound.insert(fname.clone());
                    }
                }
            }
        }
        _ => {}
    }
}
