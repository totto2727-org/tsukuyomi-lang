use std::collections::{HashMap, VecDeque};
use std::convert::Infallible;
use std::net::{IpAddr, SocketAddr};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, RwLock};
use std::thread::JoinHandle;
use std::time::Duration;

use ntex::http::h2::Http2ServiceConfig;
use ntex::http::{
    HttpService, HttpServiceConfig, KeepAlive, Request, Response, StatusCode, Version, h1, h2,
    header::{HeaderName, HeaderValue},
    over_tls,
};
use ntex::io::IoConfig;
use ntex::rt::{DefaultRuntime, System, from_tcp_stream, spawn_detached};
use ntex::server::rustls::TlsAcceptor;
use ntex::service::{Pipeline, cfg::SharedCfg};
use ntex::time::Seconds;
use ntex::tls::TlsConfig;
use serde::{Deserialize, Serialize};
use socket2::{Domain, Protocol, SockAddr, Socket, Type};
use tokio::net::TcpListener;
#[cfg(not(target_os = "linux"))]
use tokio::sync::mpsc;
use tokio::sync::{Semaphore, TryAcquireError, oneshot, watch};

use crate::h2_guard::Http2HardeningConfig;
use crate::security::{BridgeError, ErrorKind};
use crate::tls_roots::build_server_config;

const MAX_CONNECTIONS_PER_WORKER: usize = 1024;
const MIN_ACTIVE_PER_WORKER: usize = 1024;
const MIN_QUEUED_PER_WORKER: usize = 2048;
const MAX_ACTIVE_PER_WORKER_CAP: usize = 65_536;
const MAX_QUEUED_PER_WORKER_CAP: usize = 131_072;
const ACTIVE_PER_STREAM_MULTIPLIER: usize = 8;
const QUEUED_PER_STREAM_MULTIPLIER: usize = 16;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_BODY_BYTES: usize = 4 * 1024 * 1024;
const HANDSHAKE_TIMEOUT_SECS: u16 = 10;
const H2_INITIAL_STREAM_WINDOW_BYTES: i32 = 2 * 1024 * 1024;
const H2_INITIAL_CONN_WINDOW_BYTES: i32 = 4 * 1024 * 1024;
const LISTEN_BACKLOG: i32 = 1024;

#[derive(Debug, Clone, Copy)]
struct WorkerLimits {
    max_active: usize,
    max_queued: usize,
}

impl WorkerLimits {
    fn for_h2_config(h2_cfg: &Http2HardeningConfig) -> Self {
        let streams = h2_cfg.max_concurrent_streams as usize;
        let max_active = streams
            .saturating_mul(ACTIVE_PER_STREAM_MULTIPLIER)
            .clamp(MIN_ACTIVE_PER_WORKER, MAX_ACTIVE_PER_WORKER_CAP);
        let max_queued = streams
            .saturating_mul(QUEUED_PER_STREAM_MULTIPLIER)
            .clamp(MIN_QUEUED_PER_WORKER, MAX_QUEUED_PER_WORKER_CAP)
            .max(max_active);
        Self {
            max_active,
            max_queued,
        }
    }
}

fn srv_err(msg: impl Into<String>) -> BridgeError {
    BridgeError::new(ErrorKind::ServerError, msg)
}

