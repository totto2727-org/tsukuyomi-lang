use serde_json::{Value as JsonValue, json};
use wasmtime::{AsContext, AsContextMut, Memory, StoreContextMut, TypedFunc};

use crate::engine::BridgeError;

pub const TKY_DONE_OK: i32 = 0;
pub const TKY_DONE_ERR: i32 = 1;
pub const TKY_DONE_CANCELLED: i32 = 2;
pub const TKY_DONE_EXIT: i32 = 3;

pub const TKY_TAG_UNIT: u32 = 0;
pub const TKY_TAG_INT: u32 = 1;
pub const TKY_TAG_BOOL: u32 = 2;
pub const TKY_TAG_OBJ: u32 = 3;

pub const TKY_OBJ_STRING: u32 = 1;
pub const TKY_OBJ_RECORD: u32 = 2;
pub const TKY_OBJ_ADT: u32 = 3;
pub const TKY_OBJ_TUPLE: u32 = 4;
pub const TKY_OBJ_LIST: u32 = 5;
pub const TKY_OBJ_ERROR: u32 = 8;
pub const TKY_OBJ_ARRAY: u32 = 19;
pub const TKY_OBJ_MUTABLE_BUFFER: u32 = 25;

pub const TKY_ERR_IO: u32 = 900_002;
pub const TKY_ERR_TIMEOUT: u32 = 900_004;

pub const TKY_CTX_CANCELLED_OFFSET: usize = 4;

#[derive(Debug, Clone, Copy)]
pub struct TkyVal {
    pub tag: u32,
    pub val: i64,
}

pub type RunThunkFn = TypedFunc<(i32, i32, i32, i64, i32), i32>;
pub type BoxNewFn = TypedFunc<(i32, i32, i32, i32), i32>;
pub type BoxGetFn = TypedFunc<(i32, i64, i32, i32), ()>;

#[derive(Clone)]
pub struct TkyExports {
    pub memory: Memory,
    pub live_allocations: Option<TypedFunc<(), i64>>,
    pub alloc_raw: Option<TypedFunc<(i32, i32), i32>>,
    pub free_raw: Option<TypedFunc<i32, ()>>,
    pub retain: Option<TypedFunc<(i32, i64), ()>>,
    pub release: Option<TypedFunc<(i32, i64), ()>>,
    pub fiber_ctx_new: Option<TypedFunc<(), i32>>,
    pub fiber_ctx_free: Option<TypedFunc<i32, ()>>,
    pub env_new: Option<TypedFunc<(), i32>>,
    pub env_clone: Option<TypedFunc<i32, i32>>,
    pub env_free: Option<TypedFunc<i32, ()>>,
    pub run_thunk: Option<RunThunkFn>,
    pub str_new: Option<TypedFunc<(i32, i32), i32>>,
    pub box_new: Option<BoxNewFn>,
    pub box_get: Option<BoxGetFn>,
    pub make_fiber_handle: Option<TypedFunc<i32, i32>>,
    pub arr_alloc: Option<TypedFunc<(i32, i32), i32>>,
    pub mut_buf_new: Option<TypedFunc<i32, i32>>,
}

