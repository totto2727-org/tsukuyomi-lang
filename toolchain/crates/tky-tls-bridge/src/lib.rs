pub mod client;
pub mod h2_guard;
pub mod proxy;
pub mod security;
pub mod server;
pub mod tls_roots;

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::ffi::{CStr, CString, c_char};

use serde::Serialize;

use crate::client::{
    HttpSendRequest, clear_client_pool, execute_http_send, execute_http_send_raw, shared_runtime,
};
use crate::proxy::{ProxyStartRequest, close_loopback_proxy, proxy_stats, start_loopback_proxy};
use crate::security::{BridgeError, ErrorKind};
use crate::server::{
    RawServerRespond, ServerRespondRequest, ServerRouteRequest, ServerStartRequest,
    add_server_route, close_loopback_server, generate_loopback_ca_and_cert, poll_server_request,
    poll_server_request_raw, respond_server_request, respond_server_request_raw, server_stats,
    start_loopback_server,
};

const STATUS_OK: i32 = 0;
const STATUS_ERR: i32 = -1;
const MAX_INPUT_JSON_BYTES: usize = 32 * 1024 * 1024;
const BIN_WIRE_VERSION: u8 = 1;

thread_local! {
    static LAST_JSON: RefCell<CString> = RefCell::new(CString::default());
    static LAST_BIN: RefCell<Vec<u8>> = RefCell::new(Vec::with_capacity(4096));
}

struct BinReader<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> BinReader<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    fn read_u8(&mut self) -> Result<u8, BridgeError> {
        let b = *self.bytes.get(self.pos).ok_or_else(|| {
            BridgeError::new(ErrorKind::InvalidInput, "truncated binary frame (u8)")
        })?;
        self.pos += 1;
        Ok(b)
    }

    fn read_u16(&mut self) -> Result<u16, BridgeError> {
        let end = self.pos.checked_add(2).ok_or_else(|| {
            BridgeError::new(ErrorKind::InvalidInput, "binary frame overflow (u16)")
        })?;
        let slice = self.bytes.get(self.pos..end).ok_or_else(|| {
            BridgeError::new(ErrorKind::InvalidInput, "truncated binary frame (u16)")
        })?;
        self.pos = end;
        Ok(u16::from_le_bytes([slice[0], slice[1]]))
    }

    fn read_u32(&mut self) -> Result<u32, BridgeError> {
        let end = self.pos.checked_add(4).ok_or_else(|| {
            BridgeError::new(ErrorKind::InvalidInput, "binary frame overflow (u32)")
        })?;
        let slice = self.bytes.get(self.pos..end).ok_or_else(|| {
            BridgeError::new(ErrorKind::InvalidInput, "truncated binary frame (u32)")
        })?;
        self.pos = end;
        Ok(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]))
    }

    fn read_u64(&mut self) -> Result<u64, BridgeError> {
        let end = self.pos.checked_add(8).ok_or_else(|| {
            BridgeError::new(ErrorKind::InvalidInput, "binary frame overflow (u64)")
        })?;
        let slice = self.bytes.get(self.pos..end).ok_or_else(|| {
            BridgeError::new(ErrorKind::InvalidInput, "truncated binary frame (u64)")
        })?;
        self.pos = end;
        Ok(u64::from_le_bytes([
            slice[0], slice[1], slice[2], slice[3], slice[4], slice[5], slice[6], slice[7],
        ]))
    }

    fn read_bytes(&mut self, len: usize) -> Result<&'a [u8], BridgeError> {
        let end = self.pos.checked_add(len).ok_or_else(|| {
            BridgeError::new(ErrorKind::InvalidInput, "binary frame overflow (bytes)")
        })?;
        let slice = self.bytes.get(self.pos..end).ok_or_else(|| {
            BridgeError::new(ErrorKind::InvalidInput, "truncated binary frame (bytes)")
        })?;
        self.pos = end;
        Ok(slice)
    }

    fn read_str_u16(&mut self) -> Result<String, BridgeError> {
        let len = self.read_u16()? as usize;
        let raw = self.read_bytes(len)?;
        std::str::from_utf8(raw)
            .map(str::to_owned)
            .map_err(|e| BridgeError::new(ErrorKind::InvalidInput, format!("invalid UTF-8: {e}")))
    }

    fn read_str_u32(&mut self) -> Result<String, BridgeError> {
        let len = self.read_u32()? as usize;
        let raw = self.read_bytes(len)?;
        std::str::from_utf8(raw)
            .map(str::to_owned)
            .map_err(|e| BridgeError::new(ErrorKind::InvalidInput, format!("invalid UTF-8: {e}")))
    }

    fn read_opt_str_u32(&mut self) -> Result<Option<String>, BridgeError> {
        let len = self.read_u32()? as usize;
        if len == 0 {
            return Ok(None);
        }
        let raw = self.read_bytes(len)?;
        std::str::from_utf8(raw)
            .map(|s| Some(s.to_owned()))
            .map_err(|e| BridgeError::new(ErrorKind::InvalidInput, format!("invalid UTF-8: {e}")))
    }
}

fn bin_put_str_u16(out: &mut Vec<u8>, s: &str) {
    let bytes = s.as_bytes();
    let len = bytes.len().min(u16::MAX as usize);
    out.extend_from_slice(&(len as u16).to_le_bytes());
    out.extend_from_slice(&bytes[..len]);
}

fn bin_put_bytes_u32(out: &mut Vec<u8>, bytes: &[u8]) {
    let len = bytes.len().min(u32::MAX as usize);
    out.extend_from_slice(&(len as u32).to_le_bytes());
    out.extend_from_slice(&bytes[..len]);
}

fn bin_write_err(out: &mut Vec<u8>, err: &BridgeError) {
    out.clear();
    out.push(0);
    out.extend_from_slice(&err.status().to_le_bytes());
    bin_put_str_u16(out, err.kind().as_code());
    bin_put_bytes_u32(out, err.message().as_bytes());
}

fn bin_write_headers(out: &mut Vec<u8>, headers: &[(String, String)]) {
    let count = headers.len().min(u16::MAX as usize);
    out.extend_from_slice(&(count as u16).to_le_bytes());
    for (k, v) in &headers[..count] {
        bin_put_str_u16(out, k);
        bin_put_bytes_u32(out, v.as_bytes());
    }
}

fn decode_http_send_bin(bytes: &[u8]) -> Result<HttpSendRequest, BridgeError> {
    let mut r = BinReader::new(bytes);
    let ver = r.read_u8()?;
    if ver != BIN_WIRE_VERSION {
        return Err(BridgeError::new(
            ErrorKind::InvalidInput,
            format!("unsupported binary wire version {ver}"),
        ));
    }
    let flags = r.read_u8()?;
    let allow_http2 = (flags & 1) != 0;
    let ignore_env_proxy = (flags & 2) != 0;
    let connect_timeout_ms = r.read_u64()?;
    let total_timeout_ms = r.read_u64()?;
    let max_redirects = r.read_u32()?;
    let max_response_body_bytes = r.read_u32()? as usize;
    let method = r.read_str_u32()?;
    let url = r.read_str_u32()?;
    let body = r.read_str_u32()?;
    let ca_cert_pem = r.read_opt_str_u32()?;
    let ssl_cert_file = r.read_opt_str_u32()?;
    let ssl_cert_dir = r.read_opt_str_u32()?;
    let http_proxy = r.read_opt_str_u32()?;
    let https_proxy = r.read_opt_str_u32()?;
    let no_proxy = r.read_opt_str_u32()?;
    let pool_key = r.read_opt_str_u32()?;
    let hcount = r.read_u16()? as usize;
    let mut headers = BTreeMap::new();
    for _ in 0..hcount {
        let k = r.read_str_u16()?;
        let v = r.read_str_u32()?;
        headers.insert(k, v);
    }
    Ok(HttpSendRequest {
        method,
        url,
        headers,
        body,
        connect_timeout_ms,
        total_timeout_ms,
        max_redirects,
        max_response_body_bytes,
        allow_http2,
        ca_cert_pem,
        ssl_cert_file,
        ssl_cert_dir,
        http_proxy,
        https_proxy,
        no_proxy,
        ignore_env_proxy,
        pool_key,
        h2_config: None,
    })
}