fn inv_err(msg: impl Into<String>) -> BridgeError {
    BridgeError::new(ErrorKind::InvalidInput, msg)
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ServerStartRequest {
    #[serde(default = "default_bind_addr")]
    pub bind_addr: String,
    #[serde(default)]
    pub port: u16,
    #[serde(default)]
    pub workers: usize,
    #[serde(default)]
    pub cert_pem: Option<String>,
    #[serde(default)]
    pub key_pem: Option<String>,
    #[serde(default = "default_true")]
    pub enable_h2: bool,
    #[serde(default)]
    pub h2_config: Option<Http2HardeningConfig>,
}

fn default_bind_addr() -> String {
    "127.0.0.1".to_owned()
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize)]
pub struct ServerStartResponse {
    pub ok: bool,
    pub handle: i64,
    pub bind_addr: String,
    pub port: u16,
    pub workers: usize,
    pub scheme: String,
    pub base_url: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ServerStatsResponse {
    pub ok: bool,
    pub worker_count: usize,
    pub dispatched_workers: usize,
    pub accepted_connections: u64,
    pub total_requests: u64,
    pub h1_requests: u64,
    pub h2_requests: u64,
    pub rejected_rapid_resets: u64,
    pub rejected_header_floods: u64,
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

impl RawPolledRequest {
    fn empty() -> Self {
        Self {
            has_request: false,
            request_id: 0,
            http_version_code: 1,
            method: String::new(),
            raw_path: String::new(),
            headers: Vec::new(),
            body: Vec::new(),
        }
    }
}

#[repr(align(64))]
struct WorkerQueue {
    incoming: Mutex<VecDeque<RawPolledRequest>>,
    cv: Condvar,
    in_flight: Mutex<HashMap<u64, oneshot::Sender<RawServerRespond>>>,
    overload_slots: Semaphore,
    request_slots: Arc<Semaphore>,
    max_queued: usize,
    #[cfg(test)]
    max_active: usize,
    requests_served: AtomicU64,
}

impl WorkerQueue {
    fn new(limits: WorkerLimits) -> Self {
        Self {
            incoming: Mutex::new(VecDeque::new()),
            cv: Condvar::new(),
            in_flight: Mutex::new(HashMap::new()),
            overload_slots: Semaphore::new(limits.max_queued),
            request_slots: Arc::new(Semaphore::new(limits.max_active)),
            max_queued: limits.max_queued,
            #[cfg(test)]
            max_active: limits.max_active,
            requests_served: AtomicU64::new(0),
        }
    }

    fn clear_and_wake(&self) {
        self.overload_slots.close();
        self.request_slots.close();
        if let Ok(mut q) = self.incoming.lock() {
            q.clear();
            self.cv.notify_all();
        }
        if let Ok(mut map) = self.in_flight.lock() {
            map.clear();
        }
    }
}

struct SharedServerState {
    h2_cfg: Http2HardeningConfig,
    enable_h2: bool,
    workers: Vec<WorkerQueue>,
    next_req_seq: AtomicU64,
    closed: AtomicBool,
    accepted_connections: AtomicU64,
    total_requests: AtomicU64,
    h1_requests: AtomicU64,
    h2_requests: AtomicU64,
    rejected_rapid_resets: AtomicU64,
    rejected_header_floods: AtomicU64,
    shutdown_tx: watch::Sender<bool>,
}

struct ServerInstance {
    state: Arc<SharedServerState>,
    threads: Mutex<Vec<JoinHandle<()>>>,
}

struct ServerRegistry {
    next_id: i64,
    servers: HashMap<i64, ServerInstance>,
}

static SERVER_REGISTRY: OnceLock<RwLock<ServerRegistry>> = OnceLock::new();

fn server_registry() -> &'static RwLock<ServerRegistry> {
    SERVER_REGISTRY.get_or_init(|| {
        RwLock::new(ServerRegistry {
            next_id: 1,
            servers: HashMap::new(),
        })
    })
}

fn get_server_state(handle: i64) -> Result<Arc<SharedServerState>, BridgeError> {
    server_registry()
        .read()
        .map_err(|_| srv_err("server registry lock poisoned"))?
        .servers
        .get(&handle)
        .map(|inst| Arc::clone(&inst.state))
        .ok_or_else(|| inv_err("unknown server handle"))
}

fn resolve_worker_count(requested: usize) -> usize {
    if requested > 0 {
        return requested.clamp(1, 64);
    }
    std::env::var("TKY_TLS_SERVER_WORKERS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .map(|n| n.clamp(1, 64))
        .unwrap_or_else(|| {
            std::thread::available_parallelism()
                .map(|n| n.get().clamp(1, 64))
                .unwrap_or(2)
        })
}

fn bind_reuseport_listener(addr: SocketAddr) -> Result<std::net::TcpListener, BridgeError> {
    let domain = if addr.is_ipv6() {
        Domain::IPV6
    } else {
        Domain::IPV4
    };
    let sock = Socket::new(domain, Type::STREAM, Some(Protocol::TCP))
        .map_err(|e| srv_err(format!("socket failed: {e}")))?;
    sock.set_reuse_address(true)
        .map_err(|e| srv_err(format!("SO_REUSEADDR failed: {e}")))?;
    #[cfg(all(unix, not(any(target_os = "solaris", target_os = "illumos"))))]
    sock.set_reuse_port(true)
        .map_err(|e| srv_err(format!("SO_REUSEPORT failed: {e}")))?;
    sock.bind(&SockAddr::from(addr))
        .map_err(|e| srv_err(format!("bind {addr} failed: {e}")))?;
    sock.listen(LISTEN_BACKLOG)
        .map_err(|e| srv_err(format!("listen failed: {e}")))?;
    sock.set_nonblocking(true)
        .map_err(|e| srv_err(format!("nonblocking failed: {e}")))?;
    Ok(sock.into())
}

pub(crate) fn bind_reuseport_listeners(
    bind_ip: IpAddr,
    port: u16,
    count: usize,
) -> Result<(u16, Vec<std::net::TcpListener>), BridgeError> {
    let first = bind_reuseport_listener(SocketAddr::new(bind_ip, port))?;
    let actual_port = first
        .local_addr()
        .map_err(|e| srv_err(format!("local_addr failed: {e}")))?
        .port();
    let mut listeners = Vec::with_capacity(count.max(1));
    listeners.push(first);
    for _ in 1..count.max(1) {
        listeners.push(bind_reuseport_listener(SocketAddr::new(
            bind_ip,
            actual_port,
        ))?);
    }
    Ok((actual_port, listeners))
}

fn header_bytes(req: &Request) -> usize {
    req.headers()
        .iter()
        .map(|(k, v)| k.as_str().len().saturating_add(v.len()).saturating_add(32))
        .sum()
}

fn build_response(status: StatusCode, headers: &[(String, String)], body: Vec<u8>) -> Response {
    let mut builder = Response::builder(status);
    for (k, v) in headers {
        if let (Ok(name), Ok(val)) = (
            HeaderName::from_bytes(k.as_bytes()),
            HeaderValue::from_str(v),
        ) {
            builder.set_header(name, val);
        }
    }
    builder.body(body)
}

struct PendingGuard<'a> {
    worker: &'a WorkerQueue,
    id: u64,
}

impl Drop for PendingGuard<'_> {
    fn drop(&mut self) {
        if let Ok(mut pending) = self.worker.in_flight.lock() {
            pending.remove(&self.id);
        }
        if let Ok(mut q) = self.worker.incoming.lock() {
            q.retain(|r| r.request_id != self.id);
        }
    }
}

