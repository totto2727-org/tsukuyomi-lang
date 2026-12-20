use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use tky_pkg::WorkspaceGraph;
use tky_syntax::ast::*;

use crate::checker::{CheckedPackage, CheckedTest, TypeError};

pub fn check_unused_workspace(
    graph: &WorkspaceGraph,
    packages: &[CheckedPackage],
    parsed_pkg_files: &[Vec<(PathBuf, ModuleFile)>],
    bb_tests: &[&CheckedTest],
) -> Result<(), TypeError> {
    for (pkg_id, files) in parsed_pkg_files.iter().enumerate() {
        check_unused_package(graph, packages, pkg_id, files)?;
    }

    for t in bb_tests {
        let mut checker = LocalUnusedChecker {
            file: &t.file,
            scopes: Vec::new(),
        };
        checker.check_expr(&t.body)?;
    }

    Ok(())
}

fn check_unused_package(
    graph: &WorkspaceGraph,
    packages: &[CheckedPackage],
    pkg_id: usize,
    files: &[(PathBuf, ModuleFile)],
) -> Result<(), TypeError> {
    let pkg = &packages[pkg_id];
    let graph_pkg = &graph.packages[pkg_id];

    // 1. Collect all package alias references & local symbol references (excluding self-references)
    let mut used_aliases: BTreeSet<String> = BTreeSet::new();
    let mut used_local_names: BTreeSet<String> = BTreeSet::new();

    // Map ADT variant names -> ADT type name in this package
    let mut variant_to_adt: BTreeMap<String, String> = BTreeMap::new();
    for (adt_name, adt_info) in &pkg.adts {
        for v in &adt_info.variants {
            variant_to_adt.insert(v.name.clone(), adt_name.clone());
        }
    }

    // Collect FnSig requires/ensures by function name so we check param usage against them too
    let mut sig_contracts: BTreeMap<String, (Vec<&Expr>, Vec<&Expr>)> = BTreeMap::new();
    for (_, mf) in files {
        for decl in &mf.decls {
            if let Decl::FnSig(s) = decl {
                let entry = sig_contracts.entry(s.name.clone()).or_default();
                entry.0.extend(s.requires.iter());
                entry.1.extend(s.ensures.iter());
            }
        }
    }

    for (file, mf) in files {
        for decl in &mf.decls {
            let mut decl_aliases = BTreeSet::new();
            let mut decl_locals = BTreeSet::new();
            let self_name: Option<&str> = match decl {
                Decl::TypeAdt(d) => {
                    for v in &d.variants {
                        for fty in &v.fields {
                            collect_type_refs(fty, &mut decl_aliases, &mut decl_locals);
                        }
                    }
                    Some(d.name.as_str())
                }
                Decl::TypeRefinement(d) => {
                    collect_type_refs(&d.base_ty, &mut decl_aliases, &mut decl_locals);
                    collect_expr_refs(&d.predicate, &mut decl_aliases, &mut decl_locals);
                    Some(d.name.as_str())
                }
                Decl::Record(d) => {
                    for f in &d.fields {
                        collect_type_refs(&f.ty, &mut decl_aliases, &mut decl_locals);
                    }
                    Some(d.name.as_str())
                }
                Decl::Error(d) => {
                    for f in &d.fields {
                        collect_type_refs(&f.ty, &mut decl_aliases, &mut decl_locals);
                    }
                    Some(d.name.as_str())
                }
                Decl::Capability(d) => {
                    for op in &d.ops {
                        collect_type_refs(&op.ty, &mut decl_aliases, &mut decl_locals);
                    }
                    Some(d.name.as_str())
                }
                Decl::Layer(d) => {
                    collect_qname_ref(&d.provides, &mut decl_aliases, &mut decl_locals);
                    for err in &d.errors {
                        collect_qname_ref(err, &mut decl_aliases, &mut decl_locals);
                    }
                    for req in &d.requires {
                        collect_qname_ref(req, &mut decl_aliases, &mut decl_locals);
                    }
                    match &d.kind {
                        LayerKind::Pure { ops } => {
                            for op in ops {
                                collect_expr_refs(&op.body, &mut decl_aliases, &mut decl_locals);
                            }
                        }
                        LayerKind::Effect { body } => {
                            collect_expr_refs(body, &mut decl_aliases, &mut decl_locals);
                        }
                        LayerKind::Scoped { acquire, release, make } => {
                            collect_expr_refs(acquire, &mut decl_aliases, &mut decl_locals);
                            collect_expr_refs(release, &mut decl_aliases, &mut decl_locals);
                            collect_expr_refs(make, &mut decl_aliases, &mut decl_locals);
                        }
                    }
                    Some(d.name.as_str())
                }
                Decl::Flow(d) => {
                    collect_qname_ref(&d.adt, &mut decl_aliases, &mut decl_locals);
                    for inv in &d.invariants {
                        collect_expr_refs(&inv.expr, &mut decl_aliases, &mut decl_locals);
                    }
                    Some(d.name.as_str())
                }
                Decl::ForeignFn(d) => {
                    collect_type_refs(&d.ty, &mut decl_aliases, &mut decl_locals);
                    Some(d.name.as_str())
                }
                Decl::FnSig(d) => {
                    collect_type_refs(&d.ty, &mut decl_aliases, &mut decl_locals);
                    for e in &d.requires {
                        collect_expr_refs(e, &mut decl_aliases, &mut decl_locals);
                    }
                    for e in &d.ensures {
                        collect_expr_refs(e, &mut decl_aliases, &mut decl_locals);
                    }
                    Some(d.name.as_str())
                }
                Decl::FnDef(d) => {
                    for p in &d.params {
                        if let Some(ty) = &p.ty {
                            collect_type_refs(ty, &mut decl_aliases, &mut decl_locals);
                        }
                    }
                    if let Some(ret) = &d.ret_ty {
                        collect_type_refs(ret, &mut decl_aliases, &mut decl_locals);
                    }
                    if let Some(errs) = &d.errors {
                        for e in errs {
                            collect_qname_ref(e, &mut decl_aliases, &mut decl_locals);
                        }
                    }
                    if let Some(caps) = &d.caps {
                        for c in caps {
                            collect_qname_ref(c, &mut decl_aliases, &mut decl_locals);
                        }
                    }
                    for e in &d.requires {
                        collect_expr_refs(e, &mut decl_aliases, &mut decl_locals);
                    }
                    for e in &d.ensures {
                        collect_expr_refs(e, &mut decl_aliases, &mut decl_locals);
                    }
                    collect_expr_refs(&d.body, &mut decl_aliases, &mut decl_locals);
                    Some(d.name.as_str())
                }
                Decl::Test(d) => {
                    collect_expr_refs(&d.body, &mut decl_aliases, &mut decl_locals);
                    None
                }
            };

            used_aliases.extend(decl_aliases);
            for name in decl_locals {
                if self_name != Some(name.as_str()) {
                    used_local_names.insert(name.clone());
                }
                if let Some(adt_name) = variant_to_adt.get(&name) {
                    if self_name != Some(adt_name.as_str()) {
                        used_local_names.insert(adt_name.clone());
                    }
                }
            }

            // 3. Check local unused bindings inside this declaration
            let mut local_checker = LocalUnusedChecker {
                file,
                scopes: Vec::new(),
            };
            match decl {
                Decl::FnDef(d) => {
                    let (sig_reqs, sig_enss) = sig_contracts
                        .get(&d.name)
                        .map(|(r, e)| (r.as_slice(), e.as_slice()))
                        .unwrap_or((&[], &[]));
                    local_checker.check_fn_def(d, sig_reqs, sig_enss)?;
                }
                Decl::Layer(d) => match &d.kind {
                    LayerKind::Pure { ops } => {
                        for op in ops {
                            local_checker.check_expr(&op.body)?;
                        }
                    }
                    LayerKind::Effect { body } => {
                        local_checker.check_expr(body)?;
                    }
                    LayerKind::Scoped { acquire, release, make } => {
                        local_checker.check_expr(acquire)?;
                        local_checker.check_expr(release)?;
                        local_checker.check_expr(make)?;
                    }
                },
                Decl::TypeRefinement(d) => {
                    local_checker.check_expr(&d.predicate)?;
                }
                Decl::Test(d) => {
                    local_checker.check_expr(&d.body)?;
                }
                _ => {}
            }
        }
    }

    // 1b. Reject unused `tky.pkg` package imports
    for imp in &graph_pkg.manifest.imports {
        if !used_aliases.contains(&imp.alias) {
            return Err(TypeError {
                file: pkg.dir.join("tky.pkg"),
                span: Span::dummy(),
                message: format!(
                    "unused package import `{}` (alias `@{}`)",
                    imp.path, imp.alias
                ),
            });
        }
    }

    // 2. Reject unused `Private` top-level items
    for (file, mf) in files {
        for decl in &mf.decls {
            match decl {
                Decl::FnDef(d) => {
                    let is_entry = pkg.is_main && d.name == "main";
                    let vis = pkg
                        .functions
                        .get(&d.name)
                        .map(|f| f.vis)
                        .unwrap_or(d.vis);
                    if vis == Visibility::Private && !is_entry && !used_local_names.contains(&d.name)
                    {
                        return Err(TypeError {
                            file: file.clone(),
                            span: d.span,
                            message: format!("unused private function `{}`", d.name),
                        });
                    }
                }
                Decl::ForeignFn(d) => {
                    if d.vis == Visibility::Private && !used_local_names.contains(&d.name) {
                        return Err(TypeError {
                            file: file.clone(),
                            span: d.span,
                            message: format!("unused private foreign function `{}`", d.name),
                        });
                    }
                }
                Decl::TypeAdt(d) => {
                    if d.vis == Visibility::Private && !used_local_names.contains(&d.name) {
                        return Err(TypeError {
                            file: file.clone(),
                            span: d.span,
                            message: format!("unused private type `{}`", d.name),
                        });
                    }
                }
                Decl::TypeRefinement(d) => {
                    if d.vis == Visibility::Private && !used_local_names.contains(&d.name) {
                        return Err(TypeError {
                            file: file.clone(),
                            span: d.span,
                            message: format!("unused private refinement type `{}`", d.name),
                        });
                    }
                }
                Decl::Record(d) => {
                    if d.vis == Visibility::Private && !used_local_names.contains(&d.name) {
                        return Err(TypeError {
                            file: file.clone(),
                            span: d.span,
                            message: format!("unused private record `{}`", d.name),
                        });
                    }
                }
                Decl::Error(d) => {
                    if d.vis == Visibility::Private && !used_local_names.contains(&d.name) {
                        return Err(TypeError {
                            file: file.clone(),
                            span: d.span,
                            message: format!("unused private error `{}`", d.name),
                        });
                    }
                }
                Decl::Capability(d) => {
                    if d.vis == Visibility::Private && !used_local_names.contains(&d.name) {
                        return Err(TypeError {
                            file: file.clone(),
                            span: d.span,
                            message: format!("unused private capability `{}`", d.name),
                        });
                    }
                }
                Decl::Layer(d) => {
                    if d.vis == Visibility::Private && !used_local_names.contains(&d.name) {
                        return Err(TypeError {
                            file: file.clone(),
                            span: d.span,
                            message: format!("unused private layer `{}`", d.name),
                        });
                    }
                }
                Decl::Flow(_) | Decl::FnSig(_) | Decl::Test(_) => {}
            }
        }
    }

    Ok(())
}

