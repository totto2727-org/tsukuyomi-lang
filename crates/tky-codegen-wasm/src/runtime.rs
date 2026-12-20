//! In-Wasm linear memory runtime: allocator, Perceus RC, IBSL v1 Slab,
//! Box/List/String/Closure/Layer/Ref, Scope.acquireRelease, and safepoints.

use crate::runtime_stdlib::WasmStdlibFeatures;
use crate::wasm_enc::{BlockType, ExportKind, FuncBody, ValType, WasmModule};

pub const TKY_DONE_OK: i32 = 0;
pub const TKY_DONE_ERR: i32 = 1;
pub const TKY_DONE_CANCELLED: i32 = 2;

pub const TKY_TAG_UNIT: i32 = 0;
pub const TKY_TAG_INT: i32 = 1;
pub const TKY_TAG_BOOL: i32 = 2;
pub const TKY_TAG_OBJ: i32 = 3;

pub const TKY_OBJ_STRING: i32 = 1;
pub const TKY_OBJ_RECORD: i32 = 2;
pub const TKY_OBJ_ADT: i32 = 3;
pub const TKY_OBJ_TUPLE: i32 = 4;
pub const TKY_OBJ_LIST: i32 = 5;
pub const TKY_OBJ_CLOSURE: i32 = 6;
pub const TKY_OBJ_SLAB: i32 = 7;
pub const TKY_OBJ_ERROR: i32 = 8;
pub const TKY_OBJ_FIBER: i32 = 9;
pub const TKY_OBJ_LAYER: i32 = 10;
pub const TKY_OBJ_REF: i32 = 11;
pub const TKY_OBJ_BUF: i32 = 12;
pub const TKY_OBJ_VEC: i32 = 13;
pub const TKY_OBJ_MAP: i32 = 14;
pub const TKY_OBJ_DEFERRED: i32 = 15;
pub const TKY_OBJ_QUEUE: i32 = 16;
pub const TKY_OBJ_SEMAPHORE: i32 = 17;
pub const TKY_OBJ_SCHEDULE: i32 = 18;

const TKY_LAYER_ENTRY_SIZE: i32 = 72;

pub const TKY_MAX_CAPS: i32 = 64;
pub const TKY_ENV_SIZE: i32 = TKY_MAX_CAPS * 16; // 1024 bytes
pub const TKY_REDUCTION_BUDGET: i32 = 2048;
pub const TKY_FIBER_STACK_SIZE: i32 = 524288;

/// "IBSL" in little-endian u32
pub const IBSL_MAGIC_LE: i32 = 0x4C53_4249;

/// All host-imported and runtime-defined Wasm function/global indices.
#[derive(Debug, Clone)]
pub struct RuntimeIdx {
    // Globals
    pub g_heap_ptr: u32,
    pub g_free_head: u32,
    pub g_live_allocs: u32,

    // Closure indirect-call type index
    pub closure_type_idx: u32,

    // Host imports (tky_host)
    pub host_io_println: u32,
    pub host_clock_now_ms: u32,
    pub host_clock_sleep_ms: u32,
    pub host_safepoint_yield: u32,
    pub host_fiber_fork: u32,
    pub host_fiber_join: u32,
    pub host_fiber_zip: u32,
    pub host_fiber_all: u32,
    pub host_fiber_handle_drop: u32,
    pub host_call_js_closure: u32,
    pub host_assert_fail: u32,
    // Conditional stdlib host imports
    pub host_io_print: Option<u32>,
    pub host_io_eprintln: Option<u32>,
    pub host_io_read_line: Option<u32>,
    pub host_io_read_bytes: Option<u32>,
    pub host_fs_read_file: Option<u32>,
    pub host_fs_write_file: Option<u32>,
    pub host_fs_write_buf: Option<u32>,
    pub host_fs_list_dir: Option<u32>,
    pub host_fs_is_dir: Option<u32>,
    pub host_fs_exists: Option<u32>,
    pub host_fs_mkdir_all: Option<u32>,
    pub host_env_args: Option<u32>,
    pub host_env_get_or: Option<u32>,
    pub host_proc_run: Option<u32>,
    pub host_proc_capture: Option<u32>,
    pub host_fiber_race: Option<u32>,
    pub host_clock_timeout: Option<u32>,
    pub host_sync_handle_drop: Option<u32>,
    pub host_deferred_make: Option<u32>,
    pub host_deferred_succeed: Option<u32>,
    pub host_deferred_await: Option<u32>,
    pub host_queue_bounded: Option<u32>,
    pub host_queue_unbounded: Option<u32>,
    pub host_queue_offer: Option<u32>,
    pub host_queue_take: Option<u32>,
    pub host_queue_size: Option<u32>,
    pub host_semaphore_make: Option<u32>,
    pub host_semaphore_acquire: Option<u32>,
    pub host_semaphore_release: Option<u32>,

    // Runtime functions
    pub alloc_raw: u32,
    pub free_raw: u32,
    pub memzero: u32,
    pub memcpy: u32,
    pub alloc_obj: u32,
    pub retain: u32,
    pub release: u32,
    pub is_unique: u32,
    pub obj_drop_slow: u32,
    pub live_allocations: u32,
    pub safepoint: u32,
    pub fiber_ctx_new: u32,
    pub fiber_ctx_free: u32,
    pub env_new: u32,
    pub env_clone: u32,
    pub env_free: u32,
    pub str_new: u32,
    pub str_concat: u32,
    pub int_to_string: u32,
    pub val_eq: u32,
    pub box_new: u32,
    pub box_tag: u32,
    pub box_len: u32,
    pub box_get: u32,
    pub closure_new: u32,
    pub closure_call: u32,
    pub layer_single: u32,
    pub layer_effect: u32,
    pub layer_scoped: u32,
    pub layer_merge: u32,
    pub layer_provide: u32,
    pub env_apply_layer: u32,
    pub env_get_cap_op: u32,
    pub slab_alloc: u32,
    pub slab_from_list: u32,
    pub slab_len: u32,
    pub slab_get: u32,
    pub ref_new: u32,
    pub ref_get: u32,
    pub ref_set: u32,
    pub ref_inc: u32,
    pub list_map: u32,
    pub list_fold: u32,
    pub scope_acquire_release: u32,
    pub scope_ensuring: u32,
    pub scope_on_interrupt: u32,
    pub schedule_recurs: u32,
    pub schedule_spaced: u32,
    pub schedule_exponential: u32,
    pub schedule_max_retries: u32,
    pub schedule_retry: u32,
    pub make_sync_handle: Option<u32>,
    pub semaphore_with_permits: Option<u32>,
    pub run_thunk: u32,
    pub make_fiber_handle: u32,
    pub make_js_closure: u32,
    pub test_assert_eq: u32,
    pub test_assert_true: u32,
    // Self-hosting stdlib in-Wasm functions
    pub str_len: u32,
    pub str_byte_at: u32,
    pub str_slice: u32,
    pub str_from_byte: u32,
    pub str_parse_int: u32,
    pub str_contains: u32,
    pub str_starts_with: u32,
    pub str_ends_with: u32,
    pub str_trim: u32,
    pub str_split: u32,
    pub buf_new: u32,
    pub buf_reserve: u32,
    pub buf_push_str: u32,
    pub buf_push_byte: u32,
    pub buf_len: u32,
    pub buf_to_string: u32,
    pub vec_new: u32,
    pub vec_push: u32,
    pub vec_get: u32,
    pub vec_set: u32,
    pub vec_len: u32,
    pub vec_to_list: u32,
    pub str_hash: u32,
    pub str_cmp: u32,
    pub map_new: u32,
    pub map_rehash: u32,
    pub map_set: u32,
    pub map_get_or: u32,
    pub map_has: u32,
    pub map_remove: u32,
    pub map_keys: u32,
}