async fn read_body_limited(req: &mut Request) -> Result<Vec<u8>, StatusCode> {
    if let Some(len) = req
        .headers()
        .get("content-length")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse::<u64>().ok())
        && len > MAX_BODY_BYTES as u64
    {
        return Err(StatusCode::PAYLOAD_TOO_LARGE);
    }
    let mut payload = req.take_payload();
    let mut bytes = Vec::new();
    while let Some(chunk) = payload.recv().await {
        let chunk = chunk.map_err(|_| StatusCode::BAD_REQUEST)?;
        if chunk.len() > MAX_BODY_BYTES - bytes.len() {
            return Err(StatusCode::PAYLOAD_TOO_LARGE);
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

async fn handle_request(
    mut req: Request,
    worker_id: usize,
    state: Arc<SharedServerState>,
) -> Result<Response, std::io::Error> {
    let worker = &state.workers[worker_id];
    worker.requests_served.fetch_add(1, Ordering::Relaxed);
    state.total_requests.fetch_add(1, Ordering::Relaxed);
    let http_version_code = if req.version() == Version::HTTP_2 {
        state.h2_requests.fetch_add(1, Ordering::Relaxed);
        2
    } else {
        state.h1_requests.fetch_add(1, Ordering::Relaxed);
        1
    };

    if req.headers().len() > state.h2_cfg.max_header_count as usize
        || header_bytes(&req) > state.h2_cfg.max_decoded_header_bytes as usize
    {
        state.rejected_header_floods.fetch_add(1, Ordering::Relaxed);
        return Ok(build_response(
            StatusCode::REQUEST_HEADER_FIELDS_TOO_LARGE,
            &[],
            b"header limit exceeded".to_vec(),
        ));
    }
    if state.closed.load(Ordering::Acquire) {
        return Ok(Response::new(StatusCode::SERVICE_UNAVAILABLE));
    }
    let Ok(_overload_slot) = worker.overload_slots.try_acquire() else {
        return Ok(Response::new(StatusCode::SERVICE_UNAVAILABLE));
    };
    let _active_slot = match worker.request_slots.try_acquire() {
        Ok(permit) => permit,
        Err(TryAcquireError::Closed) => {
            return Ok(Response::new(StatusCode::SERVICE_UNAVAILABLE));
        }
        Err(TryAcquireError::NoPermits) => {
            match tokio::time::timeout(REQUEST_TIMEOUT, worker.request_slots.acquire()).await {
                Ok(Ok(permit)) => permit,
                Ok(Err(_)) | Err(_) => {
                    return Ok(Response::new(StatusCode::SERVICE_UNAVAILABLE));
                }
            }
        }
    };
    let body = match tokio::time::timeout(REQUEST_TIMEOUT, read_body_limited(&mut req)).await {
        Ok(Ok(b)) => b,
        Ok(Err(status)) => return Ok(Response::new(status)),
        Err(_) => return Ok(Response::new(StatusCode::REQUEST_TIMEOUT)),
    };
    let method = req.method().as_str().to_owned();
    let raw_path = match req.uri().query() {
        Some(q) if !q.is_empty() => format!("{}?{q}", req.path()),
        _ => req.path().to_owned(),
    };
    let peer_ip = req
        .peer_addr()
        .map(|a| a.ip().to_string())
        .unwrap_or_default();
    let mut headers = crate::collect_headers(
        req.headers()
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_bytes())),
        true,
    );
    headers.push(("x-peer-ip".to_owned(), peer_ip));

    let req_id =
        (state.next_req_seq.fetch_add(1, Ordering::Relaxed) << 8) | (worker_id as u64 & 0xff);
    let (tx, rx) = oneshot::channel();
    let _guard = PendingGuard { worker, id: req_id };
    {
        let Ok(mut q) = worker.incoming.lock() else {
            return Ok(Response::new(StatusCode::SERVICE_UNAVAILABLE));
        };
        if state.closed.load(Ordering::Acquire) || q.len() >= worker.max_queued {
            return Ok(Response::new(StatusCode::SERVICE_UNAVAILABLE));
        }
        let Ok(mut pending) = worker.in_flight.lock() else {
            return Ok(Response::new(StatusCode::SERVICE_UNAVAILABLE));
        };
        pending.insert(req_id, tx);
        q.push_back(RawPolledRequest {
            has_request: true,
            request_id: req_id,
            http_version_code,
            method,
            raw_path,
            headers,
            body,
        });
        worker.cv.notify_one();
    }
    match tokio::time::timeout(REQUEST_TIMEOUT, rx).await {
        Ok(Ok(reply)) => Ok(build_response(
            StatusCode::from_u16(reply.status).unwrap_or(StatusCode::OK),
            &reply.headers,
            reply.body,
        )),
        _ => Ok(build_response(
            StatusCode::GATEWAY_TIMEOUT,
            &[],
            b"router dispatch timeout".to_vec(),
        )),
    }
}

