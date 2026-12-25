use std::fs;
use std::io::BufReader;
use std::path::Path;
use std::sync::Arc;

use rustls::crypto::aws_lc_rs::default_provider;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::{ClientConfig, RootCertStore, ServerConfig};

use crate::security::{BridgeError, ErrorKind};

#[derive(Debug, Clone, Hash, PartialEq, Eq)]
pub struct TlsClientOptions {
    pub ca_cert_pem: Option<String>,
    pub ssl_cert_file: Option<String>,
    pub ssl_cert_dir: Option<String>,
    pub allow_http2: bool,
}

impl Default for TlsClientOptions {
    fn default() -> Self {
        Self {
            ca_cert_pem: None,
            ssl_cert_file: None,
            ssl_cert_dir: None,
            allow_http2: true,
        }
    }
}

fn parse_pem_certs_bytes(
    bytes: &[u8],
    label: &str,
) -> Result<Vec<CertificateDer<'static>>, BridgeError> {
    let mut reader = BufReader::new(bytes);
    let mut certs = Vec::new();
    for item in rustls_pemfile::certs(&mut reader) {
        let cert = item.map_err(|e| {
            BridgeError::new(
                ErrorKind::TlsError,
                format!("failed parsing PEM certificate from {label}: {e}"),
            )
        })?;
        certs.push(cert);
    }
    Ok(certs)
}

fn load_certs_from_file(path: &Path) -> Result<Vec<CertificateDer<'static>>, BridgeError> {
    let data = fs::read(path).map_err(|e| {
        BridgeError::new(
            ErrorKind::TlsError,
            format!("failed reading CA certificate file {}: {e}", path.display()),
        )
    })?;
    let certs = parse_pem_certs_bytes(&data, &path.display().to_string())?;
    if certs.is_empty() {
        return Err(BridgeError::new(
            ErrorKind::TlsError,
            format!("no certificates found in {}", path.display()),
        ));
    }
    Ok(certs)
}

fn load_certs_from_dir(dir: &Path) -> Result<Vec<CertificateDer<'static>>, BridgeError> {
    let entries = fs::read_dir(dir).map_err(|e| {
        BridgeError::new(
            ErrorKind::TlsError,
            format!("failed reading CA certificate dir {}: {e}", dir.display()),
        )
    })?;
    let mut certs = Vec::new();
    for entry_res in entries {
        let entry = entry_res.map_err(|e| {
            BridgeError::new(
                ErrorKind::TlsError,
                format!("failed iterating CA certificate dir {}: {e}", dir.display()),
            )
        })?;
        let path = entry.path();
        if path.is_file()
            && let Ok(data) = fs::read(&path)
            && let Ok(found) = parse_pem_certs_bytes(&data, &path.display().to_string())
        {
            certs.extend(found);
        }
    }
    if certs.is_empty() {
        return Err(BridgeError::new(
            ErrorKind::TlsError,
            format!("no certificates found in directory {}", dir.display()),
        ));
    }
    Ok(certs)
}

#[cfg(not(target_os = "macos"))]
fn load_platform_native_roots(store: &mut RootCertStore) {
    let native = rustls_native_certs::load_native_certs();
    for cert in native.certs {
        let _ = store.add(cert);
    }
}

#[cfg(target_os = "macos")]
fn load_platform_native_roots(store: &mut RootCertStore) {
    // Load macOS root certificates from /etc/ssl/cert.pem and dynamically
    // via Security.framework + CoreFoundation.framework so static consumers
    // linking libtky_tls_bridge.a never require extra -framework flags.
    let system_pem = Path::new("/etc/ssl/cert.pem");
    if system_pem.is_file()
        && let Ok(certs) = load_certs_from_file(system_pem)
    {
        for cert in certs {
            let _ = store.add(cert);
        }
    }
    for cert_der in load_macos_keychain_anchors_dlopen() {
        let _ = store.add(CertificateDer::from(cert_der));
    }
}

