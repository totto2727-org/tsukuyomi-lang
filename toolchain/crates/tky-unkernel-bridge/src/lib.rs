//! Standalone `unkernel-rs` C ABI bridge for Tsukuyomi / Sandbox VM.
//!
//! Provides deterministic EROFS + `.ukram` live RAM snapshot caching, snapshot save/load,
//! fast VM cloning via `kw_resume`, structured `exec`, and binary-safe single-file transfer
//! via GNU `tar` over `kwtty`.
//!
//! All `const char*` return values point to a thread-local NUL-terminated JSON buffer owned
//! by this bridge; callers must never free them and each call on the same thread overwrites
//! the previous result.

use aws_lc_rs::digest;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use serde::{Deserialize, Serialize};
use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap};
use std::ffi::{CStr, CString};
use std::fs::{self, File, OpenOptions};
use std::io::Read;
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use unkernel_rs::{DEFAULT_UNKERNEL_VERSION, ExecOptions, RamSnapshot, Vm, VmConfig};

const CACHE_SCHEMA_VERSION: &str = "caseyard-unkernel-v1";
const DEFAULT_FLAKE_REF: &str =
    "github:totto2727-org/unkernel-nixos/a42037596628c8487d413bf12d46b7b68cbb2034";
const DEFAULT_FLAKE_ATTR: &str = "nixos-kw-init-slim";
const DEFAULT_EXEC_TIMEOUT_MS: u64 = 60_000;
const READINESS_TIMEOUT_MS: u64 = 15_000;
const DEFAULT_MEMORY_MIB: u32 = 128;
const DEFAULT_CPUS: u32 = 1;
const DEFAULT_LOAD_MAX_MEMORY_MIB: u32 = 256;
const DEFAULT_LOAD_MAX_CPUS: u32 = 4;
const DEFAULT_USER: &str = "user";
const DEFAULT_HOME: &str = "/home/user";
const REGULAR_FILE_MODE: u32 = 0o644;
const MAX_EXEC_BUFFER_BYTES: usize = 64 << 20;

thread_local! {
    static LAST_RESULT: RefCell<CString> = RefCell::new(CString::default());
}

fn set_last_result(msg: &str) -> *const c_char {
    let clean = msg.replace('\0', " ");
    let cstr = CString::new(clean).unwrap_or_default();
    LAST_RESULT.with(|cell| {
        let mut slot = cell.borrow_mut();
        *slot = cstr;
        slot.as_ptr()
    })
}

fn set_json_result<T: Serialize>(value: &T) -> *const c_char {
    match serde_json::to_string(value) {
        Ok(json) => set_last_result(&json),
        Err(err) => set_error_result(&format!("failed to serialize bridge response: {err}")),
    }
}

fn set_error_result(error: &str) -> *const c_char {
    let resp = ErrorResponse { ok: false, error };
    let fallback = r#"{"ok":false,"error":"failed to serialize error response"}"#;
    let json = serde_json::to_string(&resp).unwrap_or_else(|_| fallback.to_string());
    set_last_result(&json)
}

unsafe fn read_cstr(ptr: *const c_char, name: &str) -> Result<String, String> {
    if ptr.is_null() {
        return Err(format!("null pointer argument: {name}"));
    }
    let cstr = unsafe { CStr::from_ptr(ptr) };
    cstr.to_str()
        .map(ToOwned::to_owned)
        .map_err(|err| format!("invalid UTF-8 in {name}: {err}"))
}

struct PreparedSnapshot {
    snapshot: RamSnapshot,
    default_user: String,
    default_home: String,
}

struct VmEntry {
    vm: Vm,
    default_user: String,
    default_home: String,
}

#[derive(Default)]
struct Registry {
    snapshots: HashMap<i64, Arc<PreparedSnapshot>>,
    vms: HashMap<i64, Arc<VmEntry>>,
}

static REGISTRY: OnceLock<Mutex<Registry>> = OnceLock::new();
static NEXT_HANDLE_ID: AtomicI64 = AtomicI64::new(1);

fn registry() -> &'static Mutex<Registry> {
    REGISTRY.get_or_init(|| Mutex::new(Registry::default()))
}

fn next_handle_id() -> i64 {
    NEXT_HANDLE_ID.fetch_add(1, Ordering::Relaxed)
}

fn lock_registry() -> Result<std::sync::MutexGuard<'static, Registry>, String> {
    registry()
        .lock()
        .map_err(|_| "bridge registry lock poisoned".to_string())
}

fn get_snapshot(snapshot_id: i64) -> Result<Arc<PreparedSnapshot>, String> {
    let reg = lock_registry()?;
    reg.snapshots
        .get(&snapshot_id)
        .cloned()
        .ok_or_else(|| format!("unknown snapshot handle: {snapshot_id}"))
}

fn get_vm(vm_id: i64) -> Result<Arc<VmEntry>, String> {
    let reg = lock_registry()?;
    reg.vms
        .get(&vm_id)
        .cloned()
        .ok_or_else(|| format!("unknown vm handle: {vm_id}"))
}

#[derive(Serialize)]
struct OkResponse {
    ok: bool,
}

#[derive(Serialize)]
struct ErrorResponse<'a> {
    ok: bool,
    error: &'a str,
}

