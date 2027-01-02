use std::collections::BTreeMap;
use std::ffi::{CStr, c_char};
use std::io::{Read, Write};
use std::net::{IpAddr, TcpListener};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use rcgen::{
    BasicConstraints, CertificateParams, DnType, ExtendedKeyUsagePurpose, IsCa, KeyPair,
    KeyUsagePurpose, SanType,
};
use serde_json::Value as JsonValue;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener as AsyncTcpListener, TcpStream};
use tokio::sync::Notify;

use crate::client::{
    HttpSendRequest, RawHttpSendResponse, clear_client_pool, execute_http_send_raw, shared_runtime,
    test_execute_http_send_with_sharding, test_get_or_build_client,
    test_get_or_build_client_with_sharding, test_pool_clear_ignores_late_publish,
};
use crate::h2_guard::Http2HardeningConfig;
use crate::security::{ErrorKind, parse_http_method, validate_header_map, validate_url};
use crate::server::{
    RawServerRespond, ServerStartRequest, bind_reuseport_listeners, close_loopback_server,
    poll_server_request_raw, respond_server_request_raw, server_stats, start_loopback_server,
    test_acquire_all_active_slots, test_max_body_bytes, test_with_saturated_worker,
    test_worker_limits,
};
use crate::tls_roots::{TlsClientOptions, build_root_store, build_server_config};
use crate::{
    BIN_WIRE_VERSION, BinReader, MAX_INPUT_BYTES, STATUS_ERR, STATUS_OK, bin_put_bytes_u32,
    bin_put_str_u16, bin_write_headers, decode_http_send_bin, decode_server_respond_bin,
    headers_to_vec, tky_tls_client_pool_clear, tky_tls_http_send_bin, tky_tls_server_close,
    tky_tls_server_poll_bin, tky_tls_server_respond_bin, tky_tls_server_start,
    tky_tls_server_stats,
};

struct TestCerts {
    ca_pem: String,
    cert_pem: String,
    key_pem: String,
}

fn gen_test_certs(san_host: &str) -> TestCerts {
    let mut ca = CertificateParams::new(Vec::new()).unwrap();
    ca.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    ca.distinguished_name
        .push(DnType::CommonName, "Tky Test CA");
    ca.key_usages.push(KeyUsagePurpose::KeyCertSign);
    ca.key_usages.push(KeyUsagePurpose::CrlSign);
    let ca_key = KeyPair::generate().unwrap();
    let ca_cert = ca.self_signed(&ca_key).unwrap();

    let mut leaf = CertificateParams::new(Vec::new()).unwrap();
    leaf.distinguished_name
        .push(DnType::CommonName, "127.0.0.1");
    leaf.use_authority_key_identifier_extension = true;
    leaf.key_usages.push(KeyUsagePurpose::DigitalSignature);
    leaf.extended_key_usages
        .push(ExtendedKeyUsagePurpose::ServerAuth);
    leaf.subject_alt_names
        .push(SanType::DnsName("localhost".try_into().unwrap()));
    leaf.subject_alt_names
        .push(SanType::IpAddress(IpAddr::from([127, 0, 0, 1])));
    leaf.subject_alt_names
        .push(SanType::IpAddress("::1".parse::<IpAddr>().unwrap()));
    if !san_host.is_empty() && san_host != "localhost" && san_host != "127.0.0.1" {
        if let Ok(ip) = san_host.parse::<IpAddr>() {
            leaf.subject_alt_names.push(SanType::IpAddress(ip));
        } else {
            leaf.subject_alt_names
                .push(SanType::DnsName(san_host.try_into().unwrap()));
        }
    }
    let leaf_key = KeyPair::generate().unwrap();
    let leaf_cert = leaf.signed_by(&leaf_key, &ca_cert, &ca_key).unwrap();
    TestCerts {
        ca_pem: ca_cert.pem(),
        cert_pem: leaf_cert.pem(),
        key_pem: leaf_key.serialize_pem(),
    }
}

fn base_req(url: impl Into<String>, ca_pem: Option<String>) -> HttpSendRequest {
    HttpSendRequest {
        method: "GET".to_owned(),
        url: url.into(),
        headers: BTreeMap::new(),
        body: String::new(),
        connect_timeout_ms: 5000,
        total_timeout_ms: 5000,
        max_redirects: 5,
        max_response_body_bytes: 1024 * 1024,
        allow_http2: true,
        ca_cert_pem: ca_pem,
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
    }
}

fn tls_srv_req(certs: &TestCerts, enable_h2: bool, workers: usize) -> ServerStartRequest {
    ServerStartRequest {
        bind_addr: "127.0.0.1".to_owned(),
        port: 0,
        workers,
        cert_pem: Some(certs.cert_pem.clone()),
        key_pem: Some(certs.key_pem.clone()),
        enable_h2,
        h2_config: None,
    }
}

fn spawn_worker_pump<F>(
    handle: i64,
    workers: usize,
    stop: Arc<AtomicBool>,
    handler: F,
) -> Vec<std::thread::JoinHandle<()>>
where
    F: Fn(usize, crate::server::RawPolledRequest) -> RawServerRespond + Send + Sync + 'static,
{
    let handler = Arc::new(handler);
    (0..workers)
        .map(|w| {
            let stop = Arc::clone(&stop);
            let handler = Arc::clone(&handler);
            std::thread::spawn(move || {
                while !stop.load(Ordering::Acquire) {
                    let Ok(req) = poll_server_request_raw(handle, w as i64, 50) else {
                        break;
                    };
                    if !req.has_request {
                        continue;
                    }
                    let h = Arc::clone(&handler);
                    std::thread::spawn(move || {
                        let reply = h(w, req);
                        let _ = respond_server_request_raw(handle, reply);
                    });
                }
            })
        })
        .collect()
}

fn stop_pump(stop: &AtomicBool, threads: Vec<std::thread::JoinHandle<()>>) {
    stop.store(true, Ordering::Release);
    for t in threads {
        let _ = t.join();
    }
}

fn resp_ok(
    request_id: u64,
    status: u16,
    headers: Vec<(String, String)>,
    body: impl Into<Vec<u8>>,
) -> RawServerRespond {
    RawServerRespond {
        request_id,
        status,
        headers,
        body: body.into(),
    }
}

struct TestProxy {
    url: String,
    connects: Arc<AtomicU64>,
    auth_rejects: Arc<AtomicU64>,
    shutdown: Arc<Notify>,
}

impl TestProxy {
    fn start(required_auth: Option<&str>) -> Self {
        let rt = shared_runtime().unwrap();
        let std_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        std_listener.set_nonblocking(true).unwrap();
        let port = std_listener.local_addr().unwrap().port();
        let listener = rt
            .block_on(async move { AsyncTcpListener::from_std(std_listener) })
            .unwrap();
        let connects = Arc::new(AtomicU64::new(0));
        let auth_rejects = Arc::new(AtomicU64::new(0));
        let shutdown = Arc::new(Notify::new());
        let expected = required_auth.map(str::to_owned);
        let c = Arc::clone(&connects);
        let a = Arc::clone(&auth_rejects);
        let s = Arc::clone(&shutdown);
        rt.spawn(async move {
            loop {
                tokio::select! {
                    () = s.notified() => break,
                    acc = listener.accept() => {
                        let Ok((stream, _)) = acc else { break };
                        let (c, a, e) = (Arc::clone(&c), Arc::clone(&a), expected.clone());
                        tokio::spawn(async move {
                            let _ = serve_proxy_conn(stream, c, a, e).await;
                        });
                    }
                }
            }
        });
        Self {
            url: format!("http://127.0.0.1:{port}"),
            connects,
            auth_rejects,
            shutdown,
        }
    }
}

impl Drop for TestProxy {
    fn drop(&mut self) {
        self.shutdown.notify_waiters();
    }
}

async fn serve_proxy_conn(
    stream: TcpStream,
    connects: Arc<AtomicU64>,
    auth_rejects: Arc<AtomicU64>,
    expected_auth: Option<String>,
) -> std::io::Result<()> {
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    if reader.read_line(&mut line).await? == 0 {
        return Ok(());
    }
    let mut headers = Vec::new();
    let mut auth = None;
    loop {
        let mut h = String::new();
        if reader.read_line(&mut h).await? == 0 || h == "\r\n" || h == "\n" {
            break;
        }
        if let Some((k, v)) = h.trim_end().split_once(':')
            && k.eq_ignore_ascii_case("proxy-authorization")
        {
            auth = Some(v.trim().to_owned());
        }
        headers.push(h);
    }
    if let Some(exp) = expected_auth
        && auth.as_deref() != Some(exp.as_str())
    {
        auth_rejects.fetch_add(1, Ordering::Relaxed);
        let mut s = reader.into_inner();
        let _ = s
            .write_all(b"HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n")
            .await;
        return Ok(());
    }
    let parts: Vec<&str> = line.split_whitespace().collect();
    if parts.len() < 3 {
        return Ok(());
    }
    if parts[0].eq_ignore_ascii_case("CONNECT") {
        let mut up = TcpStream::connect(parts[1]).await?;
        connects.fetch_add(1, Ordering::Relaxed);
        let mut client = reader.into_inner();
        client
            .write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            .await?;
        let _ = tokio::io::copy_bidirectional(&mut client, &mut up).await;
        return Ok(());
    }
    let uri: http::Uri = parts[1].parse().map_err(|e: http::uri::InvalidUri| {
        std::io::Error::new(std::io::ErrorKind::InvalidInput, e)
    })?;
    let mut up = TcpStream::connect((
        uri.host().unwrap_or("127.0.0.1"),
        uri.port_u16().unwrap_or(80),
    ))
    .await?;
    let pq = uri
        .path_and_query()
        .map(http::uri::PathAndQuery::as_str)
        .unwrap_or("/");
    let mut out = format!("{} {pq} HTTP/1.1\r\n", parts[0]);
    for h in headers {
        if !h.to_ascii_lowercase().starts_with("proxy-") {
            out.push_str(&h);
        }
    }
    out.push_str("\r\n");
    up.write_all(out.as_bytes()).await?;
    let rest = reader.buffer().to_vec();
    if !rest.is_empty() {
        up.write_all(&rest).await?;
    }
    let mut client = reader.into_inner();
    let _ = tokio::io::copy_bidirectional(&mut client, &mut up).await;
    Ok(())
}

fn call_json(ptr: *const c_char) -> JsonValue {
    let s = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap();
    serde_json::from_str(s).unwrap()
}

fn resp_body_str(resp: &RawHttpSendResponse) -> String {
    String::from_utf8_lossy(&resp.body).into_owned()
}

#[test]
fn binary_decoders_and_error_paths() {
    let headers = [("x-test".to_owned(), "café".to_owned())];
    let mut send = vec![BIN_WIRE_VERSION, 3];
    send.extend_from_slice(&1_u64.to_le_bytes());
    send.extend_from_slice(&u64::MAX.to_le_bytes());
    send.extend_from_slice(&0_u32.to_le_bytes());
    send.extend_from_slice(&u32::MAX.to_le_bytes());
    for val in [
        "GET",
        "https://example.test/",
        "",
        "pem",
        "",
        "",
        "",
        "",
        "",
        "key",
    ] {
        bin_put_bytes_u32(&mut send, val.as_bytes());
    }
    bin_write_headers(&mut send, &headers);
    for end in 0..send.len() {
        assert_eq!(
            decode_http_send_bin(&send[..end]).err().map(|e| e.kind()),
            Some(ErrorKind::InvalidInput)
        );
    }
    let req = decode_http_send_bin(&send).unwrap();
    assert!(req.allow_http2 && req.ignore_env_proxy);
    assert_eq!(req.headers["x-test"], "café");
    assert_eq!(req.pool_key.as_deref(), Some("key"));
    assert!(req.ssl_cert_file.is_none());
    send[0] = 9;
    assert!(decode_http_send_bin(&send).is_err());

    let mut reply = vec![BIN_WIRE_VERSION];
    reply.extend_from_slice(&u64::MAX.to_le_bytes());
    reply.extend_from_slice(&201_u16.to_le_bytes());
    bin_write_headers(&mut reply, &headers);
    bin_put_bytes_u32(&mut reply, &[0, 255]);
    for end in 0..reply.len() {
        assert_eq!(
            decode_server_respond_bin(&reply[..end])
                .err()
                .map(|e| e.kind()),
            Some(ErrorKind::InvalidInput)
        );
    }
    let dec = decode_server_respond_bin(&reply).unwrap();
    assert_eq!(dec.status, 201);
    assert_eq!(dec.body, [0, 255]);

    let mut hmap = http::HeaderMap::new();
    hmap.append("x-test", http::HeaderValue::from_static("first"));
    hmap.append("x-test", http::HeaderValue::from_static("second"));
    assert_eq!(
        headers_to_vec(&hmap),
        [("x-test".to_owned(), "first, second".to_owned())]
    );

    unsafe {
        let mut out = std::ptr::null();
        let mut len = 0;
        assert_eq!(
            tky_tls_http_send_bin(std::ptr::null(), 0, &mut out, &mut len),
            STATUS_OK
        );
        assert_eq!(*out, 0);
        assert_eq!(
            tky_tls_server_respond_bin(
                0,
                std::ptr::null(),
                MAX_INPUT_BYTES + 1,
                &mut out,
                &mut len
            ),
            STATUS_OK
        );
        assert_eq!(*out, 0);
        assert_eq!(
            tky_tls_server_poll_bin(0, 0, 0, std::ptr::null_mut(), &mut len),
            STATUS_ERR
        );
        assert_eq!(
            tky_tls_http_send_bin(std::ptr::null(), 0, &mut out, std::ptr::null_mut()),
            STATUS_ERR
        );
        assert_eq!(call_json(tky_tls_client_pool_clear())["ok"], true);
        let started = call_json(tky_tls_server_start(c"{}".as_ptr()));
        let handle = started["handle"].as_i64().unwrap();
        assert_eq!(call_json(tky_tls_server_close(handle))["ok"], true);
        assert_eq!(call_json(tky_tls_server_stats(handle))["ok"], false);
    }
}

