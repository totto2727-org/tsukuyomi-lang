use std::ffi::c_void;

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
    fn tky_obj_drop_slow(obj: *mut c_void);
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
}

unsafe fn release(v: TkyVal) {
    if v.tag == 3 && v.payload != 0 {
        let rc_ptr = v.payload as *mut std::sync::atomic::AtomicU64;
        if unsafe { (*rc_ptr).fetch_sub(1, std::sync::atomic::Ordering::AcqRel) } == 1 {
            unsafe { tky_obj_drop_slow(v.payload as *mut c_void) };
        }
    }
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
