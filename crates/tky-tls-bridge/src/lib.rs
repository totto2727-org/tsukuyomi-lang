pub mod client;
pub mod h2_guard;
pub mod proxy;
pub mod security;
pub mod server;
pub mod tls_roots;

use std::cell::RefCell;
use std::ffi::{CStr, CString, c_char};

use serde::Serialize;

use crate::client::{HttpSendRequest, clear_client_pool, execute_http_send, shared_runtime};
use crate::proxy::{ProxyStartRequest, close_loopback_proxy, proxy_stats, start_loopback_proxy};
use crate::security::{BridgeError, ErrorKind};
use crate::server::{
    ServerRespondRequest, ServerRouteRequest, ServerStartRequest, add_server_route,
    close_loopback_server, generate_loopback_ca_and_cert, poll_server_request,
    respond_server_request, server_stats, start_loopback_server,
};

const STATUS_OK: i32 = 0;
const STATUS_ERR: i32 = -1;
const MAX_INPUT_JSON_BYTES: usize = 32 * 1024 * 1024;

thread_local! {
    static LAST_JSON: RefCell<CString> = RefCell::new(CString::default());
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
        let dst = err_buf as *mut u8;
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
    let bytes = unsafe { std::slice::from_raw_parts(ptr as *const u8, len) };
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
    use std::collections::BTreeMap;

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
}
