//! Standalone zero-`tky-*`-dependency Cranelift native object bridge.
//!
//! Accepts a JSON-encoded `MirWireProgram` and emits a native host `.o` object file
//! directly via Cranelift + `object::write::Object`.

mod lower;
mod obj_emit;
pub mod wire;

use crate::lower::ProgramCompiler;
use crate::obj_emit::NativeObjectEmitter;
use crate::wire::MirWireProgram;
use cranelift_codegen::settings::{self, Configurable};
use std::cell::RefCell;
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::c_char;
use std::path::Path;
use target_lexicon::Triple;

thread_local! {
    static LAST_RESULT: RefCell<CString> = RefCell::new(CString::default());
}

fn set_last_result(msg: &str) -> *const c_char {
    let clean = msg.replace('\0', " ");
    let cstr = CString::new(clean).unwrap_or_default();
    LAST_RESULT.with(|cell| {
        let mut slot = cell.borrow_mut();
        *slot = cstr;
        slot.as_ptr()
    })
}

/// Compile a parsed `MirWireProgram` directly to a native host `.o` object file.
pub fn emit_object(program: &MirWireProgram, object_path: &Path) -> Result<usize, String> {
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
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("failed to create {}: {}", parent.display(), e))?;
        }
    }
    fs::write(object_path, &bytes)
        .map_err(|e| format!("failed to write object {}: {}", object_path.display(), e))?;
    Ok(bytes.len())
}

/// Parse a `MirWireProgram` JSON string and emit a native host `.o` object file at `object_path`.
pub fn emit_object_from_json(mir_json: &str, object_path: &Path) -> Result<usize, String> {
    let program: MirWireProgram =
        serde_json::from_str(mir_json).map_err(|e| format!("invalid MirWireProgram JSON: {}", e))?;
    emit_object(&program, object_path)
}

