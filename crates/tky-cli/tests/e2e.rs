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

fn count_ident_occurrences(source: &str, ident: &str) -> usize {
    let bytes = source.as_bytes();
    let needle = ident.as_bytes();
    if needle.is_empty() || bytes.len() < needle.len() {
        return 0;
    }
    let is_ident_char = |b: u8| b.is_ascii_alphanumeric() || b == b'_' || b == b'$';
    let mut count = 0;
    let mut i = 0;
    while i + needle.len() <= bytes.len() {
        if &bytes[i..i + needle.len()] == needle {
            let before_ok = i == 0 || !is_ident_char(bytes[i - 1]);
            let after_ok =
                i + needle.len() == bytes.len() || !is_ident_char(bytes[i + needle.len()]);
            if before_ok && after_ok {
                count += 1;
            }
        }
        i += 1;
    }
    count
}

fn assert_js_or_dts_zero_unused(label: &str, src: &str) {
    // 1. Check all ES module imports (default and named, single- or multi-line)
    let mut import_buf = String::new();
    let mut in_import = false;
    let mut imported_names: Vec<String> = Vec::new();
    let mut non_import_lines: Vec<&str> = Vec::new();

    for line in src.lines() {
        let trimmed = line.trim();
        if !in_import && trimmed.starts_with("import ") {
            in_import = true;
            import_buf.clear();
            import_buf.push_str(trimmed);
            import_buf.push(' ');
            if trimmed.contains(" from ") && trimmed.ends_with(';') {
                in_import = false;
                extract_import_bindings(&import_buf, &mut imported_names);
            }
        } else if in_import {
            import_buf.push_str(trimmed);
            import_buf.push(' ');
            if trimmed.contains(" from ") && trimmed.ends_with(';') {
                in_import = false;
                extract_import_bindings(&import_buf, &mut imported_names);
            }
        } else {
            non_import_lines.push(line);
        }
    }

    let body_without_imports = non_import_lines.join("\n");
    for name in &imported_names {
        let refs = count_ident_occurrences(&body_without_imports, name);
        assert!(
            refs > 0,
            "{}: unused import `{}`",
            label,
            name
        );
    }

    // 2. Check all top-level non-exported declarations (const/let/function/class)
    for line in &non_import_lines {
        if line.starts_with(' ') || line.starts_with('\t') || line.starts_with("//") {
            continue;
        }
        let trimmed = line.trim();
        if trimmed.starts_with("export ") {
            continue;
        }
        if let Some(rest) = trimmed
            .strip_prefix("const ")
            .or_else(|| trimmed.strip_prefix("let "))
            .or_else(|| trimmed.strip_prefix("function "))
            .or_else(|| trimmed.strip_prefix("class "))
        {
            let rest = rest.trim_start();
            if let Some(destructured) = rest.strip_prefix('{') {
                if let Some(end) = destructured.find('}') {
                    for part in destructured[..end].split(',') {
                        let binding = part
                            .split(':')
                            .next_back()
                            .unwrap_or("")
                            .trim()
                            .split('=')
                            .next()
                            .unwrap_or("")
                            .trim();
                        if !binding.is_empty() && !binding.starts_with('_') {
                            let refs = count_ident_occurrences(&body_without_imports, binding);
                            assert!(
                                refs > 1,
                                "{}: unreferenced top-level declaration `{}`",
                                label,
                                binding
                            );
                        }
                    }
                }
            } else {
                let ident: String = rest
                    .chars()
                    .take_while(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '$')
                    .collect();
                if !ident.is_empty() && !ident.starts_with('_') {
                    let refs = count_ident_occurrences(&body_without_imports, &ident);
                    assert!(
                        refs > 1,
                        "{}: unreferenced top-level declaration `{}`",
                        label,
                        ident
                    );
                }
            }
        }
    }
}

