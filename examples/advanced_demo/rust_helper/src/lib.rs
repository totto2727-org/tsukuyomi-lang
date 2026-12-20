#[repr(C)]
pub struct TkyObjHeader {
    pub rc: u64,
    pub kind: u32,
    pub tag: u32,
    pub drop_fn: *const core::ffi::c_void,
}

#[repr(C, align(64))]
pub struct TkySlabHeader {
    pub hdr: TkyObjHeader,
    pub magic: [u8; 4],
    pub version: u32,
    pub len: u64,
    pub elem_size: u64,
    pub pad: [u8; 16],
}

const _: () = assert!(core::mem::size_of::<TkySlabHeader>() == 64);

/// Zero-copy IBSL v1 Slab Int weighted sum in Rust (`staticlib`).
#[no_mangle]
pub unsafe extern "C" fn rust_slab_weighted_sum(slab: *const TkySlabHeader) -> i64 {
    if slab.is_null() {
        return -1;
    }
    let hdr = &*slab;
    if &hdr.magic != b"IBSL" || hdr.version != 1 || hdr.elem_size != 8 {
        return -2;
    }
    let data_ptr = (slab as *const u8).add(64) as *const i64;
    let slice = core::slice::from_raw_parts(data_ptr, hdr.len as usize);
    let mut sum: i64 = 0;
    for (idx, &val) in slice.iter().enumerate() {
        sum += val * ((idx as i64) + 10);
    }
    sum
}
