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

/// # Safety
/// The caller retains the open file descriptor and supplies distinct writable
/// buffers for the SHA-256 result (32 bytes) and the number of bytes read.
#[cfg(all(unix, feature = "c-abi"))]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_file_digest(fd: i32, hash: *mut u8, total: *mut u64) -> bool {
    use std::{
        fs::File,
        io::{ErrorKind, Read},
        mem::ManuallyDrop,
        os::fd::FromRawFd,
    };
    // SAFETY: the C runtime closes fd after this call.
    let mut file = ManuallyDrop::new(unsafe { File::from_raw_fd(fd) });
    let mut ctx = digest::Context::new(&digest::SHA256);
    let mut buffer = vec![0; 65536];
    let mut count = 0u64;
    loop {
        match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(n) => {
                ctx.update(&buffer[..n]);
                count += n as u64;
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(_) => return false,
        }
    }
    let result = ctx.finish();
    // SAFETY: fixed-size output buffers per caller contract.
    unsafe {
        std::ptr::copy_nonoverlapping(result.as_ref().as_ptr(), hash, 32);
        *total = count;
    }
    true
}
