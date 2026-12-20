use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;
use std::time::Instant;
use tky_cli::{cmd_build, cmd_build_wasm, find_node_bin};
use tky_runtime::{runtime_include_dir, runtime_lib_path};

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .to_path_buf()
}

fn cargo_bin() -> String {
    std::env::var("CARGO").unwrap_or_else(|_| "/Users/totto2727/.cargo/bin/cargo".to_string())
}

fn ensure_rust_staticlib(manifest_path: &Path, expected_lib: &Path) {
    if expected_lib.is_file() {
        return;
    }
    let st = Command::new(cargo_bin())
        .args(["build", "--release", "--manifest-path"])
        .arg(manifest_path)
        .status()
        .expect("run cargo build --release for staticlib");
    assert!(
        st.success() && expected_lib.is_file(),
        "failed to build staticlib {}",
        expected_lib.display()
    );
}

fn node_cmd_for_mjs(mjs_path: &Path) -> Command {
    let node = find_node_bin();
    let mut cmd = Command::new(node);
    cmd.arg(mjs_path);
    let node_modules = repo_root().join("node_modules");
    if node_modules.is_dir() {
        let node_path = match std::env::var("NODE_PATH") {
            Ok(existing) if !existing.is_empty() => {
                format!("{}:{}", existing, node_modules.display())
            }
            _ => node_modules.display().to_string(),
        };
        cmd.env("NODE_PATH", node_path);
    }
    cmd
}

struct Stage2Artifacts {
    tkyc_stage2: PathBuf,
    stage2_c_size: usize,
    stage2_c_sha256: String,
}

static STAGE2: OnceLock<Stage2Artifacts> = OnceLock::new();

