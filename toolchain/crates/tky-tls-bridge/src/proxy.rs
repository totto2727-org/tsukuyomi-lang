use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use http::Uri;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Notify;
use url::Url;

use crate::security::{BridgeError, ErrorKind, Origin};

#[derive(Debug, Clone, Default)]
pub struct ProxyOptions {
    pub http_proxy: Option<String>,
    pub https_proxy: Option<String>,
    pub no_proxy: Option<String>,
    pub ignore_env_proxy: bool,
}

#[derive(Debug, Clone)]
pub struct ResolvedProxy {
    host: String,
    port: u16,
    auth_header: Option<String>,
    raw_key: String,
}

impl ResolvedProxy {
    pub fn from_url(raw: &str) -> Result<Self, BridgeError> {
        let trimmed = raw.trim();
        let parsed = Url::parse(trimmed).map_err(|e| {
            BridgeError::new(ErrorKind::ProxyError, format!("invalid proxy URL: {e}"))
        })?;
        let origin = Origin::from_url(&parsed)
            .map_err(|err| BridgeError::new(ErrorKind::ProxyError, err.message()))?;
        let scheme = origin.scheme();
        let host = origin.host().to_owned();
        let port = origin.port();
        let auth_header = if !parsed.username().is_empty() || parsed.password().is_some() {
            let user = parsed.username();
            let pass = parsed.password().unwrap_or("");
            let creds = format!("{user}:{pass}");
            let encoded = BASE64_STANDARD.encode(creds.as_bytes());
            Some(format!("Basic {encoded}"))
        } else {
            None
        };
        let raw_key = format!(
            "{scheme}://{host}:{port}|auth={}",
            u8::from(!parsed.username().is_empty())
        );
        Ok(Self {
            host,
            port,
            auth_header,
            raw_key,
        })
    }