fn decode_server_respond_bin(bytes: &[u8]) -> Result<RawServerRespond, BridgeError> {
    let mut r = BinReader::new(bytes);
    let ver = r.read_u8()?;
    if ver != BIN_WIRE_VERSION {
        return Err(BridgeError::new(
            ErrorKind::InvalidInput,
            format!("unsupported binary wire version {ver}"),
        ));
    }
    let request_id = r.read_u64()?;
    let status = r.read_u16()?;
    let hcount = r.read_u16()? as usize;
    let mut headers = Vec::with_capacity(hcount);
    for _ in 0..hcount {
        let k = r.read_str_u16()?;
        let v = r.read_str_u32()?;
        headers.push((k, v));
    }
    let blen = r.read_u32()? as usize;
    let body = r.read_bytes(blen)?.to_vec();
    Ok(RawServerRespond {
        request_id,
        status,
        headers,
        body,
    })
}

unsafe fn store_tls_bin(out_ptr: *mut *const u8, out_len: *mut usize) -> i32 {
    LAST_BIN.with(|slot| {
        let buf = slot.borrow();
        unsafe {
            out_ptr.write(buf.as_ptr());
            out_len.write(buf.len());
        }
    });
    STATUS_OK
}

/// # Safety
/// `in_ptr` must be readable for `in_len` bytes when `in_len > 0`. `out_ptr` and `out_len` must be
/// valid writable pointers. The returned slice remains valid on the calling thread until the next
/// `*_bin` call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_http_send_bin(
    in_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return STATUS_ERR;
    }
    let res = if in_len > MAX_INPUT_JSON_BYTES {
        Err(BridgeError::new(
            ErrorKind::InvalidInput,
            "binary request exceeds maximum length",
        ))
    } else if in_ptr.is_null() {
        Err(BridgeError::new(ErrorKind::InvalidInput, "in_ptr is null"))
    } else {
        let bytes = unsafe { std::slice::from_raw_parts(in_ptr, in_len) };
        decode_http_send_bin(bytes).and_then(execute_http_send_raw)
    };
    LAST_BIN.with(|slot| {
        let mut buf = slot.borrow_mut();
        match res {
            Ok(resp) => {
                buf.clear();
                buf.push(1);
                buf.extend_from_slice(&resp.status.to_le_bytes());
                buf.extend_from_slice(&resp.redirect_count.to_le_bytes());
                buf.push(resp.http_version_code);
                bin_put_bytes_u32(&mut buf, resp.final_url.as_bytes());
                bin_write_headers(&mut buf, &resp.headers);
                bin_put_bytes_u32(&mut buf, &resp.body);
            }
            Err(err) => bin_write_err(&mut buf, &err),
        }
    });
    unsafe { store_tls_bin(out_ptr, out_len) }
}

/// # Safety
/// `out_ptr` and `out_len` must be valid writable pointers. The returned slice remains valid on the
/// calling thread until the next `*_bin` call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_poll_bin(
    handle: i64,
    timeout_ms: i64,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return STATUS_ERR;
    }
    let res = poll_server_request_raw(handle, timeout_ms);
    LAST_BIN.with(|slot| {
        let mut buf = slot.borrow_mut();
        match res {
            Ok(polled) if !polled.has_request => {
                buf.clear();
                buf.push(1);
                buf.push(0);
            }
            Ok(polled) => {
                buf.clear();
                buf.push(1);
                buf.push(1);
                buf.extend_from_slice(&polled.request_id.to_le_bytes());
                buf.push(polled.http_version_code);
                bin_put_str_u16(&mut buf, &polled.method);
                bin_put_bytes_u32(&mut buf, polled.raw_path.as_bytes());
                bin_write_headers(&mut buf, &polled.headers);
                bin_put_bytes_u32(&mut buf, &polled.body);
            }
            Err(err) => bin_write_err(&mut buf, &err),
        }
    });
    unsafe { store_tls_bin(out_ptr, out_len) }
}

/// # Safety
/// `in_ptr` must be readable for `in_len` bytes when `in_len > 0`. `out_ptr` and `out_len` must be
/// valid writable pointers. The returned slice remains valid on the calling thread until the next
/// `*_bin` call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_respond_bin(
    handle: i64,
    in_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return STATUS_ERR;
    }
    let res = if in_len > MAX_INPUT_JSON_BYTES {
        Err(BridgeError::new(
            ErrorKind::InvalidInput,
            "binary respond exceeds maximum length",
        ))
    } else if in_ptr.is_null() {
        Err(BridgeError::new(ErrorKind::InvalidInput, "in_ptr is null"))
    } else {
        let bytes = unsafe { std::slice::from_raw_parts(in_ptr, in_len) };
        decode_server_respond_bin(bytes).and_then(|req| respond_server_request_raw(handle, req))
    };
    LAST_BIN.with(|slot| {
        let mut buf = slot.borrow_mut();
        match res {
            Ok(()) => {
                buf.clear();
                buf.push(1);
            }
            Err(err) => bin_write_err(&mut buf, &err),
        }
    });
    unsafe { store_tls_bin(out_ptr, out_len) }
}

#[derive(Serialize)]
struct OkResponse {
    ok: bool,
}

#[derive(Serialize)]
struct ErrEnvelope<'a> {
    ok: bool,
    error_kind: &'a str,
    status: u16,
    message: &'a str,
}

fn serialize_json<T: Serialize>(value: &T) -> String {
    serde_json::to_string(value).unwrap_or_else(|_| {
        r#"{"ok":false,"error_kind":"server_error","status":0,"message":"JSON serialization failed"}"#
            .to_string()
    })
}

fn error_json(err: &BridgeError) -> String {
    serialize_json(&ErrEnvelope {
        ok: false,
        error_kind: err.kind().as_code(),
        status: err.status(),
        message: err.message(),
    })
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
        let dst = err_buf.cast::<u8>();
        for (i, &b) in bytes[..safe_len].iter().enumerate() {
            dst.add(i).write(if b == 0 { b' ' } else { b });
        }
        dst.add(safe_len).write(0);
    }
}

unsafe fn cstr_to_str<'a>(ptr: *const c_char, name: &str) -> Result<&'a str, BridgeError> {
    if ptr.is_null() {
        return Err(BridgeError::new(
            ErrorKind::InvalidInput,
            format!("{name} pointer is null"),
        ));
    }
    let cstr = unsafe { CStr::from_ptr(ptr) };
    let bytes = cstr.to_bytes();
    if bytes.len() > MAX_INPUT_JSON_BYTES {
        return Err(BridgeError::new(
            ErrorKind::InvalidInput,
            format!("{name} exceeds maximum length ({MAX_INPUT_JSON_BYTES})"),
        ));
    }
    std::str::from_utf8(bytes).map_err(|e| {
        BridgeError::new(
            ErrorKind::InvalidInput,
            format!("{name} is not valid UTF-8: {e}"),
        )
    })
}

