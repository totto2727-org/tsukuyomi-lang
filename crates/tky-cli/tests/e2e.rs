use std::fs;
use std::path::PathBuf;
use std::process::Command;
use tky_cli::{cmd_build, cmd_build_wasm, cmd_check, cmd_run_wasm, cmd_test, find_node_bin};

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .to_path_buf()
}

#[test]
fn e2e_parallel_demo_check_test_and_run_1_and_4_workers() {
    let demo_dir = repo_root().join("examples/parallel_demo");

    cmd_check(&demo_dir).expect("tky check examples/parallel_demo should succeed");

    let test_code = cmd_test(&demo_dir).expect("tky test should run");
    assert_eq!(test_code, 0, "parallel_demo wbtest + bbtest must exit 0");

    let built = cmd_build(&demo_dir).expect("tky build should succeed");
    assert!(built.c_header.is_file());
    assert!(built.c_source.is_file());
    assert!(built.binary_path.is_file());

    // Run with TKY_WORKERS=1 (deterministic single-thread cooperative auto-yield)
    let out1 = Command::new(&built.binary_path)
        .env("TKY_WORKERS", "1")
        .output()
        .expect("run with TKY_WORKERS=1");
    let stdout1 = String::from_utf8_lossy(&out1.stdout);
    let stderr1 = String::from_utf8_lossy(&out1.stderr);
    assert!(
        out1.status.success(),
        "TKY_WORKERS=1 failed: stdout={}\nstderr={}",
        stdout1,
        stderr1
    );
    assert!(stdout1.contains("[Demo B] auto-yield fib(31)=1346269 interleaved_ticks_before_A_done=20"));
    assert!(stdout1.contains("worker_ids=[1,1,1,1]"));
    assert!(stdout1.contains("recovered=42 acquired=1 released=1"));

    // Run with TKY_WORKERS=4 (true multi-core parallel execution)
    let out4 = Command::new(&built.binary_path)
        .env("TKY_WORKERS", "4")
        .output()
        .expect("run with TKY_WORKERS=4");
    let stdout4 = String::from_utf8_lossy(&out4.stdout);
    let stderr4 = String::from_utf8_lossy(&out4.stderr);
    assert!(
        out4.status.success(),
        "TKY_WORKERS=4 failed: stdout={}\nstderr={}",
        stdout4,
        stderr4
    );
    assert!(stdout4.contains("[Demo C] parallel_cpu total=5391076"));
    assert!(stdout4.contains("recovered=42 acquired=1 released=1"));
}

#[test]
fn e2e_blackbox_test_rejects_opaque_pub_field_access() {
    let dir = std::env::temp_dir().join(format!("tky_e2e_bb_vis_{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(dir.join("dom")).unwrap();
    fs::write(dir.join("tky.mod"), "module \"vis_demo\"\nversion \"0.1.0\"\n").unwrap();
    fs::write(dir.join("dom/tky.pkg"), "is_main false\n").unwrap();
    fs::write(
        dir.join("dom/amount.tky"),
        "pub record Amount { cents : Int }\npub fn make x = Amount { cents = x }\n",
    )
    .unwrap();
    fs::write(
        dir.join("dom/amount_test.tky"),
        "test \"illegal field access\" =\n  let a = @dom.make 10\n  @test.assertEq a.cents 10\n",
    )
    .unwrap();

    let err = cmd_test(&dir).unwrap_err();
    let _ = fs::remove_dir_all(&dir);
    assert!(
        err.contains("opaque `pub` record"),
        "expected opaque pub record error, got: {}",
        err
    );
}

#[test]
fn e2e_wasm_jspi_demo_all_five_behaviors() {
    let demo_dir = repo_root().join("examples/wasm_jspi_demo");

    cmd_check(&demo_dir).expect("tky check examples/wasm_jspi_demo should succeed");

    let built = cmd_build_wasm(&demo_dir).expect("tky build --target wasm should succeed");
    assert!(built.wasm_path.is_file(), "wasm file must exist");
    assert!(built.mjs_path.is_file(), "mjs wrapper must exist");
    assert!(built.dts_path.is_file(), "d.ts declaration must exist");
    assert!(built.wasm_size_bytes > 0, "wasm binary must be non-empty");

    // 1. Execute via `tky run --target wasm`
    let code = cmd_run_wasm(&demo_dir, &[]).expect("tky run --target wasm should succeed");
    assert_eq!(code, 0, "wasm_jspi_demo main must exit 0 with 0 leaks");

    // 2. Execute standalone JS/TS consumer verification script on Node v26 JSPI
    let node = find_node_bin();
    let script = demo_dir.join("verify_js_consumer.mjs");
    let out = Command::new(&node)
        .arg(&script)
        .output()
        .expect("run verify_js_consumer.mjs via node");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        out.status.success(),
        "verify_js_consumer.mjs failed:\nstdout={}\nstderr={}",
        stdout,
        stderr
    );
    assert!(
        stdout.contains("[JS-CONSUMER OK]") && stdout.contains("liveAllocations=0n"),
        "unexpected verify_js_consumer.mjs output: {}",
        stdout
    );
}
