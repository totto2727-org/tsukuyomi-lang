use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::c_char;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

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
    fn tky_str_from_cstr(s: *const c_char) -> TkyVal;
    fn tky_rt_release(v: TkyVal);
    fn tky_fs_write_file(path: TkyVal, content: TkyVal, out: *mut TkyOutcome) -> i32;
    fn tky_rt_self_exe_path() -> *const c_char;
    fn tky_rt_tmp_path(target: *const c_char) -> *const c_char;
    fn tky_rt_atomic_rename(src: *const c_char, dst: *const c_char) -> i64;
    fn tky_rt_unlink_file(path: *const c_char) -> i64;
    fn tky_rt_copy_atomic(src: *const c_char, dst: *const c_char) -> i64;
    fn tky_rt_file_content_sig_with(
        path: *const c_char,
        memo_dir: *const c_char,
        digest: unsafe extern "C" fn(i32, *mut u8, *mut u64) -> bool,
    ) -> *const c_char;
    fn tky_rt_dir_stats(root: *const c_char) -> *const c_char;
    fn tky_rt_prune_cache(
        root: *const c_char,
        max_bytes: i64,
        max_age_secs: i64,
        tmp_min_age_secs: i64,
    ) -> *const c_char;
    fn tky_rt_maybe_auto_prune(
        root: *const c_char,
        max_bytes: i64,
        tmp_min_age_secs: i64,
        min_interval_secs: i64,
    ) -> i64;
}

fn cstr(ptr: *const c_char) -> String {
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

fn make_tmp_dir(tag: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or(Duration::ZERO)
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "tky_rt_cache_test_{}_{}_{}",
        tag,
        std::process::id(),
        nanos
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("create tmp dir");
    dir
}

#[test]
fn atomic_write_replaces_inode_and_zero_leaks() {
    let dir = make_tmp_dir("write");
    let target = dir.join("payload.bin");
    let c_path = CString::new(target.to_str().expect("utf8")).expect("c path");
    let c_v1 = CString::new("hello-v1").expect("c v1");
    let c_v2 = CString::new("hello-v2-longer").expect("c v2");
    unsafe {
        let base = tky_live_allocations();
        let vp = tky_str_from_cstr(c_path.as_ptr());
        let v1 = tky_str_from_cstr(c_v1.as_ptr());
        let mut out = TkyOutcome {
            value: TkyVal {
                tag: 0,
                _pad: 0,
                payload: 0,
            },
        };
        assert_eq!(tky_fs_write_file(vp, v1, &mut out), 0);
        tky_rt_release(out.value);
        let ino1 = fs::metadata(&target).expect("meta1").ino();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).expect("chmod 600");

        let v2 = tky_str_from_cstr(c_v2.as_ptr());
        assert_eq!(tky_fs_write_file(vp, v2, &mut out), 0);
        tky_rt_release(out.value);
        let meta2 = fs::metadata(&target).expect("meta2");
        assert_ne!(
            ino1,
            meta2.ino(),
            "atomic rename must install a fresh inode"
        );
        assert_eq!(
            meta2.permissions().mode() & 0o777,
            0o600,
            "atomic write must preserve existing file mode"
        );
        assert_eq!(
            fs::read_to_string(&target).expect("read"),
            "hello-v2-longer"
        );

        tky_rt_release(v2);
        tky_rt_release(v1);
        tky_rt_release(vp);
        assert_eq!(tky_live_allocations(), base);
    }
    let _ = fs::remove_dir_all(&dir);
}

// Exercise runtime memoization independently of the optional E2E provider.
unsafe extern "C" fn fixture_digest(fd: i32, hash: *mut u8, total: *mut u64) -> bool {
    use std::os::fd::{AsFd, BorrowedFd};
    let fd = unsafe { BorrowedFd::borrow_raw(fd) };
    let file = fs::File::from(fd.as_fd().try_clone_to_owned().unwrap());
    unsafe {
        *total = file.metadata().unwrap().len();
        hash.write_bytes(0xab, 32);
    }
    true
}

