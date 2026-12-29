use std::fs;
use std::io::BufReader;
use std::path::Path;
use std::sync::{Arc, OnceLock};

use rustls::client::WebPkiServerVerifier;
use rustls::crypto::aws_lc_rs::default_provider;
use rustls::pki_types::{CertificateDer, CertificateRevocationListDer, PrivateKeyDer};
use rustls::{ClientConfig, RootCertStore, ServerConfig};

use crate::security::{BridgeError, ErrorKind};

#[derive(Debug, Clone, Default, Hash, PartialEq, Eq)]
pub struct TlsClientOptions {
    pub ca_cert_pem: Option<String>,
    pub ssl_cert_file: Option<String>,
    pub ssl_cert_dir: Option<String>,
    pub allow_http2: bool,
    pub crl_pems: Vec<String>,
    pub crl_only_end_entity: bool,
}

static DEFAULT_ROOTS: OnceLock<RootCertStore> = OnceLock::new();

fn tls_err(msg: impl Into<String>) -> BridgeError {
    BridgeError::new(ErrorKind::TlsError, msg)
}

fn parse_pem_certs_bytes(
    bytes: &[u8],
    label: &str,
) -> Result<Vec<CertificateDer<'static>>, BridgeError> {
    let mut reader = BufReader::new(bytes);
    rustls_pemfile::certs(&mut reader)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| tls_err(format!("failed parsing PEM certificate from {label}: {e}")))
}

fn load_certs_from_file(path: &Path) -> Result<Vec<CertificateDer<'static>>, BridgeError> {
    let data = fs::read(path).map_err(|e| {
        tls_err(format!(
            "failed reading CA certificate file {}: {e}",
            path.display()
        ))
    })?;
    let certs = parse_pem_certs_bytes(&data, &path.display().to_string())?;
    if certs.is_empty() {
        return Err(tls_err(format!(
            "no certificates found in {}",
            path.display()
        )));
    }
    Ok(certs)
}

fn load_certs_from_dir(dir: &Path) -> Result<Vec<CertificateDer<'static>>, BridgeError> {
    let entries = fs::read_dir(dir).map_err(|e| {
        tls_err(format!(
            "failed reading CA certificate dir {}: {e}",
            dir.display()
        ))
    })?;
    let mut certs = Vec::new();
    for entry_res in entries {
        let path = entry_res
            .map_err(|e| {
                tls_err(format!(
                    "failed iterating CA certificate dir {}: {e}",
                    dir.display()
                ))
            })?
            .path();
        if path.is_file()
            && let Ok(data) = fs::read(&path)
            && let Ok(found) = parse_pem_certs_bytes(&data, &path.display().to_string())
        {
            certs.extend(found);
        }
    }
    if certs.is_empty() {
        return Err(tls_err(format!(
            "no certificates found in directory {}",
            dir.display()
        )));
    }
    Ok(certs)
}

fn non_empty_opt(raw: &Option<String>) -> Option<&str> {
    raw.as_deref().filter(|s| !s.is_empty())
}

fn add_certs(
    store: &mut RootCertStore,
    certs: Vec<CertificateDer<'static>>,
    label: &str,
) -> Result<(), BridgeError> {
    for cert in certs {
        store
            .add(cert)
            .map_err(|e| tls_err(format!("failed adding {label}: {e}")))?;
    }
    Ok(())
}

fn parse_pem_crls_bytes(
    bytes: &[u8],
    label: &str,
) -> Result<Vec<CertificateRevocationListDer<'static>>, BridgeError> {
    let mut reader = BufReader::new(bytes);
    rustls_pemfile::crls(&mut reader)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| tls_err(format!("failed parsing PEM CRL from {label}: {e}")))
}

fn default_root_store() -> &'static RootCertStore {
    DEFAULT_ROOTS.get_or_init(|| {
        let mut store = RootCertStore::empty();
        for cert in rustls_native_certs::load_native_certs().certs {
            let _ = store.add(cert);
        }
        if store.is_empty() {
            store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        }
        store
    })
}

