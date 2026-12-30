use std::collections::BTreeMap;

use http::{HeaderMap, HeaderName, HeaderValue, Method};
use url::{Host, Url};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    InvalidUrl,
    HeaderInjection,
    Timeout,
    ConnectionFailed,
    TlsError,
    ProxyError,
    BadResponse,
    RedirectLimit,
    BodyTooLarge,
    InvalidInput,
    ServerError,
    Aborted,
    IoError,
}

impl ErrorKind {
    pub fn as_code(self) -> &'static str {
        match self {
            Self::InvalidUrl => "invalid_url",
            Self::HeaderInjection => "header_injection",
            Self::Timeout => "timeout",
            Self::ConnectionFailed => "connection_failed",
            Self::TlsError => "tls_error",
            Self::ProxyError => "proxy_error",
            Self::BadResponse => "bad_response",
            Self::RedirectLimit => "redirect_limit",
            Self::BodyTooLarge => "body_too_large",
            Self::InvalidInput => "invalid_input",
            Self::ServerError => "server_error",
            Self::Aborted => "aborted",
            Self::IoError => "io_error",
        }
    }
}

#[derive(Debug, Clone)]
pub struct BridgeError {
    kind: ErrorKind,
    status: u16,
    message: String,
}

impl BridgeError {
    pub fn new(kind: ErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            status: 0,
            message: message.into(),
        }
    }

    pub fn with_status(kind: ErrorKind, status: u16, message: impl Into<String>) -> Self {
        Self {
            kind,
            status,
            message: message.into(),
        }
    }

    pub fn kind(&self) -> ErrorKind {
        self.kind
    }

    pub fn status(&self) -> u16 {
        self.status
    }

    pub fn message(&self) -> &str {
        &self.message
    }
}

fn err(kind: ErrorKind, msg: impl Into<String>) -> BridgeError {
    BridgeError::new(kind, msg)
}

pub fn has_unsafe_header_byte(s: &str) -> bool {
    s.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0)
}

pub fn is_valid_http_url(url: &Url) -> bool {
    matches!(url.scheme(), "http" | "https")
        && match url.host() {
            Some(Host::Domain(d)) => !d.is_empty(),
            Some(Host::Ipv4(_) | Host::Ipv6(_)) => true,
            None => false,
        }
}

pub fn validate_url(raw: &str) -> Result<Url, BridgeError> {
    if raw.is_empty() {
        return Err(err(ErrorKind::InvalidUrl, "empty URL"));
    }
    if has_unsafe_header_byte(raw) {
        return Err(err(
            ErrorKind::InvalidUrl,
            "URL contains forbidden control byte",
        ));
    }
    let parsed =
        Url::parse(raw).map_err(|e| err(ErrorKind::InvalidUrl, format!("invalid URL: {e}")))?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(err(
            ErrorKind::InvalidUrl,
            format!("disallowed URL scheme: {}", parsed.scheme()),
        ));
    }
    if !is_valid_http_url(&parsed) {
        return Err(err(ErrorKind::InvalidUrl, "URL is missing host"));
    }
    Ok(parsed)
}

pub fn validate_url_with_policy(raw: &str, https_only: bool) -> Result<Url, BridgeError> {
    let parsed = validate_url(raw)?;
    if https_only && parsed.scheme() != "https" {
        return Err(err(
            ErrorKind::InvalidUrl,
            format!("disallowed non-HTTPS URL scheme under https_only policy: {}", parsed.scheme()),
        ));
    }
    Ok(parsed)
}

fn is_valid_token_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b)
}

pub fn validate_header_map(headers: &BTreeMap<String, String>) -> Result<HeaderMap, BridgeError> {
    let mut out = HeaderMap::new();
    for (name, value) in headers {
        if name.is_empty() || has_unsafe_header_byte(name) || has_unsafe_header_byte(value) {
            return Err(err(
                ErrorKind::HeaderInjection,
                "header is empty or contains forbidden CR, LF, or NUL byte",
            ));
        }
        if !name.bytes().all(is_valid_token_byte) {
            return Err(err(
                ErrorKind::HeaderInjection,
                format!("invalid HTTP header name: {name}"),
            ));
        }
        let h_name = HeaderName::from_bytes(name.as_bytes()).map_err(|e| {
            err(
                ErrorKind::HeaderInjection,
                format!("invalid HTTP header name: {e}"),
            )
        })?;
        let h_value = HeaderValue::from_str(value).map_err(|e| {
            err(
                ErrorKind::HeaderInjection,
                format!("invalid HTTP header value for {name}: {e}"),
            )
        })?;
        out.insert(h_name, h_value);
    }
    Ok(out)
}

pub fn parse_http_method(raw: &str) -> Result<Method, BridgeError> {
    let effective = match raw.trim() {
        "" => "GET",
        s => s,
    };
    if has_unsafe_header_byte(effective) {
        return Err(err(
            ErrorKind::InvalidInput,
            "HTTP method contains forbidden control byte",
        ));
    }
    Method::from_bytes(effective.as_bytes())
        .map_err(|e| err(ErrorKind::InvalidInput, format!("invalid HTTP method: {e}")))
}
