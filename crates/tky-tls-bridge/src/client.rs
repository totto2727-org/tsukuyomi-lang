use std::collections::{BTreeMap, HashMap};
use std::future::Future;
use std::io;
use std::pin::Pin;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, OnceLock, RwLock};
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::Bytes;
use http::{HeaderMap, HeaderName, HeaderValue, Method, Request, Uri, Version};
use http_body_util::{BodyExt, Full};
use hyper_util::client::legacy::Client;
use hyper_util::client::legacy::connect::{Connected, Connection};
use hyper_util::rt::{TokioExecutor, TokioIo, TokioTimer};
use rustls::pki_types::ServerName;
use serde::{Deserialize, Serialize};
use tokio::net::TcpStream;
use tokio::runtime::Runtime;
use tokio_rustls::TlsConnector;
use tokio_rustls::client::TlsStream;
use tower_service::Service;

use crate::h2_guard::Http2HardeningConfig;
use crate::proxy::{
    ProxyOptions, ResolvedProxy, establish_http_connect_tunnel, resolve_proxy_for_origin,
};
use crate::security::{
    BridgeError, ErrorKind, Origin, ValidatedUrl, apply_redirect_method_and_body,
    is_redirect_status, parse_http_method, strip_sensitive_headers_on_cross_origin,
    validate_header_map,
};
use crate::tls_roots::{TlsClientOptions, build_root_store, client_config_with_roots};

pub const DEFAULT_CONNECT_TIMEOUT_MS: u64 = 15_000;
pub const DEFAULT_TOTAL_TIMEOUT_MS: u64 = 30_000;
pub const DEFAULT_MAX_REDIRECTS: u32 = 10;
pub const DEFAULT_MAX_RESPONSE_BODY_BYTES: usize = 16 * 1024 * 1024;

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HttpSendRequest {
    pub method: String,
    pub url: String,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    #[serde(default)]
    pub body: String,
    #[serde(default = "default_connect_timeout_ms")]
    pub connect_timeout_ms: u64,
    #[serde(default = "default_total_timeout_ms")]
    pub total_timeout_ms: u64,
    #[serde(default = "default_max_redirects")]
    pub max_redirects: u32,
    #[serde(default = "default_max_response_body_bytes")]
    pub max_response_body_bytes: usize,
    #[serde(default = "default_true")]
    pub allow_http2: bool,
    #[serde(default)]
    pub ca_cert_pem: Option<String>,
    #[serde(default)]
    pub ssl_cert_file: Option<String>,
    #[serde(default)]
    pub ssl_cert_dir: Option<String>,
    #[serde(default)]
    pub http_proxy: Option<String>,
    #[serde(default)]
    pub https_proxy: Option<String>,
    #[serde(default)]
    pub no_proxy: Option<String>,
    #[serde(default)]
    pub ignore_env_proxy: bool,
    #[serde(default)]
    pub pool_key: Option<String>,
    #[serde(default)]
    pub h2_config: Option<Http2HardeningConfig>,
}

fn default_connect_timeout_ms() -> u64 {
    DEFAULT_CONNECT_TIMEOUT_MS
}

fn default_total_timeout_ms() -> u64 {
    DEFAULT_TOTAL_TIMEOUT_MS
}

fn default_max_redirects() -> u32 {
    DEFAULT_MAX_REDIRECTS
}

fn default_max_response_body_bytes() -> usize {
    DEFAULT_MAX_RESPONSE_BODY_BYTES
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize)]
pub struct HttpSendResponse {
    pub ok: bool,
    pub status: u16,
    pub http_version: String,
    pub final_url: String,
    pub redirect_count: u32,
    pub headers: BTreeMap<String, String>,
    pub body: String,
}