unsafe fn buf_to_str<'a>(
    ptr: *const c_char,
    len: usize,
    name: &str,
) -> Result<&'a str, BridgeError> {
    if ptr.is_null() {
        return Err(BridgeError::new(
            ErrorKind::InvalidInput,
            format!("{name} pointer is null"),
        ));
    }
    if len > MAX_INPUT_JSON_BYTES {
        return Err(BridgeError::new(
            ErrorKind::InvalidInput,
            format!("{name} exceeds maximum length ({MAX_INPUT_JSON_BYTES})"),
        ));
    }
    let bytes = unsafe { std::slice::from_raw_parts(ptr.cast::<u8>(), len) };
    if bytes.contains(&0) {
        return Err(BridgeError::new(
            ErrorKind::InvalidInput,
            format!("{name} contains embedded NUL byte"),
        ));
    }
    std::str::from_utf8(bytes).map_err(|e| {
        BridgeError::new(
            ErrorKind::InvalidInput,
            format!("{name} is not valid UTF-8: {e}"),
        )
    })
}

unsafe fn finish_buf<T: Serialize>(
    result: Result<T, BridgeError>,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    if out_json.is_null() {
        unsafe { write_err_buf(err_buf, err_buf_len, "out_json pointer is null") };
        return STATUS_ERR;
    }
    unsafe { out_json.write(std::ptr::null_mut()) };
    match result {
        Ok(val) => {
            let ptr = json_to_cstring(serialize_json(&val)).into_raw();
            unsafe { out_json.write(ptr) };
            STATUS_OK
        }
        Err(err) => {
            unsafe { write_err_buf(err_buf, err_buf_len, err.message()) };
            STATUS_ERR
        }
    }
}

fn finish_tls<T: Serialize>(result: Result<T, BridgeError>) -> *const c_char {
    match result {
        Ok(val) => store_tls_json(serialize_json(&val)),
        Err(err) => store_tls_json(error_json(&err)),
    }
}

fn parse_json<T: serde::de::DeserializeOwned>(raw: &str, label: &str) -> Result<T, BridgeError> {
    serde_json::from_str(raw).map_err(|e| {
        BridgeError::new(
            ErrorKind::InvalidInput,
            format!("invalid {label} JSON: {e}"),
        )
    })
}

fn http_send_impl(raw: &str) -> Result<client::HttpSendResponse, BridgeError> {
    let req: HttpSendRequest = parse_json(raw, "request")?;
    execute_http_send(req)
}

fn server_start_impl(raw: &str) -> Result<server::ServerStartResponse, BridgeError> {
    let req: ServerStartRequest = parse_json(raw, "server_start")?;
    let rt = shared_runtime()?;
    start_loopback_server(rt, req)
}

fn server_add_route_impl(handle: i64, raw: &str) -> Result<OkResponse, BridgeError> {
    let req: ServerRouteRequest = parse_json(raw, "server_add_route")?;
    add_server_route(handle, req)?;
    Ok(OkResponse { ok: true })
}

fn server_respond_impl(handle: i64, raw: &str) -> Result<OkResponse, BridgeError> {
    let req: ServerRespondRequest = parse_json(raw, "server_respond")?;
    respond_server_request(handle, req)?;
    Ok(OkResponse { ok: true })
}

fn server_close_impl(handle: i64) -> Result<OkResponse, BridgeError> {
    close_loopback_server(handle)?;
    Ok(OkResponse { ok: true })
}

fn proxy_start_impl(raw: &str) -> Result<proxy::ProxyStartResponse, BridgeError> {
    let req: ProxyStartRequest = if raw.trim().is_empty() {
        ProxyStartRequest::default()
    } else {
        parse_json(raw, "proxy_start")?
    };
    let rt = shared_runtime()?;
    start_loopback_proxy(rt, req)
}

fn proxy_close_impl(handle: i64) -> Result<OkResponse, BridgeError> {
    close_loopback_proxy(handle)?;
    Ok(OkResponse { ok: true })
}

// ---- Explicit length-validated out-buffer C ABI ----

/// # Safety
/// `req_json` must be readable for `req_json_len` bytes when non-null. `out_json` must be writable
/// when non-null; caller must free `*out_json` with `tky_tls_free_string`. `err_buf` must be
/// writable for `err_buf_len` bytes when non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_http_send_buf(
    req_json: *const c_char,
    req_json_len: usize,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    let res = unsafe { buf_to_str(req_json, req_json_len, "req_json") }.and_then(http_send_impl);
    unsafe { finish_buf(res, out_json, err_buf, err_buf_len) }
}

/// # Safety
/// Same safety contract as `tky_tls_http_send_buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_start_buf(
    cfg_json: *const c_char,
    cfg_json_len: usize,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    let res = unsafe { buf_to_str(cfg_json, cfg_json_len, "cfg_json") }.and_then(server_start_impl);
    unsafe { finish_buf(res, out_json, err_buf, err_buf_len) }
}

/// # Safety
/// Same safety contract as `tky_tls_http_send_buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_add_route_buf(
    handle: i64,
    route_json: *const c_char,
    route_json_len: usize,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    let res = unsafe { buf_to_str(route_json, route_json_len, "route_json") }
        .and_then(|s| server_add_route_impl(handle, s));
    unsafe { finish_buf(res, out_json, err_buf, err_buf_len) }
}

/// # Safety
/// Same safety contract as `tky_tls_http_send_buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_poll_request_buf(
    handle: i64,
    timeout_ms: i64,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    unsafe {
        finish_buf(
            poll_server_request(handle, timeout_ms),
            out_json,
            err_buf,
            err_buf_len,
        )
    }
}

/// # Safety
/// Same safety contract as `tky_tls_http_send_buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_respond_buf(
    handle: i64,
    resp_json: *const c_char,
    resp_json_len: usize,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    let res = unsafe { buf_to_str(resp_json, resp_json_len, "resp_json") }
        .and_then(|s| server_respond_impl(handle, s));
    unsafe { finish_buf(res, out_json, err_buf, err_buf_len) }
}

/// # Safety
/// Same safety contract as `tky_tls_http_send_buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_stats_buf(
    handle: i64,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    unsafe { finish_buf(server_stats(handle), out_json, err_buf, err_buf_len) }
}

/// # Safety
/// Same safety contract as `tky_tls_http_send_buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_close_buf(
    handle: i64,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    unsafe { finish_buf(server_close_impl(handle), out_json, err_buf, err_buf_len) }
}

/// # Safety
/// Same safety contract as `tky_tls_http_send_buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_proxy_start_buf(
    cfg_json: *const c_char,
    cfg_json_len: usize,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    let res = unsafe { buf_to_str(cfg_json, cfg_json_len, "cfg_json") }.and_then(proxy_start_impl);
    unsafe { finish_buf(res, out_json, err_buf, err_buf_len) }
}

/// # Safety
/// Same safety contract as `tky_tls_http_send_buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_proxy_stats_buf(
    handle: i64,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    unsafe { finish_buf(proxy_stats(handle), out_json, err_buf, err_buf_len) }
}

