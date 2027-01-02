mod engine;
mod plugin_sandbox;

use std::cell::RefCell;
use std::collections::HashMap;
use std::ffi::{CStr, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use wasmtime::Engine;

pub use crate::engine::ErrorKind;
use crate::engine::{BridgeError, CacheStats, ComponentCache, build_engine};
use crate::plugin_sandbox::{Diagnostic, EvalResponse, PluginSession, Severity};

const STATUS_OK: i32 = 1;
const STATUS_ERR: i32 = 0;
const STATUS_INVALID_OUT: i32 = -1;

const MAX_DIAG_COUNT: usize = 65_536;
const MAX_OUTPUT_FRAME_BYTES: usize = 16 * 1024 * 1024;
const MAX_INPUT_BYTES: usize = 32 * 1024 * 1024;

type SessionTable = HashMap<i64, Arc<Mutex<PluginSession>>>;

static ENGINE: OnceLock<Result<Engine, String>> = OnceLock::new();
static COMPONENT_CACHE: OnceLock<Mutex<ComponentCache>> = OnceLock::new();
static SESSION_TABLE: OnceLock<Mutex<SessionTable>> = OnceLock::new();
static NEXT_SESSION_ID: AtomicI64 = AtomicI64::new(1);

thread_local! {
    static LAST_BIN: RefCell<Vec<u8>> = RefCell::new(Vec::with_capacity(4096));
}

fn global_engine() -> Result<&'static Engine, BridgeError> {
    let res = ENGINE.get_or_init(|| build_engine().map_err(|e| e.message));
    res.as_ref()
        .map_err(|msg| BridgeError::compile_error(msg.clone()))
}

fn global_cache() -> &'static Mutex<ComponentCache> {
    COMPONENT_CACHE.get_or_init(|| Mutex::new(ComponentCache::new()))
}

fn global_sessions() -> &'static Mutex<SessionTable> {
    SESSION_TABLE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn alloc_session_handle(session: PluginSession) -> Result<i64, BridgeError> {
    let handle = NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed);
    if handle <= 0 {
        return Err(BridgeError::runtime_trap("session handle space exhausted"));
    }
    let mut table = global_sessions()
        .lock()
        .map_err(|_| BridgeError::runtime_trap("session table mutex is poisoned"))?;
    table.insert(handle, Arc::new(Mutex::new(session)));
    Ok(handle)
}

fn get_session(handle: i64) -> Result<Arc<Mutex<PluginSession>>, BridgeError> {
    let table = global_sessions()
        .lock()
        .map_err(|_| BridgeError::runtime_trap("session table mutex is poisoned"))?;
    table.get(&handle).cloned().ok_or_else(|| {
        BridgeError::invalid_input(format!("unknown plugin session handle {handle}"))
    })
}

unsafe fn cstr_to_str<'a>(ptr: *const c_char, name: &str) -> Result<&'a str, BridgeError> {
    if ptr.is_null() {
        return Err(BridgeError::invalid_input(format!(
            "{name} pointer is null"
        )));
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|e| BridgeError::invalid_input(format!("{name} is not valid UTF-8: {e}")))
}

unsafe fn slice_from_raw<'a>(
    ptr: *const u8,
    len: usize,
    name: &str,
) -> Result<&'a [u8], BridgeError> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err(BridgeError::invalid_input(format!(
            "{name} pointer is null with non-zero length {len}"
        )));
    }
    if len > MAX_INPUT_BYTES {
        return Err(BridgeError::invalid_input(format!(
            "{name} exceeds maximum length ({MAX_INPUT_BYTES})"
        )));
    }
    Ok(unsafe { std::slice::from_raw_parts(ptr, len) })
}

fn push_bytes_u32(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), BridgeError> {
    let len = u32::try_from(bytes.len())
        .map_err(|_| BridgeError::runtime_trap("output frame field exceeds u32 length"))?;
    let next = out
        .len()
        .checked_add(4)
        .and_then(|n| n.checked_add(bytes.len()))
        .ok_or_else(|| BridgeError::runtime_trap("output frame size overflow"))?;
    if next > MAX_OUTPUT_FRAME_BYTES {
        return Err(BridgeError::runtime_trap(format!(
            "output frame exceeds maximum size ({MAX_OUTPUT_FRAME_BYTES} bytes)"
        )));
    }
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(bytes);
    Ok(())
}

fn ensure_frame_capacity(out: &[u8], extra: usize) -> Result<(), BridgeError> {
    let next = out
        .len()
        .checked_add(extra)
        .ok_or_else(|| BridgeError::runtime_trap("output frame size overflow"))?;
    if next > MAX_OUTPUT_FRAME_BYTES {
        return Err(BridgeError::runtime_trap(format!(
            "output frame exceeds maximum size ({MAX_OUTPUT_FRAME_BYTES} bytes)"
        )));
    }
    Ok(())
}

fn write_err_frame(out: &mut Vec<u8>, err: &BridgeError) {
    out.clear();
    out.push(0);
    out.push(err.kind.as_byte());
    let max_msg = MAX_OUTPUT_FRAME_BYTES.saturating_sub(6);
    let msg = err.message.as_bytes();
    let len = msg.len().min(max_msg).min(u32::MAX as usize);
    out.extend_from_slice(&(len as u32).to_le_bytes());
    out.extend_from_slice(&msg[..len]);
}

fn severity_to_byte(sev: Severity) -> u8 {
    match sev {
        Severity::Error => 0,
        Severity::Warning => 1,
        Severity::Info => 2,
    }
}

fn write_open_ok_frame(
    out: &mut Vec<u8>,
    handle: i64,
    cache_hit: bool,
    sha256_hex: &str,
) -> Result<(), BridgeError> {
    out.clear();
    ensure_frame_capacity(out, 1 + 8 + 1)?;
    out.push(1);
    out.extend_from_slice(&handle.to_le_bytes());
    out.push(u8::from(cache_hit));
    push_bytes_u32(out, sha256_hex.as_bytes())
}

