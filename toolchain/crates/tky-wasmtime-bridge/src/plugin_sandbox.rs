use std::time::Instant;

use serde::Serialize;
use wasmtime::{Caller, Engine, Linker, Module, Store, StoreLimits, StoreLimitsBuilder};

use crate::engine::{
    BridgeError, DEFAULT_FUEL_YIELD_INTERVAL, DEFAULT_PLUGIN_FUEL_LIMIT, ModuleCache,
    build_tokio_runtime, sha256_hex,
};
use crate::tky_abi::{
    TKY_DONE_OK, TKY_TAG_OBJ, TKY_TAG_UNIT, TkyExports, TkyVal, alloc_wasm_str_bytes,
    decode_val_to_json, live_allocations_async, read_wasm_bytes, write_val, write_wasm_bytes,
};

#[derive(Debug, Clone, Serialize)]
pub struct CheckPluginResponse {
    pub ok: bool,
    pub diagnostics_json: String,
    pub cache_hit: bool,
    pub elapsed_us: u64,
    pub live_allocations: i64,
    pub module_sha256: String,
}

/// Maximum linear memory a sandboxed `tky check` Wasm plugin may allocate (64 MiB).
const DEFAULT_PLUGIN_MAX_MEMORY_BYTES: usize = 64 * 1024 * 1024;
const DEFAULT_PLUGIN_MAX_TABLE_ELEMENTS: usize = 65_536;

struct PluginHostState {
    limits: StoreLimits,
}

impl PluginHostState {
    fn new() -> Self {
        let limits = StoreLimitsBuilder::new()
            .memory_size(DEFAULT_PLUGIN_MAX_MEMORY_BYTES)
            .table_elements(DEFAULT_PLUGIN_MAX_TABLE_ELEMENTS)
            .instances(8)
            .memories(4)
            .tables(8)
            .build();
        Self { limits }
    }
}

fn is_disallowed_symbol_prefix(name: &str) -> bool {
    name.starts_with("fs_")
        || name.starts_with("proc_")
        || name.starts_with("http_")
        || name.starts_with("wasi_")
        || name.starts_with("env_")
        || name.starts_with("io_read")
        || name.starts_with("io_print_")
        || name == "io_print"
        || name == "io_eprintln"
        || name.starts_with("net_")
        || name.starts_with("socket_")
}

fn is_allowlisted_plugin_import(name: &str) -> bool {
    matches!(
        name,
        "io_println"
            | "clock_now_ms"
            | "clock_sleep_ms"
            | "safepoint_yield"
            | "fiber_fork"
            | "fiber_join"
            | "fiber_zip"
            | "fiber_all"
            | "fiber_handle_drop"
            | "call_js_closure"
            | "assert_fail"
    )
}

pub fn validate_plugin_imports(module: &Module) -> Result<(), BridgeError> {
    for imp in module.imports() {
        let mod_name = imp.module();
        let sym_name = imp.name();
        if mod_name.starts_with("wasi") {
            return Err(BridgeError::sandbox_violation(format!(
                "sandbox violation: disallowed WASI import `{mod_name}::{sym_name}`"
            )));
        }
        if mod_name != "tky_host" {
            return Err(BridgeError::sandbox_violation(format!(
                "sandbox violation: disallowed import namespace `{mod_name}::{sym_name}`"
            )));
        }
        if is_disallowed_symbol_prefix(sym_name) || !is_allowlisted_plugin_import(sym_name) {
            return Err(BridgeError::sandbox_violation(format!(
                "sandbox violation: disallowed import `{mod_name}::{sym_name}`"
            )));
        }
    }
    Ok(())
}

