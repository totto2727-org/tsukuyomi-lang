use std::cell::RefCell;
use std::collections::HashMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

use rusqlite::config::DbConfig;
use rusqlite::hooks::{AuthAction, AuthContext, Authorization};
use rusqlite::limits::Limit;
use rusqlite::types::{Value as SqlValue, ValueRef};
use rusqlite::{Connection, OpenFlags, params_from_iter};

const MAX_OPEN_CONNECTIONS: usize = 1_024;
const MAX_PATH_BYTES: usize = 4_096;
const MAX_INPUT_BYTES: usize = 4 * 1024 * 1024;
const MAX_QUERY_ROWS: usize = 100_000;
const MAX_QUERY_RESPONSE_BYTES: usize = 16 * 1024 * 1024;
const MAX_PARAMS: usize = 10_000;
const TLS_OUT_MAX_RETAINED_CAP: usize = 1024 * 1024;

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

const OP_OPEN: u8 = 1;
const OP_CLOSE: u8 = 2;
const OP_EXEC: u8 = 3;
const OP_QUERY: u8 = 4;
const OP_BEGIN: u8 = 5;
const OP_COMMIT: u8 = 6;
const OP_ROLLBACK: u8 = 7;

const STATUS_OK: i32 = 0;
const STATUS_INVALID_ARG: i32 = 1;
const STATUS_PANIC: i32 = 2;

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
    static TLS_OUT: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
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
    if path.len() > MAX_PATH_BYTES {
        return Err(format!(
            "path exceeds maximum length ({MAX_PATH_BYTES} bytes)"
        ));
    }
    if path.as_bytes().contains(&0) {
        return Err("path contains a NUL byte".to_string());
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

fn schema_changed(err: &rusqlite::Error) -> bool {
    match err {
        rusqlite::Error::SqliteFailure(ffi_err, _) => ffi_err.extended_code == 17,
        _ => false,
    }
}

fn prepare_cached_retry<'conn>(
    conn: &'conn Connection,
    sql: &str,
) -> Result<rusqlite::CachedStatement<'conn>, String> {
    match conn.prepare_cached(sql) {
        Ok(stmt) => Ok(stmt),
        Err(err) if schema_changed(&err) => conn
            .prepare_cached(sql)
            .map_err(|e| format!("SQLite prepare error: {e}")),
        Err(err) => Err(format!("SQLite prepare error: {err}")),
    }
}