fn build_shared_cfg(h2_cfg: &Http2HardeningConfig) -> SharedCfg {
    let reset_secs = h2_cfg
        .reset_window_ms
        .div_ceil(1000)
        .clamp(1, u16::MAX as u64) as u16;
    SharedCfg::new("TKY-HTTP")
        .add(IoConfig::new())
        .add(TlsConfig::new().set_handshake_timeout(Seconds(HANDSHAKE_TIMEOUT_SECS)))
        .add(
            HttpServiceConfig::new()
                .set_max_headers(h2_cfg.max_header_count.min(u16::MAX as u32) as u16)
                .set_max_buf_size(h2_cfg.max_decoded_header_bytes as usize)
                .set_headers_read_rate(Seconds(5), Seconds(15), 256)
                .set_payload_read_rate(Seconds(5), Seconds(REQUEST_TIMEOUT.as_secs() as u16), 256)
                .set_keepalive(KeepAlive::Timeout(Seconds(60))),
        )
        .add(
            Http2ServiceConfig::new()
                .set_max_concurrent_streams(h2_cfg.max_concurrent_streams)
                .set_max_header_list_size(h2_cfg.max_header_list_size)
                .set_max_headers(h2_cfg.max_header_count as usize)
                .set_max_header_continuation_frames(h2_cfg.max_continuation_frames as usize)
                .set_max_concurrent_reset_streams(h2_cfg.max_reset_streams_per_window as usize)
                .set_reset_stream_duration(Seconds(reset_secs))
                .set_initial_window_size(H2_INITIAL_STREAM_WINDOW_BYTES)
                .set_initial_connection_window_size(H2_INITIAL_CONN_WINDOW_BYTES),
        )
        .build()
}

