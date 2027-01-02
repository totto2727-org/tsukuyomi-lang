use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, OnceLock, RwLock};
use std::time::Duration;

use tokio::sync::{Mutex as AsyncMutex, watch};

use crate::client::{
    CancelToken, ClientBuildOptions, OwnedInFlightGuard, RedirectPolicy, RedirectSendParams,
    cancel_lookup, classify_reqwest_error, get_or_build_pooled_client, http_version_code,
    send_following_redirects, shared_runtime, wait_cancel,
};
use crate::h2_guard::Http2HardeningConfig;
use crate::security::{
    BridgeError, ErrorKind, parse_http_method, validate_header_map, validate_url_with_policy,
};
use crate::tls_roots::TlsClientOptions;

pub const MAX_STREAM_CHUNK_BYTES: usize = 1_048_576;

fn err(kind: ErrorKind, msg: impl Into<String>) -> BridgeError {
    BridgeError::new(kind, msg)
}

#[derive(Debug, Clone)]
pub struct StreamOpenRequest {
    pub method: String,
    pub url: String,
    pub headers: BTreeMap<String, String>,
    pub body: Vec<u8>,
    pub connect_timeout_ms: u64,
    pub idle_timeout_ms: u64,
    pub redirect_policy: RedirectPolicy,
    pub max_redirects: u32,
    pub https_only: bool,
    pub cancel_handle: i64,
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
pub struct RawStreamOpenResponse {
    pub handle: i64,
    pub status: u16,
    pub http_version_code: u8,
    pub final_url: String,
    pub redirect_count: u32,
    pub headers: Vec<(String, String)>,
}

#[derive(Debug, Clone)]
pub struct RawStreamChunk {
    pub eof: bool,
    pub data: Vec<u8>,
}

struct ActiveStream {
    resp: reqwest::Response,
    _guard: OwnedInFlightGuard,
    pending: Vec<u8>,
    pending_offset: usize,
}

struct StreamSlot {
    idle_timeout: Duration,
    aborted: AtomicBool,
    cancel_tx: watch::Sender<bool>,
    external_cancel: Option<Arc<CancelToken>>,
    state: AsyncMutex<Option<ActiveStream>>,
}

impl StreamSlot {
    fn is_cancelled(&self) -> bool {
        self.aborted.load(Ordering::Acquire)
            || *self.cancel_tx.borrow()
            || self
                .external_cancel
                .as_ref()
                .is_some_and(|c| c.is_cancelled())
    }
}

static NEXT_STREAM_ID: AtomicI64 = AtomicI64::new(1);
static STREAM_REGISTRY: OnceLock<RwLock<HashMap<i64, Arc<StreamSlot>>>> = OnceLock::new();

fn stream_registry() -> &'static RwLock<HashMap<i64, Arc<StreamSlot>>> {
    STREAM_REGISTRY.get_or_init(RwLock::default)
}

fn remove_stream_slot(handle: i64) -> Option<Arc<StreamSlot>> {
    stream_registry()
        .write()
        .ok()
        .and_then(|mut reg| reg.remove(&handle))
}

async fn wait_slot_cancel(slot: &StreamSlot) {
    if slot.is_cancelled() {
        return;
    }
    let mut local_rx = slot.cancel_tx.subscribe();
    tokio::select! {
        biased;
        _ = local_rx.wait_for(|v| *v) => {}
        () = wait_cancel(&slot.external_cancel) => {}
    }
}

pub fn open_http_stream_raw(req: StreamOpenRequest) -> Result<RawStreamOpenResponse, BridgeError> {
    if req.connect_timeout_ms == 0 || req.idle_timeout_ms == 0 {
        return Err(err(
            ErrorKind::InvalidInput,
            "connect and idle timeouts must be positive milliseconds",
        ));
    }
    let h2_cfg = req.h2_config.clone().unwrap_or_default();
    h2_cfg.validate()?;
    let url = validate_url_with_policy(&req.url, req.https_only)?;
    let method = parse_http_method(&req.method)?;
    let headers = validate_header_map(&req.headers)?;
    let external_cancel = cancel_lookup(req.cancel_handle)?;
    let external_cancel_for_slot = external_cancel.clone();
    let tls_opts = TlsClientOptions {
        ca_cert_pem: req.ca_cert_pem.clone(),
        ssl_cert_file: req.ssl_cert_file.clone(),
        ssl_cert_dir: req.ssl_cert_dir.clone(),
        allow_http2: req.allow_http2,
        crl_pems: req.crl_pems.clone(),
        crl_only_end_entity: req.crl_only_end_entity,
    };
    let pool_entry = get_or_build_pooled_client(&ClientBuildOptions {
        connect_timeout_ms: req.connect_timeout_ms,
        tls_opts,
        http_proxy: req.http_proxy,
        https_proxy: req.https_proxy,
        no_proxy: req.no_proxy,
        ignore_env_proxy: req.ignore_env_proxy,
        pool_key: req.pool_key,
        h2_cfg,
    })?;
    let idle_timeout = Duration::from_millis(req.idle_timeout_ms);
    let (resp, guard, final_url, redirect_count) = shared_runtime()?.block_on(async move {
        let (client, guard) = pool_entry.acquire_shard_owned()?;
        let (resp, final_url, redirect_count) = send_following_redirects(RedirectSendParams {
            client,
            method,
            url,
            headers,
            body: req.body,
            redirect_policy: req.redirect_policy,
            max_redirects: req.max_redirects,
            https_only: req.https_only,
            hop_timeout: Some(idle_timeout),
            cancel: external_cancel,
        })
        .await?;
        Ok::<_, BridgeError>((resp, guard, final_url, redirect_count))
    })?;
    let status = resp.status().as_u16();
    let version = http_version_code(resp.version());
    let resp_headers = crate::collect_headers(
        resp.headers()
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_bytes())),
        false,
    );
    let (cancel_tx, _) = watch::channel(false);
    let slot = Arc::new(StreamSlot {
        idle_timeout,
        aborted: AtomicBool::new(false),
        cancel_tx,
        external_cancel: external_cancel_for_slot,
        state: AsyncMutex::new(Some(ActiveStream {
            resp,
            _guard: guard,
            pending: Vec::new(),
            pending_offset: 0,
        })),
    });
    let handle = NEXT_STREAM_ID.fetch_add(1, Ordering::Relaxed);
    stream_registry()
        .write()
        .map_err(|_| err(ErrorKind::ConnectionFailed, "stream registry lock poisoned"))?
        .insert(handle, slot);
    Ok(RawStreamOpenResponse {
        handle,
        status,
        http_version_code: version,
        final_url,
        redirect_count,
        headers: resp_headers,
    })
}

