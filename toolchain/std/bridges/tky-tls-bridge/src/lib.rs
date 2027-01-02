pub mod client;
pub mod download;
pub mod h2_guard;
pub mod security;
pub mod server;
pub mod stream;
pub mod tls_roots;

use std::cell::RefCell;
use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};

use serde::Serialize;

use crate::client::{
    HttpSendRequest, RedirectPolicy, cancel_free, cancel_new, cancel_trigger, clear_client_pool,
    execute_http_send_raw,
};
use crate::download::{DownloadRequest, execute_download_raw};
use crate::security::{BridgeError, ErrorKind};
use crate::server::{
    RawServerRespond, ServerStartRequest, close_loopback_server, poll_server_request_raw,
    respond_server_request_raw, server_stats, start_loopback_server,
};
use crate::stream::{
    StreamOpenRequest, abort_http_stream, close_http_stream, open_http_stream_raw,
    read_http_stream_chunk_raw,
};

const STATUS_OK: i32 = 0;
const STATUS_ERR: i32 = -1;
const MAX_INPUT_BYTES: usize = 32 * 1024 * 1024;
const BIN_WIRE_VERSION: u8 = 1;

thread_local! {
    static LAST_JSON: RefCell<CString> = RefCell::new(CString::default());
    static LAST_BIN: RefCell<Vec<u8>> = RefCell::new(Vec::with_capacity(4096));
}

fn inv(msg: impl Into<String>) -> BridgeError {
    BridgeError::new(ErrorKind::InvalidInput, msg)
}

struct BinReader<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> BinReader<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    fn read_fixed<const N: usize>(&mut self) -> Result<[u8; N], BridgeError> {
        let mut arr = [0; N];
        arr.copy_from_slice(self.read_bytes(N)?);
        Ok(arr)
    }

    fn read_u8(&mut self) -> Result<u8, BridgeError> {
        Ok(u8::from_le_bytes(self.read_fixed()?))
    }

    fn read_u16(&mut self) -> Result<u16, BridgeError> {
        Ok(u16::from_le_bytes(self.read_fixed()?))
    }

    fn read_u32(&mut self) -> Result<u32, BridgeError> {
        Ok(u32::from_le_bytes(self.read_fixed()?))
    }

    fn read_u64(&mut self) -> Result<u64, BridgeError> {
        Ok(u64::from_le_bytes(self.read_fixed()?))
    }

    fn read_bytes(&mut self, len: usize) -> Result<&'a [u8], BridgeError> {
        let end = self
            .pos
            .checked_add(len)
            .ok_or_else(|| inv("binary frame overflow (bytes)"))?;
        let slice = self
            .bytes
            .get(self.pos..end)
            .ok_or_else(|| inv("truncated binary frame (bytes)"))?;
        self.pos = end;
        Ok(slice)
    }

    fn read_string(&mut self, len: usize) -> Result<String, BridgeError> {
        std::str::from_utf8(self.read_bytes(len)?)
            .map(str::to_owned)
            .map_err(|e| inv(format!("invalid UTF-8: {e}")))
    }

    fn read_str_u32(&mut self) -> Result<String, BridgeError> {
        let len = self.read_u32()? as usize;
        self.read_string(len)
    }

    fn read_opt_str_u32(&mut self) -> Result<Option<String>, BridgeError> {
        let val = self.read_str_u32()?;
        Ok((!val.is_empty()).then_some(val))
    }

    fn read_headers<T: FromIterator<(String, String)>>(&mut self) -> Result<T, BridgeError> {
        let count = self.read_u16()?;
        (0..count)
            .map(|_| {
                let len = self.read_u16()? as usize;
                Ok((self.read_string(len)?, self.read_str_u32()?))
            })
            .collect()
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
    out.push(0);
    out.extend_from_slice(&err.status().to_le_bytes());
    bin_put_str_u16(out, err.kind().as_code());
    bin_put_bytes_u32(out, err.message().as_bytes());
}

