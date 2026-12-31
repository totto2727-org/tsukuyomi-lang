//! Thin `unkernel-rs` C11 ABI bridge for Tsukuyomi / Sandbox VM.
//! Exposes handle-managed snapshot create/save/load/free, VM clone/exec/destroy, and runtime
//! metadata. Returned `const char*` pointers reference a thread-local NUL-terminated JSON buffer.

use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64_STANDARD};
use serde::Deserialize;
use serde_json::{Value, json};
use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap};
use std::ffi::{CStr, CString};
use std::fs::File;
use std::os::raw::c_char;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::Instant;
use unkernel_rs::{DEFAULT_UNKERNEL_VERSION, ExecOptions, RamSnapshot, Vm, VmConfig};

const DEFAULT_EXEC_TIMEOUT_MS: u64 = 60_000;
const READINESS_TIMEOUT_MS: u64 = 15_000;
const DEFAULT_MEMORY_MIB: u32 = 128;
const DEFAULT_CPUS: u32 = 1;
const DEFAULT_LOAD_MAX_MEMORY_MIB: u32 = 256;
const DEFAULT_LOAD_MAX_CPUS: u32 = 4;
const DEFAULT_USER: &str = "user";
const DEFAULT_HOME: &str = "/home/user";
const MAX_EXEC_BUFFER_BYTES: usize = 64 << 20;

thread_local! { static LAST_RESULT: RefCell<CString> = RefCell::new(CString::default()); }

fn set_last_result(msg: &str) -> *const c_char {
    let cstr = CString::new(msg.replace('\0', " ")).unwrap_or_default();
    LAST_RESULT.with(|cell| {
        let mut slot = cell.borrow_mut();
        *slot = cstr;
        slot.as_ptr()
    })
}

fn set_json_result(value: &Value) -> *const c_char {
    match serde_json::to_string(value) {
        Ok(json) => set_last_result(&json),
        Err(err) => set_error_result(&format!("failed to serialize bridge response: {err}")),
    }
}

fn set_error_result(error: &str) -> *const c_char {
    let fallback = r#"{"ok":false,"error":"failed to serialize error response"}"#;
    let json = serde_json::to_string(&json!({ "ok": false, "error": error }))
        .unwrap_or_else(|_| fallback.to_string());
    set_last_result(&json)
}

fn ffi_guard<F: FnOnce() -> *const c_char>(f: F) -> *const c_char {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|_| set_error_result("internal bridge panic"))
}

fn ffi_guard_i64<F: FnOnce() -> i64>(f: F) -> i64 {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(0)
}

unsafe fn read_cstr(ptr: *const c_char, name: &str) -> Result<String, String> {
    if ptr.is_null() {
        return Err(format!("null pointer argument: {name}"));
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map(ToOwned::to_owned)
        .map_err(|err| format!("invalid UTF-8 in {name}: {err}"))
}

struct HandleEntry<T> {
    inner: T,
    default_user: String,
    default_home: String,
}

#[derive(Default)]
struct Registry {
    snapshots: HashMap<i64, Arc<HandleEntry<RamSnapshot>>>,
    vms: HashMap<i64, Arc<HandleEntry<Vm>>>,
}

static REGISTRY: OnceLock<Mutex<Registry>> = OnceLock::new();
static NEXT_HANDLE_ID: AtomicI64 = AtomicI64::new(1);

fn next_handle_id() -> i64 {
    NEXT_HANDLE_ID.fetch_add(1, Ordering::Relaxed)
}

fn lock_registry() -> Result<MutexGuard<'static, Registry>, String> {
    REGISTRY
        .get_or_init(|| Mutex::new(Registry::default()))
        .lock()
        .map_err(|_| "bridge registry lock poisoned".into())
}

fn get_snapshot(id: i64) -> Result<Arc<HandleEntry<RamSnapshot>>, String> {
    lock_registry()?
        .snapshots
        .get(&id)
        .cloned()
        .ok_or_else(|| format!("unknown snapshot handle: {id}"))
}