fn record_h1_control<F: ntex::io::Filter>(
    ctl: h1::Control<F, std::io::Error>,
    state: &SharedServerState,
) -> h1::ControlAck<F> {
    if let h1::Control::Disconnect(h1::control::Reason::ProtocolError(ref err)) = ctl {
        let msg = format!("{err:?}").to_ascii_lowercase();
        if msg.contains("header") || msg.contains("large") {
            state.rejected_header_floods.fetch_add(1, Ordering::Relaxed);
        }
    }
    ctl.ack()
}

fn record_h2_control<E: std::fmt::Debug>(
    ctl: h2::Control<E>,
    state: &SharedServerState,
) -> h2::ControlAck {
    if let h2::Control::Disconnect(h2::control::Reason::ProtocolError(ref err)) = ctl {
        let msg = format!("{err:?}").to_ascii_lowercase();
        if msg.contains("reset") || msg.contains("enhance_your_calm") {
            state.rejected_rapid_resets.fetch_add(1, Ordering::Relaxed);
        } else if msg.contains("header") || msg.contains("continuation") {
            state.rejected_header_floods.fetch_add(1, Ordering::Relaxed);
        }
    }
    ctl.ack()
}

macro_rules! make_http_service {
    ($worker_id:expr, $state:expr) => {{
        let (svc_st, h1_st, h2_st) = (Arc::clone($state), Arc::clone($state), Arc::clone($state));
        HttpService::new(move |req: Request| {
            let st = Arc::clone(&svc_st);
            async move { handle_request(req, $worker_id, st).await }
        })
        .h1_control(move |ctl| {
            std::future::ready(Ok::<_, Infallible>(record_h1_control(ctl, &h1_st)))
        })
        .h2_control(move |ctl| {
            std::future::ready(Ok::<_, Infallible>(record_h2_control(ctl, &h2_st)))
        })
    }};
}

macro_rules! make_h1_service {
    ($worker_id:expr, $state:expr) => {{
        let (svc_st, h1_st) = (Arc::clone($state), Arc::clone($state));
        HttpService::h1(move |req: Request| {
            let st = Arc::clone(&svc_st);
            async move { handle_request(req, $worker_id, st).await }
        })
        .control(move |ctl| {
            std::future::ready(Ok::<_, Infallible>(record_h1_control(ctl, &h1_st)))
        })
    }};
}

enum WorkerAccept {
    Listener(std::net::TcpListener),
    #[cfg(not(target_os = "linux"))]
    Master {
        listener: std::net::TcpListener,
        peers: Vec<mpsc::UnboundedSender<std::net::TcpStream>>,
    },
    #[cfg(not(target_os = "linux"))]
    Receiver(mpsc::UnboundedReceiver<std::net::TcpStream>),
}

enum AsyncAccept {
    Listener(TcpListener),
    #[cfg(not(target_os = "linux"))]
    Master {
        listener: TcpListener,
        peers: Vec<mpsc::UnboundedSender<std::net::TcpStream>>,
        next: usize,
    },
    #[cfg(not(target_os = "linux"))]
    Receiver(mpsc::UnboundedReceiver<std::net::TcpStream>),
}

impl WorkerAccept {
    fn into_async(self) -> Option<AsyncAccept> {
        Some(match self {
            Self::Listener(l) => AsyncAccept::Listener(TcpListener::from_std(l).ok()?),
            #[cfg(not(target_os = "linux"))]
            Self::Master { listener, peers } => AsyncAccept::Master {
                listener: TcpListener::from_std(listener).ok()?,
                peers,
                next: 0,
            },
            #[cfg(not(target_os = "linux"))]
            Self::Receiver(rx) => AsyncAccept::Receiver(rx),
        })
    }
}

#[cfg(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
))]
const OS_ENOTSOCK: i32 = 38;
#[cfg(not(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
)))]
const OS_ENOTSOCK: i32 = 88;

async fn accept_with_retry(listener: &TcpListener) -> Option<std::net::TcpStream> {
    loop {
        match listener.accept().await {
            Ok((tcp, _)) => {
                if let Ok(std_tcp) = tcp.into_std() {
                    return Some(std_tcp);
                }
            }
            Err(e) => match e.kind() {
                std::io::ErrorKind::ConnectionAborted
                | std::io::ErrorKind::ConnectionReset
                | std::io::ErrorKind::BrokenPipe
                | std::io::ErrorKind::Interrupted
                | std::io::ErrorKind::WouldBlock => continue,
                _ => {
                    if matches!(e.raw_os_error(), Some(9 | 22 | OS_ENOTSOCK)) {
                        return None;
                    }
                    tokio::time::sleep(Duration::from_millis(25)).await;
                }
            },
        }
    }
}

