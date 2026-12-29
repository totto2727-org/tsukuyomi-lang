mod diff;
use diff::op_diff;

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::ffi::OsStr;
#[cfg(not(unix))]
use std::io::Read;
use std::path::{Component, Path, PathBuf};

use bstr::{BStr, BString, ByteSlice};
use gix::Repository;
use gix::actor as gix_actor;
use gix::date as gix_date;
use gix::dir as gix_dir;
use gix::objs as gix_object;
use gix::status::index_worktree::Item as IwItem;
use gix::status::plumbing as gix_status;
use gix::status::tree_index::TrackRenames;
use gix::worktree as gix_worktree;
use gix_diff::index::Change as IndexChange;
use gix_index::entry::{Flags, Mode as IndexMode, Stage, Stat as IndexStat};

use crate::wire::{BridgeError, ErrorKind, Op, Reader, Writer};

const STATUS_UNTRACKED: u8 = 0;
const STATUS_IGNORED: u8 = 1;
const STATUS_ADDED: u8 = 2;
const STATUS_MODIFIED: u8 = 3;
const STATUS_DELETED: u8 = 4;
const STATUS_RENAMED: u8 = 5;
const STATUS_TYPE_CHANGED: u8 = 6;
const STATUS_CONFLICTED: u8 = 7;
const STATUS_UNCHANGED: u8 = 8;

const DIFF_ADDED: u8 = 0;
pub(crate) const DIFF_MODIFIED: u8 = 1;
const DIFF_DELETED: u8 = 2;
const DIFF_RENAMED: u8 = 3;
const DIFF_TYPE_CHANGED: u8 = 4;

const LINE_CONTEXT: u8 = 0;
const LINE_ADDED: u8 = 1;
const LINE_REMOVED: u8 = 2;

const REF_LOCAL_BRANCH: u8 = 0;
const REF_REMOTE_BRANCH: u8 = 1;
const REF_TAG: u8 = 2;
const REF_SYMBOLIC: u8 = 3;
const REF_OTHER: u8 = 4;

const ENTRY_BLOB: u8 = 0;
const ENTRY_EXECUTABLE: u8 = 1;
const ENTRY_SYMLINK: u8 = 2;
const ENTRY_TREE: u8 = 3;
const ENTRY_SUBMODULE: u8 = 4;

const MAX_OBJECT_BYTES: u64 = 16 * 1024 * 1024;
const MAX_WORKTREE_FILE_BYTES: u64 = 16 * 1024 * 1024;
const MAX_DIFF_FILES: usize = 4_096;
const MAX_DIFF_TOTAL_BYTES: usize = 32 * 1024 * 1024;
const MAX_LOG_ENTRIES: usize = 10_000;
const MAX_REFS: usize = 100_000;
const MAX_STATUS_ENTRIES: usize = 100_000;
const MAX_TREE_ENTRIES: usize = 100_000;
const MAX_WORKTREES: usize = 4_096;
const MAX_STAGE_TOTAL_BYTES: u64 = 64 * 1024 * 1024;
const MAX_LOCK_REASON_BYTES: u64 = 4_096;
const MAX_SYMLINK_TARGET_BYTES: usize = 65_536;

enum WorktreeEntry {
    NotFound,
    Directory,
    Symlink(Vec<u8>),
    RegularFile {
        bytes: Vec<u8>,
        meta: std::fs::Metadata,
        stat: IndexStat,
    },
}

#[cfg(unix)]
mod unix_fs {
    use std::ffi::{CString, OsStr};
    use std::fs::File;
    use std::io::Read;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::os::unix::ffi::OsStrExt;
    use std::path::{Component, Path};

    use super::{IndexStat, MAX_SYMLINK_TARGET_BYTES, WorktreeEntry};
    use crate::wire::BridgeError;

    const O_RDONLY: i32 = 0;

    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "tvos",
        target_os = "watchos"
    ))]
    const O_NONBLOCK: i32 = 0x4;
    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "tvos",
        target_os = "watchos"
    ))]
    const O_NOFOLLOW: i32 = 0x100;
    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "tvos",
        target_os = "watchos"
    ))]
    const O_DIRECTORY: i32 = 0x0010_0000;
    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "tvos",
        target_os = "watchos"
    ))]
    const O_CLOEXEC: i32 = 0x0100_0000;
    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "tvos",
        target_os = "watchos"
    ))]
    const ELOOP: i32 = 62;
    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "tvos",
        target_os = "watchos"
    ))]
    const ENOENT: i32 = 2;

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    const O_NONBLOCK: i32 = 2048;
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    const O_NOFOLLOW: i32 = 0x20000;
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    const O_DIRECTORY: i32 = 0x10000;
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    const O_CLOEXEC: i32 = 0x80000;
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    const ELOOP: i32 = 40;
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    const ENOENT: i32 = 2;

    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    const O_NONBLOCK: i32 = 2048;
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    const O_NOFOLLOW: i32 = 0x8000;
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    const O_DIRECTORY: i32 = 0x4000;
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    const O_CLOEXEC: i32 = 0x80000;
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    const ELOOP: i32 = 40;
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    const ENOENT: i32 = 2;

    unsafe extern "C" {
        fn open(path: *const std::ffi::c_char, oflag: i32, ...) -> i32;
        fn openat(dirfd: i32, path: *const std::ffi::c_char, oflag: i32, ...) -> i32;
        fn readlinkat(
            dirfd: i32,
            pathname: *const std::ffi::c_char,
            buf: *mut u8,
            bufsiz: usize,
        ) -> isize;
    }

    fn cstring_os(name: &OsStr) -> Result<CString, BridgeError> {
        CString::new(name.as_bytes())
            .map_err(|_| BridgeError::invalid_ref("path component contains NUL byte"))
    }

    fn open_dir_root(path: &Path) -> Result<OwnedFd, std::io::Error> {
        let c_path = CString::new(path.as_os_str().as_bytes())
            .map_err(|_| std::io::Error::from_raw_os_error(22))?;
        let fd = unsafe { open(c_path.as_ptr(), O_RDONLY | O_DIRECTORY | O_CLOEXEC) };
        if fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(unsafe { OwnedFd::from_raw_fd(fd) })
    }

    fn open_dir_child(parent: &OwnedFd, seg: &OsStr) -> Result<OwnedFd, std::io::Error> {
        let c_seg =
            CString::new(seg.as_bytes()).map_err(|_| std::io::Error::from_raw_os_error(22))?;
        let fd = unsafe {
            openat(
                parent.as_raw_fd(),
                c_seg.as_ptr(),
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC,
            )
        };
        if fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(unsafe { OwnedFd::from_raw_fd(fd) })
    }

    pub(super) fn read_worktree_entry(
        workdir: &Path,
        rel: &str,
        max_bytes: u64,
    ) -> Result<WorktreeEntry, BridgeError> {
        let mut dir_fd = open_dir_root(workdir)
            .map_err(|e| BridgeError::io(format!("failed to open worktree root: {e}")))?;
        let mut comps = Path::new(rel).components().peekable();
        let mut leaf: Option<&OsStr> = None;
        while let Some(comp) = comps.next() {
            let Component::Normal(seg) = comp else {
                return Err(BridgeError::invalid_ref(format!(
                    "invalid path component in '{rel}'"
                )));
            };
            if comps.peek().is_none() {
                leaf = Some(seg);
                break;
            }
            match open_dir_child(&dir_fd, seg) {
                Ok(next) => dir_fd = next,
                Err(e) if e.raw_os_error() == Some(ENOENT) => return Ok(WorktreeEntry::NotFound),
                Err(e) if e.raw_os_error() == Some(ELOOP) => {
                    return Err(BridgeError::invalid_ref(format!(
                        "refusing to traverse symlinked directory in '{rel}'"
                    )));
                }
                Err(e) => {
                    return Err(BridgeError::invalid_ref(format!(
                        "intermediate path component is not a directory in '{rel}': {e}"
                    )));
                }
            }
        }
        let leaf_os = leaf.ok_or_else(|| {
            BridgeError::invalid_ref(format!("path must refer to a file: '{rel}'"))
        })?;
        let c_leaf = cstring_os(leaf_os)?;
        let raw_fd = unsafe {
            openat(
                dir_fd.as_raw_fd(),
                c_leaf.as_ptr(),
                O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC,
            )
        };
        if raw_fd < 0 {
            let err = std::io::Error::last_os_error();
            if err.raw_os_error() == Some(ENOENT) {
                return Ok(WorktreeEntry::NotFound);
            }
            if err.raw_os_error() == Some(ELOOP) {
                let mut buf = vec![0u8; MAX_SYMLINK_TARGET_BYTES];
                let n = unsafe {
                    readlinkat(
                        dir_fd.as_raw_fd(),
                        c_leaf.as_ptr(),
                        buf.as_mut_ptr(),
                        buf.len(),
                    )
                };
                if n < 0 {
                    return Err(BridgeError::io(format!(
                        "failed to read symlink '{rel}': {}",
                        std::io::Error::last_os_error()
                    )));
                }
                buf.truncate(n as usize);
                return Ok(WorktreeEntry::Symlink(buf));
            }
            return Err(BridgeError::io(format!("failed to open '{rel}': {err}")));
        }
        let file = File::from(unsafe { OwnedFd::from_raw_fd(raw_fd) });
        let meta = file
            .metadata()
            .map_err(|e| BridgeError::io(format!("failed to stat '{rel}': {e}")))?;
        if meta.is_dir() {
            return Ok(WorktreeEntry::Directory);
        }
        if !meta.file_type().is_file() {
            return Err(BridgeError::unsupported(format!(
                "refusing to read non-regular special file: {rel}"
            )));
        }
        if meta.len() > max_bytes {
            return Err(BridgeError::io(format!(
                "file '{rel}' exceeds maximum size ({max_bytes} bytes)"
            )));
        }
        let stat = gix_index::fs::Metadata::from_file(&file)
            .ok()
            .and_then(|m| IndexStat::from_fs(&m).ok())
            .unwrap_or_default();
        let mut bytes = Vec::new();
        file.take(max_bytes.saturating_add(1))
            .read_to_end(&mut bytes)
            .map_err(|e| BridgeError::io(format!("failed to read '{rel}': {e}")))?;
        if bytes.len() as u64 > max_bytes {
            return Err(BridgeError::io(format!(
                "file '{rel}' exceeds maximum size ({max_bytes} bytes)"
            )));
        }
        Ok(WorktreeEntry::RegularFile { bytes, meta, stat })
    }

    pub(super) fn read_worktree_lock_reason(
        main_git_dir: &Path,
        wt_git_dir: &Path,
        max_bytes: u64,
    ) -> String {
        let Ok(canon_main) = std::fs::canonicalize(main_git_dir) else {
            return String::new();
        };
        let Ok(canon_wt) = std::fs::canonicalize(wt_git_dir) else {
            return String::new();
        };
        let expected_parent = canon_main.join("worktrees");
        if canon_wt.parent() != Some(expected_parent.as_path()) {
            return String::new();
        }
        let Some(wt_name) = canon_wt.file_name() else {
            return String::new();
        };
        let Ok(main_fd) = open_dir_root(&canon_main) else {
            return String::new();
        };
        let Ok(wts_fd) = open_dir_child(&main_fd, OsStr::new("worktrees")) else {
            return String::new();
        };
        let Ok(wt_fd) = open_dir_child(&wts_fd, wt_name) else {
            return String::new();
        };
        let Ok(c_locked) = CString::new("locked") else {
            return String::new();
        };
        let raw_fd = unsafe {
            openat(
                wt_fd.as_raw_fd(),
                c_locked.as_ptr(),
                O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC,
            )
        };
        if raw_fd < 0 {
            return String::new();
        }
        let file = File::from(unsafe { OwnedFd::from_raw_fd(raw_fd) });
        let Ok(meta) = file.metadata() else {
            return String::new();
        };
        if !meta.file_type().is_file() {
            return String::new();
        }
        let mut buf = Vec::new();
        if file.take(max_bytes).read_to_end(&mut buf).is_err() {
            return String::new();
        }
        String::from_utf8_lossy(&buf).trim().to_owned()
    }
}

