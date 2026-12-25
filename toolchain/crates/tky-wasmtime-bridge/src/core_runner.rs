use std::collections::HashMap;
use std::io::{self, IsTerminal, Read, Write};
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};

use serde::Serialize;
use serde_json::{Value as JsonValue, json};
use wasmtime::{Caller, Engine, Linker, Module, Store, StoreLimits, StoreLimitsBuilder};

use crate::engine::{
    BridgeError, DEFAULT_CORE_FUEL_LIMIT, DEFAULT_FUEL_YIELD_INTERVAL, build_tokio_runtime,
};
use crate::tky_abi::{
    TKY_DONE_CANCELLED, TKY_DONE_ERR, TKY_DONE_EXIT, TKY_DONE_OK, TKY_OBJ_LIST, TKY_OBJ_STRING,
    TKY_OBJ_TUPLE, TKY_TAG_BOOL, TKY_TAG_INT, TKY_TAG_OBJ, TKY_TAG_UNIT, TkyExports, TkyVal,
    alloc_wasm_mut_buf_bytes, alloc_wasm_str_bytes, decode_str_list, decode_val_to_json,
    encode_i64_array, encode_str_array, encode_str_list, is_ctx_cancelled, live_allocations_async,
    make_io_error, make_timeout_error, read_i32_le, read_mutable_buffer_bytes, read_str_obj,
    read_u32_le, read_val, read_wasm_bytes, read_wasm_str, write_val,
};

#[derive(Debug, Clone, Serialize)]
pub struct CoreRunResponse {
    pub ok: bool,
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
    pub result_json: String,
    pub live_allocations: i64,
    pub elapsed_us: u64,
    pub fuel_consumed: u64,
    pub peak_memory_bytes: usize,
}

struct ForkEntry {
    child_env: i32,
    thunk_tag: i32,
    thunk_val: i64,
}

struct DeferredState {
    completed: Option<TkyVal>,
}

struct QueueState {
    items: Vec<TkyVal>,
}

struct SemaphoreState {
    available: i64,
}

/// Maximum linear memory a core Wasm module may allocate by default (128 MiB).
pub const DEFAULT_CORE_MAX_MEMORY_BYTES: usize = 128 * 1024 * 1024;
/// Preserve the existing native C ABI limit independently of the trusted CLI.
pub const WASM_COMPILER_MAX_MEMORY_BYTES: usize = 1024 * 1024 * 1024;
/// Lower bound accepted by `TKY_WASMTIME_MAX_MEMORY_MIB` / `--max-memory-mib` (1 MiB).
pub const MIN_CORE_MEMORY_MIB: usize = 1;
/// Upper bound accepted by `--max-memory-mib` for trusted self-hosting runs (4 GiB).
pub const MAX_CORE_MEMORY_MIB: usize = if usize::BITS >= 64 {
    4096
} else {
    usize::MAX >> 20
};
/// The trusted CLI can use the full Wasm32 address space on a 64-bit host.
pub const TRUSTED_CLI_MAX_MEMORY_BYTES: usize = MAX_CORE_MEMORY_MIB << 20;
/// Maximum table elements a core Wasm module may allocate.
const DEFAULT_CORE_MAX_TABLE_ELEMENTS: usize = 65_536;

pub fn parse_env_max_memory_bytes(raw: Option<&str>, default_bytes: usize) -> usize {
    raw.and_then(|s| s.trim().parse::<usize>().ok())
        .filter(|mib| *mib >= MIN_CORE_MEMORY_MIB)
        .map(|mib| mib.min(MAX_CORE_MEMORY_MIB) * 1024 * 1024)
        .unwrap_or(default_bytes)
}

pub fn resolve_core_max_memory_bytes(default_bytes: usize) -> usize {
    let raw = std::env::var("TKY_WASMTIME_MAX_MEMORY_MIB").ok();
    parse_env_max_memory_bytes(raw.as_deref(), default_bytes)
}

pub struct CoreHostState {
    rt: Option<TkyExports>,
    limits: StoreLimits,
    start_instant: Instant,
    args: Vec<String>,
    capture_stdio: bool,
    exit_code: i32,
    stdout_buf: Vec<u8>,
    stderr_buf: Vec<u8>,
    next_fork_id: i32,
    forked_fibers: HashMap<i32, ForkEntry>,
    next_sync_id: i32,
    deferreds: HashMap<i32, DeferredState>,
    queues: HashMap<i32, QueueState>,
    semaphores: HashMap<i32, SemaphoreState>,
}

impl CoreHostState {
    pub fn new(args: Vec<String>, capture_stdio: bool) -> Self {
        Self::with_max_memory_bytes(
            args,
            capture_stdio,
            resolve_core_max_memory_bytes(DEFAULT_CORE_MAX_MEMORY_BYTES),
        )
    }

    pub fn with_max_memory_bytes(
        args: Vec<String>,
        capture_stdio: bool,
        max_memory_bytes: usize,
    ) -> Self {
        let limits = StoreLimitsBuilder::new()
            .memory_size(max_memory_bytes)
            .table_elements(DEFAULT_CORE_MAX_TABLE_ELEMENTS)
            .instances(8)
            .memories(4)
            .tables(8)
            .build();
        Self {
            rt: None,
            limits,
            start_instant: Instant::now(),
            args,
            capture_stdio,
            exit_code: 0,
            stdout_buf: Vec::new(),
            stderr_buf: Vec::new(),
            next_fork_id: 1,
            forked_fibers: HashMap::new(),
            next_sync_id: 1,
            deferreds: HashMap::new(),
            queues: HashMap::new(),
            semaphores: HashMap::new(),
        }
    }

    fn require_rt(&self) -> Result<TkyExports, BridgeError> {
        self.rt
            .clone()
            .ok_or_else(|| BridgeError::runtime_trap("TkyExports not initialized"))
    }

    fn write_stdout(&mut self, bytes: &[u8]) {
        if self.capture_stdio {
            self.stdout_buf.extend_from_slice(bytes);
        } else {
            let _ = io::stdout().write_all(bytes);
            let _ = io::stdout().flush();
        }
    }

    fn write_stderr(&mut self, bytes: &[u8]) {
        if self.capture_stdio {
            self.stderr_buf.extend_from_slice(bytes);
        } else {
            let _ = io::stderr().write_all(bytes);
            let _ = io::stderr().flush();
        }
    }

    fn stdout_string(&self) -> String {
        String::from_utf8_lossy(&self.stdout_buf).into_owned()
    }

    fn stderr_string(&self) -> String {
        String::from_utf8_lossy(&self.stderr_buf).into_owned()
    }
}

fn to_wasm_err(err: BridgeError) -> wasmtime::Error {
    wasmtime::Error::msg(err.to_string())
}

fn caller_memory(
    caller: &mut Caller<'_, CoreHostState>,
) -> Result<wasmtime::Memory, wasmtime::Error> {
    if let Some(rt) = &caller.data().rt {
        return Ok(rt.memory);
    }
    caller
        .get_export("memory")
        .and_then(|e| e.into_memory())
        .ok_or_else(|| wasmtime::Error::msg("wasm module does not export `memory`"))
}

fn caller_rt(caller: &Caller<'_, CoreHostState>) -> Result<TkyExports, wasmtime::Error> {
    caller.data().require_rt().map_err(to_wasm_err)
}

async fn run_child_thunk(
    caller: &mut Caller<'_, CoreHostState>,
    parent_env: i32,
    thunk_tag: i32,
    thunk_val: i64,
) -> Result<(i32, TkyVal), wasmtime::Error> {
    let rt = caller_rt(caller)?;
    let retain = rt.require_retain().map_err(to_wasm_err)?;
    let release = rt.require_release().map_err(to_wasm_err)?;
    let ctx_new = rt.require_fiber_ctx_new().map_err(to_wasm_err)?;
    let ctx_free = rt.require_fiber_ctx_free().map_err(to_wasm_err)?;
    let env_clone = rt.require_env_clone().map_err(to_wasm_err)?;
    let env_free = rt.require_env_free().map_err(to_wasm_err)?;
    let alloc_raw = rt.require_alloc_raw().map_err(to_wasm_err)?;
    let free_raw = rt.require_free_raw().map_err(to_wasm_err)?;
    let run_thunk = rt.require_run_thunk().map_err(to_wasm_err)?;

    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut *caller);
    retain.call_async(&mut ctx, (thunk_tag, thunk_val)).await?;
    let child_ctx = ctx_new.call_async(&mut ctx, ()).await?;
    let child_env = env_clone.call_async(&mut ctx, parent_env).await?;
    let child_out = alloc_raw.call_async(&mut ctx, (16, 8)).await?;
    write_val(
        &mut ctx,
        rt.memory,
        child_out as u32,
        TkyVal {
            tag: TKY_TAG_UNIT,
            val: 0,
        },
    )
    .map_err(to_wasm_err)?;

    let status = run_thunk
        .call_async(
            &mut ctx,
            (child_ctx, child_env, thunk_tag, thunk_val, child_out),
        )
        .await;
    let out_val = read_val(
        wasmtime::AsContext::as_context(&ctx),
        rt.memory,
        child_out as u32,
    )
    .unwrap_or(TkyVal {
        tag: TKY_TAG_UNIT,
        val: 0,
    });

    let _ = free_raw.call_async(&mut ctx, child_out).await;
    let _ = env_free.call_async(&mut ctx, child_env).await;
    let _ = ctx_free.call_async(&mut ctx, child_ctx).await;
    let _ = release.call_async(&mut ctx, (thunk_tag, thunk_val)).await;

    Ok((status?, out_val))
}