struct ExecOutcome {
    rows_affected: i64,
    last_insert_id: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Cell {
    Null,
    Int(i64),
    Str(String),
}

struct QueryData {
    columns: Vec<String>,
    rows: Vec<Vec<Cell>>,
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

fn cell_from_value(value: ValueRef<'_>) -> Cell {
    match value {
        ValueRef::Null => Cell::Null,
        ValueRef::Integer(i) => Cell::Int(i),
        ValueRef::Text(bytes) => Cell::Str(String::from_utf8_lossy(bytes).into_owned()),
        ValueRef::Real(f) => Cell::Str(f.to_string()),
        ValueRef::Blob(bytes) => Cell::Str(bytes_to_lower_hex(bytes)),
    }
}

fn projected_cell_bytes(value: ValueRef<'_>) -> usize {
    match value {
        ValueRef::Null => 1,
        ValueRef::Integer(_) => 10,
        ValueRef::Real(_) => 32,
        ValueRef::Text(bytes) => bytes.len().saturating_add(5),
        ValueRef::Blob(bytes) => bytes.len().saturating_mul(2).saturating_add(5),
    }
}

fn exec_inner_for(
    raw_handle: i64,
    fiber_id: i64,
    sql: &str,
    params: &[SqlValue],
) -> Result<ExecOutcome, String> {
    let conn_arc = get_connection(raw_handle)?;
    let mut managed = lock_or_err(&conn_arc, "SQLite connection")?;
    managed.check_owner(fiber_id)?;
    let mut guard = ProgressGuard::install(&mut managed.conn)?;
    let affected = {
        let mut stmt = prepare_cached_retry(guard.conn(), sql)?;
        stmt.execute(params_from_iter(params.iter()))
            .map_err(|e| format!("SQLite execute error: {e}"))?
    };
    let rows_affected = i64::try_from(affected).unwrap_or(i64::MAX);
    let last_insert_id = guard.conn().last_insert_rowid();
    drop(guard);
    managed.sync_autocommit();
    if !managed.conn.is_autocommit() && managed.tx_owner == 0 && fiber_id > 0 {
        managed.tx_owner = fiber_id;
    }
    Ok(ExecOutcome {
        rows_affected,
        last_insert_id,
    })
}

fn query_inner_for(
    raw_handle: i64,
    fiber_id: i64,
    sql: &str,
    params: &[SqlValue],
) -> Result<QueryData, String> {
    let conn_arc = get_connection(raw_handle)?;
    let mut managed = lock_or_err(&conn_arc, "SQLite connection")?;
    managed.check_owner(fiber_id)?;
    let mut guard = ProgressGuard::install(&mut managed.conn)?;
    let data = {
        let mut stmt = prepare_cached_retry(guard.conn(), sql)?;
        let columns: Vec<String> = stmt
            .column_names()
            .into_iter()
            .map(ToOwned::to_owned)
            .collect();
        let mut total_bytes: usize = 8usize.saturating_add(columns.len().saturating_mul(8));
        for col in &columns {
            total_bytes = total_bytes.saturating_add(col.len().saturating_add(4));
        }
        if total_bytes > MAX_QUERY_RESPONSE_BYTES {
            return Err(format!(
                "SQLite query response exceeds limit ({MAX_QUERY_RESPONSE_BYTES} bytes)"
            ));
        }
        let col_count = columns.len();
        let mut rows_iter = stmt
            .query(params_from_iter(params.iter()))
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
                cells.push(cell_from_value(value_ref));
            }
            rows.push(cells);
        }
        drop(rows_iter);
        QueryData { columns, rows }
    };
    drop(guard);
    managed.sync_autocommit();
    Ok(data)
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

struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    fn remaining(&self) -> usize {
        self.buf.len().saturating_sub(self.pos)
    }

    fn u8(&mut self) -> Result<u8, String> {
        let byte = *self
            .buf
            .get(self.pos)
            .ok_or_else(|| "truncated sqlite bridge request".to_string())?;
        self.pos += 1;
        Ok(byte)
    }

    fn bytes(&mut self, len: usize) -> Result<&'a [u8], String> {
        if self.remaining() < len {
            return Err("truncated sqlite bridge request".to_string());
        }
        let start = self.pos;
        self.pos += len;
        Ok(&self.buf[start..self.pos])
    }

    fn u32(&mut self) -> Result<u32, String> {
        let raw = self.bytes(4)?;
        Ok(u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]))
    }

    fn u64(&mut self) -> Result<u64, String> {
        let raw = self.bytes(8)?;
        Ok(u64::from_le_bytes([
            raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
        ]))
    }

    fn i64(&mut self) -> Result<i64, String> {
        let sign = self.u8()?;
        let mag = self.u64()?;
        match sign {
            0 => i64::try_from(mag).map_err(|_| "integer magnitude exceeds i64".to_string()),
            1 if mag == 1_u64 << 63 => Ok(i64::MIN),
            1 => {
                let positive = i64::try_from(mag)
                    .map_err(|_| "integer magnitude exceeds i64".to_string())?;
                Ok(-positive)
            }
            _ => Err("invalid integer sign".to_string()),
        }
    }

    fn string(&mut self, max_bytes: usize) -> Result<String, String> {
        let len = usize::try_from(self.u32()?)
            .map_err(|_| "string length exceeds usize".to_string())?;
        if len > max_bytes {
            return Err(format!("string exceeds maximum length ({max_bytes} bytes)"));
        }
        let bytes = self.bytes(len)?;
        String::from_utf8(bytes.to_vec()).map_err(|_| "sqlite bridge string is not UTF-8".to_string())
    }
}

fn put_u32(out: &mut Vec<u8>, value: u32) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn put_u64(out: &mut Vec<u8>, value: u64) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn put_i64(out: &mut Vec<u8>, value: i64) {
    if value < 0 {
        out.push(1);
        put_u64(out, (value as u64).wrapping_neg());
    } else {
        out.push(0);
        put_u64(out, value as u64);
    }
}

