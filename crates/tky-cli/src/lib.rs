use std::path::{Path, PathBuf};
use std::process::Command;
use tky_codegen_c::{emit_and_compile, emit_and_compile_with_options, BuildOutput};
use tky_codegen_cranelift::{emit_and_link, CraneliftBuildOutput};
use tky_codegen_wasm::{emit_wasm, WasmBuildOutput};
use tky_lsp::LspServer;
use tky_mir::{lower_workspace, sanitize_ident, LowerMode};
use tky_pkg::discover_workspace;
use tky_prove::{prove_workspace, ProofReport};
use tky_types::{check_workspace, CheckMode};

pub fn find_node_bin() -> PathBuf {
    if let Ok(env_node) = std::env::var("TKY_NODE") {
        let p = PathBuf::from(env_node);
        if p.is_file() {
            return p;
        }
    }
    let preferred = PathBuf::from("/Users/totto2727/.local/share/vite-plus/bin/node");
    if preferred.is_file() {
        return preferred;
    }
    PathBuf::from("node")
}

pub fn cmd_check(dir: &Path) -> Result<(), String> {
    let graph = discover_workspace(dir).map_err(|e| e.to_string())?;
    check_workspace(&graph, CheckMode::Normal).map_err(|e| e.to_string())?;
    Ok(())
}

pub fn cmd_prove(dir: &Path) -> Result<ProofReport, String> {
    let graph = discover_workspace(dir).map_err(|e| e.to_string())?;
    let checked = check_workspace(&graph, CheckMode::Normal).map_err(|e| e.to_string())?;
    let build_dir = dir.join("_build");
    let report = prove_workspace(&checked, &build_dir)?;
    if !report.all_passed() {
        return Err(format!("verification failed:\n{}", report.format_summary()));
    }
    Ok(report)
}

pub fn cmd_build(dir: &Path) -> Result<BuildOutput, String> {
    cmd_build_with_options(dir, false)
}

pub fn cmd_build_with_options(dir: &Path, emit_header: bool) -> Result<BuildOutput, String> {
    let graph = discover_workspace(dir).map_err(|e| e.to_string())?;
    let checked = check_workspace(&graph, CheckMode::Normal).map_err(|e| e.to_string())?;
    let has_main = checked
        .packages
        .iter()
        .any(|p| p.is_main && p.functions.contains_key("main"));
    let mode = if has_main {
        if emit_header {
            LowerMode::MainAndExports
        } else {
            LowerMode::Main
        }
    } else {
        LowerMode::Library
    };
    let mir = lower_workspace(&checked, mode)?;
    let build_dir = dir.join("_build");
    let bin_name = sanitize_ident(graph.module.name.rsplit('/').next().unwrap_or(&graph.module.name));
    emit_and_compile_with_options(&mir, &build_dir, &bin_name, emit_header)
}

pub fn cmd_build_cranelift(dir: &Path) -> Result<CraneliftBuildOutput, String> {
    let graph = discover_workspace(dir).map_err(|e| e.to_string())?;
    let checked = check_workspace(&graph, CheckMode::Normal).map_err(|e| e.to_string())?;
    let has_main = checked
        .packages
        .iter()
        .any(|p| p.is_main && p.functions.contains_key("main"));
    let mode = if has_main {
        LowerMode::Main
    } else {
        LowerMode::Library
    };
    let mir = lower_workspace(&checked, mode)?;
    let build_dir = dir.join("_build");
    let bin_name = sanitize_ident(graph.module.name.rsplit('/').next().unwrap_or(&graph.module.name));
    emit_and_link(&mir, &build_dir, &bin_name)
}

pub fn cmd_build_wasm(dir: &Path) -> Result<WasmBuildOutput, String> {
    let graph = discover_workspace(dir).map_err(|e| e.to_string())?;
    let checked = check_workspace(&graph, CheckMode::Normal).map_err(|e| e.to_string())?;
    let mir = lower_workspace(&checked, LowerMode::MainAndExports)?;
    let build_dir = dir.join("_build");
    emit_wasm(&mir, Some(&checked), &build_dir)
}

pub fn cmd_run(dir: &Path, args: &[String]) -> Result<i32, String> {
    let out = cmd_build(dir)?;
    let status = Command::new(&out.binary_path)
        .args(args)
        .status()
        .map_err(|e| format!("failed to run {}: {}", out.binary_path.display(), e))?;
    Ok(status.code().unwrap_or(1))
}

pub fn cmd_run_cranelift(dir: &Path, args: &[String]) -> Result<i32, String> {
    let out = cmd_build_cranelift(dir)?;
    let status = Command::new(&out.binary_path)
        .args(args)
        .status()
        .map_err(|e| format!("failed to run {}: {}", out.binary_path.display(), e))?;
    Ok(status.code().unwrap_or(1))
}

pub fn cmd_lsp() -> Result<(), String> {
    LspServer::run_stdio()
}

pub fn cmd_run_wasm(dir: &Path, args: &[String]) -> Result<i32, String> {
    let out = cmd_build_wasm(dir)?;
    let node = find_node_bin();
    let mut cmd = Command::new(&node);
    cmd.arg(&out.mjs_path).args(args);
    if let Some(repo_node_modules) = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .and_then(|p| p.parent())
        .map(|p| p.join("node_modules"))
        .filter(|p| p.is_dir())
    {
        let node_path = match std::env::var("NODE_PATH") {
            Ok(existing) if !existing.is_empty() => {
                format!("{}:{}", existing, repo_node_modules.display())
            }
            _ => repo_node_modules.display().to_string(),
        };
        cmd.env("NODE_PATH", node_path);
    }
    let status = cmd
        .status()
        .map_err(|e| format!("failed to run {} {}: {}", node.display(), out.mjs_path.display(), e))?;
    Ok(status.code().unwrap_or(1))
}

pub fn cmd_test(dir: &Path) -> Result<i32, String> {
    let graph = discover_workspace(dir).map_err(|e| e.to_string())?;
    let checked = check_workspace(&graph, CheckMode::Test).map_err(|e| e.to_string())?;
    if checked.tests.is_empty() {
        println!("No tests found in {}", dir.display());
        return Ok(0);
    }
    let mir = lower_workspace(&checked, LowerMode::Test)?;
    let build_dir = dir.join("_build");
    let out = emit_and_compile(&mir, &build_dir, "tky_test_runner")?;
    let status = Command::new(&out.binary_path)
        .status()
        .map_err(|e| format!("failed to execute test runner: {}", e))?;
    Ok(status.code().unwrap_or(1))
}

pub fn resolve_dir(arg: Option<&str>) -> PathBuf {
    match arg {
        Some(s) => PathBuf::from(s),
        None => std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")),
    }
}
