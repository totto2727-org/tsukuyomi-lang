use core::ffi::{CStr, c_char, c_void};
use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};

use ibex_compile::{AdmitPolicy, CompileOptions, compile_source};
use ibex_heap::{CellKind, EPT_KIND_BUFFER, TypedArrayCell, TypedArrayKind};
use ibex_seam::direct::{DetachedBufferScope, new_plain_object, set_plain_prop};
use ibex_seam::views::as_str_cow;
use ibex_value::Value;
use ibex_vm::bigint::read_bigint;
use ibex_vm::host::{HostClock, HostEnv, alloc_external_native_method, register_external_native};
use ibex_vm::interrupt::InterruptHandle;
use ibex_vm::object::{array_get, array_len, get_prop_result};
use ibex_vm::typed_array::{
    alloc_native_array_buffer, alloc_typed_array_view, is_typed_array_detached,
    typed_array_effective_byte_len,
};
use ibex_vm::{Vm, VmConfig};

const TKY_DONE_OK: u32 = 0;
const TKY_DONE_ERR: u32 = 1;
const TKY_DONE_CANCELLED: u32 = 2;
const TKY_DONE_EXIT: u32 = 3;

const MAX_SLAB_ELEMENTS: usize = 1 << 20;
const MAX_USER_CAP_OPS: usize = 4_096;
const IBEX_MAX_HEAP_BYTES: usize = 64 * 1024 * 1024;
const IBEX_MAX_FRAMES: usize = 1_024;
const IBEX_FUEL_BUDGET: u64 = 100_000_000;

const TKY_TAG_UNIT: u32 = 0;
const TKY_TAG_INT: u32 = 1;
const TKY_TAG_BOOL: u32 = 2;
const TKY_TAG_OBJ: u32 = 3;
const TKY_OBJ_META_BYTES: usize = 16;
const TKY_SHARED_IMMORTAL: u8 = 2;

const TKY_OBJ_SLAB: u32 = 7;
const TKY_OBJ_ERROR: u32 = 8;

const TKY_IBEX_TY_INT: u32 = 0;
const TKY_IBEX_TY_BOOL: u32 = 1;
const TKY_IBEX_TY_STRING: u32 = 2;
const TKY_IBEX_TY_UNIT: u32 = 3;
const TKY_IBEX_TY_SLAB_INT: u32 = 4;

const TKY_IBEX_CAP_USER: u32 = 0;
const TKY_IBEX_CAP_CLOCK: u32 = 1;
const TKY_IBEX_CAP_IO: u32 = 2;

const OP_BUILTIN_CLOCK_NOW_MS: u16 = 0x0001;
const OP_BUILTIN_IO_PRINTLN: u16 = 0x0002;

