use crate::ir::*;
use std::collections::{BTreeMap, BTreeSet};
use tky_syntax::ast::*;
use tky_types::{CapId, CheckedWorkspace, DefId, PkgId, Ty};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LowerMode {
    Main,
    Test,
}

pub fn sanitize_ident(s: &str) -> String {
    s.chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
        .collect()
}

pub fn fn_c_symbol(pkg: PkgId, name: &str) -> String {
    format!("tky_fn_p{}_{}", pkg, sanitize_ident(name))
}

pub fn layer_c_symbol(pkg: PkgId, name: &str) -> String {
    format!("tky_layer_p{}_{}", pkg, sanitize_ident(name))
}

pub fn lower_workspace(ws: &CheckedWorkspace, mode: LowerMode) -> Result<MirProgram, String> {
    let mut ctx = WorkspaceLowerer {
        ws,
        functions: Vec::new(),
        closures: Vec::new(),
        next_closure_id: 0,
        next_env_id: 0,
        fn_wrappers: BTreeMap::new(),
    };

    // 1. Lower all layer builders
    for pkg in &ws.packages {
        for (lname, linfo) in &pkg.layers {
            let cap_def = match &linfo.provides {
                CapId::User(d) => d.clone(),
                CapId::Builtin(_) => continue,
            };
            let cap_info = &ws.packages[cap_def.pkg].capabilities[&cap_def.name];
            let mut fl = FnLowerer::new(&mut ctx, Some(pkg.pkg_id), &pkg.imports, false);
            let mut op_locals = Vec::new();
            for (op_name, _) in &cap_info.ops {
                let (_, op_expr) = linfo.ops.iter().find(|(n, _)| n == op_name).unwrap();
                let v = fl.lower_expr(op_expr, None)?;
                op_locals.push(v);
            }
            let vtable = fl.alloc_local();
            fl.emit(MirStmt::MakeBox {
                dst: vtable,
                kind: BoxKind::Record,
                tag: 0,
                fields: op_locals,
            });
            let layer_local = fl.alloc_local();
            fl.emit(MirStmt::MakeLayerSingle {
                dst: layer_local,
                cap_slot: cap_info.cap_slot,
                vtable,
            });
            let mir_fn = fl.finish_fn(layer_c_symbol(pkg.pkg_id, lname), Vec::new(), layer_local);
            ctx.functions.push(mir_fn);
        }
    }

    // 2. Lower all regular functions
    let mut main_entry: Option<String> = None;
    for pkg in &ws.packages {
        for (fname, finfo) in &pkg.functions {
            let sym = fn_c_symbol(pkg.pkg_id, fname);
            if pkg.is_main && fname == "main" {
                main_entry = Some(sym.clone());
            }
            let mut fl = FnLowerer::new(&mut ctx, Some(pkg.pkg_id), &pkg.imports, false);
            let mut param_names = Vec::new();
            for (idx, (pname, pty)) in finfo.params.iter().enumerate() {
                param_names.push(format!("arg_{}", idx));
                if pname != "_" {
                    fl.vars.insert(pname.clone(), MirPlace::Param(idx));
                    if let Ty::Named(def_id) = pty {
                        fl.var_named_ty.insert(pname.clone(), def_id.clone());
                    }
                }
            }
            fl.emit(MirStmt::Safepoint);
            let ret = fl.lower_expr(&finfo.body, None)?;
            let mir_fn = fl.finish_fn(sym, param_names, ret);
            ctx.functions.push(mir_fn);
        }
    }

    let entry_fn = match mode {
        LowerMode::Main => {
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

    Ok(MirProgram {
        module_name: ws.module_name.clone(),
        functions: ctx.functions,
        closures: ctx.closures,
        entry_fn,
    })
}

struct WorkspaceLowerer<'a> {
    ws: &'a CheckedWorkspace,
    functions: Vec<MirFn>,
    closures: Vec<MirClosureFn>,
    next_closure_id: usize,
    next_env_id: usize,
    fn_wrappers: BTreeMap<(PkgId, String), String>,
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
    var_named_ty: BTreeMap<String, DefId>,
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
                for adt in pkg.adts.values() {
                    if let Some(v) = adt.variants.iter().find(|v| v.name == q.name) {
                        if v.fields.is_empty() {
                            let d = self.alloc_local();
                            self.emit(MirStmt::MakeBox {
                                dst: d,
                                kind: BoxKind::Adt,
                                tag: v.tag,
                                fields: Vec::new(),
                            });
                            return Ok(d);
                        }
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
            Expr::RecordLit { name, fields, .. } => {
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
                let mut cl = FnLowerer::new(self.ctx, cur_pkg, imports, true);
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
                let then_body = std::mem::replace(&mut self.stmts, Vec::new());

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
                let try_body = std::mem::replace(&mut self.stmts, Vec::new());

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
                            let pid = self.resolve_pkg(name).unwrap();
                            let einfo = &self.ctx.ws.packages[pid].errors[&name.name];
                            let tag = einfo.tag;
                            let mut fbinds = Vec::new();
                            for (fname, subpat) in fields {
                                let idx = einfo.fields.iter().position(|(n, _)| n == fname).unwrap() as u32;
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
                            let pid = self.resolve_pkg(name).unwrap();
                            let einfo = &self.ctx.ws.packages[pid].errors[&name.name];
                            (Some(einfo.tag), None, Vec::new())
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
            Expr::Provide { layer, body, .. } => {
                let layer_local = self.lower_expr(layer, env_var)?;
                let eid = self.ctx.next_env_id;
                self.ctx.next_env_id += 1;
                let env_name = format!("env_{}", eid);

                let saved = std::mem::take(&mut self.stmts);
                let body_res = self.lower_expr(body, Some(&env_name))?;
                let body_stmts = std::mem::replace(&mut self.stmts, saved);

                self.emit(MirStmt::WithLayerEnv {
                    env_name,
                    parent_env: env_var.map(|s| s.to_string()),
                    layer: layer_local,
                    body: body_stmts,
                });
                Ok(body_res)
            }
            Expr::ProvideMerge { base, other, .. } => {
                let b = self.lower_expr(base, env_var)?;
                let o = self.lower_expr(other, env_var)?;
                let d = self.alloc_local();
                self.emit(MirStmt::LayerMerge { dst: d, base: b, other: o });
                Ok(d)
            }
        }
    }

    fn lower_app(&mut self, callee: &Expr, args: &[Expr], env_var: Option<&str>) -> Result<LocalId, String> {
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
                if let Some(pid) = self.resolve_pkg(q) {
                    let pkg = &self.ctx.ws.packages[pid];
                    // ADT constructor?
                    for adt in pkg.adts.values() {
                        if let Some(v) = adt.variants.iter().find(|v| v.name == q.name) {
                            let tag = v.tag;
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

    fn bind_pattern_mir(&mut self, pat: &Pattern, val_local: LocalId, rec_ty: Option<DefId>) -> Result<(), String> {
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
                for (i, p) in pats.iter().enumerate() {
                    let elem = self.alloc_local();
                    self.emit(MirStmt::BoxGet { dst: elem, target: val_local, index: i as u32 });
                    self.bind_pattern_mir(p, elem, None)?;
                }
                Ok(())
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
                    let fl = self.alloc_local();
                    self.emit(MirStmt::BoxGet { dst: fl, target: val_local, index: idx });
                    match subpat {
                        Some(p) => self.bind_pattern_mir(p, fl, None)?,
                        None => {
                            self.vars.insert(fname.clone(), MirPlace::Local(fl));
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
                let pid = self.resolve_pkg(name).unwrap();
                let pkg = &self.ctx.ws.packages[pid];
                for adt in pkg.adts.values() {
                    if let Some(v) = adt.variants.iter().find(|v| v.name == name.name) {
                        let tag = v.tag;
                        for (i, a) in args.iter().enumerate() {
                            self.collect_pat_binds(a, vec![i as u32], binds);
                        }
                        return Ok(MirPatCond::TagEq(tag));
                    }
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
        match pat {
            Pattern::Var(name, _) => {
                let l = self.alloc_local();
                self.vars.insert(name.clone(), MirPlace::Local(l));
                binds.push((path, l));
            }
            Pattern::Tuple(elems, _) => {
                for (i, e) in elems.iter().enumerate() {
                    let mut p = path.clone();
                    p.push(i as u32);
                    self.collect_pat_binds(e, p, binds);
                }
            }
            _ => {}
        }
    }

    fn infer_expr_record_ty(&self, expr: &Expr) -> Option<DefId> {
        match expr {
            Expr::RecordLit { name, .. } => {
                let pid = self.resolve_pkg(name)?;
                if self.ctx.ws.packages[pid].records.contains_key(&name.name) {
                    Some(DefId { pkg: pid, name: name.name.clone() })
                } else {
                    None
                }
            }
            Expr::Var(q) if q.alias.is_none() => self.var_named_ty.get(&q.name).cloned(),
            Expr::App { callee, .. } => {
                if let Expr::Var(q) = callee.as_ref() {
                    let pid = self.resolve_pkg(q)?;
                    if let Some(f) = self.ctx.ws.packages[pid].functions.get(&q.name) {
                        if let Ty::Named(def_id) = &f.ret {
                            return Some(def_id.clone());
                        }
                    }
                }
                None
            }
            _ => None,
        }
    }

    fn resolve_field_index(&self, target: &Expr, field: &str) -> Result<u32, String> {
        if let Some(def_id) = self.infer_expr_record_ty(target) {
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
        ("clock", "sleepMs") => Some(BuiltinOp::ClockSleepMs),
        ("clock", "nowMs") => Some(BuiltinOp::ClockNowMs),
        ("fiber", "yieldNow") => Some(BuiltinOp::FiberYieldNow),
        ("fiber", "workerId") => Some(BuiltinOp::FiberWorkerId),
        ("fiber", "fork") => Some(BuiltinOp::FiberFork),
        ("fiber", "join") => Some(BuiltinOp::FiberJoin),
        ("fiber", "zip") => Some(BuiltinOp::FiberZip),
        ("fiber", "all") => Some(BuiltinOp::FiberAll),
        ("scope", "acquireRelease") => Some(BuiltinOp::ScopeAcquireRelease),
        ("slab", "fromList") => Some(BuiltinOp::SlabFromList),
        ("slab", "len") => Some(BuiltinOp::SlabLen),
        ("slab", "get") => Some(BuiltinOp::SlabGet),
        ("int", "toString") => Some(BuiltinOp::IntToString),
        ("str", "concat") => Some(BuiltinOp::StrConcat),
        ("list", "len") => Some(BuiltinOp::ListLen),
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