#[derive(Debug, Clone)]
pub struct RawHttpSendResponse {
    pub status: u16,
    pub http_version_code: u8,
    pub final_url: String,
    pub redirect_count: u32,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

pub enum MaybeTlsStream {
    Plain(TokioIo<TcpStream>),
    Tls(Box<TokioIo<TlsStream<TcpStream>>>),
}

impl hyper::rt::Read for MaybeTlsStream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: hyper::rt::ReadBufCursor<'_>,
    ) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Self::Plain(s) => Pin::new(s).poll_read(cx, buf),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_read(cx, buf),
        }
    }
}

impl hyper::rt::Write for MaybeTlsStream {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        match self.get_mut() {
            Self::Plain(s) => Pin::new(s).poll_write(cx, buf),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_write(cx, buf),
        }
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Self::Plain(s) => Pin::new(s).poll_flush(cx),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_flush(cx),
        }
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Self::Plain(s) => Pin::new(s).poll_shutdown(cx),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_shutdown(cx),
        }
    }

    fn is_write_vectored(&self) -> bool {
        match self {
            Self::Plain(s) => s.is_write_vectored(),
            Self::Tls(s) => s.is_write_vectored(),
        }
    }

    fn poll_write_vectored(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bufs: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        match self.get_mut() {
            Self::Plain(s) => Pin::new(s).poll_write_vectored(cx, bufs),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_write_vectored(cx, bufs),
        }
    }
}

impl Connection for MaybeTlsStream {
    fn connected(&self) -> Connected {
        match self {
            Self::Plain(_) => Connected::new(),
            Self::Tls(tls) => {
                let conn = Connected::new();
                if tls.inner().get_ref().1.alpn_protocol() == Some(b"h2") {
                    conn.negotiated_h2()
                } else {
                    conn
                }
            }
        }
    }
}

#[derive(Clone)]
struct TlsProxyConnector {
    tls_connector: TlsConnector,
    proxy: Option<ResolvedProxy>,
    connect_timeout: Duration,
}

impl Service<Uri> for TlsProxyConnector {
    type Response = MaybeTlsStream;
    type Error = io::Error;
    type Future = Pin<Box<dyn Future<Output = Result<Self::Response, Self::Error>> + Send>>;

    fn poll_ready(&mut self, _cx: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }

    fn call(&mut self, uri: Uri) -> Self::Future {
        let tls_connector = self.tls_connector.clone();
        let proxy = self.proxy.clone();
        let connect_timeout = self.connect_timeout;
        Box::pin(async move {
            let fut = async move {
                let scheme = uri.scheme_str().unwrap_or("http").to_ascii_lowercase();
                let is_https = scheme == "https";
                let raw_host = uri.host().ok_or_else(|| {
                    io::Error::new(io::ErrorKind::InvalidInput, "URI missing host")
                })?;
                let clean_host = raw_host
                    .strip_prefix('[')
                    .and_then(|s| s.strip_suffix(']'))
                    .unwrap_or(raw_host);
                let port = uri.port_u16().unwrap_or(if is_https { 443 } else { 80 });

                if is_https {
                    let tcp = match proxy {
                        Some(p) => establish_http_connect_tunnel(&p, clean_host, port)
                            .await
                            .map_err(|e| {
                                io::Error::new(
                                    io::ErrorKind::ConnectionRefused,
                                    e.message().to_string(),
                                )
                            })?,
                        None => TcpStream::connect((clean_host, port)).await?,
                    };
                    let _ = tcp.set_nodelay(true);
                    let server_name =
                        ServerName::try_from(clean_host.to_string()).map_err(|e| {
                            io::Error::new(
                                io::ErrorKind::InvalidInput,
                                format!("invalid TLS server name '{clean_host}': {e}"),
                            )
                        })?;
                    let tls_stream =
                        tls_connector.connect(server_name, tcp).await.map_err(|e| {
                            io::Error::new(
                                io::ErrorKind::InvalidData,
                                format!("TLS handshake failed: {e}"),
                            )
                        })?;
                    Ok(MaybeTlsStream::Tls(Box::new(TokioIo::new(tls_stream))))
                } else {
                    let tcp = match proxy {
                        Some(p) => {
                            let ph = p
                                .host()
                                .strip_prefix('[')
                                .and_then(|s| s.strip_suffix(']'))
                                .unwrap_or(p.host());
                            TcpStream::connect((ph, p.port())).await?
                        }
                        None => TcpStream::connect((clean_host, port)).await?,
                    };
                    let _ = tcp.set_nodelay(true);
                    Ok(MaybeTlsStream::Plain(TokioIo::new(tcp)))
                }
            };
            tokio::time::timeout(connect_timeout, fut)
                .await
                .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "connect timeout exceeded"))?
        })
    }
}

