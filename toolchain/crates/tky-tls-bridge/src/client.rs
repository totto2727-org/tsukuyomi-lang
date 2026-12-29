use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, OnceLock, RwLock};
use std::time::Duration;

use http::{HeaderMap, HeaderName, Method, Version};
use reqwest::{Client, NoProxy, Proxy, redirect};
use rustls::pki_types::TrustAnchor;
use tokio::runtime::Runtime;
use url::Url;

use crate::h2_guard::Http2HardeningConfig;
use crate::security::{
    BridgeError, ErrorKind, is_valid_http_url, parse_http_method, validate_header_map, validate_url,
};
use crate::tls_roots::{TlsClientOptions, build_client_config, build_root_store};

const DEFAULT_H2_CLIENT_SHARDS: usize = 8;
const DEFAULT_H2_STREAMS_PER_SHARD: usize = 32;
const H2_INITIAL_STREAM_WINDOW_BYTES: u32 = 2 * 1024 * 1024;
const H2_INITIAL_CONN_WINDOW_BYTES: u32 = 4 * 1024 * 1024;
const HTTP_PROXY_KEYS: &[&str] = &["HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"];
const HTTPS_PROXY_KEYS: &[&str] = &["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"];
const PROXY_SIG_KEYS: &[&str] = &[
    "HTTP_PROXY",
    "http_proxy",
    "HTTPS_PROXY",
    "https_proxy",
    "ALL_PROXY",
    "all_proxy",
    "NO_PROXY",
    "no_proxy",
];

fn err(kind: ErrorKind, msg: impl Into<String>) -> BridgeError {
    BridgeError::new(kind, msg)
}

#[derive(Debug, Clone)]
pub struct HttpSendRequest {
    pub method: String,
    pub url: String,
    pub headers: BTreeMap<String, String>,
    pub body: String,
    pub connect_timeout_ms: u64,
    pub total_timeout_ms: u64,
    pub max_redirects: u32,
    pub max_response_body_bytes: usize,
    pub allow_http2: bool,
    pub ca_cert_pem: Option<String>,
    pub ssl_cert_file: Option<String>,
    pub ssl_cert_dir: Option<String>,
    pub http_proxy: Option<String>,
    pub https_proxy: Option<String>,
    pub no_proxy: Option<String>,
    pub ignore_env_proxy: bool,
    pub pool_key: Option<String>,
    pub h2_config: Option<Http2HardeningConfig>,
    pub crl_pems: Vec<String>,
    pub crl_only_end_entity: bool,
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

#[derive(Clone)]
struct ProxySpec {
    http_url: Option<String>,
    https_url: Option<String>,
    no_proxy: Option<NoProxy>,
    disable_proxy: bool,
}

impl ProxySpec {
    fn from_request(req: &HttpSendRequest) -> Result<Self, BridgeError> {
        let exp_http = trimmed_opt(&req.http_proxy);
        let exp_https = trimmed_opt(&req.https_proxy);
        let exp_no_proxy = trimmed_opt(&req.no_proxy);
        if req.ignore_env_proxy && exp_http.is_none() && exp_https.is_none() {
            return Ok(Self {
                http_url: None,
                https_url: None,
                no_proxy: None,
                disable_proxy: true,
            });
        }
        let use_env = !req.ignore_env_proxy;
        let env_http = use_env.then(|| read_env_proxy(HTTP_PROXY_KEYS)).flatten();
        let env_https = use_env.then(|| read_env_proxy(HTTPS_PROXY_KEYS)).flatten();
        let http_raw = exp_http.or(env_http.as_deref());
        let https_raw = exp_https.or(env_https.as_deref());
        if http_raw.is_none() && https_raw.is_none() {
            return Ok(Self {
                http_url: None,
                https_url: None,
                no_proxy: None,
                disable_proxy: exp_no_proxy.is_some(),
            });
        }
        let no_proxy = exp_no_proxy
            .and_then(NoProxy::from_string)
            .or_else(|| use_env.then(NoProxy::from_env).flatten());
        Ok(Self {
            http_url: http_raw.map(|u| validate_proxy(u, false)).transpose()?,
            https_url: https_raw.map(|u| validate_proxy(u, true)).transpose()?,
            no_proxy,
            disable_proxy: false,
        })
    }