fn put_str(out: &mut Vec<u8>, value: &str) {
    let len = u32::try_from(value.len()).unwrap_or(u32::MAX);
    put_u32(out, len);
    let take = usize::try_from(len).unwrap_or(0);
    out.extend_from_slice(&value.as_bytes()[..take.min(value.len())]);
}

fn write_err(out: &mut Vec<u8>, message: &str) {
    out.clear();
    out.push(1);
    put_str(out, message);
}

fn read_params(reader: &mut Reader<'_>) -> Result<Vec<SqlValue>, String> {
    let count = usize::try_from(reader.u32()?).map_err(|_| "invalid params".to_string())?;
    if count > MAX_PARAMS {
        return Err(format!("invalid params: count exceeds {MAX_PARAMS}"));
    }
    let mut params = Vec::with_capacity(count);
    for _ in 0..count {
        match reader.u8()? {
            0 => params.push(SqlValue::Null),
            1 => params.push(SqlValue::Integer(reader.i64()?)),
            2 => {
                let flag = reader.u8()?;
                let value = match flag {
                    0 => 0,
                    1 => 1,
                    _ => return Err("invalid params: bad bool".to_string()),
                };
                params.push(SqlValue::Integer(value));
            }
            3 => params.push(SqlValue::Text(reader.string(MAX_INPUT_BYTES)?)),
            _ => return Err("invalid params: bad tag".to_string()),
        }
    }
    Ok(params)
}

fn put_cell(out: &mut Vec<u8>, cell: &Cell) {
    match cell {
        Cell::Null => out.push(0),
        Cell::Int(value) => {
            out.push(1);
            put_i64(out, *value);
        }
        Cell::Str(value) => {
            out.push(3);
            put_str(out, value);
        }
    }
}

fn dispatch_ok(req: &[u8], out: &mut Vec<u8>) -> Result<(), String> {
    if req.len() > MAX_INPUT_BYTES {
        return Err(format!(
            "request exceeds maximum length ({MAX_INPUT_BYTES} bytes)"
        ));
    }
    let mut reader = Reader::new(req);
    let version = reader.u8()?;
    if version != 1 {
        return Err("unsupported sqlite bridge version".to_string());
    }
    let op = reader.u8()?;
    match op {
        OP_OPEN => {
            let path = reader.string(MAX_PATH_BYTES)?;
            let handle = open_inner(&path)?;
            out.push(0);
            put_i64(out, handle.id());
        }
        OP_CLOSE => {
            let handle = reader.i64()?;
            close_inner(handle)?;
            out.push(0);
        }
        OP_EXEC => {
            let handle = reader.i64()?;
            let fiber = reader.i64()?;
            let sql = reader.string(MAX_INPUT_BYTES)?;
            let params = read_params(&mut reader)?;
            let outcome = exec_inner_for(handle, fiber, &sql, &params)?;
            out.push(0);
            put_i64(out, outcome.rows_affected);
            put_i64(out, outcome.last_insert_id);
        }
        OP_QUERY => {
            let handle = reader.i64()?;
            let fiber = reader.i64()?;
            let sql = reader.string(MAX_INPUT_BYTES)?;
            let params = read_params(&mut reader)?;
            let data = query_inner_for(handle, fiber, &sql, &params)?;
            out.push(0);
            let col_count = u32::try_from(data.columns.len()).unwrap_or(u32::MAX);
            put_u32(out, col_count);
            for column in &data.columns {
                put_str(out, column);
            }
            let row_count = u32::try_from(data.rows.len()).unwrap_or(u32::MAX);
            put_u32(out, row_count);
            for row in &data.rows {
                for cell in row {
                    put_cell(out, cell);
                }
            }
        }
        OP_BEGIN => {
            let handle = reader.i64()?;
            let fiber = reader.i64()?;
            tx_begin_fiber_inner(handle, fiber)?;
            out.push(0);
        }
        OP_COMMIT => {
            let handle = reader.i64()?;
            let fiber = reader.i64()?;
            tx_end_fiber_inner(handle, fiber, "COMMIT")?;
            out.push(0);
        }
        OP_ROLLBACK => {
            let handle = reader.i64()?;
            let fiber = reader.i64()?;
            tx_end_fiber_inner(handle, fiber, "ROLLBACK")?;
            out.push(0);
        }
        _ => return Err("unknown sqlite bridge op".to_string()),
    }
    Ok(())
}