fn extract_import_bindings(stmt: &str, out: &mut Vec<String>) {
    let Some(after_import) = stmt.strip_prefix("import ") else {
        return;
    };
    let Some((clause, _)) = after_import.split_once(" from ") else {
        return;
    };
    let clause = clause.trim();
    if let Some(brace_start) = clause.find('{') {
        let before = clause[..brace_start].trim().trim_end_matches(',').trim();
        if !before.is_empty() {
            out.push(before.to_string());
        }
        if let Some(brace_end) = clause.find('}') {
            for item in clause[brace_start + 1..brace_end].split(',') {
                let item = item.trim();
                if item.is_empty() {
                    continue;
                }
                let local = item
                    .split_once(" as ")
                    .map(|(_, alias)| alias)
                    .unwrap_or(item)
                    .trim();
                if !local.is_empty() {
                    out.push(local.to_string());
                }
            }
        }
    } else if !clause.is_empty() {
        out.push(clause.to_string());
    }
}

#[test]
fn e2e_wasm_generated_js_dts_zero_unused_code() {
    let demo_dir = repo_root().join("examples/wasm_jspi_demo");
    let built = cmd_build_wasm(&demo_dir).expect("tky build --target wasm should succeed");

    let mjs = fs::read_to_string(&built.mjs_path).expect("read generated .mjs");
    let dts = fs::read_to_string(&built.dts_path).expect("read generated .d.ts");
    let consumer = fs::read_to_string(demo_dir.join("verify_js_consumer.mjs"))
        .expect("read verify_js_consumer.mjs");

    assert_js_or_dts_zero_unused("wasm_jspi_demo.mjs", &mjs);
    assert_js_or_dts_zero_unused("wasm_jspi_demo.d.ts", &dts);
    assert_js_or_dts_zero_unused("verify_js_consumer.mjs", &consumer);

    for forbidden in [
        "TKY_OBJ_CLOSURE",
        "TKY_OBJ_FIBER",
        "TKY_OBJ_LAYER",
        "TKY_OBJ_REF",
        "TkyTaggedError",
    ] {
        assert!(
            !mjs.contains(forbidden),
            "generated .mjs must not contain unused `{}`",
            forbidden
        );
    }
    assert!(
        !dts.contains("TkyTaggedError"),
        "generated .d.ts must not contain unreferenced `TkyTaggedError`"
    );
}

