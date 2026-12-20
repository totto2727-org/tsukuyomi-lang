use crate::ty::*;
use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};
use tky_pkg::WorkspaceGraph;
use tky_syntax::ast::*;
use tky_syntax::parse_source;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TypeError {
    pub file: PathBuf,
    pub span: Span,
    pub message: String,
}

impl fmt::Display for TypeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "type error at {}:{}:{}: {}",
            self.file.display(),
            self.span.line,
            self.span.col,
            self.message
        )
    }
}

impl std::error::Error for TypeError {}

#[derive(Debug, Clone)]
pub struct AdtInfo {
    pub id: DefId,
    pub vis: Visibility,
    pub type_params: Vec<String>,
    pub variants: Vec<VariantInfo>,
}

#[derive(Debug, Clone)]
pub struct VariantInfo {
    pub name: String,
    pub tag: u32,
    pub fields: Vec<Ty>,
}

#[derive(Debug, Clone)]
pub struct RecordInfo {
    pub id: DefId,
    pub vis: Visibility,
    pub fields: Vec<(String, Ty)>,
}

#[derive(Debug, Clone)]
pub struct ErrorInfo {
    pub id: DefId,
    pub vis: Visibility,
    pub tag: u32,
    pub fields: Vec<(String, Ty)>,
}

#[derive(Debug, Clone)]
pub struct CapabilityInfo {
    pub id: DefId,
    pub vis: Visibility,
    pub is_multishot: bool,
    pub cap_slot: u32,
    pub ops: Vec<(String, Ty)>,
}

