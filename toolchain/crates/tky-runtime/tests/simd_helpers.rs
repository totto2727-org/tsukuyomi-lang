use std::ffi::c_void;

// The runtime counts live allocations across every thread in this process.
static ALLOCATION_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

#[repr(C)]
#[derive(Clone, Copy)]
struct TkyVal {
    tag: u32,
    _pad: u32,
    payload: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct TkyOutcome {
    value: TkyVal,
}

#[link(name = "tky_rt", kind = "static")]
unsafe extern "C" {
    fn tky_live_allocations() -> i64;
    fn tky_rt_release(v: TkyVal);
    fn tky_rt_retain(v: TkyVal) -> TkyVal;
    fn tky_slab_len(slab: TkyVal) -> i64;
    fn tky_slab_get(slab: TkyVal, index: i64) -> i64;
    fn tky_slab_get_or(slab: TkyVal, index: i64, fallback: i64) -> i64;
    fn tky_ptr_is_aligned(ptr: *const c_void, align: usize) -> bool;
    fn tky_ranges_overlap(
        ptr_a: *const c_void,
        len_a: usize,
        ptr_b: *const c_void,
        len_b: usize,
    ) -> bool;
    fn tky_slab_from_i64_slice(data: *const i64, len: u64) -> TkyVal;
    fn tky_slab_alloc_bytes(byte_len: i64) -> TkyVal;
    fn tky_slab_alloc_i64(len: i64) -> TkyVal;
    fn tky_slab_bytes_ptr(slab: TkyVal) -> *mut u8;
    fn tky_slab_byte_len(slab: TkyVal) -> i64;
    fn tky_slab_is_aligned64(slab: TkyVal) -> bool;
    fn tky_mut_buf_new() -> TkyVal;
    fn tky_mut_buf_with_capacity(cap: i64) -> TkyVal;
    fn tky_mut_buf_push_byte(buf: TkyVal, b: i64);
    fn tky_mut_buf_bytes_ptr(buf: TkyVal) -> *mut u8;
    fn tky_mut_buf_len(buf: TkyVal) -> i64;
    fn tky_mut_buf_resize_zero(buf: TkyVal, new_len: i64);
    fn tky_mut_buf_is_aligned64(buf: TkyVal) -> bool;
    fn tky_simd_bounds_error(
        out: *mut TkyOutcome,
        byte_offset: i64,
        access_bytes: i64,
        buf_bytes: i64,
    ) -> i32;
    fn tky_box_tag(v: TkyVal) -> u32;
    fn tky_val_eq(a: TkyVal, b: TkyVal) -> bool;
    fn tky_val_hash_i64(v: TkyVal) -> i64;
    fn tky_simd_box(elem: u8, lanes: u16, data: *const c_void, byte_len: u16) -> TkyVal;
    fn tky_simd_unbox_ptr(v: TkyVal, elem: u8, lanes: u16, byte_len: u16) -> *const u8;
    fn tky_simd_to_array(in_bytes: *const c_void, elem: u8, lanes: u16) -> TkyVal;
    fn tky_simd_from_array(arr: TkyVal, elem: u8, lanes: u16, out_bytes: *mut c_void);
    fn tky_simd_store_slab(
        slab: TkyVal,
        byte_off: i64,
        in_bytes: *const c_void,
        byte_len: u16,
        aligned: bool,
    ) -> TkyVal;
}

unsafe fn release(v: TkyVal) {
    unsafe { tky_rt_release(v) };
}

#[test]
fn ptr_is_aligned_and_ranges_overlap_edge_cases() {
    unsafe {
        assert!(tky_ptr_is_aligned(64 as *const c_void, 64));
        assert!(tky_ptr_is_aligned(128 as *const c_void, 16));
        assert!(!tky_ptr_is_aligned(65 as *const c_void, 64));
        assert!(!tky_ptr_is_aligned(64 as *const c_void, 0));
        assert!(!tky_ptr_is_aligned(64 as *const c_void, 48));

        let buf = [0u8; 128];
        let base = buf.as_ptr() as *const c_void;
        let off = |n: usize| buf.as_ptr().add(n) as *const c_void;

        // Disjoint low/high and exact adjacent boundaries
        assert!(!tky_ranges_overlap(base, 16, off(16), 16));
        assert!(!tky_ranges_overlap(off(32), 16, off(16), 16));
        assert!(!tky_ranges_overlap(base, 16, off(64), 32));
        // 1-byte overlap, identical, subset, superset
        assert!(tky_ranges_overlap(base, 17, off(16), 16));
        assert!(tky_ranges_overlap(off(16), 16, base, 17));
        assert!(tky_ranges_overlap(off(8), 32, off(8), 32));
        assert!(tky_ranges_overlap(off(8), 64, off(16), 8));
        assert!(tky_ranges_overlap(off(16), 8, off(8), 64));
        // Zero length and null pointers
        assert!(!tky_ranges_overlap(base, 0, base, 16));
        assert!(!tky_ranges_overlap(base, 16, base, 0));
        assert!(!tky_ranges_overlap(std::ptr::null(), 16, base, 16));
        assert!(!tky_ranges_overlap(base, 16, std::ptr::null(), 16));
    }
}

#[test]
fn slab_and_mut_buf_64byte_alignment_and_zero_leaks() {
    let _guard = ALLOCATION_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    unsafe {
        let base_allocs = tky_live_allocations();

        let sb = tky_slab_alloc_bytes(131);
        assert!(tky_slab_is_aligned64(sb));
        assert_eq!(tky_slab_byte_len(sb), 131);
        let sb_ptr = tky_slab_bytes_ptr(sb);
        assert!(tky_ptr_is_aligned(sb_ptr as *const c_void, 64));
        let sb_slice = std::slice::from_raw_parts(sb_ptr, 131);
        assert!(sb_slice.iter().all(|&b| b == 0));
        release(sb);

        let si = tky_slab_alloc_i64(17);
        assert!(tky_slab_is_aligned64(si));
        assert_eq!(tky_slab_byte_len(si), 17 * 8);
        assert!(tky_ptr_is_aligned(
            tky_slab_bytes_ptr(si) as *const c_void,
            64
        ));
        release(si);

        let src = [10i64, 20, 30, 40];
        let ss = tky_slab_from_i64_slice(src.as_ptr(), src.len() as u64);
        assert!(tky_slab_is_aligned64(ss));
        assert_eq!(tky_slab_byte_len(ss), 32);
        release(ss);

        let mb0 = tky_mut_buf_new();
        assert!(tky_mut_buf_is_aligned64(mb0));
        for target in [16i64, 64, 256, 4096] {
            tky_mut_buf_resize_zero(mb0, target);
            assert_eq!(tky_mut_buf_len(mb0), target);
            assert!(tky_mut_buf_is_aligned64(mb0));
            let ptr = tky_mut_buf_bytes_ptr(mb0);
            assert!(tky_ptr_is_aligned(ptr as *const c_void, 64));
        }
        // Verify truncation keeps alignment and pushing triggers 64-byte-aligned realloc
        tky_mut_buf_resize_zero(mb0, 32);
        assert_eq!(tky_mut_buf_len(mb0), 32);
        assert!(tky_mut_buf_is_aligned64(mb0));
        release(mb0);

        let mb1 = tky_mut_buf_with_capacity(16);
        assert!(tky_mut_buf_is_aligned64(mb1));
        for i in 0..300i64 {
            tky_mut_buf_push_byte(mb1, i & 0xFF);
            assert!(tky_mut_buf_is_aligned64(mb1));
        }
        assert_eq!(tky_mut_buf_len(mb1), 300);
        release(mb1);

        let mut out = TkyOutcome {
            value: TkyVal {
                tag: 0,
                _pad: 0,
                payload: 0,
            },
        };
        let st = tky_simd_bounds_error(&mut out, 48, 16, 50);
        assert_eq!(st, 1, "expected TKY_DONE_ERR");
        assert_eq!(tky_box_tag(out.value), 900007);
        release(out.value);

        assert_eq!(
            tky_live_allocations(),
            base_allocs,
            "zero Perceus RC leaks expected"
        );
    }
}

#[test]
fn portable_simd_box_eq_hash_array_slab_zero_leaks() {
    let _guard = ALLOCATION_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    unsafe {
        let base_allocs = tky_live_allocations();

        // F32x2 (64-bit), F32x8 (256-bit), I32x16 (512-bit)
        let f32_2: [f32; 2] = [1.5, -0.0];
        let f32_2_pos0: [f32; 2] = [1.5, 0.0];
        let f32_2_nan: [f32; 2] = [1.5, f32::NAN];
        let b1 = tky_simd_box(8, 2, f32_2.as_ptr() as *const c_void, 8);
        let b2 = tky_simd_box(8, 2, f32_2_pos0.as_ptr() as *const c_void, 8);
        let bnan = tky_simd_box(8, 2, f32_2_nan.as_ptr() as *const c_void, 8);
        assert!(tky_val_eq(b1, b2));
        assert_eq!(tky_val_hash_i64(b1), tky_val_hash_i64(b2));
        assert!(!tky_val_eq(bnan, bnan));
        let ptr1 = tky_simd_unbox_ptr(b1, 8, 2, 8);
        assert_eq!(
            std::slice::from_raw_parts(ptr1, 8),
            std::slice::from_raw_parts(f32_2.as_ptr() as *const u8, 8)
        );
        release(b1);
        release(b2);
        release(bnan);

        let f32_8: [f32; 8] = [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0];
        let b8 = tky_simd_box(8, 8, f32_8.as_ptr() as *const c_void, 32);
        let arr8 = tky_simd_to_array(f32_8.as_ptr() as *const c_void, 8, 8);
        let mut round8 = [0f32; 8];
        tky_simd_from_array(arr8, 8, 8, round8.as_mut_ptr() as *mut c_void);
        assert_eq!(round8, f32_8);
        release(arr8);
        release(b8);

        let i32_16: [i32; 16] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];
        let slab = tky_slab_alloc_bytes(64);
        let slab2 = tky_simd_store_slab(slab, 0, i32_16.as_ptr() as *const c_void, 64, true);
        let ptr_s = tky_slab_bytes_ptr(slab2);
        let mut got16 = [0i32; 16];
        std::ptr::copy_nonoverlapping(ptr_s, got16.as_mut_ptr() as *mut u8, 64);
        assert_eq!(got16, i32_16);
        release(slab);
        release(slab2);

        assert_eq!(
            tky_live_allocations(),
            base_allocs,
            "zero Perceus RC leaks expected"
        );
    }
}

#[test]
fn slab_copies_input_and_survives_until_last_release() {
    let _guard = ALLOCATION_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    unsafe {
        let before = tky_live_allocations();
        let empty = tky_slab_from_i64_slice(std::ptr::null(), 0);
        assert_eq!(tky_slab_len(empty), 0);
        assert_eq!(tky_slab_get_or(empty, 0, 42), 42);
        tky_rt_release(empty);

        let mut data = [i64::MIN, i64::MAX];
        let slab = tky_slab_from_i64_slice(data.as_ptr(), data.len() as u64);
        data.fill(0);
        let alias = tky_rt_retain(slab);
        tky_rt_release(slab);
        assert_eq!(tky_live_allocations(), before + 1);
        assert!(tky_slab_is_aligned64(alias));
        assert_eq!(tky_slab_len(alias), 2);
        assert_eq!(tky_slab_get_or(alias, -1, 42), 42);
        assert_eq!(tky_slab_get(alias, 0), i64::MIN);
        assert_eq!(tky_slab_get(alias, 1), i64::MAX);
        assert_eq!(tky_slab_get_or(alias, 2, 42), 42);
        tky_rt_release(alias);
        assert_eq!(tky_live_allocations(), before);
    }
}
