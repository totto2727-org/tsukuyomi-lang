pub mod component_runner;
pub mod core_runner;
pub mod engine;
pub mod plugin_sandbox;
pub mod tky_abi;

use std::cell::RefCell;
use std::ffi::{CStr, CString, c_char};
use std::sync::{Mutex, OnceLock};

use serde::Serialize;
use wasmtime::Engine;

use crate::component_runner::ComponentRunResponse;
use crate::core_runner::CoreRunResponse;
use crate::engine::{BridgeError, CacheStats, ModuleCache, build_engine};
use crate::plugin_sandbox::CheckPluginResponse;

static ENGINE: OnceLock<Result<Engine, String>> = OnceLock::new();
static MODULE_CACHE: OnceLock<Mutex<ModuleCache>> = OnceLock::new();

thread_local! {
    static LAST_JSON: RefCell<CString> = RefCell::new(CString::default());
}

#[derive(Serialize)]
struct ErrEnvelope<'a> {
    ok: bool,
    error_kind: &'a str,
    message: &'a str,
}

fn global_engine() -> Result<&'static Engine, BridgeError> {
    let res = ENGINE.get_or_init(|| build_engine().map_err(|e| e.message));
    res.as_ref()
        .map_err(|msg| BridgeError::compile_error(msg.clone()))
}

fn global_cache() -> &'static Mutex<ModuleCache> {
    MODULE_CACHE.get_or_init(|| Mutex::new(ModuleCache::new()))
}

fn serialize_json<T: Serialize>(value: &T) -> String {
    serde_json::to_string(value).unwrap_or_else(|_| {
        r#"{"ok":false,"error_kind":"runtime_trap","message":"JSON serialization failed"}"#
            .to_string()
    })
}

fn error_json(err: &BridgeError) -> String {
    serialize_json(&ErrEnvelope {
        ok: false,
        error_kind: err.kind.as_code(),
        message: &err.message,
    })
}

fn store_tls_json(json: String) -> *const c_char {
    let sanitized = if json.as_bytes().contains(&0) {
        json.replace('\0', "\\u0000")
    } else {
        json
    };
    let cstr = CString::new(sanitized).unwrap_or_default();
    LAST_JSON.with(|slot| {
        let mut buf = slot.borrow_mut();
        *buf = cstr;
        buf.as_ptr()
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

fn parse_string_args_json(raw: &str) -> Result<Vec<String>, BridgeError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    serde_json::from_str::<Vec<String>>(trimmed)
        .map_err(|e| BridgeError::invalid_input(format!("invalid args_json: {e}")))
}

pub fn eval_check_plugin(
    wasm_path: &str,
    input_json: &str,
    fuel_limit: i64,
) -> Result<CheckPluginResponse, BridgeError> {
    let engine = global_engine()?;
    plugin_sandbox::eval_check_plugin(engine, global_cache(), wasm_path, input_json, fuel_limit)
}

pub fn run_core_module(
    wasm_path: &str,
    entry: &str,
    args: Vec<String>,
    fuel_yield_interval: i64,
    capture_stdio: bool,
) -> Result<CoreRunResponse, BridgeError> {
    run_core_module_with_memory_limit(
        wasm_path,
        entry,
        args,
        fuel_yield_interval,
        capture_stdio,
        core_runner::resolve_core_max_memory_bytes(core_runner::DEFAULT_CORE_MAX_MEMORY_BYTES),
    )
}

pub fn run_core_module_with_memory_limit(
    wasm_path: &str,
    entry: &str,
    args: Vec<String>,
    fuel_yield_interval: i64,
    capture_stdio: bool,
    max_memory_bytes: usize,
) -> Result<CoreRunResponse, BridgeError> {
    let engine = global_engine()?;
    core_runner::run_core_module_with_memory_limit(
        engine,
        wasm_path,
        entry,
        args,
        fuel_yield_interval,
        capture_stdio,
        max_memory_bytes,
    )
}

pub fn run_component(
    wasm_path: &str,
    invoke: &str,
    args: Vec<String>,
) -> Result<ComponentRunResponse, BridgeError> {
    let engine = global_engine()?;
    component_runner::run_component(engine, wasm_path, invoke, args)
}

pub fn cache_stats() -> Result<CacheStats, BridgeError> {
    let guard = global_cache()
        .lock()
        .map_err(|_| BridgeError::runtime_trap("module cache mutex is poisoned"))?;
    Ok(guard.stats())
}

pub fn cache_clear() -> Result<usize, BridgeError> {
    let mut guard = global_cache()
        .lock()
        .map_err(|_| BridgeError::runtime_trap("module cache mutex is poisoned"))?;
    Ok(guard.clear())
}

/// Evaluate a zero-I/O sandboxed `tky check` plugin using the process-wide SHA-256 module cache.
///
/// # Safety
/// `wasm_path` and `input_json` must be null or valid NUL-terminated UTF-8 strings. The returned
/// pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_wasmtime_eval_check_plugin_cstr(
    wasm_path: *const c_char,
    input_json: *const c_char,
    fuel_limit: i64,
) -> *const c_char {
    let result = (|| {
        let path = unsafe { cstr_to_str(wasm_path, "wasm_path") }?;
        let input = if input_json.is_null() {
            "{}"
        } else {
            unsafe { cstr_to_str(input_json, "input_json") }?
        };
        eval_check_plugin(path, input, fuel_limit)
    })();
    match result {
        Ok(resp) => store_tls_json(serialize_json(&resp)),
        Err(err) => store_tls_json(error_json(&err)),
    }
}

/// Run a Core Wasm module on the async Wasmtime runtime (with fuel auto-yield and no JSPI).
///
/// # Safety
/// `wasm_path`, `entry`, and `args_json` must be null or valid NUL-terminated UTF-8 strings. The
/// returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_wasmtime_run_core_cstr(
    wasm_path: *const c_char,
    entry: *const c_char,
    args_json: *const c_char,
    fuel_yield_interval: i64,
    capture_stdio: i64,
) -> *const c_char {
    let result = (|| {
        let path = unsafe { cstr_to_str(wasm_path, "wasm_path") }?;
        let entry_name = if entry.is_null() {
            ""
        } else {
            unsafe { cstr_to_str(entry, "entry") }?
        };
        let args = if args_json.is_null() {
            Vec::new()
        } else {
            parse_string_args_json(unsafe { cstr_to_str(args_json, "args_json") }?)?
        };
        run_core_module_with_memory_limit(
            path,
            entry_name,
            args,
            fuel_yield_interval,
            capture_stdio != 0,
            core_runner::resolve_core_max_memory_bytes(core_runner::WASM_COMPILER_MAX_MEMORY_BYTES),
        )
    })();
    match result {
        Ok(resp) => store_tls_json(serialize_json(&resp)),
        Err(err) => store_tls_json(error_json(&err)),
    }
}

