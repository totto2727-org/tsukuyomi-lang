use serde_json::{json, Value};
use std::fs;
use std::io::{BufReader, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use tky_cli::{
    cmd_build, cmd_build_cranelift, cmd_build_wasm, cmd_build_with_options, cmd_check, cmd_prove,
    cmd_run_wasm, cmd_test, find_node_bin,
};
use tky_lsp::protocol::{path_to_uri, read_message, uri_to_path, write_message};
use tky_runtime::{runtime_include_dir, runtime_lib_path};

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

fn ensure_advanced_demo_rust_helper(demo_dir: &std::path::Path) {
    let manifest = demo_dir.join("rust_helper/Cargo.toml");
    let st = Command::new("/Users/totto2727/.cargo/bin/cargo")
        .args(["build", "--release", "--manifest-path"])
        .arg(&manifest)
        .status()
        .expect("build rust_helper staticlib");
    assert!(st.success(), "failed to build rust_helper staticlib");
}

#[test]
fn e2e_advanced_demo_prove_and_run() {
    let demo_dir = repo_root().join("examples/advanced_demo");
    ensure_advanced_demo_rust_helper(&demo_dir);

    let report = cmd_prove(&demo_dir).expect("tky prove examples/advanced_demo must succeed");
    assert!(report.all_passed());
    assert!(report.contracts.len() >= 3);
    assert_eq!(report.flows.len(), 1);
    assert!(report.flows[0].summary.contains("PROVED"));

    let built = cmd_build(&demo_dir).expect("tky build examples/advanced_demo must succeed");
    let out = Command::new(&built.binary_path)
        .output()
        .expect("run advanced_demo binary");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        out.status.success(),
        "advanced_demo failed (code={:?}): stdout={}\nstderr={}",
        out.status.code(),
        stdout,
        stderr
    );
    assert!(stdout.contains("remaining=750"), "stdout={}", stdout);
    assert!(stdout.contains("c_checksum=52"), "stdout={}", stdout);
    assert!(stdout.contains("rust_weighted_sum=241"), "stdout={}", stdout);
}

#[test]
fn e2e_emit_header_c_host_calls_tky_abi() {
    let demo_dir = repo_root().join("examples/advanced_demo");
    ensure_advanced_demo_rust_helper(&demo_dir);

    let built = cmd_build_with_options(&demo_dir, true).expect("tky build --emit-header must succeed");
    let abi_header = built.abi_header.expect("abi_header should be emitted");
    let static_archive = built.static_archive.expect("static_archive should be emitted");
    assert!(abi_header.is_file());
    assert!(static_archive.is_file());

    let host_dir = std::env::temp_dir().join(format!("tky_c_host_{}", std::process::id()));
    let _ = fs::remove_dir_all(&host_dir);
    fs::create_dir_all(&host_dir).unwrap();

    let main_c = host_dir.join("main.c");
    let host_bin = host_dir.join("c_host_app");
    let abi_hdr_name = abi_header.file_name().unwrap().to_str().unwrap();
    let c_code = format!(
        r#"#include "{abi_hdr_name}"
#include <stdio.h>
#include <string.h>
#include <inttypes.h>

static TkyStatus host_entry(TkyFiberCtx* ctx, const TkyEnv* env, TkyOutcome* out) {{
    TkyOutcome res1 = {{ tky_unit() }};
    TkyStatus st = tky_export_debitBalance(ctx, env, tky_int(1000), tky_int(250), &res1);
    if (st != TKY_DONE_OK || res1.value.i64 != 750) {{
        fprintf(stderr, "debitBalance failed: st=%d val=%" PRId64 "\n", st, res1.value.i64);
        return TKY_DONE_ERR;
    }}

    TkyOutcome res2 = {{ tky_unit() }};
    st = tky_export_computeChecksumFromTarget(ctx, env, tky_int(21), &res2);
    if (st != TKY_DONE_OK || res2.value.i64 != 52) {{
        fprintf(stderr, "computeChecksumFromTarget failed: st=%d val=%" PRId64 "\n", st, res2.value.i64);
        return TKY_DONE_ERR;
    }}

    printf("C_HOST_OK debit=%" PRId64 " checksum=%" PRId64 "\n", res1.value.i64, res2.value.i64);
    out->value = tky_unit();
    return TKY_DONE_OK;
}}

int main(void) {{
    int rc = tky_runtime_run(host_entry);
    int64_t leaks = tky_live_allocations();
    if (rc != 0 || leaks != 0) {{
        fprintf(stderr, "C host failed: rc=%d leaks=%" PRId64 "\n", rc, leaks);
        return 1;
    }}
    return 0;
}}
"#
    );
    fs::write(&main_c, c_code).unwrap();

    let rust_lib = demo_dir.join("rust_helper/target/release/librust_helper.a");
    let compile = Command::new("/usr/bin/clang")
        .args(["-std=c11", "-O2"])
        .arg(format!("-I{}", runtime_include_dir().display()))
        .arg(format!("-I{}", abi_header.parent().unwrap().display()))
        .arg(&main_c)
        .arg(&static_archive)
        .arg(&rust_lib)
        .arg(runtime_lib_path())
        .arg("-lpthread")
        .arg("-o")
        .arg(&host_bin)
        .output()
        .expect("compile C host binary");
    assert!(
        compile.status.success(),
        "C host clang failed:\n{}",
        String::from_utf8_lossy(&compile.stderr)
    );

    let run = Command::new(&host_bin).output().expect("run C host binary");
    let stdout = String::from_utf8_lossy(&run.stdout);
    let stderr = String::from_utf8_lossy(&run.stderr);
    let _ = fs::remove_dir_all(&host_dir);
    assert!(
        run.status.success(),
        "C host failed: stdout={}\nstderr={}",
        stdout,
        stderr
    );
    assert!(stdout.contains("C_HOST_OK debit=750 checksum=52"), "stdout={}", stdout);
}