pub(crate) fn collect_headers<'a>(
    iter: impl Iterator<Item = (&'a str, &'a [u8])>,
    skip_peer_ip: bool,
) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::new();
    for (k, v) in iter {
        if skip_peer_ip && k.eq_ignore_ascii_case("x-peer-ip") {
            continue;
        }
        let val = String::from_utf8_lossy(v).into_owned();
        if let Some((_, existing)) = out.iter_mut().find(|(ek, _)| ek == k) {
            existing.push_str(", ");
            existing.push_str(&val);
        } else {
            out.push((k.to_owned(), val));
        }
    }
    out
}

#[cfg(test)]
pub(crate) fn headers_to_vec(headers: &http::HeaderMap) -> Vec<(String, String)> {
    collect_headers(
        headers.iter().map(|(k, v)| (k.as_str(), v.as_bytes())),
        false,
    )
}

fn bin_write_headers(out: &mut Vec<u8>, headers: &[(String, String)]) {
    let count = headers.len().min(u16::MAX as usize);
    out.extend_from_slice(&(count as u16).to_le_bytes());
    for (k, v) in &headers[..count] {
        bin_put_str_u16(out, k);
        bin_put_bytes_u32(out, v.as_bytes());
    }
}

fn read_frame(bytes: &[u8]) -> Result<BinReader<'_>, BridgeError> {
    let mut r = BinReader::new(bytes);
    let ver = r.read_u8()?;
    if ver != BIN_WIRE_VERSION {
        return Err(inv(format!("unsupported binary wire version {ver}")));
    }
    Ok(r)
}

fn decode_http_send_bin(bytes: &[u8]) -> Result<HttpSendRequest, BridgeError> {
    let mut r = read_frame(bytes)?;
    let flags = r.read_u8()?;
    let allow_http2 = (flags & 1) != 0;
    let ignore_env_proxy = (flags & 2) != 0;
    let crl_only_end_entity = (flags & 4) != 0;
    let has_crls = (flags & 8) != 0;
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
    let headers = r.read_headers()?;
    let crl_pems = if has_crls {
        let count = r.read_u16()?;
        let mut out = Vec::with_capacity(usize::from(count).min(64));
        for _ in 0..count {
            out.push(r.read_str_u32()?);
        }
        out
    } else {
        Vec::new()
    };
    Ok(HttpSendRequest {
        allow_http2,
        ignore_env_proxy,
        connect_timeout_ms,
        total_timeout_ms,
        max_redirects,
        max_response_body_bytes,
        method,
        url,
        body,
        ca_cert_pem,
        ssl_cert_file,
        ssl_cert_dir,
        http_proxy,
        https_proxy,
        no_proxy,
        pool_key,
        headers,
        h2_config: None,
        crl_pems,
        crl_only_end_entity,
    })
}

fn decode_server_respond_bin(bytes: &[u8]) -> Result<RawServerRespond, BridgeError> {
    let mut r = read_frame(bytes)?;
    let request_id = r.read_u64()?;
    let status = r.read_u16()?;
    let headers = r.read_headers()?;
    let blen = r.read_u32()? as usize;
    let body = r.read_bytes(blen)?.to_vec();
    Ok(RawServerRespond {
        request_id,
        status,
        headers,
        body,
    })
}

fn read_opt_crl_pems(r: &mut BinReader<'_>, has_crls: bool) -> Result<Vec<String>, BridgeError> {
    if !has_crls {
        return Ok(Vec::new());
    }
    let count = r.read_u16()?;
    let mut out = Vec::with_capacity(usize::from(count).min(64));
    for _ in 0..count {
        out.push(r.read_str_u32()?);
    }
    Ok(out)
}

fn decode_cancel_handle(raw: u64) -> Result<i64, BridgeError> {
    i64::try_from(raw).map_err(|_| inv("cancel handle overflows signed 64-bit integer"))
}

