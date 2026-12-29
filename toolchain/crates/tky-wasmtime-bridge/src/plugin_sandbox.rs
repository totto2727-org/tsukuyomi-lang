use std::fs::File;
use std::io::Read;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use wasmtime::component::types::{ComponentItem, Type as ComponentType};
use wasmtime::component::{Component, Linker, TypedFunc};
use wasmtime::{Engine, ResourceLimiter, Store, StoreLimits, StoreLimitsBuilder};

use crate::engine::{
    BridgeError, CachedComponent, ComponentCache, DEFAULT_PLUGIN_FUEL_LIMIT, sha256_hex,
};

wasmtime::component::bindgen!({
    path: "../../wit/check-plugin.wit",
    world: "check-plugin",
    ownership: Borrowing { duplicate_if_necessary: true },
});

const CORE_WASM_HEADER: [u8; 8] = [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00];
const COMPONENT_WASM_HEADER: [u8; 8] = [0x00, 0x61, 0x73, 0x6d, 0x0d, 0x00, 0x01, 0x00];

pub const MAX_PLUGIN_WASM_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_PLUGIN_HOSTCALL_FUEL_BYTES: usize = 16 * 1024 * 1024;
const MAX_PLUGIN_COMPONENT_HANDLES: usize = 1_024;
const INSTANTIATION_FUEL_LIMIT: u64 = 10_000_000;
const LIVE_ALLOCS_FUEL_LIMIT: u64 = 1_000_000;
const MAX_TYPE_DEPTH: usize = 64;

/// Maximum linear memory a sandboxed `tky check` Wasm plugin may allocate (64 MiB).
const DEFAULT_PLUGIN_MAX_MEMORY_BYTES: usize = 64 * 1024 * 1024;
const DEFAULT_PLUGIN_MAX_TABLE_ELEMENTS: usize = 65_536;
const DEFAULT_PLUGIN_MAX_INSTANCES: usize = 8;
const DEFAULT_PLUGIN_MAX_MEMORIES: usize = 4;
const DEFAULT_PLUGIN_MAX_TABLES: usize = 8;

pub struct PluginHostState {
    limits: StoreLimits,
}

impl PluginHostState {
    pub fn new() -> Self {
        let limits = StoreLimitsBuilder::new()
            .memory_size(DEFAULT_PLUGIN_MAX_MEMORY_BYTES)
            .table_elements(DEFAULT_PLUGIN_MAX_TABLE_ELEMENTS)
            .instances(DEFAULT_PLUGIN_MAX_INSTANCES)
            .memories(DEFAULT_PLUGIN_MAX_MEMORIES)
            .tables(DEFAULT_PLUGIN_MAX_TABLES)
            .build();
        Self { limits }
    }
}

impl Default for PluginHostState {
    fn default() -> Self {
        Self::new()
    }
}

impl ResourceLimiter for PluginHostState {
    fn memory_growing(
        &mut self,
        current: usize,
        desired: usize,
        maximum: Option<usize>,
    ) -> wasmtime::Result<bool> {
        self.limits.memory_growing(current, desired, maximum)
    }

    fn table_growing(
        &mut self,
        current: usize,
        desired: usize,
        maximum: Option<usize>,
    ) -> wasmtime::Result<bool> {
        self.limits.table_growing(current, desired, maximum)
    }

    fn instances(&self) -> usize {
        self.limits.instances()
    }

    fn tables(&self) -> usize {
        self.limits.tables()
    }

    fn memories(&self) -> usize {
        self.limits.memories()
    }
}

pub struct EvalResponse {
    pub diagnostics: Vec<Diagnostic>,
    pub elapsed_us: u64,
    pub live_allocations: i64,
    pub eval_count: u64,
}

pub struct PluginSession {
    store: Store<PluginHostState>,
    bindings: CheckPlugin,
    live_allocs_fn: Option<TypedFunc<(), (i64,)>>,
    fuel_limit: u64,
    pub module_sha256: String,
    pub cache_hit: bool,
    pub eval_count: u64,
    tainted: bool,
}

pub fn validate_component_binary_header(bytes: &[u8]) -> Result<(), BridgeError> {
    if bytes.len() < 8 {
        return Err(BridgeError::compile_error(
            "truncated Wasm Component binary header",
        ));
    }
    let header = &bytes[..8];
    if header == CORE_WASM_HEADER {
        return Err(BridgeError::sandbox_violation(
            "expected Wasm Component binary, got Core Wasm module",
        ));
    }
    if header != COMPONENT_WASM_HEADER {
        return Err(BridgeError::compile_error(
            "invalid Wasm Component binary header",
        ));
    }
    Ok(())
}