impl TkyExports {
    pub fn from_instance<T: 'static>(
        store: &mut StoreContextMut<'_, T>,
        instance: &wasmtime::Instance,
    ) -> Result<Self, BridgeError> {
        let memory = instance
            .get_memory(store.as_context_mut(), "memory")
            .ok_or_else(|| BridgeError::compile_error("wasm module does not export `memory`"))?;
        Ok(Self {
            memory,
            live_allocations: instance
                .get_typed_func(store.as_context_mut(), "tky_live_allocations")
                .ok(),
            alloc_raw: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_alloc_raw")
                .ok(),
            free_raw: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_free_raw")
                .ok(),
            retain: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_retain")
                .ok(),
            release: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_release")
                .ok(),
            fiber_ctx_new: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_fiber_ctx_new")
                .ok(),
            fiber_ctx_free: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_fiber_ctx_free")
                .ok(),
            env_new: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_env_new")
                .ok(),
            env_clone: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_env_clone")
                .ok(),
            env_free: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_env_free")
                .ok(),
            run_thunk: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_run_thunk")
                .ok(),
            str_new: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_str_new")
                .ok(),
            box_new: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_box_new")
                .ok(),
            box_get: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_box_get")
                .ok(),
            make_fiber_handle: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_make_fiber_handle")
                .ok(),
            arr_alloc: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_arr_alloc")
                .ok(),
            mut_buf_new: instance
                .get_typed_func(store.as_context_mut(), "tky_wasm_mut_buf_new")
                .ok(),
        })
    }

    pub fn require_alloc_raw(&self) -> Result<TypedFunc<(i32, i32), i32>, BridgeError> {
        self.alloc_raw
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_alloc_raw`"))
    }

    pub fn require_free_raw(&self) -> Result<TypedFunc<i32, ()>, BridgeError> {
        self.free_raw
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_free_raw`"))
    }

    pub fn require_retain(&self) -> Result<TypedFunc<(i32, i64), ()>, BridgeError> {
        self.retain
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_retain`"))
    }

    pub fn require_release(&self) -> Result<TypedFunc<(i32, i64), ()>, BridgeError> {
        self.release
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_release`"))
    }

    pub fn require_str_new(&self) -> Result<TypedFunc<(i32, i32), i32>, BridgeError> {
        self.str_new
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_str_new`"))
    }

    pub fn require_box_new(&self) -> Result<BoxNewFn, BridgeError> {
        self.box_new
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_box_new`"))
    }

    pub fn require_box_get(&self) -> Result<BoxGetFn, BridgeError> {
        self.box_get
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_box_get`"))
    }

    pub fn require_fiber_ctx_new(&self) -> Result<TypedFunc<(), i32>, BridgeError> {
        self.fiber_ctx_new
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_fiber_ctx_new`"))
    }

    pub fn require_fiber_ctx_free(&self) -> Result<TypedFunc<i32, ()>, BridgeError> {
        self.fiber_ctx_free
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_fiber_ctx_free`"))
    }

    pub fn require_env_new(&self) -> Result<TypedFunc<(), i32>, BridgeError> {
        self.env_new
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_env_new`"))
    }

    pub fn require_env_clone(&self) -> Result<TypedFunc<i32, i32>, BridgeError> {
        self.env_clone
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_env_clone`"))
    }

    pub fn require_env_free(&self) -> Result<TypedFunc<i32, ()>, BridgeError> {
        self.env_free
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_env_free`"))
    }

    pub fn require_run_thunk(&self) -> Result<RunThunkFn, BridgeError> {
        self.run_thunk
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_run_thunk`"))
    }

    pub fn require_make_fiber_handle(&self) -> Result<TypedFunc<i32, i32>, BridgeError> {
        self.make_fiber_handle.clone().ok_or_else(|| {
            BridgeError::compile_error("missing export `tky_wasm_make_fiber_handle`")
        })
    }

    pub fn require_arr_alloc(&self) -> Result<TypedFunc<(i32, i32), i32>, BridgeError> {
        self.arr_alloc
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_arr_alloc`"))
    }

    pub fn require_mut_buf_new(&self) -> Result<TypedFunc<i32, i32>, BridgeError> {
        self.mut_buf_new
            .clone()
            .ok_or_else(|| BridgeError::compile_error("missing export `tky_wasm_mut_buf_new`"))
    }
}

pub fn read_u32_le<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    ptr: u32,
) -> Result<u32, BridgeError> {
    let data = memory.data(store.as_context());
    let start = ptr as usize;
    let end = start
        .checked_add(4)
        .ok_or_else(|| BridgeError::runtime_trap("linear memory read overflow"))?;
    let slice = data
        .get(start..end)
        .ok_or_else(|| BridgeError::runtime_trap(format!("out-of-bounds u32 read at {ptr}")))?;
    let mut buf = [0u8; 4];
    buf.copy_from_slice(slice);
    Ok(u32::from_le_bytes(buf))
}

pub fn read_i32_le<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    ptr: u32,
) -> Result<i32, BridgeError> {
    Ok(read_u32_le(store.as_context(), memory, ptr)? as i32)
}

pub fn read_i64_le<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    ptr: u32,
) -> Result<i64, BridgeError> {
    let data = memory.data(store.as_context());
    let start = ptr as usize;
    let end = start
        .checked_add(8)
        .ok_or_else(|| BridgeError::runtime_trap("linear memory read overflow"))?;
    let slice = data
        .get(start..end)
        .ok_or_else(|| BridgeError::runtime_trap(format!("out-of-bounds i64 read at {ptr}")))?;
    let mut buf = [0u8; 8];
    buf.copy_from_slice(slice);
    Ok(i64::from_le_bytes(buf))
}

pub fn write_u32_le<T: 'static>(
    store: &mut StoreContextMut<'_, T>,
    memory: Memory,
    ptr: u32,
    val: u32,
) -> Result<(), BridgeError> {
    let data = memory.data_mut(store.as_context_mut());
    let start = ptr as usize;
    let end = start
        .checked_add(4)
        .ok_or_else(|| BridgeError::runtime_trap("linear memory write overflow"))?;
    let slice = data
        .get_mut(start..end)
        .ok_or_else(|| BridgeError::runtime_trap(format!("out-of-bounds u32 write at {ptr}")))?;
    slice.copy_from_slice(&val.to_le_bytes());
    Ok(())
}

pub fn write_i64_le<T: 'static>(
    store: &mut StoreContextMut<'_, T>,
    memory: Memory,
    ptr: u32,
    val: i64,
) -> Result<(), BridgeError> {
    let data = memory.data_mut(store.as_context_mut());
    let start = ptr as usize;
    let end = start
        .checked_add(8)
        .ok_or_else(|| BridgeError::runtime_trap("linear memory write overflow"))?;
    let slice = data
        .get_mut(start..end)
        .ok_or_else(|| BridgeError::runtime_trap(format!("out-of-bounds i64 write at {ptr}")))?;
    slice.copy_from_slice(&val.to_le_bytes());
    Ok(())
}

