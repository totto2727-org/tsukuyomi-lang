use crate::solver::{prove_entailment, Formula, LinExpr, LinIneq, ProveOutcome};
use std::collections::BTreeMap;
use std::path::PathBuf;
use tky_syntax::ast::{BinOp, Expr, Pattern, QualifiedName, Span, Stmt, UnOp};
use tky_types::{CheckedWorkspace, DefId, FnInfo, PkgId, Ty};

#[derive(Debug, Clone)]
pub struct ContractProofResult {
    pub fn_name: String,
    pub kind: String,
    pub file: PathBuf,
    pub span: Span,
    pub outcome: ProveOutcome,
}

impl ContractProofResult {
    pub fn passed(&self) -> bool {
        self.outcome == ProveOutcome::Proved
    }
}

pub fn verify_contracts(ws: &CheckedWorkspace) -> Vec<ContractProofResult> {
    let mut results = Vec::new();
    for pkg in &ws.packages {
        for finfo in pkg.functions.values() {
            let mut checker = FnContractChecker {
                ws,
                pkg_id: pkg.pkg_id,
                finfo,
                next_tmp: 0,
                results: &mut results,
            };
            checker.check_function();
        }
    }
    results
}

struct FnContractChecker<'a> {
    ws: &'a CheckedWorkspace,
    pkg_id: PkgId,
    finfo: &'a FnInfo,
    next_tmp: usize,
    results: &'a mut Vec<ContractProofResult>,
}

impl<'a> FnContractChecker<'a> {
    fn fresh_var(&mut self, prefix: &str) -> String {
        let id = self.next_tmp;
        self.next_tmp += 1;
        format!("_{}_{}", prefix, id)
    }

    fn lookup_refinement_formula(&self, def_id: &DefId, target: &LinExpr) -> Option<Formula> {
        let refi = self.ws.packages[def_id.pkg].refinements.get(&def_id.name)?;
        let f = expr_to_formula(&refi.predicate, &BTreeMap::new())?;
        Some(f.substitute("self", target))
    }

    fn resolve_pkg(&self, q: &QualifiedName) -> Option<PkgId> {
        if let Some(alias) = &q.alias {
            self.ws.packages[self.pkg_id].imports.get(alias).copied()
        } else {
            Some(self.pkg_id)
        }
    }

    fn check_function(&mut self) {
        let mut hyps: Vec<Formula> = Vec::new();
        let env: BTreeMap<String, LinExpr> = BTreeMap::new();

        // 1. Add parameter refinement predicates as hypotheses
        for (pname, pty) in &self.finfo.params {
            if let Ty::Refined(def_id, _) = pty {
                if let Some(f) = self.lookup_refinement_formula(def_id, &LinExpr::var(pname)) {
                    hyps.push(f);
                }
            }
        }

        // 2. Add function `requires` clauses as hypotheses
        for req in &self.finfo.requires {
            if let Some(f) = expr_to_formula(req, &env) {
                hyps.push(f);
            }
        }

        // 3. Walk function body to check call-site `requires`/refinements and return `ensures`/refinements
        self.check_expr_as_return(&self.finfo.body.clone(), &hyps, &env);
    }

