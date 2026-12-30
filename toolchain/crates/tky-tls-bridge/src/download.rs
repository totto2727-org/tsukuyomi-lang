use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::Path;
use std::time::Duration;

use http::{HeaderValue, Method, header};

use crate::client::{
    ClientBuildOptions, RedirectPolicy, RedirectSendParams, cancel_lookup, classify_reqwest_error,
    get_or_build_pooled_client, http_version_code, send_following_redirects, shared_runtime,
    wait_cancel,
};
use crate::h2_guard::Http2HardeningConfig;
use crate::security::{BridgeError, ErrorKind, validate_header_map, validate_url_with_policy};
use crate::tls_roots::TlsClientOptions;

fn err(kind: ErrorKind, msg: impl Into<String>) -> BridgeError {
    BridgeError::new(kind, msg)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum DownloadOutcome {
    Downloaded = 0,
    Resumed = 1,
    Restarted = 2,
    RangeNotSatisfiable = 3,
}

#[derive(Debug, Clone)]
pub struct DownloadRequest {
    pub url: String,
    pub dest_path: String,
    pub headers: BTreeMap<String, String>,
    pub connect_timeout_ms: u64,
    pub idle_timeout_ms: u64,
    pub redirect_policy: RedirectPolicy,
    pub max_redirects: u32,
    pub max_bytes: u64,
    pub https_only: bool,
    pub resume: bool,
    pub accept_encoding_identity: bool,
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
pub struct RawDownloadResponse {
    pub outcome: DownloadOutcome,
    pub status: u16,
    pub http_version_code: u8,
    pub final_url: String,
    pub redirect_count: u32,
    pub resumed_from_bytes: u64,
    pub bytes_written: u64,
    pub total_file_bytes: u64,
    pub content_range_total: Option<u64>,
    pub headers: Vec<(String, String)>,
}

/// Parses an RFC 9110 `Content-Range` bytes header into `(start_offset, total_length)`.
pub(crate) fn parse_content_range(raw: &str) -> Option<(Option<u64>, Option<u64>)> {
    let trimmed = raw.trim();
    let (unit, rest) = trimmed.split_once(' ')?;
    if !unit.eq_ignore_ascii_case("bytes") {
        return None;
    }
    let (range_part, total_part) = rest.trim().split_once('/')?;
    let total = if total_part == "*" {
        None
    } else if !total_part.is_empty() && total_part.bytes().all(|b| b.is_ascii_digit()) {
        Some(total_part.parse::<u64>().ok()?)
    } else {
        return None;
    };
    if range_part == "*" {
        return Some((None, total));
    }
    let (start_s, end_s) = range_part.split_once('-')?;
    if start_s.is_empty()
        || end_s.is_empty()
        || !start_s.bytes().all(|b| b.is_ascii_digit())
        || !end_s.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    let start = start_s.parse::<u64>().ok()?;
    let end = end_s.parse::<u64>().ok()?;
    if start > end {
        return None;
    }
    if let Some(t) = total
        && end >= t
    {
        return None;
    }
    Some((Some(start), total))
}

fn inspect_dest(path: &Path, resume: bool) -> Result<(bool, u64), BridgeError> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            let ft = meta.file_type();
            if ft.is_symlink() {
                return Err(err(
                    ErrorKind::IoError,
                    format!("destination '{}' must not be a symlink", path.display()),
                ));
            }
            if ft.is_dir() {
                return Err(err(
                    ErrorKind::IoError,
                    format!("destination '{}' is a directory", path.display()),
                ));
            }
            if !ft.is_file() {
                return Err(err(
                    ErrorKind::IoError,
                    format!("destination '{}' is not a regular file", path.display()),
                ));
            }
            let size = if resume { meta.len() } else { 0 };
            Ok((true, size))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok((false, 0)),
        Err(e) => Err(err(
            ErrorKind::IoError,
            format!("failed inspecting destination '{}': {e}", path.display()),
        )),
    }
}

fn create_private_new(path: &Path) -> Result<File, BridgeError> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    opts.open(path).map_err(|e| {
        err(
            ErrorKind::IoError,
            format!("failed creating download file '{}': {e}", path.display()),
        )
    })
}