#[cfg(target_os = "macos")]
fn load_macos_keychain_anchors_dlopen() -> Vec<Vec<u8>> {
    use std::ffi::{CStr, c_char, c_void};

    type SecTrustCopyAnchorCertificatesFn = unsafe extern "C" fn(*mut *const c_void) -> i32;
    type SecCertificateCopyDataFn = unsafe extern "C" fn(*const c_void) -> *const c_void;
    type CfArrayGetCountFn = unsafe extern "C" fn(*const c_void) -> isize;
    type CfArrayGetValueAtIndexFn = unsafe extern "C" fn(*const c_void, isize) -> *const c_void;
    type CfDataGetLengthFn = unsafe extern "C" fn(*const c_void) -> isize;
    type CfDataGetBytePtrFn = unsafe extern "C" fn(*const c_void) -> *const u8;
    type CfReleaseFn = unsafe extern "C" fn(*const c_void);

    const SEC_PATH: &CStr = c"/System/Library/Frameworks/Security.framework/Security";
    const CF_PATH: &CStr = c"/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";

    let mut out = Vec::new();
    // SAFETY: dlopen/dlsym resolve documented macOS system framework entrypoints
    // with signatures matching Security.h and CoreFoundation.h. All returned CF
    // objects are released before returning.
    unsafe {
        let sec = libc::dlopen(SEC_PATH.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL);
        let cf = libc::dlopen(CF_PATH.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL);
        if sec.is_null() || cf.is_null() {
            return out;
        }
        let copy_anchors_ptr = libc::dlsym(
            sec,
            c"SecTrustCopyAnchorCertificates".as_ptr() as *const c_char,
        );
        let copy_data_ptr = libc::dlsym(sec, c"SecCertificateCopyData".as_ptr() as *const c_char);
        let arr_count_ptr = libc::dlsym(cf, c"CFArrayGetCount".as_ptr() as *const c_char);
        let arr_get_ptr = libc::dlsym(cf, c"CFArrayGetValueAtIndex".as_ptr() as *const c_char);
        let data_len_ptr = libc::dlsym(cf, c"CFDataGetLength".as_ptr() as *const c_char);
        let data_bytes_ptr = libc::dlsym(cf, c"CFDataGetBytePtr".as_ptr() as *const c_char);
        let cf_release_ptr = libc::dlsym(cf, c"CFRelease".as_ptr() as *const c_char);

        if copy_anchors_ptr.is_null()
            || copy_data_ptr.is_null()
            || arr_count_ptr.is_null()
            || arr_get_ptr.is_null()
            || data_len_ptr.is_null()
            || data_bytes_ptr.is_null()
            || cf_release_ptr.is_null()
        {
            return out;
        }

        let copy_anchors: SecTrustCopyAnchorCertificatesFn = std::mem::transmute(copy_anchors_ptr);
        let copy_data: SecCertificateCopyDataFn = std::mem::transmute(copy_data_ptr);
        let arr_count: CfArrayGetCountFn = std::mem::transmute(arr_count_ptr);
        let arr_get: CfArrayGetValueAtIndexFn = std::mem::transmute(arr_get_ptr);
        let data_len: CfDataGetLengthFn = std::mem::transmute(data_len_ptr);
        let data_bytes: CfDataGetBytePtrFn = std::mem::transmute(data_bytes_ptr);
        let cf_release: CfReleaseFn = std::mem::transmute(cf_release_ptr);

        let mut anchors: *const c_void = std::ptr::null();
        if copy_anchors(&mut anchors) != 0 || anchors.is_null() {
            return out;
        }
        let count = arr_count(anchors);
        for idx in 0..count {
            let cert_ref = arr_get(anchors, idx);
            if cert_ref.is_null() {
                continue;
            }
            let data_ref = copy_data(cert_ref);
            if data_ref.is_null() {
                continue;
            }
            let len = data_len(data_ref);
            let ptr = data_bytes(data_ref);
            if len > 0 && !ptr.is_null() {
                let slice = std::slice::from_raw_parts(ptr, len as usize);
                out.push(slice.to_vec());
            }
            cf_release(data_ref);
        }
        cf_release(anchors);
    }
    out
}

fn non_empty_opt(raw: &Option<String>) -> Option<&str> {
    raw.as_deref().filter(|s| !s.is_empty())
}

pub(crate) fn build_root_store(opts: &TlsClientOptions) -> Result<RootCertStore, BridgeError> {
    let mut store = RootCertStore::empty();

    if let Some(pem) = non_empty_opt(&opts.ca_cert_pem) {
        let certs = parse_pem_certs_bytes(pem.as_bytes(), "ca_cert_pem")?;
        if certs.is_empty() {
            return Err(BridgeError::new(
                ErrorKind::TlsError,
                "ca_cert_pem contained no valid certificates",
            ));
        }
        for cert in certs {
            store.add(cert).map_err(|e| {
                BridgeError::new(
                    ErrorKind::TlsError,
                    format!("failed adding CA cert to trust store: {e}"),
                )
            })?;
        }
        return Ok(store);
    }

    let env_cert_file = std::env::var("SSL_CERT_FILE")
        .ok()
        .filter(|s| !s.is_empty());
    let env_cert_dir = std::env::var("SSL_CERT_DIR").ok().filter(|s| !s.is_empty());

    let effective_file = non_empty_opt(&opts.ssl_cert_file).or(env_cert_file.as_deref());
    let effective_dir = non_empty_opt(&opts.ssl_cert_dir).or(env_cert_dir.as_deref());

    if effective_file.is_some() || effective_dir.is_some() {
        if let Some(file_path) = effective_file {
            for cert in load_certs_from_file(Path::new(file_path))? {
                store.add(cert).map_err(|e| {
                    BridgeError::new(
                        ErrorKind::TlsError,
                        format!("failed adding SSL_CERT_FILE cert: {e}"),
                    )
                })?;
            }
        }
        if let Some(dir_path) = effective_dir {
            for cert in load_certs_from_dir(Path::new(dir_path))? {
                store.add(cert).map_err(|e| {
                    BridgeError::new(
                        ErrorKind::TlsError,
                        format!("failed adding SSL_CERT_DIR cert: {e}"),
                    )
                })?;
            }
        }
        if store.is_empty() {
            return Err(BridgeError::new(
                ErrorKind::TlsError,
                "configured SSL_CERT_FILE/SSL_CERT_DIR yielded zero trusted roots",
            ));
        }
        return Ok(store);
    }

    load_platform_native_roots(&mut store);
    store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    if store.is_empty() {
        return Err(BridgeError::new(
            ErrorKind::TlsError,
            "failed to load any TLS root certificates",
        ));
    }
    Ok(store)
}