#[test]
fn e2e_cranelift_parallel_demo_1_and_4_workers() {
    let demo_dir = repo_root().join("examples/parallel_demo");
    let built = cmd_build_cranelift(&demo_dir).expect("tky build --backend cranelift should succeed");
    assert!(built.object_path.is_file());
    assert!(built.binary_path.is_file());
    assert!(built.object_size_bytes > 0);

    let out1 = Command::new(&built.binary_path)
        .env("TKY_WORKERS", "1")
        .output()
        .expect("run cranelift binary with TKY_WORKERS=1");
    let stdout1 = String::from_utf8_lossy(&out1.stdout);
    let stderr1 = String::from_utf8_lossy(&out1.stderr);
    assert!(
        out1.status.success(),
        "Cranelift TKY_WORKERS=1 failed: stdout={}\nstderr={}",
        stdout1,
        stderr1
    );
    assert!(stdout1.contains("[Demo B] auto-yield fib(31)=1346269 interleaved_ticks_before_A_done=20"));
    assert!(stdout1.contains("worker_ids=[1,1,1,1]"));
    assert!(stdout1.contains("recovered=42 acquired=1 released=1"));

    let out4 = Command::new(&built.binary_path)
        .env("TKY_WORKERS", "4")
        .output()
        .expect("run cranelift binary with TKY_WORKERS=4");
    let stdout4 = String::from_utf8_lossy(&out4.stdout);
    let stderr4 = String::from_utf8_lossy(&out4.stderr);
    assert!(
        out4.status.success(),
        "Cranelift TKY_WORKERS=4 failed: stdout={}\nstderr={}",
        stdout4,
        stderr4
    );
    assert!(stdout4.contains("[Demo C] parallel_cpu total=5391076"));
    assert!(stdout4.contains("recovered=42 acquired=1 released=1"));
}

#[test]
fn e2e_lsp_stdio_pipe_hover_definition_and_diagnostics() {
    let demo = repo_root().join("examples/parallel_demo");
    let main_file = demo.join("cmd/main/main.tky");
    let amount_file = demo.join("domain/amount.tky");
    let main_src = fs::read_to_string(&main_file).expect("read main.tky");

    let (make_amt_line, make_amt_col) = main_src
        .lines()
        .enumerate()
        .find_map(|(i, l)| l.find("@dom.makeAmount").map(|c| (i as u32, (c + 6) as u32)))
        .expect("find @dom.makeAmount");

    let mut child = Command::new(env!("CARGO_BIN_EXE_tky"))
        .arg("lsp")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn `tky lsp`");

    {
        let mut stdin = child.stdin.take().expect("stdin");
        let send = |stdin: &mut std::process::ChildStdin, msg: Value| {
            write_message(stdin, &msg).expect("write JSON-RPC to tky lsp");
        };
        send(&mut stdin, json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {} }));
        send(&mut stdin, json!({ "jsonrpc": "2.0", "method": "initialized", "params": {} }));
        send(
            &mut stdin,
            json!({
                "jsonrpc": "2.0",
                "method": "textDocument/didOpen",
                "params": {
                    "textDocument": {
                        "uri": path_to_uri(&main_file),
                        "languageId": "tsukuyomi",
                        "version": 1,
                        "text": main_src
                    }
                }
            }),
        );
        send(
            &mut stdin,
            json!({
                "jsonrpc": "2.0",
                "id": 2,
                "method": "textDocument/hover",
                "params": {
                    "textDocument": { "uri": path_to_uri(&main_file) },
                    "position": { "line": make_amt_line, "character": make_amt_col }
                }
            }),
        );
        send(
            &mut stdin,
            json!({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "textDocument/definition",
                "params": {
                    "textDocument": { "uri": path_to_uri(&main_file) },
                    "position": { "line": make_amt_line, "character": make_amt_col }
                }
            }),
        );
        send(&mut stdin, json!({ "jsonrpc": "2.0", "id": 4, "method": "shutdown", "params": null }));
        send(&mut stdin, json!({ "jsonrpc": "2.0", "method": "exit", "params": null }));
        stdin.flush().expect("flush stdin");
    }

    let stdout = child.stdout.take().expect("stdout");
    let mut reader = BufReader::new(stdout);
    let mut msgs = Vec::new();
    while let Some(m) = read_message(&mut reader).expect("read JSON-RPC from tky lsp") {
        msgs.push(m);
    }

    let status = child.wait().expect("wait for tky lsp");
    assert!(status.success(), "tky lsp should exit 0");

    let hover = msgs.iter().find(|m| m.get("id") == Some(&json!(2))).expect("hover resp");
    let hover_val = hover["result"]["contents"]["value"].as_str().unwrap();
    assert!(
        hover_val.contains("pub fn makeAmount : Int -> Amount ! [InvalidAmount]"),
        "unexpected stdio hover: {}",
        hover_val
    );

    let def = msgs.iter().find(|m| m.get("id") == Some(&json!(3))).expect("def resp");
    let def_path = uri_to_path(def["result"]["uri"].as_str().unwrap()).unwrap();
    assert_eq!(
        fs::canonicalize(&def_path).unwrap(),
        fs::canonicalize(&amount_file).unwrap()
    );
}
