use std::cell::RefCell;
use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

use rusqlite::config::DbConfig;
use rusqlite::hooks::{AuthAction, AuthContext, Authorization};
use rusqlite::limits::Limit;
use rusqlite::types::{Value as SqlValue, ValueRef};
use rusqlite::{Connection, OpenFlags, params_from_iter};
use serde::{Deserialize, Serialize};

const MAX_OPEN_CONNECTIONS: usize = 1_024;
const MAX_PATH_BYTES: usize = 4_096;
const MAX_INPUT_BYTES: usize = 4 * 1024 * 1024;
const MAX_QUERY_ROWS: usize = 100_000;
const MAX_QUERY_RESPONSE_BYTES: usize = 16 * 1024 * 1024;

const SQLITE_MAX_LENGTH: i32 = 16 * 1024 * 1024;
const SQLITE_MAX_SQL_LENGTH: i32 = 4 * 1024 * 1024;
const SQLITE_MAX_COLUMN: i32 = 1_000;
const SQLITE_MAX_EXPR_DEPTH: i32 = 256;
const SQLITE_MAX_COMPOUND_SELECT: i32 = 128;
const SQLITE_MAX_VDBE_OP: i32 = 10_000_000;
const SQLITE_MAX_LIKE_PATTERN_LENGTH: i32 = 4_096;
const SQLITE_MAX_VARIABLE_NUMBER: i32 = 10_000;
const SQLITE_MAX_TRIGGER_DEPTH: i32 = 64;

const PROGRESS_STEP_INTERVAL: i32 = 10_000;
const MAX_PROGRESS_TICKS: u64 = 5_000;
const MAX_STMT_DURATION: Duration = Duration::from_secs(30);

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

struct ManagedConn {
    conn: Connection,
    tx_owner: i64,
}

impl ManagedConn {
    fn new(conn: Connection) -> Self {
        Self { conn, tx_owner: 0 }
    }

    fn sync_autocommit(&mut self) {
        if self.conn.is_autocommit() {
            self.tx_owner = 0;
        }
    }

    fn check_owner(&mut self, fiber_id: i64) -> Result<(), String> {
        self.sync_autocommit();
        if self.tx_owner != 0 && self.tx_owner != fiber_id {
            return Err(format!(
                "SQLite connection has active transaction owned by fiber {}",
                self.tx_owner
            ));
        }
        Ok(())
    }
}

struct HandleRegistry {
    next_id: i64,
    conns: HashMap<i64, Arc<Mutex<ManagedConn>>>,
}

impl HandleRegistry {
    fn new() -> Self {
        Self {
            next_id: 1,
            conns: HashMap::new(),
        }
    }

    fn insert(&mut self, conn: Connection) -> Result<ConnectionHandle, String> {
        if self.conns.len() >= MAX_OPEN_CONNECTIONS {
            return Err(format!(
                "SQLite open connection limit exceeded ({MAX_OPEN_CONNECTIONS})"
            ));
        }
        let id = self.next_id;
        let handle = ConnectionHandle::try_from(id)?;
        let next = id
            .checked_add(1)
            .ok_or_else(|| "SQLite connection handle space exhausted".to_string())?;
        self.next_id = next;
        self.conns
            .insert(handle.id(), Arc::new(Mutex::new(ManagedConn::new(conn))));
        Ok(handle)
    }

    fn get(&self, handle: ConnectionHandle) -> Option<Arc<Mutex<ManagedConn>>> {
        self.conns.get(&handle.id()).cloned()
    }