fn add_sandbox_imports(linker: &mut Linker<PluginHostState>) -> Result<(), BridgeError> {
    // Check plugins have no output stream. Do not copy or retain guest messages.
    linker
        .func_wrap("tky_host", "io_println", |_ptr: i32, _len: i32| {})
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap("tky_host", "clock_now_ms", || -> i64 { 0 })
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "safepoint_yield",
            |_caller: Caller<'_, PluginHostState>, (_ctx,): (i32,)| {
                Box::new(async move {
                    tokio::task::yield_now().await;
                    Ok(())
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "clock_sleep_ms",
            |_ctx: i32, _ms: i64| -> Result<(), wasmtime::Error> {
                Err(wasmtime::Error::msg(
                    "sandbox violation: disallowed ambient/async op `clock_sleep_ms` in zero-I/O check plugin",
                ))
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "fiber_fork",
            |_ctx: i32, _env: i32, _t: i32, _v: i64, _out: i32| -> Result<i32, wasmtime::Error> {
                Err(wasmtime::Error::msg(
                    "sandbox violation: disallowed async op `fiber_fork` in zero-I/O check plugin",
                ))
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "fiber_join",
            |_ctx: i32, _t: i32, _v: i64, _out: i32| -> Result<i32, wasmtime::Error> {
                Err(wasmtime::Error::msg(
                    "sandbox violation: disallowed async op `fiber_join` in zero-I/O check plugin",
                ))
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "fiber_zip",
            |_ctx: i32,
             _env: i32,
             _lt: i32,
             _lv: i64,
             _rt: i32,
             _rv: i64,
             _out: i32|
             -> Result<i32, wasmtime::Error> {
                Err(wasmtime::Error::msg(
                    "sandbox violation: disallowed async op `fiber_zip` in zero-I/O check plugin",
                ))
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "fiber_all",
            |_ctx: i32, _env: i32, _lt: i32, _lv: i64, _out: i32| -> Result<i32, wasmtime::Error> {
                Err(wasmtime::Error::msg(
                    "sandbox violation: disallowed async op `fiber_all` in zero-I/O check plugin",
                ))
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "fiber_handle_drop",
            |_id: i32| -> Result<(), wasmtime::Error> {
                Err(wasmtime::Error::msg(
                    "sandbox violation: disallowed async op `fiber_handle_drop` in zero-I/O check plugin",
                ))
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "call_js_closure",
            |_ctx: i32,
             _env: i32,
             _id: i32,
             _argc: i32,
             _argv: i32,
             _out: i32|
             -> Result<i32, wasmtime::Error> {
                Err(wasmtime::Error::msg(
                    "sandbox violation: disallowed host callback `call_js_closure` in zero-I/O check plugin",
                ))
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "assert_fail",
            |kind: i32,
             a_tag: i32,
             a_val: i64,
             b_tag: i32,
             b_val: i64|
             -> Result<(), wasmtime::Error> {
                if kind == 0 {
                    Err(wasmtime::Error::msg(format!(
                        "plugin assertion failed: tags {a_tag} vs {b_tag}, vals {a_val} vs {b_val}"
                    )))
                } else {
                    Err(wasmtime::Error::msg(
                        "plugin assertion failed: expected true, got false",
                    ))
                }
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    Ok(())
}

fn find_plugin_entry_name(module: &Module) -> Result<String, BridgeError> {
    if module
        .exports()
        .any(|e| e.name() == "tky_plugin_check" && e.ty().func().is_some())
    {
        return Ok("tky_plugin_check".to_string());
    }
    let matches: Vec<String> = module
        .exports()
        .filter(|e| {
            e.ty().func().is_some()
                && e.name().starts_with("tky_fn_p")
                && e.name().ends_with("_tky_plugin_check")
        })
        .map(|e| e.name().to_string())
        .collect();
    if matches.len() == 1 {
        return Ok(matches[0].clone());
    }
    if matches.len() > 1 {
        return Err(BridgeError::invalid_input(
            "multiple `tky_plugin_check` exports found in plugin module",
        ));
    }
    Err(BridgeError::invalid_input(
        "plugin module does not export `tky_plugin_check`",
    ))
}

async fn run_plugin_instance(
    engine: &Engine,
    module: &Module,
    input_json: &str,
    fuel_limit: u64,
) -> Result<(String, i64), BridgeError> {
    let entry_name = find_plugin_entry_name(module)?;
    let mut linker = Linker::new(engine);
    add_sandbox_imports(&mut linker)?;

    let mut store = Store::new(engine, PluginHostState::new());
    store.limiter(|state| &mut state.limits);
    store
        .set_fuel(fuel_limit)
        .map_err(|e| BridgeError::runtime_trap(format!("set_fuel failed: {e}")))?;
    store
        .fuel_async_yield_interval(Some(DEFAULT_FUEL_YIELD_INTERVAL))
        .map_err(|e| BridgeError::runtime_trap(format!("fuel_async_yield_interval failed: {e}")))?;

    let instance = linker
        .instantiate_async(&mut store, module)
        .await
        .map_err(|e| BridgeError::compile_error(format!("plugin instantiation failed: {e}")))?;
    let rt = {
        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut store);
        TkyExports::from_instance(&mut ctx, &instance)?
    };

    let diagnostics_json = if let Ok(tky_entry) =
        instance.get_typed_func::<(i32, i32, i32, i64, i32), i32>(&mut store, &entry_name)
    {
        let ctx_new = rt.require_fiber_ctx_new()?;
        let ctx_free = rt.require_fiber_ctx_free()?;
        let env_new = rt.require_env_new()?;
        let env_free = rt.require_env_free()?;
        let alloc_raw = rt.require_alloc_raw()?;
        let free_raw = rt.require_free_raw()?;
        let release = rt.require_release()?;

        let fiber_ctx = ctx_new
            .call_async(&mut store, ())
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("fiber_ctx_new trapped: {e:#}")))?;
        let env = env_new
            .call_async(&mut store, ())
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("env_new trapped: {e:#}")))?;
        let out_ptr = alloc_raw
            .call_async(&mut store, (16, 8))
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("alloc_raw trapped: {e:#}")))?;
        let input_ptr = {
            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut store);
            write_val(
                &mut ctx,
                rt.memory,
                out_ptr as u32,
                TkyVal {
                    tag: TKY_TAG_UNIT,
                    val: 0,
                },
            )?;
            alloc_wasm_str_bytes(&mut ctx, &rt, input_json.as_bytes()).await?
        };

        let call_res = tky_entry
            .call_async(
                &mut store,
                (
                    fiber_ctx,
                    env,
                    TKY_TAG_OBJ as i32,
                    i64::from(input_ptr),
                    out_ptr,
                ),
            )
            .await;

        let out_read = crate::tky_abi::read_val(
            wasmtime::AsContext::as_context(&store),
            rt.memory,
            out_ptr as u32,
        )
        .and_then(|v| {
            let j = decode_val_to_json(wasmtime::AsContext::as_context(&store), rt.memory, v, 0)?;
            Ok((v, j))
        });

        let _ = release
            .call_async(&mut store, (TKY_TAG_OBJ as i32, i64::from(input_ptr)))
            .await;
        if let Ok((v, _)) = &out_read {
            let _ = release.call_async(&mut store, (v.tag as i32, v.val)).await;
        }
        let _ = free_raw.call_async(&mut store, out_ptr).await;
        let _ = env_free.call_async(&mut store, env).await;
        let _ = ctx_free.call_async(&mut store, fiber_ctx).await;

        let status = call_res.map_err(|e| {
            BridgeError::runtime_trap(format!("plugin `{entry_name}` trapped: {e:#}"))
        })?;
        let (_, json_val) = out_read?;
        if status != TKY_DONE_OK {
            return Err(BridgeError::runtime_trap(format!(
                "plugin `{entry_name}` returned error status {status}: {json_val}"
            )));
        }
        match json_val {
            serde_json::Value::String(s) => s,
            other => other.to_string(),
        }
    } else if let Ok(raw_entry) =
        instance.get_typed_func::<(i32, i32), i64>(&mut store, &entry_name)
    {
        let alloc_fn = instance
            .get_typed_func::<(i32, i32), i32>(&mut store, "tky_plugin_alloc")
            .or_else(|_| {
                instance.get_typed_func::<(i32, i32), i32>(&mut store, "tky_wasm_alloc_raw")
            })
            .map_err(|_| {
                BridgeError::compile_error(
                    "raw ABI plugin must export `tky_plugin_alloc` or `tky_wasm_alloc_raw`",
                )
            })?;
        let free_fn = instance
            .get_typed_func::<i32, ()>(&mut store, "tky_plugin_free")
            .or_else(|_| instance.get_typed_func::<i32, ()>(&mut store, "tky_wasm_free_raw"))
            .ok();
        let bytes = input_json.as_bytes();
        let alloc_len = i32::try_from(bytes.len().max(1))
            .map_err(|_| BridgeError::invalid_input("plugin input exceeds wasm32 size"))?;
        let in_len = i32::try_from(bytes.len())
            .map_err(|_| BridgeError::invalid_input("plugin input exceeds wasm32 size"))?;
        let in_ptr = alloc_fn
            .call_async(&mut store, (alloc_len, 8))
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("plugin alloc trapped: {e:#}")))?;
        {
            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut store);
            write_wasm_bytes(&mut ctx, rt.memory, in_ptr as u32, bytes)?;
        }
        let packed = raw_entry
            .call_async(&mut store, (in_ptr, in_len))
            .await
            .map_err(|e| {
                BridgeError::runtime_trap(format!("plugin `{entry_name}` trapped: {e:#}"))
            })?;
        let out_ptr = ((packed as u64) >> 32) as u32;
        let out_len = (packed as u64 & 0xffff_ffff) as u32;
        let out_bytes = read_wasm_bytes(
            wasmtime::AsContext::as_context(&store),
            rt.memory,
            out_ptr,
            out_len,
        )?;
        if let Some(f) = free_fn {
            let _ = f.call_async(&mut store, in_ptr).await;
            if out_ptr != 0 {
                let _ = f.call_async(&mut store, out_ptr as i32).await;
            }
        }
        String::from_utf8_lossy(&out_bytes).into_owned()
    } else {
        return Err(BridgeError::invalid_input(format!(
            "unsupported signature for plugin export `{entry_name}`"
        )));
    };

    let live_allocations = {
        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut store);
        live_allocations_async(&mut ctx, &rt).await?
    };
    if live_allocations != 0 {
        return Err(BridgeError::allocation_leak(format!(
            "check plugin leaked {live_allocations} Perceus RC allocation(s)"
        )));
    }
    Ok((diagnostics_json, live_allocations))
}