impl AsyncAccept {
    async fn next(&mut self) -> Option<std::net::TcpStream> {
        match self {
            Self::Listener(listener) => accept_with_retry(listener).await,
            #[cfg(not(target_os = "linux"))]
            Self::Master {
                listener,
                peers,
                next,
            } => {
                let total = peers.len() + 1;
                loop {
                    let std_tcp = accept_with_retry(listener).await?;
                    let target = *next % total;
                    *next = next.wrapping_add(1);
                    if target == 0 {
                        return Some(std_tcp);
                    }
                    let _ = peers[target - 1].send(std_tcp);
                }
            }
            #[cfg(not(target_os = "linux"))]
            Self::Receiver(rx) => rx.recv().await,
        }
    }
}

fn run_worker(
    worker_id: usize,
    accept: WorkerAccept,
    tls_cfg: Option<Arc<rustls::ServerConfig>>,
    state: Arc<SharedServerState>,
) {
    let mut shutdown_rx = state.shutdown_tx.subscribe();
    if *shutdown_rx.borrow_and_update() {
        return;
    }
    let cfg = build_shared_cfg(&state.h2_cfg);
    let name = format!("tky-http-w{worker_id}");
    System::new(&name, DefaultRuntime).block_on(async move {
        let Some(mut accept) = accept.into_async() else {
            return;
        };
        let conns = Arc::new(Semaphore::new(MAX_CONNECTIONS_PER_WORKER));
        let plain_pipe = (tls_cfg.is_none() && state.enable_h2)
            .then(|| Rc::new(Pipeline::new((), make_http_service!(worker_id, &state))));
        let plain_h1_pipe = (tls_cfg.is_none() && !state.enable_h2)
            .then(|| Rc::new(Pipeline::new((), make_h1_service!(worker_id, &state))));
        let tls_pipe = tls_cfg.map(|c| {
            Rc::new(Pipeline::new(
                (),
                over_tls(TlsAcceptor::new(c), make_http_service!(worker_id, &state)),
            ))
        });

        while !*shutdown_rx.borrow() {
            let std_tcp = tokio::select! {
                _ = shutdown_rx.changed() => break,
                incoming = accept.next() => match incoming {
                    Some(s) => s,
                    None => break,
                },
            };
            let Ok(permit) = Arc::clone(&conns).try_acquire_owned() else {
                continue;
            };
            let _ = std_tcp.set_nodelay(true);
            let _ = std_tcp.set_nonblocking(true);
            let Ok(io) = from_tcp_stream(std_tcp, cfg.clone()) else {
                continue;
            };
            state.accepted_connections.fetch_add(1, Ordering::Relaxed);
            if let Some(ref p) = tls_pipe {
                let p = Rc::clone(p);
                spawn_detached(async move {
                    let _permit = permit;
                    let _ = p.call(io).await;
                });
            } else if let Some(ref p) = plain_pipe {
                let p = Rc::clone(p);
                spawn_detached(async move {
                    let _permit = permit;
                    let _ = p.call(io).await;
                });
            } else if let Some(ref p) = plain_h1_pipe {
                let p = Rc::clone(p);
                spawn_detached(async move {
                    let _permit = permit;
                    let _ = p.call(io).await;
                });
            }
        }
    });
}

fn build_worker_accepts(
    bind_ip: IpAddr,
    port: u16,
    num_workers: usize,
) -> Result<(u16, Vec<WorkerAccept>), BridgeError> {
    #[cfg(target_os = "linux")]
    {
        let (actual_port, listeners) = bind_reuseport_listeners(bind_ip, port, num_workers)?;
        Ok((
            actual_port,
            listeners.into_iter().map(WorkerAccept::Listener).collect(),
        ))
    }
    #[cfg(not(target_os = "linux"))]
    {
        // Darwin/BSD SO_REUSEPORT does not load-balance across sockets on the same
        // addr:port; worker 0 accepts on the SO_REUSEPORT listener and round-robins.
        let (actual_port, mut listeners) = bind_reuseport_listeners(bind_ip, port, 1)?;
        let first = listeners
            .pop()
            .ok_or_else(|| BridgeError::new(ErrorKind::ConnectionFailed, "no bound listener"))?;
        if num_workers <= 1 {
            return Ok((actual_port, vec![WorkerAccept::Listener(first)]));
        }
        let mut peers = Vec::with_capacity(num_workers - 1);
        let mut rxs = Vec::with_capacity(num_workers - 1);
        for _ in 1..num_workers {
            let (tx, rx) = mpsc::unbounded_channel();
            peers.push(tx);
            rxs.push(rx);
        }
        let mut accepts = Vec::with_capacity(num_workers);
        accepts.push(WorkerAccept::Master {
            listener: first,
            peers,
        });
        accepts.extend(rxs.into_iter().map(WorkerAccept::Receiver));
        Ok((actual_port, accepts))
    }
}

