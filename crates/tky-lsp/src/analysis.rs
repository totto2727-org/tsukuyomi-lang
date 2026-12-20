use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use tky_pkg::{discover_workspace, PkgError};
use tky_prove::contracts::verify_contracts;
use tky_syntax::ast::{BinOp, Decl, Expr, LayerKind, QualifiedName, Span, UnOp, Visibility};
use tky_syntax::parse_source;
use tky_types::{
    check_workspace, CheckMode, CheckedPackage, CheckedWorkspace, EffectRow, FnInfo, PkgId, Ty,
};

static SHADOW_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone)]
pub struct Diagnostic {
    pub file: PathBuf,
    pub span: Span,
    pub severity: u8, // 1 = Error, 2 = Warning
    pub source: &'static str,
    pub message: String,
}

#[derive(Debug, Clone)]
pub struct DefLocation {
    pub file: PathBuf,
    pub span: Span,
}

#[derive(Debug, Clone)]
struct WorkspaceState {
    checked: CheckedWorkspace,
    /// Per-package declaration locations: pkg_id -> symbol_name -> DefLocation
    decl_locs: BTreeMap<PkgId, BTreeMap<String, DefLocation>>,
    /// Per-package capability op locations: pkg_id -> (cap_name, op_name) -> DefLocation
    cap_op_locs: BTreeMap<PkgId, BTreeMap<(String, String), DefLocation>>,
    /// File path -> pkg_id
    file_to_pkg: BTreeMap<PathBuf, PkgId>,
    /// All known `.tky` files in this workspace
    all_files: BTreeSet<PathBuf>,
}

pub struct WorkspaceAnalyzer {
    overlays: BTreeMap<PathBuf, String>,
    workspaces: BTreeMap<PathBuf, WorkspaceState>,
    published_files: BTreeMap<PathBuf, BTreeSet<PathBuf>>,
}

impl Default for WorkspaceAnalyzer {
    fn default() -> Self {
        Self::new()
    }
}

impl WorkspaceAnalyzer {
    pub fn new() -> Self {
        Self {
            overlays: BTreeMap::new(),
            workspaces: BTreeMap::new(),
            published_files: BTreeMap::new(),
        }
    }

    pub fn set_overlay(&mut self, path: PathBuf, text: String) {
        self.overlays.insert(normalize_path(&path), text);
    }

    pub fn get_text(&self, path: &Path) -> Option<String> {
        let norm = normalize_path(path);
        if let Some(s) = self.overlays.get(&norm) {
            return Some(s.clone());
        }
        fs::read_to_string(&norm).ok()
    }

    pub fn find_workspace_root(file: &Path) -> Option<PathBuf> {
        let norm = normalize_path(file);
        let mut cur = if norm.is_dir() {
            Some(norm.as_path())
        } else {
            norm.parent()
        };
        while let Some(dir) = cur {
            if dir.join("tky.mod").is_file() {
                return Some(dir.to_path_buf());
            }
            cur = dir.parent();
        }
        None
    }