    fn apply(
        &self,
        mut builder: reqwest::ClientBuilder,
    ) -> Result<reqwest::ClientBuilder, BridgeError> {
        builder = builder.no_proxy();
        if self.disable_proxy {
            return Ok(builder);
        }
        for (url, is_https) in [(&self.http_url, false), (&self.https_url, true)] {
            if let Some(u) = url.as_deref() {
                builder = builder.proxy(build_proxy(u, is_https, self.no_proxy.clone())?);
            }
        }
        Ok(builder)
    }
}

struct ShardTemplate {
    tls_cfg: Arc<rustls::ClientConfig>,
    allow_http2: bool,
    connect_timeout_ms: u64,
    h2_max_header_count: usize,
    h2_max_header_list_size: u32,
    proxy: ProxySpec,
}

impl ShardTemplate {
    fn build(&self) -> Result<Client, BridgeError> {
        let mut builder = Client::builder()
            .tls_backend_preconfigured((*self.tls_cfg).clone())
            .connect_timeout(Duration::from_millis(self.connect_timeout_ms.max(1)))
            .pool_idle_timeout(Duration::from_secs(90))
            .pool_max_idle_per_host(128)
            .tcp_nodelay(true)
            .referer(false)
            .http1_max_headers(self.h2_max_header_count)
            .http2_max_header_list_size(self.h2_max_header_list_size)
            .http2_initial_stream_window_size(Some(H2_INITIAL_STREAM_WINDOW_BYTES))
            .http2_initial_connection_window_size(Some(H2_INITIAL_CONN_WINDOW_BYTES))
            .http2_adaptive_window(true)
            .redirect(redirect::Policy::none());
        if !self.allow_http2 {
            builder = builder.http1_only();
        }
        self.proxy.apply(builder)?.build().map_err(|e| {
            err(
                ErrorKind::ConnectionFailed,
                format!("client build failed: {e}"),
            )
        })
    }
}

pub(crate) struct InFlightGuard<'a>(&'a AtomicUsize);

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::Release);
    }
}

pub(crate) struct ShardedClient {
    pub(crate) anchors: Vec<TrustAnchor<'static>>,
    template: ShardTemplate,
    shards: Vec<OnceLock<Client>>,
    streams_per_shard: usize,
    in_flight: AtomicUsize,
    rr: AtomicUsize,
}

impl ShardedClient {
    fn new(
        anchors: Vec<TrustAnchor<'static>>,
        template: ShardTemplate,
        max_shards: usize,
        streams_per_shard: usize,
    ) -> Self {
        Self {
            anchors,
            template,
            shards: (0..max_shards.max(1)).map(|_| OnceLock::new()).collect(),
            streams_per_shard: streams_per_shard.max(1),
            in_flight: AtomicUsize::new(0),
            rr: AtomicUsize::new(1),
        }
    }

    fn shard(&self, idx: usize) -> Result<&Client, BridgeError> {
        let slot = &self.shards[idx];
        if let Some(c) = slot.get() {
            return Ok(c);
        }
        let built = self.template.build()?;
        Ok(slot.get_or_init(|| built))
    }

    fn acquire_idx(&self) -> (usize, InFlightGuard<'_>) {
        let active = self.in_flight.fetch_add(1, Ordering::AcqRel) + 1;
        let guard = InFlightGuard(&self.in_flight);
        let spread = ((active - 1) / self.streams_per_shard + 1).min(self.shards.len());
        let idx = if spread <= 1 {
            0
        } else {
            self.rr.fetch_add(1, Ordering::Relaxed) % spread
        };
        (idx, guard)
    }

    fn acquire_shard(&self) -> Result<(&Client, InFlightGuard<'_>), BridgeError> {
        let (idx, guard) = self.acquire_idx();
        Ok((self.shard(idx)?, guard))
    }

    #[cfg(test)]
    pub(crate) fn shard_is_init(&self, idx: usize) -> bool {
        self.shards[idx].get().is_some()
    }

    #[cfg(test)]
    pub(crate) fn initialized_shard_count(&self) -> usize {
        self.shards.iter().filter(|s| s.get().is_some()).count()
    }

    #[cfg(test)]
    pub(crate) fn max_shards(&self) -> usize {
        self.shards.len()
    }

    #[cfg(test)]
    pub(crate) fn streams_per_shard(&self) -> usize {
        self.streams_per_shard
    }

