//! Standalone C-ABI staticlib bridge exposing Taffy layout and thin stateless
//! wrappers over `tky-offscreen-core` (SVG, `TCNV v1` `CanvasOp`, codecs, and resize).

pub mod layout;
#[cfg(feature = "image")]
pub mod offscreen;

use core::ffi::c_void;
use core::sync::atomic::{AtomicI64, Ordering};
use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};

pub use layout::{
    tky_ui_layout_active_handles, tky_ui_layout_add_node, tky_ui_layout_compute,
    tky_ui_layout_create, tky_ui_layout_destroy, tky_ui_layout_get_height, tky_ui_layout_get_rel_x,
    tky_ui_layout_get_rel_y, tky_ui_layout_get_width, tky_ui_layout_get_x, tky_ui_layout_get_y,
    tky_ui_layout_set_children,
};
#[cfg(feature = "image")]
pub use offscreen::{
    tky_ui_icon_resize_png, tky_ui_icon_resize_rgba_bin, tky_ui_offscreen_decode_image_hex,
    tky_ui_offscreen_encode_image_hex, tky_ui_offscreen_encode_rgba_slab_png_bin,
    tky_ui_offscreen_render_canvas_hex, tky_ui_offscreen_render_canvas_rgba_buf,
    tky_ui_offscreen_render_svg_checksum, tky_ui_offscreen_render_svg_hex,
    tky_ui_offscreen_render_svg_png_bin, tky_ui_offscreen_render_svg_rgba_buf,
    tky_ui_offscreen_resize_image_hex, tky_ui_offscreen_write_rgba_png,
};

const IBSL_MAGIC: [u8; 4] = *b"IBSL";
const IBSL_VERSION: u32 = 1;
const IBSL_ELEM_SIZE_I64: u64 = 8;

/// ABI-compatible mirror of `TkyObjHeader` from `crates/tky-runtime/csrc/tky_rt.h`.
#[repr(C)]
pub struct TkyUiObjHeader {
    rc: u64,
    kind: u32,
    tag: u32,
    drop_fn: *const c_void,
}

/// ABI-compatible 64-byte aligned mirror of the IBSL v1 `TkySlab` header from
/// `crates/tky-runtime/csrc/tky_rt.h`.
#[repr(C, align(64))]
pub struct TkyUiSlabHeader {
    hdr: TkyUiObjHeader,
    magic: [u8; 4],
    version: u32,
    len: u64,
    elem_size: u64,
    pad: [u8; 16],
}

const _: () = assert!(core::mem::size_of::<TkyUiObjHeader>() == 24);
const _: () = assert!(core::mem::size_of::<TkyUiSlabHeader>() == 64);
const _: () = assert!(core::mem::align_of::<TkyUiSlabHeader>() == 64);

/// Positive handle identifier allocated by a [`HandleTable`].
#[derive(Copy, Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) struct HandleId(i64);

impl HandleId {
    pub(crate) fn try_from_raw(raw: i64) -> Option<Self> {
        if raw >= 1 {
            Some(Self(raw))
        } else {
            None
        }
    }

    pub(crate) fn as_raw(self) -> i64 {
        self.0
    }
}

/// Thread-safe global handle table keyed by monotonically increasing positive IDs.
pub(crate) struct HandleTable<T> {
    next_id: AtomicI64,
    entries: OnceLock<Mutex<HashMap<i64, T>>>,
}

impl<T> HandleTable<T> {
    pub(crate) const fn new() -> Self {
        Self {
            next_id: AtomicI64::new(1),
            entries: OnceLock::new(),
        }
    }

    fn map(&self) -> &Mutex<HashMap<i64, T>> {
        self.entries.get_or_init(|| Mutex::new(HashMap::new()))
    }

    fn allocate_id(&self) -> Option<HandleId> {
        let mut cur = self.next_id.load(Ordering::Relaxed);
        let raw = loop {
            let next = cur.checked_add(1)?;
            match self.next_id.compare_exchange_weak(
                cur,
                next,
                Ordering::Relaxed,
                Ordering::Relaxed,
            ) {
                Ok(prev) => break prev,
                Err(actual) => cur = actual,
            }
        };
        HandleId::try_from_raw(raw)
    }

    pub(crate) fn insert(&self, value: T) -> Option<HandleId> {
        let id = self.allocate_id()?;
        let mut guard = self.map().lock().ok()?;
        guard.insert(id.as_raw(), value);
        Some(id)
    }

    pub(crate) fn remove(&self, id: HandleId) -> bool {
        match self.map().lock() {
            Ok(mut guard) => guard.remove(&id.as_raw()).is_some(),
            Err(_) => false,
        }
    }

    pub(crate) fn with<R>(&self, id: HandleId, f: impl FnOnce(&T) -> R) -> Option<R> {
        let guard = self.map().lock().ok()?;
        let entry = guard.get(&id.as_raw())?;
        Some(f(entry))
    }

    pub(crate) fn with_mut<R>(&self, id: HandleId, f: impl FnOnce(&mut T) -> R) -> Option<R> {
        let mut guard = self.map().lock().ok()?;
        let entry = guard.get_mut(&id.as_raw())?;
        Some(f(entry))
    }

    pub(crate) fn active_count(&self) -> i64 {
        match self.map().lock() {
            Ok(guard) => i64::try_from(guard.len()).unwrap_or(-1),
            Err(_) => -1,
        }
    }
}