    /// Analyze the workspace enclosing `file` using current in-memory overlays.
    /// Returns a map of `file_path -> Vec<Diagnostic>` covering every file that has
    /// diagnostics or previously had diagnostics (so fixed files receive an empty list).
    pub fn analyze_for_file(&mut self, file: &Path) -> BTreeMap<PathBuf, Vec<Diagnostic>> {
        let norm_file = normalize_path(file);
        let Some(real_root) = Self::find_workspace_root(&norm_file) else {
            let mut out = BTreeMap::new();
            let mut diags = Vec::new();
            if let Some(text) = self.get_text(&norm_file) {
                if let Err(e) = parse_source(&text) {
                    diags.push(Diagnostic {
                        file: norm_file.clone(),
                        span: syntax_error_span(&e),
                        severity: 1,
                        source: "tky-syntax",
                        message: e.to_string(),
                    });
                }
            }
            out.insert(norm_file, diags);
            return out;
        };

        let mut diags_by_file: BTreeMap<PathBuf, Vec<Diagnostic>> = BTreeMap::new();
        let prev_files = self
            .published_files
            .get(&real_root)
            .cloned()
            .unwrap_or_default();
        for f in &prev_files {
            diags_by_file.entry(f.clone()).or_default();
        }
        diags_by_file.entry(norm_file.clone()).or_default();

        let shadow = ShadowWorkspace::create(&real_root, &self.overlays);
        let (check_root, is_shadow) = match &shadow {
            Ok(sw) => (sw.root.clone(), true),
            Err(_) => (real_root.clone(), false),
        };

        let remap = |p: &Path| -> PathBuf {
            if is_shadow {
                if let Ok(rel) = p.strip_prefix(&check_root) {
                    return real_root.join(rel);
                }
            }
            normalize_path(p)
        };

        let graph = match discover_workspace(&check_root) {
            Ok(g) => g,
            Err(err) => {
                let (err_file, line) = match &err {
                    PkgError::Io { path, .. } => (remap(path), 1),
                    PkgError::Parse { path, line, .. } => (remap(path), *line),
                    _ => (real_root.join("tky.mod"), 1),
                };
                diags_by_file.entry(err_file.clone()).or_default().push(Diagnostic {
                    file: err_file,
                    span: Span {
                        line,
                        col: 1,
                        start: 0,
                        end: 1,
                    },
                    severity: 1,
                    source: "tky-pkg",
                    message: err.to_string(),
                });
                self.record_published(&real_root, &diags_by_file);
                return diags_by_file;
            }
        };

        let mut all_files = BTreeSet::new();
        let mut file_to_pkg = BTreeMap::new();
        for (pkg_idx, pkg) in graph.packages.iter().enumerate() {
            for sf in &pkg.source_files {
                let real_sf = remap(sf);
                all_files.insert(real_sf.clone());
                file_to_pkg.insert(real_sf.clone(), pkg_idx);
                diags_by_file.entry(real_sf).or_default();
            }
        }

        // First collect syntax diagnostics per file if any fail to parse, and build AST location index
        let mut decl_locs: BTreeMap<PkgId, BTreeMap<String, DefLocation>> = BTreeMap::new();
        let mut cap_op_locs: BTreeMap<PkgId, BTreeMap<(String, String), DefLocation>> =
            BTreeMap::new();
        for (pkg_idx, pkg) in graph.packages.iter().enumerate() {
            for sf in &pkg.source_files {
                let real_sf = remap(sf);
                if let Ok(src) = fs::read_to_string(sf) {
                    if let Ok(mf) = parse_source(&src) {
                        index_module_decls(
                            pkg_idx,
                            &real_sf,
                            &mf.decls,
                            &mut decl_locs,
                            &mut cap_op_locs,
                        );
                    }
                }
            }
        }

        match check_workspace(&graph, CheckMode::Normal) {
            Ok(mut checked) => {
                remap_checked_workspace(&mut checked, &remap);
                let contracts = verify_contracts(&checked);
                for c in contracts {
                    if !c.passed() {
                        let real_f = remap(&c.file);
                        diags_by_file.entry(real_f.clone()).or_default().push(Diagnostic {
                            file: real_f,
                            span: c.span,
                            severity: 1,
                            source: "tky-prove",
                            message: format!(
                                "contract `{}` ({}) failed: {}",
                                c.fn_name, c.kind, c.outcome
                            ),
                        });
                    }
                }
                self.workspaces.insert(
                    real_root.clone(),
                    WorkspaceState {
                        checked,
                        decl_locs,
                        cap_op_locs,
                        file_to_pkg,
                        all_files,
                    },
                );
            }
            Err(type_err) => {
                let real_f = remap(&type_err.file);
                diags_by_file.entry(real_f.clone()).or_default().push(Diagnostic {
                    file: real_f,
                    span: type_err.span,
                    severity: 1,
                    source: "tky-types",
                    message: type_err.message,
                });
                // Still update decl_locs / file_to_pkg if we already have a cached checked workspace
                if let Some(ws_state) = self.workspaces.get_mut(&real_root) {
                    if !decl_locs.is_empty() {
                        ws_state.decl_locs = decl_locs;
                        ws_state.cap_op_locs = cap_op_locs;
                    }
                    ws_state.file_to_pkg = file_to_pkg;
                    ws_state.all_files = all_files;
                }
            }
        }

        self.record_published(&real_root, &diags_by_file);
        diags_by_file
    }

    fn record_published(
        &mut self,
        root: &Path,
        diags: &BTreeMap<PathBuf, Vec<Diagnostic>>,
    ) {
        let entry = self.published_files.entry(root.to_path_buf()).or_default();
        for f in diags.keys() {
            entry.insert(f.clone());
        }
    }

    fn ensure_workspace(&mut self, file: &Path) -> Option<PathBuf> {
        let root = Self::find_workspace_root(file)?;
        if !self.workspaces.contains_key(&root) {
            let _ = self.analyze_for_file(file);
        }
        Some(root)
    }