fn is_pure_value_type(ty: &ComponentType, depth: usize) -> bool {
    if depth >= MAX_TYPE_DEPTH {
        return false;
    }
    let next = depth + 1;
    match ty {
        ComponentType::Bool
        | ComponentType::S8
        | ComponentType::U8
        | ComponentType::S16
        | ComponentType::U16
        | ComponentType::S32
        | ComponentType::U32
        | ComponentType::S64
        | ComponentType::U64
        | ComponentType::Float32
        | ComponentType::Float64
        | ComponentType::Char
        | ComponentType::String
        | ComponentType::Enum(_)
        | ComponentType::Flags(_) => true,
        ComponentType::Record(r) => r.fields().all(|field| is_pure_value_type(&field.ty, next)),
        ComponentType::Variant(v) => v
            .cases()
            .all(|case| case.ty.is_none_or(|t| is_pure_value_type(&t, next))),
        ComponentType::Tuple(t) => t.types().all(|elem| is_pure_value_type(&elem, next)),
        ComponentType::List(l) => is_pure_value_type(&l.ty(), next),
        ComponentType::Option(o) => is_pure_value_type(&o.ty(), next),
        ComponentType::Result(r) => {
            r.ok().is_none_or(|t| is_pure_value_type(&t, next))
                && r.err().is_none_or(|t| is_pure_value_type(&t, next))
        }
        _ => false,
    }
}

pub fn validate_component_imports(
    engine: &Engine,
    component: &Component,
) -> Result<(), BridgeError> {
    for (name, item) in component.component_type().imports(engine) {
        if name.starts_with("wasi:")
            || name.starts_with("wasi_")
            || name.contains(':')
            || name.contains('/')
        {
            return Err(BridgeError::sandbox_violation(format!(
                "sandbox violation: disallowed component import `{name}`"
            )));
        }
        match item.ty {
            ComponentItem::Type(ty) if is_pure_value_type(&ty, 0) => {}
            _ => {
                return Err(BridgeError::sandbox_violation(format!(
                    "sandbox violation: disallowed non-value component import `{name}`"
                )));
            }
        }
    }
    Ok(())
}

pub(crate) fn compile_component_for_cache(
    engine: &Engine,
    bytes: &[u8],
    digest: [u8; 32],
) -> Result<CachedComponent, BridgeError> {
    let component = Component::new(engine, bytes)
        .map_err(|e| BridgeError::compile_error(format!("failed to compile component: {e:#}")))?;
    validate_component_imports(engine, &component)?;
    let linker = Linker::new(engine);
    let instance_pre = linker.instantiate_pre(&component).map_err(|e| {
        BridgeError::sandbox_violation(format!("component instantiation pre-check failed: {e:#}"))
    })?;
    let _ = CheckPluginPre::new(instance_pre.clone()).map_err(|e| {
        BridgeError::compile_error(format!(
            "component does not match `check-plugin` world: {e:#}"
        ))
    })?;
    Ok(CachedComponent {
        instance_pre,
        sha256_hex: sha256_hex(&digest),
    })
}

fn read_plugin_file(wasm_path: &str) -> Result<Vec<u8>, BridgeError> {
    if wasm_path.trim().is_empty() {
        return Err(BridgeError::invalid_input("wasm_path must not be empty"));
    }
    let sym_meta = std::fs::symlink_metadata(wasm_path)
        .map_err(|e| BridgeError::io_failure(format!("failed to stat `{wasm_path}`: {e}")))?;
    if sym_meta.file_type().is_symlink() {
        return Err(BridgeError::sandbox_violation(format!(
            "plugin path `{wasm_path}` must not be a symlink"
        )));
    }
    if !sym_meta.is_file() {
        return Err(BridgeError::invalid_input(format!(
            "plugin path `{wasm_path}` must be a regular file"
        )));
    }
    if sym_meta.len() > MAX_PLUGIN_WASM_BYTES as u64 {
        return Err(BridgeError::invalid_input(format!(
            "plugin binary `{wasm_path}` exceeds {MAX_PLUGIN_WASM_BYTES} bytes"
        )));
    }
    let file = File::open(wasm_path)
        .map_err(|e| BridgeError::io_failure(format!("failed to open `{wasm_path}`: {e}")))?;
    let file_meta = file
        .metadata()
        .map_err(|e| BridgeError::io_failure(format!("failed to stat `{wasm_path}`: {e}")))?;
    if !file_meta.is_file() {
        return Err(BridgeError::invalid_input(format!(
            "plugin path `{wasm_path}` must be a regular file"
        )));
    }
    let mut bytes = Vec::new();
    let cap = (MAX_PLUGIN_WASM_BYTES as u64).saturating_add(1);
    file.take(cap)
        .read_to_end(&mut bytes)
        .map_err(|e| BridgeError::io_failure(format!("failed to read `{wasm_path}`: {e}")))?;
    if bytes.is_empty() {
        return Err(BridgeError::invalid_input(format!(
            "plugin binary `{wasm_path}` is empty"
        )));
    }
    if bytes.len() > MAX_PLUGIN_WASM_BYTES {
        return Err(BridgeError::invalid_input(format!(
            "plugin binary `{wasm_path}` exceeds {MAX_PLUGIN_WASM_BYTES} bytes"
        )));
    }
    Ok(bytes)
}