#[derive(Serialize)]
struct HashResponse {
    ok: bool,
    hash: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PrepareSnapshotRequest {
    distro_file: Option<String>,
    flake_ref: Option<String>,
    flake_attr: Option<String>,
    cache_dir: Option<String>,
    unkernel_cache_dir: Option<String>,
    memory_mib: Option<u32>,
    cpus: Option<u32>,
    default_user: Option<String>,
    default_home: Option<String>,
    offline: Option<bool>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct PrepareSnapshotResponse {
    ok: bool,
    snapshot_id: i64,
    erofs_hash: String,
    snapshot_hash: String,
    erofs_path: String,
    snapshot_path: String,
    erofs_cache_hit: bool,
    snapshot_cache_hit: bool,
    saved_bytes: usize,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SnapshotLoadRequest {
    snapshot_path: String,
    distro_file: Option<String>,
    memory_mib: Option<u32>,
    cpus: Option<u32>,
    default_user: Option<String>,
    default_home: Option<String>,
    offline: Option<bool>,
    unkernel_cache_dir: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SnapshotLoadResponse {
    ok: bool,
    snapshot_id: i64,
    saved_bytes: usize,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct VmCloneResponse {
    ok: bool,
    vm_id: i64,
    restore_ms: u64,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct VmExecRequest {
    args: Vec<String>,
    env: Option<BTreeMap<String, String>>,
    env_entries: Option<Vec<String>>,
    cwd: Option<String>,
    user: Option<String>,
    stdin_base64: Option<String>,
    timeout_ms: Option<u64>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct VmExecResponse {
    ok: bool,
    exit_code: i32,
    signal: Option<i32>,
    stdout_base64: String,
    stderr_base64: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct VmReadFileResponse {
    ok: bool,
    bytes_base64: String,
}

// Use the shared provider's streaming API for files and multipart cache keys.
fn digest_hex(value: digest::Digest) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(64);
    for &b in value.as_ref() {
        out.push(HEX[usize::from(b >> 4)] as char);
        out.push(HEX[usize::from(b & 15)] as char);
    }
    out
}

fn sha256_str_hex(input: &str) -> String {
    digest_hex(digest::digest(&digest::SHA256, input.as_bytes()))
}

fn hash_file(path: &Path) -> Result<String, String> {
    let mut file =
        File::open(path).map_err(|err| format!("failed to open {}: {err}", path.display()))?;
    let mut hasher = digest::Context::new(&digest::SHA256);
    let mut buf = vec![0u8; 64 * 1024];
    loop {
        let read = file
            .read(&mut buf)
            .map_err(|err| format!("failed to read {}: {err}", path.display()))?;
        if read == 0 {
            break;
        }
        hasher.update(&buf[..read]);
    }
    Ok(digest_hex(hasher.finish()))
}

fn default_cache_dir() -> PathBuf {
    if let Ok(path) = std::env::var("CASEYARD_UNKERNEL_CACHE_DIR")
        && !path.is_empty()
    {
        return PathBuf::from(path);
    }
    if let Ok(xdg) = std::env::var("XDG_CACHE_HOME")
        && !xdg.is_empty()
    {
        return PathBuf::from(xdg).join("caseyard-unkernel");
    }
    if let Ok(home) = std::env::var("HOME")
        && !home.is_empty()
    {
        return PathBuf::from(home).join(".cache").join("caseyard-unkernel");
    }
    std::env::temp_dir().join("caseyard-unkernel")
}

fn hash_flake_ref(flake_ref: &str, attr: &str) -> String {
    let mut hasher = digest::Context::new(&digest::SHA256);
    hasher.update(CACHE_SCHEMA_VERSION.as_bytes());
    hasher.update(b"\0flake-ref\0");
    hasher.update(std::env::consts::ARCH.as_bytes());
    hasher.update(b"-");
    hasher.update(std::env::consts::OS.as_bytes());
    hasher.update(b"\0");
    hasher.update(flake_ref.as_bytes());
    hasher.update(b"\0");
    hasher.update(attr.as_bytes());
    digest_hex(hasher.finish())
}

fn hash_snapshot_key(
    erofs_hash: &str,
    unkernel_version: &str,
    memory_mib: u32,
    cpus: u32,
    default_user: &str,
    default_home: &str,
) -> String {
    let mut hasher = digest::Context::new(&digest::SHA256);
    hasher.update(CACHE_SCHEMA_VERSION.as_bytes());
    hasher.update(b"\0snapshot\0");
    hasher.update(erofs_hash.as_bytes());
    hasher.update(b"\0");
    hasher.update(unkernel_version.as_bytes());
    hasher.update(b"\0");
    hasher.update(&memory_mib.to_le_bytes());
    hasher.update(&cpus.to_le_bytes());
    hasher.update(default_user.as_bytes());
    hasher.update(b"\0");
    hasher.update(default_home.as_bytes());
    hasher.update(b"\0");
    hasher.update(std::env::consts::ARCH.as_bytes());
    hasher.update(b"-");
    hasher.update(std::env::consts::OS.as_bytes());
    digest_hex(hasher.finish())
}

struct LockGuard(File);

impl Drop for LockGuard {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

fn acquire_lock(cache_dir: &Path, key: &str) -> Result<LockGuard, String> {
    let lock_dir = cache_dir.join("locks");
    fs::create_dir_all(&lock_dir)
        .map_err(|err| format!("failed to create lock dir {}: {err}", lock_dir.display()))?;
    let lock_path = lock_dir.join(format!("{key}.lock"));
    let file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .map_err(|err| format!("failed to open lock file {}: {err}", lock_path.display()))?;
    file.lock()
        .map_err(|err| format!("failed to lock {}: {err}", lock_path.display()))?;
    Ok(LockGuard(file))
}

fn temp_sibling_path(target: &Path) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |dur| dur.as_nanos());
    let pid = std::process::id();
    let name = target
        .file_name()
        .map_or_else(|| "tmp".to_string(), |n| n.to_string_lossy().into_owned());
    target.with_file_name(format!(".{name}.{pid}.{nanos}.tmp"))
}

fn atomic_copy_file(src: &Path, dst: &Path) -> Result<(), String> {
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)
            .map_err(|err| format!("failed to create {}: {err}", parent.display()))?;
    }
    let tmp = temp_sibling_path(dst);
    if let Err(err) = fs::copy(src, &tmp) {
        let _ = fs::remove_file(&tmp);
        return Err(format!(
            "failed to copy {} to {}: {err}",
            src.display(),
            tmp.display()
        ));
    }
    if let Ok(file) = File::open(&tmp) {
        let _ = file.sync_all();
    }
    if let Err(err) = fs::rename(&tmp, dst) {
        let _ = fs::remove_file(&tmp);
        return Err(format!(
            "failed to rename {} to {}: {err}",
            tmp.display(),
            dst.display()
        ));
    }
    Ok(())
}

fn build_installable_erofs(
    installable: &str,
    target_path: &Path,
    offline: bool,
) -> Result<(), String> {
    let mut cmd = Command::new("nix");
    cmd.args([
        "build",
        "--no-link",
        "--no-update-lock-file",
        "--print-out-paths",
    ]);
    if offline {
        cmd.arg("--offline");
    }
    cmd.arg("--").arg(installable);
    let output = cmd
        .output()
        .map_err(|err| format!("failed to invoke nix build: {err}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!(
            "nix build {installable} exited with {}: {}",
            output.status,
            stderr.trim()
        ));
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    let out_dir = stdout
        .lines()
        .find(|line| !line.trim().is_empty())
        .map(|line| PathBuf::from(line.trim()))
        .ok_or_else(|| "nix build returned no output path".to_string())?;

    let built_erofs = if out_dir.is_file() {
        out_dir
    } else {
        out_dir.join("nixos.erofs")
    };
    if !built_erofs.is_file() {
        return Err(format!("expected EROFS image at {}", built_erofs.display()));
    }

    atomic_copy_file(&built_erofs, target_path)
}

fn build_warm_snapshot(
    cfg: &VmConfig,
    snapshot_path: &Path,
    default_user: &str,
    default_home: &str,
) -> Result<RamSnapshot, String> {
    let vm = Vm::boot(cfg.clone()).map_err(|err| format!("warmup boot failed: {err:#}"))?;

    let mut env = BTreeMap::new();
    env.insert("HOME".to_string(), default_home.to_string());
    let ready_opts = ExecOptions {
        program: "id".to_string(),
        args: vec!["-u".to_string()],
        cwd: Some(default_home.to_string()),
        user: Some(default_user.to_string()),
        env,
        stdin: None,
        timeout_ms: Some(READINESS_TIMEOUT_MS),
        max_buffer_bytes: Some(1024 * 1024),
    };

    let ready = vm.exec(&ready_opts);
    match ready {
        Ok(res) if res.exit_code == Some(0) => {}
        Ok(res) => {
            vm.shutdown();
            return Err(format!(
                "warmup readiness failed (exit {:?}, signal {:?}): {}",
                res.exit_code,
                res.signal,
                res.stderr_lossy()
            ));
        }
        Err(err) => {
            vm.shutdown();
            return Err(format!("warmup readiness exec failed: {err:#}"));
        }
    }

    let ram = match vm.ram_snapshot() {
        Ok(snap) => snap,
        Err(err) => {
            vm.shutdown();
            return Err(format!("live RAM snapshot capture failed: {err:#}"));
        }
    };
    vm.shutdown();

    let Some(parent) = snapshot_path.parent() else {
        return Err(format!(
            "invalid snapshot path: {}",
            snapshot_path.display()
        ));
    };
    fs::create_dir_all(parent)
        .map_err(|err| format!("failed to create {}: {err}", parent.display()))?;
    let tmp_path = temp_sibling_path(snapshot_path);
    if let Err(err) = ram.save(&tmp_path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("failed to save .ukram snapshot: {err:#}"));
    }
    if let Ok(file) = File::open(&tmp_path) {
        let _ = file.sync_all();
    }
    if let Err(err) = fs::rename(&tmp_path, snapshot_path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!(
            "failed to rename {} to {}: {err}",
            tmp_path.display(),
            snapshot_path.display()
        ));
    }
    Ok(ram)
}

fn prepare_snapshot_impl(req: PrepareSnapshotRequest) -> Result<PrepareSnapshotResponse, String> {
    let cache_dir = req.cache_dir.map_or_else(default_cache_dir, PathBuf::from);
    let memory_mib = req.memory_mib.unwrap_or(DEFAULT_MEMORY_MIB);
    let cpus = req.cpus.unwrap_or(DEFAULT_CPUS);
    let default_user = req.default_user.unwrap_or_else(|| DEFAULT_USER.to_string());
    let default_home = req.default_home.unwrap_or_else(|| DEFAULT_HOME.to_string());
    let offline = req.offline.unwrap_or(false);
    let unkernel_cache_dir = req.unkernel_cache_dir.map(PathBuf::from);

    let (erofs_hash, erofs_path, erofs_cache_hit) = if let Some(distro_file) = req.distro_file {
        let path = PathBuf::from(distro_file);
        let hash = hash_file(&path)?;
        (hash, path, true)
    } else {
        let flake_ref = req
            .flake_ref
            .unwrap_or_else(|| DEFAULT_FLAKE_REF.to_string());
        let flake_attr = req
            .flake_attr
            .unwrap_or_else(|| DEFAULT_FLAKE_ATTR.to_string());
        let hash = hash_flake_ref(&flake_ref, &flake_attr);
        let cached_path = cache_dir.join("images").join(&hash).join("nixos.erofs");
        if cached_path.is_file() {
            (hash, cached_path, true)
        } else {
            let _lock = acquire_lock(&cache_dir, &format!("erofs-{hash}"))?;
            if cached_path.is_file() {
                (hash, cached_path, true)
            } else {
                let installable = format!("{flake_ref}#{flake_attr}");
                build_installable_erofs(&installable, &cached_path, offline)?;
                (hash, cached_path, false)
            }
        }
    };

    let cfg = VmConfig {
        memory_mib,
        cpus,
        distro: None,
        distro_file: Some(erofs_path.clone()),
        cache_dir: unkernel_cache_dir,
        offline,
        ..VmConfig::default()
    };

    let snapshot_hash = hash_snapshot_key(
        &erofs_hash,
        DEFAULT_UNKERNEL_VERSION,
        memory_mib,
        cpus,
        &default_user,
        &default_home,
    );
    let snapshot_path = cache_dir
        .join("snapshots")
        .join(&snapshot_hash)
        .join("warm.ukram");

    let (snapshot, snapshot_cache_hit) = if snapshot_path.is_file() {
        match RamSnapshot::load_with_config(&snapshot_path, &cfg) {
            Ok(snap) => (snap, true),
            Err(_) => {
                let _lock = acquire_lock(&cache_dir, &format!("snap-{snapshot_hash}"))?;
                let _ = fs::remove_file(&snapshot_path);
                let snap = build_warm_snapshot(&cfg, &snapshot_path, &default_user, &default_home)?;
                (snap, false)
            }
        }
    } else {
        let _lock = acquire_lock(&cache_dir, &format!("snap-{snapshot_hash}"))?;
        if snapshot_path.is_file() {
            match RamSnapshot::load_with_config(&snapshot_path, &cfg) {
                Ok(snap) => (snap, true),
                Err(_) => {
                    let _ = fs::remove_file(&snapshot_path);
                    let snap =
                        build_warm_snapshot(&cfg, &snapshot_path, &default_user, &default_home)?;
                    (snap, false)
                }
            }
        } else {
            let snap = build_warm_snapshot(&cfg, &snapshot_path, &default_user, &default_home)?;
            (snap, false)
        }
    };

    let saved_bytes = snapshot.saved_bytes();
    let snapshot_id = next_handle_id();
    let entry = Arc::new(PreparedSnapshot {
        snapshot,
        default_user,
        default_home,
    });
    lock_registry()?.snapshots.insert(snapshot_id, entry);

    Ok(PrepareSnapshotResponse {
        ok: true,
        snapshot_id,
        erofs_hash,
        snapshot_hash,
        erofs_path: erofs_path.to_string_lossy().into_owned(),
        snapshot_path: snapshot_path.to_string_lossy().into_owned(),
        erofs_cache_hit,
        snapshot_cache_hit,
        saved_bytes,
    })
}

fn snapshot_load_impl(req: SnapshotLoadRequest) -> Result<SnapshotLoadResponse, String> {
    let has_overrides = req.distro_file.is_some()
        || req.memory_mib.is_some()
        || req.cpus.is_some()
        || req.offline.is_some()
        || req.unkernel_cache_dir.is_some();

    let snapshot = if has_overrides {
        let default_cfg = VmConfig::default();
        let distro = if req.distro_file.is_some() {
            None
        } else {
            default_cfg.distro
        };
        let cfg = VmConfig {
            memory_mib: req.memory_mib.unwrap_or(DEFAULT_LOAD_MAX_MEMORY_MIB),
            cpus: req.cpus.unwrap_or(DEFAULT_LOAD_MAX_CPUS),
            distro,
            distro_file: req.distro_file.map(PathBuf::from),
            cache_dir: req.unkernel_cache_dir.map(PathBuf::from),
            offline: req.offline.unwrap_or(true),
            ..VmConfig::default()
        };
        RamSnapshot::load_with_config(&req.snapshot_path, &cfg)
            .map_err(|err| format!("failed to load snapshot {}: {err:#}", req.snapshot_path))?
    } else {
        RamSnapshot::load(&req.snapshot_path)
            .map_err(|err| format!("failed to load snapshot {}: {err:#}", req.snapshot_path))?
    };

    let saved_bytes = snapshot.saved_bytes();
    let default_user = req.default_user.unwrap_or_else(|| DEFAULT_USER.to_string());
    let default_home = req.default_home.unwrap_or_else(|| DEFAULT_HOME.to_string());

    let snapshot_id = next_handle_id();
    let entry = Arc::new(PreparedSnapshot {
        snapshot,
        default_user,
        default_home,
    });
    lock_registry()?.snapshots.insert(snapshot_id, entry);

    Ok(SnapshotLoadResponse {
        ok: true,
        snapshot_id,
        saved_bytes,
    })
}

fn build_exec_options(
    default_user: &str,
    default_home: &str,
    req: VmExecRequest,
) -> Result<ExecOptions, String> {
    let target_user = req.user.as_deref().unwrap_or(default_user);
    let mut env = BTreeMap::new();
    if target_user == default_user {
        env.insert("HOME".to_string(), default_home.to_owned());
    }
    if let Some(map) = req.env {
        env.extend(map);
    }
    if let Some(entries) = req.env_entries {
        for item in entries {
            let (key, value) = item
                .split_once('=')
                .ok_or_else(|| "environment entry must use NAME=value".to_string())?;
            env.insert(key.to_string(), value.to_string());
        }
    }

    let stdin = match req.stdin_base64 {
        Some(encoded) => Some(
            BASE64_STANDARD
                .decode(encoded.as_bytes())
                .map_err(|err| format!("invalid stdinBase64: {err}"))?,
        ),
        None => None,
    };

    let mut args = req.args.into_iter();
    let program = args.next().unwrap_or_default();

    Ok(ExecOptions {
        program,
        args: args.collect(),
        cwd: Some(req.cwd.unwrap_or_else(|| default_home.to_owned())),
        user: Some(req.user.unwrap_or_else(|| default_user.to_owned())),
        env,
        stdin,
        timeout_ms: Some(req.timeout_ms.unwrap_or(DEFAULT_EXEC_TIMEOUT_MS)),
        max_buffer_bytes: Some(MAX_EXEC_BUFFER_BYTES),
    })
}

fn vm_exec_impl(vm_id: i64, req: VmExecRequest) -> Result<VmExecResponse, String> {
    let entry = get_vm(vm_id)?;
    let opts = build_exec_options(&entry.default_user, &entry.default_home, req)?;
    let result = entry
        .vm
        .exec(&opts)
        .map_err(|err| format!("guest exec failed: {err:#}"))?;

    let exit_code = match (result.exit_code, result.signal) {
        (Some(code), _) => code,
        (None, Some(sig)) => 128 + sig,
        (None, None) => return Err("guest process ended without exit code or signal".to_string()),
    };

    Ok(VmExecResponse {
        ok: true,
        exit_code,
        signal: result.signal,
        stdout_base64: BASE64_STANDARD.encode(&result.stdout),
        stderr_base64: BASE64_STANDARD.encode(&result.stderr),
    })
}

fn split_file_path(path: &str) -> Result<(String, String), String> {
    if path.ends_with('/') {
        return Err("expected a file path".to_string());
    }
    let p = Path::new(path);
    let name = p
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .filter(|n| !n.is_empty() && n != "." && n != "..")
        .ok_or_else(|| "expected a file path".to_string())?;
    let directory = p
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .map_or_else(|| ".".to_string(), |d| d.to_string_lossy().into_owned());
    Ok((directory, name))
}

fn build_single_file_tar(name: &str, bytes: &[u8], mode: u32) -> Result<Vec<u8>, String> {
    let mut builder = tar::Builder::new(Vec::new());
    let mut header = tar::Header::new_gnu();
    header.set_size(bytes.len() as u64);
    header.set_mode(mode);
    header.set_entry_type(tar::EntryType::Regular);
    header.set_cksum();
    builder
        .append_data(&mut header, Path::new(name), bytes)
        .map_err(|err| format!("failed to append tar entry {name}: {err}"))?;
    builder
        .into_inner()
        .map_err(|err| format!("failed to finalize tar archive: {err}"))
}

fn extract_single_regular_file(archive_bytes: &[u8]) -> Result<Vec<u8>, String> {
    let mut archive = tar::Archive::new(archive_bytes);
    let mut found: Option<Vec<u8>> = None;
    let entries = archive
        .entries()
        .map_err(|err| format!("invalid tar archive: {err}"))?;
    for entry_res in entries {
        let mut entry = entry_res.map_err(|err| format!("invalid tar entry: {err}"))?;
        if entry.header().entry_type() != tar::EntryType::Regular || found.is_some() {
            return Err("expected one regular file".to_string());
        }
        let mut buf = Vec::new();
        entry
            .read_to_end(&mut buf)
            .map_err(|err| format!("failed to read tar entry: {err}"))?;
        found = Some(buf);
    }
    found.ok_or_else(|| "expected one regular file".to_string())
}

fn resolve_file_mode(mode: i64) -> Result<u32, String> {
    if mode <= 0 {
        return Ok(REGULAR_FILE_MODE);
    }
    u32::try_from(mode).map_err(|_| format!("file mode out of range: {mode}"))
}

fn vm_write_file_bytes(vm_id: i64, path: &str, bytes: &[u8], mode: i64) -> Result<(), String> {
    let entry = get_vm(vm_id)?;
    let (directory, name) = split_file_path(path)?;
    let file_mode = resolve_file_mode(mode)?;
    let archive = build_single_file_tar(&name, bytes, file_mode)?;

    run_guest_tar(&entry, directory, TarOperation::Write(archive)).map(|_| ())
}

fn vm_read_file_bytes(vm_id: i64, path: &str) -> Result<Vec<u8>, String> {
    let entry = get_vm(vm_id)?;
    let (directory, name) = split_file_path(path)?;
    let archive = run_guest_tar(&entry, directory, TarOperation::Read(name))?;
    extract_single_regular_file(&archive)
}

enum TarOperation {
    Read(String),
    Write(Vec<u8>),
}

fn run_guest_tar(
    entry: &VmEntry,
    directory: String,
    operation: TarOperation,
) -> Result<Vec<u8>, String> {
    let (action, args, stdin) = match operation {
        TarOperation::Read(name) => (
            "read",
            vec![
                "-c".into(),
                "--no-recursion".into(),
                "-f".into(),
                "-".into(),
                "-C".into(),
                directory,
                "--".into(),
                name,
            ],
            None,
        ),
        TarOperation::Write(archive) => (
            "write",
            vec![
                "-x".into(),
                "-p".into(),
                "--no-same-owner".into(),
                "-f".into(),
                "-".into(),
                "-C".into(),
                directory,
            ],
            Some(archive),
        ),
    };
    let opts = ExecOptions {
        program: "tar".to_string(),
        args,
        cwd: Some(entry.default_home.clone()),
        user: Some(entry.default_user.clone()),
        env: BTreeMap::from([("HOME".to_string(), entry.default_home.clone())]),
        stdin,
        timeout_ms: Some(DEFAULT_EXEC_TIMEOUT_MS),
        max_buffer_bytes: Some(MAX_EXEC_BUFFER_BYTES),
    };
    let result = entry
        .vm
        .exec(&opts)
        .map_err(|err| format!("guest file {action} exec failed: {err:#}"))?;
    if result.exit_code != Some(0) {
        return Err(format!(
            "guest file {action} failed (exit {:?}, signal {:?}): {}",
            result.exit_code,
            result.signal,
            result.stderr_lossy()
        ));
    }
    Ok(result.stdout)
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_prepare_snapshot(req_json: *const c_char) -> *const c_char {
    let json = match unsafe { read_cstr(req_json, "req_json") } {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    let req: PrepareSnapshotRequest = match serde_json::from_str(&json) {
        Ok(r) => r,
        Err(err) => return set_error_result(&format!("invalid prepare_snapshot JSON: {err}")),
    };
    match prepare_snapshot_impl(req) {
        Ok(resp) => set_json_result(&resp),
        Err(err) => set_error_result(&err),
    }
}

/// # Safety
/// `path` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_snapshot_save(
    snapshot_id: i64,
    path: *const c_char,
) -> *const c_char {
    let path_str = match unsafe { read_cstr(path, "path") } {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    let entry = match get_snapshot(snapshot_id) {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    match entry.snapshot.save(&path_str) {
        Ok(()) => set_json_result(&OkResponse { ok: true }),
        Err(err) => set_error_result(&format!("failed to save snapshot {path_str}: {err:#}")),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_snapshot_load(req_json: *const c_char) -> *const c_char {
    let json = match unsafe { read_cstr(req_json, "req_json") } {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    let req: SnapshotLoadRequest = match serde_json::from_str(&json) {
        Ok(r) => r,
        Err(err) => return set_error_result(&format!("invalid snapshot_load JSON: {err}")),
    };
    match snapshot_load_impl(req) {
        Ok(resp) => set_json_result(&resp),
        Err(err) => set_error_result(&err),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_unkernel_snapshot_free(snapshot_id: i64) -> i64 {
    if let Ok(mut reg) = lock_registry() {
        let _ = reg.snapshots.remove(&snapshot_id);
    }
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_unkernel_vm_clone(snapshot_id: i64) -> *const c_char {
    let snap = match get_snapshot(snapshot_id) {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    let start = Instant::now();
    let vm = match snap.snapshot.restore(None, None) {
        Ok(vm) => vm,
        Err(err) => return set_error_result(&format!("RAM snapshot restore failed: {err:#}")),
    };
    let restore_ms = u64::try_from(start.elapsed().as_millis()).unwrap_or(u64::MAX);
    let vm_id = next_handle_id();
    let entry = Arc::new(VmEntry {
        vm,
        default_user: snap.default_user.clone(),
        default_home: snap.default_home.clone(),
    });
    match lock_registry() {
        Ok(mut reg) => {
            reg.vms.insert(vm_id, entry);
        }
        Err(err) => {
            entry.vm.shutdown();
            return set_error_result(&err);
        }
    }
    set_json_result(&VmCloneResponse {
        ok: true,
        vm_id,
        restore_ms,
    })
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_vm_exec(
    vm_id: i64,
    req_json: *const c_char,
) -> *const c_char {
    let json = match unsafe { read_cstr(req_json, "req_json") } {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    let req: VmExecRequest = match serde_json::from_str(&json) {
        Ok(r) => r,
        Err(err) => return set_error_result(&format!("invalid vm_exec JSON: {err}")),
    };
    match vm_exec_impl(vm_id, req) {
        Ok(resp) => set_json_result(&resp),
        Err(err) => set_error_result(&err),
    }
}

/// # Safety
/// `path` and `content_base64` must be valid NUL-terminated UTF-8 C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_vm_write_file(
    vm_id: i64,
    path: *const c_char,
    content_base64: *const c_char,
    mode: i64,
) -> *const c_char {
    let path_str = match unsafe { read_cstr(path, "path") } {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    let content_b64 = match unsafe { read_cstr(content_base64, "content_base64") } {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    let bytes = match BASE64_STANDARD.decode(content_b64.as_bytes()) {
        Ok(b) => b,
        Err(err) => return set_error_result(&format!("invalid contentBase64: {err}")),
    };
    match vm_write_file_bytes(vm_id, &path_str, &bytes, mode) {
        Ok(()) => set_json_result(&OkResponse { ok: true }),
        Err(err) => set_error_result(&err),
    }
}

/// # Safety
/// `guest_path` and `host_path` must be valid NUL-terminated UTF-8 C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_vm_write_host_file(
    vm_id: i64,
    guest_path: *const c_char,
    host_path: *const c_char,
    mode: i64,
) -> *const c_char {
    let guest_path_str = match unsafe { read_cstr(guest_path, "guest_path") } {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    let host_path_str = match unsafe { read_cstr(host_path, "host_path") } {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    let bytes = match fs::read(&host_path_str) {
        Ok(b) => b,
        Err(err) => {
            return set_error_result(&format!("failed to read host file {host_path_str}: {err}"));
        }
    };
    match vm_write_file_bytes(vm_id, &guest_path_str, &bytes, mode) {
        Ok(()) => set_json_result(&OkResponse { ok: true }),
        Err(err) => set_error_result(&err),
    }
}

/// # Safety
/// `path` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_vm_read_file(
    vm_id: i64,
    path: *const c_char,
) -> *const c_char {
    let path_str = match unsafe { read_cstr(path, "path") } {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    match vm_read_file_bytes(vm_id, &path_str) {
        Ok(bytes) => set_json_result(&VmReadFileResponse {
            ok: true,
            bytes_base64: BASE64_STANDARD.encode(&bytes),
        }),
        Err(err) => set_error_result(&err),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_unkernel_vm_destroy(vm_id: i64) -> i64 {
    let removed = match lock_registry() {
        Ok(mut reg) => reg.vms.remove(&vm_id),
        Err(_) => None,
    };
    if let Some(entry) = removed {
        entry.vm.shutdown();
    }
    0
}

/// # Safety
/// `input` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_sha256_str(input: *const c_char) -> *const c_char {
    let s = match unsafe { read_cstr(input, "input") } {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    set_json_result(&HashResponse {
        ok: true,
        hash: sha256_str_hex(&s),
    })
}

/// # Safety
/// `path` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_sha256_file(path: *const c_char) -> *const c_char {
    let path_str = match unsafe { read_cstr(path, "path") } {
        Ok(s) => s,
        Err(err) => return set_error_result(&err),
    };
    match hash_file(Path::new(&path_str)) {
        Ok(hash) => set_json_result(&HashResponse { ok: true, hash }),
        Err(err) => set_error_result(&err),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn read_result(ptr: *const c_char) -> Value {
        let s = unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .expect("UTF-8 bridge JSON");
        serde_json::from_str(s).unwrap_or_else(|err| panic!("invalid JSON {s:?}: {err}"))
    }

    fn make_temp_dir(label: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let dir = std::env::temp_dir().join(format!(
            "tky_unkernel_bridge_{label}_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    #[cfg(feature = "e2e")]
    fn find_erofs() -> PathBuf {
        if let Ok(path) = std::env::var("CASEYARD_UNKERNEL_EROFS")
            && !path.is_empty()
        {
            let p = PathBuf::from(path);
            if p.is_file() {
                return p;
            }
        }
        let entries = fs::read_dir("/nix/store").expect("read /nix/store");
        let mut candidates = Vec::new();
        for entry in entries.flatten() {
            let name = entry.file_name();
            let s = name.to_string_lossy();
            if s.ends_with("-unkernel-nixos-kw-init-slim-erofs") {
                let candidate = entry.path().join("nixos.erofs");
                if candidate.is_file() {
                    candidates.push(candidate);
                }
            }
        }
        candidates.sort();
        candidates
            .into_iter()
            .next()
            .expect("no nixos.erofs found; set CASEYARD_UNKERNEL_EROFS")
    }

    #[test]
    fn tar_roundtrip_preserves_binary_bytes_and_rejects_non_regular() {
        let payload = b"\x00\x01hello\x00world\xfe\xff\r\n\x00".to_vec();
        let archive = build_single_file_tar("bin.dat", &payload, 0o751).expect("build tar");
        let decoded = extract_single_regular_file(&archive).expect("extract tar");
        assert_eq!(decoded, payload);

        let mut dir_builder = tar::Builder::new(Vec::new());
        let mut dir_hdr = tar::Header::new_gnu();
        dir_hdr.set_entry_type(tar::EntryType::Directory);
        dir_hdr.set_size(0);
        dir_hdr.set_mode(0o755);
        dir_hdr.set_cksum();
        dir_builder
            .append_data(&mut dir_hdr, Path::new("dir"), std::io::empty())
            .expect("append dir");
        let dir_tar = dir_builder.into_inner().expect("finish dir tar");
        assert!(extract_single_regular_file(&dir_tar).is_err());

        let mut sym_builder = tar::Builder::new(Vec::new());
        let mut sym_hdr = tar::Header::new_gnu();
        sym_hdr.set_entry_type(tar::EntryType::Symlink);
        sym_hdr.set_size(0);
        sym_hdr.set_mode(0o777);
        sym_hdr.set_cksum();
        sym_builder
            .append_link(&mut sym_hdr, "link", "target")
            .expect("append symlink");
        let sym_tar = sym_builder.into_inner().expect("finish sym tar");
        assert!(extract_single_regular_file(&sym_tar).is_err());

        let mut multi_builder = tar::Builder::new(Vec::new());
        for name in ["a", "b"] {
            let mut hdr = tar::Header::new_gnu();
            hdr.set_entry_type(tar::EntryType::Regular);
            hdr.set_size(1);
            hdr.set_mode(0o644);
            hdr.set_cksum();
            multi_builder
                .append_data(&mut hdr, Path::new(name), &b"x"[..])
                .expect("append file");
        }
        let multi_tar = multi_builder.into_inner().expect("finish multi tar");
        assert!(extract_single_regular_file(&multi_tar).is_err());

        let empty_tar = tar::Builder::new(Vec::new())
            .into_inner()
            .expect("finish empty tar");
        assert!(extract_single_regular_file(&empty_tar).is_err());
    }

    #[test]
    fn exec_options_resolve_defaults_overrides_and_binary_input() {
        let options = |json: &str| {
            build_exec_options(
                "alice",
                "/home/alice",
                serde_json::from_str(json).expect("request"),
            )
        };
        let defaults = options(r#"{"args":["echo","one two"]}"#).expect("defaults");
        assert_eq!(defaults.program, "echo");
        assert_eq!(defaults.args, ["one two"]);
        assert_eq!(defaults.env["HOME"], "/home/alice");
        assert_eq!(defaults.cwd.as_deref(), Some("/home/alice"));
        assert_eq!(defaults.user.as_deref(), Some("alice"));
        assert_eq!(defaults.timeout_ms, Some(DEFAULT_EXEC_TIMEOUT_MS));
        assert!(defaults.stdin.is_none());

        let custom = options(
            r#"{"args":["cat"],"user":"bob","cwd":"/tmp","timeoutMs":0,
            "env":{"A":"old"},"envEntries":["A=first","A=a=b","EMPTY="],"stdinBase64":"AP8="}"#,
        )
        .expect("custom");
        assert!(!custom.env.contains_key("HOME"));
        assert_eq!(custom.env["A"], "a=b");
        assert_eq!(custom.env["EMPTY"], "");
        assert_eq!(custom.stdin, Some(vec![0, 255]));
        assert_eq!(custom.timeout_ms, Some(0));
        assert_eq!(custom.cwd.as_deref(), Some("/tmp"));
        assert_eq!(custom.user.as_deref(), Some("bob"));
        assert_eq!(
            options(r#"{"args":[],"envEntries":["bad"]}"#)
                .err()
                .as_deref(),
            Some("environment entry must use NAME=value")
        );
        assert!(
            options(r#"{"args":[],"stdinBase64":"!"}"#)
                .is_err_and(|e| e.starts_with("invalid stdinBase64"))
        );
    }

    #[test]
    fn file_boundaries_reject_missing_names_overflow_and_truncated_archives() {
        for path in ["", ".", "..", "/", "dir/", "dir/.."] {
            assert!(split_file_path(path).is_err());
        }
        assert_eq!(split_file_path("-x"), Ok((".".into(), "-x".into())));
        assert_eq!(split_file_path("/a"), Ok(("/".into(), "a".into())));
        for mode in [i64::MIN, 0] {
            assert_eq!(resolve_file_mode(mode), Ok(REGULAR_FILE_MODE));
        }
        assert_eq!(resolve_file_mode(i64::from(u32::MAX)), Ok(u32::MAX));
        assert!(resolve_file_mode(i64::from(u32::MAX) + 1).is_err());
        let tar = build_single_file_tar("file", b"abc", 0o600).expect("archive");
        assert!(extract_single_regular_file(&tar[..511]).is_err());
        assert!(extract_single_regular_file(&tar[..513]).is_err());
    }

    #[test]
    fn failed_cache_copy_preserves_previous_file_and_cleans_staging() {
        let dir = make_temp_dir("copy");
        let src = dir.join("source");
        let dst = dir.join("cache/data");
        fs::write(&src, b"first").expect("source");
        atomic_copy_file(&src, &dst).expect("publish");
        assert!(atomic_copy_file(&dir.join("missing"), &dst).is_err());
        assert_eq!(fs::read(&dst).expect("previous"), b"first");
        assert!(atomic_copy_file(&src, &dir.join("cache")).is_err());
        assert_eq!(fs::read_dir(&dir).expect("entries").count(), 2);
        assert_eq!(fs::read_dir(dir.join("cache")).expect("cache").count(), 1);
        fs::remove_dir_all(dir).expect("cleanup");
    }

    #[test]
    fn cache_keys_are_deterministic_and_sensitive_to_inputs() {
        let a = hash_flake_ref(DEFAULT_FLAKE_REF, DEFAULT_FLAKE_ATTR);
        let b = hash_flake_ref(DEFAULT_FLAKE_REF, DEFAULT_FLAKE_ATTR);
        let c = hash_flake_ref(DEFAULT_FLAKE_REF, "nixos-kw-init-minimal");
        assert_eq!(a, b);
        assert_eq!(a.len(), 64);
        assert_ne!(a, c);

        let s1 = hash_snapshot_key(&a, DEFAULT_UNKERNEL_VERSION, 128, 1, "user", "/home/user");
        let s2 = hash_snapshot_key(&a, DEFAULT_UNKERNEL_VERSION, 128, 1, "user", "/home/user");
        let s3 = hash_snapshot_key(&a, DEFAULT_UNKERNEL_VERSION, 256, 1, "user", "/home/user");
        let s4 = hash_snapshot_key(&a, DEFAULT_UNKERNEL_VERSION, 128, 2, "user", "/home/user");
        let s5 = hash_snapshot_key(&a, DEFAULT_UNKERNEL_VERSION, 128, 1, "root", "/root");
        assert_eq!(s1, s2);
        assert_ne!(s1, s3);
        assert_ne!(s1, s4);
        assert_ne!(s1, s5);
    }

    #[test]
    fn sha256_c_abi_and_error_responses() {
        let dir = make_temp_dir("sha");
        let file = dir.join("sample.bin");
        fs::write(&file, b"abc").expect("write sample");

        let c_abc = CString::new("abc").expect("c_abc");
        let hash_str = read_result(unsafe { tky_unkernel_sha256_str(c_abc.as_ptr()) });
        assert_eq!(hash_str["ok"], true);
        assert_eq!(
            hash_str["hash"],
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );

        let c_file = CString::new(file.to_str().expect("file path")).expect("c_file");
        let hash_file_res = read_result(unsafe { tky_unkernel_sha256_file(c_file.as_ptr()) });
        assert_eq!(hash_file_res["ok"], true);
        assert_eq!(hash_file_res["hash"], hash_str["hash"]);

        let null_res = read_result(unsafe { tky_unkernel_sha256_str(std::ptr::null()) });
        assert_eq!(null_res["ok"], false);

        let bad_json = CString::new("{").expect("bad_json");
        assert_eq!(
            read_result(unsafe { tky_unkernel_prepare_snapshot(bad_json.as_ptr()) })["ok"],
            false
        );
        assert_eq!(
            read_result(unsafe { tky_unkernel_snapshot_load(bad_json.as_ptr()) })["ok"],
            false
        );
        assert_eq!(
            read_result(unsafe { tky_unkernel_vm_exec(999_999, bad_json.as_ptr()) })["ok"],
            false
        );

        assert_eq!(read_result(tky_unkernel_vm_clone(999_999))["ok"], false);
        let c_req = CString::new(r#"{"args":["echo","hi"]}"#).expect("c_req");
        assert_eq!(
            read_result(unsafe { tky_unkernel_vm_exec(999_999, c_req.as_ptr()) })["ok"],
            false
        );
        let c_path = CString::new("/tmp/x").expect("c_path");
        let c_b64 = CString::new("AA==").expect("c_b64");
        assert_eq!(
            read_result(unsafe {
                tky_unkernel_vm_write_file(999_999, c_path.as_ptr(), c_b64.as_ptr(), 0)
            })["ok"],
            false
        );
        assert_eq!(
            read_result(unsafe { tky_unkernel_vm_read_file(999_999, c_path.as_ptr()) })["ok"],
            false
        );
        assert_eq!(
            read_result(unsafe { tky_unkernel_snapshot_save(999_999, c_path.as_ptr()) })["ok"],
            false
        );
        assert_eq!(tky_unkernel_vm_destroy(999_999), 0);
        assert_eq!(tky_unkernel_snapshot_free(999_999), 0);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn invalid_inputs_and_stale_handles_do_not_require_a_live_vm() {
        let null = std::ptr::null();
        let path = c"/guest".as_ptr();
        unsafe {
            for invalid in [null, c"invalid".as_ptr()] {
                assert_eq!(
                    read_result(tky_unkernel_prepare_snapshot(invalid))["ok"],
                    false
                );
                assert_eq!(
                    read_result(tky_unkernel_snapshot_load(invalid))["ok"],
                    false
                );
                assert_eq!(read_result(tky_unkernel_vm_exec(-1, invalid))["ok"], false);
            }
            for input in [null, path] {
                assert_eq!(
                    read_result(tky_unkernel_snapshot_save(-1, input))["ok"],
                    false
                );
                assert_eq!(
                    read_result(tky_unkernel_vm_read_file(-1, input))["ok"],
                    false
                );
                assert_eq!(
                    read_result(tky_unkernel_vm_write_file(-1, input, null, 0))["ok"],
                    false
                );
                assert_eq!(
                    read_result(tky_unkernel_vm_write_host_file(-1, input, null, 0))["ok"],
                    false
                );
            }
            assert_eq!(
                read_result(tky_unkernel_vm_write_file(-1, path, c"!".as_ptr(), 0))["ok"],
                false
            );
            assert_eq!(read_result(tky_unkernel_vm_clone(-1))["ok"], false);
        }
        assert_eq!(tky_unkernel_snapshot_free(-1), 0);
        assert_eq!(tky_unkernel_vm_destroy(-1), 0);
    }

    #[test]
    fn snapshot_cache_locks_release_and_missing_files_fail_before_boot() {
        let dir = make_temp_dir("lock");
        let guard = acquire_lock(&dir, "entry").expect("cache lock");
        let file = File::open(dir.join("locks/entry.lock")).expect("second descriptor");
        assert!(file.try_lock().is_err());
        drop(guard);
        file.try_lock().expect("released");
        file.unlock().expect("unlock");
        assert!(acquire_lock(&dir.join("locks/entry.lock"), "child").is_err());
        let missing = dir.join("missing.erofs");
        let json = serde_json::json!({"distroFile":missing,"cacheDir":dir}).to_string();
        let request = CString::new(json).expect("request");
        let path = CString::new(missing.to_string_lossy().as_bytes()).expect("path");
        unsafe {
            assert_eq!(
                read_result(tky_unkernel_prepare_snapshot(request.as_ptr()))["ok"],
                false
            );
            assert_eq!(
                read_result(tky_unkernel_sha256_file(path.as_ptr()))["ok"],
                false
            );
            assert_eq!(
                read_result(tky_unkernel_sha256_file(std::ptr::null()))["ok"],
                false
            );
            assert_eq!(
                read_result(tky_unkernel_vm_exec(-1, c"{\"args\":[]}".as_ptr()))["ok"],
                false
            );
            assert_eq!(
                read_result(tky_unkernel_vm_write_file(
                    -1,
                    c"/f".as_ptr(),
                    c"YQ==".as_ptr(),
                    0
                ))["ok"],
                false
            );
            assert_eq!(
                read_result(tky_unkernel_vm_write_host_file(
                    -1,
                    path.as_ptr(),
                    path.as_ptr(),
                    0
                ))["ok"],
                false
            );
        }
        fs::remove_dir_all(dir).expect("clean cache");
    }

    #[test]
    fn failed_snapshot_load_does_not_publish_a_handle() {
        let dir = make_temp_dir("invalid_snapshot");
        let path = dir.join("invalid.ukram");
        fs::write(&path, b"not a snapshot").expect("write invalid snapshot");
        let request = CString::new(
            serde_json::json!({
                "snapshotPath": path,
                "offline": true,
            })
            .to_string(),
        )
        .expect("request");
        let response = read_result(unsafe { tky_unkernel_snapshot_load(request.as_ptr()) });
        assert_eq!(response["ok"], false);
        assert!(
            response["error"]
                .as_str()
                .is_some_and(|msg| msg.contains("failed to load snapshot"))
        );
        assert!(response.get("snapshotId").is_none());
        for id in [i64::MIN, 0] {
            assert_eq!(tky_unkernel_snapshot_free(id), 0);
            assert_eq!(tky_unkernel_vm_destroy(id), 0);
            assert_eq!(read_result(tky_unkernel_vm_clone(id))["ok"], false);
        }
        fs::remove_dir_all(dir).expect("remove invalid snapshot");
    }

    #[cfg(feature = "e2e")]
    #[test]
    fn live_vm_snapshot_save_load_exec_file_and_isolation() {
        let dir = make_temp_dir("live");
        let erofs_path = find_erofs();
        let saved_ukram = dir.join("roundtrip.ukram");
        let host_input = dir.join("host_input.bin");
        let binary_payload = b"\x00caseyard\x00binary\xff\xfe\x80\n".to_vec();
        fs::write(&host_input, &binary_payload).expect("write host input");

        let t_prep = Instant::now();
        let prep_req = serde_json::json!({
            "distroFile": erofs_path.to_str().expect("erofs utf8"),
            "offline": true,
        });
        let c_prep = CString::new(prep_req.to_string()).expect("c_prep");
        let prep_res = read_result(unsafe { tky_unkernel_prepare_snapshot(c_prep.as_ptr()) });
        assert_eq!(prep_res["ok"], true, "prepare failed: {prep_res}");
        let snap1 = prep_res["snapshotId"].as_i64().expect("snapshotId");
        let prep_ms = t_prep.elapsed().as_millis();
        eprintln!(
            "live test prepare: {prep_ms} ms (erofsHit={}, snapHit={}, savedBytes={})",
            prep_res["erofsCacheHit"], prep_res["snapshotCacheHit"], prep_res["savedBytes"]
        );

        let c_saved = CString::new(saved_ukram.to_str().expect("saved utf8")).expect("c_saved");
        let save_res = read_result(unsafe { tky_unkernel_snapshot_save(snap1, c_saved.as_ptr()) });
        assert_eq!(save_res["ok"], true, "save failed: {save_res}");
        assert!(saved_ukram.is_file(), "saved .ukram must exist");

        let load_req = serde_json::json!({
            "snapshotPath": saved_ukram.to_str().expect("saved utf8"),
            "distroFile": erofs_path.to_str().expect("erofs utf8"),
            "offline": true,
        });
        let c_load = CString::new(load_req.to_string()).expect("c_load");
        let load_res = read_result(unsafe { tky_unkernel_snapshot_load(c_load.as_ptr()) });
        assert_eq!(load_res["ok"], true, "load failed: {load_res}");
        let snap2 = load_res["snapshotId"].as_i64().expect("loaded snapshotId");

        let clone1_res = read_result(tky_unkernel_vm_clone(snap2));
        assert_eq!(clone1_res["ok"], true, "clone1 failed: {clone1_res}");
        let vm1 = clone1_res["vmId"].as_i64().expect("vm1");
        eprintln!("live test clone1: restoreMs={}", clone1_res["restoreMs"]);

        let clone2_res = read_result(tky_unkernel_vm_clone(snap2));
        assert_eq!(clone2_res["ok"], true, "clone2 failed: {clone2_res}");
        let vm2 = clone2_res["vmId"].as_i64().expect("vm2");
        eprintln!("live test clone2: restoreMs={}", clone2_res["restoreMs"]);

        let stdin_bytes = b"\x00in\xffline\n".to_vec();
        let exec_req = serde_json::json!({
            "args": ["sh", "-c", "printf '%s|%s|%s|' \"$1\" \"$FOO\" \"$BAR\"; pwd; cat; printf 'err-line' >&2", "--", "arg with spaces"],
            "env": { "FOO": "from-map" },
            "envEntries": ["BAR=from-entry"],
            "cwd": "/tmp",
            "stdinBase64": BASE64_STANDARD.encode(&stdin_bytes),
            "timeoutMs": 30000,
        });
        let c_exec = CString::new(exec_req.to_string()).expect("c_exec");
        let exec_res = read_result(unsafe { tky_unkernel_vm_exec(vm1, c_exec.as_ptr()) });
        assert_eq!(exec_res["ok"], true, "exec failed: {exec_res}");
        assert_eq!(exec_res["exitCode"], 0, "exec exit: {exec_res}");
        assert!(
            exec_res["signal"].is_null(),
            "unexpected signal: {exec_res}"
        );
        let stdout = BASE64_STANDARD
            .decode(exec_res["stdoutBase64"].as_str().expect("stdoutBase64"))
            .expect("decode stdout");
        let stderr = BASE64_STANDARD
            .decode(exec_res["stderrBase64"].as_str().expect("stderrBase64"))
            .expect("decode stderr");
        let mut expected_stdout = b"arg with spaces|from-map|from-entry|/tmp\n".to_vec();
        expected_stdout.extend_from_slice(&stdin_bytes);
        assert_eq!(stdout, expected_stdout);
        assert_eq!(stderr, b"err-line");

        let c_guest_path = CString::new("/tmp/binary.dat").expect("c_guest_path");
        let c_payload_b64 = CString::new(BASE64_STANDARD.encode(&binary_payload)).expect("c_b64");
        let write_res = read_result(unsafe {
            tky_unkernel_vm_write_file(vm1, c_guest_path.as_ptr(), c_payload_b64.as_ptr(), 0o600)
        });
        assert_eq!(write_res["ok"], true, "write_file failed: {write_res}");

        let read_res =
            read_result(unsafe { tky_unkernel_vm_read_file(vm1, c_guest_path.as_ptr()) });
        assert_eq!(read_res["ok"], true, "read_file failed: {read_res}");
        let got_bytes = BASE64_STANDARD
            .decode(read_res["bytesBase64"].as_str().expect("bytesBase64"))
            .expect("decode read_file");
        assert_eq!(got_bytes, binary_payload);

        let c_host_guest = CString::new("/tmp/from_host.dat").expect("c_host_guest");
        let c_host_path = CString::new(host_input.to_str().expect("host path")).expect("c_host");
        let wh_res = read_result(unsafe {
            tky_unkernel_vm_write_host_file(vm1, c_host_guest.as_ptr(), c_host_path.as_ptr(), 0)
        });
        assert_eq!(wh_res["ok"], true, "write_host_file failed: {wh_res}");
        let rh_res = read_result(unsafe { tky_unkernel_vm_read_file(vm1, c_host_guest.as_ptr()) });
        assert_eq!(rh_res["ok"], true, "read host file failed: {rh_res}");
        let got_host = BASE64_STANDARD
            .decode(rh_res["bytesBase64"].as_str().expect("bytesBase64"))
            .expect("decode read host file");
        assert_eq!(got_host, binary_payload);

        let isolated_res =
            read_result(unsafe { tky_unkernel_vm_read_file(vm2, c_guest_path.as_ptr()) });
        assert_eq!(
            isolated_res["ok"], false,
            "vm2 unexpectedly saw vm1's file: {isolated_res}"
        );

        let vm_ref = Arc::downgrade(&get_vm(vm1).expect("vm1 registered"));
        let snapshot_ref = Arc::downgrade(&get_snapshot(snap1).expect("snap1 registered"));
        assert_eq!(tky_unkernel_vm_destroy(vm1), 0);
        assert!(vm_ref.upgrade().is_none());
        assert_eq!(
            read_result(unsafe { tky_unkernel_vm_read_file(vm1, c_guest_path.as_ptr()) })["ok"],
            false
        );
        assert_eq!(tky_unkernel_vm_destroy(vm2), 0);
        assert_eq!(tky_unkernel_snapshot_free(snap1), 0);
        assert!(snapshot_ref.upgrade().is_none());
        assert_eq!(read_result(tky_unkernel_vm_clone(snap1))["ok"], false);
        assert_eq!(tky_unkernel_snapshot_free(snap2), 0);
        let _ = fs::remove_dir_all(&dir);
    }
}