    pub fn hover_at(&mut self, file: &Path, line0: u32, col0: u32) -> Option<String> {
        let norm_file = normalize_path(file);
        let root = self.ensure_workspace(&norm_file)?;
        let text = self.get_text(&norm_file)?;
        let sym = extract_symbol_at(&text, line0 as usize, col0 as usize)?;
        let ws_state = self.workspaces.get(&root)?;
        let cur_pkg_id = *ws_state.file_to_pkg.get(&norm_file)?;
        let cur_pkg = &ws_state.checked.packages[cur_pkg_id];

        let target_pkg_id = match &sym.alias {
            Some(alias) => *cur_pkg.imports.get(alias)?,
            None => cur_pkg_id,
        };
        let target_pkg = &ws_state.checked.packages[target_pkg_id];

        if let Some(op_name) = &sym.member {
            if let Some(cap) = target_pkg.capabilities.get(&sym.name) {
                for (oname, oty) in &cap.ops {
                    if oname == op_name {
                        let vis_str = format_vis(cap.vis);
                        let ms = if cap.is_multishot { "multishot " } else { "" };
                        return Some(format!(
                            "```tsukuyomi\n{} {}capability {}::{}\n{} : {}\n```",
                            vis_str,
                            ms,
                            cap.id.name,
                            oname,
                            oname,
                            format_ty(oty)
                        ));
                    }
                }
            }
        }

        if let Some(finfo) = target_pkg.functions.get(&sym.name) {
            return Some(format_fn_hover(&ws_state.checked, finfo));
        }
        if let Some(refi) = target_pkg.refinements.get(&sym.name) {
            let vis = format_vis(refi.vis);
            let base = format_ty(&refi.base_ty);
            let pred = format_expr(&refi.predicate);
            return Some(format!(
                "```tsukuyomi\n{} type {} = {} where {}\n```",
                vis, refi.id.name, base, pred
            ));
        }
        if let Some(rec) = target_pkg.records.get(&sym.name) {
            let vis = format_vis(rec.vis);
            let fields: Vec<String> = rec
                .fields
                .iter()
                .map(|(n, t)| format!("  {} : {}", n, format_ty(t)))
                .collect();
            let note = if rec.vis == Visibility::Pub {
                "\n\n*(opaque `pub` record: fields/constructor private to defining package)*"
            } else {
                ""
            };
            return Some(format!(
                "```tsukuyomi\n{} record {} {{\n{}\n}}\n```{}",
                vis,
                rec.id.name,
                fields.join(",\n"),
                note
            ));
        }
        if let Some(adt) = target_pkg.adts.get(&sym.name) {
            let vis = format_vis(adt.vis);
            let vars: Vec<String> = adt
                .variants
                .iter()
                .map(|v| {
                    if v.fields.is_empty() {
                        v.name.clone()
                    } else {
                        let fs: Vec<String> = v
                            .fields
                            .iter()
                            .map(format_ty)
                            .collect();
                        format!("{} {}", v.name, fs.join(" "))
                    }
                })
                .collect();
            return Some(format!(
                "```tsukuyomi\n{} type {} = {}\n```",
                vis,
                adt.id.name,
                vars.join(" | ")
            ));
        }
        // Check ADT variants
        for adt in target_pkg.adts.values() {
            for v in &adt.variants {
                if v.name == sym.name {
                    let vis = format_vis(adt.vis);
                    let sig = if v.fields.is_empty() {
                        adt.id.name.clone()
                    } else {
                        let fs: Vec<String> = v
                            .fields
                            .iter()
                            .map(format_ty)
                            .collect();
                        format!("{} -> {}", fs.join(" -> "), adt.id.name)
                    };
                    return Some(format!(
                        "```tsukuyomi\n{} variant {} : {}\n```",
                        vis, v.name, sig
                    ));
                }
            }
        }
        if let Some(err) = target_pkg.errors.get(&sym.name) {
            let vis = format_vis(err.vis);
            let fields: Vec<String> = err
                .fields
                .iter()
                .map(|(n, t)| format!("{} : {}", n, format_ty(t)))
                .collect();
            return Some(format!(
                "```tsukuyomi\n{} error {} {{ {} }}\n```",
                vis,
                err.id.name,
                fields.join(", ")
            ));
        }
        if let Some(cap) = target_pkg.capabilities.get(&sym.name) {
            let vis = format_vis(cap.vis);
            let ms = if cap.is_multishot { "multishot " } else { "" };
            let ops: Vec<String> = cap
                .ops
                .iter()
                .map(|(n, t)| format!("  {} : {}", n, format_ty(t)))
                .collect();
            return Some(format!(
                "```tsukuyomi\n{} {}capability {} {{\n{}\n}}\n```",
                vis,
                ms,
                cap.id.name,
                ops.join("\n")
            ));
        }
        if let Some(layer) = target_pkg.layers.get(&sym.name) {
            let vis = format_vis(layer.vis);
            let kind_kw = match layer.kind {
                LayerKind::Pure { .. } => "layer",
                LayerKind::Effect { .. } => "effect layer",
                LayerKind::Scoped { .. } => "scoped layer",
            };
            let errs = if layer.errors.is_empty() {
                String::new()
            } else {
                let es: Vec<String> = layer.errors.iter().map(|e| e.name.clone()).collect();
                format!(" ! [{}]", es.join(" | "))
            };
            let reqs = if layer.requires.is_empty() {
                String::new()
            } else {
                let rs: Vec<String> = layer.requires.iter().map(|c| c.to_string()).collect();
                format!(" with {{ {} }}", rs.join(", "))
            };
            return Some(format!(
                "```tsukuyomi\n{} {} {} : {}{}{}\n```",
                vis, kind_kw, layer.id.name, layer.provides, errs, reqs
            ));
        }
        if let Some(ff) = target_pkg.foreign_fns.get(&sym.name) {
            let vis = format_vis(ff.vis);
            let params: Vec<String> = ff
                .params
                .iter()
                .map(format_ty)
                .collect();
            let lhs = if params.is_empty() {
                "Unit".to_string()
            } else {
                params.join(" -> ")
            };
            return Some(format!(
                "```tsukuyomi\n{} foreign \"{}\" fn {} : {} -> {} ! Never\n```",
                vis,
                ff.symbol,
                ff.id.name,
                lhs,
                format_ty(&ff.ret)
            ));
        }
        if let Some(flow) = target_pkg.flows.get(&sym.name) {
            let vis = format_vis(flow.vis);
            return Some(format!(
                "```tsukuyomi\n{} flow {} over {} (init {}, {} steps, {} invariants)\n```",
                vis,
                flow.id.name,
                flow.adt_id.name,
                flow.init,
                flow.steps.len(),
                flow.invariants.len()
            ));
        }

        None
    }