fn write_diagnostic(out: &mut Vec<u8>, diag: &Diagnostic) -> Result<(), BridgeError> {
    ensure_frame_capacity(out, 8 * 4 + 1)?;
    out.extend_from_slice(&diag.line.to_le_bytes());
    out.extend_from_slice(&diag.col.to_le_bytes());
    out.extend_from_slice(&diag.end_line.to_le_bytes());
    out.extend_from_slice(&diag.end_col.to_le_bytes());
    out.push(severity_to_byte(diag.severity));
    push_bytes_u32(out, diag.code.as_bytes())?;
    push_bytes_u32(out, diag.message.as_bytes())?;
    match &diag.fix {
        None => {
            ensure_frame_capacity(out, 1)?;
            out.push(0);
        }
        Some(edit) => {
            ensure_frame_capacity(out, 1 + 8 * 4)?;
            out.push(1);
            out.extend_from_slice(&edit.start_line.to_le_bytes());
            out.extend_from_slice(&edit.start_col.to_le_bytes());
            out.extend_from_slice(&edit.end_line.to_le_bytes());
            out.extend_from_slice(&edit.end_col.to_le_bytes());
            push_bytes_u32(out, edit.replacement.as_bytes())?;
        }
    }
    Ok(())
}

fn write_eval_ok_frame(out: &mut Vec<u8>, resp: &EvalResponse) -> Result<(), BridgeError> {
    if resp.diagnostics.len() > MAX_DIAG_COUNT {
        return Err(BridgeError::runtime_trap(format!(
            "plugin returned {} diagnostics, exceeding limit ({MAX_DIAG_COUNT})",
            resp.diagnostics.len()
        )));
    }
    out.clear();
    ensure_frame_capacity(out, 1 + 8 + 8 + 8 + 4)?;
    out.push(1);
    out.extend_from_slice(&resp.elapsed_us.to_le_bytes());
    out.extend_from_slice(&resp.live_allocations.to_le_bytes());
    out.extend_from_slice(&resp.eval_count.to_le_bytes());
    out.extend_from_slice(&(resp.diagnostics.len() as u32).to_le_bytes());
    for diag in &resp.diagnostics {
        write_diagnostic(out, diag)?;
    }
    Ok(())
}

fn write_cache_stats_ok_frame(out: &mut Vec<u8>, stats: CacheStats) {
    out.clear();
    out.push(1);
    out.extend_from_slice(&stats.entries.to_le_bytes());
    out.extend_from_slice(&stats.hits.to_le_bytes());
    out.extend_from_slice(&stats.misses.to_le_bytes());
}

unsafe fn finish_bin_frame<T>(
    out_ptr: *mut *const u8,
    out_len: *mut usize,
    run: impl FnOnce() -> Result<T, BridgeError>,
    encode: impl FnOnce(&mut Vec<u8>, T) -> Result<(), BridgeError>,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return STATUS_INVALID_OUT;
    }
    unsafe {
        out_ptr.write(std::ptr::null());
        out_len.write(0);
    }
    let outcome = catch_unwind(AssertUnwindSafe(|| {
        let result = run();
        let mut status = STATUS_ERR;
        LAST_BIN.with_borrow_mut(|buf| {
            match result {
                Ok(value) => match encode(buf, value) {
                    Ok(()) => {
                        status = STATUS_OK;
                    }
                    Err(err) => {
                        write_err_frame(buf, &err);
                        status = STATUS_ERR;
                    }
                },
                Err(err) => {
                    write_err_frame(buf, &err);
                    status = STATUS_ERR;
                }
            }
            unsafe {
                out_ptr.write(buf.as_ptr());
                out_len.write(buf.len());
            }
        });
        status
    }));
    match outcome {
        Ok(status) => status,
        Err(_) => {
            let _ = catch_unwind(AssertUnwindSafe(|| {
                LAST_BIN.with(|cell| {
                    if let Ok(mut buf) = cell.try_borrow_mut() {
                        write_err_frame(
                            &mut buf,
                            &BridgeError::runtime_trap(
                                "internal panic caught in tky-wasmtime-bridge",
                            ),
                        );
                        unsafe {
                            out_ptr.write(buf.as_ptr());
                            out_len.write(buf.len());
                        }
                    }
                });
            }));
            STATUS_ERR
        }
    }
}

fn cache_stats() -> Result<CacheStats, BridgeError> {
    let guard = global_cache()
        .lock()
        .map_err(|_| BridgeError::runtime_trap("component cache mutex is poisoned"))?;
    Ok(guard.stats())
}

fn cache_clear() -> Result<usize, BridgeError> {
    let mut guard = global_cache()
        .lock()
        .map_err(|_| BridgeError::runtime_trap("component cache mutex is poisoned"))?;
    Ok(guard.clear())
}

/// Open a reusable, zero-import sandboxed Wasm Component Model check plugin session.
///
/// # Safety
/// `wasm_path` must be null or a valid NUL-terminated UTF-8 string. `out_ptr` and `out_len` must
/// be valid writable pointers. The returned slice stays valid on the calling thread until the next
/// binary-frame call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_wasmtime_plugin_open(
    wasm_path: *const c_char,
    fuel_limit: i64,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    unsafe {
        finish_bin_frame(
            out_ptr,
            out_len,
            || {
                let path = cstr_to_str(wasm_path, "wasm_path")?;
                let engine = global_engine()?;
                let session =
                    plugin_sandbox::open_session(engine, global_cache(), path, fuel_limit)?;
                let cache_hit = session.cache_hit;
                let sha256_hex = session.module_sha256.clone();
                let handle = alloc_session_handle(session)?;
                Ok((handle, cache_hit, sha256_hex))
            },
            |buf, (handle, hit, sha)| write_open_ok_frame(buf, handle, hit, &sha),
        )
    }
}