#[cfg(not(unix))]
fn read_worktree_entry(
    workdir: &Path,
    rel: &str,
    max_bytes: u64,
) -> Result<WorktreeEntry, BridgeError> {
    let full = validate_worktree_intermediate_dirs(workdir, rel)?;
    match std::fs::symlink_metadata(&full) {
        Ok(meta) if meta.is_dir() => Ok(WorktreeEntry::Directory),
        Ok(meta) if meta.file_type().is_symlink() => {
            let target = read_symlink_target_bytes(&full)
                .map_err(|e| BridgeError::io(format!("failed to read symlink '{rel}': {e}")))?;
            Ok(WorktreeEntry::Symlink(target))
        }
        Ok(meta) if meta.file_type().is_file() => {
            if meta.len() > max_bytes {
                return Err(BridgeError::io(format!(
                    "file '{rel}' exceeds maximum size ({max_bytes} bytes)"
                )));
            }
            let file = std::fs::File::open(&full)
                .map_err(|e| BridgeError::io(format!("failed to read '{rel}': {e}")))?;
            let stat = gix_index::fs::Metadata::from_file(&file)
                .ok()
                .and_then(|m| IndexStat::from_fs(&m).ok())
                .unwrap_or_default();
            let mut bytes = Vec::new();
            file.take(max_bytes.saturating_add(1))
                .read_to_end(&mut bytes)
                .map_err(|e| BridgeError::io(format!("failed to read '{rel}': {e}")))?;
            if bytes.len() as u64 > max_bytes {
                return Err(BridgeError::io(format!(
                    "file '{rel}' exceeds maximum size ({max_bytes} bytes)"
                )));
            }
            Ok(WorktreeEntry::RegularFile { bytes, meta, stat })
        }
        Ok(_) => Err(BridgeError::unsupported(format!(
            "refusing to read non-regular special file: {rel}"
        ))),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(WorktreeEntry::NotFound),
        Err(e) => Err(BridgeError::io(format!("failed to stat '{rel}': {e}"))),
    }
}

#[cfg(unix)]
use unix_fs::{read_worktree_entry, read_worktree_lock_reason};

#[cfg(not(unix))]
fn read_worktree_lock_reason(main_git_dir: &Path, wt_git_dir: &Path, max_bytes: u64) -> String {
    let Ok(canon_main) = std::fs::canonicalize(main_git_dir) else {
        return String::new();
    };
    let Ok(canon_wt) = std::fs::canonicalize(wt_git_dir) else {
        return String::new();
    };
    if canon_wt.parent() != Some(canon_main.join("worktrees").as_path()) {
        return String::new();
    }
    let locked = canon_wt.join("locked");
    let Ok(meta) = std::fs::symlink_metadata(&locked) else {
        return String::new();
    };
    if !meta.file_type().is_file() {
        return String::new();
    }
    let Ok(file) = std::fs::File::open(&locked) else {
        return String::new();
    };
    let mut buf = Vec::new();
    if file.take(max_bytes).read_to_end(&mut buf).is_err() {
        return String::new();
    }
    String::from_utf8_lossy(&buf).into_owned()
}