#[test]
fn content_sig_is_path_and_inode_independent_and_memoized() {
    let dir = make_tmp_dir("sig");
    let a = dir.join("alpha_tool");
    let b = dir.join("nested").join("beta_tool");
    let memo = dir.join("memo");
    fs::create_dir_all(b.parent().expect("parent")).expect("mkdir");
    fs::write(&a, b"identical-compiler-bytes-123456").expect("write a");
    fs::write(&b, b"identical-compiler-bytes-123456").expect("write b");

    let ca = CString::new(a.to_str().expect("utf8")).expect("ca");
    let cb = CString::new(b.to_str().expect("utf8")).expect("cb");
    let cm = CString::new(memo.to_str().expect("utf8")).expect("cm");

    let sig_a =
        cstr(unsafe { tky_rt_file_content_sig_with(ca.as_ptr(), cm.as_ptr(), fixture_digest) });
    let sig_b =
        cstr(unsafe { tky_rt_file_content_sig_with(cb.as_ptr(), cm.as_ptr(), fixture_digest) });
    assert_eq!(sig_a, sig_b);
    assert!(sig_a.starts_with("31:"), "unexpected sig: {}", sig_a);
    assert_eq!(sig_a.len(), 3 + 64);

    let memo_files: Vec<_> = fs::read_dir(&memo)
        .expect("read memo")
        .filter_map(|e| e.ok())
        .collect();
    assert_eq!(memo_files.len(), 2, "expected 2 memo .sig files");

    let self_exe = cstr(unsafe { tky_rt_self_exe_path() });
    assert!(!self_exe.is_empty(), "self_exe_path must not be empty");
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn tmp_rename_unlink_copy_stats_and_prune_work() {
    let dir = make_tmp_dir("prune");
    let src = dir.join("src.bin");
    let dst = dir.join("dst.bin");
    fs::write(&src, vec![42u8; 1024]).expect("write src");

    let c_src = CString::new(src.to_str().expect("utf8")).expect("c_src");
    let c_dst = CString::new(dst.to_str().expect("utf8")).expect("c_dst");
    assert_eq!(
        unsafe { tky_rt_copy_atomic(c_src.as_ptr(), c_dst.as_ptr()) },
        0
    );
    assert_eq!(fs::read(&dst).expect("read dst").len(), 1024);

    let tmp1 = cstr(unsafe { tky_rt_tmp_path(c_dst.as_ptr()) });
    let tmp2 = cstr(unsafe { tky_rt_tmp_path(c_dst.as_ptr()) });
    assert_ne!(tmp1, tmp2);
    assert!(tmp1.contains(".tmp."));

    let c_tmp1 = CString::new(tmp1.as_str()).expect("c_tmp1");
    fs::write(&tmp1, b"stale-temp-data").expect("write tmp1");
    let moved = dir.join("moved.bin");
    let c_moved = CString::new(moved.to_str().expect("utf8")).expect("c_moved");
    assert_eq!(
        unsafe { tky_rt_atomic_rename(c_tmp1.as_ptr(), c_moved.as_ptr()) },
        0
    );
    assert!(moved.is_file());
    assert_eq!(unsafe { tky_rt_unlink_file(c_moved.as_ptr()) }, 0);
    assert!(!moved.exists());
    assert_eq!(unsafe { tky_rt_unlink_file(c_moved.as_ptr()) }, 0);

    // Leave a .tmp. file + two regular files and verify dir_stats + prune_cache
    let stale_tmp = dir.join("artifact.o.tmp.99.1.deadbeef");
    fs::write(&stale_tmp, b"partial").expect("write stale tmp");
    let c_dir = CString::new(dir.to_str().expect("utf8")).expect("c_dir");
    let stats_before = cstr(unsafe { tky_rt_dir_stats(c_dir.as_ptr()) });
    assert_eq!(stats_before, "3:2055");

    // Prune stale .tmp. with tmp_min_age_secs=0 and cap size at 1024 bytes
    let pruned = cstr(unsafe { tky_rt_prune_cache(c_dir.as_ptr(), 1024, 0, 0) });
    assert_eq!(pruned, "2:1031");
    assert!(!stale_tmp.exists());
    let stats_after = cstr(unsafe { tky_rt_dir_stats(c_dir.as_ptr()) });
    assert_eq!(stats_after, "1:1024");

    // First auto-prune runs, second within interval fast-exits 0
    assert_eq!(
        unsafe { tky_rt_maybe_auto_prune(c_dir.as_ptr(), 0, 0, 600) },
        1
    );
    assert_eq!(
        unsafe { tky_rt_maybe_auto_prune(c_dir.as_ptr(), 0, 0, 600) },
        0
    );
    assert_eq!(cstr(unsafe { tky_rt_dir_stats(c_dir.as_ptr()) }), "0:0");

    let _ = fs::remove_dir_all(&dir);
}