/// Evaluate an open Wasm Component Model check plugin session with raw binary slices.
///
/// # Safety
/// Each `*_ptr` must be readable for its corresponding `*_len` bytes when `*_len > 0`. `out_ptr`
/// and `out_len` must be valid writable pointers. The returned slice stays valid on the calling
/// thread until the next binary-frame call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_wasmtime_plugin_eval(
    session_handle: i64,
    file_ptr: *const u8,
    file_len: usize,
    source_ptr: *const u8,
    source_len: usize,
    ast_arena_ptr: *const u8,
    ast_arena_len: usize,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    unsafe {
        finish_bin_frame(
            out_ptr,
            out_len,
            || {
                let file = slice_from_raw(file_ptr, file_len, "file")?;
                let source = slice_from_raw(source_ptr, source_len, "source")?;
                let ast_arena = slice_from_raw(ast_arena_ptr, ast_arena_len, "ast_arena")?;
                let session_arc = get_session(session_handle)?;
                let mut session = session_arc
                    .lock()
                    .map_err(|_| BridgeError::runtime_trap("plugin session mutex is poisoned"))?;
                plugin_sandbox::eval_session(&mut session, file, source, ast_arena)
            },
            |buf, resp| write_eval_ok_frame(buf, &resp),
        )
    }
}

/// Close and drop an open plugin session.
///
/// Returns `1` if closed, `0` if the handle was unknown, or `-1` if the session table lock is
/// poisoned.
#[unsafe(no_mangle)]
pub extern "C" fn tky_wasmtime_plugin_close(session_handle: i64) -> i64 {
    catch_unwind(AssertUnwindSafe(|| match global_sessions().lock() {
        Ok(mut table) => i64::from(table.remove(&session_handle).is_some()),
        Err(_) => -1,
    }))
    .unwrap_or(-1)
}

/// Return hit/miss/entry statistics for the compiled component cache as a binary frame.
///
/// # Safety
/// `out_ptr` and `out_len` must be valid writable pointers. The returned slice stays valid on the
/// calling thread until the next binary-frame call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_wasmtime_cache_stats_bin(
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    unsafe {
        finish_bin_frame(out_ptr, out_len, cache_stats, |buf, stats| {
            write_cache_stats_ok_frame(buf, stats);
            Ok(())
        })
    }
}