pub fn dispatch(r: &mut Reader<'_>, w: &mut Writer) -> Result<(), BridgeError> {
    let version = r.read_u8()?;
    if version != crate::wire::PROTOCOL_VERSION {
        return Err(BridgeError::unsupported(format!(
            "unsupported git bridge protocol version: {version}"
        )));
    }
    let op = Op::try_from(r.read_u8()?)?;
    match op {
        Op::Init => {
            let path = r.read_str()?;
            let is_bare = r.read_bool()?;
            r.finish()?;
            let info = op_init(&path, is_bare)?;
            w.write_u8(1);
            write_repo(w, &info)
        }
        Op::Discover => {
            let path = r.read_str()?;
            r.finish()?;
            let info = op_discover(&path)?;
            w.write_u8(1);
            write_repo(w, &info)
        }
        Op::Open => {
            let path = r.read_str()?;
            r.finish()?;
            let info = op_open(&path)?;
            w.write_u8(1);
            write_repo(w, &info)
        }
        Op::Head => {
            let git_dir = r.read_str()?;
            r.finish()?;
            let info = op_head(&git_dir)?;
            w.write_u8(1);
            w.write_bool(info.is_detached);
            w.write_bool(info.is_unborn);
            w.write_str(&info.ref_name)?;
            w.write_str(&info.oid)
        }
        Op::RevParse => {
            let git_dir = r.read_str()?;
            let spec = r.read_str()?;
            r.finish()?;
            let oid = op_rev_parse(&git_dir, &spec)?;
            w.write_u8(1);
            w.write_str(&oid)
        }
        Op::Refs => {
            let git_dir = r.read_str()?;
            r.finish()?;
            let refs = op_refs(&git_dir)?;
            w.write_u8(1);
            w.write_len(refs.len())?;
            for entry in &refs {
                w.write_str(&entry.name)?;
                w.write_str(&entry.short_name)?;
                w.write_u8(entry.kind);
                w.write_str(&entry.oid)?;
                w.write_str(&entry.target)?;
                w.write_bool(entry.is_head);
            }
            Ok(())
        }
        Op::Status => {
            let git_dir = r.read_str()?;
            r.finish()?;
            let entries = op_status(&git_dir)?;
            w.write_u8(1);
            w.write_len(entries.len())?;
            for entry in &entries {
                w.write_str(&entry.path)?;
                w.write_str(&entry.old_path)?;
                w.write_u8(entry.index_state);
                w.write_u8(entry.worktree_state);
            }
            Ok(())
        }
        Op::Diff => {
            let git_dir = r.read_str()?;
            let scope_tag = r.read_u8()?;
            let (old_ref, new_ref) = if scope_tag == 0 {
                (r.read_str()?, r.read_str()?)
            } else {
                (String::new(), String::new())
            };
            r.finish()?;
            let files = op_diff(&git_dir, scope_tag, &old_ref, &new_ref)?;
            w.write_u8(1);
            w.write_len(files.len())?;
            for file in &files {
                w.write_str(&file.old_path)?;
                w.write_str(&file.new_path)?;
                w.write_u8(file.status);
                w.write_bool(file.is_binary);
                w.write_len(file.hunks.len())?;
                for hunk in &file.hunks {
                    w.write_u32(hunk.old_start);
                    w.write_u32(hunk.old_lines);
                    w.write_u32(hunk.new_start);
                    w.write_u32(hunk.new_lines);
                    w.write_len(hunk.lines.len())?;
                    for line in &hunk.lines {
                        w.write_u8(line.kind);
                        w.write_str(&line.content)?;
                    }
                }
            }
            Ok(())
        }
        Op::Log => {
            let git_dir = r.read_str()?;
            let start_ref = r.read_str()?;
            let max_count = r.read_u32()?;
            let first_parent_only = r.read_bool()?;
            r.finish()?;
            let commits = op_log(&git_dir, &start_ref, max_count, first_parent_only)?;
            w.write_u8(1);
            w.write_len(commits.len())?;
            for c in &commits {
                write_commit(w, c)?;
            }
            Ok(())
        }
        Op::ReadBlob => {
            let git_dir = r.read_str()?;
            let spec = r.read_str()?;
            r.finish()?;
            let data = op_read_blob(&git_dir, &spec)?;
            w.write_u8(1);
            w.write_bytes(&data)
        }
        Op::ListTree => {
            let git_dir = r.read_str()?;
            let spec = r.read_str()?;
            r.finish()?;
            let entries = op_list_tree(&git_dir, &spec)?;
            w.write_u8(1);
            w.write_len(entries.len())?;
            for e in &entries {
                w.write_str(&e.name)?;
                w.write_str(&e.path)?;
                w.write_str(&e.oid)?;
                w.write_u32(e.mode);
                w.write_u8(e.kind);
            }
            Ok(())
        }
        Op::ReadCommit => {
            let git_dir = r.read_str()?;
            let spec = r.read_str()?;
            r.finish()?;
            let commit = op_read_commit(&git_dir, &spec)?;
            w.write_u8(1);
            write_commit(w, &commit)
        }
        Op::Stage => {
            let git_dir = r.read_str()?;
            let paths = r.read_str_list()?;
            r.finish()?;
            op_stage(&git_dir, &paths)?;
            w.write_u8(1);
            Ok(())
        }
        Op::Unstage => {
            let git_dir = r.read_str()?;
            let paths = r.read_str_list()?;
            r.finish()?;
            op_unstage(&git_dir, &paths)?;
            w.write_u8(1);
            Ok(())
        }
        Op::Commit => {
            let git_dir = r.read_str()?;
            let message = r.read_str()?;
            let author_name = r.read_str()?;
            let author_email = r.read_str()?;
            let committer_name = r.read_str()?;
            let committer_email = r.read_str()?;
            let timestamp = r.read_i64_signed()?;
            let tz_offset_minutes = r.read_i64_signed()?;
            r.finish()?;
            let req = CommitReq {
                message,
                author_name,
                author_email,
                committer_name,
                committer_email,
                timestamp,
                tz_offset_minutes,
            };
            let oid = op_commit(&git_dir, &req)?;
            w.write_u8(1);
            w.write_str(&oid)
        }
        Op::Worktrees => {
            let git_dir = r.read_str()?;
            r.finish()?;
            let list = op_worktrees(&git_dir)?;
            w.write_u8(1);
            w.write_len(list.len())?;
            for wt in &list {
                w.write_str(&wt.name)?;
                w.write_str(&wt.git_dir)?;
                w.write_str(&wt.work_dir)?;
                w.write_str(&wt.head_oid)?;
                w.write_str(&wt.head_ref)?;
                w.write_bool(wt.is_main);
                w.write_bool(wt.is_bare);
                w.write_bool(wt.is_locked);
                w.write_str(&wt.lock_reason)?;
                w.write_bool(wt.is_prunable);
            }
            Ok(())
        }
        Op::IsIgnored => {
            let git_dir = r.read_str()?;
            let rel_path = r.read_str()?;
            r.finish()?;
            let ignored = op_is_ignored(&git_dir, &rel_path)?;
            w.write_u8(1);
            w.write_bool(ignored);
            Ok(())
        }
        Op::ConfigGet => {
            let git_dir = r.read_str()?;
            let key = r.read_str()?;
            r.finish()?;
            let value = op_config_get(&git_dir, &key)?;
            w.write_u8(1);
            w.write_opt_str(value.as_deref())
        }
        Op::LsRemote => Err(unsupported_op("lsRemote")),
        Op::Fetch => Err(unsupported_op("fetch")),
        Op::Clone => Err(unsupported_op("clone")),
        Op::Push => Err(unsupported_op("push")),
        Op::Rebase => Err(unsupported_op("rebase")),
        Op::Merge => Err(unsupported_op("merge")),
        Op::Stash => Err(unsupported_op("stash")),
    }
}

fn unsupported_op(name: &str) -> BridgeError {
    BridgeError::unsupported(format!(
        "{name} is not supported by local-only tky-git-bridge"
    ))
}

struct RepoInfo {
    git_dir: String,
    work_dir: String,
    is_bare: bool,
}

struct HeadInfo {
    is_detached: bool,
    is_unborn: bool,
    ref_name: String,
    oid: String,
}

struct RefInfo {
    name: String,
    short_name: String,
    kind: u8,
    oid: String,
    target: String,
    is_head: bool,
}

struct StatusEntry {
    path: String,
    old_path: String,
    index_state: u8,
    worktree_state: u8,
}

struct DiffLine {
    kind: u8,
    content: String,
}

struct DiffHunk {
    old_start: u32,
    old_lines: u32,
    new_start: u32,
    new_lines: u32,
    lines: Vec<DiffLine>,
}

struct DiffFile {
    old_path: String,
    new_path: String,
    status: u8,
    is_binary: bool,
    hunks: Vec<DiffHunk>,
}

struct SigInfo {
    name: String,
    email: String,
    timestamp: i64,
    tz_offset_minutes: i64,
}

struct CommitInfo {
    oid: String,
    tree_oid: String,
    parents: Vec<String>,
    author: SigInfo,
    committer: SigInfo,
    message: String,
    summary: String,
}

struct TreeEntry {
    name: String,
    path: String,
    oid: String,
    mode: u32,
    kind: u8,
}

