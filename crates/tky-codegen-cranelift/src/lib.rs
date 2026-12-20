mod lower;
mod obj_emit;

use crate::lower::ProgramCompiler;
use crate::obj_emit::NativeObjectEmitter;
use cranelift_codegen::settings::{self, Configurable};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use target_lexicon::Triple;
use tky_mir::{sanitize_ident, MirProgram};
use tky_runtime::{runtime_include_dir, runtime_lib_path};

#[derive(Debug, Clone)]
pub struct CraneliftBuildOutput {
    pub object_path: PathBuf,
    pub binary_path: PathBuf,
    pub object_size_bytes: usize,
}

/// Lower `MirProgram` directly to native host machine code via Cranelift and emit a `.o`
/// object file (zero C compiler invoked for `.tky` sources).
pub fn emit_object(program: &MirProgram, object_path: &Path) -> Result<usize, String> {
    if !program.ts_foreign_decls.is_empty() {
        return Err(
            "cranelift backend does not directly emit embedded Ibex foreign ts tables; use `--backend c` for `foreign ts` modules"
                .to_string(),
        );
    }
    let mut flag_builder = settings::builder();
    flag_builder
        .set("opt_level", "speed")
        .map_err(|e| format!("failed to set opt_level: {}", e))?;
    flag_builder
        .set("is_pic", "true")
        .map_err(|e| format!("failed to set is_pic: {}", e))?;

    let isa_builder = cranelift_native::builder()
        .map_err(|msg| format!("host architecture unsupported by Cranelift: {}", msg))?;
    let isa = isa_builder
        .finish(settings::Flags::new(flag_builder))
        .map_err(|e| format!("failed to build host TargetIsa: {}", e))?;

    let triple = Triple::host();
    let mut obj = NativeObjectEmitter::new(&triple)?;
    {
        let mut compiler = ProgramCompiler::new(&isa, &mut obj);
        compiler.compile_program(program)?;
    }

    let bytes = obj.finish()?;
    if let Some(parent) = object_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create {}: {}", parent.display(), e))?;
    }
    fs::write(object_path, &bytes)
        .map_err(|e| format!("failed to write object {}: {}", object_path.display(), e))?;
    Ok(bytes.len())
}