#[repr(C)]
pub struct TkyObjHeader {
    pub rc: u64,
    pub kind: u32,
    pub tag: u32,
    pub drop_fn: *const c_void,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub union TkyValPayload {
    pub i64_val: i64,
    pub bool_val: bool,
    pub obj: *mut TkyObjHeader,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct TkyVal {
    pub tag: u32,
    pub pad: u32,
    pub payload: TkyValPayload,
}

#[repr(C)]
pub struct TkyOutcome {
    pub value: TkyVal,
}

#[repr(C)]
pub struct TkyFiberCtx {
    _opaque: [u8; 0],
}

#[repr(C)]
pub struct TkyEnv {
    _opaque: [u8; 0],
}

#[repr(C, align(64))]
pub struct TkySlab {
    pub hdr: TkyObjHeader,
    pub magic: [u8; 4],
    pub version: u32,
    pub len: u64,
    pub elem_size: u64,
    pub pad: [u8; 16],
}

const _: () = assert!(core::mem::size_of::<TkySlab>() == 64);

#[repr(C)]
pub struct TkyIbexCapOpDesc {
    pub name: *const c_char,
    pub op_idx: u32,
    pub param_count: u32,
    pub param_tys: *const u32,
    pub ret_ty: u32,
}

#[repr(C)]
pub struct TkyIbexCapDesc {
    pub name: *const c_char,
    pub kind: u32,
    pub cap_slot: u32,
    pub op_count: u32,
    pub ops: *const TkyIbexCapOpDesc,
}

unsafe extern "C" {
    fn tky_obj_drop_slow(obj: *mut TkyObjHeader);
    fn tky_str_new(data: *const c_char, len: usize) -> TkyVal;
    fn tky_str_cstr(v: TkyVal) -> *const c_char;
    fn tky_str_len(v: TkyVal) -> usize;
    fn tky_box_new(kind: u32, tag: u32, nfields: u32, fields: *const TkyVal) -> TkyVal;
    fn tky_slab_from_i64_slice(data: *const i64, len: u64) -> TkyVal;
    fn tky_env_get_cap_op(env: *const TkyEnv, cap_slot: u32, op_idx: u32) -> TkyVal;
    fn tky_closure_call(
        ctx: *mut TkyFiberCtx,
        env: *const TkyEnv,
        closure: TkyVal,
        argc: u32,
        argv: *const TkyVal,
        out: *mut TkyOutcome,
    ) -> u32;
    fn tky_clock_now_ms() -> i64;
    fn tky_io_println(s: TkyVal);
}

fn tky_unit() -> TkyVal {
    TkyVal {
        tag: TKY_TAG_UNIT,
        pad: 0,
        payload: TkyValPayload { i64_val: 0 },
    }
}

fn tky_int(x: i64) -> TkyVal {
    TkyVal {
        tag: TKY_TAG_INT,
        pad: 0,
        payload: TkyValPayload { i64_val: x },
    }
}

fn tky_bool(b: bool) -> TkyVal {
    TkyVal {
        tag: TKY_TAG_BOOL,
        pad: 0,
        payload: TkyValPayload { bool_val: b },
    }
}

unsafe fn tky_obj_is_immortal(obj: *const TkyObjHeader) -> bool {
    unsafe { *obj.cast::<u8>().sub(TKY_OBJ_META_BYTES) == TKY_SHARED_IMMORTAL }
}

unsafe fn tky_retain(v: TkyVal) -> TkyVal {
    if v.tag == TKY_TAG_OBJ {
        let obj = unsafe { v.payload.obj };
        if !obj.is_null() {
            if unsafe { tky_obj_is_immortal(obj) } {
                return v;
            }
            let rc_ptr =
                unsafe { core::ptr::addr_of!((*obj).rc) } as *const core::sync::atomic::AtomicU64;
            unsafe { (*rc_ptr).fetch_add(1, core::sync::atomic::Ordering::Relaxed) };
        }
    }
    v
}

unsafe fn tky_release(v: TkyVal) {
    if v.tag == TKY_TAG_OBJ {
        let obj = unsafe { v.payload.obj };
        if !obj.is_null() {
            if unsafe { tky_obj_is_immortal(obj) } {
                return;
            }
            let rc_ptr =
                unsafe { core::ptr::addr_of!((*obj).rc) } as *const core::sync::atomic::AtomicU64;
            if unsafe { (*rc_ptr).fetch_sub(1, core::sync::atomic::Ordering::AcqRel) } == 1 {
                unsafe { tky_obj_drop_slow(obj) };
            }
        }
    }
}

unsafe fn tky_make_str(s: &str) -> TkyVal {
    unsafe { tky_str_new(s.as_ptr() as *const c_char, s.len()) }
}

unsafe fn tky_make_ts_error(tag: u32, msg: &str) -> TkyVal {
    let msg_val = unsafe { tky_make_str(msg) };
    let fields = [msg_val];
    let err_box = unsafe { tky_box_new(TKY_OBJ_ERROR, tag, 1, fields.as_ptr()) };
    unsafe { tky_release(msg_val) };
    err_box
}

unsafe fn cstr_to_str<'a>(p: *const c_char) -> &'a str {
    if p.is_null() {
        return "";
    }
    unsafe { CStr::from_ptr(p) }.to_str().unwrap_or("")
}

struct RegisteredCapOp {
    cap_slot: u32,
    op_idx: u32,
    param_tys: Vec<u32>,
    ret_ty: u32,
}

struct ActiveCallCtx {
    ctx: *mut TkyFiberCtx,
    env: *const TkyEnv,
    ops: Vec<RegisteredCapOp>,
    granted_clock: bool,
    granted_io: bool,
    interrupt: InterruptHandle,
    terminal: Mutex<Option<(u32, TkyVal)>>,
    #[cfg(test)]
    owner_thread: std::thread::ThreadId,
}

// SAFETY: Each ActiveCallCtx is keyed strictly by its heap-allocated Box<Vm> address
// and only accessed synchronously while that Vm executes on its owning fiber.
unsafe impl Send for ActiveCallCtx {}
unsafe impl Sync for ActiveCallCtx {}

impl ActiveCallCtx {
    fn new(
        ctx: *mut TkyFiberCtx,
        env: *const TkyEnv,
        ops: Vec<RegisteredCapOp>,
        granted_clock: bool,
        granted_io: bool,
        interrupt: InterruptHandle,
    ) -> Self {
        Self {
            ctx,
            env,
            ops,
            granted_clock,
            granted_io,
            interrupt,
            terminal: Mutex::new(None),
            #[cfg(test)]
            owner_thread: std::thread::current().id(),
        }
    }

    fn latch_terminal(&self, status: u32, value: TkyVal) {
        self.interrupt.request_abort();
        let mut slot = self.terminal.lock().unwrap_or_else(|e| e.into_inner());
        if slot.is_none() {
            *slot = Some((status, value));
        } else {
            drop(slot);
            unsafe { tky_release(value) };
        }
    }

    fn is_terminated(&self) -> bool {
        self.terminal
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
    }

    fn take_terminal(&self) -> Option<(u32, TkyVal)> {
        self.terminal.lock().unwrap_or_else(|e| e.into_inner()).take()
    }
}

impl Drop for ActiveCallCtx {
    fn drop(&mut self) {
        if let Some((_, value)) = self.terminal.get_mut().ok().and_then(Option::take) {
            unsafe { tky_release(value) };
        }
    }
}

static ACTIVE_CALLS: OnceLock<Mutex<HashMap<usize, Arc<ActiveCallCtx>>>> = OnceLock::new();

fn active_calls() -> &'static Mutex<HashMap<usize, Arc<ActiveCallCtx>>> {
    ACTIVE_CALLS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn vm_call_key(vm: &Vm) -> usize {
    core::ptr::from_ref(vm) as usize
}

fn lookup_active_call(vm: &Vm) -> Option<Arc<ActiveCallCtx>> {
    let key = vm_call_key(vm);
    active_calls()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&key)
        .cloned()
}

struct ActiveCallGuard {
    key: usize,
}

impl ActiveCallGuard {
    fn enter(key: usize, current: Arc<ActiveCallCtx>) -> Self {
        active_calls()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(key, current);
        Self { key }
    }
}

impl Drop for ActiveCallGuard {
    fn drop(&mut self) {
        active_calls()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.key);
    }
}

fn throw_js_error(vm: &mut Vm, msg: &str) -> Value {
    match vm.alloc_str(msg) {
        Ok(s) => Value::from_string(s),
        Err(_) => Value::from_f64(0.0),
    }
}

fn js_val_to_i64(vm: &Vm, val: Value) -> Result<i64, String> {
    if let Some(n) = val.as_f64() {
        if n.is_finite() {
            return Ok(n as i64);
        }
        return Err(format!("expected finite integer number, got {n}"));
    }
    if val.is_bigint()
        && let Some(ptr) = val.as_ptr()
    {
        let bi = read_bigint(vm, ptr);
        return bi
            .to_i64_exact()
            .ok_or_else(|| "BigInt value out of i64 range".to_string());
    }
    Err("expected integer number or BigInt".to_string())
}

fn js_val_to_tky(
    vm: &Vm,
    val: Value,
    ty: u32,
    input_slabs: &[(Vec<u8>, TkyVal)],
) -> Result<TkyVal, String> {
    match ty {
        TKY_IBEX_TY_INT => Ok(tky_int(js_val_to_i64(vm, val)?)),
        TKY_IBEX_TY_BOOL => val
            .as_bool()
            .map(tky_bool)
            .ok_or_else(|| "expected boolean return value from TypeScript".to_string()),
        TKY_IBEX_TY_STRING => {
            let s = as_str_cow(vm, val)
                .ok_or_else(|| "expected string return value from TypeScript".to_string())?;
            Ok(unsafe { tky_make_str(&s) })
        }
        TKY_IBEX_TY_UNIT => Ok(tky_unit()),
        TKY_IBEX_TY_SLAB_INT => js_val_to_tky_slab(vm, val, input_slabs),
        _ => Err(format!("unsupported TypeScript FFI type tag {ty}")),
    }
}

// Both IBSL and BigInt64Array expose little-endian, potentially unaligned words.
fn copy_slab_words(words: &[[u8; 8]]) -> Result<TkyVal, String> {
    if words.len() > MAX_SLAB_ELEMENTS {
        return Err("Slab Int buffer exceeds the element limit".to_string());
    }
    let mut values = Vec::new();
    values
        .try_reserve_exact(words.len())
        .map_err(|_| "cannot allocate Slab Int buffer".to_string())?;
    for w in words {
        values.push(i64::from_le_bytes(*w));
    }
    // The runtime copies the slice before returning.
    Ok(unsafe { tky_slab_from_i64_slice(values.as_ptr(), values.len() as u64) })
}