struct WorktreeInfo {
    name: String,
    git_dir: String,
    work_dir: String,
    head_oid: String,
    head_ref: String,
    is_main: bool,
    is_bare: bool,
    is_locked: bool,
    lock_reason: String,
    is_prunable: bool,
}

struct CommitReq {
    message: String,
    author_name: String,
    author_email: String,
    committer_name: String,
    committer_email: String,
    timestamp: i64,
    tz_offset_minutes: i64,
}

fn write_repo(w: &mut Writer, repo: &RepoInfo) -> Result<(), BridgeError> {
    w.write_str(&repo.git_dir)?;
    w.write_str(&repo.work_dir)?;
    w.write_bool(repo.is_bare);
    Ok(())
}

fn write_sig(w: &mut Writer, sig: &SigInfo) -> Result<(), BridgeError> {
    w.write_str(&sig.name)?;
    w.write_str(&sig.email)?;
    w.write_i64_signed(sig.timestamp);
    w.write_i64_signed(sig.tz_offset_minutes);
    Ok(())
}

fn write_commit(w: &mut Writer, c: &CommitInfo) -> Result<(), BridgeError> {
    w.write_str(&c.oid)?;
    w.write_str(&c.tree_oid)?;
    w.write_len(c.parents.len())?;
    for p in &c.parents {
        w.write_str(p)?;
    }
    write_sig(w, &c.author)?;
    write_sig(w, &c.committer)?;
    w.write_str(&c.message)?;
    w.write_str(&c.summary)
}

fn path_to_string(p: &Path) -> String {
    let resolved = std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
    resolved.to_string_lossy().into_owned()
}

fn bstr_to_string(s: &BStr) -> String {
    String::from_utf8_lossy(s.as_ref()).into_owned()
}

fn repo_info_from(repo: &Repository) -> RepoInfo {
    let git_dir = path_to_string(repo.git_dir());
    let work_dir = repo.workdir().map(path_to_string).unwrap_or_default();
    let is_bare = repo.is_bare();
    RepoInfo {
        git_dir,
        work_dir,
        is_bare,
    }
}

fn strip_external_command_config(repo: &mut Repository) {
    let mut cfg = repo.config_snapshot_mut();
    let filter_ids: Vec<_> = cfg
        .sections_and_ids_by_name("filter")
        .into_iter()
        .flatten()
        .map(|(_, id)| id)
        .collect();
    for id in filter_ids {
        cfg.remove_section_by_id(id);
    }
    let diff_ids: Vec<_> = cfg
        .sections_and_ids_by_name("diff")
        .into_iter()
        .flatten()
        .map(|(_, id)| id)
        .collect();
    for id in diff_ids {
        if let Some(mut sec) = cfg.section_mut_by_id(id) {
            let _ = sec.remove("command");
            let _ = sec.remove("textconv");
        }
    }
    let core_ids: Vec<_> = cfg
        .sections_and_ids_by_name("core")
        .into_iter()
        .flatten()
        .map(|(_, id)| id)
        .collect();
    for id in core_ids {
        if let Some(mut sec) = cfg.section_mut_by_id(id) {
            for key in ["fsmonitor", "sshCommand", "hooksPath", "pager", "editor"] {
                let _ = sec.remove(key);
            }
        }
    }
    let _ = cfg.commit();
}

fn validate_worktree_containment(repo: &Repository) -> Result<(), BridgeError> {
    let has_core_worktree = repo.config_snapshot().string("core.worktree").is_some();
    if !has_core_worktree {
        return Ok(());
    }
    let Some(wd) = repo.workdir() else {
        return Ok(());
    };
    let Ok(canon_wd) = std::fs::canonicalize(wd) else {
        return Err(BridgeError::unsupported(
            "refusing core.worktree pointing to inaccessible directory",
        ));
    };
    let Ok(canon_git) = std::fs::canonicalize(repo.git_dir()) else {
        return Err(BridgeError::unsupported(
            "refusing core.worktree for inaccessible git directory",
        ));
    };
    if canon_git.file_name() == Some(OsStr::new(".git"))
        && canon_git.parent() == Some(canon_wd.as_path())
    {
        return Ok(());
    }
    Err(BridgeError::unsupported(
        "refusing untrusted core.worktree redirect outside repository",
    ))
}

fn open_repo_path(path: &Path) -> Result<Repository, BridgeError> {
    let opts = gix::open::Options::isolated().bail_if_untrusted(true);
    let mut repo = gix::open_opts(path, opts).map_err(|e| {
        BridgeError::not_repo(format!(
            "failed to open repository '{}': {e}",
            path.display()
        ))
    })?;
    strip_external_command_config(&mut repo);
    validate_worktree_containment(&repo)?;
    Ok(repo)
}

fn open_repo(path: &str) -> Result<Repository, BridgeError> {
    if path.is_empty() {
        return Err(BridgeError::not_repo("repository path must not be empty"));
    }
    open_repo_path(Path::new(path))
}

fn require_workdir(repo: &Repository) -> Result<&Path, BridgeError> {
    validate_worktree_containment(repo)?;
    repo.workdir().ok_or_else(|| {
        BridgeError::unsupported("operation requires a working tree (bare repository)")
    })
}

fn is_dot_git_component(seg: &str) -> bool {
    let stripped: String = seg
        .chars()
        .filter(|c| {
            !matches!(
                *c,
                '\u{00AD}'
                    | '\u{034F}'
                    | '\u{061C}'
                    | '\u{115F}'
                    | '\u{1160}'
                    | '\u{17B4}'
                    | '\u{17B5}'
                    | '\u{180E}'
                    | '\u{200B}'..='\u{200F}'
                    | '\u{202A}'..='\u{202E}'
                    | '\u{2060}'..='\u{206F}'
                    | '\u{3164}'
                    | '\u{FE00}'..='\u{FE0F}'
                    | '\u{FEFF}'
                    | '\u{FFA0}'
            )
        })
        .collect();
    let before_stream = stripped.split(':').next().unwrap_or("");
    let trimmed = before_stream.trim_end_matches(['.', ' ']);
    if trimmed.eq_ignore_ascii_case(".git") {
        return true;
    }
    if let Some((prefix, suffix)) = trimmed.split_once('~')
        && prefix.eq_ignore_ascii_case("git")
        && !suffix.is_empty()
        && suffix.bytes().all(|b| b.is_ascii_digit())
    {
        return true;
    }
    false
}

fn validate_rel_path(raw: &str) -> Result<String, BridgeError> {
    if raw.is_empty() {
        return Err(BridgeError::invalid_ref("path must not be empty"));
    }
    if raw.contains('\0') {
        return Err(BridgeError::invalid_ref("path must not contain NUL bytes"));
    }
    let normalized = raw.replace('\\', "/");
    let p = Path::new(&normalized);
    if p.is_absolute() {
        return Err(BridgeError::invalid_ref(format!(
            "path must be repository-relative: {raw}"
        )));
    }
    let mut parts = Vec::new();
    for comp in p.components() {
        match comp {
            Component::Normal(seg) => {
                let s = seg.to_string_lossy();
                if is_dot_git_component(&s) {
                    return Err(BridgeError::invalid_ref(format!(
                        "refusing to access .git metadata path: {raw}"
                    )));
                }
                gix::validate::path::component(
                    s.as_bytes().as_bstr(),
                    None,
                    gix::validate::path::component::Options {
                        protect_windows: true,
                        protect_hfs: true,
                        protect_ntfs: true,
                    },
                )
                .map_err(|_| {
                    BridgeError::invalid_ref(format!("invalid repository path component: {raw}"))
                })?;
                parts.push(s.into_owned());
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(BridgeError::invalid_ref(format!(
                    "path must not escape repository root: {raw}"
                )));
            }
        }
    }
    if parts.is_empty() {
        return Err(BridgeError::invalid_ref(format!(
            "path must refer to a file inside the repository: {raw}"
        )));
    }
    Ok(parts.join("/"))
}

fn check_object_size(repo: &Repository, id: gix::ObjectId) -> Result<u64, BridgeError> {
    let hdr = repo
        .find_header(id)
        .map_err(|e| BridgeError::not_found(format!("object header not found: {e}")))?;
    if hdr.size() > MAX_OBJECT_BYTES {
        return Err(BridgeError::io(format!(
            "git object exceeds maximum size ({MAX_OBJECT_BYTES} bytes)"
        )));
    }
    Ok(hdr.size())
}