    fn remove(&mut self, handle: ConnectionHandle) -> Option<Arc<Mutex<ManagedConn>>> {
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

fn get_connection(raw_handle: i64) -> Result<Arc<Mutex<ManagedConn>>, String> {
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

struct ProgressGuard<'a> {
    conn: &'a mut Connection,
}

impl<'a> ProgressGuard<'a> {
    fn install(conn: &'a mut Connection) -> Result<Self, String> {
        let started = Instant::now();
        let mut ticks: u64 = 0;
        conn.progress_handler(
            PROGRESS_STEP_INTERVAL,
            Some(move || {
                ticks = ticks.saturating_add(1);
                ticks > MAX_PROGRESS_TICKS || started.elapsed() >= MAX_STMT_DURATION
            }),
        )
        .map_err(|e| format!("SQLite progress handler error: {e}"))?;
        Ok(Self { conn })
    }

    fn conn(&mut self) -> &mut Connection {
        self.conn
    }
}

impl Drop for ProgressGuard<'_> {
    fn drop(&mut self) {
        let _ = self.conn.progress_handler(0, None::<fn() -> bool>);
    }
}

fn configure_connection(conn: &mut Connection) -> Result<(), String> {
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_DEFENSIVE, true)
        .map_err(|e| format!("SQLite defensive config error: {e}"))?;
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_TRUSTED_SCHEMA, false)
        .map_err(|e| format!("SQLite trusted_schema config error: {e}"))?;
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_WRITABLE_SCHEMA, false)
        .map_err(|e| format!("SQLite writable_schema config error: {e}"))?;

    for (limit, value) in [
        (Limit::SQLITE_LIMIT_LENGTH, SQLITE_MAX_LENGTH),
        (Limit::SQLITE_LIMIT_SQL_LENGTH, SQLITE_MAX_SQL_LENGTH),
        (Limit::SQLITE_LIMIT_COLUMN, SQLITE_MAX_COLUMN),
        (Limit::SQLITE_LIMIT_EXPR_DEPTH, SQLITE_MAX_EXPR_DEPTH),
        (
            Limit::SQLITE_LIMIT_COMPOUND_SELECT,
            SQLITE_MAX_COMPOUND_SELECT,
        ),
        (Limit::SQLITE_LIMIT_VDBE_OP, SQLITE_MAX_VDBE_OP),
        (
            Limit::SQLITE_LIMIT_LIKE_PATTERN_LENGTH,
            SQLITE_MAX_LIKE_PATTERN_LENGTH,
        ),
        (
            Limit::SQLITE_LIMIT_VARIABLE_NUMBER,
            SQLITE_MAX_VARIABLE_NUMBER,
        ),
        (Limit::SQLITE_LIMIT_TRIGGER_DEPTH, SQLITE_MAX_TRIGGER_DEPTH),
        (Limit::SQLITE_LIMIT_ATTACHED, 0),
    ] {
        conn.set_limit(limit, value)
            .map_err(|e| format!("SQLite limit configuration error ({limit:?}): {e}"))?;
    }

    conn.authorizer(Some(|ctx: AuthContext<'_>| match ctx.action {
        AuthAction::Attach { .. } | AuthAction::Detach { .. } => Authorization::Deny,
        AuthAction::Pragma { pragma_name, .. }
            if pragma_name.eq_ignore_ascii_case("writable_schema")
                || pragma_name.eq_ignore_ascii_case("temp_store_directory")
                || pragma_name.eq_ignore_ascii_case("data_store_directory") =>
        {
            Authorization::Deny
        }
        AuthAction::Function { function_name }
            if function_name.eq_ignore_ascii_case("load_extension") =>
        {
            Authorization::Deny
        }
        _ => Authorization::Allow,
    }))
    .map_err(|e| format!("SQLite authorizer setup error: {e}"))?;
    Ok(())
}