    pub fn definition_at(&mut self, file: &Path, line0: u32, col0: u32) -> Option<DefLocation> {
        let norm_file = normalize_path(file);
        let root = self.ensure_workspace(&norm_file)?;
        let text = self.get_text(&norm_file)?;
        let sym = extract_symbol_at(&text, line0 as usize, col0 as usize)?;
        let ws_state = self.workspaces.get(&root)?;
        let cur_pkg_id = *ws_state.file_to_pkg.get(&norm_file)?;
        let cur_pkg = &ws_state.checked.packages[cur_pkg_id];

        let target_pkg_id = match &sym.alias {
            Some(alias) => *cur_pkg.imports.get(alias)?,
            None => cur_pkg_id,
        };

        if let Some(op_name) = &sym.member {
            if let Some(loc) = ws_state
                .cap_op_locs
                .get(&target_pkg_id)
                .and_then(|m| m.get(&(sym.name.clone(), op_name.clone())))
            {
                return Some(loc.clone());
            }
        }

        if let Some(loc) = ws_state
            .decl_locs
            .get(&target_pkg_id)
            .and_then(|m| m.get(&sym.name))
        {
            return Some(loc.clone());
        }

        let target_pkg = &ws_state.checked.packages[target_pkg_id];
        lookup_checked_pkg_def(target_pkg, &sym.name)
    }
}

fn lookup_checked_pkg_def(pkg: &CheckedPackage, name: &str) -> Option<DefLocation> {
    if let Some(f) = pkg.functions.get(name) {
        return Some(DefLocation {
            file: f.file.clone(),
            span: f.span,
        });
    }
    if let Some(r) = pkg.refinements.get(name) {
        return Some(DefLocation {
            file: r.file.clone(),
            span: r.span,
        });
    }
    if let Some(ff) = pkg.foreign_fns.get(name) {
        return Some(DefLocation {
            file: ff.file.clone(),
            span: ff.span,
        });
    }
    if let Some(fl) = pkg.flows.get(name) {
        return Some(DefLocation {
            file: fl.file.clone(),
            span: fl.span,
        });
    }
    None
}