    fn check_expr_as_return(&mut self, expr: &Expr, hyps: &[Formula], env: &BTreeMap<String, LinExpr>) {
        match expr {
            Expr::Block(stmts, _) => {
                let mut cur_hyps = hyps.to_vec();
                let mut cur_env = env.clone();
                for (i, stmt) in stmts.iter().enumerate() {
                    let is_last = i + 1 == stmts.len();
                    match stmt {
                        Stmt::Let { pat, value, .. } => {
                            self.check_expr_calls(value, &cur_hyps, &cur_env);
                            if let Pattern::Var(vname, _) = pat {
                                if let Some(lin) = expr_to_lin(value, &cur_env) {
                                    cur_hyps.push(Formula::eq(&LinExpr::var(vname), &lin));
                                    cur_env.insert(vname.clone(), lin);
                                } else {
                                    // If `value` is a call to a function with ensures or refined return type (or Type.decode)
                                    self.assume_call_postcondition(value, &LinExpr::var(vname), &cur_env, &mut cur_hyps);
                                }
                            }
                        }
                        Stmt::Expr(e) => {
                            if is_last {
                                self.check_expr_as_return(e, &cur_hyps, &cur_env);
                            } else {
                                self.check_expr_calls(e, &cur_hyps, &cur_env);
                            }
                        }
                    }
                }
            }
            Expr::If { cond, then_branch, else_branch, .. } => {
                self.check_expr_calls(cond, hyps, env);
                let cond_f = expr_to_formula(cond, env);
                let mut then_hyps = hyps.to_vec();
                let mut else_hyps = hyps.to_vec();
                if let Some(cf) = cond_f {
                    then_hyps.push(cf.clone());
                    else_hyps.push(Formula::Not(Box::new(cf)));
                }
                self.check_expr_as_return(then_branch, &then_hyps, env);
                self.check_expr_as_return(else_branch, &else_hyps, env);
            }
            Expr::Match { scrutinee, arms, .. } => {
                self.check_expr_calls(scrutinee, hyps, env);
                let scrut_lin = expr_to_lin(scrutinee, env);
                let mut running_hyps = hyps.to_vec();
                for arm in arms {
                    let mut arm_hyps = running_hyps.clone();
                    if let (Some(sl), Pattern::Int(k, _)) = (&scrut_lin, &arm.pat) {
                        arm_hyps.push(Formula::eq(sl, &LinExpr::constant(*k)));
                        running_hyps.push(Formula::neq(sl, &LinExpr::constant(*k)));
                    }
                    self.check_expr_as_return(&arm.body, &arm_hyps, env);
                }
            }
            Expr::Raise { expr, .. } => {
                self.check_expr_calls(expr, hyps, env);
            }
            Expr::Catch { expr, arms, .. } => {
                self.check_expr_as_return(expr, hyps, env);
                for arm in arms {
                    self.check_expr_as_return(&arm.body, hyps, env);
                }
            }
            Expr::Provide { layer, body, .. } => {
                self.check_expr_calls(layer, hyps, env);
                self.check_expr_as_return(body, hyps, env);
            }
            _ => {
                self.check_expr_calls(expr, hyps, env);
                // Check return obligations (`ensures` and refined return type)
                if self.finfo.ensures.is_empty() && !matches!(self.finfo.ret, Ty::Refined(_, _)) {
                    return;
                }
                let mut ret_hyps = hyps.to_vec();
                let ret_lin = if let Some(lin) = expr_to_lin(expr, env) {
                    lin
                } else {
                    let rv = self.fresh_var("ret");
                    let rlin = LinExpr::var(&rv);
                    self.assume_call_postcondition(expr, &rlin, env, &mut ret_hyps);
                    rlin
                };

                // Check refined return type
                if let Ty::Refined(def_id, _) = &self.finfo.ret {
                    if let Some(goal) = self.lookup_refinement_formula(def_id, &ret_lin) {
                        let outcome = prove_entailment(&ret_hyps, &goal);
                        self.results.push(ContractProofResult {
                            fn_name: self.finfo.id.name.clone(),
                            kind: format!("return refinement `{}`", def_id.name),
                            file: self.finfo.file.clone(),
                            span: expr.span(),
                            outcome,
                        });
                    }
                }

                // Check every `ensures` clause
                for (idx, ens) in self.finfo.ensures.iter().enumerate() {
                    let goal_opt = match ens {
                        Expr::Lambda { params, body, .. } if params.len() == 1 => {
                            let mut sub_env = env.clone();
                            sub_env.insert(params[0].name.clone(), ret_lin.clone());
                            expr_to_formula(body, &sub_env)
                        }
                        other => {
                            let mut sub_env = env.clone();
                            sub_env.insert("result".to_string(), ret_lin.clone());
                            expr_to_formula(other, &sub_env)
                        }
                    };
                    if let Some(goal) = goal_opt {
                        let outcome = prove_entailment(&ret_hyps, &goal);
                        self.results.push(ContractProofResult {
                            fn_name: self.finfo.id.name.clone(),
                            kind: format!("ensures #{}", idx + 1),
                            file: self.finfo.file.clone(),
                            span: ens.span(),
                            outcome,
                        });
                    }
                }
            }
        }
    }