fn get_vm(id: i64) -> Result<Arc<HandleEntry<Vm>>, String> {
    lock_registry()?
        .vms
        .get(&id)
        .cloned()
        .ok_or_else(|| format!("unknown vm handle: {id}"))
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CommonVmOpts {
    memory_mib: Option<u32>,
    cpus: Option<u32>,
    default_user: Option<String>,
    default_home: Option<String>,
    offline: Option<bool>,
    unkernel_cache_dir: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SnapshotCreateRequest {
    distro_file: String,
    #[serde(flatten)]
    common: CommonVmOpts,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SnapshotLoadRequest {
    snapshot_path: String,
    distro_file: Option<String>,
    #[serde(flatten)]
    common: CommonVmOpts,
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

fn resolve_user_home(opts: &CommonVmOpts) -> (String, String) {
    (
        opts.default_user.as_deref().unwrap_or(DEFAULT_USER).into(),
        opts.default_home.as_deref().unwrap_or(DEFAULT_HOME).into(),
    )
}

fn build_vm_config(
    c: &CommonVmOpts,
    distro_file: Option<PathBuf>,
    mem: u32,
    cpus: u32,
    offline: bool,
) -> VmConfig {
    let distro = if distro_file.is_some() {
        None
    } else {
        VmConfig::default().distro
    };
    VmConfig {
        memory_mib: c.memory_mib.unwrap_or(mem),
        cpus: c.cpus.unwrap_or(cpus),
        distro,
        distro_file,
        cache_dir: c.unkernel_cache_dir.as_ref().map(PathBuf::from),
        offline: c.offline.unwrap_or(offline),
        ..VmConfig::default()
    }
}

unsafe fn handle_json_ffi<T, F>(req_json: *const c_char, label: &str, f: F) -> *const c_char
where
    T: for<'de> Deserialize<'de>,
    F: FnOnce(T) -> Result<Value, String>,
{
    ffi_guard(|| {
        let json = match unsafe { read_cstr(req_json, "req_json") } {
            Ok(s) => s,
            Err(err) => return set_error_result(&err),
        };
        let req: T = match serde_json::from_str(&json) {
            Ok(r) => r,
            Err(err) => return set_error_result(&format!("invalid {label} JSON: {err}")),
        };
        match f(req) {
            Ok(resp) => set_json_result(&resp),
            Err(err) => set_error_result(&err),
        }
    })
}

fn build_create_config(req: &SnapshotCreateRequest) -> Result<(VmConfig, String, String), String> {
    if req.distro_file.is_empty() {
        return Err("distroFile must not be empty".into());
    }
    if req.common.memory_mib == Some(0) {
        return Err("memoryMib must be positive".into());
    }
    if req.common.cpus == Some(0) {
        return Err("cpus must be positive".into());
    }
    let distro_path = PathBuf::from(&req.distro_file);
    if !distro_path.is_file() {
        return Err(format!("distroFile does not exist: {}", req.distro_file));
    }
    let cfg = build_vm_config(
        &req.common,
        Some(distro_path),
        DEFAULT_MEMORY_MIB,
        DEFAULT_CPUS,
        false,
    );
    let (user, home) = resolve_user_home(&req.common);
    Ok((cfg, user, home))
}

fn register_snapshot(
    inner: RamSnapshot,
    default_user: String,
    default_home: String,
) -> Result<Value, String> {
    let saved_bytes = inner.saved_bytes();
    let snapshot_id = next_handle_id();
    lock_registry()?.snapshots.insert(
        snapshot_id,
        Arc::new(HandleEntry {
            inner,
            default_user,
            default_home,
        }),
    );
    Ok(json!({ "ok": true, "snapshotId": snapshot_id, "savedBytes": saved_bytes }))
}

fn snapshot_create_impl(req: SnapshotCreateRequest) -> Result<Value, String> {
    let (cfg, default_user, default_home) = build_create_config(&req)?;
    let vm = Vm::boot(cfg).map_err(|err| format!("warmup boot failed: {err:#}"))?;
    let ready_opts = ExecOptions {
        program: "id".into(),
        args: vec!["-u".into()],
        cwd: Some(default_home.clone()),
        user: Some(default_user.clone()),
        env: BTreeMap::from([("HOME".into(), default_home.clone())]),
        stdin: None,
        timeout_ms: Some(READINESS_TIMEOUT_MS),
        max_buffer_bytes: Some(1024 * 1024),
    };
    let res = match vm.exec(&ready_opts) {
        Ok(r) if r.exit_code == Some(0) => vm
            .ram_snapshot()
            .map_err(|err| format!("live RAM snapshot capture failed: {err:#}")),
        Ok(r) => Err(format!(
            "warmup readiness failed (exit {:?}, signal {:?}): {}",
            r.exit_code,
            r.signal,
            r.stderr_lossy()
        )),
        Err(err) => Err(format!("warmup readiness exec failed: {err:#}")),
    };
    vm.shutdown();
    register_snapshot(res?, default_user, default_home)
}

fn snapshot_save_impl(snapshot_id: i64, path: &str) -> Result<(), String> {
    if path.is_empty() {
        return Err("snapshot save path must not be empty".into());
    }
    let entry = get_snapshot(snapshot_id)?;
    entry
        .inner
        .save(path)
        .map_err(|err| format!("failed to save snapshot {path}: {err:#}"))?;
    if let Ok(file) = File::open(path) {
        let _ = file.sync_all();
    }
    Ok(())
}

fn build_load_config(req: &SnapshotLoadRequest) -> Option<VmConfig> {
    let c = &req.common;
    let has_overrides = req.distro_file.is_some()
        || c.memory_mib.is_some()
        || c.cpus.is_some()
        || c.offline.is_some()
        || c.unkernel_cache_dir.is_some();
    has_overrides.then(|| {
        build_vm_config(
            c,
            req.distro_file.as_ref().map(PathBuf::from),
            DEFAULT_LOAD_MAX_MEMORY_MIB,
            DEFAULT_LOAD_MAX_CPUS,
            true,
        )
    })
}

fn snapshot_load_impl(req: SnapshotLoadRequest) -> Result<Value, String> {
    if req.snapshot_path.is_empty() {
        return Err("snapshotPath must not be empty".into());
    }
    let snapshot = match build_load_config(&req) {
        Some(cfg) => RamSnapshot::load_with_config(&req.snapshot_path, &cfg),
        None => RamSnapshot::load(&req.snapshot_path),
    }
    .map_err(|err| format!("failed to load snapshot {}: {err:#}", req.snapshot_path))?;
    let (user, home) = resolve_user_home(&req.common);
    register_snapshot(snapshot, user, home)
}

fn vm_clone_impl(snapshot_id: i64) -> Result<Value, String> {
    let snap = get_snapshot(snapshot_id)?;
    let start = Instant::now();
    let vm = snap
        .inner
        .restore(None, None)
        .map_err(|err| format!("RAM snapshot restore failed: {err:#}"))?;
    let restore_ms = u64::try_from(start.elapsed().as_millis()).unwrap_or(u64::MAX);
    let vm_id = next_handle_id();
    let entry = Arc::new(HandleEntry {
        inner: vm,
        default_user: snap.default_user.clone(),
        default_home: snap.default_home.clone(),
    });
    match lock_registry() {
        Ok(mut reg) => {
            reg.vms.insert(vm_id, entry);
        }
        Err(err) => {
            entry.inner.shutdown();
            return Err(err);
        }
    }
    Ok(json!({ "ok": true, "vmId": vm_id, "restoreMs": restore_ms }))
}

fn build_exec_options(
    default_user: &str,
    default_home: &str,
    req: VmExecRequest,
) -> Result<ExecOptions, String> {
    let target_user = req.user.as_deref().unwrap_or(default_user);
    let mut env = BTreeMap::new();
    if target_user == default_user {
        env.insert("HOME".into(), default_home.into());
    }
    env.extend(req.env.unwrap_or_default());
    for item in req.env_entries.unwrap_or_default() {
        let (k, v) = item
            .split_once('=')
            .ok_or_else(|| "environment entry must use NAME=value".to_string())?;
        env.insert(k.into(), v.into());
    }
    let stdin = req
        .stdin_base64
        .map(|s| BASE64_STANDARD.decode(s.as_bytes()))
        .transpose()
        .map_err(|err| format!("invalid stdinBase64: {err}"))?;
    let mut args = req.args.into_iter();
    Ok(ExecOptions {
        program: args.next().unwrap_or_default(),
        args: args.collect(),
        cwd: Some(req.cwd.unwrap_or_else(|| default_home.into())),
        user: Some(req.user.unwrap_or_else(|| default_user.into())),
        env,
        stdin,
        timeout_ms: Some(req.timeout_ms.unwrap_or(DEFAULT_EXEC_TIMEOUT_MS)),
        max_buffer_bytes: Some(MAX_EXEC_BUFFER_BYTES),
    })
}

fn vm_exec_impl(vm_id: i64, req: VmExecRequest) -> Result<Value, String> {
    let entry = get_vm(vm_id)?;
    let opts = build_exec_options(&entry.default_user, &entry.default_home, req)?;
    let r = entry
        .inner
        .exec(&opts)
        .map_err(|err| format!("guest exec failed: {err:#}"))?;
    let exit_code = match (r.exit_code, r.signal) {
        (Some(code), _) => code,
        (None, Some(sig)) => 128 + sig,
        (None, None) => return Err("guest process ended without exit code or signal".into()),
    };
    Ok(json!({
        "ok": true,
        "exitCode": exit_code,
        "signal": r.signal,
        "stdoutBase64": BASE64_STANDARD.encode(&r.stdout),
        "stderrBase64": BASE64_STANDARD.encode(&r.stderr),
    }))
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_unkernel_runtime_info() -> *const c_char {
    ffi_guard(|| {
        set_json_result(&json!({
            "ok": true,
            "unkernelVersion": DEFAULT_UNKERNEL_VERSION,
            "arch": std::env::consts::ARCH,
            "os": std::env::consts::OS,
        }))
    })
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_snapshot_create(req_json: *const c_char) -> *const c_char {
    unsafe { handle_json_ffi(req_json, "snapshot_create", snapshot_create_impl) }
}

/// # Safety
/// `path` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_snapshot_save(id: i64, path: *const c_char) -> *const c_char {
    ffi_guard(|| {
        let path_str = match unsafe { read_cstr(path, "path") } {
            Ok(s) => s,
            Err(err) => return set_error_result(&err),
        };
        match snapshot_save_impl(id, &path_str) {
            Ok(()) => set_last_result(r#"{"ok":true}"#),
            Err(err) => set_error_result(&err),
        }
    })
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_snapshot_load(req_json: *const c_char) -> *const c_char {
    unsafe { handle_json_ffi(req_json, "snapshot_load", snapshot_load_impl) }
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_unkernel_snapshot_free(snapshot_id: i64) -> i64 {
    ffi_guard_i64(|| {
        if let Ok(mut reg) = lock_registry() {
            let _ = reg.snapshots.remove(&snapshot_id);
        }
        0
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_unkernel_vm_clone(snapshot_id: i64) -> *const c_char {
    ffi_guard(|| match vm_clone_impl(snapshot_id) {
        Ok(resp) => set_json_result(&resp),
        Err(err) => set_error_result(&err),
    })
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_unkernel_vm_exec(
    vm_id: i64,
    req_json: *const c_char,
) -> *const c_char {
    unsafe { handle_json_ffi(req_json, "vm_exec", |req| vm_exec_impl(vm_id, req)) }
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_unkernel_vm_destroy(vm_id: i64) -> i64 {
    ffi_guard_i64(|| {
        let removed = lock_registry()
            .ok()
            .and_then(|mut reg| reg.vms.remove(&vm_id));
        if let Some(entry) = removed {
            entry.inner.shutdown();
        }
        0
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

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

    #[test]
    fn runtime_info_and_guards_sanitize_nul_and_catch_panics() {
        let info = read_result(tky_unkernel_runtime_info());
        assert_eq!(info["ok"], true);
        assert_eq!(info["unkernelVersion"], DEFAULT_UNKERNEL_VERSION);
        assert_eq!(info["arch"], std::env::consts::ARCH);
        assert_eq!(info["os"], std::env::consts::OS);

        let sanitized = unsafe { CStr::from_ptr(set_last_result("a\0b")) }
            .to_str()
            .expect("utf8");
        assert_eq!(sanitized, "a b");

        let panic_json = read_result(ffi_guard(|| panic!("boom")));
        assert_eq!(panic_json["ok"], false);
        assert_eq!(panic_json["error"], "internal bridge panic");
        assert_eq!(ffi_guard_i64(|| panic!("boom")), 0);
        assert_eq!(ffi_guard_i64(|| 7), 7);
    }

    #[test]
    fn create_and_load_configs_validate_inputs_and_apply_defaults() {
        let dir = make_temp_dir("cfg");
        let erofs = dir.join("disk.erofs");
        fs::write(&erofs, b"stub").expect("write stub erofs");
        let erofs_str = erofs.to_str().expect("utf8").to_string();

        let make_create = |json: &str| {
            let req: SnapshotCreateRequest = serde_json::from_str(json).expect("req");
            build_create_config(&req)
        };
        assert!(make_create(r#"{"distroFile":""}"#).is_err());
        assert!(make_create(&format!(r#"{{"distroFile":"{erofs_str}","memoryMib":0}}"#)).is_err());
        assert!(make_create(&format!(r#"{{"distroFile":"{erofs_str}","cpus":0}}"#)).is_err());
        assert!(
            make_create(&format!(
                r#"{{"distroFile":"{}"}}"#,
                dir.join("missing.erofs").display()
            ))
            .is_err()
        );

        let (cfg, user, home) =
            make_create(&format!(r#"{{"distroFile":"{erofs_str}"}}"#)).expect("defaults");
        assert_eq!(cfg.memory_mib, DEFAULT_MEMORY_MIB);
        assert_eq!(cfg.cpus, DEFAULT_CPUS);
        assert!(!cfg.offline);
        assert!(cfg.distro.is_none());
        assert_eq!(cfg.distro_file, Some(erofs.clone()));
        assert_eq!(user, DEFAULT_USER);
        assert_eq!(home, DEFAULT_HOME);

        let (cfg_custom, user_custom, home_custom) = make_create(&format!(
            r#"{{"distroFile":"{erofs_str}","memoryMib":256,"cpus":2,"offline":true,"unkernelCacheDir":"/tmp/uk","defaultUser":"root","defaultHome":"/root"}}"#
        ))
        .expect("custom");
        assert_eq!(cfg_custom.memory_mib, 256);
        assert_eq!(cfg_custom.cpus, 2);
        assert!(cfg_custom.offline);
        assert_eq!(cfg_custom.cache_dir, Some(PathBuf::from("/tmp/uk")));
        assert_eq!(user_custom, "root");
        assert_eq!(home_custom, "/root");

        let plain_load: SnapshotLoadRequest =
            serde_json::from_str(r#"{"snapshotPath":"/tmp/a.ukram"}"#).expect("plain load");
        assert!(build_load_config(&plain_load).is_none());

        let distro_load: SnapshotLoadRequest = serde_json::from_str(&format!(
            r#"{{"snapshotPath":"/tmp/a.ukram","distroFile":"{erofs_str}"}}"#
        ))
        .expect("distro load");
        let lcfg = build_load_config(&distro_load).expect("override cfg");
        assert_eq!(lcfg.memory_mib, DEFAULT_LOAD_MAX_MEMORY_MIB);
        assert_eq!(lcfg.cpus, DEFAULT_LOAD_MAX_CPUS);
        assert!(lcfg.offline);
        assert!(lcfg.distro.is_none());
        assert_eq!(lcfg.distro_file, Some(erofs));

        let offline_load: SnapshotLoadRequest =
            serde_json::from_str(r#"{"snapshotPath":"/tmp/a.ukram","offline":false}"#)
                .expect("offline load");
        let ocfg = build_load_config(&offline_load).expect("override cfg");
        assert!(!ocfg.offline);
        assert!(ocfg.distro_file.is_none());

        fs::remove_dir_all(dir).expect("cleanup");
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
    fn invalid_inputs_and_stale_handles_return_json_errors() {
        let null = std::ptr::null();
        let bad_utf8 = b"\xff\xfe\0";
        unsafe {
            assert!(read_cstr(bad_utf8.as_ptr().cast(), "arg").is_err());
            for invalid in [null, c"{".as_ptr(), bad_utf8.as_ptr().cast()] {
                assert_eq!(
                    read_result(tky_unkernel_snapshot_create(invalid))["ok"],
                    false
                );
                assert_eq!(
                    read_result(tky_unkernel_snapshot_load(invalid))["ok"],
                    false
                );
                assert_eq!(read_result(tky_unkernel_vm_exec(-1, invalid))["ok"], false);
            }
            for path in [null, c"".as_ptr(), c"/tmp/out.ukram".as_ptr()] {
                assert_eq!(
                    read_result(tky_unkernel_snapshot_save(-1, path))["ok"],
                    false
                );
            }
            assert_eq!(
                read_result(tky_unkernel_snapshot_create(
                    c"{\"distroFile\":\"\"}".as_ptr()
                ))["ok"],
                false
            );
            assert_eq!(
                read_result(tky_unkernel_snapshot_load(
                    c"{\"snapshotPath\":\"\"}".as_ptr()
                ))["ok"],
                false
            );
            assert_eq!(
                read_result(tky_unkernel_vm_exec(
                    999_999,
                    c"{\"args\":[\"echo\"]}".as_ptr()
                ))["ok"],
                false
            );
        }
        for id in [i64::MIN, -1, 0, 999_999] {
            assert_eq!(read_result(tky_unkernel_vm_clone(id))["ok"], false);
            assert_eq!(tky_unkernel_snapshot_free(id), 0);
            assert_eq!(tky_unkernel_vm_destroy(id), 0);
        }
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
        fs::remove_dir_all(dir).expect("remove invalid snapshot");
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

    #[cfg(feature = "e2e")]
    #[test]
    fn live_vm_snapshot_save_load_exec_file_and_isolation() {
        let dir = make_temp_dir("live");
        let erofs_path = find_erofs();
        let saved_ukram = dir.join("roundtrip.ukram");

        let create_req = serde_json::json!({
            "distroFile": erofs_path.to_str().expect("erofs utf8"),
            "offline": true,
        });
        let c_create = CString::new(create_req.to_string()).expect("c_create");
        let create_res = read_result(unsafe { tky_unkernel_snapshot_create(c_create.as_ptr()) });
        assert_eq!(create_res["ok"], true, "create failed: {create_res}");
        let snap1 = create_res["snapshotId"].as_i64().expect("snapshotId");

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
        let clone2_res = read_result(tky_unkernel_vm_clone(snap2));
        assert_eq!(clone2_res["ok"], true, "clone2 failed: {clone2_res}");
        let vm2 = clone2_res["vmId"].as_i64().expect("vm2");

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

        let write_req = CString::new(
            serde_json::json!({
                "args": ["sh", "-c", "printf 'vm1-only' > /tmp/iso.txt"],
                "timeoutMs": 15000,
            })
            .to_string(),
        )
        .expect("write_req");
        assert_eq!(
            read_result(unsafe { tky_unkernel_vm_exec(vm1, write_req.as_ptr()) })["exitCode"],
            0
        );
        let check_req = CString::new(
            serde_json::json!({
                "args": ["test", "-e", "/tmp/iso.txt"],
                "timeoutMs": 15000,
            })
            .to_string(),
        )
        .expect("check_req");
        assert_eq!(
            read_result(unsafe { tky_unkernel_vm_exec(vm2, check_req.as_ptr()) })["exitCode"],
            1
        );

        let vm_ref = Arc::downgrade(&get_vm(vm1).expect("vm1 registered"));
        let snapshot_ref = Arc::downgrade(&get_snapshot(snap1).expect("snap1 registered"));
        assert_eq!(tky_unkernel_vm_destroy(vm1), 0);
        assert!(vm_ref.upgrade().is_none());
        assert_eq!(
            read_result(unsafe { tky_unkernel_vm_exec(vm1, check_req.as_ptr()) })["ok"],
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