fn js_val_to_tky_slab(
    vm: &Vm,
    val: Value,
    input_slabs: &[(Vec<u8>, TkyVal)],
) -> Result<TkyVal, String> {
    if let Some(ptr) = val.as_ptr().filter(|_| val.is_object()) {
        let raw = vm.heap.ptr_to_raw(ptr);
        let hdr = unsafe { &*(raw as *const ibex_heap::CellHeader) };
        match hdr.kind() {
            Some(CellKind::TypedArray) => {
                let ta = unsafe { &*(raw as *const TypedArrayCell) };
                if is_typed_array_detached(vm, ta) {
                    return Err("returned TypedArray is detached".to_string());
                }
                let byte_off = ta.byte_offset as usize;
                let byte_len = typed_array_effective_byte_len(vm, ta);
                let slice = unsafe {
                    vm.heap
                        .ept
                        .resolve_subslice(ta.ept_handle, EPT_KIND_BUFFER, byte_off, byte_len)
                }
                .ok_or_else(|| "returned TypedArray has no backing buffer".to_string())?;

                let ta_kind = ta.header.aux();

                // Full IBSL v1 buffer returned as Uint8Array (64-byte header + i64 payload)
                if ta_kind == TypedArrayKind::Uint8 as u16
                    && slice.len() >= 64
                    && &slice[24..28] == b"IBSL"
                {
                    let payload = &slice[64..];
                    if !payload.len().is_multiple_of(8) {
                        return Err("IBSL v1 payload length is not a multiple of 8".to_string());
                    }
                    let count = payload.len() / 8;
                    if slice[28..32] != 1u32.to_le_bytes()
                        || slice[32..40] != (count as u64).to_le_bytes()
                        || slice[40..48] != 8u64.to_le_bytes()
                    {
                        return Err("invalid returned IBSL v1 header".to_string());
                    }
                    for (snapshot, original) in input_slabs {
                        if snapshot.as_ptr() == slice.as_ptr() && snapshot.len() == slice.len() {
                            // The caller keeps the immutable source alive through conversion.
                            let source = unsafe {
                                std::slice::from_raw_parts(
                                    original.payload.obj.cast::<u8>().add(64),
                                    payload.len(),
                                )
                            };
                            if source == payload {
                                return Ok(unsafe { tky_retain(*original) });
                            }
                        }
                    }
                    return copy_slab_words(payload.as_chunks::<8>().0);
                }

                // BigInt64Array payload
                if ta_kind == TypedArrayKind::BigInt64 as u16 {
                    if !slice.len().is_multiple_of(8) {
                        return Err("BigInt64Array byte length is not a multiple of 8".to_string());
                    }
                    return copy_slab_words(slice.as_chunks::<8>().0);
                }

                return Err(format!(
                    "unsupported TypedArray kind {ta_kind} for Slab Int return"
                ));
            }
            Some(CellKind::Array) => {
                let len = array_len(vm, ptr) as usize;
                // A sparse array's logical length can far exceed its storage.
                if len > MAX_SLAB_ELEMENTS {
                    return Err("Slab Int array exceeds the element limit".to_string());
                }
                let mut elems = Vec::new();
                elems
                    .try_reserve_exact(len)
                    .map_err(|_| "cannot allocate Slab Int array".to_string())?;
                for i in 0..len {
                    let item = array_get(vm, ptr, i);
                    elems.push(js_val_to_i64(vm, item)?);
                }
                return Ok(unsafe { tky_slab_from_i64_slice(elems.as_ptr(), elems.len() as u64) });
            }
            _ => {}
        }
    }
    Err(
        "expected Uint8Array (IBSL v1), BigInt64Array, or Array<number> for Slab Int return"
            .to_string(),
    )
}

fn tky_val_to_js(vm: &mut Vm, val: TkyVal, ty: u32) -> Result<Value, String> {
    match ty {
        TKY_IBEX_TY_INT => {
            if val.tag != TKY_TAG_INT {
                return Err(format!("expected TkyVal Int tag, got {}", val.tag));
            }
            Ok(Value::from_f64(unsafe { val.payload.i64_val } as f64))
        }
        TKY_IBEX_TY_BOOL => {
            if val.tag != TKY_TAG_BOOL {
                return Err(format!("expected TkyVal Bool tag, got {}", val.tag));
            }
            Ok(Value::from_bool(unsafe { val.payload.bool_val }))
        }
        TKY_IBEX_TY_STRING => {
            if val.tag != TKY_TAG_OBJ {
                return Err(format!("expected TkyVal String object tag, got {}", val.tag));
            }
            let ptr = unsafe { tky_str_cstr(val) };
            let len = unsafe { tky_str_len(val) };
            let bytes = if ptr.is_null() || len == 0 {
                &[]
            } else {
                unsafe { core::slice::from_raw_parts(ptr.cast::<u8>(), len) }
            };
            let s = core::str::from_utf8(bytes).unwrap_or("");
            let s_ptr = vm
                .alloc_str(s)
                .map_err(|_| "Ibex VM OOM while allocating string".to_string())?;
            Ok(Value::from_string(s_ptr))
        }
        TKY_IBEX_TY_UNIT => {
            if val.tag != TKY_TAG_UNIT {
                return Err(format!("expected TkyVal Unit tag, got {}", val.tag));
            }
            Ok(Value::UNDEFINED)
        }
        _ => Err(format!("unsupported TypeScript FFI type tag {ty}")),
    }
}

fn dispatch_tky_builtin_op(
    vm: &mut Vm,
    _this: Value,
    args: &[Value],
    op_id: u16,
) -> Result<Value, Value> {
    let Some(active) = lookup_active_call(vm) else {
        return Err(throw_js_error(
            vm,
            "CapSec violation: builtin capability invoked outside active .tky call",
        ));
    };
    if active.is_terminated() {
        active.interrupt.request_abort();
        return Err(throw_js_error(vm, "execution terminated"));
    }
    match op_id {
        OP_BUILTIN_CLOCK_NOW_MS => {
            if !active.granted_clock {
                return Err(throw_js_error(
                    vm,
                    "CapSec violation: Clock capability not granted",
                ));
            }
            let now = unsafe { tky_clock_now_ms() };
            Ok(Value::from_f64(now as f64))
        }
        OP_BUILTIN_IO_PRINTLN => {
            if !active.granted_io {
                return Err(throw_js_error(
                    vm,
                    "CapSec violation: Io capability not granted",
                ));
            }
            let msg = args
                .first()
                .and_then(|v| as_str_cow(vm, *v))
                .map(|c| c.into_owned())
                .unwrap_or_default();
            unsafe {
                let s = tky_make_str(&msg);
                tky_io_println(s);
                tky_release(s);
            }
            Ok(Value::UNDEFINED)
        }
        _ => Err(throw_js_error(
            vm,
            "CapSec violation: unknown builtin capability operation",
        )),
    }
}