    fn assume_call_postcondition(
        &mut self,
        expr: &Expr,
        target: &LinExpr,
        env: &BTreeMap<String, LinExpr>,
        hyps: &mut Vec<Formula>,
    ) {
        let Expr::App { callee, args, .. } = expr else {
            return;
        };
        // Case 1: `Amount.decode x` -> result satisfies `Amount` refinement!
        if let Expr::CapOp { cap, op, .. } = callee.as_ref() {
            if op == "decode" {
                if let Some(pid) = self.resolve_pkg(cap) {
                    if let Some(refi) = self.ws.packages[pid].refinements.get(&cap.name) {
                        if let Some(f) = self.lookup_refinement_formula(&refi.id, target) {
                            hyps.push(f);
                        }
                    }
                }
                return;
            }
        }
        // Case 2: call to a function with refined return type or `ensures`
        if let Expr::Var(q) = callee.as_ref() {
            if let Some(pid) = self.resolve_pkg(q) {
                if let Some(callee_fn) = self.ws.packages[pid].functions.get(&q.name) {
                    if let Ty::Refined(def_id, _) = &callee_fn.ret {
                        if let Some(f) = self.lookup_refinement_formula(def_id, target) {
                            hyps.push(f);
                        }
                    }
                    let mut sub_env = BTreeMap::new();
                    for ((pname, _), arg) in callee_fn.params.iter().zip(args.iter()) {
                        if let Some(alin) = expr_to_lin(arg, env) {
                            sub_env.insert(pname.clone(), alin);
                        }
                    }
                    for ens in &callee_fn.ensures {
                        let f_opt = match ens {
                            Expr::Lambda { params, body, .. } if params.len() == 1 => {
                                let mut e2 = sub_env.clone();
                                e2.insert(params[0].name.clone(), target.clone());
                                expr_to_formula(body, &e2)
                            }
                            other => {
                                let mut e2 = sub_env.clone();
                                e2.insert("result".to_string(), target.clone());
                                expr_to_formula(other, &e2)
                            }
                        };
                        if let Some(f) = f_opt {
                            hyps.push(f);
                        }
                    }
                }
            }
        }
    }