fn decode_stream_open_bin(bytes: &[u8]) -> Result<StreamOpenRequest, BridgeError> {
    let mut r = read_frame(bytes)?;
    let flags = r.read_u8()?;
    let allow_http2 = (flags & 1) != 0;
    let ignore_env_proxy = (flags & 2) != 0;
    let crl_only_end_entity = (flags & 4) != 0;
    let has_crls = (flags & 8) != 0;
    let https_only = (flags & 16) != 0;
    let redirect_policy = RedirectPolicy::from_wire_u8(r.read_u8()?)?;
    let connect_timeout_ms = r.read_u64()?;
    let idle_timeout_ms = r.read_u64()?;
    let max_redirects = r.read_u32()?;
    let cancel_handle = decode_cancel_handle(r.read_u64()?)?;
    let method = r.read_str_u32()?;
    let url = r.read_str_u32()?;
    let body_len = r.read_u32()? as usize;
    let body = r.read_bytes(body_len)?.to_vec();
    let ca_cert_pem = r.read_opt_str_u32()?;
    let ssl_cert_file = r.read_opt_str_u32()?;
    let ssl_cert_dir = r.read_opt_str_u32()?;
    let http_proxy = r.read_opt_str_u32()?;
    let https_proxy = r.read_opt_str_u32()?;
    let no_proxy = r.read_opt_str_u32()?;
    let pool_key = r.read_opt_str_u32()?;
    let headers = r.read_headers()?;
    let crl_pems = read_opt_crl_pems(&mut r, has_crls)?;
    Ok(StreamOpenRequest {
        method,
        url,
        headers,
        body,
        connect_timeout_ms,
        idle_timeout_ms,
        redirect_policy,
        max_redirects,
        https_only,
        cancel_handle,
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
        crl_pems,
        crl_only_end_entity,
    })
}

fn decode_download_bin(bytes: &[u8]) -> Result<DownloadRequest, BridgeError> {
    let mut r = read_frame(bytes)?;
    let flags = r.read_u8()?;
    let allow_http2 = (flags & 1) != 0;
    let ignore_env_proxy = (flags & 2) != 0;
    let crl_only_end_entity = (flags & 4) != 0;
    let has_crls = (flags & 8) != 0;
    let https_only = (flags & 16) != 0;
    let resume = (flags & 32) != 0;
    let accept_encoding_identity = (flags & 64) != 0;
    let redirect_policy = RedirectPolicy::from_wire_u8(r.read_u8()?)?;
    let connect_timeout_ms = r.read_u64()?;
    let idle_timeout_ms = r.read_u64()?;
    let max_redirects = r.read_u32()?;
    let max_bytes = r.read_u64()?;
    let cancel_handle = decode_cancel_handle(r.read_u64()?)?;
    let url = r.read_str_u32()?;
    let dest_path = r.read_str_u32()?;
    let ca_cert_pem = r.read_opt_str_u32()?;
    let ssl_cert_file = r.read_opt_str_u32()?;
    let ssl_cert_dir = r.read_opt_str_u32()?;
    let http_proxy = r.read_opt_str_u32()?;
    let https_proxy = r.read_opt_str_u32()?;
    let no_proxy = r.read_opt_str_u32()?;
    let pool_key = r.read_opt_str_u32()?;
    let headers = r.read_headers()?;
    let crl_pems = read_opt_crl_pems(&mut r, has_crls)?;
    Ok(DownloadRequest {
        url,
        dest_path,
        headers,
        connect_timeout_ms,
        idle_timeout_ms,
        redirect_policy,
        max_redirects,
        max_bytes,
        https_only,
        resume,
        accept_encoding_identity,
        cancel_handle,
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
        crl_pems,
        crl_only_end_entity,
    })
}

unsafe fn decode_bin<T>(
    ptr: *const u8,
    len: usize,
    limit_message: &'static str,
    decode: impl FnOnce(&[u8]) -> Result<T, BridgeError>,
) -> Result<T, BridgeError> {
    if len > MAX_INPUT_BYTES {
        return Err(inv(limit_message));
    }
    if ptr.is_null() {
        return Err(inv("in_ptr is null"));
    }
    decode(unsafe { std::slice::from_raw_parts(ptr, len) })
}