type PooledClient = Client<TlsProxyConnector, Full<Bytes>>;

const H2_CLIENT_SHARDS: usize = 8;
const H2_INITIAL_STREAM_WINDOW_BYTES: u32 = 2 * 1024 * 1024;
const H2_INITIAL_CONN_WINDOW_BYTES: u32 = 4 * 1024 * 1024;

struct ShardedClient {
    anchors: Vec<rustls::pki_types::TrustAnchor<'static>>,
    shards: Vec<PooledClient>,
    in_flight: AtomicUsize,
    rr: AtomicUsize,
}

struct InFlightGuard<'a> {
    counter: &'a AtomicUsize,
}

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        self.counter.fetch_sub(1, Ordering::Release);
    }
}

impl ShardedClient {
    fn acquire_shard(&self) -> (&PooledClient, InFlightGuard<'_>) {
        let active = self.in_flight.fetch_add(1, Ordering::AcqRel) + 1;
        let guard = InFlightGuard {
            counter: &self.in_flight,
        };
        let shard = if active <= 1 || self.shards.len() <= 1 {
            &self.shards[0]
        } else {
            let spread = active.min(self.shards.len());
            let idx = self.rr.fetch_add(1, Ordering::Relaxed) % spread;
            &self.shards[idx]
        };
        (shard, guard)
    }
}

static RUNTIME: OnceLock<Result<Runtime, String>> = OnceLock::new();

#[derive(Hash, PartialEq, Eq)]
struct ClientKey {
    tls: TlsClientOptions,
    proxy: Option<String>,
    connect_timeout_ms: u64,
    h2: String,
    pool_key: Option<String>,
}

#[derive(Default)]
struct ClientPool {
    generation: u64,
    clients: HashMap<ClientKey, Arc<ShardedClient>>,
}

impl ClientPool {
    fn clear(&mut self) {
        self.generation = self.generation.wrapping_add(1);
        self.clients.clear();
    }

    fn publish(
        &mut self,
        generation: u64,
        key: ClientKey,
        client: Arc<ShardedClient>,
    ) -> Arc<ShardedClient> {
        if self.generation == generation {
            if let Some(existing) = self.clients.get(&key)
                && existing.anchors == client.anchors
            {
                return Arc::clone(existing);
            }
            self.clients.insert(key, Arc::clone(&client));
        }
        client
    }
}

static CLIENT_POOL: OnceLock<RwLock<ClientPool>> = OnceLock::new();

pub fn shared_runtime() -> Result<&'static Runtime, BridgeError> {
    let res = RUNTIME.get_or_init(|| {
        let workers = std::env::var("TKY_TLS_WORKERS")
            .ok()
            .and_then(|v| v.parse::<usize>().ok())
            .map(|n| n.clamp(1, 32))
            .unwrap_or_else(|| {
                std::thread::available_parallelism()
                    .map(|n| n.get().clamp(2, 4))
                    .unwrap_or(2)
            });
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(workers)
            .enable_all()
            .build()
            .map_err(|e| format!("failed initializing tokio runtime: {e}"))
    });
    res.as_ref()
        .map_err(|msg| BridgeError::new(ErrorKind::ConnectionFailed, msg.clone()))
}

fn configured_h2_client_shards() -> usize {
    std::env::var("TKY_TLS_H2_SHARDS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .map(|n| n.clamp(1, 64))
        .unwrap_or(H2_CLIENT_SHARDS)
}

fn client_pool() -> &'static RwLock<ClientPool> {
    CLIENT_POOL.get_or_init(RwLock::default)
}