fn add_core_host_imports(linker: &mut Linker<CoreHostState>) -> Result<(), BridgeError> {
    linker
        .func_wrap(
            "tky_host",
            "io_println",
            |mut caller: Caller<'_, CoreHostState>,
             ptr: i32,
             len: i32|
             -> Result<(), wasmtime::Error> {
                let mem = caller_memory(&mut caller)?;
                let mut s = read_wasm_bytes(
                    wasmtime::AsContext::as_context(&caller),
                    mem,
                    ptr as u32,
                    len as u32,
                )
                .map_err(to_wasm_err)?;
                s.push(b'\n');
                caller.data_mut().write_stdout(&s);
                Ok(())
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "io_print",
            |mut caller: Caller<'_, CoreHostState>,
             ptr: i32,
             len: i32|
             -> Result<(), wasmtime::Error> {
                let mem = caller_memory(&mut caller)?;
                let bytes = read_wasm_bytes(
                    wasmtime::AsContext::as_context(&caller),
                    mem,
                    ptr as u32,
                    len as u32,
                )
                .map_err(to_wasm_err)?;
                caller.data_mut().write_stdout(&bytes);
                Ok(())
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "io_eprintln",
            |mut caller: Caller<'_, CoreHostState>,
             ptr: i32,
             len: i32|
             -> Result<(), wasmtime::Error> {
                let mem = caller_memory(&mut caller)?;
                let mut bytes = read_wasm_bytes(
                    wasmtime::AsContext::as_context(&caller),
                    mem,
                    ptr as u32,
                    len as u32,
                )
                .map_err(to_wasm_err)?;
                bytes.push(b'\n');
                caller.data_mut().write_stderr(&bytes);
                Ok(())
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "io_read_line",
            |mut caller: Caller<'_, CoreHostState>, (out_ptr,): (i32,)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let mut buf = Vec::new();
                    let mut one = [0u8; 1];
                    loop {
                        match io::stdin().read(&mut one) {
                            Ok(0) => break,
                            Ok(_) => {
                                buf.push(one[0]);
                                if one[0] == b'\n' {
                                    break;
                                }
                            }
                            Err(e) => {
                                let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                                return make_io_error(
                                    &mut ctx,
                                    &rt,
                                    &e.to_string(),
                                    out_ptr as u32,
                                )
                                .await
                                .map_err(to_wasm_err);
                            }
                        }
                    }
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    let str_ptr = alloc_wasm_str_bytes(&mut ctx, &rt, &buf)
                        .await
                        .map_err(to_wasm_err)?;
                    write_val(
                        &mut ctx,
                        rt.memory,
                        out_ptr as u32,
                        TkyVal {
                            tag: TKY_TAG_OBJ,
                            val: i64::from(str_ptr),
                        },
                    )
                    .map_err(to_wasm_err)?;
                    Ok(TKY_DONE_OK)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "io_read_bytes",
            |mut caller: Caller<'_, CoreHostState>, (n_big, out_ptr): (i64, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let target = usize::try_from(n_big.max(0)).unwrap_or(0);
                    let mut buf = vec![0u8; target];
                    if target > 0
                        && let Err(e) = io::stdin().read_exact(&mut buf)
                    {
                        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                        return make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                            .await
                            .map_err(to_wasm_err);
                    }
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    let str_ptr = alloc_wasm_str_bytes(&mut ctx, &rt, &buf)
                        .await
                        .map_err(to_wasm_err)?;
                    write_val(
                        &mut ctx,
                        rt.memory,
                        out_ptr as u32,
                        TkyVal {
                            tag: TKY_TAG_OBJ,
                            val: i64::from(str_ptr),
                        },
                    )
                    .map_err(to_wasm_err)?;
                    Ok(TKY_DONE_OK)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "io_read_stdin_bytes",
            |mut caller: Caller<'_, CoreHostState>, (out_ptr,): (i32,)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let mut buf = Vec::new();
                    if let Err(e) = io::stdin().read_to_end(&mut buf) {
                        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                        return make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                            .await
                            .map_err(to_wasm_err);
                    }
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    let buf_ptr = alloc_wasm_mut_buf_bytes(&mut ctx, &rt, &buf)
                        .await
                        .map_err(to_wasm_err)?;
                    write_val(
                        &mut ctx,
                        rt.memory,
                        out_ptr as u32,
                        TkyVal {
                            tag: TKY_TAG_OBJ,
                            val: i64::from(buf_ptr),
                        },
                    )
                    .map_err(to_wasm_err)?;
                    Ok(TKY_DONE_OK)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "io_is_tty",
            |_caller: Caller<'_, CoreHostState>, fd: i64| -> i32 {
                let is_tty = match fd {
                    0 => io::stdin().is_terminal(),
                    1 => io::stdout().is_terminal(),
                    2 => io::stderr().is_terminal(),
                    _ => false,
                };
                if is_tty { 1 } else { 0 }
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "io_write_stdout_bytes",
            |mut caller: Caller<'_, CoreHostState>, buf_ptr: i32| -> Result<(), wasmtime::Error> {
                let mem = caller_memory(&mut caller)?;
                let bytes = read_mutable_buffer_bytes(
                    wasmtime::AsContext::as_context(&caller),
                    mem,
                    buf_ptr as u32,
                )
                .map_err(to_wasm_err)?;
                if !bytes.is_empty() {
                    if caller.data().capture_stdio {
                        caller.data_mut().stdout_buf.extend_from_slice(&bytes);
                    } else {
                        let _ = io::stdout().write_all(&bytes);
                    }
                }
                Ok(())
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "clock_now_ms",
            |caller: Caller<'_, CoreHostState>| -> i64 {
                i64::try_from(caller.data().start_instant.elapsed().as_millis()).unwrap_or(i64::MAX)
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "clock_sleep_ms",
            |mut caller: Caller<'_, CoreHostState>, (ctx_ptr, ms): (i32, i64)| {
                Box::new(async move {
                    let mem = caller_memory(&mut caller)?;
                    if is_ctx_cancelled(
                        wasmtime::AsContext::as_context(&caller),
                        mem,
                        ctx_ptr as u32,
                    )
                    .unwrap_or(false)
                    {
                        return Ok(());
                    }
                    if ms <= 0 {
                        tokio::task::yield_now().await;
                    } else {
                        tokio::time::sleep(Duration::from_millis(ms as u64)).await;
                    }
                    Ok(())
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "safepoint_yield",
            |_caller: Caller<'_, CoreHostState>, (_ctx_ptr,): (i32,)| {
                Box::new(async move {
                    tokio::task::yield_now().await;
                    Ok(())
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fiber_fork",
            |mut caller: Caller<'_, CoreHostState>,
             (_ctx, env, thunk_tag, thunk_val, out_ptr): (i32, i32, i32, i64, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let retain = rt.require_retain().map_err(to_wasm_err)?;
                    let env_clone = rt.require_env_clone().map_err(to_wasm_err)?;
                    let make_handle = rt.require_make_fiber_handle().map_err(to_wasm_err)?;
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    retain.call_async(&mut ctx, (thunk_tag, thunk_val)).await?;
                    let child_env = env_clone.call_async(&mut ctx, env).await?;
                    let id = caller.data().next_fork_id;
                    caller.data_mut().next_fork_id = id.wrapping_add(1);
                    caller.data_mut().forked_fibers.insert(
                        id,
                        ForkEntry {
                            child_env,
                            thunk_tag,
                            thunk_val,
                        },
                    );
                    let mut ctx2 = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    let handle_ptr = make_handle.call_async(&mut ctx2, id).await?;
                    write_val(
                        &mut ctx2,
                        rt.memory,
                        out_ptr as u32,
                        TkyVal {
                            tag: TKY_TAG_OBJ,
                            val: i64::from(handle_ptr as u32),
                        },
                    )
                    .map_err(to_wasm_err)?;
                    Ok(TKY_DONE_OK)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fiber_join",
            |mut caller: Caller<'_, CoreHostState>,
             (_ctx, _h_tag, h_val, out_ptr): (i32, i32, i64, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let id = read_i32_le(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        (h_val as u32).wrapping_add(16),
                    )
                    .map_err(to_wasm_err)?;
                    let entry = caller.data_mut().forked_fibers.remove(&id);
                    let Some(entry) = entry else {
                        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                        write_val(
                            &mut ctx,
                            rt.memory,
                            out_ptr as u32,
                            TkyVal {
                                tag: TKY_TAG_UNIT,
                                val: 0,
                            },
                        )
                        .map_err(to_wasm_err)?;
                        return Ok(TKY_DONE_CANCELLED);
                    };
                    let (status, val) = run_child_thunk(
                        &mut caller,
                        entry.child_env,
                        entry.thunk_tag,
                        entry.thunk_val,
                    )
                    .await?;
                    let env_free = rt.require_env_free().map_err(to_wasm_err)?;
                    let release = rt.require_release().map_err(to_wasm_err)?;
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    env_free.call_async(&mut ctx, entry.child_env).await?;
                    release
                        .call_async(&mut ctx, (entry.thunk_tag, entry.thunk_val))
                        .await?;
                    write_val(&mut ctx, rt.memory, out_ptr as u32, val).map_err(to_wasm_err)?;
                    Ok(status)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fiber_handle_drop",
            |mut caller: Caller<'_, CoreHostState>, (id,): (i32,)| {
                Box::new(async move {
                    let entry = caller.data_mut().forked_fibers.remove(&id);
                    if let Some(entry) = entry {
                        let rt = caller_rt(&caller)?;
                        let env_free = rt.require_env_free().map_err(to_wasm_err)?;
                        let release = rt.require_release().map_err(to_wasm_err)?;
                        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                        let _ = env_free.call_async(&mut ctx, entry.child_env).await;
                        let _ = release
                            .call_async(&mut ctx, (entry.thunk_tag, entry.thunk_val))
                            .await;
                    }
                    Ok(())
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fiber_zip",
            |mut caller: Caller<'_, CoreHostState>,
             (_ctx, env, l_tag, l_val, r_tag, r_val, out_ptr): (
                i32,
                i32,
                i32,
                i64,
                i32,
                i64,
                i32,
            )| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let (ls, lv) = run_child_thunk(&mut caller, env, l_tag, l_val).await?;
                    let (rs, rv) = run_child_thunk(&mut caller, env, r_tag, r_val).await?;
                    let release = rt.require_release().map_err(to_wasm_err)?;
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    if ls == TKY_DONE_OK && rs == TKY_DONE_OK {
                        let alloc_raw = rt.require_alloc_raw().map_err(to_wasm_err)?;
                        let free_raw = rt.require_free_raw().map_err(to_wasm_err)?;
                        let box_new = rt.require_box_new().map_err(to_wasm_err)?;
                        let pair_buf = alloc_raw.call_async(&mut ctx, (32, 8)).await?;
                        write_val(&mut ctx, rt.memory, pair_buf as u32, lv).map_err(to_wasm_err)?;
                        write_val(&mut ctx, rt.memory, (pair_buf as u32).wrapping_add(16), rv)
                            .map_err(to_wasm_err)?;
                        let tup_ptr = box_new
                            .call_async(&mut ctx, (TKY_OBJ_TUPLE as i32, 0, 2, pair_buf))
                            .await?;
                        free_raw.call_async(&mut ctx, pair_buf).await?;
                        release
                            .call_async(&mut ctx, (lv.tag as i32, lv.val))
                            .await?;
                        release
                            .call_async(&mut ctx, (rv.tag as i32, rv.val))
                            .await?;
                        write_val(
                            &mut ctx,
                            rt.memory,
                            out_ptr as u32,
                            TkyVal {
                                tag: TKY_TAG_OBJ,
                                val: i64::from(tup_ptr as u32),
                            },
                        )
                        .map_err(to_wasm_err)?;
                        return Ok(TKY_DONE_OK);
                    }
                    if ls == TKY_DONE_ERR {
                        release
                            .call_async(&mut ctx, (rv.tag as i32, rv.val))
                            .await?;
                        write_val(&mut ctx, rt.memory, out_ptr as u32, lv).map_err(to_wasm_err)?;
                        return Ok(TKY_DONE_ERR);
                    }
                    if rs == TKY_DONE_ERR {
                        release
                            .call_async(&mut ctx, (lv.tag as i32, lv.val))
                            .await?;
                        write_val(&mut ctx, rt.memory, out_ptr as u32, rv).map_err(to_wasm_err)?;
                        return Ok(TKY_DONE_ERR);
                    }
                    release
                        .call_async(&mut ctx, (lv.tag as i32, lv.val))
                        .await?;
                    release
                        .call_async(&mut ctx, (rv.tag as i32, rv.val))
                        .await?;
                    write_val(
                        &mut ctx,
                        rt.memory,
                        out_ptr as u32,
                        TkyVal {
                            tag: TKY_TAG_UNIT,
                            val: 0,
                        },
                    )
                    .map_err(to_wasm_err)?;
                    Ok(TKY_DONE_CANCELLED)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fiber_all",
            |mut caller: Caller<'_, CoreHostState>,
             (_ctx, env, list_tag, list_val, out_ptr): (i32, i32, i32, i64, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let alloc_raw = rt.require_alloc_raw().map_err(to_wasm_err)?;
                    let free_raw = rt.require_free_raw().map_err(to_wasm_err)?;
                    let box_new = rt.require_box_new().map_err(to_wasm_err)?;
                    let box_get = rt.require_box_get().map_err(to_wasm_err)?;
                    let release = rt.require_release().map_err(to_wasm_err)?;
                    let list_ptr = list_val as u32;
                    let n = if list_tag as u32 == TKY_TAG_OBJ && list_ptr != 0 {
                        read_u32_le(
                            wasmtime::AsContext::as_context(&caller),
                            rt.memory,
                            list_ptr.wrapping_add(16),
                        )
                        .map_err(to_wasm_err)?
                    } else {
                        0
                    };
                    if n == 0 {
                        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                        let empty = box_new
                            .call_async(&mut ctx, (TKY_OBJ_LIST as i32, 0, 0, 0))
                            .await?;
                        write_val(
                            &mut ctx,
                            rt.memory,
                            out_ptr as u32,
                            TkyVal {
                                tag: TKY_TAG_OBJ,
                                val: i64::from(empty as u32),
                            },
                        )
                        .map_err(to_wasm_err)?;
                        return Ok(TKY_DONE_OK);
                    }
                    let mut thunks = Vec::with_capacity(n as usize);
                    {
                        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                        let tmp = alloc_raw.call_async(&mut ctx, (16, 8)).await?;
                        for i in 0..n {
                            box_get
                                .call_async(&mut ctx, (list_tag, list_val, i as i32, tmp))
                                .await?;
                            let tv = read_val(
                                wasmtime::AsContext::as_context(&ctx),
                                rt.memory,
                                tmp as u32,
                            )
                            .map_err(to_wasm_err)?;
                            thunks.push(tv);
                        }
                        free_raw.call_async(&mut ctx, tmp).await?;
                    }
                    let mut results = Vec::with_capacity(thunks.len());
                    for tv in thunks {
                        let res = run_child_thunk(&mut caller, env, tv.tag as i32, tv.val).await?;
                        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                        release
                            .call_async(&mut ctx, (tv.tag as i32, tv.val))
                            .await?;
                        results.push(res);
                    }
                    let first_err = results.iter().position(|(st, _)| *st != TKY_DONE_OK);
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    if let Some(err_idx) = first_err {
                        let (err_st, err_val) = results[err_idx];
                        for (idx, (_, val)) in results.iter().enumerate() {
                            if idx != err_idx {
                                release
                                    .call_async(&mut ctx, (val.tag as i32, val.val))
                                    .await?;
                            }
                        }
                        write_val(&mut ctx, rt.memory, out_ptr as u32, err_val)
                            .map_err(to_wasm_err)?;
                        return Ok(err_st);
                    }
                    let buf_size = i32::try_from(results.len().saturating_mul(16))
                        .map_err(|_| wasmtime::Error::msg("fiber_all list overflow"))?;
                    let arr_buf = alloc_raw.call_async(&mut ctx, (buf_size, 8)).await?;
                    for (idx, (_, val)) in results.iter().enumerate() {
                        write_val(
                            &mut ctx,
                            rt.memory,
                            (arr_buf as u32).wrapping_add((idx * 16) as u32),
                            *val,
                        )
                        .map_err(to_wasm_err)?;
                    }
                    let out_list = box_new
                        .call_async(&mut ctx, (TKY_OBJ_LIST as i32, 0, n as i32, arr_buf))
                        .await?;
                    free_raw.call_async(&mut ctx, arr_buf).await?;
                    for (_, val) in results {
                        release
                            .call_async(&mut ctx, (val.tag as i32, val.val))
                            .await?;
                    }
                    write_val(
                        &mut ctx,
                        rt.memory,
                        out_ptr as u32,
                        TkyVal {
                            tag: TKY_TAG_OBJ,
                            val: i64::from(out_list as u32),
                        },
                    )
                    .map_err(to_wasm_err)?;
                    Ok(TKY_DONE_OK)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fiber_race",
            |mut caller: Caller<'_, CoreHostState>,
             (_ctx, env, l_tag, l_val, _r_tag, _r_val, out_ptr): (
                i32,
                i32,
                i32,
                i64,
                i32,
                i64,
                i32,
            )| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let (status, val) = run_child_thunk(&mut caller, env, l_tag, l_val).await?;
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    write_val(&mut ctx, rt.memory, out_ptr as u32, val).map_err(to_wasm_err)?;
                    Ok(status)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "clock_timeout",
            |mut caller: Caller<'_, CoreHostState>,
             (_ctx, env, ms, th_tag, th_val, out_ptr): (i32, i32, i64, i32, i64, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let started = Instant::now();
                    let (status, val) = run_child_thunk(&mut caller, env, th_tag, th_val).await?;
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    if ms >= 0 && started.elapsed() > Duration::from_millis(ms as u64) {
                        let release = rt.require_release().map_err(to_wasm_err)?;
                        release
                            .call_async(&mut ctx, (val.tag as i32, val.val))
                            .await?;
                        return make_timeout_error(&mut ctx, &rt, ms, out_ptr as u32)
                            .await
                            .map_err(to_wasm_err);
                    }
                    write_val(&mut ctx, rt.memory, out_ptr as u32, val).map_err(to_wasm_err)?;
                    Ok(status)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "call_js_closure",
            |mut caller: Caller<'_, CoreHostState>,
             _ctx: i32,
             _env: i32,
             _cb_id: i32,
             _argc: i32,
             _argv_ptr: i32,
             out_ptr: i32|
             -> Result<i32, wasmtime::Error> {
                let mem = caller_memory(&mut caller)?;
                let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                write_val(
                    &mut ctx,
                    mem,
                    out_ptr as u32,
                    TkyVal {
                        tag: TKY_TAG_UNIT,
                        val: 0,
                    },
                )
                .map_err(to_wasm_err)?;
                Ok(TKY_DONE_OK)
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "assert_fail",
            |mut caller: Caller<'_, CoreHostState>,
             kind: i32,
             a_tag: i32,
             a_val: i64,
             b_tag: i32,
             b_val: i64|
             -> Result<(), wasmtime::Error> {
                if kind == 0 {
                    let mem = caller_memory(&mut caller).ok();
                    let fmt_val = |t: i32, v: i64| -> String {
                        let tu = t as u32;
                        if tu == TKY_TAG_UNIT {
                            "()".to_string()
                        } else if tu == TKY_TAG_INT {
                            v.to_string()
                        } else if tu == TKY_TAG_BOOL {
                            if v != 0 {
                                "true".to_string()
                            } else {
                                "false".to_string()
                            }
                        } else if tu == TKY_TAG_OBJ
                            && v != 0
                            && let Some(m) = mem
                            && read_u32_le(
                                wasmtime::AsContext::as_context(&caller),
                                m,
                                (v as u32).wrapping_add(8),
                            )
                            .ok()
                                == Some(TKY_OBJ_STRING)
                            && let Ok(s) =
                                read_str_obj(wasmtime::AsContext::as_context(&caller), m, v as u32)
                        {
                            format!("{s:?}")
                        } else {
                            format!("(tag={t}, val={v})")
                        }
                    };
                    Err(wasmtime::Error::msg(format!(
                        "TEST ASSERTION FAILED: expected {} != actual {}",
                        fmt_val(a_tag, a_val),
                        fmt_val(b_tag, b_val)
                    )))
                } else {
                    Err(wasmtime::Error::msg(
                        "TEST ASSERTION FAILED: expected true, got false",
                    ))
                }
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    add_fs_env_proc_imports(linker)?;
    add_sync_imports(linker)?;
    add_env_compat_imports(linker)?;
    Ok(())
}

fn metadata_to_i64_array(meta_res: io::Result<std::fs::Metadata>) -> [i64; 9] {
    match meta_res {
        Ok(meta) => {
            let ft = meta.file_type();
            let kind = if ft.is_file() {
                1i64
            } else if ft.is_dir() {
                2i64
            } else if ft.is_symlink() {
                3i64
            } else {
                4i64
            };
            let size_bytes = i64::try_from(meta.len()).unwrap_or(i64::MAX);
            #[cfg(unix)]
            let (disk_bytes, dev, ino, nlink, mode, mtime_ms) = {
                use std::os::unix::fs::MetadataExt;
                let db = i64::try_from(meta.blocks().saturating_mul(512)).unwrap_or(size_bytes);
                let ms = meta
                    .mtime()
                    .saturating_mul(1000)
                    .saturating_add(meta.mtime_nsec() / 1_000_000);
                (
                    db,
                    meta.dev() as i64,
                    meta.ino() as i64,
                    meta.nlink() as i64,
                    meta.mode() as i64,
                    ms,
                )
            };
            #[cfg(not(unix))]
            let (disk_bytes, dev, ino, nlink, mode, mtime_ms) =
                (size_bytes, 0i64, 0i64, 0i64, 0i64, 0i64);
            [
                1, kind, size_bytes, disk_bytes, dev, ino, nlink, mode, mtime_ms,
            ]
        }
        Err(_) => [0i64; 9],
    }
}

fn add_fs_env_proc_imports(linker: &mut Linker<CoreHostState>) -> Result<(), BridgeError> {
    linker
        .func_wrap_async(
            "tky_host",
            "fs_read_file",
            |mut caller: Caller<'_, CoreHostState>,
             (path_ptr, path_len, out_ptr): (i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    match std::fs::read(&path) {
                        Ok(bytes) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            let str_ptr = alloc_wasm_str_bytes(&mut ctx, &rt, &bytes)
                                .await
                                .map_err(to_wasm_err)?;
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_OBJ,
                                    val: i64::from(str_ptr),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_write_file",
            |mut caller: Caller<'_, CoreHostState>,
             (path_ptr, path_len, data_ptr, data_len, out_ptr): (i32, i32, i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    let bytes = read_wasm_bytes(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        data_ptr as u32,
                        data_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    match std::fs::write(&path, &bytes) {
                        Ok(()) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_UNIT,
                                    val: 0,
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_write_buffer",
            |mut caller: Caller<'_, CoreHostState>,
             (path_ptr, path_len, buf_ptr, out_ptr): (i32, i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    let bytes = read_mutable_buffer_bytes(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        buf_ptr as u32,
                    )
                    .map_err(to_wasm_err)?;
                    match std::fs::write(&path, &bytes) {
                        Ok(()) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_UNIT,
                                    val: 0,
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_lstat",
            |mut caller: Caller<'_, CoreHostState>, (path_ptr, path_len): (i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    let vals = metadata_to_i64_array(std::fs::symlink_metadata(&path));
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    let arr_ptr = encode_i64_array(&mut ctx, &rt, &vals)
                        .await
                        .map_err(to_wasm_err)?;
                    Ok(arr_ptr as i32)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_stat",
            |mut caller: Caller<'_, CoreHostState>, (path_ptr, path_len): (i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    let vals = metadata_to_i64_array(std::fs::metadata(&path));
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    let arr_ptr = encode_i64_array(&mut ctx, &rt, &vals)
                        .await
                        .map_err(to_wasm_err)?;
                    Ok(arr_ptr as i32)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_list_dir_types",
            |mut caller: Caller<'_, CoreHostState>,
             (path_ptr, path_len, out_ptr): (i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    let entries_res = std::fs::read_dir(&path).and_then(|iter| {
                        let mut entries = Vec::new();
                        for entry in iter {
                            let e = entry?;
                            let kch = match e.file_type() {
                                Ok(ft) if ft.is_file() => '1',
                                Ok(ft) if ft.is_dir() => '2',
                                Ok(ft) if ft.is_symlink() => '3',
                                Ok(_) => '4',
                                Err(_) => '0',
                            };
                            let name = e.file_name().to_string_lossy().into_owned();
                            let mut s = String::with_capacity(1 + name.len());
                            s.push(kch);
                            s.push_str(&name);
                            entries.push(s);
                        }
                        Ok(entries)
                    });
                    match entries_res {
                        Ok(entries) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            let arr_ptr = encode_str_array(&mut ctx, &rt, &entries)
                                .await
                                .map_err(to_wasm_err)?;
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_OBJ,
                                    val: i64::from(arr_ptr),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_read_bytes",
            |mut caller: Caller<'_, CoreHostState>,
             (path_ptr, path_len, out_ptr): (i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    match std::fs::read(&path) {
                        Ok(bytes) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            let buf_ptr = alloc_wasm_mut_buf_bytes(&mut ctx, &rt, &bytes)
                                .await
                                .map_err(to_wasm_err)?;
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_OBJ,
                                    val: i64::from(buf_ptr),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "fs_write_bytes",
            |mut caller: Caller<'_, CoreHostState>,
             path_ptr: i32,
             path_len: i32,
             buf_ptr: i32|
             -> Result<i32, wasmtime::Error> {
                let mem = caller_memory(&mut caller)?;
                let path = read_wasm_str(
                    wasmtime::AsContext::as_context(&caller),
                    mem,
                    path_ptr as u32,
                    path_len as u32,
                )
                .map_err(to_wasm_err)?;
                let bytes = read_mutable_buffer_bytes(
                    wasmtime::AsContext::as_context(&caller),
                    mem,
                    buf_ptr as u32,
                )
                .map_err(to_wasm_err)?;
                Ok(if std::fs::write(&path, &bytes).is_ok() {
                    1
                } else {
                    0
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "fs_append_bytes",
            |mut caller: Caller<'_, CoreHostState>,
             path_ptr: i32,
             path_len: i32,
             buf_ptr: i32|
             -> Result<i32, wasmtime::Error> {
                let mem = caller_memory(&mut caller)?;
                let path = read_wasm_str(
                    wasmtime::AsContext::as_context(&caller),
                    mem,
                    path_ptr as u32,
                    path_len as u32,
                )
                .map_err(to_wasm_err)?;
                let bytes = read_mutable_buffer_bytes(
                    wasmtime::AsContext::as_context(&caller),
                    mem,
                    buf_ptr as u32,
                )
                .map_err(to_wasm_err)?;
                let res = std::fs::OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(&path)
                    .and_then(|mut f| f.write_all(&bytes));
                Ok(if res.is_ok() { 1 } else { 0 })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_list_dir",
            |mut caller: Caller<'_, CoreHostState>,
             (path_ptr, path_len, out_ptr): (i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    let names_res = std::fs::read_dir(&path).and_then(|iter| {
                        let mut names = Vec::new();
                        for entry in iter {
                            let e = entry?;
                            names.push(e.file_name().to_string_lossy().into_owned());
                        }
                        names.sort();
                        Ok(names)
                    });
                    match names_res {
                        Ok(names) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            let list_ptr = encode_str_list(&mut ctx, &rt, &names)
                                .await
                                .map_err(to_wasm_err)?;
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_OBJ,
                                    val: i64::from(list_ptr),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "fs_is_dir",
            |mut caller: Caller<'_, CoreHostState>,
             path_ptr: i32,
             path_len: i32|
             -> Result<i32, wasmtime::Error> {
                let mem = caller_memory(&mut caller)?;
                let path = read_wasm_str(
                    wasmtime::AsContext::as_context(&caller),
                    mem,
                    path_ptr as u32,
                    path_len as u32,
                )
                .map_err(to_wasm_err)?;
                Ok(i32::from(Path::new(&path).is_dir()))
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "fs_exists",
            |mut caller: Caller<'_, CoreHostState>,
             path_ptr: i32,
             path_len: i32|
             -> Result<i32, wasmtime::Error> {
                let mem = caller_memory(&mut caller)?;
                let path = read_wasm_str(
                    wasmtime::AsContext::as_context(&caller),
                    mem,
                    path_ptr as u32,
                    path_len as u32,
                )
                .map_err(to_wasm_err)?;
                Ok(i32::from(Path::new(&path).exists()))
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_mkdir_all",
            |mut caller: Caller<'_, CoreHostState>,
             (path_ptr, path_len, out_ptr): (i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    match std::fs::create_dir_all(&path) {
                        Ok(()) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_UNIT,
                                    val: 0,
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_remove_all",
            |mut caller: Caller<'_, CoreHostState>,
             (path_ptr, path_len, out_ptr): (i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    match remove_all_no_follow(Path::new(&path)) {
                        Ok(()) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_UNIT,
                                    val: 0,
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_readlink",
            |mut caller: Caller<'_, CoreHostState>,
             (path_ptr, path_len, out_ptr): (i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    match std::fs::read_link(&path) {
                        Ok(target) => {
                            let target_str = target.to_string_lossy().into_owned();
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            let str_ptr =
                                alloc_wasm_str_bytes(&mut ctx, &rt, target_str.as_bytes())
                                    .await
                                    .map_err(to_wasm_err)?;
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_OBJ,
                                    val: i64::from(str_ptr),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_chmod",
            |mut caller: Caller<'_, CoreHostState>,
             (path_ptr, path_len, mode, out_ptr): (i32, i32, i64, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let path = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        path_ptr as u32,
                        path_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    match chmod_path(&path, mode) {
                        Ok(()) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_UNIT,
                                    val: 0,
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "fs_mkdtemp",
            |mut caller: Caller<'_, CoreHostState>,
             (prefix_ptr, prefix_len, out_ptr): (i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let prefix = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        prefix_ptr as u32,
                        prefix_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    match mkdtemp_path(&prefix) {
                        Ok(created) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            let str_ptr = alloc_wasm_str_bytes(&mut ctx, &rt, created.as_bytes())
                                .await
                                .map_err(to_wasm_err)?;
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_OBJ,
                                    val: i64::from(str_ptr),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "env_args",
            |mut caller: Caller<'_, CoreHostState>, ()| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let args = caller.data().args.clone();
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    let ptr = encode_str_list(&mut ctx, &rt, &args)
                        .await
                        .map_err(to_wasm_err)?;
                    Ok(ptr as i32)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "env_entries",
            |mut caller: Caller<'_, CoreHostState>, ()| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let entries: Vec<String> =
                        std::env::vars().map(|(k, v)| format!("{k}={v}")).collect();
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    let ptr = encode_str_list(&mut ctx, &rt, &entries)
                        .await
                        .map_err(to_wasm_err)?;
                    Ok(ptr as i32)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "crypto_dispatch",
            |mut caller: Caller<'_, CoreHostState>, (op, a, b, c, n): (i64, i32, i32, i32, i64)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let bytes = |p| {
                        crate::tky_abi::crypto_bytes(&caller, rt.memory, p as u32)
                            .map_err(to_wasm_err)
                    };
                    let result =
                        tky_crypto_bridge::dispatch(op, &bytes(a)?, &bytes(b)?, &bytes(c)?, n);
                    if result.is_empty() && !matches!(op, 6 | 9 | 13 | 14) {
                        return Err(wasmtime::Error::msg(
                            "crypto_dispatch failed or unsupported",
                        ));
                    }
                    let values: Vec<_> = result.into_iter().map(i64::from).collect();
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    encode_i64_array(&mut ctx, &rt, &values)
                        .await
                        .map(|ptr| ptr as i32)
                        .map_err(to_wasm_err)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "sys_random_bytes",
            |mut caller: Caller<'_, CoreHostState>, (count, out_ptr): (i64, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    if !(0..=16 * 1024 * 1024).contains(&count) {
                        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                        return make_io_error(
                            &mut ctx,
                            &rt,
                            "randomBytes count out of range",
                            out_ptr as u32,
                        )
                        .await
                        .map_err(to_wasm_err);
                    }
                    let mut raw = vec![0u8; count as usize];
                    match fill_os_csprng(&mut raw) {
                        Ok(()) => {
                            let vals: Vec<i64> = raw.iter().map(|&b| i64::from(b)).collect();
                            raw.fill(0);
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            let arr_ptr = encode_i64_array(&mut ctx, &rt, &vals)
                                .await
                                .map_err(to_wasm_err)?;
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_OBJ,
                                    val: i64::from(arr_ptr),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "sys_umask",
            |_caller: Caller<'_, CoreHostState>| -> i64 { read_os_umask() },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "sys_uid",
            |_caller: Caller<'_, CoreHostState>| -> i64 { read_os_uid() },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "sys_exit",
            |mut caller: Caller<'_, CoreHostState>, code: i64| -> i32 {
                caller.data_mut().exit_code = code as i32;
                TKY_DONE_EXIT
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "env_get_or",
            |mut caller: Caller<'_, CoreHostState>,
             (key_ptr, key_len, def_tag, def_val, out_ptr): (i32, i32, i32, i64, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let key = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        key_ptr as u32,
                        key_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    if let Ok(val) = std::env::var(&key) {
                        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                        let str_ptr = alloc_wasm_str_bytes(&mut ctx, &rt, val.as_bytes())
                            .await
                            .map_err(to_wasm_err)?;
                        write_val(
                            &mut ctx,
                            rt.memory,
                            out_ptr as u32,
                            TkyVal {
                                tag: TKY_TAG_OBJ,
                                val: i64::from(str_ptr),
                            },
                        )
                        .map_err(to_wasm_err)?;
                    } else {
                        let retain = rt.require_retain().map_err(to_wasm_err)?;
                        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                        retain.call_async(&mut ctx, (def_tag, def_val)).await?;
                        write_val(
                            &mut ctx,
                            rt.memory,
                            out_ptr as u32,
                            TkyVal {
                                tag: def_tag as u32,
                                val: def_val,
                            },
                        )
                        .map_err(to_wasm_err)?;
                    }
                    Ok(())
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "proc_run",
            |mut caller: Caller<'_, CoreHostState>,
             (prog_ptr, prog_len, args_ptr, out_ptr): (i32, i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let prog = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        prog_ptr as u32,
                        prog_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    let args = decode_str_list(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        args_ptr as u32,
                    )
                    .map_err(to_wasm_err)?;
                    match Command::new(&prog).args(&args).status() {
                        Ok(status) => {
                            let code = status.code().unwrap_or(1);
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_INT,
                                    val: i64::from(code),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "proc_capture",
            |mut caller: Caller<'_, CoreHostState>,
             (prog_ptr, prog_len, args_ptr, out_ptr): (i32, i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let prog = read_wasm_str(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        prog_ptr as u32,
                        prog_len as u32,
                    )
                    .map_err(to_wasm_err)?;
                    let args = decode_str_list(
                        wasmtime::AsContext::as_context(&caller),
                        rt.memory,
                        args_ptr as u32,
                    )
                    .map_err(to_wasm_err)?;
                    match Command::new(&prog).args(&args).output() {
                        Ok(output) => {
                            let code = output.status.code().unwrap_or(1);
                            let alloc_raw = rt.require_alloc_raw().map_err(to_wasm_err)?;
                            let free_raw = rt.require_free_raw().map_err(to_wasm_err)?;
                            let box_new = rt.require_box_new().map_err(to_wasm_err)?;
                            let release = rt.require_release().map_err(to_wasm_err)?;
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            let out_str = alloc_wasm_str_bytes(&mut ctx, &rt, &output.stdout)
                                .await
                                .map_err(to_wasm_err)?;
                            let err_str = alloc_wasm_str_bytes(&mut ctx, &rt, &output.stderr)
                                .await
                                .map_err(to_wasm_err)?;
                            let tup_buf = alloc_raw.call_async(&mut ctx, (48, 8)).await?;
                            write_val(
                                &mut ctx,
                                rt.memory,
                                tup_buf as u32,
                                TkyVal {
                                    tag: TKY_TAG_INT,
                                    val: i64::from(code),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            write_val(
                                &mut ctx,
                                rt.memory,
                                (tup_buf as u32).wrapping_add(16),
                                TkyVal {
                                    tag: TKY_TAG_OBJ,
                                    val: i64::from(out_str),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            write_val(
                                &mut ctx,
                                rt.memory,
                                (tup_buf as u32).wrapping_add(32),
                                TkyVal {
                                    tag: TKY_TAG_OBJ,
                                    val: i64::from(err_str),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            let tup_ptr = box_new
                                .call_async(&mut ctx, (TKY_OBJ_TUPLE as i32, 0, 3, tup_buf))
                                .await?;
                            release
                                .call_async(&mut ctx, (TKY_TAG_OBJ as i32, i64::from(out_str)))
                                .await?;
                            release
                                .call_async(&mut ctx, (TKY_TAG_OBJ as i32, i64::from(err_str)))
                                .await?;
                            free_raw.call_async(&mut ctx, tup_buf).await?;
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_OBJ,
                                    val: i64::from(tup_ptr as u32),
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        Err(e) => {
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            make_io_error(&mut ctx, &rt, &e.to_string(), out_ptr as u32)
                                .await
                                .map_err(to_wasm_err)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "proc_set_exit_code",
            |mut caller: Caller<'_, CoreHostState>, code: i64| {
                caller.data_mut().exit_code = code as i32;
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    Ok(())
}

fn add_sync_imports(linker: &mut Linker<CoreHostState>) -> Result<(), BridgeError> {
    linker
        .func_wrap_async(
            "tky_host",
            "sync_handle_drop",
            |mut caller: Caller<'_, CoreHostState>, (kind, id): (i32, i32)| {
                Box::new(async move {
                    if kind == 15 {
                        if let Some(d) = caller.data_mut().deferreds.remove(&id)
                            && let Some(val) = d.completed
                        {
                            let rt = caller_rt(&caller)?;
                            let release = rt.require_release().map_err(to_wasm_err)?;
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            let _ = release
                                .call_async(&mut ctx, (val.tag as i32, val.val))
                                .await;
                        }
                    } else if kind == 16 {
                        if let Some(q) = caller.data_mut().queues.remove(&id) {
                            let rt = caller_rt(&caller)?;
                            let release = rt.require_release().map_err(to_wasm_err)?;
                            let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                            for item in q.items {
                                let _ = release
                                    .call_async(&mut ctx, (item.tag as i32, item.val))
                                    .await;
                            }
                        }
                    } else if kind == 17 {
                        caller.data_mut().semaphores.remove(&id);
                    }
                    Ok(())
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "deferred_make",
            |mut caller: Caller<'_, CoreHostState>| -> i32 {
                let id = caller.data().next_sync_id;
                caller.data_mut().next_sync_id = id.wrapping_add(1);
                caller
                    .data_mut()
                    .deferreds
                    .insert(id, DeferredState { completed: None });
                id
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "deferred_succeed",
            |mut caller: Caller<'_, CoreHostState>, (id, val_tag, val_val): (i32, i32, i64)| {
                Box::new(async move {
                    let exists_open = caller
                        .data()
                        .deferreds
                        .get(&id)
                        .is_some_and(|d| d.completed.is_none());
                    if !exists_open {
                        return Ok(0i32);
                    }
                    let rt = caller_rt(&caller)?;
                    let retain = rt.require_retain().map_err(to_wasm_err)?;
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    retain.call_async(&mut ctx, (val_tag, val_val)).await?;
                    if let Some(d) = caller.data_mut().deferreds.get_mut(&id) {
                        d.completed = Some(TkyVal {
                            tag: val_tag as u32,
                            val: val_val,
                        });
                    }
                    Ok(1i32)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "deferred_await",
            |mut caller: Caller<'_, CoreHostState>, (_ctx, id, out_ptr): (i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let completed = caller.data().deferreds.get(&id).and_then(|d| d.completed);
                    let Some(val) = completed else {
                        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                        write_val(
                            &mut ctx,
                            rt.memory,
                            out_ptr as u32,
                            TkyVal {
                                tag: TKY_TAG_UNIT,
                                val: 0,
                            },
                        )
                        .map_err(to_wasm_err)?;
                        return Ok(TKY_DONE_CANCELLED);
                    };
                    let retain = rt.require_retain().map_err(to_wasm_err)?;
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    retain
                        .call_async(&mut ctx, (val.tag as i32, val.val))
                        .await?;
                    write_val(&mut ctx, rt.memory, out_ptr as u32, val).map_err(to_wasm_err)?;
                    Ok(TKY_DONE_OK)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "queue_bounded",
            |mut caller: Caller<'_, CoreHostState>, _cap: i64| -> i32 {
                let id = caller.data().next_sync_id;
                caller.data_mut().next_sync_id = id.wrapping_add(1);
                caller
                    .data_mut()
                    .queues
                    .insert(id, QueueState { items: Vec::new() });
                id
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "queue_unbounded",
            |mut caller: Caller<'_, CoreHostState>| -> i32 {
                let id = caller.data().next_sync_id;
                caller.data_mut().next_sync_id = id.wrapping_add(1);
                caller
                    .data_mut()
                    .queues
                    .insert(id, QueueState { items: Vec::new() });
                id
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "queue_offer",
            |mut caller: Caller<'_, CoreHostState>,
             (_ctx, id, val_tag, val_val): (i32, i32, i32, i64)| {
                Box::new(async move {
                    if !caller.data().queues.contains_key(&id) {
                        return Ok(TKY_DONE_CANCELLED);
                    }
                    let rt = caller_rt(&caller)?;
                    let retain = rt.require_retain().map_err(to_wasm_err)?;
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    retain.call_async(&mut ctx, (val_tag, val_val)).await?;
                    if let Some(q) = caller.data_mut().queues.get_mut(&id) {
                        q.items.push(TkyVal {
                            tag: val_tag as u32,
                            val: val_val,
                        });
                    }
                    Ok(TKY_DONE_OK)
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "queue_take",
            |mut caller: Caller<'_, CoreHostState>, (_ctx, id, out_ptr): (i32, i32, i32)| {
                Box::new(async move {
                    let rt = caller_rt(&caller)?;
                    let item = caller.data_mut().queues.get_mut(&id).and_then(|q| {
                        if q.items.is_empty() {
                            None
                        } else {
                            Some(q.items.remove(0))
                        }
                    });
                    let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut caller);
                    match item {
                        Some(v) => {
                            write_val(&mut ctx, rt.memory, out_ptr as u32, v)
                                .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_OK)
                        }
                        None => {
                            write_val(
                                &mut ctx,
                                rt.memory,
                                out_ptr as u32,
                                TkyVal {
                                    tag: TKY_TAG_UNIT,
                                    val: 0,
                                },
                            )
                            .map_err(to_wasm_err)?;
                            Ok(TKY_DONE_CANCELLED)
                        }
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "queue_size",
            |caller: Caller<'_, CoreHostState>, id: i32| -> i64 {
                caller
                    .data()
                    .queues
                    .get(&id)
                    .map_or(0, |q| i64::try_from(q.items.len()).unwrap_or(i64::MAX))
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "semaphore_make",
            |mut caller: Caller<'_, CoreHostState>, permits: i64| -> i32 {
                let id = caller.data().next_sync_id;
                caller.data_mut().next_sync_id = id.wrapping_add(1);
                caller.data_mut().semaphores.insert(
                    id,
                    SemaphoreState {
                        available: permits.max(0),
                    },
                );
                id
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "tky_host",
            "semaphore_acquire",
            |mut caller: Caller<'_, CoreHostState>, (_ctx, id, permits): (i32, i32, i64)| {
                Box::new(async move {
                    let Some(sem) = caller.data_mut().semaphores.get_mut(&id) else {
                        return Ok(TKY_DONE_CANCELLED);
                    };
                    if sem.available >= permits {
                        sem.available -= permits;
                        Ok(TKY_DONE_OK)
                    } else {
                        Ok(TKY_DONE_CANCELLED)
                    }
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "tky_host",
            "semaphore_release",
            |mut caller: Caller<'_, CoreHostState>, id: i32, permits: i64| {
                if let Some(sem) = caller.data_mut().semaphores.get_mut(&id) {
                    sem.available = sem.available.saturating_add(permits);
                }
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    Ok(())
}

fn add_env_compat_imports(linker: &mut Linker<CoreHostState>) -> Result<(), BridgeError> {
    linker
        .func_wrap(
            "env",
            "clock_now_ms",
            |caller: Caller<'_, CoreHostState>| -> i64 {
                i64::try_from(caller.data().start_instant.elapsed().as_millis()).unwrap_or(i64::MAX)
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "env",
            "clock_sleep_ms",
            |_caller: Caller<'_, CoreHostState>, (ms,): (i64,)| {
                Box::new(async move {
                    if ms <= 0 {
                        tokio::task::yield_now().await;
                    } else {
                        tokio::time::sleep(Duration::from_millis(ms as u64)).await;
                    }
                    Ok(())
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap_async(
            "env",
            "safepoint_poll",
            |_caller: Caller<'_, CoreHostState>, ()| {
                Box::new(async move {
                    tokio::task::yield_now().await;
                    Ok(())
                })
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    linker
        .func_wrap(
            "env",
            "io_println",
            |mut caller: Caller<'_, CoreHostState>,
             ptr: i32,
             len: i32|
             -> Result<(), wasmtime::Error> {
                let mem = caller_memory(&mut caller)?;
                let mut bytes = read_wasm_bytes(
                    wasmtime::AsContext::as_context(&caller),
                    mem,
                    ptr as u32,
                    len as u32,
                )
                .map_err(to_wasm_err)?;
                bytes.push(b'\n');
                caller.data_mut().write_stdout(&bytes);
                Ok(())
            },
        )
        .map_err(|e| BridgeError::compile_error(e.to_string()))?;

    Ok(())
}

fn resolve_entry_name(module: &Module, requested: &str) -> Result<String, BridgeError> {
    if !requested.is_empty() {
        if module
            .exports()
            .any(|e| e.name() == requested && e.ty().func().is_some())
        {
            return Ok(requested.to_string());
        }
        return Err(BridgeError::invalid_input(format!(
            "entry function `{requested}` not exported by wasm module"
        )));
    }
    for candidate in [
        "tky_entry_main",
        "tky_entry_tests",
        "tky_main",
        "main",
        "_start",
    ] {
        if module
            .exports()
            .any(|e| e.name() == candidate && e.ty().func().is_some())
        {
            return Ok(candidate.to_string());
        }
    }
    let matches: Vec<String> = module
        .exports()
        .filter(|e| {
            e.ty().func().is_some()
                && e.name().starts_with("tky_fn_p")
                && e.name().ends_with("_main")
        })
        .map(|e| e.name().to_string())
        .collect();
    if matches.len() == 1 {
        return Ok(matches[0].clone());
    }
    Err(BridgeError::invalid_input(
        "no runnable entry export found (expected tky_entry_main, tky_main, main, or _start)",
    ))
}

pub async fn run_core_module_async(
    engine: &Engine,
    module: &Module,
    entry: &str,
    args: Vec<String>,
    fuel_yield_interval: u64,
    capture_stdio: bool,
) -> Result<CoreRunResponse, BridgeError> {
    run_core_module_async_with_memory_limit(
        engine,
        module,
        entry,
        args,
        fuel_yield_interval,
        capture_stdio,
        resolve_core_max_memory_bytes(DEFAULT_CORE_MAX_MEMORY_BYTES),
    )
    .await
}

pub async fn run_core_module_async_with_memory_limit(
    engine: &Engine,
    module: &Module,
    entry: &str,
    args: Vec<String>,
    fuel_yield_interval: u64,
    capture_stdio: bool,
    max_memory_bytes: usize,
) -> Result<CoreRunResponse, BridgeError> {
    let started = Instant::now();
    let entry_name = resolve_entry_name(module, entry)?;
    let mut linker = Linker::new(engine);
    add_core_host_imports(&mut linker)?;

    let yield_interval = if fuel_yield_interval == 0 {
        DEFAULT_FUEL_YIELD_INTERVAL
    } else {
        fuel_yield_interval
    };
    let mut store = Store::new(
        engine,
        CoreHostState::with_max_memory_bytes(args, capture_stdio, max_memory_bytes),
    );
    store.limiter(|state| &mut state.limits);
    store
        .set_fuel(DEFAULT_CORE_FUEL_LIMIT)
        .map_err(|e| BridgeError::runtime_trap(format!("set_fuel failed: {e}")))?;
    store
        .fuel_async_yield_interval(Some(yield_interval))
        .map_err(|e| BridgeError::runtime_trap(format!("fuel_async_yield_interval failed: {e}")))?;

    let instance = linker
        .instantiate_async(&mut store, module)
        .await
        .map_err(|e| BridgeError::compile_error(format!("instantiation failed: {e}")))?;
    let rt = {
        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut store);
        TkyExports::from_instance(&mut ctx, &instance)?
    };
    store.data_mut().rt = Some(rt.clone());

    let (exit_code, result_val) = if let Ok(tky_entry) =
        instance.get_typed_func::<(i32, i32, i32), i32>(&mut store, &entry_name)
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
            .map_err(|e| BridgeError::runtime_trap(format!("fiber_ctx_new trapped: {e}")))?;
        let env = env_new
            .call_async(&mut store, ())
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("env_new trapped: {e}")))?;
        let out_ptr = alloc_raw
            .call_async(&mut store, (16, 8))
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("alloc_raw trapped: {e}")))?;
        {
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
        }

        let call_res = tky_entry
            .call_async(&mut store, (fiber_ctx, env, out_ptr))
            .await;

        let decoded = read_val(
            wasmtime::AsContext::as_context(&store),
            rt.memory,
            out_ptr as u32,
        )
        .and_then(|v| {
            let j = decode_val_to_json(wasmtime::AsContext::as_context(&store), rt.memory, v, 0)?;
            Ok((v, j))
        });

        if let Ok((v, _)) = &decoded {
            let _ = release.call_async(&mut store, (v.tag as i32, v.val)).await;
        }
        let _ = free_raw.call_async(&mut store, out_ptr).await;
        let _ = env_free.call_async(&mut store, env).await;
        let _ = ctx_free.call_async(&mut store, fiber_ctx).await;

        let status = call_res.map_err(|e| {
            BridgeError::runtime_trap(format!(
                "entry `{entry_name}` trapped (peak_memory_bytes={}): {e:#}",
                rt.memory.data_size(&store)
            ))
        })?;
        let (_, json_val) = decoded?;
        let final_exit = if status == TKY_DONE_OK || status == TKY_DONE_EXIT {
            store.data().exit_code
        } else {
            status
        };
        (final_exit, json_val)
    } else if let Ok(f) = instance.get_typed_func::<(), ()>(&mut store, &entry_name) {
        f.call_async(&mut store, ())
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("entry `{entry_name}` trapped: {e}")))?;
        (0, JsonValue::Null)
    } else if let Ok(f) = instance.get_typed_func::<(), i32>(&mut store, &entry_name) {
        let v = f
            .call_async(&mut store, ())
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("entry `{entry_name}` trapped: {e}")))?;
        (0, json!(v))
    } else if let Ok(f) = instance.get_typed_func::<(), i64>(&mut store, &entry_name) {
        let v = f
            .call_async(&mut store, ())
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("entry `{entry_name}` trapped: {e}")))?;
        (0, json!(v))
    } else {
        return Err(BridgeError::invalid_input(format!(
            "unsupported signature for entry `{entry_name}`"
        )));
    };

    let live_allocations = {
        let mut ctx = wasmtime::AsContextMut::as_context_mut(&mut store);
        live_allocations_async(&mut ctx, &rt).await?
    };
    let fuel_remaining = store.get_fuel().unwrap_or(DEFAULT_CORE_FUEL_LIMIT);
    let fuel_consumed = DEFAULT_CORE_FUEL_LIMIT.saturating_sub(fuel_remaining);
    let elapsed_us = u64::try_from(started.elapsed().as_micros()).unwrap_or(u64::MAX);

    Ok(CoreRunResponse {
        ok: true,
        exit_code,
        stdout: store.data().stdout_string(),
        stderr: store.data().stderr_string(),
        result_json: result_val.to_string(),
        live_allocations,
        elapsed_us,
        fuel_consumed,
        // Wasm linear memory can grow but cannot shrink during this instance.
        peak_memory_bytes: rt.memory.data_size(&store),
    })
}

pub fn run_core_module(
    engine: &Engine,
    wasm_path: &str,
    entry: &str,
    args: Vec<String>,
    fuel_yield_interval: i64,
    capture_stdio: bool,
) -> Result<CoreRunResponse, BridgeError> {
    run_core_module_with_memory_limit(
        engine,
        wasm_path,
        entry,
        args,
        fuel_yield_interval,
        capture_stdio,
        resolve_core_max_memory_bytes(DEFAULT_CORE_MAX_MEMORY_BYTES),
    )
}

pub fn run_core_module_with_memory_limit(
    engine: &Engine,
    wasm_path: &str,
    entry: &str,
    args: Vec<String>,
    fuel_yield_interval: i64,
    capture_stdio: bool,
    max_memory_bytes: usize,
) -> Result<CoreRunResponse, BridgeError> {
    if wasm_path.trim().is_empty() {
        return Err(BridgeError::invalid_input("wasm_path must not be empty"));
    }
    let bytes = std::fs::read(wasm_path)
        .map_err(|e| BridgeError::io_failure(format!("failed to read `{wasm_path}`: {e}")))?;
    let module = Module::new(engine, &bytes)
        .map_err(|e| BridgeError::compile_error(format!("failed to compile `{wasm_path}`: {e}")))?;
    let yield_interval = if fuel_yield_interval > 0 {
        fuel_yield_interval as u64
    } else {
        DEFAULT_FUEL_YIELD_INTERVAL
    };
    let runtime = build_tokio_runtime()?;
    runtime.block_on(run_core_module_async_with_memory_limit(
        engine,
        &module,
        entry,
        args,
        yield_interval,
        capture_stdio,
        max_memory_bytes,
    ))
}

fn remove_all_no_follow(path: &Path) -> std::io::Result<()> {
    let raw = path.as_os_str();
    if raw.is_empty() || raw == "/" {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "refusing to remove empty or root path",
        ));
    }
    let meta = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
    };
    if meta.file_type().is_dir() {
        for entry in std::fs::read_dir(path)? {
            let entry = entry?;
            remove_all_no_follow(&entry.path())?;
        }
        match std::fs::remove_dir(path) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(e),
        }
    } else {
        match std::fs::remove_file(path) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(e),
        }
    }
}

fn chmod_path(path: &str, mode: i64) -> std::io::Result<()> {
    if !(0..=0o7777).contains(&mode) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            format!("invalid chmod mode: {mode}"),
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode as u32))
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        Ok(())
    }
}

fn fill_os_csprng(buf: &mut [u8]) -> std::io::Result<()> {
    if buf.is_empty() {
        return Ok(());
    }
    #[cfg(any(
        target_os = "macos",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd"
    ))]
    {
        unsafe extern "C" {
            fn arc4random_buf(buf: *mut std::ffi::c_void, nbytes: usize);
        }
        unsafe {
            arc4random_buf(buf.as_mut_ptr().cast(), buf.len());
        }
        Ok(())
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd"
    )))]
    {
        use std::io::Read;
        let mut f = std::fs::File::open("/dev/urandom")?;
        f.read_exact(buf)
    }
}

fn mkdtemp_path(prefix: &str) -> std::io::Result<String> {
    let base = prefix.strip_suffix("XXXXXX").unwrap_or(prefix);
    let mut rnd = [0u8; 6];
    for _ in 0..128 {
        fill_os_csprng(&mut rnd)?;
        let mut suffix = String::with_capacity(12);
        for b in rnd {
            use std::fmt::Write;
            let _ = write!(&mut suffix, "{b:02x}");
        }
        let candidate = format!("{base}{suffix}");
        match std::fs::create_dir(&candidate) {
            Ok(()) => {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let _ = std::fs::set_permissions(
                        &candidate,
                        std::fs::Permissions::from_mode(0o700),
                    );
                }
                return Ok(candidate);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::AlreadyExists,
        "mkdtemp failed after maximum retries",
    ))
}

#[cfg(unix)]
static UMASK_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn read_os_umask() -> i64 {
    #[cfg(unix)]
    {
        unsafe extern "C" {
            fn umask(mask: u32) -> u32;
        }
        let _guard = UMASK_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let m = unsafe {
            let prev = umask(0);
            umask(prev);
            prev
        };
        i64::from(m)
    }
    #[cfg(not(unix))]
    {
        0o022
    }
}

fn read_os_uid() -> i64 {
    #[cfg(unix)]
    {
        unsafe extern "C" {
            fn getuid() -> u32;
        }
        i64::from(unsafe { getuid() })
    }
    #[cfg(not(unix))]
    {
        0
    }
}

#[cfg(test)]
mod host_tests {
    use super::*;

    #[test]
    fn selects_only_unambiguous_function_exports() -> Result<(), Box<dyn std::error::Error>> {
        let engine = crate::engine::build_engine()?;
        let module = Module::new(
            &engine,
            r#"(module (memory (export "memory") 1)
            (func (export "main")) (func (export "tky_entry_tests")))"#,
        )?;
        assert_eq!(resolve_entry_name(&module, "")?, "tky_entry_tests");
        assert_eq!(resolve_entry_name(&module, "main")?, "main");
        assert!(resolve_entry_name(&module, "memory").is_err());
        let unique = Module::new(&engine, r#"(module (func (export "tky_fn_p1_main")))"#)?;
        assert_eq!(resolve_entry_name(&unique, "")?, "tky_fn_p1_main");
        let ambiguous = Module::new(
            &engine,
            r#"(module (func (export "tky_fn_p1_main")) (func (export "tky_fn_p2_main")))"#,
        )?;
        assert!(resolve_entry_name(&ambiguous, "").is_err());
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn filesystem_metadata_and_recursive_removal_preserve_link_targets() -> io::Result<()> {
        use std::fs;
        let prefix = std::env::temp_dir().join("tky-core-XXXXXX");
        let root = std::path::PathBuf::from(mkdtemp_path(&prefix.to_string_lossy())?);
        let dir = root.join("nested");
        let target = root.join("payload");
        let link = dir.join("link");
        fs::create_dir(&dir)?;
        fs::write(&target, b"abc")?;
        std::os::unix::fs::symlink(&target, &link)?;
        assert_eq!(metadata_to_i64_array(fs::metadata(&dir))[1], 2);
        assert_eq!(metadata_to_i64_array(fs::symlink_metadata(&link))[1], 3);
        let path = target.to_string_lossy();
        assert!(chmod_path(&path, -1).is_err());
        chmod_path(&path, 0o600)?;
        let meta = metadata_to_i64_array(fs::metadata(&target));
        assert_eq!(&meta[..3], &[1, 1, 3]);
        assert_eq!(meta[7] & 0o777, 0o600);
        remove_all_no_follow(&dir)?;
        assert_eq!(fs::read(&target)?, b"abc");
        assert_eq!(metadata_to_i64_array(fs::metadata(&link)), [0; 9]);
        remove_all_no_follow(&dir)?;
        remove_all_no_follow(&root)
    }
}
