use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModManifest {
    pub name: String,
    pub version: String,
    pub root_dir: PathBuf,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PkgImport {
    pub path: String,
    pub alias: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PkgManifest {
    pub is_main: bool,
    pub imports: Vec<PkgImport>,
    pub c_sources: Vec<String>,
    pub native_libs: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Package {
    pub path: String,
    pub dir: PathBuf,
    pub is_std: bool,
    pub manifest: PkgManifest,
    pub source_files: Vec<PathBuf>,
    pub wbtest_files: Vec<PathBuf>,
    pub bbtest_files: Vec<PathBuf>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkspaceGraph {
    pub module: ModManifest,
    /// Packages in topological order (dependencies before dependents).
    pub packages: Vec<Package>,
    /// Index from package path to index in `packages`.
    pub by_path: BTreeMap<String, usize>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PkgError {
    Io { path: PathBuf, message: String },
    Parse { path: PathBuf, line: usize, message: String },
    MissingImport { from_pkg: String, target_pkg: String },
    DuplicateAlias { pkg: String, alias: String },
    ImportCycle { cycle: Vec<String> },
    NoPackages { root: PathBuf },
}

impl fmt::Display for PkgError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            PkgError::Io { path, message } => write!(f, "I/O error at {}: {}", path.display(), message),
            PkgError::Parse { path, line, message } => {
                write!(f, "manifest parse error at {}:{}: {}", path.display(), line, message)
            }
            PkgError::MissingImport { from_pkg, target_pkg } => {
                write!(f, "package `{}` imports unknown package `{}`", from_pkg, target_pkg)
            }
            PkgError::DuplicateAlias { pkg, alias } => {
                write!(f, "package `{}` has duplicate import alias `@{}`", pkg, alias)
            }
            PkgError::ImportCycle { cycle } => {
                write!(f, "package dependency cycle detected: {}", cycle.join(" -> "))
            }
            PkgError::NoPackages { root } => {
                write!(f, "no tky.pkg packages found under {}", root.display())
            }
        }
    }
}

impl std::error::Error for PkgError {}

fn parse_quoted(s: &str) -> Option<&str> {
    let trimmed = s.trim();
    if trimmed.len() >= 2 && trimmed.starts_with('"') && trimmed.ends_with('"') {
        Some(&trimmed[1..trimmed.len() - 1])
    } else {
        None
    }
}

pub fn parse_mod_manifest(path: &Path, content: &str) -> Result<ModManifest, PkgError> {
    let mut name: Option<String> = None;
    let mut version: Option<String> = None;

    for (idx, raw_line) in content.lines().enumerate() {
        let line_no = idx + 1;
        let line = raw_line.split("--").next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if let Some(rest) = line.strip_prefix("module") {
            let val = parse_quoted(rest).ok_or_else(|| PkgError::Parse {
                path: path.to_path_buf(),
                line: line_no,
                message: "expected quoted string after `module`".to_string(),
            })?;
            name = Some(val.to_string());
        } else if let Some(rest) = line.strip_prefix("version") {
            let val = parse_quoted(rest).ok_or_else(|| PkgError::Parse {
                path: path.to_path_buf(),
                line: line_no,
                message: "expected quoted string after `version`".to_string(),
            })?;
            version = Some(val.to_string());
        } else {
            return Err(PkgError::Parse {
                path: path.to_path_buf(),
                line: line_no,
                message: format!("unexpected directive `{}` in tky.mod", line),
            });
        }
    }

    let name = name.ok_or_else(|| PkgError::Parse {
        path: path.to_path_buf(),
        line: 1,
        message: "missing `module \"...\"` in tky.mod".to_string(),
    })?;
    let version = version.unwrap_or_else(|| "0.1.0".to_string());
    let root_dir = path.parent().unwrap_or_else(|| Path::new(".")).to_path_buf();

    Ok(ModManifest { name, version, root_dir })
}

pub fn parse_pkg_manifest(path: &Path, content: &str) -> Result<PkgManifest, PkgError> {
    let mut is_main = false;
    let mut imports = Vec::new();
    let mut c_sources = Vec::new();
    let mut native_libs = Vec::new();
    let mut in_import_block = false;
    let mut in_list_block: Option<&str> = None;

    for (idx, raw_line) in content.lines().enumerate() {
        let line_no = idx + 1;
        let line = raw_line.split("--").next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if let Some(kind) = in_list_block {
            if line == "]" {
                in_list_block = None;
                continue;
            }
            let entry = line.trim_end_matches(',').trim();
            let p = parse_quoted(entry).ok_or_else(|| PkgError::Parse {
                path: path.to_path_buf(),
                line: line_no,
                message: format!("expected quoted path in `{}` list, found `{}`", kind, entry),
            })?;
            match kind {
                "c_sources" => c_sources.push(p.to_string()),
                _ => native_libs.push(p.to_string()),
            }
            continue;
        }
        if in_import_block {
            if line == "}" {
                in_import_block = false;
                continue;
            }
            let entry = line.trim_end_matches(',').trim();
            let (pkg_str, alias) = if let Some((lhs, rhs)) = entry.split_once(" as ") {
                let p = parse_quoted(lhs).ok_or_else(|| PkgError::Parse {
                    path: path.to_path_buf(),
                    line: line_no,
                    message: "expected quoted package path before `as`".to_string(),
                })?;
                let a = rhs.trim().strip_prefix('@').ok_or_else(|| PkgError::Parse {
                    path: path.to_path_buf(),
                    line: line_no,
                    message: "import alias must start with `@`".to_string(),
                })?;
                if a.is_empty() {
                    return Err(PkgError::Parse {
                        path: path.to_path_buf(),
                        line: line_no,
                        message: "empty import alias".to_string(),
                    });
                }
                (p.to_string(), a.to_string())
            } else {
                let p = parse_quoted(entry).ok_or_else(|| PkgError::Parse {
                    path: path.to_path_buf(),
                    line: line_no,
                    message: format!("expected quoted import path, found `{}`", entry),
                })?;
                let default_alias = p.rsplit('/').next().unwrap_or(p).to_string();
                (p.to_string(), default_alias)
            };
            imports.push(PkgImport { path: pkg_str, alias });
            continue;
        }

        if let Some(rest) = line.strip_prefix("is_main") {
            match rest.trim() {
                "true" => is_main = true,
                "false" => is_main = false,
                other => {
                    return Err(PkgError::Parse {
                        path: path.to_path_buf(),
                        line: line_no,
                        message: format!("expected `true` or `false` for is_main, got `{}`", other),
                    });
                }
            }
        } else if line.starts_with("import") {
            let rest = line.strip_prefix("import").unwrap().trim();
            if rest == "{" {
                in_import_block = true;
            } else if rest == "{}" {
                in_import_block = false;
            } else {
                return Err(PkgError::Parse {
                    path: path.to_path_buf(),
                    line: line_no,
                    message: "expected `{` after `import`".to_string(),
                });
            }
        } else if let Some((kind, rest)) = line
            .strip_prefix("c_sources")
            .map(|r| ("c_sources", r))
            .or_else(|| line.strip_prefix("native_libs").map(|r| ("native_libs", r)))
            .or_else(|| line.strip_prefix("static_libs").map(|r| ("native_libs", r)))
            .or_else(|| line.strip_prefix("rust_libs").map(|r| ("native_libs", r)))
        {
            let rest = rest.trim();
            if rest == "[" {
                in_list_block = Some(kind);
            } else if rest.starts_with('[') && rest.ends_with(']') {
                let inner = rest[1..rest.len() - 1].trim();
                if !inner.is_empty() {
                    for part in inner.split(',') {
                        let p = parse_quoted(part.trim()).ok_or_else(|| PkgError::Parse {
                            path: path.to_path_buf(),
                            line: line_no,
                            message: format!("expected quoted path in `{}`, found `{}`", kind, part.trim()),
                        })?;
                        match kind {
                            "c_sources" => c_sources.push(p.to_string()),
                            _ => native_libs.push(p.to_string()),
                        }
                    }
                }
            } else {
                return Err(PkgError::Parse {
                    path: path.to_path_buf(),
                    line: line_no,
                    message: format!("expected `[...]` after `{}`", kind),
                });
            }
        } else {
            return Err(PkgError::Parse {
                path: path.to_path_buf(),
                line: line_no,
                message: format!("unexpected line `{}` in tky.pkg", line),
            });
        }
    }

    if in_import_block {
        return Err(PkgError::Parse {
            path: path.to_path_buf(),
            line: content.lines().count().max(1),
            message: "unclosed `import {` block in tky.pkg".to_string(),
        });
    }
    if let Some(kind) = in_list_block {
        return Err(PkgError::Parse {
            path: path.to_path_buf(),
            line: content.lines().count().max(1),
            message: format!("unclosed `{} [` list in tky.pkg", kind),
        });
    }

    Ok(PkgManifest {
        is_main,
        imports,
        c_sources,
        native_libs,
    })
}

fn collect_pkg_dirs(current: &Path, out: &mut Vec<PathBuf>) -> Result<(), PkgError> {
    if current.join("tky.pkg").is_file() {
        out.push(current.to_path_buf());
    }
    let entries = fs::read_dir(current).map_err(|e| PkgError::Io {
        path: current.to_path_buf(),
        message: e.to_string(),
    })?;
    let mut subdirs = Vec::new();
    for entry in entries {
        let entry = entry.map_err(|e| PkgError::Io {
            path: current.to_path_buf(),
            message: e.to_string(),
        })?;
        let p = entry.path();
        if p.is_dir() {
            let name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
            if name.starts_with('.')
                || name == "target"
                || name == "_build"
                || name == "node_modules"
                || name == "std"
                || name == "crates"
                || name == "specs"
                || name == "scripts"
                || p.join("tky.mod").is_file()
            {
                continue;
            }
            subdirs.push(p);
        }
    }
    subdirs.sort();
    for dir in subdirs {
        collect_pkg_dirs(&dir, out)?;
    }
    Ok(())
}

fn find_std_dir(root_dir: &Path) -> Option<PathBuf> {
    if let Ok(env_dir) = std::env::var("TKY_STD_DIR") {
        let p = PathBuf::from(env_dir);
        if p.join("option").join("tky.pkg").is_file() {
            return Some(p);
        }
    }
    let mut cur = Some(root_dir);
    while let Some(dir) = cur {
        let candidate = dir.join("std");
        if candidate.join("option").join("tky.pkg").is_file() {
            return Some(candidate);
        }
        cur = dir.parent();
    }
    let manifest_std = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("std");
    if manifest_std.join("option").join("tky.pkg").is_file() {
        return Some(manifest_std);
    }
    None
}

fn load_package_dir(
    dir: PathBuf,
    pkg_path: String,
    is_std: bool,
) -> Result<Package, PkgError> {
    let manifest_path = dir.join("tky.pkg");
    let manifest_src = fs::read_to_string(&manifest_path).map_err(|e| PkgError::Io {
        path: manifest_path.clone(),
        message: e.to_string(),
    })?;
    let manifest = parse_pkg_manifest(&manifest_path, &manifest_src)?;

    let mut seen_aliases = BTreeSet::new();
    for imp in &manifest.imports {
        if !seen_aliases.insert(imp.alias.clone()) {
            return Err(PkgError::DuplicateAlias {
                pkg: pkg_path,
                alias: imp.alias.clone(),
            });
        }
    }

    let mut source_files = Vec::new();
    let mut wbtest_files = Vec::new();
    let mut bbtest_files = Vec::new();

    let entries = fs::read_dir(&dir).map_err(|e| PkgError::Io {
        path: dir.clone(),
        message: e.to_string(),
    })?;
    for entry in entries {
        let entry = entry.map_err(|e| PkgError::Io {
            path: dir.clone(),
            message: e.to_string(),
        })?;
        let p = entry.path();
        if p.is_file() {
            if let Some(fname) = p.file_name().and_then(|s| s.to_str()) {
                if fname.ends_with("_wbtest.tky") {
                    wbtest_files.push(p);
                } else if fname.ends_with("_test.tky") {
                    bbtest_files.push(p);
                } else if fname.ends_with(".tky") {
                    source_files.push(p);
                }
            }
        }
    }
    source_files.sort();
    wbtest_files.sort();
    bbtest_files.sort();

    Ok(Package {
        path: pkg_path,
        dir,
        is_std,
        manifest,
        source_files,
        wbtest_files,
        bbtest_files,
    })
}

pub fn discover_workspace(root_dir: &Path) -> Result<WorkspaceGraph, PkgError> {
    let mod_path = root_dir.join("tky.mod");
    let mod_content = fs::read_to_string(&mod_path).map_err(|e| PkgError::Io {
        path: mod_path.clone(),
        message: e.to_string(),
    })?;
    let module = parse_mod_manifest(&mod_path, &mod_content)?;

    let mut pkg_dirs = Vec::new();
    collect_pkg_dirs(root_dir, &mut pkg_dirs)?;
    if pkg_dirs.is_empty() {
        return Err(PkgError::NoPackages { root: root_dir.to_path_buf() });
    }

    let mut raw_pkgs: BTreeMap<String, Package> = BTreeMap::new();

    // Auto-discover bundled std/ packages (std/option, std/result, std/core, ...)
    if let Some(std_dir) = find_std_dir(root_dir) {
        let mut std_pkg_dirs = Vec::new();
        collect_pkg_dirs(&std_dir, &mut std_pkg_dirs)?;
        for sdir in std_pkg_dirs {
            let rel = sdir.strip_prefix(&std_dir).unwrap_or(Path::new(""));
            if rel.as_os_str().is_empty() {
                continue;
            }
            let rel_str = rel
                .components()
                .map(|c| c.as_os_str().to_string_lossy().into_owned())
                .collect::<Vec<_>>()
                .join("/");
            let pkg_path = format!("std/{}", rel_str);
            let pkg = load_package_dir(sdir, pkg_path.clone(), true)?;
            raw_pkgs.insert(pkg_path, pkg);
        }
    }

    for dir in pkg_dirs {
        let rel = dir.strip_prefix(root_dir).unwrap_or(Path::new(""));
        let pkg_path = if rel.as_os_str().is_empty() {
            module.name.clone()
        } else {
            let rel_str = rel
                .components()
                .map(|c| c.as_os_str().to_string_lossy().into_owned())
                .collect::<Vec<_>>()
                .join("/");
            format!("{}/{}", module.name, rel_str)
        };
        let pkg = load_package_dir(dir, pkg_path.clone(), false)?;
        raw_pkgs.insert(pkg_path, pkg);
    }

    // Verify all imports exist and build adjacency / indegree for topological sort.
    let mut indegree: BTreeMap<String, usize> = BTreeMap::new();
    let mut dependents: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for path in raw_pkgs.keys() {
        indegree.insert(path.clone(), 0);
        dependents.insert(path.clone(), Vec::new());
    }

    for (pkg_path, pkg) in &raw_pkgs {
        for imp in &pkg.manifest.imports {
            if !raw_pkgs.contains_key(&imp.path) {
                return Err(PkgError::MissingImport {
                    from_pkg: pkg_path.clone(),
                    target_pkg: imp.path.clone(),
                });
            }
            *indegree.get_mut(pkg_path).unwrap() += 1;
            dependents.get_mut(&imp.path).unwrap().push(pkg_path.clone());
        }
    }

    let mut queue: VecDeque<String> = indegree
        .iter()
        .filter_map(|(k, &deg)| {
            if deg == 0 && raw_pkgs[k].is_std {
                Some(k.clone())
            } else {
                None
            }
        })
        .collect();
    for (k, &deg) in &indegree {
        if deg == 0 && !raw_pkgs[k].is_std {
            queue.push_back(k.clone());
        }
    }

    let mut sorted_paths = Vec::with_capacity(raw_pkgs.len());
    while let Some(node) = queue.pop_front() {
        sorted_paths.push(node.clone());
        if let Some(deps) = dependents.get(&node) {
            for dep in deps {
                let d = indegree.get_mut(dep).unwrap();
                *d -= 1;
                if *d == 0 {
                    queue.push_back(dep.clone());
                }
            }
        }
    }

    if sorted_paths.len() != raw_pkgs.len() {
        // Find an explicit cycle for error reporting
        let cycle = find_cycle(&raw_pkgs);
        return Err(PkgError::ImportCycle { cycle });
    }

    let mut packages = Vec::with_capacity(sorted_paths.len());
    let mut by_path = BTreeMap::new();
    for (idx, p) in sorted_paths.into_iter().enumerate() {
        let pkg = raw_pkgs.remove(&p).unwrap();
        by_path.insert(pkg.path.clone(), idx);
        packages.push(pkg);
    }

    Ok(WorkspaceGraph {
        module,
        packages,
        by_path,
    })
}

fn find_cycle(pkgs: &BTreeMap<String, Package>) -> Vec<String> {
    let mut state: BTreeMap<String, u8> = BTreeMap::new(); // 0=unvisited, 1=visiting, 2=done
    let mut stack = Vec::new();

    fn dfs(
        node: &str,
        pkgs: &BTreeMap<String, Package>,
        state: &mut BTreeMap<String, u8>,
        stack: &mut Vec<String>,
    ) -> Option<Vec<String>> {
        state.insert(node.to_string(), 1);
        stack.push(node.to_string());
        if let Some(pkg) = pkgs.get(node) {
            for imp in &pkg.manifest.imports {
                let s = *state.get(&imp.path).unwrap_or(&0);
                if s == 1 {
                    let pos = stack.iter().position(|x| x == &imp.path).unwrap_or(0);
                    let mut cyc = stack[pos..].to_vec();
                    cyc.push(imp.path.clone());
                    return Some(cyc);
                } else if s == 0 {
                    if let Some(cyc) = dfs(&imp.path, pkgs, state, stack) {
                        return Some(cyc);
                    }
                }
            }
        }
        stack.pop();
        state.insert(node.to_string(), 2);
        None
    }

    for k in pkgs.keys() {
        if *state.get(k).unwrap_or(&0) == 0 {
            if let Some(cyc) = dfs(k, pkgs, &mut state, &mut stack) {
                return cyc;
            }
        }
    }
    vec!["<unknown cycle>".to_string()]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_mod_and_pkg_manifests() {
        let mod_src = r#"
module "totto2727/parallel_demo"
version "0.1.0"
"#;
        let m = parse_mod_manifest(Path::new("tky.mod"), mod_src).unwrap();
        assert_eq!(m.name, "totto2727/parallel_demo");
        assert_eq!(m.version, "0.1.0");

        let pkg_src = r#"
is_main true
import {
  "totto2727/parallel_demo/domain" as @dom
  "totto2727/parallel_demo/worker"
}
"#;
        let p = parse_pkg_manifest(Path::new("tky.pkg"), pkg_src).unwrap();
        assert!(p.is_main);
        assert_eq!(p.imports.len(), 2);
        assert_eq!(p.imports[0].alias, "dom");
        assert_eq!(p.imports[1].alias, "worker");
    }

    #[test]
    fn detects_import_cycles() {
        let tmp = std::env::temp_dir().join(format!("tky_pkg_cycle_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("a")).unwrap();
        fs::create_dir_all(tmp.join("b")).unwrap();
        fs::write(tmp.join("tky.mod"), "module \"demo\"\nversion \"0.1.0\"\n").unwrap();
        fs::write(tmp.join("a/tky.pkg"), "import {\n  \"demo/b\"\n}\n").unwrap();
        fs::write(tmp.join("b/tky.pkg"), "import {\n  \"demo/a\"\n}\n").unwrap();

        let err = discover_workspace(&tmp).unwrap_err();
        let _ = fs::remove_dir_all(&tmp);
        match err {
            PkgError::ImportCycle { cycle } => {
                assert!(cycle.len() >= 3);
            }
            other => panic!("expected ImportCycle, got {:?}", other),
        }
    }
}
