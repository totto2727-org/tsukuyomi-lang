use aws_lc_rs::{
    constant_time, digest, hmac,
    signature::{self, Ed25519KeyPair, KeyPair},
};
use aws_lc_sys as lc;

/// Shared by native and Wasmtime. Empty means failure or a zero-length expansion.
pub fn dispatch(op: i64, a: &[u8], b: &[u8], c: &[u8], n: i64) -> Vec<u8> {
    match op {
        1 => digest::digest(&digest::SHA256, a).as_ref().to_vec(),
        2 => digest::digest(&digest::SHA512, a).as_ref().to_vec(),
        3 | 4 => {
            let algorithm = if op == 3 {
                hmac::HMAC_SHA256
            } else {
                hmac::HMAC_SHA512
            };
            hmac::sign(&hmac::Key::new(algorithm, a), b)
                .as_ref()
                .to_vec()
        }
        5 => vec![u8::from(
            constant_time::verify_slices_are_equal(a, b).is_ok(),
        )],
        6 | 7 => {
            let Ok(key) = Ed25519KeyPair::from_seed_unchecked(a) else {
                return vec![];
            };
            if op == 6 {
                key.public_key().as_ref().to_vec()
            } else {
                key.try_sign(b)
                    .map(|sig| sig.as_ref().to_vec())
                    .unwrap_or_default()
            }
        }
        8 => vec![u8::from(
            signature::UnparsedPublicKey::new(&signature::ED25519, a)
                .verify(b, c)
                .is_ok(),
        )],
        9 if (1..=8160).contains(&n) => {
            let mut out = vec![0; n as usize];
            // SAFETY: all buffers have the supplied lengths and out is disjoint.
            let ok = unsafe {
                lc::HKDF_expand(
                    out.as_mut_ptr(),
                    out.len(),
                    lc::EVP_sha256(),
                    a.as_ptr(),
                    a.len(),
                    b.as_ptr(),
                    b.len(),
                )
            };
            if ok == 1 { out } else { vec![] }
        }
        10 => {
            let mut out = vec![0; 16];
            // SAFETY: MD5 writes exactly 16 bytes. Only for UUID v3.
            if unsafe { lc::MD5(a.as_ptr(), a.len(), out.as_mut_ptr()) }.is_null() {
                vec![]
            } else {
                out
            }
        }
        11 => digest::digest(&digest::SHA1_FOR_LEGACY_USE_ONLY, a)
            .as_ref()
            .to_vec(),
        12 if a.len() == 32 => {
            let Ok(counter) = u32::try_from(n) else {
                return vec![];
            };
            let mut out = vec![0; 64];
            // SAFETY: 64-byte block, 32-byte key and 12-byte nonce.
            unsafe {
                lc::CRYPTO_chacha_20(
                    out.as_mut_ptr(),
                    [0; 64].as_ptr(),
                    64,
                    a.as_ptr(),
                    [0; 12].as_ptr(),
                    counter,
                )
            };
            out
        }
        13 => {
            let Ok(key) = aws_lc_rs::rsa::KeyPair::from_pkcs8(a) else {
                return vec![];
            };
            let mut out = vec![0; key.public_modulus_len()];
            if key
                .sign(
                    &signature::RSA_PKCS1_SHA256,
                    &aws_lc_rs::rand::SystemRandom::new(),
                    b,
                    &mut out,
                )
                .is_ok()
            {
                out
            } else {
                vec![]
            }
        }
        14 => {
            let Ok(key) = aws_lc_rs::rsa::PublicKey::from_der(a) else {
                return vec![];
            };
            if !(256..=1024).contains(&key.modulus_len()) {
                return vec![];
            }
            let verifier = signature::UnparsedPublicKey::new(
                &signature::RSA_PKCS1_2048_8192_SHA256,
                key.as_ref(),
            );
            vec![u8::from(verifier.verify(b, c).is_ok())]
        }
        _ => vec![],
    }
}

/// # Safety
/// Inputs must point to readable buffers of the specified lengths, even for
/// empty inputs. Output must have capacity for cap bytes and not alias inputs.
#[cfg(feature = "c-abi")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_bytes(
    op: i64,
    a: *const u8,
    al: usize,
    b: *const u8,
    bl: usize,
    c: *const u8,
    cl: usize,
    n: i64,
    out: *mut u8,
    cap: usize,
) -> usize {
    use std::slice::from_raw_parts;
    // SAFETY: the native adapter owns these buffers for the duration of this call.
    let bytes = unsafe {
        dispatch(
            op,
            from_raw_parts(a, al),
            from_raw_parts(b, bl),
            from_raw_parts(c, cl),
            n,
        )
    };
    if bytes.len() > cap {
        return 0;
    }
    // SAFETY: checked capacity above and disjoint output per caller contract.
    unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len()) };
    bytes.len()
}