/// Validate an IBSL v1 `i64` slab pointer and return a borrowed slice over its payload.
///
/// # Safety
/// If `ptr` is non-null, it must point to a valid, initialized [`TkyUiSlabHeader`]
/// immediately followed by `hdr.len` initialized `i64` elements that remain alive
/// and unmodified for lifetime `'a`.
pub(crate) unsafe fn read_i64_slab<'a>(ptr: *const TkyUiSlabHeader) -> Option<&'a [i64]> {
    if ptr.is_null() {
        return None;
    }
    if !(ptr as usize).is_multiple_of(core::mem::align_of::<TkyUiSlabHeader>()) {
        return None;
    }
    let header = unsafe { &*ptr };
    if header.magic != IBSL_MAGIC
        || header.version != IBSL_VERSION
        || header.elem_size != IBSL_ELEM_SIZE_I64
    {
        return None;
    }
    let len = usize::try_from(header.len).ok()?;
    let byte_len = len.checked_mul(core::mem::size_of::<i64>())?;
    if byte_len > isize::MAX as usize {
        return None;
    }
    if len == 0 {
        return Some(&[]);
    }
    let data_ptr = unsafe { ptr.add(1) } as *const i64;
    Some(unsafe { core::slice::from_raw_parts(data_ptr, len) })
}

#[cfg(test)]
pub(crate) mod test_support {
    use super::*;
    use std::alloc::{Layout, alloc_zeroed, dealloc};
    use std::sync::{MutexGuard, OnceLock};

    /// Serializes tests that assert exact global active handle counts.
    pub(crate) fn handle_test_guard() -> MutexGuard<'static, ()> {
        static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
        match LOCK.get_or_init(|| Mutex::new(())).lock() {
            Ok(guard) => guard,
            Err(poisoned) => poisoned.into_inner(),
        }
    }

    pub(crate) struct TestSlab {
        ptr: *mut u8,
        layout: Layout,
    }

    impl TestSlab {
        pub(crate) fn new_i64(values: &[i64]) -> Self {
            Self::with_header(IBSL_MAGIC, IBSL_VERSION, IBSL_ELEM_SIZE_I64, values)
        }

        pub(crate) fn new_custom(
            magic: [u8; 4],
            version: u32,
            elem_size: u64,
            values: &[i64],
        ) -> Self {
            Self::with_header(magic, version, elem_size, values)
        }

        fn with_header(magic: [u8; 4], version: u32, elem_size: u64, values: &[i64]) -> Self {
            let header_size = core::mem::size_of::<TkyUiSlabHeader>();
            let payload_size = core::mem::size_of_val(values);
            let total_size = header_size + payload_size;
            let align = core::mem::align_of::<TkyUiSlabHeader>();
            let Ok(layout) = Layout::from_size_align(total_size, align) else {
                panic!("invalid test slab layout");
            };
            let ptr = unsafe { alloc_zeroed(layout) };
            if ptr.is_null() {
                panic!("test slab allocation failed");
            }
            let header = TkyUiSlabHeader {
                hdr: TkyUiObjHeader {
                    rc: 1,
                    kind: 7,
                    tag: 0,
                    drop_fn: core::ptr::null(),
                },
                magic,
                version,
                len: values.len() as u64,
                elem_size,
                pad: [0u8; 16],
            };
            unsafe {
                core::ptr::write(ptr as *mut TkyUiSlabHeader, header);
                if !values.is_empty() {
                    let dst = ptr.add(header_size) as *mut i64;
                    core::ptr::copy_nonoverlapping(values.as_ptr(), dst, values.len());
                }
            }
            Self { ptr, layout }
        }

        pub(crate) fn as_ptr(&self) -> *const TkyUiSlabHeader {
            self.ptr as *const TkyUiSlabHeader
        }
    }

    impl Drop for TestSlab {
        fn drop(&mut self) {
            unsafe {
                dealloc(self.ptr, self.layout);
            }
        }
    }

    #[test]
    fn slab_reader_rejects_null_and_invalid_headers() {
        let valid = TestSlab::new_i64(&[10, 20, 30]);
        let bad_magic = TestSlab::new_custom(*b"XXXX", 1, 8, &[1]);
        let bad_version = TestSlab::new_custom(*b"IBSL", 2, 8, &[1]);
        let bad_elem_size = TestSlab::new_custom(*b"IBSL", 1, 4, &[1]);
        let empty = TestSlab::new_i64(&[]);

        unsafe {
            assert!(read_i64_slab(core::ptr::null()).is_none());
            assert_eq!(read_i64_slab(valid.as_ptr()), Some(&[10, 20, 30][..]));
            assert_eq!(read_i64_slab(empty.as_ptr()), Some(&[][..]));
            assert!(read_i64_slab(bad_magic.as_ptr()).is_none());
            assert!(read_i64_slab(bad_version.as_ptr()).is_none());
            assert!(read_i64_slab(bad_elem_size.as_ptr()).is_none());
        }
    }

    #[test]
    fn reject_impossible_lengths_and_exhausted_handle_ids() {
        let slab = TestSlab::new_i64(&[]);
        unsafe {
            assert!(read_i64_slab(slab.ptr.add(1).cast()).is_none());
            (*slab.ptr.cast::<TkyUiSlabHeader>()).len = isize::MAX as u64 / 8 + 1;
            assert!(read_i64_slab(slab.as_ptr()).is_none());
        }
        let table = HandleTable::new();
        table.next_id.store(i64::MAX - 1, Ordering::Relaxed);
        let id = table.insert(7).expect("last available ID");
        assert!(table.insert(8).is_none());
        assert_eq!(table.with(id, |x| *x), Some(7));
        assert!(table.remove(id));
        assert!(!table.remove(id));
    }
}