fn dispatch_into(req: &[u8], out: &mut Vec<u8>) {
    out.clear();
    if out.capacity() > TLS_OUT_MAX_RETAINED_CAP {
        out.shrink_to(TLS_OUT_MAX_RETAINED_CAP);
    }
    if let Err(err) = dispatch_ok(req, out) {
        write_err(out, &err);
    }
}

/// Fiber id that owns the open transaction, or 0 when the connection is idle or unknown.
#[unsafe(no_mangle)]
pub extern "C" fn tky_sqlite_tx_owner(raw_handle: i64) -> i64 {
    catch_unwind(AssertUnwindSafe(|| tx_owner_inner(raw_handle))).unwrap_or(0)
}

/// Dispatch a length-delimited binary SQLite request into the thread-local response buffer.
///
/// # Safety
/// - `req_ptr` must be readable for `req_len` bytes when `req_len > 0`.
/// - `out_ptr` and `out_len` must be valid, aligned, writable pointers.
/// - The returned slice remains valid on the calling thread until the next call on that thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_sqlite_dispatch_bin(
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
        TLS_OUT.with(|cell| {
            if let Ok(mut out) = cell.try_borrow_mut() {
                write_err(&mut out, "request pointer is null");
                let slice = out.as_slice();
                unsafe {
                    *out_ptr = slice.as_ptr();
                    *out_len = slice.len();
                }
            }
        });
        return STATUS_INVALID_ARG;
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let req = if req_len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(req_ptr, req_len) }
        };
        TLS_OUT.with(|cell| {
            let mut out = cell.borrow_mut();
            dispatch_into(req, &mut out);
            let slice = out.as_slice();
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
                if let Ok(mut out) = cell.try_borrow_mut() {
                    write_err(&mut out, "internal panic caught in tky-sqlite-bridge");
                    let slice = out.as_slice();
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

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value as JsonValue;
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

    fn put_test_str(out: &mut Vec<u8>, value: &str) {
        put_u32(out, u32::try_from(value.len()).unwrap_or(u32::MAX));
        out.extend_from_slice(value.as_bytes());
    }

    fn put_test_i64(out: &mut Vec<u8>, value: i64) {
        put_i64(out, value);
    }

    fn start(op: u8) -> Vec<u8> {
        vec![1, op]
    }

    fn req_open(path: &str) -> Vec<u8> {
        let mut req = start(OP_OPEN);
        put_test_str(&mut req, path);
        req
    }

    fn req_close(handle: i64) -> Vec<u8> {
        let mut req = start(OP_CLOSE);
        put_test_i64(&mut req, handle);
        req
    }

    fn req_exec(handle: i64, fiber: i64, sql: &str, params: &[SqlValue]) -> Vec<u8> {
        let mut req = start(OP_EXEC);
        put_test_i64(&mut req, handle);
        put_test_i64(&mut req, fiber);
        put_test_str(&mut req, sql);
        put_params(&mut req, params);
        req
    }

    fn req_query(handle: i64, fiber: i64, sql: &str, params: &[SqlValue]) -> Vec<u8> {
        let mut req = start(OP_QUERY);
        put_test_i64(&mut req, handle);
        put_test_i64(&mut req, fiber);
        put_test_str(&mut req, sql);
        put_params(&mut req, params);
        req
    }

    fn req_tx(op: u8, handle: i64, fiber: i64) -> Vec<u8> {
        let mut req = start(op);
        put_test_i64(&mut req, handle);
        put_test_i64(&mut req, fiber);
        req
    }

    fn put_params(out: &mut Vec<u8>, params: &[SqlValue]) {
        put_u32(out, u32::try_from(params.len()).unwrap_or(u32::MAX));
        for param in params {
            match param {
                SqlValue::Null => out.push(0),
                SqlValue::Integer(value) => {
                    out.push(1);
                    put_test_i64(out, *value);
                }
                SqlValue::Text(value) => {
                    out.push(3);
                    put_test_str(out, value);
                }
                SqlValue::Real(_) | SqlValue::Blob(_) => out.push(9),
            }
        }
    }

    fn dispatch_copy(req: &[u8]) -> Vec<u8> {
        let mut out_ptr: *const u8 = std::ptr::null();
        let mut out_len: usize = 0;
        let _rc = unsafe {
            tky_sqlite_dispatch_bin(
                if req.is_empty() {
                    std::ptr::null()
                } else {
                    req.as_ptr()
                },
                req.len(),
                &mut out_ptr,
                &mut out_len,
            )
        };
        if out_ptr.is_null() || out_len == 0 {
            return Vec::new();
        }
        unsafe { std::slice::from_raw_parts(out_ptr, out_len) }.to_vec()
    }

    fn expect_ok(bytes: &[u8]) -> Result<Vec<u8>, String> {
        match bytes.first() {
            Some(0) => Ok(bytes[1..].to_vec()),
            Some(1) => {
                let mut reader = Reader::new(&bytes[1..]);
                let msg = reader.string(MAX_INPUT_BYTES)?;
                Err(msg)
            }
            _ => Err("empty sqlite bridge response".to_string()),
        }
    }

    fn expect_err(bytes: &[u8]) -> Result<String, String> {
        match expect_ok(bytes) {
            Ok(_) => Err("expected sqlite bridge error".to_string()),
            Err(msg) => Ok(msg),
        }
    }

    fn open_dispatch(path: &str) -> Result<i64, String> {
        let resp = dispatch_copy(&req_open(path));
        let payload = expect_ok(&resp)?;
        let mut reader = Reader::new(&payload);
        reader.i64()
    }

    #[test]
    fn null_request_is_an_error_response() {
        let mut out_ptr: *const u8 = std::ptr::null();
        let mut out_len: usize = 0;
        let rc = unsafe {
            tky_sqlite_dispatch_bin(std::ptr::null(), 4, &mut out_ptr, &mut out_len)
        };
        assert_eq!(rc, STATUS_INVALID_ARG);
        assert!(!out_ptr.is_null());
        let bytes = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
        let msg = expect_err(bytes).expect("error response");
        assert!(msg.contains("null"), "{msg}");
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
                        handle = open_inner(":memory:")?.id();
                        connection = Arc::downgrade(&get_connection(handle)?);
                        assert!(connection.upgrade().is_some());
                    }
                    action @ ("release" | "repeat_release") => {
                        let result = close_inner(handle);
                        assert_eq!(result.is_ok(), action == "release");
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
    fn bin_api_crud_all_param_and_cell_types() -> Result<(), String> {
        let handle = open_dispatch(":memory:")?;
        assert!(handle > 0);
        let empty: &[SqlValue] = &[];
        expect_ok(&dispatch_copy(&req_exec(
            handle,
            1,
            "CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, n INTEGER, flag INTEGER, label TEXT, note TEXT, score REAL, raw BLOB, UNIQUE(label))",
            empty,
        )))?;
        let insert_sql =
            "INSERT INTO items (n, flag, label, note, score, raw) VALUES (?1, ?2, ?3, ?4, 1.5, X'0A0BFF')";
        let params = [
            SqlValue::Integer(42),
            SqlValue::Integer(1),
            SqlValue::Text("alpha".to_string()),
            SqlValue::Null,
        ];
        let inserted = expect_ok(&dispatch_copy(&req_exec(handle, 1, insert_sql, &params)))?;
        let mut reader = Reader::new(&inserted);
        assert_eq!(reader.i64()?, 1);
        assert_eq!(reader.i64()?, 1);
        let params2 = [
            SqlValue::Integer(-7),
            SqlValue::Integer(0),
            SqlValue::Text("beta".to_string()),
            SqlValue::Text("kept".to_string()),
        ];
        let inserted2 = expect_ok(&dispatch_copy(&req_exec(handle, 1, insert_sql, &params2)))?;
        let mut reader = Reader::new(&inserted2);
        assert_eq!(reader.i64()?, 1);
        assert_eq!(reader.i64()?, 2);
        let queried = expect_ok(&dispatch_copy(&req_query(
            handle,
            1,
            "SELECT id, n, flag, label, note, score, raw FROM items ORDER BY id ASC",
            empty,
        )))?;
        let data = decode_query(&queried)?;
        assert_eq!(
            data.columns,
            ["id", "n", "flag", "label", "note", "score", "raw"]
        );
        assert_eq!(
            data.rows,
            vec![
                vec![
                    Cell::Int(1),
                    Cell::Int(42),
                    Cell::Int(1),
                    Cell::Str("alpha".to_string()),
                    Cell::Null,
                    Cell::Str("1.5".to_string()),
                    Cell::Str("0a0bff".to_string()),
                ],
                vec![
                    Cell::Int(2),
                    Cell::Int(-7),
                    Cell::Int(0),
                    Cell::Str("beta".to_string()),
                    Cell::Str("kept".to_string()),
                    Cell::Str("1.5".to_string()),
                    Cell::Str("0a0bff".to_string()),
                ],
            ]
        );
        let dup = expect_err(&dispatch_copy(&req_exec(handle, 1, insert_sql, &params)))?;
        assert!(dup.contains("UNIQUE"), "{dup}");
        expect_ok(&dispatch_copy(&req_close(handle)))?;
        let closed = expect_err(&dispatch_copy(&req_close(handle)))?;
        assert!(closed.contains("unknown SQLite handle"), "{closed}");
        let stale = expect_err(&dispatch_copy(&req_query(
            handle,
            1,
            "SELECT id FROM items",
            empty,
        )))?;
        assert!(stale.contains("unknown SQLite handle"), "{stale}");
        Ok(())
    }

    fn decode_query(bytes: &[u8]) -> Result<QueryData, String> {
        let mut reader = Reader::new(bytes);
        let col_count = usize::try_from(reader.u32()?).map_err(|e| e.to_string())?;
        let mut columns = Vec::with_capacity(col_count);
        for _ in 0..col_count {
            columns.push(reader.string(MAX_INPUT_BYTES)?);
        }
        let row_count = usize::try_from(reader.u32()?).map_err(|e| e.to_string())?;
        let mut rows = Vec::with_capacity(row_count);
        for _ in 0..row_count {
            let mut cells = Vec::with_capacity(col_count);
            for _ in 0..col_count {
                match reader.u8()? {
                    0 => cells.push(Cell::Null),
                    1 => cells.push(Cell::Int(reader.i64()?)),
                    3 => cells.push(Cell::Str(reader.string(MAX_INPUT_BYTES)?)),
                    tag => return Err(format!("unexpected cell tag {tag}")),
                }
            }
            rows.push(cells);
        }
        Ok(QueryData { columns, rows })
    }

    #[test]
    fn bin_api_transactions_and_temp_file_persistence() -> Result<(), String> {
        let path = temp_db_path();
        let path_str = path
            .to_str()
            .ok_or_else(|| "temp path was not UTF-8".to_string())?;
        let h1 = open_dispatch(path_str)?;
        let empty: &[SqlValue] = &[];
        expect_ok(&dispatch_copy(&req_exec(
            h1,
            1,
            "CREATE TABLE kv (k TEXT PRIMARY KEY, v INTEGER)",
            empty,
        )))?;
        let ins = "INSERT INTO kv (k, v) VALUES (?1, ?2)";
        expect_ok(&dispatch_copy(&req_tx(OP_BEGIN, h1, 1)))?;
        expect_ok(&dispatch_copy(&req_exec(
            h1,
            1,
            ins,
            &[
                SqlValue::Text("keep".to_string()),
                SqlValue::Integer(10),
            ],
        )))?;
        expect_ok(&dispatch_copy(&req_tx(OP_COMMIT, h1, 1)))?;
        expect_ok(&dispatch_copy(&req_tx(OP_BEGIN, h1, 1)))?;
        expect_ok(&dispatch_copy(&req_exec(
            h1,
            1,
            ins,
            &[
                SqlValue::Text("drop".to_string()),
                SqlValue::Integer(20),
            ],
        )))?;
        expect_ok(&dispatch_copy(&req_tx(OP_ROLLBACK, h1, 1)))?;
        expect_ok(&dispatch_copy(&req_close(h1)))?;

        let h2 = open_dispatch(path_str)?;
        let queried = expect_ok(&dispatch_copy(&req_query(
            h2,
            1,
            "SELECT k, v FROM kv ORDER BY k ASC",
            empty,
        )))?;
        let data = decode_query(&queried)?;
        assert_eq!(
            data.rows,
            vec![vec![
                Cell::Str("keep".to_string()),
                Cell::Int(10),
            ]]
        );
        expect_ok(&dispatch_copy(&req_close(h2)))?;
        let _ = std::fs::remove_file(&path);
        Ok(())
    }

    #[test]
    fn bin_api_rejects_bad_params_handles_and_sql() -> Result<(), String> {
        let handle = open_dispatch(":memory:")?;
        let empty: &[SqlValue] = &[];
        let created = expect_ok(&dispatch_copy(&req_exec(
            handle,
            1,
            "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT, done INTEGER)",
            empty,
        )))?;
        let mut created_reader = Reader::new(&created);
        assert_eq!(created_reader.i64()?, 0);
        assert_eq!(created_reader.i64()?, 0);
        expect_ok(&dispatch_copy(&req_tx(OP_BEGIN, handle, 1)))?;
        expect_ok(&dispatch_copy(&req_exec(
            handle,
            1,
            "INSERT INTO notes (body, done) VALUES (?1, ?2)",
            &[
                SqlValue::Text("hello".to_string()),
                SqlValue::Integer(1),
            ],
        )))?;
        expect_ok(&dispatch_copy(&req_tx(OP_COMMIT, handle, 1)))?;
        expect_ok(&dispatch_copy(&req_tx(OP_BEGIN, handle, 1)))?;
        expect_ok(&dispatch_copy(&req_exec(
            handle,
            1,
            "INSERT INTO notes (body, done) VALUES (?1, ?2)",
            &[
                SqlValue::Text("reverted".to_string()),
                SqlValue::Integer(0),
            ],
        )))?;
        expect_ok(&dispatch_copy(&req_tx(OP_ROLLBACK, handle, 1)))?;
        let queried = expect_ok(&dispatch_copy(&req_query(
            handle,
            1,
            "SELECT id, body, done FROM notes ORDER BY id ASC",
            empty,
        )))?;
        let data = decode_query(&queried)?;
        assert_eq!(
            data.rows,
            vec![vec![
                Cell::Int(1),
                Cell::Str("hello".to_string()),
                Cell::Int(1),
            ]]
        );
        let syntax = expect_err(&dispatch_copy(&req_query(
            handle,
            1,
            "SELECT FROM WHERE",
            empty,
        )))?;
        assert!(!syntax.is_empty());
        let mut bad_tag = start(OP_EXEC);
        put_test_i64(&mut bad_tag, handle);
        put_test_i64(&mut bad_tag, 1);
        put_test_str(&mut bad_tag, "INSERT INTO notes (body, done) VALUES (?1, ?2)");
        put_u32(&mut bad_tag, 1);
        bad_tag.push(9);
        let tag_err = expect_err(&dispatch_copy(&bad_tag))?;
        assert!(tag_err.contains("invalid params"), "{tag_err}");
        let mut truncated = start(OP_QUERY);
        put_test_i64(&mut truncated, handle);
        put_test_i64(&mut truncated, 1);
        put_test_str(&mut truncated, "SELECT id FROM notes");
        let malformed = expect_err(&dispatch_copy(&truncated))?;
        assert!(malformed.contains("truncated"), "{malformed}");
        let neg = expect_err(&dispatch_copy(&req_close(-5)))?;
        assert!(neg.contains("invalid SQLite handle"), "{neg}");
        let zero = expect_err(&dispatch_copy(&req_tx(OP_BEGIN, 0, 1)))?;
        assert!(zero.contains("invalid SQLite handle"), "{zero}");
        expect_ok(&dispatch_copy(&req_close(handle)))?;
        Ok(())
    }

    #[test]
    fn string_param_roundtrips_embedded_nul() -> Result<(), String> {
        let handle = open_dispatch(":memory:")?;
        expect_ok(&dispatch_copy(&req_exec(
            handle,
            1,
            "CREATE TABLE blobs (v TEXT)",
            &[],
        )))?;
        let text = "x\0y".to_string();
        expect_ok(&dispatch_copy(&req_exec(
            handle,
            1,
            "INSERT INTO blobs (v) VALUES (?1)",
            &[SqlValue::Text(text.clone())],
        )))?;
        let queried = expect_ok(&dispatch_copy(&req_query(
            handle,
            1,
            "SELECT v FROM blobs",
            &[],
        )))?;
        let data = decode_query(&queried)?;
        assert_eq!(data.rows, vec![vec![Cell::Str(text)]]);
        close_inner(handle)?;
        Ok(())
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
        assert!(exec_inner_for(handle.id(), 0, &attach_sql, &[]).is_err());
        assert!(!target.exists());
        let vacuum_sql = format!("VACUUM INTO '{target_str}'");
        assert!(exec_inner_for(handle.id(), 0, &vacuum_sql, &[]).is_err());
        assert!(!target.exists());
        assert!(exec_inner_for(handle.id(), 0, "PRAGMA writable_schema = ON", &[]).is_err());
        let loop_sql = "WITH RECURSIVE cnt(x) AS (VALUES(1) UNION ALL SELECT x + 1 FROM cnt) SELECT count(*) FROM cnt";
        assert!(query_inner_for(handle.id(), 0, loop_sql, &[]).is_err());
        assert!(query_inner_for(handle.id(), 0, "SELECT zeroblob(33554432)", &[]).is_err());
        assert!(query_inner_for(handle.id(), 0, "SELECT zeroblob(10000000)", &[]).is_err());
        let too_many_rows = format!(
            "WITH RECURSIVE r(x) AS (VALUES(1) UNION ALL SELECT x + 1 FROM r WHERE x < {}) SELECT x FROM r",
            MAX_QUERY_ROWS + 2
        );
        let row_err = query_inner_for(handle.id(), 0, &too_many_rows, &[])
            .err()
            .ok_or("expected row cap error")?;
        assert!(row_err.contains("row count"), "got {row_err}");
        let overlong = "a".repeat(MAX_PATH_BYTES + 1);
        let overlong_err = expect_err(&dispatch_copy(&req_open(&overlong)))?;
        assert!(
            overlong_err.contains("maximum length"),
            "{overlong_err}"
        );
        close_inner(handle.id())?;
        Ok(())
    }

    #[test]
    fn fiber_transaction_ownership_blocks_cross_fiber_interleaving() -> Result<(), String> {
        let h = open_inner(":memory:")?;
        exec_inner_for(h.id(), 10, "CREATE TABLE t (v INT)", &[])?;
        assert_eq!(tx_owner_inner(h.id()), 0);
        tx_begin_fiber_inner(h.id(), 10)?;
        assert_eq!(tx_owner_inner(h.id()), 10);
        assert!(exec_inner_for(h.id(), 20, "INSERT INTO t VALUES (2)", &[]).is_err());
        assert!(query_inner_for(h.id(), 20, "SELECT v FROM t", &[]).is_err());
        assert!(exec_inner_for(h.id(), 0, "INSERT INTO t VALUES (3)", &[]).is_err());
        assert!(tx_begin_fiber_inner(h.id(), 20).is_err());
        assert!(tx_end_fiber_inner(h.id(), 20, "COMMIT").is_err());
        assert!(tx_end_fiber_inner(h.id(), 20, "ROLLBACK").is_err());
        assert!(tx_begin_fiber_inner(h.id(), 10).is_err());
        exec_inner_for(h.id(), 10, "INSERT INTO t VALUES (1)", &[])?;
        tx_end_fiber_inner(h.id(), 10, "COMMIT")?;
        assert_eq!(tx_owner_inner(h.id()), 0);
        tx_begin_fiber_inner(h.id(), 20)?;
        assert_eq!(tx_owner_inner(h.id()), 20);
        exec_inner_for(h.id(), 20, "INSERT INTO t VALUES (2)", &[])?;
        tx_end_fiber_inner(h.id(), 20, "ROLLBACK")?;
        assert_eq!(tx_owner_inner(h.id()), 0);
        let q = query_inner_for(h.id(), 20, "SELECT count(*) AS c FROM t", &[])?;
        assert_eq!(q.rows[0][0], Cell::Int(1));
        close_inner(h.id())?;
        Ok(())
    }
}