    #[cfg(test)]
    pub(crate) fn test_acquire_shard(&self) -> Result<(usize, InFlightGuard<'_>), BridgeError> {
        let (idx, guard) = self.acquire_idx();
        let _ = self.shard(idx)?;
        Ok((idx, guard))
    }
}

#[derive(Hash, PartialEq, Eq)]
struct ClientKey {
    tls: TlsClientOptions,
    http_proxy: Option<String>,
    https_proxy: Option<String>,
    no_proxy: Option<String>,
    ignore_env_proxy: bool,
    env_proxy_sig: Option<String>,
    connect_timeout_ms: u64,
    h2: String,
    pool_key: Option<String>,
    max_shards: usize,
    streams_per_shard: usize,
}

#[derive(Default)]
pub(crate) struct ClientPool {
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

static RUNTIME: OnceLock<Result<Runtime, String>> = OnceLock::new();
static CLIENT_POOL: OnceLock<RwLock<ClientPool>> = OnceLock::new();

pub fn shared_runtime() -> Result<&'static Runtime, BridgeError> {
    RUNTIME
        .get_or_init(|| {
            let workers = env_usize("TKY_TLS_WORKERS", 1, 64).unwrap_or_else(|| {
                std::thread::available_parallelism()
                    .map(|n| n.get().clamp(2, 64))
                    .unwrap_or(2)
            });
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(workers)
                .enable_all()
                .build()
                .map_err(|e| format!("failed initializing tokio runtime: {e}"))
        })
        .as_ref()
        .map_err(|msg| err(ErrorKind::ConnectionFailed, msg.clone()))
}

fn env_usize(name: &str, min: usize, max: usize) -> Option<usize> {
    std::env::var(name)
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .map(|n| n.clamp(min, max))
}

fn default_sharding() -> (usize, usize) {
    (
        env_usize("TKY_TLS_H2_SHARDS", 1, 64).unwrap_or(DEFAULT_H2_CLIENT_SHARDS),
        env_usize("TKY_TLS_H2_STREAMS_PER_SHARD", 1, 1024).unwrap_or(DEFAULT_H2_STREAMS_PER_SHARD),
    )
}

fn trimmed_opt(raw: &Option<String>) -> Option<&str> {
    raw.as_deref().map(str::trim).filter(|s| !s.is_empty())
}

fn pool_err() -> BridgeError {
    err(ErrorKind::ConnectionFailed, "client pool lock poisoned")
}

pub fn clear_client_pool() -> Result<(), BridgeError> {
    CLIENT_POOL
        .get_or_init(RwLock::default)
        .write()
        .map_err(|_| pool_err())?
        .clear();
    Ok(())
}

fn read_env_proxy(keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|k| {
        std::env::var(k)
            .ok()
            .map(|v| v.trim().to_owned())
            .filter(|v| !v.is_empty())
    })
}

fn env_proxy_signature() -> String {
    PROXY_SIG_KEYS
        .iter()
        .map(|k| std::env::var(k).unwrap_or_default())
        .collect::<Vec<_>>()
        .join("|")
}

fn validate_proxy(raw: &str, is_https: bool) -> Result<String, BridgeError> {
    let url = validate_url(raw.trim())
        .map(|u| u.to_string())
        .map_err(|e| {
            err(
                ErrorKind::ProxyError,
                format!("invalid proxy URL: {}", e.message()),
            )
        })?;
    let _ = build_proxy(&url, is_https, None)?;
    Ok(url)
}

fn build_proxy(url: &str, is_https: bool, no_proxy: Option<NoProxy>) -> Result<Proxy, BridgeError> {
    let proxy = if is_https {
        Proxy::https(url)
    } else {
        Proxy::http(url)
    }
    .map_err(|e| err(ErrorKind::ProxyError, format!("invalid proxy URL: {e}")))?;
    Ok(proxy.no_proxy(no_proxy))
}

fn is_same_origin(a: &Url, b: &Url) -> bool {
    if a.scheme() != b.scheme() || a.port_or_known_default() != b.port_or_known_default() {
        return false;
    }
    match (a.host_str(), b.host_str()) {
        (Some(ha), Some(hb)) => ha.eq_ignore_ascii_case(hb),
        _ => false,
    }
}

fn is_cross_origin_safe_header(name: &HeaderName, has_body: bool) -> bool {
    let lower = name.as_str();
    matches!(
        lower,
        "accept"
            | "accept-encoding"
            | "accept-language"
            | "cache-control"
            | "if-modified-since"
            | "if-none-match"
            | "pragma"
            | "range"
            | "user-agent"
    ) || (has_body && matches!(lower, "content-type" | "content-encoding"))
}