pub fn read_wasm_bytes<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    ptr: u32,
    len: u32,
) -> Result<Vec<u8>, BridgeError> {
    if len == 0 {
        return Ok(Vec::new());
    }
    let data = memory.data(store.as_context());
    let start = ptr as usize;
    let end = start
        .checked_add(len as usize)
        .ok_or_else(|| BridgeError::runtime_trap("linear memory slice overflow"))?;
    let slice = data
        .get(start..end)
        .ok_or_else(|| BridgeError::runtime_trap(format!("out-of-bounds read at {ptr}+{len}")))?;
    Ok(slice.to_vec())
}

pub fn write_wasm_bytes<T: 'static>(
    store: &mut StoreContextMut<'_, T>,
    memory: Memory,
    ptr: u32,
    bytes: &[u8],
) -> Result<(), BridgeError> {
    if bytes.is_empty() {
        return Ok(());
    }
    let data = memory.data_mut(store.as_context_mut());
    let start = ptr as usize;
    let end = start
        .checked_add(bytes.len())
        .ok_or_else(|| BridgeError::runtime_trap("linear memory write overflow"))?;
    let slice = data.get_mut(start..end).ok_or_else(|| {
        BridgeError::runtime_trap(format!("out-of-bounds write at {ptr}+{}", bytes.len()))
    })?;
    slice.copy_from_slice(bytes);
    Ok(())
}

pub fn read_wasm_str<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    ptr: u32,
    len: u32,
) -> Result<String, BridgeError> {
    let bytes = read_wasm_bytes(store.as_context(), memory, ptr, len)?;
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

pub fn read_str_obj<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    obj_ptr: u32,
) -> Result<String, BridgeError> {
    let len = read_u32_le(store.as_context(), memory, offset(obj_ptr, 16)?)?;
    read_wasm_str(store.as_context(), memory, offset(obj_ptr, 20)?, len)
}

pub fn read_mutable_buffer_bytes<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    buf_ptr: u32,
) -> Result<Vec<u8>, BridgeError> {
    if buf_ptr == 0 {
        return Ok(Vec::new());
    }
    let len = read_u32_le(store.as_context(), memory, offset(buf_ptr, 16)?)?;
    let data_ptr = read_u32_le(store.as_context(), memory, offset(buf_ptr, 24)?)?;
    if len == 0 || data_ptr == 0 {
        return Ok(Vec::new());
    }
    read_wasm_bytes(store.as_context(), memory, data_ptr, len)
}

pub fn read_val<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    ptr: u32,
) -> Result<TkyVal, BridgeError> {
    let tag = read_u32_le(store.as_context(), memory, ptr)?;
    let val = read_i64_le(store.as_context(), memory, offset(ptr, 8)?)?;
    Ok(TkyVal { tag, val })
}

pub fn write_val<T: 'static>(
    store: &mut StoreContextMut<'_, T>,
    memory: Memory,
    ptr: u32,
    v: TkyVal,
) -> Result<(), BridgeError> {
    write_u32_le(store, memory, ptr, v.tag)?;
    write_u32_le(store, memory, offset(ptr, 4)?, 0)?;
    write_i64_le(store, memory, offset(ptr, 8)?, v.val)?;
    Ok(())
}

pub fn is_ctx_cancelled<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    ctx_ptr: u32,
) -> Result<bool, BridgeError> {
    if ctx_ptr == 0 {
        return Ok(false);
    }
    let flag = read_i32_le(
        store.as_context(),
        memory,
        offset(ctx_ptr, TKY_CTX_CANCELLED_OFFSET as u32)?,
    )?;
    Ok(flag != 0)
}

pub async fn alloc_wasm_str_bytes<T: Send + 'static>(
    store: &mut StoreContextMut<'_, T>,
    rt: &TkyExports,
    bytes: &[u8],
) -> Result<u32, BridgeError> {
    let alloc_raw = rt.require_alloc_raw()?;
    let free_raw = rt.require_free_raw()?;
    let str_new = rt.require_str_new()?;
    let raw_size = i32::try_from(bytes.len().max(1))
        .map_err(|_| BridgeError::runtime_trap("string too large for wasm32"))?;
    let len_i32 = i32::try_from(bytes.len())
        .map_err(|_| BridgeError::runtime_trap("string too large for wasm32"))?;
    let tmp = alloc_raw
        .call_async(store.as_context_mut(), (raw_size, 8))
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_alloc_raw trapped: {e}")))?;
    if !bytes.is_empty() {
        write_wasm_bytes(store, rt.memory, tmp as u32, bytes)?;
    }
    let obj_ptr = str_new
        .call_async(store.as_context_mut(), (tmp, len_i32))
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_str_new trapped: {e}")))?;
    free_raw
        .call_async(store.as_context_mut(), tmp)
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_free_raw trapped: {e}")))?;
    Ok(obj_ptr as u32)
}

