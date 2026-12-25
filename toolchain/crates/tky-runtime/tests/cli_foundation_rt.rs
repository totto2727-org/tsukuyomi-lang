use std::ffi::CString;
use std::fs;
use std::os::unix::fs::symlink;
use std::path::PathBuf;

const TKY_TAG_OBJ: u32 = 3;
const TKY_DONE_OK: i32 = 0;

#[repr(C)]
#[derive(Copy, Clone)]
struct TkyVal {
    tag: u32,
    pad: u32,
    payload: u64,
}

#[repr(C)]
#[derive(Copy, Clone)]
struct TkyOutcome {
    value: TkyVal,
}

#[link(name = "tky_rt", kind = "static")]
extern "C" {
    fn tky_str_new(data: *const u8, len: usize) -> TkyVal;
    fn tky_str_len_i64(s: TkyVal) -> i64;
    fn tky_str_byte_at(s: TkyVal, idx: i64) -> i64;
    fn tky_str_index_of(hay: TkyVal, needle: TkyVal) -> i64;
    fn tky_str_contains(hay: TkyVal, needle: TkyVal) -> bool;
    fn tky_str_slice(s: TkyVal, start: i64, end: i64) -> TkyVal;
    fn tky_mut_buf_with_capacity(cap: i64) -> TkyVal;
    fn tky_mut_buf_len(buf: TkyVal) -> i64;
    fn tky_mut_buf_byte_at(buf: TkyVal, idx: i64) -> i64;
    fn tky_mut_buf_push_byte(buf: TkyVal, b: i64);
    fn tky_mut_buf_set_byte(buf: TkyVal, idx: i64, val: i64);
    fn tky_mut_buf_index_of_byte(buf: TkyVal, byte_val: i64, from: i64) -> i64;
    fn tky_mut_buf_is_aligned64(buf: TkyVal) -> bool;
    fn tky_array_len(arr: TkyVal) -> i64;
    fn tky_array_get(arr: TkyVal, idx: i64) -> TkyVal;
    fn tky_fs_lstat(path: TkyVal) -> TkyVal;
    fn tky_fs_stat(path: TkyVal) -> TkyVal;
    fn tky_fs_list_dir_types(path: TkyVal, out: *mut TkyOutcome) -> i32;
    fn tky_fs_read_bytes(path: TkyVal, out: *mut TkyOutcome) -> i32;
    fn tky_fs_write_bytes(path: TkyVal, buf: TkyVal) -> bool;
    fn tky_fs_append_bytes(path: TkyVal, buf: TkyVal) -> bool;
    fn tky_fs_remove_all(path: TkyVal, out: *mut TkyOutcome) -> i32;
    fn tky_fs_readlink(path: TkyVal, out: *mut TkyOutcome) -> i32;
    fn tky_fs_chmod(path: TkyVal, mode: i64, out: *mut TkyOutcome) -> i32;
    fn tky_fs_mkdtemp(prefix: TkyVal, out: *mut TkyOutcome) -> i32;
    fn tky_env_entries() -> TkyVal;
    fn tky_list_len(list: TkyVal) -> i64;
    fn tky_list_get(list: TkyVal, idx: i64) -> TkyVal;
    fn tky_sys_random_bytes(count: i64, out: *mut TkyOutcome) -> i32;
    fn tky_sys_umask() -> i64;
    fn tky_sys_uid() -> i64;
    fn tky_sys_exit(code: i64) -> i32;
    fn tky_proc_set_exit_code(code: i64);
    fn tky_proc_get_exit_code() -> i32;
    fn tky_io_write_stdout_bytes(buf: TkyVal);
    fn tky_io_is_tty(fd: i64) -> bool;
    fn tky_rt_release(v: TkyVal);
    fn tky_live_allocations() -> i64;
}

unsafe fn mk_str(s: &[u8]) -> TkyVal {
    tky_str_new(s.as_ptr(), s.len())
}