#[test]
fn security_and_tls_roots_validation() {
    for bad in [
        "",
        "http://a\r\nb",
        "file:///etc/passwd",
        "gopher://127.0.0.1:70/",
        "dict://127.0.0.1:2628/",
        "ftp://example.com/a",
        "http://",
    ] {
        assert_eq!(
            validate_url(bad).unwrap_err().kind(),
            ErrorKind::InvalidUrl,
            "{bad}"
        );
    }
    assert_eq!(parse_http_method("  ").unwrap(), http::Method::GET);
    for m in ["G ET", "P\nOST", "G\0ET"] {
        assert_eq!(
            parse_http_method(m).unwrap_err().kind(),
            ErrorKind::InvalidInput
        );
    }
    for (k, v) in [
        ("X", "a\r\nb"),
        ("X", "a\nb"),
        ("X", "a\0b"),
        ("bad name", "v"),
        ("", "v"),
    ] {
        let mut map = BTreeMap::new();
        map.insert(k.to_owned(), v.to_owned());
        assert_eq!(
            validate_header_map(&map).unwrap_err().kind(),
            ErrorKind::HeaderInjection
        );
    }
    let cert = gen_test_certs("localhost");
    let opts = TlsClientOptions {
        ca_cert_pem: Some(cert.ca_pem.clone()),
        ssl_cert_file: Some("unused".into()),
        ssl_cert_dir: Some("unused".into()),
        allow_http2: true,
        ..Default::default()
    };
    assert_eq!(build_root_store(&opts).unwrap().len(), 1);
    assert!(build_server_config(&cert.cert_pem, "", true).is_err());
    assert!(build_server_config("", &cert.key_pem, false).is_err());
    for bad_pem in [
        "not a cert",
        "-----BEGIN CERTIFICATE-----\nAQID\n-----END CERTIFICATE-----",
    ] {
        let bad_opts = TlsClientOptions {
            ca_cert_pem: Some(bad_pem.into()),
            ..Default::default()
        };
        assert_eq!(
            build_root_store(&bad_opts).unwrap_err().kind(),
            ErrorKind::TlsError
        );
    }
    assert!(
        build_root_store(&TlsClientOptions::default())
            .unwrap()
            .len()
            > 10
    );

    // Pool rotation & race check
    let dir = std::env::temp_dir().join(format!("tky-roots-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir(&dir).unwrap();
    let file = dir.join("ca.pem");
    let c1 = gen_test_certs("localhost");
    let c2 = gen_test_certs("localhost");
    std::fs::write(&file, c1.ca_pem).unwrap();
    let req = base_req("https://localhost/", None);
    let ropts = TlsClientOptions {
        ssl_cert_file: Some(file.to_str().unwrap().to_owned()),
        ssl_cert_dir: Some(dir.to_str().unwrap().to_owned()),
        allow_http2: true,
        ..Default::default()
    };
    let h2 = Http2HardeningConfig::default();
    let p1 = test_get_or_build_client(&req, &ropts, &h2).unwrap();
    assert!(Arc::ptr_eq(
        &p1,
        &test_get_or_build_client(&req, &ropts, &h2).unwrap()
    ));
    std::fs::write(&file, c2.ca_pem).unwrap();
    let p2 = test_get_or_build_client(&req, &ropts, &h2).unwrap();
    assert_ne!(p1.anchors, p2.anchors);
    std::fs::remove_file(&file).unwrap();
    assert!(test_get_or_build_client(&req, &ropts, &h2).is_err());
    let _ = std::fs::remove_dir_all(&dir);
    test_pool_clear_ignores_late_publish();
    assert!(
        execute_http_send_raw(HttpSendRequest {
            connect_timeout_ms: 0,
            ..base_req("http://127.0.0.1/", None)
        })
        .is_err()
    );
    assert!(
        execute_http_send_raw(HttpSendRequest {
            max_response_body_bytes: 0,
            ..base_req("http://127.0.0.1/", None)
        })
        .is_err()
    );
}

#[test]
fn https_h2_reuse_h1_fallback_untrusted_and_ipv6() {
    let certs = gen_test_certs("127.0.0.1");
    let srv = start_loopback_server(tls_srv_req(&certs, true, 1)).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let pump = spawn_worker_pump(srv.handle, srv.workers, Arc::clone(&stop), |_, r| {
        resp_ok(
            r.request_id,
            200,
            vec![("x-ver".into(), r.http_version_code.to_string())],
            b"hello-h2",
        )
    });

    // Untrusted CA must fail
    let untrusted = execute_http_send_raw(HttpSendRequest {
        pool_key: Some("untrusted".into()),
        ..base_req(format!("{}/hello", srv.base_url), None)
    });
    assert_eq!(untrusted.unwrap_err().kind(), ErrorKind::TlsError);
    let conns_before_ka = server_stats(srv.handle).unwrap().accepted_connections;

    // Trusted CA reuses single H2 connection sequentially (shard 0)
    for _ in 0..10 {
        let resp = execute_http_send_raw(HttpSendRequest {
            pool_key: Some("h2-ka".into()),
            ..base_req(
                format!("{}/hello", srv.base_url),
                Some(certs.ca_pem.clone()),
            )
        })
        .unwrap();
        assert_eq!(resp.status, 200);
        assert_eq!(resp.http_version_code, 2);
        assert_eq!(resp_body_str(&resp), "hello-h2");
    }
    let st = server_stats(srv.handle).unwrap();
    assert_eq!(st.total_requests, 10);
    assert_eq!(st.h2_requests, 10);
    assert_eq!(st.accepted_connections - conns_before_ka, 1);

    stop_pump(&stop, pump);
    close_loopback_server(srv.handle).unwrap();

    // H1 TLS fallback
    let h1_srv = start_loopback_server(tls_srv_req(&certs, false, 1)).unwrap();
    let stop1 = Arc::new(AtomicBool::new(false));
    let pump1 = spawn_worker_pump(h1_srv.handle, h1_srv.workers, Arc::clone(&stop1), |_, r| {
        resp_ok(r.request_id, 200, Vec::new(), b"hello-h1")
    });
    let r1 = execute_http_send_raw(HttpSendRequest {
        pool_key: Some("h1-fb".into()),
        ..base_req(
            format!("{}/fb", h1_srv.base_url),
            Some(certs.ca_pem.clone()),
        )
    })
    .unwrap();
    assert_eq!(r1.http_version_code, 1);
    assert_eq!(resp_body_str(&r1), "hello-h1");
    stop_pump(&stop1, pump1);
    close_loopback_server(h1_srv.handle).unwrap();

    // Configurable IPv6 bind_addr + ephemeral port
    if let Ok(v6) = start_loopback_server(ServerStartRequest {
        bind_addr: "::1".to_owned(),
        port: 0,
        workers: 2,
        cert_pem: None,
        key_pem: None,
        enable_h2: false,
        h2_config: None,
    }) {
        let stop6 = Arc::new(AtomicBool::new(false));
        let pump6 = spawn_worker_pump(v6.handle, v6.workers, Arc::clone(&stop6), |_, r| {
            resp_ok(r.request_id, 200, Vec::new(), b"v6-ok")
        });
        let rv6 = execute_http_send_raw(base_req(format!("{}/v6", v6.base_url), None)).unwrap();
        assert_eq!(resp_body_str(&rv6), "v6-ok");
        stop_pump(&stop6, pump6);
        close_loopback_server(v6.handle).unwrap();
    }
}

#[test]
fn redirects_ssrf_body_limit_timeouts_and_proxy() {
    let certs = gen_test_certs("127.0.0.1");
    let s1 = start_loopback_server(tls_srv_req(&certs, true, 1)).unwrap();
    let s2 = start_loopback_server(tls_srv_req(&certs, true, 1)).unwrap();
    let s2_base = s2.base_url.clone();
    let stop = Arc::new(AtomicBool::new(false));
    let p1 = spawn_worker_pump(
        s1.handle,
        s1.workers,
        Arc::clone(&stop),
        move |_, r| match r.raw_path.as_str() {
            "/to-cross" => resp_ok(
                r.request_id,
                302,
                vec![("location".into(), format!("{s2_base}/echo"))],
                b"",
            ),
            "/to-same" => resp_ok(
                r.request_id,
                302,
                vec![("location".into(), "/echo".into())],
                b"",
            ),
            "/to-file" => resp_ok(
                r.request_id,
                302,
                vec![("location".into(), "file:///etc/passwd".into())],
                b"",
            ),
            "/loop" => resp_ok(
                r.request_id,
                302,
                vec![("location".into(), "/loop".into())],
                b"",
            ),
            "/big" => resp_ok(r.request_id, 200, Vec::new(), vec![b'A'; 65_536]),
            "/slow" => {
                std::thread::sleep(Duration::from_millis(800));
                resp_ok(r.request_id, 200, Vec::new(), b"late")
            }
            _ => {
                let hdrs: BTreeMap<_, _> = r.headers.into_iter().collect();
                resp_ok(
                    r.request_id,
                    200,
                    Vec::new(),
                    serde_json::to_vec(&hdrs).unwrap(),
                )
            }
        },
    );
    let p2 = spawn_worker_pump(s2.handle, s2.workers, Arc::clone(&stop), |_, r| {
        let hdrs: BTreeMap<_, _> = r.headers.into_iter().collect();
        resp_ok(
            r.request_id,
            200,
            Vec::new(),
            serde_json::to_vec(&hdrs).unwrap(),
        )
    });

    let mut cred = BTreeMap::new();
    cred.insert("Authorization".into(), "Bearer secret".into());
    cred.insert("Cookie".into(), "sid=abc".into());
    cred.insert("Proxy-Authorization".into(), "Basic xyz".into());
    cred.insert("cf-aig-authorization".into(), "Bearer cf".into());
    cred.insert("x-api-key".into(), "key-123".into());
    cred.insert("X-Keep".into(), "yes".into());
    cred.insert("Accept".into(), "application/json".into());

    // Same-origin preserves credentials and custom headers
    let same = execute_http_send_raw(HttpSendRequest {
        headers: cred.clone(),
        ..base_req(
            format!("{}/to-same", s1.base_url),
            Some(certs.ca_pem.clone()),
        )
    })
    .unwrap();
    assert_eq!(same.redirect_count, 1);
    let same_j: JsonValue = serde_json::from_slice(&same.body).unwrap();
    assert_eq!(same_j["authorization"], "Bearer secret");
    assert_eq!(same_j["cookie"], "sid=abc");
    assert_eq!(same_j["cf-aig-authorization"], "Bearer cf");
    assert_eq!(same_j["x-api-key"], "key-123");
    assert_eq!(same_j["x-keep"], "yes");
    assert_eq!(same_j["accept"], "application/json");

    // Cross-origin drops all non-allowlisted headers (including custom creds and X-Keep) while preserving Accept
    let cross = execute_http_send_raw(HttpSendRequest {
        headers: cred,
        ..base_req(
            format!("{}/to-cross", s1.base_url),
            Some(certs.ca_pem.clone()),
        )
    })
    .unwrap();
    assert_eq!(cross.redirect_count, 1);
    let cross_j: JsonValue = serde_json::from_slice(&cross.body).unwrap();
    assert!(cross_j.get("authorization").is_none());
    assert!(cross_j.get("cookie").is_none());
    assert!(cross_j.get("proxy-authorization").is_none());
    assert!(cross_j.get("cf-aig-authorization").is_none());
    assert!(cross_j.get("x-api-key").is_none());
    assert!(cross_j.get("x-keep").is_none());
    assert_eq!(cross_j["accept"], "application/json");

    // max_redirects: 0 rejects a 302 redirect
    assert_eq!(
        execute_http_send_raw(HttpSendRequest {
            max_redirects: 0,
            ..base_req(
                format!("{}/to-same", s1.base_url),
                Some(certs.ca_pem.clone())
            )
        })
        .unwrap_err()
        .kind(),
        ErrorKind::RedirectLimit
    );

    // Redirect SSRF and loop limit
    assert_eq!(
        execute_http_send_raw(base_req(
            format!("{}/to-file", s1.base_url),
            Some(certs.ca_pem.clone())
        ))
        .unwrap_err()
        .kind(),
        ErrorKind::InvalidUrl
    );
    assert_eq!(
        execute_http_send_raw(HttpSendRequest {
            max_redirects: 2,
            ..base_req(format!("{}/loop", s1.base_url), Some(certs.ca_pem.clone()))
        })
        .unwrap_err()
        .kind(),
        ErrorKind::RedirectLimit
    );

    // Streaming body cap
    assert_eq!(
        execute_http_send_raw(HttpSendRequest {
            max_response_body_bytes: 4096,
            ..base_req(format!("{}/big", s1.base_url), Some(certs.ca_pem.clone()))
        })
        .unwrap_err()
        .kind(),
        ErrorKind::BodyTooLarge
    );

    // Total timeout
    assert_eq!(
        execute_http_send_raw(HttpSendRequest {
            total_timeout_ms: 150,
            ..base_req(format!("{}/slow", s1.base_url), Some(certs.ca_pem.clone()))
        })
        .unwrap_err()
        .kind(),
        ErrorKind::Timeout
    );

    // HTTPS CONNECT proxy + NO_PROXY bypass + invalid proxy URL
    let px = TestProxy::start(None);
    let proxied = execute_http_send_raw(HttpSendRequest {
        https_proxy: Some(px.url.clone()),
        pool_key: Some("via-px".into()),
        ..base_req(format!("{}/echo", s2.base_url), Some(certs.ca_pem.clone()))
    })
    .unwrap();
    assert_eq!(proxied.status, 200);
    assert_eq!(proxied.http_version_code, 2);
    let c1 = px.connects.load(Ordering::Relaxed);
    assert!(c1 >= 1);

    let bypassed = execute_http_send_raw(HttpSendRequest {
        https_proxy: Some(px.url.clone()),
        no_proxy: Some("127.0.0.1".into()),
        pool_key: Some("bypass-px".into()),
        ..base_req(format!("{}/echo", s2.base_url), Some(certs.ca_pem.clone()))
    })
    .unwrap();
    assert_eq!(bypassed.status, 200);
    assert_eq!(px.connects.load(Ordering::Relaxed), c1);

    assert_eq!(
        execute_http_send_raw(HttpSendRequest {
            https_proxy: Some("file:///bad".into()),
            ..base_req(format!("{}/echo", s2.base_url), Some(certs.ca_pem.clone()))
        })
        .unwrap_err()
        .kind(),
        ErrorKind::ProxyError
    );

    // Auth-gated proxy rejects missing credentials
    let auth_px = TestProxy::start(Some("Basic dXNlcjpwYXNz"));
    assert!(
        execute_http_send_raw(HttpSendRequest {
            https_proxy: Some(auth_px.url.clone()),
            pool_key: Some("auth-px".into()),
            ..base_req(format!("{}/echo", s2.base_url), Some(certs.ca_pem.clone()))
        })
        .is_err()
    );
    assert!(auth_px.auth_rejects.load(Ordering::Relaxed) >= 1);

    // Connect timeout against stalled TLS accept
    let stall_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let stall_port = stall_listener.local_addr().unwrap().port();
    let stall_stop = Arc::new(AtomicBool::new(false));
    let stall_flag = Arc::clone(&stall_stop);
    let stall_thread = std::thread::spawn(move || {
        stall_listener.set_nonblocking(true).unwrap();
        let mut held = Vec::new();
        while !stall_flag.load(Ordering::Acquire) {
            if let Ok((s, _)) = stall_listener.accept() {
                held.push(s);
            } else {
                std::thread::sleep(Duration::from_millis(20));
            }
        }
    });
    let ct_err = execute_http_send_raw(HttpSendRequest {
        connect_timeout_ms: 150,
        total_timeout_ms: 2000,
        pool_key: Some("stall".into()),
        ..base_req(
            format!("https://127.0.0.1:{stall_port}/"),
            Some(certs.ca_pem),
        )
    });
    stall_stop.store(true, Ordering::Release);
    let _ = stall_thread.join();
    assert_eq!(ct_err.unwrap_err().kind(), ErrorKind::Timeout);

    stop_pump(&stop, p1);
    stop_pump(&stop, p2);
    close_loopback_server(s1.handle).unwrap();
    close_loopback_server(s2.handle).unwrap();
}

#[test]
fn server_hardening_peer_ip_body_limit_headers_backpressure_and_rapid_reset() {
    let srv = start_loopback_server(ServerStartRequest {
        bind_addr: "127.0.0.1".to_owned(),
        port: 0,
        workers: 1,
        cert_pem: None,
        key_pem: None,
        enable_h2: false,
        h2_config: Some(Http2HardeningConfig {
            max_header_count: 8,
            max_header_list_size: 4096,
            max_decoded_header_bytes: 4096,
            ..Default::default()
        }),
    })
    .unwrap();

    // x-peer-ip spoof stripping
    let mut s = std::net::TcpStream::connect(("127.0.0.1", srv.port)).unwrap();
    write!(
        s,
        "GET / HTTP/1.1\r\nHost: localhost\r\nx-Peer-IP: 192.0.2.1\r\nConnection: close\r\n\r\n"
    )
    .unwrap();
    let polled = poll_server_request_raw(srv.handle, 0, 5000).unwrap();
    let peers: Vec<_> = polled
        .headers
        .iter()
        .filter(|(k, _)| k == "x-peer-ip")
        .map(|(_, v)| v.as_str())
        .collect();
    assert_eq!(peers, ["127.0.0.1"]);
    respond_server_request_raw(
        srv.handle,
        resp_ok(polled.request_id, 200, Vec::new(), b"ok"),
    )
    .unwrap();
    let mut out = String::new();
    s.read_to_string(&mut out).unwrap();
    assert!(out.starts_with("HTTP/1.1 200"));

    // Oversized Content-Length and chunked body -> 413
    let too_big = test_max_body_bytes() + 1;
    let send_raw = |hdrs: &str, body: &[u8]| -> String {
        let mut s = std::net::TcpStream::connect(("127.0.0.1", srv.port)).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        write!(
            s,
            "POST / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n{hdrs}\r\n"
        )
        .unwrap();
        let _ = s.write_all(body);
        let mut r = String::new();
        let _ = s.read_to_string(&mut r);
        r
    };
    assert!(send_raw(&format!("Content-Length: {too_big}\r\n"), &[]).starts_with("HTTP/1.1 413"));
    let mut chunk = format!("{too_big:x}\r\n").into_bytes();
    chunk.resize(chunk.len() + too_big, b'x');
    chunk.extend_from_slice(b"\r\n0\r\n\r\n");
    assert!(send_raw("Transfer-Encoding: chunked\r\n", &chunk).starts_with("HTTP/1.1 413"));

    // Header flood -> 431
    let mut flood_hdrs = String::new();
    for i in 0..20 {
        flood_hdrs.push_str(&format!("X-F-{i}: v\r\n"));
    }
    let flood_resp = send_raw(&flood_hdrs, &[]);
    assert!(
        flood_resp.is_empty()
            || flood_resp.starts_with("HTTP/1.1 431")
            || flood_resp.starts_with("HTTP/1.1 400")
    );
    assert!(
        !poll_server_request_raw(srv.handle, 0, 0)
            .unwrap()
            .has_request
    );

    // 503 backpressure on full slots and full queue
    test_with_saturated_worker(srv.handle, 0, false, || {
        assert!(send_raw("", &[]).starts_with("HTTP/1.1 503"));
    });
    test_with_saturated_worker(srv.handle, 0, true, || {
        assert!(send_raw("", &[]).starts_with("HTTP/1.1 503"));
    });
    close_loopback_server(srv.handle).unwrap();

    // Real H2 Rapid Reset burst
    let certs = gen_test_certs("127.0.0.1");
    let h2_srv = start_loopback_server(ServerStartRequest {
        bind_addr: "127.0.0.1".to_owned(),
        port: 0,
        workers: 1,
        cert_pem: Some(certs.cert_pem),
        key_pem: Some(certs.key_pem),
        enable_h2: true,
        h2_config: Some(Http2HardeningConfig {
            max_reset_streams_per_window: 3,
            max_concurrent_streams: 16,
            ..Default::default()
        }),
    })
    .unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let pump = spawn_worker_pump(h2_srv.handle, 1, Arc::clone(&stop), |_, r| {
        std::thread::sleep(Duration::from_millis(200));
        resp_ok(r.request_id, 200, Vec::new(), b"slow")
    });
    let port = h2_srv.port;
    let ca_pem = certs.ca_pem;
    shared_runtime().unwrap().block_on(async move {
        let roots = build_root_store(&TlsClientOptions {
            ca_cert_pem: Some(ca_pem),
            allow_http2: true,
            ..Default::default()
        })
        .unwrap();
        let cfg = crate::tls_roots::build_client_config(
            &TlsClientOptions {
                allow_http2: true,
                ..Default::default()
            },
            roots,
        )
        .unwrap();
        let connector = tokio_rustls::TlsConnector::from(Arc::new(cfg));
        let tcp = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let sn = rustls::pki_types::ServerName::try_from("127.0.0.1".to_owned()).unwrap();
        let tls = connector.connect(sn, tcp).await.unwrap();
        let (send_req, conn) = h2::client::handshake(tls).await.unwrap();
        let conn_task = tokio::spawn(conn);
        for _ in 0..40 {
            let Ok(mut ready) = send_req.clone().ready().await else {
                break;
            };
            let req = http::Request::builder()
                .method("GET")
                .uri(format!("https://127.0.0.1:{port}/slow"))
                .body(())
                .unwrap();
            match ready.send_request(req, true) {
                Ok((_, mut stream)) => stream.send_reset(h2::Reason::CANCEL),
                Err(_) => break,
            }
        }
        let _ = tokio::time::timeout(Duration::from_millis(300), conn_task).await;
    });
    stop_pump(&stop, pump);
    close_loopback_server(h2_srv.handle).unwrap();
}

#[test]
fn concurrency_client_sharding_reuseport_workers_and_h2_multiplex() {
    let certs = gen_test_certs("127.0.0.1");
    let _ = clear_client_pool();

    // 1a. Lazy OnceLock init + default threshold (32 concurrent/shard, max 8 shards)
    let unit_opts = TlsClientOptions {
        ca_cert_pem: Some(certs.ca_pem.clone()),
        allow_http2: true,
        ..Default::default()
    };
    let h2 = Http2HardeningConfig::default();
    let unit_req = HttpSendRequest {
        pool_key: Some("lazy-unit".into()),
        ..base_req("https://127.0.0.1/", Some(certs.ca_pem.clone()))
    };
    let sharded = test_get_or_build_client(&unit_req, &unit_opts, &h2).unwrap();
    assert_eq!(sharded.max_shards(), 8);
    assert_eq!(sharded.streams_per_shard(), 32);
    assert_eq!(sharded.initialized_shard_count(), 0);
    {
        let mut guards = Vec::with_capacity(32);
        for _ in 0..32 {
            let (idx, g) = sharded.test_acquire_shard().unwrap();
            assert_eq!(idx, 0);
            guards.push(g);
        }
        assert_eq!(sharded.initialized_shard_count(), 1);
        assert!(sharded.shard_is_init(0));
        for idx in 1..8 {
            assert!(!sharded.shard_is_init(idx));
        }
        let (idx33, _g33) = sharded.test_acquire_shard().unwrap();
        assert_eq!(idx33, 1);
        assert_eq!(sharded.initialized_shard_count(), 2);
        assert!(sharded.shard_is_init(1));
        for idx in 2..8 {
            assert!(!sharded.shard_is_init(idx));
        }
    }

    // 1b. Real H2 sharding with injected small threshold (max_shards=4, threshold=4)
    let inj_srv = start_loopback_server(tls_srv_req(&certs, true, 1)).unwrap();
    let stop_inj = Arc::new(AtomicBool::new(false));
    let pump_inj = spawn_worker_pump(inj_srv.handle, 1, Arc::clone(&stop_inj), |_, r| {
        std::thread::sleep(Duration::from_millis(120));
        resp_ok(r.request_id, 200, Vec::new(), b"inj")
    });
    let inj_req = HttpSendRequest {
        pool_key: Some("inj-shard-4".into()),
        ..base_req(
            format!("{}/s", inj_srv.base_url),
            Some(certs.ca_pem.clone()),
        )
    };
    let run_burst = |n: usize, pool_key: &str, max_shards: usize, threshold: usize, base: &str| {
        let handles: Vec<_> = (0..n)
            .map(|i| {
                let url = format!("{base}/s/{i}");
                let ca = certs.ca_pem.clone();
                let pk = pool_key.to_owned();
                std::thread::spawn(move || {
                    let r = test_execute_http_send_with_sharding(
                        HttpSendRequest {
                            pool_key: Some(pk),
                            ..base_req(url, Some(ca))
                        },
                        max_shards,
                        threshold,
                    )
                    .unwrap();
                    assert_eq!(r.status, 200);
                    assert_eq!(r.http_version_code, 2);
                })
            })
            .collect();
        for h in handles {
            h.join().unwrap();
        }
    };
    // Warm up shard 0 once so hyper populates the H2 pool before concurrent cold-start bursts.
    let warmup = test_execute_http_send_with_sharding(inj_req.clone(), 4, 4).unwrap();
    assert_eq!(warmup.http_version_code, 2);
    run_burst(4, "inj-shard-4", 4, 4, &inj_srv.base_url);
    let inj_entry =
        test_get_or_build_client_with_sharding(&inj_req, &unit_opts, &h2, 4, 4).unwrap();
    assert_eq!(inj_entry.initialized_shard_count(), 1);
    assert_eq!(
        server_stats(inj_srv.handle).unwrap().accepted_connections,
        1
    );

    run_burst(10, "inj-shard-4", 4, 4, &inj_srv.base_url);
    assert!(inj_entry.initialized_shard_count() >= 2);
    assert!(server_stats(inj_srv.handle).unwrap().accepted_connections >= 2);
    stop_pump(&stop_inj, pump_inj);
    close_loopback_server(inj_srv.handle).unwrap();

    // 1c. Real H2 sharding with default threshold=32, max_shards=8
    let shard_srv = start_loopback_server(tls_srv_req(&certs, true, 1)).unwrap();
    let stop1 = Arc::new(AtomicBool::new(false));
    let pump1 = spawn_worker_pump(shard_srv.handle, 1, Arc::clone(&stop1), |_, r| {
        std::thread::sleep(Duration::from_millis(150));
        resp_ok(r.request_id, 200, Vec::new(), b"sharded")
    });
    let low_key = "shard-default-low";
    let low_warmup = execute_http_send_raw(HttpSendRequest {
        pool_key: Some(low_key.into()),
        ..base_req(
            format!("{}/low/warmup", shard_srv.base_url),
            Some(certs.ca_pem.clone()),
        )
    })
    .unwrap();
    assert_eq!(low_warmup.http_version_code, 2);
    let low_handles: Vec<_> = (0..10)
        .map(|i| {
            let url = format!("{}/low/{i}", shard_srv.base_url);
            let ca = certs.ca_pem.clone();
            std::thread::spawn(move || {
                let r = execute_http_send_raw(HttpSendRequest {
                    pool_key: Some(low_key.into()),
                    ..base_req(url, Some(ca))
                })
                .unwrap();
                assert_eq!(r.status, 200);
                assert_eq!(r.http_version_code, 2);
            })
        })
        .collect();
    for h in low_handles {
        h.join().unwrap();
    }
    let low_entry = test_get_or_build_client(
        &HttpSendRequest {
            pool_key: Some(low_key.into()),
            ..base_req(
                format!("{}/low", shard_srv.base_url),
                Some(certs.ca_pem.clone()),
            )
        },
        &unit_opts,
        &h2,
    )
    .unwrap();
    let low_st = server_stats(shard_srv.handle).unwrap();
    assert_eq!(low_st.total_requests, 11);
    assert_eq!(low_st.accepted_connections, 1);
    assert_eq!(low_entry.initialized_shard_count(), 1);
    for idx in 1..8 {
        assert!(!low_entry.shard_is_init(idx));
    }

    let high_key = "shard-default-high";
    let high_handles: Vec<_> = (0..36)
        .map(|i| {
            let url = format!("{}/high/{i}", shard_srv.base_url);
            let ca = certs.ca_pem.clone();
            std::thread::spawn(move || {
                let r = execute_http_send_raw(HttpSendRequest {
                    pool_key: Some(high_key.into()),
                    ..base_req(url, Some(ca))
                })
                .unwrap();
                assert_eq!(r.status, 200);
                assert_eq!(r.http_version_code, 2);
            })
        })
        .collect();
    for h in high_handles {
        h.join().unwrap();
    }
    let high_entry = test_get_or_build_client(
        &HttpSendRequest {
            pool_key: Some(high_key.into()),
            ..base_req(
                format!("{}/high", shard_srv.base_url),
                Some(certs.ca_pem.clone()),
            )
        },
        &unit_opts,
        &h2,
    )
    .unwrap();
    let sst = server_stats(shard_srv.handle).unwrap();
    assert_eq!(sst.total_requests, 47);
    assert!(
        high_entry.initialized_shard_count() >= 2,
        "expected >=2 lazily initialized shards for 36 concurrent requests, got {}",
        high_entry.initialized_shard_count()
    );
    assert!(
        sst.accepted_connections >= 3,
        "expected 1 (low) + >=2 (high) conns, got {}",
        sst.accepted_connections
    );
    stop_pump(&stop1, pump1);
    close_loopback_server(shard_srv.handle).unwrap();

    // 2. Ephemeral :0 SO_REUSEPORT resolves one shared port across all sockets
    let (resolved_port, reuse_socks) =
        bind_reuseport_listeners(IpAddr::from([127, 0, 0, 1]), 0, 4).unwrap();
    assert!(resolved_port > 0);
    assert_eq!(reuse_socks.len(), 4);
    for sock in &reuse_socks {
        assert_eq!(sock.local_addr().unwrap().port(), resolved_port);
    }
    drop(reuse_socks);

    // 3. Server multi-worker dispatch distribution (shared resolved :0 port)
    let mw_srv = start_loopback_server(ServerStartRequest {
        bind_addr: "127.0.0.1".to_owned(),
        port: 0,
        workers: 4,
        cert_pem: None,
        key_pem: None,
        enable_h2: false,
        h2_config: None,
    })
    .unwrap();
    assert_eq!(mw_srv.workers, 4);
    let stop2 = Arc::new(AtomicBool::new(false));
    let pump2 = spawn_worker_pump(mw_srv.handle, 4, Arc::clone(&stop2), |w, r| {
        resp_ok(r.request_id, 200, Vec::new(), format!("w={w}"))
    });
    let mw_clients: Vec<_> = (0..32)
        .map(|i| {
            let port = mw_srv.port;
            std::thread::spawn(move || {
                let mut s = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
                write!(
                    s,
                    "GET /w/{i} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
                )
                .unwrap();
                let mut buf = String::new();
                s.read_to_string(&mut buf).unwrap();
                assert!(buf.starts_with("HTTP/1.1 200"));
            })
        })
        .collect();
    for c in mw_clients {
        c.join().unwrap();
    }
    let mwst = server_stats(mw_srv.handle).unwrap();
    assert_eq!(mwst.worker_count, 4);
    assert_eq!(mwst.total_requests, 32);
    assert!(
        mwst.dispatched_workers >= 2,
        "expected SO_REUSEPORT spread, got {}",
        mwst.dispatched_workers
    );
    stop_pump(&stop2, pump2);
    close_loopback_server(mw_srv.handle).unwrap();

    // 3. Single H2 connection multiplexes 6 concurrent 150ms requests without serialization
    let mux_srv = start_loopback_server(tls_srv_req(&certs, true, 1)).unwrap();
    let stop3 = Arc::new(AtomicBool::new(false));
    let pump3 = spawn_worker_pump(mux_srv.handle, 1, Arc::clone(&stop3), |_, r| {
        let d = if r.raw_path == "/fast" { 0 } else { 150 };
        if d > 0 {
            std::thread::sleep(Duration::from_millis(d));
        }
        resp_ok(r.request_id, 200, Vec::new(), r.raw_path.into_bytes())
    });
    let port = mux_srv.port;
    let ca_pem = certs.ca_pem;
    let elapsed = shared_runtime().unwrap().block_on(async move {
        let roots = build_root_store(&TlsClientOptions {
            ca_cert_pem: Some(ca_pem),
            allow_http2: true,
            ..Default::default()
        })
        .unwrap();
        let cfg = crate::tls_roots::build_client_config(
            &TlsClientOptions {
                allow_http2: true,
                ..Default::default()
            },
            roots,
        )
        .unwrap();
        let connector = tokio_rustls::TlsConnector::from(Arc::new(cfg));
        let tcp = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let sn = rustls::pki_types::ServerName::try_from("127.0.0.1".to_owned()).unwrap();
        let tls = connector.connect(sn, tcp).await.unwrap();
        let (send_req, conn) = h2::client::handshake(tls).await.unwrap();
        tokio::spawn(conn);
        let t0 = Instant::now();
        let mut tasks = Vec::new();
        for i in 0..6 {
            let mut ready = send_req.clone().ready().await.unwrap();
            let req = http::Request::builder()
                .method("GET")
                .uri(format!("https://127.0.0.1:{port}/s{i}"))
                .body(())
                .unwrap();
            let (resp_fut, _) = ready.send_request(req, true).unwrap();
            tasks.push(tokio::spawn(async move {
                let resp = resp_fut.await.unwrap();
                assert_eq!(resp.status(), 200);
            }));
        }
        for t in tasks {
            t.await.unwrap();
        }
        t0.elapsed()
    });
    let mxst = server_stats(mux_srv.handle).unwrap();
    assert_eq!(mxst.accepted_connections, 1);
    assert_eq!(mxst.h2_requests, 6);
    assert!(
        elapsed < Duration::from_millis(600),
        "H2 streams serialized: {elapsed:?}"
    );
    stop_pump(&stop3, pump3);
    close_loopback_server(mux_srv.handle).unwrap();
}

#[test]
fn binary_ffi_roundtrip() {
    let certs = gen_test_certs("127.0.0.1");
    let srv = start_loopback_server(tls_srv_req(&certs, true, 1)).unwrap();
    let srv_handle = srv.handle;
    let st = std::thread::spawn(move || {
        let mut op = std::ptr::null();
        let mut ol = 0;
        let rc = unsafe { tky_tls_server_poll_bin(srv_handle, 0, 5000, &mut op, &mut ol) };
        assert_eq!(rc, 0);
        let slice = unsafe { std::slice::from_raw_parts(op, ol) };
        assert_eq!(&slice[..2], &[1, 1]);
        let req_id = u64::from_le_bytes(slice[2..10].try_into().unwrap());
        let mut rb = vec![BIN_WIRE_VERSION];
        rb.extend_from_slice(&req_id.to_le_bytes());
        rb.extend_from_slice(&200_u16.to_le_bytes());
        rb.extend_from_slice(&1_u16.to_le_bytes());
        bin_put_str_u16(&mut rb, "x-srv");
        bin_put_bytes_u32(&mut rb, b"bin");
        bin_put_bytes_u32(&mut rb, b"hello-bin");
        let (mut rop, mut rol) = (std::ptr::null(), 0);
        assert_eq!(
            unsafe {
                tky_tls_server_respond_bin(srv_handle, rb.as_ptr(), rb.len(), &mut rop, &mut rol)
            },
            0
        );
        assert_eq!(unsafe { std::slice::from_raw_parts(rop, rol) }, &[1]);
    });
    let mut b = vec![BIN_WIRE_VERSION, 3];
    b.extend_from_slice(&5000_u64.to_le_bytes());
    b.extend_from_slice(&5000_u64.to_le_bytes());
    b.extend_from_slice(&0_u32.to_le_bytes());
    b.extend_from_slice(&(1024_u32 * 1024).to_le_bytes());
    for v in [
        "GET",
        &format!("{}/b", srv.base_url),
        "",
        &certs.ca_pem,
        "",
        "",
        "",
        "",
        "",
        "bin",
    ] {
        bin_put_bytes_u32(&mut b, v.as_bytes());
    }
    b.extend_from_slice(&0_u16.to_le_bytes());
    let (mut op, mut ol) = (std::ptr::null(), 0);
    assert_eq!(
        unsafe { tky_tls_http_send_bin(b.as_ptr(), b.len(), &mut op, &mut ol) },
        0
    );
    let mut r = BinReader::new(unsafe { std::slice::from_raw_parts(op, ol) });
    assert_eq!(r.read_u8().unwrap(), 1);
    assert_eq!(r.read_u16().unwrap(), 200);
    assert_eq!(r.read_u32().unwrap(), 0);
    assert_eq!(r.read_u8().unwrap(), 2);
    let _ = r.read_str_u32().unwrap();
    let _: Vec<(String, String)> = r.read_headers().unwrap();
    assert_eq!(r.read_str_u32().unwrap(), "hello-bin");
    st.join().unwrap();
    close_loopback_server(srv.handle).unwrap();
}

fn spawn_async_worker_pump<F, Fut>(
    handle: i64,
    workers: usize,
    stop: Arc<AtomicBool>,
    handler: F,
) -> Vec<std::thread::JoinHandle<()>>
where
    F: Fn(usize, crate::server::RawPolledRequest) -> Fut + Send + Sync + 'static,
    Fut: std::future::Future<Output = RawServerRespond> + Send + 'static,
{
    let handler = Arc::new(handler);
    let rt = shared_runtime().unwrap();
    (0..workers)
        .map(|w| {
            let stop = Arc::clone(&stop);
            let handler = Arc::clone(&handler);
            std::thread::spawn(move || {
                while !stop.load(Ordering::Acquire) {
                    let Ok(req) = poll_server_request_raw(handle, w as i64, 50) else {
                        break;
                    };
                    if !req.has_request {
                        continue;
                    }
                    let h = Arc::clone(&handler);
                    rt.spawn(async move {
                        let reply = h(w, req).await;
                        let _ = respond_server_request_raw(handle, reply);
                    });
                }
            })
        })
        .collect()
}

async fn run_single_h2_burst(
    port: u16,
    ca_pem: &str,
    prefix: &str,
    count: usize,
) -> (usize, usize) {
    let roots = build_root_store(&TlsClientOptions {
        ca_cert_pem: Some(ca_pem.to_owned()),
        allow_http2: true,
        ..Default::default()
    })
    .unwrap();
    let cfg = crate::tls_roots::build_client_config(
        &TlsClientOptions {
            allow_http2: true,
            ..Default::default()
        },
        roots,
    )
    .unwrap();
    let connector = tokio_rustls::TlsConnector::from(Arc::new(cfg));
    let tcp = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    let sn = rustls::pki_types::ServerName::try_from("127.0.0.1".to_owned()).unwrap();
    let tls = connector.connect(sn, tcp).await.unwrap();
    let (send_req, conn) = h2::client::handshake(tls).await.unwrap();
    let conn_task = tokio::spawn(conn);

    // Complete one warmup request so the client processes server SETTINGS before bursting.
    let mut ready = send_req.clone().ready().await.unwrap();
    let warmup_req = http::Request::builder()
        .method("GET")
        .uri(format!("https://127.0.0.1:{port}/warmup"))
        .body(())
        .unwrap();
    let (warmup_fut, _) = ready.send_request(warmup_req, true).unwrap();
    let warmup_resp = warmup_fut.await.unwrap();
    assert_eq!(warmup_resp.status(), 200);
    let mut warmup_body = warmup_resp.into_body();
    while let Some(chunk) = warmup_body.data().await {
        let chunk = chunk.unwrap();
        let _ = warmup_body.flow_control().release_capacity(chunk.len());
    }

    let mut tasks = Vec::with_capacity(count);
    for i in 0..count {
        let send = send_req.clone();
        let path = format!("/{prefix}/{i}");
        tasks.push(tokio::spawn(async move {
            let mut ready = send.ready().await.unwrap();
            let req = http::Request::builder()
                .method("GET")
                .uri(format!("https://127.0.0.1:{port}{path}"))
                .body(())
                .unwrap();
            let (resp_fut, _) = ready.send_request(req, true).unwrap();
            let resp = tokio::time::timeout(Duration::from_secs(10), resp_fut)
                .await
                .unwrap()
                .unwrap();
            let status = resp.status().as_u16();
            let mut body = resp.into_body();
            let mut bytes = Vec::new();
            while let Some(chunk) = body.data().await {
                let chunk = chunk.unwrap();
                bytes.extend_from_slice(&chunk);
                let _ = body.flow_control().release_capacity(chunk.len());
            }
            (status, path, bytes)
        }));
    }

    let mut ok = 0;
    let mut s503 = 0;
    for t in tasks {
        let (status, path, bytes) = t.await.unwrap();
        if status == 503 {
            s503 += 1;
        } else if status == 200 && bytes == format!("ok:{path}").into_bytes() {
            ok += 1;
        }
    }
    drop(send_req);
    let _ = tokio::time::timeout(Duration::from_secs(2), conn_task).await;
    (ok, s503)
}

#[test]
fn h2_single_connection_c128_c256_and_slot_wait_backpressure() {
    let certs = gen_test_certs("127.0.0.1");

    // 1. Default max_concurrent_streams=128 on 1 worker: c=128 simultaneous + c=256 queued over 1 conn each.
    let srv128 = start_loopback_server(tls_srv_req(&certs, true, 1)).unwrap();
    let (active128, queued128) = test_worker_limits(srv128.handle, 0);
    assert!(
        active128 >= 1024,
        "expected active >= 1024, got {active128}"
    );
    assert!(
        queued128 >= 2048,
        "expected queued >= 2048, got {queued128}"
    );
    let barrier128 = Arc::new(tokio::sync::Barrier::new(128));
    let stop128 = Arc::new(AtomicBool::new(false));
    let pump128 = spawn_async_worker_pump(srv128.handle, 1, Arc::clone(&stop128), move |_, r| {
        let barrier = Arc::clone(&barrier128);
        async move {
            if r.raw_path.starts_with("/s/") {
                let _ = tokio::time::timeout(Duration::from_secs(10), barrier.wait())
                    .await
                    .expect("c=128 H2 rendezvous timed out");
            } else if r.raw_path.starts_with("/q/") {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            let body = format!("ok:{}", r.raw_path);
            resp_ok(r.request_id, 200, Vec::new(), body)
        }
    });
    let (ok128, err503_128) = shared_runtime().unwrap().block_on(run_single_h2_burst(
        srv128.port,
        &certs.ca_pem,
        "s",
        128,
    ));
    assert_eq!(ok128, 128);
    assert_eq!(err503_128, 0);
    let st128 = server_stats(srv128.handle).unwrap();
    assert_eq!(st128.accepted_connections, 1);
    assert_eq!(st128.h2_requests, 129);

    let (ok_q256, err503_q256) = shared_runtime().unwrap().block_on(run_single_h2_burst(
        srv128.port,
        &certs.ca_pem,
        "q",
        256,
    ));
    assert_eq!(ok_q256, 256);
    assert_eq!(err503_q256, 0);
    let st_q256 = server_stats(srv128.handle).unwrap();
    assert_eq!(st_q256.accepted_connections, 2);
    assert_eq!(st_q256.h2_requests, 386);
    stop_pump(&stop128, pump128);
    close_loopback_server(srv128.handle).unwrap();

    // 2. max_concurrent_streams=256 on 1 worker: c=256 simultaneously active streams on 1 connection.
    let srv256 = start_loopback_server(ServerStartRequest {
        h2_config: Some(Http2HardeningConfig {
            max_concurrent_streams: 256,
            ..Default::default()
        }),
        ..tls_srv_req(&certs, true, 1)
    })
    .unwrap();
    let (active256, queued256) = test_worker_limits(srv256.handle, 0);
    assert!(
        active256 >= 2048,
        "expected active >= 2048, got {active256}"
    );
    assert!(
        queued256 >= 4096,
        "expected queued >= 4096, got {queued256}"
    );
    let barrier256 = Arc::new(tokio::sync::Barrier::new(256));
    let stop256 = Arc::new(AtomicBool::new(false));
    let pump256 = spawn_async_worker_pump(srv256.handle, 1, Arc::clone(&stop256), move |_, r| {
        let barrier = Arc::clone(&barrier256);
        async move {
            if r.raw_path.starts_with("/h/") {
                let _ = tokio::time::timeout(Duration::from_secs(10), barrier.wait())
                    .await
                    .expect("c=256 H2 rendezvous timed out");
            }
            let body = format!("ok:{}", r.raw_path);
            resp_ok(r.request_id, 200, Vec::new(), body)
        }
    });
    let (ok256, err503_256) = shared_runtime().unwrap().block_on(run_single_h2_burst(
        srv256.port,
        &certs.ca_pem,
        "h",
        256,
    ));
    assert_eq!(ok256, 256);
    assert_eq!(err503_256, 0);
    let st256 = server_stats(srv256.handle).unwrap();
    assert_eq!(st256.accepted_connections, 1);
    assert_eq!(st256.h2_requests, 257);
    stop_pump(&stop256, pump256);
    close_loopback_server(srv256.handle).unwrap();

    // 3. Exhausting active slots waits without spurious 503; close wakes waiters without deadlock.
    let wait_srv = start_loopback_server(ServerStartRequest {
        bind_addr: "127.0.0.1".to_owned(),
        port: 0,
        workers: 1,
        cert_pem: None,
        key_pem: None,
        enable_h2: false,
        h2_config: None,
    })
    .unwrap();
    let stop_wait = Arc::new(AtomicBool::new(false));
    let pump_wait = spawn_worker_pump(wait_srv.handle, 1, Arc::clone(&stop_wait), |_, r| {
        resp_ok(r.request_id, 200, Vec::new(), b"waited-ok")
    });
    let port = wait_srv.port;
    let send_h1 = move |path: &'static str| -> String {
        let mut s = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        write!(
            s,
            "GET {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
        let mut buf = String::new();
        let _ = s.read_to_string(&mut buf);
        buf
    };

    let held = test_acquire_all_active_slots(wait_srv.handle, 0);
    let done = Arc::new(AtomicBool::new(false));
    let done_c = Arc::clone(&done);
    let waiter = std::thread::spawn(move || {
        let resp = send_h1("/wait");
        done_c.store(true, Ordering::Release);
        resp
    });
    std::thread::sleep(Duration::from_millis(80));
    assert!(
        !done.load(Ordering::Acquire),
        "request returned prematurely instead of waiting on active slot"
    );
    drop(held);
    let waited_resp = waiter.join().unwrap();
    assert!(
        waited_resp.starts_with("HTTP/1.1 200"),
        "unexpected waiter response: {waited_resp}"
    );

    let held2 = test_acquire_all_active_slots(wait_srv.handle, 0);
    let shutdown_client = std::thread::spawn(move || send_h1("/shutdown"));
    std::thread::sleep(Duration::from_millis(60));
    let close_t0 = Instant::now();
    close_loopback_server(wait_srv.handle).unwrap();
    assert!(
        close_t0.elapsed() < Duration::from_secs(3),
        "close_loopback_server blocked on active-slot waiter"
    );
    drop(held2);
    let shutdown_resp = shutdown_client.join().unwrap();
    assert!(
        shutdown_resp.is_empty() || shutdown_resp.starts_with("HTTP/1.1 503"),
        "unexpected shutdown response: {shutdown_resp}"
    );
    stop_pump(&stop_wait, pump_wait);
}

static ENV_GUARD: std::sync::Mutex<()> = std::sync::Mutex::new(());

struct EnvRestore(Vec<(&'static str, Option<String>)>);

impl EnvRestore {
    fn set(vars: &[(&'static str, Option<&str>)]) -> Self {
        let mut prev = Vec::with_capacity(vars.len());
        for &(k, v) in vars {
            prev.push((k, std::env::var(k).ok()));
            unsafe {
                match v {
                    Some(val) => std::env::set_var(k, val),
                    None => std::env::remove_var(k),
                }
            }
        }
        Self(prev)
    }
}

impl Drop for EnvRestore {
    fn drop(&mut self) {
        for (k, v) in self.0.drain(..) {
            unsafe {
                match v {
                    Some(val) => std::env::set_var(k, val),
                    None => std::env::remove_var(k),
                }
            }
        }
    }
}

#[test]
fn redirect_downgrade_plaintext_h1_env_isolation_and_crl_revocation() {
    let certs = gen_test_certs("127.0.0.1");

    // 1. Plaintext server with enable_h2=false rejects HTTP/2 client preface.
    let h1_srv = start_loopback_server(ServerStartRequest {
        bind_addr: "127.0.0.1".to_owned(),
        port: 0,
        workers: 1,
        cert_pem: None,
        key_pem: None,
        enable_h2: false,
        h2_config: None,
    })
    .unwrap();
    {
        let mut s = std::net::TcpStream::connect(("127.0.0.1", h1_srv.port)).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        s.write_all(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n").unwrap();
        let mut buf = Vec::new();
        let _ = s.read_to_end(&mut buf);
        assert!(
            buf.is_empty() || buf.starts_with(b"HTTP/1.1 400"),
            "plaintext enable_h2=false must reject H2 preface, got {:?}",
            String::from_utf8_lossy(&buf)
        );
        assert_eq!(server_stats(h1_srv.handle).unwrap().h2_requests, 0);
    }
    let h1_base = h1_srv.base_url.clone();

    // 2. HTTPS-to-HTTP redirect downgrade is rejected as InvalidUrl.
    let tls_srv = start_loopback_server(tls_srv_req(&certs, true, 1)).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let pump = spawn_worker_pump(tls_srv.handle, 1, Arc::clone(&stop), move |_, r| {
        resp_ok(
            r.request_id,
            302,
            vec![("location".into(), format!("{h1_base}/plain"))],
            b"",
        )
    });
    assert_eq!(
        execute_http_send_raw(base_req(
            format!("{}/down", tls_srv.base_url),
            Some(certs.ca_pem.clone())
        ))
        .unwrap_err()
        .kind(),
        ErrorKind::InvalidUrl
    );
    stop_pump(&stop, pump);
    close_loopback_server(tls_srv.handle).unwrap();
    close_loopback_server(h1_srv.handle).unwrap();

    // 3. Explicit ssl_cert_file ignores ambient SSL_CERT_DIR, and ignore_env_proxy ignores HTTP_PROXY.
    {
        let _lock = ENV_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let dir = std::env::temp_dir().join(format!("tky-env-iso-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir(&dir).unwrap();
        let good_file = dir.join("good.pem");
        let amb_dir = dir.join("amb");
        std::fs::create_dir(&amb_dir).unwrap();
        let c_good = gen_test_certs("localhost");
        let c_amb = gen_test_certs("localhost");
        std::fs::write(&good_file, &c_good.ca_pem).unwrap();
        std::fs::write(amb_dir.join("amb.pem"), &c_amb.ca_pem).unwrap();
        let _restore = EnvRestore::set(&[
            ("SSL_CERT_DIR", Some(amb_dir.to_str().unwrap())),
            ("SSL_CERT_FILE", None),
        ]);
        let store = build_root_store(&TlsClientOptions {
            ssl_cert_file: Some(good_file.to_str().unwrap().to_owned()),
            ..Default::default()
        })
        .unwrap();
        assert_eq!(
            store.len(),
            1,
            "explicit ssl_cert_file must not mix ambient SSL_CERT_DIR"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
    {
        let _lock = ENV_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let dead_proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let dead_port = dead_proxy.local_addr().unwrap().port();
        drop(dead_proxy);
        let proxy_url = format!("http://127.0.0.1:{dead_port}");
        let _restore = EnvRestore::set(&[
            ("HTTP_PROXY", Some(&proxy_url)),
            ("http_proxy", Some(&proxy_url)),
            ("ALL_PROXY", Some(&proxy_url)),
            ("NO_PROXY", None),
        ]);
        let srv = start_loopback_server(ServerStartRequest {
            bind_addr: "127.0.0.1".to_owned(),
            port: 0,
            workers: 1,
            cert_pem: None,
            key_pem: None,
            enable_h2: false,
            h2_config: None,
        })
        .unwrap();
        let stop = Arc::new(AtomicBool::new(false));
        let pump = spawn_worker_pump(srv.handle, 1, Arc::clone(&stop), |_, r| {
            resp_ok(r.request_id, 200, Vec::new(), b"direct")
        });
        let resp = execute_http_send_raw(HttpSendRequest {
            ignore_env_proxy: true,
            pool_key: Some("ignore-env-px".into()),
            ..base_req(format!("{}/ok", srv.base_url), None)
        })
        .unwrap();
        assert_eq!(resp_body_str(&resp), "direct");
        stop_pump(&stop, pump);
        close_loopback_server(srv.handle).unwrap();
    }

    // 4. CRL revocation rejects revoked leaf cert and accepts unrevoked CRL.
    let mut ca = CertificateParams::new(Vec::new()).unwrap();
    ca.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    ca.distinguished_name
        .push(DnType::CommonName, "Tky CRL Test CA");
    ca.key_usages.push(KeyUsagePurpose::KeyCertSign);
    ca.key_usages.push(KeyUsagePurpose::CrlSign);
    let ca_key = KeyPair::generate().unwrap();
    let ca_cert = ca.self_signed(&ca_key).unwrap();

    let serial = rcgen::SerialNumber::from(vec![0x01, 0x02, 0x03]);
    let mut leaf = CertificateParams::new(Vec::new()).unwrap();
    leaf.serial_number = Some(serial.clone());
    leaf.distinguished_name
        .push(DnType::CommonName, "127.0.0.1");
    leaf.use_authority_key_identifier_extension = true;
    leaf.key_usages.push(KeyUsagePurpose::DigitalSignature);
    leaf.extended_key_usages
        .push(ExtendedKeyUsagePurpose::ServerAuth);
    leaf.subject_alt_names
        .push(SanType::IpAddress(IpAddr::from([127, 0, 0, 1])));
    let leaf_key = KeyPair::generate().unwrap();
    let leaf_cert = leaf.signed_by(&leaf_key, &ca_cert, &ca_key).unwrap();

    let empty_crl = rcgen::CertificateRevocationListParams {
        this_update: rcgen::date_time_ymd(2024, 1, 1),
        next_update: rcgen::date_time_ymd(2030, 1, 1),
        crl_number: rcgen::SerialNumber::from(1u64),
        issuing_distribution_point: None,
        revoked_certs: Vec::new(),
        key_identifier_method: rcgen::KeyIdMethod::Sha256,
    }
    .signed_by(&ca_cert, &ca_key)
    .unwrap()
    .pem()
    .unwrap();

    let revoked_crl = rcgen::CertificateRevocationListParams {
        this_update: rcgen::date_time_ymd(2024, 1, 1),
        next_update: rcgen::date_time_ymd(2030, 1, 1),
        crl_number: rcgen::SerialNumber::from(2u64),
        issuing_distribution_point: None,
        revoked_certs: vec![rcgen::RevokedCertParams {
            serial_number: serial,
            revocation_time: rcgen::date_time_ymd(2025, 1, 1),
            reason_code: Some(rcgen::RevocationReason::KeyCompromise),
            invalidity_date: None,
        }],
        key_identifier_method: rcgen::KeyIdMethod::Sha256,
    }
    .signed_by(&ca_cert, &ca_key)
    .unwrap()
    .pem()
    .unwrap();

    let crl_srv = start_loopback_server(ServerStartRequest {
        bind_addr: "127.0.0.1".to_owned(),
        port: 0,
        workers: 1,
        cert_pem: Some(leaf_cert.pem()),
        key_pem: Some(leaf_key.serialize_pem()),
        enable_h2: true,
        h2_config: None,
    })
    .unwrap();
    let stop_crl = Arc::new(AtomicBool::new(false));
    let pump_crl = spawn_worker_pump(crl_srv.handle, 1, Arc::clone(&stop_crl), |_, r| {
        resp_ok(r.request_id, 200, Vec::new(), b"crl-ok")
    });
    let ok_resp = execute_http_send_raw(HttpSendRequest {
        crl_pems: vec![empty_crl],
        crl_only_end_entity: true,
        pool_key: Some("crl-empty".into()),
        ..base_req(format!("{}/ok", crl_srv.base_url), Some(ca_cert.pem()))
    })
    .unwrap();
    assert_eq!(resp_body_str(&ok_resp), "crl-ok");
    let rev_err = execute_http_send_raw(HttpSendRequest {
        crl_pems: vec![revoked_crl],
        crl_only_end_entity: true,
        pool_key: Some("crl-revoked".into()),
        ..base_req(format!("{}/rev", crl_srv.base_url), Some(ca_cert.pem()))
    })
    .unwrap_err();
    assert_eq!(rev_err.kind(), ErrorKind::TlsError);
    stop_pump(&stop_crl, pump_crl);
    close_loopback_server(crl_srv.handle).unwrap();
}

#[test]
fn decode_http_send_bin_supports_legacy_and_crl_flags() {
    fn put_u32(out: &mut Vec<u8>, v: u32) {
        out.extend_from_slice(&v.to_le_bytes());
    }
    fn put_u64(out: &mut Vec<u8>, v: u64) {
        out.extend_from_slice(&v.to_le_bytes());
    }
    fn put_bytes(out: &mut Vec<u8>, s: &str) {
        put_u32(out, s.len() as u32);
        out.extend_from_slice(s.as_bytes());
    }
    fn base_frame(flags: u8) -> Vec<u8> {
        let mut buf = vec![1u8, flags];
        put_u64(&mut buf, 1000);
        put_u64(&mut buf, 5000);
        put_u32(&mut buf, 3);
        put_u32(&mut buf, 65536);
        put_bytes(&mut buf, "GET");
        put_bytes(&mut buf, "https://example.test/");
        put_bytes(&mut buf, "");
        for _ in 0..7 {
            put_bytes(&mut buf, "");
        }
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf
    }

    let legacy = crate::decode_http_send_bin(&base_frame(0x01)).unwrap();
    assert!(legacy.allow_http2);
    assert!(!legacy.ignore_env_proxy);
    assert!(!legacy.crl_only_end_entity);
    assert!(legacy.crl_pems.is_empty());

    let mut with_crl = base_frame(0x01 | 0x04 | 0x08);
    with_crl.extend_from_slice(&2u16.to_le_bytes());
    put_bytes(&mut with_crl, "-----BEGIN X509 CRL-----\na\n-----END X509 CRL-----");
    put_bytes(&mut with_crl, "-----BEGIN X509 CRL-----\nb\n-----END X509 CRL-----");
    let decoded = crate::decode_http_send_bin(&with_crl).unwrap();
    assert!(decoded.crl_only_end_entity);
    assert_eq!(decoded.crl_pems.len(), 2);
}

#[test]
fn content_range_parser_handles_valid_and_malformed_headers() {
    use crate::download::parse_content_range;
    assert_eq!(parse_content_range("bytes 10-99/100"), Some((Some(10), Some(100))));
    assert_eq!(parse_content_range("Bytes 0-0/1"), Some((Some(0), Some(1))));
    assert_eq!(parse_content_range("bytes 50-99/*"), Some((Some(50), None)));
    assert_eq!(parse_content_range("bytes */256"), Some((None, Some(256))));
    assert_eq!(parse_content_range("bytes */*"), Some((None, None)));
    assert_eq!(parse_content_range("items 0-1/2"), None);
    assert_eq!(parse_content_range("bytes 10-5/100"), None);
    assert_eq!(parse_content_range("bytes 0-100/100"), None);
    assert_eq!(parse_content_range("bytes abc-def/100"), None);
    assert_eq!(parse_content_range("bytes 0-1/bad"), None);
}

fn temp_test_dir(tag: &str) -> std::path::PathBuf {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "tky-tls-bridge-{tag}-{}-{nanos}",
        std::process::id()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn base_stream_req(url: impl Into<String>, ca_pem: Option<String>) -> crate::stream::StreamOpenRequest {
    crate::stream::StreamOpenRequest {
        method: "GET".to_owned(),
        url: url.into(),
        headers: BTreeMap::new(),
        body: Vec::new(),
        connect_timeout_ms: 5000,
        idle_timeout_ms: 5000,
        redirect_policy: crate::client::RedirectPolicy::Follow,
        max_redirects: 5,
        https_only: false,
        cancel_handle: 0,
        allow_http2: false,
        ca_cert_pem: ca_pem,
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
    }
}

fn base_download_req(
    url: impl Into<String>,
    dest_path: &std::path::Path,
    ca_pem: Option<String>,
) -> crate::download::DownloadRequest {
    crate::download::DownloadRequest {
        url: url.into(),
        dest_path: dest_path.to_str().unwrap().to_owned(),
        headers: BTreeMap::new(),
        connect_timeout_ms: 5000,
        idle_timeout_ms: 5000,
        redirect_policy: crate::client::RedirectPolicy::Follow,
        max_redirects: 5,
        max_bytes: 0,
        https_only: true,
        resume: false,
        accept_encoding_identity: true,
        cancel_handle: 0,
        progress_handle: 0,
        allow_http2: false,
        ca_cert_pem: ca_pem,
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
    }
}

#[test]
fn stream_chunked_sse_bounded_reads_and_idempotent_close() {
    let gate = Arc::new(Notify::new());
    let gate_srv = Arc::clone(&gate);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        let (mut sock, _) = listener.accept().unwrap();
        let mut req_buf = [0u8; 4096];
        let _ = sock.read(&mut req_buf).unwrap();
        let hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
        sock.write_all(hdr.as_bytes()).unwrap();
        let first = "data: first-event\n\n";
        write!(sock, "{:x}\r\n{first}\r\n", first.len()).unwrap();
        sock.flush().unwrap();
        shared_runtime().unwrap().block_on(gate_srv.notified());
        let second = "data: second-event-payload\n\n";
        write!(sock, "{:x}\r\n{second}\r\n0\r\n\r\n", second.len()).unwrap();
        sock.flush().unwrap();
    });

    let mut req = base_stream_req(format!("http://{addr}/sse"), None);
    req.pool_key = Some("test-stream-sse".into());
    let opened = crate::stream::open_http_stream_raw(req).unwrap();
    assert_eq!(opened.status, 200);
    // Open returned before the second chunk was sent; read the first chunk in small slices.
    let mut got = Vec::new();
    let c1 = crate::stream::read_http_stream_chunk_raw(opened.handle, 8).unwrap();
    assert!(!c1.eof);
    assert_eq!(c1.data.len(), 8);
    got.extend_from_slice(&c1.data);
    let c2 = crate::stream::read_http_stream_chunk_raw(opened.handle, 16).unwrap();
    assert!(!c2.eof);
    got.extend_from_slice(&c2.data);
    assert_eq!(String::from_utf8(got.clone()).unwrap(), "data: first-event\n\n");

    gate.notify_one();
    loop {
        let c = crate::stream::read_http_stream_chunk_raw(
            opened.handle,
            (crate::stream::MAX_STREAM_CHUNK_BYTES as i64) + 1024,
        )
        .unwrap();
        if c.eof {
            break;
        }
        got.extend_from_slice(&c.data);
    }
    assert_eq!(
        String::from_utf8(got).unwrap(),
        "data: first-event\n\ndata: second-event-payload\n\n"
    );
    assert_eq!(crate::stream::close_http_stream(opened.handle), 0);
    assert_eq!(crate::stream::close_http_stream(opened.handle), 0);
    assert_eq!(
        crate::stream::read_http_stream_chunk_raw(opened.handle, 64)
            .unwrap_err()
            .kind(),
        ErrorKind::InvalidInput
    );
    server.join().unwrap();
}

#[test]
fn stream_mid_abort_cancel_and_idle_timeout() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let addr = listener.local_addr().unwrap();
    let stop_srv = Arc::new(AtomicBool::new(false));
    let stop_flag = Arc::clone(&stop_srv);
    let server = std::thread::spawn(move || {
        let mut conns = Vec::new();
        while !stop_flag.load(Ordering::Acquire) {
            match listener.accept() {
                Ok((mut sock, _)) => {
                    let stop_inner = Arc::clone(&stop_flag);
                    conns.push(std::thread::spawn(move || {
                        let _ = sock.set_read_timeout(Some(Duration::from_millis(500)));
                        let mut req_buf = [0u8; 4096];
                        let _ = sock.read(&mut req_buf);
                        let hdr = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
                        let _ = sock.write_all(hdr.as_bytes());
                        let _ = sock.flush();
                        while !stop_inner.load(Ordering::Acquire) {
                            std::thread::sleep(Duration::from_millis(20));
                        }
                    }));
                }
                Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(_) => break,
            }
        }
        for c in conns {
            let _ = c.join();
        }
    });

    // 1. Mid-stream abort wakes blocked readChunk.
    let mut req1 = base_stream_req(format!("http://{addr}/stall1"), None);
    req1.idle_timeout_ms = 5000;
    let open1 = crate::stream::open_http_stream_raw(req1).unwrap();
    let h1 = open1.handle;
    let aborter = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(80));
        assert_eq!(crate::stream::abort_http_stream(h1), 0);
        assert_eq!(crate::stream::abort_http_stream(h1), 0);
    });
    let err1 = crate::stream::read_http_stream_chunk_raw(open1.handle, 1024).unwrap_err();
    aborter.join().unwrap();
    assert_eq!(err1.kind(), ErrorKind::Aborted);

    // 2. Cooperative CancelToken aborts blocked readChunk.
    let cancel_id = crate::client::cancel_new();
    let mut req2 = base_stream_req(format!("http://{addr}/stall2"), None);
    req2.idle_timeout_ms = 5000;
    req2.cancel_handle = cancel_id;
    let open2 = crate::stream::open_http_stream_raw(req2).unwrap();
    let triggerer = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(80));
        assert_eq!(crate::client::cancel_trigger(cancel_id), 0);
        assert_eq!(crate::client::cancel_trigger(cancel_id), 0);
    });
    let err2 = crate::stream::read_http_stream_chunk_raw(open2.handle, 1024).unwrap_err();
    triggerer.join().unwrap();
    assert_eq!(err2.kind(), ErrorKind::Aborted);
    assert_eq!(crate::stream::close_http_stream(open2.handle), 0);
    assert_eq!(crate::client::cancel_free(cancel_id), 0);

    // 3. Idle timeout triggers when server stalls.
    let mut req3 = base_stream_req(format!("http://{addr}/stall3"), None);
    req3.idle_timeout_ms = 120;
    let open3 = crate::stream::open_http_stream_raw(req3).unwrap();
    let err3 = crate::stream::read_http_stream_chunk_raw(open3.handle, 1024).unwrap_err();
    assert_eq!(err3.kind(), ErrorKind::Timeout);
    assert_eq!(crate::stream::close_http_stream(open3.handle), 0);

    stop_srv.store(true, Ordering::Release);
    server.join().unwrap();
}

#[test]
fn stream_redirect_policies_and_https_downgrade_rejection() {
    let certs = gen_test_certs("127.0.0.1");
    let http_hits = Arc::new(AtomicU64::new(0));
    let http_hits_srv = Arc::clone(&http_hits);
    let http_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let http_addr = http_listener.local_addr().unwrap();
    http_listener.set_nonblocking(true).unwrap();
    let stop_http = Arc::new(AtomicBool::new(false));
    let stop_http_srv = Arc::clone(&stop_http);
    let http_srv = std::thread::spawn(move || {
        while !stop_http_srv.load(Ordering::Acquire) {
            if let Ok((mut s, _)) = http_listener.accept() {
                http_hits_srv.fetch_add(1, Ordering::Relaxed);
                let _ = s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
            } else {
                std::thread::sleep(Duration::from_millis(10));
            }
        }
    });

    let srv = start_loopback_server(tls_srv_req(&certs, false, 1)).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let base = srv.base_url.clone();
    let downgrade_target = format!("http://{http_addr}/target");
    let threads = spawn_worker_pump(srv.handle, srv.workers, Arc::clone(&stop), move |_worker, req| {
        let (status, loc, body) = match req.raw_path.as_str() {
            "/redir" => (302, format!("{base}/final"), ""),
            "/hop1" => (302, format!("{base}/hop2"), ""),
            "/hop2" => (302, format!("{base}/final"), ""),
            "/downgrade" => (302, downgrade_target.clone(), ""),
            "/final" => (200, String::new(), "reached"),
            _ => (404, String::new(), "missing"),
        };
        let mut headers = Vec::new();
        if !loc.is_empty() {
            headers.push(("location".to_owned(), loc));
        }
        RawServerRespond {
            request_id: req.request_id,
            status,
            headers,
            body: body.as_bytes().to_vec(),
        }
    });

    let mut err_req = base_stream_req(format!("{}/redir", srv.base_url), Some(certs.ca_pem.clone()));
    err_req.redirect_policy = crate::client::RedirectPolicy::Error;
    assert_eq!(
        crate::stream::open_http_stream_raw(err_req).unwrap_err().kind(),
        ErrorKind::RedirectLimit
    );

    let mut none_req = base_stream_req(format!("{}/redir", srv.base_url), Some(certs.ca_pem.clone()));
    none_req.redirect_policy = crate::client::RedirectPolicy::None;
    let none_resp = crate::stream::open_http_stream_raw(none_req).unwrap();
    assert_eq!(none_resp.status, 302);
    assert_eq!(crate::stream::close_http_stream(none_resp.handle), 0);

    let mut follow_req = base_stream_req(format!("{}/redir", srv.base_url), Some(certs.ca_pem.clone()));
    follow_req.redirect_policy = crate::client::RedirectPolicy::Follow;
    follow_req.max_redirects = 2;
    let follow_resp = crate::stream::open_http_stream_raw(follow_req).unwrap();
    assert_eq!(follow_resp.status, 200);
    assert_eq!(follow_resp.redirect_count, 1);
    let chunk = crate::stream::read_http_stream_chunk_raw(follow_resp.handle, 64).unwrap();
    assert_eq!(chunk.data, b"reached");
    assert_eq!(crate::stream::close_http_stream(follow_resp.handle), 0);

    let mut max_req = base_stream_req(format!("{}/hop1", srv.base_url), Some(certs.ca_pem.clone()));
    max_req.max_redirects = 1;
    assert_eq!(
        crate::stream::open_http_stream_raw(max_req).unwrap_err().kind(),
        ErrorKind::RedirectLimit
    );

    let down_req = base_stream_req(format!("{}/downgrade", srv.base_url), Some(certs.ca_pem.clone()));
    assert_eq!(
        crate::stream::open_http_stream_raw(down_req).unwrap_err().kind(),
        ErrorKind::InvalidUrl
    );
    assert_eq!(http_hits.load(Ordering::Relaxed), 0);

    stop.store(true, Ordering::Release);
    stop_http.store(true, Ordering::Release);
    for t in threads {
        t.join().unwrap();
    }
    http_srv.join().unwrap();
    close_loopback_server(srv.handle).unwrap();
}

#[test]
fn download_fresh_resume_restart_416_https_only_mode_and_safety() {
    let dir = temp_test_dir("download");
    let certs = gen_test_certs("127.0.0.1");
    let payload: Vec<u8> = (0..(262_144 + 137)).map(|i| (i % 251) as u8).collect();
    let payload_srv = payload.clone();
    let saw_identity = Arc::new(AtomicBool::new(false));
    let saw_identity_srv = Arc::clone(&saw_identity);

    let http_hits = Arc::new(AtomicU64::new(0));
    let http_hits_srv = Arc::clone(&http_hits);
    let http_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let http_addr = http_listener.local_addr().unwrap();
    http_listener.set_nonblocking(true).unwrap();
    let stop_http = Arc::new(AtomicBool::new(false));
    let stop_http_srv = Arc::clone(&stop_http);
    let http_srv = std::thread::spawn(move || {
        while !stop_http_srv.load(Ordering::Acquire) {
            if let Ok((mut s, _)) = http_listener.accept() {
                http_hits_srv.fetch_add(1, Ordering::Relaxed);
                let _ = s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nno");
            } else {
                std::thread::sleep(Duration::from_millis(10));
            }
        }
    });

    let srv = start_loopback_server(tls_srv_req(&certs, false, 1)).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let base = srv.base_url.clone();
    let downgrade_target = format!("http://{http_addr}/file");
    let threads = spawn_worker_pump(srv.handle, srv.workers, Arc::clone(&stop), move |_worker, req| {
        if let Some((_, ae)) = req
            .headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("accept-encoding"))
            && ae == "identity"
        {
            saw_identity_srv.store(true, Ordering::Release);
        }
        let range_hdr = req
            .headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("range"))
            .map(|(_, v)| v.as_str());
        match req.raw_path.as_str() {
            "/file" => {
                if let Some(r) = range_hdr
                    && let Some(off_s) = r.strip_prefix("bytes=").and_then(|s| s.strip_suffix('-'))
                    && let Ok(off) = off_s.parse::<usize>()
                {
                    if off < payload_srv.len() {
                        let end = payload_srv.len() - 1;
                        return RawServerRespond {
                            request_id: req.request_id,
                            status: 206,
                            headers: vec![(
                                "content-range".into(),
                                format!("bytes {off}-{end}/{}", payload_srv.len()),
                            )],
                            body: payload_srv[off..].to_vec(),
                        };
                    }
                    return RawServerRespond {
                        request_id: req.request_id,
                        status: 416,
                        headers: vec![(
                            "content-range".into(),
                            format!("bytes */{}", payload_srv.len()),
                        )],
                        body: Vec::new(),
                    };
                }
                RawServerRespond {
                    request_id: req.request_id,
                    status: 200,
                    headers: Vec::new(),
                    body: payload_srv.clone(),
                }
            }
            "/restart" => RawServerRespond {
                request_id: req.request_id,
                status: 200,
                headers: Vec::new(),
                body: b"fresh-restart-body".to_vec(),
            },
            "/redir-https" => RawServerRespond {
                request_id: req.request_id,
                status: 302,
                headers: vec![("location".into(), format!("{base}/file"))],
                body: Vec::new(),
            },
            "/redir-http" => RawServerRespond {
                request_id: req.request_id,
                status: 302,
                headers: vec![("location".into(), downgrade_target.clone())],
                body: Vec::new(),
            },
            _ => RawServerRespond {
                request_id: req.request_id,
                status: 404,
                headers: Vec::new(),
                body: Vec::new(),
            },
        }
    });

    // 1. Fresh download creates 0o600 file and sends Accept-Encoding: identity.
    let fresh_path = dir.join("fresh.bin");
    let fresh_res = crate::download::execute_download_raw(base_download_req(
        format!("{}/file", srv.base_url),
        &fresh_path,
        Some(certs.ca_pem.clone()),
    ))
    .unwrap();
    assert_eq!(fresh_res.outcome, crate::download::DownloadOutcome::Downloaded);
    assert_eq!(fresh_res.status, 200);
    assert_eq!(fresh_res.total_file_bytes, payload.len() as u64);
    assert!(saw_identity.load(Ordering::Acquire));
    assert_eq!(std::fs::read(&fresh_path).unwrap(), payload);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&fresh_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }

    // 2. Resume (206) over HTTPS->HTTPS redirect appends remaining bytes cleanly.
    let part_path = dir.join("resume.bin");
    std::fs::write(&part_path, &payload[..100_000]).unwrap();
    let mut resume_req = base_download_req(
        format!("{}/redir-https", srv.base_url),
        &part_path,
        Some(certs.ca_pem.clone()),
    );
    resume_req.resume = true;
    let resume_res = crate::download::execute_download_raw(resume_req).unwrap();
    assert_eq!(resume_res.outcome, crate::download::DownloadOutcome::Resumed);
    assert_eq!(resume_res.status, 206);
    assert_eq!(resume_res.redirect_count, 1);
    assert_eq!(resume_res.resumed_from_bytes, 100_000);
    assert_eq!(resume_res.bytes_written, (payload.len() - 100_000) as u64);
    assert_eq!(resume_res.total_file_bytes, payload.len() as u64);
    assert_eq!(resume_res.content_range_total, Some(payload.len() as u64));
    assert_eq!(std::fs::read(&part_path).unwrap(), payload);

    // 3. 416 Range Not Satisfiable leaves file untouched and reports total.
    let mut sat_req = base_download_req(
        format!("{}/file", srv.base_url),
        &part_path,
        Some(certs.ca_pem.clone()),
    );
    sat_req.resume = true;
    let sat_res = crate::download::execute_download_raw(sat_req).unwrap();
    assert_eq!(
        sat_res.outcome,
        crate::download::DownloadOutcome::RangeNotSatisfiable
    );
    assert_eq!(sat_res.status, 416);
    assert_eq!(sat_res.bytes_written, 0);
    assert_eq!(sat_res.content_range_total, Some(payload.len() as u64));
    assert_eq!(std::fs::read(&part_path).unwrap(), payload);

    // 4. 200 OK on resume truncates and restarts cleanly.
    let restart_path = dir.join("restart.bin");
    std::fs::write(&restart_path, vec![0xAAu8; 50_000]).unwrap();
    let mut restart_req = base_download_req(
        format!("{}/restart", srv.base_url),
        &restart_path,
        Some(certs.ca_pem.clone()),
    );
    restart_req.resume = true;
    let restart_res = crate::download::execute_download_raw(restart_req).unwrap();
    assert_eq!(restart_res.outcome, crate::download::DownloadOutcome::Restarted);
    assert_eq!(restart_res.status, 200);
    assert_eq!(std::fs::read(&restart_path).unwrap(), b"fresh-restart-body");

    // 5. httpsOnly rejects initial http:// URL and HTTPS->HTTP redirect hop.
    let blocked_path = dir.join("blocked.bin");
    let http_err = crate::download::execute_download_raw(base_download_req(
        format!("http://{http_addr}/file"),
        &blocked_path,
        Some(certs.ca_pem.clone()),
    ))
    .unwrap_err();
    assert_eq!(http_err.kind(), ErrorKind::InvalidUrl);
    let downgrade_err = crate::download::execute_download_raw(base_download_req(
        format!("{}/redir-http", srv.base_url),
        &blocked_path,
        Some(certs.ca_pem.clone()),
    ))
    .unwrap_err();
    assert_eq!(downgrade_err.kind(), ErrorKind::InvalidUrl);
    assert!(!blocked_path.exists());
    assert_eq!(http_hits.load(Ordering::Relaxed), 0);

    // 6. Reject directory and symlink destinations.
    let dir_err = crate::download::execute_download_raw(base_download_req(
        format!("{}/file", srv.base_url),
        &dir,
        Some(certs.ca_pem.clone()),
    ))
    .unwrap_err();
    assert_eq!(dir_err.kind(), ErrorKind::IoError);
    #[cfg(unix)]
    {
        let link = dir.join("link.bin");
        std::os::unix::fs::symlink(&fresh_path, &link).unwrap();
        let sym_err = crate::download::execute_download_raw(base_download_req(
            format!("{}/file", srv.base_url),
            &link,
            Some(certs.ca_pem.clone()),
        ))
        .unwrap_err();
        assert_eq!(sym_err.kind(), ErrorKind::IoError);
    }

    stop.store(true, Ordering::Release);
    stop_http.store(true, Ordering::Release);
    for t in threads {
        t.join().unwrap();
    }
    http_srv.join().unwrap();
    close_loopback_server(srv.handle).unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn download_mid_stream_cancel_preserves_partial_bytes() {
    let dir = temp_test_dir("download-cancel");
    let dest = dir.join("partial.bin");
    let certs = gen_test_certs("127.0.0.1");
    let stop_srv = Arc::new(AtomicBool::new(false));
    let stop_flag = Arc::clone(&stop_srv);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let addr = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        let mut conns = Vec::new();
        while !stop_flag.load(Ordering::Acquire) {
            match listener.accept() {
                Ok((mut sock, _)) => {
                    let stop_inner = Arc::clone(&stop_flag);
                    conns.push(std::thread::spawn(move || {
                        let _ = sock.set_read_timeout(Some(Duration::from_millis(500)));
                        let mut req_buf = [0u8; 4096];
                        let _ = sock.read(&mut req_buf);
                        let hdr = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
                        let _ = sock.write_all(hdr.as_bytes());
                        let first = b"partial-prefix";
                        let _ = write!(sock, "{:x}\r\n", first.len());
                        let _ = sock.write_all(first);
                        let _ = sock.write_all(b"\r\n");
                        let _ = sock.flush();
                        while !stop_inner.load(Ordering::Acquire) {
                            std::thread::sleep(Duration::from_millis(20));
                        }
                    }));
                }
                Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(_) => break,
            }
        }
        for c in conns {
            let _ = c.join();
        }
    });

    let cancel_id = crate::client::cancel_new();
    let mut req = base_download_req(format!("http://{addr}/slow"), &dest, Some(certs.ca_pem));
    req.https_only = false;
    req.cancel_handle = cancel_id;
    let dest_watch = dest.clone();
    let triggerer = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline {
            if std::fs::read(&dest_watch).ok().as_deref() == Some(b"partial-prefix") {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(crate::client::cancel_trigger(cancel_id), 0);
    });
    let res = crate::download::execute_download_raw(req);
    stop_srv.store(true, Ordering::Release);
    triggerer.join().unwrap();
    server.join().unwrap();
    assert_eq!(res.unwrap_err().kind(), ErrorKind::Aborted);
    assert_eq!(std::fs::read(&dest).unwrap(), b"partial-prefix");
    assert_eq!(crate::client::cancel_free(cancel_id), 0);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn c_abi_stream_download_and_cancel_roundtrip() {
    let dir = temp_test_dir("cabi-stream-dl");
    let dest = dir.join("out.bin");
    let stop_srv = Arc::new(AtomicBool::new(false));
    let stop_flag = Arc::clone(&stop_srv);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let addr = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        while !stop_flag.load(Ordering::Acquire) {
            match listener.accept() {
                Ok((mut sock, _)) => {
                    let _ = sock.set_read_timeout(Some(Duration::from_millis(500)));
                    let mut req_buf = [0u8; 4096];
                    let _ = sock.read(&mut req_buf);
                    let _ = sock.write_all(
                        b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello",
                    );
                }
                Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(_) => break,
            }
        }
    });

    let url = format!("http://{addr}/hello");
    let mut stream_frame = vec![BIN_WIRE_VERSION, 2, 2];
    stream_frame.extend_from_slice(&5000u64.to_le_bytes());
    stream_frame.extend_from_slice(&5000u64.to_le_bytes());
    stream_frame.extend_from_slice(&3u32.to_le_bytes());
    stream_frame.extend_from_slice(&0u64.to_le_bytes());
    bin_put_bytes_u32(&mut stream_frame, b"GET");
    bin_put_bytes_u32(&mut stream_frame, url.as_bytes());
    bin_put_bytes_u32(&mut stream_frame, b"");
    for _ in 0..7 {
        bin_put_bytes_u32(&mut stream_frame, b"");
    }
    bin_write_headers(&mut stream_frame, &[]);

    let mut out_ptr: *const u8 = std::ptr::null();
    let mut out_len: usize = 0;
    assert_eq!(
        unsafe {
            crate::tky_tls_stream_open_bin(
                stream_frame.as_ptr(),
                stream_frame.len(),
                &mut out_ptr,
                &mut out_len,
            )
        },
        STATUS_OK
    );
    let open_bytes = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
    assert_eq!(open_bytes[0], 1);
    let handle = u64::from_le_bytes(open_bytes[1..9].try_into().unwrap()) as i64;
    let status = u16::from_le_bytes(open_bytes[9..11].try_into().unwrap());
    assert_eq!(status, 200);

    assert_eq!(
        unsafe { crate::tky_tls_stream_read_chunk_bin(handle, 16, &mut out_ptr, &mut out_len) },
        STATUS_OK
    );
    let chunk_bytes = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
    assert_eq!(chunk_bytes[0], 1);
    assert_eq!(chunk_bytes[1], 0);
    assert_eq!(&chunk_bytes[6..], b"hello");
    assert_eq!(crate::tky_tls_stream_close(handle), 0);

    let prog = crate::tky_tls_progress_new();
    assert!(prog > 0);
    let mut dl_frame = vec![BIN_WIRE_VERSION, 2 | 64 | 128, 2];
    dl_frame.extend_from_slice(&5000u64.to_le_bytes());
    dl_frame.extend_from_slice(&5000u64.to_le_bytes());
    dl_frame.extend_from_slice(&3u32.to_le_bytes());
    dl_frame.extend_from_slice(&0u64.to_le_bytes());
    dl_frame.extend_from_slice(&0u64.to_le_bytes());
    bin_put_bytes_u32(&mut dl_frame, url.as_bytes());
    bin_put_bytes_u32(&mut dl_frame, dest.to_str().unwrap().as_bytes());
    for _ in 0..7 {
        bin_put_bytes_u32(&mut dl_frame, b"");
    }
    bin_write_headers(&mut dl_frame, &[]);
    dl_frame.extend_from_slice(&(prog as u64).to_le_bytes());
    assert_eq!(
        unsafe {
            crate::tky_tls_download_bin(dl_frame.as_ptr(), dl_frame.len(), &mut out_ptr, &mut out_len)
        },
        STATUS_OK
    );
    let dl_bytes = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
    assert_eq!(dl_bytes[0], 1);
    assert_eq!(dl_bytes[1], crate::download::DownloadOutcome::Downloaded as u8);
    assert_eq!(std::fs::read(&dest).unwrap(), b"hello");

    assert_eq!(
        unsafe { crate::tky_tls_progress_read_bin(prog, &mut out_ptr, &mut out_len) },
        STATUS_OK
    );
    let prog_bytes = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
    assert_eq!(prog_bytes.len(), 27);
    assert_eq!(prog_bytes[0], 1);
    assert_eq!(prog_bytes[1], 1); // done
    assert_eq!(prog_bytes[2], 1); // has_total
    assert_eq!(u64::from_le_bytes(prog_bytes[3..11].try_into().unwrap()), 5);
    assert_eq!(u64::from_le_bytes(prog_bytes[11..19].try_into().unwrap()), 5);
    assert_eq!(u64::from_le_bytes(prog_bytes[19..27].try_into().unwrap()), 0);
    assert_eq!(crate::tky_tls_progress_free(prog), 0);

    let c = crate::tky_tls_cancel_new();
    assert!(c > 0);
    assert_eq!(crate::tky_tls_cancel_is_cancelled(c), 0);
    assert_eq!(crate::tky_tls_cancel_trigger(c), 0);
    assert_eq!(crate::tky_tls_cancel_is_cancelled(c), 1);
    assert_eq!(crate::tky_tls_cancel_free(c), 0);
    assert_eq!(crate::tky_tls_cancel_is_cancelled(c), 0);

    stop_srv.store(true, Ordering::Release);
    server.join().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn cancel_trigger_before_subscribe_and_between_stream_chunks_never_hangs() {
    // (a) Triggering CancelToken with 0 subscribers must still wake any later subscriber immediately.
    let c = crate::client::cancel_new();
    assert!(c > 0);
    crate::client::cancel_trigger(c);
    let tok = crate::client::cancel_lookup(c).unwrap();
    assert!(tok.as_ref().is_some_and(|t| t.is_cancelled()));
    shared_runtime().unwrap().block_on(async move {
        let mut rx = tok.as_ref().unwrap().subscribe();
        assert!(*rx.borrow());
        let res = tokio::time::timeout(
            Duration::from_millis(200),
            crate::client::wait_cancel(&tok),
        )
        .await;
        assert!(res.is_ok(), "wait_cancel hung after trigger-before-subscribe");
        let _ = rx.wait_for(|v| *v).await;
    });
    crate::client::cancel_free(c);

    // (b) Triggering CancelToken between stream chunks (when 0 subscribers are active)
    // must abort the next read immediately without hanging until idle_timeout.
    let release_server = Arc::new(AtomicBool::new(false));
    let release_flag = Arc::clone(&release_server);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        let (mut sock, _) = listener.accept().unwrap();
        let mut req_buf = [0u8; 4096];
        let _ = sock.read(&mut req_buf);
        let _ = write!(
            sock,
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: text/event-stream\r\n\r\n5\r\nfirst\r\n"
        );
        let _ = sock.flush();
        while !release_flag.load(Ordering::Acquire) {
            std::thread::sleep(Duration::from_millis(10));
        }
    });

    let c2 = crate::client::cancel_new();
    let open = crate::stream::open_http_stream_raw(crate::stream::StreamOpenRequest {
        method: "GET".to_owned(),
        url: format!("http://{addr}/sse"),
        headers: BTreeMap::new(),
        body: Vec::new(),
        connect_timeout_ms: 5000,
        idle_timeout_ms: 10_000,
        redirect_policy: crate::client::RedirectPolicy::None,
        max_redirects: 0,
        https_only: false,
        cancel_handle: c2,
        allow_http2: false,
        ca_cert_pem: None,
        ssl_cert_file: None,
        ssl_cert_dir: None,
        http_proxy: None,
        https_proxy: None,
        no_proxy: None,
        ignore_env_proxy: true,
        pool_key: Some("between-chunks-cancel".to_owned()),
        h2_config: None,
        crl_pems: Vec::new(),
        crl_only_end_entity: false,
    })
    .unwrap();
    let chunk1 = crate::stream::read_http_stream_chunk_raw(open.handle, 64).unwrap();
    assert!(!chunk1.eof);
    assert_eq!(chunk1.data, b"first");

    // Now 0 subscribers exist on `c2`; trigger cancel before calling read_chunk again.
    crate::client::cancel_trigger(c2);
    let started = std::time::Instant::now();
    let err2 = crate::stream::read_http_stream_chunk_raw(open.handle, 64).unwrap_err();
    assert_eq!(err2.kind(), ErrorKind::Aborted);
    assert!(
        started.elapsed() < Duration::from_secs(2),
        "second chunk read hung after between-chunk cancel"
    );
    crate::stream::close_http_stream(open.handle);
    crate::client::cancel_free(c2);
    release_server.store(true, Ordering::Release);
    server.join().unwrap();
}