impl RuntimeIdx {
    /// Register all host imports, globals, and declare runtime function signatures.
    pub fn declare_all(m: &mut WasmModule, heap_base: u32, feat: WasmStdlibFeatures) -> Self {
        use ValType::*;

        let g_heap_ptr = m.add_global_i32(true, heap_base as i32);
        let g_free_head = m.add_global_i32(true, 0);
        let g_live_allocs = m.add_global_i64(true, 0);

        let closure_type_idx = m.intern_type(vec![I32, I32, I32, I32, I32, I32], vec![I32]);

        // Host imports (must be registered before any defined functions)
        let host_io_println = m.add_import_func("tky_host", "io_println", vec![I32, I32], vec![]);
        let host_clock_now_ms = m.add_import_func("tky_host", "clock_now_ms", vec![], vec![I64]);
        let host_clock_sleep_ms =
            m.add_import_func("tky_host", "clock_sleep_ms", vec![I32, I64], vec![]);
        let host_safepoint_yield =
            m.add_import_func("tky_host", "safepoint_yield", vec![I32], vec![]);
        let host_fiber_fork = m.add_import_func(
            "tky_host",
            "fiber_fork",
            vec![I32, I32, I32, I64, I32],
            vec![I32],
        );
        let host_fiber_join =
            m.add_import_func("tky_host", "fiber_join", vec![I32, I32, I64, I32], vec![I32]);
        let host_fiber_zip = m.add_import_func(
            "tky_host",
            "fiber_zip",
            vec![I32, I32, I32, I64, I32, I64, I32],
            vec![I32],
        );
        let host_fiber_all = m.add_import_func(
            "tky_host",
            "fiber_all",
            vec![I32, I32, I32, I64, I32],
            vec![I32],
        );
        let host_fiber_handle_drop =
            m.add_import_func("tky_host", "fiber_handle_drop", vec![I32], vec![]);
        let host_call_js_closure = m.add_import_func(
            "tky_host",
            "call_js_closure",
            vec![I32, I32, I32, I32, I32, I32],
            vec![I32],
        );
        let host_assert_fail = m.add_import_func(
            "tky_host",
            "assert_fail",
            vec![I32, I32, I64, I32, I64],
            vec![],
        );

        let (host_io_print, host_io_eprintln, host_io_read_line, host_io_read_bytes) =
            if feat.uses_stdio {
                (
                    Some(m.add_import_func("tky_host", "io_print", vec![I32, I32], vec![])),
                    Some(m.add_import_func("tky_host", "io_eprintln", vec![I32, I32], vec![])),
                    Some(m.add_import_func("tky_host", "io_read_line", vec![I32], vec![I32])),
                    Some(m.add_import_func(
                        "tky_host",
                        "io_read_bytes",
                        vec![I64, I32],
                        vec![I32],
                    )),
                )
            } else {
                (None, None, None, None)
            };

        let (
            host_fs_read_file,
            host_fs_write_file,
            host_fs_write_buf,
            host_fs_list_dir,
            host_fs_is_dir,
            host_fs_exists,
            host_fs_mkdir_all,
        ) = if feat.uses_fs {
            (
                Some(m.add_import_func("tky_host", "fs_read_file", vec![I32, I32, I32], vec![I32])),
                Some(m.add_import_func(
                    "tky_host",
                    "fs_write_file",
                    vec![I32, I32, I32, I32, I32],
                    vec![I32],
                )),
                Some(m.add_import_func(
                    "tky_host",
                    "fs_write_buf",
                    vec![I32, I32, I32, I32],
                    vec![I32],
                )),
                Some(m.add_import_func("tky_host", "fs_list_dir", vec![I32, I32, I32], vec![I32])),
                Some(m.add_import_func("tky_host", "fs_is_dir", vec![I32, I32], vec![I32])),
                Some(m.add_import_func("tky_host", "fs_exists", vec![I32, I32], vec![I32])),
                Some(m.add_import_func("tky_host", "fs_mkdir_all", vec![I32, I32, I32], vec![I32])),
            )
        } else {
            (None, None, None, None, None, None, None)
        };

        let (host_env_args, host_env_get_or) = if feat.uses_env {
            (
                Some(m.add_import_func("tky_host", "env_args", vec![], vec![I32])),
                Some(m.add_import_func(
                    "tky_host",
                    "env_get_or",
                    vec![I32, I32, I32, I64, I32],
                    vec![],
                )),
            )
        } else {
            (None, None)
        };

        let (host_proc_run, host_proc_capture) = if feat.uses_proc {
            (
                Some(m.add_import_func(
                    "tky_host",
                    "proc_run",
                    vec![I32, I32, I32, I32],
                    vec![I32],
                )),
                Some(m.add_import_func(
                    "tky_host",
                    "proc_capture",
                    vec![I32, I32, I32, I32],
                    vec![I32],
                )),
            )
        } else {
            (None, None)
        };

        let host_fiber_race = if feat.uses_fiber_race {
            Some(m.add_import_func(
                "tky_host",
                "fiber_race",
                vec![I32, I32, I32, I64, I32, I64, I32],
                vec![I32],
            ))
        } else {
            None
        };

        let host_clock_timeout = if feat.uses_clock_timeout {
            Some(m.add_import_func(
                "tky_host",
                "clock_timeout",
                vec![I32, I32, I64, I32, I64, I32],
                vec![I32],
            ))
        } else {
            None
        };

        let (
            host_sync_handle_drop,
            host_deferred_make,
            host_deferred_succeed,
            host_deferred_await,
            host_queue_bounded,
            host_queue_unbounded,
            host_queue_offer,
            host_queue_take,
            host_queue_size,
            host_semaphore_make,
            host_semaphore_acquire,
            host_semaphore_release,
        ) = if feat.uses_sync {
            (
                Some(m.add_import_func("tky_host", "sync_handle_drop", vec![I32, I32], vec![])),
                Some(m.add_import_func("tky_host", "deferred_make", vec![], vec![I32])),
                Some(m.add_import_func("tky_host", "deferred_succeed", vec![I32, I32, I64], vec![I32])),
                Some(m.add_import_func("tky_host", "deferred_await", vec![I32, I32, I32], vec![I32])),
                Some(m.add_import_func("tky_host", "queue_bounded", vec![I64], vec![I32])),
                Some(m.add_import_func("tky_host", "queue_unbounded", vec![], vec![I32])),
                Some(m.add_import_func("tky_host", "queue_offer", vec![I32, I32, I32, I64], vec![I32])),
                Some(m.add_import_func("tky_host", "queue_take", vec![I32, I32, I32], vec![I32])),
                Some(m.add_import_func("tky_host", "queue_size", vec![I32], vec![I64])),
                Some(m.add_import_func("tky_host", "semaphore_make", vec![I64], vec![I32])),
                Some(m.add_import_func("tky_host", "semaphore_acquire", vec![I32, I32, I64], vec![I32])),
                Some(m.add_import_func("tky_host", "semaphore_release", vec![I32, I64], vec![])),
            )
        } else {
            (None, None, None, None, None, None, None, None, None, None, None, None)
        };

        // Runtime defined functions
        let alloc_raw = m.declare_func(vec![I32, I32], vec![I32]);
        let free_raw = m.declare_func(vec![I32], vec![]);
        let memzero = m.declare_func(vec![I32, I32], vec![]);
        let memcpy = m.declare_func(vec![I32, I32, I32], vec![]);
        let alloc_obj = m.declare_func(vec![I32, I32, I32, I32], vec![I32]);
        let retain = m.declare_func(vec![I32, I64], vec![]);
        let release = m.declare_func(vec![I32, I64], vec![]);
        let is_unique = m.declare_func(vec![I32, I64], vec![I32]);
        let obj_drop_slow = m.declare_func(vec![I32], vec![]);
        let live_allocations = m.declare_func(vec![], vec![I64]);
        let safepoint = m.declare_func(vec![I32], vec![I32]);
        let fiber_ctx_new = m.declare_func(vec![], vec![I32]);
        let fiber_ctx_free = m.declare_func(vec![I32], vec![]);
        let env_new = m.declare_func(vec![], vec![I32]);
        let env_clone = m.declare_func(vec![I32], vec![I32]);
        let env_free = m.declare_func(vec![I32], vec![]);
        let str_new = m.declare_func(vec![I32, I32], vec![I32]);
        let str_concat = m.declare_func(vec![I32, I64, I32, I64], vec![I32]);
        let int_to_string = m.declare_func(vec![I64], vec![I32]);
        let val_eq = m.declare_func(vec![I32, I64, I32, I64], vec![I32]);
        let box_new = m.declare_func(vec![I32, I32, I32, I32], vec![I32]);
        let box_tag = m.declare_func(vec![I32, I64], vec![I32]);
        let box_len = m.declare_func(vec![I32, I64], vec![I32]);
        let box_get = m.declare_func(vec![I32, I64, I32, I32], vec![]);
        let closure_new = m.declare_func(vec![I32, I32, I32], vec![I32]);
        let closure_call = m.declare_func(vec![I32, I32, I32, I64, I32, I32, I32], vec![I32]);
        let layer_single = m.declare_func(vec![I32, I32, I64], vec![I32]);
        let layer_effect = m.declare_func(vec![I32, I32, I64], vec![I32]);
        let layer_scoped =
            m.declare_func(vec![I32, I32, I64, I32, I64, I32, I64], vec![I32]);
        let layer_merge = m.declare_func(vec![I32, I64, I32, I64], vec![I32]);
        let layer_provide =
            m.declare_func(vec![I32, I32, I32, I64, I32, I64, I32], vec![I32]);
        let env_apply_layer = m.declare_func(vec![I32, I32, I32, I64], vec![]);
        let env_get_cap_op = m.declare_func(vec![I32, I32, I32, I32], vec![]);
        let slab_alloc = m.declare_func(vec![I64], vec![I32]);
        let slab_from_list = m.declare_func(vec![I32, I64], vec![I32]);
        let slab_len = m.declare_func(vec![I32, I64], vec![I64]);
        let slab_get = m.declare_func(vec![I32, I64, I64], vec![I64]);
        let ref_new = m.declare_func(vec![I64], vec![I32]);
        let ref_get = m.declare_func(vec![I32, I64], vec![I64]);
        let ref_set = m.declare_func(vec![I32, I64, I64], vec![]);
        let ref_inc = m.declare_func(vec![I32, I64], vec![I64]);
        let list_map = m.declare_func(vec![I32, I32, I32, I64, I32, I64, I32], vec![I32]);
        let list_fold =
            m.declare_func(vec![I32, I32, I32, I64, I32, I64, I32, I64, I32], vec![I32]);
        let scope_acquire_release = m.declare_func(
            vec![I32, I32, I32, I64, I32, I64, I32, I64, I32],
            vec![I32],
        );
        let scope_ensuring =
            m.declare_func(vec![I32, I32, I32, I64, I32, I64, I32], vec![I32]);
        let scope_on_interrupt =
            m.declare_func(vec![I32, I32, I32, I64, I32, I64, I32], vec![I32]);
        let schedule_recurs = m.declare_func(vec![I64], vec![I32]);
        let schedule_spaced = m.declare_func(vec![I64], vec![I32]);
        let schedule_exponential = m.declare_func(vec![I64], vec![I32]);
        let schedule_max_retries = m.declare_func(vec![I64, I32, I64], vec![I32]);
        let schedule_retry =
            m.declare_func(vec![I32, I32, I32, I64, I32, I64, I32], vec![I32]);
        let (make_sync_handle, semaphore_with_permits) = if feat.uses_sync {
            (
                Some(m.declare_func(vec![I32, I32], vec![I32])),
                Some(m.declare_func(vec![I32, I32, I32, I64, I64, I32, I64, I32], vec![I32])),
            )
        } else {
            (None, None)
        };
        let run_thunk = m.declare_func(vec![I32, I32, I32, I64, I32], vec![I32]);
        let make_fiber_handle = m.declare_func(vec![I32], vec![I32]);
        let make_js_closure = m.declare_func(vec![I32], vec![I32]);
        let test_assert_eq = m.declare_func(vec![I32, I64, I32, I64], vec![]);
        let test_assert_true = m.declare_func(vec![I32], vec![]);
        let str_len = m.declare_func(vec![I32, I64], vec![I64]);
        let str_byte_at = m.declare_func(vec![I32, I64, I64], vec![I64]);
        let str_slice = m.declare_func(vec![I32, I64, I64, I64], vec![I32]);
        let str_from_byte = m.declare_func(vec![I64], vec![I32]);
        let str_parse_int = m.declare_func(vec![I32, I64], vec![I64]);
        let str_contains = m.declare_func(vec![I32, I64, I32, I64], vec![I32]);
        let str_starts_with = m.declare_func(vec![I32, I64, I32, I64], vec![I32]);
        let str_ends_with = m.declare_func(vec![I32, I64, I32, I64], vec![I32]);
        let str_trim = m.declare_func(vec![I32, I64], vec![I32]);
        let str_split = m.declare_func(vec![I32, I64, I32, I64], vec![I32]);
        let buf_new = m.declare_func(vec![], vec![I32]);
        let buf_reserve = m.declare_func(vec![I32, I32], vec![]);
        let buf_push_str = m.declare_func(vec![I32, I64, I32, I64], vec![]);
        let buf_push_byte = m.declare_func(vec![I32, I64, I64], vec![]);
        let buf_len = m.declare_func(vec![I32, I64], vec![I64]);
        let buf_to_string = m.declare_func(vec![I32, I64], vec![I32]);
        let vec_new = m.declare_func(vec![], vec![I32]);
        let vec_push = m.declare_func(vec![I32, I64, I32, I64], vec![]);
        let vec_get = m.declare_func(vec![I32, I64, I64, I32], vec![]);
        let vec_set = m.declare_func(vec![I32, I64, I64, I32, I64], vec![]);
        let vec_len = m.declare_func(vec![I32, I64], vec![I64]);
        let vec_to_list = m.declare_func(vec![I32, I64], vec![I32]);
        let str_hash = m.declare_func(vec![I32], vec![I32]);
        let str_cmp = m.declare_func(vec![I32, I32], vec![I32]);
        let map_new = m.declare_func(vec![], vec![I32]);
        let map_rehash = m.declare_func(vec![I32, I32], vec![]);
        let map_set = m.declare_func(vec![I32, I64, I32, I64, I32, I64], vec![]);
        let map_get_or = m.declare_func(vec![I32, I64, I32, I64, I32, I64, I32], vec![]);
        let map_has = m.declare_func(vec![I32, I64, I32, I64], vec![I32]);
        let map_remove = m.declare_func(vec![I32, I64, I32, I64], vec![]);
        let map_keys = m.declare_func(vec![I32, I64], vec![I32]);

        // Export memory and JS runtime helpers
        m.add_export("memory", ExportKind::Memory, 0);
        m.add_export("tky_live_allocations", ExportKind::Func, live_allocations);
        m.add_export("tky_wasm_alloc_raw", ExportKind::Func, alloc_raw);
        m.add_export("tky_wasm_free_raw", ExportKind::Func, free_raw);
        m.add_export("tky_wasm_retain", ExportKind::Func, retain);
        m.add_export("tky_wasm_release", ExportKind::Func, release);
        m.add_export("tky_wasm_is_unique", ExportKind::Func, is_unique);
        m.add_export("tky_wasm_fiber_ctx_new", ExportKind::Func, fiber_ctx_new);
        m.add_export("tky_wasm_fiber_ctx_free", ExportKind::Func, fiber_ctx_free);
        m.add_export("tky_wasm_env_new", ExportKind::Func, env_new);
        m.add_export("tky_wasm_env_clone", ExportKind::Func, env_clone);
        m.add_export("tky_wasm_env_free", ExportKind::Func, env_free);
        m.add_export("tky_wasm_env_apply_layer", ExportKind::Func, env_apply_layer);
        m.add_export("tky_wasm_run_thunk", ExportKind::Func, run_thunk);
        m.add_export("tky_wasm_slab_alloc", ExportKind::Func, slab_alloc);
        m.add_export("tky_wasm_str_new", ExportKind::Func, str_new);
        m.add_export("tky_wasm_box_new", ExportKind::Func, box_new);
        m.add_export("tky_wasm_box_get", ExportKind::Func, box_get);
        m.add_export("tky_wasm_layer_single", ExportKind::Func, layer_single);
        m.add_export("tky_wasm_layer_merge", ExportKind::Func, layer_merge);
        m.add_export("tky_wasm_make_fiber_handle", ExportKind::Func, make_fiber_handle);
        m.add_export("tky_wasm_make_js_closure", ExportKind::Func, make_js_closure);

        Self {
            g_heap_ptr,
            g_free_head,
            g_live_allocs,
            closure_type_idx,
            host_io_println,
            host_clock_now_ms,
            host_clock_sleep_ms,
            host_safepoint_yield,
            host_fiber_fork,
            host_fiber_join,
            host_fiber_zip,
            host_fiber_all,
            host_fiber_handle_drop,
            host_call_js_closure,
            host_assert_fail,
            host_io_print,
            host_io_eprintln,
            host_io_read_line,
            host_io_read_bytes,
            host_fs_read_file,
            host_fs_write_file,
            host_fs_write_buf,
            host_fs_list_dir,
            host_fs_is_dir,
            host_fs_exists,
            host_fs_mkdir_all,
            host_env_args,
            host_env_get_or,
            host_proc_run,
            host_proc_capture,
            host_fiber_race,
            host_clock_timeout,
            host_sync_handle_drop,
            host_deferred_make,
            host_deferred_succeed,
            host_deferred_await,
            host_queue_bounded,
            host_queue_unbounded,
            host_queue_offer,
            host_queue_take,
            host_queue_size,
            host_semaphore_make,
            host_semaphore_acquire,
            host_semaphore_release,
            alloc_raw,
            free_raw,
            memzero,
            memcpy,
            alloc_obj,
            retain,
            release,
            is_unique,
            obj_drop_slow,
            live_allocations,
            safepoint,
            fiber_ctx_new,
            fiber_ctx_free,
            env_new,
            env_clone,
            env_free,
            str_new,
            str_concat,
            int_to_string,
            val_eq,
            box_new,
            box_tag,
            box_len,
            box_get,
            closure_new,
            closure_call,
            layer_single,
            layer_effect,
            layer_scoped,
            layer_merge,
            layer_provide,
            env_apply_layer,
            env_get_cap_op,
            slab_alloc,
            slab_from_list,
            slab_len,
            slab_get,
            ref_new,
            ref_get,
            ref_set,
            ref_inc,
            list_map,
            list_fold,
            scope_acquire_release,
            scope_ensuring,
            scope_on_interrupt,
            schedule_recurs,
            schedule_spaced,
            schedule_exponential,
            schedule_max_retries,
            schedule_retry,
            make_sync_handle,
            semaphore_with_permits,
            run_thunk,
            make_fiber_handle,
            make_js_closure,
            test_assert_eq,
            test_assert_true,
            str_len,
            str_byte_at,
            str_slice,
            str_from_byte,
            str_parse_int,
            str_contains,
            str_starts_with,
            str_ends_with,
            str_trim,
            str_split,
            buf_new,
            buf_reserve,
            buf_push_str,
            buf_push_byte,
            buf_len,
            buf_to_string,
            vec_new,
            vec_push,
            vec_get,
            vec_set,
            vec_len,
            vec_to_list,
            str_hash,
            str_cmp,
            map_new,
            map_rehash,
            map_set,
            map_get_or,
            map_has,
            map_remove,
            map_keys,
        }
    }

    /// Emit all runtime function bodies into the module.
    pub fn emit_all(&self, m: &mut WasmModule) {
        self.emit_alloc_raw(m);
        self.emit_free_raw(m);
        self.emit_memzero(m);
        self.emit_memcpy(m);
        self.emit_alloc_obj(m);
        self.emit_retain(m);
        self.emit_release(m);
        self.emit_is_unique(m);
        self.emit_obj_drop_slow(m);
        self.emit_live_allocations(m);
        self.emit_safepoint(m);
        self.emit_fiber_ctx_new(m);
        self.emit_fiber_ctx_free(m);
        self.emit_env_new(m);
        self.emit_env_clone(m);
        self.emit_env_free(m);
        self.emit_str_new(m);
        self.emit_str_concat(m);
        self.emit_int_to_string(m);
        self.emit_val_eq(m);
        self.emit_box_new(m);
        self.emit_box_tag(m);
        self.emit_box_len(m);
        self.emit_box_get(m);
        self.emit_closure_new(m);
        self.emit_closure_call(m);
        self.emit_layer_single(m);
        self.emit_layer_effect(m);
        self.emit_layer_scoped(m);
        self.emit_layer_merge(m);
        self.emit_layer_provide(m);
        self.emit_env_apply_layer(m);
        self.emit_env_get_cap_op(m);
        self.emit_slab_alloc(m);
        self.emit_slab_from_list(m);
        self.emit_slab_len(m);
        self.emit_slab_get(m);
        self.emit_ref_new(m);
        self.emit_ref_get(m);
        self.emit_ref_set(m);
        self.emit_ref_inc(m);
        self.emit_list_map(m);
        self.emit_list_fold(m);
        self.emit_scope_acquire_release(m);
        self.emit_scope_ensuring(m);
        self.emit_scope_on_interrupt(m);
        self.emit_schedule_recurs(m);
        self.emit_schedule_spaced(m);
        self.emit_schedule_exponential(m);
        self.emit_schedule_max_retries(m);
        self.emit_schedule_retry(m);
        if self.make_sync_handle.is_some() {
            self.emit_make_sync_handle(m);
            self.emit_semaphore_with_permits(m);
        }
        self.emit_run_thunk(m);
        self.emit_make_fiber_handle(m);
        self.emit_make_js_closure(m);
        self.emit_test_assert_eq(m);
        self.emit_test_assert_true(m);
        self.emit_stdlib_all(m);
    }