fn validate_worktree_intermediate_dirs(workdir: &Path, rel: &str) -> Result<PathBuf, BridgeError> {
    let mut current = workdir.to_path_buf();
    let mut comps = Path::new(rel).components().peekable();
    while let Some(comp) = comps.next() {
        if comps.peek().is_none() {
            break;
        }
        let Component::Normal(seg) = comp else {
            return Err(BridgeError::invalid_ref(format!(
                "invalid intermediate path component in '{rel}'"
            )));
        };
        current.push(seg);
        match std::fs::symlink_metadata(&current) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    return Err(BridgeError::invalid_ref(format!(
                        "refusing to traverse symlinked directory in '{rel}'"
                    )));
                }
                if !meta.is_dir() {
                    return Err(BridgeError::invalid_ref(format!(
                        "intermediate path component is not a directory in '{rel}'"
                    )));
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Ok(workdir.join(rel));
            }
            Err(e) => {
                return Err(BridgeError::io(format!(
                    "failed to inspect directory component for '{rel}': {e}"
                )));
            }
        }
    }
    Ok(workdir.join(rel))
}

#[cfg(not(unix))]
fn read_symlink_target_bytes(path: &Path) -> std::io::Result<Vec<u8>> {
    let target = std::fs::read_link(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        Ok(target.as_os_str().as_bytes().to_vec())
    }
    #[cfg(not(unix))]
    {
        Ok(target.to_string_lossy().into_owned().into_bytes())
    }
}

fn op_init(path: &str, is_bare: bool) -> Result<RepoInfo, BridgeError> {
    if path.is_empty() {
        return Err(BridgeError::io("init path must not be empty"));
    }
    let repo = if is_bare {
        gix::init_bare(path)
    } else {
        gix::init(path)
    }
    .map_err(|e| BridgeError::io(format!("failed to initialize repository '{path}': {e}")))?;
    Ok(repo_info_from(&repo))
}

fn op_discover(path: &str) -> Result<RepoInfo, BridgeError> {
    if path.is_empty() {
        return Err(BridgeError::not_repo("discover path must not be empty"));
    }
    let mut ceiling_dirs: Vec<PathBuf> = Vec::new();
    if let Some(env_ceil) = std::env::var_os("GIT_CEILING_DIRECTORIES") {
        ceiling_dirs.extend(std::env::split_paths(&env_ceil));
    }
    for candidate in [
        std::env::temp_dir(),
        PathBuf::from("/tmp"),
        PathBuf::from("/var/tmp"),
    ] {
        if let Ok(canon) = std::fs::canonicalize(&candidate) {
            ceiling_dirs.push(canon);
        }
        ceiling_dirs.push(candidate);
    }
    let opts = gix::discover::upwards::Options {
        trust: gix::discover::upwards::TrustPolicy::Required(gix::sec::Trust::Full),
        ceiling_dirs,
        match_ceiling_dir_or_error: false,
        cross_fs: false,
        ..Default::default()
    };
    let (repo_path, trust) = gix::discover::upwards_opts(Path::new(path), opts).map_err(|e| {
        BridgeError::not_repo(format!("no git repository found from '{path}': {e}"))
    })?;
    if trust != gix::sec::Trust::Full {
        return Err(BridgeError::not_repo(format!(
            "refusing untrusted repository discovered from '{path}'"
        )));
    }
    let repo = open_repo_path(repo_path.as_ref())?;
    Ok(repo_info_from(&repo))
}

fn op_open(path: &str) -> Result<RepoInfo, BridgeError> {
    let repo = open_repo(path)?;
    Ok(repo_info_from(&repo))
}

fn head_info_of(repo: &Repository) -> Result<HeadInfo, BridgeError> {
    let head = repo
        .head()
        .map_err(|e| BridgeError::invalid_ref(format!("failed to read HEAD: {e}")))?;
    if head.is_unborn() {
        let ref_name = head
            .referent_name()
            .map(|n| bstr_to_string(n.as_bstr()))
            .unwrap_or_default();
        return Ok(HeadInfo {
            is_detached: false,
            is_unborn: true,
            ref_name,
            oid: String::new(),
        });
    }
    if head.is_detached() {
        let oid = head
            .id()
            .map(|id| id.detach().to_hex().to_string())
            .unwrap_or_default();
        return Ok(HeadInfo {
            is_detached: true,
            is_unborn: false,
            ref_name: String::new(),
            oid,
        });
    }
    let ref_name = head
        .referent_name()
        .map(|n| bstr_to_string(n.as_bstr()))
        .unwrap_or_default();
    let oid = head
        .id()
        .map(|id| id.detach().to_hex().to_string())
        .unwrap_or_default();
    Ok(HeadInfo {
        is_detached: false,
        is_unborn: oid.is_empty(),
        ref_name,
        oid,
    })
}

fn op_head(git_dir: &str) -> Result<HeadInfo, BridgeError> {
    let repo = open_repo(git_dir)?;
    head_info_of(&repo)
}

fn resolve_rev_id(repo: &Repository, spec: &str) -> Result<gix::ObjectId, BridgeError> {
    if spec.is_empty() {
        return Err(BridgeError::invalid_ref("revision spec must not be empty"));
    }
    let id = repo
        .rev_parse_single(spec.as_bytes().as_bstr())
        .map_err(|e| {
            let msg = format!("failed to resolve revision '{spec}': {e}");
            if msg.to_ascii_lowercase().contains("not found")
                || msg.to_ascii_lowercase().contains("unknown")
                || msg.to_ascii_lowercase().contains("unborn")
            {
                BridgeError::new(ErrorKind::ObjectNotFound, msg)
            } else {
                BridgeError::invalid_ref(msg)
            }
        })?;
    Ok(id.detach())
}

fn op_rev_parse(git_dir: &str, spec: &str) -> Result<String, BridgeError> {
    let repo = open_repo(git_dir)?;
    let oid = resolve_rev_id(&repo, spec)?;
    Ok(oid.to_hex().to_string())
}

fn op_refs(git_dir: &str) -> Result<Vec<RefInfo>, BridgeError> {
    let repo = open_repo(git_dir)?;
    let head_ref_name = head_info_of(&repo)
        .ok()
        .filter(|h| !h.is_detached)
        .map(|h| h.ref_name)
        .unwrap_or_default();
    let refs_platform = repo
        .references()
        .map_err(|e| BridgeError::io(format!("failed to read references: {e}")))?;
    let iter = refs_platform
        .all()
        .map_err(|e| BridgeError::io(format!("failed to iterate references: {e}")))?;
    let mut out = Vec::new();
    for item in iter {
        if out.len() >= MAX_REFS {
            return Err(BridgeError::io(format!(
                "repository ref count exceeds limit ({MAX_REFS})"
            )));
        }
        let mut r = item.map_err(|e| BridgeError::io(format!("invalid reference entry: {e}")))?;
        let full_name = bstr_to_string(r.name().as_bstr());
        let short_name = bstr_to_string(r.name().shorten());
        let (kind, target, oid) = match r.target() {
            gix::refs::TargetRef::Symbolic(sym) => {
                let tgt = bstr_to_string(sym.as_bstr());
                let resolved = r
                    .peel_to_id()
                    .map(|id| id.to_hex().to_string())
                    .unwrap_or_default();
                (REF_SYMBOLIC, tgt, resolved)
            }
            gix::refs::TargetRef::Object(obj_id) => {
                let k = if full_name.starts_with("refs/heads/") {
                    REF_LOCAL_BRANCH
                } else if full_name.starts_with("refs/remotes/") {
                    REF_REMOTE_BRANCH
                } else if full_name.starts_with("refs/tags/") {
                    REF_TAG
                } else {
                    REF_OTHER
                };
                let direct_hex = obj_id.to_hex().to_string();
                let peeled_hex = if k == REF_TAG {
                    r.peel_to_id()
                        .map(|id| id.to_hex().to_string())
                        .unwrap_or_else(|_| direct_hex.clone())
                } else {
                    direct_hex
                };
                (k, String::new(), peeled_hex)
            }
        };
        let is_head = !head_ref_name.is_empty() && full_name == head_ref_name;
        out.push(RefInfo {
            name: full_name,
            short_name,
            kind,
            oid,
            target,
            is_head,
        });
    }
    out.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(out)
}

