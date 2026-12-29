mod ops;
mod wire;

use std::cell::RefCell;
use std::panic::{AssertUnwindSafe, catch_unwind};

use wire::{BridgeError, ErrorKind, Reader, Writer};

pub const STATUS_OK: i32 = 0;
pub const STATUS_INVALID_ARG: i32 = 1;
pub const STATUS_PANIC: i32 = 2;

const TLS_OUT_MAX_RETAINED_CAP: usize = 1024 * 1024;

thread_local! {
    static TLS_OUT: RefCell<Writer> = RefCell::new(Writer::default());
}

fn dispatch_into(req: &[u8], out: &mut Writer) {
    out.clear();
    out.shrink_if_oversized(TLS_OUT_MAX_RETAINED_CAP);
    let res = Reader::new(req)
        .and_then(|mut reader| ops::dispatch(&mut reader, out))
        .and_then(|()| out.finish());
    if let Err(err) = res {
        out.write_err(&err);
    }
}

/// Dispatch a length-delimited binary `@git` request into the thread-local response buffer.
///
/// # Safety
/// - `req_ptr` must be readable for `req_len` bytes when `req_len > 0`.
/// - `out_ptr` and `out_len` must be valid, aligned, writable pointers.
/// - The returned slice remains valid on the calling thread until the next call to
///   `tky_git_dispatch_bin` or `tky_git_tls_clear` on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_git_dispatch_bin(
    req_ptr: *const u8,
    req_len: usize,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return STATUS_INVALID_ARG;
    }
    unsafe {
        *out_ptr = std::ptr::null();
        *out_len = 0;
    }
    if req_len > 0 && req_ptr.is_null() {
        return STATUS_INVALID_ARG;
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let req = if req_len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(req_ptr, req_len) }
        };
        TLS_OUT.with(|cell| {
            let mut writer = cell.borrow_mut();
            dispatch_into(req, &mut writer);
            let slice = writer.as_slice();
            unsafe {
                *out_ptr = slice.as_ptr();
                *out_len = slice.len();
            }
        });
    }));
    match result {
        Ok(()) => STATUS_OK,
        Err(_) => {
            TLS_OUT.with(|cell| {
                if let Ok(mut writer) = cell.try_borrow_mut() {
                    writer.write_err(&BridgeError::new(
                        ErrorKind::Io,
                        "internal panic caught in tky-git-bridge",
                    ));
                    let slice = writer.as_slice();
                    unsafe {
                        *out_ptr = slice.as_ptr();
                        *out_len = slice.len();
                    }
                }
            });
            STATUS_PANIC
        }
    }
}

/// Dispatch a length-delimited binary `@git` request and return a heap-allocated owned buffer.
///
/// # Safety
/// - `req_ptr` must be readable for `req_len` bytes when `req_len > 0`.
/// - `out_ptr` and `out_len` must be valid, aligned, writable pointers.
/// - Non-empty buffers returned with `STATUS_OK` must be released via `tky_git_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_git_dispatch_alloc(
    req_ptr: *const u8,
    req_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return STATUS_INVALID_ARG;
    }
    unsafe {
        *out_ptr = std::ptr::null_mut();
        *out_len = 0;
    }
    if req_len > 0 && req_ptr.is_null() {
        return STATUS_INVALID_ARG;
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let req = if req_len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(req_ptr, req_len) }
        };
        let mut writer = Writer::default();
        dispatch_into(req, &mut writer);
        let boxed = writer.into_vec().into_boxed_slice();
        let len = boxed.len();
        if len > 0 {
            let ptr = Box::into_raw(boxed) as *mut u8;
            unsafe {
                *out_ptr = ptr;
                *out_len = len;
            }
        }
    }));
    match result {
        Ok(()) => STATUS_OK,
        Err(_) => STATUS_PANIC,
    }
}

/// Release a buffer previously returned by `tky_git_dispatch_alloc`.
///
/// # Safety
/// `ptr` must be null (or `len == 0`) or a buffer previously returned by
/// `tky_git_dispatch_alloc` with the exact returned `len`, and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_git_free(ptr: *mut u8, len: usize) {
    if ptr.is_null() || len == 0 {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)));
    }));
}

/// Clear and release memory retained by the calling thread's TLS response buffer.
#[unsafe(no_mangle)]
pub extern "C" fn tky_git_tls_clear() {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        TLS_OUT.with(|cell| {
            if let Ok(mut writer) = cell.try_borrow_mut() {
                *writer = Writer::default();
            }
        });
    }));
}