pub fn start_loopback_server(req: ServerStartRequest) -> Result<ServerStartResponse, BridgeError> {
    #[cfg(unix)]
    {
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
    let h2_cfg = req.h2_config.unwrap_or_default();
    h2_cfg.validate()?;
    let bind_ip: IpAddr = req
        .bind_addr
        .trim()
        .parse()
        .map_err(|e| inv_err(format!("invalid bind_addr '{}': {e}", req.bind_addr)))?;
    let tls_cfg = match (req.cert_pem.as_deref(), req.key_pem.as_deref()) {
        (Some(cert), Some(key)) if !cert.is_empty() && !key.is_empty() => {
            Some(build_server_config(cert, key, req.enable_h2)?)
        }
        (None, None) | (Some(""), Some("")) => None,
        _ => {
            return Err(inv_err(
                "cert_pem and key_pem must both be provided for TLS",
            ));
        }
    };
    let num_workers = resolve_worker_count(req.workers);
    let limits = WorkerLimits::for_h2_config(&h2_cfg);
    let (actual_port, accepts) = build_worker_accepts(bind_ip, req.port, num_workers)?;
    let (shutdown_tx, _) = watch::channel(false);
    let state = Arc::new(SharedServerState {
        h2_cfg,
        enable_h2: req.enable_h2,
        workers: (0..num_workers).map(|_| WorkerQueue::new(limits)).collect(),
        next_req_seq: AtomicU64::new(1),
        closed: AtomicBool::new(false),
        accepted_connections: AtomicU64::new(0),
        total_requests: AtomicU64::new(0),
        h1_requests: AtomicU64::new(0),
        h2_requests: AtomicU64::new(0),
        rejected_rapid_resets: AtomicU64::new(0),
        rejected_header_floods: AtomicU64::new(0),
        shutdown_tx,
    });
    let mut threads = Vec::with_capacity(num_workers);
    for (w, accept) in accepts.into_iter().enumerate() {
        let (st, tc) = (Arc::clone(&state), tls_cfg.clone());
        threads.push(
            std::thread::Builder::new()
                .name(format!("tky-http-w{w}"))
                .spawn(move || run_worker(w, accept, tc, st))
                .map_err(|e| srv_err(format!("worker spawn failed: {e}")))?,
        );
    }

    let mut reg = server_registry()
        .write()
        .map_err(|_| srv_err("server registry lock poisoned"))?;
    let id = reg.next_id;
    reg.next_id = id
        .checked_add(1)
        .ok_or_else(|| srv_err("server handle space exhausted"))?;
    reg.servers.insert(
        id,
        ServerInstance {
            state,
            threads: Mutex::new(threads),
        },
    );

    let scheme = if tls_cfg.is_some() { "https" } else { "http" };
    let host_fmt = if bind_ip.is_ipv6() {
        format!("[{bind_ip}]")
    } else {
        bind_ip.to_string()
    };
    Ok(ServerStartResponse {
        ok: true,
        handle: id,
        bind_addr: bind_ip.to_string(),
        port: actual_port,
        workers: num_workers,
        scheme: scheme.to_owned(),
        base_url: format!("{scheme}://{host_fmt}:{actual_port}"),
    })
}

pub fn poll_server_request_raw(
    handle: i64,
    worker_id: i64,
    timeout_ms: i64,
) -> Result<RawPolledRequest, BridgeError> {
    let state = get_server_state(handle)?;
    let idx = usize::try_from(worker_id).map_err(|_| inv_err("worker_id must be non-negative"))?;
    let worker = state
        .workers
        .get(idx)
        .ok_or_else(|| inv_err("worker_id out of range"))?;
    let wait = Duration::from_millis(timeout_ms.max(0) as u64);
    let polled = {
        let mut q = worker
            .incoming
            .lock()
            .map_err(|_| srv_err("incoming queue poisoned"))?;
        if let Some(item) = q.pop_front() {
            Some(item)
        } else if wait.is_zero() || state.closed.load(Ordering::Acquire) {
            None
        } else {
            let (mut next_q, _) = worker
                .cv
                .wait_timeout_while(q, wait, |queue| {
                    queue.is_empty() && !state.closed.load(Ordering::Acquire)
                })
                .map_err(|_| srv_err("condvar poisoned"))?;
            next_q.pop_front()
        }
    };
    Ok(polled.unwrap_or_else(RawPolledRequest::empty))
}

pub fn respond_server_request_raw(handle: i64, req: RawServerRespond) -> Result<(), BridgeError> {
    let state = get_server_state(handle)?;
    let worker = state
        .workers
        .get((req.request_id & 0xff) as usize)
        .ok_or_else(|| inv_err("invalid request_id worker"))?;
    let sender = worker
        .in_flight
        .lock()
        .map_err(|_| srv_err("in_flight mutex poisoned"))?
        .remove(&req.request_id)
        .ok_or_else(|| inv_err(format!("unknown pending request_id {}", req.request_id)))?;
    sender
        .send(req)
        .map_err(|_| srv_err("client disconnected before reply"))
}

pub fn server_stats(handle: i64) -> Result<ServerStatsResponse, BridgeError> {
    let state = get_server_state(handle)?;
    let dispatched_workers = state
        .workers
        .iter()
        .filter(|w| w.requests_served.load(Ordering::Relaxed) > 0)
        .count();
    Ok(ServerStatsResponse {
        ok: true,
        worker_count: state.workers.len(),
        dispatched_workers,
        accepted_connections: state.accepted_connections.load(Ordering::Relaxed),
        total_requests: state.total_requests.load(Ordering::Relaxed),
        h1_requests: state.h1_requests.load(Ordering::Relaxed),
        h2_requests: state.h2_requests.load(Ordering::Relaxed),
        rejected_rapid_resets: state.rejected_rapid_resets.load(Ordering::Relaxed),
        rejected_header_floods: state.rejected_header_floods.load(Ordering::Relaxed),
    })
}

pub fn close_loopback_server(handle: i64) -> Result<(), BridgeError> {
    let inst = server_registry()
        .write()
        .map_err(|_| srv_err("server registry lock poisoned"))?
        .servers
        .remove(&handle)
        .ok_or_else(|| inv_err("unknown server handle"))?;
    inst.state.closed.store(true, Ordering::Release);
    let _ = inst.state.shutdown_tx.send(true);
    for w in &inst.state.workers {
        w.clear_and_wake();
    }
    if let Ok(mut threads) = inst.threads.lock() {
        for jh in threads.drain(..) {
            let _ = jh.join();
        }
    }
    Ok(())
}

#[cfg(test)]
pub(crate) fn test_with_saturated_worker<F: FnOnce()>(
    handle: i64,
    worker_id: usize,
    fill_queue: bool,
    f: F,
) {
    let state = get_server_state(handle).unwrap();
    let worker = &state.workers[worker_id];
    if fill_queue {
        let mut q = worker.incoming.lock().unwrap();
        for _ in 0..worker.max_queued {
            q.push_back(RawPolledRequest::empty());
        }
        drop(q);
        f();
        worker.incoming.lock().unwrap().clear();
    } else {
        let _permits = worker
            .overload_slots
            .try_acquire_many(worker.max_queued as u32)
            .unwrap();
        f();
    }
}

#[cfg(test)]
pub(crate) fn test_worker_limits(handle: i64, worker_id: usize) -> (usize, usize) {
    let state = get_server_state(handle).unwrap();
    let worker = &state.workers[worker_id];
    (worker.max_active, worker.max_queued)
}

#[cfg(test)]
pub(crate) fn test_acquire_all_active_slots(
    handle: i64,
    worker_id: usize,
) -> tokio::sync::OwnedSemaphorePermit {
    let state = get_server_state(handle).unwrap();
    let worker = &state.workers[worker_id];
    Arc::clone(&worker.request_slots)
        .try_acquire_many_owned(worker.max_active as u32)
        .unwrap()
}

#[cfg(test)]
pub(crate) fn test_max_body_bytes() -> usize {
    MAX_BODY_BYTES
}
