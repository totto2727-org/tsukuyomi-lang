use std::cell::RefCell;
use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};

use rusqlite::types::{Value as SqlValue, ValueRef};
use rusqlite::{Connection, params_from_iter};
use serde::{Deserialize, Serialize};

const STATUS_OK: i32 = 0;
const STATUS_ERR: i32 = -1;
const OPEN_ERR: i64 = -1;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ConnectionHandle(i64);

impl ConnectionHandle {
    fn id(self) -> i64 {
        self.0
    }
}

impl TryFrom<i64> for ConnectionHandle {
    type Error = String;

    fn try_from(value: i64) -> Result<Self, Self::Error> {
        if value <= 0 {
            return Err(format!("invalid SQLite handle: {value}"));
        }
        Ok(Self(value))
    }
}

struct HandleRegistry {
    next_id: i64,
    conns: HashMap<i64, Arc<Mutex<Connection>>>,
}

impl HandleRegistry {
    fn new() -> Self {
        Self {
            next_id: 1,
            conns: HashMap::new(),
        }
    }

    fn insert(&mut self, conn: Connection) -> Result<ConnectionHandle, String> {
        let id = self.next_id;
        let handle = ConnectionHandle::try_from(id)?;
        let next = id
            .checked_add(1)
            .ok_or_else(|| "SQLite connection handle space exhausted".to_string())?;
        self.next_id = next;
        self.conns.insert(handle.id(), Arc::new(Mutex::new(conn)));
        Ok(handle)
    }

    fn get(&self, handle: ConnectionHandle) -> Option<Arc<Mutex<Connection>>> {
        self.conns.get(&handle.id()).cloned()
    }

    fn remove(&mut self, handle: ConnectionHandle) -> Option<Arc<Mutex<Connection>>> {
        self.conns.remove(&handle.id())
    }
}

static REGISTRY: OnceLock<Mutex<HandleRegistry>> = OnceLock::new();

thread_local! {
    static LAST_JSON: RefCell<CString> = RefCell::new(CString::default());
}

fn registry() -> &'static Mutex<HandleRegistry> {
    REGISTRY.get_or_init(|| Mutex::new(HandleRegistry::new()))
}

fn lock_or_err<'a, T>(mutex: &'a Mutex<T>, label: &str) -> Result<MutexGuard<'a, T>, String> {
    mutex
        .lock()
        .map_err(|_| format!("{label} mutex is poisoned"))
}

fn get_connection(raw_handle: i64) -> Result<Arc<Mutex<Connection>>, String> {
    let handle = ConnectionHandle::try_from(raw_handle)?;
    let reg = lock_or_err(registry(), "SQLite registry")?;
    reg.get(handle)
        .ok_or_else(|| format!("unknown SQLite handle: {}", handle.id()))
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "t", content = "v", rename_all = "lowercase")]
#[serde(deny_unknown_fields)]
enum SqlParam {
    Null,
    Int(i64),
    Bool(bool),
    Str(String),
}

impl From<SqlParam> for SqlValue {
    fn from(param: SqlParam) -> Self {
        match param {
            SqlParam::Null => Self::Null,
            SqlParam::Int(v) => Self::Integer(v),
            SqlParam::Bool(v) => Self::Integer(i64::from(v)),
            SqlParam::Str(v) => Self::Text(v),
        }
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(tag = "t", content = "v", rename_all = "lowercase")]
enum SqlCell {
    Null,
    Int(i64),
    Str(String),
}

impl From<ValueRef<'_>> for SqlCell {
    fn from(value: ValueRef<'_>) -> Self {
        match value {
            ValueRef::Null => Self::Null,
            ValueRef::Integer(i) => Self::Int(i),
            ValueRef::Text(bytes) => Self::Str(String::from_utf8_lossy(bytes).into_owned()),
            ValueRef::Real(f) => Self::Str(f.to_string()),
            ValueRef::Blob(bytes) => Self::Str(bytes_to_lower_hex(bytes)),
        }
    }
}

#[derive(Serialize)]
struct OkResponse {
    ok: bool,
}

#[derive(Serialize)]
struct OpenResponse {
    ok: bool,
    handle: i64,
}

#[derive(Serialize)]
struct ExecResponse {
    ok: bool,
    rows_affected: i64,
    last_insert_id: i64,
}

#[derive(Serialize)]
struct QueryResponse {
    ok: bool,
    columns: Vec<String>,
    rows: Vec<Vec<SqlCell>>,
}

#[derive(Serialize)]
struct ErrResponse<'a> {
    ok: bool,
    error: &'a str,
}

fn bytes_to_lower_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    for &byte in bytes {
        out.push(HEX[usize::from(byte >> 4)] as char);
        out.push(HEX[usize::from(byte & 0x0f)] as char);
    }
    out
}

