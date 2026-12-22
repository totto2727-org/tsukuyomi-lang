use std::collections::{BTreeMap, HashMap, VecDeque};
use std::convert::Infallible;
use std::io;
use std::net::{IpAddr, SocketAddr};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, RwLock};
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::Bytes;
use http::{HeaderMap, HeaderName, HeaderValue, Request, Response, StatusCode, Version};
use http_body_util::combinators::BoxBody;
use http_body_util::{BodyExt, Full};
use hyper::body::{Frame, Incoming};
use hyper::server::conn::{http1, http2};
use hyper::service::service_fn;
use hyper_util::rt::{TokioExecutor, TokioIo, TokioTimer};
use rcgen::{
    BasicConstraints, CertificateParams, DnType, ExtendedKeyUsagePurpose, IsCa, KeyPair,
    KeyUsagePurpose, SanType,
};
use serde::{Deserialize, Serialize};
use tokio::net::TcpListener;
use tokio::sync::{Notify, mpsc, oneshot};
use tokio_rustls::TlsAcceptor;

use crate::h2_guard::Http2HardeningConfig;
use crate::security::{BridgeError, ErrorKind};
use crate::tls_roots::build_server_config;

#[derive(Debug, Clone, Serialize)]
pub struct GeneratedTestCaCert {
    pub ok: bool,
    pub ca_cert_pem: String,
    pub server_cert_pem: String,
    pub server_key_pem: String,
}

pub fn generate_loopback_ca_and_cert(san_host: &str) -> Result<GeneratedTestCaCert, BridgeError> {
    let mut ca_params = CertificateParams::new(Vec::new())
        .map_err(|e| BridgeError::new(ErrorKind::TlsError, format!("CA params error: {e}")))?;
    ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    ca_params
        .distinguished_name
        .push(DnType::CommonName, "Tsukuyomi Loopback Test CA");
    ca_params.key_usages.push(KeyUsagePurpose::KeyCertSign);
    ca_params.key_usages.push(KeyUsagePurpose::CrlSign);
    ca_params.key_usages.push(KeyUsagePurpose::DigitalSignature);

    let ca_key = KeyPair::generate().map_err(|e| {
        BridgeError::new(ErrorKind::TlsError, format!("CA key generation error: {e}"))
    })?;
    let ca_cert = ca_params
        .self_signed(&ca_key)
        .map_err(|e| BridgeError::new(ErrorKind::TlsError, format!("CA self-sign error: {e}")))?;

    let mut leaf_params = CertificateParams::new(Vec::new())
        .map_err(|e| BridgeError::new(ErrorKind::TlsError, format!("leaf params error: {e}")))?;
    leaf_params
        .distinguished_name
        .push(DnType::CommonName, "127.0.0.1");
    leaf_params.use_authority_key_identifier_extension = true;
    leaf_params
        .key_usages
        .push(KeyUsagePurpose::DigitalSignature);
    leaf_params
        .extended_key_usages
        .push(ExtendedKeyUsagePurpose::ServerAuth);

    let localhost = "localhost"
        .try_into()
        .map_err(|e| BridgeError::new(ErrorKind::TlsError, format!("SAN error: {e}")))?;
    leaf_params
        .subject_alt_names
        .push(SanType::DnsName(localhost));
    leaf_params
        .subject_alt_names
        .push(SanType::IpAddress(IpAddr::from([127, 0, 0, 1])));

    let trimmed = san_host.trim();
    if !trimmed.is_empty() && trimmed != "localhost" && trimmed != "127.0.0.1" {
        if let Ok(ip) = trimmed.parse::<IpAddr>() {
            leaf_params.subject_alt_names.push(SanType::IpAddress(ip));
        } else {
            let dns = trimmed
                .try_into()
                .map_err(|e| BridgeError::new(ErrorKind::TlsError, format!("SAN error: {e}")))?;
            leaf_params.subject_alt_names.push(SanType::DnsName(dns));
        }
    }

    let leaf_key = KeyPair::generate().map_err(|e| {
        BridgeError::new(
            ErrorKind::TlsError,
            format!("leaf key generation error: {e}"),
        )
    })?;
    let leaf_cert = leaf_params
        .signed_by(&leaf_key, &ca_cert, &ca_key)
        .map_err(|e| BridgeError::new(ErrorKind::TlsError, format!("leaf sign error: {e}")))?;

    Ok(GeneratedTestCaCert {
        ok: true,
        ca_cert_pem: ca_cert.pem(),
        server_cert_pem: leaf_cert.pem(),
        server_key_pem: leaf_key.serialize_pem(),
    })
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ServerStartRequest {
    #[serde(default)]
    pub mode: String,
    #[serde(default)]
    pub port: u16,
    #[serde(default)]
    pub cert_pem: Option<String>,
    #[serde(default)]
    pub key_pem: Option<String>,
    #[serde(default = "default_true")]
    pub enable_h2: bool,
    #[serde(default)]
    pub stall_tls_handshake_ms: u64,
    #[serde(default)]
    pub h2_config: Option<Http2HardeningConfig>,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize)]