pub(crate) fn build_root_store(opts: &TlsClientOptions) -> Result<RootCertStore, BridgeError> {
    if let Some(pem) = non_empty_opt(&opts.ca_cert_pem) {
        let certs = parse_pem_certs_bytes(pem.as_bytes(), "ca_cert_pem")?;
        if certs.is_empty() {
            return Err(tls_err("ca_cert_pem contained no valid certificates"));
        }
        let mut store = RootCertStore::empty();
        add_certs(&mut store, certs, "CA cert to trust store")?;
        return Ok(store);
    }

    let explicit_file = non_empty_opt(&opts.ssl_cert_file);
    let explicit_dir = non_empty_opt(&opts.ssl_cert_dir);
    let (env_file, env_dir) = if explicit_file.is_none() && explicit_dir.is_none() {
        (
            std::env::var("SSL_CERT_FILE")
                .ok()
                .filter(|s| !s.is_empty()),
            std::env::var("SSL_CERT_DIR").ok().filter(|s| !s.is_empty()),
        )
    } else {
        (None, None)
    };
    let file = explicit_file.or(env_file.as_deref());
    let dir = explicit_dir.or(env_dir.as_deref());
    if file.is_some() || dir.is_some() {
        let mut store = RootCertStore::empty();
        if let Some(p) = file {
            add_certs(
                &mut store,
                load_certs_from_file(Path::new(p))?,
                "SSL_CERT_FILE cert",
            )?;
        }
        if let Some(d) = dir {
            add_certs(
                &mut store,
                load_certs_from_dir(Path::new(d))?,
                "SSL_CERT_DIR cert",
            )?;
        }
        if store.is_empty() {
            return Err(tls_err(
                "configured SSL_CERT_FILE/SSL_CERT_DIR yielded zero trusted roots",
            ));
        }
        return Ok(store);
    }

    let store = default_root_store().clone();
    if store.is_empty() {
        return Err(tls_err("failed to load any TLS root certificates"));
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

pub(crate) fn build_client_config(
    opts: &TlsClientOptions,
    roots: RootCertStore,
) -> Result<ClientConfig, BridgeError> {
    let provider = Arc::new(default_provider());
    let builder = ClientConfig::builder_with_provider(Arc::clone(&provider))
        .with_protocol_versions(&[&rustls::version::TLS13, &rustls::version::TLS12])
        .map_err(|e| tls_err(format!("TLS versions error: {e}")))?;
    let mut cfg = if opts.crl_pems.is_empty() {
        builder.with_root_certificates(roots).with_no_client_auth()
    } else {
        let mut crls = Vec::new();
        for (idx, pem) in opts.crl_pems.iter().enumerate() {
            let parsed = parse_pem_crls_bytes(pem.as_bytes(), &format!("crl_pems[{idx}]"))?;
            if parsed.is_empty() {
                return Err(tls_err(format!(
                    "crl_pems[{idx}] contained no valid CRL entries"
                )));
            }
            crls.extend(parsed);
        }
        let mut verifier_builder =
            WebPkiServerVerifier::builder_with_provider(Arc::new(roots), provider).with_crls(crls);
        if opts.crl_only_end_entity {
            verifier_builder = verifier_builder.only_check_end_entity_revocation();
        }
        let verifier = verifier_builder
            .build()
            .map_err(|e| tls_err(format!("failed building CRL server verifier: {e}")))?;
        builder.with_webpki_verifier(verifier).with_no_client_auth()
    };
    cfg.alpn_protocols = alpn_protocols(opts.allow_http2);
    Ok(cfg)
}

pub fn build_server_config(
    cert_chain_pem: &str,
    private_key_pem: &str,
    enable_h2: bool,
) -> Result<Arc<ServerConfig>, BridgeError> {
    let certs = parse_pem_certs_bytes(cert_chain_pem.as_bytes(), "server cert_pem")?;
    if certs.is_empty() {
        return Err(tls_err("server cert_pem contained no certificates"));
    }
    let mut key_reader = BufReader::new(private_key_pem.as_bytes());
    let key: PrivateKeyDer<'static> = rustls_pemfile::private_key(&mut key_reader)
        .map_err(|e| tls_err(format!("failed parsing server private key PEM: {e}")))?
        .ok_or_else(|| tls_err("server key_pem contained no private key"))?;
    let mut cfg = ServerConfig::builder_with_provider(Arc::new(default_provider()))
        .with_protocol_versions(&[&rustls::version::TLS13, &rustls::version::TLS12])
        .map_err(|e| tls_err(format!("server TLS versions error: {e}")))?
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| tls_err(format!("invalid server TLS certificate/key pair: {e}")))?;
    cfg.alpn_protocols = alpn_protocols(enable_h2);
    Ok(Arc::new(cfg))
}