pub fn clear_client_pool() -> Result<(), BridgeError> {
    let mut guard = client_pool()
        .write()
        .map_err(|_| BridgeError::new(ErrorKind::ConnectionFailed, "client pool lock poisoned"))?;
    guard.clear();
    Ok(())
}

fn build_single_client(
    connector: TlsProxyConnector,
    h2_cfg: &Http2HardeningConfig,
) -> PooledClient {
    let mut builder = Client::builder(TokioExecutor::new());
    builder
        .pool_timer(TokioTimer::new())
        .timer(TokioTimer::new())
        .pool_idle_timeout(Duration::from_secs(90))
        .pool_max_idle_per_host(128)
        .http1_max_headers(h2_cfg.max_header_count as usize)
        .http2_max_header_list_size(h2_cfg.max_header_list_size)
        .http2_header_table_size(h2_cfg.max_dynamic_table_size)
        .http2_max_concurrent_streams(h2_cfg.max_concurrent_streams)
        .http2_max_concurrent_reset_streams(h2_cfg.max_reset_streams_per_window as usize)
        .http2_max_local_error_reset_streams(h2_cfg.max_reset_streams_per_window as usize)
        .http2_max_pending_accept_reset_streams(h2_cfg.max_reset_streams_per_window as usize)
        .http2_initial_stream_window_size(Some(H2_INITIAL_STREAM_WINDOW_BYTES))
        .http2_initial_connection_window_size(Some(H2_INITIAL_CONN_WINDOW_BYTES))
        .http2_adaptive_window(true);
    builder.build(connector)
}

fn get_or_build_client(
    tls_opts: &TlsClientOptions,
    proxy: Option<&ResolvedProxy>,
    connect_timeout_ms: u64,
    h2_cfg: &Http2HardeningConfig,
    pool_key: Option<&str>,
) -> Result<Arc<ShardedClient>, BridgeError> {
    let key = ClientKey {
        tls: tls_opts.clone(),
        proxy: proxy.map(|proxy| proxy.cache_key().to_owned()),
        connect_timeout_ms,
        h2: h2_cfg.cache_key(),
        pool_key: pool_key.map(str::to_owned),
    };
    let (generation, cached) = {
        let guard = client_pool().read().map_err(|_| {
            BridgeError::new(ErrorKind::ConnectionFailed, "client pool lock poisoned")
        })?;
        (guard.generation, guard.clients.get(&key).cloned())
    };
    // Resolve mutable files and platform anchors outside the lock. Compare
    // exactly the same snapshot that will be installed in the connector.
    let roots = build_root_store(tls_opts)?;
    if let Some(existing) = cached
        && existing.anchors == roots.roots
    {
        return Ok(existing);
    }
    let tls_cfg = client_config_with_roots(tls_opts, roots.clone())?;
    let connector = TlsProxyConnector {
        tls_connector: TlsConnector::from(tls_cfg),
        proxy: proxy.cloned(),
        connect_timeout: Duration::from_millis(connect_timeout_ms.max(1)),
    };
    let shard_count = configured_h2_client_shards();
    let mut shards = Vec::with_capacity(shard_count);
    for _ in 0..shard_count {
        shards.push(build_single_client(connector.clone(), h2_cfg));
    }
    let entry = Arc::new(ShardedClient {
        anchors: roots.roots,
        shards,
        in_flight: AtomicUsize::new(0),
        rr: AtomicUsize::new(0),
    });
    let mut guard = client_pool()
        .write()
        .map_err(|_| BridgeError::new(ErrorKind::ConnectionFailed, "client pool lock poisoned"))?;
    Ok(guard.publish(generation, key, entry))
}