unsafe fn str_eq_bytes(v: TkyVal, expected: &[u8]) -> bool {
    let n = tky_str_len_i64(v);
    if n != expected.len() as i64 {
        return false;
    }
    for (i, &b) in expected.iter().enumerate() {
        if tky_str_byte_at(v, i as i64) != b as i64 {
            return false;
        }
    }
    true
}

fn temp_dir(name: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("tky-cli-rt-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).expect("create temp dir");
    p
}

static RT_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

#[test]
fn string_search_slice_and_buf_set_byte_zero_leak() {
    let _guard = RT_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    unsafe {
        let base = tky_live_allocations();
        let hay = mk_str(b"abracadabra-needle-xyz");
        let empty = mk_str(b"");
        let one = mk_str(b"n");
        let two = mk_str(b"xy");
        let multi = mk_str(b"needle");
        let miss = mk_str(b"nope");

        assert_eq!(tky_str_index_of(hay, empty), 0);
        assert_eq!(tky_str_index_of(hay, one), 12);
        assert_eq!(tky_str_index_of(hay, two), 19);
        assert_eq!(tky_str_index_of(hay, multi), 12);
        assert_eq!(tky_str_index_of(hay, miss), -1);
        assert!(tky_str_contains(hay, multi));
        assert!(!tky_str_contains(hay, miss));

        assert_eq!(tky_str_byte_at(hay, 0), b'a' as i64);
        assert_eq!(tky_str_byte_at(hay, -1), -1);
        assert_eq!(tky_str_byte_at(hay, 999), -1);

        let same = tky_str_slice(hay, 0, tky_str_len_i64(hay));
        assert_eq!(same.tag, TKY_TAG_OBJ);
        assert_eq!(same.payload, hay.payload);
        let empty_sl = tky_str_slice(hay, 5, 5);
        assert_eq!(tky_str_len_i64(empty_sl), 0);

        let buf = tky_mut_buf_with_capacity(8);
        assert!(tky_mut_buf_is_aligned64(buf));
        tky_mut_buf_push_byte(buf, 0x11);
        tky_mut_buf_push_byte(buf, 0x22);
        tky_mut_buf_push_byte(buf, 0x00);
        tky_mut_buf_set_byte(buf, 1, 0x7f);
        tky_mut_buf_set_byte(buf, -1, 0xff);
        tky_mut_buf_set_byte(buf, 10, 0xff);
        assert_eq!(tky_mut_buf_len(buf), 3);
        assert_eq!(tky_mut_buf_byte_at(buf, 0), 0x11);
        assert_eq!(tky_mut_buf_byte_at(buf, 1), 0x7f);
        assert_eq!(tky_mut_buf_byte_at(buf, 2), 0x00);
        assert_eq!(tky_mut_buf_byte_at(buf, 9), 0);

        tky_rt_release(buf);
        tky_rt_release(empty_sl);
        tky_rt_release(same);
        tky_rt_release(miss);
        tky_rt_release(multi);
        tky_rt_release(two);
        tky_rt_release(one);
        tky_rt_release(empty);
        tky_rt_release(hay);
        assert_eq!(tky_live_allocations(), base);
    }
}

#[test]
fn fs_lstat_list_dir_types_and_binary_roundtrip_zero_leak() {
    let _guard = RT_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let root = temp_dir("fs");
    let sub = root.join("sub");
    fs::create_dir_all(&sub).expect("create sub");
    let file_path = root.join("bin.dat");
    let empty_path = root.join("empty.dat");
    let link_path = root.join("link_to_bin");
    let missing_path = root.join("does_not_exist");
    symlink(&file_path, &link_path).expect("create symlink");
    fs::write(&empty_path, []).expect("write empty");

    let raw_bytes: [u8; 6] = [0x00, 0xff, 0x80, 0x01, 0x0a, 0x00];
    let to_c = |p: &PathBuf| CString::new(p.to_string_lossy().as_bytes()).expect("cstr");

    unsafe {
        let base = tky_live_allocations();
        let fp = mk_str(to_c(&file_path).as_bytes());
        let ep = mk_str(to_c(&empty_path).as_bytes());
        let dp = mk_str(to_c(&sub).as_bytes());
        let lp = mk_str(to_c(&link_path).as_bytes());
        let mp = mk_str(to_c(&missing_path).as_bytes());
        let rp = mk_str(to_c(&root).as_bytes());

        let wbuf = tky_mut_buf_with_capacity(6);
        for &b in &raw_bytes {
            tky_mut_buf_push_byte(wbuf, b as i64);
        }
        assert!(tky_fs_write_bytes(fp, wbuf));
        assert!(!tky_fs_write_bytes(dp, wbuf));

        let mut out = TkyOutcome {
            value: TkyVal {
                tag: 0,
                pad: 0,
                payload: 0,
            },
        };
        assert_eq!(tky_fs_read_bytes(fp, &mut out), TKY_DONE_OK);
        let rbuf = out.value;
        assert!(tky_mut_buf_is_aligned64(rbuf));
        assert_eq!(tky_mut_buf_len(rbuf), raw_bytes.len() as i64);
        for (i, &b) in raw_bytes.iter().enumerate() {
            assert_eq!(tky_mut_buf_byte_at(rbuf, i as i64), b as i64);
        }
        tky_rt_release(rbuf);

        assert_eq!(tky_fs_read_bytes(ep, &mut out), TKY_DONE_OK);
        let ebuf = out.value;
        assert_eq!(tky_mut_buf_len(ebuf), 0);
        tky_rt_release(ebuf);

        assert_ne!(tky_fs_read_bytes(mp, &mut out), TKY_DONE_OK);
        tky_rt_release(out.value);
        assert_ne!(tky_fs_read_bytes(dp, &mut out), TKY_DONE_OK);
        tky_rt_release(out.value);

        let st_file = tky_fs_lstat(fp);
        assert_eq!(tky_array_len(st_file), 9);
        assert_eq!(tky_array_get(st_file, 0).payload, 1);
        assert_eq!(tky_array_get(st_file, 1).payload, 1);
        assert_eq!(tky_array_get(st_file, 2).payload, raw_bytes.len() as u64);

        let st_dir = tky_fs_lstat(dp);
        assert_eq!(tky_array_get(st_dir, 0).payload, 1);
        assert_eq!(tky_array_get(st_dir, 1).payload, 2);

        let st_link = tky_fs_lstat(lp);
        assert_eq!(tky_array_get(st_link, 0).payload, 1);
        assert_eq!(tky_array_get(st_link, 1).payload, 3);

        let st_link_follow = tky_fs_stat(lp);
        assert_eq!(tky_array_get(st_link_follow, 0).payload, 1);
        assert_eq!(tky_array_get(st_link_follow, 1).payload, 1);
        assert_eq!(
            tky_array_get(st_link_follow, 2).payload,
            raw_bytes.len() as u64
        );

        let abuf = tky_mut_buf_with_capacity(2);
        tky_mut_buf_push_byte(abuf, 0x41);
        tky_mut_buf_push_byte(abuf, 0x42);
        assert!(tky_fs_append_bytes(fp, abuf));
        assert_eq!(tky_fs_read_bytes(fp, &mut out), TKY_DONE_OK);
        let rbuf2 = out.value;
        assert_eq!(tky_mut_buf_len(rbuf2), (raw_bytes.len() + 2) as i64);
        assert_eq!(tky_mut_buf_index_of_byte(rbuf2, 0x42, 0), 7);
        assert_eq!(tky_mut_buf_index_of_byte(rbuf2, 0x42, 8), -1);
        assert_eq!(tky_mut_buf_index_of_byte(rbuf2, 0x00, -5), 0);
        tky_rt_release(rbuf2);
        tky_rt_release(abuf);

        let empty_out = tky_mut_buf_with_capacity(0);
        tky_io_write_stdout_bytes(empty_out);
        tky_rt_release(empty_out);

        tky_proc_set_exit_code(42);
        assert_eq!(tky_proc_get_exit_code(), 42);
        tky_proc_set_exit_code(0);
        assert_eq!(tky_proc_get_exit_code(), 0);
        tky_rt_release(st_link_follow);

        let st_miss = tky_fs_lstat(mp);
        assert_eq!(tky_array_get(st_miss, 0).payload, 0);
        assert_eq!(tky_array_get(st_miss, 1).payload, 0);

        assert_eq!(tky_fs_list_dir_types(rp, &mut out), TKY_DONE_OK);
        let entries = out.value;
        let count = tky_array_len(entries);
        assert_eq!(count, 4);
        let mut saw_file = false;
        let mut saw_dir = false;
        let mut saw_link = false;
        let mut saw_empty = false;
        for i in 0..count {
            let item = tky_array_get(entries, i);
            if str_eq_bytes(item, b"1bin.dat") {
                saw_file = true;
            } else if str_eq_bytes(item, b"1empty.dat") {
                saw_empty = true;
            } else if str_eq_bytes(item, b"2sub") {
                saw_dir = true;
            } else if str_eq_bytes(item, b"3link_to_bin") {
                saw_link = true;
            }
            tky_rt_release(item);
        }
        assert!(saw_file && saw_dir && saw_link && saw_empty);
        tky_rt_release(entries);

        assert!(!tky_io_is_tty(-1));

        tky_rt_release(st_miss);
        tky_rt_release(st_link);
        tky_rt_release(st_dir);
        tky_rt_release(st_file);
        tky_rt_release(wbuf);
        tky_rt_release(rp);
        tky_rt_release(mp);
        tky_rt_release(lp);
        tky_rt_release(dp);
        tky_rt_release(ep);
        tky_rt_release(fp);
        assert_eq!(tky_live_allocations(), base);
    }

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn sys_csprng_posix_and_symlink_safe_remove_all_zero_leak() {
    use std::os::unix::fs::PermissionsExt;
    let _guard = RT_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());

    unsafe {
        let base = tky_live_allocations();
        let mut out = TkyOutcome {
            value: TkyVal {
                tag: 0,
                pad: 0,
                payload: 0,
            },
        };

        // 1. OS CSPRNG
        assert_eq!(tky_sys_random_bytes(0, &mut out), TKY_DONE_OK);
        let empty = out.value;
        assert_eq!(tky_array_len(empty), 0);
        tky_rt_release(empty);

        assert_eq!(tky_sys_random_bytes(32, &mut out), TKY_DONE_OK);
        let r1 = out.value;
        assert_eq!(tky_array_len(r1), 32);
        assert_eq!(tky_sys_random_bytes(32, &mut out), TKY_DONE_OK);
        let r2 = out.value;
        assert_eq!(tky_array_len(r2), 32);
        let mut differs = false;
        for i in 0..32 {
            let b1 = tky_array_get(r1, i).payload;
            let b2 = tky_array_get(r2, i).payload;
            assert!(b1 <= 255 && b2 <= 255);
            if b1 != b2 {
                differs = true;
            }
        }
        assert!(differs, "two 32-byte OS CSPRNG draws must differ");
        tky_rt_release(r1);
        tky_rt_release(r2);

        // Negative count raises IoError
        assert_ne!(tky_sys_random_bytes(-1, &mut out), TKY_DONE_OK);
        tky_rt_release(out.value);

        // 2. umask, uid, env_entries
        let um = tky_sys_umask();
        assert!((0..=0o777).contains(&um));
        assert!(tky_sys_uid() >= 0);

        let entries = tky_env_entries();
        let elen = tky_list_len(entries);
        assert!(elen > 0);
        let path_prefix = mk_str(b"PATH=");
        let mut saw_path = false;
        for i in 0..elen {
            let item = tky_list_get(entries, i);
            if tky_str_index_of(item, path_prefix) == 0 {
                saw_path = true;
            }
            tky_rt_release(item);
        }
        assert!(saw_path);
        tky_rt_release(path_prefix);
        tky_rt_release(entries);

        // 3. mkdtemp, chmod, readlink, and symlink-safe removeAll
        let prefix = mk_str(b"/tmp/tky-rt-mkdtemp-");
        assert_eq!(tky_fs_mkdtemp(prefix, &mut out), TKY_DONE_OK);
        let sandbox_val = out.value;
        let slen = tky_str_len_i64(sandbox_val) as usize;
        let mut sandbox_bytes = Vec::with_capacity(slen);
        for i in 0..slen {
            sandbox_bytes.push(tky_str_byte_at(sandbox_val, i as i64) as u8);
        }
        let sandbox_dir = PathBuf::from(String::from_utf8(sandbox_bytes).expect("utf8"));
        assert!(sandbox_dir.is_dir());

        // External target directory that MUST NOT be deleted when a symlink inside sandbox is removed
        let ext_prefix = mk_str(b"/tmp/tky-rt-ext-target-");
        assert_eq!(tky_fs_mkdtemp(ext_prefix, &mut out), TKY_DONE_OK);
        let ext_val = out.value;
        let el = tky_str_len_i64(ext_val) as usize;
        let mut ext_bytes = Vec::with_capacity(el);
        for i in 0..el {
            ext_bytes.push(tky_str_byte_at(ext_val, i as i64) as u8);
        }
        let ext_dir = PathBuf::from(String::from_utf8(ext_bytes).expect("utf8"));
        let ext_keep = ext_dir.join("keep.txt");
        fs::write(&ext_keep, b"do not delete").expect("write ext_keep");

        // Create nested dir, file, chmod, and symlink to ext_dir
        let sub = sandbox_dir.join("sub");
        fs::create_dir_all(&sub).expect("mkdir sub");
        let fpath = sub.join("secret.txt");
        fs::write(&fpath, b"hello").expect("write secret");
        let fpath_val = mk_str(fpath.to_str().unwrap().as_bytes());
        assert_eq!(tky_fs_chmod(fpath_val, 0o600, &mut out), TKY_DONE_OK);
        tky_rt_release(out.value);
        let perm = fs::metadata(&fpath).expect("meta").permissions().mode() & 0o777;
        assert_eq!(perm, 0o600);

        let link_path = sandbox_dir.join("link_to_ext");
        symlink(&ext_dir, &link_path).expect("symlink");
        let link_val = mk_str(link_path.to_str().unwrap().as_bytes());
        assert_eq!(tky_fs_readlink(link_val, &mut out), TKY_DONE_OK);
        let target_val = out.value;
        assert!(str_eq_bytes(
            target_val,
            ext_dir.to_str().unwrap().as_bytes()
        ));
        tky_rt_release(target_val);

        // removeAll on sandbox_dir must remove sandbox_dir & symlink, NEVER touching ext_dir/keep.txt
        assert_eq!(tky_fs_remove_all(sandbox_val, &mut out), TKY_DONE_OK);
        tky_rt_release(out.value);
        assert!(!sandbox_dir.exists());
        assert!(ext_keep.exists());

        // Refuses empty and "/"
        let root_slash = mk_str(b"/");
        assert_ne!(tky_fs_remove_all(root_slash, &mut out), TKY_DONE_OK);
        tky_rt_release(out.value);
        tky_rt_release(root_slash);

        // Cleanup ext_dir via removeAll
        assert_eq!(tky_fs_remove_all(ext_val, &mut out), TKY_DONE_OK);
        tky_rt_release(out.value);
        assert!(!ext_dir.exists());

        tky_rt_release(link_val);
        tky_rt_release(fpath_val);
        tky_rt_release(ext_val);
        tky_rt_release(ext_prefix);
        tky_rt_release(sandbox_val);
        tky_rt_release(prefix);

        assert_eq!(tky_live_allocations(), base);
    }
}

#[test]
fn sys_exit_sets_exit_code_and_returns_done_exit() {
    let _guard = RT_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    unsafe {
        assert_eq!(tky_sys_exit(42), 3);
        assert_eq!(tky_proc_get_exit_code(), 42);
        assert_eq!(tky_sys_exit(0), 3);
        assert_eq!(tky_proc_get_exit_code(), 0);
    }
}
