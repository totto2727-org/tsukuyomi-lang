use std::collections::VecDeque;
use std::sync::Arc;

use wasmtime::component::InstancePre;
use wasmtime::{Config, Engine};

use crate::plugin_sandbox::PluginHostState;

pub const DEFAULT_PLUGIN_FUEL_LIMIT: u64 = 100_000_000;
pub const PLUGIN_MAX_WASM_STACK_BYTES: usize = 512 * 1024;
pub const MAX_CACHED_COMPONENTS: usize = 32;

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    SandboxViolation = 0,
    CompileError = 1,
    RuntimeTrap = 2,
    AllocationLeak = 3,
    HostUnavailable = 4,
    InvalidInput = 5,
    IoFailure = 6,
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

    pub fn as_byte(self) -> u8 {
        self as u8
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
    config.max_wasm_stack(PLUGIN_MAX_WASM_STACK_BYTES);
    // Wasmtime 51 checks `max_wasm_stack <= async_stack_size` even without the `async` feature.
    config.async_stack_size(PLUGIN_MAX_WASM_STACK_BYTES);
    Engine::new(&config).map_err(|e| BridgeError::compile_error(format!("engine init failed: {e}")))
}

pub fn compute_sha256(bytes: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    Sha256::digest(bytes).into()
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CacheStats {
    pub entries: u64,
    pub hits: u64,
    pub misses: u64,
}

pub struct CachedComponent {
    pub instance_pre: InstancePre<PluginHostState>,
    pub sha256_hex: String,
}

pub struct ComponentCache {
    components: VecDeque<([u8; 32], Arc<CachedComponent>)>,
    hits: u64,
    misses: u64,
}

impl ComponentCache {
    pub fn new() -> Self {
        Self {
            components: VecDeque::new(),
            hits: 0,
            misses: 0,
        }
    }

    pub fn get_or_compile(
        &mut self,
        engine: &Engine,
        bytes: &[u8],
        compile: impl FnOnce(&Engine, &[u8], [u8; 32]) -> Result<CachedComponent, BridgeError>,
    ) -> Result<(Arc<CachedComponent>, bool), BridgeError> {
        let key = compute_sha256(bytes);
        if let Some(index) = self
            .components
            .iter()
            .position(|(digest, _)| digest == &key)
            && let Some((_, cached)) = self.components.remove(index)
        {
            self.components.push_back((key, Arc::clone(&cached)));
            self.hits = self.hits.saturating_add(1);
            return Ok((cached, true));
        }
        self.misses = self.misses.saturating_add(1);
        let cached = Arc::new(compile(engine, bytes, key)?);
        if self.components.len() == MAX_CACHED_COMPONENTS {
            self.components.pop_front();
        }
        self.components.push_back((key, Arc::clone(&cached)));
        Ok((cached, false))
    }

    pub fn stats(&self) -> CacheStats {
        CacheStats {
            entries: u64::try_from(self.components.len()).unwrap_or(u64::MAX),
            hits: self.hits,
            misses: self.misses,
        }
    }

    pub fn clear(&mut self) -> usize {
        let count = self.components.len();
        self.components.clear();
        count
    }
}

impl Default for ComponentCache {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::plugin_sandbox::compile_component_for_cache;

    fn minimal_component_wat(index: usize) -> String {
        format!(
            r#"
            (component
              (core module $m
                (memory (export "memory") 1)
                (func (export "realloc") (param i32 i32 i32 i32) (result i32)
                  i32.const 1024)
                (func (export "check") (param i32 i32 i32 i32 i32 i32) (result i32)
                  (i32.store (i32.const 0) (i32.const 0))
                  (i32.store (i32.const 4) (i32.const 0))
                  (i32.const {index}))
              )
              (core instance $i (instantiate $m))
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
              (func $check (param "input" $check-input) (result $diag-list)
                (canon lift (core func $i "check")
                  (memory (core memory $i "memory"))
                  (realloc (core func $i "realloc"))))
              (export "check" (func $check))
            )
            "#
        )
    }

    #[test]
    fn error_kind_wire_bytes_are_stable() {
        assert_eq!(ErrorKind::SandboxViolation.as_byte(), 0);
        assert_eq!(ErrorKind::CompileError.as_byte(), 1);
        assert_eq!(ErrorKind::RuntimeTrap.as_byte(), 2);
        assert_eq!(ErrorKind::AllocationLeak.as_byte(), 3);
        assert_eq!(ErrorKind::HostUnavailable.as_byte(), 4);
        assert_eq!(ErrorKind::InvalidInput.as_byte(), 5);
        assert_eq!(ErrorKind::IoFailure.as_byte(), 6);
    }

    #[test]
    fn cache_evicts_least_recently_used_component() -> Result<(), BridgeError> {
        let _compilation = crate::tests::concurrent_compilation();
        let engine = build_engine()?;
        let mut cache = ComponentCache::new();
        let source = minimal_component_wat;
        for i in 0..MAX_CACHED_COMPONENTS {
            let wat = source(i);
            let (_, hit) =
                cache.get_or_compile(&engine, wat.as_bytes(), compile_component_for_cache)?;
            assert!(!hit);
        }
        let wat0 = source(0);
        let (_, hit0) =
            cache.get_or_compile(&engine, wat0.as_bytes(), compile_component_for_cache)?;
        assert!(hit0);

        let wat_new = source(MAX_CACHED_COMPONENTS);
        let (_, hit_new) =
            cache.get_or_compile(&engine, wat_new.as_bytes(), compile_component_for_cache)?;
        assert!(!hit_new);

        let (_, hit0_again) =
            cache.get_or_compile(&engine, wat0.as_bytes(), compile_component_for_cache)?;
        assert!(hit0_again);

        let wat1 = source(1);
        let (_, hit1) =
            cache.get_or_compile(&engine, wat1.as_bytes(), compile_component_for_cache)?;
        assert!(!hit1);

        let stats = cache.stats();
        assert_eq!(stats.entries, MAX_CACHED_COMPONENTS as u64);
        assert_eq!(stats.hits, 2);
        assert_eq!(stats.misses, (MAX_CACHED_COMPONENTS + 2) as u64);
        assert_eq!(cache.clear(), MAX_CACHED_COMPONENTS);
        assert_eq!(cache.stats().entries, 0);
        Ok(())
    }
}