fn collect_qname_ref(
    q: &QualifiedName,
    aliases: &mut BTreeSet<String>,
    locals: &mut BTreeSet<String>,
) {
    if let Some(alias) = &q.alias {
        aliases.insert(alias.clone());
    } else {
        locals.insert(q.name.clone());
    }
}

fn collect_type_refs(
    ty: &TypeExpr,
    aliases: &mut BTreeSet<String>,
    locals: &mut BTreeSet<String>,
) {
    match ty {
        TypeExpr::Named(q) => collect_qname_ref(q, aliases, locals),
        TypeExpr::App { head, args, .. } => {
            collect_qname_ref(head, aliases, locals);
            for a in args {
                collect_type_refs(a, aliases, locals);
            }
        }
        TypeExpr::Tuple(elems, _) => {
            for e in elems {
                collect_type_refs(e, aliases, locals);
            }
        }
        TypeExpr::Fn {
            params,
            ret,
            errors,
            caps,
            ..
        } => {
            for p in params {
                collect_type_refs(p, aliases, locals);
            }
            collect_type_refs(ret, aliases, locals);
            for e in errors {
                collect_qname_ref(e, aliases, locals);
            }
            for c in caps {
                collect_qname_ref(c, aliases, locals);
            }
        }
        TypeExpr::Unit(_) | TypeExpr::Var(_, _) => {}
    }
}

