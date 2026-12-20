//! Zero-LLVM Direct WebAssembly Backend (`tky-codegen-wasm`) for Tsukuyomi (`tky`).

pub mod compile;
pub mod js_wrapper;
pub mod runtime;
pub mod runtime_stdlib;
pub mod wasm_enc;

use std::fs;
use std::path::{Path, PathBuf};
use tky_mir::{sanitize_ident, MirProgram};
use tky_types::CheckedWorkspace;

#[derive(Debug, Clone)]
pub struct WasmBuildOutput {
    pub wasm_path: PathBuf,
    pub mjs_path: PathBuf,
    pub dts_path: PathBuf,
    pub wasm_size_bytes: usize,
}

/// Compile `MirProgram` directly to `.wasm` + V8 JSPI `.mjs` + `.d.ts` in `<build_dir>/wasm/`.
pub fn emit_wasm(
    program: &MirProgram,
    ws: Option<&CheckedWorkspace>,
    build_dir: &Path,
) -> Result<WasmBuildOutput, String> {
    if !program.foreign_decls.is_empty() || !program.ts_foreign_decls.is_empty() {
        return Err(
            "direct wasm backend does not link native foreign C/Rust/TS declarations; use native target instead"
                .to_string(),
        );
    }

    let wasm_dir = build_dir.join("wasm");
    fs::create_dir_all(&wasm_dir)
        .map_err(|e| format!("failed to create {}: {}", wasm_dir.display(), e))?;

    let mod_stem = sanitize_ident(
        program
            .module_name
            .rsplit('/')
            .next()
            .unwrap_or(&program.module_name),
    );
    let wasm_filename = format!("{}.wasm", mod_stem);
    let wasm_path = wasm_dir.join(&wasm_filename);
    let mjs_path = wasm_dir.join(format!("{}.mjs", mod_stem));
    let dts_path = wasm_dir.join(format!("{}.d.ts", mod_stem));

    let compiled = compile::compile_mir_to_wasm(program);
    let wasm_size_bytes = compiled.wasm_bytes.len();

    fs::write(&wasm_path, &compiled.wasm_bytes)
        .map_err(|e| format!("failed to write {}: {}", wasm_path.display(), e))?;

    let (mjs, dts) = js_wrapper::generate_js_and_dts(program, ws, &wasm_filename);
    fs::write(&mjs_path, mjs)
        .map_err(|e| format!("failed to write {}: {}", mjs_path.display(), e))?;
    fs::write(&dts_path, dts)
        .map_err(|e| format!("failed to write {}: {}", dts_path.display(), e))?;

    Ok(WasmBuildOutput {
        wasm_path,
        mjs_path,
        dts_path,
        wasm_size_bytes,
    })
}