    // ---- Allocator: alloc_raw(size: i32, align: i32) -> i32 ----
    fn emit_alloc_raw(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        // params: 0=size, 1=align
        let eff_size = b.add_local(ValType::I32);
        let prev = b.add_local(ValType::I32);
        let cur = b.add_local(ValType::I32);
        let steps = b.add_local(ValType::I32);
        let blk_size = b.add_local(ValType::I32);
        let ptr = b.add_local(ValType::I32);
        let end_ptr = b.add_local(ValType::I32);
        let mem_bytes = b.add_local(ValType::I32);
        let pages_needed = b.add_local(ValType::I32);

        // eff_size = max(16, (size + 7) & ~7)
        b.local_get(0);
        b.i32_const(7);
        b.i32_add();
        b.i32_const(-8);
        b.i32_and();
        b.local_tee(eff_size);
        b.i32_const(16);
        b.i32_lt_u();
        b.if_(BlockType::Empty);
        b.i32_const(16);
        b.local_set(eff_size);
        b.end();

        // Free-list scan (bounded to 64 steps for O(1) worst-case)
        b.i32_const(0);
        b.local_set(prev);
        b.global_get(self.g_free_head);
        b.local_set(cur);
        b.i32_const(0);
        b.local_set(steps);

        let scan_done = b.block(BlockType::Empty);
        let scan_loop = b.loop_(BlockType::Empty);
        b.local_get(cur);
        b.i32_eqz();
        b.br_if_to(scan_done);
        b.local_get(steps);
        b.i32_const(64);
        b.i32_ge_u();
        b.br_if_to(scan_done);

        // blk_size = i32.load(cur - 8)
        b.local_get(cur);
        b.i32_const(8);
        b.i32_sub();
        b.i32_load(2, 0);
        b.local_set(blk_size);

        // Check blk_size >= eff_size && blk_size <= eff_size * 2 + 64 && (cur & (align - 1)) == 0
        b.local_get(blk_size);
        b.local_get(eff_size);
        b.i32_ge_u();
        b.if_(BlockType::Empty);
        b.local_get(blk_size);
        b.local_get(eff_size);
        b.i32_const(1);
        b.i32_shl();
        b.i32_const(64);
        b.i32_add();
        b.i32_le_u();
        b.if_(BlockType::Empty);
        b.local_get(cur);
        b.local_get(1);
        b.i32_const(1);
        b.i32_sub();
        b.i32_and();
        b.i32_eqz();
        b.if_(BlockType::Empty);
        // Unlink cur
        b.local_get(prev);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.local_get(cur);
        b.i32_load(2, 0);
        b.global_set(self.g_free_head);
        b.else_();
        b.local_get(prev);
        b.local_get(cur);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.end();
        b.local_get(cur);
        b.return_();
        b.end();
        b.end();
        b.end();

        // Advance
        b.local_get(cur);
        b.local_set(prev);
        b.local_get(cur);
        b.i32_load(2, 0);
        b.local_set(cur);
        b.local_get(steps);
        b.i32_const(1);
        b.i32_add();
        b.local_set(steps);
        b.br_to(scan_loop);
        b.end(); // loop
        b.end(); // block

        // Bump allocate: ptr = ((g_heap_ptr + 8) + (align - 1)) & ~(align - 1)
        b.global_get(self.g_heap_ptr);
        b.i32_const(8);
        b.i32_add();
        b.local_get(1);
        b.i32_const(1);
        b.i32_sub();
        b.i32_add();
        b.i32_const(0);
        b.local_get(1);
        b.i32_sub(); // -align == ~(align - 1) for power-of-2 align!
        b.i32_and();
        b.local_set(ptr);

        b.local_get(ptr);
        b.local_get(eff_size);
        b.i32_add();
        b.local_set(end_ptr);

        // Grow memory if end_ptr > memory.size * 65536
        b.memory_size();
        b.i32_const(16);
        b.i32_shl();
        b.local_set(mem_bytes);

        b.local_get(end_ptr);
        b.local_get(mem_bytes);
        b.i32_gt_u();
        b.if_(BlockType::Empty);
        b.local_get(end_ptr);
        b.local_get(mem_bytes);
        b.i32_sub();
        b.i32_const(65535);
        b.i32_add();
        b.i32_const(16);
        b.i32_shr_u();
        b.local_tee(pages_needed);
        b.memory_grow();
        b.i32_const(-1);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.unreachable();
        b.end();
        b.end();

        b.local_get(end_ptr);
        b.global_set(self.g_heap_ptr);

        // Store block header: [ptr - 8] = eff_size, [ptr - 4] = 0
        b.local_get(ptr);
        b.i32_const(8);
        b.i32_sub();
        b.local_get(eff_size);
        b.i32_store(2, 0);

        b.local_get(ptr);
        b.i32_const(4);
        b.i32_sub();
        b.i32_const(0);
        b.i32_store(2, 0);

        b.local_get(ptr);
        m.define_func_body(self.alloc_raw, b);
    }

    // ---- free_raw(ptr: i32) ----
    fn emit_free_raw(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        b.local_get(0);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.local_get(0);
        b.global_get(self.g_free_head);
        b.i32_store(2, 0);
        b.local_get(0);
        b.global_set(self.g_free_head);
        m.define_func_body(self.free_raw, b);
    }

    // ---- memzero(ptr: i32, len: i32) ----
    fn emit_memzero(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let i = b.add_local(ValType::I32);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(1);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(0);
        b.local_get(i);
        b.i32_add();
        b.i32_const(0);
        b.i32_store8(0);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();
        m.define_func_body(self.memzero, b);
    }

    // ---- memcpy(dst: i32, src: i32, len: i32) ----
    fn emit_memcpy(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(3);
        let i = b.add_local(ValType::I32);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(2);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(0);
        b.local_get(i);
        b.i32_add();
        b.local_get(1);
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.i32_store8(0);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();
        m.define_func_body(self.memcpy, b);
    }

    // ---- alloc_obj(size: i32, align: i32, kind: i32, tag: i32) -> i32 ----
    fn emit_alloc_obj(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let ptr = b.add_local(ValType::I32);

        b.local_get(0);
        b.local_get(1);
        b.call(self.alloc_raw);
        b.local_set(ptr);

        b.local_get(ptr);
        b.local_get(0);
        b.call(self.memzero);

        // rc = 1
        b.local_get(ptr);
        b.i64_const(1);
        b.i64_store(3, 0);
        // kind
        b.local_get(ptr);
        b.local_get(2);
        b.i32_store(2, 8);
        // tag
        b.local_get(ptr);
        b.local_get(3);
        b.i32_store(2, 12);

        // g_live_allocs += 1
        b.global_get(self.g_live_allocs);
        b.i64_const(1);
        b.i64_add();
        b.global_set(self.g_live_allocs);

        b.local_get(ptr);
        m.define_func_body(self.alloc_obj, b);
    }

    // ---- retain(tag: i32, val: i64) ----
    fn emit_retain(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let ptr = b.add_local(ValType::I32);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(ptr);
        b.local_get(ptr);
        b.i64_load(3, 0);
        b.i64_const(1);
        b.i64_add();
        b.i64_store(3, 0);
        b.end();
        b.end();
        m.define_func_body(self.retain, b);
    }

    // ---- release(tag: i32, val: i64) ----
    fn emit_release(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let ptr = b.add_local(ValType::I32);
        let new_rc = b.add_local(ValType::I64);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(ptr);
        b.i64_load(3, 0);
        b.i64_const(1);
        b.i64_sub();
        b.local_set(new_rc);
        b.local_get(ptr);
        b.local_get(new_rc);
        b.i64_store(3, 0);
        b.local_get(new_rc);
        b.i64_eqz();
        b.if_(BlockType::Empty);
        b.local_get(ptr);
        b.call(self.obj_drop_slow);
        b.end();
        b.end();
        b.end();
        m.define_func_body(self.release, b);
    }

    // ---- is_unique(tag: i32, val: i64) -> i32 ----
    fn emit_is_unique(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let ptr = b.add_local(ValType::I32);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(ptr);
        b.i64_load(3, 0);
        b.i64_const(1);
        b.i64_eq();
        b.return_();
        b.end();
        b.end();
        b.i32_const(0);
        m.define_func_body(self.is_unique, b);
    }