fn collect_pattern_refs(
    pat: &Pattern,
    aliases: &mut BTreeSet<String>,
    locals: &mut BTreeSet<String>,
) {
    match pat {
        Pattern::Wildcard(_)
        | Pattern::Var(_, _)
        | Pattern::Int(_, _)
        | Pattern::Bool(_, _)
        | Pattern::String(_, _)
        | Pattern::Unit(_) => {}
        Pattern::Tuple(elems, _) => {
            for p in elems {
                collect_pattern_refs(p, aliases, locals);
            }
        }
        Pattern::Ctor { name, args, .. } => {
            collect_qname_ref(name, aliases, locals);
            for a in args {
                collect_pattern_refs(a, aliases, locals);
            }
        }
        Pattern::Record { name, fields, .. } => {
            collect_qname_ref(name, aliases, locals);
            for (_, opt_pat) in fields {
                if let Some(sub) = opt_pat {
                    collect_pattern_refs(sub, aliases, locals);
                }
            }
        }
    }
}

fn collect_expr_refs(
    expr: &Expr,
    aliases: &mut BTreeSet<String>,
    locals: &mut BTreeSet<String>,
) {
    match expr {
        Expr::Int(_, _) | Expr::Bool(_, _) | Expr::String(_, _) | Expr::Unit(_) => {}
        Expr::Var(q) => collect_qname_ref(q, aliases, locals),
        Expr::CapOp { cap, .. } => collect_qname_ref(cap, aliases, locals),
        Expr::OpTable { ops, .. } => {
            for op in ops {
                collect_expr_refs(&op.body, aliases, locals);
            }
        }
        Expr::RecordLit { name, fields, .. } => {
            collect_qname_ref(name, aliases, locals);
            for (_, v) in fields {
                collect_expr_refs(v, aliases, locals);
            }
        }
        Expr::FieldAccess { target, .. } => collect_expr_refs(target, aliases, locals),
        Expr::Tuple(elems, _) | Expr::List(elems, _) => {
            for e in elems {
                collect_expr_refs(e, aliases, locals);
            }
        }
        Expr::Block(stmts, _) => {
            for s in stmts {
                match s {
                    Stmt::Let { pat, ty, value, .. } => {
                        collect_pattern_refs(pat, aliases, locals);
                        if let Some(t) = ty {
                            collect_type_refs(t, aliases, locals);
                        }
                        collect_expr_refs(value, aliases, locals);
                    }
                    Stmt::Expr(e) => collect_expr_refs(e, aliases, locals),
                }
            }
        }
        Expr::Lambda { params, body, .. } => {
            for p in params {
                if let Some(t) = &p.ty {
                    collect_type_refs(t, aliases, locals);
                }
            }
            collect_expr_refs(body, aliases, locals);
        }
        Expr::App { callee, args, .. } => {
            collect_expr_refs(callee, aliases, locals);
            for a in args {
                collect_expr_refs(a, aliases, locals);
            }
        }
        Expr::Unary { expr, .. } | Expr::Raise { expr, .. } => {
            collect_expr_refs(expr, aliases, locals);
        }
        Expr::Binary { lhs, rhs, .. } => {
            collect_expr_refs(lhs, aliases, locals);
            collect_expr_refs(rhs, aliases, locals);
        }
        Expr::If {
            cond,
            then_branch,
            else_branch,
            ..
        } => {
            collect_expr_refs(cond, aliases, locals);
            collect_expr_refs(then_branch, aliases, locals);
            collect_expr_refs(else_branch, aliases, locals);
        }
        Expr::Match { scrutinee, arms, .. } => {
            collect_expr_refs(scrutinee, aliases, locals);
            for arm in arms {
                collect_pattern_refs(&arm.pat, aliases, locals);
                collect_expr_refs(&arm.body, aliases, locals);
            }
        }
        Expr::Catch { expr, arms, .. } => {
            collect_expr_refs(expr, aliases, locals);
            for arm in arms {
                collect_pattern_refs(&arm.pat, aliases, locals);
                collect_expr_refs(&arm.body, aliases, locals);
            }
        }
        Expr::Provide { layer, body, .. } => {
            collect_expr_refs(layer, aliases, locals);
            collect_expr_refs(body, aliases, locals);
        }
        Expr::ProvideMerge { base, other, .. } => {
            collect_expr_refs(base, aliases, locals);
            collect_expr_refs(other, aliases, locals);
        }
        Expr::Handle {
            body,
            op_arms,
            return_arm,
            ..
        } => {
            collect_expr_refs(body, aliases, locals);
            for arm in op_arms {
                collect_qname_ref(&arm.cap, aliases, locals);
                collect_expr_refs(&arm.body, aliases, locals);
            }
            if let Some((_, ret_body)) = return_arm {
                collect_expr_refs(ret_body, aliases, locals);
            }
        }
    }
}