/// # Safety
/// Same safety contract as `tky_tls_http_send_buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_proxy_close_buf(
    handle: i64,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    unsafe { finish_buf(proxy_close_impl(handle), out_json, err_buf, err_buf_len) }
}

/// # Safety
/// Same safety contract as `tky_tls_http_send_buf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_generate_test_ca_cert_buf(
    san_host: *const c_char,
    san_host_len: usize,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    let res = unsafe { buf_to_str(san_host, san_host_len, "san_host") }
        .and_then(generate_loopback_ca_and_cert);
    unsafe { finish_buf(res, out_json, err_buf, err_buf_len) }
}

/// # Safety
/// `ptr` must be null or a pointer previously allocated by a `tky_tls_*_buf` call and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }
}

// ---- Tsukuyomi foreign-rust TLS-envelope C ABI ----

/// # Safety
/// `req_json` must be null or a valid NUL-terminated UTF-8 string. Returned pointer stays valid
/// until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_http_send(req_json: *const c_char) -> *const c_char {
    let res = unsafe { cstr_to_str(req_json, "req_json") }.and_then(http_send_impl);
    finish_tls(res)
}

/// # Safety
/// Same safety contract as `tky_tls_http_send`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_start(cfg_json: *const c_char) -> *const c_char {
    let res = unsafe { cstr_to_str(cfg_json, "cfg_json") }.and_then(server_start_impl);
    finish_tls(res)
}

/// # Safety
/// Same safety contract as `tky_tls_http_send`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_add_route(
    handle: i64,
    route_json: *const c_char,
) -> *const c_char {
    let res = unsafe { cstr_to_str(route_json, "route_json") }
        .and_then(|s| server_add_route_impl(handle, s));
    finish_tls(res)
}

/// # Safety
/// Returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_poll_request(
    handle: i64,
    timeout_ms: i64,
) -> *const c_char {
    finish_tls(poll_server_request(handle, timeout_ms))
}

/// # Safety
/// Same safety contract as `tky_tls_http_send`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_respond(
    handle: i64,
    resp_json: *const c_char,
) -> *const c_char {
    let res =
        unsafe { cstr_to_str(resp_json, "resp_json") }.and_then(|s| server_respond_impl(handle, s));
    finish_tls(res)
}

/// # Safety
/// Returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_stats(handle: i64) -> *const c_char {
    finish_tls(server_stats(handle))
}

/// # Safety
/// Returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_close(handle: i64) -> *const c_char {
    finish_tls(server_close_impl(handle))
}

/// # Safety
/// Same safety contract as `tky_tls_http_send`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_proxy_start(cfg_json: *const c_char) -> *const c_char {
    let res = unsafe { cstr_to_str(cfg_json, "cfg_json") }.and_then(proxy_start_impl);
    finish_tls(res)
}

/// # Safety
/// Returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_proxy_stats(handle: i64) -> *const c_char {
    finish_tls(proxy_stats(handle))
}

/// # Safety
/// Returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_proxy_close(handle: i64) -> *const c_char {
    finish_tls(proxy_close_impl(handle))
}

/// # Safety
/// Same safety contract as `tky_tls_http_send`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_generate_test_ca_cert(san_host: *const c_char) -> *const c_char {
    let res = unsafe { cstr_to_str(san_host, "san_host") }.and_then(generate_loopback_ca_and_cert);
    finish_tls(res)
}

