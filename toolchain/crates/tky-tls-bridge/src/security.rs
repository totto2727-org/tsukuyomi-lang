use std::collections::BTreeMap;

use http::{HeaderMap, HeaderName, HeaderValue, Method, StatusCode};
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

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Origin {
    scheme: String,
    host: String,
    port: u16,
}

impl Origin {
    pub fn from_url(url: &Url) -> Result<Self, BridgeError> {
        let scheme = url.scheme().to_ascii_lowercase();
        let default_port = match scheme.as_str() {
            "http" => 80,
            "https" => 443,
            other => {
                return Err(BridgeError::new(
                    ErrorKind::InvalidUrl,
                    format!("disallowed URL scheme: {other}"),
                ));
            }
        };
        let host = match url.host() {
            Some(Host::Domain(d)) => d.to_ascii_lowercase(),
            Some(Host::Ipv4(ip)) => ip.to_string(),
            Some(Host::Ipv6(ip)) => format!("[{ip}]"),
            None => {
                return Err(BridgeError::new(
                    ErrorKind::InvalidUrl,
                    "URL is missing host",
                ));
            }
        };
        if host.is_empty() {
            return Err(BridgeError::new(
                ErrorKind::InvalidUrl,
                "URL host must not be empty",
            ));
        }
        let port = url.port().unwrap_or(default_port);
        Ok(Self { scheme, host, port })
    }

    pub fn is_same_origin(&self, other: &Self) -> bool {
        self.scheme == other.scheme && self.host == other.host && self.port == other.port
    }

    pub fn scheme(&self) -> &str {
        &self.scheme
    }

    pub fn host(&self) -> &str {
        &self.host
    }

    pub fn port(&self) -> u16 {
        self.port
    }
}

#[derive(Debug, Clone)]
pub struct ValidatedUrl(Url);

impl ValidatedUrl {
    pub fn parse(raw: &str) -> Result<Self, BridgeError> {
        if raw.is_empty() {
            return Err(BridgeError::new(ErrorKind::InvalidUrl, "empty URL"));
        }
        if has_unsafe_header_byte(raw) {
            return Err(BridgeError::new(
                ErrorKind::InvalidUrl,
                "URL contains forbidden control byte",
            ));
        }
        let parsed = Url::parse(raw)
            .map_err(|e| BridgeError::new(ErrorKind::InvalidUrl, format!("invalid URL: {e}")))?;
        Self::from_url(parsed)
    }

    pub fn from_url(url: Url) -> Result<Self, BridgeError> {
        let _ = Origin::from_url(&url)?;
        Ok(Self(url))
    }

    pub fn as_url(&self) -> &Url {
        &self.0
    }

    pub fn as_str(&self) -> &str {
        self.0.as_str()
    }

    pub fn origin(&self) -> Result<Origin, BridgeError> {
        Origin::from_url(&self.0)
    }

    pub fn is_https(&self) -> bool {
        self.0.scheme().eq_ignore_ascii_case("https")
    }

    pub fn resolve_redirect(&self, location: &str) -> Result<Self, BridgeError> {
        if has_unsafe_header_byte(location) {
            return Err(BridgeError::new(
                ErrorKind::HeaderInjection,
                "redirect Location contains forbidden control byte",
            ));
        }
        let trimmed = location.trim();
        if trimmed.is_empty() {
            return Err(BridgeError::new(
                ErrorKind::BadResponse,
                "redirect Location header is empty",
            ));
        }
        let joined = self.0.join(trimmed).map_err(|e| {
            BridgeError::new(
                ErrorKind::InvalidUrl,
                format!("invalid redirect Location URL: {e}"),
            )
        })?;
        Self::from_url(joined)
    }
}

pub fn has_unsafe_header_byte(s: &str) -> bool {
    s.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0)
}

fn is_valid_token_byte(b: u8) -> bool {
    matches!(
        b,
        b'!' | b'#'
            | b'$'
            | b'%'
            | b'&'
            | b'\''
            | b'*'
            | b'+'
            | b'-'
            | b'.'
            | b'^'
            | b'_'
            | b'`'
            | b'|'
            | b'~'
            | b'0'..=b'9'
            | b'A'..=b'Z'
            | b'a'..=b'z'
    )
}