unsafe fn binary_call<T>(
    out_ptr: *mut *const u8,
    out_len: *mut usize,
    run: impl FnOnce() -> Result<T, BridgeError>,
    encode: impl FnOnce(&mut Vec<u8>, T),
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return STATUS_ERR;
    }
    unsafe {
        out_ptr.write(std::ptr::null());
        out_len.write(0);
    }
    let outcome = catch_unwind(AssertUnwindSafe(|| {
        let result = run();
        LAST_BIN.with_borrow_mut(|buf| {
            buf.clear();
            match result {
                Ok(val) => {
                    buf.push(1);
                    encode(buf, val);
                }
                Err(err) => bin_write_err(buf, &err),
            }
            unsafe {
                out_ptr.write(buf.as_ptr());
                out_len.write(buf.len());
            }
        });
    }));
    match outcome {
        Ok(()) => STATUS_OK,
        Err(_) => {
            let _ = catch_unwind(AssertUnwindSafe(|| {
                LAST_BIN.with(|cell| {
                    if let Ok(mut buf) = cell.try_borrow_mut() {
                        buf.clear();
                        bin_write_err(
                            &mut buf,
                            &BridgeError::new(
                                ErrorKind::ServerError,
                                "internal panic caught in tky-tls-bridge",
                            ),
                        );
                        unsafe {
                            out_ptr.write(buf.as_ptr());
                            out_len.write(buf.len());
                        }
                    }
                });
            }));
            STATUS_ERR
        }
    }
}

/// # Safety
/// `in_ptr` must be readable for `in_len` bytes when `in_len > 0`. `out_ptr` and `out_len` must be
/// valid writable pointers. Returned slice stays valid until the next `*_bin` call on this thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_http_send_bin(
    in_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    unsafe {
        binary_call(
            out_ptr,
            out_len,
            || {
                decode_bin(
                    in_ptr,
                    in_len,
                    "binary request exceeds maximum length",
                    decode_http_send_bin,
                )
                .and_then(execute_http_send_raw)
            },
            |buf, resp| {
                buf.extend_from_slice(&resp.status.to_le_bytes());
                buf.extend_from_slice(&resp.redirect_count.to_le_bytes());
                buf.push(resp.http_version_code);
                bin_put_bytes_u32(buf, resp.final_url.as_bytes());
                bin_write_headers(buf, &resp.headers);
                bin_put_bytes_u32(buf, &resp.body);
            },
        )
    }
}

/// # Safety
/// `out_ptr` and `out_len` must be valid writable pointers. Returned slice stays valid until the
/// next `*_bin` call on this thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_poll_bin(
    handle: i64,
    worker_id: i64,
    timeout_ms: i64,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    unsafe {
        binary_call(
            out_ptr,
            out_len,
            || poll_server_request_raw(handle, worker_id, timeout_ms),
            |buf, polled| {
                buf.push(u8::from(polled.has_request));
                if polled.has_request {
                    buf.extend_from_slice(&polled.request_id.to_le_bytes());
                    buf.push(polled.http_version_code);
                    bin_put_str_u16(buf, &polled.method);
                    bin_put_bytes_u32(buf, polled.raw_path.as_bytes());
                    bin_write_headers(buf, &polled.headers);
                    bin_put_bytes_u32(buf, &polled.body);
                }
            },
        )
    }
}

/// # Safety
/// `in_ptr` must be readable for `in_len` bytes when `in_len > 0`. `out_ptr` and `out_len` must be
/// valid writable pointers. Returned slice stays valid until the next `*_bin` call on this thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_respond_bin(
    handle: i64,
    in_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    unsafe {
        binary_call(
            out_ptr,
            out_len,
            || {
                decode_bin(
                    in_ptr,
                    in_len,
                    "binary respond exceeds maximum length",
                    decode_server_respond_bin,
                )
                .and_then(|req| respond_server_request_raw(handle, req))
            },
            |_, ()| {},
        )
    }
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