pub async fn alloc_wasm_mut_buf_bytes<T: Send + 'static>(
    store: &mut StoreContextMut<'_, T>,
    rt: &TkyExports,
    bytes: &[u8],
) -> Result<u32, BridgeError> {
    let mut_buf_new = rt.require_mut_buf_new()?;
    let len_i32 = i32::try_from(bytes.len())
        .map_err(|_| BridgeError::runtime_trap("buffer too large for wasm32"))?;
    let buf_ptr = mut_buf_new
        .call_async(store.as_context_mut(), len_i32)
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_mut_buf_new trapped: {e}")))?
        as u32;
    if !bytes.is_empty() {
        let data_ptr = read_u32_le(store.as_context(), rt.memory, offset(buf_ptr, 24)?)?;
        write_wasm_bytes(store, rt.memory, data_ptr, bytes)?;
    }
    write_u32_le(store, rt.memory, offset(buf_ptr, 16)?, len_i32 as u32)?;
    Ok(buf_ptr)
}

pub fn crypto_bytes<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    ptr: u32,
) -> Result<Vec<u8>, BridgeError> {
    let invalid = || BridgeError::runtime_trap("invalid crypto byte array");
    if read_u32_le(store.as_context(), memory, offset(ptr, 8)?)? != TKY_OBJ_ARRAY {
        return Err(invalid());
    }
    let len = read_u32_le(store.as_context(), memory, offset(ptr, 16)?)?;
    let data = read_u32_le(store.as_context(), memory, offset(ptr, 24)?)?;
    let end = offset(data, len.checked_mul(16).ok_or_else(invalid)?)?;
    if end as usize > memory.data_size(store.as_context()) {
        return Err(invalid());
    }
    (0..len)
        .map(|i| {
            let v = read_val(store.as_context(), memory, data + i * 16)?;
            if v.tag != TKY_TAG_INT {
                return Err(invalid());
            }
            u8::try_from(v.val).map_err(|_| invalid())
        })
        .collect()
}

pub async fn encode_i64_array<T: Send + 'static>(
    store: &mut StoreContextMut<'_, T>,
    rt: &TkyExports,
    items: &[i64],
) -> Result<u32, BridgeError> {
    let arr_alloc = rt.require_arr_alloc()?;
    let len_i32 = i32::try_from(items.len())
        .map_err(|_| BridgeError::runtime_trap("array too large for wasm32"))?;
    let arr_ptr = arr_alloc
        .call_async(store.as_context_mut(), (TKY_OBJ_ARRAY as i32, len_i32))
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_arr_alloc trapped: {e}")))?
        as u32;
    if !items.is_empty() {
        let data_ptr = read_u32_le(store.as_context(), rt.memory, offset(arr_ptr, 24)?)?;
        for (idx, &item) in items.iter().enumerate() {
            write_val(
                store,
                rt.memory,
                data_ptr.wrapping_add((idx * 16) as u32),
                TkyVal {
                    tag: TKY_TAG_INT,
                    val: item,
                },
            )?;
        }
    }
    write_u32_le(store, rt.memory, offset(arr_ptr, 16)?, len_i32 as u32)?;
    Ok(arr_ptr)
}

pub async fn encode_str_array<T: Send + 'static>(
    store: &mut StoreContextMut<'_, T>,
    rt: &TkyExports,
    items: &[String],
) -> Result<u32, BridgeError> {
    let arr_alloc = rt.require_arr_alloc()?;
    let mut encoded = Vec::with_capacity(items.len());
    for item in items {
        encoded.push(alloc_wasm_str_bytes(store, rt, item.as_bytes()).await?);
    }
    let len_i32 = i32::try_from(encoded.len())
        .map_err(|_| BridgeError::runtime_trap("array too large for wasm32"))?;
    let arr_ptr = arr_alloc
        .call_async(store.as_context_mut(), (TKY_OBJ_ARRAY as i32, len_i32))
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_arr_alloc trapped: {e}")))?
        as u32;
    if !encoded.is_empty() {
        let data_ptr = read_u32_le(store.as_context(), rt.memory, offset(arr_ptr, 24)?)?;
        for (idx, str_ptr) in encoded.into_iter().enumerate() {
            write_val(
                store,
                rt.memory,
                data_ptr.wrapping_add((idx * 16) as u32),
                TkyVal {
                    tag: TKY_TAG_OBJ,
                    val: i64::from(str_ptr),
                },
            )?;
        }
    }
    write_u32_le(store, rt.memory, offset(arr_ptr, 16)?, len_i32 as u32)?;
    Ok(arr_ptr)
}