fn dispatch_tky_user_op(
    vm: &mut Vm,
    _this: Value,
    args: &[Value],
    op_id: u16,
) -> Result<Value, Value> {
    let Some(active) = lookup_active_call(vm) else {
        return Err(throw_js_error(
            vm,
            "CapSec violation: capability callback invoked outside active .tky call",
        ));
    };
    if active.is_terminated() {
        active.interrupt.request_abort();
        return Err(throw_js_error(vm, "execution terminated"));
    }
    let Some(op) = active.ops.get(op_id as usize) else {
        return Err(throw_js_error(
            vm,
            "CapSec violation: unknown capability operation",
        ));
    };

    let mut tky_args = Vec::with_capacity(op.param_tys.len());
    for (idx, &pty) in op.param_tys.iter().enumerate() {
        let js_arg = args.get(idx).copied().unwrap_or(Value::UNDEFINED);
        match js_val_to_tky(vm, js_arg, pty, &[]) {
            Ok(v) => tky_args.push(v),
            Err(e) => {
                for v in tky_args {
                    unsafe { tky_release(v) };
                }
                return Err(throw_js_error(
                    vm,
                    &format!("capability arg conversion failed: {e}"),
                ));
            }
        }
    }

    let closure = unsafe { tky_env_get_cap_op(active.env, op.cap_slot, op.op_idx) };
    let mut out = TkyOutcome { value: tky_unit() };
    let status = unsafe {
        tky_closure_call(
            active.ctx,
            active.env,
            closure,
            tky_args.len() as u32,
            if tky_args.is_empty() {
                core::ptr::null()
            } else {
                tky_args.as_ptr()
            },
            &mut out,
        )
    };
    unsafe { tky_release(closure) };
    for v in tky_args {
        unsafe { tky_release(v) };
    }

    if status == TKY_DONE_CANCELLED || status == TKY_DONE_EXIT {
        active.latch_terminal(status, out.value);
        return Err(throw_js_error(
            vm,
            "Tsukuyomi fiber terminated during capability call",
        ));
    }
    if status != TKY_DONE_OK {
        unsafe { tky_release(out.value) };
        return Err(throw_js_error(
            vm,
            "Tsukuyomi capability operation raised an error",
        ));
    }

    let js_res = tky_val_to_js(vm, out.value, op.ret_ty);
    unsafe { tky_release(out.value) };
    js_res.map_err(|e| throw_js_error(vm, &e))
}

fn get_prop_by_name(vm: &mut Vm, obj: Value, key: &str) -> Option<Value> {
    let saved = vm.push_root(obj);
    let result = match vm.try_intern_atom(key) {
        Ok(atom) => {
            let live_obj = vm.root_at(saved);
            get_prop_result(vm, live_obj, atom, None).ok()
        }
        Err(_) => None,
    };
    vm.pop_roots(saved);
    result
}

fn format_ibex_exception(vm: &mut Vm, exc: Value) -> String {
    let saved_exc = vm.push_root(exc);
    let out = {
        let live_exc = vm.root_at(saved_exc);
        if let Some(s) = as_str_cow(vm, live_exc) {
            s.into_owned()
        } else if live_exc.is_object() {
            let name = get_prop_by_name(vm, live_exc, "name")
                .and_then(|v| as_str_cow(vm, v).map(|c| c.into_owned()));
            let live_after_name = vm.root_at(saved_exc);
            let msg = get_prop_by_name(vm, live_after_name, "message")
                .and_then(|v| as_str_cow(vm, v).map(|c| c.into_owned()));
            match (name, msg) {
                (Some(n), Some(m)) if !m.is_empty() => format!("{n}: {m}"),
                (Some(n), _) => n,
                (None, Some(m)) => m,
                (None, None) => format!("JS exception (raw=0x{:x})", vm.root_at(saved_exc).raw()),
            }
        } else {
            format!("JS exception (raw=0x{:x})", live_exc.raw())
        }
    };
    vm.pop_roots(saved_exc);
    out
}

enum IbexCallOutcome {
    Ok(TkyVal),
    Err(String),
    Terminal(u32, TkyVal),
}

struct IbexCallRequest<'a> {
    ctx: *mut TkyFiberCtx,
    env: *const TkyEnv,
    filename: &'a str,
    ts_source: &'a str,
    export_name: &'a str,
    args: &'a [TkyVal],
    arg_tys: &'a [u32],
    ret_ty: u32,
    caps: &'a [TkyIbexCapDesc],
}

fn run_ibex_call(req: &IbexCallRequest<'_>) -> IbexCallOutcome {
    match run_ibex_call_inner(req) {
        Ok(outcome) => outcome,
        Err(msg) => IbexCallOutcome::Err(msg),
    }
}