fn get_or_build_stage2() -> &'static Stage2Artifacts {
    STAGE2.get_or_init(|| {
        let root = repo_root();
        let selfhost_dir = root.join("selfhost");
        let tmp = std::env::temp_dir().join(format!("tky_selfhost_s2_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();

        let inc_dir = runtime_include_dir();
        let rt_lib = runtime_lib_path();

        // 1. Stage 0 (Rust `tky`) compiles `selfhost/` -> `tkyc_stage1`
        let t0 = Instant::now();
        let stage1_built = cmd_build(&selfhost_dir).expect("Stage 0 failed to compile selfhost/");
        let stage0_ms = t0.elapsed().as_millis();
        let tkyc_stage1 = tmp.join("tkyc_stage1");
        fs::copy(&stage1_built.binary_path, &tkyc_stage1).unwrap();

        // 2. Stage 1 (`tkyc_stage1`) compiles `selfhost/` -> `stage2.c` and native binary `tkyc_stage2`
        let stage2_c = tmp.join("stage2.c");
        let tkyc_stage2 = tmp.join("tkyc_stage2");

        let t1 = Instant::now();
        let emit2 = Command::new(&tkyc_stage1)
            .args([
                "emit-c",
                selfhost_dir.to_str().unwrap(),
                stage2_c.to_str().unwrap(),
            ])
            .env("TKY_RT_INCLUDE_DIR", &inc_dir)
            .env("TKY_RT_LIB_PATH", &rt_lib)
            .output()
            .expect("run tkyc_stage1 emit-c");
        let stage1_emit_ms = t1.elapsed().as_millis();
        assert!(
            emit2.status.success(),
            "tkyc_stage1 emit-c failed:\nstdout: {}\nstderr: {}",
            String::from_utf8_lossy(&emit2.stdout),
            String::from_utf8_lossy(&emit2.stderr)
        );

        let t1b = Instant::now();
        let build2 = Command::new(&tkyc_stage1)
            .args([
                "build",
                selfhost_dir.to_str().unwrap(),
                "-o",
                tkyc_stage2.to_str().unwrap(),
            ])
            .env("TKY_RT_INCLUDE_DIR", &inc_dir)
            .env("TKY_RT_LIB_PATH", &rt_lib)
            .output()
            .expect("run tkyc_stage1 build");
        let stage1_build_ms = t1b.elapsed().as_millis();
        assert!(
            build2.status.success(),
            "tkyc_stage1 build failed:\nstdout: {}\nstderr: {}",
            String::from_utf8_lossy(&build2.stdout),
            String::from_utf8_lossy(&build2.stderr)
        );

        // 3. Stage 2 (`tkyc_stage2`) compiles `selfhost/` -> `stage3.c`
        let stage3_c = tmp.join("stage3.c");
        let t2 = Instant::now();
        let emit3 = Command::new(&tkyc_stage2)
            .args([
                "emit-c",
                selfhost_dir.to_str().unwrap(),
                stage3_c.to_str().unwrap(),
            ])
            .env("TKY_RT_INCLUDE_DIR", &inc_dir)
            .env("TKY_RT_LIB_PATH", &rt_lib)
            .output()
            .expect("run tkyc_stage2 emit-c");
        let stage2_emit_ms = t2.elapsed().as_millis();
        assert!(
            emit3.status.success(),
            "tkyc_stage2 emit-c failed:\nstdout: {}\nstderr: {}",
            String::from_utf8_lossy(&emit3.stdout),
            String::from_utf8_lossy(&emit3.stderr)
        );

        // 4. Assert `stage2.c == stage3.c` byte-for-byte!
        let bytes2 = fs::read(&stage2_c).expect("read stage2.c");
        let bytes3 = fs::read(&stage3_c).expect("read stage3.c");
        assert!(bytes2.len() > 100_000, "stage2.c unexpectedly small");
        assert_eq!(
            bytes2, bytes3,
            "SELF-HOSTING FIXED POINT VIOLATED: stage2.c != stage3.c!"
        );

        let sha_out = Command::new("/usr/bin/shasum")
            .args(["-a", "256", stage2_c.to_str().unwrap()])
            .output()
            .expect("shasum");
        let sha_hex = String::from_utf8_lossy(&sha_out.stdout)
            .split_whitespace()
            .next()
            .unwrap_or("")
            .to_string();

        println!(
            "SELFHOST FIXED POINT OK: stage0={}ms stage1_emit={}ms stage1_build={}ms stage2_emit={}ms size={} bytes sha256={}",
            stage0_ms,
            stage1_emit_ms,
            stage1_build_ms,
            stage2_emit_ms,
            bytes2.len(),
            sha_hex
        );

        Stage2Artifacts {
            tkyc_stage2,
            stage2_c_size: bytes2.len(),
            stage2_c_sha256: sha_hex,
        }
    })
}

fn tkyc_stage2_cmd() -> Command {
    let s2 = get_or_build_stage2();
    let root = repo_root();
    let mut cmd = Command::new(&s2.tkyc_stage2);
    cmd.env("TKY_RT_INCLUDE_DIR", runtime_include_dir())
        .env("TKY_RT_LIB_PATH", runtime_lib_path())
        .env("TKY_STD_DIR", root.join("std"))
        .env("TKY_IBEX_BRIDGE_DIR", root.join("crates/tky-ibex-bridge"));
    cmd
}

#[test]
fn e2e_stdlib_native_and_wasm_zero_leaks() {
    let tmp = std::env::temp_dir().join(format!("tky_stdlib_e2e_{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();
    #[cfg(unix)]
    {
        let repo_nm = repo_root().join("node_modules");
        if repo_nm.is_dir() {
            let _ = std::os::unix::fs::symlink(&repo_nm, tmp.join("node_modules"));
        }
    }

    fs::write(
        tmp.join("tky.mod"),
        "module \"totto2727/stdlib_test\"\nversion \"0.1.0\"\n",
    )
    .unwrap();
    fs::write(tmp.join("tky.pkg"), "is_main true\n").unwrap();
    fs::write(
        tmp.join("main.tky"),
        r#"fn runAll : String -> Unit ! [IoError] with { Io, Fs, Env, Proc }
fn runAll tmpDir =
  let _ = @test.assertEq (@str.len "hello") 5
  let _ = @test.assertEq (@str.byteAt "ABC" 1) 66
  let _ = @test.assertEq (@str.byteAt "ABC" 9) (-1)
  let _ = @test.assertEq (@str.slice "tsukuyomi" 2 6) "ukuy"
  let _ = @test.assertEq (@str.fromByte 65) "A"
  let _ = @test.assertEq (@str.parseInt "  -42 ") (-42)
  let _ = @test.assertTrue (@str.contains "hello world" "wor")
  let _ = @test.assertTrue (@str.startsWith "hello" "he")
  let _ = @test.assertTrue (@str.endsWith "hello" "lo")
  let _ = @test.assertEq (@str.trim "  hi \n\t ") "hi"
  let parts = @str.split "a,bb,ccc" ","
  let _ = @test.assertEq (@list.len parts) 3
  let _ = @test.assertEq (@list.get parts 1) "bb"

  let b = @buf.new ()
  let _ = @buf.pushStr b "ab"
  let _ = @buf.pushByte b 67
  let _ = @test.assertEq (@buf.len b) 3
  let _ = @test.assertEq (@buf.toString b) "abC"

  let v = @vec.new ()
  let _ = @vec.push v "one"
  let _ = @vec.push v "two"
  let _ = @vec.set v 0 "ONE"
  let _ = @test.assertEq (@vec.len v) 2
  let _ = @test.assertEq (@vec.get v 0) "ONE"
  let vl = @vec.toList v
  let _ = @test.assertEq (@list.len vl) 2
  let _ = @test.assertEq (@list.get vl 1) "two"

  let m = @map.new ()
  let _ = @map.set m "beta" 2
  let _ = @map.set m "alpha" 1
  let _ = @map.set m "gamma" 3
  let _ = @map.set m "beta" 20
  let _ = @test.assertTrue (@map.has m "alpha")
  let _ = @test.assertEq (@map.getOr m "beta" 0) 20
  let _ = @test.assertEq (@map.getOr m "missing" 99) 99
  let _ = @map.remove m "gamma"
  let _ = @test.assertTrue (not (@map.has m "gamma"))
  let ks = @map.keys m
  let _ = @test.assertEq (@list.len ks) 2
  let _ = @test.assertEq (@list.get ks 0) "alpha"
  let _ = @test.assertEq (@list.get ks 1) "beta"

  let subDir = tmpDir ++ "/sub/nested"
  let _ = @fs.mkdirAll subDir
  let _ = @test.assertTrue (@fs.exists subDir)
  let _ = @test.assertTrue (@fs.isDir subDir)
  let fpath = subDir ++ "/hello.txt"
  let _ = @fs.writeFile fpath "tsukuyomi-fs-ok"
  let readBack = @fs.readFile fpath
  let _ = @test.assertEq readBack "tsukuyomi-fs-ok"
  let bpath = subDir ++ "/bin.dat"
  let _ = @fs.writeBuf bpath b
  let binBack = @fs.readFile bpath
  let _ = @test.assertEq binBack "abC"
  let entries = @fs.listDir subDir
  let _ = @test.assertEq (@list.len entries) 2
  let _ = @test.assertEq (@list.get entries 0) "bin.dat"
  let _ = @test.assertEq (@list.get entries 1) "hello.txt"

  let cliArgs = @env.args ()
  let _ = @test.assertEq (@list.len cliArgs) 2
  let _ = @test.assertEq (@list.get cliArgs 1) "arg2"
  let envVal = @env.getOr "TKY_STDLIB_TEST_VAR" "fallback"
  let _ = @test.assertEq envVal "hello-env"
  let envMissing = @env.getOr "TKY_NONEXISTENT_XYZ_999" "fallback"
  let _ = @test.assertEq envMissing "fallback"

  let code = @proc.run "/usr/bin/true" []
  let _ = @test.assertEq code 0
  @io.println "STDLIB_OK"

pub fn main () =
  let cliArgs = @env.args ()
  let outDir = @list.get cliArgs 0
  runAll outDir
    |> catch
      | IoError { message } ->
        let _ = @io.println ("IO_ERR: " ++ message)
        @test.assertTrue false
"#,
    )
    .unwrap();

    let native_out = cmd_build(&tmp).expect("native build of stdlib_test failed");
    let native_sub = tmp.join("native_run");
    let out = Command::new(&native_out.binary_path)
        .args([native_sub.to_str().unwrap(), "arg2"])
        .env("TKY_STDLIB_TEST_VAR", "hello-env")
        .output()
        .expect("run native stdlib_test");
    assert!(
        out.status.success(),
        "native stdlib_test failed:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "STDLIB_OK");

    let wasm_out = cmd_build_wasm(&tmp).expect("wasm build of stdlib_test failed");
    let mjs_src = fs::read_to_string(&wasm_out.mjs_path).unwrap();
    assert!(mjs_src.contains("node:fs"));
    assert!(mjs_src.contains("node:child_process"));

    let wasm_sub = tmp.join("wasm_run");
    let mjs_canon = fs::canonicalize(&wasm_out.mjs_path).unwrap();
    let wout = node_cmd_for_mjs(&mjs_canon)
        .args([wasm_sub.to_str().unwrap(), "arg2"])
        .env("TKY_STDLIB_TEST_VAR", "hello-env")
        .output()
        .expect("run wasm stdlib_test");
    assert!(
        wout.status.success(),
        "wasm stdlib_test failed:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&wout.stdout),
        String::from_utf8_lossy(&wout.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&wout.stdout).trim(), "STDLIB_OK");

    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn e2e_selfhost_fixed_point_and_all_five_showcases() {
    let s2 = get_or_build_stage2();
    assert!(s2.stage2_c_size > 100_000);
    assert_eq!(s2.stage2_c_sha256.len(), 64);

    let root = repo_root();
    let tmp = std::env::temp_dir().join(format!("tky_sh_showcases_{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();

    // 1. examples/parallel_demo: `tkyc test` (whitebox + blackbox) & `TKY_WORKERS=4`
    let parallel_dir = root.join("examples/parallel_demo");
    let test_out = tkyc_stage2_cmd()
        .args(["test", parallel_dir.to_str().unwrap()])
        .output()
        .expect("Stage 2 tkyc test parallel_demo");
    let test_stdout = String::from_utf8_lossy(&test_out.stdout);
    assert!(
        test_out.status.success(),
        "Stage 2 tkyc test parallel_demo failed:\nstdout:\n{}\nstderr:\n{}",
        test_stdout,
        String::from_utf8_lossy(&test_out.stderr)
    );
    assert!(test_stdout.contains("PASS [whitebox]"), "missing whitebox PASS");
    assert!(test_stdout.contains("PASS [blackbox]"), "missing blackbox PASS");

    let parallel_bin = tmp.join("parallel_demo_s2");
    let build_par = tkyc_stage2_cmd()
        .args([
            "build",
            parallel_dir.to_str().unwrap(),
            "-o",
            parallel_bin.to_str().unwrap(),
        ])
        .output()
        .expect("Stage 2 build parallel_demo");
    assert!(
        build_par.status.success(),
        "Stage 2 build parallel_demo failed:\n{}\n{}",
        String::from_utf8_lossy(&build_par.stdout),
        String::from_utf8_lossy(&build_par.stderr)
    );
    let run_par = Command::new(&parallel_bin)
        .env("TKY_WORKERS", "4")
        .output()
        .expect("run parallel_demo_s2");
    let par_stdout = String::from_utf8_lossy(&run_par.stdout);
    assert!(
        run_par.status.success(),
        "parallel_demo_s2 failed:\n{}\n{}",
        par_stdout,
        String::from_utf8_lossy(&run_par.stderr)
    );
    assert!(par_stdout.contains("[Demo A]"));
    assert!(par_stdout.contains("[Demo D]"));
    assert!(par_stdout.contains("All demos passed"));

    // 2. examples/advanced_demo: multishot + `--emit-header` C host test
    let adv_dir = root.join("examples/advanced_demo");
    let rust_lib = adv_dir.join("rust_helper/target/release/librust_helper.a");
    ensure_rust_staticlib(&adv_dir.join("rust_helper/Cargo.toml"), &rust_lib);

    let adv_bin = tmp.join("advanced_demo_s2");
    let build_adv = tkyc_stage2_cmd()
        .args([
            "build",
            "--emit-header",
            adv_dir.to_str().unwrap(),
            "-o",
            adv_bin.to_str().unwrap(),
        ])
        .output()
        .expect("Stage 2 build --emit-header advanced_demo");
    assert!(
        build_adv.status.success(),
        "Stage 2 build --emit-header advanced_demo failed:\n{}\n{}",
        String::from_utf8_lossy(&build_adv.stdout),
        String::from_utf8_lossy(&build_adv.stderr)
    );
    let run_adv = Command::new(&adv_bin).output().expect("run advanced_demo_s2");
    let adv_stdout = String::from_utf8_lossy(&run_adv.stdout);
    assert!(
        run_adv.status.success(),
        "advanced_demo_s2 failed:\n{}\n{}",
        adv_stdout,
        String::from_utf8_lossy(&run_adv.stderr)
    );
    assert!(adv_stdout.contains("remaining=750"));
    assert!(adv_stdout.contains("c_checksum=52"));
    assert!(adv_stdout.contains("rust_weighted_sum=241"));

    let abi_hdr = adv_dir.join("_build/c/advanced_demo_abi.h");
    let static_lib = adv_dir.join("_build/c/libadvanced_demo.a");
    assert!(abi_hdr.is_file(), "Stage 2 --emit-header did not emit ABI header");
    assert!(static_lib.is_file(), "Stage 2 --emit-header did not emit staticlib");

    let c_host_src = tmp.join("c_host_s2.c");
    let c_host_bin = tmp.join("c_host_s2");
    fs::write(
        &c_host_src,
        r#"#include "advanced_demo_abi.h"
#include <stdio.h>
#include <inttypes.h>

static TkyStatus host_entry(TkyFiberCtx* ctx, const TkyEnv* env, TkyOutcome* out) {
    TkyOutcome r1 = { tky_unit() };
    if (tky_export_debitBalance(ctx, env, tky_int(1000), tky_int(250), &r1) != TKY_DONE_OK || r1.value.i64 != 750) return TKY_DONE_ERR;
    TkyOutcome r2 = { tky_unit() };
    if (tky_export_computeChecksumFromTarget(ctx, env, tky_int(21), &r2) != TKY_DONE_OK || r2.value.i64 != 52) return TKY_DONE_ERR;
    printf("STAGE2_C_HOST_OK debit=%" PRId64 " checksum=%" PRId64 "\n", r1.value.i64, r2.value.i64);
    out->value = tky_unit();
    return TKY_DONE_OK;
}

int main(void) {
    int rc = tky_runtime_run(host_entry);
    if (rc != 0 || tky_live_allocations() != 0) return 1;
    return 0;
}
"#,
    )
    .unwrap();
    let compile_host = Command::new("/usr/bin/clang")
        .args(["-std=c11", "-O2"])
        .arg(format!("-I{}", runtime_include_dir().display()))
        .arg(format!("-I{}", adv_dir.join("_build/c").display()))
        .arg(&c_host_src)
        .arg(&static_lib)
        .arg(&rust_lib)
        .arg(runtime_lib_path())
        .arg("-lpthread")
        .arg("-o")
        .arg(&c_host_bin)
        .output()
        .expect("compile C host against Stage 2 staticlib");
    assert!(
        compile_host.status.success(),
        "C host compile failed:\n{}",
        String::from_utf8_lossy(&compile_host.stderr)
    );
    let run_host = Command::new(&c_host_bin).output().expect("run C host");
    assert!(run_host.status.success());
    assert!(String::from_utf8_lossy(&run_host.stdout).contains("STAGE2_C_HOST_OK debit=750 checksum=52"));

    // 3. examples/ibex_sideload_demo (under PATH=/usr/bin:/bin, zero Node.js)
    let ibex_lib = root.join("crates/tky-ibex-bridge/target/release/libtky_ibex.a");
    ensure_rust_staticlib(
        &root.join("crates/tky-ibex-bridge/Cargo.toml"),
        &ibex_lib,
    );
    let ibex_dir = root.join("examples/ibex_sideload_demo");
    let ibex_bin = tmp.join("ibex_sideload_s2");
    let build_ibex = tkyc_stage2_cmd()
        .args([
            "build",
            ibex_dir.to_str().unwrap(),
            "-o",
            ibex_bin.to_str().unwrap(),
        ])
        .output()
        .expect("Stage 2 build ibex_sideload_demo");
    assert!(
        build_ibex.status.success(),
        "Stage 2 build ibex_sideload_demo failed:\n{}\n{}",
        String::from_utf8_lossy(&build_ibex.stdout),
        String::from_utf8_lossy(&build_ibex.stderr)
    );
    let run_ibex = Command::new(&ibex_bin)
        .env("PATH", "/usr/bin:/bin")
        .output()
        .expect("run ibex_sideload_s2");
    let ibex_stdout = String::from_utf8_lossy(&run_ibex.stdout);
    assert!(
        run_ibex.status.success(),
        "ibex_sideload_s2 failed:\n{}\n{}",
        ibex_stdout,
        String::from_utf8_lossy(&run_ibex.stderr)
    );
    assert!(ibex_stdout.contains("quote=280"));
    assert!(ibex_stdout.contains("All Ibex native TS sideload proofs passed"));

    // 4. examples/wasm_jspi_demo + verify_js_consumer.mjs on Node v26 + effect@4.1.5
    let jspi_dir = root.join("examples/wasm_jspi_demo");
    let build_jspi = tkyc_stage2_cmd()
        .args(["build", "--target", "wasm", jspi_dir.to_str().unwrap()])
        .output()
        .expect("Stage 2 build --target wasm wasm_jspi_demo");
    assert!(
        build_jspi.status.success(),
        "Stage 2 build wasm_jspi_demo failed:\n{}\n{}",
        String::from_utf8_lossy(&build_jspi.stdout),
        String::from_utf8_lossy(&build_jspi.stderr)
    );
    let verify_mjs = jspi_dir.join("verify_js_consumer.mjs");
    let run_jspi = node_cmd_for_mjs(&verify_mjs)
        .output()
        .expect("run verify_js_consumer.mjs");
    let jspi_stdout = String::from_utf8_lossy(&run_jspi.stdout);
    assert!(
        run_jspi.status.success(),
        "verify_js_consumer.mjs failed:\n{}\n{}",
        jspi_stdout,
        String::from_utf8_lossy(&run_jspi.stderr)
    );
    assert!(jspi_stdout.contains("[JS-CONSUMER OK]") && jspi_stdout.contains("liveAllocations=0n"));

    // 5. examples/effect_stdlib_demo (both native C11 and --target wasm)
    let eff_dir = root.join("examples/effect_stdlib_demo");
    let eff_bin = tmp.join("effect_stdlib_s2");
    let build_eff_nat = tkyc_stage2_cmd()
        .args([
            "build",
            eff_dir.to_str().unwrap(),
            "-o",
            eff_bin.to_str().unwrap(),
        ])
        .output()
        .expect("Stage 2 native build effect_stdlib_demo");
    assert!(
        build_eff_nat.status.success(),
        "Stage 2 native build effect_stdlib_demo failed:\n{}\n{}",
        String::from_utf8_lossy(&build_eff_nat.stdout),
        String::from_utf8_lossy(&build_eff_nat.stderr)
    );
    let run_eff_nat = Command::new(&eff_bin).output().expect("run effect_stdlib_s2");
    assert!(
        run_eff_nat.status.success(),
        "effect_stdlib_s2 native failed:\n{}\n{}",
        String::from_utf8_lossy(&run_eff_nat.stdout),
        String::from_utf8_lossy(&run_eff_nat.stderr)
    );
    assert!(String::from_utf8_lossy(&run_eff_nat.stdout).contains("All Phase 4 demos passed"));

    let build_eff_wasm = tkyc_stage2_cmd()
        .args(["build", "--target", "wasm", eff_dir.to_str().unwrap()])
        .output()
        .expect("Stage 2 wasm build effect_stdlib_demo");
    assert!(
        build_eff_wasm.status.success(),
        "Stage 2 wasm build effect_stdlib_demo failed:\n{}\n{}",
        String::from_utf8_lossy(&build_eff_wasm.stdout),
        String::from_utf8_lossy(&build_eff_wasm.stderr)
    );
    let eff_mjs = fs::canonicalize(eff_dir.join("_build/wasm/effect_stdlib_demo.mjs")).unwrap();
    let run_eff_wasm = node_cmd_for_mjs(&eff_mjs)
        .output()
        .expect("run effect_stdlib_demo.mjs");
    assert!(
        run_eff_wasm.status.success(),
        "effect_stdlib_demo wasm failed:\n{}\n{}",
        String::from_utf8_lossy(&run_eff_wasm.stdout),
        String::from_utf8_lossy(&run_eff_wasm.stderr)
    );
    assert!(String::from_utf8_lossy(&run_eff_wasm.stdout).contains("All Phase 4 demos passed"));

    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn e2e_stage2_minimal_pure_wasm_zero_unused_and_negative_checks() {
    let tmp = std::env::temp_dir().join(format!("tky_sh_neg_{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();

    // A. Minimal pure Wasm project emits zero unused code when compiled by Stage 2 tkyc
    let pure_dir = tmp.join("pure_min");
    fs::create_dir_all(&pure_dir).unwrap();
    #[cfg(unix)]
    {
        let repo_nm = repo_root().join("node_modules");
        if repo_nm.is_dir() {
            let _ = std::os::unix::fs::symlink(&repo_nm, pure_dir.join("node_modules"));
        }
    }
    fs::write(
        pure_dir.join("tky.mod"),
        "module \"totto2727/pure_min\"\nversion \"0.1.0\"\n",
    )
    .unwrap();
    fs::write(pure_dir.join("tky.pkg"), "is_main true\n").unwrap();
    fs::write(
        pure_dir.join("main.tky"),
        "pub fn add : Int -> Int -> Int\npub fn add a b = a + b\n\npub fn main () =\n  @io.println (@int.toString (add 20 22))\n",
    )
    .unwrap();

    let wbuild = tkyc_stage2_cmd()
        .args(["build", "--target", "wasm", pure_dir.to_str().unwrap()])
        .output()
        .expect("Stage 2 build minimal pure wasm");
    assert!(
        wbuild.status.success(),
        "Stage 2 minimal pure wasm build failed:\n{}\n{}",
        String::from_utf8_lossy(&wbuild.stdout),
        String::from_utf8_lossy(&wbuild.stderr)
    );
    let mjs = fs::read_to_string(pure_dir.join("_build/wasm/pure_min.mjs")).unwrap();
    assert!(!mjs.contains("node:fs\""), "pure wasm must not import node:fs");
    assert!(!mjs.contains("node:child_process"), "pure wasm must not import node:child_process");
    assert!(!mjs.contains("class SlabView"), "pure wasm must not emit SlabView");
    assert!(!mjs.contains("ERROR_META"), "pure wasm must not emit ERROR_META");
    assert!(!mjs.contains("CAP_META"), "pure wasm must not emit CAP_META");
    assert!(
        mjs.contains("import { Effect } from \"effect\";"),
        "pure wasm must import only Effect from effect"
    );
    assert!(!mjs.contains("Context.Service"), "pure wasm must not use Context.Service");
    assert!(!mjs.contains("Data.TaggedError"), "pure wasm must not use Data.TaggedError");

    let run_pure = node_cmd_for_mjs(&fs::canonicalize(pure_dir.join("_build/wasm/pure_min.mjs")).unwrap())
        .output()
        .expect("run pure_min.mjs");
    assert!(run_pure.status.success());
    assert_eq!(String::from_utf8_lossy(&run_pure.stdout).trim(), "42");

    // B. Negative test cases rejected by Stage 2 tkyc
    // 1. Opaque `pub` violation
    let neg_opaque = tmp.join("neg_opaque");
    fs::create_dir_all(neg_opaque.join("lib")).unwrap();
    fs::create_dir_all(neg_opaque.join("app")).unwrap();
    fs::write(neg_opaque.join("tky.mod"), "module \"neg/opaque\"\nversion \"0.1.0\"\n").unwrap();
    fs::write(neg_opaque.join("lib/tky.pkg"), "is_main false\n").unwrap();
    fs::write(neg_opaque.join("lib/lib.tky"), "pub record Secret { x : Int }\n").unwrap();
    fs::write(neg_opaque.join("app/tky.pkg"), "is_main true\nimport {\n  \"neg/opaque/lib\" as @l\n}\n").unwrap();
    fs::write(neg_opaque.join("app/main.tky"), "pub fn main () =\n  let _ = @l.Secret { x = 1 }\n  ()\n").unwrap();
    let out1 = tkyc_stage2_cmd().args(["check", neg_opaque.to_str().unwrap()]).output().unwrap();
    assert!(!out1.status.success(), "Stage 2 must reject opaque pub violation");

    // 2. Unhandled error
    let neg_err = tmp.join("neg_err");
    fs::create_dir_all(&neg_err).unwrap();
    fs::write(neg_err.join("tky.mod"), "module \"neg/err\"\nversion \"0.1.0\"\n").unwrap();
    fs::write(neg_err.join("tky.pkg"), "is_main true\n").unwrap();
    fs::write(neg_err.join("main.tky"), "error Boom {}\npub fn main () =\n  raise (Boom {})\n").unwrap();
    let out2 = tkyc_stage2_cmd().args(["check", neg_err.to_str().unwrap()]).output().unwrap();
    assert!(!out2.status.success(), "Stage 2 must reject unhandled error");

    // 3. Missing capability
    let neg_cap = tmp.join("neg_cap");
    fs::create_dir_all(&neg_cap).unwrap();
    fs::write(neg_cap.join("tky.mod"), "module \"neg/cap\"\nversion \"0.1.0\"\n").unwrap();
    fs::write(neg_cap.join("tky.pkg"), "is_main true\n").unwrap();
    fs::write(neg_cap.join("main.tky"), "capability DB { get : Unit -> Int }\npub fn main () =\n  let _ = DB.get ()\n  ()\n").unwrap();
    let out3 = tkyc_stage2_cmd().args(["check", neg_cap.to_str().unwrap()]).output().unwrap();
    assert!(!out3.status.success(), "Stage 2 must reject missing capability");

    // 4. Unused variable / import
    let neg_unused = tmp.join("neg_unused");
    fs::create_dir_all(&neg_unused).unwrap();
    fs::write(neg_unused.join("tky.mod"), "module \"neg/unused\"\nversion \"0.1.0\"\n").unwrap();
    fs::write(neg_unused.join("tky.pkg"), "is_main true\n").unwrap();
    fs::write(neg_unused.join("main.tky"), "pub fn main () =\n  let dead = 42\n  ()\n").unwrap();
    let out4 = tkyc_stage2_cmd().args(["check", neg_unused.to_str().unwrap()]).output().unwrap();
    assert!(!out4.status.success(), "Stage 2 must reject unused local variable");

    // 5. POPL 2024 multishot linearity violation
    let neg_ms = tmp.join("neg_ms");
    fs::create_dir_all(&neg_ms).unwrap();
    fs::write(neg_ms.join("tky.mod"), "module \"neg/ms\"\nversion \"0.1.0\"\n").unwrap();
    fs::write(neg_ms.join("tky.pkg"), "is_main true\n").unwrap();
    fs::write(
        neg_ms.join("main.tky"),
        "multishot capability Choice { pick : Unit -> Bool }\nfn bad : Unit -> Int with { Choice }\nfn bad () =\n  let r = @ref.new 0\n  if Choice.pick () then @ref.inc r else @ref.get r\npub fn main () =\n  let _ = handle bad () with\n    | Choice.pick k -> k true\n  ()\n",
    )
    .unwrap();
    let out5 = tkyc_stage2_cmd().args(["check", neg_ms.to_str().unwrap()]).output().unwrap();
    assert!(!out5.status.success(), "Stage 2 must reject POPL 2024 multishot linearity violation");

    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn e2e_stage2_builds_selfhost_to_tkyc_wasm_and_runs_in_node26() {
    let root = repo_root();
    let selfhost_dir = root.join("selfhost");
    let tmp = std::env::temp_dir().join(format!("tky_s2_wasm_{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();

    // 1. Stage 2 `tkyc build --target wasm selfhost` compiles `selfhost/` itself to `tkyc.wasm`!
    let build_wasm = tkyc_stage2_cmd()
        .args(["build", "--target", "wasm", selfhost_dir.to_str().unwrap()])
        .output()
        .expect("Stage 2 build --target wasm selfhost");
    assert!(
        build_wasm.status.success(),
        "Stage 2 build --target wasm selfhost failed:\nstdout:\n{}\nstderr:\n{}",
        String::from_utf8_lossy(&build_wasm.stdout),
        String::from_utf8_lossy(&build_wasm.stderr)
    );

    let tkyc_wasm_path = selfhost_dir.join("_build/wasm/tkyc.wasm");
    let tkyc_mjs_path = selfhost_dir.join("_build/wasm/tkyc.mjs");
    assert!(tkyc_wasm_path.is_file());
    assert!(tkyc_mjs_path.is_file());
    let wasm_size = fs::metadata(&tkyc_wasm_path).unwrap().len();
    println!(
        "STAGE 2 tkyc.wasm size: {} bytes ({})",
        wasm_size,
        tkyc_wasm_path.display()
    );

    // 2. Run `tkyc.wasm` inside Node v26 to compile a multi-package project to `.wasm` + `.mjs` and run it!
    let proj = tmp.join("wasm_target_app");
    fs::create_dir_all(proj.join("math")).unwrap();
    fs::create_dir_all(proj.join("cmd/app")).unwrap();
    #[cfg(unix)]
    {
        let repo_nm = root.join("node_modules");
        if repo_nm.is_dir() {
            let _ = std::os::unix::fs::symlink(&repo_nm, proj.join("node_modules"));
        }
    }
    fs::write(
        proj.join("tky.mod"),
        "module \"totto2727/wasm_target_app\"\nversion \"0.1.0\"\n",
    )
    .unwrap();
    fs::write(proj.join("math/tky.pkg"), "is_main false\n").unwrap();
    fs::write(
        proj.join("math/math.tky"),
        r#"pub(all) type Op =
  | Scale Int
  | Offset Int

pub(all) record Pair {
  a : Int,
  b : Int
}

pub fn applyOp : Op -> Pair -> Int
pub fn applyOp op p =
  match op with
    | Scale k -> (p.a + p.b) * k
    | Offset d -> p.a + p.b + d

pub fn fib : Int -> Int
pub fn fib n =
  if n <= 1 then n else fib (n - 1) + fib (n - 2)
"#,
    )
    .unwrap();
    fs::write(
        proj.join("cmd/app/tky.pkg"),
        "is_main true\nimport {\n  \"totto2727/wasm_target_app/math\" as @m\n}\n",
    )
    .unwrap();
    fs::write(
        proj.join("cmd/app/main.tky"),
        r#"pub fn main () =
  let pair = @m.Pair { a = 15, b = 27 }
  let scaled = @m.applyOp (@m.Scale 3) pair
  let f10 = @m.fib 10
  let _ = @test.assertEq scaled 126
  let _ = @test.assertEq f10 55
  @io.println ("WASM_BY_TKYC_WASM scaled=" ++ @int.toString scaled ++ " fib10=" ++ @int.toString f10)
"#,
    )
    .unwrap();

    let tkyc_mjs_canon = fs::canonicalize(&tkyc_mjs_path).unwrap();
    let w_run = node_cmd_for_mjs(&tkyc_mjs_canon)
        .env("TKY_STD_DIR", root.join("std"))
        .args(["build", "--target", "wasm", proj.to_str().unwrap()])
        .output()
        .expect("run Stage 2 tkyc.wasm build --target wasm");
    assert!(
        w_run.status.success(),
        "Stage 2 tkyc.wasm build --target wasm failed:\nstdout:\n{}\nstderr:\n{}",
        String::from_utf8_lossy(&w_run.stdout),
        String::from_utf8_lossy(&w_run.stderr)
    );

    let out_mjs = fs::canonicalize(proj.join("_build/wasm/wasm_target_app.mjs")).unwrap();
    let exec = node_cmd_for_mjs(&out_mjs)
        .output()
        .expect("execute wasm emitted by Stage 2 tkyc.wasm");
    assert!(
        exec.status.success(),
        "execution of wasm emitted by Stage 2 tkyc.wasm failed:\nstdout:\n{}\nstderr:\n{}",
        String::from_utf8_lossy(&exec.stdout),
        String::from_utf8_lossy(&exec.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&exec.stdout).trim(),
        "WASM_BY_TKYC_WASM scaled=126 fib10=55"
    );

    let _ = fs::remove_dir_all(&tmp);
}