fn op_status(git_dir: &str) -> Result<Vec<StatusEntry>, BridgeError> {
    let repo = open_repo(git_dir)?;
    let _ = require_workdir(&repo)?;
    let mut map: BTreeMap<String, StatusEntry> = BTreeMap::new();
    let platform = repo
        .status(gix::progress::Discard)
        .map_err(|e| BridgeError::io(format!("failed to initialize status: {e}")))?
        .untracked_files(gix::status::UntrackedFiles::Files)
        .tree_index_track_renames(TrackRenames::Disabled);
    let iter = platform
        .into_iter(Vec::<BString>::new())
        .map_err(|e| BridgeError::io(format!("failed to collect status: {e}")))?;

    for item in iter {
        if map.len() >= MAX_STATUS_ENTRIES {
            return Err(BridgeError::io(format!(
                "status entry count exceeds limit ({MAX_STATUS_ENTRIES})"
            )));
        }
        let item = item.map_err(|e| BridgeError::io(format!("status entry error: {e}")))?;
        match item {
            gix::status::Item::TreeIndex(change) => {
                let (path, old_path, state) = match change {
                    IndexChange::Addition { location, .. } => (
                        bstr_to_string(location.as_ref()),
                        String::new(),
                        STATUS_ADDED,
                    ),
                    IndexChange::Deletion { location, .. } => (
                        bstr_to_string(location.as_ref()),
                        String::new(),
                        STATUS_DELETED,
                    ),
                    IndexChange::Modification { location, .. } => (
                        bstr_to_string(location.as_ref()),
                        String::new(),
                        STATUS_MODIFIED,
                    ),
                    IndexChange::Rewrite {
                        source_location,
                        location,
                        ..
                    } => (
                        bstr_to_string(location.as_ref()),
                        bstr_to_string(source_location.as_ref()),
                        STATUS_RENAMED,
                    ),
                };
                let entry = map.entry(path.clone()).or_insert_with(|| StatusEntry {
                    path,
                    old_path: String::new(),
                    index_state: STATUS_UNCHANGED,
                    worktree_state: STATUS_UNCHANGED,
                });
                entry.index_state = state;
                if !old_path.is_empty() {
                    entry.old_path = old_path;
                }
            }
            gix::status::Item::IndexWorktree(iw) => match iw {
                IwItem::Modification {
                    rela_path, status, ..
                } => {
                    let path = bstr_to_string(rela_path.as_bstr());
                    let state = match status {
                        gix_status::index_as_worktree::EntryStatus::Conflict { .. } => {
                            STATUS_CONFLICTED
                        }
                        gix_status::index_as_worktree::EntryStatus::Change(ch) => match ch {
                            gix_status::index_as_worktree::Change::Removed => STATUS_DELETED,
                            gix_status::index_as_worktree::Change::Type { .. } => {
                                STATUS_TYPE_CHANGED
                            }
                            gix_status::index_as_worktree::Change::Modification { .. }
                            | gix_status::index_as_worktree::Change::SubmoduleModification(_) => {
                                STATUS_MODIFIED
                            }
                        },
                        gix_status::index_as_worktree::EntryStatus::NeedsUpdate(_)
                        | gix_status::index_as_worktree::EntryStatus::IntentToAdd => continue,
                    };
                    let entry = map.entry(path.clone()).or_insert_with(|| StatusEntry {
                        path,
                        old_path: String::new(),
                        index_state: STATUS_UNCHANGED,
                        worktree_state: STATUS_UNCHANGED,
                    });
                    entry.worktree_state = state;
                }
                IwItem::DirectoryContents { entry, .. } => {
                    let state = match entry.status {
                        gix_dir::entry::Status::Untracked => STATUS_UNTRACKED,
                        gix_dir::entry::Status::Ignored(_) => STATUS_IGNORED,
                        gix_dir::entry::Status::Pruned | gix_dir::entry::Status::Tracked => {
                            continue;
                        }
                    };
                    let path = bstr_to_string(entry.rela_path.as_bstr());
                    let row = map.entry(path.clone()).or_insert_with(|| StatusEntry {
                        path,
                        old_path: String::new(),
                        index_state: STATUS_UNCHANGED,
                        worktree_state: STATUS_UNCHANGED,
                    });
                    row.worktree_state = state;
                }
                IwItem::Rewrite {
                    source,
                    dirwalk_entry,
                    ..
                } => {
                    let path = bstr_to_string(dirwalk_entry.rela_path.as_bstr());
                    let old_path = bstr_to_string(source.rela_path());
                    let row = map.entry(path.clone()).or_insert_with(|| StatusEntry {
                        path,
                        old_path: String::new(),
                        index_state: STATUS_UNCHANGED,
                        worktree_state: STATUS_UNCHANGED,
                    });
                    row.old_path = old_path;
                    row.worktree_state = STATUS_RENAMED;
                }
            },
        }
    }
    Ok(map.into_values().collect())
}

fn sig_to_info(sig: gix_actor::SignatureRef<'_>) -> SigInfo {
    let time = sig.time().unwrap_or_default();
    SigInfo {
        name: bstr_to_string(sig.name),
        email: bstr_to_string(sig.email),
        timestamp: time.seconds,
        tz_offset_minutes: i64::from(time.offset / 60),
    }
}

fn commit_to_info(commit: gix::Commit<'_>) -> Result<CommitInfo, BridgeError> {
    let decoded = commit
        .decode()
        .map_err(|e| BridgeError::io(format!("failed to decode commit {}: {e}", commit.id)))?;
    let message = bstr_to_string(decoded.message);
    let summary = message.lines().next().unwrap_or_default().to_owned();
    let author = sig_to_info(
        decoded
            .author()
            .map_err(|e| BridgeError::io(format!("invalid author signature: {e}")))?,
    );
    let committer = sig_to_info(
        decoded
            .committer()
            .map_err(|e| BridgeError::io(format!("invalid committer signature: {e}")))?,
    );
    let parents = decoded.parents().map(|p| p.to_hex().to_string()).collect();
    let tree_oid = decoded.tree().to_hex().to_string();
    Ok(CommitInfo {
        oid: commit.id.to_hex().to_string(),
        tree_oid,
        parents,
        author,
        committer,
        message,
        summary,
    })
}

fn op_log(
    git_dir: &str,
    start_ref: &str,
    max_count: u32,
    first_parent_only: bool,
) -> Result<Vec<CommitInfo>, BridgeError> {
    let repo = open_repo(git_dir)?;
    let spec = if start_ref.is_empty() {
        "HEAD"
    } else {
        start_ref
    };
    if spec == "HEAD" && head_info_of(&repo)?.is_unborn {
        return Ok(Vec::new());
    }
    let start_oid = resolve_rev_id(&repo, spec)?;
    let base_walk = repo.rev_walk([start_oid]);
    let walk = if first_parent_only {
        base_walk.first_parent_only()
    } else {
        base_walk
    }
    .all()
    .map_err(|e| BridgeError::io(format!("rev walk failed: {e}")))?;
    let effective_max = if max_count == 0 {
        MAX_LOG_ENTRIES
    } else {
        (max_count as usize).min(MAX_LOG_ENTRIES)
    };
    let mut out = Vec::new();
    for info in walk {
        if out.len() >= effective_max {
            break;
        }
        let info = info.map_err(|e| BridgeError::io(format!("rev walk entry error: {e}")))?;
        check_object_size(&repo, info.id)?;
        let commit = repo
            .find_commit(info.id)
            .map_err(|e| BridgeError::not_found(format!("commit not found: {e}")))?;
        out.push(commit_to_info(commit)?);
    }
    Ok(out)
}

fn op_read_blob(git_dir: &str, spec: &str) -> Result<Vec<u8>, BridgeError> {
    let repo = open_repo(git_dir)?;
    let oid = resolve_rev_id(&repo, spec)?;
    check_object_size(&repo, oid)?;
    let obj = repo
        .find_object(oid)
        .map_err(|e| BridgeError::not_found(format!("object not found for '{spec}': {e}")))?;
    let blob = obj
        .try_into_blob()
        .map_err(|_| BridgeError::not_found(format!("object '{spec}' is not a blob")))?;
    Ok(blob.data.clone())
}