    // ---- obj_drop_slow(ptr: i32) ----
    fn emit_obj_drop_slow(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let kind = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let elem_ptr = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_load(2, 8);
        b.local_set(kind);

        // Box kinds: RECORD(2), ADT(3), TUPLE(4), LIST(5), ERROR(8)
        b.local_get(kind);
        b.i32_const(TKY_OBJ_RECORD);
        b.i32_eq();
        b.local_get(kind);
        b.i32_const(TKY_OBJ_ADT);
        b.i32_eq();
        b.i32_or();
        b.local_get(kind);
        b.i32_const(TKY_OBJ_TUPLE);
        b.i32_eq();
        b.i32_or();
        b.local_get(kind);
        b.i32_const(TKY_OBJ_LIST);
        b.i32_eq();
        b.i32_or();
        b.local_get(kind);
        b.i32_const(TKY_OBJ_ERROR);
        b.i32_eq();
        b.i32_or();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.i32_load(2, 16);
        b.local_set(len);
        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(len);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(0);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(elem_ptr);
        b.i32_load(2, 0);
        b.local_get(elem_ptr);
        b.i64_load(3, 8);
        b.call(self.release);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();
        b.end();

        // Closure(6): ncaptures at offset 20, captures[] at offset 24
        b.local_get(kind);
        b.i32_const(TKY_OBJ_CLOSURE);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.i32_load(2, 20);
        b.local_set(len);
        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(len);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(0);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(elem_ptr);
        b.i32_load(2, 0);
        b.local_get(elem_ptr);
        b.i64_load(3, 8);
        b.call(self.release);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();
        b.end();

        // Layer(10): count at offset 16, entries[] at offset 24 (each 72B: cap_slot@0, vtable@8, build_fn@24, release_fn@40, make_fn@56)
        b.local_get(kind);
        b.i32_const(TKY_OBJ_LAYER);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.i32_load(2, 16);
        b.local_set(len);
        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(len);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(0);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(TKY_LAYER_ENTRY_SIZE);
        b.i32_mul();
        b.i32_add();
        b.local_set(elem_ptr);
        for off in [8u32, 24, 40, 56] {
            b.local_get(elem_ptr);
            b.i32_load(2, off);
            b.local_get(elem_ptr);
            b.i64_load(3, off + 8);
            b.call(self.release);
        }
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();
        b.end();

        // Fiber(9): js_fiber_id at offset 16
        b.local_get(kind);
        b.i32_const(TKY_OBJ_FIBER);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.i32_load(2, 16);
        b.call(self.host_fiber_handle_drop);
        b.end();

        // Deferred(15) / Queue(16) / Semaphore(17): handle_id at offset 16
        if let Some(host_sync_drop) = self.host_sync_handle_drop {
            b.local_get(kind);
            b.i32_const(TKY_OBJ_DEFERRED);
            b.i32_eq();
            b.local_get(kind);
            b.i32_const(TKY_OBJ_QUEUE);
            b.i32_eq();
            b.i32_or();
            b.local_get(kind);
            b.i32_const(TKY_OBJ_SEMAPHORE);
            b.i32_eq();
            b.i32_or();
            b.if_(BlockType::Empty);
            b.local_get(kind);
            b.local_get(0);
            b.i32_load(2, 16);
            b.call(host_sync_drop);
            b.end();
        }

        // Buf(12): data_ptr at offset 24
        b.local_get(kind);
        b.i32_const(TKY_OBJ_BUF);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.i32_load(2, 24);
        b.local_tee(elem_ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(elem_ptr);
        b.call(self.free_raw);
        b.end();
        b.end();

        // Vec(13): len at offset 16, data_ptr at offset 24 (each 16B TkyVal)
        b.local_get(kind);
        b.i32_const(TKY_OBJ_VEC);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.i32_load(2, 16);
        b.local_set(len);
        b.local_get(0);
        b.i32_load(2, 24);
        b.local_set(elem_ptr);
        b.local_get(elem_ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.local_set(i);
        let vd = b.block(BlockType::Empty);
        let vl = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(len);
        b.i32_ge_u();
        b.br_if_to(vd);
        b.local_get(elem_ptr);
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.i32_load(2, 0);
        b.local_get(elem_ptr);
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.i64_load(3, 8);
        b.call(self.release);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(vl);
        b.end();
        b.end();
        b.local_get(elem_ptr);
        b.call(self.free_raw);
        b.end();
        b.end();

        // Map(14): cap at offset 24, slots_ptr at offset 28 (each 40B)
        b.local_get(kind);
        b.i32_const(TKY_OBJ_MAP);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.i32_load(2, 24);
        b.local_set(len);
        b.local_get(0);
        b.i32_load(2, 28);
        b.local_set(elem_ptr);
        b.local_get(elem_ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.local_set(i);
        let md = b.block(BlockType::Empty);
        let ml = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(len);
        b.i32_ge_u();
        b.br_if_to(md);
        b.local_get(elem_ptr);
        b.local_get(i);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.i32_load(2, 0);
        b.i32_const(1);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(elem_ptr);
        b.local_get(i);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.i32_load(2, 8);
        b.local_get(elem_ptr);
        b.local_get(i);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.i64_load(3, 16);
        b.call(self.release);
        b.local_get(elem_ptr);
        b.local_get(i);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.i32_load(2, 24);
        b.local_get(elem_ptr);
        b.local_get(i);
        b.i32_const(40);
        b.i32_mul();
        b.i32_add();
        b.i64_load(3, 32);
        b.call(self.release);
        b.end();
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(ml);
        b.end();
        b.end();
        b.local_get(elem_ptr);
        b.call(self.free_raw);
        b.end();
        b.end();

        // Free memory & decrement g_live_allocs
        b.local_get(0);
        b.call(self.free_raw);
        b.global_get(self.g_live_allocs);
        b.i64_const(1);
        b.i64_sub();
        b.global_set(self.g_live_allocs);

        m.define_func_body(self.obj_drop_slow, b);
    }

    // ---- live_allocations() -> i64 ----
    fn emit_live_allocations(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(0);
        b.global_get(self.g_live_allocs);
        m.define_func_body(self.live_allocations, b);
    }

    // ---- safepoint(ctx: i32) -> i32 ----
    fn emit_safepoint(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let red = b.add_local(ValType::I32);

        // if ctx->cancelled != 0 -> return TKY_DONE_CANCELLED
        b.local_get(0);
        b.i32_load(2, 4);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(TKY_DONE_CANCELLED);
        b.return_();
        b.end();

        // reductions = ctx->reductions - 1
        b.local_get(0);
        b.i32_load(2, 0);
        b.i32_const(1);
        b.i32_sub();
        b.local_tee(red);
        b.local_get(0);
        b.local_get(red);
        b.i32_store(2, 0);

        b.i32_const(0);
        b.i32_le_s();
        b.if_(BlockType::Empty);
        // reset reductions = TKY_REDUCTION_BUDGET
        b.local_get(0);
        b.i32_const(TKY_REDUCTION_BUDGET);
        b.i32_store(2, 0);
        // suspend via JSPI to event loop!
        b.local_get(0);
        b.call(self.host_safepoint_yield);
        // re-check cancelled after resume
        b.local_get(0);
        b.i32_load(2, 4);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(TKY_DONE_CANCELLED);
        b.return_();
        b.end();
        b.end();

        b.i32_const(TKY_DONE_OK);
        m.define_func_body(self.safepoint, b);
    }

    // ---- fiber_ctx_new() -> i32 ----
    fn emit_fiber_ctx_new(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(0);
        let ctx = b.add_local(ValType::I32);
        let stack = b.add_local(ValType::I32);

        b.i32_const(32);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(ctx);
        b.local_get(ctx);
        b.i32_const(32);
        b.call(self.memzero);

        b.i32_const(TKY_FIBER_STACK_SIZE);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(stack);

        // reductions = TKY_REDUCTION_BUDGET
        b.local_get(ctx);
        b.i32_const(TKY_REDUCTION_BUDGET);
        b.i32_store(2, 0);
        // cancelled = 0
        b.local_get(ctx);
        b.i32_const(0);
        b.i32_store(2, 4);
        // worker_id = 1
        b.local_get(ctx);
        b.i32_const(1);
        b.i32_store(2, 8);
        // sp = stack
        b.local_get(ctx);
        b.local_get(stack);
        b.i32_store(2, 16);
        // stack_base = stack
        b.local_get(ctx);
        b.local_get(stack);
        b.i32_store(2, 20);
        // stack_size = TKY_FIBER_STACK_SIZE
        b.local_get(ctx);
        b.i32_const(TKY_FIBER_STACK_SIZE);
        b.i32_store(2, 24);

        b.local_get(ctx);
        m.define_func_body(self.fiber_ctx_new, b);
    }

    // ---- fiber_ctx_free(ctx: i32) ----
    fn emit_fiber_ctx_free(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        b.local_get(0);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();
        b.local_get(0);
        b.i32_load(2, 20); // stack_base
        b.call(self.free_raw);
        b.local_get(0);
        b.call(self.free_raw);
        m.define_func_body(self.fiber_ctx_free, b);
    }

    // ---- env_new() -> i32 ----
    fn emit_env_new(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(0);
        let env = b.add_local(ValType::I32);
        b.i32_const(TKY_ENV_SIZE);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(env);
        b.local_get(env);
        b.i32_const(TKY_ENV_SIZE);
        b.call(self.memzero);
        b.local_get(env);
        m.define_func_body(self.env_new, b);
    }

    // ---- env_clone(src: i32) -> i32 ----
    fn emit_env_clone(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let dst = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let slot_ptr = b.add_local(ValType::I32);

        b.call(self.env_new);
        b.local_set(dst);

        b.local_get(0);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(dst);
        b.local_get(0);
        b.i32_const(TKY_ENV_SIZE);
        b.call(self.memcpy);

        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.i32_const(TKY_MAX_CAPS);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(dst);
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(slot_ptr);
        b.i32_load(2, 0);
        b.local_get(slot_ptr);
        b.i64_load(3, 8);
        b.call(self.retain);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();
        b.end();

        b.local_get(dst);
        m.define_func_body(self.env_clone, b);
    }

    // ---- env_free(env: i32) ----
    fn emit_env_free(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let i = b.add_local(ValType::I32);
        let slot_ptr = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.return_();
        b.end();

        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.i32_const(TKY_MAX_CAPS);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(0);
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(slot_ptr);
        b.i32_load(2, 0);
        b.local_get(slot_ptr);
        b.i64_load(3, 8);
        b.call(self.release);
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(0);
        b.call(self.free_raw);
        m.define_func_body(self.env_free, b);
    }

    // ---- str_new(src_ptr: i32, len: i32) -> i32 ----
    fn emit_str_new(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let obj = b.add_local(ValType::I32);
        b.i32_const(21);
        b.local_get(1);
        b.i32_add();
        b.i32_const(8);
        b.i32_const(TKY_OBJ_STRING);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);

        b.local_get(obj);
        b.local_get(1);
        b.i32_store(2, 16);

        b.local_get(1);
        b.i32_const(0);
        b.i32_gt_u();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(obj);
        b.i32_const(20);
        b.i32_add();
        b.local_get(0);
        b.local_get(1);
        b.call(self.memcpy);
        b.end();
        b.end();

        b.local_get(obj);
        m.define_func_body(self.str_new, b);
    }

    // ---- str_concat(a_tag, a_val, b_tag, b_val) -> i32 ----
    fn emit_str_concat(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let pa = b.add_local(ValType::I32);
        let pb = b.add_local(ValType::I32);
        let la = b.add_local(ValType::I32);
        let lb = b.add_local(ValType::I32);
        let out = b.add_local(ValType::I32);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(pa);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(pa);
        b.i32_load(2, 16);
        b.local_set(la);
        b.end();
        b.end();

        b.local_get(2);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(3);
        b.i32_wrap_i64();
        b.local_tee(pb);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(pb);
        b.i32_load(2, 16);
        b.local_set(lb);
        b.end();
        b.end();

        b.i32_const(21);
        b.local_get(la);
        b.i32_add();
        b.local_get(lb);
        b.i32_add();
        b.i32_const(8);
        b.i32_const(TKY_OBJ_STRING);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(out);

        b.local_get(out);
        b.local_get(la);
        b.local_get(lb);
        b.i32_add();
        b.i32_store(2, 16);

        b.local_get(la);
        b.i32_const(0);
        b.i32_gt_u();
        b.if_(BlockType::Empty);
        b.local_get(out);
        b.i32_const(20);
        b.i32_add();
        b.local_get(pa);
        b.i32_const(20);
        b.i32_add();
        b.local_get(la);
        b.call(self.memcpy);
        b.end();

        b.local_get(lb);
        b.i32_const(0);
        b.i32_gt_u();
        b.if_(BlockType::Empty);
        b.local_get(out);
        b.i32_const(20);
        b.i32_add();
        b.local_get(la);
        b.i32_add();
        b.local_get(pb);
        b.i32_const(20);
        b.i32_add();
        b.local_get(lb);
        b.call(self.memcpy);
        b.end();

        b.local_get(out);
        m.define_func_body(self.str_concat, b);
    }

    // ---- int_to_string(x: i64) -> i32 ----
    fn emit_int_to_string(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let buf = b.add_local(ValType::I32);
        let pos = b.add_local(ValType::I32);
        let is_neg = b.add_local(ValType::I32);
        let uval = b.add_local(ValType::I64);
        let digit = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I32);
        let out = b.add_local(ValType::I32);

        b.i32_const(32);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(buf);
        b.i32_const(32);
        b.local_set(pos);

        // Handle 0 specially
        b.local_get(0);
        b.i64_eqz();
        b.if_(BlockType::Empty);
        b.local_get(buf);
        b.i32_const(31);
        b.i32_add();
        b.i32_const(b'0' as i32);
        b.i32_store8(0);
        b.i32_const(31);
        b.local_set(pos);
        b.else_();
        b.local_get(0);
        b.i64_const(0);
        b.i64_lt_s();
        b.if_(BlockType::Empty);
        b.i32_const(1);
        b.local_set(is_neg);
        b.i64_const(0);
        b.local_get(0);
        b.i64_sub();
        b.local_set(uval);
        b.else_();
        b.local_get(0);
        b.local_set(uval);
        b.end();

        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(uval);
        b.i64_eqz();
        b.br_if_to(done);
        b.local_get(uval);
        b.i64_const(10);
        b.i64_rem_u();
        b.i32_wrap_i64();
        b.i32_const(b'0' as i32);
        b.i32_add();
        b.local_set(digit);

        b.local_get(pos);
        b.i32_const(1);
        b.i32_sub();
        b.local_set(pos);
        b.local_get(buf);
        b.local_get(pos);
        b.i32_add();
        b.local_get(digit);
        b.i32_store8(0);

        b.local_get(uval);
        b.i64_const(10);
        b.i64_div_u();
        b.local_set(uval);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(is_neg);
        b.if_(BlockType::Empty);
        b.local_get(pos);
        b.i32_const(1);
        b.i32_sub();
        b.local_set(pos);
        b.local_get(buf);
        b.local_get(pos);
        b.i32_add();
        b.i32_const(b'-' as i32);
        b.i32_store8(0);
        b.end();
        b.end();

        b.i32_const(32);
        b.local_get(pos);
        b.i32_sub();
        b.local_set(len);

        b.local_get(buf);
        b.local_get(pos);
        b.i32_add();
        b.local_get(len);
        b.call(self.str_new);
        b.local_set(out);

        b.local_get(buf);
        b.call(self.free_raw);

        b.local_get(out);
        m.define_func_body(self.int_to_string, b);
    }

    // ---- val_eq(a_tag, a_val, b_tag, b_val) -> i32 ----
    fn emit_val_eq(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let pa = b.add_local(ValType::I32);
        let pb = b.add_local(ValType::I32);
        let kind = b.add_local(ValType::I32);
        let len = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let fa = b.add_local(ValType::I32);
        let fb = b.add_local(ValType::I32);

        // Different tags -> false
        b.local_get(0);
        b.local_get(2);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();

        // UNIT -> true
        b.local_get(0);
        b.i32_const(TKY_TAG_UNIT);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.i32_const(1);
        b.return_();
        b.end();

        // INT or BOOL -> a_val == b_val
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.local_get(3);
        b.i64_eq();
        b.return_();
        b.end();

        // OBJ: pointer equality
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_set(pa);
        b.local_get(3);
        b.i32_wrap_i64();
        b.local_set(pb);

        b.local_get(pa);
        b.local_get(pb);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.i32_const(1);
        b.return_();
        b.end();

        b.local_get(pa);
        b.i32_eqz();
        b.local_get(pb);
        b.i32_eqz();
        b.i32_or();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();

        // Compare kind and tag
        b.local_get(pa);
        b.i32_load(2, 8);
        b.local_tee(kind);
        b.local_get(pb);
        b.i32_load(2, 8);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();

        b.local_get(pa);
        b.i32_load(2, 12);
        b.local_get(pb);
        b.i32_load(2, 12);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();

        // String comparison
        b.local_get(kind);
        b.i32_const(TKY_OBJ_STRING);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(pa);
        b.i32_load(2, 16);
        b.local_tee(len);
        b.local_get(pb);
        b.i32_load(2, 16);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();
        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(len);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(pa);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.local_get(pb);
        b.i32_const(20);
        b.i32_add();
        b.local_get(i);
        b.i32_add();
        b.i32_load8_u(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();
        b.i32_const(1);
        b.return_();
        b.end();

        // Structural Box comparison
        b.local_get(kind);
        b.i32_const(TKY_OBJ_RECORD);
        b.i32_eq();
        b.local_get(kind);
        b.i32_const(TKY_OBJ_ADT);
        b.i32_eq();
        b.i32_or();
        b.local_get(kind);
        b.i32_const(TKY_OBJ_TUPLE);
        b.i32_eq();
        b.i32_or();
        b.local_get(kind);
        b.i32_const(TKY_OBJ_LIST);
        b.i32_eq();
        b.i32_or();
        b.local_get(kind);
        b.i32_const(TKY_OBJ_ERROR);
        b.i32_eq();
        b.i32_or();
        b.if_(BlockType::Empty);
        b.local_get(pa);
        b.i32_load(2, 16);
        b.local_tee(len);
        b.local_get(pb);
        b.i32_load(2, 16);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();
        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(len);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(pa);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(fa);
        b.local_get(pb);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(fb);
        b.local_get(fa);
        b.i32_load(2, 0);
        b.local_get(fa);
        b.i64_load(3, 8);
        b.local_get(fb);
        b.i32_load(2, 0);
        b.local_get(fb);
        b.i64_load(3, 8);
        b.call(self.val_eq);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.return_();
        b.end();
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();
        b.i32_const(1);
        b.return_();
        b.end();

        b.i32_const(0);
        m.define_func_body(self.val_eq, b);
    }

    // ---- box_new(kind: i32, tag: i32, nfields: i32, fields_ptr: i32) -> i32 ----
    fn emit_box_new(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let obj = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let src = b.add_local(ValType::I32);
        let dst = b.add_local(ValType::I32);

        b.i32_const(24);
        b.local_get(2);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.i32_const(8);
        b.local_get(0);
        b.local_get(1);
        b.call(self.alloc_obj);
        b.local_set(obj);

        b.local_get(obj);
        b.local_get(2);
        b.i32_store(2, 16);

        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(2);
        b.i32_ge_u();
        b.br_if_to(done);

        b.local_get(3);
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(src);

        b.local_get(obj);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(dst);

        b.local_get(dst);
        b.local_get(src);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(dst);
        b.local_get(src);
        b.i64_load(3, 8);
        b.i64_store(3, 8);

        // Retain field
        b.local_get(dst);
        b.i32_load(2, 0);
        b.local_get(dst);
        b.i64_load(3, 8);
        b.call(self.retain);

        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(obj);
        m.define_func_body(self.box_new, b);
    }

    // ---- box_tag(tag: i32, val: i64) -> i32 ----
    fn emit_box_tag(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let ptr = b.add_local(ValType::I32);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(ptr);
        b.i32_load(2, 12);
        b.return_();
        b.end();
        b.end();
        b.i32_const(0);
        m.define_func_body(self.box_tag, b);
    }

    // ---- box_len(tag: i32, val: i64) -> i32 ----
    fn emit_box_len(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let ptr = b.add_local(ValType::I32);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(ptr);
        b.i32_load(2, 16);
        b.return_();
        b.end();
        b.end();
        b.i32_const(0);
        m.define_func_body(self.box_len, b);
    }

    // ---- box_get(tag: i32, val: i64, idx: i32, out_ptr: i32) ----
    fn emit_box_get(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let ptr = b.add_local(ValType::I32);
        let fp = b.add_local(ValType::I32);
        let ft = b.add_local(ValType::I32);
        let fv = b.add_local(ValType::I64);

        // default unit
        b.local_get(3);
        b.i32_const(0);
        b.i32_store(2, 0);
        b.local_get(3);
        b.i64_const(0);
        b.i64_store(3, 8);

        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(2);
        b.local_get(ptr);
        b.i32_load(2, 16);
        b.i32_lt_u();
        b.if_(BlockType::Empty);
        b.local_get(ptr);
        b.i32_const(24);
        b.i32_add();
        b.local_get(2);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(fp);

        b.local_get(fp);
        b.i32_load(2, 0);
        b.local_set(ft);
        b.local_get(fp);
        b.i64_load(3, 8);
        b.local_set(fv);

        b.local_get(ft);
        b.local_get(fv);
        b.call(self.retain);

        b.local_get(3);
        b.local_get(ft);
        b.i32_store(2, 0);
        b.local_get(3);
        b.local_get(fv);
        b.i64_store(3, 8);
        b.end();
        b.end();
        b.end();
        m.define_func_body(self.box_get, b);
    }

    // ---- closure_new(table_idx: i32, ncaptures: i32, captures_ptr: i32) -> i32 ----
    fn emit_closure_new(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(3);
        let obj = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let src = b.add_local(ValType::I32);
        let dst = b.add_local(ValType::I32);

        b.i32_const(24);
        b.local_get(1);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.i32_const(8);
        b.i32_const(TKY_OBJ_CLOSURE);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);

        b.local_get(obj);
        b.local_get(0);
        b.i32_store(2, 16);
        b.local_get(obj);
        b.local_get(1);
        b.i32_store(2, 20);

        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(1);
        b.i32_ge_u();
        b.br_if_to(done);

        b.local_get(2);
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(src);

        b.local_get(obj);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(dst);

        b.local_get(dst);
        b.local_get(src);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(dst);
        b.local_get(src);
        b.i64_load(3, 8);
        b.i64_store(3, 8);

        b.local_get(dst);
        b.i32_load(2, 0);
        b.local_get(dst);
        b.i64_load(3, 8);
        b.call(self.retain);

        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(obj);
        m.define_func_body(self.closure_new, b);
    }

    // ---- closure_call(ctx, env, cl_tag, cl_val, argc, argv_ptr, out_ptr) -> i32 ----
    fn emit_closure_call(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(7);
        let ptr = b.add_local(ValType::I32);
        let tidx = b.add_local(ValType::I32);

        b.local_get(3);
        b.i32_wrap_i64();
        b.local_set(ptr);
        b.local_get(ptr);
        b.i32_load(2, 16);
        b.local_set(tidx);

        // If high bit set -> JS-provided host closure (js_cb_id = tidx & 0x7FFF_FFFF)
        b.local_get(tidx);
        b.i32_const(0);
        b.i32_lt_s();
        b.if_(BlockType::Empty);
        b.local_get(0); // ctx
        b.local_get(1); // env
        b.local_get(tidx);
        b.i32_const(0x7FFF_FFFF);
        b.i32_and(); // js_cb_id
        b.local_get(4); // argc
        b.local_get(5); // argv_ptr
        b.local_get(6); // out_ptr
        b.call(self.host_call_js_closure);
        b.return_();
        b.end();

        // Standard Wasm closure: call_indirect(ctx, env, captures_ptr, argc, argv_ptr, out_ptr)
        b.local_get(0); // ctx
        b.local_get(1); // env
        b.local_get(ptr);
        b.i32_const(24);
        b.i32_add(); // captures_ptr
        b.local_get(4); // argc
        b.local_get(5); // argv_ptr
        b.local_get(6); // out_ptr
        b.local_get(tidx);
        b.call_indirect(self.closure_type_idx);
        m.define_func_body(self.closure_call, b);
    }

    // ---- layer_single(cap_slot: i32, vt_tag: i32, vt_val: i64) -> i32 ----
    fn emit_layer_single(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(3);
        let obj = b.add_local(ValType::I32);
        b.i32_const(24 + TKY_LAYER_ENTRY_SIZE);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_LAYER);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);