fn open_for_truncate(path: &Path, existed: bool) -> Result<File, BridgeError> {
    if !existed {
        return create_private_new(path);
    }
    let _ = inspect_dest(path, false)?;
    match OpenOptions::new().write(true).truncate(true).open(path) {
        Ok(file) => {
            let meta = file.metadata().map_err(|e| {
                err(
                    ErrorKind::IoError,
                    format!("failed checking download file '{}': {e}", path.display()),
                )
            })?;
            if !meta.is_file() {
                return Err(err(
                    ErrorKind::IoError,
                    format!("destination '{}' is not a regular file", path.display()),
                ));
            }
            Ok(file)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => create_private_new(path),
        Err(e) => Err(err(
            ErrorKind::IoError,
            format!("failed opening download file '{}': {e}", path.display()),
        )),
    }
}

fn open_for_append(path: &Path, expected_len: u64) -> Result<File, BridgeError> {
    let _ = inspect_dest(path, true)?;
    let file = OpenOptions::new()
        .append(true)
        .open(path)
        .map_err(|e| {
            err(
                ErrorKind::IoError,
                format!("failed reopening partial file '{}': {e}", path.display()),
            )
        })?;
    let meta = file.metadata().map_err(|e| {
        err(
            ErrorKind::IoError,
            format!("failed checking partial file '{}': {e}", path.display()),
        )
    })?;
    if !meta.is_file() {
        return Err(err(
            ErrorKind::IoError,
            format!("destination '{}' is not a regular file", path.display()),
        ));
    }
    if meta.len() != expected_len {
        return Err(err(
            ErrorKind::IoError,
            format!(
                "partial file '{}' changed size during download (expected {expected_len}, found {})",
                path.display(),
                meta.len()
            ),
        ));
    }
    Ok(file)
}

fn content_range_header(resp: &reqwest::Response) -> Option<&str> {
    resp.headers()
        .get(header::CONTENT_RANGE)
        .and_then(|v| v.to_str().ok())
}

pub fn execute_download_raw(req: DownloadRequest) -> Result<RawDownloadResponse, BridgeError> {
    if req.connect_timeout_ms == 0 || req.idle_timeout_ms == 0 {
        return Err(err(
            ErrorKind::InvalidInput,
            "connect and idle timeouts must be positive milliseconds",
        ));
    }
    if req.dest_path.is_empty() || req.dest_path.as_bytes().contains(&0) {
        return Err(err(
            ErrorKind::InvalidInput,
            "dest_path must be non-empty and must not contain NUL bytes",
        ));
    }
    let h2_cfg = req.h2_config.clone().unwrap_or_default();
    h2_cfg.validate()?;
    let url = validate_url_with_policy(&req.url, req.https_only)?;
    let mut headers = validate_header_map(&req.headers)?;
    let cancel = cancel_lookup(req.cancel_handle)?;
    let dest = Path::new(&req.dest_path);
    let (existed, existing_size) = inspect_dest(dest, req.resume)?;

    if req.accept_encoding_identity {
        headers.insert(
            header::ACCEPT_ENCODING,
            HeaderValue::from_static("identity"),
        );
    }
    if req.resume && existing_size > 0 {
        let range_val = format!("bytes={existing_size}-");
        let parsed = HeaderValue::from_str(&range_val).map_err(|e| {
            err(
                ErrorKind::HeaderInjection,
                format!("invalid Range header: {e}"),
            )
        })?;
        headers.insert(header::RANGE, parsed);
    } else {
        headers.remove(header::RANGE);
    }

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
    let resume = req.resume;
    let max_bytes = req.max_bytes;

    shared_runtime()?.block_on(async move {
        let (client, _guard) = pool_entry.acquire_shard_owned()?;
        let (mut resp, final_url, redirect_count) =
            send_following_redirects(RedirectSendParams {
                client,
                method: Method::GET,
                url,
                headers,
                body: Vec::new(),
                redirect_policy: req.redirect_policy,
                max_redirects: req.max_redirects,
                https_only: req.https_only,
                hop_timeout: Some(idle_timeout),
                cancel: cancel.clone(),
            })
            .await?;

        let status = resp.status().as_u16();
        let version = http_version_code(resp.version());
        let resp_headers = crate::collect_headers(
            resp.headers()
                .iter()
                .map(|(k, v)| (k.as_str(), v.as_bytes())),
            false,
        );
        let parsed_range = content_range_header(&resp).and_then(parse_content_range);
        let content_range_total = parsed_range.and_then(|(_, total)| total);

        if status == 416 {
            return Ok(RawDownloadResponse {
                outcome: DownloadOutcome::RangeNotSatisfiable,
                status,
                http_version_code: version,
                final_url,
                redirect_count,
                resumed_from_bytes: existing_size,
                bytes_written: 0,
                total_file_bytes: existing_size,
                content_range_total,
                headers: resp_headers,
            });
        }

        let (outcome, resumed_from, mut file) = match status {
            206 => {
                if !resume || existing_size == 0 {
                    return Err(BridgeError::with_status(
                        ErrorKind::BadResponse,
                        status,
                        "received unexpected HTTP 206 Partial Content without a partial resume offset",
                    ));
                }
                if let Some(raw_cr) = content_range_header(&resp) {
                    let Some((Some(start), _)) = parse_content_range(raw_cr) else {
                        return Err(BridgeError::with_status(
                            ErrorKind::BadResponse,
                            status,
                            format!("malformed Content-Range header: {raw_cr}"),
                        ));
                    };
                    if start != existing_size {
                        return Err(BridgeError::with_status(
                            ErrorKind::BadResponse,
                            status,
                            format!(
                                "Content-Range start {start} does not match requested resume offset {existing_size}"
                            ),
                        ));
                    }
                }
                (
                    DownloadOutcome::Resumed,
                    existing_size,
                    open_for_append(dest, existing_size)?,
                )
            }
            200 => {
                let outcome = if resume && existing_size > 0 {
                    DownloadOutcome::Restarted
                } else {
                    DownloadOutcome::Downloaded
                };
                (outcome, 0, open_for_truncate(dest, existed)?)
            }
            _ => {
                return Err(BridgeError::with_status(
                    ErrorKind::BadResponse,
                    status,
                    format!("unexpected HTTP status {status} during file download"),
                ));
            }
        };

        let expected_len = resp.content_length();
        let mut bytes_written: u64 = 0;

        loop {
            let next_chunk = tokio::select! {
                biased;
                () = wait_cancel(&cancel) => {
                    let _ = file.flush();
                    return Err(err(ErrorKind::Aborted, "file download cancelled"));
                }
                () = tokio::time::sleep(idle_timeout) => {
                    let _ = file.flush();
                    return Err(err(ErrorKind::Timeout, "file download idle timeout exceeded"));
                }
                res = resp.chunk() => res,
            };
            match next_chunk {
                Ok(Some(chunk)) => {
                    if chunk.is_empty() {
                        continue;
                    }
                    let next_written = bytes_written.saturating_add(chunk.len() as u64);
                    let next_total = resumed_from.saturating_add(next_written);
                    if max_bytes > 0 && next_total > max_bytes {
                        let _ = file.flush();
                        return Err(BridgeError::with_status(
                            ErrorKind::BodyTooLarge,
                            status,
                            format!("download exceeded max_bytes ({max_bytes})"),
                        ));
                    }
                    file.write_all(&chunk).map_err(|e| {
                        err(
                            ErrorKind::IoError,
                            format!("failed writing download chunk to '{}': {e}", dest.display()),
                        )
                    })?;
                    bytes_written = next_written;
                }
                Ok(None) => break,
                Err(e) => {
                    let _ = file.flush();
                    return Err(classify_reqwest_error(&e));
                }
            }
        }
        file.flush().map_err(|e| {
            err(
                ErrorKind::IoError,
                format!("failed flushing download file '{}': {e}", dest.display()),
            )
        })?;
        if let Some(expected) = expected_len
            && bytes_written != expected
        {
            return Err(BridgeError::with_status(
                ErrorKind::BadResponse,
                status,
                format!(
                    "download truncated: expected {expected} bytes from Content-Length, received {bytes_written}"
                ),
            ));
        }

        Ok(RawDownloadResponse {
            outcome,
            status,
            http_version_code: version,
            final_url,
            redirect_count,
            resumed_from_bytes: resumed_from,
            bytes_written,
            total_file_bytes: resumed_from.saturating_add(bytes_written),
            content_range_total,
            headers: resp_headers,
        })
    })
}