pub async fn encode_str_list<T: Send + 'static>(
    store: &mut StoreContextMut<'_, T>,
    rt: &TkyExports,
    items: &[String],
) -> Result<u32, BridgeError> {
    let alloc_raw = rt.require_alloc_raw()?;
    let free_raw = rt.require_free_raw()?;
    let box_new = rt.require_box_new()?;
    let release = rt.require_release()?;
    if items.is_empty() {
        let ptr = box_new
            .call_async(store.as_context_mut(), (TKY_OBJ_LIST as i32, 0, 0, 0))
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_box_new trapped: {e}")))?;
        return Ok(ptr as u32);
    }
    let mut encoded = Vec::with_capacity(items.len());
    for item in items {
        encoded.push(alloc_wasm_str_bytes(store, rt, item.as_bytes()).await?);
    }
    let buf_size = i32::try_from(encoded.len().saturating_mul(16))
        .map_err(|_| BridgeError::runtime_trap("list too large for wasm32"))?;
    let buf_ptr = alloc_raw
        .call_async(store.as_context_mut(), (buf_size, 8))
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_alloc_raw trapped: {e}")))?;
    for (idx, &str_ptr) in encoded.iter().enumerate() {
        let offset = (buf_ptr as u32).wrapping_add((idx * 16) as u32);
        write_val(
            store,
            rt.memory,
            offset,
            TkyVal {
                tag: TKY_TAG_OBJ,
                val: i64::from(str_ptr),
            },
        )?;
    }
    let list_ptr = box_new
        .call_async(
            store.as_context_mut(),
            (
                TKY_OBJ_LIST as i32,
                0,
                i32::try_from(encoded.len())
                    .map_err(|_| BridgeError::runtime_trap("list length overflow"))?,
                buf_ptr,
            ),
        )
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_box_new trapped: {e}")))?;
    for str_ptr in encoded {
        release
            .call_async(
                store.as_context_mut(),
                (TKY_TAG_OBJ as i32, i64::from(str_ptr)),
            )
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_release trapped: {e}")))?;
    }
    free_raw
        .call_async(store.as_context_mut(), buf_ptr)
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_free_raw trapped: {e}")))?;
    Ok(list_ptr as u32)
}

// Charge every occurrence, including aliases, before reserving or copying.
// Field slots bound JSON structure and scalar output separately from text.
const MAX_DECODE_FIELDS: u32 = 65_536;
const MAX_DECODE_TEXT_BYTES: usize = 16 * 1024 * 1024;

struct DecodeBudget {
    fields_left: u32,
    bytes_left: usize,
    path: Vec<u32>,
}

fn offset(ptr: u32, bytes: u32) -> Result<u32, BridgeError> {
    ptr.checked_add(bytes)
        .ok_or_else(|| BridgeError::runtime_trap("guest object offset overflow"))
}

impl DecodeBudget {
    fn new() -> Self {
        Self {
            fields_left: MAX_DECODE_FIELDS,
            bytes_left: MAX_DECODE_TEXT_BYTES,
            path: Vec::new(),
        }
    }

    fn fields<T: 'static>(
        &mut self,
        store: impl AsContext<Data = T>,
        memory: Memory,
        ptr: u32,
    ) -> Result<u32, BridgeError> {
        let len = read_u32_le(store.as_context(), memory, offset(ptr, 16)?)?;
        self.fields_left = self
            .fields_left
            .checked_sub(len)
            .ok_or_else(|| BridgeError::runtime_trap("guest field limit exceeded"))?;
        let end = offset(ptr, 24 + len * 16)?;
        if end as usize > memory.data_size(store) {
            return Err(BridgeError::runtime_trap(
                "guest fields outside linear memory",
            ));
        }
        Ok(len)
    }

    fn text<T: 'static>(
        &mut self,
        store: impl AsContext<Data = T>,
        memory: Memory,
        ptr: u32,
        buffer: bool,
    ) -> Result<String, BridgeError> {
        let len = read_u32_le(store.as_context(), memory, offset(ptr, 16)?)? as usize;
        let start = if buffer {
            let data = read_u32_le(store.as_context(), memory, offset(ptr, 24)?)?;
            if data == 0 {
                return Ok(String::new());
            }
            data
        } else {
            offset(ptr, 20)?
        };
        let bytes = memory
            .data(store.as_context())
            .get(start as usize..)
            .and_then(|tail| tail.get(..len))
            .ok_or_else(|| BridgeError::runtime_trap("guest text outside linear memory"))?;
        let limit = || BridgeError::runtime_trap("guest text limit exceeded");
        if len > self.bytes_left {
            return Err(limit());
        }
        let text = String::from_utf8_lossy(bytes);
        self.bytes_left = self.bytes_left.checked_sub(text.len()).ok_or_else(limit)?;
        Ok(text.into_owned())
    }
}

pub fn decode_str_list<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    list_ptr: u32,
) -> Result<Vec<String>, BridgeError> {
    if list_ptr == 0 {
        return Ok(Vec::new());
    }
    let mut budget = DecodeBudget::new();
    let len = budget.fields(store.as_context(), memory, list_ptr)?;
    let mut out = Vec::with_capacity(len as usize);
    for idx in 0..len {
        let elem = read_val(store.as_context(), memory, list_ptr + 24 + idx * 16)?;
        if elem.tag == TKY_TAG_OBJ && elem.val != 0 {
            let p = elem.val as u32;
            let kind = read_u32_le(store.as_context(), memory, offset(p, 8)?)?;
            if kind == TKY_OBJ_STRING {
                out.push(budget.text(store.as_context(), memory, p, false)?);
            } else {
                out.push(
                    decode_json(store.as_context(), memory, elem, 0, &mut budget)?.to_string(),
                );
            }
        } else if elem.tag == TKY_TAG_INT {
            out.push(elem.val.to_string());
        } else if elem.tag == TKY_TAG_BOOL {
            out.push((elem.val != 0).to_string());
        }
    }
    Ok(out)
}