/// Run a WebAssembly Component Model module with WASI 0.2 support and Canonical ABI `post_return`.
///
/// # Safety
/// `wasm_path`, `invoke`, and `args_json` must be null or valid NUL-terminated UTF-8 strings. The
/// returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_wasmtime_run_component_cstr(
    wasm_path: *const c_char,
    invoke: *const c_char,
    args_json: *const c_char,
) -> *const c_char {
    let result = (|| {
        let path = unsafe { cstr_to_str(wasm_path, "wasm_path") }?;
        let invoke_expr = if invoke.is_null() {
            ""
        } else {
            unsafe { cstr_to_str(invoke, "invoke") }?
        };
        let raw = if args_json.is_null() {
            "[]"
        } else {
            unsafe { cstr_to_str(args_json, "args_json") }?
        };
        if raw.trim_start().starts_with('{') {
            #[derive(serde::Deserialize)]
            #[serde(deny_unknown_fields)]
            struct ComponentArgs {
                wasi: Vec<String>,
                wave: Vec<String>,
            }
            let args: ComponentArgs = serde_json::from_str(raw).map_err(|e| {
                BridgeError::invalid_input(format!("invalid component arguments: {e}"))
            })?;
            component_runner::run_component_fields(
                global_engine()?,
                path,
                invoke_expr,
                args.wasi,
                Some(args.wave),
            )
        } else {
            run_component(path, invoke_expr, parse_string_args_json(raw)?)
        }
    })();
    match result {
        Ok(resp) => store_tls_json(serialize_json(&resp)),
        Err(err) => store_tls_json(error_json(&err)),
    }
}

/// Return cache hit/miss statistics for the compiled plugin module cache as JSON.
///
/// # Safety
/// The returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_wasmtime_cache_stats_cstr() -> *const c_char {
    match cache_stats() {
        Ok(stats) => store_tls_json(serialize_json(&stats)),
        Err(err) => store_tls_json(error_json(&err)),
    }
}

/// Clear the process-wide compiled plugin module cache and return the number of evicted entries.
#[unsafe(no_mangle)]
pub extern "C" fn tky_wasmtime_cache_clear() -> i64 {
    cache_clear()
        .map(|n| i64::try_from(n).unwrap_or(i64::MAX))
        .unwrap_or(-1)
}

