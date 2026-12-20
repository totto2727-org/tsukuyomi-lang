use std::fs;
use std::path::PathBuf;
use std::process::Command;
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

fn node_cmd_for_mjs(mjs_path: &std::path::Path) -> Command {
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
  -- @str tests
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

  -- @buf tests
  let b = @buf.new ()
  let _ = @buf.pushStr b "ab"
  let _ = @buf.pushByte b 67
  let _ = @test.assertEq (@buf.len b) 3
  let _ = @test.assertEq (@buf.toString b) "abC"

  -- @vec tests
  let v = @vec.new ()
  let _ = @vec.push v "one"
  let _ = @vec.push v "two"
  let _ = @vec.set v 0 "ONE"
  let _ = @test.assertEq (@vec.len v) 2
  let _ = @test.assertEq (@vec.get v 0) "ONE"
  let vl = @vec.toList v
  let _ = @test.assertEq (@list.len vl) 2
  let _ = @test.assertEq (@list.get vl 1) "two"

  -- @map tests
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

  -- @fs tests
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

  -- @env tests
  let cliArgs = @env.args ()
  let _ = @test.assertEq (@list.len cliArgs) 2
  let _ = @test.assertEq (@list.get cliArgs 1) "arg2"
  let envVal = @env.getOr "TKY_STDLIB_TEST_VAR" "fallback"
  let _ = @test.assertEq envVal "hello-env"
  let envMissing = @env.getOr "TKY_NONEXISTENT_XYZ_999" "fallback"
  let _ = @test.assertEq envMissing "fallback"

  -- @proc tests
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

    // 1. Native C11 test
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

    // 2. Wasm/JSPI test
    let wasm_out = cmd_build_wasm(&tmp).expect("wasm build of stdlib_test failed");
    let mjs_src = fs::read_to_string(&wasm_out.mjs_path).unwrap();
    assert!(mjs_src.contains("node:fs"), "stdlib_test uses @fs so node:fs must be imported");
    assert!(
        mjs_src.contains("node:child_process"),
        "stdlib_test uses @proc so node:child_process must be imported"
    );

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
fn e2e_selfhost_fixed_point_stage1_eq_stage2_and_parallel_demo() {
    let root = repo_root();
    let selfhost_dir = root.join("selfhost");
    let tmp = std::env::temp_dir().join(format!("tky_selfhost_fp_{}", std::process::id()));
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
        .args(["emit-c", selfhost_dir.to_str().unwrap(), stage2_c.to_str().unwrap()])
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
        .args(["emit-c", selfhost_dir.to_str().unwrap(), stage3_c.to_str().unwrap()])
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
    let sha_line = String::from_utf8_lossy(&sha_out.stdout).trim().to_string();
    println!(
        "SELFHOST FIXED POINT OK: stage0={}ms stage1_emit={}ms stage1_build={}ms stage2_emit={}ms size={} bytes sha256={}",
        stage0_ms,
        stage1_emit_ms,
        stage1_build_ms,
        stage2_emit_ms,
        bytes2.len(),
        sha_line.split_whitespace().next().unwrap_or("")
    );

    // 5. `tkyc_stage2` compiles `examples/parallel_demo` and executes under TKY_WORKERS=4
    let parallel_demo_dir = root.join("examples/parallel_demo");
    let parallel_bin = tmp.join("parallel_demo_stage2");
    let build_demo = Command::new(&tkyc_stage2)
        .args([
            "build",
            parallel_demo_dir.to_str().unwrap(),
            "-o",
            parallel_bin.to_str().unwrap(),
        ])
        .env("TKY_RT_INCLUDE_DIR", &inc_dir)
        .env("TKY_RT_LIB_PATH", &rt_lib)
        .output()
        .expect("tkyc_stage2 build parallel_demo");
    assert!(
        build_demo.status.success(),
        "tkyc_stage2 build parallel_demo failed:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&build_demo.stdout),
        String::from_utf8_lossy(&build_demo.stderr)
    );

    let run_demo = Command::new(&parallel_bin)
        .env("TKY_WORKERS", "4")
        .output()
        .expect("run parallel_demo_stage2");
    let demo_stdout = String::from_utf8_lossy(&run_demo.stdout);
    let demo_stderr = String::from_utf8_lossy(&run_demo.stderr);
    assert!(
        run_demo.status.success(),
        "parallel_demo compiled by tkyc_stage2 failed:\nstdout:\n{}\nstderr:\n{}",
        demo_stdout,
        demo_stderr
    );
    assert!(demo_stdout.contains("[Demo A]"), "missing Demo A output");
    assert!(demo_stdout.contains("[Demo B]"), "missing Demo B output");
    assert!(demo_stdout.contains("[Demo C]"), "missing Demo C output");
    assert!(demo_stdout.contains("[Demo D]"), "missing Demo D output");
    assert!(
        demo_stdout.contains("All demos passed"),
        "missing final success banner"
    );

    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn e2e_phase3c_selfhost_tkyc_wasm_compiles_multipkg_in_node26() {
    let root = repo_root();
    let selfhost_dir = root.join("selfhost");
    let tmp = std::env::temp_dir().join(format!("tky_phase3c_wasm_{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();

    // 1. Compile `selfhost/` itself to a single `.wasm` (`tkyc.wasm` + `tkyc.mjs`)
    let tkyc_wasm = cmd_build_wasm(&selfhost_dir).expect("tky build --target wasm selfhost failed");
    assert!(tkyc_wasm.wasm_path.is_file());
    assert!(tkyc_wasm.mjs_path.is_file());
    println!(
        "PHASE 3C tkyc.wasm size: {} bytes ({})",
        tkyc_wasm.wasm_size_bytes,
        tkyc_wasm.wasm_path.display()
    );

    // 2. Create a multi-package `.tky` project for `tkyc.wasm` to compile inside Node v26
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

    let tkyc_mjs_canon = fs::canonicalize(&tkyc_wasm.mjs_path).unwrap();

    // 3a. Run `tkyc.wasm` in Node v26 to emit C11 for the multi-package project
    let emitted_c = tmp.join("emitted_by_wasm.c");
    let c_run = node_cmd_for_mjs(&tkyc_mjs_canon)
        .args(["emit-c", proj.to_str().unwrap(), emitted_c.to_str().unwrap()])
        .output()
        .expect("run tkyc.wasm emit-c");
    assert!(
        c_run.status.success(),
        "tkyc.wasm emit-c failed:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&c_run.stdout),
        String::from_utf8_lossy(&c_run.stderr)
    );
    let c_src = fs::read_to_string(&emitted_c).expect("read C emitted by tkyc.wasm");
    assert!(
        c_src.contains("tky_entry_main") && c_src.contains("WASM_BY_TKYC_WASM"),
        "C11 emitted by tkyc.wasm missing expected symbols/strings"
    );

    // 3b. Run `tkyc.wasm` in Node v26 to compile the multi-package project to `.wasm` + `.mjs`
    let w_run = node_cmd_for_mjs(&tkyc_mjs_canon)
        .args(["build", "--target", "wasm", proj.to_str().unwrap()])
        .output()
        .expect("run tkyc.wasm build --target wasm");
    assert!(
        w_run.status.success(),
        "tkyc.wasm build --target wasm failed:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&w_run.stdout),
        String::from_utf8_lossy(&w_run.stderr)
    );

    let out_wasm = proj.join("_build/wasm/wasm_target_app.wasm");
    let out_mjs = proj.join("_build/wasm/wasm_target_app.mjs");
    assert!(out_wasm.is_file(), "tkyc.wasm did not emit .wasm binary");
    assert!(out_mjs.is_file(), "tkyc.wasm did not emit .mjs wrapper");

    // 4. Execute the `.wasm` binary emitted by `tkyc.wasm` on Node v26 + `effect@4.1.5`
    let out_mjs_canon = fs::canonicalize(&out_mjs).unwrap();
    let exec = node_cmd_for_mjs(&out_mjs_canon)
        .output()
        .expect("execute wasm emitted by tkyc.wasm");
    let exec_stdout = String::from_utf8_lossy(&exec.stdout);
    let exec_stderr = String::from_utf8_lossy(&exec.stderr);
    assert!(
        exec.status.success(),
        "execution of wasm emitted by tkyc.wasm failed:\nstdout:\n{}\nstderr:\n{}",
        exec_stdout,
        exec_stderr
    );
    assert_eq!(exec_stdout.trim(), "WASM_BY_TKYC_WASM scaled=126 fib10=55");

    let _ = fs::remove_dir_all(&tmp);
}