fn serialize_json<T: Serialize>(value: &T) -> String {
    serde_json::to_string(value)
        .unwrap_or_else(|_| r#"{"ok":false,"error":"JSON serialization failed"}"#.to_string())
}

fn error_json(message: &str) -> String {
    serialize_json(&ErrResponse {
        ok: false,
        error: message,
    })
}

fn decode_params(params_json: &str) -> Result<Vec<SqlValue>, String> {
    let decoded: Vec<SqlParam> =
        serde_json::from_str(params_json).map_err(|e| format!("invalid params JSON: {e}"))?;
    Ok(decoded.into_iter().map(SqlValue::from).collect())
}

fn open_inner(path: &str) -> Result<ConnectionHandle, String> {
    let conn = if path == ":memory:" {
        Connection::open_in_memory()
    } else {
        Connection::open(path)
    }
    .map_err(|e| format!("SQLite open error: {e}"))?;
    let mut reg = lock_or_err(registry(), "SQLite registry")?;
    reg.insert(conn)
}

fn close_inner(raw_handle: i64) -> Result<(), String> {
    let handle = ConnectionHandle::try_from(raw_handle)?;
    let removed = {
        let mut reg = lock_or_err(registry(), "SQLite registry")?;
        reg.remove(handle)
    };
    match removed {
        Some(conn_arc) => {
            drop(conn_arc);
            Ok(())
        }
        None => Err(format!("unknown SQLite handle: {}", handle.id())),
    }
}

fn exec_inner(raw_handle: i64, sql: &str, params_json: &str) -> Result<ExecResponse, String> {
    let params = decode_params(params_json)?;
    let conn_arc = get_connection(raw_handle)?;
    let conn = lock_or_err(&conn_arc, "SQLite connection")?;
    let affected = conn
        .execute(sql, params_from_iter(params))
        .map_err(|e| format!("SQLite execute error: {e}"))?;
    let rows_affected = i64::try_from(affected).unwrap_or(i64::MAX);
    let last_insert_id = conn.last_insert_rowid();
    Ok(ExecResponse {
        ok: true,
        rows_affected,
        last_insert_id,
    })
}

fn query_inner(raw_handle: i64, sql: &str, params_json: &str) -> Result<QueryResponse, String> {
    let params = decode_params(params_json)?;
    let conn_arc = get_connection(raw_handle)?;
    let conn = lock_or_err(&conn_arc, "SQLite connection")?;
    let mut stmt = conn
        .prepare(sql)
        .map_err(|e| format!("SQLite prepare error: {e}"))?;
    let columns: Vec<String> = stmt.column_names().map(ToOwned::to_owned).collect();
    let col_count = columns.len();
    let mut rows_iter = stmt
        .query(params_from_iter(params))
        .map_err(|e| format!("SQLite query error: {e}"))?;
    let mut rows = Vec::new();
    while let Some(row) = rows_iter
        .next()
        .map_err(|e| format!("SQLite row fetch error: {e}"))?
    {
        let mut cells = Vec::with_capacity(col_count);
        for idx in 0..col_count {
            let value_ref = row
                .get_ref(idx)
                .map_err(|e| format!("SQLite column {idx} read error: {e}"))?;
            cells.push(SqlCell::from(value_ref));
        }
        rows.push(cells);
    }
    Ok(QueryResponse {
        ok: true,
        columns,
        rows,
    })
}

fn tx_exec_inner(raw_handle: i64, sql: &'static str) -> Result<(), String> {
    let conn_arc = get_connection(raw_handle)?;
    let conn = lock_or_err(&conn_arc, "SQLite connection")?;
    conn.execute(sql, [])
        .map(|_| ())
        .map_err(|e| format!("SQLite transaction error ({sql}): {e}"))
}

unsafe fn cstr_to_str<'a>(ptr: *const c_char, name: &str) -> Result<&'a str, String> {
    if ptr.is_null() {
        return Err(format!("{name} pointer is null"));
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|e| format!("{name} is not valid UTF-8: {e}"))
}

fn json_to_cstring(json: String) -> CString {
    let sanitized = if json.as_bytes().contains(&0) {
        json.replace('\0', "\\u0000")
    } else {
        json
    };
    CString::new(sanitized).unwrap_or_default()
}

fn store_tls_json(json: String) -> *const c_char {
    let cstr = json_to_cstring(json);
    LAST_JSON.with(|slot| {
        let mut buf = slot.borrow_mut();
        *buf = cstr;
        buf.as_ptr()
    })
}

unsafe fn write_err_buf(err_buf: *mut c_char, err_buf_len: usize, message: &str) {
    if err_buf.is_null() || err_buf_len == 0 {
        return;
    }
    let bytes = message.as_bytes();
    let mut safe_len = bytes.len().min(err_buf_len - 1);
    while safe_len > 0 && !message.is_char_boundary(safe_len) {
        safe_len -= 1;
    }
    unsafe {
        let dst = err_buf as *mut u8;
        for (i, &b) in bytes[..safe_len].iter().enumerate() {
            dst.add(i).write(if b == 0 { b' ' } else { b });
        }
        dst.add(safe_len).write(0);
    }
}

unsafe fn finish_unit_buf(
    result: Result<(), String>,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    match result {
        Ok(()) => STATUS_OK,
        Err(msg) => {
            unsafe { write_err_buf(err_buf, err_buf_len, &msg) };
            STATUS_ERR
        }
    }
}

fn finish_unit_tls(result: Result<(), String>) -> *const c_char {
    match result {
        Ok(()) => store_tls_json(serialize_json(&OkResponse { ok: true })),
        Err(msg) => store_tls_json(error_json(&msg)),
    }
}

/// Open a SQLite connection (explicit out-buffer API).
///
/// Returns a positive connection handle on success, or a negative value on error while writing a
/// NUL-terminated error message into `err_buf` when `err_buf` is non-null and `err_buf_len > 0`.
///
/// # Safety
/// `path` must be null or a valid NUL-terminated string. If `err_buf` is non-null, it must be
/// writable for at least `err_buf_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_open_buf(
    path: *const c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i64 {
    let result = unsafe { cstr_to_str(path, "path") }.and_then(open_inner);
    match result {
        Ok(handle) => handle.id(),
        Err(msg) => {
            unsafe { write_err_buf(err_buf, err_buf_len, &msg) };
            OPEN_ERR
        }
    }
}

/// Close a SQLite connection handle (explicit out-buffer API).
///
/// Returns `0` on success or `-1` on error.
///
/// # Safety
/// If `err_buf` is non-null, it must be writable for at least `err_buf_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_close_buf(
    handle: i64,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    unsafe { finish_unit_buf(close_inner(handle), err_buf, err_buf_len) }
}

