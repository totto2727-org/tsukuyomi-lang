use std::collections::VecDeque;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use wasmtime::{Config, Engine, Module};

pub const DEFAULT_FUEL_YIELD_INTERVAL: u64 = 10_000;
pub const DEFAULT_PLUGIN_FUEL_LIMIT: u64 = 100_000_000;
pub const DEFAULT_CORE_FUEL_LIMIT: u64 = u64::MAX / 2;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorKind {
    SandboxViolation,
    CompileError,
    RuntimeTrap,
    AllocationLeak,
    HostUnavailable,
    InvalidInput,
    IoFailure,
}

impl ErrorKind {
    pub fn as_code(self) -> &'static str {
        match self {
            Self::SandboxViolation => "sandbox_violation",
            Self::CompileError => "compile_error",
            Self::RuntimeTrap => "runtime_trap",
            Self::AllocationLeak => "allocation_leak",
            Self::HostUnavailable => "host_unavailable",
            Self::InvalidInput => "invalid_input",
            Self::IoFailure => "io_failure",
        }
    }
}

#[derive(Debug, Clone)]
pub struct BridgeError {
    pub kind: ErrorKind,
    pub message: String,
}

impl BridgeError {
    pub fn new(kind: ErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
        }
    }

    pub fn invalid_input(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::InvalidInput, message)
    }

    pub fn io_failure(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::IoFailure, message)
    }

    pub fn compile_error(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::CompileError, message)
    }

    pub fn runtime_trap(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::RuntimeTrap, message)
    }

    pub fn sandbox_violation(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::SandboxViolation, message)
    }

    pub fn allocation_leak(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::AllocationLeak, message)
    }
}

impl std::fmt::Display for BridgeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.kind.as_code(), self.message)
    }
}

impl std::error::Error for BridgeError {}

pub fn build_engine() -> Result<Engine, BridgeError> {
    let mut config = Config::new();
    config.wasm_simd(true);
    config.wasm_tail_call(true);
    config.wasm_bulk_memory(true);
    config.wasm_component_model(true);
    config.consume_fuel(true);
    config.max_wasm_stack(16 * 1024 * 1024);
    config.async_stack_size(32 * 1024 * 1024);
    Engine::new(&config).map_err(|e| BridgeError::compile_error(format!("engine init failed: {e}")))
}

pub fn compute_sha256(bytes: &[u8]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    let digest = hasher.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

pub fn sha256_hex(digest: &[u8; 32]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(64);
    for &byte in digest {
        out.push(HEX[usize::from(byte >> 4)] as char);
        out.push(HEX[usize::from(byte & 0x0f)] as char);
    }
    out
}

#[derive(Debug, Clone, Serialize)]
pub struct CacheStats {
    pub ok: bool,
    pub entries: usize,
    pub hits: u64,
    pub misses: u64,
}

const MAX_CACHED_MODULES: usize = 32;

pub struct ModuleCache {
    modules: VecDeque<([u8; 32], Module)>,
    hits: u64,
    misses: u64,
}

impl ModuleCache {
    pub fn new() -> Self {
        Self {
            modules: VecDeque::new(),
            hits: 0,
            misses: 0,
        }
    }

    pub fn get_or_compile(
        &mut self,
        engine: &Engine,
        bytes: &[u8],
    ) -> Result<(Module, [u8; 32], bool), BridgeError> {
        let key = compute_sha256(bytes);
        if let Some(index) = self.modules.iter().position(|(digest, _)| digest == &key)
            && let Some((_, module)) = self.modules.remove(index)
        {
            self.modules.push_back((key, module.clone()));
            self.hits = self.hits.saturating_add(1);
            return Ok((module, key, true));
        }
        let module = Module::new(engine, bytes).map_err(|e| {
            BridgeError::compile_error(format!("failed to compile wasm module: {e}"))
        })?;
        self.misses = self.misses.saturating_add(1);
        if self.modules.len() == MAX_CACHED_MODULES {
            self.modules.pop_front();
        }
        self.modules.push_back((key, module.clone()));
        Ok((module, key, false))
    }

    pub fn stats(&self) -> CacheStats {
        CacheStats {
            ok: true,
            entries: self.modules.len(),
            hits: self.hits,
            misses: self.misses,
        }
    }

    pub fn clear(&mut self) -> usize {
        let count = self.modules.len();
        self.modules.clear();
        count
    }
}

impl Default for ModuleCache {
    fn default() -> Self {
        Self::new()
    }
}

pub fn build_tokio_runtime() -> Result<tokio::runtime::Runtime, BridgeError> {
    tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .build()
        .map_err(|e| {
            BridgeError::new(
                ErrorKind::HostUnavailable,
                format!("tokio runtime init failed: {e}"),
            )
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cache_evicts_least_recently_used_module() -> Result<(), BridgeError> {
        let _compilation = crate::tests::concurrent_compilation();
        let engine = build_engine()?;
        let mut cache = ModuleCache::new();
        let source = |i| format!("(module $m{i})");
        for i in 0..MAX_CACHED_MODULES {
            assert!(!cache.get_or_compile(&engine, source(i).as_bytes())?.2);
        }
        assert!(cache.get_or_compile(&engine, source(0).as_bytes())?.2);
        cache.get_or_compile(&engine, source(MAX_CACHED_MODULES).as_bytes())?;
        assert!(cache.get_or_compile(&engine, source(0).as_bytes())?.2);
        assert!(!cache.get_or_compile(&engine, source(1).as_bytes())?.2);
        assert_eq!(cache.stats().entries, MAX_CACHED_MODULES);
        assert_eq!(cache.clear(), MAX_CACHED_MODULES);
        Ok(())
    }
}
