//! Standalone zero-`tky-*`-dependency Cranelift native object bridge.
//!
//! Accepts a JSON-encoded `MirWireProgram` and emits a native host `.o` object file
//! directly via Cranelift + `object::write::Object`.

mod fast_lower;
mod lower;
mod obj_emit;
mod simd_lower;
pub mod wire;

use crate::lower::ProgramCompiler;
use crate::obj_emit::NativeObjectEmitter;
use crate::wire::MirWireProgram;
use cranelift_codegen::isa::OwnedTargetIsa;
use cranelift_codegen::settings::{self, Configurable};
use std::cell::RefCell;
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::c_char;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use target_lexicon::Triple;

static TMP_SEQ: AtomicU64 = AtomicU64::new(1);

fn write_bytes_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("failed to create {}: {}", parent.display(), e))?;
        }
    }
    let file_name = path
        .file_name()
        .map(|s| s.to_string_lossy())
        .unwrap_or_else(|| "out.o".into());
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_path = path.with_file_name(format!("{}.tmp.{}.{}", file_name, std::process::id(), seq));
    if let Err(e) = fs::write(&tmp_path, bytes) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!(
            "failed to write temp object {}: {}",
            tmp_path.display(),
            e
        ));
    }
    if let Err(e) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!(
            "failed to rename object {} -> {}: {}",
            tmp_path.display(),
            path.display(),
            e
        ));
    }
    Ok(())
}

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

/// Build an `OwnedTargetIsa` and resolved `Triple` for an explicit target `Triple`.
pub fn build_isa_for_triple(triple: &Triple) -> Result<(OwnedTargetIsa, Triple), String> {
    let mut flag_builder = settings::builder();
    flag_builder
        .set("opt_level", "speed")
        .map_err(|e| format!("failed to set opt_level: {}", e))?;
    flag_builder
        .set("is_pic", "true")
        .map_err(|e| format!("failed to set is_pic: {}", e))?;

    let isa_builder = cranelift_codegen::isa::lookup(triple.clone())
        .map_err(|e| format!("target {} unsupported by Cranelift: {}", triple, e))?;
    let isa = isa_builder
        .finish(settings::Flags::new(flag_builder))
        .map_err(|e| format!("failed to build TargetIsa for {}: {}", triple, e))?;
    Ok((isa, triple.clone()))
}

/// Compile a parsed `MirWireProgram` for an explicit target `Triple` (used for cross-target verification).
pub fn emit_object_for_triple(
    program: &MirWireProgram,
    triple: &Triple,
    object_path: &Path,
) -> Result<usize, String> {
    let (isa, resolved_triple) = build_isa_for_triple(triple)?;
    emit_object_with_isa(&isa, &resolved_triple, program, object_path)
}

fn parse_mir_wire_program(mir_json: &str) -> Result<MirWireProgram, String> {
    let mut de = serde_json::Deserializer::from_str(mir_json);
    de.disable_recursion_limit();
    let program = serde::Deserialize::deserialize(&mut de)
        .map_err(|e| format!("invalid MirWireProgram JSON: {}", e))?;
    de.end()
        .map_err(|e| format!("invalid MirWireProgram JSON: {}", e))?;
    Ok(program)
}

/// Parse a `MirWireProgram` JSON string and emit an object file for an explicit target `Triple`.
pub fn emit_object_from_json_for_triple(
    mir_json: &str,
    triple: &Triple,
    object_path: &Path,
) -> Result<usize, String> {
    let program = parse_mir_wire_program(mir_json)?;
    emit_object_for_triple(&program, triple, object_path)
}

/// Build the host `OwnedTargetIsa` and `Triple` once so multi-object compilation reuses it.
pub fn build_host_isa() -> Result<(OwnedTargetIsa, Triple), String> {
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
    Ok((isa, Triple::host()))
}

/// Compile a parsed `MirWireProgram` using a pre-built `OwnedTargetIsa` and `Triple`.
pub fn emit_object_with_isa(
    isa: &OwnedTargetIsa,
    triple: &Triple,
    program: &MirWireProgram,
    object_path: &Path,
) -> Result<usize, String> {
    let mut obj = NativeObjectEmitter::new(triple)?;
    {
        let mut compiler = ProgramCompiler::new(isa, &mut obj);
        compiler.compile_program(program)?;
    }

    let bytes = obj.finish()?;
    write_bytes_atomic(object_path, &bytes)?;
    Ok(bytes.len())
}

/// Compile a parsed `MirWireProgram` directly to a native host `.o` object file.
pub fn emit_object(program: &MirWireProgram, object_path: &Path) -> Result<usize, String> {
    let (isa, triple) = build_host_isa()?;
    emit_object_with_isa(&isa, &triple, program, object_path)
}

/// Parse a `MirWireProgram` JSON string and emit a native host `.o` object file using a pre-built ISA.
pub fn emit_object_from_json_with_isa(
    isa: &OwnedTargetIsa,
    triple: &Triple,
    mir_json: &str,
    object_path: &Path,
) -> Result<usize, String> {
    let program = parse_mir_wire_program(mir_json)?;
    emit_object_with_isa(isa, triple, &program, object_path)
}

/// Parse a `MirWireProgram` JSON string and emit a native host `.o` object file at `object_path`.
pub fn emit_object_from_json(mir_json: &str, object_path: &Path) -> Result<usize, String> {
    let program = parse_mir_wire_program(mir_json)?;
    emit_object(&program, object_path)
}