// Both return conventions decode the same borrowed inputs. Only the output lifetime differs.
unsafe fn statement<T: Serialize>(
    sql: *const c_char,
    params_json: *const c_char,
    run: impl FnOnce(&str, &str) -> Result<T, String>,
) -> Result<String, String> {
    let sql = unsafe { cstr_to_str(sql, "sql") }?;
    let params = unsafe { cstr_to_str(params_json, "params_json") }?;
    run(sql, params).map(|response| serialize_json(&response))
}

unsafe fn statement_buf(
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
    run: impl FnOnce() -> Result<String, String>,
) -> i32 {
    if out_json.is_null() {
        unsafe { write_err_buf(err_buf, err_buf_len, "out_json pointer is null") };
        return STATUS_ERR;
    }
    unsafe { out_json.write(std::ptr::null_mut()) };
    match run() {
        Ok(resp) => {
            let ptr = json_to_cstring(resp).into_raw();
            unsafe { out_json.write(ptr) };
            STATUS_OK
        }
        Err(msg) => {
            unsafe { write_err_buf(err_buf, err_buf_len, &msg) };
            STATUS_ERR
        }
    }
}

/// Execute a non-query SQL statement with typed JSON parameters (explicit out-buffer API).
///
/// On success, writes a heap-allocated JSON string (`{"ok":true,"rows_affected":...,"last_insert_id":...}`)
/// to `*out_json` and returns `0`. Callers must free `*out_json` with `tky_sqlite_free_string`.
///
/// # Safety
/// `sql` and `params_json` must be null or valid NUL-terminated strings. `out_json` must be null
/// or a valid writable pointer. If `err_buf` is non-null, it must be writable for at least
/// `err_buf_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_exec_buf(
    handle: i64,
    sql: *const c_char,
    params_json: *const c_char,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    unsafe {
        statement_buf(out_json, err_buf, err_buf_len, || {
            statement(sql, params_json, |sql, params| {
                exec_inner(handle, sql, params)
            })
        })
    }
}

/// Execute a query SQL statement with typed JSON parameters (explicit out-buffer API).
///
/// On success, writes a heap-allocated JSON string (`{"ok":true,"columns":[...],"rows":[...]}`)
/// to `*out_json` and returns `0`. Callers must free `*out_json` with `tky_sqlite_free_string`.
///
/// # Safety
/// `sql` and `params_json` must be null or valid NUL-terminated strings. `out_json` must be null
/// or a valid writable pointer. If `err_buf` is non-null, it must be writable for at least
/// `err_buf_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_query_buf(
    handle: i64,
    sql: *const c_char,
    params_json: *const c_char,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    unsafe {
        statement_buf(out_json, err_buf, err_buf_len, || {
            statement(sql, params_json, |sql, params| {
                query_inner(handle, sql, params)
            })
        })
    }
}

/// Execute `BEGIN IMMEDIATE` on the given connection handle (explicit out-buffer API).
///
/// # Safety
/// If `err_buf` is non-null, it must be writable for at least `err_buf_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_begin_immediate_buf(
    handle: i64,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    unsafe {
        finish_unit_buf(
            tx_exec_inner(handle, "BEGIN IMMEDIATE"),
            err_buf,
            err_buf_len,
        )
    }
}

/// Execute `COMMIT` on the given connection handle (explicit out-buffer API).
///
/// # Safety
/// If `err_buf` is non-null, it must be writable for at least `err_buf_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_commit_buf(
    handle: i64,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    unsafe { finish_unit_buf(tx_exec_inner(handle, "COMMIT"), err_buf, err_buf_len) }
}