/// Emit `_build/cranelift/<module>.o` directly via Cranelift + `object::write::Object`,
/// then link with `libtky_rt.a` using `/usr/bin/clang` solely as the system linker.
pub fn emit_and_link(
    program: &MirProgram,
    build_dir: &Path,
    bin_name: &str,
) -> Result<CraneliftBuildOutput, String> {
    let cl_dir = build_dir.join("cranelift");
    fs::create_dir_all(&cl_dir)
        .map_err(|e| format!("failed to create {}: {}", cl_dir.display(), e))?;

    let mod_stem = sanitize_ident(&program.module_name);
    let object_path = cl_dir.join(format!("{}.o", mod_stem));
    let binary_path = build_dir.join(bin_name);

    let object_size_bytes = emit_object(program, &object_path)?;

    if !program.entry_fn.is_empty() {
        let inc_dir = runtime_include_dir();
        let rt_lib = runtime_lib_path();

        let mut extra_objs = Vec::new();
        for (i, csrc) in program.c_sources.iter().enumerate() {
            let c_obj = cl_dir.join(format!("csrc_{}.o", i));
            let st = Command::new("/usr/bin/clang")
                .args(["-std=c11", "-O2", "-c"])
                .arg(format!("-I{}", inc_dir.display()))
                .arg(csrc)
                .arg("-o")
                .arg(&c_obj)
                .output()
                .map_err(|e| format!("failed to compile c_source {}: {}", csrc.display(), e))?;
            if !st.status.success() {
                return Err(format!(
                    "clang failed on c_source {}:\n{}",
                    csrc.display(),
                    String::from_utf8_lossy(&st.stderr)
                ));
            }
            extra_objs.push(c_obj);
        }

        let mut link = Command::new("/usr/bin/clang");
        link.arg(&object_path);
        for obj in &extra_objs {
            link.arg(obj);
        }
        for nlib in &program.native_libs {
            link.arg(nlib);
        }
        link.arg(&rt_lib)
            .arg("-lpthread")
            .arg("-o")
            .arg(&binary_path);

        let output = link
            .output()
            .map_err(|e| format!("failed to invoke /usr/bin/clang linker: {}", e))?;
        if !output.status.success() {
            return Err(format!(
                "linker failed for {}:\n{}",
                object_path.display(),
                String::from_utf8_lossy(&output.stderr)
            ));
        }
    }

    Ok(CraneliftBuildOutput {
        object_path,
        binary_path,
        object_size_bytes,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;
    use tky_mir::{lower_workspace, LowerMode};
    use tky_pkg::discover_workspace;
    use tky_types::{check_workspace, CheckMode};

    fn repo_root() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .expect("crates dir")
            .parent()
            .expect("repo root")
            .to_path_buf()
    }

    #[test]
    fn cranelift_compiles_and_runs_parallel_demo_1_and_4_workers_and_benchmarks_vs_c11() {
        let demo_dir = repo_root().join("examples/parallel_demo");
        let graph = discover_workspace(&demo_dir).expect("discover parallel_demo");
        let checked = check_workspace(&graph, CheckMode::Normal).expect("typecheck parallel_demo");
        let mir = lower_workspace(&checked, LowerMode::Main).expect("lower parallel_demo");

        let tmp_base = std::env::temp_dir().join(format!(
            "tky_cranelift_bench_{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp_base);
        let cl_build_dir = tmp_base.join("cl_build");
        let c_build_dir = tmp_base.join("c_build");

        let t_cl_obj_start = Instant::now();
        let cl_obj_only = cl_build_dir.join("bench_only.o");
        let obj_bytes = emit_object(&mir, &cl_obj_only).expect("emit_object");
        let cl_codegen_ms = t_cl_obj_start.elapsed().as_secs_f64() * 1000.0;

        let t_cl_full_start = Instant::now();
        let cl_out = emit_and_link(&mir, &cl_build_dir, "parallel_demo_cl")
            .expect("cranelift emit_and_link");
        let cl_total_ms = t_cl_full_start.elapsed().as_secs_f64() * 1000.0;

        let t_c_start = Instant::now();
        let c_out = tky_codegen_c::emit_and_compile(&mir, &c_build_dir, "parallel_demo_c")
            .expect("c11 emit_and_compile");
        let c_total_ms = t_c_start.elapsed().as_secs_f64() * 1000.0;

        assert!(cl_out.object_path.is_file());
        assert!(cl_out.binary_path.is_file());
        assert!(c_out.binary_path.is_file());
        assert!(obj_bytes > 0);

        eprintln!(
            "[BENCH parallel_demo] Cranelift codegen(.o)={:.2}ms ({} bytes), Cranelift+link={:.2}ms, C11+clang={:.2}ms",
            cl_codegen_ms, obj_bytes, cl_total_ms, c_total_ms
        );

        // Run under TKY_WORKERS=1
        let run1 = Command::new(&cl_out.binary_path)
            .env("TKY_WORKERS", "1")
            .output()
            .expect("run TKY_WORKERS=1");
        let out1 = String::from_utf8_lossy(&run1.stdout);
        let err1 = String::from_utf8_lossy(&run1.stderr);
        assert!(
            run1.status.success(),
            "TKY_WORKERS=1 failed (code={:?}):\nstdout:\n{}\nstderr:\n{}",
            run1.status.code(),
            out1,
            err1
        );
        assert!(
            out1.contains("interleaved_ticks_before_A_done=20"),
            "expected auto-yield 20 ticks:\n{}",
            out1
        );
        assert!(out1.contains("released=1"), "expected Scope release:\n{}", out1);
        assert!(!err1.contains("PERCEUS RC LEAK"), "unexpected RC leak:\n{}", err1);

        // Run under TKY_WORKERS=4
        let run4 = Command::new(&cl_out.binary_path)
            .env("TKY_WORKERS", "4")
            .output()
            .expect("run TKY_WORKERS=4");
        let out4 = String::from_utf8_lossy(&run4.stdout);
        let err4 = String::from_utf8_lossy(&run4.stderr);
        assert!(
            run4.status.success(),
            "TKY_WORKERS=4 failed (code={:?}):\nstdout:\n{}\nstderr:\n{}",
            run4.status.code(),
            out4,
            err4
        );
        assert!(
            out4.contains("interleaved_ticks_before_A_done=20"),
            "expected auto-yield 20 ticks:\n{}",
            out4
        );
        assert!(out4.contains("released=1"), "expected Scope release:\n{}", out4);
        assert!(!err4.contains("PERCEUS RC LEAK"), "unexpected RC leak:\n{}", err4);

        let _ = fs::remove_dir_all(&tmp_base);
    }
}