fn index_module_decls(
    pkg_id: PkgId,
    file: &Path,
    decls: &[Decl],
    decl_locs: &mut BTreeMap<PkgId, BTreeMap<String, DefLocation>>,
    cap_op_locs: &mut BTreeMap<PkgId, BTreeMap<(String, String), DefLocation>>,
) {
    let map = decl_locs.entry(pkg_id).or_default();
    let op_map = cap_op_locs.entry(pkg_id).or_default();
    for d in decls {
        match d {
            Decl::TypeAdt(a) => {
                map.insert(
                    a.name.clone(),
                    DefLocation {
                        file: file.to_path_buf(),
                        span: a.span,
                    },
                );
                for v in &a.variants {
                    map.insert(
                        v.name.clone(),
                        DefLocation {
                            file: file.to_path_buf(),
                            span: v.span,
                        },
                    );
                }
            }
            Decl::TypeRefinement(r) => {
                map.insert(
                    r.name.clone(),
                    DefLocation {
                        file: file.to_path_buf(),
                        span: r.span,
                    },
                );
            }
            Decl::Record(r) => {
                map.insert(
                    r.name.clone(),
                    DefLocation {
                        file: file.to_path_buf(),
                        span: r.span,
                    },
                );
            }
            Decl::Error(e) => {
                map.insert(
                    e.name.clone(),
                    DefLocation {
                        file: file.to_path_buf(),
                        span: e.span,
                    },
                );
            }
            Decl::Capability(c) => {
                map.insert(
                    c.name.clone(),
                    DefLocation {
                        file: file.to_path_buf(),
                        span: c.span,
                    },
                );
                for op in &c.ops {
                    op_map.insert(
                        (c.name.clone(), op.name.clone()),
                        DefLocation {
                            file: file.to_path_buf(),
                            span: op.span,
                        },
                    );
                }
            }
            Decl::Layer(l) => {
                map.insert(
                    l.name.clone(),
                    DefLocation {
                        file: file.to_path_buf(),
                        span: l.span,
                    },
                );
            }
            Decl::Flow(fl) => {
                map.insert(
                    fl.name.clone(),
                    DefLocation {
                        file: file.to_path_buf(),
                        span: fl.span,
                    },
                );
            }
            Decl::ForeignFn(ff) => {
                map.insert(
                    ff.name.clone(),
                    DefLocation {
                        file: file.to_path_buf(),
                        span: ff.span,
                    },
                );
            }
            Decl::FnDef(f) => {
                map.insert(
                    f.name.clone(),
                    DefLocation {
                        file: file.to_path_buf(),
                        span: f.span,
                    },
                );
            }
            Decl::FnSig(s) => {
                map.entry(s.name.clone()).or_insert(DefLocation {
                    file: file.to_path_buf(),
                    span: s.span,
                });
            }
            Decl::Test(_) => {}
        }
    }
}

fn remap_checked_workspace<F: Fn(&Path) -> PathBuf>(ws: &mut CheckedWorkspace, remap: &F) {
    for pkg in &mut ws.packages {
        pkg.dir = remap(&pkg.dir);
        for f in pkg.functions.values_mut() {
            f.file = remap(&f.file);
        }
        for r in pkg.refinements.values_mut() {
            r.file = remap(&r.file);
        }
        for ff in pkg.foreign_fns.values_mut() {
            ff.file = remap(&ff.file);
        }
        for fl in pkg.flows.values_mut() {
            fl.file = remap(&fl.file);
        }
    }
}

struct ShadowWorkspace {
    root: PathBuf,
}

impl ShadowWorkspace {
    fn create(real_root: &Path, overlays: &BTreeMap<PathBuf, String>) -> Result<Self, String> {
        let id = SHADOW_COUNTER.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!(
            "tky_lsp_shadow_{}_{}",
            std::process::id(),
            id
        ));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).map_err(|e| e.to_string())?;
        copy_workspace_sources(real_root, real_root, &root, overlays)?;
        // Also materialize any overlay file under `real_root` that may not exist on disk yet
        for (path, content) in overlays {
            if let Ok(rel) = path.strip_prefix(real_root) {
                let dst = root.join(rel);
                if let Some(parent) = dst.parent() {
                    fs::create_dir_all(parent).map_err(|e| e.to_string())?;
                }
                fs::write(&dst, content).map_err(|e| e.to_string())?;
            }
        }
        Ok(Self { root })
    }
}