    pub fn host(&self) -> &str {
        &self.host
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    pub fn auth_header(&self) -> Option<&str> {
        self.auth_header.as_deref()
    }

    pub fn cache_key(&self) -> &str {
        &self.raw_key
    }
}

fn non_empty_trimmed(raw: &Option<String>) -> Option<&str> {
    raw.as_deref().map(str::trim).filter(|s| !s.is_empty())
}

fn read_env_non_empty(keys: &[&str]) -> Option<String> {
    for key in keys {
        if let Ok(val) = std::env::var(key) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

fn strip_ipv6_brackets(host: &str) -> &str {
    host.strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(host)
}

pub fn matches_no_proxy(no_proxy: &str, origin: &Origin) -> bool {
    let target_host = strip_ipv6_brackets(origin.host());
    let target_port = origin.port();
    for raw_entry in no_proxy.split(',') {
        let entry = raw_entry.trim().to_ascii_lowercase();
        if entry.is_empty() {
            continue;
        }
        if entry == "*" {
            return true;
        }
        let (pattern_host, pattern_port) = split_host_and_port(&entry);
        if let Some(p) = pattern_port
            && p != target_port
        {
            continue;
        }
        let clean_pat = strip_ipv6_brackets(pattern_host);
        if clean_pat.is_empty() {
            continue;
        }
        if let Some(suffix) = clean_pat.strip_prefix('.') {
            if target_host == suffix || target_host.ends_with(clean_pat) {
                return true;
            }
        } else if target_host == clean_pat {
            return true;
        } else if let Ok(target_ip) = target_host.parse::<IpAddr>()
            && let Ok(pat_ip) = clean_pat.parse::<IpAddr>()
            && target_ip == pat_ip
        {
            return true;
        } else if target_host
            .strip_suffix(clean_pat)
            .is_some_and(|prefix| prefix.ends_with('.'))
        {
            return true;
        }
    }
    false
}

fn split_host_and_port(entry: &str) -> (&str, Option<u16>) {
    if entry.starts_with('[') {
        if let Some(close) = entry.find(']') {
            let host = &entry[..=close];
            let rest = &entry[close + 1..];
            if let Some(port_str) = rest.strip_prefix(':') {
                return (host, port_str.parse::<u16>().ok());
            }
            return (host, None);
        }
        return (entry, None);
    }
    if entry.matches(':').count() == 1
        && let Some((h, p)) = entry.rsplit_once(':')
        && let Ok(port) = p.parse::<u16>()
    {
        return (h, Some(port));
    }
    (entry, None)
}

pub fn resolve_proxy_for_origin(
    opts: &ProxyOptions,
    origin: &Origin,
) -> Result<Option<ResolvedProxy>, BridgeError> {
    let env_no_proxy = if opts.ignore_env_proxy {
        None
    } else {
        read_env_non_empty(&["NO_PROXY", "no_proxy"])
    };
    let no_proxy = non_empty_trimmed(&opts.no_proxy).or(env_no_proxy.as_deref());
    if let Some(np) = no_proxy
        && matches_no_proxy(np, origin)
    {
        return Ok(None);
    }

    let raw_proxy = if origin.scheme() == "https" {
        let env_https = if opts.ignore_env_proxy {
            None
        } else {
            read_env_non_empty(&["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"])
        };
        non_empty_trimmed(&opts.https_proxy)
            .map(ToOwned::to_owned)
            .or(env_https)
    } else {
        let env_http = if opts.ignore_env_proxy {
            None
        } else {
            read_env_non_empty(&["HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"])
        };
        non_empty_trimmed(&opts.http_proxy)
            .map(ToOwned::to_owned)
            .or(env_http)
    };

    match raw_proxy {
        Some(url) => ResolvedProxy::from_url(&url).map(Some),
        None => Ok(None),
    }
}

pub async fn establish_http_connect_tunnel(
    proxy: &ResolvedProxy,
    target_host: &str,
    target_port: u16,
) -> Result<TcpStream, BridgeError> {
    let proxy_addr = format!("{}:{}", strip_ipv6_brackets(proxy.host()), proxy.port());
    let mut stream = TcpStream::connect(&proxy_addr).await.map_err(|e| {
        BridgeError::new(
            ErrorKind::ProxyError,
            format!("failed connecting to proxy {proxy_addr}: {e}"),
        )
    })?;
    let authority = if target_host.contains(':') && !target_host.starts_with('[') {
        format!("[{target_host}]:{target_port}")
    } else {
        format!("{target_host}:{target_port}")
    };
    let mut req = format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n");
    if let Some(auth) = proxy.auth_header() {
        req.push_str(&format!("Proxy-Authorization: {auth}\r\n"));
    }
    req.push_str("\r\n");
    stream.write_all(req.as_bytes()).await.map_err(|e| {
        BridgeError::new(
            ErrorKind::ProxyError,
            format!("failed sending CONNECT to proxy: {e}"),
        )
    })?;

    let mut reader = BufReader::new(stream);
    read_connect_response(&mut reader).await?;
    Ok(reader.into_inner())
}

const CONNECT_RESPONSE_LIMIT: u64 = 16 * 1024;

async fn read_connect_response(
    reader: impl tokio::io::AsyncBufRead + Unpin,
) -> Result<(), BridgeError> {
    let mut reader = reader.take(CONNECT_RESPONSE_LIMIT);
    let mut status_line = String::new();
    let read_n = reader.read_line(&mut status_line).await.map_err(|e| {
        BridgeError::new(
            ErrorKind::ProxyError,
            format!("failed reading proxy CONNECT response: {e}"),
        )
    })?;
    if read_n == 0 || !status_line.ends_with('\n') {
        return Err(BridgeError::new(
            ErrorKind::ProxyError,
            "incomplete or oversized proxy CONNECT status",
        ));
    }
    let code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);
    if !(200..300).contains(&code) {
        return Err(BridgeError::new(
            ErrorKind::ProxyError,
            format!("proxy CONNECT failed with status {code}"),
        ));
    }
    loop {
        let mut line = String::new();
        let n = reader.read_line(&mut line).await.map_err(|e| {
            BridgeError::new(
                ErrorKind::ProxyError,
                format!("failed reading proxy CONNECT headers: {e}"),
            )
        })?;
        if n == 0 || !line.ends_with('\n') {
            return Err(BridgeError::new(
                ErrorKind::ProxyError,
                "incomplete or oversized proxy CONNECT headers",
            ));
        }
        if line == "\r\n" || line == "\n" {
            return Ok(());
        }
    }
}

// ---- Loopback Forward Proxy for Deterministic Tests ----

#[derive(Debug, Clone, Deserialize, Default)]
#[serde(deny_unknown_fields)]
pub struct ProxyStartRequest {
    #[serde(default)]
    pub required_auth: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ProxyStartResponse {
    pub ok: bool,
    pub handle: i64,
    pub port: u16,
    pub url: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ProxyStatsResponse {
    pub ok: bool,
    pub connect_count: u64,
    pub http_forward_count: u64,
    pub auth_rejected_count: u64,
}

struct ProxyMetrics {
    connect_count: AtomicU64,
    http_forward_count: AtomicU64,
    auth_rejected_count: AtomicU64,
    closed: AtomicBool,
    shutdown: Notify,
}

struct ProxyInstance {
    metrics: Arc<ProxyMetrics>,
}

struct ProxyRegistry {
    next_id: i64,
    proxies: HashMap<i64, ProxyInstance>,
}

impl ProxyRegistry {
    fn new() -> Self {
        Self {
            next_id: 1,
            proxies: HashMap::new(),
        }
    }
}

static PROXY_REGISTRY: OnceLock<Mutex<ProxyRegistry>> = OnceLock::new();

fn proxy_registry() -> &'static Mutex<ProxyRegistry> {
    PROXY_REGISTRY.get_or_init(|| Mutex::new(ProxyRegistry::new()))
}

pub fn start_loopback_proxy(
    rt: &tokio::runtime::Runtime,
    req: ProxyStartRequest,
) -> Result<ProxyStartResponse, BridgeError> {
    let listener = rt.block_on(async {
        TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], 0)))
            .await
            .map_err(|e| {
                BridgeError::new(
                    ErrorKind::ProxyError,
                    format!("failed binding loopback proxy: {e}"),
                )
            })
    })?;
    let port = listener
        .local_addr()
        .map_err(|e| BridgeError::new(ErrorKind::ProxyError, format!("local_addr failed: {e}")))?
        .port();
    let metrics = Arc::new(ProxyMetrics {
        connect_count: AtomicU64::new(0),
        http_forward_count: AtomicU64::new(0),
        auth_rejected_count: AtomicU64::new(0),
        closed: AtomicBool::new(false),
        shutdown: Notify::new(),
    });
    let expected_auth = req.required_auth.filter(|s| !s.is_empty());
    let accept_metrics = Arc::clone(&metrics);
    rt.spawn(async move {
        loop {
            tokio::select! {
                () = accept_metrics.shutdown.notified() => break,
                accepted = listener.accept() => {
                    let Ok((stream, _peer)) = accepted else {
                        break;
                    };
                    let conn_metrics = Arc::clone(&accept_metrics);
                    let auth = expected_auth.clone();
                    tokio::spawn(async move {
                        let _ = handle_proxy_conn(stream, conn_metrics, auth).await;
                    });
                }
            }
        }
    });
    let mut reg = proxy_registry()
        .lock()
        .map_err(|_| BridgeError::new(ErrorKind::ProxyError, "proxy registry mutex poisoned"))?;
    let id = reg.next_id;
    reg.next_id = id
        .checked_add(1)
        .ok_or_else(|| BridgeError::new(ErrorKind::ProxyError, "proxy handle space exhausted"))?;
    reg.proxies.insert(id, ProxyInstance { metrics });
    Ok(ProxyStartResponse {
        ok: true,
        handle: id,
        port,
        url: format!("http://127.0.0.1:{port}"),
    })
}