/// C ABI entry point compatible with Tsukuyomi FFI:
/// `pub foreign rust "tky_cranelift_emit_object_cstr" fn emitObjectJson : String -> String -> String`
///
/// Returns a pointer to `""` on success, or a thread-local NUL-terminated error message on failure.
///
/// # Safety
/// Non-null pointers must refer to valid NUL-terminated C strings. Invalid UTF-8 is rejected.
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

    fn test_tool(env_var: &str, preferred: &str, fallback: &str) -> String {
        if let Ok(v) = std::env::var(env_var) {
            if !v.trim().is_empty() {
                return v;
            }
        }
        if Path::new(preferred).exists() {
            preferred.to_string()
        } else {
            fallback.to_string()
        }
    }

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

        let cc = Command::new(test_tool("CC", "/usr/bin/clang", "clang"))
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

        let asm = Command::new(test_tool("CC", "/usr/bin/clang", "clang"))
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

        let ar = Command::new(test_tool("AR", "/usr/bin/ar", "ar"))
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
        let tmp_dir =
            std::env::temp_dir().join(format!("tky_cranelift_bridge_test_{}", std::process::id()));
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
        let err_msg = unsafe { CStr::from_ptr(err_ptr) }
            .to_str()
            .expect("utf8 err");
        assert!(err_msg.is_empty(), "expected empty error, got: {}", err_msg);
        assert!(obj_path.is_file(), "object file must exist");

        let link = Command::new(test_tool("CC", "/usr/bin/clang", "clang"))
            .arg(&obj_path)
            .arg(&rt_a)
            .arg("-lpthread")
            .arg("-lm")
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
    fn c_abi_rejects_bad_inputs_without_replacing_existing_object() {
        let path = std::env::temp_dir().join(format!("tky-invalid-{}.o", std::process::id()));
        fs::write(&path, b"previous object").expect("write object");
        let object = CString::new(path.as_os_str().as_encoded_bytes()).expect("path");
        let invalid = c"\xff";
        for (json, output, reason) in [
            (std::ptr::null(), object.as_ptr(), "null pointer"),
            (c"{}".as_ptr(), std::ptr::null(), "null pointer"),
            (
                invalid.as_ptr(),
                object.as_ptr(),
                "invalid UTF-8 in mir_json",
            ),
            (
                c"{}".as_ptr(),
                invalid.as_ptr(),
                "invalid UTF-8 in object_path",
            ),
            (
                c"{".as_ptr(),
                object.as_ptr(),
                "invalid MirWireProgram JSON",
            ),
        ] {
            let message = unsafe { CStr::from_ptr(tky_cranelift_emit_object_cstr(json, output)) };
            assert!(message.to_str().expect("UTF-8 error").contains(reason));
            assert_eq!(fs::read(&path).expect("read object"), b"previous object");
        }
        fs::remove_file(path).expect("remove object");
    }

    #[test]
    fn c_abi_reports_invalid_json_error() {
        let c_json = CString::new("{ not valid json").expect("c_json");
        let c_obj = CString::new("/tmp/never_written.o").expect("c_obj");
        let err_ptr = unsafe { tky_cranelift_emit_object_cstr(c_json.as_ptr(), c_obj.as_ptr()) };
        let err_msg = unsafe { CStr::from_ptr(err_ptr) }
            .to_str()
            .expect("utf8 err");
        assert!(
            err_msg.contains("invalid MirWireProgram JSON"),
            "expected JSON parse error, got: {}",
            err_msg
        );
    }

    #[test]
    fn simd_wire_legacy_json_deserializes_with_defaults() {
        let legacy_json = r#"{
          "module_name": "legacy",
          "entry_fn": "",
          "functions": [
            {
              "symbol": "legacy_fn",
              "params": [],
              "locals_count": 1,
              "ret_local": 0,
              "body": [
                { "op": "ConstInt", "dst": 0, "value": 42 }
              ]
            }
          ]
        }"#;
        let program: MirWireProgram =
            serde_json::from_str(legacy_json).expect("legacy json deserializes");
        assert_eq!(program.functions[0].simd_locals_count, 0);
        let tmp_dir =
            std::env::temp_dir().join(format!("tky_cl_legacy_simd_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).expect("create tmp_dir");
        let obj_path = tmp_dir.join("legacy.o");
        let bytes = emit_object(&program, &obj_path).expect("emit legacy obj");
        assert!(bytes > 0);
        let _ = fs::remove_dir_all(&tmp_dir);
    }

    fn simd_all_ops_program_json() -> String {
        let mut stmts = Vec::<String>::new();
        let mut push = |s: String| stmts.push(s);

        // Local map:
        // 0: slab_a (4*2503 = 10012 bytes), 1: slab_b (10012 bytes), 2: out_buf (10012 bytes)
        // 3: const 0, 4: const 4, 5: const 16, 6: const 10012, 7: const 10000 (tail starts at 10000)
        // 8: idx, 9: tmp, 10: overlap_flag, 11: ok_flag, 12: acc, 13: v1, 14: v2, 15: v3
        // 16: s0, 17: s1, 18: s2, 19: s3, 20: shift_amt, 21: bytes_len, 22: tmp_bool, 23: caught_flag
        // 24: err_local, 25: catch_res, 26: bad_off, 27: ret_unit, 28: sep, 29: acc_str
        // SIMD locals: 0..10
        push(r#"{"op":"ConstInt","dst":6,"value":10012}"#.to_string());
        push(r#"{"op":"CallBuiltin","dst":0,"builtin":"SlabAllocBytes","args":[6]}"#.to_string());
        push(r#"{"op":"CallBuiltin","dst":1,"builtin":"SlabAllocBytes","args":[6]}"#.to_string());
        push(r#"{"op":"CallBuiltin","dst":2,"builtin":"MutBufNew","args":[]}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"MutBufResizeZero","args":[2,6]}"#
                .to_string(),
        );
        push(r#"{"op":"ConstInt","dst":3,"value":0}"#.to_string());
        push(r#"{"op":"ConstInt","dst":4,"value":4}"#.to_string());
        push(r#"{"op":"ConstInt","dst":5,"value":16}"#.to_string());
        push(r#"{"op":"ConstInt","dst":7,"value":10000}"#.to_string());

        // Check alignment
        push(r#"{"op":"CallBuiltin","dst":11,"builtin":"SlabIsAligned64","args":[0]}"#.to_string());
        push(r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertTrue","args":[11]}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":11,"builtin":"MutBufIsAligned64","args":[2]}"#.to_string(),
        );
        push(r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertTrue","args":[11]}"#.to_string());

        // Check overlap (disjoint slabs & mutbuf -> false; self-overlap -> true)
        push(r#"{"op":"SimdCheckOverlap","dst":10,"buf_a_kind":"Slab","buf_a":0,"offset_a":3,"len_a":6,"buf_b_kind":"MutBuf","buf_b":2,"offset_b":3,"len_b":6}"#.to_string());
        push(r#"{"op":"Unary","dst":22,"unop":"Not","operand":10}"#.to_string());
        push(r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertTrue","args":[22]}"#.to_string());
        push(r#"{"op":"SimdCheckOverlap","dst":10,"buf_a_kind":"Slab","buf_a":0,"offset_a":3,"len_a":6,"buf_b_kind":"Slab","buf_b":0,"offset_b":5,"len_b":5}"#.to_string());
        push(r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertTrue","args":[10]}"#.to_string());

        // Initialize 2503 i32 elements: a[i] = i + 1, b[i] = 2 * i + 3
        push(r#"{"op":"ConstInt","dst":12,"value":2503}"#.to_string());
        let init_body = [
            r#"{"op":"ConstInt","dst":16,"value":1}"#,
            r#"{"op":"Binary","dst":17,"binop":"Add","lhs":8,"rhs":16}"#,
            r#"{"op":"Binary","dst":18,"binop":"Mul","lhs":8,"rhs":4}"#,
            r#"{"op":"SimdScalarStore","ty":"I32x4","buf_kind":"Slab","buf":0,"byte_offset":18,"src":17}"#,
            r#"{"op":"ConstInt","dst":16,"value":2}"#,
            r#"{"op":"Binary","dst":17,"binop":"Mul","lhs":8,"rhs":16}"#,
            r#"{"op":"ConstInt","dst":16,"value":3}"#,
            r#"{"op":"Binary","dst":17,"binop":"Add","lhs":17,"rhs":16}"#,
            r#"{"op":"SimdScalarStore","ty":"I32x4","buf_kind":"Slab","buf":1,"byte_offset":18,"src":17}"#,
        ].join(",");
        push(format!(
            r#"{{"op":"StripMinedLoop","index_local":8,"start":3,"end":12,"step":1,"chunk_elems":1024,"body":[{}]}}"#,
            init_body
        ));

        // Strip-mined vectorized loop: out[i..i+4] = a[i..i+4] + b[i..i+4] (aligned 16-byte accesses)
        let vec_body = [
            r#"{"op":"SimdLoad","dst":0,"ty":"I32x4","buf_kind":"Slab","buf":0,"byte_offset":8,"aligned":true}"#,
            r#"{"op":"SimdLoad","dst":1,"ty":"I32x4","buf_kind":"Slab","buf":1,"byte_offset":8,"aligned":true}"#,
            r#"{"op":"SimdBinary","dst":2,"ty":"I32x4","binop":"Add","lhs":0,"rhs":1}"#,
            r#"{"op":"SimdStore","ty":"I32x4","buf_kind":"MutBuf","buf":2,"byte_offset":8,"src":2,"aligned":true}"#,
        ].join(",");
        push(format!(
            r#"{{"op":"StripMinedLoop","index_local":8,"start":3,"end":7,"step":16,"chunk_elems":1024,"body":[{}]}}"#,
            vec_body
        ));

        // Scalar tail for bytes 10000..10012 (3 remaining i32 lanes)
        let tail_body = [
            r#"{"op":"SimdScalarLoad","dst":16,"ty":"I32x4","buf_kind":"Slab","buf":0,"byte_offset":8}"#,
            r#"{"op":"SimdScalarLoad","dst":17,"ty":"I32x4","buf_kind":"Slab","buf":1,"byte_offset":8}"#,
            r#"{"op":"Binary","dst":18,"binop":"Add","lhs":16,"rhs":17}"#,
            r#"{"op":"SimdScalarStore","ty":"I32x4","buf_kind":"MutBuf","buf":2,"byte_offset":8,"src":18}"#,
        ].join(",");
        push(format!(
            r#"{{"op":"StripMinedLoop","index_local":8,"start":7,"end":6,"step":4,"chunk_elems":1024,"body":[{}]}}"#,
            tail_body
        ));

        // Check out[0]=4, out[1]=7, out[2502]=7510 (2503 + 5007)
        push(r#"{"op":"ConstInt","dst":16,"value":0}"#.to_string());
        push(r#"{"op":"SimdScalarLoad","dst":17,"ty":"I32x4","buf_kind":"MutBuf","buf":2,"byte_offset":16}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":4}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );

        push(r#"{"op":"ConstInt","dst":16,"value":10008}"#.to_string());
        push(r#"{"op":"SimdScalarLoad","dst":17,"ty":"I32x4","buf_kind":"MutBuf","buf":2,"byte_offset":16}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":7510}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );

        // I8x16 / U8x16: add_sat, sub_sat, mul, swizzle, cmp, bitmask, any_true, all_true, bitselect, reduce_add, dot
        push(r#"{"op":"SimdConst","dst":0,"ty":"U8x16","bytes":[250,250,1,2,3,4,5,6,7,8,9,10,11,12,13,14]}"#.to_string());
        push(r#"{"op":"ConstInt","dst":16,"value":20}"#.to_string());
        push(r#"{"op":"SimdSplat","dst":1,"ty":"U8x16","scalar":16}"#.to_string());
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"U8x16","binop":"AddSat","lhs":0,"rhs":1}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"U8x16","vec":2,"lane":0}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":255}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"U8x16","binop":"SubSat","lhs":0,"rhs":1}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"U8x16","vec":2,"lane":2}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":0}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"U8x16","binop":"Mul","lhs":0,"rhs":1}"#.to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"U8x16","vec":2,"lane":2}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":20}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(r#"{"op":"SimdConst","dst":3,"ty":"U8x16","bytes":[15,0,1,2,200,0,0,0,0,0,0,0,0,0,0,0]}"#.to_string());
        push(
            r#"{"op":"SimdBinary","dst":4,"ty":"U8x16","binop":"Swizzle","lhs":0,"rhs":3}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"U8x16","vec":4,"lane":0}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":14}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"U8x16","vec":4,"lane":4}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":0}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(r#"{"op":"SimdCmp","dst":5,"ty":"U8x16","cond":"Gt","lhs":0,"rhs":1}"#.to_string());
        push(r#"{"op":"SimdTest","dst":17,"ty":"U8x16","testop":"Bitmask","src":5}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":3}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(r#"{"op":"SimdTest","dst":22,"ty":"U8x16","testop":"AnyTrue","src":5}"#.to_string());
        push(r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertTrue","args":[22]}"#.to_string());
        push(r#"{"op":"SimdTest","dst":22,"ty":"U8x16","testop":"AllTrue","src":5}"#.to_string());
        push(r#"{"op":"Unary","dst":22,"unop":"Not","operand":22}"#.to_string());
        push(r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertTrue","args":[22]}"#.to_string());
        push(
            r#"{"op":"SimdBitselect","dst":6,"ty":"U8x16","mask":5,"on_true":0,"on_false":1}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"U8x16","vec":6,"lane":0}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":250}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"U8x16","vec":6,"lane":2}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":20}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );

        // I8x16 signed add_sat, reduce_add, dot
        push(r#"{"op":"SimdConst","dst":0,"ty":"I8x16","bytes":[120,128,1,2,0,0,0,0,0,0,0,0,0,0,0,0]}"#.to_string());
        push(r#"{"op":"ConstInt","dst":16,"value":10}"#.to_string());
        push(r#"{"op":"SimdSplat","dst":1,"ty":"I8x16","scalar":16}"#.to_string());
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"I8x16","binop":"AddSat","lhs":0,"rhs":1}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"I8x16","vec":2,"lane":0}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":127}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdReduce","dst":17,"ty":"I8x16","reduceop":"ReduceAdd","lhs":0}"#
                .to_string(),
        );
        push(r#"{"op":"ConstInt","dst":18,"value":-5}"#.to_string()); // 120 - 128 + 1 + 2 = -5
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdReduce","dst":17,"ty":"I8x16","reduceop":"Dot","lhs":0,"rhs":1}"#
                .to_string(),
        );
        push(r#"{"op":"ConstInt","dst":18,"value":-50}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );

        // I32x4 / U32x4: AddSat, SubSat, Min, Max, Abs, Neg, Shl, Sshr, Ushr, ReduceAdd, Dot, I32x4ToF32x4
        let i32_a: Vec<u8> = [i32::MAX, -10i32, 3, 4]
            .iter()
            .flat_map(|x| x.to_le_bytes())
            .collect();
        let i32_b: Vec<u8> = [10i32, 20, -2, 5]
            .iter()
            .flat_map(|x| x.to_le_bytes())
            .collect();
        push(format!(
            r#"{{"op":"SimdConst","dst":0,"ty":"I32x4","bytes":{:?}}}"#,
            i32_a
        ));
        push(format!(
            r#"{{"op":"SimdConst","dst":1,"ty":"I32x4","bytes":{:?}}}"#,
            i32_b
        ));
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"I32x4","binop":"AddSat","lhs":0,"rhs":1}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"I32x4","vec":2,"lane":0}"#.to_string());
        push(format!(
            r#"{{"op":"ConstInt","dst":18,"value":{}}}"#,
            i32::MAX
        ));
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"I32x4","binop":"SubSat","lhs":0,"rhs":1}"#
                .to_string(),
        );
        push(r#"{"op":"SimdUnary","dst":3,"ty":"I32x4","unop":"Abs","src":1}"#.to_string());
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"I32x4","vec":3,"lane":2}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":2}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(r#"{"op":"SimdUnary","dst":3,"ty":"I32x4","unop":"Neg","src":1}"#.to_string());
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"I32x4","vec":3,"lane":0}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":-10}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(r#"{"op":"ConstInt","dst":20,"value":1}"#.to_string());
        push(
            r#"{"op":"SimdShift","dst":4,"ty":"I32x4","shiftop":"Shl","vec":1,"shift":20}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"I32x4","vec":4,"lane":1}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":40}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdShift","dst":4,"ty":"I32x4","shiftop":"Sshr","vec":1,"shift":20}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"I32x4","vec":4,"lane":2}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":-1}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdShift","dst":4,"ty":"U32x4","shiftop":"Ushr","vec":1,"shift":20}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"U32x4","vec":4,"lane":2}"#.to_string());
        push(format!(
            r#"{{"op":"ConstInt","dst":18,"value":{}}}"#,
            ((-2i32) as u32) >> 1
        ));
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdReduce","dst":17,"ty":"I32x4","reduceop":"Dot","lhs":0,"rhs":1}"#
                .to_string(),
        );
        let expected_dot = (i32::MAX as i64) * 10 + (-10i64) * 20 + 3 * (-2) + 4 * 5;
        push(format!(
            r#"{{"op":"ConstInt","dst":18,"value":{}}}"#,
            expected_dot
        ));
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );

        // U32x4 AddSat / SubSat
        let u32_a: Vec<u8> = [u32::MAX - 5, 10u32, 0, 100]
            .iter()
            .flat_map(|x| x.to_le_bytes())
            .collect();
        let u32_b: Vec<u8> = [10u32, 20, 1, 25]
            .iter()
            .flat_map(|x| x.to_le_bytes())
            .collect();
        push(format!(
            r#"{{"op":"SimdConst","dst":0,"ty":"U32x4","bytes":{:?}}}"#,
            u32_a
        ));
        push(format!(
            r#"{{"op":"SimdConst","dst":1,"ty":"U32x4","bytes":{:?}}}"#,
            u32_b
        ));
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"U32x4","binop":"AddSat","lhs":0,"rhs":1}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"U32x4","vec":2,"lane":0}"#.to_string());
        push(format!(
            r#"{{"op":"ConstInt","dst":18,"value":{}}}"#,
            u32::MAX
        ));
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"U32x4","binop":"SubSat","lhs":0,"rhs":1}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"U32x4","vec":2,"lane":1}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":0}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );

        // I16x8 / U16x8 / I64x2 / U64x2 / Widen
        let i16_a: Vec<u8> = [100i16, -200, 300, -400, 1, 2, 3, 4]
            .iter()
            .flat_map(|x| x.to_le_bytes())
            .collect();
        let i16_b: Vec<u8> = [2i16, 3, 4, 5, 6, 7, 8, 9]
            .iter()
            .flat_map(|x| x.to_le_bytes())
            .collect();
        push(format!(
            r#"{{"op":"SimdConst","dst":0,"ty":"I16x8","bytes":{:?}}}"#,
            i16_a
        ));
        push(format!(
            r#"{{"op":"SimdConst","dst":1,"ty":"I16x8","bytes":{:?}}}"#,
            i16_b
        ));
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"I16x8","binop":"Mul","lhs":0,"rhs":1}"#.to_string(),
        );
        push(
            r#"{"op":"SimdReduce","dst":17,"ty":"I16x8","reduceop":"ReduceAdd","lhs":2}"#
                .to_string(),
        );
        let expected_i16_sum: i64 = 200 - 600 + 1200 - 2000 + 6 + 14 + 24 + 36;
        push(format!(
            r#"{{"op":"ConstInt","dst":18,"value":{}}}"#,
            expected_i16_sum
        ));
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(r#"{"op":"SimdConvert","dst":3,"cvtop":"I16x8WidenLowToI32x4","src":0}"#.to_string());
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"I32x4","vec":3,"lane":1}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":-200}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );

        let i64_a: Vec<u8> = [i64::MAX - 1, -50i64]
            .iter()
            .flat_map(|x| x.to_le_bytes())
            .collect();
        let i64_b: Vec<u8> = [10i64, -20i64]
            .iter()
            .flat_map(|x| x.to_le_bytes())
            .collect();
        push(format!(
            r#"{{"op":"SimdConst","dst":0,"ty":"I64x2","bytes":{:?}}}"#,
            i64_a
        ));
        push(format!(
            r#"{{"op":"SimdConst","dst":1,"ty":"I64x2","bytes":{:?}}}"#,
            i64_b
        ));
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"I64x2","binop":"AddSat","lhs":0,"rhs":1}"#
                .to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"I64x2","vec":2,"lane":0}"#.to_string());
        push(format!(
            r#"{{"op":"ConstInt","dst":18,"value":{}}}"#,
            i64::MAX
        ));
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"I64x2","binop":"Min","lhs":0,"rhs":1}"#.to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"I64x2","vec":2,"lane":1}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":-50}"#.to_string());
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdBinary","dst":2,"ty":"U64x2","binop":"Max","lhs":0,"rhs":1}"#.to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"U64x2","vec":2,"lane":1}"#.to_string());
        push(r#"{"op":"ConstInt","dst":18,"value":-20}"#.to_string()); // -20u64 > -50u64
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );

        // F32x4 and F64x2: add, sub, mul, div, neg, abs, sqrt, min, max, fcmp, reduce_add, dot, convert
        let f32_a: Vec<u8> = [1.0f32, 4.0, 9.0, 16.0]
            .iter()
            .flat_map(|x| x.to_le_bytes())
            .collect();
        let f32_b: Vec<u8> = [2.0f32, 2.0, 3.0, 4.0]
            .iter()
            .flat_map(|x| x.to_le_bytes())
            .collect();
        push(format!(
            r#"{{"op":"SimdConst","dst":0,"ty":"F32x4","bytes":{:?}}}"#,
            f32_a
        ));
        push(format!(
            r#"{{"op":"SimdConst","dst":1,"ty":"F32x4","bytes":{:?}}}"#,
            f32_b
        ));
        push(r#"{"op":"SimdUnary","dst":2,"ty":"F32x4","unop":"Sqrt","src":0}"#.to_string());
        push(
            r#"{"op":"SimdReduce","dst":17,"ty":"F32x4","reduceop":"ReduceAdd","lhs":2}"#
                .to_string(),
        );
        push(format!(
            r#"{{"op":"ConstInt","dst":18,"value":{}}}"#,
            (10.0f32.to_bits() as u64)
        ));
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdReduce","dst":17,"ty":"F32x4","reduceop":"Dot","lhs":0,"rhs":1}"#
                .to_string(),
        );
        push(format!(
            r#"{{"op":"ConstInt","dst":18,"value":{}}}"#,
            (101.0f32.to_bits() as u64)
        ));
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(
            r#"{"op":"SimdBinary","dst":3,"ty":"F32x4","binop":"Div","lhs":0,"rhs":1}"#.to_string(),
        );
        push(r#"{"op":"SimdExtractLane","dst":17,"ty":"F32x4","vec":3,"lane":3}"#.to_string());
        push(format!(
            r#"{{"op":"ConstInt","dst":18,"value":{}}}"#,
            (4.0f32.to_bits() as u64)
        ));
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );
        push(r#"{"op":"SimdConvert","dst":4,"cvtop":"F32x4ToI32x4Sat","src":2}"#.to_string());
        push(r#"{"op":"SimdConvert","dst":5,"cvtop":"I32x4ToF32x4","src":4}"#.to_string());
        push(r#"{"op":"SimdCmp","dst":6,"ty":"F32x4","cond":"Eq","lhs":2,"rhs":5}"#.to_string());
        push(r#"{"op":"SimdTest","dst":22,"ty":"F32x4","testop":"AllTrue","src":6}"#.to_string());
        push(r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertTrue","args":[22]}"#.to_string());

        let f64_a: Vec<u8> = [9.0f64, 16.0]
            .iter()
            .flat_map(|x| x.to_le_bytes())
            .collect();
        let f64_b: Vec<u8> = [2.0f64, 4.0].iter().flat_map(|x| x.to_le_bytes()).collect();
        push(format!(
            r#"{{"op":"SimdConst","dst":0,"ty":"F64x2","bytes":{:?}}}"#,
            f64_a
        ));
        push(format!(
            r#"{{"op":"SimdConst","dst":1,"ty":"F64x2","bytes":{:?}}}"#,
            f64_b
        ));
        push(r#"{"op":"SimdUnary","dst":2,"ty":"F64x2","unop":"Sqrt","src":0}"#.to_string());
        push(
            r#"{"op":"SimdBinary","dst":3,"ty":"F64x2","binop":"Max","lhs":2,"rhs":1}"#.to_string(),
        );
        push(
            r#"{"op":"SimdReduce","dst":17,"ty":"F64x2","reduceop":"ReduceAdd","lhs":3}"#
                .to_string(),
        );
        push(format!(
            r#"{{"op":"ConstInt","dst":18,"value":{}}}"#,
            7.0f64.to_bits() as i64
        ));
        push(
            r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertEq","args":[17,18]}"#.to_string(),
        );

        // Bounds-checked OOB SimdLoad caught cleanly via Catch (tag 900007) with zero leaks
        push(r#"{"op":"ConstInt","dst":26,"value":10000}"#.to_string());
        push(r#"{"op":"ConstBool","dst":23,"value":false}"#.to_string());
        push(r#"{"op":"ConstBool","dst":11,"value":true}"#.to_string());
        push(r#"{
          "op": "Catch",
          "try_body": [
            {"op":"SimdLoad","dst":0,"ty":"I32x4","buf_kind":"Slab","buf":0,"byte_offset":26,"aligned":false}
          ],
          "try_val": 23,
          "err_local": 24,
          "arms": [
            {"error_tag":900007,"err_bind":null,"field_binds":[],"body":[],"result_val":11}
          ],
          "dst": 25
        }"#.to_string());
        push(r#"{"op":"CallBuiltin","dst":15,"builtin":"TestAssertTrue","args":[25]}"#.to_string());

        // Print confirmation marker and return Unit
        push(r#"{"op":"ConstString","dst":28,"value":"SIMD_BRIDGE_OK"}"#.to_string());
        push(r#"{"op":"CallBuiltin","dst":15,"builtin":"IoPrint","args":[28]}"#.to_string());
        push(r#"{"op":"ConstUnit","dst":27}"#.to_string());

        format!(
            r#"{{
              "module_name": "simd_all_ops",
              "entry_fn": "tky_simd_main",
              "functions": [
                {{
                  "symbol": "tky_simd_main",
                  "params": [],
                  "locals_count": 30,
                  "simd_locals_count": 10,
                  "ret_local": 27,
                  "body": [{}]
                }}
              ]
            }}"#,
            stmts.join(",")
        )
    }

    #[test]
    fn simd_native_aarch64_vector_ops_parity_neon_disasm_and_zero_leaks() {
        let tmp_dir =
            std::env::temp_dir().join(format!("tky_cl_simd_native_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).expect("create tmp_dir");

        let rt_a = build_runtime_staticlib(&tmp_dir);
        let obj_path = tmp_dir.join("simd_all_ops.o");
        let bin_path = tmp_dir.join("simd_all_ops");

        let json = simd_all_ops_program_json();
        let bytes = emit_object_from_json(&json, &obj_path).expect("emit native simd object");
        assert!(bytes > 0);

        // Verify NEON vector instructions appear in disassembly on macOS aarch64
        if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
            let dis = Command::new("/usr/bin/otool")
                .args(["-tv"])
                .arg(&obj_path)
                .output()
                .expect("run otool -tv");
            assert!(dis.status.success(), "otool failed");
            let asm = String::from_utf8_lossy(&dis.stdout);
            assert!(
                asm.contains(".4s") && asm.contains(".16b") && asm.contains(".2d"),
                "expected NEON .4s/.16b/.2d instructions in disassembly:\n{}",
                &asm[..asm.len().min(4000)]
            );
            assert!(
                asm.contains("sqadd") || asm.contains("uqadd"),
                "expected NEON saturating add instruction in disassembly"
            );
            assert!(
                asm.contains("fsqrt"),
                "expected NEON fsqrt instruction in disassembly"
            );
            assert!(
                asm.contains("tbl"),
                "expected NEON tbl (swizzle) instruction in disassembly"
            );
        }

        let link = Command::new(test_tool("CC", "/usr/bin/clang", "clang"))
            .arg(&obj_path)
            .arg(&rt_a)
            .arg("-lpthread")
            .arg("-lm")
            .arg("-o")
            .arg(&bin_path)
            .output()
            .expect("link simd binary");
        assert!(
            link.status.success(),
            "link failed:\n{}",
            String::from_utf8_lossy(&link.stderr)
        );

        let run = Command::new(&bin_path).output().expect("run simd binary");
        let stdout = String::from_utf8_lossy(&run.stdout);
        let stderr = String::from_utf8_lossy(&run.stderr);
        assert!(
            run.status.success(),
            "simd binary failed (code={:?}):\nstdout:\n{}\nstderr:\n{}",
            run.status.code(),
            stdout,
            stderr
        );
        assert_eq!(stdout, "SIMD_BRIDGE_OK");
        assert!(
            !stderr.contains("PERCEUS RC LEAK"),
            "unexpected Perceus RC leak:\n{}",
            stderr
        );

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn simd_x86_64_cross_compile_lowering_succeeds() {
        let tmp_dir = std::env::temp_dir().join(format!("tky_cl_simd_x64_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).expect("create tmp_dir");

        let obj_path = tmp_dir.join("simd_x64.o");
        let json = simd_all_ops_program_json();
        let program: MirWireProgram = serde_json::from_str(&json).expect("parse simd json");
        let triple: Triple = "x86_64-unknown-linux-gnu"
            .parse()
            .expect("parse x64 triple");
        let bytes = emit_object_for_triple(&program, &triple, &obj_path)
            .expect("x86_64 SIMD lowering must succeed");
        assert!(bytes > 0);
        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn fast_fn_safepoint_unchecked_and_divsafe_emit_and_run() {
        let tmp_dir = std::env::temp_dir().join(format!("tky_cl_fast_opt_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).expect("create tmp_dir");
        let obj_path = tmp_dir.join("fast_opt.o");
        let bin_path = tmp_dir.join("fast_opt_bin");
        let rt_a = build_runtime_staticlib(&tmp_dir);

        let mir_json = r#"{
          "module_name": "fast_opt_test",
          "entry_fn": "tky_entry_main",
          "functions": [
            {
              "symbol": "tky_fn_add_div",
              "params": ["p0", "p1"],
              "locals_count": 4,
              "is_fast": true,
              "param_tys": ["Int", "Int"],
              "ret_ty": "Int",
              "local_tys": ["Int", "Int", "Int", "Int"],
              "ret_local": 3,
              "body": [
                { "op": "Safepoint" },
                { "op": "AssignCopy", "dst": 0, "src": { "kind": "Param", "index": 0 } },
                { "op": "AssignCopy", "dst": 1, "src": { "kind": "Param", "index": 1 } },
                { "op": "BinarySafe", "dst": 2, "binop": "Div", "lhs": 0, "rhs": 1 },
                { "op": "Binary", "dst": 3, "binop": "Add", "lhs": 2, "rhs": 1 }
              ]
            },
            {
              "symbol": "tky_entry_main",
              "params": [],
              "locals_count": 4,
              "ret_local": 3,
              "body": [
                { "op": "ConstInt", "dst": 0, "value": 84 },
                { "op": "ConstInt", "dst": 1, "value": 2 },
                { "op": "CallDirect", "dst": 2, "symbol": "tky_fn_add_div", "args": [0, 1] },
                { "op": "ConstInt", "dst": 3, "value": 44 },
                { "op": "CallBuiltin", "dst": 3, "builtin": "TestAssertEq", "args": [2, 3] },
                { "op": "ConstUnit", "dst": 3 }
              ]
            }
          ]
        }"#;

        let program: MirWireProgram = serde_json::from_str(mir_json).expect("parse json");
        emit_object_for_triple(&program, &Triple::host(), &obj_path).expect("emit fast obj");
        let link = Command::new(test_tool("CC", "/usr/bin/clang", "clang"))
            .arg(&obj_path)
            .arg(&rt_a)
            .arg("-lpthread")
            .arg("-lm")
            .arg("-o")
            .arg(&bin_path)
            .output()
            .expect("link fast binary");
        assert!(
            link.status.success(),
            "link failed:\n{}",
            String::from_utf8_lossy(&link.stderr)
        );
        let run = Command::new(&bin_path).output().expect("run fast binary");
        assert!(
            run.status.success(),
            "run failed (code={:?}): stdout={} stderr={}",
            run.status,
            String::from_utf8_lossy(&run.stdout),
            String::from_utf8_lossy(&run.stderr)
        );
        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn call_foreign_ts_lowers_without_error() {
        let tmp_dir = std::env::temp_dir().join(format!("tky_cl_ts_decl_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).expect("create tmp_dir");
        let obj_path = tmp_dir.join("ts_decl.o");
        let mir_json = r#"{
          "module_name": "ts_decl_test",
          "entry_fn": "",
          "ts_foreign_decls": [
            {
              "id": 0,
              "filename": "helper.ts",
              "ts_source": "export function add(a: number, b: number) { return a + b; }",
              "export_name": "add",
              "params": ["Int", "Int"],
              "ret": "Int",
              "allowed_caps": [
                { "name": "Clock", "kind": "Clock", "cap_slot": 0, "ops": [] }
              ],
              "ts_eval_error_tag": 900003
            }
          ],
          "functions": [
            {
              "symbol": "tky_fn_call_ts",
              "params": ["p0", "p1"],
              "locals_count": 3,
              "ret_local": 2,
              "body": [
                { "op": "AssignCopy", "dst": 0, "src": { "kind": "Param", "index": 0 } },
                { "op": "AssignCopy", "dst": 1, "src": { "kind": "Param", "index": 1 } },
                { "op": "CallForeignTs", "dst": 2, "decl_id": 0, "args": [
                  { "local": 0, "ty": "Int" },
                  { "local": 1, "ty": "Int" }
                ], "ret": "Int" }
              ]
            }
          ]
        }"#;
        let program: MirWireProgram = serde_json::from_str(mir_json).expect("parse json");
        emit_object_for_triple(&program, &Triple::host(), &obj_path)
            .expect("CallForeignTs should emit");
        assert!(obj_path.is_file());
        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn separate_objects_link_cross_unit_fast_calls_zero_leaks() {
        let tmp_dir = std::env::temp_dir().join(format!("tky_cl_multi_obj_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).expect("create tmp_dir");

        let rt_a = build_runtime_staticlib(&tmp_dir);
        let obj_a = tmp_dir.join("pkg_a.o");
        let obj_b = tmp_dir.join("pkg_b.o");
        let bin_path = tmp_dir.join("multi_obj_bin");

        let json_a = r#"{
          "module_name": "pkg_a",
          "entry_fn": "",
          "functions": [
            {
              "symbol": "tky_fn_p0_add",
              "params": ["p0", "p1"],
              "locals_count": 3,
              "ret_local": 2,
              "is_fast": true,
              "param_tys": ["Int", "Int"],
              "ret_ty": "Int",
              "local_tys": ["Int", "Int", "Int"],
              "invariant_obj_params": [false, false],
              "borrowed_param": [-1, -1],
              "body": [
                { "op": "AssignCopy", "dst": 0, "src": { "kind": "Param", "index": 0 } },
                { "op": "AssignCopy", "dst": 1, "src": { "kind": "Param", "index": 1 } },
                { "op": "Binary", "dst": 2, "binop": "Add", "lhs": 0, "rhs": 1 }
              ]
            }
          ]
        }"#;
        let json_b = r#"{
          "module_name": "pkg_b",
          "entry_fn": "tky_entry_main",
          "extern_fast_sigs": [
            { "symbol": "tky_fn_p0_add", "param_tys": ["Int", "Int"], "ret_ty": "Int" }
          ],
          "functions": [
            {
              "symbol": "tky_entry_main",
              "params": [],
              "locals_count": 6,
              "ret_local": 5,
              "body": [
                { "op": "ConstInt", "dst": 0, "value": 19 },
                { "op": "ConstInt", "dst": 1, "value": 23 },
                { "op": "CallDirect", "dst": 2, "symbol": "tky_fn_p0_add", "args": [0, 1] },
                { "op": "CallBuiltin", "dst": 3, "builtin": "IntToString", "args": [2] },
                { "op": "CallBuiltin", "dst": 4, "builtin": "IoPrintln", "args": [3] },
                { "op": "ConstUnit", "dst": 5 }
              ]
            }
          ]
        }"#;

        let (isa, triple) = build_host_isa().expect("host isa");
        emit_object_from_json_with_isa(&isa, &triple, json_a, &obj_a).expect("emit pkg_a.o");
        emit_object_from_json_with_isa(&isa, &triple, json_b, &obj_b).expect("emit pkg_b.o");

        let link = Command::new(test_tool("CC", "/usr/bin/clang", "clang"))
            .arg(&obj_a)
            .arg(&obj_b)
            .arg(&rt_a)
            .arg("-lpthread")
            .arg("-lm")
            .arg("-o")
            .arg(&bin_path)
            .output()
            .expect("link multi obj binary");
        assert!(
            link.status.success(),
            "multi obj link failed:\n{}",
            String::from_utf8_lossy(&link.stderr)
        );
        let run = Command::new(&bin_path).output().expect("run multi obj");
        let stdout = String::from_utf8_lossy(&run.stdout);
        let stderr = String::from_utf8_lossy(&run.stderr);
        assert!(run.status.success(), "stderr={}", stderr);
        assert_eq!(stdout, "42\n");
        assert!(!stderr.contains("PERCEUS RC LEAK"), "stderr={}", stderr);

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn cross_triple_elf_x86_64_and_aarch64_emit_valid_objects() {
        let tmp_dir = std::env::temp_dir().join(format!("tky_cl_xtriple_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).expect("create tmp_dir");

        let mir_json = r#"{
          "module_name": "cross_triple_test",
          "entry_fn": "tky_entry_main",
          "functions": [
            {
              "symbol": "tky_fn_cross_add",
              "params": ["p0", "p1"],
              "locals_count": 3,
              "ret_local": 2,
              "is_fast": true,
              "param_tys": ["Int", "Int"],
              "ret_ty": "Int",
              "local_tys": ["Int", "Int", "Int"],
              "invariant_obj_params": [false, false],
              "borrowed_param": [-1, -1],
              "body": [
                { "op": "AssignCopy", "dst": 0, "src": { "kind": "Param", "index": 0 } },
                { "op": "AssignCopy", "dst": 1, "src": { "kind": "Param", "index": 1 } },
                { "op": "Binary", "dst": 2, "binop": "Add", "lhs": 0, "rhs": 1 }
              ]
            },
            {
              "symbol": "tky_entry_main",
              "params": [],
              "locals_count": 6,
              "ret_local": 5,
              "body": [
                { "op": "ConstString", "dst": 0, "value": "hello cross" },
                { "op": "CallBuiltin", "dst": 1, "builtin": "IoPrintln", "args": [0] },
                { "op": "ConstInt", "dst": 2, "value": 20 },
                { "op": "ConstInt", "dst": 3, "value": 22 },
                { "op": "CallDirect", "dst": 4, "symbol": "tky_fn_cross_add", "args": [2, 3] },
                { "op": "CallBuiltin", "dst": 1, "builtin": "IntToString", "args": [4] },
                { "op": "CallBuiltin", "dst": 1, "builtin": "IoPrintln", "args": [1] },
                { "op": "ConstUnit", "dst": 5 }
              ]
            }
          ]
        }"#;
        let program: MirWireProgram = serde_json::from_str(mir_json).expect("parse mir json");

        let elf_cases = [
            ("x86_64-unknown-linux-musl", 62u16, "x64.o", "x64_isa.o"),
            (
                "aarch64-unknown-linux-musl",
                183u16,
                "arm64.o",
                "arm64_isa.o",
            ),
        ];
        for (triple_str, expected_machine, name_direct, name_isa) in elf_cases {
            let triple: Triple = triple_str.parse().expect("parse ELF triple");
            let obj_direct = tmp_dir.join(name_direct);
            let n_direct =
                emit_object_for_triple(&program, &triple, &obj_direct).expect("emit direct ELF");
            assert!(n_direct > 64);
            let raw = fs::read(&obj_direct).expect("read ELF bytes");
            assert_eq!(&raw[0..4], b"\x7fELF", "triple={}", triple_str);
            assert_eq!(raw[4], 2, "ELF64 required for {}", triple_str);
            assert_eq!(raw[5], 1, "little-endian required for {}", triple_str);
            let e_machine = u16::from_le_bytes([raw[18], raw[19]]);
            assert_eq!(e_machine, expected_machine, "triple={}", triple_str);

            let (isa, resolved) = build_isa_for_triple(&triple).expect("build_isa_for_triple");
            let obj_isa = tmp_dir.join(name_isa);
            let n_isa = emit_object_from_json_with_isa(&isa, &resolved, mir_json, &obj_isa)
                .expect("emit via prebuilt ISA");
            assert!(n_isa > 64);
            let raw_isa = fs::read(&obj_isa).expect("read ISA ELF bytes");
            assert_eq!(&raw_isa[0..4], b"\x7fELF");
            assert_eq!(
                u16::from_le_bytes([raw_isa[18], raw_isa[19]]),
                expected_machine
            );
        }

        let macho_cases = [
            ("x86_64-apple-darwin", 0x0100_0007u32, "mac_x64.o"),
            ("aarch64-apple-darwin", 0x0100_000cu32, "mac_arm64.o"),
        ];
        for (triple_str, expected_cputype, name_obj) in macho_cases {
            let triple: Triple = triple_str.parse().expect("parse Mach-O triple");
            let obj_path = tmp_dir.join(name_obj);
            let n = emit_object_for_triple(&program, &triple, &obj_path).expect("emit Mach-O");
            assert!(n > 32);
            let raw = fs::read(&obj_path).expect("read Mach-O bytes");
            let magic = u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]);
            let cputype = u32::from_le_bytes([raw[4], raw[5], raw[6], raw[7]]);
            assert_eq!(magic, 0xfeed_facf, "Mach-O 64 magic for {}", triple_str);
            assert_eq!(cputype, expected_cputype, "cputype for {}", triple_str);
        }

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn boxed_self_tail_call_loops_60k_with_heap_string_zero_leaks_and_exit_code() {
        let tmp_dir =
            std::env::temp_dir().join(format!("tky_cranelift_btco_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).expect("create tmp_dir");

        let rt_a = build_runtime_staticlib(&tmp_dir);
        let obj_path = tmp_dir.join("btco.o");
        let bin_path = tmp_dir.join("btco");

        // Non-_fast function tky_boxed_loop(n, acc_str):
        //   if n <= 0 then acc_str else tky_boxed_loop(n - 1, intToString(n))
        // Runs 60,000 iterations with freshly heap-allocated String args every turn.
        let mir_json = r#"{
          "module_name": "btco_test",
          "entry_fn": "tky_btco_main",
          "functions": [
            {
              "symbol": "tky_boxed_loop",
              "params": ["n", "acc"],
              "locals_count": 9,
              "ret_local": 8,
              "body": [
                { "op": "AssignCopy", "dst": 0, "src": { "kind": "Param", "index": 0 } },
                { "op": "AssignCopy", "dst": 1, "src": { "kind": "Param", "index": 1 } },
                { "op": "ConstInt", "dst": 2, "value": 0 },
                { "op": "Binary", "dst": 3, "binop": "Le", "lhs": 0, "rhs": 2 },
                {
                  "op": "If",
                  "cond": 3,
                  "then_body": [
                    { "op": "AssignCopy", "dst": 4, "src": { "kind": "Local", "index": 1 } }
                  ],
                  "then_val": 4,
                  "else_body": [
                    { "op": "ConstInt", "dst": 5, "value": 1 },
                    { "op": "Binary", "dst": 6, "binop": "Sub", "lhs": 0, "rhs": 5 },
                    { "op": "CallBuiltin", "dst": 7, "builtin": "IntToString", "args": [6] },
                    { "op": "CallDirect", "dst": 4, "symbol": "tky_boxed_loop", "args": [6, 7] }
                  ],
                  "else_val": 4,
                  "dst": 8
                }
              ]
            },
            {
              "symbol": "tky_btco_main",
              "params": [],
              "locals_count": 7,
              "ret_local": 6,
              "body": [
                { "op": "ConstInt", "dst": 0, "value": 60000 },
                { "op": "ConstString", "dst": 1, "value": "init" },
                { "op": "CallDirect", "dst": 2, "symbol": "tky_boxed_loop", "args": [0, 1] },
                { "op": "CallBuiltin", "dst": 3, "builtin": "IoPrint", "args": [2] },
                { "op": "ConstInt", "dst": 4, "value": 7 },
                { "op": "CallBuiltin", "dst": 5, "builtin": "ProcSetExitCode", "args": [4] },
                { "op": "ConstUnit", "dst": 6 }
              ]
            }
          ]
        }"#;

        let c_json = CString::new(mir_json).expect("c_json");
        let c_obj = CString::new(obj_path.to_str().expect("obj_path")).expect("c_obj");
        let err_ptr = unsafe { tky_cranelift_emit_object_cstr(c_json.as_ptr(), c_obj.as_ptr()) };
        let err_msg = unsafe { CStr::from_ptr(err_ptr) }
            .to_str()
            .expect("utf8 err");
        assert!(err_msg.is_empty(), "expected empty error, got: {}", err_msg);

        let link = Command::new(test_tool("CC", "/usr/bin/clang", "clang"))
            .arg(&obj_path)
            .arg(&rt_a)
            .arg("-lpthread")
            .arg("-lm")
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
        assert_eq!(run.status.code(), Some(7), "stderr:\n{}", stderr);
        assert_eq!(stdout, "0");
        assert!(
            !stderr.contains("PERCEUS RC LEAK"),
            "unexpected Perceus RC leak:\n{}",
            stderr
        );

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    fn portable_simd_legalize_program_json() -> String {
        // Tests Simd F32 2 (sub-128), Simd F32 4 (native 128), Simd F32 8 (K=2), Simd I32 16 (K=4)
        // including multi-value I8X16 fast function params and returns.
        r#"{
          "module_name": "portable_simd_legalize",
          "entry_fn": "tky_psimd_main",
          "functions": [
            {
              "symbol": "tky_add_f32x2",
              "params": ["a", "b"],
              "locals_count": 3,
              "simd_local_tys": [
                {"local": 0, "ty": "F32x2"},
                {"local": 1, "ty": "F32x2"},
                {"local": 2, "ty": "F32x2"}
              ],
              "is_fast": true,
              "param_tys": ["Simd:F32x2", "Simd:F32x2"],
              "ret_ty": "Simd:F32x2",
              "local_tys": ["Simd:F32x2", "Simd:F32x2", "Simd:F32x2"],
              "ret_local": 2,
              "body": [
                {"op": "AssignCopy", "dst": 0, "src": {"kind": "Param", "index": 0}},
                {"op": "AssignCopy", "dst": 1, "src": {"kind": "Param", "index": 1}},
                {"op": "SimdBinary", "dst": 2, "ty": "F32x2", "binop": "Add", "lhs": 0, "rhs": 1}
              ]
            },
            {
              "symbol": "tky_add_f32x8",
              "params": ["a", "b"],
              "locals_count": 3,
              "simd_local_tys": [
                {"local": 0, "ty": "F32x8"},
                {"local": 1, "ty": "F32x8"},
                {"local": 2, "ty": "F32x8"}
              ],
              "is_fast": true,
              "param_tys": ["Simd:F32x8", "Simd:F32x8"],
              "ret_ty": "Simd:F32x8",
              "local_tys": ["Simd:F32x8", "Simd:F32x8", "Simd:F32x8"],
              "ret_local": 2,
              "body": [
                {"op": "AssignCopy", "dst": 0, "src": {"kind": "Param", "index": 0}},
                {"op": "AssignCopy", "dst": 1, "src": {"kind": "Param", "index": 1}},
                {"op": "SimdBinary", "dst": 2, "ty": "F32x8", "binop": "Add", "lhs": 0, "rhs": 1}
              ]
            },
            {
              "symbol": "tky_add_i32x16",
              "params": ["a", "b"],
              "locals_count": 3,
              "simd_local_tys": [
                {"local": 0, "ty": "I32x16"},
                {"local": 1, "ty": "I32x16"},
                {"local": 2, "ty": "I32x16"}
              ],
              "is_fast": true,
              "param_tys": ["Simd:I32x16", "Simd:I32x16"],
              "ret_ty": "Simd:I32x16",
              "local_tys": ["Simd:I32x16", "Simd:I32x16", "Simd:I32x16"],
              "ret_local": 2,
              "body": [
                {"op": "AssignCopy", "dst": 0, "src": {"kind": "Param", "index": 0}},
                {"op": "AssignCopy", "dst": 1, "src": {"kind": "Param", "index": 1}},
                {"op": "SimdBinary", "dst": 2, "ty": "I32x16", "binop": "Add", "lhs": 0, "rhs": 1}
              ]
            },
            {
              "symbol": "tky_psimd_main",
              "params": [],
              "locals_count": 20,
              "simd_local_tys": [
                {"local": 2, "ty": "F32x2"},
                {"local": 3, "ty": "F32x2"},
                {"local": 4, "ty": "F32x2"},
                {"local": 5, "ty": "F32x8"},
                {"local": 6, "ty": "F32x8"},
                {"local": 7, "ty": "F32x8"},
                {"local": 8, "ty": "I32x16"},
                {"local": 9, "ty": "I32x16"},
                {"local": 10, "ty": "I32x16"},
                {"local": 11, "ty": "F32x4"}
              ],
              "ret_local": 19,
              "body": [
                {"op": "ConstNum", "dst": 0, "num_ty": "F32", "bits": 1065353216},
                {"op": "ConstNum", "dst": 1, "num_ty": "F32", "bits": 1073741824},
                {"op": "SimdSplat", "dst": 2, "ty": "F32x2", "scalar": 0},
                {"op": "SimdSplat", "dst": 3, "ty": "F32x2", "scalar": 1},
                {"op": "CallDirect", "dst": 4, "symbol": "tky_add_f32x2", "args": [2, 3]},
                {"op": "SimdReduce", "dst": 12, "ty": "F32x2", "reduceop": "ReduceAdd", "lhs": 4},
                {"op": "ConstNum", "dst": 13, "num_ty": "F32", "bits": 1086324736},
                {"op": "NumBinary", "dst": 14, "num_ty": "F32", "binop": "Eq", "lhs": 12, "rhs": 13},
                {"op": "CallBuiltin", "dst": 15, "builtin": "TestAssertTrue", "args": [14]},

                {"op": "SimdSplat", "dst": 11, "ty": "F32x4", "scalar": 1},
                {"op": "SimdReduce", "dst": 12, "ty": "F32x4", "reduceop": "ReduceAdd", "lhs": 11},
                {"op": "ConstNum", "dst": 13, "num_ty": "F32", "bits": 1090519040},
                {"op": "NumBinary", "dst": 14, "num_ty": "F32", "binop": "Eq", "lhs": 12, "rhs": 13},
                {"op": "CallBuiltin", "dst": 15, "builtin": "TestAssertTrue", "args": [14]},

                {"op": "SimdSplat", "dst": 5, "ty": "F32x8", "scalar": 0},
                {"op": "SimdSplat", "dst": 6, "ty": "F32x8", "scalar": 1},
                {"op": "CallDirect", "dst": 7, "symbol": "tky_add_f32x8", "args": [5, 6]},
                {"op": "SimdReduce", "dst": 12, "ty": "F32x8", "reduceop": "ReduceAdd", "lhs": 7},
                {"op": "ConstNum", "dst": 13, "num_ty": "F32", "bits": 1103101952},
                {"op": "NumBinary", "dst": 14, "num_ty": "F32", "binop": "Eq", "lhs": 12, "rhs": 13},
                {"op": "CallBuiltin", "dst": 15, "builtin": "TestAssertTrue", "args": [14]},

                {"op": "ConstNum", "dst": 16, "num_ty": "I32", "bits": 3},
                {"op": "ConstNum", "dst": 17, "num_ty": "I32", "bits": 4},
                {"op": "SimdSplat", "dst": 8, "ty": "I32x16", "scalar": 16},
                {"op": "SimdSplat", "dst": 9, "ty": "I32x16", "scalar": 17},
                {"op": "CallDirect", "dst": 10, "symbol": "tky_add_i32x16", "args": [8, 9]},
                {"op": "SimdReduce", "dst": 12, "ty": "I32x16", "reduceop": "ReduceAdd", "lhs": 10},
                {"op": "ConstInt", "dst": 18, "value": 112},
                {"op": "CallBuiltin", "dst": 15, "builtin": "TestAssertEq", "args": [12, 18]},

                {"op": "ConstString", "dst": 18, "value": "PSIMD_OK"},
                {"op": "CallBuiltin", "dst": 15, "builtin": "IoPrint", "args": [18]},
                {"op": "ConstUnit", "dst": 19}
              ]
            }
          ]
        }"#.to_string()
    }

    #[test]
    fn portable_simd_multi_value_legalize_aarch64_and_x86_64() {
        let tmp_dir = std::env::temp_dir().join(format!("tky_cl_psimd_leg_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).expect("create tmp_dir");

        let json = portable_simd_legalize_program_json();
        let program: MirWireProgram =
            serde_json::from_str(&json).expect("parse portable simd json");

        for tstr in ["aarch64-unknown-linux-gnu", "x86_64-unknown-linux-gnu"] {
            let triple: Triple = tstr.parse().expect("parse triple");
            let obj = tmp_dir.join(format!("psimd_{}.o", tstr));
            let n = emit_object_for_triple(&program, &triple, &obj)
                .unwrap_or_else(|e| panic!("{} failed: {}", tstr, e));
            assert!(n > 0);
        }

        let rt_a = build_runtime_staticlib(&tmp_dir);
        let host_obj = tmp_dir.join("psimd_host.o");
        let host_bin = tmp_dir.join("psimd_host");
        emit_object(&program, &host_obj).expect("emit host portable simd obj");
        let link = Command::new(test_tool("CC", "/usr/bin/clang", "clang"))
            .arg(&host_obj)
            .arg(&rt_a)
            .arg("-lpthread")
            .arg("-lm")
            .arg("-o")
            .arg(&host_bin)
            .output()
            .expect("link portable simd bin");
        assert!(
            link.status.success(),
            "link failed:\n{}",
            String::from_utf8_lossy(&link.stderr)
        );
        let run = Command::new(&host_bin).output().expect("run portable simd");
        let stdout = String::from_utf8_lossy(&run.stdout);
        let stderr = String::from_utf8_lossy(&run.stderr);
        assert!(run.status.success(), "stderr={}", stderr);
        assert_eq!(stdout, "PSIMD_OK");
        assert!(!stderr.contains("PERCEUS RC LEAK"), "stderr={}", stderr);

        let _ = fs::remove_dir_all(&tmp_dir);
    }
}