impl Drop for ShadowWorkspace {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn copy_workspace_sources(
    real_root: &Path,
    cur: &Path,
    shadow_root: &Path,
    overlays: &BTreeMap<PathBuf, String>,
) -> Result<(), String> {
    let entries = fs::read_dir(cur).map_err(|e| e.to_string())?;
    for entry in entries {
        let entry = entry.map_err(|e| e.to_string())?;
        let path = entry.path();
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if path.is_dir() {
            if name_str.starts_with('.') || name_str == "_build" || name_str == "target" || name_str == "node_modules" {
                continue;
            }
            copy_workspace_sources(real_root, &path, shadow_root, overlays)?;
        } else if name_str == "tky.mod" || name_str == "tky.pkg" || name_str.ends_with(".tky") {
            let rel = path.strip_prefix(real_root).map_err(|e| e.to_string())?;
            let dst = shadow_root.join(rel);
            if let Some(parent) = dst.parent() {
                fs::create_dir_all(parent).map_err(|e| e.to_string())?;
            }
            let norm = normalize_path(&path);
            if let Some(content) = overlays.get(&norm) {
                fs::write(&dst, content).map_err(|e| e.to_string())?;
            } else {
                fs::copy(&path, &dst).map_err(|e| e.to_string())?;
            }
        }
    }
    Ok(())
}

fn normalize_path(p: &Path) -> PathBuf {
    fs::canonicalize(p).unwrap_or_else(|_| {
        if let (Some(parent), Some(fname)) = (p.parent(), p.file_name()) {
            if let Ok(canon_parent) = fs::canonicalize(parent) {
                return canon_parent.join(fname);
            }
        }
        p.to_path_buf()
    })
}

fn syntax_error_span(e: &tky_syntax::SyntaxError) -> Span {
    match e {
        tky_syntax::SyntaxError::Lex(le) => le.span,
        tky_syntax::SyntaxError::Parse(pe) => pe.span,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ExtractedSymbol {
    alias: Option<String>,
    name: String,
    member: Option<String>,
}

fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn extract_symbol_at(src: &str, line0: usize, col0: usize) -> Option<ExtractedSymbol> {
    let line = src.lines().nth(line0)?;
    let bytes = line.as_bytes();
    if bytes.is_empty() {
        return None;
    }
    let mut pos = col0.min(bytes.len().saturating_sub(1));
    if !is_ident_byte(bytes[pos]) && pos > 0 && is_ident_byte(bytes[pos - 1]) {
        pos -= 1;
    }
    if !is_ident_byte(bytes[pos]) && bytes[pos] != b'@' {
        return None;
    }

    // Expand across qualified chain: `@alias.Name` or `@alias.Cap.op` or `Cap.op` or `Name`
    let mut start = pos;
    while start > 0 && (is_ident_byte(bytes[start - 1]) || bytes[start - 1] == b'.' || bytes[start - 1] == b'@') {
        start -= 1;
    }
    let mut end = pos + 1;
    while end < bytes.len() && (is_ident_byte(bytes[end]) || bytes[end] == b'.') {
        end += 1;
    }

    let token = &line[start..end];
    if let Some(rest) = token.strip_prefix('@') {
        let mut parts = rest.split('.');
        let alias = parts.next()?.to_string();
        let name = parts.next()?.to_string();
        let member = parts.next().map(|s| s.to_string());
        if alias.is_empty() || name.is_empty() {
            return None;
        }
        Some(ExtractedSymbol {
            alias: Some(alias),
            name,
            member,
        })
    } else if let Some((lhs, rhs)) = token.split_once('.') {
        // Distinguish `Cap.op` (uppercase LHS) from `record.field` (lowercase LHS)
        if lhs.chars().next().is_some_and(|c| c.is_ascii_uppercase()) && !rhs.is_empty() {
            Some(ExtractedSymbol {
                alias: None,
                name: lhs.to_string(),
                member: Some(rhs.to_string()),
            })
        } else {
            // Cursor may be on `lhs` or `rhs`
            let dot_idx = start + lhs.len();
            if pos < dot_idx && !lhs.is_empty() {
                Some(ExtractedSymbol {
                    alias: None,
                    name: lhs.to_string(),
                    member: None,
                })
            } else if !rhs.is_empty() {
                Some(ExtractedSymbol {
                    alias: None,
                    name: rhs.to_string(),
                    member: None,
                })
            } else {
                None
            }
        }
    } else if !token.is_empty() {
        Some(ExtractedSymbol {
            alias: None,
            name: token.to_string(),
            member: None,
        })
    } else {
        None
    }
}

fn format_vis(vis: Visibility) -> &'static str {
    match vis {
        Visibility::Private => "private",
        Visibility::Pub => "pub",
        Visibility::PubAll => "pub(all)",
    }
}

fn format_ty(ty: &Ty) -> String {
    match ty {
        Ty::Int => "Int".to_string(),
        Ty::Bool => "Bool".to_string(),
        Ty::String => "String".to_string(),
        Ty::Unit => "Unit".to_string(),
        Ty::Never => "Never".to_string(),
        Ty::Ref => "Ref".to_string(),
        Ty::Buf => "Buf".to_string(),
        Ty::Schedule => "Schedule".to_string(),
        Ty::Semaphore => "Semaphore".to_string(),
        Ty::Var(id) => format!("?t{}", id),
        Ty::Param(name) => name.clone(),
        Ty::Tuple(ts) => {
            let parts: Vec<String> = ts.iter().map(format_ty).collect();
            format!("({})", parts.join(", "))
        }
        Ty::List(t) => format!("List {}", format_ty(t)),
        Ty::Vec(t) => format!("Vec {}", format_ty(t)),
        Ty::Map(t) => format!("Map {}", format_ty(t)),
        Ty::Slab(t) => format!("Slab {}", format_ty(t)),
        Ty::Deferred(t) => format!("Deferred {}", format_ty(t)),
        Ty::Queue(t) => format!("Queue {}", format_ty(t)),
        Ty::Fiber(t, eff) => format!("Fiber ({}) {}", format_ty(t), format_effects(eff)),
        Ty::Named(d) | Ty::Refined(d, _) | Ty::Error(d) => d.name.clone(),
        Ty::Applied(d, args) => {
            let parts: Vec<String> = args.iter().map(format_ty).collect();
            format!("{} {}", d.name, parts.join(" "))
        }
        Ty::OpTable(ops) => {
            let names: Vec<String> = ops.keys().cloned().collect();
            format!("{{ {} }}", names.join(", "))
        }
        Ty::Layer { provides, errors, requires } => {
            let p: Vec<String> = provides.iter().map(|c| c.to_string()).collect();
            let err_str = if errors.is_empty() {
                String::new()
            } else {
                let es: Vec<String> = errors.iter().map(|e| e.name.clone()).collect();
                format!(" ! [{}]", es.join(" | "))
            };
            if requires.is_empty() {
                format!("Layer {{{}}}{}", p.join(", "), err_str)
            } else {
                let r: Vec<String> = requires.iter().map(|c| c.to_string()).collect();
                format!("Layer {{{}}}{} with {{{}}}", p.join(", "), err_str, r.join(", "))
            }
        }
        Ty::Fn { params, ret, effects } => {
            let ps = if params.is_empty() {
                "Unit".to_string()
            } else {
                params
                    .iter()
                    .map(format_ty)
                    .collect::<Vec<_>>()
                    .join(" -> ")
            };
            format!("({} -> {} {})", ps, format_ty(ret), format_effects(effects))
        }
    }
}

fn format_effects(eff: &EffectRow) -> String {
    let err_part = if eff.errors.is_empty() {
        "! Never".to_string()
    } else {
        let es: Vec<String> = eff.errors.iter().map(|e| e.name.clone()).collect();
        format!("! [{}]", es.join(" | "))
    };
    if eff.caps.is_empty() {
        err_part
    } else {
        let cs: Vec<String> = eff.caps.iter().map(|c| c.to_string()).collect();
        format!("{} with {{ {} }}", err_part, cs.join(", "))
    }
}

fn format_fn_hover(ws: &CheckedWorkspace, finfo: &FnInfo) -> String {
    let vis = format_vis(finfo.vis);
    let params_sig = if finfo.params.is_empty() {
        "Unit".to_string()
    } else {
        finfo
            .params
            .iter()
            .map(|(_, t)| format_ty(t))
            .collect::<Vec<_>>()
            .join(" -> ")
    };
    let ret_sig = format_ty(&finfo.ret);
    let eff_sig = format_effects(&finfo.effects);

    let mut md = format!(
        "```tsukuyomi\n{} fn {} : {} -> {} {}\n```",
        vis, finfo.id.name, params_sig, ret_sig, eff_sig
    );

    if !finfo.requires.is_empty() || !finfo.ensures.is_empty() {
        md.push_str("\n\n**Contracts:**");
        for req in &finfo.requires {
            md.push_str(&format!("\n- `requires {}`", format_expr(req)));
        }
        for ens in &finfo.ensures {
            md.push_str(&format!("\n- `ensures {}`", format_expr(ens)));
        }
    }

    // Collect any `where` refinements referenced in parameter or return types
    let mut seen_refs = BTreeSet::new();
    let mut ref_lines = Vec::new();
    for (_, ty) in &finfo.params {
        collect_refinement_docs(ws, ty, &mut seen_refs, &mut ref_lines);
    }
    collect_refinement_docs(ws, &finfo.ret, &mut seen_refs, &mut ref_lines);
    if !ref_lines.is_empty() {
        md.push_str("\n\n**Refinements:**");
        for line in ref_lines {
            md.push_str(&format!("\n- `{}`", line));
        }
    }

    md
}

fn collect_refinement_docs(
    ws: &CheckedWorkspace,
    ty: &Ty,
    seen: &mut BTreeSet<(PkgId, String)>,
    out: &mut Vec<String>,
) {
    match ty {
        Ty::Refined(def_id, base) => {
            if seen.insert((def_id.pkg, def_id.name.clone())) {
                if let Some(pkg) = ws.packages.get(def_id.pkg) {
                    if let Some(refi) = pkg.refinements.get(&def_id.name) {
                        out.push(format!(
                            "type {} = {} where {}",
                            refi.id.name,
                            format_ty(base),
                            format_expr(&refi.predicate)
                        ));
                    }
                }
            }
        }
        Ty::Tuple(ts) => {
            for t in ts {
                collect_refinement_docs(ws, t, seen, out);
            }
        }
        Ty::List(t) | Ty::Vec(t) | Ty::Map(t) | Ty::Slab(t) | Ty::Fiber(t, _) => {
            collect_refinement_docs(ws, t, seen, out);
        }
        Ty::Fn { params, ret, .. } => {
            for p in params {
                collect_refinement_docs(ws, p, seen, out);
            }
            collect_refinement_docs(ws, ret, seen, out);
        }
        _ => {}
    }
}

fn format_qname(q: &QualifiedName) -> String {
    match &q.alias {
        Some(a) => format!("@{}.{}", a, q.name),
        None => q.name.clone(),
    }
}

fn format_expr(expr: &Expr) -> String {
    match expr {
        Expr::Int(n, _) => n.to_string(),
        Expr::Bool(b, _) => b.to_string(),
        Expr::String(s, _) => format!("{:?}", s),
        Expr::Unit(_) => "()".to_string(),
        Expr::Var(q) => format_qname(q),
        Expr::CapOp { cap, op, .. } => format!("{}.{}", format_qname(cap), op),
        Expr::FieldAccess { target, field, .. } => format!("{}.{}", format_expr(target), field),
        Expr::Unary { op, expr, .. } => {
            let op_s = match op {
                UnOp::Neg => "-",
                UnOp::Not => "not ",
            };
            format!("{}{}", op_s, format_expr(expr))
        }
        Expr::Binary { op, lhs, rhs, .. } => {
            let op_s = match op {
                BinOp::Add => "+",
                BinOp::Sub => "-",
                BinOp::Mul => "*",
                BinOp::Div => "/",
                BinOp::Mod => "%",
                BinOp::Eq => "==",
                BinOp::Neq => "!=",
                BinOp::Lt => "<",
                BinOp::Le => "<=",
                BinOp::Gt => ">",
                BinOp::Ge => ">=",
                BinOp::And => "and",
                BinOp::Or => "or",
                BinOp::Concat => "++",
            };
            format!("{} {} {}", format_expr(lhs), op_s, format_expr(rhs))
        }
        Expr::Lambda { params, body, .. } => {
            let ps: Vec<String> = params.iter().map(|p| p.name.clone()).collect();
            format!("\\{} -> {}", ps.join(" "), format_expr(body))
        }
        Expr::App { callee, args, .. } => {
            let mut parts = vec![format_expr(callee)];
            for a in args {
                parts.push(format_expr(a));
            }
            parts.join(" ")
        }
        Expr::If { cond, then_branch, else_branch, .. } => format!(
            "if {} then {} else {}",
            format_expr(cond),
            format_expr(then_branch),
            format_expr(else_branch)
        ),
        Expr::Tuple(es, _) => {
            let ps: Vec<String> = es.iter().map(format_expr).collect();
            format!("({})", ps.join(", "))
        }
        Expr::List(es, _) => {
            let ps: Vec<String> = es.iter().map(format_expr).collect();
            format!("[{}]", ps.join(", "))
        }
        Expr::RecordLit { name, fields, .. } => {
            let fs: Vec<String> = fields
                .iter()
                .map(|(k, v)| format!("{} = {}", k, format_expr(v)))
                .collect();
            format!("{} {{ {} }}", format_qname(name), fs.join(", "))
        }
        Expr::Raise { expr, .. } => format!("raise {}", format_expr(expr)),
        Expr::Catch { .. }
        | Expr::Match { .. }
        | Expr::Block(_, _)
        | Expr::Provide { .. }
        | Expr::ProvideMerge { .. }
        | Expr::OpTable { .. }
        | Expr::Handle { .. } => "<expr>".to_string(),
    }
}

#[cfg(test)]
mod unit_tests {
    use super::*;

    #[test]
    fn extracts_qualified_and_local_symbols() {
        let line = "  let amt = @dom.makeAmount 5";
        let sym = extract_symbol_at(line, 0, 18).unwrap();
        assert_eq!(sym.alias.as_deref(), Some("dom"));
        assert_eq!(sym.name, "makeAmount");
        assert_eq!(sym.member, None);

        let line2 = "  let _ = AuditLog.record \"ok\"";
        let sym2 = extract_symbol_at(line2, 0, 20).unwrap();
        assert_eq!(sym2.alias, None);
        assert_eq!(sym2.name, "AuditLog");
        assert_eq!(sym2.member.as_deref(), Some("record"));
    }
}