#[derive(Debug, Clone)]
struct LocalBinding {
    name: String,
    span: Span,
    kind: &'static str,
    used: bool,
}

struct LocalUnusedChecker<'a> {
    file: &'a Path,
    scopes: Vec<Vec<LocalBinding>>,
}

impl<'a> LocalUnusedChecker<'a> {
    fn push_scope(&mut self, bindings: Vec<LocalBinding>) {
        self.scopes.push(bindings);
    }

    fn pop_and_check(&mut self) -> Result<(), TypeError> {
        if let Some(scope) = self.scopes.pop() {
            for b in scope {
                if !b.used && !b.name.starts_with('_') {
                    return Err(TypeError {
                        file: self.file.to_path_buf(),
                        span: b.span,
                        message: format!("unused {} `{}`", b.kind, b.name),
                    });
                }
            }
        }
        Ok(())
    }

    fn mark_used(&mut self, name: &str) {
        for scope in self.scopes.iter_mut().rev() {
            for b in scope.iter_mut().rev() {
                if b.name == name {
                    b.used = true;
                    return;
                }
            }
        }
    }

    fn check_fn_def(
        &mut self,
        fdef: &FnDefDecl,
        sig_reqs: &[&Expr],
        sig_enss: &[&Expr],
    ) -> Result<(), TypeError> {
        let bindings: Vec<LocalBinding> = fdef
            .params
            .iter()
            .filter(|p| !p.name.starts_with('_'))
            .map(|p| LocalBinding {
                name: p.name.clone(),
                span: p.span,
                kind: "parameter",
                used: false,
            })
            .collect();
        self.push_scope(bindings);

        for req in sig_reqs.iter().copied().chain(fdef.requires.iter()) {
            self.check_expr(req)?;
        }
        for ens in sig_enss.iter().copied().chain(fdef.ensures.iter()) {
            if let Expr::Lambda { .. } = ens {
                self.check_expr(ens)?;
            } else {
                // `ensures` without lambda implicitly introduces `result`
                self.push_scope(vec![LocalBinding {
                    name: "result".to_string(),
                    span: ens.span(),
                    kind: "ensures result",
                    used: true,
                }]);
                self.check_expr(ens)?;
                self.pop_and_check()?;
            }
        }
        self.check_expr(&fdef.body)?;
        self.pop_and_check()
    }