/// Clear the process-wide compiled component cache and return the number of evicted entries.
#[unsafe(no_mangle)]
pub extern "C" fn tky_wasmtime_cache_clear() -> i64 {
    catch_unwind(AssertUnwindSafe(|| {
        cache_clear()
            .map(|n| i64::try_from(n).unwrap_or(i64::MAX))
            .unwrap_or(-1)
    }))
    .unwrap_or(-1)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;
    use std::sync::atomic::AtomicU64;

    use crate::engine::ErrorKind;

    static COMPILATION: std::sync::RwLock<()> = std::sync::RwLock::new(());
    static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

    pub(crate) fn concurrent_compilation() -> std::sync::RwLockReadGuard<'static, ()> {
        COMPILATION
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    struct TempFile(std::path::PathBuf);

    impl TempFile {
        fn new(label: &str, bytes: &[u8]) -> Result<Self, BridgeError> {
            let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "tky_wasmtime_bridge_test_{label}_{}_{seq}.wasm",
                std::process::id()
            ));
            std::fs::write(&path, bytes)
                .map_err(|e| BridgeError::io_failure(format!("write temp file failed: {e}")))?;
            Ok(Self(path))
        }

        fn path(&self) -> &std::path::Path {
            &self.0
        }
    }

    impl Drop for TempFile {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    struct FrameReader<'a> {
        bytes: &'a [u8],
        pos: usize,
    }

    impl<'a> FrameReader<'a> {
        fn new(bytes: &'a [u8]) -> Self {
            Self { bytes, pos: 0 }
        }

        fn u8(&mut self) -> u8 {
            let v = self.bytes[self.pos];
            self.pos += 1;
            v
        }

        fn u32(&mut self) -> u32 {
            let mut arr = [0u8; 4];
            arr.copy_from_slice(&self.bytes[self.pos..self.pos + 4]);
            self.pos += 4;
            u32::from_le_bytes(arr)
        }

        fn u64(&mut self) -> u64 {
            let mut arr = [0u8; 8];
            arr.copy_from_slice(&self.bytes[self.pos..self.pos + 8]);
            self.pos += 8;
            u64::from_le_bytes(arr)
        }

        fn i64(&mut self) -> i64 {
            let mut arr = [0u8; 8];
            arr.copy_from_slice(&self.bytes[self.pos..self.pos + 8]);
            self.pos += 8;
            i64::from_le_bytes(arr)
        }

        fn string(&mut self) -> String {
            let len = self.u32() as usize;
            let s = std::str::from_utf8(&self.bytes[self.pos..self.pos + len])
                .expect("valid UTF-8 in frame")
                .to_owned();
            self.pos += len;
            s
        }

        fn is_eof(&self) -> bool {
            self.pos == self.bytes.len()
        }
    }

    fn read_frame(ptr: *const u8, len: usize) -> Vec<u8> {
        assert!(!ptr.is_null());
        unsafe { std::slice::from_raw_parts(ptr, len) }.to_vec()
    }

    fn wit_types_wat() -> &'static str {
        r#"
          (type $severity-def (enum "error" "warning" "info"))
          (export $severity "severity" (type $severity-def))
          (type $text-edit-def (record
            (field "start-line" s64)
            (field "start-col" s64)
            (field "end-line" s64)
            (field "end-col" s64)
            (field "replacement" string)))
          (export $text-edit "text-edit" (type $text-edit-def))
          (type $diagnostic-def (record
            (field "line" s64)
            (field "col" s64)
            (field "end-line" s64)
            (field "end-col" s64)
            (field "code" string)
            (field "severity" $severity)
            (field "message" string)
            (field "fix" (option $text-edit))))
          (export $diagnostic "diagnostic" (type $diagnostic-def))
          (type $check-input-def (record
            (field "file" string)
            (field "source" (list u8))
            (field "ast-arena" (list u8))))
          (export $check-input "check-input" (type $check-input-def))
          (type $diag-list (list $diagnostic))
        "#
    }

    fn empty_check_component_wat() -> String {
        format!(
            r#"
            (component
              (core module $m
                (memory (export "memory") 1)
                (global $bump (mut i32) (i32.const 1024))
                (func (export "realloc") (param $old i32) (param $old_size i32) (param $align i32) (param $new_size i32) (result i32)
                  (local $p i32)
                  (local.set $p (global.get $bump))
                  (global.set $bump (i32.add (local.get $p) (local.get $new_size)))
                  (local.get $p))
                (func (export "check") (param i32 i32 i32 i32 i32 i32) (result i32)
                  (i32.store (i32.const 0) (i32.const 0))
                  (i32.store (i32.const 4) (i32.const 0))
                  (i32.const 0))
              )
              (core instance $i (instantiate $m))
              {}
              (func $check (param "input" $check-input) (result $diag-list)
                (canon lift (core func $i "check")
                  (memory (core memory $i "memory"))
                  (realloc (core func $i "realloc"))))
              (export "check" (func $check))
            )
            "#,
            wit_types_wat()
        )
    }

    fn diagnostic_stateful_component_wat() -> String {
        // Canonical ABI layout for diagnostic (8-byte aligned):
        //  0: line (i64)
        //  8: col (i64)
        // 16: end-line (i64)
        // 24: end-col (i64)
        // 32: code ptr (i32)
        // 36: code len (i32)
        // 40: severity discriminant (u8, 0=error, 1=warning, 2=info)
        // 41..44: padding (3)
        // 44: message ptr (i32)
        // 48: message len (i32)
        // 52..56: padding (4)
        // 56: fix tag (u8, 0=none, 1=some)
        // 57..64: padding (7)
        // 64: fix.start-line (i64)
        // 72: fix.start-col (i64)
        // 80: fix.end-line (i64)
        // 88: fix.end-col (i64)
        // 96: fix.replacement ptr (i32)
        // 100: fix.replacement len (i32)
        // Total size = 104 bytes.
        format!(
            r#"
            (component
              (core module $m
                (memory (export "memory") 1)
                (global $bump (mut i32) (i32.const 4096))
                (global $calls (mut i64) (i64.const 0))
                (data (i32.const 64) "W001")
                (data (i32.const 80) "use const")
                (data (i32.const 96) "const x = 1")
                (func (export "realloc") (param i32 i32 i32 i32) (result i32)
                  (local $p i32)
                  (local.set $p (global.get $bump))
                  (global.set $bump (i32.add (local.get $p) (local.get 3)))
                  (local.get $p))
                (func (export "live") (result i64)
                  (i64.const 0))
                (func (export "check") (param $fp i32) (param $fl i32) (param $sp i32) (param $sl i32) (param $ap i32) (param $al i32) (result i32)
                  (local $base i32)
                  (global.set $calls (i64.add (global.get $calls) (i64.const 1)))
                  (local.set $base (i32.const 512))
                  (i64.store offset=0 (local.get $base) (global.get $calls))
                  (i64.store offset=8 (local.get $base) (i64.extend_i32_u (local.get $fl)))
                  (i64.store offset=16 (local.get $base) (i64.extend_i32_u (local.get $sl)))
                  (i64.store offset=24 (local.get $base) (i64.extend_i32_u (local.get $al)))
                  (i32.store offset=32 (local.get $base) (i32.const 64))
                  (i32.store offset=36 (local.get $base) (i32.const 4))
                  (i32.store8 offset=40 (local.get $base) (i32.const 1))
                  (i32.store offset=44 (local.get $base) (i32.const 80))
                  (i32.store offset=48 (local.get $base) (i32.const 9))
                  (i32.store8 offset=56 (local.get $base) (i32.const 1))
                  (i64.store offset=64 (local.get $base) (i64.const 1))
                  (i64.store offset=72 (local.get $base) (i64.const 0))
                  (i64.store offset=80 (local.get $base) (i64.const 1))
                  (i64.store offset=88 (local.get $base) (i64.const 3))
                  (i32.store offset=96 (local.get $base) (i32.const 96))
                  (i32.store offset=100 (local.get $base) (i32.const 11))
                  (i32.store offset=0 (i32.const 256) (local.get $base))
                  (i32.store offset=4 (i32.const 256) (i32.const 1))
                  (i32.const 256))
              )
              (core instance $i (instantiate $m))
              {}
              (func $check (param "input" $check-input) (result $diag-list)
                (canon lift (core func $i "check")
                  (memory (core memory $i "memory"))
                  (realloc (core func $i "realloc"))))
              (func $live (result s64)
                (canon lift (core func $i "live")))
              (export "check" (func $check))
              (export "tky-live-allocations" (func $live))
            )
            "#,
            wit_types_wat()
        )
    }

    #[test]
    fn clean_eval_and_session_reuse_persist_guest_state() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let engine = build_engine()?;
        let cache = Mutex::new(ComponentCache::new());

        let clean_wat = empty_check_component_wat();
        let mut clean = plugin_sandbox::open_session_wat(&engine, &cache, &clean_wat, 1_000_000)?;
        assert!(!clean.cache_hit);
        let resp = plugin_sandbox::eval_session(&mut clean, b"a.tky", b"fn x = 1", b"")?;
        assert!(resp.diagnostics.is_empty());
        assert_eq!(resp.live_allocations, 0);
        assert_eq!(resp.eval_count, 1);

        let clean2 = plugin_sandbox::open_session_wat(&engine, &cache, &clean_wat, 1_000_000)?;
        assert!(clean2.cache_hit);
        assert_eq!(clean2.module_sha256, clean.module_sha256);

        let stateful_wat = diagnostic_stateful_component_wat();
        let mut sess = plugin_sandbox::open_session_wat(&engine, &cache, &stateful_wat, 1_000_000)?;
        let r1 = plugin_sandbox::eval_session(&mut sess, b"file.tky", b"src", b"ast!")?;
        assert_eq!(r1.eval_count, 1);
        assert_eq!(r1.live_allocations, 0);
        assert_eq!(r1.diagnostics.len(), 1);
        let d1 = &r1.diagnostics[0];
        assert_eq!(d1.line, 1);
        assert_eq!(d1.col, 8);
        assert_eq!(d1.end_line, 3);
        assert_eq!(d1.end_col, 4);
        assert_eq!(d1.code, "W001");
        assert_eq!(d1.severity, Severity::Warning);
        assert_eq!(d1.message, "use const");
        let fix = d1.fix.as_ref().expect("expected text edit fix");
        assert_eq!(fix.start_line, 1);
        assert_eq!(fix.start_col, 0);
        assert_eq!(fix.end_line, 1);
        assert_eq!(fix.end_col, 3);
        assert_eq!(fix.replacement, "const x = 1");

        // Second call reuses the same instance: guest global $calls increments to 2.
        let r2 = plugin_sandbox::eval_session(&mut sess, b"", b"", b"")?;
        assert_eq!(r2.eval_count, 2);
        assert_eq!(r2.diagnostics[0].line, 2);
        assert_eq!(r2.diagnostics[0].col, 0);
        assert_eq!(r2.diagnostics[0].end_line, 0);
        assert_eq!(r2.diagnostics[0].end_col, 0);
        Ok(())
    }

    #[test]
    fn sandbox_rejects_disallowed_imports_and_headers() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let engine = build_engine()?;
        let cache = Mutex::new(ComponentCache::new());

        let disallowed_imports = [
            (
                "wasi:filesystem/types@0.2.0",
                r#"(import "wasi:filesystem/types@0.2.0" (instance))"#,
            ),
            (
                "wasi-snapshot-preview1",
                r#"(import "wasi-snapshot-preview1" (func))"#,
            ),
            (
                "host-log",
                r#"(import "host-log" (func (param "msg" string)))"#,
            ),
            (
                "my-resource",
                r#"(import "my-resource" (type (sub resource)))"#,
            ),
            (
                "my-nested-resource",
                r#"(import "my-resource" (type $res (sub resource))) (type $own-res (own $res)) (import "wrap" (type (eq $own-res)))"#,
            ),
            ("evil:pkg/mod", r#"(import "evil:pkg/mod" (instance))"#),
        ];
        for (label, import_decl) in disallowed_imports {
            let wat = format!(
                r#"
                (component
                  {import_decl}
                  (core module $m
                    (memory (export "memory") 1)
                    (func (export "realloc") (param i32 i32 i32 i32) (result i32) i32.const 1024)
                    (func (export "check") (param i32 i32 i32 i32 i32 i32) (result i32) i32.const 0)
                  )
                  (core instance $i (instantiate $m))
                  {}
                  (func $check (param "input" $check-input) (result $diag-list)
                    (canon lift (core func $i "check") (memory (core memory $i "memory")) (realloc (core func $i "realloc"))))
                  (export "check" (func $check))
                )
                "#,
                wit_types_wat()
            );
            let err = plugin_sandbox::open_session_wat(&engine, &cache, &wat, 1_000_000)
                .err()
                .expect("disallowed import must be rejected");
            assert_eq!(err.kind, ErrorKind::SandboxViolation, "{label}: {err}");
        }

        // Core Wasm binary header must be rejected as SandboxViolation.
        let core_err = plugin_sandbox::validate_component_binary_header(b"\0asm\x01\x00\x00\x00")
            .expect_err("core wasm rejected");
        assert_eq!(core_err.kind, ErrorKind::SandboxViolation);
        assert!(core_err.message.contains("Core Wasm"));

        // Truncated or bogus headers must be rejected as CompileError.
        for bad in [b"".as_slice(), b"\0asm", b"not wasm"] {
            let err = plugin_sandbox::validate_component_binary_header(bad)
                .expect_err("invalid header rejected");
            assert_eq!(err.kind, ErrorKind::CompileError);
        }

        // Valid component header passes header check.
        plugin_sandbox::validate_component_binary_header(b"\0asm\x0d\x00\x01\x00")?;
        Ok(())
    }

    #[test]
    fn fuel_exhaustion_leak_and_resource_limits_taint_session() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let engine = build_engine()?;
        let cache = Mutex::new(ComponentCache::new());

        // Fuel exhaustion taints session.
        let spin_wat = format!(
            r#"
            (component
              (core module $m
                (memory (export "memory") 1)
                (func (export "realloc") (param i32 i32 i32 i32) (result i32) i32.const 1024)
                (func (export "check") (param i32 i32 i32 i32 i32 i32) (result i32)
                  (loop br 0)
                  unreachable)
              )
              (core instance $i (instantiate $m))
              {}
              (func $check (param "input" $check-input) (result $diag-list)
                (canon lift (core func $i "check") (memory (core memory $i "memory")) (realloc (core func $i "realloc"))))
              (export "check" (func $check))
            )
            "#,
            wit_types_wat()
        );
        let mut spin_sess = plugin_sandbox::open_session_wat(&engine, &cache, &spin_wat, 5_000)?;
        let err = plugin_sandbox::eval_session(&mut spin_sess, b"a.tky", b"", b"")
            .err()
            .expect("infinite loop must exhaust fuel");
        assert_eq!(err.kind, ErrorKind::RuntimeTrap);
        assert!(err.message.contains("fuel"), "{err}");

        let tainted_err = plugin_sandbox::eval_session(&mut spin_sess, b"a.tky", b"", b"")
            .err()
            .expect("tainted session must reject subsequent eval");
        assert_eq!(tainted_err.kind, ErrorKind::RuntimeTrap);
        assert!(tainted_err.message.contains("tainted"), "{tainted_err}");

        // Allocation leak triggers AllocationLeak and taints session.
        let leak_wat = format!(
            r#"
            (component
              (core module $m
                (memory (export "memory") 1)
                (func (export "realloc") (param i32 i32 i32 i32) (result i32) i32.const 1024)
                (func (export "live") (result i64) i64.const 3)
                (func (export "check") (param i32 i32 i32 i32 i32 i32) (result i32)
                  (i32.store (i32.const 0) (i32.const 0))
                  (i32.store (i32.const 4) (i32.const 0))
                  i32.const 0)
              )
              (core instance $i (instantiate $m))
              {}
              (func $check (param "input" $check-input) (result $diag-list)
                (canon lift (core func $i "check") (memory (core memory $i "memory")) (realloc (core func $i "realloc"))))
              (func $live (result s64) (canon lift (core func $i "live")))
              (export "check" (func $check))
              (export "tky-live-allocations" (func $live))
            )
            "#,
            wit_types_wat()
        );
        let mut leak_sess = plugin_sandbox::open_session_wat(&engine, &cache, &leak_wat, 100_000)?;
        let leak_err = plugin_sandbox::eval_session(&mut leak_sess, b"a.tky", b"", b"")
            .err()
            .expect("non-zero live allocations must fail");
        assert_eq!(leak_err.kind, ErrorKind::AllocationLeak);
        assert!(leak_err.message.contains('3'), "{leak_err}");
        assert!(
            plugin_sandbox::eval_session(&mut leak_sess, b"a.tky", b"", b"")
                .err()
                .expect("leaked session tainted")
                .message
                .contains("tainted")
        );

        // Memory growth past 64 MiB and table growth past 65,536 are denied (return -1, so trap here).
        let oom_wat = format!(
            r#"
            (component
              (core module $m
                (memory (export "memory") 1)
                (func (export "realloc") (param i32 i32 i32 i32) (result i32) i32.const 1024)
                (func (export "check") (param i32 i32 i32 i32 i32 i32) (result i32)
                  (if (i32.eq (memory.grow (i32.const 2048)) (i32.const -1))
                    (then unreachable))
                  (i32.const 0))
              )
              (core instance $i (instantiate $m))
              {}
              (func $check (param "input" $check-input) (result $diag-list)
                (canon lift (core func $i "check") (memory (core memory $i "memory")) (realloc (core func $i "realloc"))))
              (export "check" (func $check))
            )
            "#,
            wit_types_wat()
        );
        let mut oom_sess = plugin_sandbox::open_session_wat(&engine, &cache, &oom_wat, 100_000)?;
        let oom_err = plugin_sandbox::eval_session(&mut oom_sess, b"a.tky", b"", b"")
            .err()
            .expect("memory growth > 64 MiB must be denied");
        assert_eq!(oom_err.kind, ErrorKind::RuntimeTrap);

        let table_wat = format!(
            r#"
            (component
              (core module $m
                (memory (export "memory") 1)
                (table 1 funcref)
                (func (export "realloc") (param i32 i32 i32 i32) (result i32) i32.const 1024)
                (func (export "check") (param i32 i32 i32 i32 i32 i32) (result i32)
                  (if (i32.eq (table.grow (ref.null func) (i32.const 65536)) (i32.const -1))
                    (then unreachable))
                  (i32.const 0))
              )
              (core instance $i (instantiate $m))
              {}
              (func $check (param "input" $check-input) (result $diag-list)
                (canon lift (core func $i "check") (memory (core memory $i "memory")) (realloc (core func $i "realloc"))))
              (export "check" (func $check))
            )
            "#,
            wit_types_wat()
        );
        let mut table_sess =
            plugin_sandbox::open_session_wat(&engine, &cache, &table_wat, 100_000)?;
        let table_err = plugin_sandbox::eval_session(&mut table_sess, b"a.tky", b"", b"")
            .err()
            .expect("table growth > 65536 must be denied");
        assert_eq!(table_err.kind, ErrorKind::RuntimeTrap);
        Ok(())
    }

    #[test]
    fn c_abi_binary_frames_roundtrip_and_validate_inputs() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let mut out_ptr = std::ptr::null();
        let mut out_len = 0usize;

        // Null output pointers return -1.
        assert_eq!(
            unsafe {
                tky_wasmtime_plugin_open(std::ptr::null(), 0, std::ptr::null_mut(), &mut out_len)
            },
            STATUS_INVALID_OUT
        );
        assert_eq!(
            unsafe { tky_wasmtime_cache_stats_bin(&mut out_ptr, std::ptr::null_mut()) },
            STATUS_INVALID_OUT
        );

        // Invalid paths produce Err binary frames.
        for path in [std::ptr::null(), c" ".as_ptr(), c"\xff".as_ptr()] {
            let rc = unsafe { tky_wasmtime_plugin_open(path, 0, &mut out_ptr, &mut out_len) };
            assert_eq!(rc, STATUS_ERR);
            let frame = read_frame(out_ptr, out_len);
            let mut r = FrameReader::new(&frame);
            assert_eq!(r.u8(), 0);
            assert_eq!(r.u8(), ErrorKind::InvalidInput.as_byte());
            assert!(!r.string().is_empty());
            assert!(r.is_eof());
        }

        // Core Wasm file is rejected via tky_wasmtime_plugin_open.
        let core_file = TempFile::new("core_wasm", b"\0asm\x01\x00\x00\x00")?;
        let core_c = CString::new(core_file.path().to_str().unwrap())
            .map_err(|e| BridgeError::invalid_input(e.to_string()))?;
        let rc =
            unsafe { tky_wasmtime_plugin_open(core_c.as_ptr(), 0, &mut out_ptr, &mut out_len) };
        assert_eq!(rc, STATUS_ERR);
        let frame = read_frame(out_ptr, out_len);
        let mut r = FrameReader::new(&frame);
        assert_eq!(r.u8(), 0);
        assert_eq!(r.u8(), ErrorKind::SandboxViolation.as_byte());
        assert!(r.string().contains("Core Wasm"));
        assert!(r.is_eof());

        // Symlink file is rejected via tky_wasmtime_plugin_open.
        #[cfg(unix)]
        {
            let link_path = std::env::temp_dir().join(format!(
                "tky_wasmtime_bridge_test_symlink_{}_{}.wasm",
                std::process::id(),
                TEMP_SEQ.fetch_add(1, Ordering::Relaxed)
            ));
            std::os::unix::fs::symlink(core_file.path(), &link_path)
                .map_err(|e| BridgeError::io_failure(e.to_string()))?;
            let link_c = CString::new(link_path.to_str().unwrap())
                .map_err(|e| BridgeError::invalid_input(e.to_string()))?;
            let rc =
                unsafe { tky_wasmtime_plugin_open(link_c.as_ptr(), 0, &mut out_ptr, &mut out_len) };
            let _ = std::fs::remove_file(&link_path);
            assert_eq!(rc, STATUS_ERR);
            let frame = read_frame(out_ptr, out_len);
            let mut r = FrameReader::new(&frame);
            assert_eq!(r.u8(), 0);
            assert_eq!(r.u8(), ErrorKind::SandboxViolation.as_byte());
            assert!(r.string().contains("symlink"));
        }

        // Empty file is rejected.
        let empty_file = TempFile::new("empty", b"")?;
        let empty_c = CString::new(empty_file.path().to_str().unwrap())
            .map_err(|e| BridgeError::invalid_input(e.to_string()))?;
        let rc =
            unsafe { tky_wasmtime_plugin_open(empty_c.as_ptr(), 0, &mut out_ptr, &mut out_len) };
        assert_eq!(rc, STATUS_ERR);
        let frame = read_frame(out_ptr, out_len);
        assert_eq!(frame[0], 0);
        assert_eq!(frame[1], ErrorKind::InvalidInput.as_byte());

        // Register a WAT session directly to test full eval/close binary ABI.
        let engine = global_engine()?;
        let wat = diagnostic_stateful_component_wat();
        let sess = plugin_sandbox::open_session_wat(engine, global_cache(), &wat, 1_000_000)?;
        let handle = alloc_session_handle(sess)?;

        // Empty (NULL, 0) slices work cleanly.
        let rc = unsafe {
            tky_wasmtime_plugin_eval(
                handle,
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                &mut out_ptr,
                &mut out_len,
            )
        };
        assert_eq!(rc, STATUS_OK);
        let frame = read_frame(out_ptr, out_len);
        let mut r = FrameReader::new(&frame);
        assert_eq!(r.u8(), 1);
        let _elapsed = r.u64();
        assert_eq!(r.i64(), 0);
        assert_eq!(r.u64(), 1);
        assert_eq!(r.u32(), 1);
        assert_eq!(r.i64(), 1); // $calls
        assert_eq!(r.i64(), 0); // file len
        assert_eq!(r.i64(), 0); // source len
        assert_eq!(r.i64(), 0); // ast len
        assert_eq!(r.u8(), 1); // warning
        assert_eq!(r.string(), "W001");
        assert_eq!(r.string(), "use const");
        assert_eq!(r.u8(), 1); // has_fix
        assert_eq!(r.i64(), 1);
        assert_eq!(r.i64(), 0);
        assert_eq!(r.i64(), 1);
        assert_eq!(r.i64(), 3);
        assert_eq!(r.string(), "const x = 1");
        assert!(r.is_eof());

        // Invalid UTF-8 file does NOT taint session.
        let bad_utf8 = [0xffu8, 0xfe];
        let rc = unsafe {
            tky_wasmtime_plugin_eval(
                handle,
                bad_utf8.as_ptr(),
                bad_utf8.len(),
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                &mut out_ptr,
                &mut out_len,
            )
        };
        assert_eq!(rc, STATUS_ERR);
        let frame = read_frame(out_ptr, out_len);
        assert_eq!(frame[0], 0);
        assert_eq!(frame[1], ErrorKind::InvalidInput.as_byte());

        // Session is still usable after InvalidInput.
        let rc = unsafe {
            tky_wasmtime_plugin_eval(
                handle,
                b"ok.tky".as_ptr(),
                6,
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                &mut out_ptr,
                &mut out_len,
            )
        };
        assert_eq!(rc, STATUS_OK);
        let frame = read_frame(out_ptr, out_len);
        let mut r = FrameReader::new(&frame);
        assert_eq!(r.u8(), 1);
        let _elapsed = r.u64();
        assert_eq!(r.i64(), 0);
        assert_eq!(r.u64(), 2);

        // Close returns 1 first time, 0 second time, and eval on closed handle errors.
        assert_eq!(tky_wasmtime_plugin_close(handle), 1);
        assert_eq!(tky_wasmtime_plugin_close(handle), 0);
        let rc = unsafe {
            tky_wasmtime_plugin_eval(
                handle,
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                &mut out_ptr,
                &mut out_len,
            )
        };
        assert_eq!(rc, STATUS_ERR);
        let frame = read_frame(out_ptr, out_len);
        assert_eq!(frame[0], 0);
        assert_eq!(frame[1], ErrorKind::InvalidInput.as_byte());

        // Cache stats and clear frames.
        let rc = unsafe { tky_wasmtime_cache_stats_bin(&mut out_ptr, &mut out_len) };
        assert_eq!(rc, STATUS_OK);
        let frame = read_frame(out_ptr, out_len);
        let mut r = FrameReader::new(&frame);
        assert_eq!(r.u8(), 1);
        assert!(r.u64() >= 1);
        let _hits = r.u64();
        assert!(r.u64() >= 1);
        assert!(r.is_eof());
        assert!(tky_wasmtime_cache_clear() >= 1);

        // Panic inside binary frame wrapper produces RuntimeTrap Err frame without unwinding.
        let rc = unsafe {
            finish_bin_frame::<()>(
                &mut out_ptr,
                &mut out_len,
                || panic!("simulated wasmtime panic"),
                |_, ()| Ok(()),
            )
        };
        assert_eq!(rc, STATUS_ERR);
        let frame = read_frame(out_ptr, out_len);
        let mut r = FrameReader::new(&frame);
        assert_eq!(r.u8(), 0);
        assert_eq!(r.u8(), ErrorKind::RuntimeTrap.as_byte());
        assert!(r.string().contains("internal panic caught in tky-wasmtime-bridge"));
        assert!(r.is_eof());
        Ok(())
    }

    #[test]
    fn stack_overflow_on_small_thread_traps_cleanly() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let engine = build_engine()?;
        let cache = Mutex::new(ComponentCache::new());
        let recurse_wat = format!(
            r#"
            (component
              (core module $m
                (memory (export "memory") 1)
                (func (export "realloc") (param i32 i32 i32 i32) (result i32) i32.const 1024)
                (func $rec (param $n i32) (result i32)
                  (i32.add (local.get $n) (call $rec (i32.add (local.get $n) (i32.const 1)))))
                (func (export "check") (param i32 i32 i32 i32 i32 i32) (result i32)
                  (drop (call $rec (i32.const 1)))
                  i32.const 0)
              )
              (core instance $i (instantiate $m))
              {}
              (func $check (param "input" $check-input) (result $diag-list)
                (canon lift (core func $i "check") (memory (core memory $i "memory")) (realloc (core func $i "realloc"))))
              (export "check" (func $check))
            )
            "#,
            wit_types_wat()
        );
        let mut sess = plugin_sandbox::open_session_wat(&engine, &cache, &recurse_wat, 50_000_000)?;
        let handle = std::thread::Builder::new()
            .stack_size(2 * 1024 * 1024)
            .spawn(move || {
                let err = plugin_sandbox::eval_session(&mut sess, b"a.tky", b"", b"")
                    .err()
                    .expect("unbounded recursion must trap");
                assert_eq!(err.kind, ErrorKind::RuntimeTrap, "{err}");
                let tainted = plugin_sandbox::eval_session(&mut sess, b"a.tky", b"", b"")
                    .err()
                    .expect("trapped session must be tainted");
                assert_eq!(tainted.kind, ErrorKind::RuntimeTrap);
                assert!(tainted.message.contains("tainted"));
            })
            .map_err(|e| BridgeError::runtime_trap(format!("spawn failed: {e}")))?;
        handle
            .join()
            .map_err(|_| BridgeError::runtime_trap("stack overflow test thread panicked"))?;
        Ok(())
    }

    #[test]
    fn aliased_string_lifting_is_bounded_by_hostcall_fuel() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let engine = build_engine()?;
        let cache = Mutex::new(ComponentCache::new());
        // 17 pages (~1.06 MiB): fill [16384 .. 16384+1_000_000) with 'a', then return
        // 100 diagnostics aliasing that 1 MiB message slice (~100 MiB > 16 MiB hostcall fuel).
        let aliased_wat = format!(
            r#"
            (component
              (core module $m
                (memory (export "memory") 17)
                (data (i32.const 64) "W999")
                (func (export "realloc") (param i32 i32 i32 i32) (result i32) i32.const 4096)
                (func (export "check") (param i32 i32 i32 i32 i32 i32) (result i32)
                  (local $i i32)
                  (local $off i32)
                  (memory.fill (i32.const 16384) (i32.const 97) (i32.const 1000000))
                  (local.set $i (i32.const 0))
                  (block $done
                    (loop $lp
                      (br_if $done (i32.ge_u (local.get $i) (i32.const 100)))
                      (local.set $off (i32.add (i32.const 512) (i32.mul (local.get $i) (i32.const 104))))
                      (i64.store offset=0 (local.get $off) (i64.const 1))
                      (i64.store offset=8 (local.get $off) (i64.const 1))
                      (i64.store offset=16 (local.get $off) (i64.const 1))
                      (i64.store offset=24 (local.get $off) (i64.const 1))
                      (i32.store offset=32 (local.get $off) (i32.const 64))
                      (i32.store offset=36 (local.get $off) (i32.const 4))
                      (i32.store8 offset=40 (local.get $off) (i32.const 0))
                      (i32.store offset=44 (local.get $off) (i32.const 16384))
                      (i32.store offset=48 (local.get $off) (i32.const 1000000))
                      (i32.store8 offset=56 (local.get $off) (i32.const 0))
                      (local.set $i (i32.add (local.get $i) (i32.const 1)))
                      (br $lp)))
                  (i32.store offset=0 (i32.const 256) (i32.const 512))
                  (i32.store offset=4 (i32.const 256) (i32.const 100))
                  (i32.const 256))
              )
              (core instance $i (instantiate $m))
              {}
              (func $check (param "input" $check-input) (result $diag-list)
                (canon lift (core func $i "check") (memory (core memory $i "memory")) (realloc (core func $i "realloc"))))
              (export "check" (func $check))
            )
            "#,
            wit_types_wat()
        );
        let mut sess = plugin_sandbox::open_session_wat(&engine, &cache, &aliased_wat, 50_000_000)?;
        let err = plugin_sandbox::eval_session(&mut sess, b"a.tky", b"", b"")
            .err()
            .expect("aliased 100 MiB lifting must exhaust hostcall fuel");
        assert_eq!(err.kind, ErrorKind::RuntimeTrap, "{err}");
        let tainted = plugin_sandbox::eval_session(&mut sess, b"a.tky", b"", b"")
            .err()
            .expect("trapped session must be tainted");
        assert_eq!(tainted.kind, ErrorKind::RuntimeTrap);
        assert!(tainted.message.contains("tainted"));
        Ok(())
    }
}