fn op_list_tree(git_dir: &str, spec: &str) -> Result<Vec<TreeEntry>, BridgeError> {
    let repo = open_repo(git_dir)?;
    let tree = if spec.is_empty() {
        repo.head_tree()
            .map_err(|e| BridgeError::not_found(format!("HEAD tree not available: {e}")))?
    } else {
        let oid = resolve_rev_id(&repo, spec)?;
        check_object_size(&repo, oid)?;
        repo.find_object(oid)
            .map_err(|e| BridgeError::not_found(format!("object not found for '{spec}': {e}")))?
            .peel_to_tree()
            .map_err(|e| BridgeError::not_found(format!("object '{spec}' is not a tree: {e}")))?
    };
    let mut out = Vec::new();
    for entry in tree.iter() {
        if out.len() >= MAX_TREE_ENTRIES {
            return Err(BridgeError::io(format!(
                "tree entry count exceeds limit ({MAX_TREE_ENTRIES})"
            )));
        }
        let entry = entry.map_err(|e| BridgeError::io(format!("tree entry error: {e}")))?;
        let name = bstr_to_string(entry.filename());
        let mode_val = entry.mode().value();
        let kind = match entry.mode().kind() {
            gix_object::tree::EntryKind::Blob => ENTRY_BLOB,
            gix_object::tree::EntryKind::BlobExecutable => ENTRY_EXECUTABLE,
            gix_object::tree::EntryKind::Link => ENTRY_SYMLINK,
            gix_object::tree::EntryKind::Tree => ENTRY_TREE,
            gix_object::tree::EntryKind::Commit => ENTRY_SUBMODULE,
        };
        out.push(TreeEntry {
            path: name.clone(),
            name,
            oid: entry.oid().to_hex().to_string(),
            mode: u32::from(mode_val),
            kind,
        });
    }
    out.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(out)
}

fn op_read_commit(git_dir: &str, spec: &str) -> Result<CommitInfo, BridgeError> {
    let repo = open_repo(git_dir)?;
    let oid = resolve_rev_id(&repo, spec)?;
    check_object_size(&repo, oid)?;
    let commit = repo
        .find_object(oid)
        .map_err(|e| BridgeError::not_found(format!("object not found for '{spec}': {e}")))?
        .peel_to_commit()
        .map_err(|e| BridgeError::not_found(format!("object '{spec}' is not a commit: {e}")))?;
    commit_to_info(commit)
}

fn load_or_create_index(repo: &Repository) -> Result<gix_index::File, BridgeError> {
    let idx_path = repo.index_path();
    if !idx_path.exists() {
        let state = gix_index::State::new(repo.object_hash());
        return Ok(gix_index::File::from_state(state, idx_path));
    }
    repo.open_index()
        .map_err(|e| BridgeError::io(format!("failed to open index: {e}")))
}

fn write_index_file(_repo: &Repository, index: &mut gix_index::File) -> Result<(), BridgeError> {
    index.sort_entries();
    index
        .write(gix_index::write::Options::default(), Default::default())
        .map_err(|e| BridgeError::io(format!("failed to write index: {e}")))
}

fn dedup_rel_paths(paths: &[String]) -> Result<BTreeSet<String>, BridgeError> {
    let mut unique = BTreeSet::new();
    for raw in paths {
        unique.insert(validate_rel_path(raw)?);
    }
    Ok(unique)
}

fn op_stage(git_dir: &str, paths: &[String]) -> Result<(), BridgeError> {
    let repo = open_repo(git_dir)?;
    let workdir = require_workdir(&repo)?;
    let unique_paths = dedup_rel_paths(paths)?;
    let mut index = load_or_create_index(&repo)?;
    let existing_paths: HashSet<Vec<u8>> = {
        let pb = index.path_backing();
        index
            .entries()
            .iter()
            .map(|e| e.path_in(pb).to_vec())
            .collect()
    };

    let mut total_staged: u64 = 0;
    let mut to_remove: HashSet<Vec<u8>> = HashSet::with_capacity(unique_paths.len());
    let mut to_insert: Vec<(String, IndexStat, gix::ObjectId, IndexMode)> = Vec::new();

    for rel in unique_paths {
        match read_worktree_entry(workdir, &rel, MAX_WORKTREE_FILE_BYTES)? {
            WorktreeEntry::Directory => {
                return Err(BridgeError::unsupported(format!(
                    "staging directories directly is unsupported; specify files: {rel}"
                )));
            }
            WorktreeEntry::Symlink(target_vec) => {
                total_staged = total_staged.saturating_add(target_vec.len() as u64);
                if total_staged > MAX_STAGE_TOTAL_BYTES {
                    return Err(BridgeError::io(format!(
                        "staged payload exceeds maximum size ({MAX_STAGE_TOTAL_BYTES} bytes)"
                    )));
                }
                let oid = repo
                    .write_blob(&target_vec)
                    .map_err(|e| BridgeError::io(format!("failed to write symlink blob: {e}")))?
                    .detach();
                let stat = gix_index::fs::Metadata::from_path_no_follow(&workdir.join(&rel))
                    .ok()
                    .and_then(|m| IndexStat::from_fs(&m).ok())
                    .unwrap_or_default();
                to_remove.insert(rel.as_bytes().to_vec());
                to_insert.push((rel, stat, oid, IndexMode::SYMLINK));
            }
            WorktreeEntry::RegularFile { bytes, meta, stat } => {
                total_staged = total_staged.saturating_add(bytes.len() as u64);
                if total_staged > MAX_STAGE_TOTAL_BYTES {
                    return Err(BridgeError::io(format!(
                        "staged payload exceeds maximum size ({MAX_STAGE_TOTAL_BYTES} bytes)"
                    )));
                }
                let oid = repo
                    .write_blob(&bytes)
                    .map_err(|e| BridgeError::io(format!("failed to write blob '{rel}': {e}")))?
                    .detach();
                #[cfg(unix)]
                let is_exec = {
                    use std::os::unix::fs::PermissionsExt;
                    (meta.permissions().mode() & 0o111) != 0
                };
                #[cfg(not(unix))]
                let is_exec = false;
                let mode = if is_exec {
                    IndexMode::FILE_EXECUTABLE
                } else {
                    IndexMode::FILE
                };
                to_remove.insert(rel.as_bytes().to_vec());
                to_insert.push((rel, stat, oid, mode));
            }
            WorktreeEntry::NotFound => {
                if !existing_paths.contains(rel.as_bytes()) {
                    return Err(BridgeError::not_found(format!(
                        "path not found on disk or in index: {rel}"
                    )));
                }
                to_remove.insert(rel.as_bytes().to_vec());
            }
        }
    }

    if !to_remove.is_empty() {
        index.remove_entries(|_, path, _| to_remove.contains(path.as_bytes()));
    }
    for (rel, stat, oid, mode) in to_insert {
        index.dangerously_push_entry(stat, oid, Flags::empty(), mode, rel.as_bytes().as_bstr());
    }
    write_index_file(&repo, &mut index)
}

fn op_unstage(git_dir: &str, paths: &[String]) -> Result<(), BridgeError> {
    let repo = open_repo(git_dir)?;
    let _ = require_workdir(&repo)?;
    let unique_paths = dedup_rel_paths(paths)?;
    let mut index = load_or_create_index(&repo)?;
    let head_tree = repo.head_tree().ok();
    let to_remove: HashSet<Vec<u8>> = unique_paths
        .iter()
        .map(|rel| rel.as_bytes().to_vec())
        .collect();
    if !to_remove.is_empty() {
        index.remove_entries(|_, path, _| to_remove.contains(path.as_bytes()));
    }
    if let Some(tree) = &head_tree {
        for rel in &unique_paths {
            if let Ok(Some(entry)) = tree.lookup_entry_by_path(Path::new(rel)) {
                let mode = match entry.mode().kind() {
                    gix_object::tree::EntryKind::BlobExecutable => IndexMode::FILE_EXECUTABLE,
                    gix_object::tree::EntryKind::Link => IndexMode::SYMLINK,
                    gix_object::tree::EntryKind::Commit => IndexMode::COMMIT,
                    _ => IndexMode::FILE,
                };
                index.dangerously_push_entry(
                    IndexStat::default(),
                    entry.id().detach(),
                    Flags::empty(),
                    mode,
                    rel.as_bytes().as_bstr(),
                );
            }
        }
    }
    write_index_file(&repo, &mut index)
}