fn classify_hyper_error(err: &hyper_util::client::legacy::Error) -> BridgeError {
    let mut chain = String::new();
    let mut cur: Option<&(dyn std::error::Error + 'static)> = Some(err);
    let mut saw_timeout = false;
    while let Some(e) = cur {
        if !chain.is_empty() {
            chain.push_str(": ");
        }
        chain.push_str(&e.to_string());
        if let Some(io_err) = e.downcast_ref::<io::Error>()
            && io_err.kind() == io::ErrorKind::TimedOut
        {
            saw_timeout = true;
        }
        cur = e.source();
    }
    let lower = chain.to_ascii_lowercase();
    if saw_timeout || lower.contains("timed out") || lower.contains("timeout") {
        BridgeError::new(ErrorKind::Timeout, chain)
    } else if lower.contains("tls")
        || lower.contains("certificate")
        || lower.contains("invaliddata")
        || lower.contains("unknownissuer")
    {
        BridgeError::new(ErrorKind::TlsError, chain)
    } else if lower.contains("proxy") {
        BridgeError::new(ErrorKind::ProxyError, chain)
    } else {
        BridgeError::new(ErrorKind::ConnectionFailed, chain)
    }
}

fn http_version_code(version: Version) -> u8 {
    if version == Version::HTTP_2 {
        2
    } else if version == Version::HTTP_3 {
        3
    } else {
        1
    }
}

fn version_code_to_str(code: u8) -> &'static str {
    match code {
        2 => "HTTP/2",
        3 => "HTTP/3",
        _ => "HTTP/1.1",
    }
}