fn open_inner(path: &str) -> Result<ConnectionHandle, String> {
    if path.trim().is_empty() {
        return Err("SQLite path must not be empty".to_string());
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_WRITE
        | OpenFlags::SQLITE_OPEN_CREATE
        | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let mut conn = if path == ":memory:" {
        Connection::open_in_memory_with_flags(flags)
    } else {
        Connection::open_with_flags(path, flags)
    }
    .map_err(|e| format!("SQLite open error: {e}"))?;
    configure_connection(&mut conn)?;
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

fn exec_inner_for(
    raw_handle: i64,
    fiber_id: i64,
    sql: &str,
    params_json: &str,
) -> Result<ExecResponse, String> {
    let params = decode_params(params_json)?;
    let conn_arc = get_connection(raw_handle)?;
    let mut managed = lock_or_err(&conn_arc, "SQLite connection")?;
    managed.check_owner(fiber_id)?;
    let guard = ProgressGuard::install(&mut managed.conn)?;
    let affected = guard
        .conn
        .execute(sql, params_from_iter(params))
        .map_err(|e| format!("SQLite execute error: {e}"))?;
    let rows_affected = i64::try_from(affected).unwrap_or(i64::MAX);
    let last_insert_id = guard.conn.last_insert_rowid();
    drop(guard);
    managed.sync_autocommit();
    if !managed.conn.is_autocommit() && managed.tx_owner == 0 && fiber_id > 0 {
        managed.tx_owner = fiber_id;
    }
    Ok(ExecResponse {
        ok: true,
        rows_affected,
        last_insert_id,
    })
}

fn exec_inner(raw_handle: i64, sql: &str, params_json: &str) -> Result<ExecResponse, String> {
    exec_inner_for(raw_handle, 0, sql, params_json)
}

fn projected_cell_bytes(value: ValueRef<'_>) -> usize {
    match value {
        ValueRef::Null => 12,
        ValueRef::Integer(_) => 28,
        ValueRef::Real(_) => 32,
        ValueRef::Text(bytes) => bytes.len().saturating_add(18),
        ValueRef::Blob(bytes) => bytes.len().saturating_mul(2).saturating_add(18),
    }
}

fn query_inner_for(
    raw_handle: i64,
    fiber_id: i64,
    sql: &str,
    params_json: &str,
) -> Result<QueryResponse, String> {
    let params = decode_params(params_json)?;
    let conn_arc = get_connection(raw_handle)?;
    let mut managed = lock_or_err(&conn_arc, "SQLite connection")?;
    managed.check_owner(fiber_id)?;
    let mut guard = ProgressGuard::install(&mut managed.conn)?;
    let mut stmt = guard
        .conn()
        .prepare(sql)
        .map_err(|e| format!("SQLite prepare error: {e}"))?;
    let columns: Vec<String> = stmt.column_names().map(ToOwned::to_owned).collect();
    let mut total_bytes: usize = 64;
    for col in &columns {
        total_bytes = total_bytes.saturating_add(col.len().saturating_add(3));
    }
    if total_bytes > MAX_QUERY_RESPONSE_BYTES {
        return Err(format!(
            "SQLite query response exceeds limit ({MAX_QUERY_RESPONSE_BYTES} bytes)"
        ));
    }
    let col_count = columns.len();
    let mut rows_iter = stmt
        .query(params_from_iter(params))
        .map_err(|e| format!("SQLite query error: {e}"))?;
    let mut rows = Vec::new();
    while let Some(row) = rows_iter
        .next()
        .map_err(|e| format!("SQLite row fetch error: {e}"))?
    {
        if rows.len() >= MAX_QUERY_ROWS {
            return Err(format!(
                "SQLite query exceeded maximum row count ({MAX_QUERY_ROWS})"
            ));
        }
        let mut cells = Vec::with_capacity(col_count);
        for idx in 0..col_count {
            let value_ref = row
                .get_ref(idx)
                .map_err(|e| format!("SQLite column {idx} read error: {e}"))?;
            total_bytes = total_bytes.saturating_add(projected_cell_bytes(value_ref));
            if total_bytes > MAX_QUERY_RESPONSE_BYTES {
                return Err(format!(
                    "SQLite query response exceeds limit ({MAX_QUERY_RESPONSE_BYTES} bytes)"
                ));
            }
            cells.push(SqlCell::from(value_ref));
        }
        rows.push(cells);
    }
    drop(rows_iter);
    drop(stmt);
    drop(guard);
    managed.sync_autocommit();
    Ok(QueryResponse {
        ok: true,
        columns,
        rows,
    })
}

fn query_inner(raw_handle: i64, sql: &str, params_json: &str) -> Result<QueryResponse, String> {
    query_inner_for(raw_handle, 0, sql, params_json)
}

fn tx_owner_inner(raw_handle: i64) -> i64 {
    let Ok(conn_arc) = get_connection(raw_handle) else {
        return 0;
    };
    let Ok(mut managed) = lock_or_err(&conn_arc, "SQLite connection") else {
        return 0;
    };
    managed.sync_autocommit();
    managed.tx_owner
}

fn tx_exec_inner(raw_handle: i64, sql: &'static str) -> Result<(), String> {
    let conn_arc = get_connection(raw_handle)?;
    let mut managed = lock_or_err(&conn_arc, "SQLite connection")?;
    managed.check_owner(0)?;
    let guard = ProgressGuard::install(&mut managed.conn)?;
    guard
        .conn
        .execute(sql, [])
        .map(|_| ())
        .map_err(|e| format!("SQLite transaction error ({sql}): {e}"))?;
    drop(guard);
    managed.sync_autocommit();
    Ok(())
}

fn tx_begin_fiber_inner(raw_handle: i64, fiber_id: i64) -> Result<(), String> {
    if fiber_id <= 0 {
        return Err("SQLite transaction fiber_id must be positive".to_string());
    }
    let conn_arc = get_connection(raw_handle)?;
    let mut managed = lock_or_err(&conn_arc, "SQLite connection")?;
    managed.check_owner(fiber_id)?;
    if managed.tx_owner == fiber_id {
        return Err("SQLite transaction is already active on this fiber".to_string());
    }
    let guard = ProgressGuard::install(&mut managed.conn)?;
    guard
        .conn
        .execute("BEGIN IMMEDIATE", [])
        .map(|_| ())
        .map_err(|e| format!("SQLite transaction error (BEGIN IMMEDIATE): {e}"))?;
    drop(guard);
    managed.tx_owner = fiber_id;
    Ok(())
}

fn tx_end_fiber_inner(raw_handle: i64, fiber_id: i64, sql: &'static str) -> Result<(), String> {
    if fiber_id <= 0 {
        return Err("SQLite transaction fiber_id must be positive".to_string());
    }
    let conn_arc = get_connection(raw_handle)?;
    let mut managed = lock_or_err(&conn_arc, "SQLite connection")?;
    managed.sync_autocommit();
    if managed.tx_owner != fiber_id {
        return Err(format!(
            "SQLite transaction ({sql}) rejected: owned by fiber {}, caller is fiber {fiber_id}",
            managed.tx_owner
        ));
    }
    let guard = ProgressGuard::install(&mut managed.conn)?;
    let res = guard
        .conn
        .execute(sql, [])
        .map(|_| ())
        .map_err(|e| format!("SQLite transaction error ({sql}): {e}"));
    drop(guard);
    managed.sync_autocommit();
    res
}

unsafe fn cstr_to_str<'a>(
    ptr: *const c_char,
    name: &str,
    max_bytes: usize,
) -> Result<&'a str, String> {
    if ptr.is_null() {
        return Err(format!("{name} pointer is null"));
    }
    let bytes = unsafe { CStr::from_ptr(ptr) }.to_bytes();
    if bytes.len() > max_bytes {
        return Err(format!("{name} exceeds maximum length ({max_bytes} bytes)"));
    }
    std::str::from_utf8(bytes).map_err(|e| format!("{name} is not valid UTF-8: {e}"))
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

fn finish_unit_tls(result: Result<(), String>) -> *const c_char {
    match result {
        Ok(()) => store_tls_json(serialize_json(&OkResponse { ok: true })),
        Err(msg) => store_tls_json(error_json(&msg)),
    }
}

unsafe fn statement<T: Serialize>(
    sql: *const c_char,
    params_json: *const c_char,
    run: impl FnOnce(&str, &str) -> Result<T, String>,
) -> Result<String, String> {
    let sql = unsafe { cstr_to_str(sql, "sql", MAX_INPUT_BYTES) }?;
    let params = unsafe { cstr_to_str(params_json, "params_json", MAX_INPUT_BYTES) }?;
    run(sql, params).map(|response| serialize_json(&response))
}

/// Open a SQLite connection (TLS-envelope API).
///
/// # Safety
/// `path` must be null or a valid NUL-terminated string. The returned pointer is owned by a
/// thread-local buffer and stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_open(path: *const c_char) -> *const c_char {
    let result = unsafe { cstr_to_str(path, "path", MAX_PATH_BYTES) }.and_then(open_inner);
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

/// Return the fiber ID owning the active transaction on `handle`, or `0` if none.
#[unsafe(no_mangle)]
pub extern "C" fn tky_sqlite_tx_owner(handle: i64) -> i64 {
    tx_owner_inner(handle)
}

/// Execute a non-query SQL statement scoped to `fiber_id` (TLS-envelope API).
///
/// # Safety
/// `sql` and `params_json` must be null or valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_exec_fiber(
    handle: i64,
    fiber_id: i64,
    sql: *const c_char,
    params_json: *const c_char,
) -> *const c_char {
    let result = unsafe {
        statement(sql, params_json, |sql, params| {
            exec_inner_for(handle, fiber_id, sql, params)
        })
    };
    store_tls_json(result.unwrap_or_else(|msg| error_json(&msg)))
}