/// C ABI entry point compatible with Tsukuyomi FFI:
/// `pub foreign rust "tky_cranelift_emit_object_cstr" fn emitObjectJson : String -> String -> String`
///
/// Returns a pointer to `""` on success, or a thread-local NUL-terminated error message on failure.
///
/// # Safety
/// Both `mir_json` and `object_path` must be valid NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn tky_cranelift_emit_object_cstr(
    mir_json: *const c_char,
    object_path: *const c_char,
) -> *const c_char {
    if mir_json.is_null() || object_path.is_null() {
        return set_last_result("tky_cranelift_emit_object_cstr: null pointer argument");
    }
    let json_str = match CStr::from_ptr(mir_json).to_str() {
        Ok(s) => s,
        Err(e) => return set_last_result(&format!("invalid UTF-8 in mir_json: {}", e)),
    };
    let path_str = match CStr::from_ptr(object_path).to_str() {
        Ok(s) => s,
        Err(e) => return set_last_result(&format!("invalid UTF-8 in object_path: {}", e)),
    };
    match emit_object_from_json(json_str, Path::new(path_str)) {
        Ok(_) => set_last_result(""),
        Err(err) => set_last_result(&err),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::process::Command;

    fn build_runtime_staticlib(tmp_dir: &Path) -> PathBuf {
        let csrc_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .expect("crates dir")
            .join("tky-runtime/csrc");
        let rt_c = csrc_dir.join("tky_rt.c");
        let ctx_s = csrc_dir.join("tky_ctx_switch.S");
        let rt_o = tmp_dir.join("tky_rt.o");
        let ctx_o = tmp_dir.join("tky_ctx_switch.o");
        let rt_a = tmp_dir.join("libtky_rt.a");

        let cc = Command::new("/usr/bin/clang")
            .args([
                "-std=c11",
                "-O2",
                "-Wall",
                "-Wextra",
                "-Werror=unused-variable",
                "-Werror=unused-label",
                "-Werror=unused-function",
                "-c",
            ])
            .arg(format!("-I{}", csrc_dir.display()))
            .arg(&rt_c)
            .arg("-o")
            .arg(&rt_o)
            .output()
            .expect("compile tky_rt.c");
        assert!(
            cc.status.success(),
            "clang tky_rt.c failed:\n{}",
            String::from_utf8_lossy(&cc.stderr)
        );

        let asm = Command::new("/usr/bin/clang")
            .args(["-c"])
            .arg(&ctx_s)
            .arg("-o")
            .arg(&ctx_o)
            .output()
            .expect("assemble tky_ctx_switch.S");
        assert!(
            asm.status.success(),
            "clang tky_ctx_switch.S failed:\n{}",
            String::from_utf8_lossy(&asm.stderr)
        );

        let ar = Command::new("/usr/bin/ar")
            .args(["rcs"])
            .arg(&rt_a)
            .arg(&rt_o)
            .arg(&ctx_o)
            .output()
            .expect("archive libtky_rt.a");
        assert!(
            ar.status.success(),
            "ar failed:\n{}",
            String::from_utf8_lossy(&ar.stderr)
        );
        rt_a
    }

    #[test]
    fn c_abi_emits_object_links_with_tky_rt_and_runs_zero_leaks() {
        let tmp_dir = std::env::temp_dir().join(format!(
            "tky_cranelift_bridge_test_{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).expect("create tmp_dir");

        let rt_a = build_runtime_staticlib(&tmp_dir);
        let obj_path = tmp_dir.join("bridge_hello.o");
        let bin_path = tmp_dir.join("bridge_hello");

        // MIR program that:
        // 1. Prints "BRIDGE_RAW:" via @io.print (no trailing newline)
        // 2. Runs @proc.capture "/bin/echo" ["cranelift_ok"]
        // 3. Extracts exit code (field 0) and stdout (field 1), prints them, returns Unit
        let mir_json = r#"{
          "module_name": "bridge_hello",
          "entry_fn": "tky_bridge_main",
          "functions": [
            {
              "symbol": "tky_bridge_main",
              "params": [],
              "locals_count": 12,
              "ret_local": 11,
              "body": [
                { "op": "ConstString", "dst": 0, "value": "BRIDGE_RAW:" },
                { "op": "CallBuiltin", "dst": 1, "builtin": "IoPrint", "args": [0] },
                { "op": "ConstString", "dst": 2, "value": "/bin/echo" },
                { "op": "ConstString", "dst": 3, "value": "cranelift_ok" },
                { "op": "MakeList", "dst": 4, "elems": [3] },
                { "op": "CallBuiltin", "dst": 5, "builtin": "ProcCapture", "args": [2, 4] },
                { "op": "BoxGet", "dst": 6, "target": 5, "index": 0 },
                { "op": "BoxGet", "dst": 7, "target": 5, "index": 1 },
                { "op": "CallBuiltin", "dst": 8, "builtin": "IntToString", "args": [6] },
                { "op": "Binary", "dst": 9, "binop": "Concat", "lhs": 8, "rhs": 7 },
                { "op": "CallBuiltin", "dst": 10, "builtin": "IoPrint", "args": [9] },
                { "op": "ConstUnit", "dst": 11 }
              ]
            }
          ]
        }"#;

        let c_json = CString::new(mir_json).expect("c_json");
        let c_obj = CString::new(obj_path.to_str().expect("obj_path")).expect("c_obj");
        let err_ptr = unsafe { tky_cranelift_emit_object_cstr(c_json.as_ptr(), c_obj.as_ptr()) };
        let err_msg = unsafe { CStr::from_ptr(err_ptr) }.to_str().expect("utf8 err");
        assert!(err_msg.is_empty(), "expected empty error, got: {}", err_msg);
        assert!(obj_path.is_file(), "object file must exist");

        let link = Command::new("/usr/bin/clang")
            .arg(&obj_path)
            .arg(&rt_a)
            .arg("-lpthread")
            .arg("-o")
            .arg(&bin_path)
            .output()
            .expect("link binary");
        assert!(
            link.status.success(),
            "link failed:\n{}",
            String::from_utf8_lossy(&link.stderr)
        );

        let run = Command::new(&bin_path).output().expect("run binary");
        let stdout = String::from_utf8_lossy(&run.stdout);
        let stderr = String::from_utf8_lossy(&run.stderr);
        assert!(
            run.status.success(),
            "binary failed (code={:?}):\nstdout:\n{}\nstderr:\n{}",
            run.status.code(),
            stdout,
            stderr
        );
        assert_eq!(stdout, "BRIDGE_RAW:0cranelift_ok\n");
        assert!(
            !stderr.contains("PERCEUS RC LEAK"),
            "unexpected Perceus RC leak:\n{}",
            stderr
        );

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn c_abi_reports_invalid_json_error() {
        let c_json = CString::new("{ not valid json").expect("c_json");
        let c_obj = CString::new("/tmp/never_written.o").expect("c_obj");
        let err_ptr = unsafe { tky_cranelift_emit_object_cstr(c_json.as_ptr(), c_obj.as_ptr()) };
        let err_msg = unsafe { CStr::from_ptr(err_ptr) }.to_str().expect("utf8 err");
        assert!(
            err_msg.contains("invalid MirWireProgram JSON"),
            "expected JSON parse error, got: {}",
            err_msg
        );
    }
}