/// Execute `ROLLBACK` on the given connection handle (explicit out-buffer API).
///
/// # Safety
/// If `err_buf` is non-null, it must be writable for at least `err_buf_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_rollback_buf(
    handle: i64,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    unsafe { finish_unit_buf(tx_exec_inner(handle, "ROLLBACK"), err_buf, err_buf_len) }
}

/// Free a string previously returned via `*out_json` by `tky_sqlite_exec_buf` or
/// `tky_sqlite_query_buf`. Passing null is a no-op.
///
/// # Safety
/// `ptr` must be null or a pointer previously allocated by this crate and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }
}

/// Open a SQLite connection (TLS-envelope API).
///
/// # Safety
/// `path` must be null or a valid NUL-terminated string. The returned pointer is owned by a
/// thread-local buffer and stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_open(path: *const c_char) -> *const c_char {
    let result = unsafe { cstr_to_str(path, "path") }.and_then(open_inner);
    match result {
        Ok(handle) => store_tls_json(serialize_json(&OpenResponse {
            ok: true,
            handle: handle.id(),
        })),
        Err(msg) => store_tls_json(error_json(&msg)),
    }
}

/// Close a SQLite connection handle (TLS-envelope API).
///
/// # Safety
/// The returned pointer is owned by a thread-local buffer and stays valid until the next
/// TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_close(handle: i64) -> *const c_char {
    finish_unit_tls(close_inner(handle))
}

/// Execute a non-query SQL statement with typed JSON parameters (TLS-envelope API).
///
/// # Safety
/// `sql` and `params_json` must be null or valid NUL-terminated strings. The returned pointer is
/// owned by a thread-local buffer and stays valid until the next TLS-envelope call on the same
/// thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_exec(
    handle: i64,
    sql: *const c_char,
    params_json: *const c_char,
) -> *const c_char {
    let result = unsafe {
        statement(sql, params_json, |sql, params| {
            exec_inner(handle, sql, params)
        })
    };
    store_tls_json(result.unwrap_or_else(|msg| error_json(&msg)))
}

/// Execute a query SQL statement with typed JSON parameters (TLS-envelope API).
///
/// # Safety
/// `sql` and `params_json` must be null or valid NUL-terminated strings. The returned pointer is
/// owned by a thread-local buffer and stays valid until the next TLS-envelope call on the same
/// thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_query(
    handle: i64,
    sql: *const c_char,
    params_json: *const c_char,
) -> *const c_char {
    let result = unsafe {
        statement(sql, params_json, |sql, params| {
            query_inner(handle, sql, params)
        })
    };
    store_tls_json(result.unwrap_or_else(|msg| error_json(&msg)))
}

/// Execute `BEGIN IMMEDIATE` on the given connection handle (TLS-envelope API).
///
/// # Safety
/// The returned pointer is owned by a thread-local buffer and stays valid until the next
/// TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_begin_immediate(handle: i64) -> *const c_char {
    finish_unit_tls(tx_exec_inner(handle, "BEGIN IMMEDIATE"))
}

/// Execute `COMMIT` on the given connection handle (TLS-envelope API).
///
/// # Safety
/// The returned pointer is owned by a thread-local buffer and stays valid until the next
/// TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_commit(handle: i64) -> *const c_char {
    finish_unit_tls(tx_exec_inner(handle, "COMMIT"))
}