pub fn validate_header_map(headers: &BTreeMap<String, String>) -> Result<HeaderMap, BridgeError> {
    let mut out = HeaderMap::new();
    for (name, value) in headers {
        if name.is_empty() {
            return Err(BridgeError::new(
                ErrorKind::HeaderInjection,
                "header name must not be empty",
            ));
        }
        if has_unsafe_header_byte(name) || has_unsafe_header_byte(value) {
            return Err(BridgeError::new(
                ErrorKind::HeaderInjection,
                "header contains forbidden CR, LF, or NUL byte",
            ));
        }
        if !name.bytes().all(is_valid_token_byte) {
            return Err(BridgeError::new(
                ErrorKind::HeaderInjection,
                format!("invalid HTTP header name: {name}"),
            ));
        }
        let h_name = HeaderName::from_bytes(name.as_bytes()).map_err(|e| {
            BridgeError::new(
                ErrorKind::HeaderInjection,
                format!("invalid HTTP header name: {e}"),
            )
        })?;
        let h_value = HeaderValue::from_str(value).map_err(|e| {
            BridgeError::new(
                ErrorKind::HeaderInjection,
                format!("invalid HTTP header value for {name}: {e}"),
            )
        })?;
        out.insert(h_name, h_value);
    }
    Ok(out)
}

pub fn strip_sensitive_headers_on_cross_origin(
    headers: &mut HeaderMap,
    from: &Origin,
    to: &Origin,
) -> bool {
    if from.is_same_origin(to) {
        return false;
    }
    headers.remove(http::header::AUTHORIZATION);
    headers.remove(http::header::PROXY_AUTHORIZATION);
    headers.remove(http::header::COOKIE);
    true
}

pub fn apply_redirect_method_and_body(
    status: StatusCode,
    method: Method,
    body: String,
    headers: &mut HeaderMap,
) -> (Method, String) {
    let rewrite = match status.as_u16() {
        303 => method != Method::GET && method != Method::HEAD,
        301 | 302 => method == Method::POST,
        _ => false,
    };
    if !rewrite {
        return (method, body);
    }
    headers.remove(http::header::CONTENT_LENGTH);
    headers.remove(http::header::CONTENT_TYPE);
    headers.remove(http::header::TRANSFER_ENCODING);
    (Method::GET, String::new())
}

pub fn is_redirect_status(status: StatusCode) -> bool {
    matches!(status.as_u16(), 301 | 302 | 303 | 307 | 308)
}