pub fn eval_check_plugin_bytes(
    engine: &Engine,
    cache: &std::sync::Mutex<ModuleCache>,
    bytes: &[u8],
    input_json: &str,
    fuel_limit: i64,
) -> Result<CheckPluginResponse, BridgeError> {
    let started = Instant::now();
    let (module, digest, cache_hit) = {
        let mut guard = cache
            .lock()
            .map_err(|_| BridgeError::runtime_trap("module cache mutex is poisoned"))?;
        guard.get_or_compile(engine, bytes)?
    };
    validate_plugin_imports(&module)?;
    let eff_fuel = if fuel_limit > 0 {
        fuel_limit as u64
    } else {
        DEFAULT_PLUGIN_FUEL_LIMIT
    };
    let runtime = build_tokio_runtime()?;
    let (diagnostics_json, live_allocations) =
        runtime.block_on(run_plugin_instance(engine, &module, input_json, eff_fuel))?;
    let elapsed_us = u64::try_from(started.elapsed().as_micros()).unwrap_or(u64::MAX);
    Ok(CheckPluginResponse {
        ok: true,
        diagnostics_json,
        cache_hit,
        elapsed_us,
        live_allocations,
        module_sha256: sha256_hex(&digest),
    })
}

pub fn eval_check_plugin(
    engine: &Engine,
    cache: &std::sync::Mutex<ModuleCache>,
    wasm_path: &str,
    input_json: &str,
    fuel_limit: i64,
) -> Result<CheckPluginResponse, BridgeError> {
    if wasm_path.trim().is_empty() {
        return Err(BridgeError::invalid_input("wasm_path must not be empty"));
    }
    let bytes = std::fs::read(wasm_path)
        .map_err(|e| BridgeError::io_failure(format!("failed to read `{wasm_path}`: {e}")))?;
    eval_check_plugin_bytes(engine, cache, &bytes, input_json, fuel_limit)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn println_discards_output_without_reading_guest_memory() -> Result<(), BridgeError> {
        let _compilation = crate::tests::concurrent_compilation();
        let engine = crate::engine::build_engine()?;
        let module = br#"(module
            (import "tky_host" "io_println" (func $print (param i32 i32)))
            (memory (export "memory") 1)
            (data (i32.const 64) "[]")
            (func (export "tky_plugin_alloc") (param i32 i32) (result i32) i32.const 256)
            (func (export "tky_plugin_check") (param i32 i32) (result i64)
                (call $print (i32.const -1) (i32.const 1))
                (call $print (i32.const 64) (i32.const 2))
                (i64.or (i64.shl (i64.const 64) (i64.const 32)) (i64.const 2))))"#;
        let response =
            eval_check_plugin_bytes(&engine, &Default::default(), module, "{}", 100_000)?;
        assert_eq!(response.diagnostics_json, "[]");
        Ok(())
    }
    #[test]
    fn compiled_plugin_export_and_allocator_fallbacks() -> Result<(), BridgeError> {
        let _compilation = crate::tests::concurrent_compilation();
        let engine = crate::engine::build_engine()?;
        let cache = Default::default();
        let eval = |module: &str| {
            eval_check_plugin_bytes(&engine, &cache, module.as_bytes(), "[]", 100_000)
        };
        for (exports, message) in [
            ("", "does not export"),
            (
                r#"(func (export "tky_fn_p1_tky_plugin_check")) (func (export "tky_fn_p2_tky_plugin_check"))"#,
                "multiple",
            ),
            (
                r#"(func (export "tky_plugin_check"))"#,
                "unsupported signature",
            ),
            (
                r#"(func (export "tky_plugin_check") (param i32 i32) (result i64) i64.const 0)"#,
                "must export",
            ),
        ] {
            let module = format!(r#"(module (memory (export "memory") 1) {exports})"#);
            let error = eval(&module).err().expect("invalid plugin");
            assert!(error.to_string().contains(message), "{error}");
        }
        let module = r#"(module
            (memory (export "memory") 1)
            (func (export "tky_wasm_alloc_raw") (param i32 i32) (result i32) i32.const 256)
            (func (export "tky_wasm_free_raw") (param i32))
            (func (export "tky_fn_p1_tky_plugin_check") (param i32 i32) (result i64)
                (i32.store16 (i32.const 64) (i32.load16_u (local.get 0)))
                (i64.or (i64.shl (i64.const 64) (i64.const 32)) (i64.const 2))))"#;
        assert_eq!(eval(module)?.diagnostics_json, "[]");
        Ok(())
    }
}
