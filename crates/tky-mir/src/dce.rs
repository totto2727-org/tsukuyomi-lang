use std::collections::{BTreeMap, BTreeSet, VecDeque};

use crate::ir::{MirClosureFn, MirFn, MirProgram, MirStmt};

/// Reachability-based Dead Code Elimination (DCE) over MIR.
///
/// Retains only `MirFn`s, `MirClosureFn`s, and `MirForeignDecl`s transitively
/// reachable from the active roots (`entry_fn`, and `exports` when `keep_exports` is true).
pub fn eliminate_dead_code(program: &mut MirProgram, keep_exports: bool) {
    let fn_map: BTreeMap<&str, &MirFn> = program
        .functions
        .iter()
        .map(|f| (f.symbol.as_str(), f))
        .collect();
    let closure_map: BTreeMap<&str, &MirClosureFn> = program
        .closures
        .iter()
        .map(|c| (c.symbol.as_str(), c))
        .collect();

    let mut reachable_fns: BTreeSet<String> = BTreeSet::new();
    let mut reachable_closures: BTreeSet<String> = BTreeSet::new();
    let mut reachable_foreigns: BTreeSet<String> = BTreeSet::new();
    let mut reachable_ts_foreigns: BTreeSet<usize> = BTreeSet::new();

    #[derive(Clone)]
    enum WorkItem {
        Fn(String),
        Closure(String),
    }

    let mut worklist: VecDeque<WorkItem> = VecDeque::new();

    if !program.entry_fn.is_empty() && reachable_fns.insert(program.entry_fn.clone()) {
        worklist.push_back(WorkItem::Fn(program.entry_fn.clone()));
    }
    if keep_exports {
        for exp in &program.exports {
            if reachable_fns.insert(exp.c_symbol.clone()) {
                worklist.push_back(WorkItem::Fn(exp.c_symbol.clone()));
            }
        }
    }

    while let Some(item) = worklist.pop_front() {
        let stmts: &[MirStmt] = match &item {
            WorkItem::Fn(sym) => match fn_map.get(sym.as_str()) {
                Some(f) => &f.body,
                None => continue,
            },
            WorkItem::Closure(sym) => match closure_map.get(sym.as_str()) {
                Some(c) => &c.body,
                None => continue,
            },
        };

        let mut new_fns = Vec::new();
        let mut new_closures = Vec::new();
        collect_stmt_refs(
            stmts,
            &mut new_fns,
            &mut new_closures,
            &mut reachable_foreigns,
            &mut reachable_ts_foreigns,
        );

        for f in new_fns {
            if reachable_fns.insert(f.clone()) {
                worklist.push_back(WorkItem::Fn(f));
            }
        }
        for c in new_closures {
            if reachable_closures.insert(c.clone()) {
                worklist.push_back(WorkItem::Closure(c));
            }
        }
    }

    program
        .functions
        .retain(|f| reachable_fns.contains(&f.symbol));
    program
        .closures
        .retain(|c| reachable_closures.contains(&c.symbol));
    program
        .foreign_decls
        .retain(|ff| reachable_foreigns.contains(&ff.c_symbol));
    program
        .ts_foreign_decls
        .retain(|tf| reachable_ts_foreigns.contains(&tf.id));
    if !keep_exports {
        program
            .exports
            .retain(|e| reachable_fns.contains(&e.c_symbol));
    }
}

fn collect_stmt_refs(
    stmts: &[MirStmt],
    fns: &mut Vec<String>,
    closures: &mut Vec<String>,
    foreigns: &mut BTreeSet<String>,
    ts_foreigns: &mut BTreeSet<usize>,
) {
    for stmt in stmts {
        match stmt {
            MirStmt::CallDirect { symbol, .. } => {
                fns.push(symbol.clone());
            }
            MirStmt::MakeClosure { fn_symbol, .. } => {
                closures.push(fn_symbol.clone());
            }
            MirStmt::CallForeign { c_symbol, .. } => {
                foreigns.insert(c_symbol.clone());
            }
            MirStmt::CallForeignTs { decl_id, .. } => {
                ts_foreigns.insert(*decl_id);
            }
            MirStmt::WithLayerEnv { body, .. } => {
                collect_stmt_refs(body, fns, closures, foreigns, ts_foreigns);
            }
            MirStmt::If {
                then_body,
                else_body,
                ..
            } => {
                collect_stmt_refs(then_body, fns, closures, foreigns, ts_foreigns);
                collect_stmt_refs(else_body, fns, closures, foreigns, ts_foreigns);
            }
            MirStmt::Catch { try_body, arms, .. } => {
                collect_stmt_refs(try_body, fns, closures, foreigns, ts_foreigns);
                for arm in arms {
                    collect_stmt_refs(&arm.body, fns, closures, foreigns, ts_foreigns);
                }
            }
            MirStmt::Match { arms, .. } => {
                for arm in arms {
                    collect_stmt_refs(&arm.body, fns, closures, foreigns, ts_foreigns);
                }
            }
            _ => {}
        }
    }
}