pub struct ServerStartResponse {
    pub ok: bool,
    pub handle: i64,
    pub port: u16,
    pub scheme: String,
    pub base_url: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ServerRouteRequest {
    pub path: String,
    pub kind: String,
    #[serde(default = "default_status_200")]
    pub status: u16,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub location: Option<String>,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    #[serde(default)]
    pub stream_total_bytes: usize,
    #[serde(default = "default_chunk_size")]
    pub stream_chunk_size: usize,
    #[serde(default)]
    pub delay_ms: u64,
}

fn default_status_200() -> u16 {
    200
}

fn default_chunk_size() -> usize {
    1024
}

#[derive(Debug, Clone, Serialize)]
pub struct ServerPollResponse {
    pub ok: bool,
    pub has_request: bool,
    pub request_id: u64,
    pub method: String,
    pub raw_path: String,
    pub http_version: String,
    pub headers: BTreeMap<String, String>,
    pub body: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ServerRespondRequest {
    pub request_id: u64,
    pub status: u16,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    #[serde(default)]
    pub body: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ServerStatsResponse {
    pub ok: bool,
    pub accepted_connections: u64,
    pub total_requests: u64,
    pub h1_requests: u64,
    pub h2_requests: u64,
    pub rejected_rapid_resets: u64,
    pub rejected_header_floods: u64,
}

struct RouteSpec {
    kind: RouteKind,
    status: u16,
    body: String,
    location: Option<String>,
    headers: BTreeMap<String, String>,
    stream_total_bytes: usize,
    stream_chunk_size: usize,
    delay_ms: u64,
}

enum RouteKind {
    Static,
    Echo,
    Redirect,
    StreamBytes,
}

const IN_FLIGHT_SHARDS: usize = 16;
const H2_SERVER_INITIAL_STREAM_WINDOW_BYTES: u32 = 2 * 1024 * 1024;
const H2_SERVER_INITIAL_CONN_WINDOW_BYTES: u32 = 4 * 1024 * 1024;

#[cfg(unix)]
fn ignore_sigpipe_once() {
    static INIT: OnceLock<()> = OnceLock::new();
    let _ = INIT.get_or_init(|| {
        unsafe extern "C" {
            fn signal(sig: i32, handler: usize) -> usize;
        }
        unsafe {
            let _ = signal(13, 1);
        }
    });
}

#[derive(Debug, Clone)]
pub struct RawServerRespond {
    pub request_id: u64,
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct RawPolledRequest {
    pub has_request: bool,
    pub request_id: u64,
    pub http_version_code: u8,
    pub method: String,
    pub raw_path: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

struct PolledRequest {
    request_id: u64,
    http_version_code: u8,
    method: String,
    raw_path: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

type InFlightShard = Mutex<HashMap<u64, oneshot::Sender<RawServerRespond>>>;

struct SharedServerState {
    mode_tky_router: bool,
    h2_cfg: Http2HardeningConfig,
    routes: Mutex<HashMap<String, RouteSpec>>,
    next_req_id: AtomicU64,
    closed: AtomicBool,
    incoming_mu: Mutex<VecDeque<PolledRequest>>,
    incoming_cv: Condvar,
    in_flight: [InFlightShard; IN_FLIGHT_SHARDS],
    accepted_connections: AtomicU64,
    total_requests: AtomicU64,
    h1_requests: AtomicU64,
    h2_requests: AtomicU64,
    rejected_rapid_resets: AtomicU64,
    rejected_header_floods: AtomicU64,
    shutdown: Notify,
}

fn new_in_flight_shards() -> [InFlightShard; IN_FLIGHT_SHARDS] {
    std::array::from_fn(|_| Mutex::new(HashMap::new()))
}

struct ServerInstance {
    state: Arc<SharedServerState>,
}

struct ServerRegistry {
    next_id: i64,
    servers: HashMap<i64, ServerInstance>,
}

impl ServerRegistry {
    fn new() -> Self {
        Self {
            next_id: 1,
            servers: HashMap::new(),
        }
    }
}

static SERVER_REGISTRY: OnceLock<RwLock<ServerRegistry>> = OnceLock::new();

fn server_registry() -> &'static RwLock<ServerRegistry> {
    SERVER_REGISTRY.get_or_init(|| RwLock::new(ServerRegistry::new()))
}

fn get_server_state(handle: i64) -> Result<Arc<SharedServerState>, BridgeError> {
    let reg = server_registry()
        .read()
        .map_err(|_| BridgeError::new(ErrorKind::ServerError, "server registry lock poisoned"))?;
    reg.servers
        .get(&handle)
        .map(|inst| Arc::clone(&inst.state))
        .ok_or_else(|| BridgeError::new(ErrorKind::InvalidInput, "unknown server handle"))
}

fn empty_body(bytes: Bytes) -> BoxBody<Bytes, io::Error> {
    Full::new(bytes)
        .map_err(|never: Infallible| match never {})
        .boxed()
}

fn build_header_map(src: &BTreeMap<String, String>) -> HeaderMap {
    let mut out = HeaderMap::new();
    for (k, v) in src {
        if let (Ok(name), Ok(val)) = (
            HeaderName::from_bytes(k.as_bytes()),
            HeaderValue::from_str(v),
        ) {
            out.insert(name, val);
        }
    }
    out
}

fn build_header_map_vec(src: &[(String, String)]) -> HeaderMap {
    let mut out = HeaderMap::with_capacity(src.len());
    for (k, v) in src {
        if let (Ok(name), Ok(val)) = (
            HeaderName::from_bytes(k.as_bytes()),
            HeaderValue::from_str(v),
        ) {
            out.insert(name, val);
        }
    }
    out
}

fn headers_to_vec(headers: &HeaderMap) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::with_capacity(headers.len());
    for (k, v) in headers {
        let key = k.as_str().to_ascii_lowercase();
        let val = String::from_utf8_lossy(v.as_bytes()).into_owned();
        if let Some((_, existing)) = out.iter_mut().find(|(ek, _)| ek == &key) {
            existing.push_str(", ");
            existing.push_str(&val);
        } else {
            out.push((key, val));
        }
    }
    out
}

fn headers_vec_to_btree(src: Vec<(String, String)>) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for (k, v) in src {
        out.insert(k, v);
    }
    out
}

fn total_header_bytes(headers: &HeaderMap) -> usize {
    headers
        .iter()
        .map(|(k, v)| k.as_str().len().saturating_add(v.len()).saturating_add(32))
        .sum()
}

async fn handle_server_request(
    req: Request<Incoming>,
    state: Arc<SharedServerState>,
) -> Result<Response<BoxBody<Bytes, io::Error>>, Infallible> {
    state.total_requests.fetch_add(1, Ordering::Relaxed);
    let version = req.version();
    let (http_version, http_version_code) = if version == Version::HTTP_2 {
        state.h2_requests.fetch_add(1, Ordering::Relaxed);
        ("HTTP/2", 2u8)
    } else {
        state.h1_requests.fetch_add(1, Ordering::Relaxed);
        ("HTTP/1.1", 1u8)
    };

    if req.headers().len() > state.h2_cfg.max_header_count as usize
        || total_header_bytes(req.headers()) > state.h2_cfg.max_decoded_header_bytes as usize
    {
        state.rejected_header_floods.fetch_add(1, Ordering::Relaxed);
        let resp = Response::builder()
            .status(StatusCode::REQUEST_HEADER_FIELDS_TOO_LARGE)
            .body(empty_body(Bytes::from_static(b"header limit exceeded")))
            .unwrap_or_else(|_| Response::new(empty_body(Bytes::new())));
        return Ok(resp);
    }

    let method = req.method().as_str().to_string();
    let raw_path = req
        .uri()
        .path_and_query()
        .map(http::uri::PathAndQuery::as_str)
        .unwrap_or("/")
        .to_string();
    let path_only = req.uri().path().to_string();
    let req_headers_vec = headers_to_vec(req.headers());
    let body_vec = if hyper::body::Body::is_end_stream(req.body()) {
        Vec::new()
    } else {
        match req.into_body().collect().await {
            Ok(collected) => collected.to_bytes().to_vec(),
            Err(_) => Vec::new(),
        }
    };

    if state.mode_tky_router {
        if state.closed.load(Ordering::Acquire) {
            let resp = Response::builder()
                .status(StatusCode::SERVICE_UNAVAILABLE)
                .body(empty_body(Bytes::from_static(b"server closing")))
                .unwrap_or_else(|_| Response::new(empty_body(Bytes::new())));
            return Ok(resp);
        }
        let req_id = state.next_req_id.fetch_add(1, Ordering::Relaxed);
        let shard_idx = (req_id as usize) & (IN_FLIGHT_SHARDS - 1);
        let (tx, rx) = oneshot::channel();
        if let Ok(mut shard) = state.in_flight[shard_idx].lock() {
            shard.insert(req_id, tx);
        }
        if let Ok(mut q) = state.incoming_mu.lock() {
            if state.closed.load(Ordering::Acquire) {
                drop(q);
                if let Ok(mut shard) = state.in_flight[shard_idx].lock() {
                    shard.remove(&req_id);
                }
                let resp = Response::builder()
                    .status(StatusCode::SERVICE_UNAVAILABLE)
                    .body(empty_body(Bytes::from_static(b"server closing")))
                    .unwrap_or_else(|_| Response::new(empty_body(Bytes::new())));
                return Ok(resp);
            }
            q.push_back(PolledRequest {
                request_id: req_id,
                http_version_code,
                method,
                raw_path,
                headers: req_headers_vec,
                body: body_vec,
            });
            state.incoming_cv.notify_one();
        }
        return match tokio::time::timeout(Duration::from_secs(30), rx).await {
            Ok(Ok(reply)) => {
                let status = StatusCode::from_u16(reply.status).unwrap_or(StatusCode::OK);
                let mut builder = Response::builder().status(status);
                if let Some(hm) = builder.headers_mut() {
                    *hm = build_header_map_vec(&reply.headers);
                }
                Ok(builder
                    .body(empty_body(Bytes::from(reply.body)))
                    .unwrap_or_else(|_| Response::new(empty_body(Bytes::new()))))
            }
            _ => {
                if let Ok(mut shard) = state.in_flight[shard_idx].lock() {
                    shard.remove(&req_id);
                }
                Ok(Response::builder()
                    .status(StatusCode::GATEWAY_TIMEOUT)
                    .body(empty_body(Bytes::from_static(b"router dispatch timeout")))
                    .unwrap_or_else(|_| Response::new(empty_body(Bytes::new()))))
            }
        };
    }

    let req_headers = headers_vec_to_btree(req_headers_vec);
    let req_body = String::from_utf8_lossy(&body_vec).into_owned();

    let route_opt = state
        .routes
        .lock()
        .ok()
        .and_then(|map| map.get(&path_only).map(clone_route_spec));

    let Some(route) = route_opt else {
        return Ok(Response::builder()
            .status(StatusCode::NOT_FOUND)
            .body(empty_body(Bytes::from_static(b"not found")))
            .unwrap_or_else(|_| Response::new(empty_body(Bytes::new()))));
    };

    if route.delay_ms > 0 {
        tokio::time::sleep(Duration::from_millis(route.delay_ms)).await;
    }

    match route.kind {
        RouteKind::Static => {
            let status = StatusCode::from_u16(route.status).unwrap_or(StatusCode::OK);
            let mut builder = Response::builder().status(status);
            if let Some(hm) = builder.headers_mut() {
                *hm = build_header_map(&route.headers);
                if let Ok(hv) = HeaderValue::from_str(http_version) {
                    hm.insert(HeaderName::from_static("x-server-http-version"), hv);
                }
            }
            Ok(builder
                .body(empty_body(Bytes::from(route.body.into_bytes())))
                .unwrap_or_else(|_| Response::new(empty_body(Bytes::new()))))
        }
        RouteKind::Echo => {
            let status = StatusCode::from_u16(route.status).unwrap_or(StatusCode::OK);
            let payload = serde_json::json!({
                "method": method,
                "path": raw_path,
                "http_version": http_version,
                "headers": req_headers,
                "body": req_body,
            })
            .to_string();
            let mut builder = Response::builder().status(status);
            if let Some(hm) = builder.headers_mut() {
                *hm = build_header_map(&route.headers);
                hm.insert(
                    http::header::CONTENT_TYPE,
                    HeaderValue::from_static("application/json"),
                );
            }
            Ok(builder
                .body(empty_body(Bytes::from(payload.into_bytes())))
                .unwrap_or_else(|_| Response::new(empty_body(Bytes::new()))))
        }
        RouteKind::Redirect => {
            let status = StatusCode::from_u16(route.status).unwrap_or(StatusCode::FOUND);
            let mut builder = Response::builder().status(status);
            if let Some(hm) = builder.headers_mut() {
                *hm = build_header_map(&route.headers);
                if let Some(loc) = route.location
                    && let Ok(hv) = HeaderValue::from_str(&loc)
                {
                    hm.insert(http::header::LOCATION, hv);
                }
            }
            Ok(builder
                .body(empty_body(Bytes::from(route.body.into_bytes())))
                .unwrap_or_else(|_| Response::new(empty_body(Bytes::new()))))
        }
        RouteKind::StreamBytes => {
            let total = route.stream_total_bytes;
            let chunk_sz = route.stream_chunk_size.max(1);
            let (tx, rx) = mpsc::channel::<Result<Frame<Bytes>, io::Error>>(8);
            tokio::spawn(async move {
                let mut sent = 0usize;
                let fill = vec![b'A'; chunk_sz];
                while sent < total {
                    let take = (total - sent).min(chunk_sz);
                    let chunk = Bytes::copy_from_slice(&fill[..take]);
                    if tx.send(Ok(Frame::data(chunk))).await.is_err() {
                        break;
                    }
                    sent = sent.saturating_add(take);
                }
            });
            let body_stream = BoxBody::new(ReceiverFrameBody { rx });
            let status = StatusCode::from_u16(route.status).unwrap_or(StatusCode::OK);
            let mut builder = Response::builder().status(status);
            if let Some(hm) = builder.headers_mut() {
                *hm = build_header_map(&route.headers);
                hm.insert(
                    http::header::CONTENT_TYPE,
                    HeaderValue::from_static("application/octet-stream"),
                );
            }
            Ok(builder
                .body(body_stream)
                .unwrap_or_else(|_| Response::new(empty_body(Bytes::new()))))
        }
    }
}

struct ReceiverFrameBody {
    rx: mpsc::Receiver<Result<Frame<Bytes>, io::Error>>,
}

impl hyper::body::Body for ReceiverFrameBody {
    type Data = Bytes;
    type Error = io::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        self.rx.poll_recv(cx)
    }
}

fn clone_route_spec(src: &RouteSpec) -> RouteSpec {
    RouteSpec {
        kind: match src.kind {
            RouteKind::Static => RouteKind::Static,
            RouteKind::Echo => RouteKind::Echo,
            RouteKind::Redirect => RouteKind::Redirect,
            RouteKind::StreamBytes => RouteKind::StreamBytes,
        },
        status: src.status,
        body: src.body.clone(),
        location: src.location.clone(),
        headers: src.headers.clone(),
        stream_total_bytes: src.stream_total_bytes,
        stream_chunk_size: src.stream_chunk_size,
        delay_ms: src.delay_ms,
    }
}

pub fn start_loopback_server(
    rt: &tokio::runtime::Runtime,
    req: ServerStartRequest,
) -> Result<ServerStartResponse, BridgeError> {
    #[cfg(unix)]
    ignore_sigpipe_once();
    let h2_cfg = req.h2_config.clone().unwrap_or_default();
    h2_cfg.validate()?;

    let tls_acceptor = match (req.cert_pem.as_deref(), req.key_pem.as_deref()) {
        (Some(cert), Some(key)) if !cert.is_empty() && !key.is_empty() => {
            let cfg = build_server_config(cert, key, req.enable_h2)?;
            Some(TlsAcceptor::from(cfg))
        }
        (None, None) | (Some(""), Some("")) => None,
        _ => {
            return Err(BridgeError::new(
                ErrorKind::InvalidInput,
                "cert_pem and key_pem must both be provided for TLS",
            ));
        }
    };

    let is_tls = tls_acceptor.is_some();
    let mode_tky_router = req.mode == "tky_router";
    let bind_addr = SocketAddr::from(([127, 0, 0, 1], req.port));
    let listener = rt.block_on(async {
        TcpListener::bind(bind_addr).await.map_err(|e| {
            BridgeError::new(
                ErrorKind::ServerError,
                format!("failed binding loopback server on {bind_addr}: {e}"),
            )
        })
    })?;
    let port = listener
        .local_addr()
        .map_err(|e| BridgeError::new(ErrorKind::ServerError, format!("local_addr failed: {e}")))?
        .port();

    let state = Arc::new(SharedServerState {
        mode_tky_router,
        h2_cfg,
        routes: Mutex::new(HashMap::new()),
        next_req_id: AtomicU64::new(1),
        closed: AtomicBool::new(false),
        incoming_mu: Mutex::new(VecDeque::new()),
        incoming_cv: Condvar::new(),
        in_flight: new_in_flight_shards(),
        accepted_connections: AtomicU64::new(0),
        total_requests: AtomicU64::new(0),
        h1_requests: AtomicU64::new(0),
        h2_requests: AtomicU64::new(0),
        rejected_rapid_resets: AtomicU64::new(0),
        rejected_header_floods: AtomicU64::new(0),
        shutdown: Notify::new(),
    });

    let accept_state = Arc::clone(&state);
    let stall_ms = req.stall_tls_handshake_ms;
    rt.spawn(async move {
        loop {
            tokio::select! {
                () = accept_state.shutdown.notified() => break,
                accepted = listener.accept() => {
                    let Ok((tcp, _peer)) = accepted else {
                        break;
                    };
                    let _ = tcp.set_nodelay(true);
                    accept_state.accepted_connections.fetch_add(1, Ordering::Relaxed);
                    let conn_state = Arc::clone(&accept_state);
                    let acceptor = tls_acceptor.clone();
                    tokio::spawn(async move {
                        if let Some(acc) = acceptor {
                            if stall_ms > 0 {
                                tokio::time::sleep(Duration::from_millis(stall_ms)).await;
                            }
                            let Ok(tls_stream) = acc.accept(tcp).await else {
                                return;
                            };
                            let negotiated_h2 =
                                tls_stream.get_ref().1.alpn_protocol() == Some(b"h2");
                            let io = TokioIo::new(tls_stream);
                            if negotiated_h2 {
                                let mut h2_builder = http2::Builder::new(TokioExecutor::new());
                                h2_builder
                                    .timer(TokioTimer::new())
                                    .max_concurrent_streams(conn_state.h2_cfg.max_concurrent_streams)
                                    .max_header_list_size(conn_state.h2_cfg.max_header_list_size)
                                    .header_table_size(conn_state.h2_cfg.max_dynamic_table_size)
                                    .max_pending_accept_reset_streams(
                                        conn_state.h2_cfg.max_reset_streams_per_window as usize,
                                    )
                                    .max_local_error_reset_streams(
                                        conn_state.h2_cfg.max_reset_streams_per_window as usize,
                                    )
                                    .initial_stream_window_size(Some(
                                        H2_SERVER_INITIAL_STREAM_WINDOW_BYTES,
                                    ))
                                    .initial_connection_window_size(Some(
                                        H2_SERVER_INITIAL_CONN_WINDOW_BYTES,
                                    ))
                                    .adaptive_window(true);
                                let svc_state = Arc::clone(&conn_state);
                                let res = h2_builder
                                    .serve_connection(
                                        io,
                                        service_fn(move |r| {
                                            handle_server_request(r, Arc::clone(&svc_state))
                                        }),
                                    )
                                    .await;
                                if let Err(err) = res {
                                    let msg = format!("{err}").to_ascii_lowercase();
                                    if msg.contains("enhance_your_calm") || msg.contains("reset") {
                                        conn_state
                                            .rejected_rapid_resets
                                            .fetch_add(1, Ordering::Relaxed);
                                    }
                                }
                            } else {
                                let mut h1_builder = http1::Builder::new();
                                h1_builder
                                    .keep_alive(true)
                                    .max_headers(conn_state.h2_cfg.max_header_count as usize);
                                let svc_state = Arc::clone(&conn_state);
                                let _ = h1_builder
                                    .serve_connection(
                                        io,
                                        service_fn(move |r| {
                                            handle_server_request(r, Arc::clone(&svc_state))
                                        }),
                                    )
                                    .await;
                            }
                        } else {
                            let io = TokioIo::new(tcp);
                            let mut h1_builder = http1::Builder::new();
                            h1_builder
                                .keep_alive(true)
                                .max_headers(conn_state.h2_cfg.max_header_count as usize);
                            let svc_state = Arc::clone(&conn_state);
                            let _ = h1_builder
                                .serve_connection(
                                    io,
                                    service_fn(move |r| {
                                        handle_server_request(r, Arc::clone(&svc_state))
                                    }),
                                )
                                .await;
                        }
                    });
                }
            }
        }
    });

    let mut reg = server_registry()
        .write()
        .map_err(|_| BridgeError::new(ErrorKind::ServerError, "server registry lock poisoned"))?;
    let id = reg.next_id;
    reg.next_id = id
        .checked_add(1)
        .ok_or_else(|| BridgeError::new(ErrorKind::ServerError, "server handle space exhausted"))?;
    reg.servers.insert(id, ServerInstance { state });

    let scheme = if is_tls { "https" } else { "http" };
    Ok(ServerStartResponse {
        ok: true,
        handle: id,
        port,
        scheme: scheme.to_string(),
        base_url: format!("{scheme}://127.0.0.1:{port}"),
    })
}

pub fn add_server_route(handle: i64, req: ServerRouteRequest) -> Result<(), BridgeError> {
    let state = get_server_state(handle)?;
    let kind = match req.kind.as_str() {
        "static" => RouteKind::Static,
        "echo" => RouteKind::Echo,
        "redirect" => RouteKind::Redirect,
        "stream_bytes" => RouteKind::StreamBytes,
        other => {
            return Err(BridgeError::new(
                ErrorKind::InvalidInput,
                format!("unknown route kind: {other}"),
            ));
        }
    };
    let mut routes = state
        .routes
        .lock()
        .map_err(|_| BridgeError::new(ErrorKind::ServerError, "routes mutex poisoned"))?;
    routes.insert(
        req.path,
        RouteSpec {
            kind,
            status: req.status,
            body: req.body,
            location: req.location,
            headers: req.headers,
            stream_total_bytes: req.stream_total_bytes,
            stream_chunk_size: req.stream_chunk_size,
            delay_ms: req.delay_ms,
        },
    );
    Ok(())
}

pub fn poll_server_request_raw(
    handle: i64,
    timeout_ms: i64,
) -> Result<RawPolledRequest, BridgeError> {
    let state = get_server_state(handle)?;
    let wait = Duration::from_millis(timeout_ms.max(0) as u64);
    let polled = {
        let mut q = state.incoming_mu.lock().map_err(|_| {
            BridgeError::new(ErrorKind::ServerError, "incoming queue mutex poisoned")
        })?;
        if let Some(item) = q.pop_front() {
            Some(item)
        } else if wait.is_zero() || state.closed.load(Ordering::Acquire) {
            None
        } else {
            let (mut next_q, _) = state
                .incoming_cv
                .wait_timeout_while(q, wait, |queue| {
                    queue.is_empty() && !state.closed.load(Ordering::Acquire)
                })
                .map_err(|_| {
                    BridgeError::new(ErrorKind::ServerError, "incoming queue condvar poisoned")
                })?;
            next_q.pop_front()
        }
    };
    match polled {
        Some(item) => Ok(RawPolledRequest {
            has_request: true,
            request_id: item.request_id,
            http_version_code: item.http_version_code,
            method: item.method,
            raw_path: item.raw_path,
            headers: item.headers,
            body: item.body,
        }),
        None => Ok(RawPolledRequest {
            has_request: false,
            request_id: 0,
            http_version_code: 1,
            method: String::new(),
            raw_path: String::new(),
            headers: Vec::new(),
            body: Vec::new(),
        }),
    }
}

pub fn poll_server_request(
    handle: i64,
    timeout_ms: i64,
) -> Result<ServerPollResponse, BridgeError> {
    let raw = poll_server_request_raw(handle, timeout_ms)?;
    if raw.has_request {
        let ver = if raw.http_version_code == 2 {
            "HTTP/2"
        } else {
            "HTTP/1.1"
        };
        Ok(ServerPollResponse {
            ok: true,
            has_request: true,
            request_id: raw.request_id,
            method: raw.method,
            raw_path: raw.raw_path,
            http_version: ver.to_string(),
            headers: headers_vec_to_btree(raw.headers),
            body: String::from_utf8_lossy(&raw.body).into_owned(),
        })
    } else {
        Ok(ServerPollResponse {
            ok: true,
            has_request: false,
            request_id: 0,
            method: String::new(),
            raw_path: String::new(),
            http_version: String::new(),
            headers: BTreeMap::new(),
            body: String::new(),
        })
    }
}

pub fn respond_server_request_raw(handle: i64, req: RawServerRespond) -> Result<(), BridgeError> {
    let state = get_server_state(handle)?;
    let shard_idx = (req.request_id as usize) & (IN_FLIGHT_SHARDS - 1);
    let sender = {
        let mut shard = state.in_flight[shard_idx].lock().map_err(|_| {
            BridgeError::new(ErrorKind::ServerError, "in_flight shard mutex poisoned")
        })?;
        shard.remove(&req.request_id).ok_or_else(|| {
            BridgeError::new(
                ErrorKind::InvalidInput,
                format!("unknown pending request_id {}", req.request_id),
            )
        })?
    };
    sender
        .send(req)
        .map_err(|_| BridgeError::new(ErrorKind::ServerError, "client disconnected before reply"))
}

pub fn respond_server_request(handle: i64, req: ServerRespondRequest) -> Result<(), BridgeError> {
    respond_server_request_raw(
        handle,
        RawServerRespond {
            request_id: req.request_id,
            status: req.status,
            headers: req.headers.into_iter().collect(),
            body: req.body.into_bytes(),
        },
    )
}

pub fn server_stats(handle: i64) -> Result<ServerStatsResponse, BridgeError> {
    let state = get_server_state(handle)?;
    Ok(ServerStatsResponse {
        ok: true,
        accepted_connections: state.accepted_connections.load(Ordering::Relaxed),
        total_requests: state.total_requests.load(Ordering::Relaxed),
        h1_requests: state.h1_requests.load(Ordering::Relaxed),
        h2_requests: state.h2_requests.load(Ordering::Relaxed),
        rejected_rapid_resets: state.rejected_rapid_resets.load(Ordering::Relaxed),
        rejected_header_floods: state.rejected_header_floods.load(Ordering::Relaxed),
    })
}

pub fn close_loopback_server(handle: i64) -> Result<(), BridgeError> {
    let removed = {
        let mut reg = server_registry().write().map_err(|_| {
            BridgeError::new(ErrorKind::ServerError, "server registry lock poisoned")
        })?;
        reg.servers.remove(&handle)
    };
    match removed {
        Some(inst) => {
            inst.state.closed.store(true, Ordering::Release);
            if let Ok(mut q) = inst.state.incoming_mu.lock() {
                q.clear();
                inst.state.incoming_cv.notify_all();
            }
            for shard in &inst.state.in_flight {
                if let Ok(mut map) = shard.lock() {
                    map.clear();
                }
            }
            inst.state.shutdown.notify_waiters();
            Ok(())
        }
        None => Err(BridgeError::new(
            ErrorKind::InvalidInput,
            "unknown server handle",
        )),
    }
}