    fn check_expr_calls(&mut self, expr: &Expr, hyps: &[Formula], env: &BTreeMap<String, LinExpr>) {
        match expr {
            Expr::App { callee, args, span } => {
                self.check_expr_calls(callee, hyps, env);
                for a in args {
                    self.check_expr_calls(a, hyps, env);
                }
                if let Expr::Var(q) = callee.as_ref() {
                    if let Some(pid) = self.resolve_pkg(q) {
                        if let Some(callee_fn) = self.ws.packages[pid].functions.get(&q.name) {
                            // Build substitution map from formal params to actual args
                            let mut call_hyps = hyps.to_vec();
                            let mut sub_env: BTreeMap<String, LinExpr> = BTreeMap::new();
                            for ((pname, _), arg) in callee_fn.params.iter().zip(args.iter()) {
                                let alin = if let Some(l) = expr_to_lin(arg, env) {
                                    l
                                } else {
                                    let av = self.fresh_var("arg");
                                    let l = LinExpr::var(&av);
                                    self.assume_call_postcondition(arg, &l, env, &mut call_hyps);
                                    l
                                };
                                sub_env.insert(pname.clone(), alin);
                            }

                            // 1. Check refined parameter obligations
                            for (pname, pty) in &callee_fn.params {
                                if let Ty::Refined(def_id, _) = pty {
                                    if let Some(alin) = sub_env.get(pname) {
                                        if let Some(goal) = self.lookup_refinement_formula(def_id, alin) {
                                            let outcome = prove_entailment(&call_hyps, &goal);
                                            self.results.push(ContractProofResult {
                                                fn_name: self.finfo.id.name.clone(),
                                                kind: format!(
                                                    "call `{}` param `{}` refinement `{}`",
                                                    callee_fn.id.name, pname, def_id.name
                                                ),
                                                file: self.finfo.file.clone(),
                                                span: *span,
                                                outcome,
                                            });
                                        }
                                    }
                                }
                            }

                            // 2. Check callee `requires` clauses
                            for (idx, req) in callee_fn.requires.iter().enumerate() {
                                if let Some(goal) = expr_to_formula(req, &sub_env) {
                                    let outcome = prove_entailment(&call_hyps, &goal);
                                    self.results.push(ContractProofResult {
                                        fn_name: self.finfo.id.name.clone(),
                                        kind: format!(
                                            "call `{}` requires #{}",
                                            callee_fn.id.name,
                                            idx + 1
                                        ),
                                        file: self.finfo.file.clone(),
                                        span: *span,
                                        outcome,
                                    });
                                }
                            }
                        }
                    }
                }
            }
            Expr::Block(stmts, _) => {
                let mut cur_hyps = hyps.to_vec();
                let mut cur_env = env.clone();
                for stmt in stmts {
                    match stmt {
                        Stmt::Let { pat, value, .. } => {
                            self.check_expr_calls(value, &cur_hyps, &cur_env);
                            if let Pattern::Var(vname, _) = pat {
                                if let Some(lin) = expr_to_lin(value, &cur_env) {
                                    cur_hyps.push(Formula::eq(&LinExpr::var(vname), &lin));
                                    cur_env.insert(vname.clone(), lin);
                                } else {
                                    self.assume_call_postcondition(value, &LinExpr::var(vname), &cur_env, &mut cur_hyps);
                                }
                            }
                        }
                        Stmt::Expr(e) => self.check_expr_calls(e, &cur_hyps, &cur_env),
                    }
                }
            }
            Expr::If { cond, then_branch, else_branch, .. } => {
                self.check_expr_calls(cond, hyps, env);
                let cf = expr_to_formula(cond, env);
                let mut th = hyps.to_vec();
                let mut eh = hyps.to_vec();
                if let Some(f) = cf {
                    th.push(f.clone());
                    eh.push(Formula::Not(Box::new(f)));
                }
                self.check_expr_calls(then_branch, &th, env);
                self.check_expr_calls(else_branch, &eh, env);
            }
            Expr::Unary { expr, .. } | Expr::Raise { expr, .. } => {
                self.check_expr_calls(expr, hyps, env);
            }
            Expr::Binary { lhs, rhs, .. } => {
                self.check_expr_calls(lhs, hyps, env);
                self.check_expr_calls(rhs, hyps, env);
            }
            Expr::Tuple(es, _) | Expr::List(es, _) => {
                for e in es {
                    self.check_expr_calls(e, hyps, env);
                }
            }
            Expr::RecordLit { fields, .. } => {
                for (_, e) in fields {
                    self.check_expr_calls(e, hyps, env);
                }
            }
            Expr::FieldAccess { target, .. } => {
                self.check_expr_calls(target, hyps, env);
            }
            Expr::Lambda { body, .. } => {
                self.check_expr_calls(body, hyps, env);
            }
            Expr::Match { scrutinee, arms, .. } => {
                self.check_expr_calls(scrutinee, hyps, env);
                for arm in arms {
                    self.check_expr_calls(&arm.body, hyps, env);
                }
            }
            Expr::Catch { expr, arms, .. } => {
                self.check_expr_calls(expr, hyps, env);
                for arm in arms {
                    self.check_expr_calls(&arm.body, hyps, env);
                }
            }
            Expr::Provide { layer, body, .. } => {
                self.check_expr_calls(layer, hyps, env);
                self.check_expr_calls(body, hyps, env);
            }
            Expr::ProvideMerge { base, other, .. } => {
                self.check_expr_calls(base, hyps, env);
                self.check_expr_calls(other, hyps, env);
            }
            Expr::Handle { body, op_arms, return_arm, .. } => {
                self.check_expr_calls(body, hyps, env);
                for arm in op_arms {
                    self.check_expr_calls(&arm.body, hyps, env);
                }
                if let Some((_, rb)) = return_arm {
                    self.check_expr_calls(rb, hyps, env);
                }
            }
            Expr::OpTable { ops, .. } => {
                for op in ops {
                    self.check_expr_calls(&op.body, hyps, env);
                }
            }
            Expr::Int(_, _) | Expr::Bool(_, _) | Expr::String(_, _) | Expr::Unit(_) | Expr::Var(_) | Expr::CapOp { .. } => {}
        }
    }
}