fn rebuild_redirect_headers(
    prev: &HeaderMap,
    same_origin: bool,
    body_cleared: bool,
    has_body: bool,
) -> HeaderMap {
    let mut next = HeaderMap::new();
    for (name, value) in prev {
        let lower = name.as_str();
        let keep = if same_origin {
            lower != "host"
                && (!body_cleared
                    || !matches!(
                        lower,
                        "content-length" | "content-type" | "content-encoding" | "transfer-encoding"
                    ))
        } else {
            is_cross_origin_safe_header(name, has_body)
        };
        if keep {
            next.append(name.clone(), value.clone());
        }
    }
    next
}

fn make_client_key(
    req: &HttpSendRequest,
    tls_opts: &TlsClientOptions,
    h2_cfg: &Http2HardeningConfig,
    max_shards: usize,
    streams_per_shard: usize,
) -> ClientKey {
    ClientKey {
        tls: tls_opts.clone(),
        http_proxy: trimmed_opt(&req.http_proxy).map(str::to_owned),
        https_proxy: trimmed_opt(&req.https_proxy).map(str::to_owned),
        no_proxy: trimmed_opt(&req.no_proxy).map(str::to_owned),
        ignore_env_proxy: req.ignore_env_proxy,
        env_proxy_sig: (!req.ignore_env_proxy).then(env_proxy_signature),
        connect_timeout_ms: req.connect_timeout_ms,
        h2: h2_cfg.cache_key(),
        pool_key: req.pool_key.clone(),
        max_shards,
        streams_per_shard,
    }
}

fn get_or_build_client_with_sharding(
    req: &HttpSendRequest,
    tls_opts: &TlsClientOptions,
    h2_cfg: &Http2HardeningConfig,
    max_shards: usize,
    streams_per_shard: usize,
) -> Result<Arc<ShardedClient>, BridgeError> {
    let pool = CLIENT_POOL.get_or_init(RwLock::default);
    let key = make_client_key(req, tls_opts, h2_cfg, max_shards, streams_per_shard);
    let (generation, cached) = {
        let guard = pool.read().map_err(|_| pool_err())?;
        (guard.generation, guard.clients.get(&key).cloned())
    };
    let roots = build_root_store(tls_opts)?;
    if let Some(existing) = cached
        && existing.anchors == roots.roots
    {
        return Ok(existing);
    }
    let template = ShardTemplate {
        tls_cfg: Arc::new(build_client_config(tls_opts, roots.clone())?),
        allow_http2: tls_opts.allow_http2,
        connect_timeout_ms: req.connect_timeout_ms,
        h2_max_header_count: h2_cfg.max_header_count as usize,
        h2_max_header_list_size: h2_cfg.max_header_list_size,
        proxy: ProxySpec::from_request(req)?,
    };
    let entry = Arc::new(ShardedClient::new(
        roots.roots,
        template,
        max_shards,
        streams_per_shard,
    ));
    Ok(pool
        .write()
        .map_err(|_| pool_err())?
        .publish(generation, key, entry))
}