pub fn proxy_stats(handle: i64) -> Result<ProxyStatsResponse, BridgeError> {
    let reg = proxy_registry()
        .lock()
        .map_err(|_| BridgeError::new(ErrorKind::ProxyError, "proxy registry mutex poisoned"))?;
    let inst = reg
        .proxies
        .get(&handle)
        .ok_or_else(|| BridgeError::new(ErrorKind::InvalidInput, "unknown proxy handle"))?;
    Ok(ProxyStatsResponse {
        ok: true,
        connect_count: inst.metrics.connect_count.load(Ordering::Relaxed),
        http_forward_count: inst.metrics.http_forward_count.load(Ordering::Relaxed),
        auth_rejected_count: inst.metrics.auth_rejected_count.load(Ordering::Relaxed),
    })
}

pub fn close_loopback_proxy(handle: i64) -> Result<(), BridgeError> {
    let removed = {
        let mut reg = proxy_registry().lock().map_err(|_| {
            BridgeError::new(ErrorKind::ProxyError, "proxy registry mutex poisoned")
        })?;
        reg.proxies.remove(&handle)
    };
    match removed {
        Some(inst) => {
            inst.metrics.closed.store(true, Ordering::Release);
            inst.metrics.shutdown.notify_waiters();
            Ok(())
        }
        None => Err(BridgeError::new(
            ErrorKind::InvalidInput,
            "unknown proxy handle",
        )),
    }
}