#[test]
fn e2e_wasm_minimal_pure_project_zero_unused_code() {
    let dir = std::env::temp_dir().join(format!("tky_e2e_wasm_minimal_{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    #[cfg(unix)]
    {
        let repo_nm = repo_root().join("node_modules");
        if repo_nm.is_dir() {
            let _ = std::os::unix::fs::symlink(&repo_nm, dir.join("node_modules"));
        }
    }
    fs::write(dir.join("tky.mod"), "module \"pure_min\"\nversion \"0.1.0\"\n").unwrap();
    fs::write(dir.join("tky.pkg"), "is_main true\n").unwrap();
    fs::write(
        dir.join("main.tky"),
        r#"
pub fn add : Int -> Int -> Int
pub fn add x y = x + y

pub fn main () =
  let res = add 20 22
  @test.assertEq res 42
"#,
    )
    .unwrap();

    let built = cmd_build_wasm(&dir).expect("tky build --target wasm on minimal pure project");
    let mjs = fs::read_to_string(&built.mjs_path).expect("read minimal .mjs");
    let dts = fs::read_to_string(&built.dts_path).expect("read minimal .d.ts");

    assert_js_or_dts_zero_unused("pure_min.mjs", &mjs);
    assert_js_or_dts_zero_unused("pure_min.d.ts", &dts);

    assert!(
        mjs.contains("import { Effect } from \"effect\";"),
        "minimal .mjs should import only Effect from effect"
    );
    assert!(
        dts.contains("import { Effect } from \"effect\";"),
        "minimal .d.ts should import only Effect from effect"
    );

    for forbidden in [
        "SlabView",
        "slabHelpers",
        "TKY_OBJ_SLAB",
        "TKY_OBJ_ERROR",
        "ERROR_META",
        "ERROR_CLASSES",
        "CAP_META",
        "TkyTaggedError",
        "capabilities",
    ] {
        assert!(
            !mjs.contains(forbidden),
            "minimal pure .mjs must omit `{}`",
            forbidden
        );
    }

    for forbidden in ["SlabView", "TkyTaggedError", "capabilities", "Layer", "Scope"] {
        assert!(
            !dts.contains(forbidden),
            "minimal pure .d.ts must omit `{}`",
            forbidden
        );
    }

    let code = cmd_run_wasm(&dir, &[]).expect("run minimal pure wasm project");
    let _ = fs::remove_dir_all(&dir);
    assert_eq!(code, 0, "minimal pure wasm project must exit 0");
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
fn e2e_mir_dce_omits_unreachable_helper_from_c11_in_main_mode() {
    let dir = std::env::temp_dir().join(format!("tky_e2e_mir_dce_{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(dir.join("lib")).unwrap();
    fs::create_dir_all(dir.join("app")).unwrap();
    fs::write(dir.join("tky.mod"), "module \"dce_demo\"\nversion \"0.1.0\"\n").unwrap();
    fs::write(dir.join("lib/tky.pkg"), "is_main false\n").unwrap();
    fs::write(
        dir.join("lib/helpers.tky"),
        r#"
pub fn reachableHelper : Int -> Int
pub fn reachableHelper x = x + 1

pub fn unreachableHelper : Int -> Int
pub fn unreachableHelper x =
  let f = \y -> y * 2
  f x
"#,
    )
    .unwrap();
    fs::write(
        dir.join("app/tky.pkg"),
        "is_main true\nimport {\n  \"dce_demo/lib\" as @lib\n}\n",
    )
    .unwrap();
    fs::write(
        dir.join("app/main.tky"),
        r#"
pub fn main () =
  let v = @lib.reachableHelper 41
  @test.assertEq v 42
"#,
    )
    .unwrap();

    let built = cmd_build(&dir).expect("tky build should succeed in Main mode");
    let c_src = fs::read_to_string(&built.c_source).expect("read generated C11 source");
    let c_hdr = fs::read_to_string(&built.c_header).expect("read generated C11 header");

    let run = Command::new(&built.binary_path)
        .output()
        .expect("run dce_demo binary");
    let _ = fs::remove_dir_all(&dir);

    assert!(
        run.status.success(),
        "dce_demo binary failed: {}",
        String::from_utf8_lossy(&run.stderr)
    );
    assert!(
        c_src.contains("reachableHelper"),
        "reachableHelper must be present in generated C11"
    );
    assert!(
        !c_src.contains("unreachableHelper") && !c_hdr.contains("unreachableHelper"),
        "unreachableHelper must be stripped by MIR DCE from generated C11 in Main mode"
    );
}

#[test]
fn e2e_ibex_sideload_demo_no_node() {
    let demo_dir = repo_root().join("examples/ibex_sideload_demo");
    let built = cmd_build(&demo_dir).expect("tky build examples/ibex_sideload_demo must succeed");
    assert!(built.binary_path.is_file());

    // Run with Node.js completely absent from PATH
    let out = Command::new(&built.binary_path)
        .env("PATH", "/usr/bin:/bin")
        .output()
        .expect("run ibex_sideload_demo binary");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        out.status.success(),
        "ibex_sideload_demo failed (code={:?}): stdout={}\nstderr={}",
        out.status.code(),
        stdout,
        stderr
    );
    assert!(
        stdout.contains("[TKY-CAP-CALLBACK] AuditTrail.logQuote total=280"),
        "stdout={}",
        stdout
    );
    assert!(
        stdout.contains("[1] zero-copy IBSL v1 + Layer callback quote=280"),
        "stdout={}",
        stdout
    );
    assert!(
        stdout.contains("[2] CapSec blocked ambient process.env:"),
        "stdout={}",
        stdout
    );
    assert!(
        stdout.contains("[3] CapSec blocked ungranted SecretVault:"),
        "stdout={}",
        stdout
    );
    assert!(
        stdout.contains("[4] CapSec blocked ungranted Clock:"),
        "stdout={}",
        stdout
    );

    // Verify non-TS parallel_demo does not pull in Ibex
    let parallel_dir = repo_root().join("examples/parallel_demo");
    let p_built = cmd_build(&parallel_dir).expect("tky build examples/parallel_demo must succeed");
    let p_src = fs::read_to_string(&p_built.c_source).unwrap();
    assert!(!p_src.contains("tky_ibex_call"));
    let p_size = fs::metadata(&p_built.binary_path).unwrap().len();
    let i_size = fs::metadata(&built.binary_path).unwrap().len();
    assert!(
        p_size < i_size / 10,
        "non-TS binary ({p_size} B) should not link Ibex ({i_size} B)"
    );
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

#[test]
fn e2e_effect_stdlib_demo_c11_cranelift_and_wasm() {
    let demo = repo_root().join("examples/effect_stdlib_demo");

    // 1. C11 backend (1 worker and 4 workers, asserting 0 leaks on exit)
    let c_built = cmd_build(&demo).expect("C11 build of effect_stdlib_demo");
    for workers in ["1", "4"] {
        let out = Command::new(&c_built.binary_path)
            .env("TKY_WORKERS", workers)
            .output()
            .expect("run C11 effect_stdlib_demo");
        assert!(
            out.status.success(),
            "C11 effect_stdlib_demo (TKY_WORKERS={}) failed: stderr={}",
            workers,
            String::from_utf8_lossy(&out.stderr)
        );
        let stdout = String::from_utf8_lossy(&out.stdout);
        assert!(
            stdout.contains("=== All Phase 4 demos passed ==="),
            "C11 unexpected stdout: {}",
            stdout
        );
    }

    // 2. Cranelift backend (4 workers, asserting 0 leaks on exit)
    let cl_built = cmd_build_cranelift(&demo).expect("Cranelift build of effect_stdlib_demo");
    let cl_out = Command::new(&cl_built.binary_path)
        .env("TKY_WORKERS", "4")
        .output()
        .expect("run Cranelift effect_stdlib_demo");
    assert!(
        cl_out.status.success(),
        "Cranelift effect_stdlib_demo failed: stderr={}",
        String::from_utf8_lossy(&cl_out.stderr)
    );
    let cl_stdout = String::from_utf8_lossy(&cl_out.stdout);
    assert!(
        cl_stdout.contains("=== All Phase 4 demos passed ==="),
        "Cranelift unexpected stdout: {}",
        cl_stdout
    );

    // 3. Wasm JSPI backend on Node v26 + effect@4.1.5 (asserting liveAllocations == 0)
    let wasm_built = cmd_build_wasm(&demo).expect("Wasm build of effect_stdlib_demo");
    let node_bin = find_node_bin();
    let probe = format!(
        "import {{ loadModule }} from {:?}; \
         const mod = await loadModule(); \
         await mod.fn.main(); \
         const leaks = mod.liveAllocations(); \
         if (leaks !== 0n) {{ console.error('WASM LEAK:', leaks); process.exit(2); }}",
        wasm_built.mjs_path.to_str().unwrap()
    );
    let wasm_out = Command::new(&node_bin)
        .arg("--input-type=module")
        .arg("-e")
        .arg(&probe)
        .current_dir(repo_root())
        .output()
        .expect("run Wasm effect_stdlib_demo in Node");
    assert!(
        wasm_out.status.success(),
        "Wasm JSPI effect_stdlib_demo failed: stdout={} stderr={}",
        String::from_utf8_lossy(&wasm_out.stdout),
        String::from_utf8_lossy(&wasm_out.stderr)
    );
    let wasm_stdout = String::from_utf8_lossy(&wasm_out.stdout);
    assert!(
        wasm_stdout.contains("=== All Phase 4 demos passed ==="),
        "Wasm unexpected stdout: {}",
        wasm_stdout
    );
}