fn classify_reqwest_error(err_val: &reqwest::Error) -> BridgeError {
    let mut parts = vec![err_val.to_string()];
    let mut cur: Option<&(dyn std::error::Error + 'static)> = std::error::Error::source(err_val);
    while let Some(e) = cur {
        parts.push(e.to_string());
        cur = e.source();
    }
    let msg = parts.join(": ");
    let lower = msg.to_ascii_lowercase();
    let kind = if err_val.is_timeout() || lower.contains("timed out") || lower.contains("timeout") {
        ErrorKind::Timeout
    } else if err_val.is_redirect() {
        ErrorKind::RedirectLimit
    } else if [
        "tls",
        "certificate",
        "unknownissuer",
        "invalid peer",
        "invaliddata",
    ]
    .iter()
    .any(|needle| lower.contains(needle))
    {
        ErrorKind::TlsError
    } else if lower.contains("proxy") {
        ErrorKind::ProxyError
    } else {
        ErrorKind::ConnectionFailed
    };
    err(kind, msg)
}

fn http_version_code(version: Version) -> u8 {
    match version {
        Version::HTTP_2 => 2,
        Version::HTTP_3 => 3,
        _ => 1,
    }
}

pub fn execute_http_send_raw(req: HttpSendRequest) -> Result<RawHttpSendResponse, BridgeError> {
    let (max_shards, streams_per_shard) = default_sharding();
    execute_http_send_with_sharding(req, max_shards, streams_per_shard)
}

fn execute_http_send_with_sharding(
    req: HttpSendRequest,
    max_shards: usize,
    streams_per_shard: usize,
) -> Result<RawHttpSendResponse, BridgeError> {
    if req.connect_timeout_ms == 0 || req.total_timeout_ms == 0 {
        return Err(err(
            ErrorKind::InvalidInput,
            "timeouts must be positive milliseconds",
        ));
    }
    if req.max_response_body_bytes == 0 {
        return Err(err(
            ErrorKind::InvalidInput,
            "max_response_body_bytes must be positive",
        ));
    }
    let h2_cfg = req.h2_config.clone().unwrap_or_default();
    h2_cfg.validate()?;
    let url = validate_url(&req.url)?;
    let method = parse_http_method(&req.method)?;
    let headers = validate_header_map(&req.headers)?;
    let tls_opts = TlsClientOptions {
        ca_cert_pem: req.ca_cert_pem.clone(),
        ssl_cert_file: req.ssl_cert_file.clone(),
        ssl_cert_dir: req.ssl_cert_dir.clone(),
        allow_http2: req.allow_http2,
        crl_pems: req.crl_pems.clone(),
        crl_only_end_entity: req.crl_only_end_entity,
    };
    let pool_entry =
        get_or_build_client_with_sharding(&req, &tls_opts, &h2_cfg, max_shards, streams_per_shard)?;
    let (max_body, max_redirects) = (req.max_response_body_bytes, req.max_redirects);
    let (total_timeout, mut current_body) = (Duration::from_millis(req.total_timeout_ms), req.body);
    let (mut current_method, mut current_url, mut current_headers) = (method, url, headers);
    shared_runtime()?.block_on(async move {
        let (client, _guard) = pool_entry.acquire_shard()?;
        let fut = async move {
            let mut redirect_count: u32 = 0;
            loop {
                let mut rb = client
                    .request(current_method.clone(), current_url.clone())
                    .headers(current_headers.clone());
                if !current_body.is_empty() {
                    rb = rb.body(current_body.clone());
                }
                let mut resp = rb.send().await.map_err(|e| classify_reqwest_error(&e))?;
                let status = resp.status();
                if matches!(status.as_u16(), 301 | 302 | 303 | 307 | 308)
                    && let Some(loc_hdr) = resp.headers().get(http::header::LOCATION)
                {
                    let loc = loc_hdr.to_str().map_err(|_| {
                        BridgeError::with_status(
                            ErrorKind::InvalidUrl,
                            status.as_u16(),
                            "redirect Location header is not valid ASCII",
                        )
                    })?;
                    let next_url = current_url.join(loc.trim()).map_err(|e| {
                        BridgeError::with_status(
                            ErrorKind::InvalidUrl,
                            status.as_u16(),
                            format!("invalid redirect URL: {e}"),
                        )
                    })?;
                    if !is_valid_http_url(&next_url) {
                        return Err(BridgeError::with_status(
                            ErrorKind::InvalidUrl,
                            status.as_u16(),
                            format!("disallowed redirect URL scheme: {}", next_url.scheme()),
                        ));
                    }
                    if current_url.scheme() == "https" && next_url.scheme() == "http" {
                        return Err(BridgeError::with_status(
                            ErrorKind::InvalidUrl,
                            status.as_u16(),
                            "disallowed HTTPS-to-HTTP redirect downgrade",
                        ));
                    }
                    if redirect_count >= max_redirects {
                        return Err(BridgeError::with_status(
                            ErrorKind::RedirectLimit,
                            status.as_u16(),
                            format!("exceeded max_redirects ({max_redirects})"),
                        ));
                    }
                    let same_origin = is_same_origin(&current_url, &next_url);
                    let had_body = !current_body.is_empty();
                    let switch_to_get = status.as_u16() == 303
                        || (matches!(status.as_u16(), 301 | 302) && current_method == Method::POST);
                    if switch_to_get {
                        current_method = Method::GET;
                        current_body.clear();
                    }
                    let body_cleared = had_body && current_body.is_empty();
                    current_headers = rebuild_redirect_headers(
                        &current_headers,
                        same_origin,
                        body_cleared,
                        !current_body.is_empty(),
                    );
                    redirect_count = redirect_count.saturating_add(1);
                    current_url = next_url;
                    drop(resp);
                    continue;
                }
                let final_url = current_url.as_str().to_owned();
                let resp_headers = crate::collect_headers(
                    resp.headers()
                        .iter()
                        .map(|(k, v)| (k.as_str(), v.as_bytes())),
                    false,
                );
                let mut collected = Vec::new();
                while let Some(chunk) = resp.chunk().await.map_err(|e| {
                    err(
                        ErrorKind::BadResponse,
                        format!("failed reading response body chunk: {e}"),
                    )
                })? {
                    if collected.len().saturating_add(chunk.len()) > max_body {
                        return Err(BridgeError::with_status(
                            ErrorKind::BodyTooLarge,
                            status.as_u16(),
                            format!("response body exceeded max_response_body_bytes ({max_body})"),
                        ));
                    }
                    collected.extend_from_slice(&chunk);
                }
                return Ok(RawHttpSendResponse {
                    status: status.as_u16(),
                    http_version_code: http_version_code(resp.version()),
                    final_url,
                    redirect_count,
                    headers: resp_headers,
                    body: collected,
                });
            }
        };
        tokio::time::timeout(total_timeout, fut)
            .await
            .map_err(|_| err(ErrorKind::Timeout, "total HTTP request timeout exceeded"))?
    })
}

#[cfg(test)]
pub(crate) fn test_get_or_build_client(
    req: &HttpSendRequest,
    tls_opts: &TlsClientOptions,
    h2_cfg: &Http2HardeningConfig,
) -> Result<Arc<ShardedClient>, BridgeError> {
    let (max_shards, streams_per_shard) = default_sharding();
    get_or_build_client_with_sharding(req, tls_opts, h2_cfg, max_shards, streams_per_shard)
}

#[cfg(test)]
pub(crate) fn test_get_or_build_client_with_sharding(
    req: &HttpSendRequest,
    tls_opts: &TlsClientOptions,
    h2_cfg: &Http2HardeningConfig,
    max_shards: usize,
    streams_per_shard: usize,
) -> Result<Arc<ShardedClient>, BridgeError> {
    get_or_build_client_with_sharding(req, tls_opts, h2_cfg, max_shards, streams_per_shard)
}

#[cfg(test)]
pub(crate) fn test_execute_http_send_with_sharding(
    req: HttpSendRequest,
    max_shards: usize,
    streams_per_shard: usize,
) -> Result<RawHttpSendResponse, BridgeError> {
    execute_http_send_with_sharding(req, max_shards, streams_per_shard)
}

#[cfg(test)]
pub(crate) fn test_pool_clear_ignores_late_publish() {
    let mut pool = ClientPool::default();
    let generation = pool.generation;
    let tls_opts = TlsClientOptions::default();
    let roots = build_root_store(&tls_opts).unwrap();
    let tls_cfg = Arc::new(build_client_config(&tls_opts, roots).unwrap());
    let req = HttpSendRequest {
        method: "GET".into(),
        url: "https://example.test/".into(),
        headers: BTreeMap::new(),
        body: String::new(),
        connect_timeout_ms: 1000,
        total_timeout_ms: 1000,
        max_redirects: 0,
        max_response_body_bytes: 1024,
        allow_http2: true,
        ca_cert_pem: None,
        ssl_cert_file: None,
        ssl_cert_dir: None,
        http_proxy: None,
        https_proxy: None,
        no_proxy: None,
        ignore_env_proxy: true,
        pool_key: None,
        h2_config: None,
        crl_pems: Vec::new(),
        crl_only_end_entity: false,
    };
    let key = make_client_key(&req, &tls_opts, &Http2HardeningConfig::default(), 1, 32);
    let template = ShardTemplate {
        tls_cfg,
        allow_http2: true,
        connect_timeout_ms: 1000,
        h2_max_header_count: 100,
        h2_max_header_list_size: 65_536,
        proxy: ProxySpec::from_request(&req).unwrap(),
    };
    let client = Arc::new(ShardedClient::new(Vec::new(), template, 1, 32));
    pool.clear();
    pool.publish(generation, key, client);
    assert!(pool.clients.is_empty());
}