fn finish_tls<T: Serialize>(result: Result<T, BridgeError>) -> *const c_char {
    let json = match result {
        Ok(val) => serde_json::to_string(&val),
        Err(err) => serde_json::to_string(&ErrEnvelope {
            ok: false,
            error_kind: err.kind().as_code(),
            status: err.status(),
            message: err.message(),
        }),
    }
    .unwrap_or_else(|_| {
        r#"{"ok":false,"error_kind":"server_error","status":0,"message":"JSON serialization failed"}"#
            .to_owned()
    });
    let safe = if json.as_bytes().contains(&0) {
        json.replace('\0', "\\u0000")
    } else {
        json
    };
    let cstr = CString::new(safe).unwrap_or_default();
    LAST_JSON.with(|slot| {
        let mut buf = slot.borrow_mut();
        *buf = cstr;
        buf.as_ptr()
    })
}

fn tls_json_call<T: Serialize>(run: impl FnOnce() -> Result<T, BridgeError>) -> *const c_char {
    catch_unwind(AssertUnwindSafe(|| finish_tls(run()))).unwrap_or_else(|_| {
        catch_unwind(AssertUnwindSafe(|| {
            finish_tls::<OkResponse>(Err(BridgeError::new(
                ErrorKind::ServerError,
                "internal panic caught in tky-tls-bridge",
            )))
        }))
        .unwrap_or(
            c"{\"ok\":false,\"error_kind\":\"server_error\",\"status\":0,\"message\":\"internal panic caught in tky-tls-bridge\"}"
                .as_ptr(),
        )
    })
}

fn ffi_guard_i64(f: impl FnOnce() -> i64) -> i64 {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(0)
}

unsafe fn cstr_to_str<'a>(ptr: *const c_char, name: &str) -> Result<&'a str, BridgeError> {
    if ptr.is_null() {
        return Err(inv(format!("{name} pointer is null")));
    }
    let bytes = unsafe { CStr::from_ptr(ptr) }.to_bytes();
    if bytes.len() > MAX_INPUT_BYTES {
        return Err(inv(format!(
            "{name} exceeds maximum length ({MAX_INPUT_BYTES})"
        )));
    }
    std::str::from_utf8(bytes).map_err(|e| inv(format!("{name} is not valid UTF-8: {e}")))
}

/// # Safety
/// `cfg_json` must be null or a valid C string. Copy output before the next call on this thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_start(cfg_json: *const c_char) -> *const c_char {
    tls_json_call(|| {
        unsafe { cstr_to_str(cfg_json, "cfg_json") }.and_then(|raw| {
            let req: ServerStartRequest = serde_json::from_str(raw)
                .map_err(|e| inv(format!("invalid server_start JSON: {e}")))?;
            start_loopback_server(req)
        })
    })
}

/// # Safety
/// Returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_stats(handle: i64) -> *const c_char {
    tls_json_call(|| server_stats(handle))
}

/// # Safety
/// Returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_server_close(handle: i64) -> *const c_char {
    tls_json_call(|| close_loopback_server(handle).map(|()| OkResponse { ok: true }))
}