/// Execute a query SQL statement scoped to `fiber_id` (TLS-envelope API).
///
/// # Safety
/// `sql` and `params_json` must be null or valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_query_fiber(
    handle: i64,
    fiber_id: i64,
    sql: *const c_char,
    params_json: *const c_char,
) -> *const c_char {
    let result = unsafe {
        statement(sql, params_json, |sql, params| {
            query_inner_for(handle, fiber_id, sql, params)
        })
    };
    store_tls_json(result.unwrap_or_else(|msg| error_json(&msg)))
}

/// Begin an exclusive `BEGIN IMMEDIATE` transaction owned by `fiber_id`.
#[unsafe(no_mangle)]
pub extern "C" fn tky_sqlite_begin_immediate_fiber(handle: i64, fiber_id: i64) -> *const c_char {
    finish_unit_tls(tx_begin_fiber_inner(handle, fiber_id))
}

/// Commit the active transaction owned by `fiber_id`.
#[unsafe(no_mangle)]
pub extern "C" fn tky_sqlite_commit_fiber(handle: i64, fiber_id: i64) -> *const c_char {
    finish_unit_tls(tx_end_fiber_inner(handle, fiber_id, "COMMIT"))
}

/// Roll back the active transaction owned by `fiber_id`.
#[unsafe(no_mangle)]
pub extern "C" fn tky_sqlite_rollback_fiber(handle: i64, fiber_id: i64) -> *const c_char {
    finish_unit_tls(tx_end_fiber_inner(handle, fiber_id, "ROLLBACK"))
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

    #[test]
    fn null_response_is_distinct_from_invalid_json() {
        assert_eq!(
            parse_tls_ptr(std::ptr::null()).err().as_deref(),
            Some("TLS pointer was null")
        );
        assert!(parse_tls_ptr(c"invalid".as_ptr()).is_err());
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

    fn cstr(s: &str) -> Result<CString, String> {
        CString::new(s).map_err(|e| format!("CString error for `{s}`: {e}"))
    }

    #[test]
    fn ownership_plan_releases_each_connection_once() -> Result<(), String> {
        let plan: JsonValue =
            serde_json::from_str(include_str!("../../../../bridges/ownership/plan.json"))
                .map_err(|err| err.to_string())?;
        let cases = plan["cases"].as_array().ok_or("missing ownership cases")?;
        assert_eq!(cases.len(), 2);
        for case in cases {
            let mut handle = 0;
            let mut connection = std::sync::Weak::new();
            for step in case["steps"].as_array().ok_or("missing steps")? {
                match step["action"].as_str().ok_or("missing action")? {
                    "acquire" => {
                        let open_resp =
                            parse_tls_ptr(unsafe { tky_sqlite_open(c":memory:".as_ptr()) })?;
                        assert_eq!(open_resp["ok"], json!(true));
                        handle = open_resp["handle"].as_i64().ok_or("missing handle")?;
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
    fn tls_api_crud_all_param_and_cell_types() -> Result<(), String> {
        let mem = cstr(":memory:")?;
        let open_resp = parse_tls_ptr(unsafe { tky_sqlite_open(mem.as_ptr()) })?;
        assert_eq!(open_resp["ok"], json!(true));
        let handle = open_resp["handle"]
            .as_i64()
            .ok_or("missing handle in open response")?;
        assert!(handle > 0);

        let create_sql = cstr(
            "CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, n INTEGER, flag INTEGER, label TEXT, note TEXT, score REAL, raw BLOB, UNIQUE(label))",
        )?;
        let empty_params = cstr("[]")?;
        assert_eq!(
            parse_tls_ptr(unsafe {
                tky_sqlite_exec(handle, create_sql.as_ptr(), empty_params.as_ptr())
            })?["ok"],
            json!(true)
        );

        let insert_sql = cstr(
            "INSERT INTO items (n, flag, label, note, score, raw) VALUES (?1, ?2, ?3, ?4, 1.5, X'0A0BFF')",
        )?;
        let insert_params = cstr(
            r#"[{"t":"int","v":42},{"t":"bool","v":true},{"t":"str","v":"alpha"},{"t":"null"}]"#,
        )?;
        assert_eq!(
            parse_tls_ptr(unsafe {
                tky_sqlite_exec(handle, insert_sql.as_ptr(), insert_params.as_ptr())
            })?,
            json!({"ok": true, "rows_affected": 1, "last_insert_id": 1})
        );

        let insert_params_2 = cstr(
            r#"[{"t":"int","v":-7},{"t":"bool","v":false},{"t":"str","v":"beta"},{"t":"str","v":"kept"}]"#,
        )?;
        assert_eq!(
            parse_tls_ptr(unsafe {
                tky_sqlite_exec(handle, insert_sql.as_ptr(), insert_params_2.as_ptr())
            })?,
            json!({"ok": true, "rows_affected": 1, "last_insert_id": 2})
        );

        let query_sql =
            cstr("SELECT id, n, flag, label, note, score, raw FROM items ORDER BY id ASC")?;
        assert_eq!(
            parse_tls_ptr(unsafe {
                tky_sqlite_query(handle, query_sql.as_ptr(), empty_params.as_ptr())
            })?,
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
        let dup_resp = parse_tls_ptr(unsafe {
            tky_sqlite_exec(handle, insert_sql.as_ptr(), insert_params.as_ptr())
        })?;
        assert_eq!(dup_resp["ok"], json!(false));
        assert!(
            dup_resp["error"]
                .as_str()
                .is_some_and(|s| s.contains("UNIQUE"))
        );

        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_close(handle) })?,
            json!({"ok": true})
        );
        let double_close = parse_tls_ptr(unsafe { tky_sqlite_close(handle) })?;
        assert_eq!(double_close["ok"], json!(false));
        assert!(
            double_close["error"]
                .as_str()
                .is_some_and(|s| s.contains("unknown SQLite handle"))
        );
        let stale_query = parse_tls_ptr(unsafe {
            tky_sqlite_query(handle, query_sql.as_ptr(), empty_params.as_ptr())
        })?;
        assert_eq!(stale_query["ok"], json!(false));
        assert!(
            stale_query["error"]
                .as_str()
                .is_some_and(|s| s.contains("unknown SQLite handle"))
        );
        Ok(())
    }

    #[test]
    fn tls_api_transactions_and_temp_file_persistence() -> Result<(), String> {
        let path = temp_db_path();
        let path_str = path
            .to_str()
            .ok_or_else(|| "temp path was not UTF-8".to_string())?;
        let path_c = cstr(path_str)?;
        let empty = cstr("[]")?;

        let open_h1 = parse_tls_ptr(unsafe { tky_sqlite_open(path_c.as_ptr()) })?;
        assert_eq!(open_h1["ok"], json!(true));
        let h1 = open_h1["handle"].as_i64().ok_or("missing handle h1")?;
        assert!(h1 > 0);
        let ddl = cstr("CREATE TABLE kv (k TEXT PRIMARY KEY, v INTEGER)")?;
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_exec(h1, ddl.as_ptr(), empty.as_ptr()) })?["ok"],
            json!(true)
        );

        let ins = cstr("INSERT INTO kv (k, v) VALUES (?1, ?2)")?;
        let p_commit = cstr(r#"[{"t":"str","v":"keep"},{"t":"int","v":10}]"#)?;
        let p_rollback = cstr(r#"[{"t":"str","v":"drop"},{"t":"int","v":20}]"#)?;

        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_begin_immediate(h1) })?,
            json!({"ok": true})
        );
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_exec(h1, ins.as_ptr(), p_commit.as_ptr()) })?["ok"],
            json!(true)
        );
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_commit(h1) })?,
            json!({"ok": true})
        );

        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_begin_immediate(h1) })?,
            json!({"ok": true})
        );
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_exec(h1, ins.as_ptr(), p_rollback.as_ptr()) })?["ok"],
            json!(true)
        );
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_rollback(h1) })?,
            json!({"ok": true})
        );

        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_close(h1) })?,
            json!({"ok": true})
        );

        // Reopen file to verify committed row persisted and rolled-back row did not.
        let open_h2 = parse_tls_ptr(unsafe { tky_sqlite_open(path_c.as_ptr()) })?;
        assert_eq!(open_h2["ok"], json!(true));
        let h2 = open_h2["handle"].as_i64().ok_or("missing handle h2")?;
        assert!(h2 > 0);
        let sel = cstr("SELECT k, v FROM kv ORDER BY k ASC")?;
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_query(h2, sel.as_ptr(), empty.as_ptr()) })?,
            json!({
                "ok": true,
                "columns": ["k", "v"],
                "rows": [[{"t": "str", "v": "keep"}, {"t": "int", "v": 10}]]
            })
        );
        assert_eq!(
            parse_tls_ptr(unsafe { tky_sqlite_close(h2) })?,
            json!({"ok": true})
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
    fn json_to_cstring_escapes_embedded_nuls() {
        assert_eq!(json_to_cstring("x\0y".into()).to_bytes(), br"x\u0000y");
    }

    #[test]
    fn enforces_open_authorizer_limits_and_progress_bounds() -> Result<(), String> {
        assert!(open_inner("").is_err());
        assert!(open_inner("   ").is_err());
        assert!(open_inner("/nonexistent_dir_tky/file:escape?mode=memory").is_err());

        let handle = open_inner(":memory:")?;
        let target = std::env::temp_dir().join(format!(
            "tky_sqlite_blocked_escape_{}_{}.sqlite3",
            std::process::id(),
            TEMP_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = std::fs::remove_file(&target);
        let target_str = target.to_str().ok_or("non-utf8 temp path")?;

        let attach_sql = format!("ATTACH DATABASE '{target_str}' AS ext");
        assert!(exec_inner(handle.id(), &attach_sql, "[]").is_err());
        assert!(!target.exists());

        let vacuum_sql = format!("VACUUM INTO '{target_str}'");
        assert!(exec_inner(handle.id(), &vacuum_sql, "[]").is_err());
        assert!(!target.exists());

        assert!(exec_inner(handle.id(), "PRAGMA writable_schema = ON", "[]").is_err());

        let loop_sql = "WITH RECURSIVE cnt(x) AS (VALUES(1) UNION ALL SELECT x + 1 FROM cnt) SELECT count(*) FROM cnt";
        assert!(query_inner(handle.id(), loop_sql, "[]").is_err());

        assert!(query_inner(handle.id(), "SELECT zeroblob(33554432)", "[]").is_err());
        assert!(query_inner(handle.id(), "SELECT zeroblob(10000000)", "[]").is_err());

        let too_many_rows = format!(
            "WITH RECURSIVE r(x) AS (VALUES(1) UNION ALL SELECT x + 1 FROM r WHERE x < {}) SELECT x FROM r",
            MAX_QUERY_ROWS + 2
        );
        let row_err = query_inner(handle.id(), &too_many_rows, "[]")
            .err()
            .ok_or("expected row cap error")?;
        assert!(row_err.contains("row count"), "got {row_err}");

        let overlong_path = cstr(&"a".repeat(MAX_PATH_BYTES + 1))?;
        let overlong_resp = parse_tls_ptr(unsafe { tky_sqlite_open(overlong_path.as_ptr()) })?;
        assert_eq!(overlong_resp["ok"], json!(false));

        close_inner(handle.id())?;
        Ok(())
    }

    #[test]
    fn fiber_transaction_ownership_blocks_cross_fiber_interleaving() -> Result<(), String> {
        let h = open_inner(":memory:")?;
        exec_inner_for(h.id(), 10, "CREATE TABLE t (v INT)", "[]")?;
        assert_eq!(tx_owner_inner(h.id()), 0);
        tx_begin_fiber_inner(h.id(), 10)?;
        assert_eq!(tx_owner_inner(h.id()), 10);

        // Other fiber and legacy ownerless calls must be rejected while fiber 10 owns the tx.
        assert!(exec_inner_for(h.id(), 20, "INSERT INTO t VALUES (2)", "[]").is_err());
        assert!(query_inner_for(h.id(), 20, "SELECT v FROM t", "[]").is_err());
        assert!(exec_inner(h.id(), "INSERT INTO t VALUES (3)", "[]").is_err());
        assert!(tx_begin_fiber_inner(h.id(), 20).is_err());
        assert!(tx_end_fiber_inner(h.id(), 20, "COMMIT").is_err());
        assert!(tx_end_fiber_inner(h.id(), 20, "ROLLBACK").is_err());
        assert!(tx_begin_fiber_inner(h.id(), 10).is_err());

        // Owning fiber can execute and commit, releasing ownership.
        exec_inner_for(h.id(), 10, "INSERT INTO t VALUES (1)", "[]")?;
        tx_end_fiber_inner(h.id(), 10, "COMMIT")?;
        assert_eq!(tx_owner_inner(h.id()), 0);

        // Another fiber can now transact and roll back cleanly.
        tx_begin_fiber_inner(h.id(), 20)?;
        assert_eq!(tx_owner_inner(h.id()), 20);
        exec_inner_for(h.id(), 20, "INSERT INTO t VALUES (2)", "[]")?;
        tx_end_fiber_inner(h.id(), 20, "ROLLBACK")?;
        assert_eq!(tx_owner_inner(h.id()), 0);

        let q = query_inner_for(h.id(), 20, "SELECT count(*) AS c FROM t", "[]")?;
        assert_eq!(serde_json::to_value(q).unwrap()["rows"][0][0]["v"], json!(1));
        close_inner(h.id())?;
        Ok(())
    }
}