pub fn decode_val_to_json<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    v: TkyVal,
    depth: u32,
) -> Result<JsonValue, BridgeError> {
    decode_json(store, memory, v, depth, &mut DecodeBudget::new())
}

fn decode_json<T: 'static>(
    store: impl AsContext<Data = T>,
    memory: Memory,
    v: TkyVal,
    depth: u32,
    budget: &mut DecodeBudget,
) -> Result<JsonValue, BridgeError> {
    if depth > 64 {
        return Ok(json!({"_truncated": true}));
    }
    match v.tag {
        TKY_TAG_UNIT => Ok(JsonValue::Null),
        TKY_TAG_INT => Ok(json!(v.val)),
        TKY_TAG_BOOL => Ok(json!(v.val != 0)),
        TKY_TAG_OBJ => {
            let ptr = v.val as u32;
            if ptr == 0 {
                return Ok(JsonValue::Null);
            }
            let kind = read_u32_le(store.as_context(), memory, offset(ptr, 8)?)?;
            let obj_tag = read_u32_le(store.as_context(), memory, offset(ptr, 12)?)?;
            match kind {
                TKY_OBJ_STRING | TKY_OBJ_MUTABLE_BUFFER => Ok(JsonValue::String(budget.text(
                    store.as_context(),
                    memory,
                    ptr,
                    kind == TKY_OBJ_MUTABLE_BUFFER,
                )?)),
                TKY_OBJ_LIST | TKY_OBJ_TUPLE | TKY_OBJ_ERROR | TKY_OBJ_RECORD | TKY_OBJ_ADT => {
                    if budget.path.contains(&ptr) {
                        return Err(BridgeError::runtime_trap("cyclic guest value"));
                    }
                    budget.path.push(ptr);
                    let len = budget.fields(store.as_context(), memory, ptr)?;
                    let mut fields = Vec::with_capacity(len as usize);
                    for i in 0..len {
                        let field = read_val(store.as_context(), memory, ptr + 24 + i * 16)?;
                        fields.push(decode_json(
                            store.as_context(),
                            memory,
                            field,
                            depth + 1,
                            budget,
                        )?);
                    }
                    budget.path.pop();
                    let name = match kind {
                        TKY_OBJ_ERROR => "Error",
                        TKY_OBJ_ADT => "Adt",
                        TKY_OBJ_RECORD => "Record",
                        _ => return Ok(JsonValue::Array(fields)),
                    };
                    let mut object = json!({"_kind": name, "_tag": obj_tag});
                    object["fields"] = JsonValue::Array(fields);
                    Ok(object)
                }
                _ => Ok(json!({
                    "_ptr": ptr,
                    "_kind": kind,
                })),
            }
        }
        _ => Ok(JsonValue::Null),
    }
}

pub async fn make_tagged_error<T: Send + 'static>(
    store: &mut StoreContextMut<'_, T>,
    rt: &TkyExports,
    error_tag: u32,
    message: &str,
    out_ptr: u32,
) -> Result<i32, BridgeError> {
    let alloc_raw = rt.require_alloc_raw()?;
    let free_raw = rt.require_free_raw()?;
    let box_new = rt.require_box_new()?;
    let release = rt.require_release()?;
    let msg_ptr = alloc_wasm_str_bytes(store, rt, message.as_bytes()).await?;
    let fbuf = alloc_raw
        .call_async(store.as_context_mut(), (16, 8))
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_alloc_raw trapped: {e}")))?;
    write_val(
        store,
        rt.memory,
        fbuf as u32,
        TkyVal {
            tag: TKY_TAG_OBJ,
            val: i64::from(msg_ptr),
        },
    )?;
    let err_ptr = box_new
        .call_async(
            store.as_context_mut(),
            (TKY_OBJ_ERROR as i32, error_tag as i32, 1, fbuf),
        )
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_box_new trapped: {e}")))?;
    release
        .call_async(
            store.as_context_mut(),
            (TKY_TAG_OBJ as i32, i64::from(msg_ptr)),
        )
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_release trapped: {e}")))?;
    free_raw
        .call_async(store.as_context_mut(), fbuf)
        .await
        .map_err(|e| BridgeError::runtime_trap(format!("tky_wasm_free_raw trapped: {e}")))?;
    write_val(
        store,
        rt.memory,
        out_ptr,
        TkyVal {
            tag: TKY_TAG_OBJ,
            val: i64::from(err_ptr as u32),
        },
    )?;
    Ok(TKY_DONE_ERR)
}

pub async fn make_io_error<T: Send + 'static>(
    store: &mut StoreContextMut<'_, T>,
    rt: &TkyExports,
    message: &str,
    out_ptr: u32,
) -> Result<i32, BridgeError> {
    make_tagged_error(store, rt, TKY_ERR_IO, message, out_ptr).await
}

pub async fn make_timeout_error<T: Send + 'static>(
    store: &mut StoreContextMut<'_, T>,
    rt: &TkyExports,
    ms: i64,
    out_ptr: u32,
) -> Result<i32, BridgeError> {
    make_tagged_error(
        store,
        rt,
        TKY_ERR_TIMEOUT,
        &format!("operation timed out after {ms}ms"),
        out_ptr,
    )
    .await
}