#[cfg(all(test, feature = "e2e"))]
mod e2e;

const FILE_DIGEST_CHUNK_BYTES: usize = 65_536;
const MAX_FILE_PATH_BYTES: usize = 1_048_576;
const STATUS_OK: i32 = 0;
const STATUS_ERR: i32 = -1;

#[cfg(feature = "c-abi")]
std::thread_local! {
    static LAST_FILE_DIGEST_BIN: std::cell::RefCell<Vec<u8>> =
        std::cell::RefCell::new(Vec::with_capacity(64));
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum FileDigestErrorKind {
    NotFound = 1,
    PermissionDenied = 2,
    IsDirectory = 3,
    InvalidPath = 4,
    IoError = 5,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileDigestError {
    kind: FileDigestErrorKind,
    message: String,
}

impl FileDigestError {
    fn new(kind: FileDigestErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
        }
    }

    pub fn kind(&self) -> FileDigestErrorKind {
        self.kind
    }

    pub fn message(&self) -> &str {
        &self.message
    }
}

fn map_io_error(path: &str, err: &std::io::Error) -> FileDigestError {
    use std::io::ErrorKind;
    let kind = match err.kind() {
        ErrorKind::NotFound => FileDigestErrorKind::NotFound,
        ErrorKind::PermissionDenied => FileDigestErrorKind::PermissionDenied,
        ErrorKind::IsADirectory => FileDigestErrorKind::IsDirectory,
        _ => FileDigestErrorKind::IoError,
    };
    FileDigestError::new(kind, format!("failed to digest file '{path}': {err}"))
}

fn sha256_reader<R: std::io::Read>(reader: &mut R) -> std::io::Result<([u8; 32], u64)> {
    let mut ctx = digest::Context::new(&digest::SHA256);
    let mut buffer = vec![0u8; FILE_DIGEST_CHUNK_BYTES];
    let mut count = 0u64;
    loop {
        match reader.read(&mut buffer) {
            Ok(0) => break,
            Ok(n) => {
                ctx.update(&buffer[..n]);
                count = count.saturating_add(n as u64);
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    let finished = ctx.finish();
    let mut out = [0u8; 32];
    out.copy_from_slice(finished.as_ref());
    Ok((out, count))
}

/// Streams a regular file through `aws-lc-rs` SHA-256 in 64 KiB chunks.
pub fn sha256_file_bytes(path_bytes: &[u8]) -> Result<[u8; 32], FileDigestError> {
    if path_bytes.is_empty() {
        return Err(FileDigestError::new(
            FileDigestErrorKind::InvalidPath,
            "file path must not be empty",
        ));
    }
    if path_bytes.contains(&0) {
        return Err(FileDigestError::new(
            FileDigestErrorKind::InvalidPath,
            "file path must not contain NUL bytes",
        ));
    }
    let path = std::str::from_utf8(path_bytes).map_err(|e| {
        FileDigestError::new(
            FileDigestErrorKind::InvalidPath,
            format!("file path is not valid UTF-8: {e}"),
        )
    })?;
    let file = std::fs::File::open(path).map_err(|e| map_io_error(path, &e))?;
    let meta = file.metadata().map_err(|e| map_io_error(path, &e))?;
    if meta.is_dir() {
        return Err(FileDigestError::new(
            FileDigestErrorKind::IsDirectory,
            format!("cannot compute SHA-256 of directory '{path}'"),
        ));
    }
    if !meta.is_file() {
        return Err(FileDigestError::new(
            FileDigestErrorKind::IoError,
            format!("cannot compute SHA-256 of non-regular file '{path}'"),
        ));
    }
    #[cfg(all(unix, feature = "c-abi"))]
    {
        use std::os::fd::AsRawFd;
        let mut hash = [0u8; 32];
        let mut total = 0u64;
        // SAFETY: `file` stays alive for the duration of the call and `hash`/`total` are valid distinct outputs.
        let ok = unsafe { tky_crypto_file_digest(file.as_raw_fd(), hash.as_mut_ptr(), &mut total) };
        if ok {
            Ok(hash)
        } else {
            Err(FileDigestError::new(
                FileDigestErrorKind::IoError,
                format!("failed reading file '{path}' while computing SHA-256"),
            ))
        }
    }
    #[cfg(not(all(unix, feature = "c-abi")))]
    {
        let mut reader = file;
        sha256_reader(&mut reader)
            .map(|(hash, _)| hash)
            .map_err(|e| map_io_error(path, &e))
    }
}

/// # Safety
/// The caller retains the open file descriptor and supplies distinct writable
/// buffers for the SHA-256 result (32 bytes) and the number of bytes read.
#[cfg(all(unix, feature = "c-abi"))]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_file_digest(fd: i32, hash: *mut u8, total: *mut u64) -> bool {
    use std::{fs::File, mem::ManuallyDrop, os::fd::FromRawFd};
    if fd < 0 || hash.is_null() || total.is_null() {
        return false;
    }
    // SAFETY: the C runtime closes fd after this call.
    let mut file = ManuallyDrop::new(unsafe { File::from_raw_fd(fd) });
    let Ok((result, count)) = sha256_reader(&mut *file) else {
        return false;
    };
    // SAFETY: fixed-size output buffers per caller contract.
    unsafe {
        std::ptr::copy_nonoverlapping(result.as_ptr(), hash, 32);
        *total = count;
    }
    true
}

/// Binary wire ABI:
/// - ok (33 bytes): `[1u8, <32 SHA-256 bytes>]`
/// - err: `[0u8, <FileDigestErrorKind as u8>, <UTF-8 message bytes>]`
///
/// # Safety
/// `path_ptr` must be readable for `path_len` bytes when `path_len > 0`.
/// `out_ptr` and `out_len` must be valid writable pointers. Returned bytes
/// remain valid until the next call to this function on the same thread.
#[cfg(feature = "c-abi")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_sha256_file_bin(
    path_ptr: *const u8,
    path_len: usize,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return STATUS_ERR;
    }
    let result = if path_len > MAX_FILE_PATH_BYTES {
        Err(FileDigestError::new(
            FileDigestErrorKind::InvalidPath,
            "file path exceeds maximum length",
        ))
    } else if path_len > 0 && path_ptr.is_null() {
        Err(FileDigestError::new(
            FileDigestErrorKind::InvalidPath,
            "file path pointer is null",
        ))
    } else {
        let bytes = if path_len == 0 {
            &[]
        } else {
            // SAFETY: caller guarantees `path_ptr` is readable for `path_len` bytes.
            unsafe { std::slice::from_raw_parts(path_ptr, path_len) }
        };
        sha256_file_bytes(bytes)
    };
    LAST_FILE_DIGEST_BIN.with_borrow_mut(|buf| {
        buf.clear();
        match result {
            Ok(hash) => {
                buf.push(1);
                buf.extend_from_slice(&hash);
            }
            Err(err) => {
                buf.push(0);
                buf.push(err.kind() as u8);
                buf.extend_from_slice(err.message().as_bytes());
            }
        }
        // SAFETY: checked non-null output pointers above.
        unsafe {
            out_ptr.write(buf.as_ptr());
            out_len.write(buf.len());
        }
    });
    STATUS_OK
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn to_hex(bytes: &[u8]) -> String {
        let mut s = String::with_capacity(bytes.len() * 2);
        for b in bytes {
            use std::fmt::Write;
            let _ = write!(&mut s, "{b:02x}");
        }
        s
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "tky-crypto-bridge-test-{tag}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn sha256_file_known_vectors_and_multi_chunk() {
        let dir = temp_dir("vectors");
        let empty = dir.join("empty");
        fs::write(&empty, b"").unwrap();
        assert_eq!(
            to_hex(&sha256_file_bytes(empty.to_str().unwrap().as_bytes()).unwrap()),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );

        let abc = dir.join("abc");
        fs::write(&abc, b"abc").unwrap();
        assert_eq!(
            to_hex(&sha256_file_bytes(abc.to_str().unwrap().as_bytes()).unwrap()),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );

        let nist = dir.join("nist");
        fs::write(
            &nist,
            b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
        )
        .unwrap();
        assert_eq!(
            to_hex(&sha256_file_bytes(nist.to_str().unwrap().as_bytes()).unwrap()),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );

        for size in [65_536usize, 65_537, 204_800] {
            let data: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
            let p = dir.join(format!("chunk-{size}"));
            fs::write(&p, &data).unwrap();
            let expected = dispatch(1, &data, &[], &[], 0);
            let actual = sha256_file_bytes(p.to_str().unwrap().as_bytes()).unwrap();
            assert_eq!(actual.as_slice(), expected.as_slice());
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn sha256_file_error_kinds() {
        let dir = temp_dir("errors");
        let missing = dir.join("does-not-exist");
        assert_eq!(
            sha256_file_bytes(missing.to_str().unwrap().as_bytes())
                .unwrap_err()
                .kind(),
            FileDigestErrorKind::NotFound
        );
        assert_eq!(
            sha256_file_bytes(dir.to_str().unwrap().as_bytes())
                .unwrap_err()
                .kind(),
            FileDigestErrorKind::IsDirectory
        );
        assert_eq!(
            sha256_file_bytes(b"").unwrap_err().kind(),
            FileDigestErrorKind::InvalidPath
        );
        assert_eq!(
            sha256_file_bytes(b"/tmp/a\0b").unwrap_err().kind(),
            FileDigestErrorKind::InvalidPath
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let secret = dir.join("unreadable");
            fs::write(&secret, b"nope").unwrap();
            let orig = fs::metadata(&secret).unwrap().permissions();
            let mut perms = orig.clone();
            perms.set_mode(0o000);
            fs::set_permissions(&secret, perms).unwrap();
            let err = sha256_file_bytes(secret.to_str().unwrap().as_bytes());
            fs::set_permissions(&secret, orig).unwrap();
            // Root ignores mode 0000 read checks; assert only for non-root callers.
            if unsafe { libc_geteuid() } != 0 {
                assert_eq!(err.unwrap_err().kind(), FileDigestErrorKind::PermissionDenied);
            }
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    unsafe extern "C" {
        #[link_name = "geteuid"]
        fn libc_geteuid() -> u32;
    }

    #[cfg(feature = "c-abi")]
    #[test]
    fn c_abi_sha256_file_and_fd_guards() {
        let dir = temp_dir("cabi");
        let file_path = dir.join("hello");
        fs::write(&file_path, b"abc").unwrap();
        let raw_path = file_path.to_str().unwrap().as_bytes();

        let mut out_ptr: *const u8 = std::ptr::null();
        let mut out_len: usize = 0;
        assert_eq!(
            unsafe {
                tky_crypto_sha256_file_bin(raw_path.as_ptr(), raw_path.len(), std::ptr::null_mut(), &mut out_len)
            },
            STATUS_ERR
        );
        assert_eq!(
            unsafe {
                tky_crypto_sha256_file_bin(raw_path.as_ptr(), raw_path.len(), &mut out_ptr, std::ptr::null_mut())
            },
            STATUS_ERR
        );
        assert_eq!(
            unsafe {
                tky_crypto_sha256_file_bin(raw_path.as_ptr(), raw_path.len(), &mut out_ptr, &mut out_len)
            },
            STATUS_OK
        );
        let slice = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
        assert_eq!(slice.len(), 33);
        assert_eq!(slice[0], 1);
        assert_eq!(
            to_hex(&slice[1..]),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );

        assert_eq!(
            unsafe { tky_crypto_sha256_file_bin(std::ptr::null(), 0, &mut out_ptr, &mut out_len) },
            STATUS_OK
        );
        let err_slice = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
        assert_eq!(err_slice[0], 0);
        assert_eq!(err_slice[1], FileDigestErrorKind::InvalidPath as u8);

        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            let f = fs::File::open(&file_path).unwrap();
            let mut hash = [0u8; 32];
            let mut total = 0u64;
            assert!(unsafe { tky_crypto_file_digest(f.as_raw_fd(), hash.as_mut_ptr(), &mut total) });
            assert_eq!(total, 3);
            assert_eq!(
                to_hex(&hash),
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
            );
            assert!(!unsafe { tky_crypto_file_digest(-1, hash.as_mut_ptr(), &mut total) });
            assert!(!unsafe { tky_crypto_file_digest(f.as_raw_fd(), std::ptr::null_mut(), &mut total) });
            assert!(!unsafe { tky_crypto_file_digest(f.as_raw_fd(), hash.as_mut_ptr(), std::ptr::null_mut()) });
        }
        let _ = fs::remove_dir_all(&dir);
    }
}