async fn handle_proxy_conn(
    stream: TcpStream,
    metrics: Arc<ProxyMetrics>,
    expected_auth: Option<String>,
) -> Result<(), String> {
    let mut reader = BufReader::new(stream);
    let mut req_line = String::new();
    if reader
        .read_line(&mut req_line)
        .await
        .map_err(|e| e.to_string())?
        == 0
    {
        return Ok(());
    }
    let mut headers = Vec::new();
    let mut auth_val: Option<String> = None;
    loop {
        let mut line = String::new();
        let n = reader
            .read_line(&mut line)
            .await
            .map_err(|e| e.to_string())?;
        if n == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.trim_end_matches(&['\r', '\n'][..]).split_once(':')
            && k.eq_ignore_ascii_case("proxy-authorization")
        {
            auth_val = Some(v.trim().to_string());
        }
        headers.push(line);
    }
    if let Some(expected) = expected_auth
        && auth_val.as_deref() != Some(expected.as_str())
    {
        metrics.auth_rejected_count.fetch_add(1, Ordering::Relaxed);
        let mut s = reader.into_inner();
        let _ = s
            .write_all(b"HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n")
            .await;
        return Ok(());
    }

    let parts: Vec<&str> = req_line.split_whitespace().collect();
    if parts.len() < 3 {
        return Ok(());
    }
    let method = parts[0];
    let target = parts[1];
    if method.eq_ignore_ascii_case("CONNECT") {
        let mut upstream = TcpStream::connect(target)
            .await
            .map_err(|e| e.to_string())?;
        metrics.connect_count.fetch_add(1, Ordering::Relaxed);
        let mut client = reader.into_inner();
        client
            .write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            .await
            .map_err(|e| e.to_string())?;
        let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
        return Ok(());
    }

    let uri: Uri = target
        .parse()
        .map_err(|e: http::uri::InvalidUri| e.to_string())?;
    let host = uri.host().ok_or_else(|| "missing host".to_string())?;
    let port = uri.port_u16().unwrap_or(80);
    let path_and_query = uri
        .path_and_query()
        .map(http::uri::PathAndQuery::as_str)
        .unwrap_or("/");
    let mut upstream = TcpStream::connect((host, port))
        .await
        .map_err(|e| e.to_string())?;
    metrics.http_forward_count.fetch_add(1, Ordering::Relaxed);
    let mut out = format!("{method} {path_and_query} HTTP/1.1\r\n");
    for h in headers {
        if !h.to_ascii_lowercase().starts_with("proxy-") {
            out.push_str(&h);
        }
    }
    out.push_str("\r\n");
    upstream
        .write_all(out.as_bytes())
        .await
        .map_err(|e| e.to_string())?;
    let buf_rest = reader.buffer().to_vec();
    if !buf_rest.is_empty() {
        upstream
            .write_all(&buf_rest)
            .await
            .map_err(|e| e.to_string())?;
    }
    let mut client = reader.into_inner();
    let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proxy_and_bypass_share_normalized_origins() {
        let proxy = ResolvedProxy::from_url("https://EXAMPLE.org").unwrap();
        assert_eq!((proxy.host(), proxy.port()), ("example.org", 443));
        assert!(ResolvedProxy::from_url("file:///local").is_err());
        let origin = Origin::from_url(&Url::parse("http://a.EXAMPLE.org").unwrap()).unwrap();
        assert!(matches_no_proxy("EXAMPLE.org:80", &origin));
        assert!(!matches_no_proxy("example.org:443, ample.org", &origin));
    }

    #[tokio::test]
    async fn connect_limit_includes_status_and_final_blank_line() {
        let start = "HTTP/1.1 200 OK\r\na: ";
        let padding = "a".repeat(CONNECT_RESPONSE_LIMIT as usize - start.len() - 4);
        let exact = format!("{start}{padding}\r\n\r\n");
        read_connect_response(exact.as_bytes()).await.unwrap();
        for invalid in [
            format!("{start}{padding}a\r\n\r\n"),
            format!("HTTP/1.1 200 {padding}{padding}\r\n\r\n"),
            format!("{start}{padding}{padding}"),
            format!("{start}value\r\n"),
        ] {
            let mut bytes = invalid.as_bytes();
            assert!(read_connect_response(&mut bytes).await.is_err());
            assert!(invalid.len() - bytes.len() <= CONNECT_RESPONSE_LIMIT as usize);
        }
    }
}
