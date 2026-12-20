use std::ffi::c_void;

#[repr(C)]
#[derive(Clone, Copy)]
struct TkyVal {
    tag: u32,
    _pad: u32,
    payload: u64,
}

#[link(name = "tky_rt", kind = "static")]
unsafe extern "C" {
    fn tky_live_allocations() -> i64;
    fn tky_cow_reuses() -> i64;
    fn tky_obj_drop_slow(obj: *mut c_void);
    fn tky_str_from_cstr(s: *const std::ffi::c_char) -> TkyVal;
    fn tky_array_empty() -> TkyVal;
    fn tky_array_push(arr: TkyVal, val: TkyVal) -> TkyVal;
    fn tky_array_set(arr: TkyVal, idx: i64, val: TkyVal) -> TkyVal;
    fn tky_array_len(arr: TkyVal) -> i64;
    fn tky_array_get(arr: TkyVal, idx: i64) -> TkyVal;
    fn tky_imap_empty() -> TkyVal;
    fn tky_imap_set(map: TkyVal, key: TkyVal, val: TkyVal) -> TkyVal;
    fn tky_imap_remove(map: TkyVal, key: TkyVal) -> TkyVal;
    fn tky_imap_len(map: TkyVal) -> i64;
    fn tky_imap_has(map: TkyVal, key: TkyVal) -> bool;
    fn tky_set_empty() -> TkyVal;
    fn tky_set_add(set: TkyVal, elem: TkyVal) -> TkyVal;
    fn tky_set_remove(set: TkyVal, elem: TkyVal) -> TkyVal;
    fn tky_set_len(set: TkyVal) -> i64;
    fn tky_set_has(set: TkyVal, elem: TkyVal) -> bool;
}

fn tky_int(x: i64) -> TkyVal {
    TkyVal {
        tag: 1,
        _pad: 0,
        payload: x as u64,
    }
}

unsafe fn retain(v: TkyVal) -> TkyVal {
    if v.tag == 3 && v.payload != 0 {
        let rc_ptr = v.payload as *mut std::sync::atomic::AtomicU64;
        unsafe { (*rc_ptr).fetch_add(1, std::sync::atomic::Ordering::Relaxed) };
    }
    v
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
fn perceus_cow_in_place_reuse_and_shared_persistence_zero_leaks() {
    unsafe {
        let base_allocs = tky_live_allocations();

        // 1. Array: rc == 1 reuses pointer in place; rc == 2 clones & preserves original
        let c0 = tky_cow_reuses();
        let a0 = tky_array_empty();
        let p0 = a0.payload;
        let a1 = tky_array_push(a0, tky_int(10));
        assert_eq!(
            a1.payload, p0,
            "rc==1 array push must reuse object in place"
        );
        release(a0); // drop old local binding so a1 has rc == 1
        let a2 = tky_array_push(a1, tky_int(20));
        assert_eq!(
            a2.payload, p0,
            "rc==1 array push must reuse object in place"
        );
        release(a1);
        let a3 = tky_array_set(a2, 0, tky_int(99));
        assert_eq!(a3.payload, p0, "rc==1 array set must reuse object in place");
        release(a2);
        assert!(tky_cow_reuses() >= c0 + 3);

        // Now share a3 (rc == 2): update MUST allocate a new object and keep a3 intact
        let shared = retain(a3);
        let a4 = tky_array_push(a3, tky_int(30));
        assert_ne!(a4.payload, a3.payload, "rc>1 array push must clone");
        assert_eq!(tky_array_len(a3), 2);
        assert_eq!(tky_array_len(a4), 3);
        let e0 = tky_array_get(a3, 0);
        assert_eq!(e0.payload as i64, 99);
        release(e0);
        release(a4);
        release(shared);
        release(a3);

        // 2. Map: rc == 1 reuses pointer in place; rc == 2 clones & preserves original
        let cm0 = tky_cow_reuses();
        let k1 = tky_str_from_cstr(c"alpha".as_ptr());
        let k2 = tky_str_from_cstr(c"beta".as_ptr());
        let m0 = tky_imap_empty();
        let mp0 = m0.payload;
        let m1 = tky_imap_set(m0, k1, tky_int(1));
        assert_eq!(m1.payload, mp0, "rc==1 map set must reuse object in place");
        release(m0);
        let m2 = tky_imap_set(m1, k2, tky_int(2));
        assert_eq!(m2.payload, mp0, "rc==1 map set must reuse object in place");
        release(m1);
        let m_shared = retain(m2);
        let m3 = tky_imap_remove(m2, k1);
        assert_ne!(m3.payload, m2.payload, "rc>1 map remove must clone");
        assert!(tky_imap_has(m2, k1));
        assert!(!tky_imap_has(m3, k1));
        assert_eq!(tky_imap_len(m2), 2);
        assert_eq!(tky_imap_len(m3), 1);
        release(m3);
        release(m_shared);
        let m4 = tky_imap_remove(m2, k2);
        assert_eq!(
            m4.payload, mp0,
            "rc==1 map remove must reuse object in place"
        );
        release(m2);
        release(m4);
        assert!(tky_cow_reuses() >= cm0 + 3);
        release(k1);
        release(k2);

        // 3. Set: rc == 1 reuses pointer in place; rc == 2 clones & preserves original
        let cs0 = tky_cow_reuses();
        let s0 = tky_set_empty();
        let sp0 = s0.payload;
        let s1 = tky_set_add(s0, tky_int(7));
        assert_eq!(s1.payload, sp0, "rc==1 set add must reuse object in place");
        release(s0);
        let s2 = tky_set_add(s1, tky_int(8));
        assert_eq!(s2.payload, sp0, "rc==1 set add must reuse object in place");
        release(s1);
        let s_shared = retain(s2);
        let s3 = tky_set_remove(s2, tky_int(7));
        assert_ne!(s3.payload, s2.payload, "rc>1 set remove must clone");
        assert!(tky_set_has(s2, tky_int(7)));
        assert!(!tky_set_has(s3, tky_int(7)));
        assert_eq!(tky_set_len(s2), 2);
        assert_eq!(tky_set_len(s3), 1);
        release(s3);
        release(s_shared);
        let s4 = tky_set_remove(s2, tky_int(8));
        assert_eq!(
            s4.payload, sp0,
            "rc==1 set remove must reuse object in place"
        );
        release(s2);
        release(s4);
        assert!(tky_cow_reuses() >= cs0 + 3);

        assert_eq!(
            tky_live_allocations(),
            base_allocs,
            "zero Perceus RC leaks expected"
        );
    }
}