fn alpn_protocols(enable_h2: bool) -> Vec<Vec<u8>> {
    if enable_h2 {
        vec![b"h2".to_vec(), b"http/1.1".to_vec()]
    } else {
        vec![b"http/1.1".to_vec()]
    }
}

pub fn build_client_config(opts: &TlsClientOptions) -> Result<Arc<ClientConfig>, BridgeError> {
    client_config_with_roots(opts, build_root_store(opts)?)
}

pub(crate) fn client_config_with_roots(
    opts: &TlsClientOptions,
    roots: RootCertStore,
) -> Result<Arc<ClientConfig>, BridgeError> {
    let provider = Arc::new(default_provider());
    let mut cfg = ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13, &rustls::version::TLS12])
        .map_err(|e| {
            BridgeError::new(
                ErrorKind::TlsError,
                format!("failed configuring TLS versions: {e}"),
            )
        })?
        .with_root_certificates(roots)
        .with_no_client_auth();
    cfg.alpn_protocols = alpn_protocols(opts.allow_http2);
    Ok(Arc::new(cfg))
}

pub fn build_server_config(
    cert_chain_pem: &str,
    private_key_pem: &str,
    enable_h2: bool,
) -> Result<Arc<ServerConfig>, BridgeError> {
    let certs = parse_pem_certs_bytes(cert_chain_pem.as_bytes(), "server cert_pem")?;
    if certs.is_empty() {
        return Err(BridgeError::new(
            ErrorKind::TlsError,
            "server cert_pem contained no certificates",
        ));
    }
    let mut key_reader = BufReader::new(private_key_pem.as_bytes());
    let key: PrivateKeyDer<'static> = rustls_pemfile::private_key(&mut key_reader)
        .map_err(|e| {
            BridgeError::new(
                ErrorKind::TlsError,
                format!("failed parsing server private key PEM: {e}"),
            )
        })?
        .ok_or_else(|| {
            BridgeError::new(
                ErrorKind::TlsError,
                "server key_pem contained no private key",
            )
        })?;
    let provider = Arc::new(default_provider());
    let mut cfg = ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13, &rustls::version::TLS12])
        .map_err(|e| {
            BridgeError::new(
                ErrorKind::TlsError,
                format!("failed configuring server TLS versions: {e}"),
            )
        })?
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| {
            BridgeError::new(
                ErrorKind::TlsError,
                format!("invalid server TLS certificate/key pair: {e}"),
            )
        })?;
    cfg.alpn_protocols = alpn_protocols(enable_h2);
    Ok(Arc::new(cfg))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explicit_ca_overrides_paths_and_alpn_matches_on_both_ends() -> Result<(), BridgeError> {
        let cert = crate::server::generate_loopback_ca_and_cert("localhost")?;
        let mut opts = TlsClientOptions {
            ca_cert_pem: Some(cert.ca_cert_pem),
            ssl_cert_file: Some("unused-file".into()),
            ssl_cert_dir: Some("unused-dir".into()),
            allow_http2: true,
        };
        assert_eq!(build_root_store(&opts)?.len(), 1);
        for h2 in [true, false] {
            opts.allow_http2 = h2;
            let client = build_client_config(&opts)?;
            let server = build_server_config(&cert.server_cert_pem, &cert.server_key_pem, h2)?;
            assert_eq!(client.alpn_protocols, server.alpn_protocols);
            assert_eq!(client.alpn_protocols.len(), if h2 { 2 } else { 1 });
            assert_eq!(
                client.alpn_protocols[0].as_slice(),
                if h2 { &b"h2"[..] } else { &b"http/1.1"[..] }
            );
        }
        assert!(build_server_config(&cert.server_cert_pem, "", false).is_err());
        assert!(build_server_config("", &cert.server_key_pem, false).is_err());
        Ok(())
    }

    #[test]
    fn invalid_explicit_ca_never_falls_back_to_system_roots() {
        for pem in [
            "not a certificate",
            "-----BEGIN CERTIFICATE-----\nAQID\n-----END CERTIFICATE-----",
            "-----BEGIN CERTIFICATE-----\n!\n-----END CERTIFICATE-----",
        ] {
            let opts = TlsClientOptions {
                ca_cert_pem: Some(pem.into()),
                ..Default::default()
            };
            assert_eq!(
                build_root_store(&opts).err().map(|e| e.kind()),
                Some(ErrorKind::TlsError)
            );
        }
    }
}