pub async fn live_allocations_async<T: Send + 'static>(
    store: &mut StoreContextMut<'_, T>,
    rt: &TkyExports,
) -> Result<i64, BridgeError> {
    match rt.live_allocations.clone() {
        Some(f) => f
            .call_async(store.as_context_mut(), ())
            .await
            .map_err(|e| BridgeError::runtime_trap(format!("tky_live_allocations trapped: {e}"))),
        None => Ok(0),
    }
}

#[cfg(test)]
mod decode_tests {
    use super::*;
    use wasmtime::{Engine, MemoryType, Store};

    fn memory() -> (Store<()>, Memory) {
        let mut store = Store::new(&Engine::default(), ());
        let memory = Memory::new(&mut store, MemoryType::new(1, None).unwrap()).unwrap();
        (store, memory)
    }

    fn object(ptr: u32) -> TkyVal {
        TkyVal {
            tag: TKY_TAG_OBJ,
            val: i64::from(ptr),
        }
    }

    #[test]
    fn validates_field_counts_and_extents_before_allocation() -> Result<(), BridgeError> {
        let (mut store, mem) = memory();
        mem.grow(&mut store, 16).unwrap();
        for len in [MAX_DECODE_FIELDS + 1, u32::MAX] {
            write_u32_le(&mut store.as_context_mut(), mem, 48, len)?;
            assert!(decode_str_list(&store, mem, 32).is_err());
            for kind in [
                TKY_OBJ_LIST,
                TKY_OBJ_TUPLE,
                TKY_OBJ_RECORD,
                TKY_OBJ_ADT,
                TKY_OBJ_ERROR,
            ] {
                write_u32_le(&mut store.as_context_mut(), mem, 40, kind)?;
                assert!(decode_val_to_json(&store, mem, object(32), 0).is_err());
            }
        }
        let tail = mem.data_size(&store) as u32 - 24;
        write_u32_le(&mut store.as_context_mut(), mem, tail + 8, TKY_OBJ_LIST)?;
        write_u32_le(&mut store.as_context_mut(), mem, tail + 16, 1)?;
        assert!(decode_str_list(&store, mem, tail).is_err());
        assert!(decode_val_to_json(&store, mem, object(tail), 0).is_err());
        write_u32_le(&mut store.as_context_mut(), mem, tail + 16, 0)?;
        assert!(decode_str_list(&store, mem, tail)?.is_empty());
        assert!(decode_str_list(&store, mem, u32::MAX).is_err());
        assert!(decode_val_to_json(&store, mem, object(u32::MAX), 0).is_err());
        Ok(())
    }

    #[test]
    fn shared_values_consume_one_budget_and_cycles_trap() -> Result<(), BridgeError> {
        let (mut store, mem) = memory();
        let mut ctx = store.as_context_mut();
        write_u32_le(&mut ctx, mem, 40, TKY_OBJ_LIST)?;
        write_u32_le(&mut ctx, mem, 48, 2)?;
        write_val(&mut ctx, mem, 56, object(128))?;
        write_val(&mut ctx, mem, 72, object(128))?;
        write_u32_le(&mut ctx, mem, 136, TKY_OBJ_STRING)?;
        write_u32_le(&mut ctx, mem, 144, 2)?;
        write_wasm_bytes(&mut ctx, mem, 148, b"ok")?;
        assert_eq!(decode_str_list(&ctx, mem, 32)?, ["ok", "ok"]);
        assert_eq!(
            decode_val_to_json(&ctx, mem, object(32), 0)?,
            json!(["ok", "ok"])
        );
        let mut budget = DecodeBudget::new();
        budget.bytes_left = 3;
        assert!(decode_json(&ctx, mem, object(32), 0, &mut budget).is_err());
        write_u32_le(&mut ctx, mem, 136, TKY_OBJ_TUPLE)?;
        budget = DecodeBudget::new();
        budget.fields_left = 5;
        assert!(decode_json(&ctx, mem, object(32), 0, &mut budget).is_err());
        write_val(&mut ctx, mem, 56, object(32))?;
        assert!(decode_val_to_json(&ctx, mem, object(32), 0).is_err());
        assert!(decode_str_list(&ctx, mem, 32).is_err());
        Ok(())
    }
    #[test]
    fn guest_memory_boundaries_and_object_offsets() -> Result<(), BridgeError> {
        let (mut store, mem) = memory();
        let end = mem.data_size(&store) as u32;
        let mut ctx = store.as_context_mut();
        write_i64_le(&mut ctx, mem, end - 8, i64::MIN)?;
        assert_eq!(read_i64_le(&ctx, mem, end - 8)?, i64::MIN);
        assert!(write_i64_le(&mut ctx, mem, end - 7, 0).is_err());
        assert!(read_i64_le(&ctx, mem, end - 7).is_err());
        assert!(write_u32_le(&mut ctx, mem, end - 3, 0).is_err());
        assert!(read_u32_le(&ctx, mem, end - 3).is_err());
        assert!(write_wasm_bytes(&mut ctx, mem, end - 1, &[1, 2]).is_err());
        assert!(read_wasm_bytes(&ctx, mem, end - 1, 2).is_err());
        write_wasm_bytes(&mut ctx, mem, end, &[])?;
        assert!(read_wasm_bytes(&ctx, mem, end, 0)?.is_empty());
        assert!(read_str_obj(&ctx, mem, u32::MAX).is_err());
        assert!(read_mutable_buffer_bytes(&ctx, mem, u32::MAX).is_err());
        assert!(!is_ctx_cancelled(&ctx, mem, 0)?);
        write_u32_le(
            &mut ctx,
            mem,
            32 + TKY_CTX_CANCELLED_OFFSET as u32,
            u32::MAX,
        )?;
        assert!(is_ctx_cancelled(&ctx, mem, 32)?);
        Ok(())
    }