fn copy_response_headers_vec(headers: &HeaderMap) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::with_capacity(headers.len());
    for (name, val) in headers {
        let key = name.as_str().to_ascii_lowercase();
        let v = String::from_utf8_lossy(val.as_bytes()).into_owned();
        if let Some((_, existing)) = out.iter_mut().find(|(k, _)| k == &key) {
            existing.push_str(", ");
            existing.push_str(&v);
        } else {
            out.push((key, v));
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

fn ensure_host_header(headers: &mut HeaderMap, origin: &Origin) {
    if headers.contains_key(http::header::HOST) {
        return;
    }
    let is_default = (origin.scheme() == "http" && origin.port() == 80)
        || (origin.scheme() == "https" && origin.port() == 443);
    let val = if is_default {
        origin.host().to_string()
    } else {
        format!("{}:{}", origin.host(), origin.port())
    };
    if let Ok(hv) = HeaderValue::from_str(&val) {
        headers.insert(http::header::HOST, hv);
    }
}

struct SendParams {
    connect_timeout_ms: u64,
    max_redirects: u32,
    max_response_body_bytes: usize,
    tls_opts: TlsClientOptions,
    proxy_opts: ProxyOptions,
    h2_cfg: Http2HardeningConfig,
    pool_key: Option<String>,
}

pub fn execute_http_send_raw(req: HttpSendRequest) -> Result<RawHttpSendResponse, BridgeError> {
    if req.connect_timeout_ms == 0 || req.total_timeout_ms == 0 {
        return Err(BridgeError::new(
            ErrorKind::InvalidInput,
            "timeouts must be positive milliseconds",
        ));
    }
    if req.max_response_body_bytes == 0 {
        return Err(BridgeError::new(
            ErrorKind::InvalidInput,
            "max_response_body_bytes must be positive",
        ));
    }
    let h2_cfg = req.h2_config.clone().unwrap_or_default();
    h2_cfg.validate()?;

    let initial_url = ValidatedUrl::parse(&req.url)?;
    let initial_method = parse_http_method(&req.method)?;
    let initial_headers = validate_header_map(&req.headers)?;
    let params = SendParams {
        connect_timeout_ms: req.connect_timeout_ms,
        max_redirects: req.max_redirects,
        max_response_body_bytes: req.max_response_body_bytes,
        tls_opts: TlsClientOptions {
            ca_cert_pem: req.ca_cert_pem,
            ssl_cert_file: req.ssl_cert_file,
            ssl_cert_dir: req.ssl_cert_dir,
            allow_http2: req.allow_http2,
        },
        proxy_opts: ProxyOptions {
            http_proxy: req.http_proxy,
            https_proxy: req.https_proxy,
            no_proxy: req.no_proxy,
            ignore_env_proxy: req.ignore_env_proxy,
        },
        h2_cfg,
        pool_key: req.pool_key,
    };

    let rt = shared_runtime()?;
    let total_timeout = Duration::from_millis(req.total_timeout_ms);
    rt.block_on(async move {
        tokio::time::timeout(
            total_timeout,
            send_with_redirects(
                initial_url,
                initial_method,
                initial_headers,
                req.body,
                params,
            ),
        )
        .await
        .map_err(|_| BridgeError::new(ErrorKind::Timeout, "total HTTP request timeout exceeded"))?
    })
}

pub fn execute_http_send(req: HttpSendRequest) -> Result<HttpSendResponse, BridgeError> {
    let raw = execute_http_send_raw(req)?;
    Ok(HttpSendResponse {
        ok: true,
        status: raw.status,
        http_version: version_code_to_str(raw.http_version_code).to_string(),
        final_url: raw.final_url,
        redirect_count: raw.redirect_count,
        headers: headers_vec_to_btree(raw.headers),
        body: String::from_utf8_lossy(&raw.body).into_owned(),
    })
}

async fn send_with_redirects(
    mut current_url: ValidatedUrl,
    mut method: Method,
    mut headers: HeaderMap,
    mut body: String,
    params: SendParams,
) -> Result<RawHttpSendResponse, BridgeError> {
    let SendParams {
        connect_timeout_ms,
        max_redirects,
        max_response_body_bytes,
        tls_opts,
        proxy_opts,
        h2_cfg,
        pool_key,
    } = params;
    let mut redirect_count: u32 = 0;

    loop {
        let origin = current_url.origin()?;
        let proxy = resolve_proxy_for_origin(&proxy_opts, &origin)?;
        let pool_entry = get_or_build_client(
            &tls_opts,
            proxy.as_ref(),
            connect_timeout_ms,
            &h2_cfg,
            pool_key.as_deref(),
        )?;
        let (client, _in_flight_guard) = pool_entry.acquire_shard();
        let uri: Uri = current_url
            .as_str()
            .parse()
            .map_err(|e| BridgeError::new(ErrorKind::InvalidUrl, format!("invalid URI: {e}")))?;

        let no_redir_fast = max_redirects == 0;
        let mut req_headers = if no_redir_fast {
            std::mem::take(&mut headers)
        } else {
            headers.clone()
        };
        ensure_host_header(&mut req_headers, &origin);
        if !current_url.is_https()
            && let Some(ref p) = proxy
            && let Some(auth) = p.auth_header()
            && let Ok(hv) = HeaderValue::from_str(auth)
        {
            req_headers.insert(http::header::PROXY_AUTHORIZATION, hv);
        }
        if !body.is_empty() && !req_headers.contains_key(http::header::CONTENT_LENGTH) {
            let len_str = body.len().to_string();
            if let Ok(hv) = HeaderValue::from_str(&len_str) {
                req_headers.insert(HeaderName::from_static("content-length"), hv);
            }
        }

        let req_body = if body.is_empty() {
            Bytes::new()
        } else if no_redir_fast {
            Bytes::from(std::mem::take(&mut body).into_bytes())
        } else {
            Bytes::from(body.as_bytes().to_vec())
        };
        let req_method = method.clone();
        let mut builder = Request::builder().method(req_method).uri(uri);
        if let Some(hmap) = builder.headers_mut() {
            *hmap = req_headers;
        }
        let http_req = builder.body(Full::new(req_body)).map_err(|e| {
            BridgeError::new(
                ErrorKind::InvalidInput,
                format!("request build failed: {e}"),
            )
        })?;

        let resp = client
            .request(http_req)
            .await
            .map_err(|e| classify_hyper_error(&e))?;
        let status = resp.status();
        let http_version_code = http_version_code(resp.version());
        let resp_headers = copy_response_headers_vec(resp.headers());

        if is_redirect_status(status)
            && let Some(loc_val) = resp.headers().get(http::header::LOCATION)
        {
            let loc = loc_val.to_str().map_err(|_| {
                BridgeError::new(ErrorKind::BadResponse, "invalid Location header bytes")
            })?;
            if redirect_count >= max_redirects {
                return Err(BridgeError::with_status(
                    ErrorKind::RedirectLimit,
                    status.as_u16(),
                    format!("exceeded max_redirects ({max_redirects})"),
                ));
            }
            let next_url = current_url.resolve_redirect(loc)?;
            let next_origin = next_url.origin()?;
            let _ = strip_sensitive_headers_on_cross_origin(&mut headers, &origin, &next_origin);
            headers.remove(http::header::HOST);
            let (next_method, next_body) =
                apply_redirect_method_and_body(status, method, body, &mut headers);
            current_url = next_url;
            method = next_method;
            body = next_body;
            redirect_count = redirect_count.saturating_add(1);
            continue;
        }

        // Stream response body frame-by-frame to enforce max_response_body_bytes immediately.
        let mut incoming = resp.into_body();
        let mut collected = Vec::new();
        while let Some(frame_res) = incoming.frame().await {
            let frame = frame_res.map_err(|e| {
                BridgeError::new(
                    ErrorKind::BadResponse,
                    format!("failed reading response body chunk: {e}"),
                )
            })?;
            if let Ok(chunk) = frame.into_data() {
                if collected.len().saturating_add(chunk.len()) > max_response_body_bytes {
                    return Err(BridgeError::with_status(
                        ErrorKind::BodyTooLarge,
                        status.as_u16(),
                        format!(
                            "response body exceeded max_response_body_bytes ({max_response_body_bytes})"
                        ),
                    ));
                }
                collected.extend_from_slice(&chunk);
            }
        }
        return Ok(RawHttpSendResponse {
            status: status.as_u16(),
            http_version_code,
            final_url: current_url.as_str().to_string(),
            redirect_count,
            headers: resp_headers,
            body: collected,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::server::generate_loopback_ca_and_cert;

    #[test]
    fn pool_rechecks_the_trust_store_on_each_lookup() {
        let dir = std::env::temp_dir().join(format!(
            "tky-roots-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&dir).unwrap();
        let file = dir.join("ca.pem");
        let first = generate_loopback_ca_and_cert("localhost").unwrap();
        let second = generate_loopback_ca_and_cert("localhost").unwrap();
        let options = TlsClientOptions {
            ssl_cert_file: Some(file.to_str().unwrap().to_owned()),
            ssl_cert_dir: Some(dir.to_str().unwrap().to_owned()),
            ..Default::default()
        };
        let get =
            || get_or_build_client(&options, None, 1000, &Http2HardeningConfig::default(), None);
        std::fs::write(&file, first.ca_cert_pem).unwrap();
        let original = get().unwrap();
        assert!(Arc::ptr_eq(&original, &get().unwrap()));
        std::fs::write(&file, second.ca_cert_pem).unwrap();
        let rotated = get().unwrap();
        assert_ne!(original.anchors, rotated.anchors);
        std::fs::remove_file(file).unwrap();
        assert!(get().is_err());
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn pool_clear_discards_late_publication() {
        let mut pool = ClientPool::default();
        let generation = pool.generation;
        let key = ClientKey {
            tls: TlsClientOptions::default(),
            proxy: None,
            connect_timeout_ms: 1000,
            h2: Http2HardeningConfig::default().cache_key(),
            pool_key: None,
        };
        let client = Arc::new(ShardedClient {
            anchors: Vec::new(),
            shards: Vec::new(),
            in_flight: AtomicUsize::new(0),
            rr: AtomicUsize::new(0),
        });
        pool.clear();
        pool.publish(generation, key, client);
        assert!(pool.clients.is_empty());
    }
}