#[derive(Debug, Clone)]
pub struct RefinementInfo {
    pub id: DefId,
    pub vis: Visibility,
    pub base_ty: Ty,
    pub predicate: Expr,
    pub file: PathBuf,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct FlowInfo {
    pub id: DefId,
    pub vis: Visibility,
    pub adt_id: DefId,
    pub adt_variants: Vec<String>,
    pub init: String,
    pub steps: Vec<FlowStep>,
    pub terminals: Vec<String>,
    pub invariants: Vec<FlowInvariant>,
    pub file: PathBuf,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct ForeignFnInfo {
    pub id: DefId,
    pub vis: Visibility,
    pub abi: ForeignAbi,
    pub module_path: Option<String>,
    pub symbol: String,
    pub params: Vec<Ty>,
    pub ret: Ty,
    pub effects: EffectRow,
    pub file: PathBuf,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct LayerInfo {
    pub id: DefId,
    pub vis: Visibility,
    pub provides: CapId,
    pub errors: BTreeSet<DefId>,
    pub requires: BTreeSet<CapId>,
    pub kind: LayerKind,
}

#[derive(Debug, Clone)]
pub struct FnInfo {
    pub id: DefId,
    pub vis: Visibility,
    pub params: Vec<(String, Ty)>,
    pub ret: Ty,
    pub effects: EffectRow,
    pub has_explicit_sig: bool,
    pub requires: Vec<Expr>,
    pub ensures: Vec<Expr>,
    pub body: Expr,
    pub file: PathBuf,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct CheckedTest {
    pub pkg: PkgId,
    pub is_blackbox: bool,
    pub name: String,
    pub body: Expr,
    pub file: PathBuf,
    pub imports: BTreeMap<String, PkgId>,
}

#[derive(Debug, Clone)]
pub struct CheckedPackage {
    pub pkg_id: PkgId,
    pub path: String,
    pub dir: PathBuf,
    pub is_main: bool,
    pub is_std: bool,
    pub c_sources: Vec<PathBuf>,
    pub native_libs: Vec<PathBuf>,
    pub imports: BTreeMap<String, PkgId>,
    pub adts: BTreeMap<String, AdtInfo>,
    pub refinements: BTreeMap<String, RefinementInfo>,
    pub records: BTreeMap<String, RecordInfo>,
    pub errors: BTreeMap<String, ErrorInfo>,
    pub capabilities: BTreeMap<String, CapabilityInfo>,
    pub layers: BTreeMap<String, LayerInfo>,
    pub flows: BTreeMap<String, FlowInfo>,
    pub foreign_fns: BTreeMap<String, ForeignFnInfo>,
    pub functions: BTreeMap<String, FnInfo>,
}

#[derive(Debug, Clone)]
pub struct CheckedWorkspace {
    pub module_name: String,
    pub packages: Vec<CheckedPackage>,
    pub tests: Vec<CheckedTest>,
    /// Global error tag mapping
    pub error_tags: BTreeMap<DefId, u32>,
    /// Global capability slot mapping
    pub cap_slots: BTreeMap<DefId, u32>,
    pub builtin_refinement_error: ErrorInfo,
    pub builtin_io_error: ErrorInfo,
    pub builtin_ts_eval_error: ErrorInfo,
    pub builtin_timeout_error: ErrorInfo,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CheckMode {
    Normal,
    Test,
}

struct Unifier {
    next_var: usize,
    subst: BTreeMap<TyVarId, Ty>,
}

impl Unifier {
    fn new() -> Self {
        Self { next_var: 0, subst: BTreeMap::new() }
    }

    fn fresh(&mut self) -> Ty {
        let id = self.next_var;
        self.next_var += 1;
        Ty::Var(id)
    }

    fn resolve(&self, ty: &Ty) -> Ty {
        match ty {
            Ty::Var(id) => {
                if let Some(t) = self.subst.get(id) {
                    self.resolve(t)
                } else {
                    Ty::Var(*id)
                }
            }
            Ty::Tuple(es) => Ty::Tuple(es.iter().map(|e| self.resolve(e)).collect()),
            Ty::List(inner) => Ty::List(Box::new(self.resolve(inner))),
            Ty::Vec(inner) => Ty::Vec(Box::new(self.resolve(inner))),
            Ty::Map(inner) => Ty::Map(Box::new(self.resolve(inner))),
            Ty::Slab(inner) => Ty::Slab(Box::new(self.resolve(inner))),
            Ty::Deferred(inner) => Ty::Deferred(Box::new(self.resolve(inner))),
            Ty::Queue(inner) => Ty::Queue(Box::new(self.resolve(inner))),
            Ty::Fiber(inner, eff) => Ty::Fiber(Box::new(self.resolve(inner)), eff.clone()),
            Ty::Applied(d, args) => {
                Ty::Applied(d.clone(), args.iter().map(|a| self.resolve(a)).collect())
            }
            Ty::OpTable(ops) => Ty::OpTable(
                ops.iter()
                    .map(|(k, v)| (k.clone(), self.resolve(v)))
                    .collect(),
            ),
            Ty::Fn { params, ret, effects } => Ty::Fn {
                params: params.iter().map(|p| self.resolve(p)).collect(),
                ret: Box::new(self.resolve(ret)),
                effects: effects.clone(),
            },
            Ty::Refined(d, inner) => Ty::Refined(d.clone(), Box::new(self.resolve(inner))),
            other => other.clone(),
        }
    }

    fn instantiate_params(&mut self, ty: &Ty, map: &mut BTreeMap<String, Ty>) -> Ty {
        match ty {
            Ty::Param(name) => map
                .entry(name.clone())
                .or_insert_with(|| self.fresh())
                .clone(),
            Ty::Tuple(es) => Ty::Tuple(
                es.iter()
                    .map(|e| self.instantiate_params(e, map))
                    .collect(),
            ),
            Ty::List(inner) => Ty::List(Box::new(self.instantiate_params(inner, map))),
            Ty::Vec(inner) => Ty::Vec(Box::new(self.instantiate_params(inner, map))),
            Ty::Map(inner) => Ty::Map(Box::new(self.instantiate_params(inner, map))),
            Ty::Slab(inner) => Ty::Slab(Box::new(self.instantiate_params(inner, map))),
            Ty::Deferred(inner) => Ty::Deferred(Box::new(self.instantiate_params(inner, map))),
            Ty::Queue(inner) => Ty::Queue(Box::new(self.instantiate_params(inner, map))),
            Ty::Fiber(inner, eff) => {
                Ty::Fiber(Box::new(self.instantiate_params(inner, map)), eff.clone())
            }
            Ty::Applied(d, args) => Ty::Applied(
                d.clone(),
                args.iter()
                    .map(|a| self.instantiate_params(a, map))
                    .collect(),
            ),
            Ty::OpTable(ops) => Ty::OpTable(
                ops.iter()
                    .map(|(k, v)| (k.clone(), self.instantiate_params(v, map)))
                    .collect(),
            ),
            Ty::Fn {
                params,
                ret,
                effects,
            } => Ty::Fn {
                params: params
                    .iter()
                    .map(|p| self.instantiate_params(p, map))
                    .collect(),
                ret: Box::new(self.instantiate_params(ret, map)),
                effects: effects.clone(),
            },
            Ty::Refined(d, inner) => {
                Ty::Refined(d.clone(), Box::new(self.instantiate_params(inner, map)))
            }
            other => other.clone(),
        }
    }

    fn unify(&mut self, a: &Ty, b: &Ty) -> Result<(), String> {
        let a = self.resolve(a);
        let b = self.resolve(b);
        if a == b {
            return Ok(());
        }
        match (a, b) {
            (Ty::Never, _) | (_, Ty::Never) => Ok(()),
            (Ty::Refined(_, inner), other) | (other, Ty::Refined(_, inner)) => self.unify(&inner, &other),
            (Ty::Var(id), other) | (other, Ty::Var(id)) => {
                self.subst.insert(id, other);
                Ok(())
            }
            (Ty::Tuple(xs), Ty::Tuple(ys)) if xs.len() == ys.len() => {
                for (x, y) in xs.iter().zip(ys.iter()) {
                    self.unify(x, y)?;
                }
                Ok(())
            }
            (Ty::List(x), Ty::List(y)) => self.unify(&x, &y),
            (Ty::Vec(x), Ty::Vec(y)) => self.unify(&x, &y),
            (Ty::Map(x), Ty::Map(y)) => self.unify(&x, &y),
            (Ty::Slab(x), Ty::Slab(y)) => self.unify(&x, &y),
            (Ty::Deferred(x), Ty::Deferred(y)) => self.unify(&x, &y),
            (Ty::Queue(x), Ty::Queue(y)) => self.unify(&x, &y),
            (Ty::Fiber(x, _), Ty::Fiber(y, _)) => self.unify(&x, &y),
            (Ty::Applied(d1, xs), Ty::Applied(d2, ys)) if d1 == d2 && xs.len() == ys.len() => {
                for (x, y) in xs.iter().zip(ys.iter()) {
                    self.unify(x, y)?;
                }
                Ok(())
            }
            (Ty::OpTable(m1), Ty::OpTable(m2)) if m1.len() == m2.len() => {
                for (k, v1) in &m1 {
                    let Some(v2) = m2.get(k) else {
                        return Err(format!("op table mismatch: missing op `{}`", k));
                    };
                    self.unify(v1, v2)?;
                }
                Ok(())
            }
            (
                Ty::Fn { params: p1, ret: r1, .. },
                Ty::Fn { params: p2, ret: r2, .. },
            ) if p1.len() == p2.len() => {
                for (x, y) in p1.iter().zip(p2.iter()) {
                    self.unify(x, y)?;
                }
                self.unify(&r1, &r2)
            }
            (x, y) => Err(format!("type mismatch: expected `{}`, found `{}`", x, y)),
        }
    }
}

pub fn check_workspace(graph: &WorkspaceGraph, mode: CheckMode) -> Result<CheckedWorkspace, TypeError> {
    let mut packages: Vec<CheckedPackage> = Vec::with_capacity(graph.packages.len());
    let mut error_tags: BTreeMap<DefId, u32> = BTreeMap::new();
    let mut cap_slots: BTreeMap<DefId, u32> = BTreeMap::new();
    let mut next_error_tag: u32 = 1;
    let mut next_cap_slot: u32 = 1;
    let mut tests: Vec<CheckedTest> = Vec::new();
    let builtin_refinement_error = ErrorInfo {
        id: builtin_refinement_error_id(),
        vis: Visibility::PubAll,
        tag: BUILTIN_REFINEMENT_ERROR_TAG,
        fields: vec![("message".to_string(), Ty::String)],
    };
    error_tags.insert(builtin_refinement_error.id.clone(), BUILTIN_REFINEMENT_ERROR_TAG);
    let builtin_io_error = ErrorInfo {
        id: builtin_io_error_id(),
        vis: Visibility::PubAll,
        tag: BUILTIN_IO_ERROR_TAG,
        fields: vec![("message".to_string(), Ty::String)],
    };
    error_tags.insert(builtin_io_error.id.clone(), BUILTIN_IO_ERROR_TAG);
    let builtin_ts_eval_error = ErrorInfo {
        id: builtin_ts_eval_error_id(),
        vis: Visibility::PubAll,
        tag: BUILTIN_TS_EVAL_ERROR_TAG,
        fields: vec![("message".to_string(), Ty::String)],
    };
    error_tags.insert(builtin_ts_eval_error.id.clone(), BUILTIN_TS_EVAL_ERROR_TAG);
    let builtin_timeout_error = ErrorInfo {
        id: builtin_timeout_error_id(),
        vis: Visibility::PubAll,
        tag: BUILTIN_TIMEOUT_ERROR_TAG,
        fields: vec![("message".to_string(), Ty::String)],
    };
    error_tags.insert(builtin_timeout_error.id.clone(), BUILTIN_TIMEOUT_ERROR_TAG);

    // Parse and initialize all packages in topological order
    let mut parsed_pkg_files: Vec<Vec<(PathBuf, ModuleFile)>> = Vec::with_capacity(graph.packages.len());

    for (pkg_id, pkg) in graph.packages.iter().enumerate() {
        let mut imports = BTreeMap::new();
        for imp in &pkg.manifest.imports {
            let target_id = *graph.by_path.get(&imp.path).unwrap();
            imports.insert(imp.alias.clone(), target_id);
        }
        if !pkg.is_std {
            for (std_id, std_pkg) in graph.packages.iter().enumerate() {
                if std_pkg.is_std {
                    let alias = std_pkg.path.rsplit('/').next().unwrap_or(&std_pkg.path);
                    imports.entry(alias.to_string()).or_insert(std_id);
                }
            }
        }

        let mut files = Vec::new();
        for src_path in &pkg.source_files {
            let src = fs::read_to_string(src_path).map_err(|e| TypeError {
                file: src_path.clone(),
                span: Span::dummy(),
                message: format!("failed to read file: {}", e),
            })?;
            let mf = parse_source(&src).map_err(|e| TypeError {
                file: src_path.clone(),
                span: Span::dummy(),
                message: e.to_string(),
            })?;
            files.push((src_path.clone(), mf));
        }

        // If test mode, include *_wbtest.tky directly inside the package's files
        if mode == CheckMode::Test {
            for wb_path in &pkg.wbtest_files {
                let src = fs::read_to_string(wb_path).map_err(|e| TypeError {
                    file: wb_path.clone(),
                    span: Span::dummy(),
                    message: format!("failed to read wbtest file: {}", e),
                })?;
                let mf = parse_source(&src).map_err(|e| TypeError {
                    file: wb_path.clone(),
                    span: Span::dummy(),
                    message: e.to_string(),
                })?;
                files.push((wb_path.clone(), mf));
            }
        }

        let c_sources = pkg.manifest.c_sources.iter().map(|s| pkg.dir.join(s)).collect();
        let native_libs = pkg.manifest.native_libs.iter().map(|s| pkg.dir.join(s)).collect();

        packages.push(CheckedPackage {
            pkg_id,
            path: pkg.path.clone(),
            dir: pkg.dir.clone(),
            is_main: pkg.manifest.is_main,
            is_std: pkg.is_std,
            c_sources,
            native_libs,
            imports,
            adts: BTreeMap::new(),
            refinements: BTreeMap::new(),
            records: BTreeMap::new(),
            errors: BTreeMap::new(),
            capabilities: BTreeMap::new(),
            layers: BTreeMap::new(),
            flows: BTreeMap::new(),
            foreign_fns: BTreeMap::new(),
            functions: BTreeMap::new(),
        });
        parsed_pkg_files.push(files);
    }

    // For each package in topological order:
    // Pass 1a: register type/record/error/capability names
    // Pass 1b: resolve fields, signatures, layers, and fn headers
    // Pass 2: type-check function bodies, layers, and whitebox tests
    for pkg_id in 0..packages.len() {
        let files = &parsed_pkg_files[pkg_id];

        // Pass 1a: stub declarations so mutual references within the package work
        for (file, mf) in files {
            for decl in &mf.decls {
                match decl {
                    Decl::TypeAdt(d) => {
                        packages[pkg_id].adts.insert(
                            d.name.clone(),
                            AdtInfo {
                                id: DefId { pkg: pkg_id, name: d.name.clone() },
                                vis: d.vis,
                                type_params: d.type_params.clone(),
                                variants: Vec::new(),
                            },
                        );
                    }
                    Decl::Record(d) => {
                        packages[pkg_id].records.insert(
                            d.name.clone(),
                            RecordInfo {
                                id: DefId { pkg: pkg_id, name: d.name.clone() },
                                vis: d.vis,
                                fields: Vec::new(),
                            },
                        );
                    }
                    Decl::Error(d) => {
                        let def_id = DefId { pkg: pkg_id, name: d.name.clone() };
                        let tag = next_error_tag;
                        next_error_tag += 1;
                        error_tags.insert(def_id.clone(), tag);
                        packages[pkg_id].errors.insert(
                            d.name.clone(),
                            ErrorInfo {
                                id: def_id,
                                vis: d.vis,
                                tag,
                                fields: Vec::new(),
                            },
                        );
                    }
                    Decl::TypeRefinement(d) => {
                        packages[pkg_id].refinements.insert(
                            d.name.clone(),
                            RefinementInfo {
                                id: DefId { pkg: pkg_id, name: d.name.clone() },
                                vis: d.vis,
                                base_ty: Ty::Int,
                                predicate: d.predicate.clone(),
                                file: file.clone(),
                                span: d.span,
                            },
                        );
                    }
                    Decl::Capability(d) => {
                        let def_id = DefId { pkg: pkg_id, name: d.name.clone() };
                        let slot = next_cap_slot;
                        next_cap_slot += 1;
                        cap_slots.insert(def_id.clone(), slot);
                        packages[pkg_id].capabilities.insert(
                            d.name.clone(),
                            CapabilityInfo {
                                id: def_id,
                                vis: d.vis,
                                is_multishot: d.is_multishot,
                                cap_slot: slot,
                                ops: Vec::new(),
                            },
                        );
                    }
                    _ => {}
                }
            }
            let _ = file;
        }

        // Pass 1b: resolve types in ADTs, records, errors, capabilities, layers, flows, foreign fns, fn sigs
        type FnSigEntry = (Visibility, Ty, Vec<Expr>, Vec<Expr>, Span, PathBuf);
        let mut fn_sigs: BTreeMap<String, FnSigEntry> = BTreeMap::new();
        let mut fn_defs: Vec<(PathBuf, FnDefDecl)> = Vec::new();
        let mut layer_defs: Vec<(PathBuf, LayerDecl)> = Vec::new();
        let mut wb_tests: Vec<(PathBuf, TestDecl)> = Vec::new();
        let mut refinement_defs: Vec<(PathBuf, TypeRefinementDecl)> = Vec::new();

        for (file, mf) in files {
            for decl in &mf.decls {
                match decl {
                    Decl::TypeAdt(d) => {
                        let mut variants = Vec::new();
                        for (idx, v) in d.variants.iter().enumerate() {
                            let mut fts = Vec::new();
                            for fty in &v.fields {
                                fts.push(resolve_type_expr(&packages, pkg_id, &packages[pkg_id].imports, file, fty)?);
                            }
                            variants.push(VariantInfo {
                                name: v.name.clone(),
                                tag: idx as u32,
                                fields: fts,
                            });
                        }
                        packages[pkg_id].adts.get_mut(&d.name).unwrap().variants = variants;
                    }
                    Decl::Record(d) => {
                        let mut fields = Vec::new();
                        for f in &d.fields {
                            let ty = resolve_type_expr(&packages, pkg_id, &packages[pkg_id].imports, file, &f.ty)?;
                            fields.push((f.name.clone(), ty));
                        }
                        packages[pkg_id].records.get_mut(&d.name).unwrap().fields = fields;
                    }
                    Decl::Error(d) => {
                        let mut fields = Vec::new();
                        for f in &d.fields {
                            let ty = resolve_type_expr(&packages, pkg_id, &packages[pkg_id].imports, file, &f.ty)?;
                            fields.push((f.name.clone(), ty));
                        }
                        packages[pkg_id].errors.get_mut(&d.name).unwrap().fields = fields;
                    }
                    Decl::Capability(d) => {
                        let mut ops = Vec::new();
                        for op in &d.ops {
                            let ty = resolve_type_expr(&packages, pkg_id, &packages[pkg_id].imports, file, &op.ty)?;
                            ops.push((op.name.clone(), ty));
                        }
                        packages[pkg_id].capabilities.get_mut(&d.name).unwrap().ops = ops;
                    }
                    Decl::Layer(d) => {
                        let provides = resolve_cap_name(&packages, pkg_id, &packages[pkg_id].imports, file, &d.provides)?;
                        let mut errors = BTreeSet::new();
                        for err in &d.errors {
                            errors.insert(resolve_error_name(&packages, pkg_id, &packages[pkg_id].imports, file, err)?);
                        }
                        let mut requires = BTreeSet::new();
                        for req in &d.requires {
                            requires.insert(resolve_cap_name(&packages, pkg_id, &packages[pkg_id].imports, file, req)?);
                        }
                        packages[pkg_id].layers.insert(
                            d.name.clone(),
                            LayerInfo {
                                id: DefId { pkg: pkg_id, name: d.name.clone() },
                                vis: d.vis,
                                provides,
                                errors,
                                requires,
                                kind: d.kind.clone(),
                            },
                        );
                        layer_defs.push((file.clone(), d.clone()));
                    }
                    Decl::TypeRefinement(d) => {
                        let base_ty = resolve_type_expr(&packages, pkg_id, &packages[pkg_id].imports, file, &d.base_ty)?;
                        packages[pkg_id].refinements.get_mut(&d.name).unwrap().base_ty = base_ty;
                        refinement_defs.push((file.clone(), d.clone()));
                    }
                    Decl::Flow(d) => {
                        let (adt_pkg, adt_same) = resolve_target_pkg(Some(pkg_id), &packages[pkg_id].imports, &d.adt, file)?;
                        let Some(adt_info) = packages[adt_pkg].adts.get(&d.adt.name).cloned() else {
                            return Err(TypeError {
                                file: file.clone(),
                                span: d.adt.span,
                                message: format!("flow `{}` references unknown ADT `{}`", d.name, d.adt.name),
                            });
                        };
                        if !adt_same && adt_info.vis == Visibility::Private {
                            return Err(TypeError {
                                file: file.clone(),
                                span: d.adt.span,
                                message: format!("ADT `{}` is private", d.adt.name),
                            });
                        }
                        let variant_names: Vec<String> = adt_info.variants.iter().map(|v| v.name.clone()).collect();
                        let check_variant = |vname: &str, vspan: Span| -> Result<(), TypeError> {
                            if !variant_names.iter().any(|vn| vn == vname) {
                                return Err(TypeError {
                                    file: file.clone(),
                                    span: vspan,
                                    message: format!(
                                        "flow `{}` references unknown variant `{}` of ADT `{}`",
                                        d.name, vname, d.adt.name
                                    ),
                                });
                            }
                            Ok(())
                        };
                        check_variant(&d.init, d.span)?;
                        for step in &d.steps {
                            check_variant(&step.from, step.span)?;
                            check_variant(&step.to, step.span)?;
                        }
                        for term in &d.terminals {
                            check_variant(term, d.span)?;
                        }
                        for inv in &d.invariants {
                            check_flow_invariant_variants(&inv.expr, &variant_names, &d.name, &d.adt.name, file)?;
                        }
                        packages[pkg_id].flows.insert(
                            d.name.clone(),
                            FlowInfo {
                                id: DefId { pkg: pkg_id, name: d.name.clone() },
                                vis: d.vis,
                                adt_id: adt_info.id,
                                adt_variants: variant_names,
                                init: d.init.clone(),
                                steps: d.steps.clone(),
                                terminals: d.terminals.clone(),
                                invariants: d.invariants.clone(),
                                file: file.clone(),
                                span: d.span,
                            },
                        );
                    }
                    Decl::ForeignFn(d) => {
                        let ty = resolve_type_expr(&packages, pkg_id, &packages[pkg_id].imports, file, &d.ty)?;
                        let (params, ret, mut effects) = match ty {
                            Ty::Fn { params, ret, effects } => (params, *ret, effects),
                            other => (Vec::new(), other, EffectRow::pure()),
                        };
                        effects.has_linear_resource = true;
                        packages[pkg_id].foreign_fns.insert(
                            d.name.clone(),
                            ForeignFnInfo {
                                id: DefId { pkg: pkg_id, name: d.name.clone() },
                                vis: d.vis,
                                abi: d.abi,
                                module_path: d.module_path.clone(),
                                symbol: d.symbol.clone(),
                                params,
                                ret,
                                effects,
                                file: file.clone(),
                                span: d.span,
                            },
                        );
                    }
                    Decl::FnSig(d) => {
                        let ty = resolve_type_expr(&packages, pkg_id, &packages[pkg_id].imports, file, &d.ty)?;
                        fn_sigs.insert(
                            d.name.clone(),
                            (d.vis, ty, d.requires.clone(), d.ensures.clone(), d.span, file.clone()),
                        );
                    }
                    Decl::FnDef(d) => {
                        fn_defs.push((file.clone(), d.clone()));
                    }
                    Decl::Test(d) => {
                        wb_tests.push((file.clone(), d.clone()));
                    }
                }
            }
        }

        // Register all function headers before checking bodies (for recursion & mutual recursion)
        let mut unifier = Unifier::new();
        for (file, fdef) in &fn_defs {
            let sig = fn_sigs.get(&fdef.name);
            let (vis, param_tys, ret_ty, effects, has_explicit_sig, mut requires, mut ensures) = if let Some((svis, sty, sreq, sens, _, _)) = sig {
                match sty {
                    Ty::Fn { params, ret, effects } => {
                        if params.len() != fdef.params.len() && !(params.is_empty() && fdef.params.len() == 1 && matches!(fdef.params[0].ty, Some(TypeExpr::Unit(_)))) {
                            return Err(TypeError {
                                file: file.clone(),
                                span: fdef.span,
                                message: format!(
                                    "function `{}` signature expects {} params, but definition has {}",
                                    fdef.name,
                                    params.len(),
                                    fdef.params.len()
                                ),
                            });
                        }
                        let ps = if params.is_empty() && fdef.params.len() == 1 {
                            vec![Ty::Unit]
                        } else {
                            params.clone()
                        };
                        (*svis, ps, (**ret).clone(), effects.clone(), true, sreq.clone(), sens.clone())
                    }
                    other => (
                        *svis,
                        Vec::new(),
                        other.clone(),
                        EffectRow::pure(),
                        true,
                        sreq.clone(),
                        sens.clone(),
                    ),
                }
            } else {
                let mut ps = Vec::new();
                for p in &fdef.params {
                    if let Some(pty) = &p.ty {
                        ps.push(resolve_type_expr(&packages, pkg_id, &packages[pkg_id].imports, file, pty)?);
                    } else {
                        ps.push(unifier.fresh());
                    }
                }
                let rty = if let Some(rt) = &fdef.ret_ty {
                    resolve_type_expr(&packages, pkg_id, &packages[pkg_id].imports, file, rt)?
                } else {
                    unifier.fresh()
                };
                let mut eff = EffectRow::pure();
                let explicit = fdef.ret_ty.is_some() || fdef.errors.is_some() || fdef.caps.is_some();
                if let Some(errs) = &fdef.errors {
                    for e in errs {
                        eff.errors.insert(resolve_error_name(&packages, pkg_id, &packages[pkg_id].imports, file, e)?);
                    }
                }
                if let Some(caps) = &fdef.caps {
                    for c in caps {
                        eff.caps.insert(resolve_cap_name(&packages, pkg_id, &packages[pkg_id].imports, file, c)?);
                    }
                }
                (fdef.vis, ps, rty, eff, explicit, Vec::new(), Vec::new())
            };
            requires.extend(fdef.requires.iter().cloned());
            ensures.extend(fdef.ensures.iter().cloned());

            let params = fdef
                .params
                .iter()
                .zip(param_tys)
                .map(|(p, t)| (p.name.clone(), t))
                .collect();

            packages[pkg_id].functions.insert(
                fdef.name.clone(),
                FnInfo {
                    id: DefId { pkg: pkg_id, name: fdef.name.clone() },
                    vis,
                    params,
                    ret: ret_ty,
                    effects,
                    has_explicit_sig,
                    requires,
                    ensures,
                    body: fdef.body.clone(),
                    file: file.clone(),
                    span: fdef.span,
                },
            );
        }

        // Check refinement type predicates (`self : base_ty => Bool`)
        for (file, rdef) in &refinement_defs {
            let base_ty = packages[pkg_id].refinements[&rdef.name].base_ty.clone();
            let mut locals = BTreeMap::new();
            locals.insert("self".to_string(), base_ty);
            let mut ctx = ExprChecker {
                packages: &packages,
                current_pkg: Some(pkg_id),
                imports: &packages[pkg_id].imports,
                file,
                unifier: &mut unifier,
                locals,
                builtin_refinement_error: &builtin_refinement_error,
                builtin_io_error: &builtin_io_error,
                builtin_ts_eval_error: &builtin_ts_eval_error,
                builtin_timeout_error: &builtin_timeout_error,
            };
            let (pred_ty, pred_eff) = ctx.check_expr(&rdef.predicate)?;
            ctx.unifier.unify(&Ty::Bool, &pred_ty).map_err(|m| TypeError {
                file: file.clone(),
                span: rdef.span,
                message: format!("refinement `{}` predicate must be Bool: {}", rdef.name, m),
            })?;
            if !pred_eff.errors.is_empty() || !pred_eff.caps.is_empty() {
                return Err(TypeError {
                    file: file.clone(),
                    span: rdef.span,
                    message: format!("refinement `{}` predicate must be pure", rdef.name),
                });
            }
        }

        // Pass 2: type-check layer bodies
        for (file, ldef) in &layer_defs {
            let linfo = packages[pkg_id].layers.get(&ldef.name).unwrap().clone();
            let cap_info = match &linfo.provides {
                CapId::User(def_id) => packages[def_id.pkg].capabilities.get(&def_id.name).cloned(),
                CapId::Builtin(_) => None,
            };
            let Some(cap_info) = cap_info else {
                return Err(TypeError {
                    file: file.clone(),
                    span: ldef.span,
                    message: format!("layer `{}` cannot implement unknown or builtin capability", ldef.name),
                });
            };
            let check_op_map = |unifier: &mut Unifier, op_map: &BTreeMap<String, Ty>, span: Span| -> Result<(), TypeError> {
                for (op_name, op_ty) in &cap_info.ops {
                    let Some(actual_ty) = op_map.get(op_name) else {
                        return Err(TypeError {
                            file: file.clone(),
                            span,
                            message: format!("layer `{}` is missing implementation for `{}.{}`", ldef.name, cap_info.id.name, op_name),
                        });
                    };
                    unifier.unify(op_ty, actual_ty).map_err(|m| TypeError {
                        file: file.clone(),
                        span,
                        message: format!("layer op `{}` type error: {}", op_name, m),
                    })?;
                    if let Ty::Fn { effects, .. } = unifier.resolve(actual_ty) {
                        for cap in &effects.caps {
                            if !linfo.requires.contains(cap) {
                                return Err(TypeError {
                                    file: file.clone(),
                                    span,
                                    message: format!(
                                        "layer `{}` operation `{}` requires capability `{}` not declared in layer `with {{ ... }}`",
                                        ldef.name, op_name, cap
                                    ),
                                });
                            }
                        }
                    }
                }
                Ok(())
            };
            let check_layer_effects = |eff: &EffectRow, span: Span, stage: &str| -> Result<(), TypeError> {
                for err_id in &eff.errors {
                    if !linfo.errors.contains(err_id) {
                        return Err(TypeError {
                            file: file.clone(),
                            span,
                            message: format!(
                                "layer `{}` {} may raise unhandled error `{}` (declare `! [{}]` on layer)",
                                ldef.name, stage, err_id.name, err_id.name
                            ),
                        });
                    }
                }
                for cap in &eff.caps {
                    if !linfo.requires.contains(cap) {
                        return Err(TypeError {
                            file: file.clone(),
                            span,
                            message: format!(
                                "layer `{}` {} requires capability `{}` not declared in layer `with {{ ... }}`",
                                ldef.name, stage, cap
                            ),
                        });
                    }
                }
                Ok(())
            };

            match &ldef.kind {
                LayerKind::Pure { ops } => {
                    for (op_name, op_ty) in &cap_info.ops {
                        let impl_op = ops.iter().find(|o| &o.name == op_name);
                        let Some(impl_op) = impl_op else {
                            return Err(TypeError {
                                file: file.clone(),
                                span: ldef.span,
                                message: format!("layer `{}` is missing implementation for `{}.{}`", ldef.name, cap_info.id.name, op_name),
                            });
                        };
                        let mut ctx = ExprChecker {
                            packages: &packages,
                            current_pkg: Some(pkg_id),
                            imports: &packages[pkg_id].imports,
                            file,
                            unifier: &mut unifier,
                            locals: BTreeMap::new(),
                            builtin_refinement_error: &builtin_refinement_error,
                            builtin_io_error: &builtin_io_error,
                            builtin_ts_eval_error: &builtin_ts_eval_error,
                            builtin_timeout_error: &builtin_timeout_error,
                        };
                        let (actual_ty, actual_eff) = ctx.check_expr(&impl_op.body)?;
                        ctx.unifier.unify(op_ty, &actual_ty).map_err(|m| TypeError {
                            file: file.clone(),
                            span: impl_op.span,
                            message: format!("layer op `{}` type error: {}", op_name, m),
                        })?;
                        let mut op_caps = actual_eff.caps.clone();
                        if let Ty::Fn { effects, .. } = &actual_ty {
                            op_caps.extend(effects.caps.iter().cloned());
                        }
                        for cap in &op_caps {
                            if !linfo.requires.contains(cap) {
                                return Err(TypeError {
                                    file: file.clone(),
                                    span: impl_op.span,
                                    message: format!(
                                        "layer `{}` operation `{}` requires capability `{}` not declared in layer `with {{ ... }}`",
                                        ldef.name, op_name, cap
                                    ),
                                });
                            }
                        }
                    }
                }
                LayerKind::Effect { body } => {
                    let mut ctx = ExprChecker {
                        packages: &packages,
                        current_pkg: Some(pkg_id),
                        imports: &packages[pkg_id].imports,
                        file,
                        unifier: &mut unifier,
                        locals: BTreeMap::new(),
                        builtin_refinement_error: &builtin_refinement_error,
                        builtin_io_error: &builtin_io_error,
                        builtin_ts_eval_error: &builtin_ts_eval_error,
                        builtin_timeout_error: &builtin_timeout_error,
                    };
                    let (body_ty, body_eff) = ctx.check_expr(body)?;
                    check_layer_effects(&body_eff, body.span(), "body")?;
                    match ctx.unifier.resolve(&body_ty) {
                        Ty::OpTable(op_map) => {
                            check_op_map(ctx.unifier, &op_map, body.span())?;
                        }
                        other => {
                            return Err(TypeError {
                                file: file.clone(),
                                span: body.span(),
                                message: format!(
                                    "effect layer `{}` must evaluate to an operation map `{{ op = ... }}`, found `{}`",
                                    ldef.name, other
                                ),
                            });
                        }
                    }
                }
                LayerKind::Scoped { acquire, release, make } => {
                    let mut ctx = ExprChecker {
                        packages: &packages,
                        current_pkg: Some(pkg_id),
                        imports: &packages[pkg_id].imports,
                        file,
                        unifier: &mut unifier,
                        locals: BTreeMap::new(),
                        builtin_refinement_error: &builtin_refinement_error,
                        builtin_io_error: &builtin_io_error,
                        builtin_ts_eval_error: &builtin_ts_eval_error,
                        builtin_timeout_error: &builtin_timeout_error,
                    };
                    let (res_ty, acq_eff) = ctx.check_expr(acquire)?;
                    check_layer_effects(&acq_eff, acquire.span(), "acquire")?;

                    let (rel_ty, rel_eff) = ctx.check_expr(release)?;
                    check_layer_effects(&rel_eff, release.span(), "release")?;
                    match ctx.unifier.resolve(&rel_ty) {
                        Ty::Fn { params, ret, effects } if params.len() == 1 => {
                            ctx.unifier.unify(&res_ty, &params[0]).map_err(|m| TypeError {
                                file: file.clone(),
                                span: release.span(),
                                message: format!("scoped layer `{}` release param mismatch: {}", ldef.name, m),
                            })?;
                            ctx.unifier.unify(&Ty::Unit, &ret).map_err(|m| TypeError {
                                file: file.clone(),
                                span: release.span(),
                                message: format!("scoped layer `{}` release must return Unit: {}", ldef.name, m),
                            })?;
                            for cap in &effects.caps {
                                if !linfo.requires.contains(cap) {
                                    return Err(TypeError {
                                        file: file.clone(),
                                        span: release.span(),
                                        message: format!(
                                            "scoped layer `{}` release requires capability `{}` not declared in layer `with {{ ... }}`",
                                            ldef.name, cap
                                        ),
                                    });
                                }
                            }
                        }
                        other => {
                            return Err(TypeError {
                                file: file.clone(),
                                span: release.span(),
                                message: format!(
                                    "scoped layer `{}` release must be a 1-arg function `res -> Unit`, found `{}`",
                                    ldef.name, other
                                ),
                            });
                        }
                    }

                    let (make_ty, make_eff) = ctx.check_expr(make)?;
                    check_layer_effects(&make_eff, make.span(), "make")?;
                    match ctx.unifier.resolve(&make_ty) {
                        Ty::Fn { params, ret, effects } if params.len() == 1 => {
                            ctx.unifier.unify(&res_ty, &params[0]).map_err(|m| TypeError {
                                file: file.clone(),
                                span: make.span(),
                                message: format!("scoped layer `{}` make param mismatch: {}", ldef.name, m),
                            })?;
                            check_layer_effects(&effects, make.span(), "make")?;
                            match ctx.unifier.resolve(&ret) {
                                Ty::OpTable(op_map) => {
                                    check_op_map(ctx.unifier, &op_map, make.span())?;
                                }
                                other => {
                                    return Err(TypeError {
                                        file: file.clone(),
                                        span: make.span(),
                                        message: format!(
                                            "scoped layer `{}` make must return an operation map `{{ op = ... }}`, found `{}`",
                                            ldef.name, other
                                        ),
                                    });
                                }
                            }
                        }
                        other => {
                            return Err(TypeError {
                                file: file.clone(),
                                span: make.span(),
                                message: format!(
                                    "scoped layer `{}` make must be a 1-arg function `res -> {{ ... }}`, found `{}`",
                                    ldef.name, other
                                ),
                            });
                        }
                    }
                }
            }
        }

        // Pass 2: type-check function bodies
        let fn_names: Vec<String> = packages[pkg_id].functions.keys().cloned().collect();
        for fname in fn_names {
            let finfo = packages[pkg_id].functions.get(&fname).unwrap().clone();
            let mut locals = BTreeMap::new();
            for (pname, pty) in &finfo.params {
                if pname != "_" {
                    locals.insert(pname.clone(), pty.clone());
                }
            }
            let (body_ty, body_eff) = {
                let mut ctx = ExprChecker {
                    packages: &packages,
                    current_pkg: Some(pkg_id),
                    imports: &packages[pkg_id].imports,
                    file: &finfo.file,
                    unifier: &mut unifier,
                    locals: locals.clone(),
                    builtin_refinement_error: &builtin_refinement_error,
                    builtin_io_error: &builtin_io_error,
                    builtin_ts_eval_error: &builtin_ts_eval_error,
                    builtin_timeout_error: &builtin_timeout_error,
                };
                // Type-check `requires` clauses
                for req in &finfo.requires {
                    let (rty, _) = ctx.check_expr(req)?;
                    ctx.unifier.unify(&Ty::Bool, &rty).map_err(|m| TypeError {
                        file: finfo.file.clone(),
                        span: req.span(),
                        message: format!("in function `{}` requires clause: {}", fname, m),
                    })?;
                }
                // Type-check `ensures` clauses
                for ens in &finfo.ensures {
                    if let Expr::Lambda { params, body, .. } = ens {
                        if params.len() == 1 {
                            let saved = ctx.locals.clone();
                            ctx.locals.insert(params[0].name.clone(), finfo.ret.clone());
                            let (ety, _) = ctx.check_expr(body)?;
                            ctx.locals = saved;
                            ctx.unifier.unify(&Ty::Bool, &ety).map_err(|m| TypeError {
                                file: finfo.file.clone(),
                                span: ens.span(),
                                message: format!("in function `{}` ensures clause: {}", fname, m),
                            })?;
                        }
                    } else {
                        let saved = ctx.locals.clone();
                        ctx.locals.insert("result".to_string(), finfo.ret.clone());
                        let (ety, _) = ctx.check_expr(ens)?;
                        ctx.locals = saved;
                        ctx.unifier.unify(&Ty::Bool, &ety).map_err(|m| TypeError {
                            file: finfo.file.clone(),
                            span: ens.span(),
                            message: format!("in function `{}` ensures clause: {}", fname, m),
                        })?;
                    }
                }
                let res = ctx.check_expr(&finfo.body)?;
                ctx.unifier.unify(&finfo.ret, &res.0).map_err(|m| TypeError {
                    file: finfo.file.clone(),
                    span: finfo.span,
                    message: format!("in function `{}`: {}", fname, m),
                })?;
                res
            };

            // POPL 2024 Control-Flow Linearity Enforcement:
            // If this function has any multishot capability in its active row (declared or inferred),
            // reject any use of linear / non-duplicable resources (@scope.acquireRelease, @ref.*, @fiber.*, foreign).
            let active_caps: BTreeSet<CapId> = if finfo.has_explicit_sig {
                finfo.effects.caps.union(&body_eff.caps).cloned().collect()
            } else {
                body_eff.caps.clone()
            };
            if body_eff.has_linear_resource && has_multishot_cap(&packages, &active_caps) {
                return Err(TypeError {
                    file: finfo.file.clone(),
                    span: finfo.span,
                    message: format!(
                        "control-flow linearity violation in `{}`: cannot use linear/non-duplicable resource operations (`@scope.acquireRelease`, `@ref.*`, `@fiber.*`, or `foreign`) while a `multishot` capability is active",
                        fname
                    ),
                });
            }

            if finfo.has_explicit_sig {
                // Propagate has_linear_resource to function's effect row for transitive checking
                packages[pkg_id].functions.get_mut(&fname).unwrap().effects.has_linear_resource = body_eff.has_linear_resource;
                // Check errors subset
                let unhandled: Vec<String> = body_eff
                    .errors
                    .difference(&finfo.effects.errors)
                    .map(|e| e.name.clone())
                    .collect();
                if !unhandled.is_empty() {
                    return Err(TypeError {
                        file: finfo.file.clone(),
                        span: finfo.span,
                        message: format!(
                            "function `{}` has unhandled error(s): [{}]",
                            fname,
                            unhandled.join(" | ")
                        ),
                    });
                }
                // Check capabilities subset
                let missing_caps: Vec<String> = body_eff
                    .caps
                    .difference(&finfo.effects.caps)
                    .map(|c| c.to_string())
                    .collect();
                if !missing_caps.is_empty() {
                    return Err(TypeError {
                        file: finfo.file.clone(),
                        span: finfo.span,
                        message: format!(
                            "function `{}` requires missing capability(ies): {{{}}}",
                            fname,
                            missing_caps.join(", ")
                        ),
                    });
                }
            } else {
                // Inferred function: record inferred effects and resolved types
                let resolved_ret = unifier.resolve(&body_ty);
                let resolved_params: Vec<(String, Ty)> = finfo
                    .params
                    .iter()
                    .map(|(n, t)| (n.clone(), unifier.resolve(t)))
                    .collect();
                let entry = packages[pkg_id].functions.get_mut(&fname).unwrap();
                entry.params = resolved_params;
                entry.ret = resolved_ret;
                entry.effects = body_eff.clone();
            }

            // If this is `main` in an `is_main true` package, enforce main effect rules
            if packages[pkg_id].is_main && fname == "main" {
                let effective = &packages[pkg_id].functions.get(&fname).unwrap().effects;
                if !effective.errors.is_empty() {
                    let errs: Vec<_> = effective.errors.iter().map(|e| e.name.as_str()).collect();
                    return Err(TypeError {
                        file: finfo.file.clone(),
                        span: finfo.span,
                        message: format!(
                            "`main` must handle all errors, but still has unhandled error(s): [{}]",
                            errs.join(" | ")
                        ),
                    });
                }
                for cap in &effective.caps {
                    let allowed = matches!(
                        cap,
                        CapId::Builtin(s)
                            if s == "Io" || s == "Clock" || s == "Fs" || s == "Env" || s == "Proc"
                    );
                    if !allowed {
                        return Err(TypeError {
                            file: finfo.file.clone(),
                            span: finfo.span,
                            message: format!(
                                "`main` may only require default runtime capabilities {{Io, Clock, Fs, Env, Proc}}, found unprovided capability `{}`",
                                cap
                            ),
                        });
                    }
                }
            }
        }

        // Check whitebox tests (inside package namespace!)
        for (file, tdecl) in wb_tests {
            let mut ctx = ExprChecker {
                packages: &packages,
                current_pkg: Some(pkg_id),
                imports: &packages[pkg_id].imports,
                file: &file,
                unifier: &mut unifier,
                locals: BTreeMap::new(),
                builtin_refinement_error: &builtin_refinement_error,
                builtin_io_error: &builtin_io_error,
                builtin_ts_eval_error: &builtin_ts_eval_error,
                builtin_timeout_error: &builtin_timeout_error,
            };
            let (_, eff) = ctx.check_expr(&tdecl.body)?;
            if !eff.errors.is_empty() {
                let errs: Vec<_> = eff.errors.iter().map(|e| e.name.as_str()).collect();
                return Err(TypeError {
                    file: file.clone(),
                    span: tdecl.span,
                    message: format!("test `{}` has unhandled error(s): [{}]", tdecl.name, errs.join(" | ")),
                });
            }
            tests.push(CheckedTest {
                pkg: pkg_id,
                is_blackbox: false,
                name: tdecl.name,
                body: tdecl.body,
                file,
                imports: packages[pkg_id].imports.clone(),
            });
        }
    }

    // Check blackbox tests (`*_test.tky`) as external consumers!
    if mode == CheckMode::Test {
        let mut unifier = Unifier::new();
        for (pkg_id, pkg) in graph.packages.iter().enumerate() {
            if pkg.bbtest_files.is_empty() {
                continue;
            }
            // External consumer imports the package under its default alias (last path segment)
            // plus the package's own imports so tests can reference imported types if needed.
            let mut bb_imports = packages[pkg_id].imports.clone();
            let self_alias = pkg.path.rsplit('/').next().unwrap_or(&pkg.path).to_string();
            bb_imports.insert(self_alias, pkg_id);

            for bb_path in &pkg.bbtest_files {
                let src = fs::read_to_string(bb_path).map_err(|e| TypeError {
                    file: bb_path.clone(),
                    span: Span::dummy(),
                    message: format!("failed to read test file: {}", e),
                })?;
                let mf = parse_source(&src).map_err(|e| TypeError {
                    file: bb_path.clone(),
                    span: Span::dummy(),
                    message: e.to_string(),
                })?;
                for decl in mf.decls {
                    if let Decl::Test(tdecl) = decl {
                        let mut ctx = ExprChecker {
                            packages: &packages,
                            current_pkg: None, // EXTERNAL consumer! Enforces pub vs pub(all)!
                            imports: &bb_imports,
                            file: bb_path,
                            unifier: &mut unifier,
                            locals: BTreeMap::new(),
                            builtin_refinement_error: &builtin_refinement_error,
                            builtin_io_error: &builtin_io_error,
                            builtin_ts_eval_error: &builtin_ts_eval_error,
                            builtin_timeout_error: &builtin_timeout_error,
                        };
                        let (_, eff) = ctx.check_expr(&tdecl.body)?;
                        if !eff.errors.is_empty() {
                            let errs: Vec<_> = eff.errors.iter().map(|e| e.name.as_str()).collect();
                            return Err(TypeError {
                                file: bb_path.clone(),
                                span: tdecl.span,
                                message: format!("blackbox test `{}` has unhandled error(s): [{}]", tdecl.name, errs.join(" | ")),
                            });
                        }
                        tests.push(CheckedTest {
                            pkg: pkg_id,
                            is_blackbox: true,
                            name: tdecl.name,
                            body: tdecl.body,
                            file: bb_path.clone(),
                            imports: bb_imports.clone(),
                        });
                    }
                }
            }
        }
    }

    let bb_tests: Vec<&CheckedTest> = tests.iter().filter(|t| t.is_blackbox).collect();
    crate::unused::check_unused_workspace(graph, &packages, &parsed_pkg_files, &bb_tests)?;

    Ok(CheckedWorkspace {
        module_name: graph.module.name.clone(),
        packages,
        tests,
        error_tags,
        cap_slots,
        builtin_refinement_error,
        builtin_io_error,
        builtin_ts_eval_error,
        builtin_timeout_error,
    })
}

fn has_multishot_cap(packages: &[CheckedPackage], caps: &BTreeSet<CapId>) -> bool {
    caps.iter().any(|c| match c {
        CapId::User(def_id) => packages[def_id.pkg]
            .capabilities
            .get(&def_id.name)
            .map(|ci| ci.is_multishot)
            .unwrap_or(false),
        CapId::Builtin(_) => false,
    })
}

fn check_flow_invariant_variants(
    expr: &Expr,
    variants: &[String],
    flow_name: &str,
    adt_name: &str,
    file: &PathBuf,
) -> Result<(), TypeError> {
    match expr {
        Expr::Var(q) => {
            if q.alias.is_none()
                && q.name.starts_with(|c: char| c.is_ascii_uppercase())
                && !variants.iter().any(|v| v == &q.name)
            {
                return Err(TypeError {
                    file: file.clone(),
                    span: q.span,
                    message: format!(
                        "flow `{}` invariant references unknown variant `{}` of ADT `{}`",
                        flow_name, q.name, adt_name
                    ),
                });
            }
            Ok(())
        }
        Expr::Unary { expr, .. } => check_flow_invariant_variants(expr, variants, flow_name, adt_name, file),
        Expr::Binary { lhs, rhs, .. } => {
            check_flow_invariant_variants(lhs, variants, flow_name, adt_name, file)?;
            check_flow_invariant_variants(rhs, variants, flow_name, adt_name, file)
        }
        Expr::App { callee, args, .. } => {
            check_flow_invariant_variants(callee, variants, flow_name, adt_name, file)?;
            for a in args {
                check_flow_invariant_variants(a, variants, flow_name, adt_name, file)?;
            }
            Ok(())
        }
        _ => Ok(()),
    }
}

fn resolve_target_pkg(
    current_pkg: Option<PkgId>,
    imports: &BTreeMap<String, PkgId>,
    q: &QualifiedName,
    file: &Path,
) -> Result<(PkgId, bool), TypeError> {
    if let Some(alias) = &q.alias {
        let Some(&pid) = imports.get(alias) else {
            return Err(TypeError {
                file: file.to_path_buf(),
                span: q.span,
                message: format!("unknown package alias `@{}`", alias),
            });
        };
        let is_same = current_pkg == Some(pid);
        Ok((pid, is_same))
    } else if let Some(pid) = current_pkg {
        Ok((pid, true))
    } else {
        Err(TypeError {
            file: file.to_path_buf(),
            span: q.span,
            message: format!("unqualified symbol `{}` is not allowed in external blackbox test (use `@pkg.{}`)", q.name, q.name),
        })
    }
}

fn resolve_cap_name(
    packages: &[CheckedPackage],
    current_pkg: PkgId,
    imports: &BTreeMap<String, PkgId>,
    file: &Path,
    q: &QualifiedName,
) -> Result<CapId, TypeError> {
    if q.alias.is_none()
        && matches!(q.name.as_str(), "Io" | "Clock" | "Fs" | "Env" | "Proc")
    {
        return Ok(CapId::Builtin(q.name.clone()));
    }
    let (pid, is_same) = resolve_target_pkg(Some(current_pkg), imports, q, file)?;
    let Some(cap) = packages[pid].capabilities.get(&q.name) else {
        return Err(TypeError {
            file: file.to_path_buf(),
            span: q.span,
            message: format!("unknown capability `{}`", q.name),
        });
    };
    if !is_same && cap.vis == Visibility::Private {
        return Err(TypeError {
            file: file.to_path_buf(),
            span: q.span,
            message: format!("capability `{}` is private", q.name),
        });
    }
    Ok(CapId::User(cap.id.clone()))
}

fn resolve_error_name(
    packages: &[CheckedPackage],
    current_pkg: PkgId,
    imports: &BTreeMap<String, PkgId>,
    file: &Path,
    q: &QualifiedName,
) -> Result<DefId, TypeError> {
    if q.alias.is_none() && q.name == "RefinementError" {
        if let Some(err) = packages[current_pkg].errors.get(&q.name) {
            return Ok(err.id.clone());
        }
        return Ok(builtin_refinement_error_id());
    }
    if q.alias.is_none() && q.name == "IoError" {
        if let Some(err) = packages[current_pkg].errors.get(&q.name) {
            return Ok(err.id.clone());
        }
        return Ok(builtin_io_error_id());
    }
    if q.alias.is_none() && q.name == "TsEvalError" {
        if let Some(err) = packages[current_pkg].errors.get(&q.name) {
            return Ok(err.id.clone());
        }
        return Ok(builtin_ts_eval_error_id());
    }
    if q.alias.is_none() && q.name == "TimeoutError" {
        if let Some(err) = packages[current_pkg].errors.get(&q.name) {
            return Ok(err.id.clone());
        }
        return Ok(builtin_timeout_error_id());
    }
    let (pid, is_same) = resolve_target_pkg(Some(current_pkg), imports, q, file)?;
    let Some(err) = packages[pid].errors.get(&q.name) else {
        return Err(TypeError {
            file: file.to_path_buf(),
            span: q.span,
            message: format!("unknown error `{}`", q.name),
        });
    };
    if !is_same && err.vis == Visibility::Private {
        return Err(TypeError {
            file: file.to_path_buf(),
            span: q.span,
            message: format!("error `{}` is private", q.name),
        });
    }
    Ok(err.id.clone())
}

fn resolve_type_expr(
    packages: &[CheckedPackage],
    current_pkg: PkgId,
    imports: &BTreeMap<String, PkgId>,
    file: &PathBuf,
    te: &TypeExpr,
) -> Result<Ty, TypeError> {
    match te {
        TypeExpr::Unit(_) => Ok(Ty::Unit),
        TypeExpr::Var(name, _) => Ok(Ty::Param(name.clone())),
        TypeExpr::Tuple(es, _) => {
            let mut out = Vec::new();
            for e in es {
                out.push(resolve_type_expr(packages, current_pkg, imports, file, e)?);
            }
            Ok(Ty::Tuple(out))
        }
        TypeExpr::Named(q) => {
            if q.alias.is_none() {
                match q.name.as_str() {
                    "Int" => return Ok(Ty::Int),
                    "Bool" => return Ok(Ty::Bool),
                    "String" => return Ok(Ty::String),
                    "Unit" => return Ok(Ty::Unit),
                    "Never" => return Ok(Ty::Never),
                    "Ref" => return Ok(Ty::Ref),
                    "Buf" => return Ok(Ty::Buf),
                    "Schedule" => return Ok(Ty::Schedule),
                    "Semaphore" => return Ok(Ty::Semaphore),
                    _ => {}
                }
            }
            let (pid, is_same) = resolve_target_pkg(Some(current_pkg), imports, q, file)?;
            if let Some(refi) = packages[pid].refinements.get(&q.name) {
                if !is_same && refi.vis == Visibility::Private {
                    return Err(TypeError {
                        file: file.clone(),
                        span: q.span,
                        message: format!("refinement type `{}` is private", q.name),
                    });
                }
                return Ok(Ty::Refined(refi.id.clone(), Box::new(refi.base_ty.clone())));
            }
            if let Some(adt) = packages[pid].adts.get(&q.name) {
                if !is_same && adt.vis == Visibility::Private {
                    return Err(TypeError {
                        file: file.clone(),
                        span: q.span,
                        message: format!("type `{}` is private", q.name),
                    });
                }
                return Ok(Ty::Named(adt.id.clone()));
            }
            if let Some(rec) = packages[pid].records.get(&q.name) {
                if !is_same && rec.vis == Visibility::Private {
                    return Err(TypeError {
                        file: file.clone(),
                        span: q.span,
                        message: format!("record `{}` is private", q.name),
                    });
                }
                return Ok(Ty::Named(rec.id.clone()));
            }
            if let Some(err) = packages[pid].errors.get(&q.name) {
                if !is_same && err.vis == Visibility::Private {
                    return Err(TypeError {
                        file: file.clone(),
                        span: q.span,
                        message: format!("error `{}` is private", q.name),
                    });
                }
                return Ok(Ty::Error(err.id.clone()));
            }
            Err(TypeError {
                file: file.clone(),
                span: q.span,
                message: format!("unknown type `{}`", q.name),
            })
        }
        TypeExpr::App { head, args, span } => {
            if head.alias.is_none() && args.len() == 1 {
                let inner = resolve_type_expr(packages, current_pkg, imports, file, &args[0])?;
                match head.name.as_str() {
                    "List" => return Ok(Ty::List(Box::new(inner))),
                    "Vec" => return Ok(Ty::Vec(Box::new(inner))),
                    "Map" => return Ok(Ty::Map(Box::new(inner))),
                    "Slab" => return Ok(Ty::Slab(Box::new(inner))),
                    "Deferred" => return Ok(Ty::Deferred(Box::new(inner))),
                    "Queue" => return Ok(Ty::Queue(Box::new(inner))),
                    "Fiber" => return Ok(Ty::Fiber(Box::new(inner), EffectRow::pure())),
                    _ => {}
                }
            }
            if let Ok((pid, is_same)) = resolve_target_pkg(Some(current_pkg), imports, head, file) {
                let target_adt = packages[pid].adts.get(&head.name).map(|a| (a, is_same)).or_else(|| {
                    if head.alias.is_none() {
                        for alias in ["option", "result"] {
                            if let Some(&spid) = imports.get(alias) {
                                if let Some(a) = packages[spid].adts.get(&head.name) {
                                    return Some((a, false));
                                }
                            }
                        }
                    }
                    None
                });
                if let Some((adt, same)) = target_adt {
                    if !same && adt.vis == Visibility::Private {
                        return Err(TypeError {
                            file: file.clone(),
                            span: *span,
                            message: format!("type `{}` is private", head.name),
                        });
                    }
                    if adt.type_params.len() != args.len() {
                        return Err(TypeError {
                            file: file.clone(),
                            span: *span,
                            message: format!(
                                "type `{}` expects {} type argument(s), got {}",
                                head.name,
                                adt.type_params.len(),
                                args.len()
                            ),
                        });
                    }
                    let mut resolved_args = Vec::with_capacity(args.len());
                    for a in args {
                        resolved_args.push(resolve_type_expr(packages, current_pkg, imports, file, a)?);
                    }
                    return Ok(Ty::Applied(adt.id.clone(), resolved_args));
                }
            }
            Err(TypeError {
                file: file.clone(),
                span: *span,
                message: format!("unsupported generic type application `{}`", head.name),
            })
        }
        TypeExpr::Fn { params, ret, errors, caps, .. } => {
            let mut ps = Vec::new();
            for p in params {
                ps.push(resolve_type_expr(packages, current_pkg, imports, file, p)?);
            }
            let r = resolve_type_expr(packages, current_pkg, imports, file, ret)?;
            let mut eff = EffectRow::pure();
            for e in errors {
                eff.errors.insert(resolve_error_name(packages, current_pkg, imports, file, e)?);
            }
            for c in caps {
                eff.caps.insert(resolve_cap_name(packages, current_pkg, imports, file, c)?);
            }
            Ok(Ty::Fn { params: ps, ret: Box::new(r), effects: eff })
        }
    }
}

struct ExprChecker<'a> {
    packages: &'a [CheckedPackage],
    current_pkg: Option<PkgId>,
    imports: &'a BTreeMap<String, PkgId>,
    file: &'a PathBuf,
    unifier: &'a mut Unifier,
    locals: BTreeMap<String, Ty>,
    builtin_refinement_error: &'a ErrorInfo,
    builtin_io_error: &'a ErrorInfo,
    builtin_ts_eval_error: &'a ErrorInfo,
    builtin_timeout_error: &'a ErrorInfo,
}

impl<'a> ExprChecker<'a> {
    fn err(&self, span: Span, msg: impl Into<String>) -> TypeError {
        TypeError {
            file: self.file.clone(),
            span,
            message: msg.into(),
        }
    }

    fn is_same_pkg(&self, pid: PkgId) -> bool {
        self.current_pkg == Some(pid)
    }

    fn check_expr(&mut self, expr: &Expr) -> Result<(Ty, EffectRow), TypeError> {
        match expr {
            Expr::Int(_, _) => Ok((Ty::Int, EffectRow::pure())),
            Expr::Bool(_, _) => Ok((Ty::Bool, EffectRow::pure())),
            Expr::String(_, _) => Ok((Ty::String, EffectRow::pure())),
            Expr::Unit(_) => Ok((Ty::Unit, EffectRow::pure())),
            Expr::Tuple(es, _) => {
                let mut ts = Vec::new();
                let mut eff = EffectRow::pure();
                for e in es {
                    let (t, ef) = self.check_expr(e)?;
                    ts.push(t);
                    eff.union(&ef);
                }
                Ok((Ty::Tuple(ts), eff))
            }
            Expr::List(es, span) => {
                let elem_ty = self.unifier.fresh();
                let mut eff = EffectRow::pure();
                for e in es {
                    let (t, ef) = self.check_expr(e)?;
                    self.unifier.unify(&elem_ty, &t).map_err(|m| self.err(*span, m))?;
                    eff.union(&ef);
                }
                Ok((Ty::List(Box::new(self.unifier.resolve(&elem_ty))), eff))
            }
            Expr::Var(q) => self.check_var(q),
            Expr::CapOp { cap, op, span } => self.check_cap_op(cap, op, *span),
            Expr::OpTable { ops, .. } => {
                let mut map = BTreeMap::new();
                let mut eff = EffectRow::pure();
                for op in ops {
                    let (ty, e) = self.check_expr(&op.body)?;
                    eff.union(&e);
                    map.insert(op.name.clone(), ty);
                }
                Ok((Ty::OpTable(map), eff))
            }
            Expr::RecordLit { name, fields, span } => self.check_record_or_error_lit(name, fields, *span),
            Expr::FieldAccess { target, field, span } => self.check_field_access(target, field, *span),
            Expr::Block(stmts, _) => {
                let saved = self.locals.clone();
                let mut eff = EffectRow::pure();
                let mut last_ty = Ty::Unit;
                for stmt in stmts {
                    match stmt {
                        Stmt::Let { pat, ty, value, span } => {
                            let (vty, veff) = self.check_expr(value)?;
                            eff.union(&veff);
                            if let Some(ann) = ty {
                                if let Some(pid) = self.current_pkg {
                                    let resolved = resolve_type_expr(self.packages, pid, self.imports, self.file, ann)?;
                                    self.unifier.unify(&resolved, &vty).map_err(|m| self.err(*span, m))?;
                                }
                            }
                            self.bind_pattern(pat, &vty, *span)?;
                            last_ty = Ty::Unit;
                        }
                        Stmt::Expr(e) => {
                            let (t, ef) = self.check_expr(e)?;
                            eff.union(&ef);
                            last_ty = t;
                        }
                    }
                }
                self.locals = saved;
                Ok((self.unifier.resolve(&last_ty), eff))
            }
            Expr::Lambda { params, body, .. } => {
                let saved = self.locals.clone();
                let mut ptys = Vec::new();
                for p in params {
                    let pty = if let Some(ann) = &p.ty {
                        if let Some(pid) = self.current_pkg {
                            resolve_type_expr(self.packages, pid, self.imports, self.file, ann)?
                        } else {
                            self.unifier.fresh()
                        }
                    } else {
                        self.unifier.fresh()
                    };
                    if p.name != "_" {
                        self.locals.insert(p.name.clone(), pty.clone());
                    }
                    ptys.push(pty);
                }
                let (ret_ty, body_eff) = self.check_expr(body)?;
                self.locals = saved;
                let resolved_params = ptys.iter().map(|t| self.unifier.resolve(t)).collect();
                Ok((
                    Ty::Fn {
                        params: resolved_params,
                        ret: Box::new(self.unifier.resolve(&ret_ty)),
                        effects: body_eff,
                    },
                    EffectRow::pure(),
                ))
            }
            Expr::App { callee, args, span } => self.check_app(callee, args, *span),
            Expr::Unary { op, expr, span } => {
                let (t, eff) = self.check_expr(expr)?;
                match op {
                    UnOp::Neg => {
                        self.unifier.unify(&Ty::Int, &t).map_err(|m| self.err(*span, m))?;
                        Ok((Ty::Int, eff))
                    }
                    UnOp::Not => {
                        self.unifier.unify(&Ty::Bool, &t).map_err(|m| self.err(*span, m))?;
                        Ok((Ty::Bool, eff))
                    }
                }
            }
            Expr::Binary { op, lhs, rhs, span } => {
                let (lt, mut eff) = self.check_expr(lhs)?;
                let (rt, reff) = self.check_expr(rhs)?;
                eff.union(&reff);
                match op {
                    BinOp::Add | BinOp::Sub | BinOp::Mul | BinOp::Div | BinOp::Mod => {
                        self.unifier.unify(&Ty::Int, &lt).map_err(|m| self.err(*span, m))?;
                        self.unifier.unify(&Ty::Int, &rt).map_err(|m| self.err(*span, m))?;
                        Ok((Ty::Int, eff))
                    }
                    BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => {
                        self.unifier.unify(&Ty::Int, &lt).map_err(|m| self.err(*span, m))?;
                        self.unifier.unify(&Ty::Int, &rt).map_err(|m| self.err(*span, m))?;
                        Ok((Ty::Bool, eff))
                    }
                    BinOp::Eq | BinOp::Neq => {
                        self.unifier.unify(&lt, &rt).map_err(|m| self.err(*span, m))?;
                        Ok((Ty::Bool, eff))
                    }
                    BinOp::And | BinOp::Or => {
                        self.unifier.unify(&Ty::Bool, &lt).map_err(|m| self.err(*span, m))?;
                        self.unifier.unify(&Ty::Bool, &rt).map_err(|m| self.err(*span, m))?;
                        Ok((Ty::Bool, eff))
                    }
                    BinOp::Concat => {
                        self.unifier.unify(&Ty::String, &lt).map_err(|m| self.err(*span, m))?;
                        self.unifier.unify(&Ty::String, &rt).map_err(|m| self.err(*span, m))?;
                        Ok((Ty::String, eff))
                    }
                }
            }
            Expr::If { cond, then_branch, else_branch, span } => {
                let (ct, mut eff) = self.check_expr(cond)?;
                self.unifier.unify(&Ty::Bool, &ct).map_err(|m| self.err(*span, m))?;
                let (tt, teff) = self.check_expr(then_branch)?;
                let (et, eeff) = self.check_expr(else_branch)?;
                eff.union(&teff);
                eff.union(&eeff);
                self.unifier.unify(&tt, &et).map_err(|m| self.err(*span, m))?;
                Ok((self.unifier.resolve(&tt), eff))
            }
            Expr::Match { scrutinee, arms, span } => {
                let (sty, mut eff) = self.check_expr(scrutinee)?;
                let sty = self.unifier.resolve(&sty);
                let result_ty = self.unifier.fresh();
                let mut covered_variants: BTreeSet<String> = BTreeSet::new();
                let mut covered_bools: BTreeSet<bool> = BTreeSet::new();
                let mut has_wildcard = false;

                for arm in arms {
                    let saved = self.locals.clone();
                    match &arm.pat {
                        Pattern::Wildcard(_) | Pattern::Var(_, _) => has_wildcard = true,
                        Pattern::Bool(b, _) => {
                            covered_bools.insert(*b);
                        }
                        Pattern::Ctor { name, .. } => {
                            covered_variants.insert(name.name.clone());
                        }
                        _ => {}
                    }
                    self.bind_pattern(&arm.pat, &sty, arm.span)?;
                    let (aty, aeff) = self.check_expr(&arm.body)?;
                    self.locals = saved;
                    eff.union(&aeff);
                    self.unifier.unify(&result_ty, &aty).map_err(|m| self.err(arm.span, m))?;
                }

                // Exhaustiveness check
                if !has_wildcard {
                    match &sty {
                        Ty::Bool => {
                            if !covered_bools.contains(&true) || !covered_bools.contains(&false) {
                                return Err(self.err(*span, "non-exhaustive match on Bool (missing `true` or `false`)"));
                            }
                        }
                        Ty::Named(def_id) | Ty::Applied(def_id, _) => {
                            if let Some(adt) = self.packages[def_id.pkg].adts.get(&def_id.name) {
                                let missing: Vec<&str> = adt
                                    .variants
                                    .iter()
                                    .filter(|v| !covered_variants.contains(&v.name))
                                    .map(|v| v.name.as_str())
                                    .collect();
                                if !missing.is_empty() {
                                    return Err(self.err(
                                        *span,
                                        format!("non-exhaustive match on `{}`: missing variant(s) {}", def_id.name, missing.join(", ")),
                                    ));
                                }
                            }
                        }
                        _ => {}
                    }
                }

                Ok((self.unifier.resolve(&result_ty), eff))
            }
            Expr::Raise { expr, span } => {
                let (ety, mut eff) = self.check_expr(expr)?;
                match self.unifier.resolve(&ety) {
                    Ty::Error(err_id) => {
                        eff.errors.insert(err_id);
                        Ok((Ty::Never, eff))
                    }
                    other => Err(self.err(*span, format!("`raise` expects an error value, found `{}`", other))),
                }
            }
            Expr::Catch { expr, arms, span } => {
                let (ety, mut eff) = self.check_expr(expr)?;
                let res_ty = self.unifier.resolve(&ety);
                let mut handled_errors: BTreeSet<DefId> = BTreeSet::new();
                let mut catch_all = false;
                let mut handler_eff = EffectRow::pure();

                for arm in arms {
                    let saved = self.locals.clone();
                    match &arm.pat {
                        Pattern::Wildcard(_) | Pattern::Var(_, _) => {
                            catch_all = true;
                            if let Pattern::Var(v, _) = &arm.pat {
                                self.locals.insert(v.clone(), Ty::String);
                            }
                        }
                        Pattern::Record { name, fields, span: pspan } => {
                            let err_info = self.lookup_error(name, *pspan)?;
                            handled_errors.insert(err_info.id.clone());
                            for (fname, subpat) in fields {
                                let Some((_, fty)) = err_info.fields.iter().find(|(n, _)| n == fname) else {
                                    return Err(self.err(*pspan, format!("error `{}` has no field `{}`", err_info.id.name, fname)));
                                };
                                match subpat {
                                    Some(p) => self.bind_pattern(p, fty, *pspan)?,
                                    None => {
                                        self.locals.insert(fname.clone(), fty.clone());
                                    }
                                }
                            }
                        }
                        Pattern::Ctor { name, args, span: pspan } => {
                            let err_info = self.lookup_error(name, *pspan)?;
                            handled_errors.insert(err_info.id.clone());
                            if !args.is_empty() {
                                return Err(self.err(*pspan, "error patterns use `{ field }` syntax"));
                            }
                        }
                        _ => {
                            return Err(self.err(arm.span, "catch arm must match an error constructor or wildcard"));
                        }
                    }
                    let (aty, aeff) = self.check_expr(&arm.body)?;
                    self.locals = saved;
                    handler_eff.union(&aeff);
                    self.unifier.unify(&res_ty, &aty).map_err(|m| self.err(*span, m))?;
                }

                // Statically subtract handled errors from E!
                if catch_all {
                    eff.errors.clear();
                } else {
                    for h in &handled_errors {
                        eff.errors.remove(h);
                    }
                }
                eff.union(&handler_eff);
                Ok((self.unifier.resolve(&res_ty), eff))
            }
            Expr::Provide { layer, body, span } => {
                let (lty, mut eff) = self.check_expr(layer)?;
                let (provides, layer_errors, requires) = match self.unifier.resolve(&lty) {
                    Ty::Layer { provides, errors, requires } => (provides, errors, requires),
                    other => {
                        return Err(self.err(*span, format!("`Effect.provide` expects a Layer, found `{}`", other)));
                    }
                };
                let (bty, mut beff) = self.check_expr(body)?;
                // Subtract provided capabilities from body's R, then add layer's requirements & construction errors!
                for p in &provides {
                    beff.caps.remove(p);
                }
                beff.caps.extend(requires);
                beff.errors.extend(layer_errors);
                eff.union(&beff);
                Ok((bty, eff))
            }
            Expr::ProvideMerge { base, other, span } => {
                let (t1, mut eff) = self.check_expr(base)?;
                let (t2, eff2) = self.check_expr(other)?;
                eff.union(&eff2);
                match (self.unifier.resolve(&t1), self.unifier.resolve(&t2)) {
                    (
                        Ty::Layer { provides: p1, errors: e1, requires: r1 },
                        Ty::Layer { provides: p2, errors: e2, requires: r2 },
                    ) => {
                        let mut provides = p1.clone();
                        provides.extend(p2);
                        let mut errors = e1;
                        errors.extend(e2);
                        let mut requires = r1;
                        for r in r2 {
                            if !p1.contains(&r) {
                                requires.insert(r);
                            }
                        }
                        Ok((Ty::Layer { provides, errors, requires }, eff))
                    }
                    (a, b) => Err(self.err(
                        *span,
                        format!("`Layer.provideMerge` expects two Layers, found `{}` and `{}`", a, b),
                    )),
                }
            }
            Expr::Handle { body, op_arms, return_arm, span } => {
                let mut handled_caps: BTreeSet<CapId> = BTreeSet::new();
                let mut handled_multishot = false;
                for arm in op_arms {
                    let (pid, is_same) = resolve_target_pkg(self.current_pkg, self.imports, &arm.cap, self.file)?;
                    let Some(cap) = self.packages[pid].capabilities.get(&arm.cap.name) else {
                        return Err(self.err(arm.span, format!("unknown capability `{}` in handle", arm.cap.name)));
                    };
                    if !is_same && cap.vis == Visibility::Private {
                        return Err(self.err(arm.span, format!("capability `{}` is private", arm.cap.name)));
                    }
                    if cap.is_multishot {
                        handled_multishot = true;
                    }
                    handled_caps.insert(CapId::User(cap.id.clone()));
                }

                let (body_ty, mut body_eff) = self.check_expr(body)?;
                let body_ty = self.unifier.resolve(&body_ty);

                // POPL 2024 Control-Flow Linearity check on handled multishot region!
                if body_eff.has_linear_resource && (handled_multishot || has_multishot_cap(self.packages, &body_eff.caps)) {
                    return Err(self.err(
                        *span,
                        "control-flow linearity violation: cannot use linear/non-duplicable resource operations (`@scope.acquireRelease`, `@ref.*`, `@fiber.*`, or `foreign`) inside a `multishot` handle block",
                    ));
                }

                let mut total_eff = EffectRow::pure();
                let result_ty = if let Some((vname, rbody)) = return_arm {
                    let saved = self.locals.clone();
                    self.locals.insert(vname.clone(), body_ty.clone());
                    let (rty, reff) = self.check_expr(rbody)?;
                    self.locals = saved;
                    total_eff.union(&reff);
                    self.unifier.resolve(&rty)
                } else {
                    body_ty.clone()
                };

                for arm in op_arms {
                    let (pid, _) = resolve_target_pkg(self.current_pkg, self.imports, &arm.cap, self.file)?;
                    let cap = &self.packages[pid].capabilities[&arm.cap.name];
                    let Some((_, op_ty)) = cap.ops.iter().find(|(n, _)| n == &arm.op) else {
                        return Err(self.err(arm.span, format!("capability `{}` has no operation `{}`", arm.cap.name, arm.op)));
                    };
                    let (op_params, op_ret) = match op_ty {
                        Ty::Fn { params, ret, .. } => (params.clone(), (**ret).clone()),
                        other => (Vec::new(), other.clone()),
                    };
                    if op_params.len() != arm.params.len() {
                        return Err(self.err(
                            arm.span,
                            format!(
                                "handle arm `{}.{}` expects {} arg(s) before continuation `{}`, got {}",
                                arm.cap.name,
                                arm.op,
                                op_params.len(),
                                arm.k_param,
                                arm.params.len()
                            ),
                        ));
                    }
                    let saved = self.locals.clone();
                    for (pname, pty) in arm.params.iter().zip(op_params.iter()) {
                        self.locals.insert(pname.clone(), pty.clone());
                    }
                    let k_ty = Ty::Fn {
                        params: vec![op_ret],
                        ret: Box::new(result_ty.clone()),
                        effects: EffectRow::pure(),
                    };
                    self.locals.insert(arm.k_param.clone(), k_ty);
                    let (aty, aeff) = self.check_expr(&arm.body)?;
                    self.locals = saved;
                    total_eff.union(&aeff);
                    self.unifier.unify(&result_ty, &aty).map_err(|m| self.err(arm.span, m))?;
                }

                for hc in &handled_caps {
                    body_eff.caps.remove(hc);
                }
                total_eff.union(&body_eff);
                Ok((self.unifier.resolve(&result_ty), total_eff))
            }
        }
    }

    fn lookup_error(&self, q: &QualifiedName, span: Span) -> Result<&'a ErrorInfo, TypeError> {
        if q.alias.is_none() && q.name == "RefinementError" {
            if let Some(pid) = self.current_pkg {
                if let Some(err) = self.packages[pid].errors.get(&q.name) {
                    return Ok(err);
                }
            }
            return Ok(self.builtin_refinement_error);
        }
        if q.alias.is_none() && q.name == "IoError" {
            if let Some(pid) = self.current_pkg {
                if let Some(err) = self.packages[pid].errors.get(&q.name) {
                    return Ok(err);
                }
            }
            return Ok(self.builtin_io_error);
        }
        if q.alias.is_none() && q.name == "TsEvalError" {
            if let Some(pid) = self.current_pkg {
                if let Some(err) = self.packages[pid].errors.get(&q.name) {
                    return Ok(err);
                }
            }
            return Ok(self.builtin_ts_eval_error);
        }
        if q.alias.is_none() && q.name == "TimeoutError" {
            if let Some(pid) = self.current_pkg {
                if let Some(err) = self.packages[pid].errors.get(&q.name) {
                    return Ok(err);
                }
            }
            return Ok(self.builtin_timeout_error);
        }
        let (pid, is_same) = resolve_target_pkg(self.current_pkg, self.imports, q, self.file)?;
        let Some(err) = self.packages[pid].errors.get(&q.name) else {
            return Err(self.err(span, format!("unknown error `{}`", q.name)));
        };
        if !is_same && err.vis == Visibility::Private {
            return Err(self.err(span, format!("error `{}` is private", q.name)));
        }
        Ok(err)
    }

    fn check_var(&mut self, q: &QualifiedName) -> Result<(Ty, EffectRow), TypeError> {
        // Local variable
        if q.alias.is_none() {
            if let Some(ty) = self.locals.get(&q.name) {
                return Ok((ty.clone(), EffectRow::pure()));
            }
        }

        // Builtin packages (`@io`, `@clock`, `@fiber`, `@scope`, `@slab`, `@int`, `@str`, `@list`, `@test`, `@rt`, `@ref`)
        if let Some(alias) = &q.alias {
            if let Some(ty) = self.lookup_builtin(alias, &q.name) {
                return Ok((ty, EffectRow::pure()));
            }
        }

        let (pid, is_same) = resolve_target_pkg(self.current_pkg, self.imports, q, self.file)?;
        let pkg = &self.packages[pid];

        // Function
        if let Some(f) = pkg.functions.get(&q.name) {
            if !is_same && f.vis == Visibility::Private {
                return Err(self.err(q.span, format!("function `{}` is private to package `{}`", q.name, pkg.path)));
            }
            let fn_ty = Ty::Fn {
                params: f.params.iter().map(|(_, t)| t.clone()).collect(),
                ret: Box::new(f.ret.clone()),
                effects: f.effects.clone(),
            };
            let mut param_map = BTreeMap::new();
            let inst_ty = self.unifier.instantiate_params(&fn_ty, &mut param_map);
            return Ok((inst_ty, EffectRow::pure()));
        }

        // Foreign function (marks has_linear_resource = true for POPL 2024 control-flow linearity!)
        if let Some(ff) = pkg.foreign_fns.get(&q.name) {
            if !is_same && ff.vis == Visibility::Private {
                return Err(self.err(q.span, format!("foreign function `{}` is private to package `{}`", q.name, pkg.path)));
            }
            return Ok((
                Ty::Fn {
                    params: ff.params.clone(),
                    ret: Box::new(ff.ret.clone()),
                    effects: ff.effects.clone(),
                },
                EffectRow::pure(),
            ));
        }

        // Layer
        if let Some(l) = pkg.layers.get(&q.name) {
            if !is_same && l.vis == Visibility::Private {
                return Err(self.err(q.span, format!("layer `{}` is private to package `{}`", q.name, pkg.path)));
            }
            let mut provides = BTreeSet::new();
            provides.insert(l.provides.clone());
            return Ok((
                Ty::Layer {
                    provides,
                    errors: l.errors.clone(),
                    requires: l.requires.clone(),
                },
                EffectRow::pure(),
            ));
        }

        // Zero-arg error constructor
        if let Some(err) = pkg.errors.get(&q.name) {
            if !is_same && err.vis == Visibility::Private {
                return Err(self.err(q.span, format!("error `{}` is private", q.name)));
            }
            if err.fields.is_empty() {
                return Ok((Ty::Error(err.id.clone()), EffectRow::pure()));
            }
        }

        // ADT constructor (local / explicit alias, or implicit prelude fallback for Option/Result)
        let mut search_pkgs: Vec<(PkgId, bool)> = vec![(pid, is_same)];
        if q.alias.is_none() {
            for alias in ["option", "result"] {
                if let Some(&spid) = self.imports.get(alias) {
                    if spid != pid {
                        search_pkgs.push((spid, false));
                    }
                }
            }
        }
        for (spid, sp_same) in search_pkgs {
            for adt in self.packages[spid].adts.values() {
                if let Some(v) = adt.variants.iter().find(|v| v.name == q.name) {
                    if !sp_same {
                        match adt.vis {
                            Visibility::Private => {
                                return Err(self.err(q.span, format!("type `{}` is private", adt.id.name)));
                            }
                            Visibility::Pub => {
                                return Err(self.err(
                                    q.span,
                                    format!(
                                        "cannot construct opaque `pub` type `{}` via constructor `{}` outside its defining package (declare `pub(all) type` or use a `pub fn` smart constructor)",
                                        adt.id.name, v.name
                                    ),
                                ));
                            }
                            Visibility::PubAll => {}
                        }
                    }
                    if adt.type_params.is_empty() {
                        if v.fields.is_empty() {
                            return Ok((Ty::Named(adt.id.clone()), EffectRow::pure()));
                        } else {
                            return Ok((
                                Ty::Fn {
                                    params: v.fields.clone(),
                                    ret: Box::new(Ty::Named(adt.id.clone())),
                                    effects: EffectRow::pure(),
                                },
                                EffectRow::pure(),
                            ));
                        }
                    } else {
                        let mut param_map = BTreeMap::new();
                        let type_args: Vec<Ty> = adt
                            .type_params
                            .iter()
                            .map(|tp| {
                                let fresh = self.unifier.fresh();
                                param_map.insert(tp.clone(), fresh.clone());
                                fresh
                            })
                            .collect();
                        let ret_ty = Ty::Applied(adt.id.clone(), type_args);
                        if v.fields.is_empty() {
                            return Ok((ret_ty, EffectRow::pure()));
                        } else {
                            let inst_fields: Vec<Ty> = v
                                .fields
                                .iter()
                                .map(|ft| self.unifier.instantiate_params(ft, &mut param_map))
                                .collect();
                            return Ok((
                                Ty::Fn {
                                    params: inst_fields,
                                    ret: Box::new(ret_ty),
                                    effects: EffectRow::pure(),
                                },
                                EffectRow::pure(),
                            ));
                        }
                    }
                }
            }
        }

        Err(self.err(q.span, format!("undefined identifier `{}`", q.name)))
    }

    fn check_cap_op(&mut self, cap_q: &QualifiedName, op: &str, span: Span) -> Result<(Ty, EffectRow), TypeError> {
        let (pid, is_same) = resolve_target_pkg(self.current_pkg, self.imports, cap_q, self.file)?;
        // Auto-generated boundary validation decoder: `Amount.decode : Int -> Amount ! [RefinementError]`
        if op == "decode" {
            if let Some(refi) = self.packages[pid].refinements.get(&cap_q.name) {
                if !is_same && refi.vis == Visibility::Private {
                    return Err(self.err(span, format!("refinement type `{}` is private", cap_q.name)));
                }
                let mut eff = EffectRow::pure();
                eff.errors.insert(builtin_refinement_error_id());
                return Ok((
                    Ty::Fn {
                        params: vec![refi.base_ty.clone()],
                        ret: Box::new(Ty::Refined(refi.id.clone(), Box::new(refi.base_ty.clone()))),
                        effects: eff,
                    },
                    EffectRow::pure(),
                ));
            }
        }
        let Some(cap) = self.packages[pid].capabilities.get(&cap_q.name) else {
            return Err(self.err(span, format!("unknown capability `{}`", cap_q.name)));
        };
        if !is_same && cap.vis == Visibility::Private {
            return Err(self.err(span, format!("capability `{}` is private", cap_q.name)));
        }
        let Some((_, op_ty)) = cap.ops.iter().find(|(n, _)| n == op) else {
            return Err(self.err(span, format!("capability `{}` has no operation `{}`", cap_q.name, op)));
        };
        // Calling a capability op requires that capability in `with R`!
        let mut op_ty_with_cap = op_ty.clone();
        if let Ty::Fn { effects, .. } = &mut op_ty_with_cap {
            effects.caps.insert(CapId::User(cap.id.clone()));
        }
        Ok((op_ty_with_cap, EffectRow::pure()))
    }

    fn check_record_or_error_lit(
        &mut self,
        name: &QualifiedName,
        fields: &[(String, Expr)],
        span: Span,
    ) -> Result<(Ty, EffectRow), TypeError> {
        let (pid, is_same) = resolve_target_pkg(self.current_pkg, self.imports, name, self.file)?;
        let pkg = &self.packages[pid];

        if let Some(rec) = pkg.records.get(&name.name) {
            if !is_same {
                match rec.vis {
                    Visibility::Private => {
                        return Err(self.err(span, format!("record `{}` is private", rec.id.name)));
                    }
                    Visibility::Pub => {
                        return Err(self.err(
                            span,
                            format!(
                                "cannot construct opaque `pub` record `{}` outside its defining package (declare `pub(all) record` or use a `pub fn` smart constructor)",
                                rec.id.name
                            ),
                        ));
                    }
                    Visibility::PubAll => {}
                }
            }
            let mut eff = EffectRow::pure();
            for (fname, fty) in &rec.fields {
                let Some((_, fexpr)) = fields.iter().find(|(n, _)| n == fname) else {
                    return Err(self.err(span, format!("missing field `{}` in record `{}`", fname, rec.id.name)));
                };
                let (vty, veff) = self.check_expr(fexpr)?;
                eff.union(&veff);
                self.unifier.unify(fty, &vty).map_err(|m| self.err(span, m))?;
            }
            return Ok((Ty::Named(rec.id.clone()), eff));
        }

        if let Some(err) = pkg.errors.get(&name.name) {
            if !is_same && err.vis == Visibility::Private {
                return Err(self.err(span, format!("error `{}` is private", err.id.name)));
            }
            let mut eff = EffectRow::pure();
            for (fname, fty) in &err.fields {
                let Some((_, fexpr)) = fields.iter().find(|(n, _)| n == fname) else {
                    return Err(self.err(span, format!("missing field `{}` in error `{}`", fname, err.id.name)));
                };
                let (vty, veff) = self.check_expr(fexpr)?;
                eff.union(&veff);
                self.unifier.unify(fty, &vty).map_err(|m| self.err(span, m))?;
            }
            return Ok((Ty::Error(err.id.clone()), eff));
        }

        if name.alias.is_none() && (name.name == "IoError" || name.name == "RefinementError") {
            let err_info = self.lookup_error(name, span)?;
            let mut eff = EffectRow::pure();
            for (fname, fty) in &err_info.fields {
                let Some((_, fexpr)) = fields.iter().find(|(n, _)| n == fname) else {
                    return Err(self.err(span, format!("missing field `{}` in error `{}`", fname, err_info.id.name)));
                };
                let (vty, veff) = self.check_expr(fexpr)?;
                eff.union(&veff);
                self.unifier.unify(fty, &vty).map_err(|m| self.err(span, m))?;
            }
            return Ok((Ty::Error(err_info.id.clone()), eff));
        }

        Err(self.err(span, format!("unknown record or error `{}`", name.name)))
    }

    fn check_field_access(&mut self, target: &Expr, field: &str, span: Span) -> Result<(Ty, EffectRow), TypeError> {
        let (tty, eff) = self.check_expr(target)?;
        match self.unifier.resolve(&tty) {
            Ty::Named(def_id) => {
                let Some(rec) = self.packages[def_id.pkg].records.get(&def_id.name) else {
                    return Err(self.err(span, format!("type `{}` has no fields", def_id.name)));
                };
                if !self.is_same_pkg(def_id.pkg) && rec.vis != Visibility::PubAll {
                    return Err(self.err(
                        span,
                        format!(
                            "cannot access field `{}` of opaque `pub` record `{}` outside its defining package",
                            field, def_id.name
                        ),
                    ));
                }
                let Some((_, fty)) = rec.fields.iter().find(|(n, _)| n == field) else {
                    return Err(self.err(span, format!("record `{}` has no field `{}`", def_id.name, field)));
                };
                Ok((fty.clone(), eff))
            }
            other => Err(self.err(span, format!("cannot access field `{}` on non-record type `{}`", field, other))),
        }
    }

    fn check_app(&mut self, callee: &Expr, args: &[Expr], span: Span) -> Result<(Ty, EffectRow), TypeError> {
        // Special effect-polymorphic builtins: @fiber.zip, @fiber.all, @fiber.fork, @fiber.join, @scope.acquireRelease, @list.map, @list.fold
        if let Expr::Var(q) = callee {
            if let Some(alias) = &q.alias {
                if let Some(res) = self.check_polymorphic_builtin(alias, &q.name, args, span)? {
                    return Ok(res);
                }
            }
        }

        let (cty, mut eff) = self.check_expr(callee)?;
        let cty = self.unifier.resolve(&cty);
        match cty {
            Ty::Fn { params, ret, effects } => {
                if params.len() != args.len() {
                    return Err(self.err(
                        span,
                        format!("expected {} argument(s), got {}", params.len(), args.len()),
                    ));
                }
                for (pty, arg) in params.iter().zip(args.iter()) {
                    let (aty, aeff) = self.check_expr(arg)?;
                    eff.union(&aeff);
                    self.unifier.unify(pty, &aty).map_err(|m| self.err(arg.span(), m))?;
                }
                eff.union(&effects);
                Ok((self.unifier.resolve(&ret), eff))
            }
            other => Err(self.err(span, format!("cannot call non-function value of type `{}`", other))),
        }
    }

    fn check_polymorphic_builtin(
        &mut self,
        alias: &str,
        name: &str,
        args: &[Expr],
        span: Span,
    ) -> Result<Option<(Ty, EffectRow)>, TypeError> {
        match (alias, name) {
            ("fiber", "zip") => {
                if args.len() != 2 {
                    return Err(self.err(span, "@fiber.zip expects 2 thunk arguments"));
                }
                let (t1, mut eff) = self.check_expr(&args[0])?;
                let (t2, eff2) = self.check_expr(&args[1])?;
                eff.union(&eff2);
                eff.has_linear_resource = true;
                let (r1, e1) = self.expect_thunk(&t1, args[0].span())?;
                let (r2, e2) = self.expect_thunk(&t2, args[1].span())?;
                eff.union(&e1);
                eff.union(&e2);
                Ok(Some((Ty::Tuple(vec![r1, r2]), eff)))
            }
            ("fiber", "race") => {
                if args.len() != 2 {
                    return Err(self.err(span, "@fiber.race expects 2 thunk arguments"));
                }
                let (t1, mut eff) = self.check_expr(&args[0])?;
                let (t2, eff2) = self.check_expr(&args[1])?;
                eff.union(&eff2);
                eff.has_linear_resource = true;
                let (r1, e1) = self.expect_thunk(&t1, args[0].span())?;
                let (r2, e2) = self.expect_thunk(&t2, args[1].span())?;
                self.unifier.unify(&r1, &r2).map_err(|m| self.err(span, m))?;
                eff.union(&e1);
                eff.union(&e2);
                Ok(Some((self.unifier.resolve(&r1), eff)))
            }
            ("clock", "timeout") => {
                if args.len() != 2 {
                    return Err(self.err(span, "@clock.timeout expects 2 arguments: ms and thunk"));
                }
                let (ms_ty, mut eff) = self.check_expr(&args[0])?;
                self.unifier.unify(&Ty::Int, &ms_ty).map_err(|m| self.err(args[0].span(), m))?;
                let (thunk_ty, teff) = self.check_expr(&args[1])?;
                eff.union(&teff);
                eff.has_linear_resource = true;
                let (ret, thunk_eff) = self.expect_thunk(&thunk_ty, args[1].span())?;
                eff.union(&thunk_eff);
                eff.caps.insert(CapId::Builtin("Clock".to_string()));
                eff.errors.insert(builtin_timeout_error_id());
                Ok(Some((ret, eff)))
            }
            ("scope", "ensuring") | ("scope", "onInterrupt") => {
                if args.len() != 2 {
                    return Err(self.err(span, format!("@scope.{} expects 2 thunk arguments", name)));
                }
                let (body_ty, mut eff) = self.check_expr(&args[0])?;
                let (fin_ty, feff) = self.check_expr(&args[1])?;
                eff.union(&feff);
                eff.has_linear_resource = true;
                let (ret, body_eff) = self.expect_thunk(&body_ty, args[0].span())?;
                let (fin_ret, fin_eff) = self.expect_thunk(&fin_ty, args[1].span())?;
                self.unifier.unify(&Ty::Unit, &fin_ret).map_err(|m| self.err(args[1].span(), m))?;
                eff.union(&body_eff);
                eff.caps.extend(fin_eff.caps);
                Ok(Some((ret, eff)))
            }
            ("schedule", "retry") => {
                if args.len() != 2 {
                    return Err(self.err(span, "Effect.retry / @schedule.retry expects 2 arguments: schedule and thunk"));
                }
                let (sched_ty, mut eff) = self.check_expr(&args[0])?;
                self.unifier.unify(&Ty::Schedule, &sched_ty).map_err(|m| self.err(args[0].span(), m))?;
                let (thunk_ty, teff) = self.check_expr(&args[1])?;
                eff.union(&teff);
                eff.has_linear_resource = true;
                let (ret, thunk_eff) = self.expect_thunk(&thunk_ty, args[1].span())?;
                eff.union(&thunk_eff);
                eff.caps.insert(CapId::Builtin("Clock".to_string()));
                Ok(Some((ret, eff)))
            }
            ("semaphore", "withPermits") => {
                if args.len() != 3 {
                    return Err(self.err(span, "@semaphore.withPermits expects 3 arguments: sem, permits, thunk"));
                }
                let (sem_ty, mut eff) = self.check_expr(&args[0])?;
                self.unifier.unify(&Ty::Semaphore, &sem_ty).map_err(|m| self.err(args[0].span(), m))?;
                let (n_ty, neff) = self.check_expr(&args[1])?;
                eff.union(&neff);
                self.unifier.unify(&Ty::Int, &n_ty).map_err(|m| self.err(args[1].span(), m))?;
                let (thunk_ty, teff) = self.check_expr(&args[2])?;
                eff.union(&teff);
                eff.has_linear_resource = true;
                let (ret, thunk_eff) = self.expect_thunk(&thunk_ty, args[2].span())?;
                eff.union(&thunk_eff);
                Ok(Some((ret, eff)))
            }
            ("fiber", "all") => {
                if args.len() != 1 {
                    return Err(self.err(span, "@fiber.all expects 1 list-of-thunks argument"));
                }
                let (lt, mut eff) = self.check_expr(&args[0])?;
                eff.has_linear_resource = true;
                match self.unifier.resolve(&lt) {
                    Ty::List(elem) => {
                        let (r, e) = self.expect_thunk(&elem, args[0].span())?;
                        eff.union(&e);
                        Ok(Some((Ty::List(Box::new(r)), eff)))
                    }
                    other => Err(self.err(span, format!("@fiber.all expects List of thunks, found `{}`", other))),
                }
            }
            ("fiber", "fork") => {
                if args.len() != 1 {
                    return Err(self.err(span, "@fiber.fork expects 1 thunk argument"));
                }
                let (t1, mut eff) = self.check_expr(&args[0])?;
                eff.has_linear_resource = true;
                let (r1, e1) = self.expect_thunk(&t1, args[0].span())?;
                // Capabilities must be available when forked; errors propagate on join!
                eff.caps.extend(e1.caps.iter().cloned());
                let join_eff = EffectRow {
                    errors: e1.errors,
                    caps: BTreeSet::new(),
                    has_linear_resource: true,
                };
                Ok(Some((Ty::Fiber(Box::new(r1), join_eff), eff)))
            }
            ("fiber", "join") => {
                if args.len() != 1 {
                    return Err(self.err(span, "@fiber.join expects 1 Fiber argument"));
                }
                let (ft, mut eff) = self.check_expr(&args[0])?;
                eff.has_linear_resource = true;
                match self.unifier.resolve(&ft) {
                    Ty::Fiber(inner, join_eff) => {
                        eff.union(&join_eff);
                        Ok(Some((*inner, eff)))
                    }
                    other => Err(self.err(span, format!("@fiber.join expects Fiber, found `{}`", other))),
                }
            }
            ("scope", "acquireRelease") => {
                if args.len() != 3 {
                    return Err(self.err(span, "@scope.acquireRelease expects 3 arguments: acquire, release, use"));
                }
                let (t_acq, mut eff) = self.check_expr(&args[0])?;
                eff.has_linear_resource = true;
                let (res_ty, e_acq) = self.expect_thunk(&t_acq, args[0].span())?;
                eff.union(&e_acq);

                let (t_rel, eff_rel) = self.check_expr(&args[1])?;
                eff.union(&eff_rel);
                match self.unifier.resolve(&t_rel) {
                    Ty::Fn { params, ret, effects } if params.len() == 1 => {
                        self.unifier.unify(&res_ty, &params[0]).map_err(|m| self.err(args[1].span(), m))?;
                        self.unifier.unify(&Ty::Unit, &ret).map_err(|m| self.err(args[1].span(), m))?;
                        eff.caps.extend(effects.caps);
                    }
                    other => return Err(self.err(args[1].span(), format!("release must be a 1-arg function, found `{}`", other))),
                }

                let (t_use, eff_use) = self.check_expr(&args[2])?;
                eff.union(&eff_use);
                match self.unifier.resolve(&t_use) {
                    Ty::Fn { params, ret, effects } if params.len() == 1 => {
                        self.unifier.unify(&res_ty, &params[0]).map_err(|m| self.err(args[2].span(), m))?;
                        eff.union(&effects);
                        Ok(Some((self.unifier.resolve(&ret), eff)))
                    }
                    other => Err(self.err(args[2].span(), format!("use must be a 1-arg function, found `{}`", other))),
                }
            }
            ("list", "map") => {
                if args.len() != 2 {
                    return Err(self.err(span, "@list.map expects 2 arguments"));
                }
                let (ft, mut eff) = self.check_expr(&args[0])?;
                let (lt, leff) = self.check_expr(&args[1])?;
                eff.union(&leff);
                let elem_a = self.unifier.fresh();
                self.unifier.unify(&Ty::List(Box::new(elem_a.clone())), &lt).map_err(|m| self.err(args[1].span(), m))?;
                match self.unifier.resolve(&ft) {
                    Ty::Fn { params, ret, effects } if params.len() == 1 => {
                        self.unifier.unify(&elem_a, &params[0]).map_err(|m| self.err(args[0].span(), m))?;
                        eff.union(&effects);
                        Ok(Some((Ty::List(Box::new(self.unifier.resolve(&ret))), eff)))
                    }
                    other => Err(self.err(args[0].span(), format!("@list.map expects 1-arg fn, found `{}`", other))),
                }
            }
            ("list", "fold") => {
                if args.len() != 3 {
                    return Err(self.err(span, "@list.fold expects 3 arguments: f, init, list"));
                }
                let (ft, mut eff) = self.check_expr(&args[0])?;
                let (init_t, ieff) = self.check_expr(&args[1])?;
                let (lt, leff) = self.check_expr(&args[2])?;
                eff.union(&ieff);
                eff.union(&leff);
                let elem_a = self.unifier.fresh();
                self.unifier.unify(&Ty::List(Box::new(elem_a.clone())), &lt).map_err(|m| self.err(args[2].span(), m))?;
                match self.unifier.resolve(&ft) {
                    Ty::Fn { params, ret, effects } if params.len() == 2 => {
                        self.unifier.unify(&init_t, &params[0]).map_err(|m| self.err(args[0].span(), m))?;
                        self.unifier.unify(&elem_a, &params[1]).map_err(|m| self.err(args[0].span(), m))?;
                        self.unifier.unify(&init_t, &ret).map_err(|m| self.err(args[0].span(), m))?;
                        eff.union(&effects);
                        Ok(Some((self.unifier.resolve(&ret), eff)))
                    }
                    other => Err(self.err(args[0].span(), format!("@list.fold expects 2-arg fn, found `{}`", other))),
                }
            }
            _ => Ok(None),
        }
    }

    fn expect_thunk(&mut self, ty: &Ty, span: Span) -> Result<(Ty, EffectRow), TypeError> {
        match self.unifier.resolve(ty) {
            Ty::Fn { params, ret, effects } if params.len() == 1 => {
                self.unifier.unify(&Ty::Unit, &params[0]).map_err(|m| self.err(span, m))?;
                Ok((self.unifier.resolve(&ret), effects))
            }
            other => Err(self.err(span, format!("expected thunk `Unit -> a`, found `{}`", other))),
        }
    }

    fn lookup_builtin(&mut self, alias: &str, name: &str) -> Option<Ty> {
        let mut io_eff = EffectRow::pure();
        io_eff.caps.insert(CapId::Builtin("Io".to_string()));
        let mut io_err_eff = io_eff.clone();
        io_err_eff.errors.insert(builtin_io_error_id());
        let mut clock_eff = EffectRow::pure();
        clock_eff.caps.insert(CapId::Builtin("Clock".to_string()));
        let mut fs_eff = EffectRow::pure();
        fs_eff.caps.insert(CapId::Builtin("Fs".to_string()));
        let mut fs_io_err_eff = fs_eff.clone();
        fs_io_err_eff.errors.insert(builtin_io_error_id());
        let mut env_eff = EffectRow::pure();
        env_eff.caps.insert(CapId::Builtin("Env".to_string()));
        let mut proc_eff = EffectRow::pure();
        proc_eff.caps.insert(CapId::Builtin("Proc".to_string()));
        proc_eff.errors.insert(builtin_io_error_id());

        match (alias, name) {
            ("io", "println") => Some(Ty::Fn {
                params: vec![Ty::String],
                ret: Box::new(Ty::Unit),
                effects: io_eff,
            }),
            ("io", "print") => Some(Ty::Fn {
                params: vec![Ty::String],
                ret: Box::new(Ty::Unit),
                effects: io_eff,
            }),
            ("io", "eprintln") => Some(Ty::Fn {
                params: vec![Ty::String],
                ret: Box::new(Ty::Unit),
                effects: io_eff,
            }),
            ("io", "readLine") => Some(Ty::Fn {
                params: vec![Ty::Unit],
                ret: Box::new(Ty::String),
                effects: io_err_eff,
            }),
            ("io", "readBytes") => Some(Ty::Fn {
                params: vec![Ty::Int],
                ret: Box::new(Ty::String),
                effects: io_err_eff,
            }),
            ("clock", "sleepMs") => Some(Ty::Fn {
                params: vec![Ty::Int],
                ret: Box::new(Ty::Unit),
                effects: clock_eff,
            }),
            ("clock", "nowMs") => Some(Ty::Fn {
                params: vec![Ty::Unit],
                ret: Box::new(Ty::Int),
                effects: clock_eff,
            }),
            ("fiber", "yieldNow") => Some(Ty::Fn {
                params: vec![Ty::Unit],
                ret: Box::new(Ty::Unit),
                effects: EffectRow::pure(),
            }),
            ("fiber", "workerId") => Some(Ty::Fn {
                params: vec![Ty::Unit],
                ret: Box::new(Ty::Int),
                effects: EffectRow::pure(),
            }),
            ("slab", "fromList") => Some(Ty::Fn {
                params: vec![Ty::List(Box::new(Ty::Int))],
                ret: Box::new(Ty::Slab(Box::new(Ty::Int))),
                effects: EffectRow::pure(),
            }),
            ("slab", "len") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Slab(Box::new(a))],
                    ret: Box::new(Ty::Int),
                    effects: EffectRow::pure(),
                })
            }
            ("slab", "get") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Slab(Box::new(a.clone())), Ty::Int],
                    ret: Box::new(a),
                    effects: EffectRow::pure(),
                })
            }
            ("int", "toString") => Some(Ty::Fn {
                params: vec![Ty::Int],
                ret: Box::new(Ty::String),
                effects: EffectRow::pure(),
            }),
            ("str", "concat") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::String],
                ret: Box::new(Ty::String),
                effects: EffectRow::pure(),
            }),
            ("str", "len") => Some(Ty::Fn {
                params: vec![Ty::String],
                ret: Box::new(Ty::Int),
                effects: EffectRow::pure(),
            }),
            ("str", "byteAt") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::Int],
                ret: Box::new(Ty::Int),
                effects: EffectRow::pure(),
            }),
            ("str", "slice") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::Int, Ty::Int],
                ret: Box::new(Ty::String),
                effects: EffectRow::pure(),
            }),
            ("str", "fromByte") => Some(Ty::Fn {
                params: vec![Ty::Int],
                ret: Box::new(Ty::String),
                effects: EffectRow::pure(),
            }),
            ("str", "parseInt") => Some(Ty::Fn {
                params: vec![Ty::String],
                ret: Box::new(Ty::Int),
                effects: EffectRow::pure(),
            }),
            ("str", "contains") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::String],
                ret: Box::new(Ty::Bool),
                effects: EffectRow::pure(),
            }),
            ("str", "startsWith") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::String],
                ret: Box::new(Ty::Bool),
                effects: EffectRow::pure(),
            }),
            ("str", "endsWith") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::String],
                ret: Box::new(Ty::Bool),
                effects: EffectRow::pure(),
            }),
            ("str", "trim") => Some(Ty::Fn {
                params: vec![Ty::String],
                ret: Box::new(Ty::String),
                effects: EffectRow::pure(),
            }),
            ("str", "split") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::String],
                ret: Box::new(Ty::List(Box::new(Ty::String))),
                effects: EffectRow::pure(),
            }),
            ("buf", "new") => Some(Ty::Fn {
                params: vec![Ty::Unit],
                ret: Box::new(Ty::Buf),
                effects: EffectRow::pure(),
            }),
            ("buf", "pushStr") => Some(Ty::Fn {
                params: vec![Ty::Buf, Ty::String],
                ret: Box::new(Ty::Unit),
                effects: EffectRow::pure(),
            }),
            ("buf", "pushByte") => Some(Ty::Fn {
                params: vec![Ty::Buf, Ty::Int],
                ret: Box::new(Ty::Unit),
                effects: EffectRow::pure(),
            }),
            ("buf", "len") => Some(Ty::Fn {
                params: vec![Ty::Buf],
                ret: Box::new(Ty::Int),
                effects: EffectRow::pure(),
            }),
            ("buf", "toString") => Some(Ty::Fn {
                params: vec![Ty::Buf],
                ret: Box::new(Ty::String),
                effects: EffectRow::pure(),
            }),
            ("vec", "new") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Unit],
                    ret: Box::new(Ty::Vec(Box::new(a))),
                    effects: EffectRow::pure(),
                })
            }
            ("vec", "push") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Vec(Box::new(a.clone())), a],
                    ret: Box::new(Ty::Unit),
                    effects: EffectRow::pure(),
                })
            }
            ("vec", "get") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Vec(Box::new(a.clone())), Ty::Int],
                    ret: Box::new(a),
                    effects: EffectRow::pure(),
                })
            }
            ("vec", "set") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Vec(Box::new(a.clone())), Ty::Int, a],
                    ret: Box::new(Ty::Unit),
                    effects: EffectRow::pure(),
                })
            }
            ("vec", "len") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Vec(Box::new(a))],
                    ret: Box::new(Ty::Int),
                    effects: EffectRow::pure(),
                })
            }
            ("vec", "toList") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Vec(Box::new(a.clone()))],
                    ret: Box::new(Ty::List(Box::new(a))),
                    effects: EffectRow::pure(),
                })
            }
            ("map", "new") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Unit],
                    ret: Box::new(Ty::Map(Box::new(a))),
                    effects: EffectRow::pure(),
                })
            }
            ("map", "set") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Map(Box::new(a.clone())), Ty::String, a],
                    ret: Box::new(Ty::Unit),
                    effects: EffectRow::pure(),
                })
            }
            ("map", "getOr") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Map(Box::new(a.clone())), Ty::String, a.clone()],
                    ret: Box::new(a),
                    effects: EffectRow::pure(),
                })
            }
            ("map", "has") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Map(Box::new(a)), Ty::String],
                    ret: Box::new(Ty::Bool),
                    effects: EffectRow::pure(),
                })
            }
            ("map", "remove") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Map(Box::new(a)), Ty::String],
                    ret: Box::new(Ty::Unit),
                    effects: EffectRow::pure(),
                })
            }
            ("map", "keys") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Map(Box::new(a))],
                    ret: Box::new(Ty::List(Box::new(Ty::String))),
                    effects: EffectRow::pure(),
                })
            }
            ("fs", "readFile") => Some(Ty::Fn {
                params: vec![Ty::String],
                ret: Box::new(Ty::String),
                effects: fs_io_err_eff,
            }),
            ("fs", "writeFile") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::String],
                ret: Box::new(Ty::Unit),
                effects: fs_io_err_eff,
            }),
            ("fs", "writeBuf") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::Buf],
                ret: Box::new(Ty::Unit),
                effects: fs_io_err_eff,
            }),
            ("fs", "listDir") => Some(Ty::Fn {
                params: vec![Ty::String],
                ret: Box::new(Ty::List(Box::new(Ty::String))),
                effects: fs_io_err_eff,
            }),
            ("fs", "isDir") => Some(Ty::Fn {
                params: vec![Ty::String],
                ret: Box::new(Ty::Bool),
                effects: fs_eff,
            }),
            ("fs", "exists") => Some(Ty::Fn {
                params: vec![Ty::String],
                ret: Box::new(Ty::Bool),
                effects: fs_eff,
            }),
            ("fs", "mkdirAll") => Some(Ty::Fn {
                params: vec![Ty::String],
                ret: Box::new(Ty::Unit),
                effects: fs_io_err_eff,
            }),
            ("env", "args") => Some(Ty::Fn {
                params: vec![Ty::Unit],
                ret: Box::new(Ty::List(Box::new(Ty::String))),
                effects: env_eff,
            }),
            ("env", "getOr") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::String],
                ret: Box::new(Ty::String),
                effects: env_eff,
            }),
            ("proc", "run") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::List(Box::new(Ty::String))],
                ret: Box::new(Ty::Int),
                effects: proc_eff,
            }),
            ("proc", "capture") => Some(Ty::Fn {
                params: vec![Ty::String, Ty::List(Box::new(Ty::String))],
                ret: Box::new(Ty::Tuple(vec![Ty::Int, Ty::String, Ty::String])),
                effects: proc_eff,
            }),
            ("list", "len") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::List(Box::new(a))],
                    ret: Box::new(Ty::Int),
                    effects: EffectRow::pure(),
                })
            }
            ("list", "get") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::List(Box::new(a.clone())), Ty::Int],
                    ret: Box::new(a),
                    effects: EffectRow::pure(),
                })
            }
            ("test", "assertEq") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![a.clone(), a],
                    ret: Box::new(Ty::Unit),
                    effects: EffectRow::pure(),
                })
            }
            ("test", "assertTrue") => Some(Ty::Fn {
                params: vec![Ty::Bool],
                ret: Box::new(Ty::Unit),
                effects: EffectRow::pure(),
            }),
            ("rt", "liveAllocations") => Some(Ty::Fn {
                params: vec![Ty::Unit],
                ret: Box::new(Ty::Int),
                effects: EffectRow::pure(),
            }),
            ("ref", "new") => Some(Ty::Fn {
                params: vec![Ty::Int],
                ret: Box::new(Ty::Ref),
                effects: EffectRow::linear(),
            }),
            ("ref", "get") => Some(Ty::Fn {
                params: vec![Ty::Ref],
                ret: Box::new(Ty::Int),
                effects: EffectRow::linear(),
            }),
            ("ref", "set") => Some(Ty::Fn {
                params: vec![Ty::Ref, Ty::Int],
                ret: Box::new(Ty::Unit),
                effects: EffectRow::linear(),
            }),
            ("ref", "inc") => Some(Ty::Fn {
                params: vec![Ty::Ref],
                ret: Box::new(Ty::Int),
                effects: EffectRow::linear(),
            }),
            ("schedule", "recurs") => Some(Ty::Fn {
                params: vec![Ty::Int],
                ret: Box::new(Ty::Schedule),
                effects: EffectRow::pure(),
            }),
            ("schedule", "spaced") => Some(Ty::Fn {
                params: vec![Ty::Int],
                ret: Box::new(Ty::Schedule),
                effects: EffectRow::pure(),
            }),
            ("schedule", "exponential") => Some(Ty::Fn {
                params: vec![Ty::Int],
                ret: Box::new(Ty::Schedule),
                effects: EffectRow::pure(),
            }),
            ("schedule", "maxRetries") => Some(Ty::Fn {
                params: vec![Ty::Int, Ty::Schedule],
                ret: Box::new(Ty::Schedule),
                effects: EffectRow::pure(),
            }),
            ("deferred", "make") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Unit],
                    ret: Box::new(Ty::Deferred(Box::new(a))),
                    effects: EffectRow::linear(),
                })
            }
            ("deferred", "succeed") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Deferred(Box::new(a.clone())), a],
                    ret: Box::new(Ty::Bool),
                    effects: EffectRow::linear(),
                })
            }
            ("deferred", "await") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Deferred(Box::new(a.clone()))],
                    ret: Box::new(a),
                    effects: EffectRow::linear(),
                })
            }
            ("queue", "bounded") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Int],
                    ret: Box::new(Ty::Queue(Box::new(a))),
                    effects: EffectRow::linear(),
                })
            }
            ("queue", "unbounded") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Unit],
                    ret: Box::new(Ty::Queue(Box::new(a))),
                    effects: EffectRow::linear(),
                })
            }
            ("queue", "offer") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Queue(Box::new(a.clone())), a],
                    ret: Box::new(Ty::Unit),
                    effects: EffectRow::linear(),
                })
            }
            ("queue", "take") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Queue(Box::new(a.clone()))],
                    ret: Box::new(a),
                    effects: EffectRow::linear(),
                })
            }
            ("queue", "size") => {
                let a = self.unifier.fresh();
                Some(Ty::Fn {
                    params: vec![Ty::Queue(Box::new(a))],
                    ret: Box::new(Ty::Int),
                    effects: EffectRow::pure(),
                })
            }
            ("semaphore", "make") => Some(Ty::Fn {
                params: vec![Ty::Int],
                ret: Box::new(Ty::Semaphore),
                effects: EffectRow::linear(),
            }),
            _ => None,
        }
    }

    fn bind_pattern(&mut self, pat: &Pattern, ty: &Ty, span: Span) -> Result<(), TypeError> {
        let ty = self.unifier.resolve(ty);
        match pat {
            Pattern::Wildcard(_) => Ok(()),
            Pattern::Var(name, _) => {
                self.locals.insert(name.clone(), ty);
                Ok(())
            }
            Pattern::Int(_, _) => self.unifier.unify(&Ty::Int, &ty).map_err(|m| self.err(span, m)),
            Pattern::Bool(_, _) => self.unifier.unify(&Ty::Bool, &ty).map_err(|m| self.err(span, m)),
            Pattern::String(_, _) => self.unifier.unify(&Ty::String, &ty).map_err(|m| self.err(span, m)),
            Pattern::Unit(_) => self.unifier.unify(&Ty::Unit, &ty).map_err(|m| self.err(span, m)),
            Pattern::Tuple(pats, _) => {
                let elem_tys: Vec<Ty> = pats.iter().map(|_| self.unifier.fresh()).collect();
                self.unifier
                    .unify(&Ty::Tuple(elem_tys.clone()), &ty)
                    .map_err(|m| self.err(span, m))?;
                for (p, et) in pats.iter().zip(elem_tys.iter()) {
                    let resolved = self.unifier.resolve(et);
                    self.bind_pattern(p, &resolved, span)?;
                }
                Ok(())
            }
            Pattern::Ctor { name, args, span: pspan } => {
                let (pid, is_same) = resolve_target_pkg(self.current_pkg, self.imports, name, self.file)?;
                let mut search_pkgs: Vec<(PkgId, bool)> = vec![(pid, is_same)];
                if name.alias.is_none() {
                    for alias in ["option", "result"] {
                        if let Some(&spid) = self.imports.get(alias) {
                            if spid != pid {
                                search_pkgs.push((spid, false));
                            }
                        }
                    }
                }
                for (spid, sp_same) in search_pkgs {
                    let pkg = &self.packages[spid];
                    for adt in pkg.adts.values() {
                        if let Some(v) = adt.variants.iter().find(|v| v.name == name.name) {
                            if !sp_same && adt.vis != Visibility::PubAll {
                                return Err(self.err(
                                    *pspan,
                                    format!(
                                        "cannot pattern-match constructor `{}` of opaque `pub` type `{}` outside its defining package",
                                        v.name, adt.id.name
                                    ),
                                ));
                            }
                            if adt.type_params.is_empty() {
                                self.unifier
                                    .unify(&Ty::Named(adt.id.clone()), &ty)
                                    .map_err(|m| self.err(*pspan, m))?;
                                if v.fields.len() != args.len() {
                                    return Err(self.err(
                                        *pspan,
                                        format!("constructor `{}` expects {} field(s), got {}", v.name, v.fields.len(), args.len()),
                                    ));
                                }
                                for (p, ft) in args.iter().zip(v.fields.iter()) {
                                    self.bind_pattern(p, ft, *pspan)?;
                                }
                            } else {
                                let mut param_map = BTreeMap::new();
                                let type_args: Vec<Ty> = adt
                                    .type_params
                                    .iter()
                                    .map(|tp| {
                                        let fresh = self.unifier.fresh();
                                        param_map.insert(tp.clone(), fresh.clone());
                                        fresh
                                    })
                                    .collect();
                                self.unifier
                                    .unify(&Ty::Applied(adt.id.clone(), type_args), &ty)
                                    .map_err(|m| self.err(*pspan, m))?;
                                if v.fields.len() != args.len() {
                                    return Err(self.err(
                                        *pspan,
                                        format!("constructor `{}` expects {} field(s), got {}", v.name, v.fields.len(), args.len()),
                                    ));
                                }
                                for (p, ft) in args.iter().zip(v.fields.iter()) {
                                    let inst_ft = self.unifier.instantiate_params(ft, &mut param_map);
                                    let resolved_ft = self.unifier.resolve(&inst_ft);
                                    self.bind_pattern(p, &resolved_ft, *pspan)?;
                                }
                            }
                            return Ok(());
                        }
                    }
                }
                Err(self.err(*pspan, format!("unknown constructor `{}`", name.name)))
            }
            Pattern::Record { name, fields, span: pspan } => {
                let (pid, is_same) = resolve_target_pkg(self.current_pkg, self.imports, name, self.file)?;
                let Some(rec) = self.packages[pid].records.get(&name.name) else {
                    return Err(self.err(*pspan, format!("unknown record `{}` in pattern", name.name)));
                };
                if !is_same && rec.vis != Visibility::PubAll {
                    return Err(self.err(
                        *pspan,
                        format!(
                            "cannot destructure opaque `pub` record `{}` outside its defining package",
                            rec.id.name
                        ),
                    ));
                }
                self.unifier
                    .unify(&Ty::Named(rec.id.clone()), &ty)
                    .map_err(|m| self.err(*pspan, m))?;
                for (fname, subpat) in fields {
                    let Some((_, fty)) = rec.fields.iter().find(|(n, _)| n == fname) else {
                        return Err(self.err(*pspan, format!("record `{}` has no field `{}`", rec.id.name, fname)));
                    };
                    match subpat {
                        Some(p) => self.bind_pattern(p, fty, *pspan)?,
                        None => {
                            self.locals.insert(fname.clone(), fty.clone());
                        }
                    }
                }
                Ok(())
            }
        }
    }
}