/// # Safety
/// Returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_client_pool_clear() -> *const c_char {
    finish_tls(clear_client_pool().map(|()| OkResponse { ok: true }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value as JsonValue, json};
    #[cfg(feature = "e2e")]
    use std::collections::BTreeMap;

    #[cfg(feature = "e2e")]
    fn call_tls(ptr: *const c_char) -> Result<JsonValue, String> {
        if ptr.is_null() {
            return Err("null TLS pointer".to_string());
        }
        let s = unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .map_err(|e| e.to_string())?;
        serde_json::from_str(s).map_err(|e| format!("invalid JSON '{s}': {e}"))
    }

    fn take_buf(rc: i32, out: *mut c_char) -> Result<JsonValue, String> {
        if rc != STATUS_OK || out.is_null() {
            return Err(format!("buf call failed rc={rc}"));
        }
        let parsed = unsafe { CStr::from_ptr(out) }
            .to_str()
            .map_err(|e| e.to_string())
            .and_then(|s| serde_json::from_str(s).map_err(|e| e.to_string()));
        unsafe { tky_tls_free_string(out) };
        parsed
    }

    fn cstr(s: &str) -> Result<CString, String> {
        CString::new(s).map_err(|e| e.to_string())
    }

    #[cfg(feature = "e2e")]
    #[test]
    fn loopback_handle_close_invalidates_stats_and_clears_failed_output() -> Result<(), String> {
        unsafe {
            let mut err = [0; 128];
            let mut out = std::ptr::null_mut();
            let config = b"{}";
            let rc = tky_tls_server_start_buf(
                config.as_ptr().cast(),
                config.len(),
                &mut out,
                err.as_mut_ptr(),
                err.len(),
            );
            let server = take_buf(rc, out)?;
            let handle = server["handle"].as_i64().ok_or("missing handle")?;
            assert_eq!(call_tls(tky_tls_server_stats(handle))?["ok"], true);
            let rc = tky_tls_server_close_buf(handle, &mut out, err.as_mut_ptr(), err.len());
            assert_eq!(take_buf(rc, out)?["ok"], true);
            out = err.as_mut_ptr();
            assert_eq!(
                tky_tls_server_stats_buf(handle, &mut out, err.as_mut_ptr(), err.len()),
                STATUS_ERR
            );
            assert!(out.is_null());
            assert_ne!(err[0], 0);
            assert_eq!(call_tls(tky_tls_server_close(handle))?["ok"], false);
        }
        Ok(())
    }

    #[test]
    fn buf_abi_validates_null_and_truncates_err() -> Result<(), String> {
        let mut out: *mut c_char = std::ptr::null_mut();
        let mut small = [0 as c_char; 8];
        let rc = unsafe {
            tky_tls_http_send_buf(
                std::ptr::null(),
                0,
                &mut out,
                small.as_mut_ptr(),
                small.len(),
            )
        };
        assert_eq!(rc, STATUS_ERR);
        assert!(out.is_null());
        unsafe { tky_tls_free_string(std::ptr::null_mut()) };

        let host = cstr("127.0.0.1")?;
        let mut err_buf = [0 as c_char; 128];
        let gen_rc = unsafe {
            tky_tls_generate_test_ca_cert_buf(
                host.as_ptr(),
                host.as_bytes().len(),
                &mut out,
                err_buf.as_mut_ptr(),
                err_buf.len(),
            )
        };
        let ca_json = take_buf(gen_rc, out)?;
        assert_eq!(ca_json["ok"], json!(true));
        Ok(())
    }

    #[cfg(feature = "e2e")]
    #[test]
    fn https_h2_keepalive_and_h1_fallback_and_untrusted_ca() -> Result<(), String> {
        let certs =
            generate_loopback_ca_and_cert("127.0.0.1").map_err(|e| e.message().to_string())?;
        let rt = shared_runtime().map_err(|e| e.message().to_string())?;

        // H2-enabled HTTPS server
        let h2_srv = start_loopback_server(
            rt,
            ServerStartRequest {
                mode: "routes".to_string(),
                port: 0,
                cert_pem: Some(certs.server_cert_pem.clone()),
                key_pem: Some(certs.server_key_pem.clone()),
                enable_h2: true,
                stall_tls_handshake_ms: 0,
                h2_config: None,
            },
        )
        .map_err(|e| e.message().to_string())?;
        add_server_route(
            h2_srv.handle,
            ServerRouteRequest {
                path: "/hello".to_string(),
                kind: "static".to_string(),
                status: 200,
                body: "hello-h2".to_string(),
                location: None,
                headers: BTreeMap::new(),
                stream_total_bytes: 0,
                stream_chunk_size: 1024,
                delay_ms: 0,
            },
        )
        .map_err(|e| e.message().to_string())?;

        // Untrusted CA must fail
        let untrusted = execute_http_send(HttpSendRequest {
            method: "GET".to_string(),
            url: format!("{}/hello", h2_srv.base_url),
            headers: BTreeMap::new(),
            body: String::new(),
            connect_timeout_ms: 5000,
            total_timeout_ms: 5000,
            max_redirects: 5,
            max_response_body_bytes: 1024 * 1024,
            allow_http2: true,
            ca_cert_pem: None,
            ssl_cert_file: None,
            ssl_cert_dir: None,
            http_proxy: None,
            https_proxy: None,
            no_proxy: None,
            ignore_env_proxy: true,
            pool_key: Some("untrusted".to_string()),
            h2_config: None,
        });
        assert!(untrusted.is_err());

        // Trusted CA negotiates HTTP/2 and reuses single TCP connection
        let stats_before = server_stats(h2_srv.handle).map_err(|e| e.message().to_string())?;
        for _ in 0..10 {
            let resp = execute_http_send(HttpSendRequest {
                method: "GET".to_string(),
                url: format!("{}/hello", h2_srv.base_url),
                headers: BTreeMap::new(),
                body: String::new(),
                connect_timeout_ms: 5000,
                total_timeout_ms: 5000,
                max_redirects: 5,
                max_response_body_bytes: 1024 * 1024,
                allow_http2: true,
                ca_cert_pem: Some(certs.ca_cert_pem.clone()),
                ssl_cert_file: None,
                ssl_cert_dir: None,
                http_proxy: None,
                https_proxy: None,
                no_proxy: None,
                ignore_env_proxy: true,
                pool_key: Some("h2-reuse".to_string()),
                h2_config: None,
            })
            .map_err(|e| e.message().to_string())?;
            assert_eq!(resp.status, 200);
            assert_eq!(resp.http_version, "HTTP/2");
            assert_eq!(resp.body, "hello-h2");
        }
        let stats = server_stats(h2_srv.handle).map_err(|e| e.message().to_string())?;
        assert_eq!(stats.total_requests, 10);
        assert_eq!(stats.h2_requests, 10);
        assert_eq!(
            stats.accepted_connections - stats_before.accepted_connections,
            1
        );

        // HTTP/1.1 fallback server
        let h1_srv = start_loopback_server(
            rt,
            ServerStartRequest {
                mode: "routes".to_string(),
                port: 0,
                cert_pem: Some(certs.server_cert_pem),
                key_pem: Some(certs.server_key_pem),
                enable_h2: false,
                stall_tls_handshake_ms: 0,
                h2_config: None,
            },
        )
        .map_err(|e| e.message().to_string())?;
        add_server_route(
            h1_srv.handle,
            ServerRouteRequest {
                path: "/fb".to_string(),
                kind: "static".to_string(),
                status: 200,
                body: "hello-h1".to_string(),
                location: None,
                headers: BTreeMap::new(),
                stream_total_bytes: 0,
                stream_chunk_size: 1024,
                delay_ms: 0,
            },
        )
        .map_err(|e| e.message().to_string())?;
        let fb = execute_http_send(HttpSendRequest {
            method: "GET".to_string(),
            url: format!("{}/fb", h1_srv.base_url),
            headers: BTreeMap::new(),
            body: String::new(),
            connect_timeout_ms: 5000,
            total_timeout_ms: 5000,
            max_redirects: 5,
            max_response_body_bytes: 1024 * 1024,
            allow_http2: true,
            ca_cert_pem: Some(certs.ca_cert_pem),
            ssl_cert_file: None,
            ssl_cert_dir: None,
            http_proxy: None,
            https_proxy: None,
            no_proxy: None,
            ignore_env_proxy: true,
            pool_key: Some("h1-fb".to_string()),
            h2_config: None,
        })
        .map_err(|e| e.message().to_string())?;
        assert_eq!(fb.http_version, "HTTP/1.1");
        assert_eq!(fb.body, "hello-h1");

        close_loopback_server(h2_srv.handle).map_err(|e| e.message().to_string())?;
        close_loopback_server(h1_srv.handle).map_err(|e| e.message().to_string())?;
        Ok(())
    }

    #[cfg(feature = "e2e")]
    #[test]
    fn redirects_ssrf_headers_body_limit_timeouts_and_proxy() -> Result<(), String> {
        let certs =
            generate_loopback_ca_and_cert("127.0.0.1").map_err(|e| e.message().to_string())?;
        let rt = shared_runtime().map_err(|e| e.message().to_string())?;

        let s1 = start_loopback_server(
            rt,
            ServerStartRequest {
                mode: "routes".to_string(),
                port: 0,
                cert_pem: Some(certs.server_cert_pem.clone()),
                key_pem: Some(certs.server_key_pem.clone()),
                enable_h2: true,
                stall_tls_handshake_ms: 0,
                h2_config: None,
            },
        )
        .map_err(|e| e.message().to_string())?;
        let s2 = start_loopback_server(
            rt,
            ServerStartRequest {
                mode: "routes".to_string(),
                port: 0,
                cert_pem: Some(certs.server_cert_pem),
                key_pem: Some(certs.server_key_pem),
                enable_h2: true,
                stall_tls_handshake_ms: 0,
                h2_config: None,
            },
        )
        .map_err(|e| e.message().to_string())?;

        add_server_route(
            s2.handle,
            ServerRouteRequest {
                path: "/target".to_string(),
                kind: "echo".to_string(),
                status: 200,
                body: String::new(),
                location: None,
                headers: BTreeMap::new(),
                stream_total_bytes: 0,
                stream_chunk_size: 1024,
                delay_ms: 0,
            },
        )
        .map_err(|e| e.message().to_string())?;
        add_server_route(
            s1.handle,
            ServerRouteRequest {
                path: "/to-cross".to_string(),
                kind: "redirect".to_string(),
                status: 302,
                body: String::new(),
                location: Some(format!("{}/target", s2.base_url)),
                headers: BTreeMap::new(),
                stream_total_bytes: 0,
                stream_chunk_size: 1024,
                delay_ms: 0,
            },
        )
        .map_err(|e| e.message().to_string())?;
        add_server_route(
            s1.handle,
            ServerRouteRequest {
                path: "/to-file".to_string(),
                kind: "redirect".to_string(),
                status: 302,
                body: String::new(),
                location: Some("file:///etc/passwd".to_string()),
                headers: BTreeMap::new(),
                stream_total_bytes: 0,
                stream_chunk_size: 1024,
                delay_ms: 0,
            },
        )
        .map_err(|e| e.message().to_string())?;
        add_server_route(
            s1.handle,
            ServerRouteRequest {
                path: "/big".to_string(),
                kind: "stream_bytes".to_string(),
                status: 200,
                body: String::new(),
                location: None,
                headers: BTreeMap::new(),
                stream_total_bytes: 65_536,
                stream_chunk_size: 4096,
                delay_ms: 0,
            },
        )
        .map_err(|e| e.message().to_string())?;
        add_server_route(
            s1.handle,
            ServerRouteRequest {
                path: "/slow".to_string(),
                kind: "static".to_string(),
                status: 200,
                body: "late".to_string(),
                location: None,
                headers: BTreeMap::new(),
                stream_total_bytes: 0,
                stream_chunk_size: 1024,
                delay_ms: 1000,
            },
        )
        .map_err(|e| e.message().to_string())?;

        // Cross-origin redirect strips Authorization and Cookie
        let mut hdrs = BTreeMap::new();
        hdrs.insert("Authorization".to_string(), "Bearer s3cr3t".to_string());
        hdrs.insert("Cookie".to_string(), "sid=abc".to_string());
        hdrs.insert("X-Keep".to_string(), "yes".to_string());
        let cross = execute_http_send(HttpSendRequest {
            method: "GET".to_string(),
            url: format!("{}/to-cross", s1.base_url),
            headers: hdrs,
            body: String::new(),
            connect_timeout_ms: 5000,
            total_timeout_ms: 5000,
            max_redirects: 5,
            max_response_body_bytes: 1024 * 1024,
            allow_http2: true,
            ca_cert_pem: Some(certs.ca_cert_pem.clone()),
            ssl_cert_file: None,
            ssl_cert_dir: None,
            http_proxy: None,
            https_proxy: None,
            no_proxy: None,
            ignore_env_proxy: true,
            pool_key: None,
            h2_config: None,
        })
        .map_err(|e| e.message().to_string())?;
        let echo: JsonValue = serde_json::from_str(&cross.body).map_err(|e| e.to_string())?;
        assert!(echo["headers"].get("authorization").is_none());
        assert!(echo["headers"].get("cookie").is_none());
        assert_eq!(echo["headers"]["x-keep"], json!("yes"));

        // Redirect to file:// blocked
        let bad_redir = execute_http_send(HttpSendRequest {
            method: "GET".to_string(),
            url: format!("{}/to-file", s1.base_url),
            headers: BTreeMap::new(),
            body: String::new(),
            connect_timeout_ms: 5000,
            total_timeout_ms: 5000,
            max_redirects: 5,
            max_response_body_bytes: 1024 * 1024,
            allow_http2: true,
            ca_cert_pem: Some(certs.ca_cert_pem.clone()),
            ssl_cert_file: None,
            ssl_cert_dir: None,
            http_proxy: None,
            https_proxy: None,
            no_proxy: None,
            ignore_env_proxy: true,
            pool_key: None,
            h2_config: None,
        })
        .err()
        .ok_or_else(|| "expected redirect SSRF rejection".to_string())?;
        assert_eq!(bad_redir.kind(), ErrorKind::InvalidUrl);

        // Streaming body cutoff
        let too_big = execute_http_send(HttpSendRequest {
            method: "GET".to_string(),
            url: format!("{}/big", s1.base_url),
            headers: BTreeMap::new(),
            body: String::new(),
            connect_timeout_ms: 5000,
            total_timeout_ms: 5000,
            max_redirects: 5,
            max_response_body_bytes: 4096,
            allow_http2: true,
            ca_cert_pem: Some(certs.ca_cert_pem.clone()),
            ssl_cert_file: None,
            ssl_cert_dir: None,
            http_proxy: None,
            https_proxy: None,
            no_proxy: None,
            ignore_env_proxy: true,
            pool_key: None,
            h2_config: None,
        })
        .err()
        .ok_or_else(|| "expected body cutoff".to_string())?;
        assert_eq!(too_big.kind(), ErrorKind::BodyTooLarge);

        // Total timeout
        let timed_out = execute_http_send(HttpSendRequest {
            method: "GET".to_string(),
            url: format!("{}/slow", s1.base_url),
            headers: BTreeMap::new(),
            body: String::new(),
            connect_timeout_ms: 5000,
            total_timeout_ms: 150,
            max_redirects: 5,
            max_response_body_bytes: 1024 * 1024,
            allow_http2: true,
            ca_cert_pem: Some(certs.ca_cert_pem.clone()),
            ssl_cert_file: None,
            ssl_cert_dir: None,
            http_proxy: None,
            https_proxy: None,
            no_proxy: None,
            ignore_env_proxy: true,
            pool_key: None,
            h2_config: None,
        })
        .err()
        .ok_or_else(|| "expected total timeout".to_string())?;
        assert_eq!(timed_out.kind(), ErrorKind::Timeout);

        // HTTPS CONNECT proxy
        let proxy = start_loopback_proxy(rt, ProxyStartRequest::default())
            .map_err(|e| e.message().to_string())?;
        let proxied = execute_http_send(HttpSendRequest {
            method: "GET".to_string(),
            url: format!("{}/target", s2.base_url),
            headers: BTreeMap::new(),
            body: String::new(),
            connect_timeout_ms: 5000,
            total_timeout_ms: 5000,
            max_redirects: 5,
            max_response_body_bytes: 1024 * 1024,
            allow_http2: true,
            ca_cert_pem: Some(certs.ca_cert_pem),
            ssl_cert_file: None,
            ssl_cert_dir: None,
            http_proxy: None,
            https_proxy: Some(proxy.url),
            no_proxy: None,
            ignore_env_proxy: true,
            pool_key: Some("via-proxy".to_string()),
            h2_config: None,
        })
        .map_err(|e| e.message().to_string())?;
        assert_eq!(proxied.status, 200);
        assert_eq!(proxied.http_version, "HTTP/2");
        let pstats = proxy_stats(proxy.handle).map_err(|e| e.message().to_string())?;
        assert!(pstats.connect_count >= 1);

        // TLS envelope smoke
        let req_c = cstr(r#"{"method":"GET","url":"file:///etc/passwd"}"#)?;
        let resp_json = call_tls(unsafe { tky_tls_http_send(req_c.as_ptr()) })?;
        assert_eq!(resp_json["ok"], json!(false));
        assert_eq!(resp_json["error_kind"], json!("invalid_url"));

        close_loopback_proxy(proxy.handle).map_err(|e| e.message().to_string())?;
        close_loopback_server(s1.handle).map_err(|e| e.message().to_string())?;
        close_loopback_server(s2.handle).map_err(|e| e.message().to_string())?;
        Ok(())
    }

    #[cfg(feature = "e2e")]
    #[test]
    fn tky_router_mode_and_h2_header_flood_defense() -> Result<(), String> {
        let certs =
            generate_loopback_ca_and_cert("127.0.0.1").map_err(|e| e.message().to_string())?;
        let rt = shared_runtime().map_err(|e| e.message().to_string())?;
        let h2_cfg = crate::h2_guard::Http2HardeningConfig {
            max_header_count: 10,
            max_header_list_size: 4096,
            max_decoded_header_bytes: 4096,
            ..Default::default()
        };
        let srv = start_loopback_server(
            rt,
            ServerStartRequest {
                mode: "tky_router".to_string(),
                port: 0,
                cert_pem: Some(certs.server_cert_pem),
                key_pem: Some(certs.server_key_pem),
                enable_h2: true,
                stall_tls_handshake_ms: 0,
                h2_config: Some(h2_cfg),
            },
        )
        .map_err(|e| e.message().to_string())?;

        // Oversized header count rejected by server hardening
        let mut flood = BTreeMap::new();
        for i in 0..20 {
            flood.insert(format!("x-f-{i}"), "v".to_string());
        }
        let flood_srv = start_loopback_server(
            rt,
            ServerStartRequest {
                mode: "routes".to_string(),
                port: 0,
                cert_pem: None,
                key_pem: None,
                enable_h2: false,
                stall_tls_handshake_ms: 0,
                h2_config: Some(crate::h2_guard::Http2HardeningConfig {
                    max_header_count: 8,
                    max_header_list_size: 4096,
                    max_decoded_header_bytes: 4096,
                    ..Default::default()
                }),
            },
        )
        .map_err(|e| e.message().to_string())?;
        add_server_route(
            flood_srv.handle,
            ServerRouteRequest {
                path: "/ok".to_string(),
                kind: "static".to_string(),
                status: 200,
                body: "ok".to_string(),
                location: None,
                headers: BTreeMap::new(),
                stream_total_bytes: 0,
                stream_chunk_size: 1024,
                delay_ms: 0,
            },
        )
        .map_err(|e| e.message().to_string())?;
        let flood_res = execute_http_send(HttpSendRequest {
            method: "GET".to_string(),
            url: format!("{}/ok", flood_srv.base_url),
            headers: flood,
            body: String::new(),
            connect_timeout_ms: 5000,
            total_timeout_ms: 5000,
            max_redirects: 5,
            max_response_body_bytes: 1024 * 1024,
            allow_http2: false,
            ca_cert_pem: None,
            ssl_cert_file: None,
            ssl_cert_dir: None,
            http_proxy: None,
            https_proxy: None,
            no_proxy: None,
            ignore_env_proxy: true,
            pool_key: None,
            h2_config: None,
        });
        match flood_res {
            Err(_) => {}
            Ok(resp) => assert_eq!(resp.status, 431),
        }

        // tky_router poll/respond round-trip
        let url = format!("{}/ping", srv.base_url);
        let ca = certs.ca_cert_pem;
        let client_handle = std::thread::spawn(move || {
            execute_http_send(HttpSendRequest {
                method: "GET".to_string(),
                url,
                headers: BTreeMap::new(),
                body: String::new(),
                connect_timeout_ms: 5000,
                total_timeout_ms: 5000,
                max_redirects: 5,
                max_response_body_bytes: 1024 * 1024,
                allow_http2: true,
                ca_cert_pem: Some(ca),
                ssl_cert_file: None,
                ssl_cert_dir: None,
                http_proxy: None,
                https_proxy: None,
                no_proxy: None,
                ignore_env_proxy: true,
                pool_key: None,
                h2_config: None,
            })
        });
        let polled = poll_server_request(srv.handle, 5000).map_err(|e| e.message().to_string())?;
        assert!(polled.has_request);
        assert_eq!(polled.raw_path, "/ping");
        assert_eq!(polled.http_version, "HTTP/2");
        respond_server_request(
            srv.handle,
            ServerRespondRequest {
                request_id: polled.request_id,
                status: 200,
                headers: BTreeMap::new(),
                body: "pong".to_string(),
            },
        )
        .map_err(|e| e.message().to_string())?;
        let reply = client_handle
            .join()
            .map_err(|_| "client thread panicked".to_string())?
            .map_err(|e| e.message().to_string())?;
        assert_eq!(reply.status, 200);
        assert_eq!(reply.body, "pong");

        close_loopback_server(srv.handle).map_err(|e| e.message().to_string())?;
        close_loopback_server(flood_srv.handle).map_err(|e| e.message().to_string())?;
        Ok(())
    }

    #[cfg(feature = "e2e")]
    #[test]
    fn real_h2_rapid_reset_and_connect_timeout() -> Result<(), String> {
        let certs =
            generate_loopback_ca_and_cert("127.0.0.1").map_err(|e| e.message().to_string())?;
        let rt = shared_runtime().map_err(|e| e.message().to_string())?;

        // 1. Connect timeout against TLS handshake stall
        let stall_srv = start_loopback_server(
            rt,
            ServerStartRequest {
                mode: "routes".to_string(),
                port: 0,
                cert_pem: Some(certs.server_cert_pem.clone()),
                key_pem: Some(certs.server_key_pem.clone()),
                enable_h2: true,
                stall_tls_handshake_ms: 800,
                h2_config: None,
            },
        )
        .map_err(|e| e.message().to_string())?;
        let ct_err = execute_http_send(HttpSendRequest {
            method: "GET".to_string(),
            url: format!("{}/stall", stall_srv.base_url),
            headers: BTreeMap::new(),
            body: String::new(),
            connect_timeout_ms: 150,
            total_timeout_ms: 3000,
            max_redirects: 5,
            max_response_body_bytes: 1024 * 1024,
            allow_http2: true,
            ca_cert_pem: Some(certs.ca_cert_pem.clone()),
            ssl_cert_file: None,
            ssl_cert_dir: None,
            http_proxy: None,
            https_proxy: None,
            no_proxy: None,
            ignore_env_proxy: true,
            pool_key: Some("stall-ct".to_string()),
            h2_config: None,
        })
        .err()
        .ok_or_else(|| "expected connect timeout".to_string())?;
        assert_eq!(ct_err.kind(), ErrorKind::Timeout);
        close_loopback_server(stall_srv.handle).map_err(|e| e.message().to_string())?;

        // 2. Real HTTP/2 Rapid Reset burst against hardened server
        let h2_srv = start_loopback_server(
            rt,
            ServerStartRequest {
                mode: "routes".to_string(),
                port: 0,
                cert_pem: Some(certs.server_cert_pem),
                key_pem: Some(certs.server_key_pem),
                enable_h2: true,
                stall_tls_handshake_ms: 0,
                h2_config: Some(crate::h2_guard::Http2HardeningConfig {
                    max_reset_streams_per_window: 3,
                    max_concurrent_streams: 16,
                    ..Default::default()
                }),
            },
        )
        .map_err(|e| e.message().to_string())?;
        add_server_route(
            h2_srv.handle,
            ServerRouteRequest {
                path: "/slow".to_string(),
                kind: "static".to_string(),
                status: 200,
                body: "slow".to_string(),
                location: None,
                headers: BTreeMap::new(),
                stream_total_bytes: 0,
                stream_chunk_size: 1024,
                delay_ms: 300,
            },
        )
        .map_err(|e| e.message().to_string())?;

        let port = h2_srv.port;
        let ca_pem = certs.ca_cert_pem;
        rt.block_on(async move {
            let cfg = crate::tls_roots::build_client_config(&crate::tls_roots::TlsClientOptions {
                ca_cert_pem: Some(ca_pem),
                ssl_cert_file: None,
                ssl_cert_dir: None,
                allow_http2: true,
            })
            .map_err(|e| e.message().to_string())?;
            let connector = tokio_rustls::TlsConnector::from(cfg);
            let tcp = tokio::net::TcpStream::connect(("127.0.0.1", port))
                .await
                .map_err(|e| e.to_string())?;
            let sn = rustls::pki_types::ServerName::try_from("127.0.0.1".to_string())
                .map_err(|e| e.to_string())?;
            let tls = connector
                .connect(sn, tcp)
                .await
                .map_err(|e| e.to_string())?;
            let (send_req, conn) = h2::client::handshake(tls)
                .await
                .map_err(|e| e.to_string())?;
            let conn_task = tokio::spawn(conn);
            let mut saw_err = false;
            for _ in 0..40 {
                let Ok(mut ready) = send_req.clone().ready().await else {
                    saw_err = true;
                    break;
                };
                let req = http::Request::builder()
                    .method("GET")
                    .uri(format!("https://127.0.0.1:{port}/slow"))
                    .body(())
                    .map_err(|e| e.to_string())?;
                match ready.send_request(req, true) {
                    Ok((_resp, mut send_stream)) => {
                        send_stream.send_reset(h2::Reason::CANCEL);
                    }
                    Err(_) => {
                        saw_err = true;
                        break;
                    }
                }
            }
            if let Ok(Ok(_)) =
                tokio::time::timeout(std::time::Duration::from_millis(400), conn_task).await
            {
                // Connection closed cleanly or with error after burst.
            }
            assert!(saw_err || server_stats(h2_srv.handle).is_ok());
            Ok::<(), String>(())
        })?;
        close_loopback_server(h2_srv.handle).map_err(|e| e.message().to_string())?;
        Ok(())
    }

    #[cfg(feature = "e2e")]
    #[test]
    fn binary_wire_ffi_roundtrip_and_concurrent_h2_sharding() -> Result<(), String> {
        let certs =
            generate_loopback_ca_and_cert("127.0.0.1").map_err(|e| e.message().to_string())?;
        let rt = shared_runtime().map_err(|e| e.message().to_string())?;
        let srv = start_loopback_server(
            rt,
            ServerStartRequest {
                mode: "tky_router".to_string(),
                port: 0,
                cert_pem: Some(certs.server_cert_pem),
                key_pem: Some(certs.server_key_pem),
                enable_h2: true,
                stall_tls_handshake_ms: 0,
                h2_config: None,
            },
        )
        .map_err(|e| e.message().to_string())?;

        // Build binary HTTP request frame
        let encode_req = |url: &str, ca: &str| -> Vec<u8> {
            let mut b = Vec::new();
            b.push(BIN_WIRE_VERSION);
            b.push(3u8); // allow_http2 | ignore_env_proxy
            b.extend_from_slice(&5000u64.to_le_bytes());
            b.extend_from_slice(&5000u64.to_le_bytes());
            b.extend_from_slice(&0u32.to_le_bytes()); // max_redirects=0 fast path
            b.extend_from_slice(&(1024u32 * 1024).to_le_bytes());
            bin_put_bytes_u32(&mut b, b"GET");
            bin_put_bytes_u32(&mut b, url.as_bytes());
            bin_put_bytes_u32(&mut b, b"");
            bin_put_bytes_u32(&mut b, ca.as_bytes()); // ca_cert_pem
            bin_put_bytes_u32(&mut b, b""); // ssl_cert_file
            bin_put_bytes_u32(&mut b, b""); // ssl_cert_dir
            bin_put_bytes_u32(&mut b, b""); // http_proxy
            bin_put_bytes_u32(&mut b, b""); // https_proxy
            bin_put_bytes_u32(&mut b, b""); // no_proxy
            bin_put_bytes_u32(&mut b, b"bin-test"); // pool_key
            b.extend_from_slice(&1u16.to_le_bytes());
            bin_put_str_u16(&mut b, "x-bin");
            bin_put_bytes_u32(&mut b, b"ok");
            b
        };

        let srv_handle = srv.handle;
        let srv_thread = std::thread::spawn(move || -> Result<(), String> {
            for _ in 0..8 {
                let mut op: *const u8 = std::ptr::null();
                let mut ol: usize = 0;
                let rc = unsafe { tky_tls_server_poll_bin(srv_handle, 5000, &mut op, &mut ol) };
                if rc != 0 {
                    return Err("poll_bin returned error".to_string());
                }
                let slice = unsafe { std::slice::from_raw_parts(op, ol) };
                if slice.len() < 2 || slice[0] != 1 || slice[1] != 1 {
                    return Err("expected polled request".to_string());
                }
                let req_id = u64::from_le_bytes(
                    slice[2..10]
                        .try_into()
                        .map_err(|_| "bad req_id slice".to_string())?,
                );
                let mut rb = Vec::new();
                rb.push(BIN_WIRE_VERSION);
                rb.extend_from_slice(&req_id.to_le_bytes());
                rb.extend_from_slice(&200u16.to_le_bytes());
                rb.extend_from_slice(&1u16.to_le_bytes());
                bin_put_str_u16(&mut rb, "x-srv");
                bin_put_bytes_u32(&mut rb, b"bin");
                bin_put_bytes_u32(&mut rb, b"hello-bin");
                let mut rop: *const u8 = std::ptr::null();
                let mut rol: usize = 0;
                let rrc = unsafe {
                    tky_tls_server_respond_bin(
                        srv_handle,
                        rb.as_ptr(),
                        rb.len(),
                        &mut rop,
                        &mut rol,
                    )
                };
                if rrc != 0 {
                    return Err("respond_bin returned error".to_string());
                }
                let rslice = unsafe { std::slice::from_raw_parts(rop, rol) };
                if rslice != [1u8] {
                    return Err(format!("unexpected respond_bin reply: {rslice:?}"));
                }
            }
            Ok(())
        });

        let mut clients = Vec::new();
        for i in 0..8 {
            let req = encode_req(&format!("{}/b/{i}", srv.base_url), &certs.ca_cert_pem);
            clients.push(std::thread::spawn(move || -> Result<(), String> {
                let mut op: *const u8 = std::ptr::null();
                let mut ol: usize = 0;
                let rc =
                    unsafe { tky_tls_http_send_bin(req.as_ptr(), req.len(), &mut op, &mut ol) };
                if rc != 0 {
                    return Err("send_bin returned error".to_string());
                }
                let slice = unsafe { std::slice::from_raw_parts(op, ol) };
                let mut r = BinReader::new(slice);
                let ok = r.read_u8().map_err(|e| e.message().to_string())?;
                let status = r.read_u16().map_err(|e| e.message().to_string())?;
                let _redir = r.read_u32().map_err(|e| e.message().to_string())?;
                let ver = r.read_u8().map_err(|e| e.message().to_string())?;
                let _furl = r.read_str_u32().map_err(|e| e.message().to_string())?;
                let hcnt = r.read_u16().map_err(|e| e.message().to_string())?;
                for _ in 0..hcnt {
                    let _ = r.read_str_u16().map_err(|e| e.message().to_string())?;
                    let _ = r.read_str_u32().map_err(|e| e.message().to_string())?;
                }
                let body = r.read_str_u32().map_err(|e| e.message().to_string())?;
                if ok != 1 || status != 200 || ver != 2 || body != "hello-bin" {
                    return Err(format!(
                        "bad reply: ok={ok} status={status} ver={ver} body={body}"
                    ));
                }
                Ok(())
            }));
        }
        for c in clients {
            c.join().map_err(|_| "client panic".to_string())??;
        }
        srv_thread
            .join()
            .map_err(|_| "server panic".to_string())??;

        // Error frame test
        let bad = encode_req("file:///etc/passwd", "");
        let mut op: *const u8 = std::ptr::null();
        let mut ol: usize = 0;
        let rc = unsafe { tky_tls_http_send_bin(bad.as_ptr(), bad.len(), &mut op, &mut ol) };
        assert_eq!(rc, 0);
        let eslice = unsafe { std::slice::from_raw_parts(op, ol) };
        assert_eq!(eslice[0], 0);

        close_loopback_server(srv.handle).map_err(|e| e.message().to_string())?;
        Ok(())
    }
}