#[cfg(test)]
mod tests {
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicU64, Ordering};

    use super::*;
    use crate::wire::{Op, PROTOCOL_VERSION};

    static COUNTER: AtomicU64 = AtomicU64::new(0);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            let id = COUNTER.fetch_add(1, Ordering::Relaxed);
            let pid = std::process::id();
            let path = std::env::temp_dir().join(format!("tky-git-bridge-test-{pid}-{id}-{label}"));
            let _ = std::fs::remove_dir_all(&path);
            std::fs::create_dir_all(&path).expect("create temp dir");
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }

        fn str_path(&self) -> &str {
            self.0.to_str().expect("utf8 temp path")
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    struct Req {
        w: Writer,
    }

    impl Req {
        fn new(op: Op) -> Self {
            let mut w = Writer::default();
            w.write_u8(PROTOCOL_VERSION);
            w.write_u8(op as u8);
            Self { w }
        }

        fn str(mut self, s: &str) -> Self {
            self.w.write_str(s).expect("write str");
            self
        }

        fn bool(mut self, b: bool) -> Self {
            self.w.write_bool(b);
            self
        }

        fn u8(mut self, v: u8) -> Self {
            self.w.write_u8(v);
            self
        }

        fn u32(mut self, v: u32) -> Self {
            self.w.write_u32(v);
            self
        }

        fn i64(mut self, v: i64) -> Self {
            self.w.write_i64_signed(v);
            self
        }

        fn str_list(mut self, items: &[&str]) -> Self {
            self.w.write_len(items.len()).expect("write len");
            for item in items {
                self.w.write_str(item).expect("write item");
            }
            self
        }

        fn send(&self) -> Vec<u8> {
            let req = self.w.as_slice();
            let mut out_ptr: *const u8 = std::ptr::null();
            let mut out_len: usize = 0;
            let rc = unsafe {
                tky_git_dispatch_bin(req.as_ptr(), req.len(), &mut out_ptr, &mut out_len)
            };
            assert_eq!(rc, STATUS_OK);
            unsafe { std::slice::from_raw_parts(out_ptr, out_len) }.to_vec()
        }
    }

    fn expect_ok(bytes: &[u8]) -> Reader<'_> {
        let mut r = Reader::new(bytes).expect("valid frame");
        let tag = r.read_u8().expect("ok tag");
        if tag != 1 {
            let kind = r.read_u8().expect("err kind");
            let msg = r.read_str().expect("err msg");
            panic!("expected ok frame, got err kind={kind}: {msg}");
        }
        r
    }

    fn expect_err(bytes: &[u8]) -> (u8, String) {
        let mut r = Reader::new(bytes).expect("valid frame");
        assert_eq!(r.read_u8().expect("err tag"), 0, "expected err frame");
        let kind = r.read_u8().expect("err kind");
        let msg = r.read_str().expect("err msg");
        (kind, msg)
    }

    fn write_file(base: &Path, rel: &str, bytes: &[u8]) {
        let p = base.join(rel);
        if let Some(parent) = p.parent() {
            std::fs::create_dir_all(parent).expect("mkdir parent");
        }
        std::fs::write(p, bytes).expect("write file");
    }

    fn init_normal_repo(dir: &TempDir) -> String {
        let resp = Req::new(Op::Init).str(dir.str_path()).bool(false).send();
        let mut r = expect_ok(&resp);
        let git_dir = r.read_str().expect("git_dir");
        let work_dir = r.read_str().expect("work_dir");
        let is_bare = r.read_bool().expect("is_bare");
        assert!(!git_dir.is_empty());
        assert!(!work_dir.is_empty());
        assert!(!is_bare);
        git_dir
    }

    #[test]
    fn full_local_lifecycle_and_binary_roundtrip() {
        let dir = TempDir::new("lifecycle");
        let git_dir = init_normal_repo(&dir);

        // Append local config value so configGet reads it.
        let cfg_path = Path::new(&git_dir).join("config");
        let mut cfg = std::fs::read_to_string(&cfg_path).expect("read config");
        cfg.push_str("\n[user]\n\tname = Ada\n\temail = ada@example.test\n[custom]\n\tflag = ok\n");
        std::fs::write(&cfg_path, cfg).expect("write config");

        let cfg_resp = Req::new(Op::ConfigGet)
            .str(&git_dir)
            .str("custom.flag")
            .send();
        let mut r = expect_ok(&cfg_resp);
        assert_eq!(r.read_u8().expect("present"), 1);
        assert_eq!(r.read_str().expect("value"), "ok");

        let cfg_miss = Req::new(Op::ConfigGet)
            .str(&git_dir)
            .str("custom.missing")
            .send();
        let mut r = expect_ok(&cfg_miss);
        assert_eq!(r.read_u8().expect("absent"), 0);

        // Unborn HEAD and empty log.
        let head_resp = Req::new(Op::Head).str(&git_dir).send();
        let mut r = expect_ok(&head_resp);
        assert!(!r.read_bool().expect("detached"));
        assert!(r.read_bool().expect("unborn"));
        let head_ref = r.read_str().expect("ref_name");
        assert!(head_ref.starts_with("refs/heads/"));
        assert_eq!(r.read_str().expect("oid"), "");

        let empty_log = Req::new(Op::Log)
            .str(&git_dir)
            .str("HEAD")
            .u32(10)
            .bool(false)
            .send();
        let mut r = expect_ok(&empty_log);
        assert_eq!(r.read_u32().expect("log count"), 0);

        // Populate working tree including .gitignore, nested file, and binary blob with NUL.
        write_file(dir.path(), ".gitignore", b"ignored.log\nbuild/\n");
        write_file(dir.path(), "hello.txt", b"line1\nline2\nline3\n");
        write_file(dir.path(), "sub/note.txt", b"nested\n");
        write_file(dir.path(), "bin.dat", &[0, 1, 2, 0xff, 0, 42]);
        write_file(dir.path(), "ignored.log", b"skip me");

        // isIgnored.
        let ign_yes = Req::new(Op::IsIgnored)
            .str(&git_dir)
            .str("ignored.log")
            .send();
        assert!(expect_ok(&ign_yes).read_bool().expect("ignored bool"));
        let ign_no = Req::new(Op::IsIgnored)
            .str(&git_dir)
            .str("hello.txt")
            .send();
        assert!(!expect_ok(&ign_no).read_bool().expect("not ignored"));

        // Status excludes ignored.log and shows untracked files.
        let st_resp = Req::new(Op::Status).str(&git_dir).send();
        let mut r = expect_ok(&st_resp);
        let count = r.read_u32().expect("status count");
        let mut seen = Vec::new();
        for _ in 0..count {
            let p = r.read_str().expect("path");
            let _old = r.read_str().expect("old");
            let _idx = r.read_u8().expect("idx");
            let _wt = r.read_u8().expect("wt");
            seen.push(p);
        }
        assert!(seen.contains(&"hello.txt".to_owned()));
        assert!(!seen.contains(&"ignored.log".to_owned()));

        // Discover from nested subdirectory and open directly.
        let sub = dir.path().join("sub");
        let disc = Req::new(Op::Discover)
            .str(sub.to_str().expect("sub"))
            .send();
        let mut r = expect_ok(&disc);
        assert_eq!(r.read_str().expect("disc git_dir"), git_dir);

        let opened = Req::new(Op::Open).str(dir.str_path()).send();
        let mut r = expect_ok(&opened);
        assert_eq!(r.read_str().expect("open git_dir"), git_dir);

        // Stage files (including binary).
        let stg = Req::new(Op::Stage)
            .str(&git_dir)
            .str_list(&[".gitignore", "hello.txt", "sub/note.txt", "bin.dat"])
            .send();
        expect_ok(&stg);

        // HeadToIndex diff shows staged additions.
        let d_staged = Req::new(Op::Diff).str(&git_dir).u8(2).send();
        let mut r = expect_ok(&d_staged);
        let file_count = r.read_u32().expect("diff count");
        assert!(file_count >= 4);

        // Commit 1 using repo config fallback for author/committer and negative tz offset.
        let c1_resp = Req::new(Op::Commit)
            .str(&git_dir)
            .str("initial commit\nbody line")
            .str("")
            .str("")
            .str("")
            .str("")
            .i64(1_700_000_000)
            .i64(-300)
            .send();
        let c1 = expect_ok(&c1_resp).read_str().expect("c1 oid");
        assert_eq!(c1.len(), 40);

        // Read binary blob back verbatim via HEAD:bin.dat.
        let blob_resp = Req::new(Op::ReadBlob)
            .str(&git_dir)
            .str("HEAD:bin.dat")
            .send();
        let raw_blob = expect_ok(&blob_resp)
            .read_bytes()
            .expect("blob bytes")
            .to_vec();
        assert_eq!(raw_blob, vec![0, 1, 2, 0xff, 0, 42]);

        // List tree.
        let tree_resp = Req::new(Op::ListTree).str(&git_dir).str("HEAD").send();
        let mut r = expect_ok(&tree_resp);
        let tcount = r.read_u32().expect("tree count");
        assert_eq!(tcount, 4);

        // Read commit verifies negative tz offset preserved.
        let rc_resp = Req::new(Op::ReadCommit).str(&git_dir).str(&c1).send();
        let mut r = expect_ok(&rc_resp);
        assert_eq!(r.read_str().expect("oid"), c1);
        let _tree = r.read_str().expect("tree");
        assert_eq!(r.read_u32().expect("parents"), 0);
        assert_eq!(r.read_str().expect("author name"), "Ada");
        assert_eq!(r.read_str().expect("author email"), "ada@example.test");
        assert_eq!(r.read_i64_signed().expect("ts"), 1_700_000_000);
        assert_eq!(r.read_i64_signed().expect("tz"), -300);

        // Modify hello.txt -> check IndexToWorktree diff hunks.
        write_file(dir.path(), "hello.txt", b"line1\nchanged\nline3\n");
        let d_wt = Req::new(Op::Diff).str(&git_dir).u8(1).send();
        let mut r = expect_ok(&d_wt);
        assert_eq!(r.read_u32().expect("wt diff files"), 1);
        assert_eq!(r.read_str().expect("old"), "hello.txt");
        assert_eq!(r.read_str().expect("new"), "hello.txt");
        assert_eq!(r.read_u8().expect("status"), crate::ops::DIFF_MODIFIED);
        assert!(!r.read_bool().expect("is_binary"));
        assert!(r.read_u32().expect("hunks") >= 1);

        // Stage modification, then unstage restores HEAD entry.
        expect_ok(
            &Req::new(Op::Stage)
                .str(&git_dir)
                .str_list(&["hello.txt"])
                .send(),
        );
        expect_ok(
            &Req::new(Op::Unstage)
                .str(&git_dir)
                .str_list(&["hello.txt"])
                .send(),
        );
        let d_staged_after = Req::new(Op::Diff).str(&git_dir).u8(2).send();
        assert_eq!(expect_ok(&d_staged_after).read_u32().expect("count"), 0);

        // Re-stage & commit 2 with explicit author/committer.
        expect_ok(
            &Req::new(Op::Stage)
                .str(&git_dir)
                .str_list(&["hello.txt"])
                .send(),
        );
        let c2 = expect_ok(
            &Req::new(Op::Commit)
                .str(&git_dir)
                .str("update hello")
                .str("Bob")
                .str("bob@example.test")
                .str("Carol")
                .str("carol@example.test")
                .i64(1_700_000_100)
                .i64(540)
                .send(),
        )
        .read_str()
        .expect("c2 oid");

        // TreeToTree diff between c1 and c2.
        let d_tt = Req::new(Op::Diff)
            .str(&git_dir)
            .u8(0)
            .str(&c1)
            .str(&c2)
            .send();
        let mut r = expect_ok(&d_tt);
        assert_eq!(r.read_u32().expect("tt files"), 1);

        // revParse and log.
        let rp = expect_ok(&Req::new(Op::RevParse).str(&git_dir).str("HEAD").send())
            .read_str()
            .expect("rp");
        assert_eq!(rp, c2);

        let log_resp = Req::new(Op::Log)
            .str(&git_dir)
            .str("HEAD")
            .u32(1)
            .bool(true)
            .send();
        let mut r = expect_ok(&log_resp);
        assert_eq!(r.read_u32().expect("capped log"), 1);
        assert_eq!(r.read_str().expect("latest oid"), c2);

        // Create a tag ref and a linked worktree metadata entry (without spawning git).
        write_file(
            Path::new(&git_dir),
            "refs/tags/v0.1.0",
            format!("{c2}\n").as_bytes(),
        );
        let wt_meta = Path::new(&git_dir).join("worktrees/feat");
        write_file(&wt_meta, "gitdir", b"/nonexistent/tky-git-wt/.git\n");
        write_file(&wt_meta, "HEAD", b"ref: refs/heads/feat\n");
        write_file(&wt_meta, "locked", b"maintenance\n");

        let refs_resp = Req::new(Op::Refs).str(&git_dir).send();
        let mut r = expect_ok(&refs_resp);
        let rcount = r.read_u32().expect("refs count");
        assert!(rcount >= 2);

        let wts_resp = Req::new(Op::Worktrees).str(&git_dir).send();
        let mut r = expect_ok(&wts_resp);
        let wt_count = r.read_u32().expect("wt count");
        assert_eq!(wt_count, 2);
        let _main_name = r.read_str().expect("main name");
        let _main_gd = r.read_str().expect("main gd");
        let _main_wd = r.read_str().expect("main wd");
        let _main_oid = r.read_str().expect("main oid");
        let _main_ref = r.read_str().expect("main ref");
        assert!(r.read_bool().expect("is_main"));
        let _main_bare = r.read_bool().expect("is_bare");
        let _main_locked = r.read_bool().expect("is_locked");
        let _main_reason = r.read_str().expect("reason");
        let _main_prunable = r.read_bool().expect("prunable");
        assert_eq!(r.read_str().expect("linked name"), "feat");
        let _lgd = r.read_str().expect("lgd");
        let _lwd = r.read_str().expect("lwd");
        let _loid = r.read_str().expect("loid");
        let _lref = r.read_str().expect("lref");
        assert!(!r.read_bool().expect("not main"));
        assert!(!r.read_bool().expect("not bare"));
        assert!(r.read_bool().expect("is locked"));
        assert_eq!(r.read_str().expect("lock reason"), "maintenance");
        assert!(!r.read_bool().expect("locked is not prunable"));

        // Stage deletion of tracked file and commit.
        std::fs::remove_file(dir.path().join("sub/note.txt")).expect("rm note");
        expect_ok(
            &Req::new(Op::Stage)
                .str(&git_dir)
                .str_list(&["sub/note.txt"])
                .send(),
        );
        expect_ok(
            &Req::new(Op::Commit)
                .str(&git_dir)
                .str("remove note")
                .str("Ada")
                .str("ada@example.test")
                .str("")
                .str("")
                .i64(1_700_000_200)
                .i64(0)
                .send(),
        );
    }

    #[test]
    fn bare_repo_error_paths_and_unsupported_ops() {
        let bare = TempDir::new("bare");
        let resp = Req::new(Op::Init).str(bare.str_path()).bool(true).send();
        let mut r = expect_ok(&resp);
        let git_dir = r.read_str().expect("bare git_dir");
        let work_dir = r.read_str().expect("bare work_dir");
        assert!(work_dir.is_empty());
        assert!(r.read_bool().expect("is_bare"));

        let (k, _) = expect_err(&Req::new(Op::Status).str(&git_dir).send());
        assert_eq!(k, ErrorKind::Unsupported as u8);

        let (k, _) = expect_err(&Req::new(Op::Stage).str(&git_dir).str_list(&["a"]).send());
        assert_eq!(k, ErrorKind::Unsupported as u8);

        let (k, _) = expect_err(&Req::new(Op::IsIgnored).str(&git_dir).str("a").send());
        assert_eq!(k, ErrorKind::Unsupported as u8);

        let (k, _) = expect_err(
            &Req::new(Op::Open)
                .str("/nonexistent/tky-git-missing-repo")
                .send(),
        );
        assert_eq!(k, ErrorKind::NotARepository as u8);

        let (k, _) = expect_err(
            &Req::new(Op::Discover)
                .str("/nonexistent/tky-git-missing-dir")
                .send(),
        );
        assert_eq!(k, ErrorKind::NotARepository as u8);

        let (k, _) = expect_err(
            &Req::new(Op::RevParse)
                .str(&git_dir)
                .str("no-such-ref")
                .send(),
        );
        assert!(k == ErrorKind::ObjectNotFound as u8 || k == ErrorKind::InvalidRef as u8);

        let (k, _) = expect_err(
            &Req::new(Op::Commit)
                .str(&git_dir)
                .str(" ")
                .str("A")
                .str("a@b")
                .str("")
                .str("")
                .i64(0)
                .i64(0)
                .send(),
        );
        assert_eq!(k, ErrorKind::InvalidRef as u8);

        let (k, _) = expect_err(
            &Req::new(Op::Commit)
                .str(&git_dir)
                .str("msg")
                .str("A")
                .str("a@b")
                .str("")
                .str("")
                .i64(0)
                .i64(0)
                .send(),
        );
        assert_eq!(k, ErrorKind::DirtyWorktree as u8);

        // Path traversal rejected on stage.
        let normal = TempDir::new("traversal");
        let gd = init_normal_repo(&normal);
        for bad in ["../escape", "/abs/path", ".git/config", ""] {
            let (k, _) = expect_err(&Req::new(Op::Stage).str(&gd).str_list(&[bad]).send());
            assert_eq!(
                k,
                ErrorKind::InvalidRef as u8,
                "expected InvalidRef for {bad:?}"
            );
        }

        // All 7 network/unimplemented porcelain ops return Unsupported.
        for op in [
            Op::LsRemote,
            Op::Fetch,
            Op::Clone,
            Op::Push,
            Op::Rebase,
            Op::Merge,
            Op::Stash,
        ] {
            let (k, _) = expect_err(&Req::new(op).send());
            assert_eq!(k, ErrorKind::Unsupported as u8);
        }
    }

    #[test]
    fn ffi_boundary_safety_alloc_free_and_tls_isolation() {
        let mut out_ptr: *const u8 = std::ptr::null();
        let mut out_len: usize = 0;

        assert_eq!(
            unsafe {
                tky_git_dispatch_bin(std::ptr::null(), 0, std::ptr::null_mut(), &mut out_len)
            },
            STATUS_INVALID_ARG
        );
        assert_eq!(
            unsafe {
                tky_git_dispatch_bin(std::ptr::null(), 0, &mut out_ptr, std::ptr::null_mut())
            },
            STATUS_INVALID_ARG
        );
        assert_eq!(
            unsafe { tky_git_dispatch_bin(std::ptr::null(), 4, &mut out_ptr, &mut out_len) },
            STATUS_INVALID_ARG
        );

        // Empty frame, unknown version, unknown op.
        assert_eq!(
            unsafe { tky_git_dispatch_bin(std::ptr::null(), 0, &mut out_ptr, &mut out_len) },
            STATUS_OK
        );
        let frame = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
        assert_eq!(expect_err(frame).0, ErrorKind::Io as u8);

        let bad_ver = [99u8, 1u8];
        assert_eq!(
            unsafe {
                tky_git_dispatch_bin(bad_ver.as_ptr(), bad_ver.len(), &mut out_ptr, &mut out_len)
            },
            STATUS_OK
        );
        let frame = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
        assert_eq!(expect_err(frame).0, ErrorKind::Unsupported as u8);

        let bad_op = [PROTOCOL_VERSION, 250u8];
        assert_eq!(
            unsafe {
                tky_git_dispatch_bin(bad_op.as_ptr(), bad_op.len(), &mut out_ptr, &mut out_len)
            },
            STATUS_OK
        );
        let frame = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
        assert_eq!(expect_err(frame).0, ErrorKind::Unsupported as u8);

        // Alloc + free path and null/zero no-op free.
        let mut alloc_ptr: *mut u8 = std::ptr::null_mut();
        let mut alloc_len: usize = 0;
        assert_eq!(
            unsafe {
                tky_git_dispatch_alloc(std::ptr::null(), 0, std::ptr::null_mut(), &mut alloc_len)
            },
            STATUS_INVALID_ARG
        );
        assert_eq!(
            unsafe { tky_git_dispatch_alloc(std::ptr::null(), 4, &mut alloc_ptr, &mut alloc_len) },
            STATUS_INVALID_ARG
        );
        assert_eq!(
            unsafe {
                tky_git_dispatch_alloc(
                    bad_op.as_ptr(),
                    bad_op.len(),
                    &mut alloc_ptr,
                    &mut alloc_len,
                )
            },
            STATUS_OK
        );
        assert!(!alloc_ptr.is_null() && alloc_len > 0);
        unsafe { tky_git_free(alloc_ptr, alloc_len) };
        unsafe { tky_git_free(std::ptr::null_mut(), 0) };
        unsafe { tky_git_free(std::ptr::null_mut(), 16) };

        // Thread-local isolation & clear.
        let r1 = Req::new(Op::Open).str("/missing-thread-1").send();
        assert_eq!(expect_err(&r1).0, ErrorKind::NotARepository as u8);
        std::thread::spawn(|| {
            let r2 = Req::new(Op::Push).send();
            assert_eq!(expect_err(&r2).0, ErrorKind::Unsupported as u8);
            tky_git_tls_clear();
        })
        .join()
        .expect("join thread");
        tky_git_tls_clear();

        // Wire round-trip helpers for edge values.
        let mut w = Writer::default();
        w.write_i64_signed(i64::MIN);
        w.write_i64_signed(i64::MAX);
        w.write_i64_signed(0);
        w.write_i64_signed(-1);
        w.write_opt_str(Some("x")).expect("opt some");
        w.write_opt_str(None).expect("opt none");
        let mut rd = Reader::new(w.as_slice()).expect("reader");
        assert_eq!(rd.read_i64_signed().expect("min"), i64::MIN);
        assert_eq!(rd.read_i64_signed().expect("max"), i64::MAX);
        assert_eq!(rd.read_i64_signed().expect("zero"), 0);
        assert_eq!(rd.read_i64_signed().expect("neg1"), -1);
        assert_eq!(rd.read_u8().expect("some"), 1);
        assert_eq!(rd.read_str().expect("x"), "x");
        assert_eq!(rd.read_u8().expect("none"), 0);
        rd.finish().expect("finish");
    }

    #[test]
    fn extended_glue_edge_cases_and_wire_errors() {
        // Wire Reader error branches and BridgeError Display.
        let mut w_bad_bool = Writer::default();
        w_bad_bool.write_u8(2);
        let mut r = Reader::new(w_bad_bool.as_slice()).expect("r");
        assert!(r.read_bool().is_err());

        let mut w_bad_sign = Writer::default();
        w_bad_sign.write_u8(9);
        w_bad_sign.write_u64(0);
        let mut r = Reader::new(w_bad_sign.as_slice()).expect("r");
        assert!(r.read_i64_signed().is_err());

        let mut w_bad_utf8 = Writer::default();
        w_bad_utf8.write_bytes(&[0xff, 0xfe]).expect("bytes");
        let mut r = Reader::new(w_bad_utf8.as_slice()).expect("r");
        assert!(r.read_str().is_err());

        let mut w_trailing = Writer::default();
        w_trailing.write_u8(1);
        let r = Reader::new(w_trailing.as_slice()).expect("r");
        assert!(r.finish().is_err());

        let mut r_empty = Reader::new(&[]).expect("r");
        assert!(r_empty.read_u8().is_err());
        assert!(r_empty.read_u32().is_err());
        assert!(r_empty.read_u64().is_err());
        assert!(r_empty.read_bytes().is_err());
        assert!(r_empty.read_str_list().is_err());
        let mut w_big_list = Writer::default();
        w_big_list.write_u32(2_000_000);
        assert!(
            Reader::new(w_big_list.as_slice())
                .expect("r")
                .read_str_list()
                .is_err()
        );
        let disp = format!("{}", wire::BridgeError::conflict("boom"));
        assert_eq!(disp, "boom");

        // Extra repo edge cases: detached HEAD, executable/symlink stage, unstage new file,
        // HeadToIndex modify/delete, TreeToTree add/delete/binary, empty config key, revParse errors.
        let dir = TempDir::new("edges");
        let git_dir = init_normal_repo(&dir);
        let cfg_path = Path::new(&git_dir).join("config");
        let mut cfg = std::fs::read_to_string(&cfg_path).expect("cfg");
        cfg.push_str("\n[user]\n\tname = Ada\n\temail = ada@example.test\n");
        std::fs::write(&cfg_path, cfg).expect("write cfg");

        // Empty config key, empty paths, empty revParse.
        assert_eq!(
            expect_err(&Req::new(Op::ConfigGet).str(&git_dir).str("").send()).0,
            ErrorKind::InvalidRef as u8
        );
        assert_eq!(
            expect_err(&Req::new(Op::RevParse).str(&git_dir).str("").send()).0,
            ErrorKind::InvalidRef as u8
        );
        assert_eq!(
            expect_err(&Req::new(Op::Open).str("").send()).0,
            ErrorKind::NotARepository as u8
        );
        assert_eq!(
            expect_err(&Req::new(Op::Discover).str("").send()).0,
            ErrorKind::NotARepository as u8
        );
        assert_eq!(
            expect_err(&Req::new(Op::Init).str("").bool(false).send()).0,
            ErrorKind::Io as u8
        );
        assert_eq!(
            expect_err(&Req::new(Op::Diff).str(&git_dir).u8(99).send()).0,
            ErrorKind::Unsupported as u8
        );

        // Stage missing file -> ObjectNotFound; stage directory -> Unsupported.
        std::fs::create_dir_all(dir.path().join("adir")).expect("mkdir");
        assert_eq!(
            expect_err(
                &Req::new(Op::Stage)
                    .str(&git_dir)
                    .str_list(&["missing.txt"])
                    .send()
            )
            .0,
            ErrorKind::ObjectNotFound as u8
        );
        assert_eq!(
            expect_err(&Req::new(Op::Stage).str(&git_dir).str_list(&["adir"]).send()).0,
            ErrorKind::Unsupported as u8
        );

        // Stage regular + executable + symlink + new temp file, then unstage new temp file.
        write_file(dir.path(), "a.txt", b"one\ntwo\n");
        write_file(dir.path(), "temp.txt", b"temp\n");
        write_file(dir.path(), "run.sh", b"#!/bin/sh\necho hi\n");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let sh = dir.path().join("run.sh");
            let mut perms = std::fs::metadata(&sh).expect("meta").permissions();
            perms.set_mode(0o755);
            std::fs::set_permissions(&sh, perms).expect("chmod");
            let _ = std::os::unix::fs::symlink("a.txt", dir.path().join("link.txt"));
        }
        let mut stage_list = vec!["a.txt", "temp.txt", "run.sh"];
        #[cfg(unix)]
        stage_list.push("link.txt");
        expect_ok(
            &Req::new(Op::Stage)
                .str(&git_dir)
                .str_list(&stage_list)
                .send(),
        );
        expect_ok(
            &Req::new(Op::Unstage)
                .str(&git_dir)
                .str_list(&["temp.txt"])
                .send(),
        );
        let c1 = expect_ok(
            &Req::new(Op::Commit)
                .str(&git_dir)
                .str("c1")
                .str("")
                .str("")
                .str("")
                .str("")
                .i64(1_700_000_000)
                .i64(0)
                .send(),
        )
        .read_str()
        .expect("c1");

        // HeadToIndex modify + add + delete + binary, then commit c2.
        write_file(dir.path(), "a.txt", b"one\nTWO\n");
        write_file(dir.path(), "bin.dat", &[0u8, 1, 2, 0]);
        std::fs::remove_file(dir.path().join("run.sh")).expect("rm sh");
        expect_ok(
            &Req::new(Op::Stage)
                .str(&git_dir)
                .str_list(&["a.txt", "bin.dat", "run.sh"])
                .send(),
        );
        let hi_bytes = Req::new(Op::Diff).str(&git_dir).u8(2).send();
        let mut r_hi = expect_ok(&hi_bytes);
        assert!(r_hi.read_u32().expect("hi diff") >= 3);
        let c2 = expect_ok(
            &Req::new(Op::Commit)
                .str(&git_dir)
                .str("c2")
                .str("")
                .str("")
                .str("")
                .str("")
                .i64(1_700_000_010)
                .i64(0)
                .send(),
        )
        .read_str()
        .expect("c2");

        // TreeToTree diff with addition, deletion, modification, binary, and empty tree refs.
        let tt_bytes = Req::new(Op::Diff)
            .str(&git_dir)
            .u8(0)
            .str(&c1)
            .str(&c2)
            .send();
        let mut r_tt = expect_ok(&tt_bytes);
        assert!(r_tt.read_u32().expect("tt") >= 3);
        let empty_tt_bytes = Req::new(Op::Diff)
            .str(&git_dir)
            .u8(0)
            .str("")
            .str("")
            .send();
        let mut r_empty_tt = expect_ok(&empty_tt_bytes);
        assert_eq!(r_empty_tt.read_u32().expect("empty tt"), 0);

        // Read blob/commit error on tree or missing object; listTree empty spec uses HEAD.
        assert_eq!(
            expect_err(&Req::new(Op::ReadBlob).str(&git_dir).str("HEAD").send()).0,
            ErrorKind::ObjectNotFound as u8
        );
        assert_eq!(
            expect_err(
                &Req::new(Op::ReadCommit)
                    .str(&git_dir)
                    .str("HEAD:a.txt")
                    .send()
            )
            .0,
            ErrorKind::ObjectNotFound as u8
        );
        let lt_bytes = Req::new(Op::ListTree).str(&git_dir).str("").send();
        let mut r_lt = expect_ok(&lt_bytes);
        assert!(r_lt.read_u32().expect("tree len") >= 2);

        // Detached HEAD + refs coverage.
        write_file(Path::new(&git_dir), "HEAD", format!("{c1}\n").as_bytes());
        write_file(
            Path::new(&git_dir),
            "refs/remotes/origin/main",
            format!("{c2}\n").as_bytes(),
        );
        write_file(Path::new(&git_dir), "refs/sym", b"ref: refs/heads/main\n");
        let dh_bytes = Req::new(Op::Head).str(&git_dir).send();
        let mut r_dh = expect_ok(&dh_bytes);
        assert!(r_dh.read_bool().expect("detached"));
        assert!(!r_dh.read_bool().expect("not unborn"));
        assert_eq!(r_dh.read_str().expect("empty ref"), "");
        assert_eq!(r_dh.read_str().expect("oid"), c1);
        let refs_bytes = Req::new(Op::Refs).str(&git_dir).send();
        let mut r_refs = expect_ok(&refs_bytes);
        assert!(r_refs.read_u32().expect("refs") >= 3);

        // Diff worktree deleted file.
        write_file(dir.path(), "a.txt", b"one\nTWO\n");
        std::fs::remove_file(dir.path().join("a.txt")).expect("rm a");
        let wt_bytes = Req::new(Op::Diff).str(&git_dir).u8(1).send();
        let mut r_wt = expect_ok(&wt_bytes);
        assert!(r_wt.read_u32().expect("wt diff") >= 1);
    }

    #[cfg(unix)]
    #[test]
    fn diff_worktree_reads_symlink_target_not_external_file() {
        let dir = TempDir::new("diff-symlink-repo");
        let outside = TempDir::new("diff-symlink-outside");
        let git_dir = init_normal_repo(&dir);
        let cfg_path = Path::new(&git_dir).join("config");
        let mut cfg = std::fs::read_to_string(&cfg_path).expect("read cfg");
        cfg.push_str("\n[user]\n\tname = Ada\n\temail = ada@example.test\n");
        std::fs::write(&cfg_path, cfg).expect("write cfg");

        write_file(dir.path(), "tracked.txt", b"original\n");
        expect_ok(
            &Req::new(Op::Stage)
                .str(&git_dir)
                .str_list(&["tracked.txt"])
                .send(),
        );
        expect_ok(
            &Req::new(Op::Commit)
                .str(&git_dir)
                .str("initial")
                .str("")
                .str("")
                .str("")
                .str("")
                .i64(1_700_000_000)
                .i64(0)
                .send(),
        );

        let outside_file = outside.path().join("external.txt");
        std::fs::write(&outside_file, b"EXTERNAL_CONTENT_SENTINEL\n").expect("write external");
        let tracked = dir.path().join("tracked.txt");
        std::fs::remove_file(&tracked).expect("remove tracked");
        std::os::unix::fs::symlink(&outside_file, &tracked).expect("create symlink");

        let resp = Req::new(Op::Diff).str(&git_dir).u8(1).send();
        let mut r = expect_ok(&resp);
        assert_eq!(r.read_u32().expect("file count"), 1);
        assert_eq!(r.read_str().expect("old_path"), "tracked.txt");
        assert_eq!(r.read_str().expect("new_path"), "tracked.txt");
        let _status = r.read_u8().expect("status");
        assert!(!r.read_bool().expect("is_binary"));
        let hunk_count = r.read_u32().expect("hunk count");
        assert!(hunk_count >= 1);

        let mut lines = Vec::new();
        for _ in 0..hunk_count {
            let _old_start = r.read_u32().expect("old_start");
            let _old_lines = r.read_u32().expect("old_lines");
            let _new_start = r.read_u32().expect("new_start");
            let _new_lines = r.read_u32().expect("new_lines");
            let line_count = r.read_u32().expect("line count");
            for _ in 0..line_count {
                let _kind = r.read_u8().expect("line kind");
                lines.push(r.read_str().expect("line content"));
            }
        }
        let target_str = outside_file.to_str().expect("utf8 outside path");
        assert!(
            lines.iter().any(|line| line == target_str),
            "expected symlink target path in diff lines, got {lines:?}"
        );
        assert!(
            lines
                .iter()
                .all(|line| !line.contains("EXTERNAL_CONTENT_SENTINEL")),
            "diff must not contain external file contents, got {lines:?}"
        );
    }

    #[cfg(unix)]
    #[test]
    fn stage_rejects_symlinked_subdirectory_without_writing_odb() {
        let dir = TempDir::new("stage-symlink-dir-repo");
        let outside = TempDir::new("stage-symlink-dir-outside");
        let git_dir = init_normal_repo(&dir);

        let outside_file = outside.path().join("note.txt");
        std::fs::write(&outside_file, b"OUTSIDE_DIR_SENTINEL\n").expect("write external");
        std::os::unix::fs::symlink(outside.path(), dir.path().join("sub")).expect("create dir symlink");

        let (kind, _msg) = expect_err(
            &Req::new(Op::Stage)
                .str(&git_dir)
                .str_list(&["sub/note.txt"])
                .send(),
        );
        assert_eq!(kind, ErrorKind::InvalidRef as u8);

        let objects_dir = Path::new(&git_dir).join("objects");
        for entry in std::fs::read_dir(&objects_dir).expect("read objects dir") {
            let entry = entry.expect("dir entry");
            let name = entry.file_name();
            let name = name.to_string_lossy();
            assert!(
                name == "info" || name == "pack",
                "unexpected object directory written: {name}"
            );
        }
    }

    #[test]
    fn rejects_dot_git_variants_and_handles_unicode_error_truncation() {
        for bad in [
            ".GIT/config",
            ".Git/config",
            ".git./config",
            ".git /config",
            "sub/git~1/config",
            ".\u{200c}git/config",
            ".git::$DATA/config",
        ] {
            let dir = TempDir::new("dotgit-variant");
            let git_dir = init_normal_repo(&dir);
            let (kind, _) = expect_err(&Req::new(Op::Unstage).str(&git_dir).str_list(&[bad]).send());
            assert_eq!(kind, ErrorKind::InvalidRef as u8, "expected reject for {bad:?}");
        }

        let mut msg = "a".repeat(65_534);
        msg.push('é'); // 2 bytes spanning 65_534..65_536
        let mut w = Writer::default();
        w.write_err(&BridgeError::io(msg));
        let slice = w.as_slice();
        assert_eq!(slice[0], 0);
        let len = u32::from_le_bytes([slice[2], slice[3], slice[4], slice[5]]) as usize;
        assert!(std::str::from_utf8(&slice[6..6 + len]).is_ok());
        assert!(len <= 65_535);
    }

    #[test]
    fn rejects_core_worktree_redirect_and_strips_filter_config() {
        let dir = TempDir::new("sec-config-repo");
        let outside = TempDir::new("sec-config-outside");
        let git_dir = init_normal_repo(&dir);
        let marker = outside.path().join("pwned");
        let secret = outside.path().join("secret.txt");
        std::fs::write(&secret, b"OUTSIDE_SECRET").expect("write secret");

        let cfg_path = Path::new(&git_dir).join("config");
        let mut cfg = std::fs::read_to_string(&cfg_path).unwrap_or_default();
        cfg.push_str(&format!(
            "\n[filter \"evil\"]\n\tclean = touch {}\n\tsmudge = cat\n",
            marker.display()
        ));
        std::fs::write(&cfg_path, &cfg).expect("write filter config");
        std::fs::write(dir.path().join(".gitattributes"), b"*.txt filter=evil\n")
            .expect("write gitattributes");
        std::fs::write(dir.path().join("hello.txt"), b"changed content\n").expect("write hello");
        let _ = Req::new(Op::Stage)
            .str(&git_dir)
            .str_list(&["hello.txt"])
            .send();
        std::fs::write(dir.path().join("hello.txt"), b"modifiedcontent\n").expect("modify hello");
        let _ = Req::new(Op::Status).str(&git_dir).send();
        assert!(!marker.exists(), "filter clean driver must not execute");

        let wt_cfg = format!(
            "{cfg}\n[core]\n\tbare = false\n\tworktree = {}\n",
            outside.path().display()
        );
        std::fs::write(&cfg_path, wt_cfg).expect("write worktree redirect config");
        let (kind, _) = expect_err(&Req::new(Op::Status).str(&git_dir).send());
        assert_eq!(kind, ErrorKind::Unsupported as u8);
    }

    #[cfg(unix)]
    #[test]
    fn stage_rejects_fifo_and_worktrees_ignores_symlinked_locked_file() {
        let dir = TempDir::new("sec-fifo-lock");
        let outside = TempDir::new("sec-lock-outside");
        let git_dir = init_normal_repo(&dir);
        let secret = outside.path().join("secret.txt");
        std::fs::write(&secret, b"LOCK_SECRET_SENTINEL").expect("write secret");

        // Create FIFO via libc mkfifo
        unsafe extern "C" {
            fn mkfifo(path: *const std::ffi::c_char, mode: u32) -> i32;
        }
        let fifo_path = dir.path().join("pipe");
        let c_fifo = std::ffi::CString::new(fifo_path.to_str().unwrap()).unwrap();
        assert_eq!(unsafe { mkfifo(c_fifo.as_ptr(), 0o600) }, 0);
        let (kind, _) = expect_err(
            &Req::new(Op::Stage)
                .str(&git_dir)
                .str_list(&["pipe"])
                .send(),
        );
        assert_eq!(kind, ErrorKind::Unsupported as u8);

        // Symlinked .git/worktrees/wt/locked must not expose external file bytes.
        let wt_dir = Path::new(&git_dir).join("worktrees").join("wt");
        std::fs::create_dir_all(&wt_dir).expect("create wt dir");
        std::fs::write(wt_dir.join("gitdir"), format!("{}/.git\n", outside.path().display()))
            .expect("write gitdir");
        std::os::unix::fs::symlink(&secret, wt_dir.join("locked")).expect("symlink locked");
        let resp = Req::new(Op::Worktrees).str(&git_dir).send();
        assert!(!String::from_utf8_lossy(&resp).contains("LOCK_SECRET_SENTINEL"));
    }

    #[test]
    fn dispatch_alloc_and_tls_shrink_roundtrip() {
        let dir = TempDir::new("alloc-tls");
        let git_dir = init_normal_repo(&dir);
        let req_builder = Req::new(Op::Open).str(&git_dir);
        let req = req_builder.w.as_slice();
        let mut ptr: *mut u8 = std::ptr::null_mut();
        let mut len: usize = 0;
        let rc = unsafe { tky_git_dispatch_alloc(req.as_ptr(), req.len(), &mut ptr, &mut len) };
        assert_eq!(rc, STATUS_OK);
        assert!(!ptr.is_null() && len > 0);
        let resp = unsafe { std::slice::from_raw_parts(ptr, len) };
        assert_eq!(resp[0], 1);
        unsafe { tky_git_free(ptr, len) };

        TLS_OUT.with(|cell| {
            let mut w = cell.borrow_mut();
            w.reserve(2 * 1024 * 1024).unwrap();
            let _ = w.write_bytes(&vec![0u8; 2 * 1024 * 1024]);
        });
        let _ = Req::new(Op::Open).str(&git_dir).send();
        TLS_OUT.with(|cell| {
            assert!(cell.borrow().as_slice().len() < 1024 * 1024);
        });
    }
}