    #[test]
    fn decodes_tagged_fields_and_preserves_depth_limit() -> Result<(), BridgeError> {
        let (mut store, mem) = memory();
        let mut ctx = store.as_context_mut();
        write_u32_le(&mut ctx, mem, 44, 7)?;
        write_u32_le(&mut ctx, mem, 48, 2)?;
        write_val(
            &mut ctx,
            mem,
            56,
            TkyVal {
                tag: TKY_TAG_INT,
                val: -42,
            },
        )?;
        write_val(
            &mut ctx,
            mem,
            72,
            TkyVal {
                tag: TKY_TAG_BOOL,
                val: 1,
            },
        )?;
        for (kind, name) in [
            (TKY_OBJ_RECORD, "Record"),
            (TKY_OBJ_ERROR, "Error"),
            (TKY_OBJ_ADT, "Adt"),
        ] {
            write_u32_le(&mut ctx, mem, 40, kind)?;
            assert_eq!(
                decode_val_to_json(&ctx, mem, object(32), 0)?,
                json!({"_kind":name, "_tag":7, "fields":[-42,true]})
            );
        }
        write_u32_le(&mut ctx, mem, 40, TKY_OBJ_TUPLE)?;
        assert_eq!(
            decode_val_to_json(&ctx, mem, object(32), 63)?,
            json!([-42, true])
        );
        assert_eq!(
            decode_val_to_json(&ctx, mem, object(32), 64)?,
            json!([{"_truncated":true},{"_truncated":true}])
        );
        assert_eq!(
            decode_val_to_json(&ctx, mem, object(0), 0)?,
            JsonValue::Null
        );
        Ok(())
    }

    #[test]
    fn inline_strings_and_indirect_buffers_respect_byte_lengths() -> Result<(), BridgeError> {
        let (mut store, mem) = memory();
        let mut ctx = store.as_context_mut();
        write_u32_le(&mut ctx, mem, 48, 3)?;
        write_wasm_bytes(&mut ctx, mem, 52, "月!".as_bytes())?;
        assert_eq!(read_str_obj(&ctx, mem, 32)?, "月");
        assert!(read_mutable_buffer_bytes(&ctx, mem, 0)?.is_empty());
        assert!(read_mutable_buffer_bytes(&ctx, mem, 32)?.is_empty());
        write_u32_le(&mut ctx, mem, 56, 52)?;
        assert_eq!(read_mutable_buffer_bytes(&ctx, mem, 32)?, "月".as_bytes());
        write_u32_le(&mut ctx, mem, 40, TKY_OBJ_MUTABLE_BUFFER)?;
        assert_eq!(decode_val_to_json(&ctx, mem, object(32), 0)?, json!("月"));
        write_u32_le(&mut ctx, mem, 56, u32::MAX)?;
        assert!(read_mutable_buffer_bytes(&ctx, mem, 32).is_err());
        Ok(())
    }

    #[test]
    fn byte_arrays_require_integer_elements_and_valid_extents() -> Result<(), BridgeError> {
        let (mut store, mem) = memory();
        let mut ctx = store.as_context_mut();
        assert!(crypto_bytes(&ctx, mem, 32).is_err());
        write_u32_le(&mut ctx, mem, 40, TKY_OBJ_ARRAY)?;
        assert!(crypto_bytes(&ctx, mem, 32)?.is_empty());
        write_u32_le(&mut ctx, mem, 48, 2)?;
        write_u32_le(&mut ctx, mem, 56, 80)?;
        write_val(
            &mut ctx,
            mem,
            80,
            TkyVal {
                tag: TKY_TAG_INT,
                val: 0,
            },
        )?;
        write_val(
            &mut ctx,
            mem,
            96,
            TkyVal {
                tag: TKY_TAG_INT,
                val: 255,
            },
        )?;
        assert_eq!(crypto_bytes(&ctx, mem, 32)?, [0, 255]);
        for (tag, val) in [(TKY_TAG_INT, -1), (TKY_TAG_INT, 256), (TKY_TAG_BOOL, 1)] {
            write_val(&mut ctx, mem, 96, TkyVal { tag, val })?;
            assert!(crypto_bytes(&ctx, mem, 32).is_err());
        }
        for len in [4096, u32::MAX] {
            write_u32_le(&mut ctx, mem, 48, len)?;
            assert!(crypto_bytes(&ctx, mem, 32).is_err());
        }
        Ok(())
    }
}