pub fn read_http_stream_chunk_raw(handle: i64, max_bytes: i64) -> Result<RawStreamChunk, BridgeError> {
    if handle <= 0 {
        return Err(err(ErrorKind::InvalidInput, "invalid stream handle"));
    }
    if max_bytes <= 0 {
        return Err(err(ErrorKind::InvalidInput, "max_bytes must be positive"));
    }
    let limit = usize::try_from(max_bytes)
        .unwrap_or(MAX_STREAM_CHUNK_BYTES)
        .min(MAX_STREAM_CHUNK_BYTES);
    let slot = stream_registry()
        .read()
        .map_err(|_| err(ErrorKind::ConnectionFailed, "stream registry lock poisoned"))?
        .get(&handle)
        .cloned()
        .ok_or_else(|| err(ErrorKind::InvalidInput, format!("unknown stream handle {handle}")))?;
    if slot.is_cancelled() {
        let _ = remove_stream_slot(handle);
        if let Ok(mut g) = slot.state.try_lock() {
            g.take();
        }
        return Err(err(ErrorKind::Aborted, "HTTP stream aborted"));
    }
    shared_runtime()?.block_on(async move {
        let mut guard = tokio::select! {
            biased;
            () = wait_slot_cancel(&slot) => {
                let _ = remove_stream_slot(handle);
                return Err(err(ErrorKind::Aborted, "HTTP stream aborted"));
            }
            g = slot.state.lock() => g,
        };
        if slot.is_cancelled() {
            guard.take();
            let _ = remove_stream_slot(handle);
            return Err(err(ErrorKind::Aborted, "HTTP stream aborted"));
        }
        let Some(active) = guard.as_mut() else {
            return Ok(RawStreamChunk {
                eof: true,
                data: Vec::new(),
            });
        };
        if active.pending_offset < active.pending.len() {
            let end = (active.pending_offset + limit).min(active.pending.len());
            let data = active.pending[active.pending_offset..end].to_vec();
            active.pending_offset = end;
            if active.pending_offset >= active.pending.len() {
                active.pending.clear();
                active.pending_offset = 0;
            }
            return Ok(RawStreamChunk { eof: false, data });
        }
        loop {
            let next_chunk = tokio::select! {
                biased;
                () = wait_slot_cancel(&slot) => {
                    guard.take();
                    let _ = remove_stream_slot(handle);
                    return Err(err(ErrorKind::Aborted, "HTTP stream aborted"));
                }
                () = tokio::time::sleep(slot.idle_timeout) => {
                    guard.take();
                    return Err(err(ErrorKind::Timeout, "HTTP stream idle timeout exceeded"));
                }
                res = active.resp.chunk() => res,
            };
            match next_chunk {
                Ok(Some(bytes)) => {
                    if bytes.is_empty() {
                        continue;
                    }
                    if bytes.len() <= limit {
                        return Ok(RawStreamChunk {
                            eof: false,
                            data: bytes.to_vec(),
                        });
                    }
                    let data = bytes[..limit].to_vec();
                    active.pending.clear();
                    active.pending.extend_from_slice(&bytes[limit..]);
                    active.pending_offset = 0;
                    return Ok(RawStreamChunk { eof: false, data });
                }
                Ok(None) => {
                    guard.take();
                    return Ok(RawStreamChunk {
                        eof: true,
                        data: Vec::new(),
                    });
                }
                Err(e) => {
                    guard.take();
                    return Err(classify_reqwest_error(&e));
                }
            }
        }
    })
}

fn finish_stream(handle: i64, abort: bool) -> i64 {
    if handle <= 0 {
        return 0;
    }
    let Some(slot) = remove_stream_slot(handle) else {
        return 0;
    };
    if abort {
        slot.aborted.store(true, Ordering::Release);
    }
    slot.cancel_tx.send_replace(true);
    if let Ok(mut g) = slot.state.try_lock() {
        g.take();
    }
    0
}

pub fn close_http_stream(handle: i64) -> i64 {
    finish_stream(handle, false)
}

pub fn abort_http_stream(handle: i64) -> i64 {
    finish_stream(handle, true)
}