fn resolve_actor_field(
    explicit: &str,
    cfg: Option<String>,
    label: &str,
) -> Result<String, BridgeError> {
    if !explicit.is_empty() {
        return Ok(explicit.to_owned());
    }
    if let Some(val) = cfg
        && !val.is_empty()
    {
        return Ok(val);
    }
    Err(BridgeError::invalid_ref(format!(
        "missing {label} (provide in CommitRequest or set repo config)"
    )))
}

fn op_commit(git_dir: &str, req: &CommitReq) -> Result<String, BridgeError> {
    if req.message.trim().is_empty() {
        return Err(BridgeError::invalid_ref("commit message must not be empty"));
    }
    let repo = open_repo(git_dir)?;
    let snap = repo.config_snapshot();
    let cfg_name = snap.string("user.name").map(|s| bstr_to_string(s.as_ref()));
    let cfg_email = snap
        .string("user.email")
        .map(|s| bstr_to_string(s.as_ref()));
    let author_name = resolve_actor_field(&req.author_name, cfg_name.clone(), "author name")?;
    let author_email = resolve_actor_field(&req.author_email, cfg_email.clone(), "author email")?;
    let committer_name = if req.committer_name.is_empty() {
        author_name.clone()
    } else {
        req.committer_name.clone()
    };
    let committer_email = if req.committer_email.is_empty() {
        author_email.clone()
    } else {
        req.committer_email.clone()
    };

    let index = repo
        .open_index()
        .map_err(|_| BridgeError::dirty("nothing staged to commit (no index)"))?;
    if index
        .entries()
        .iter()
        .any(|e| e.stage() != Stage::Unconflicted)
    {
        return Err(BridgeError::conflict(
            "cannot commit with unresolved index conflicts",
        ));
    }

    let mut editor = repo
        .edit_tree(repo.empty_tree().id)
        .map_err(|e| BridgeError::io(format!("failed to create tree editor: {e}")))?;
    let path_backing = index.path_backing();
    for entry in index.entries() {
        let entry_kind = if entry.mode == IndexMode::FILE_EXECUTABLE {
            gix_object::tree::EntryKind::BlobExecutable
        } else if entry.mode == IndexMode::SYMLINK {
            gix_object::tree::EntryKind::Link
        } else if entry.mode == IndexMode::COMMIT {
            gix_object::tree::EntryKind::Commit
        } else {
            gix_object::tree::EntryKind::Blob
        };
        let path_str = bstr_to_string(entry.path_in(path_backing));
        editor
            .upsert(&path_str, entry_kind, entry.id)
            .map_err(|e| BridgeError::io(format!("failed to add '{path_str}' to tree: {e}")))?;
    }
    let tree_id = editor
        .write()
        .map_err(|e| BridgeError::io(format!("failed to write commit tree: {e}")))?
        .detach();

    let parents: Vec<gix::ObjectId> = match repo.head_id() {
        Ok(id) => vec![id.detach()],
        Err(_) => Vec::new(),
    };
    let tz_secs = i32::try_from(req.tz_offset_minutes.saturating_mul(60)).unwrap_or(0);
    let time = gix_date::Time::new(req.timestamp, tz_secs);
    let time_str = time
        .format(gix_date::time::format::RAW)
        .unwrap_or_else(|_| format!("{} +0000", req.timestamp));
    let author = gix_actor::SignatureRef {
        name: author_name.as_bytes().as_bstr(),
        email: author_email.as_bytes().as_bstr(),
        time: time_str.as_str(),
    };
    let committer = gix_actor::SignatureRef {
        name: committer_name.as_bytes().as_bstr(),
        email: committer_email.as_bytes().as_bstr(),
        time: time_str.as_str(),
    };
    let commit_id = repo
        .commit_as(committer, author, "HEAD", &req.message, tree_id, parents)
        .map_err(|e| BridgeError::io(format!("failed to write commit: {e}")))?;
    Ok(commit_id.detach().to_hex().to_string())
}

fn op_worktrees(git_dir: &str) -> Result<Vec<WorktreeInfo>, BridgeError> {
    let repo = open_repo(git_dir)?;
    let main = repo
        .main_repo()
        .map_err(|e| BridgeError::io(format!("failed to open main repository: {e}")))?;
    let main_head = head_info_of(&main).unwrap_or(HeadInfo {
        is_detached: false,
        is_unborn: true,
        ref_name: String::new(),
        oid: String::new(),
    });
    let mut out = vec![WorktreeInfo {
        name: String::from("main"),
        git_dir: path_to_string(main.git_dir()),
        work_dir: main.workdir().map(path_to_string).unwrap_or_default(),
        head_oid: main_head.oid,
        head_ref: main_head.ref_name,
        is_main: true,
        is_bare: main.is_bare(),
        is_locked: false,
        lock_reason: String::new(),
        is_prunable: false,
    }];
    let proxies = main
        .worktrees()
        .map_err(|e| BridgeError::io(format!("failed to list linked worktrees: {e}")))?;
    for proxy in proxies {
        if out.len() >= MAX_WORKTREES {
            return Err(BridgeError::io(format!(
                "worktree count exceeds limit ({MAX_WORKTREES})"
            )));
        }
        let name = proxy.id().map(bstr_to_string).unwrap_or_default();
        let wt_git_dir = path_to_string(proxy.git_dir());
        let wt_work_dir = proxy.base().map(|p| path_to_string(&p)).unwrap_or_default();
        let is_locked = proxy.is_locked();
        let lock_reason = if is_locked {
            read_worktree_lock_reason(main.git_dir(), proxy.git_dir(), MAX_LOCK_REASON_BYTES)
        } else {
            String::new()
        };
        let is_prunable = proxy.is_prunable();
        let (head_oid, head_ref) = match open_repo_path(proxy.git_dir()) {
            Ok(wt_repo) => match head_info_of(&wt_repo) {
                Ok(h) => (h.oid, h.ref_name),
                Err(_) => (String::new(), String::new()),
            },
            Err(_) => (String::new(), String::new()),
        };
        out.push(WorktreeInfo {
            name,
            git_dir: wt_git_dir,
            work_dir: wt_work_dir,
            head_oid,
            head_ref,
            is_main: false,
            is_bare: false,
            is_locked,
            lock_reason,
            is_prunable,
        });
    }
    Ok(out)
}

fn op_is_ignored(git_dir: &str, rel_path: &str) -> Result<bool, BridgeError> {
    let repo = open_repo(git_dir)?;
    let workdir = require_workdir(&repo)?;
    let rel = validate_rel_path(rel_path)?;
    let index = load_or_create_index(&repo)?;
    let mut excludes = repo
        .excludes(
            &index,
            None,
            gix_worktree::stack::state::ignore::Source::WorktreeThenIdMappingIfNotSkipped,
        )
        .map_err(|e| BridgeError::io(format!("failed to load ignore rules: {e}")))?;
    let full = validate_worktree_intermediate_dirs(workdir, &rel)?;
    let is_dir = std::fs::symlink_metadata(&full)
        .map(|m| m.is_dir())
        .unwrap_or(false);
    let mode = if is_dir {
        IndexMode::DIR
    } else {
        IndexMode::FILE
    };
    let outcome = excludes
        .at_path(rel.as_str(), Some(mode))
        .map_err(|e| BridgeError::io(format!("ignore check failed: {e}")))?;
    Ok(outcome.is_excluded())
}

fn op_config_get(git_dir: &str, key: &str) -> Result<Option<String>, BridgeError> {
    if key.is_empty() {
        return Err(BridgeError::invalid_ref("config key must not be empty"));
    }
    let repo = open_repo(git_dir)?;
    let val = repo
        .config_snapshot()
        .string(key)
        .map(|v| bstr_to_string(v.as_ref()));
    Ok(val)
}