        b.local_get(obj);
        b.i32_const(1);
        b.i32_store(2, 16); // count = 1

        b.local_get(obj);
        b.local_get(0);
        b.i32_store(2, 24); // entries[0].cap_slot
        b.local_get(obj);
        b.local_get(1);
        b.i32_store(2, 32); // entries[0].vtable.tag
        b.local_get(obj);
        b.local_get(2);
        b.i64_store(3, 40); // entries[0].vtable.val

        b.local_get(1);
        b.local_get(2);
        b.call(self.retain);

        b.local_get(obj);
        m.define_func_body(self.layer_single, b);
    }

    // ---- layer_effect(cap_slot: i32, bf_tag: i32, bf_val: i64) -> i32 ----
    fn emit_layer_effect(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(3);
        let obj = b.add_local(ValType::I32);
        b.i32_const(24 + TKY_LAYER_ENTRY_SIZE);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_LAYER);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);

        b.local_get(obj);
        b.i32_const(1);
        b.i32_store(2, 16);
        b.local_get(obj);
        b.local_get(0);
        b.i32_store(2, 24); // cap_slot
        b.local_get(obj);
        b.local_get(1);
        b.i32_store(2, 48); // build_fn.tag (24 + 24)
        b.local_get(obj);
        b.local_get(2);
        b.i64_store(3, 56); // build_fn.val (24 + 32)
        b.local_get(1);
        b.local_get(2);
        b.call(self.retain);

        b.local_get(obj);
        m.define_func_body(self.layer_effect, b);
    }

    // ---- layer_scoped(cap_slot, acq_tag, acq_val, rel_tag, rel_val, mk_tag, mk_val) -> i32 ----
    fn emit_layer_scoped(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(7);
        let obj = b.add_local(ValType::I32);
        b.i32_const(24 + TKY_LAYER_ENTRY_SIZE);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_LAYER);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);

        b.local_get(obj);
        b.i32_const(1);
        b.i32_store(2, 16);
        b.local_get(obj);
        b.local_get(0);
        b.i32_store(2, 24); // cap_slot
        // build_fn = acquire_fn @ 24+24=48
        b.local_get(obj);
        b.local_get(1);
        b.i32_store(2, 48);
        b.local_get(obj);
        b.local_get(2);
        b.i64_store(3, 56);
        b.local_get(1);
        b.local_get(2);
        b.call(self.retain);
        // release_fn @ 24+40=64
        b.local_get(obj);
        b.local_get(3);
        b.i32_store(2, 64);
        b.local_get(obj);
        b.local_get(4);
        b.i64_store(3, 72);
        b.local_get(3);
        b.local_get(4);
        b.call(self.retain);
        // make_fn @ 24+56=80
        b.local_get(obj);
        b.local_get(5);
        b.i32_store(2, 80);
        b.local_get(obj);
        b.local_get(6);
        b.i64_store(3, 88);
        b.local_get(5);
        b.local_get(6);
        b.call(self.retain);

        b.local_get(obj);
        m.define_func_body(self.layer_scoped, b);
    }

    // ---- layer_merge(a_tag, a_val, b_tag, b_val) -> i32 ----
    fn emit_layer_merge(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let la = b.add_local(ValType::I32);
        let lb = b.add_local(ValType::I32);
        let ca = b.add_local(ValType::I32);
        let cb = b.add_local(ValType::I32);
        let out = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let src = b.add_local(ValType::I32);
        let dst = b.add_local(ValType::I32);

        b.local_get(1);
        b.i32_wrap_i64();
        b.local_set(la);
        b.local_get(3);
        b.i32_wrap_i64();
        b.local_set(lb);

        b.local_get(la);
        b.i32_load(2, 16);
        b.local_set(ca);
        b.local_get(lb);
        b.i32_load(2, 16);
        b.local_set(cb);

        b.i32_const(24);
        b.local_get(ca);
        b.local_get(cb);
        b.i32_add();
        b.i32_const(TKY_LAYER_ENTRY_SIZE);
        b.i32_mul();
        b.i32_add();
        b.i32_const(8);
        b.i32_const(TKY_OBJ_LAYER);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(out);

        b.local_get(out);
        b.local_get(ca);
        b.local_get(cb);
        b.i32_add();
        b.i32_store(2, 16);

        // Copy entries from la
        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(ca);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(la);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(TKY_LAYER_ENTRY_SIZE);
        b.i32_mul();
        b.i32_add();
        b.local_set(src);
        b.local_get(out);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(TKY_LAYER_ENTRY_SIZE);
        b.i32_mul();
        b.i32_add();
        b.local_set(dst);
        b.local_get(dst);
        b.local_get(src);
        b.i32_const(TKY_LAYER_ENTRY_SIZE);
        b.call(self.memcpy);
        for off in [8u32, 24, 40, 56] {
            b.local_get(dst);
            b.i32_load(2, off);
            b.local_get(dst);
            b.i64_load(3, off + 8);
            b.call(self.retain);
        }
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        // Copy entries from lb
        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(cb);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(lb);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(TKY_LAYER_ENTRY_SIZE);
        b.i32_mul();
        b.i32_add();
        b.local_set(src);
        b.local_get(out);
        b.i32_const(24);
        b.i32_add();
        b.local_get(ca);
        b.local_get(i);
        b.i32_add();
        b.i32_const(TKY_LAYER_ENTRY_SIZE);
        b.i32_mul();
        b.i32_add();
        b.local_set(dst);
        b.local_get(dst);
        b.local_get(src);
        b.i32_const(TKY_LAYER_ENTRY_SIZE);
        b.call(self.memcpy);
        for off in [8u32, 24, 40, 56] {
            b.local_get(dst);
            b.i32_load(2, off);
            b.local_get(dst);
            b.i64_load(3, off + 8);
            b.call(self.retain);
        }
        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(out);
        m.define_func_body(self.layer_merge, b);
    }

    // ---- layer_provide(ctx, env, layer_tag, layer_val, body_tag, body_val, out) -> status ----
    fn emit_layer_provide(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(7);
        let lptr = b.add_local(ValType::I32);
        let n = b.add_local(ValType::I32);
        let cur_env = b.add_local(ValType::I32);
        let scratch = b.add_local(ValType::I32);
        let step_out = b.add_local(ValType::I32);
        let body_out = b.add_local(ValType::I32);
        let rel_out = b.add_local(ValType::I32);
        let arr = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let acquired = b.add_local(ValType::I32);
        let st = b.add_local(ValType::I32);
        let entry = b.add_local(ValType::I32);
        let rec = b.add_local(ValType::I32);
        let slot = b.add_local(ValType::I32);
        let env_slot = b.add_local(ValType::I32);
        let prev_cancel = b.add_local(ValType::I32);

        b.local_get(3);
        b.i32_wrap_i64();
        b.local_set(lptr);

        b.local_get(lptr);
        b.i32_load(2, 16);
        b.local_set(n);

        // cur_env = copy of env
        b.i32_const(TKY_ENV_SIZE);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(cur_env);
        b.local_get(cur_env);
        b.local_get(1);
        b.i32_const(TKY_ENV_SIZE);
        b.call(self.memcpy);

        // scratch = 64 + n * 64
        b.i32_const(64);
        b.local_get(n);
        b.i32_const(64);
        b.i32_mul();
        b.i32_add();
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(scratch);
        b.local_get(scratch);
        b.i32_const(64);
        b.local_get(n);
        b.i32_const(64);
        b.i32_mul();
        b.i32_add();
        b.call(self.memzero);

        b.local_get(scratch);
        b.i32_const(16);
        b.i32_add();
        b.local_set(step_out);
        b.local_get(scratch);
        b.i32_const(32);
        b.i32_add();
        b.local_set(body_out);
        b.local_get(scratch);
        b.i32_const(48);
        b.i32_add();
        b.local_set(rel_out);
        b.local_get(scratch);
        b.i32_const(64);
        b.i32_add();
        b.local_set(arr);

        b.i32_const(TKY_DONE_OK);
        b.local_set(st);
        b.i32_const(0);
        b.local_set(acquired);
        b.i32_const(0);
        b.local_set(i);

        let acq_done = b.block(BlockType::Empty);
        let acq_lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(n);
        b.i32_ge_u();
        b.br_if_to(acq_done);

        b.local_get(lptr);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(TKY_LAYER_ENTRY_SIZE);
        b.i32_mul();
        b.i32_add();
        b.local_set(entry);

        b.local_get(arr);
        b.local_get(i);
        b.i32_const(64);
        b.i32_mul();
        b.i32_add();
        b.local_set(rec);

        b.local_get(entry);
        b.i32_load(2, 0);
        b.local_tee(slot);
        b.i32_const(TKY_MAX_CAPS);
        b.i32_lt_u();
        b.if_(BlockType::Empty);
        b.local_get(cur_env);
        b.local_get(slot);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(env_slot);
        b.local_get(rec);
        b.local_get(env_slot);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(rec);
        b.local_get(env_slot);
        b.i64_load(3, 8);
        b.i64_store(3, 8);
        b.end();

        // Check build_fn.tag @ 24
        b.local_get(entry);
        b.i32_load(2, 24);
        b.i32_const(TKY_TAG_UNIT);
        b.i32_eq();
        b.if_(BlockType::Empty);
        // Pure layer: built_vt = retain(vtable)
        b.local_get(rec);
        b.local_get(entry);
        b.i32_load(2, 8);
        b.i32_store(2, 16);
        b.local_get(rec);
        b.local_get(entry);
        b.i64_load(3, 16);
        b.i64_store(3, 24);
        b.local_get(entry);
        b.i32_load(2, 8);
        b.local_get(entry);
        b.i64_load(3, 16);
        b.call(self.retain);
        b.else_();
        // Check make_fn.tag @ 56
        b.local_get(entry);
        b.i32_load(2, 56);
        b.i32_const(TKY_TAG_UNIT);
        b.i32_eq();
        b.if_(BlockType::Empty);
        // Effect layer: built_vt = build_fn(())
        b.local_get(0);
        b.local_get(cur_env);
        b.local_get(entry);
        b.i32_load(2, 24);
        b.local_get(entry);
        b.i64_load(3, 32);
        b.i32_const(1);
        b.local_get(scratch); // unit_arg
        b.local_get(step_out);
        b.call(self.closure_call);
        b.local_tee(st);
        b.i32_const(TKY_DONE_OK);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(body_out);
        b.local_get(step_out);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(body_out);
        b.local_get(step_out);
        b.i64_load(3, 8);
        b.i64_store(3, 8);
        b.br_to(acq_done);
        b.end();
        b.local_get(rec);
        b.local_get(step_out);
        b.i32_load(2, 0);
        b.i32_store(2, 16);
        b.local_get(rec);
        b.local_get(step_out);
        b.i64_load(3, 8);
        b.i64_store(3, 24);
        b.else_();
        // Scoped layer: 1) res = acquire_fn(())
        b.local_get(0);
        b.local_get(cur_env);
        b.local_get(entry);
        b.i32_load(2, 24);
        b.local_get(entry);
        b.i64_load(3, 32);
        b.i32_const(1);
        b.local_get(scratch);
        b.local_get(step_out);
        b.call(self.closure_call);
        b.local_tee(st);
        b.i32_const(TKY_DONE_OK);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(body_out);
        b.local_get(step_out);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(body_out);
        b.local_get(step_out);
        b.i64_load(3, 8);
        b.i64_store(3, 8);
        b.br_to(acq_done);
        b.end();
        // Store res in rec[32..48]
        b.local_get(rec);
        b.local_get(step_out);
        b.i32_load(2, 0);
        b.i32_store(2, 32);
        b.local_get(rec);
        b.local_get(step_out);
        b.i64_load(3, 8);
        b.i64_store(3, 40);
        // 2) vt = make_fn(res)
        b.local_get(0);
        b.local_get(cur_env);
        b.local_get(entry);
        b.i32_load(2, 56);
        b.local_get(entry);
        b.i64_load(3, 64);
        b.i32_const(1);
        b.local_get(rec);
        b.i32_const(32);
        b.i32_add();
        b.local_get(step_out);
        b.call(self.closure_call);
        b.local_tee(st);
        b.i32_const(TKY_DONE_OK);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(body_out);
        b.local_get(step_out);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(body_out);
        b.local_get(step_out);
        b.i64_load(3, 8);
        b.i64_store(3, 8);
        // Run release_fn(res) with cancel masked
        b.local_get(0);
        b.i32_load(2, 4);
        b.local_set(prev_cancel);
        b.local_get(0);
        b.i32_const(0);
        b.i32_store(2, 4);
        b.local_get(0);
        b.local_get(cur_env);
        b.local_get(entry);
        b.i32_load(2, 40);
        b.local_get(entry);
        b.i64_load(3, 48);
        b.i32_const(1);
        b.local_get(rec);
        b.i32_const(32);
        b.i32_add();
        b.local_get(rel_out);
        b.call(self.closure_call);
        b.drop_val();
        b.local_get(rel_out);
        b.i32_load(2, 0);
        b.local_get(rel_out);
        b.i64_load(3, 8);
        b.call(self.release);
        b.local_get(0);
        b.local_get(prev_cancel);
        b.i32_store(2, 4);
        // Release res
        b.local_get(rec);
        b.i32_load(2, 32);
        b.local_get(rec);
        b.i64_load(3, 40);
        b.call(self.release);
        b.br_to(acq_done);
        b.end();
        // Store built_vt in rec[16..32] and retain release_fn in rec[48..64]
        b.local_get(rec);
        b.local_get(step_out);
        b.i32_load(2, 0);
        b.i32_store(2, 16);
        b.local_get(rec);
        b.local_get(step_out);
        b.i64_load(3, 8);
        b.i64_store(3, 24);
        b.local_get(rec);
        b.local_get(entry);
        b.i32_load(2, 40);
        b.i32_store(2, 48);
        b.local_get(rec);
        b.local_get(entry);
        b.i64_load(3, 48);
        b.i64_store(3, 56);
        b.local_get(entry);
        b.i32_load(2, 40);
        b.local_get(entry);
        b.i64_load(3, 48);
        b.call(self.retain);
        b.end();
        b.end();

        // Install built_vt into cur_env[slot]
        b.local_get(slot);
        b.i32_const(TKY_MAX_CAPS);
        b.i32_lt_u();
        b.if_(BlockType::Empty);
        b.local_get(cur_env);
        b.local_get(slot);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(env_slot);
        b.local_get(env_slot);
        b.local_get(rec);
        b.i32_load(2, 16);
        b.i32_store(2, 0);
        b.local_get(env_slot);
        b.local_get(rec);
        b.i64_load(3, 24);
        b.i64_store(3, 8);
        b.end();

        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_tee(i);
        b.local_set(acquired);
        b.br_to(acq_lp);
        b.end();
        b.end();

        // Run body_thunk(()) if all layers acquired
        b.local_get(st);
        b.i32_const(TKY_DONE_OK);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.local_get(cur_env);
        b.local_get(4);
        b.local_get(5);
        b.i32_const(1);
        b.local_get(scratch);
        b.local_get(body_out);
        b.call(self.closure_call);
        b.local_set(st);
        b.end();

        // LIFO unwind acquired..1
        b.local_get(acquired);
        b.local_set(i);
        let rel_done = b.block(BlockType::Empty);
        let rel_lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.i32_eqz();
        b.br_if_to(rel_done);
        b.local_get(i);
        b.i32_const(1);
        b.i32_sub();
        b.local_set(i);

        b.local_get(lptr);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(TKY_LAYER_ENTRY_SIZE);
        b.i32_mul();
        b.i32_add();
        b.local_set(entry);

        b.local_get(arr);
        b.local_get(i);
        b.i32_const(64);
        b.i32_mul();
        b.i32_add();
        b.local_set(rec);

        // Restore cur_env[slot] = prev_cap
        b.local_get(entry);
        b.i32_load(2, 0);
        b.local_tee(slot);
        b.i32_const(TKY_MAX_CAPS);
        b.i32_lt_u();
        b.if_(BlockType::Empty);
        b.local_get(cur_env);
        b.local_get(slot);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(env_slot);
        b.local_get(env_slot);
        b.local_get(rec);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(env_slot);
        b.local_get(rec);
        b.i64_load(3, 8);
        b.i64_store(3, 8);
        b.end();

        // If acq_rel != unit, run release_fn(res) with cancel masked
        b.local_get(rec);
        b.i32_load(2, 48);
        b.i32_const(TKY_TAG_UNIT);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.i32_load(2, 4);
        b.local_set(prev_cancel);
        b.local_get(0);
        b.i32_const(0);
        b.i32_store(2, 4);
        b.local_get(0);
        b.local_get(cur_env);
        b.local_get(rec);
        b.i32_load(2, 48);
        b.local_get(rec);
        b.i64_load(3, 56);
        b.i32_const(1);
        b.local_get(rec);
        b.i32_const(32);
        b.i32_add();
        b.local_get(rel_out);
        b.call(self.closure_call);
        b.drop_val();
        b.local_get(rel_out);
        b.i32_load(2, 0);
        b.local_get(rel_out);
        b.i64_load(3, 8);
        b.call(self.release);
        b.local_get(0);
        b.local_get(prev_cancel);
        b.i32_store(2, 4);
        b.local_get(rec);
        b.i32_load(2, 48);
        b.local_get(rec);
        b.i64_load(3, 56);
        b.call(self.release);
        b.local_get(rec);
        b.i32_load(2, 32);
        b.local_get(rec);
        b.i64_load(3, 40);
        b.call(self.release);
        b.end();

        // Release built_vt
        b.local_get(rec);
        b.i32_load(2, 16);
        b.local_get(rec);
        b.i64_load(3, 24);
        b.call(self.release);

        b.br_to(rel_lp);
        b.end();
        b.end();

        // Copy body_out to out
        b.local_get(6);
        b.local_get(body_out);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(6);
        b.local_get(body_out);
        b.i64_load(3, 8);
        b.i64_store(3, 8);

        b.local_get(scratch);
        b.call(self.free_raw);
        b.local_get(cur_env);
        b.call(self.free_raw);

        b.local_get(st);
        m.define_func_body(self.layer_provide, b);
    }

    // ---- env_apply_layer(dst_env: i32, src_env: i32, layer_tag: i32, layer_val: i64) ----
    fn emit_env_apply_layer(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let lptr = b.add_local(ValType::I32);
        let count = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let entry = b.add_local(ValType::I32);
        let slot = b.add_local(ValType::I32);
        let dslot = b.add_local(ValType::I32);

        b.local_get(0);
        b.local_get(1);
        b.i32_const(TKY_ENV_SIZE);
        b.call(self.memcpy);

        b.local_get(2);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(3);
        b.i32_wrap_i64();
        b.local_tee(lptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(lptr);
        b.i32_load(2, 8);
        b.i32_const(TKY_OBJ_LAYER);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(lptr);
        b.i32_load(2, 16);
        b.local_set(count);
        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(count);
        b.i32_ge_u();
        b.br_if_to(done);
        b.local_get(lptr);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(TKY_LAYER_ENTRY_SIZE);
        b.i32_mul();
        b.i32_add();
        b.local_set(entry);

        b.local_get(entry);
        b.i32_load(2, 0);
        b.local_tee(slot);
        b.i32_const(TKY_MAX_CAPS);
        b.i32_lt_u();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.local_get(slot);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(dslot);
        b.local_get(dslot);
        b.local_get(entry);
        b.i32_load(2, 8);
        b.i32_store(2, 0);
        b.local_get(dslot);
        b.local_get(entry);
        b.i64_load(3, 16);
        b.i64_store(3, 8);
        b.end();

        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();
        b.end();
        b.end();
        b.end();
        m.define_func_body(self.env_apply_layer, b);
    }

    // ---- env_get_cap_op(env: i32, cap_slot: i32, op_idx: i32, out_ptr: i32) ----
    fn emit_env_get_cap_op(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        let sp = b.add_local(ValType::I32);
        b.local_get(0);
        b.local_get(1);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(sp);

        b.local_get(sp);
        b.i32_load(2, 0);
        b.local_get(sp);
        b.i64_load(3, 8);
        b.local_get(2);
        b.local_get(3);
        b.call(self.box_get);
        m.define_func_body(self.env_get_cap_op, b);
    }

    // ---- slab_alloc(len: i64) -> i32 (IBSL v1 64-byte header, 64-byte aligned) ----
    fn emit_slab_alloc(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let ptr = b.add_local(ValType::I32);

        // total = 64 + (len as i32) * 8
        b.i32_const(64);
        b.local_get(0);
        b.i32_wrap_i64();
        b.i32_const(8);
        b.i32_mul();
        b.i32_add();
        b.i32_const(64); // 64-byte alignment!
        b.i32_const(TKY_OBJ_SLAB);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(ptr);

        // IBSL v1 header: magic@24="IBSL", version@28=1, len@32, elem_size@40=8
        b.local_get(ptr);
        b.i32_const(IBSL_MAGIC_LE);
        b.i32_store(2, 24);
        b.local_get(ptr);
        b.i32_const(1);
        b.i32_store(2, 28);
        b.local_get(ptr);
        b.local_get(0);
        b.i64_store(3, 32);
        b.local_get(ptr);
        b.i64_const(8);
        b.i64_store(3, 40);

        b.local_get(ptr);
        m.define_func_body(self.slab_alloc, b);
    }

    // ---- slab_from_list(list_tag: i32, list_val: i64) -> i32 ----
    fn emit_slab_from_list(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let n = b.add_local(ValType::I32);
        let slab = b.add_local(ValType::I32);
        let lptr = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);

        b.local_get(0);
        b.local_get(1);
        b.call(self.box_len);
        b.local_set(n);

        b.local_get(n);
        b.i64_extend_i32_u();
        b.call(self.slab_alloc);
        b.local_set(slab);

        b.local_get(1);
        b.i32_wrap_i64();
        b.local_set(lptr);

        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(n);
        b.i32_ge_u();
        b.br_if_to(done);

        // slab->data[i] = list->fields[i].val
        b.local_get(slab);
        b.i32_const(64);
        b.i32_add();
        b.local_get(i);
        b.i32_const(8);
        b.i32_mul();
        b.i32_add();

        b.local_get(lptr);
        b.i32_const(24);
        b.i32_add();
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.i64_load(3, 8);

        b.i64_store(3, 0);

        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(slab);
        m.define_func_body(self.slab_from_list, b);
    }

    // ---- slab_len(slab_tag: i32, slab_val: i64) -> i64 ----
    fn emit_slab_len(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let ptr = b.add_local(ValType::I32);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(ptr);
        b.i64_load(3, 32);
        b.return_();
        b.end();
        b.end();
        b.i64_const(0);
        m.define_func_body(self.slab_len, b);
    }

    // ---- slab_get(slab_tag: i32, slab_val: i64, idx: i64) -> i64 ----
    fn emit_slab_get(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(3);
        let ptr = b.add_local(ValType::I32);
        b.local_get(0);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_tee(ptr);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(2);
        b.i64_const(0);
        b.i64_ge_s();
        b.if_(BlockType::Empty);
        b.local_get(2);
        b.local_get(ptr);
        b.i64_load(3, 32);
        b.i64_lt_u();
        b.if_(BlockType::Empty);
        b.local_get(ptr);
        b.i32_const(64);
        b.i32_add();
        b.local_get(2);
        b.i32_wrap_i64();
        b.i32_const(8);
        b.i32_mul();
        b.i32_add();
        b.i64_load(3, 0);
        b.return_();
        b.end();
        b.end();
        b.end();
        b.end();
        b.i64_const(0);
        m.define_func_body(self.slab_get, b);
    }

    // ---- ref_new(init: i64) -> i32 ----
    fn emit_ref_new(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let obj = b.add_local(ValType::I32);
        b.i32_const(24);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_REF);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);
        b.local_get(obj);
        b.local_get(0);
        b.i64_store(3, 16);
        b.local_get(obj);
        m.define_func_body(self.ref_new, b);
    }

    // ---- ref_get(r_tag: i32, r_val: i64) -> i64 ----
    fn emit_ref_get(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        b.local_get(1);
        b.i32_wrap_i64();
        b.i64_load(3, 16);
        m.define_func_body(self.ref_get, b);
    }

    // ---- ref_set(r_tag: i32, r_val: i64, v: i64) ----
    fn emit_ref_set(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(3);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_get(2);
        b.i64_store(3, 16);
        m.define_func_body(self.ref_set, b);
    }

    // ---- ref_inc(r_tag: i32, r_val: i64) -> i64 ----
    fn emit_ref_inc(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(2);
        let ptr = b.add_local(ValType::I32);
        let nv = b.add_local(ValType::I64);
        b.local_get(1);
        b.i32_wrap_i64();
        b.local_set(ptr);
        b.local_get(ptr);
        b.i64_load(3, 16);
        b.i64_const(1);
        b.i64_add();
        b.local_set(nv);
        b.local_get(ptr);
        b.local_get(nv);
        b.i64_store(3, 16);
        b.local_get(nv);
        m.define_func_body(self.ref_inc, b);
    }

    // ---- list_map(ctx, env, fn_tag, fn_val, list_tag, list_val, out_ptr) -> i32 ----
    fn emit_list_map(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(7);
        let n = b.add_local(ValType::I32);
        let res_buf = b.add_local(ValType::I32);
        let arg_buf = b.add_local(ValType::I32);
        let item_out = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let j = b.add_local(ValType::I32);
        let st = b.add_local(ValType::I32);
        let slot = b.add_local(ValType::I32);
        let list_obj = b.add_local(ValType::I32);

        b.local_get(4);
        b.local_get(5);
        b.call(self.box_len);
        b.local_set(n);

        b.local_get(n);
        b.i32_const(0);
        b.i32_gt_u();
        b.if_(BlockType::Empty);
        b.local_get(n);
        b.i32_const(16);
        b.i32_mul();
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(res_buf);
        b.end();

        b.i32_const(32);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(arg_buf);
        b.local_get(arg_buf);
        b.i32_const(16);
        b.i32_add();
        b.local_set(item_out);

        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(n);
        b.i32_ge_u();
        b.br_if_to(done);

        b.local_get(0);
        b.call(self.safepoint);
        b.local_tee(st);
        b.i32_const(TKY_DONE_OK);
        b.i32_ne();
        b.if_(BlockType::Empty);
        // release 0..i
        b.i32_const(0);
        b.local_set(j);
        let rdone = b.block(BlockType::Empty);
        let rlp = b.loop_(BlockType::Empty);
        b.local_get(j);
        b.local_get(i);
        b.i32_ge_u();
        b.br_if_to(rdone);
        b.local_get(res_buf);
        b.local_get(j);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(slot);
        b.i32_load(2, 0);
        b.local_get(slot);
        b.i64_load(3, 8);
        b.call(self.release);
        b.local_get(j);
        b.i32_const(1);
        b.i32_add();
        b.local_set(j);
        b.br_to(rlp);
        b.end();
        b.end();
        b.local_get(res_buf);
        b.call(self.free_raw);
        b.local_get(arg_buf);
        b.call(self.free_raw);
        b.local_get(st);
        b.return_();
        b.end();

        // elem = box_get(list, i) -> arg_buf
        b.local_get(4);
        b.local_get(5);
        b.local_get(i);
        b.local_get(arg_buf);
        b.call(self.box_get);

        // call closure
        b.local_get(0);
        b.local_get(1);
        b.local_get(2);
        b.local_get(3);
        b.i32_const(1);
        b.local_get(arg_buf);
        b.local_get(item_out);
        b.call(self.closure_call);
        b.local_set(st);

        // release arg_buf[0]
        b.local_get(arg_buf);
        b.i32_load(2, 0);
        b.local_get(arg_buf);
        b.i64_load(3, 8);
        b.call(self.release);

        b.local_get(st);
        b.i32_const(TKY_DONE_OK);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.local_set(j);
        let rdone = b.block(BlockType::Empty);
        let rlp = b.loop_(BlockType::Empty);
        b.local_get(j);
        b.local_get(i);
        b.i32_ge_u();
        b.br_if_to(rdone);
        b.local_get(res_buf);
        b.local_get(j);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(slot);
        b.i32_load(2, 0);
        b.local_get(slot);
        b.i64_load(3, 8);
        b.call(self.release);
        b.local_get(j);
        b.i32_const(1);
        b.i32_add();
        b.local_set(j);
        b.br_to(rlp);
        b.end();
        b.end();
        // copy item_out -> out_ptr
        b.local_get(6);
        b.local_get(item_out);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(6);
        b.local_get(item_out);
        b.i64_load(3, 8);
        b.i64_store(3, 8);
        b.local_get(res_buf);
        b.call(self.free_raw);
        b.local_get(arg_buf);
        b.call(self.free_raw);
        b.local_get(st);
        b.return_();
        b.end();

        // res_buf[i] = item_out
        b.local_get(res_buf);
        b.local_get(i);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_set(slot);
        b.local_get(slot);
        b.local_get(item_out);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(slot);
        b.local_get(item_out);
        b.i64_load(3, 8);
        b.i64_store(3, 8);

        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        // Build list box (retains each element), then release res_buf elements
        b.i32_const(TKY_OBJ_LIST);
        b.i32_const(0);
        b.local_get(n);
        b.local_get(res_buf);
        b.call(self.box_new);
        b.local_set(list_obj);

        b.i32_const(0);
        b.local_set(j);
        let rdone = b.block(BlockType::Empty);
        let rlp = b.loop_(BlockType::Empty);
        b.local_get(j);
        b.local_get(n);
        b.i32_ge_u();
        b.br_if_to(rdone);
        b.local_get(res_buf);
        b.local_get(j);
        b.i32_const(16);
        b.i32_mul();
        b.i32_add();
        b.local_tee(slot);
        b.i32_load(2, 0);
        b.local_get(slot);
        b.i64_load(3, 8);
        b.call(self.release);
        b.local_get(j);
        b.i32_const(1);
        b.i32_add();
        b.local_set(j);
        b.br_to(rlp);
        b.end();
        b.end();

        b.local_get(res_buf);
        b.call(self.free_raw);
        b.local_get(arg_buf);
        b.call(self.free_raw);

        b.local_get(6);
        b.i32_const(TKY_TAG_OBJ);
        b.i32_store(2, 0);
        b.local_get(6);
        b.local_get(list_obj);
        b.i64_extend_i32_u();
        b.i64_store(3, 8);
        b.i32_const(TKY_DONE_OK);
        m.define_func_body(self.list_map, b);
    }

    // ---- list_fold(ctx, env, fn_t, fn_v, init_t, init_v, list_t, list_v, out_ptr) -> i32 ----
    fn emit_list_fold(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(9);
        let n = b.add_local(ValType::I32);
        let acc_t = b.add_local(ValType::I32);
        let acc_v = b.add_local(ValType::I64);
        let arg_buf = b.add_local(ValType::I32);
        let next_out = b.add_local(ValType::I32);
        let i = b.add_local(ValType::I32);
        let st = b.add_local(ValType::I32);

        b.local_get(6);
        b.local_get(7);
        b.call(self.box_len);
        b.local_set(n);

        b.local_get(4);
        b.local_set(acc_t);
        b.local_get(5);
        b.local_set(acc_v);
        b.local_get(acc_t);
        b.local_get(acc_v);
        b.call(self.retain);

        b.i32_const(48); // 2 args (32B) + next_out (16B)
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(arg_buf);
        b.local_get(arg_buf);
        b.i32_const(32);
        b.i32_add();
        b.local_set(next_out);

        b.i32_const(0);
        b.local_set(i);
        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);
        b.local_get(i);
        b.local_get(n);
        b.i32_ge_u();
        b.br_if_to(done);

        b.local_get(0);
        b.call(self.safepoint);
        b.local_tee(st);
        b.i32_const(TKY_DONE_OK);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(acc_t);
        b.local_get(acc_v);
        b.call(self.release);
        b.local_get(arg_buf);
        b.call(self.free_raw);
        b.local_get(st);
        b.return_();
        b.end();

        // arg_buf[0] = acc
        b.local_get(arg_buf);
        b.local_get(acc_t);
        b.i32_store(2, 0);
        b.local_get(arg_buf);
        b.local_get(acc_v);
        b.i64_store(3, 8);
        // arg_buf[1] = box_get(list, i)
        b.local_get(6);
        b.local_get(7);
        b.local_get(i);
        b.local_get(arg_buf);
        b.i32_const(16);
        b.i32_add();
        b.call(self.box_get);

        b.local_get(0);
        b.local_get(1);
        b.local_get(2);
        b.local_get(3);
        b.i32_const(2);
        b.local_get(arg_buf);
        b.local_get(next_out);
        b.call(self.closure_call);
        b.local_set(st);

        // release acc and elem
        b.local_get(acc_t);
        b.local_get(acc_v);
        b.call(self.release);
        b.local_get(arg_buf);
        b.i32_load(2, 16);
        b.local_get(arg_buf);
        b.i64_load(3, 24);
        b.call(self.release);

        b.local_get(st);
        b.i32_const(TKY_DONE_OK);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(8);
        b.local_get(next_out);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(8);
        b.local_get(next_out);
        b.i64_load(3, 8);
        b.i64_store(3, 8);
        b.local_get(arg_buf);
        b.call(self.free_raw);
        b.local_get(st);
        b.return_();
        b.end();

        b.local_get(next_out);
        b.i32_load(2, 0);
        b.local_set(acc_t);
        b.local_get(next_out);
        b.i64_load(3, 8);
        b.local_set(acc_v);

        b.local_get(i);
        b.i32_const(1);
        b.i32_add();
        b.local_set(i);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(arg_buf);
        b.call(self.free_raw);
        b.local_get(8);
        b.local_get(acc_t);
        b.i32_store(2, 0);
        b.local_get(8);
        b.local_get(acc_v);
        b.i64_store(3, 8);
        b.i32_const(TKY_DONE_OK);
        m.define_func_body(self.list_fold, b);
    }

    // ---- scope_acquire_release(ctx, env, acq_t, acq_v, rel_t, rel_v, use_t, use_v, out_ptr) -> i32 ----
    fn emit_scope_acquire_release(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(9);
        let buf = b.add_local(ValType::I32);
        let acq_out = b.add_local(ValType::I32);
        let use_out = b.add_local(ValType::I32);
        let rel_out = b.add_local(ValType::I32);
        let st = b.add_local(ValType::I32);
        let use_st = b.add_local(ValType::I32);
        let prev_cancel = b.add_local(ValType::I32);

        // Allocate 64B scratch: [0..16]=unit_arg, [16..32]=acq_out (resource), [32..48]=use_out, [48..64]=rel_out
        b.i32_const(64);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(buf);
        b.local_get(buf);
        b.i32_const(64);
        b.call(self.memzero);
        b.local_get(buf);
        b.i32_const(16);
        b.i32_add();
        b.local_set(acq_out);
        b.local_get(buf);
        b.i32_const(32);
        b.i32_add();
        b.local_set(use_out);
        b.local_get(buf);
        b.i32_const(48);
        b.i32_add();
        b.local_set(rel_out);

        // 1. acquire_thunk(())
        b.local_get(0);
        b.local_get(1);
        b.local_get(2);
        b.local_get(3);
        b.i32_const(1);
        b.local_get(buf); // unit_arg
        b.local_get(acq_out);
        b.call(self.closure_call);
        b.local_tee(st);
        b.i32_const(TKY_DONE_OK);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(8);
        b.local_get(acq_out);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(8);
        b.local_get(acq_out);
        b.i64_load(3, 8);
        b.i64_store(3, 8);
        b.local_get(buf);
        b.call(self.free_raw);
        b.local_get(st);
        b.return_();
        b.end();

        // 2. use_fn(resource)
        b.local_get(0);
        b.local_get(1);
        b.local_get(6);
        b.local_get(7);
        b.i32_const(1);
        b.local_get(acq_out); // resource
        b.local_get(use_out);
        b.call(self.closure_call);
        b.local_set(use_st);

        // 3. Unconditionally run release_fn(resource), masking cancellation!
        b.local_get(0);
        b.i32_load(2, 4);
        b.local_set(prev_cancel);
        b.local_get(0);
        b.i32_const(0);
        b.i32_store(2, 4);

        b.local_get(0);
        b.local_get(1);
        b.local_get(4);
        b.local_get(5);
        b.i32_const(1);
        b.local_get(acq_out);
        b.local_get(rel_out);
        b.call(self.closure_call);
        b.drop_val();

        // Release rel_out value
        b.local_get(rel_out);
        b.i32_load(2, 0);
        b.local_get(rel_out);
        b.i64_load(3, 8);
        b.call(self.release);

        // Restore cancellation flag if it was set
        b.local_get(prev_cancel);
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.local_get(prev_cancel);
        b.i32_store(2, 4);
        b.end();

        // Release resource
        b.local_get(acq_out);
        b.i32_load(2, 0);
        b.local_get(acq_out);
        b.i64_load(3, 8);
        b.call(self.release);

        // Copy use_out -> out_ptr
        b.local_get(8);
        b.local_get(use_out);
        b.i32_load(2, 0);
        b.i32_store(2, 0);
        b.local_get(8);
        b.local_get(use_out);
        b.i64_load(3, 8);
        b.i64_store(3, 8);

        b.local_get(buf);
        b.call(self.free_raw);
        b.local_get(use_st);
        m.define_func_body(self.scope_acquire_release, b);
    }

    // ---- run_thunk(ctx, env, thunk_tag, thunk_val, out_ptr) -> i32 ----
    // Exported helper invoked via WebAssembly.promising by JSPI fiber runners!
    fn emit_run_thunk(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(5);
        let unit_arg = b.add_local(ValType::I32);
        let st = b.add_local(ValType::I32);

        b.i32_const(16);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(unit_arg);
        b.local_get(unit_arg);
        b.i32_const(0);
        b.i32_store(2, 0);
        b.local_get(unit_arg);
        b.i64_const(0);
        b.i64_store(3, 8);

        b.local_get(0);
        b.local_get(1);
        b.local_get(2);
        b.local_get(3);
        b.i32_const(1);
        b.local_get(unit_arg);
        b.local_get(4);
        b.call(self.closure_call);
        b.local_set(st);

        b.local_get(unit_arg);
        b.call(self.free_raw);
        b.local_get(st);
        m.define_func_body(self.run_thunk, b);
    }

    // ---- make_fiber_handle(js_fiber_id: i32) -> i32 ----
    fn emit_make_fiber_handle(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let obj = b.add_local(ValType::I32);
        b.i32_const(24);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_FIBER);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);
        b.local_get(obj);
        b.local_get(0);
        b.i32_store(2, 16);
        b.local_get(obj);
        m.define_func_body(self.make_fiber_handle, b);
    }

    // ---- make_js_closure(js_cb_id: i32) -> i32 ----
    fn emit_make_js_closure(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        b.local_get(0);
        b.i32_const(0x8000_0000u32 as i32);
        b.i32_or();
        b.i32_const(0);
        b.i32_const(0);
        b.call(self.closure_new);
        m.define_func_body(self.make_js_closure, b);
    }

    // ---- test_assert_eq(a_t, a_v, b_t, b_v) ----
    fn emit_test_assert_eq(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(4);
        b.local_get(0);
        b.local_get(1);
        b.local_get(2);
        b.local_get(3);
        b.call(self.val_eq);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(0);
        b.local_get(0);
        b.local_get(1);
        b.local_get(2);
        b.local_get(3);
        b.call(self.host_assert_fail);
        b.end();
        m.define_func_body(self.test_assert_eq, b);
    }

    // ---- test_assert_true(cond: i32) ----
    fn emit_test_assert_true(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        b.local_get(0);
        b.i32_eqz();
        b.if_(BlockType::Empty);
        b.i32_const(1);
        b.i32_const(0);
        b.i64_const(0);
        b.i32_const(0);
        b.i64_const(0);
        b.call(self.host_assert_fail);
        b.end();
        m.define_func_body(self.test_assert_true, b);
    }

    // ---- scope_ensuring(ctx, env, body_tag, body_val, fin_tag, fin_val, out) -> status ----
    fn emit_scope_ensuring(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(7);
        let buf = b.add_local(ValType::I32);
        let fin_out = b.add_local(ValType::I32);
        let body_st = b.add_local(ValType::I32);
        let prev_cancel = b.add_local(ValType::I32);

        // buf[0..16]=unit_arg, buf[16..32]=fin_out
        b.i32_const(32);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(buf);
        b.local_get(buf);
        b.i32_const(32);
        b.call(self.memzero);
        b.local_get(buf);
        b.i32_const(16);
        b.i32_add();
        b.local_set(fin_out);

        // Call body_thunk(()) -> out
        b.local_get(0);
        b.local_get(1);
        b.local_get(2);
        b.local_get(3);
        b.i32_const(1);
        b.local_get(buf);
        b.local_get(6);
        b.call(self.closure_call);
        b.local_set(body_st);

        // Mask cancel & run fin_thunk(())
        b.local_get(0);
        b.i32_load(2, 4);
        b.local_set(prev_cancel);
        b.local_get(0);
        b.i32_const(0);
        b.i32_store(2, 4);

        b.local_get(0);
        b.local_get(1);
        b.local_get(4);
        b.local_get(5);
        b.i32_const(1);
        b.local_get(buf);
        b.local_get(fin_out);
        b.call(self.closure_call);
        b.drop_val();

        b.local_get(fin_out);
        b.i32_load(2, 0);
        b.local_get(fin_out);
        b.i64_load(3, 8);
        b.call(self.release);

        b.local_get(0);
        b.local_get(prev_cancel);
        b.i32_store(2, 4);

        b.local_get(buf);
        b.call(self.free_raw);
        b.local_get(body_st);
        m.define_func_body(self.scope_ensuring, b);
    }

    // ---- scope_on_interrupt(ctx, env, body_tag, body_val, int_tag, int_val, out) -> status ----
    fn emit_scope_on_interrupt(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(7);
        let buf = b.add_local(ValType::I32);
        let int_out = b.add_local(ValType::I32);
        let body_st = b.add_local(ValType::I32);
        let prev_cancel = b.add_local(ValType::I32);

        b.i32_const(32);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(buf);
        b.local_get(buf);
        b.i32_const(32);
        b.call(self.memzero);
        b.local_get(buf);
        b.i32_const(16);
        b.i32_add();
        b.local_set(int_out);

        b.local_get(0);
        b.local_get(1);
        b.local_get(2);
        b.local_get(3);
        b.i32_const(1);
        b.local_get(buf);
        b.local_get(6);
        b.call(self.closure_call);
        b.local_tee(body_st);
        b.i32_const(TKY_DONE_CANCELLED);
        b.i32_eq();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.i32_load(2, 4);
        b.local_set(prev_cancel);
        b.local_get(0);
        b.i32_const(0);
        b.i32_store(2, 4);

        b.local_get(0);
        b.local_get(1);
        b.local_get(4);
        b.local_get(5);
        b.i32_const(1);
        b.local_get(buf);
        b.local_get(int_out);
        b.call(self.closure_call);
        b.drop_val();

        b.local_get(int_out);
        b.i32_load(2, 0);
        b.local_get(int_out);
        b.i64_load(3, 8);
        b.call(self.release);

        b.local_get(0);
        b.local_get(prev_cancel);
        b.i32_store(2, 4);
        b.end();

        b.local_get(buf);
        b.call(self.free_raw);
        b.local_get(body_st);
        m.define_func_body(self.scope_on_interrupt, b);
    }

    // ---- TkySchedule: 40B (hdr@0..16, delay_kind:i64@16, max_retries:i64@24, base_ms:i64@32) ----
    fn emit_schedule_recurs(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let obj = b.add_local(ValType::I32);
        b.i32_const(40);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_SCHEDULE);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);
        b.local_get(obj);
        b.i64_const(0);
        b.i64_store(3, 16);
        b.local_get(obj);
        b.local_get(0);
        b.i64_const(0);
        b.i64_lt_s();
        b.if_(BlockType::I64);
        b.i64_const(0);
        b.else_();
        b.local_get(0);
        b.end();
        b.i64_store(3, 24);
        b.local_get(obj);
        b.i64_const(0);
        b.i64_store(3, 32);
        b.local_get(obj);
        m.define_func_body(self.schedule_recurs, b);
    }

    fn emit_schedule_spaced(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let obj = b.add_local(ValType::I32);
        b.i32_const(40);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_SCHEDULE);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);
        b.local_get(obj);
        b.i64_const(1);
        b.i64_store(3, 16);
        b.local_get(obj);
        b.i64_const(-1);
        b.i64_store(3, 24);
        b.local_get(obj);
        b.local_get(0);
        b.i64_const(0);
        b.i64_lt_s();
        b.if_(BlockType::I64);
        b.i64_const(0);
        b.else_();
        b.local_get(0);
        b.end();
        b.i64_store(3, 32);
        b.local_get(obj);
        m.define_func_body(self.schedule_spaced, b);
    }

    fn emit_schedule_exponential(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(1);
        let obj = b.add_local(ValType::I32);
        b.i32_const(40);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_SCHEDULE);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);
        b.local_get(obj);
        b.i64_const(2);
        b.i64_store(3, 16);
        b.local_get(obj);
        b.i64_const(-1);
        b.i64_store(3, 24);
        b.local_get(obj);
        b.local_get(0);
        b.i64_const(0);
        b.i64_lt_s();
        b.if_(BlockType::I64);
        b.i64_const(0);
        b.else_();
        b.local_get(0);
        b.end();
        b.i64_store(3, 32);
        b.local_get(obj);
        m.define_func_body(self.schedule_exponential, b);
    }

    // ---- schedule_max_retries(n: i64, sched_tag: i32, sched_val: i64) -> i32 ----
    fn emit_schedule_max_retries(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(3);
        let old = b.add_local(ValType::I32);
        let obj = b.add_local(ValType::I32);
        let limit = b.add_local(ValType::I64);
        let old_max = b.add_local(ValType::I64);

        b.local_get(2);
        b.i32_wrap_i64();
        b.local_set(old);

        b.local_get(0);
        b.i64_const(0);
        b.i64_lt_s();
        b.if_(BlockType::I64);
        b.i64_const(0);
        b.else_();
        b.local_get(0);
        b.end();
        b.local_set(limit);

        b.local_get(old);
        b.i64_load(3, 24);
        b.local_tee(old_max);
        b.i64_const(0);
        b.i64_ge_s();
        b.local_get(old_max);
        b.local_get(limit);
        b.i64_lt_s();
        b.i32_and();
        b.if_(BlockType::Empty);
        b.local_get(old_max);
        b.local_set(limit);
        b.end();

        b.i32_const(40);
        b.i32_const(8);
        b.i32_const(TKY_OBJ_SCHEDULE);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);

        b.local_get(obj);
        b.local_get(old);
        b.i64_load(3, 16);
        b.i64_store(3, 16);
        b.local_get(obj);
        b.local_get(limit);
        b.i64_store(3, 24);
        b.local_get(obj);
        b.local_get(old);
        b.i64_load(3, 32);
        b.i64_store(3, 32);

        b.local_get(obj);
        m.define_func_body(self.schedule_max_retries, b);
    }

    // ---- schedule_retry(ctx, env, sched_tag, sched_val, thunk_tag, thunk_val, out) -> status ----
    fn emit_schedule_retry(&self, m: &mut WasmModule) {
        let mut b = FuncBody::new(7);
        let sptr = b.add_local(ValType::I32);
        let delay_kind = b.add_local(ValType::I64);
        let max_retries = b.add_local(ValType::I64);
        let base_ms = b.add_local(ValType::I64);
        let attempt = b.add_local(ValType::I64);
        let unit_arg = b.add_local(ValType::I32);
        let st = b.add_local(ValType::I32);
        let delay_ms = b.add_local(ValType::I64);
        let shift = b.add_local(ValType::I64);

        b.local_get(3);
        b.i32_wrap_i64();
        b.local_set(sptr);
        b.local_get(sptr);
        b.i64_load(3, 16);
        b.local_set(delay_kind);
        b.local_get(sptr);
        b.i64_load(3, 24);
        b.local_set(max_retries);
        b.local_get(sptr);
        b.i64_load(3, 32);
        b.local_set(base_ms);

        b.i32_const(16);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(unit_arg);
        b.local_get(unit_arg);
        b.i32_const(16);
        b.call(self.memzero);

        b.i64_const(0);
        b.local_set(attempt);

        let done = b.block(BlockType::Empty);
        let lp = b.loop_(BlockType::Empty);

        b.local_get(0);
        b.local_get(1);
        b.local_get(4);
        b.local_get(5);
        b.i32_const(1);
        b.local_get(unit_arg);
        b.local_get(6);
        b.call(self.closure_call);
        b.local_tee(st);
        b.i32_const(TKY_DONE_ERR);
        b.i32_ne();
        b.br_if_to(done);

        // st == TKY_DONE_ERR: check max_retries
        b.local_get(max_retries);
        b.i64_const(0);
        b.i64_ge_s();
        b.local_get(attempt);
        b.local_get(max_retries);
        b.i64_ge_s();
        b.i32_and();
        b.br_if_to(done);

        // Release previous error in out
        b.local_get(6);
        b.i32_load(2, 0);
        b.local_get(6);
        b.i64_load(3, 8);
        b.call(self.release);
        b.local_get(6);
        b.i32_const(TKY_TAG_UNIT);
        b.i32_store(2, 0);
        b.local_get(6);
        b.i64_const(0);
        b.i64_store(3, 8);

        // Compute delay_ms
        b.i64_const(0);
        b.local_set(delay_ms);
        b.local_get(delay_kind);
        b.i64_const(1);
        b.i64_eq();
        b.if_(BlockType::Empty);
        b.local_get(base_ms);
        b.local_set(delay_ms);
        b.else_();
        b.local_get(delay_kind);
        b.i64_const(2);
        b.i64_eq();
        b.if_(BlockType::Empty);
        b.local_get(attempt);
        b.i64_const(30);
        b.i64_lt_s();
        b.if_(BlockType::I64);
        b.local_get(attempt);
        b.else_();
        b.i64_const(30);
        b.end();
        b.local_set(shift);
        b.local_get(base_ms);
        b.i64_const(1);
        b.local_get(shift);
        b.i64_shl();
        b.i64_mul();
        b.local_set(delay_ms);
        b.end();
        b.end();

        b.local_get(delay_ms);
        b.i64_const(0);
        b.i64_gt_s();
        b.if_(BlockType::I32);
        b.local_get(0);
        b.local_get(delay_ms);
        b.call(self.host_clock_sleep_ms);
        b.local_get(0);
        b.i32_load(2, 4);
        b.i32_const(0);
        b.i32_ne();
        b.if_(BlockType::I32);
        b.i32_const(TKY_DONE_CANCELLED);
        b.else_();
        b.i32_const(TKY_DONE_OK);
        b.end();
        b.else_();
        b.local_get(0);
        b.call(self.safepoint);
        b.end();
        b.local_tee(st);
        b.i32_const(TKY_DONE_OK);
        b.i32_ne();
        b.br_if_to(done);

        b.local_get(attempt);
        b.i64_const(1);
        b.i64_add();
        b.local_set(attempt);
        b.br_to(lp);
        b.end();
        b.end();

        b.local_get(unit_arg);
        b.call(self.free_raw);
        b.local_get(st);
        m.define_func_body(self.schedule_retry, b);
    }

    // ---- make_sync_handle(kind: i32, handle_id: i32) -> i32 ----
    fn emit_make_sync_handle(&self, m: &mut WasmModule) {
        let Some(fn_idx) = self.make_sync_handle else {
            return;
        };
        let mut b = FuncBody::new(2);
        let obj = b.add_local(ValType::I32);
        b.i32_const(24);
        b.i32_const(8);
        b.local_get(0);
        b.i32_const(0);
        b.call(self.alloc_obj);
        b.local_set(obj);
        b.local_get(obj);
        b.local_get(1);
        b.i32_store(2, 16);
        b.local_get(obj);
        m.define_func_body(fn_idx, b);
    }

    // ---- semaphore_with_permits(ctx, env, sem_tag, sem_val, permits: i64, thunk_tag, thunk_val, out) -> status ----
    fn emit_semaphore_with_permits(&self, m: &mut WasmModule) {
        let (Some(fn_idx), Some(host_acq), Some(host_rel)) = (
            self.semaphore_with_permits,
            self.host_semaphore_acquire,
            self.host_semaphore_release,
        ) else {
            return;
        };
        let mut b = FuncBody::new(8);
        let handle_id = b.add_local(ValType::I32);
        let unit_arg = b.add_local(ValType::I32);
        let st = b.add_local(ValType::I32);

        b.local_get(3);
        b.i32_wrap_i64();
        b.i32_load(2, 16);
        b.local_set(handle_id);

        b.i32_const(16);
        b.i32_const(8);
        b.call(self.alloc_raw);
        b.local_set(unit_arg);
        b.local_get(unit_arg);
        b.i32_const(16);
        b.call(self.memzero);

        b.local_get(4);
        b.i64_const(0);
        b.i64_le_s();
        b.if_(BlockType::Empty);
        b.local_get(0);
        b.local_get(1);
        b.local_get(5);
        b.local_get(6);
        b.i32_const(1);
        b.local_get(unit_arg);
        b.local_get(7);
        b.call(self.closure_call);
        b.local_set(st);
        b.local_get(unit_arg);
        b.call(self.free_raw);
        b.local_get(st);
        b.return_();
        b.end();

        // Acquire permits (JSPI suspending)
        b.local_get(0);
        b.local_get(handle_id);
        b.local_get(4);
        b.call(host_acq);
        b.local_tee(st);
        b.i32_const(TKY_DONE_OK);
        b.i32_ne();
        b.if_(BlockType::Empty);
        b.local_get(7);
        b.i32_const(TKY_TAG_UNIT);
        b.i32_store(2, 0);
        b.local_get(7);
        b.i64_const(0);
        b.i64_store(3, 8);
        b.local_get(unit_arg);
        b.call(self.free_raw);
        b.local_get(st);
        b.return_();
        b.end();

        // Call thunk(())
        b.local_get(0);
        b.local_get(1);
        b.local_get(5);
        b.local_get(6);
        b.i32_const(1);
        b.local_get(unit_arg);
        b.local_get(7);
        b.call(self.closure_call);
        b.local_set(st);

        // Unconditionally release permits
        b.local_get(handle_id);
        b.local_get(4);
        b.call(host_rel);

        b.local_get(unit_arg);
        b.call(self.free_raw);
        b.local_get(st);
        m.define_func_body(fn_idx, b);
    }
}