/// # Safety
/// Returned pointer stays valid until the next TLS-envelope call on the same thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_client_pool_clear() -> *const c_char {
    tls_json_call(|| clear_client_pool().map(|()| OkResponse { ok: true }))
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_tls_cancel_new() -> i64 {
    ffi_guard_i64(cancel_new)
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_tls_cancel_trigger(cancel_handle: i64) -> i64 {
    ffi_guard_i64(|| cancel_trigger(cancel_handle))
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_tls_cancel_free(cancel_handle: i64) -> i64 {
    ffi_guard_i64(|| cancel_free(cancel_handle))
}

/// # Safety
/// `in_ptr` must be readable for `in_len` bytes when `in_len > 0`. `out_ptr` and `out_len` must be
/// valid writable pointers. Returned slice stays valid until the next `*_bin` call on this thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_stream_open_bin(
    in_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    unsafe {
        binary_call(
            out_ptr,
            out_len,
            || {
                decode_bin(
                    in_ptr,
                    in_len,
                    "binary stream_open request exceeds maximum length",
                    decode_stream_open_bin,
                )
                .and_then(open_http_stream_raw)
            },
            |buf, resp| {
                buf.extend_from_slice(&(resp.handle as u64).to_le_bytes());
                buf.extend_from_slice(&resp.status.to_le_bytes());
                buf.extend_from_slice(&resp.redirect_count.to_le_bytes());
                buf.push(resp.http_version_code);
                bin_put_bytes_u32(buf, resp.final_url.as_bytes());
                bin_write_headers(buf, &resp.headers);
            },
        )
    }
}

/// # Safety
/// `out_ptr` and `out_len` must be valid writable pointers. Returned slice stays valid until the
/// next `*_bin` call on this thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_stream_read_chunk_bin(
    handle: i64,
    max_bytes: i64,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    unsafe {
        binary_call(
            out_ptr,
            out_len,
            || read_http_stream_chunk_raw(handle, max_bytes),
            |buf, chunk| {
                buf.push(u8::from(chunk.eof));
                bin_put_bytes_u32(buf, &chunk.data);
            },
        )
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_tls_stream_close(handle: i64) -> i64 {
    ffi_guard_i64(|| close_http_stream(handle))
}

#[unsafe(no_mangle)]
pub extern "C" fn tky_tls_stream_abort(handle: i64) -> i64 {
    ffi_guard_i64(|| abort_http_stream(handle))
}

/// # Safety
/// `in_ptr` must be readable for `in_len` bytes when `in_len > 0`. `out_ptr` and `out_len` must be
/// valid writable pointers. Returned slice stays valid until the next `*_bin` call on this thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_tls_download_bin(
    in_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    unsafe {
        binary_call(
            out_ptr,
            out_len,
            || {
                decode_bin(
                    in_ptr,
                    in_len,
                    "binary download request exceeds maximum length",
                    decode_download_bin,
                )
                .and_then(execute_download_raw)
            },
            |buf, resp| {
                buf.push(resp.outcome as u8);
                buf.extend_from_slice(&resp.status.to_le_bytes());
                buf.extend_from_slice(&resp.redirect_count.to_le_bytes());
                buf.push(resp.http_version_code);
                buf.extend_from_slice(&resp.resumed_from_bytes.to_le_bytes());
                buf.extend_from_slice(&resp.bytes_written.to_le_bytes());
                buf.extend_from_slice(&resp.total_file_bytes.to_le_bytes());
                match resp.content_range_total {
                    Some(total) => {
                        buf.push(1);
                        buf.extend_from_slice(&total.to_le_bytes());
                    }
                    None => {
                        buf.push(0);
                        buf.extend_from_slice(&0u64.to_le_bytes());
                    }
                }
                bin_put_bytes_u32(buf, resp.final_url.as_bytes());
                bin_write_headers(buf, &resp.headers);
            },
        )
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod panic_guard_tests {
    use super::*;

    #[test]
    fn binary_json_and_i64_wrappers_catch_panics() {
        let mut out_ptr = std::ptr::null();
        let mut out_len = 0usize;
        let rc = unsafe {
            binary_call::<()>(
                &mut out_ptr,
                &mut out_len,
                || panic!("simulated tls bin panic"),
                |_, ()| {},
            )
        };
        assert_eq!(rc, STATUS_ERR);
        assert!(!out_ptr.is_null());
        let frame = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
        assert_eq!(frame[0], 0);
        assert!(
            std::str::from_utf8(&frame[1..])
                .unwrap_or_default()
                .contains("internal panic caught in tky-tls-bridge")
        );

        let json_ptr = tls_json_call::<OkResponse>(|| panic!("simulated tls json panic"));
        assert!(!json_ptr.is_null());
        let json = unsafe { CStr::from_ptr(json_ptr) }
            .to_str()
            .expect("valid json");
        let parsed: serde_json::Value = serde_json::from_str(json).expect("json envelope");
        assert_eq!(parsed["ok"], false);
        assert_eq!(parsed["error_kind"], "server_error");
        assert!(
            parsed["message"]
                .as_str()
                .unwrap_or_default()
                .contains("internal panic caught in tky-tls-bridge")
        );

        assert_eq!(ffi_guard_i64(|| panic!("simulated tls i64 panic")), 0);
    }
}