fn instantiate_session(
    engine: &Engine,
    cached: Arc<CachedComponent>,
    cache_hit: bool,
    fuel_limit: i64,
) -> Result<PluginSession, BridgeError> {
    let mut store = Store::new(engine, PluginHostState::new());
    store.limiter(|state| state);
    store.set_hostcall_fuel(MAX_PLUGIN_HOSTCALL_FUEL_BYTES);
    store.set_max_component_handles(MAX_PLUGIN_COMPONENT_HANDLES);
    store
        .set_fuel(INSTANTIATION_FUEL_LIMIT)
        .map_err(|e| BridgeError::runtime_trap(format!("set_fuel failed: {e}")))?;
    let instance = cached
        .instance_pre
        .instantiate(&mut store)
        .map_err(|e| BridgeError::compile_error(format!("plugin instantiation failed: {e:#}")))?;
    let bindings = CheckPlugin::new(&mut store, &instance)
        .map_err(|e| BridgeError::compile_error(format!("plugin world binding failed: {e:#}")))?;
    let live_allocs_fn = instance
        .get_typed_func::<(), (i64,)>(&mut store, "tky-live-allocations")
        .ok();
    let eff_fuel = if fuel_limit <= 0 {
        DEFAULT_PLUGIN_FUEL_LIMIT
    } else {
        fuel_limit as u64
    };
    Ok(PluginSession {
        store,
        bindings,
        live_allocs_fn,
        fuel_limit: eff_fuel,
        module_sha256: cached.sha256_hex.clone(),
        cache_hit,
        eval_count: 0,
        tainted: false,
    })
}

pub fn open_session(
    engine: &Engine,
    cache: &Mutex<ComponentCache>,
    wasm_path: &str,
    fuel_limit: i64,
) -> Result<PluginSession, BridgeError> {
    let bytes = read_plugin_file(wasm_path)?;
    validate_component_binary_header(&bytes)?;
    let (cached, cache_hit) = {
        let mut guard = cache
            .lock()
            .map_err(|_| BridgeError::runtime_trap("component cache mutex is poisoned"))?;
        guard.get_or_compile(engine, &bytes, compile_component_for_cache)?
    };
    instantiate_session(engine, cached, cache_hit, fuel_limit)
}

#[cfg(test)]
pub(crate) fn open_session_wat(
    engine: &Engine,
    cache: &Mutex<ComponentCache>,
    wat: &str,
    fuel_limit: i64,
) -> Result<PluginSession, BridgeError> {
    let (cached, cache_hit) = {
        let mut guard = cache
            .lock()
            .map_err(|_| BridgeError::runtime_trap("component cache mutex is poisoned"))?;
        guard.get_or_compile(engine, wat.as_bytes(), compile_component_for_cache)?
    };
    instantiate_session(engine, cached, cache_hit, fuel_limit)
}

pub fn eval_session(
    session: &mut PluginSession,
    file: &[u8],
    source: &[u8],
    ast_arena: &[u8],
) -> Result<EvalResponse, BridgeError> {
    if session.tainted {
        return Err(BridgeError::runtime_trap(
            "plugin session is tainted after previous failure",
        ));
    }
    let file_str = std::str::from_utf8(file)
        .map_err(|e| BridgeError::invalid_input(format!("file is not valid UTF-8: {e}")))?;
    session
        .store
        .set_fuel(session.fuel_limit)
        .map_err(|e| BridgeError::runtime_trap(format!("set_fuel failed: {e}")))?;
    session
        .store
        .set_hostcall_fuel(MAX_PLUGIN_HOSTCALL_FUEL_BYTES);
    let input = CheckInput {
        file: file_str,
        source,
        ast_arena,
    };
    let started = Instant::now();
    let diagnostics = match session.bindings.call_check(&mut session.store, input) {
        Ok(diags) => diags,
        Err(err) => {
            session.tainted = true;
            return Err(BridgeError::runtime_trap(format!(
                "check plugin trapped: {err:#}"
            )));
        }
    };
    let mut live_allocations = 0i64;
    if let Some(live_fn) = session.live_allocs_fn {
        session
            .store
            .set_fuel(LIVE_ALLOCS_FUEL_LIMIT)
            .map_err(|e| {
                session.tainted = true;
                BridgeError::runtime_trap(format!("set_fuel failed: {e}"))
            })?;
        match live_fn.call(&mut session.store, ()) {
            Ok((live,)) => {
                live_allocations = live;
            }
            Err(err) => {
                session.tainted = true;
                return Err(BridgeError::runtime_trap(format!(
                    "tky-live-allocations trapped: {err:#}"
                )));
            }
        }
        if live_allocations != 0 {
            session.tainted = true;
            return Err(BridgeError::allocation_leak(format!(
                "check plugin leaked {live_allocations} allocation(s)"
            )));
        }
    }
    session.eval_count = session.eval_count.saturating_add(1);
    let elapsed_us = u64::try_from(started.elapsed().as_micros()).unwrap_or(u64::MAX);
    Ok(EvalResponse {
        diagnostics,
        elapsed_us,
        live_allocations,
        eval_count: session.eval_count,
    })
}