pub fn parse_http_method(raw: &str) -> Result<Method, BridgeError> {
    let trimmed = raw.trim();
    let effective = if trimmed.is_empty() { "GET" } else { trimmed };
    if has_unsafe_header_byte(effective) {
        return Err(BridgeError::new(
            ErrorKind::InvalidInput,
            "HTTP method contains forbidden control byte",
        ));
    }
    Method::from_bytes(effective.as_bytes())
        .map_err(|e| BridgeError::new(ErrorKind::InvalidInput, format!("invalid HTTP method: {e}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redirect_rewrites_only_drop_entity_headers_when_switching_to_get() {
        for (status, method, rewrite) in [
            (StatusCode::MOVED_PERMANENTLY, Method::POST, true),
            (StatusCode::FOUND, Method::POST, true),
            (StatusCode::FOUND, Method::PUT, false),
            (StatusCode::SEE_OTHER, Method::PUT, true),
            (StatusCode::SEE_OTHER, Method::HEAD, false),
            (StatusCode::SEE_OTHER, Method::GET, false),
            (StatusCode::TEMPORARY_REDIRECT, Method::POST, false),
            (StatusCode::PERMANENT_REDIRECT, Method::POST, false),
        ] {
            assert!(is_redirect_status(status));
            let mut headers = HeaderMap::new();
            let entity = ["content-type", "content-length", "transfer-encoding"];
            for name in entity {
                headers.insert(name, HeaderValue::from_static("1"));
            }
            headers.insert("x-keep", HeaderValue::from_static("yes"));
            let (next, body) =
                apply_redirect_method_and_body(status, method.clone(), "x".into(), &mut headers);
            assert_eq!(next, if rewrite { Method::GET } else { method });
            assert_eq!(body, if rewrite { "" } else { "x" });
            for name in entity {
                assert_eq!(headers.contains_key(name), !rewrite);
            }
            assert_eq!(headers["x-keep"], "yes");
        }
        assert!(!is_redirect_status(StatusCode::NOT_MODIFIED));
    }

    #[test]
    fn redirect_locations_and_methods_are_checked_before_dispatch() -> Result<(), BridgeError> {
        let base = ValidatedUrl::parse("https://[::1]/a/b")?;
        assert_eq!(base.resolve_redirect(" ../c ")?.as_str(), "https://[::1]/c");
        for (location, kind) in [
            ("  ", ErrorKind::BadResponse),
            ("a\rb", ErrorKind::HeaderInjection),
            ("file:///tmp/a", ErrorKind::InvalidUrl),
            ("http://[", ErrorKind::InvalidUrl),
        ] {
            assert_eq!(
                base.resolve_redirect(location).err().map(|e| e.kind()),
                Some(kind)
            );
        }
        assert_eq!(parse_http_method("  ")?, Method::GET);
        for method in ["G ET", "P\nOST", "G\0ET"] {
            assert_eq!(
                parse_http_method(method).err().map(|e| e.kind()),
                Some(ErrorKind::InvalidInput)
            );
        }
        Ok(())
    }

    #[test]
    fn rejects_non_http_schemes() -> Result<(), String> {
        for bad in [
            "file:///etc/passwd",
            "gopher://127.0.0.1:70/",
            "dict://127.0.0.1:2628/",
            "ftp://example.com/a",
            "javascript:alert(1)",
            "data:text/plain,hi",
            "http://",
        ] {
            let err = ValidatedUrl::parse(bad)
                .err()
                .ok_or_else(|| format!("expected rejection for {bad}"))?;
            assert_eq!(err.kind(), ErrorKind::InvalidUrl);
        }
        Ok(())
    }

    #[test]
    fn strips_credentials_only_on_cross_origin_redirect() -> Result<(), String> {
        let base = ValidatedUrl::parse("https://127.0.0.1:8443/start")
            .map_err(|e| e.message().to_string())?;
        let same = base
            .resolve_redirect("/next")
            .map_err(|e| e.message().to_string())?;
        let cross_port = base
            .resolve_redirect("https://127.0.0.1:9443/other")
            .map_err(|e| e.message().to_string())?;
        let cross_scheme = base
            .resolve_redirect("http://127.0.0.1:8443/downgrade")
            .map_err(|e| e.message().to_string())?;

        let mut hdrs = HeaderMap::new();
        hdrs.insert(
            http::header::AUTHORIZATION,
            HeaderValue::from_static("Bearer secret"),
        );
        hdrs.insert(http::header::COOKIE, HeaderValue::from_static("sid=123"));
        hdrs.insert(
            HeaderName::from_static("x-custom"),
            HeaderValue::from_static("keep"),
        );

        let from = base.origin().map_err(|e| e.message().to_string())?;
        let same_o = same.origin().map_err(|e| e.message().to_string())?;
        assert!(!strip_sensitive_headers_on_cross_origin(
            &mut hdrs, &from, &same_o
        ));
        assert!(hdrs.contains_key(http::header::AUTHORIZATION));
        assert!(hdrs.contains_key(http::header::COOKIE));

        let cross_o = cross_port.origin().map_err(|e| e.message().to_string())?;
        assert!(strip_sensitive_headers_on_cross_origin(
            &mut hdrs, &from, &cross_o
        ));
        assert!(!hdrs.contains_key(http::header::AUTHORIZATION));
        assert!(!hdrs.contains_key(http::header::COOKIE));
        assert_eq!(
            hdrs.get("x-custom").and_then(|v| v.to_str().ok()),
            Some("keep")
        );

        let mut hdrs2 = HeaderMap::new();
        hdrs2.insert(
            http::header::AUTHORIZATION,
            HeaderValue::from_static("Bearer topsecret"),
        );
        let down_o = cross_scheme.origin().map_err(|e| e.message().to_string())?;
        assert!(strip_sensitive_headers_on_cross_origin(
            &mut hdrs2, &from, &down_o
        ));
        assert!(!hdrs2.contains_key(http::header::AUTHORIZATION));
        Ok(())
    }

    #[test]
    fn rejects_crlf_and_nul_headers() -> Result<(), String> {
        for (k, v) in [
            ("X-Test", "ok\r\nX-Evil: 1"),
            ("X-Test", "ok\nX-Evil: 1"),
            ("X-Test", "ok\rX-Evil: 1"),
            ("X-Test", "ok\0evil"),
            ("X-Bad\r\n", "val"),
            ("X-Bad\0", "val"),
        ] {
            let mut map = BTreeMap::new();
            map.insert(k.to_string(), v.to_string());
            let err = validate_header_map(&map)
                .err()
                .ok_or_else(|| format!("expected injection error for {k:?}"))?;
            assert_eq!(err.kind(), ErrorKind::HeaderInjection);
        }
        Ok(())
    }
}
