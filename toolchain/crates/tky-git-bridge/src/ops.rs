use std::collections::BTreeMap;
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
use gix_diff::blob::unified_diff::{ConsumeHunk, ContextSize, DiffLineKind, HunkHeader};
use gix_diff::blob::{Algorithm, InternedInput, UnifiedDiff, diff_with_slider_heuristics};
use gix_diff::index::Change as IndexChange;
use gix_diff::tree_with_rewrites::Change as TreeChange;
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

fn open_repo(path: &str) -> Result<Repository, BridgeError> {
    if path.is_empty() {
        return Err(BridgeError::not_repo("repository path must not be empty"));
    }
    gix::open_opts(path, gix::open::Options::isolated())
        .map_err(|e| BridgeError::not_repo(format!("failed to open repository '{path}': {e}")))
}

fn require_workdir(repo: &Repository) -> Result<&Path, BridgeError> {
    repo.workdir().ok_or_else(|| {
        BridgeError::unsupported("operation requires a working tree (bare repository)")
    })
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
                if s == ".git" {
                    return Err(BridgeError::invalid_ref(format!(
                        "refusing to access .git metadata path: {raw}"
                    )));
                }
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
    let (repo_path, _trust) = gix::discover::upwards(Path::new(path)).map_err(|e| {
        BridgeError::not_repo(format!("no git repository found from '{path}': {e}"))
    })?;
    let target = repo_path.as_ref();
    let repo = gix::open_opts(target, gix::open::Options::isolated())
        .map_err(|e| BridgeError::not_repo(format!("failed to open discovered repo: {e}")))?;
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

struct HunkCollector {
    hunks: Vec<DiffHunk>,
}

impl ConsumeHunk for HunkCollector {
    type Out = Vec<DiffHunk>;

    fn consume_hunk(
        &mut self,
        header: HunkHeader,
        lines: &[(DiffLineKind, &[u8])],
    ) -> std::io::Result<()> {
        let mut out_lines = Vec::with_capacity(lines.len());
        for (kind, bytes) in lines {
            let k = match kind {
                DiffLineKind::Context => LINE_CONTEXT,
                DiffLineKind::Add => LINE_ADDED,
                DiffLineKind::Remove => LINE_REMOVED,
            };
            let text = String::from_utf8_lossy(bytes)
                .trim_end_matches('\n')
                .trim_end_matches('\r')
                .to_owned();
            out_lines.push(DiffLine {
                kind: k,
                content: text,
            });
        }
        self.hunks.push(DiffHunk {
            old_start: header.before_hunk_start,
            old_lines: header.before_hunk_len,
            new_start: header.after_hunk_start,
            new_lines: header.after_hunk_len,
            lines: out_lines,
        });
        Ok(())
    }

    fn finish(self) -> Self::Out {
        self.hunks
    }
}

fn is_binary_bytes(bytes: &[u8]) -> bool {
    bytes.iter().take(8000).any(|&b| b == 0)
}

fn compute_diff_file(
    old_path: String,
    new_path: String,
    status: u8,
    old_bytes: &[u8],
    new_bytes: &[u8],
) -> DiffFile {
    let is_binary = is_binary_bytes(old_bytes) || is_binary_bytes(new_bytes);
    if is_binary || old_bytes == new_bytes {
        return DiffFile {
            old_path,
            new_path,
            status,
            is_binary,
            hunks: Vec::new(),
        };
    }
    let input = InternedInput::new(old_bytes, new_bytes);
    let diff = diff_with_slider_heuristics(Algorithm::Histogram, &input);
    let collector = HunkCollector { hunks: Vec::new() };
    let hunks = UnifiedDiff::new(&diff, &input, collector, ContextSize::symmetrical(3))
        .consume()
        .unwrap_or_default();
    DiffFile {
        old_path,
        new_path,
        status,
        is_binary: false,
        hunks,
    }
}

fn read_blob_bytes(repo: &Repository, id: gix::ObjectId) -> Vec<u8> {
    repo.find_blob(id)
        .map(|b| b.data.clone())
        .unwrap_or_default()
}

fn op_diff(
    git_dir: &str,
    scope_tag: u8,
    old_ref: &str,
    new_ref: &str,
) -> Result<Vec<DiffFile>, BridgeError> {
    let repo = open_repo(git_dir)?;
    match scope_tag {
        0 => {
            let old_tree = if old_ref.is_empty() {
                repo.empty_tree()
            } else {
                let id = resolve_rev_id(&repo, old_ref)?;
                repo.find_object(id)
                    .map_err(|e| BridgeError::not_found(format!("old ref object not found: {e}")))?
                    .peel_to_tree()
                    .map_err(|e| BridgeError::invalid_ref(format!("old ref is not a tree: {e}")))?
            };
            let new_tree = if new_ref.is_empty() {
                repo.empty_tree()
            } else {
                let id = resolve_rev_id(&repo, new_ref)?;
                repo.find_object(id)
                    .map_err(|e| BridgeError::not_found(format!("new ref object not found: {e}")))?
                    .peel_to_tree()
                    .map_err(|e| BridgeError::invalid_ref(format!("new ref is not a tree: {e}")))?
            };
            let changes = repo
                .diff_tree_to_tree(Some(&old_tree), Some(&new_tree), None)
                .map_err(|e| BridgeError::io(format!("tree diff failed: {e}")))?;
            let mut out = Vec::new();
            for ch in changes {
                match ch {
                    TreeChange::Addition {
                        location,
                        entry_mode,
                        id,
                        ..
                    } => {
                        if entry_mode.is_tree() {
                            continue;
                        }
                        let path = bstr_to_string(location.as_bstr());
                        let new_b = read_blob_bytes(&repo, id);
                        out.push(compute_diff_file(
                            path.clone(),
                            path,
                            DIFF_ADDED,
                            &[],
                            &new_b,
                        ));
                    }
                    TreeChange::Deletion {
                        location,
                        entry_mode,
                        id,
                        ..
                    } => {
                        if entry_mode.is_tree() {
                            continue;
                        }
                        let path = bstr_to_string(location.as_bstr());
                        let old_b = read_blob_bytes(&repo, id);
                        out.push(compute_diff_file(
                            path.clone(),
                            path,
                            DIFF_DELETED,
                            &old_b,
                            &[],
                        ));
                    }
                    TreeChange::Modification {
                        location,
                        previous_entry_mode,
                        previous_id,
                        entry_mode,
                        id,
                    } => {
                        if entry_mode.is_tree() && previous_entry_mode.is_tree() {
                            continue;
                        }
                        let path = bstr_to_string(location.as_bstr());
                        let st = if previous_entry_mode.kind() != entry_mode.kind() {
                            DIFF_TYPE_CHANGED
                        } else {
                            DIFF_MODIFIED
                        };
                        let old_b = read_blob_bytes(&repo, previous_id);
                        let new_b = read_blob_bytes(&repo, id);
                        out.push(compute_diff_file(path.clone(), path, st, &old_b, &new_b));
                    }
                    TreeChange::Rewrite {
                        source_location,
                        source_id,
                        location,
                        id,
                        ..
                    } => {
                        let old_b = read_blob_bytes(&repo, source_id);
                        let new_b = read_blob_bytes(&repo, id);
                        out.push(compute_diff_file(
                            bstr_to_string(source_location.as_bstr()),
                            bstr_to_string(location.as_bstr()),
                            DIFF_RENAMED,
                            &old_b,
                            &new_b,
                        ));
                    }
                }
            }
            out.sort_by(|a, b| a.new_path.cmp(&b.new_path));
            Ok(out)
        }
        1 => {
            let workdir = require_workdir(&repo)?;
            let idx = match repo.open_index() {
                Ok(i) => i,
                Err(_) => return Ok(Vec::new()),
            };
            let status_entries = op_status(git_dir)?;
            let mut out = Vec::new();
            for st in status_entries {
                if st.worktree_state == STATUS_UNCHANGED
                    || st.worktree_state == STATUS_UNTRACKED
                    || st.worktree_state == STATUS_IGNORED
                {
                    continue;
                }
                let old_bytes = idx
                    .entry_by_path(st.path.as_bytes().as_bstr())
                    .map(|e| read_blob_bytes(&repo, e.id))
                    .unwrap_or_default();
                let new_bytes = match validate_rel_path(&st.path)
                    .and_then(|rel| validate_worktree_intermediate_dirs(workdir, &rel))
                {
                    Ok(disk_path) => match std::fs::symlink_metadata(&disk_path) {
                        Ok(meta) if meta.file_type().is_symlink() => {
                            read_symlink_target_bytes(&disk_path).unwrap_or_default()
                        }
                        Ok(meta) if meta.is_file() => {
                            std::fs::read(&disk_path).unwrap_or_default()
                        }
                        Ok(_) | Err(_) => Vec::new(),
                    },
                    Err(_) => Vec::new(),
                };
                let diff_status = match st.worktree_state {
                    STATUS_DELETED => DIFF_DELETED,
                    STATUS_TYPE_CHANGED => DIFF_TYPE_CHANGED,
                    STATUS_RENAMED => DIFF_RENAMED,
                    _ => DIFF_MODIFIED,
                };
                let old_p = if st.old_path.is_empty() {
                    st.path.clone()
                } else {
                    st.old_path
                };
                out.push(compute_diff_file(
                    old_p,
                    st.path,
                    diff_status,
                    &old_bytes,
                    &new_bytes,
                ));
            }
            out.sort_by(|a, b| a.new_path.cmp(&b.new_path));
            Ok(out)
        }
        2 => {
            let _ = require_workdir(&repo)?;
            let head_tree_id = repo
                .head_tree_id()
                .map(|id| id.detach())
                .unwrap_or_else(|_| repo.empty_tree().id);
            let head_idx = repo
                .index_from_tree(&head_tree_id)
                .map_err(|e| BridgeError::io(format!("failed to load HEAD tree index: {e}")))?;
            let work_idx = match repo.open_index() {
                Ok(i) => i,
                Err(_) => return Ok(Vec::new()),
            };
            let mut head_map: BTreeMap<String, (IndexMode, gix::ObjectId)> = BTreeMap::new();
            let hpb = head_idx.path_backing();
            for entry in head_idx.entries() {
                head_map.insert(bstr_to_string(entry.path_in(hpb)), (entry.mode, entry.id));
            }
            let mut work_map: BTreeMap<String, (IndexMode, gix::ObjectId)> = BTreeMap::new();
            let wpb = work_idx.path_backing();
            for entry in work_idx.entries() {
                work_map.insert(bstr_to_string(entry.path_in(wpb)), (entry.mode, entry.id));
            }
            let mut out = Vec::new();
            for (path, (new_mode, new_id)) in &work_map {
                match head_map.get(path) {
                    None => {
                        let new_b = read_blob_bytes(&repo, *new_id);
                        out.push(compute_diff_file(
                            path.clone(),
                            path.clone(),
                            DIFF_ADDED,
                            &[],
                            &new_b,
                        ));
                    }
                    Some((old_mode, old_id)) => {
                        if old_mode != new_mode || old_id != new_id {
                            let st = if old_mode != new_mode {
                                DIFF_TYPE_CHANGED
                            } else {
                                DIFF_MODIFIED
                            };
                            let old_b = read_blob_bytes(&repo, *old_id);
                            let new_b = read_blob_bytes(&repo, *new_id);
                            out.push(compute_diff_file(
                                path.clone(),
                                path.clone(),
                                st,
                                &old_b,
                                &new_b,
                            ));
                        }
                    }
                }
            }
            for (path, (_, old_id)) in &head_map {
                if !work_map.contains_key(path) {
                    let old_b = read_blob_bytes(&repo, *old_id);
                    out.push(compute_diff_file(
                        path.clone(),
                        path.clone(),
                        DIFF_DELETED,
                        &old_b,
                        &[],
                    ));
                }
            }
            out.sort_by(|a, b| a.new_path.cmp(&b.new_path));
            Ok(out)
        }
        other => Err(BridgeError::unsupported(format!(
            "unknown diff scope: {other}"
        ))),
    }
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
    let mut out = Vec::new();
    for info in walk {
        if max_count > 0 && out.len() >= max_count as usize {
            break;
        }
        let info = info.map_err(|e| BridgeError::io(format!("rev walk entry error: {e}")))?;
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
        repo.find_object(oid)
            .map_err(|e| BridgeError::not_found(format!("object not found for '{spec}': {e}")))?
            .peel_to_tree()
            .map_err(|e| BridgeError::not_found(format!("object '{spec}' is not a tree: {e}")))?
    };
    let mut out = Vec::new();
    for entry in tree.iter() {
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

fn upsert_index_entry(
    index: &mut gix_index::File,
    rel: &str,
    stat: IndexStat,
    oid: gix::ObjectId,
    mode: IndexMode,
) {
    let bpath: &BStr = rel.as_bytes().as_bstr();
    index.remove_entries(|_, path, _| path == bpath);
    index.dangerously_push_entry(stat, oid, Flags::empty(), mode, bpath);
}

fn op_stage(git_dir: &str, paths: &[String]) -> Result<(), BridgeError> {
    let repo = open_repo(git_dir)?;
    let workdir = require_workdir(&repo)?;
    let mut index = load_or_create_index(&repo)?;
    for raw in paths {
        let rel = validate_rel_path(raw)?;
        let full = validate_worktree_intermediate_dirs(workdir, &rel)?;
        match std::fs::symlink_metadata(&full) {
            Ok(meta) => {
                if meta.is_dir() {
                    return Err(BridgeError::unsupported(format!(
                        "staging directories directly is unsupported; specify files: {rel}"
                    )));
                }
                let (oid, mode) = if meta.file_type().is_symlink() {
                    let target_vec = read_symlink_target_bytes(&full).map_err(|e| {
                        BridgeError::io(format!("failed to read symlink '{rel}': {e}"))
                    })?;
                    let id = repo
                        .write_blob(&target_vec)
                        .map_err(|e| BridgeError::io(format!("failed to write symlink blob: {e}")))?
                        .detach();
                    (id, IndexMode::SYMLINK)
                } else {
                    let bytes = std::fs::read(&full)
                        .map_err(|e| BridgeError::io(format!("failed to read '{rel}': {e}")))?;
                    let id = repo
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
                    let m = if is_exec {
                        IndexMode::FILE_EXECUTABLE
                    } else {
                        IndexMode::FILE
                    };
                    (id, m)
                };
                let stat = gix_index::fs::Metadata::from_path_no_follow(&full)
                    .ok()
                    .and_then(|m| IndexStat::from_fs(&m).ok())
                    .unwrap_or_default();
                upsert_index_entry(&mut index, &rel, stat, oid, mode);
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let bpath: &BStr = rel.as_bytes().as_bstr();
                let existed = {
                    let pb = index.path_backing();
                    index.entries().iter().any(|e| e.path_in(pb) == bpath)
                };
                if !existed {
                    return Err(BridgeError::not_found(format!(
                        "path not found on disk or in index: {rel}"
                    )));
                }
                index.remove_entries(|_, path, _| path == bpath);
            }
            Err(e) => {
                return Err(BridgeError::io(format!("failed to stat '{rel}': {e}")));
            }
        }
    }
    write_index_file(&repo, &mut index)
}

fn op_unstage(git_dir: &str, paths: &[String]) -> Result<(), BridgeError> {
    let repo = open_repo(git_dir)?;
    let _ = require_workdir(&repo)?;
    let mut index = load_or_create_index(&repo)?;
    let head_tree = repo.head_tree().ok();
    for raw in paths {
        let rel = validate_rel_path(raw)?;
        let bpath: &BStr = rel.as_bytes().as_bstr();
        index.remove_entries(|_, path, _| path == bpath);
        if let Some(tree) = &head_tree
            && let Ok(Some(entry)) = tree.lookup_entry_by_path(Path::new(&rel))
        {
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
                bpath,
            );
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
        let name = proxy.id().map(bstr_to_string).unwrap_or_default();
        let wt_git_dir = path_to_string(proxy.git_dir());
        let wt_work_dir = proxy.base().map(|p| path_to_string(&p)).unwrap_or_default();
        let is_locked = proxy.is_locked();
        let lock_reason = proxy
            .lock_reason()
            .map(|b| bstr_to_string(b.as_bstr()))
            .unwrap_or_default();
        let is_prunable = proxy.is_prunable();
        let (head_oid, head_ref) =
            match gix::open_opts(proxy.git_dir(), gix::open::Options::isolated()) {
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