fn run_ibex_call_inner(req: &IbexCallRequest<'_>) -> Result<IbexCallOutcome, String> {
    let ctx = req.ctx;
    let env = req.env;
    let filename = req.filename;
    let ts_source = req.ts_source;
    let export_name = req.export_name;
    let args = req.args;
    let arg_tys = req.arg_tys;
    let ret_ty = req.ret_ty;
    let caps = req.caps;
    let has_clock = caps.iter().any(|c| c.kind == TKY_IBEX_CAP_CLOCK);
    let has_io = caps.iter().any(|c| c.kind == TKY_IBEX_CAP_IO);

    // 1. Static Ibex CapSec admission + TypeScript -> .ibc compilation
    let mut admit = AdmitPolicy::strict_app();
    admit.granted.clock = has_clock;
    admit.granted.random = false;
    admit.granted.network = false;
    admit.granted.timers = false;

    let ibc = compile_source(
        ts_source,
        &CompileOptions {
            filename: filename.to_string(),
            is_typescript: true,
            return_module_namespace: true,
            admit_policy: Some(admit),
            ..Default::default()
        },
    )
    .map_err(|e| format!("Ibex CapSec/compile error: {e}"))?;

    // 2. Locked-down Ibex VM with explicit resource bounds and zero ambient authority
    let mut host_env = HostEnv::sandboxed(0);
    if has_clock {
        host_env.clock = HostClock::Callback(Arc::new(|| unsafe { tky_clock_now_ms() }));
    }
    let cfg = VmConfig {
        max_heap_bytes: IBEX_MAX_HEAP_BYTES,
        max_frames: IBEX_MAX_FRAMES,
        fuel_budget: IBEX_FUEL_BUDGET,
        lockdown: true,
        allow_eval: false,
        host_env,
        ..Default::default()
    };
    let mut vm = Box::new(Vm::new(cfg).map_err(|e| format!("Ibex VM init error: {e}"))?);
    let interrupt = InterruptHandle::new();
    vm.set_interrupt_handle(Some(interrupt.clone()));

    // 3. Register builtin and user capability dispatchers under separate native modules
    let builtin_mod_id = register_external_native(&mut vm, dispatch_tky_builtin_op);
    let user_mod_id = register_external_native(&mut vm, dispatch_tky_user_op);
    let mut registered_ops = Vec::new();

    for cap in caps {
        let cap_name = unsafe { cstr_to_str(cap.name) };
        let cap_obj = new_plain_object(&mut vm, 4)
            .map_err(|e| format!("failed to allocate capability object `{cap_name}`: {e}"))?;
        let saved_cap = vm.push_root(cap_obj);

        match cap.kind {
            TKY_IBEX_CAP_CLOCK => {
                let fn_ptr = alloc_external_native_method(
                    &mut vm,
                    "nowMs",
                    builtin_mod_id,
                    OP_BUILTIN_CLOCK_NOW_MS,
                )
                .map_err(|_| "Ibex VM OOM allocating Clock.nowMs".to_string())?;
                let saved_fn = vm.push_root(Value::from_object(fn_ptr));
                let cap_live = vm.root_at(saved_cap);
                let fn_live = vm.root_at(saved_fn);
                let res = set_plain_prop(&mut vm, cap_live, "nowMs", fn_live)
                    .map_err(|e| format!("failed to attach Clock.nowMs: {e}"));
                vm.pop_roots(saved_fn);
                res?;
            }
            TKY_IBEX_CAP_IO => {
                let fn_ptr = alloc_external_native_method(
                    &mut vm,
                    "println",
                    builtin_mod_id,
                    OP_BUILTIN_IO_PRINTLN,
                )
                .map_err(|_| "Ibex VM OOM allocating Io.println".to_string())?;
                let saved_fn = vm.push_root(Value::from_object(fn_ptr));
                let cap_live = vm.root_at(saved_cap);
                let fn_live = vm.root_at(saved_fn);
                let res = set_plain_prop(&mut vm, cap_live, "println", fn_live)
                    .map_err(|e| format!("failed to attach Io.println: {e}"));
                vm.pop_roots(saved_fn);
                res?;
            }
            TKY_IBEX_CAP_USER => {
                let op_slice = if cap.ops.is_null() || cap.op_count == 0 {
                    &[]
                } else {
                    unsafe { core::slice::from_raw_parts(cap.ops, cap.op_count as usize) }
                };
                for op in op_slice {
                    if registered_ops.len() >= MAX_USER_CAP_OPS {
                        vm.pop_roots(saved_cap);
                        return Err(format!(
                            "user capability operation count exceeds limit ({MAX_USER_CAP_OPS})"
                        ));
                    }
                    let dispatch_id = u16::try_from(registered_ops.len()).map_err(|_| {
                        "user capability operation ID overflows u16".to_string()
                    })?;
                    let op_name = unsafe { cstr_to_str(op.name) };
                    let param_tys = if op.param_tys.is_null() || op.param_count == 0 {
                        Vec::new()
                    } else {
                        unsafe {
                            core::slice::from_raw_parts(op.param_tys, op.param_count as usize)
                        }
                        .to_vec()
                    };
                    registered_ops.push(RegisteredCapOp {
                        cap_slot: cap.cap_slot,
                        op_idx: op.op_idx,
                        param_tys,
                        ret_ty: op.ret_ty,
                    });
                    let fn_ptr =
                        alloc_external_native_method(&mut vm, op_name, user_mod_id, dispatch_id)
                            .map_err(|_| format!("Ibex VM OOM allocating {cap_name}.{op_name}"))?;
                    let saved_fn = vm.push_root(Value::from_object(fn_ptr));
                    let cap_live = vm.root_at(saved_cap);
                    let fn_live = vm.root_at(saved_fn);
                    let res = set_plain_prop(&mut vm, cap_live, op_name, fn_live)
                        .map_err(|e| format!("failed to attach {cap_name}.{op_name}: {e}"));
                    vm.pop_roots(saved_fn);
                    res?;
                }
            }
            _ => {}
        }

        let cap_live = vm.root_at(saved_cap);
        vm.set_global(cap_name, cap_live)
            .map_err(|e| format!("failed to expose capability `{cap_name}`: {e}"))?;
        vm.pop_roots(saved_cap);
    }

    let active_ctx = Arc::new(ActiveCallCtx::new(
        ctx,
        env,
        registered_ops,
        has_clock,
        has_io,
        interrupt,
    ));
    let _guard = ActiveCallGuard::enter(vm_call_key(&vm), Arc::clone(&active_ctx));

    // 4. Execute module body to obtain exports namespace
    let run_res = vm.run_module(ibc);
    if let Some((term_status, term_val)) = active_ctx.take_terminal() {
        return Ok(IbexCallOutcome::Terminal(term_status, term_val));
    }
    let ns_val = run_res.map_err(|e| format!("Ibex module evaluation error: {e}"))?;
    let saved_ns = vm.push_root(ns_val);

    // 5. Look up exported function on module namespace (fallback to globalThis)
    let ns_live = vm.root_at(saved_ns);
    let func_val = get_prop_by_name(&mut vm, ns_live, export_name)
        .filter(|v| !v.is_undefined() && !v.is_null())
        .or_else(|| {
            let g = Value::from_object(vm.roots.intrinsics.global_obj);
            get_prop_by_name(&mut vm, g, export_name).filter(|v| !v.is_undefined() && !v.is_null())
        })
        .ok_or_else(|| {
            vm.pop_roots(saved_ns);
            format!("exported TypeScript function `{export_name}` not found in `{filename}`")
        })?;
    let saved_fn = vm.push_root(func_val);

    // Keep snapshots alive until the scope detaches the views and tokens drop.
    let mut input_slabs: Vec<(Vec<u8>, TkyVal)> = Vec::new();
    let mut native_tokens = Vec::new();
    let result = {
        let mut scope = DetachedBufferScope::new(&mut vm);
        let mut rooted_args = Vec::with_capacity(args.len());

        for (&arg_val, &arg_ty) in args.iter().zip(arg_tys.iter()) {
            let js_arg = if arg_ty == TKY_IBEX_TY_SLAB_INT {
                if arg_val.tag != TKY_TAG_OBJ {
                    return Err("expected Slab Int object argument".to_string());
                }
                let obj = unsafe { arg_val.payload.obj };
                if obj.is_null() || unsafe { (*obj).kind } != TKY_OBJ_SLAB {
                    return Err("invalid Slab Int object header".to_string());
                }
                let slab = unsafe { &*(obj as *const TkySlab) };
                if &slab.magic != b"IBSL" || slab.version != 1 || slab.elem_size != 8 {
                    return Err("invalid IBSL v1 Slab header".to_string());
                }
                let total_bytes = usize::try_from(slab.len)
                    .ok()
                    .and_then(|n| n.checked_mul(8))
                    .and_then(|n| n.checked_add(64))
                    .ok_or_else(|| "Slab byte length overflow".to_string())?;
                // Only serialize IBSL fields. Never expose runtime metadata or padding.
                let mut snapshot = Vec::new();
                snapshot
                    .try_reserve_exact(total_bytes)
                    .map_err(|_| "cannot allocate Slab snapshot".to_string())?;
                snapshot.resize(64, 0);
                snapshot[24..28].copy_from_slice(b"IBSL");
                snapshot[28..32].copy_from_slice(&slab.version.to_le_bytes());
                snapshot[32..40].copy_from_slice(&slab.len.to_le_bytes());
                snapshot[40..48].copy_from_slice(&slab.elem_size.to_le_bytes());
                snapshot.extend_from_slice(unsafe {
                    std::slice::from_raw_parts(obj.cast::<u8>().add(64), total_bytes - 64)
                });
                let raw_ptr = snapshot.as_mut_ptr();
                input_slabs.push((snapshot, arg_val));

                let (ab_ptr, token) =
                    unsafe { alloc_native_array_buffer(scope.vm(), raw_ptr, total_bytes) }
                        .map_err(|_| "Ibex VM OOM creating native ArrayBuffer".to_string())?;
                native_tokens.push(token);
                let ab_val = Value::from_object(ab_ptr);
                let saved_ab = scope.vm().push_root(ab_val);
                scope.track_array_buffer(ab_val);
                let ab_live_ptr = scope
                    .vm()
                    .root_at(saved_ab)
                    .as_ptr()
                    .ok_or_else(|| "rooted ArrayBuffer missing pointer".to_string())?;
                let ta_res = alloc_typed_array_view(
                    scope.vm(),
                    TypedArrayKind::Uint8,
                    ab_live_ptr,
                    0,
                    total_bytes,
                )
                .map_err(|_| {
                    "Ibex VM OOM creating Uint8Array view over IBSL v1 Slab".to_string()
                });
                scope.vm().pop_roots(saved_ab);
                Value::from_object(ta_res?)
            } else {
                tky_val_to_js(scope.vm(), arg_val, arg_ty)?
            };
            let root_idx = scope.vm().push_root(js_arg);
            rooted_args.push(root_idx);
        }

        let live_args: Vec<Value> = rooted_args
            .iter()
            .map(|&idx| scope.vm().root_at(idx))
            .collect();
        let func_live = scope.vm().root_at(saved_fn);
        let call_res = scope
            .vm()
            .call_value(func_live, Value::UNDEFINED, &live_args);

        let converted = if let Some((term_status, term_val)) = active_ctx.take_terminal() {
            Ok(IbexCallOutcome::Terminal(term_status, term_val))
        } else {
            match call_res {
                Ok(ret_val) => {
                    js_val_to_tky(scope.vm(), ret_val, ret_ty, &input_slabs).map(IbexCallOutcome::Ok)
                }
                Err(exc) => Ok(IbexCallOutcome::Err(format_ibex_exception(scope.vm(), exc))),
            }
        };

        if let Some(&first_root) = rooted_args.first() {
            scope.vm().pop_roots(first_root);
        }
        converted
        // `scope` drops here -> deterministically detaches all native ArrayBuffers!
    };
    drop(native_tokens);
    vm.pop_roots(saved_ns);
    result
}