pub fn expr_to_lin(expr: &Expr, env: &BTreeMap<String, LinExpr>) -> Option<LinExpr> {
    match expr {
        Expr::Int(n, _) => Some(LinExpr::constant(*n)),
        Expr::Var(q) if q.alias.is_none() => {
            if let Some(l) = env.get(&q.name) {
                Some(l.clone())
            } else {
                Some(LinExpr::var(&q.name))
            }
        }
        Expr::Unary { op: UnOp::Neg, expr, .. } => Some(expr_to_lin(expr, env)?.scale(-1)),
        Expr::Binary { op, lhs, rhs, .. } => {
            let l = expr_to_lin(lhs, env)?;
            let r = expr_to_lin(rhs, env)?;
            match op {
                BinOp::Add => Some(l.add(&r)),
                BinOp::Sub => Some(l.sub(&r)),
                BinOp::Mul => {
                    if l.coeffs.is_empty() {
                        Some(r.scale(l.constant))
                    } else if r.coeffs.is_empty() {
                        Some(l.scale(r.constant))
                    } else {
                        None
                    }
                }
                _ => None,
            }
        }
        _ => None,
    }
}

pub fn expr_to_formula(expr: &Expr, env: &BTreeMap<String, LinExpr>) -> Option<Formula> {
    match expr {
        Expr::Bool(true, _) => Some(Formula::True),
        Expr::Bool(false, _) => Some(Formula::False),
        Expr::Unary { op: UnOp::Not, expr, .. } => {
            Some(Formula::Not(Box::new(expr_to_formula(expr, env)?)))
        }
        Expr::Binary { op: BinOp::And, lhs, rhs, .. } => {
            Some(Formula::And(vec![
                expr_to_formula(lhs, env)?,
                expr_to_formula(rhs, env)?,
            ]))
        }
        Expr::Binary { op: BinOp::Or, lhs, rhs, .. } => {
            Some(Formula::Or(vec![
                expr_to_formula(lhs, env)?,
                expr_to_formula(rhs, env)?,
            ]))
        }
        Expr::Binary { op, lhs, rhs, .. } => {
            let l = expr_to_lin(lhs, env)?;
            let r = expr_to_lin(rhs, env)?;
            match op {
                BinOp::Lt => Some(Formula::Atom(LinIneq::lt(&l, &r))),
                BinOp::Le => Some(Formula::Atom(LinIneq::le(&l, &r))),
                BinOp::Gt => Some(Formula::Atom(LinIneq::gt(&l, &r))),
                BinOp::Ge => Some(Formula::Atom(LinIneq::ge(&l, &r))),
                BinOp::Eq => Some(Formula::eq(&l, &r)),
                BinOp::Neq => Some(Formula::neq(&l, &r)),
                _ => None,
            }
        }
        _ => None,
    }
}