    fn check_expr(&mut self, expr: &Expr) -> Result<(), TypeError> {
        match expr {
            Expr::Int(_, _) | Expr::Bool(_, _) | Expr::String(_, _) | Expr::Unit(_) => Ok(()),
            Expr::Var(q) => {
                if q.alias.is_none() {
                    self.mark_used(&q.name);
                }
                Ok(())
            }
            Expr::CapOp { .. } => Ok(()),
            Expr::OpTable { ops, .. } => {
                for op in ops {
                    self.check_expr(&op.body)?;
                }
                Ok(())
            }
            Expr::RecordLit { fields, .. } => {
                for (_, v) in fields {
                    self.check_expr(v)?;
                }
                Ok(())
            }
            Expr::FieldAccess { target, .. } => self.check_expr(target),
            Expr::Tuple(elems, _) | Expr::List(elems, _) => {
                for e in elems {
                    self.check_expr(e)?;
                }
                Ok(())
            }
            Expr::Block(stmts, _) => {
                self.push_scope(Vec::new());
                for stmt in stmts {
                    match stmt {
                        Stmt::Let { pat, value, .. } => {
                            self.check_expr(value)?;
                            let mut pat_bindings = Vec::new();
                            collect_pattern_bindings(pat, "local variable", &mut pat_bindings);
                            if let Some(cur) = self.scopes.last_mut() {
                                for new_b in pat_bindings {
                                    // If shadowing an unused binding in the same block, reject it now
                                    if let Some(prev) =
                                        cur.iter().rev().find(|b| b.name == new_b.name)
                                    {
                                        if !prev.used && !prev.name.starts_with('_') {
                                            return Err(TypeError {
                                                file: self.file.to_path_buf(),
                                                span: prev.span,
                                                message: format!(
                                                    "unused {} `{}`",
                                                    prev.kind, prev.name
                                                ),
                                            });
                                        }
                                    }
                                    cur.push(new_b);
                                }
                            }
                        }
                        Stmt::Expr(e) => {
                            self.check_expr(e)?;
                        }
                    }
                }
                self.pop_and_check()
            }
            Expr::Lambda { params, body, .. } => {
                let bindings: Vec<LocalBinding> = params
                    .iter()
                    .filter(|p| !p.name.starts_with('_'))
                    .map(|p| LocalBinding {
                        name: p.name.clone(),
                        span: p.span,
                        kind: "parameter",
                        used: false,
                    })
                    .collect();
                self.push_scope(bindings);
                self.check_expr(body)?;
                self.pop_and_check()
            }
            Expr::App { callee, args, .. } => {
                self.check_expr(callee)?;
                for a in args {
                    self.check_expr(a)?;
                }
                Ok(())
            }
            Expr::Unary { expr, .. } | Expr::Raise { expr, .. } => self.check_expr(expr),
            Expr::Binary { lhs, rhs, .. } => {
                self.check_expr(lhs)?;
                self.check_expr(rhs)
            }
            Expr::If {
                cond,
                then_branch,
                else_branch,
                ..
            } => {
                self.check_expr(cond)?;
                self.check_expr(then_branch)?;
                self.check_expr(else_branch)
            }
            Expr::Match { scrutinee, arms, .. } => {
                self.check_expr(scrutinee)?;
                for arm in arms {
                    let mut bindings = Vec::new();
                    collect_pattern_bindings(&arm.pat, "pattern binding", &mut bindings);
                    self.push_scope(bindings);
                    self.check_expr(&arm.body)?;
                    self.pop_and_check()?;
                }
                Ok(())
            }
            Expr::Catch { expr, arms, .. } => {
                self.check_expr(expr)?;
                for arm in arms {
                    let mut bindings = Vec::new();
                    collect_pattern_bindings(&arm.pat, "catch binding", &mut bindings);
                    self.push_scope(bindings);
                    self.check_expr(&arm.body)?;
                    self.pop_and_check()?;
                }
                Ok(())
            }
            Expr::Provide { layer, body, .. } => {
                self.check_expr(layer)?;
                self.check_expr(body)
            }
            Expr::ProvideMerge { base, other, .. } => {
                self.check_expr(base)?;
                self.check_expr(other)
            }
            Expr::Handle {
                body,
                op_arms,
                return_arm,
                ..
            } => {
                self.check_expr(body)?;
                for arm in op_arms {
                    let mut bindings = Vec::new();
                    for p in &arm.params {
                        if !p.starts_with('_') {
                            bindings.push(LocalBinding {
                                name: p.clone(),
                                span: arm.span,
                                kind: "handler parameter",
                                used: false,
                            });
                        }
                    }
                    if !arm.k_param.starts_with('_') {
                        bindings.push(LocalBinding {
                            name: arm.k_param.clone(),
                            span: arm.span,
                            kind: "continuation parameter",
                            used: false,
                        });
                    }
                    self.push_scope(bindings);
                    self.check_expr(&arm.body)?;
                    self.pop_and_check()?;
                }
                if let Some((ret_name, ret_body)) = return_arm {
                    let mut bindings = Vec::new();
                    if !ret_name.starts_with('_') {
                        bindings.push(LocalBinding {
                            name: ret_name.clone(),
                            span: ret_body.span(),
                            kind: "handler return binding",
                            used: false,
                        });
                    }
                    self.push_scope(bindings);
                    self.check_expr(ret_body)?;
                    self.pop_and_check()?;
                }
                Ok(())
            }
        }
    }
}

fn collect_pattern_bindings(pat: &Pattern, kind: &'static str, out: &mut Vec<LocalBinding>) {
    match pat {
        Pattern::Wildcard(_)
        | Pattern::Int(_, _)
        | Pattern::Bool(_, _)
        | Pattern::String(_, _)
        | Pattern::Unit(_) => {}
        Pattern::Var(name, span) => {
            if !name.starts_with('_') {
                out.push(LocalBinding {
                    name: name.clone(),
                    span: *span,
                    kind,
                    used: false,
                });
            }
        }
        Pattern::Tuple(elems, _) => {
            for p in elems {
                collect_pattern_bindings(p, kind, out);
            }
        }
        Pattern::Ctor { args, .. } => {
            for a in args {
                collect_pattern_bindings(a, kind, out);
            }
        }
        Pattern::Record { fields, span, .. } => {
            for (field_name, opt_pat) in fields {
                if let Some(sub) = opt_pat {
                    collect_pattern_bindings(sub, kind, out);
                } else if !field_name.starts_with('_') {
                    out.push(LocalBinding {
                        name: field_name.clone(),
                        span: *span,
                        kind,
                        used: false,
                    });
                }
            }
        }
    }
}