/// Execute an exported TypeScript function inside a capability-sandboxed `expo/ibex` VM realm.
///
/// # Safety
/// All non-null C string pointers (`filename`, `ts_source`, `export_name`) must be valid
/// NUL-terminated UTF-8 strings. `argv`/`arg_tys` must point to at least `argc` elements when
/// `argc > 0`, `caps` must point to at least `cap_count` elements when `cap_count > 0`, and
/// `out` must be a valid writable pointer to a `TkyOutcome`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_ibex_call(
    ctx: *mut TkyFiberCtx,
    env: *const TkyEnv,
    filename: *const c_char,
    ts_source: *const c_char,
    export_name: *const c_char,
    argc: u32,
    argv: *const TkyVal,
    arg_tys: *const u32,
    ret_ty: u32,
    cap_count: u32,
    caps: *const TkyIbexCapDesc,
    ts_eval_error_tag: u32,
    out: *mut TkyOutcome,
) -> u32 {
    if out.is_null() {
        return TKY_DONE_ERR;
    }
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let fname = unsafe { cstr_to_str(filename) };
        let source = unsafe { cstr_to_str(ts_source) };
        let exp_name = unsafe { cstr_to_str(export_name) };
        let args_slice = if argv.is_null() || argc == 0 {
            &[]
        } else {
            unsafe { core::slice::from_raw_parts(argv, argc as usize) }
        };
        let tys_slice = if arg_tys.is_null() || argc == 0 {
            &[]
        } else {
            unsafe { core::slice::from_raw_parts(arg_tys, argc as usize) }
        };
        let caps_slice = if caps.is_null() || cap_count == 0 {
            &[]
        } else {
            unsafe { core::slice::from_raw_parts(caps, cap_count as usize) }
        };

        let req = IbexCallRequest {
            ctx,
            env,
            filename: fname,
            ts_source: source,
            export_name: exp_name,
            args: args_slice,
            arg_tys: tys_slice,
            ret_ty,
            caps: caps_slice,
        };

        match run_ibex_call(&req) {
            IbexCallOutcome::Ok(val) => {
                unsafe {
                    (*out).value = val;
                }
                TKY_DONE_OK
            }
            IbexCallOutcome::Terminal(status, val) => {
                unsafe {
                    (*out).value = val;
                }
                status
            }
            IbexCallOutcome::Err(msg) => {
                unsafe {
                    (*out).value = tky_make_ts_error(ts_eval_error_tag, &msg);
                }
                TKY_DONE_ERR
            }
        }
    }));
    match outcome {
        Ok(status) => status,
        Err(_) => {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| unsafe {
                (*out).value = tky_make_ts_error(
                    ts_eval_error_tag,
                    "internal panic caught in tky-ibex-bridge",
                );
            }));
            TKY_DONE_ERR
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ptr::{null, null_mut};
    unsafe extern "C" {
        fn tky_live_allocations() -> i64;
    }

    fn expect_ok(outcome: IbexCallOutcome) -> TkyVal {
        match outcome {
            IbexCallOutcome::Ok(v) => v,
            IbexCallOutcome::Err(e) => panic!("expected ok, got err: {e}"),
            IbexCallOutcome::Terminal(s, v) => {
                unsafe { tky_release(v) };
                panic!("expected ok, got terminal status {s}");
            }
        }
    }

    fn expect_err(outcome: IbexCallOutcome) -> String {
        match outcome {
            IbexCallOutcome::Err(e) => e,
            IbexCallOutcome::Ok(v) => {
                unsafe { tky_release(v) };
                panic!("expected err, got ok");
            }
            IbexCallOutcome::Terminal(s, v) => {
                unsafe { tky_release(v) };
                panic!("expected err, got terminal status {s}");
            }
        }
    }

    #[test]
    fn nested_calls_restore_the_outer_capabilities_on_error() {
        let outer = Arc::new(ActiveCallCtx::new(
            null_mut(),
            null(),
            vec![],
            false,
            false,
            InterruptHandle::new(),
        ));
        let outer_key = 0xdead_beef_usize;
        {
            let _guard = ActiveCallGuard::enter(outer_key, Arc::clone(&outer));
            let result = run_ibex_call(&IbexCallRequest {
                ctx: null_mut(),
                env: null(),
                filename: "nested.ts",
                ts_source: "export function fail() { throw 'nested'; }",
                export_name: "fail",
                args: &[],
                arg_tys: &[],
                ret_ty: TKY_IBEX_TY_UNIT,
                caps: &[],
            });
            assert!(expect_err(result).contains("nested"));
            let guard = active_calls().lock().unwrap();
            assert!(Arc::ptr_eq(guard.get(&outer_key).unwrap(), &outer));
        }
        assert!(!active_calls().lock().unwrap().contains_key(&outer_key));
    }

    #[test]
    fn scalar_arguments_and_conversion_failures() {
        let call = |ts_source: &str, ret_ty| {
            run_ibex_call(&IbexCallRequest {
                ctx: null_mut(),
                env: null(),
                filename: "scalar.ts",
                ts_source,
                export_name: "convert",
                args: &[tky_int(-42), tky_bool(true), tky_unit()],
                arg_tys: &[TKY_IBEX_TY_INT, TKY_IBEX_TY_BOOL, TKY_IBEX_TY_UNIT],
                ret_ty,
                caps: &[],
            })
        };
        let result = expect_ok(call(
            "export function convert(n, b, u) { return b && u === undefined ? n : 0; }",
            TKY_IBEX_TY_INT,
        ));
        assert_eq!(result.tag, TKY_TAG_INT);
        assert_eq!(unsafe { result.payload.i64_val }, -42);
        let result = expect_ok(call(
            "export function convert(n, b) { return b && n < 0; }",
            TKY_IBEX_TY_BOOL,
        ));
        assert_eq!(result.tag, TKY_TAG_BOOL);
        assert!(unsafe { result.payload.bool_val });
        for (source, ty, error) in [
            (
                "export function convert() { return 1 / 0; }",
                TKY_IBEX_TY_INT,
                "expected finite",
            ),
            (
                "export function convert() { return 9223372036854775808n; }",
                TKY_IBEX_TY_INT,
                "out of i64 range",
            ),
            (
                "export function convert() { return 1n << 100000n; }",
                TKY_IBEX_TY_INT,
                "out of i64 range",
            ),
            (
                "export function convert() { return 1; }",
                TKY_IBEX_TY_BOOL,
                "expected boolean",
            ),
            (
                "export function convert() { return 1; }",
                99,
                "unsupported TypeScript FFI type tag",
            ),
            (
                "export function convert() { return false; }",
                TKY_IBEX_TY_STRING,
                "expected string",
            ),
            (
                "export function convert() { return [1, false]; }",
                TKY_IBEX_TY_SLAB_INT,
                "expected integer",
            ),
            (
                "export function convert( {",
                TKY_IBEX_TY_UNIT,
                "compile error",
            ),
        ] {
            let message = expect_err(call(source, ty));
            assert!(message.contains(error), "{message}");
        }
    }

    #[test]
    fn enforces_user_cap_op_limit_and_allocating_exception_getter() {
        let mut op_descs = Vec::with_capacity(MAX_USER_CAP_OPS + 1);
        for i in 0..=MAX_USER_CAP_OPS {
            op_descs.push(TkyIbexCapOpDesc {
                name: c"noop".as_ptr(),
                op_idx: i as u32,
                param_count: 0,
                param_tys: null(),
                ret_ty: TKY_IBEX_TY_UNIT,
            });
        }
        let cap = TkyIbexCapDesc {
            name: c"Flood".as_ptr(),
            kind: TKY_IBEX_CAP_USER,
            cap_slot: 0,
            op_count: op_descs.len() as u32,
            ops: op_descs.as_ptr(),
        };
        let err = expect_err(run_ibex_call(&IbexCallRequest {
            ctx: null_mut(),
            env: null(),
            filename: "cap_limit.ts",
            ts_source: "export function f() { return 0; }",
            export_name: "f",
            args: &[],
            arg_tys: &[],
            ret_ty: TKY_IBEX_TY_INT,
            caps: &[cap],
        }));
        assert!(err.contains("limit"), "{err}");

        let getter_err = expect_err(run_ibex_call(&IbexCallRequest {
            ctx: null_mut(),
            env: null(),
            filename: "exc_getter.ts",
            ts_source: "export function f() { throw { get name() { let a = []; for (let i = 0; i < 200; i++) a.push({i}); return 'Boom'; }, get message() { return 'gc'; } }; }",
            export_name: "f",
            args: &[],
            arg_tys: &[],
            ret_ty: TKY_IBEX_TY_UNIT,
            caps: &[],
        }));
        assert!(getter_err.contains("Boom"), "{getter_err}");
    }

    #[test]
    fn binds_clock_io_and_typed_capability_methods_for_one_call() {
        let op = TkyIbexCapOpDesc {
            name: c"read".as_ptr(),
            op_idx: 0,
            param_count: 1,
            param_tys: &TKY_IBEX_TY_INT,
            ret_ty: TKY_IBEX_TY_BOOL,
        };
        let builtin = |name: &CStr, kind| TkyIbexCapDesc {
            name: name.as_ptr(),
            kind,
            cap_slot: 0,
            op_count: 0,
            ops: null(),
        };
        let caps = [
            builtin(c"Clock", TKY_IBEX_CAP_CLOCK),
            builtin(c"Io", TKY_IBEX_CAP_IO),
            TkyIbexCapDesc {
                name: c"Data".as_ptr(),
                kind: TKY_IBEX_CAP_USER,
                cap_slot: 0,
                op_count: 1,
                ops: &op,
            },
        ];
        let mut out = TkyOutcome { value: tky_unit() };
        let status = unsafe {
            tky_ibex_call(
                null_mut(), null(), c"clock.ts".as_ptr(),
                c"export function check() { return Clock.nowMs() >= 0 && typeof Io.println === 'function' && typeof Data.read === 'function'; }".as_ptr(),
                c"check".as_ptr(), 0, null(), null(), TKY_IBEX_TY_BOOL,
                caps.len() as u32, caps.as_ptr(), 1234, &mut out,
            )
        };
        assert_eq!(status, TKY_DONE_OK);
        assert_eq!(out.value.tag, TKY_TAG_BOOL);
        assert!(unsafe { out.value.payload.bool_val });
        let current_thread = std::thread::current().id();
        assert!(ACTIVE_CALLS.get().is_none_or(|m| {
            m.lock()
                .unwrap()
                .values()
                .all(|ctx| ctx.owner_thread != current_thread)
        }));
    }

    #[test]
    fn sparse_array_is_rejected_before_element_conversion() {
        let result = run_ibex_call(&IbexCallRequest {
            ctx: null_mut(),
            env: null(),
            filename: "test.ts",
            ts_source: "export function sparse() { const a = [1]; a.length = 1048577; return a; }",
            export_name: "sparse",
            args: &[],
            arg_tys: &[],
            ret_ty: TKY_IBEX_TY_SLAB_INT,
            caps: &[],
        });
        match result {
            IbexCallOutcome::Err(msg) => {
                assert_eq!(msg, "Slab Int array exceeds the element limit");
            }
            _ => panic!("expected error for sparse array"),
        }
    }

    #[test]
    fn identity_retains_returned_slab_and_errors_release_their_messages() {
        let words = [i64::MIN, 42, i64::MAX];
        let before = unsafe { tky_live_allocations() };
        let slab = unsafe { tky_slab_from_i64_slice(words.as_ptr(), words.len() as u64) };
        let call = |source: &CStr, out: &mut TkyOutcome| unsafe {
            tky_ibex_call(
                null_mut(),
                null(),
                c"test.ts".as_ptr(),
                source.as_ptr(),
                c"identity".as_ptr(),
                1,
                &slab,
                &TKY_IBEX_TY_SLAB_INT,
                TKY_IBEX_TY_SLAB_INT,
                0,
                null(),
                1234,
                out,
            )
        };
        let mut out = TkyOutcome { value: tky_unit() };
        for source in [
            c"export function identity(x: Uint8Array) { x[32] = 0; return x; }",
            c"export function identity(x: Uint8Array) { x[28] = 2; return x; }",
            c"export function identity(x: Uint8Array) { x[40] = 4; return x; }",
            c"export function identity(x: Uint8Array) { return x.subarray(0, 65); }",
            c"export function identity(x: Uint8Array) { return x.subarray(0, 63); }",
            c"export function other() {}",
            c"export function identity(x: Uint8Array) { throw new Error('failed'); }",
            c"export function identity(x: Uint8Array) { return 42; }",
        ] {
            assert_eq!(call(source, &mut out), TKY_DONE_ERR);
            assert_eq!(out.value.tag, TKY_TAG_OBJ);
            unsafe {
                let obj = &*out.value.payload.obj;
                assert_eq!((obj.kind, obj.tag), (TKY_OBJ_ERROR, 1234));
                tky_release(out.value);
                assert_eq!(tky_live_allocations(), before + 1);
            }
        }
        for source in [
            c"export function identity() { return [-7, 0, 42]; }",
            c"export function identity() { return new BigInt64Array([-7n, 0n, 42n]); }",
        ] {
            assert_eq!(call(source, &mut out), TKY_DONE_OK);
            assert_eq!(out.value.tag, TKY_TAG_OBJ);
            unsafe {
                let returned = &*out.value.payload.obj.cast::<TkySlab>();
                assert_eq!(returned.len, 3);
                assert_eq!(
                    std::slice::from_raw_parts(out.value.payload.obj.cast::<i64>().add(8), 3),
                    &[-7, 0, 42]
                );
                tky_release(out.value);
                assert_eq!(tky_live_allocations(), before + 1);
            }
        }
        assert_eq!(call(c"export function identity(x: Uint8Array) { if (x[0] !== 0 || x[8] !== 0) throw new Error('metadata'); x[0] = 5; x[72] = 7; return x; }", &mut out), TKY_DONE_OK);
        unsafe {
            assert_ne!(out.value.payload.obj, slab.payload.obj);
            assert_eq!(*out.value.payload.obj.cast::<i64>().add(9), 7);
            assert_eq!(*slab.payload.obj.cast::<i64>().add(9), 42);
            tky_release(out.value);
        }
        assert_eq!(
            call(
                c"export function identity(x: Uint8Array) { return x; }",
                &mut out
            ),
            TKY_DONE_OK
        );
        assert_eq!(out.value.tag, TKY_TAG_OBJ);
        unsafe {
            assert_eq!(out.value.payload.obj, slab.payload.obj);
            tky_release(slab);
            assert_eq!(tky_live_allocations(), before + 1);
            tky_release(out.value);
            assert_eq!(tky_live_allocations(), before);
        }
    }

    #[test]
    fn retain_and_release_skip_immortal_objects() {
        #[repr(C)]
        struct ImmortalFixture {
            meta: [u8; TKY_OBJ_META_BYTES],
            hdr: TkyObjHeader,
        }
        assert_eq!(
            core::mem::offset_of!(ImmortalFixture, hdr),
            TKY_OBJ_META_BYTES
        );
        let mut fixture = ImmortalFixture {
            meta: [TKY_SHARED_IMMORTAL, 0, TKY_OBJ_META_BYTES as u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
            hdr: TkyObjHeader {
                rc: 1,
                kind: 0,
                tag: 0,
                drop_fn: core::ptr::null(),
            },
        };
        let val = TkyVal {
            tag: TKY_TAG_OBJ,
            pad: 0,
            payload: TkyValPayload {
                obj: core::ptr::addr_of_mut!(fixture.hdr),
            },
        };
        unsafe {
            let retained = tky_retain(val);
            assert_eq!(retained.payload.obj, core::ptr::addr_of_mut!(fixture.hdr));
            assert_eq!(fixture.hdr.rc, 1);
            tky_release(val);
            assert_eq!(fixture.hdr.rc, 1);
        }
    }
}