/// Execute `ROLLBACK` on the given connection handle (TLS-envelope API).
///
/// # Safety
/// The returned pointer is owned by a thread-local buffer and stays valid until the next
/// TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_rollback(handle: i64) -> *const c_char {
    finish_unit_tls(tx_exec_inner(handle, "ROLLBACK"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value as JsonValue, json};
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

    fn temp_db_path() -> PathBuf {
        let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        std::env::temp_dir().join(format!(
            "tky_sqlite_bridge_test_{}_{seq}.sqlite3",
            std::process::id()
        ))
    }

    fn read_cstr_buf(buf: &[c_char]) -> Result<String, String> {
        let cstr = unsafe { CStr::from_ptr(buf.as_ptr()) };
        cstr.to_str()
            .map(ToOwned::to_owned)
            .map_err(|e| format!("non-UTF8 buffer: {e}"))
    }

    #[test]
    fn null_response_is_distinct_from_invalid_json() {
        assert_eq!(
            parse_tls_ptr(std::ptr::null()).err().as_deref(),
            Some("TLS pointer was null")
        );
        assert_eq!(
            take_out_json(std::ptr::null_mut()).err().as_deref(),
            Some("out_json pointer was null")
        );
        assert!(parse_tls_ptr(c"invalid".as_ptr()).is_err());
        assert!(take_out_json(c"invalid".to_owned().into_raw()).is_err());
    }

    fn parse_tls_ptr(ptr: *const c_char) -> Result<JsonValue, String> {
        if ptr.is_null() {
            return Err("TLS pointer was null".to_string());
        }
        let s = unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .map_err(|e| format!("TLS string was not UTF-8: {e}"))?;
        serde_json::from_str(s).map_err(|e| format!("invalid TLS JSON `{s}`: {e}"))
    }

    fn take_out_json(ptr: *mut c_char) -> Result<JsonValue, String> {
        if ptr.is_null() {
            return Err("out_json pointer was null".to_string());
        }
        let parsed = unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .map_err(|e| format!("out_json was not UTF-8: {e}"))
            .and_then(|s| serde_json::from_str(s).map_err(|e| format!("invalid JSON `{s}`: {e}")));
        unsafe { tky_sqlite_free_string(ptr) };
        parsed
    }

    fn cstr(s: &str) -> Result<CString, String> {
        CString::new(s).map_err(|e| format!("CString error for `{s}`: {e}"))
    }

    #[test]
    fn ownership_plan_releases_each_connection_once() -> Result<(), String> {
        let plan: JsonValue =
            serde_json::from_str(include_str!("../../../bridges/ownership/plan.json"))
                .map_err(|err| err.to_string())?;
        let cases = plan["cases"].as_array().ok_or("missing ownership cases")?;
        assert_eq!(cases.len(), 2);
        for case in cases {
            let mut handle = 0;
            let mut connection = std::sync::Weak::new();
            for step in case["steps"].as_array().ok_or("missing steps")? {
                match step["action"].as_str().ok_or("missing action")? {
                    "acquire" => {
                        handle = unsafe {
                            tky_sqlite_open_buf(c":memory:".as_ptr(), std::ptr::null_mut(), 0)
                        };
                        connection = Arc::downgrade(&get_connection(handle)?);
                        assert!(connection.upgrade().is_some());
                    }
                    action @ ("release" | "repeat_release") => {
                        let result = parse_tls_ptr(unsafe { tky_sqlite_close(handle) })?;
                        assert_eq!(result["ok"], action == "release");
                        assert!(connection.upgrade().is_none());
                    }
                    action => return Err(format!("unknown ownership action {action}")),
                }
            }
            assert!(handle > 0 && get_connection(handle).is_err());
        }
        Ok(())
    }

    #[test]
    fn owned_result_survives_close_and_stale_query_clears_output() -> Result<(), String> {
        unsafe {
            let handle = tky_sqlite_open_buf(c":memory:".as_ptr(), std::ptr::null_mut(), 0);
            assert!(handle > 0);
            let connection = Arc::downgrade(&get_connection(handle)?);
            let query = |out: &mut *mut c_char| {
                tky_sqlite_query_buf(
                    handle,
                    c"SELECT 42".as_ptr(),
                    c"[]".as_ptr(),
                    out,
                    std::ptr::null_mut(),
                    0,
                )
            };
            let mut owned = std::ptr::null_mut();
            assert_eq!(query(&mut owned), STATUS_OK);
            assert_eq!(
                tky_sqlite_close_buf(handle, std::ptr::null_mut(), 0),
                STATUS_OK
            );
            assert!(connection.upgrade().is_none());
            let mut stale = owned;
            assert_eq!(query(&mut stale), STATUS_ERR);
            assert!(stale.is_null());
            assert_eq!(take_out_json(owned)?["ok"], true);
            tky_sqlite_free_string(std::ptr::null_mut());
        }
        Ok(())
    }

    #[test]
    fn buf_api_crud_all_param_and_cell_types() -> Result<(), String> {
        let mut err_buf = [0 as c_char; 512];
        let mem = cstr(":memory:")?;
        let handle =
            unsafe { tky_sqlite_open_buf(mem.as_ptr(), err_buf.as_mut_ptr(), err_buf.len()) };
        assert!(handle > 0);

        let create_sql = cstr(
            "CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, n INTEGER, flag INTEGER, label TEXT, note TEXT, score REAL, raw BLOB, UNIQUE(label))",
        )?;
        let empty_params = cstr("[]")?;
        let mut out: *mut c_char = std::ptr::null_mut();
        assert_eq!(
            unsafe {
                tky_sqlite_exec_buf(
                    handle,
                    create_sql.as_ptr(),
                    empty_params.as_ptr(),
                    &mut out,
                    err_buf.as_mut_ptr(),
                    err_buf.len(),
                )
            },
            STATUS_OK
        );
        let create_resp = take_out_json(out)?;
        assert_eq!(create_resp["ok"], json!(true));

        let insert_sql = cstr(
            "INSERT INTO items (n, flag, label, note, score, raw) VALUES (?1, ?2, ?3, ?4, 1.5, X'0A0BFF')",
        )?;
        let insert_params = cstr(
            r#"[{"t":"int","v":42},{"t":"bool","v":true},{"t":"str","v":"alpha"},{"t":"null"}]"#,
        )?;
        assert_eq!(
            unsafe {
                tky_sqlite_exec_buf(
                    handle,
                    insert_sql.as_ptr(),
                    insert_params.as_ptr(),
                    &mut out,
                    err_buf.as_mut_ptr(),
                    err_buf.len(),
                )
            },
            STATUS_OK
        );
        let insert_resp = take_out_json(out)?;
        assert_eq!(
            insert_resp,
            json!({"ok": true, "rows_affected": 1, "last_insert_id": 1})
        );

        let insert_params_2 = cstr(
            r#"[{"t":"int","v":-7},{"t":"bool","v":false},{"t":"str","v":"beta"},{"t":"str","v":"kept"}]"#,
        )?;
        assert_eq!(
            unsafe {
                tky_sqlite_exec_buf(
                    handle,
                    insert_sql.as_ptr(),
                    insert_params_2.as_ptr(),
                    &mut out,
                    err_buf.as_mut_ptr(),
                    err_buf.len(),
                )
            },
            STATUS_OK
        );
        let insert_resp_2 = take_out_json(out)?;
        assert_eq!(
            insert_resp_2,
            json!({"ok": true, "rows_affected": 1, "last_insert_id": 2})
        );

        let query_sql =
            cstr("SELECT id, n, flag, label, note, score, raw FROM items ORDER BY id ASC")?;
        assert_eq!(
            unsafe {
                tky_sqlite_query_buf(
                    handle,
                    query_sql.as_ptr(),
                    empty_params.as_ptr(),
                    &mut out,
                    err_buf.as_mut_ptr(),
                    err_buf.len(),
                )
            },
            STATUS_OK
        );
        let query_resp = take_out_json(out)?;
        assert_eq!(
            query_resp,
            json!({
                "ok": true,
                "columns": ["id", "n", "flag", "label", "note", "score", "raw"],
                "rows": [
                    [
                        {"t": "int", "v": 1},
                        {"t": "int", "v": 42},
                        {"t": "int", "v": 1},
                        {"t": "str", "v": "alpha"},
                        {"t": "null"},
                        {"t": "str", "v": "1.5"},
                        {"t": "str", "v": "0a0bff"}
                    ],
                    [
                        {"t": "int", "v": 2},
                        {"t": "int", "v": -7},
                        {"t": "int", "v": 0},
                        {"t": "str", "v": "beta"},
                        {"t": "str", "v": "kept"},
                        {"t": "str", "v": "1.5"},
                        {"t": "str", "v": "0a0bff"}
                    ]
                ]
            })
        );

        // Unique constraint violation surfaces as an error.
        let dup_rc = unsafe {
            tky_sqlite_exec_buf(
                handle,
                insert_sql.as_ptr(),
                insert_params.as_ptr(),
                &mut out,
                err_buf.as_mut_ptr(),
                err_buf.len(),
            )
        };
        assert_eq!(dup_rc, STATUS_ERR);
        assert!(out.is_null());
        let dup_err = read_cstr_buf(&err_buf)?;
        assert!(dup_err.contains("UNIQUE"));

        // Freeing null is safe.
        unsafe { tky_sqlite_free_string(std::ptr::null_mut()) };

        assert_eq!(
            unsafe { tky_sqlite_close_buf(handle, err_buf.as_mut_ptr(), err_buf.len()) },
            STATUS_OK
        );
        assert_eq!(
            unsafe { tky_sqlite_close_buf(handle, err_buf.as_mut_ptr(), err_buf.len()) },
            STATUS_ERR
        );
        let closed_err = read_cstr_buf(&err_buf)?;
        assert!(closed_err.contains("unknown SQLite handle"));
        Ok(())
    }

    #[test]
    fn buf_api_transactions_and_temp_file_persistence() -> Result<(), String> {
        let path = temp_db_path();
        let path_str = path
            .to_str()
            .ok_or_else(|| "temp path was not UTF-8".to_string())?;
        let path_c = cstr(path_str)?;
        let mut err_buf = [0 as c_char; 512];
        let mut out: *mut c_char = std::ptr::null_mut();
        let empty = cstr("[]")?;

        let h1 =
            unsafe { tky_sqlite_open_buf(path_c.as_ptr(), err_buf.as_mut_ptr(), err_buf.len()) };
        assert!(h1 > 0);
        let ddl = cstr("CREATE TABLE kv (k TEXT PRIMARY KEY, v INTEGER)")?;
        assert_eq!(
            unsafe {
                tky_sqlite_exec_buf(
                    h1,
                    ddl.as_ptr(),
                    empty.as_ptr(),
                    &mut out,
                    err_buf.as_mut_ptr(),
                    err_buf.len(),
                )
            },
            STATUS_OK
        );
        let _ = take_out_json(out)?;

        let ins = cstr("INSERT INTO kv (k, v) VALUES (?1, ?2)")?;
        let p_commit = cstr(r#"[{"t":"str","v":"keep"},{"t":"int","v":10}]"#)?;
        let p_rollback = cstr(r#"[{"t":"str","v":"drop"},{"t":"int","v":20}]"#)?;

        assert_eq!(
            unsafe { tky_sqlite_begin_immediate_buf(h1, err_buf.as_mut_ptr(), err_buf.len()) },
            STATUS_OK
        );
        assert_eq!(
            unsafe {
                tky_sqlite_exec_buf(
                    h1,
                    ins.as_ptr(),
                    p_commit.as_ptr(),
                    &mut out,
                    err_buf.as_mut_ptr(),
                    err_buf.len(),
                )
            },
            STATUS_OK
        );
        let _ = take_out_json(out)?;
        assert_eq!(
            unsafe { tky_sqlite_commit_buf(h1, err_buf.as_mut_ptr(), err_buf.len()) },
            STATUS_OK
        );

        assert_eq!(
            unsafe { tky_sqlite_begin_immediate_buf(h1, err_buf.as_mut_ptr(), err_buf.len()) },
            STATUS_OK
        );
        assert_eq!(
            unsafe {
                tky_sqlite_exec_buf(
                    h1,
                    ins.as_ptr(),
                    p_rollback.as_ptr(),
                    &mut out,
                    err_buf.as_mut_ptr(),
                    err_buf.len(),
                )
            },
            STATUS_OK
        );
        let _ = take_out_json(out)?;
        assert_eq!(
            unsafe { tky_sqlite_rollback_buf(h1, err_buf.as_mut_ptr(), err_buf.len()) },
            STATUS_OK
        );

        assert_eq!(
            unsafe { tky_sqlite_close_buf(h1, err_buf.as_mut_ptr(), err_buf.len()) },
            STATUS_OK
        );

        // Reopen file to verify committed row persisted and rolled-back row did not.
        let h2 =
            unsafe { tky_sqlite_open_buf(path_c.as_ptr(), err_buf.as_mut_ptr(), err_buf.len()) };
        assert!(h2 > 0);
        let sel = cstr("SELECT k, v FROM kv ORDER BY k ASC")?;
        assert_eq!(
            unsafe {
                tky_sqlite_query_buf(
                    h2,
                    sel.as_ptr(),
                    empty.as_ptr(),
                    &mut out,
                    err_buf.as_mut_ptr(),
                    err_buf.len(),
                )
            },
            STATUS_OK
        );
        let resp = take_out_json(out)?;
        assert_eq!(
            resp,
            json!({
                "ok": true,
                "columns": ["k", "v"],
                "rows": [[{"t": "str", "v": "keep"}, {"t": "int", "v": 10}]]
            })
        );
        assert_eq!(
            unsafe { tky_sqlite_close_buf(h2, err_buf.as_mut_ptr(), err_buf.len()) },
            STATUS_OK
        );
        let _ = std::fs::remove_file(&path);
        Ok(())
    }

    #[test]
    fn tls_api_crud_transactions_and_errors() -> Result<(), String> {
        let mem = cstr(":memory:")?;
        let open_resp = parse_tls_ptr(unsafe { tky_sqlite_open(mem.as_ptr()) })?;
        assert_eq!(open_resp["ok"], json!(true));
        let handle = open_resp["handle"]
            .as_i64()
            .ok_or_else(|| "missing handle in open response".to_string())?;
        assert!(handle > 0);

        let ddl = cstr("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT, done INTEGER)")?;
        let empty = cstr("[]")?;
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_exec(handle, ddl.as_ptr(), empty.as_ptr()) })?,
            json!({"ok": true, "rows_affected": 0, "last_insert_id": 0})
        );

        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_begin_immediate(handle) })?,
            json!({"ok": true})
        );
        let ins = cstr("INSERT INTO notes (body, done) VALUES (?1, ?2)")?;
        let params = cstr(r#"[{"t":"str","v":"hello"},{"t":"bool","v":true}]"#)?;
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_exec(handle, ins.as_ptr(), params.as_ptr()) })?,
            json!({"ok": true, "rows_affected": 1, "last_insert_id": 1})
        );
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_commit(handle) })?,
            json!({"ok": true})
        );

        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_begin_immediate(handle) })?,
            json!({"ok": true})
        );
        let p_rb = cstr(r#"[{"t":"str","v":"reverted"},{"t":"bool","v":false}]"#)?;
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_exec(handle, ins.as_ptr(), p_rb.as_ptr()) })?,
            json!({"ok": true, "rows_affected": 1, "last_insert_id": 2})
        );
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_rollback(handle) })?,
            json!({"ok": true})
        );

        let sel = cstr("SELECT id, body, done FROM notes ORDER BY id ASC")?;
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_query(handle, sel.as_ptr(), empty.as_ptr()) })?,
            json!({
                "ok": true,
                "columns": ["id", "body", "done"],
                "rows": [[
                    {"t": "int", "v": 1},
                    {"t": "str", "v": "hello"},
                    {"t": "int", "v": 1}
                ]]
            })
        );

        // SQL syntax error.
        let bad_sql = cstr("SELECT FROM WHERE")?;
        let syn_err =
            parse_tls_ptr(unsafe { tky_sqlite_query(handle, bad_sql.as_ptr(), empty.as_ptr()) })?;
        assert_eq!(syn_err["ok"], json!(false));
        assert!(syn_err["error"].as_str().is_some());

        // Invalid params JSON (unknown field, bad tag, malformed JSON).
        let bad_json = cstr(r#"[{"t":"null","extra":1}]"#)?;
        let json_err =
            parse_tls_ptr(unsafe { tky_sqlite_exec(handle, ins.as_ptr(), bad_json.as_ptr()) })?;
        assert_eq!(json_err["ok"], json!(false));
        assert!(
            json_err["error"]
                .as_str()
                .is_some_and(|s| s.contains("invalid params JSON"))
        );

        let bad_tag = cstr(r#"[{"t":"float","v":1.5}]"#)?;
        let tag_err =
            parse_tls_ptr(unsafe { tky_sqlite_exec(handle, ins.as_ptr(), bad_tag.as_ptr()) })?;
        assert_eq!(tag_err["ok"], json!(false));

        let malformed = cstr("not-json")?;
        let malformed_err =
            parse_tls_ptr(unsafe { tky_sqlite_query(handle, sel.as_ptr(), malformed.as_ptr()) })?;
        assert_eq!(malformed_err["ok"], json!(false));

        // Invalid handles and null pointers.
        let neg_err = parse_tls_ptr(unsafe { tky_sqlite_close(-5) })?;
        assert_eq!(neg_err["ok"], json!(false));
        assert!(
            neg_err["error"]
                .as_str()
                .is_some_and(|s| s.contains("invalid SQLite handle"))
        );

        let zero_err = parse_tls_ptr(unsafe { tky_sqlite_begin_immediate(0) })?;
        assert_eq!(zero_err["ok"], json!(false));

        let null_path_err = parse_tls_ptr(unsafe { tky_sqlite_open(std::ptr::null()) })?;
        assert_eq!(null_path_err["ok"], json!(false));
        assert!(
            null_path_err["error"]
                .as_str()
                .is_some_and(|s| s.contains("path pointer is null"))
        );

        let null_sql_err =
            parse_tls_ptr(unsafe { tky_sqlite_exec(handle, std::ptr::null(), empty.as_ptr()) })?;
        assert_eq!(null_sql_err["ok"], json!(false));

        let null_params_err =
            parse_tls_ptr(unsafe { tky_sqlite_query(handle, sel.as_ptr(), std::ptr::null()) })?;
        assert_eq!(null_params_err["ok"], json!(false));

        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_close(handle) })?,
            json!({"ok": true})
        );
        Ok(())
    }

    #[test]
    fn error_buffers_preserve_utf8_boundaries_and_escape_nuls() {
        let mut buf = [1; 4];
        unsafe { write_err_buf(buf.as_mut_ptr(), buf.len(), "x日") };
        assert_eq!(read_cstr_buf(&buf).unwrap(), "x");
        unsafe { write_err_buf(buf.as_mut_ptr(), buf.len(), "x\0y") };
        assert_eq!(read_cstr_buf(&buf).unwrap(), "x y");
        assert_eq!(json_to_cstring("x\0y".into()).to_bytes(), br"x\u0000y");
    }

    #[test]
    fn buf_api_null_ptr_and_error_truncation() -> Result<(), String> {
        let mut small = [0 as c_char; 8];
        let rc = unsafe { tky_sqlite_open_buf(std::ptr::null(), small.as_mut_ptr(), small.len()) };
        assert_eq!(rc, OPEN_ERR);
        let msg = read_cstr_buf(&small)?;
        assert_eq!(msg, "path po");

        let mem = cstr(":memory:")?;
        let mut err_buf = [0 as c_char; 128];
        let h = unsafe { tky_sqlite_open_buf(mem.as_ptr(), err_buf.as_mut_ptr(), err_buf.len()) };
        assert!(h > 0);
        let sel = cstr("SELECT 1")?;
        let empty = cstr("[]")?;
        assert_eq!(
            unsafe {
                tky_sqlite_exec_buf(
                    h,
                    sel.as_ptr(),
                    empty.as_ptr(),
                    std::ptr::null_mut(),
                    err_buf.as_mut_ptr(),
                    err_buf.len(),
                )
            },
            STATUS_ERR
        );
        assert!(read_cstr_buf(&err_buf)?.contains("out_json pointer is null"));
        assert_eq!(
            unsafe {
                tky_sqlite_query_buf(
                    h,
                    sel.as_ptr(),
                    empty.as_ptr(),
                    std::ptr::null_mut(),
                    err_buf.as_mut_ptr(),
                    err_buf.len(),
                )
            },
            STATUS_ERR
        );
        assert!(read_cstr_buf(&err_buf)?.contains("out_json pointer is null"));
        assert_eq!(
            unsafe { tky_sqlite_close_buf(h, err_buf.as_mut_ptr(), err_buf.len()) },
            STATUS_OK
        );
        Ok(())
    }
}