/// Free a heap-allocated C string previously allocated by this crate. Passing null is a no-op.
///
/// # Safety
/// `ptr` must be null or a valid pointer allocated via `CString::into_raw` and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_wasmtime_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{Duration, Instant};

    use serde_json::{Value as JsonValue, json};
    use wasmtime::{Caller, Linker, Module, Store};

    use crate::engine::{DEFAULT_CORE_FUEL_LIMIT, ErrorKind, build_tokio_runtime};

    // Compilation tests can overlap each other. Keep their CPU work out of
    // the cached plugin latency measurement, including its warm-up.
    static COMPILATION: std::sync::RwLock<()> = std::sync::RwLock::new(());

    pub(crate) fn concurrent_compilation() -> std::sync::RwLockReadGuard<'static, ()> {
        COMPILATION
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

    fn temp_wasm_file(label: &str, bytes: &[u8]) -> Result<std::path::PathBuf, BridgeError> {
        let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "tky_wasmtime_bridge_test_{label}_{}_{seq}.wasm",
            std::process::id()
        ));
        std::fs::write(&path, bytes)
            .map_err(|e| BridgeError::io_failure(format!("write temp wasm failed: {e}")))?;
        Ok(path)
    }

    fn parse_tls_ptr(ptr: *const c_char) -> Result<JsonValue, BridgeError> {
        if ptr.is_null() {
            return Err(BridgeError::runtime_trap("TLS pointer was null"));
        }
        let s = unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .map_err(|e| BridgeError::runtime_trap(format!("invalid UTF-8: {e}")))?;
        serde_json::from_str(s)
            .map_err(|e| BridgeError::runtime_trap(format!("invalid JSON `{s}`: {e}")))
    }

    fn cstr(s: &str) -> Result<CString, BridgeError> {
        CString::new(s).map_err(|e| BridgeError::invalid_input(e.to_string()))
    }

    #[test]
    fn async_sleep_and_fuel_auto_yield_interleave_on_tokio() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let engine = build_engine()?;
        let wat = r#"
          (module
            (import "env" "clock_sleep_ms" (func $sleep (param i64)))
            (import "env" "clock_now_ms" (func $now (result i64)))
            (memory (export "memory") 1)
            (global $live (mut i64) (i64.const 0))
            (func (export "tky_live_allocations") (result i64)
              (global.get $live))
            (func (export "tky_main") (result i64)
              (local $t0 i64)
              (local $i i64)
              (local $acc i64)
              (local.set $t0 (call $now))
              (call $sleep (i64.const 25))
              (local.set $i (i64.const 0))
              (block $done
                (loop $lp
                  (br_if $done (i64.ge_u (local.get $i) (i64.const 200000)))
                  (local.set $acc (i64.add (local.get $acc) (local.get $i)))
                  (local.set $i (i64.add (local.get $i) (i64.const 1)))
                  (br $lp)))
              (i64.sub (call $now) (local.get $t0)))
          )
        "#;
        let module =
            Module::new(&engine, wat).map_err(|e| BridgeError::compile_error(e.to_string()))?;
        let mut linker = Linker::new(&engine);
        let started = Instant::now();
        linker
            .func_wrap("env", "clock_now_ms", move |_: Caller<'_, ()>| -> i64 {
                i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX)
            })
            .map_err(|e| BridgeError::compile_error(e.to_string()))?;
        linker
            .func_wrap_async(
                "env",
                "clock_sleep_ms",
                |_: Caller<'_, ()>, (ms,): (i64,)| {
                    Box::new(async move {
                        tokio::time::sleep(Duration::from_millis(ms as u64)).await;
                        Ok(())
                    })
                },
            )
            .map_err(|e| BridgeError::compile_error(e.to_string()))?;

        let runtime = build_tokio_runtime()?;
        let (elapsed_ms, ticks, live, fuel_consumed) = runtime.block_on(async {
            let mut store = Store::new(&engine, ());
            store
                .set_fuel(DEFAULT_CORE_FUEL_LIMIT)
                .map_err(|e| BridgeError::runtime_trap(e.to_string()))?;
            store
                .fuel_async_yield_interval(Some(10_000))
                .map_err(|e| BridgeError::runtime_trap(e.to_string()))?;
            let instance = linker
                .instantiate_async(&mut store, &module)
                .await
                .map_err(|e| BridgeError::compile_error(e.to_string()))?;
            let main_fn = instance
                .get_typed_func::<(), i64>(&mut store, "tky_main")
                .map_err(|e| BridgeError::compile_error(e.to_string()))?;
            let live_fn = instance
                .get_typed_func::<(), i64>(&mut store, "tky_live_allocations")
                .map_err(|e| BridgeError::compile_error(e.to_string()))?;

            let done = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
            let done_clone = std::sync::Arc::clone(&done);
            let wasm_fut = async {
                let elapsed = main_fn
                    .call_async(&mut store, ())
                    .await
                    .map_err(|e| BridgeError::runtime_trap(e.to_string()))?;
                done_clone.store(true, Ordering::SeqCst);
                let live_count = live_fn
                    .call_async(&mut store, ())
                    .await
                    .map_err(|e| BridgeError::runtime_trap(e.to_string()))?;
                let consumed =
                    DEFAULT_CORE_FUEL_LIMIT.saturating_sub(store.get_fuel().unwrap_or(0));
                Ok::<(i64, i64, u64), BridgeError>((elapsed, live_count, consumed))
            };
            let ticker_fut = async {
                let mut count = 0u64;
                while !done.load(Ordering::SeqCst) {
                    count += 1;
                    tokio::task::yield_now().await;
                }
                count
            };
            let (wasm_res, tick_count) = tokio::join!(wasm_fut, ticker_fut);
            let (elapsed, live_count, consumed) = wasm_res?;
            Ok::<(i64, u64, i64, u64), BridgeError>((elapsed, tick_count, live_count, consumed))
        })?;

        assert!(
            elapsed_ms >= 20,
            "expected sleep >= 20ms, got {elapsed_ms}ms"
        );
        assert!(
            ticks > 1,
            "expected concurrent ticks > 1 via fuel auto-yield, got {ticks}"
        );
        assert!(
            fuel_consumed > 10_000,
            "expected fuel_consumed > 10_000, got {fuel_consumed}"
        );
        assert_eq!(live, 0);
        Ok(())
    }

    #[test]
    fn check_plugin_caches_module_and_rejects_disallowed_imports() -> Result<(), BridgeError> {
        let engine = build_engine()?;
        let cache = Mutex::new(ModuleCache::new());
        let pure_plugin_wat = r#"
          (module
            (memory (export "memory") 1)
            (global $bump (mut i32) (i32.const 1024))
            (global $live (mut i64) (i64.const 0))
            (data (i32.const 64) "[{\"rule\":\"demo\",\"severity\":\"warning\",\"message\":\"ok\"}]")
            (func (export "tky_plugin_alloc") (param $size i32) (param $align i32) (result i32)
              (local $p i32)
              (local.set $p (global.get $bump))
              (global.set $bump (i32.add (local.get $p) (local.get $size)))
              (global.set $live (i64.add (global.get $live) (i64.const 1)))
              (local.get $p))
            (func (export "tky_plugin_free") (param $ptr i32)
              (global.set $live (i64.sub (global.get $live) (i64.const 1))))
            (func (export "tky_live_allocations") (result i64)
              (global.get $live))
            (func (export "tky_plugin_check") (param $in_ptr i32) (param $in_len i32) (result i64)
              (local $out i32)
              (local.set $out (global.get $bump))
              (global.set $bump (i32.add (local.get $out) (i32.const 64)))
              (global.set $live (i64.add (global.get $live) (i64.const 1)))
              (memory.copy (local.get $out) (i32.const 64) (i32.const 53))
              (i64.or
                (i64.shl (i64.extend_i32_u (local.get $out)) (i64.const 32))
                (i64.const 53)))
          )
        "#;
        let exclusive = COMPILATION
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let first = plugin_sandbox::eval_check_plugin_bytes(
            &engine,
            &cache,
            pure_plugin_wat.as_bytes(),
            r#"{"file":"a.tky"}"#,
            1_000_000,
        )?;
        assert!(!first.cache_hit);
        assert_eq!(first.live_allocations, 0);
        assert!(first.diagnostics_json.contains("\"rule\":\"demo\""));

        let second = plugin_sandbox::eval_check_plugin_bytes(
            &engine,
            &cache,
            pure_plugin_wat.as_bytes(),
            r#"{"file":"b.tky"}"#,
            1_000_000,
        )?;
        drop(exclusive);
        assert!(second.cache_hit);
        assert_eq!(second.module_sha256, first.module_sha256);
        assert_eq!(second.live_allocations, 0);
        assert!(
            second.elapsed_us < 2_000,
            "expected cached plugin eval < 2ms (2000us), got {}us",
            second.elapsed_us
        );

        let _compilation = concurrent_compilation();
        let disallowed_cases = [
            (
                "tky_host",
                "fs_read_file",
                "(param i32 i32 i32) (result i32)",
            ),
            ("env", "fs_read_file", "(param i32 i32 i32) (result i32)"),
            (
                "tky_host",
                "proc_run",
                "(param i32 i32 i32 i32) (result i32)",
            ),
            ("tky_host", "http_fetch", "(param i32 i32 i32) (result i32)"),
            ("tky_host", "env_get_or", "(param i32 i32 i32 i64 i32)"),
            (
                "wasi_snapshot_preview1",
                "fd_write",
                "(param i32 i32 i32 i32) (result i32)",
            ),
        ];
        for (mod_name, sym_name, sig) in disallowed_cases {
            let bad_wat = format!(
                r#"(module (import "{mod_name}" "{sym_name}" (func $bad {sig})) (memory (export "memory") 1) (func (export "tky_plugin_check") (param i32 i32) (result i64) (i64.const 0)))"#
            );
            let res = plugin_sandbox::eval_check_plugin_bytes(
                &engine,
                &cache,
                bad_wat.as_bytes(),
                "{}",
                1_000_000,
            );
            let err = res.err().ok_or_else(|| {
                BridgeError::runtime_trap(format!("expected rejection for {mod_name}::{sym_name}"))
            })?;
            assert_eq!(err.kind, ErrorKind::SandboxViolation);
            assert!(
                err.message.contains(sym_name),
                "error `{}` must mention `{sym_name}`",
                err.message
            );
        }
        Ok(())
    }

    #[test]
    fn component_model_wasi_and_post_return_have_zero_leaks() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let engine = build_engine()?;
        let comp_wat = r#"
          (component
            (import "wasi:clocks/monotonic-clock@0.2.0" (instance $clock
              (export "now" (func (result u64)))))
            (alias export $clock "now" (func $clock_now))
            (core func $core_now (canon lower (func $clock_now)))
            (core instance $clock_inst (export "now" (func $core_now)))
            (core module $m
              (import "wasi:clocks/monotonic-clock@0.2.0" "now" (func $now (result i64)))
              (memory (export "memory") 2)
              (global $heap (mut i32) (i32.const 65536))
              (global $live (mut i64) (i64.const 0))
              (data (i32.const 2048) "Hello, ")
              (func $alloc (param $sz i32) (param $align i32) (result i32)
                (local $p i32)
                (local.set $p (global.get $heap))
                (global.set $heap (i32.add (local.get $p) (i32.add (local.get $sz) (i32.const 16))))
                (global.set $live (i64.add (global.get $live) (i64.const 1)))
                (local.get $p))
              (func $free (param $p i32)
                (global.set $live (i64.sub (global.get $live) (i64.const 1))))
              (func (export "cabi_realloc") (param i32 i32 i32 i32) (result i32)
                (call $alloc (local.get 3) (local.get 2)))
              (func (export "add-ints") (param i64 i64) (result i64)
                (i64.add (local.get 0) (local.get 1)))
              (func (export "monotonic-now") (result i64)
                (call $now))
              (func (export "live-allocations") (result i64)
                (global.get $live))
              (func (export "greet") (param $ptr i32) (param $len i32) (result i32)
                (local $out i32)
                (local $out_len i32)
                (local.set $out_len (i32.add (local.get $len) (i32.const 8)))
                (local.set $out (call $alloc (local.get $out_len) (i32.const 1)))
                (memory.copy (local.get $out) (i32.const 2048) (i32.const 7))
                (if (i32.gt_u (local.get $len) (i32.const 0))
                  (then
                    (memory.copy (i32.add (local.get $out) (i32.const 7)) (local.get $ptr) (local.get $len))
                    (call $free (local.get $ptr))))
                (i32.store8 (i32.add (i32.add (local.get $out) (i32.const 7)) (local.get $len)) (i32.const 33))
                (i32.store (i32.const 1024) (local.get $out))
                (i32.store (i32.const 1028) (local.get $out_len))
                (i32.const 1024))
              (func (export "cabi_post_greet") (param $ret i32)
                (call $free (i32.load (local.get $ret))))
            )
            (core instance $i (instantiate $m
              (with "wasi:clocks/monotonic-clock@0.2.0" (instance $clock_inst))))
            (alias core export $i "memory" (core memory $mem))
            (alias core export $i "cabi_realloc" (core func $realloc))
            (alias core export $i "add-ints" (core func $c_add))
            (alias core export $i "monotonic-now" (core func $c_now))
            (alias core export $i "live-allocations" (core func $c_live))
            (alias core export $i "greet" (core func $c_greet))
            (alias core export $i "cabi_post_greet" (core func $c_post_greet))
            (func (export "add-ints") (param "a" s64) (param "b" s64) (result s64)
              (canon lift (core func $c_add)))
            (func (export "monotonic-now") (result u64)
              (canon lift (core func $c_now)))
            (func (export "live-allocations") (result s64)
              (canon lift (core func $c_live)))
            (func (export "greet") (param "name" string) (result string)
              (canon lift (core func $c_greet)
                (memory $mem) (realloc $realloc) string-encoding=utf8 (post-return $c_post_greet)))
          )
        "#;
        let runtime = build_tokio_runtime()?;
        let r_add = runtime.block_on(component_runner::run_component_bytes_async(
            &engine,
            comp_wat.as_bytes(),
            "add-ints(19, 23)",
            Vec::new(),
        ))?;
        assert_eq!(r_add.output, "42");
        assert_eq!(r_add.live_allocations, 0);

        let fields = runtime.block_on(component_runner::run_invocation(
            &engine,
            comp_wat.as_bytes(),
            "add-ints",
            vec!["guest argv".into()],
            Some(vec!["19".into(), "23".into()]),
        ))?;
        assert_eq!(fields.output, r_add.output);
        assert_eq!(fields.result_json, r_add.result_json);

        let r_greet = runtime.block_on(component_runner::run_component_bytes_async(
            &engine,
            comp_wat.as_bytes(),
            "greet(\"Tsukuyomi\")",
            Vec::new(),
        ))?;
        assert_eq!(r_greet.output, "\"Hello, Tsukuyomi!\"");
        assert_eq!(r_greet.live_allocations, 0);

        let r_now = runtime.block_on(component_runner::run_component_bytes_async(
            &engine,
            comp_wat.as_bytes(),
            "monotonic-now()",
            Vec::new(),
        ))?;
        let now_val: u64 = r_now.output.parse().map_err(|e| {
            BridgeError::runtime_trap(format!("invalid u64 `{}`: {e}", r_now.output))
        })?;
        assert!(now_val > 0);
        assert_eq!(r_now.live_allocations, 0);
        Ok(())
    }

    #[test]
    fn c_abi_rejects_null_paths_and_malformed_arguments_before_loading() -> Result<(), BridgeError>
    {
        let null = std::ptr::null();
        let path = c"unused.wasm".as_ptr();
        let bad_args = c"{}".as_ptr();
        unsafe {
            let missing = parse_tls_ptr(tky_wasmtime_eval_check_plugin_cstr(null, null, 0))?;
            assert_eq!(missing["error_kind"], "invalid_input");
            let core = parse_tls_ptr(tky_wasmtime_run_core_cstr(path, null, bad_args, 0, 0))?;
            assert_eq!(core["error_kind"], "invalid_input");
            let component = parse_tls_ptr(tky_wasmtime_run_component_cstr(path, null, bad_args))?;
            assert_eq!(component["error_kind"], "invalid_input");
            tky_wasmtime_free_string(cstr("owned")?.into_raw());
        }
        Ok(())
    }

    #[test]
    fn c_abi_tls_envelopes_roundtrip() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let _ = tky_wasmtime_cache_clear();
        let plugin_wat = r#"
          (module
            (memory (export "memory") 1)
            (data (i32.const 64) "[]")
            (func (export "tky_plugin_alloc") (param i32 i32) (result i32) (i32.const 256))
            (func (export "tky_plugin_check") (param i32 i32) (result i64)
              (i64.or (i64.shl (i64.const 64) (i64.const 32)) (i64.const 2)))
          )
        "#;
        let plugin_path = temp_wasm_file("cabi_plugin", plugin_wat.as_bytes())?;
        let path_c = cstr(plugin_path.to_str().unwrap_or(""))?;
        let input_c = cstr("{}")?;
        let r1 = parse_tls_ptr(unsafe {
            tky_wasmtime_eval_check_plugin_cstr(path_c.as_ptr(), input_c.as_ptr(), 100_000)
        })?;
        assert_eq!(r1["ok"], json!(true));
        assert_eq!(r1["diagnostics_json"], json!("[]"));
        let r2 = parse_tls_ptr(unsafe {
            tky_wasmtime_eval_check_plugin_cstr(path_c.as_ptr(), input_c.as_ptr(), 100_000)
        })?;
        assert_eq!(r2["ok"], json!(true));
        assert_eq!(r2["cache_hit"], json!(true));

        let stats = parse_tls_ptr(unsafe { tky_wasmtime_cache_stats_cstr() })?;
        assert_eq!(stats["ok"], json!(true));
        assert!(stats["hits"].as_u64().unwrap_or(0) >= 1);
        assert!(tky_wasmtime_cache_clear() >= 1);
        let cold = parse_tls_ptr(unsafe {
            tky_wasmtime_eval_check_plugin_cstr(path_c.as_ptr(), std::ptr::null(), 100_000)
        })?;
        assert_eq!(cold["ok"], true);
        assert_eq!(cold["cache_hit"], false);
        assert!(tky_wasmtime_cache_clear() >= 1);

        let core_wat = r#"(module (memory (export "memory") 1) (func (export "tky_main") (result i64) (i64.const 42)))"#;
        let core_path = temp_wasm_file("cabi_core", core_wat.as_bytes())?;
        let core_path_c = cstr(core_path.to_str().unwrap_or(""))?;
        let empty_c = cstr("")?;
        let args_c = cstr("[]")?;
        let core_res = parse_tls_ptr(unsafe {
            tky_wasmtime_run_core_cstr(
                core_path_c.as_ptr(),
                empty_c.as_ptr(),
                args_c.as_ptr(),
                10_000,
                1,
            )
        })?;
        assert_eq!(core_res["ok"], json!(true));
        assert_eq!(core_res["result_json"], json!("42"));

        let err_res = parse_tls_ptr(unsafe {
            tky_wasmtime_run_component_cstr(empty_c.as_ptr(), empty_c.as_ptr(), args_c.as_ptr())
        })?;
        assert_eq!(err_res["ok"], json!(false));
        assert_eq!(err_res["error_kind"], json!("invalid_input"));

        let _ = std::fs::remove_file(plugin_path);
        let _ = std::fs::remove_file(core_path);
        unsafe { tky_wasmtime_free_string(std::ptr::null_mut()) };
        Ok(())
    }

    #[test]
    fn core_runner_supports_phase3_host_builtins_and_readable_assert_fail()
    -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let wat = r#"
          (module
            (import "tky_host" "proc_set_exit_code" (func $set_exit (param i64)))
            (import "tky_host" "assert_fail" (func $assert_fail (param i32 i32 i64 i32 i64)))
            (memory (export "memory") 1)
            (func (export "tky_live_allocations") (result i64) (i64.const 0))
            (func (export "tky_wasm_fiber_ctx_new") (result i32) (i32.const 64))
            (func (export "tky_wasm_fiber_ctx_free") (param i32))
            (func (export "tky_wasm_env_new") (result i32) (i32.const 128))
            (func (export "tky_wasm_env_free") (param i32))
            (func (export "tky_wasm_alloc_raw") (param i32 i32) (result i32) (i32.const 256))
            (func (export "tky_wasm_free_raw") (param i32))
            (func (export "tky_wasm_release") (param i32 i64))
            (func (export "tky_entry_main") (param i32 i32 i32) (result i32)
              (call $set_exit (i64.const 7))
              (i32.const 0))
            (func (export "tky_entry_assert") (param i32 i32 i32) (result i32)
              (call $assert_fail (i32.const 0) (i32.const 1) (i64.const 10) (i32.const 1) (i64.const 20))
              (i32.const 0))
          )
        "#;
        let path = temp_wasm_file("phase3_builtins", wat.as_bytes())?;
        let resp = run_core_module(
            path.to_str().unwrap_or(""),
            "tky_entry_main",
            Vec::new(),
            10_000,
            true,
        )?;
        assert!(resp.ok);
        assert_eq!(resp.exit_code, 7);
        assert_eq!(resp.live_allocations, 0);

        let err = run_core_module(
            path.to_str().unwrap_or(""),
            "tky_entry_assert",
            Vec::new(),
            10_000,
            true,
        )
        .expect_err("assert_fail should trap");
        assert!(
            err.message.contains("expected 10 != actual 20"),
            "unexpected assert_fail message: {}",
            err.message
        );
        let _ = std::fs::remove_file(path);
        Ok(())
    }

    #[test]
    fn plugin_sandbox_rejects_excessive_memory_and_table_growth() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let engine = build_engine()?;
        let cache = Mutex::new(ModuleCache::new());

        for (label, pages) in [("128mib", 2048u32), ("4gib", 65536u32)] {
            let wat = format!(
                r#"
                (module
                  (memory (export "memory") 1)
                  (global $live (mut i64) (i64.const 0))
                  (data (i32.const 64) "rejected")
                  (data (i32.const 80) "allowed!")
                  (func (export "tky_plugin_alloc") (param i32 i32) (result i32)
                    (global.set $live (i64.add (global.get $live) (i64.const 1)))
                    (i32.const 256))
                  (func (export "tky_plugin_free") (param i32)
                    (if (i32.eq (local.get 0) (i32.const 256))
                      (then (global.set $live (i64.sub (global.get $live) (i64.const 1))))))
                  (func (export "tky_live_allocations") (result i64)
                    (global.get $live))
                  (func (export "tky_plugin_check") (param i32 i32) (result i64)
                    (local $grown i32)
                    (local.set $grown (memory.grow (i32.const {pages})))
                    (if (result i64) (i32.eq (local.get $grown) (i32.const -1))
                      (then (i64.or (i64.shl (i64.const 64) (i64.const 32)) (i64.const 8)))
                      (else (i64.or (i64.shl (i64.const 80) (i64.const 32)) (i64.const 8)))))
                )
                "#
            );
            let resp = plugin_sandbox::eval_check_plugin_bytes(
                &engine,
                &cache,
                wat.as_bytes(),
                "{}",
                1_000_000,
            )?;
            assert!(resp.ok, "{label}: expected ok response");
            assert_eq!(
                resp.diagnostics_json, "rejected",
                "{label}: memory.grow({pages}) must return -1"
            );
            assert_eq!(resp.live_allocations, 0, "{label}: expected zero leaks");
        }

        let table_wat = r#"
          (module
            (memory (export "memory") 1)
            (table 1 funcref)
            (global $live (mut i64) (i64.const 0))
            (data (i32.const 64) "rejected")
            (data (i32.const 80) "allowed!")
            (func (export "tky_plugin_alloc") (param i32 i32) (result i32)
              (global.set $live (i64.add (global.get $live) (i64.const 1)))
              (i32.const 256))
            (func (export "tky_plugin_free") (param i32)
              (if (i32.eq (local.get 0) (i32.const 256))
                (then (global.set $live (i64.sub (global.get $live) (i64.const 1))))))
            (func (export "tky_live_allocations") (result i64)
              (global.get $live))
            (func (export "tky_plugin_check") (param i32 i32) (result i64)
              (local $grown i32)
              (local.set $grown (table.grow (ref.null func) (i32.const 70000)))
              (if (result i64) (i32.eq (local.get $grown) (i32.const -1))
                (then (i64.or (i64.shl (i64.const 64) (i64.const 32)) (i64.const 8)))
                (else (i64.or (i64.shl (i64.const 80) (i64.const 32)) (i64.const 8)))))
          )
        "#;
        let table_resp = plugin_sandbox::eval_check_plugin_bytes(
            &engine,
            &cache,
            table_wat.as_bytes(),
            "{}",
            1_000_000,
        )?;
        assert!(table_resp.ok);
        assert_eq!(
            table_resp.diagnostics_json, "rejected",
            "table.grow(70000) must return -1"
        );
        assert_eq!(table_resp.live_allocations, 0);

        let initial_oom_wat = r#"
          (module
            (memory (export "memory") 1025)
            (func (export "tky_plugin_alloc") (param i32 i32) (result i32) (i32.const 256))
            (func (export "tky_plugin_check") (param i32 i32) (result i64) (i64.const 0))
          )
        "#;
        let initial_err = plugin_sandbox::eval_check_plugin_bytes(
            &engine,
            &cache,
            initial_oom_wat.as_bytes(),
            "{}",
            1_000_000,
        )
        .expect_err("initial memory > 64 MiB should fail instantiation");
        assert_eq!(initial_err.kind, ErrorKind::CompileError);
        Ok(())
    }

    #[test]
    fn core_runner_rejects_excessive_memory_and_table_growth() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let engine = build_engine()?;
        let runtime = build_tokio_runtime()?;

        for (label, pages) in [("128mib", 2048u32), ("4gib", 65536u32)] {
            let wat = format!(
                r#"
                (module
                  (memory (export "memory") 1)
                  (func (export "tky_live_allocations") (result i64) (i64.const 0))
                  (func (export "tky_main") (result i32)
                    (memory.grow (i32.const {pages})))
                )
                "#
            );
            let module = Module::new(&engine, wat.as_bytes())
                .map_err(|e| BridgeError::compile_error(e.to_string()))?;
            let resp = runtime.block_on(core_runner::run_core_module_async(
                &engine,
                &module,
                "tky_main",
                Vec::new(),
                10_000,
                true,
            ))?;
            assert!(resp.ok, "{label}: expected ok response");
            assert_eq!(
                resp.result_json, "-1",
                "{label}: memory.grow({pages}) must return -1"
            );
            assert_eq!(resp.live_allocations, 0, "{label}: expected zero leaks");
        }

        let table_wat = r#"
          (module
            (memory (export "memory") 1)
            (table 1 funcref)
            (func (export "tky_live_allocations") (result i64) (i64.const 0))
            (func (export "tky_main") (result i32)
              (table.grow (ref.null func) (i32.const 70000)))
          )
        "#;
        let table_module = Module::new(&engine, table_wat.as_bytes())
            .map_err(|e| BridgeError::compile_error(e.to_string()))?;
        let table_resp = runtime.block_on(core_runner::run_core_module_async(
            &engine,
            &table_module,
            "tky_main",
            Vec::new(),
            10_000,
            true,
        ))?;
        assert!(table_resp.ok);
        assert_eq!(
            table_resp.result_json, "-1",
            "table.grow(70000) must return -1"
        );
        assert_eq!(table_resp.live_allocations, 0);

        let initial_oom_wat = r#"
          (module
            (memory (export "memory") 2049)
            (func (export "tky_main") (result i32) (i32.const 0))
          )
        "#;
        let initial_module = Module::new(&engine, initial_oom_wat.as_bytes())
            .map_err(|e| BridgeError::compile_error(e.to_string()))?;
        let initial_err = runtime
            .block_on(core_runner::run_core_module_async(
                &engine,
                &initial_module,
                "tky_main",
                Vec::new(),
                10_000,
                true,
            ))
            .expect_err("initial memory > 128 MiB should fail instantiation");
        assert_eq!(initial_err.kind, ErrorKind::CompileError);
        Ok(())
    }

    #[test]
    fn core_runner_respects_explicit_memory_limit_override() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let engine = build_engine()?;
        let runtime = build_tokio_runtime()?;
        let limit_bytes = 256 * 1024 * 1024;

        for (label, pages, expected) in [
            ("256mib-allowed", 2048u32, "1"),
            ("256mib-denied", 4096u32, "-1"),
        ] {
            let wat = format!(
                r#"
                (module
                  (memory (export "memory") 1)
                  (func (export "tky_live_allocations") (result i64) (i64.const 0))
                  (func (export "tky_main") (result i32)
                    (memory.grow (i32.const {pages})))
                )
                "#
            );
            let module = Module::new(&engine, wat.as_bytes())
                .map_err(|e| BridgeError::compile_error(e.to_string()))?;
            let resp = runtime.block_on(core_runner::run_core_module_async_with_memory_limit(
                &engine,
                &module,
                "tky_main",
                Vec::new(),
                10_000,
                true,
                limit_bytes,
            ))?;
            assert!(resp.ok, "{label}: expected ok response");
            assert_eq!(
                resp.result_json, expected,
                "{label}: unexpected grow result"
            );
            assert_eq!(resp.live_allocations, 0, "{label}: expected zero leaks");
        }
        Ok(())
    }

    #[test]
    fn infinite_loop_traps_on_fuel_exhaustion() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let engine = build_engine()?;
        let cache = Mutex::new(ModuleCache::new());
        let loop_wat = r#"
          (module
            (memory (export "memory") 1)
            (global $live (mut i64) (i64.const 0))
            (func (export "tky_plugin_alloc") (param i32 i32) (result i32) (i32.const 256))
            (func (export "tky_live_allocations") (result i64) (global.get $live))
            (func (export "tky_plugin_check") (param i32 i32) (result i64)
              (loop (br 0))
              (i64.const 0))
          )
        "#;
        let err = plugin_sandbox::eval_check_plugin_bytes(
            &engine,
            &cache,
            loop_wat.as_bytes(),
            "{}",
            50_000,
        )
        .expect_err("infinite loop must trap on fuel exhaustion");
        assert_eq!(err.kind, ErrorKind::RuntimeTrap);
        assert!(
            err.message.to_lowercase().contains("fuel"),
            "expected fuel exhaustion trap message, got: {}",
            err.message
        );

        let runtime = build_tokio_runtime()?;
        let module = Module::new(&engine, loop_wat.as_bytes())
            .map_err(|e| BridgeError::compile_error(e.to_string()))?;
        let live = runtime.block_on(async {
            let mut store = Store::new(&engine, ());
            store
                .set_fuel(50_000)
                .map_err(|e| BridgeError::runtime_trap(e.to_string()))?;
            store
                .fuel_async_yield_interval(Some(10_000))
                .map_err(|e| BridgeError::runtime_trap(e.to_string()))?;
            let instance = Linker::new(&engine)
                .instantiate_async(&mut store, &module)
                .await
                .map_err(|e| BridgeError::compile_error(e.to_string()))?;
            let check_fn = instance
                .get_typed_func::<(i32, i32), i64>(&mut store, "tky_plugin_check")
                .map_err(|e| BridgeError::compile_error(e.to_string()))?;
            let trap_err = check_fn
                .call_async(&mut store, (0, 0))
                .await
                .expect_err("infinite loop must exhaust fuel");
            assert!(
                format!("{trap_err:#}").to_lowercase().contains("fuel"),
                "expected fuel trap, got: {trap_err:#}"
            );
            store
                .set_fuel(1_000)
                .map_err(|e| BridgeError::runtime_trap(e.to_string()))?;
            let live_fn = instance
                .get_typed_func::<(), i64>(&mut store, "tky_live_allocations")
                .map_err(|e| BridgeError::compile_error(e.to_string()))?;
            live_fn
                .call_async(&mut store, ())
                .await
                .map_err(|e| BridgeError::runtime_trap(e.to_string()))
        })?;
        assert_eq!(live, 0);
        Ok(())
    }

    #[test]
    fn core_runner_supports_sys_exit_cleanly_with_zero_leaks() -> Result<(), BridgeError> {
        let _compilation = concurrent_compilation();
        let wat = r#"
          (module
            (import "tky_host" "sys_exit" (func $sys_exit (param i64) (result i32)))
            (memory (export "memory") 1)
            (func (export "tky_live_allocations") (result i64) (i64.const 0))
            (func (export "tky_wasm_fiber_ctx_new") (result i32) (i32.const 64))
            (func (export "tky_wasm_fiber_ctx_free") (param i32))
            (func (export "tky_wasm_env_new") (result i32) (i32.const 128))
            (func (export "tky_wasm_env_free") (param i32))
            (func (export "tky_wasm_alloc_raw") (param i32 i32) (result i32) (i32.const 256))
            (func (export "tky_wasm_free_raw") (param i32))
            (func (export "tky_wasm_release") (param i32 i64))
            (func (export "tky_entry_main") (param i32 i32 i32) (result i32)
              (call $sys_exit (i64.const 42)))
          )
        "#;
        let path = temp_wasm_file("sys_exit", wat.as_bytes())?;
        let resp = run_core_module(
            path.to_str().unwrap_or(""),
            "tky_entry_main",
            Vec::new(),
            10_000,
            true,
        )?;
        assert!(resp.ok);
        assert_eq!(resp.exit_code, 42);
        assert_eq!(resp.live_allocations, 0);
        assert_eq!(resp.stderr, "");
        let _ = std::fs::remove_file(path);
        Ok(())
    }

    #[test]
    fn parse_env_max_memory_bytes_preserves_defaults_and_bounds() {
        let mib = 1024 * 1024;
        assert_eq!(
            core_runner::parse_env_max_memory_bytes(
                None,
                core_runner::DEFAULT_CORE_MAX_MEMORY_BYTES
            ),
            128 * mib
        );
        assert_eq!(
            core_runner::parse_env_max_memory_bytes(
                None,
                core_runner::WASM_COMPILER_MAX_MEMORY_BYTES
            ),
            1024 * mib
        );
        assert_eq!(
            core_runner::parse_env_max_memory_bytes(Some("0"), 128 * mib),
            128 * mib
        );
        assert_eq!(
            core_runner::parse_env_max_memory_bytes(Some("not-a-number"), 1024 * mib),
            1024 * mib
        );
        assert_eq!(
            core_runner::parse_env_max_memory_bytes(Some(" 512 "), 128 * mib),
            512 * mib
        );
        assert_eq!(
            core_runner::parse_env_max_memory_bytes(Some("1"), 128 * mib),
            mib
        );
        assert_eq!(
            core_runner::parse_env_max_memory_bytes(Some("9999"), 128 * mib),
            core_runner::MAX_CORE_MEMORY_MIB * mib
        );
    }
}
