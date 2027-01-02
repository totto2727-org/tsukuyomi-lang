use aws_lc_sys as lc;

const EMPTY_BYTE: [u8; 1] = [0];
const RSA_OID: [u8; 9] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01];

#[inline]
fn c_ptr(bytes: &[u8]) -> *const u8 {
    if bytes.is_empty() {
        EMPTY_BYTE.as_ptr()
    } else {
        bytes.as_ptr()
    }
}

#[cfg(feature = "c-abi")]
#[inline]
unsafe fn slice_from_raw<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
    if len == 0 {
        &[]
    } else if ptr.is_null() {
        &[]
    } else {
        // SAFETY: caller guarantees `ptr` is readable for `len` bytes when `len > 0`.
        unsafe { std::slice::from_raw_parts(ptr, len) }
    }
}

struct RsaGuard(*mut lc::RSA);

impl Drop for RsaGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: owned pointer returned by `RSA_*_key_from_bytes`.
            unsafe { lc::RSA_free(self.0) };
        }
    }
}

/// Strict canonical ASN.1 DER TLV parser returning `(tag, value, rest)`.
fn parse_der_tlv(input: &[u8]) -> Option<(u8, &[u8], &[u8])> {
    let &tag = input.first()?;
    let &len0 = input.get(1)?;
    let (len, hdr_len) = if len0 < 0x80 {
        (usize::from(len0), 2usize)
    } else {
        let num_bytes = usize::from(len0 & 0x7f);
        if num_bytes == 0 || num_bytes > 4 {
            return None;
        }
        let len_bytes = input.get(2..2 + num_bytes)?;
        // Reject non-canonical leading zero or length encodable in short form.
        if len_bytes[0] == 0 {
            return None;
        }
        let mut len = 0usize;
        for &b in len_bytes {
            len = len.checked_shl(8)?.checked_add(usize::from(b))?;
        }
        if len < 0x80 {
            return None;
        }
        (len, 2 + num_bytes)
    };
    let end = hdr_len.checked_add(len)?;
    let value = input.get(hdr_len..end)?;
    let rest = input.get(end..)?;
    Some((tag, value, rest))
}

fn parse_rsa_alg_id(alg_seq_val: &[u8]) -> bool {
    let Some((0x06, oid, rest)) = parse_der_tlv(alg_seq_val) else {
        return false;
    };
    if oid != RSA_OID {
        return false;
    }
    match rest {
        [] => true,
        _ => matches!(parse_der_tlv(rest), Some((0x05, [], []))),
    }
}

/// Parses canonical PKCS#8 `PrivateKeyInfo` wrapping RSA private key DER.
fn unwrap_rsa_pkcs8(der: &[u8]) -> Option<&[u8]> {
    let (0x30, body, []) = parse_der_tlv(der)? else {
        return None;
    };
    let (0x02, [0], rest) = parse_der_tlv(body)? else {
        return None;
    };
    let (0x30, alg_val, rest) = parse_der_tlv(rest)? else {
        return None;
    };
    if !parse_rsa_alg_id(alg_val) {
        return None;
    }
    let (0x04, inner_key, rest) = parse_der_tlv(rest)? else {
        return None;
    };
    if !rest.is_empty() {
        // Allow optional [0] attributes only if canonically encoded with no trailing bytes.
        let (0xa0, _, tail) = parse_der_tlv(rest)? else {
            return None;
        };
        if !tail.is_empty() {
            return None;
        }
    }
    Some(inner_key)
}

/// Unwraps canonical `SubjectPublicKeyInfo` for RSA, or returns raw `RSAPublicKey` DER.
fn unwrap_rsa_spki_or_raw(der: &[u8]) -> Option<&[u8]> {
    let (0x30, body, []) = parse_der_tlv(der)? else {
        return None;
    };
    if let Some((0x30, alg_val, rest)) = parse_der_tlv(body) {
        if !parse_rsa_alg_id(alg_val) {
            return None;
        }
        let (0x03, bits, []) = parse_der_tlv(rest)? else {
            return None;
        };
        let (&0x00, inner_key) = bits.split_first()? else {
            return None;
        };
        Some(inner_key)
    } else {
        Some(der)
    }
}

fn sha256_into(a: &[u8], out: &mut [u8]) -> usize {
    if out.len() < 32 {
        return 0;
    }
    // SAFETY: `c_ptr(a)` is valid for `a.len()` bytes and `out` holds at least 32 bytes.
    let p = unsafe { lc::SHA256(c_ptr(a), a.len(), out.as_mut_ptr()) };
    if p.is_null() { 0 } else { 32 }
}

fn sha512_into(a: &[u8], out: &mut [u8]) -> usize {
    if out.len() < 64 {
        return 0;
    }
    // SAFETY: `c_ptr(a)` is valid for `a.len()` bytes and `out` holds at least 64 bytes.
    let p = unsafe { lc::SHA512(c_ptr(a), a.len(), out.as_mut_ptr()) };
    if p.is_null() { 0 } else { 64 }
}

fn hmac_into(op: i64, key: &[u8], msg: &[u8], out: &mut [u8]) -> usize {
    let (md, need) = match op {
        // SAFETY: returns static immutable EVP_MD descriptor.
        3 => (unsafe { lc::EVP_sha256() }, 32usize),
        4 => (unsafe { lc::EVP_sha512() }, 64usize),
        _ => return 0,
    };
    if out.len() < need {
        return 0;
    }
    let mut out_len: u32 = 0;
    // SAFETY: buffers are valid for their lengths and `out` holds `need` bytes.
    let p = unsafe {
        lc::HMAC(
            md,
            c_ptr(key).cast(),
            key.len(),
            c_ptr(msg),
            msg.len(),
            out.as_mut_ptr(),
            &mut out_len,
        )
    };
    if p.is_null() || out_len as usize != need {
        0
    } else {
        need
    }
}

fn ct_eq_into(a: &[u8], b: &[u8], out: &mut [u8]) -> usize {
    if out.is_empty() {
        return 0;
    }
    let eq = if a.len() != b.len() {
        false
    } else if a.is_empty() {
        true
    } else {
        // SAFETY: both slices have equal non-zero length.
        unsafe { lc::CRYPTO_memcmp(a.as_ptr().cast(), b.as_ptr().cast(), a.len()) == 0 }
    };
    out[0] = u8::from(eq);
    1
}

fn ed25519_into(op: i64, a: &[u8], b: &[u8], c: &[u8], out: &mut [u8]) -> usize {
    match op {
        6 => {
            if a.len() != 32 || out.len() < 32 {
                return 0;
            }
            let mut priv_key = [0u8; 64];
            // SAFETY: seed is 32 bytes, `out` >= 32 bytes, `priv_key` is 64 bytes.
            unsafe {
                lc::ED25519_keypair_from_seed(out.as_mut_ptr(), priv_key.as_mut_ptr(), a.as_ptr());
                lc::OPENSSL_cleanse(priv_key.as_mut_ptr().cast(), priv_key.len());
            }
            32
        }
        7 => {
            if a.len() != 32 || out.len() < 64 {
                return 0;
            }
            let mut pub_key = [0u8; 32];
            let mut priv_key = [0u8; 64];
            // SAFETY: seed is 32 bytes, `out` >= 64 bytes, `b` is valid for `b.len()`.
            let ok = unsafe {
                lc::ED25519_keypair_from_seed(pub_key.as_mut_ptr(), priv_key.as_mut_ptr(), a.as_ptr());
                let res = lc::ED25519_sign(out.as_mut_ptr(), c_ptr(b), b.len(), priv_key.as_ptr());
                lc::OPENSSL_cleanse(priv_key.as_mut_ptr().cast(), priv_key.len());
                res
            };
            if ok == 1 { 64 } else { 0 }
        }
        8 => {
            if out.is_empty() {
                return 0;
            }
            let ok = if a.len() == 32 && c.len() == 64 {
                // SAFETY: `a` is 32 bytes, `c` is 64 bytes, `b` is valid for `b.len()`.
                unsafe { lc::ED25519_verify(c_ptr(b), b.len(), c.as_ptr(), a.as_ptr()) == 1 }
            } else {
                false
            };
            out[0] = u8::from(ok);
            1
        }
        _ => 0,
    }
}

fn hkdf_into(prk: &[u8], info: &[u8], n: i64, out: &mut [u8]) -> usize {
    if !(1..=8160).contains(&n) {
        return 0;
    }
    let need = n as usize;
    if out.len() < need {
        return 0;
    }
    // SAFETY: all buffers have the supplied lengths and `out` is disjoint.
    let ok = unsafe {
        lc::HKDF_expand(
            out.as_mut_ptr(),
            need,
            lc::EVP_sha256(),
            c_ptr(prk),
            prk.len(),
            c_ptr(info),
            info.len(),
        )
    };
    if ok == 1 { need } else { 0 }
}

fn legacy_hash_into(op: i64, a: &[u8], out: &mut [u8]) -> usize {
    match op {
        10 => {
            if out.len() < 16 {
                return 0;
            }
            // SAFETY: MD5 writes exactly 16 bytes. Only for UUID v3.
            if unsafe { lc::MD5(c_ptr(a), a.len(), out.as_mut_ptr()) }.is_null() {
                0
            } else {
                16
            }
        }
        11 => {
            if out.len() < 20 {
                return 0;
            }
            // SAFETY: SHA1 writes exactly 20 bytes. Legacy compatibility only.
            if unsafe { lc::SHA1(c_ptr(a), a.len(), out.as_mut_ptr()) }.is_null() {
                0
            } else {
                20
            }
        }
        _ => 0,
    }
}

fn chacha20_into(key: &[u8], counter: i64, out: &mut [u8]) -> usize {
    if key.len() != 32 || out.len() < 64 {
        return 0;
    }
    let Ok(ctr) = u32::try_from(counter) else {
        return 0;
    };
    // SAFETY: 64-byte block, 32-byte key and 12-byte zero nonce.
    unsafe {
        lc::CRYPTO_chacha_20(
            out.as_mut_ptr(),
            [0u8; 64].as_ptr(),
            64,
            key.as_ptr(),
            [0u8; 12].as_ptr(),
            ctr,
        );
    }
    64
}

fn rsa_into(op: i64, a: &[u8], b: &[u8], c: &[u8], out: &mut [u8]) -> usize {
    match op {
        13 => {
            let Some(rsa_der) = unwrap_rsa_pkcs8(a) else {
                return 0;
            };
            // SAFETY: `rsa_der` is valid for `rsa_der.len()` bytes.
            let rsa = RsaGuard(unsafe {
                lc::RSA_private_key_from_bytes(c_ptr(rsa_der), rsa_der.len())
            });
            if rsa.0.is_null() {
                return 0;
            }
            // SAFETY: `rsa.0` is non-null.
            let mod_len = unsafe { lc::RSA_size(rsa.0) } as usize;
            if !(256..=1024).contains(&mod_len) || out.len() < mod_len {
                return 0;
            }
            let mut digest = [0u8; 32];
            if sha256_into(b, &mut digest) != 32 {
                return 0;
            }
            let mut sig_len: u32 = 0;
            // SAFETY: `out` has capacity `>= mod_len` and `rsa.0` is valid.
            let ok = unsafe {
                lc::RSA_sign(
                    lc::NID_sha256,
                    digest.as_ptr(),
                    digest.len(),
                    out.as_mut_ptr(),
                    &mut sig_len,
                    rsa.0,
                )
            };
            if ok == 1 && sig_len as usize == mod_len {
                mod_len
            } else {
                0
            }
        }
        14 => {
            if out.is_empty() {
                return 0;
            }
            let Some(rsa_der) = unwrap_rsa_spki_or_raw(a) else {
                return 0;
            };
            // SAFETY: `rsa_der` is valid for `rsa_der.len()` bytes.
            let rsa = RsaGuard(unsafe {
                lc::RSA_public_key_from_bytes(c_ptr(rsa_der), rsa_der.len())
            });
            if rsa.0.is_null() {
                return 0;
            }
            // SAFETY: `rsa.0` is non-null.
            let mod_len = unsafe { lc::RSA_size(rsa.0) } as usize;
            if !(256..=1024).contains(&mod_len) {
                return 0;
            }
            let mut digest = [0u8; 32];
            if sha256_into(b, &mut digest) != 32 {
                return 0;
            }
            let ok = if c.len() == mod_len {
                // SAFETY: `digest` is 32 bytes, `c` is `mod_len` bytes, `rsa.0` is valid.
                unsafe {
                    lc::RSA_verify(
                        lc::NID_sha256,
                        digest.as_ptr(),
                        digest.len(),
                        c.as_ptr(),
                        c.len(),
                        rsa.0,
                    ) == 1
                }
            } else {
                false
            };
            out[0] = u8::from(ok);
            1
        }
        _ => 0,
    }
}

/// Shared by native and Wasmtime. Empty means failure or a zero-length expansion.
pub fn dispatch(op: i64, a: &[u8], b: &[u8], c: &[u8], n: i64) -> Vec<u8> {
    let cap = match op {
        1 | 3 | 6 => 32,
        2 | 4 | 7 | 12 => 64,
        5 | 8 | 14 => 1,
        9 if (1..=8160).contains(&n) => n as usize,
        10 => 16,
        11 => 20,
        13 => 1024,
        _ => return vec![],
    };
    let mut out = vec![0u8; cap];
    let written = match op {
        1 => sha256_into(a, &mut out),
        2 => sha512_into(a, &mut out),
        3 | 4 => hmac_into(op, a, b, &mut out),
        5 => ct_eq_into(a, b, &mut out),
        6..=8 => ed25519_into(op, a, b, c, &mut out),
        9 => hkdf_into(a, b, n, &mut out),
        10 | 11 => legacy_hash_into(op, a, &mut out),
        12 => chacha20_into(a, n, &mut out),
        13 | 14 => rsa_into(op, a, b, c, &mut out),
        _ => 0,
    };
    out.truncate(written);
    out
}

/// # Safety
/// `a` must be readable for `al` bytes when `al > 0`. `out` must be writable for `cap` bytes.
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_sha256_raw(
    a: *const u8,
    al: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    if out.is_null() {
        return 0;
    }
    sha256_into(unsafe { slice_from_raw(a, al) }, unsafe {
        std::slice::from_raw_parts_mut(out, cap)
    })
}

/// # Safety
/// `a` must be readable for `al` bytes when `al > 0`. `out` must be writable for `cap` bytes.
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_sha512_raw(
    a: *const u8,
    al: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    if out.is_null() {
        return 0;
    }
    sha512_into(unsafe { slice_from_raw(a, al) }, unsafe {
        std::slice::from_raw_parts_mut(out, cap)
    })
}

/// # Safety
/// Input pointers must be readable for their lengths when non-zero. `out` must hold `cap` bytes.
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_hmac_raw(
    op: i64,
    key: *const u8,
    kl: usize,
    msg: *const u8,
    ml: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    if out.is_null() {
        return 0;
    }
    hmac_into(
        op,
        unsafe { slice_from_raw(key, kl) },
        unsafe { slice_from_raw(msg, ml) },
        unsafe { std::slice::from_raw_parts_mut(out, cap) },
    )
}

/// # Safety
/// Input pointers must be readable for their lengths when non-zero. `out` must hold `cap` bytes.
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_ct_eq_raw(
    a: *const u8,
    al: usize,
    b: *const u8,
    bl: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    if out.is_null() {
        return 0;
    }
    ct_eq_into(
        unsafe { slice_from_raw(a, al) },
        unsafe { slice_from_raw(b, bl) },
        unsafe { std::slice::from_raw_parts_mut(out, cap) },
    )
}

/// # Safety
/// Input pointers must be readable for their lengths when non-zero. `out` must hold `cap` bytes.
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_ed25519_raw(
    op: i64,
    a: *const u8,
    al: usize,
    b: *const u8,
    bl: usize,
    c: *const u8,
    cl: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    if out.is_null() {
        return 0;
    }
    ed25519_into(
        op,
        unsafe { slice_from_raw(a, al) },
        unsafe { slice_from_raw(b, bl) },
        unsafe { slice_from_raw(c, cl) },
        unsafe { std::slice::from_raw_parts_mut(out, cap) },
    )
}

/// # Safety
/// Input pointers must be readable for their lengths when non-zero. `out` must hold `cap` bytes.
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_hkdf_raw(
    prk: *const u8,
    pl: usize,
    info: *const u8,
    il: usize,
    n: i64,
    out: *mut u8,
    cap: usize,
) -> usize {
    if out.is_null() {
        return 0;
    }
    hkdf_into(
        unsafe { slice_from_raw(prk, pl) },
        unsafe { slice_from_raw(info, il) },
        n,
        unsafe { std::slice::from_raw_parts_mut(out, cap) },
    )
}

/// # Safety
/// `a` must be readable for `al` bytes when `al > 0`. `out` must hold `cap` bytes.
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_legacy_hash_raw(
    op: i64,
    a: *const u8,
    al: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    if out.is_null() {
        return 0;
    }
    legacy_hash_into(op, unsafe { slice_from_raw(a, al) }, unsafe {
        std::slice::from_raw_parts_mut(out, cap)
    })
}

/// # Safety
/// `key` must be readable for `kl` bytes when `kl > 0`. `out` must hold `cap` bytes.
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_chacha20_raw(
    key: *const u8,
    kl: usize,
    counter: i64,
    out: *mut u8,
    cap: usize,
) -> usize {
    if out.is_null() {
        return 0;
    }
    chacha20_into(unsafe { slice_from_raw(key, kl) }, counter, unsafe {
        std::slice::from_raw_parts_mut(out, cap)
    })
}

/// # Safety
/// Input pointers must be readable for their lengths when non-zero. `out` must hold `cap` bytes.
#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_rsa_raw(
    op: i64,
    a: *const u8,
    al: usize,
    b: *const u8,
    bl: usize,
    c: *const u8,
    cl: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    if out.is_null() {
        return 0;
    }
    rsa_into(
        op,
        unsafe { slice_from_raw(a, al) },
        unsafe { slice_from_raw(b, bl) },
        unsafe { slice_from_raw(c, cl) },
        unsafe { std::slice::from_raw_parts_mut(out, cap) },
    )
}

/// Tky value word. `lo` is the tag (3 = object) and `hi` is the payload.
#[cfg(feature = "c-abi")]
#[repr(C)]
#[derive(Clone, Copy)]
pub struct TkyVal {
    lo: u64,
    hi: u64,
}

#[cfg(all(feature = "c-abi", not(test)))]
unsafe extern "C" {
    fn tky_str_new(data: *const u8, len: usize) -> TkyVal;
    fn tky_box_new_move_obj(kind: u32, tag: u32, nfields: u32, fields: *const TkyVal) -> *mut u8;
}

#[cfg(all(feature = "c-abi", test))]
fn tky_str_new(data: *const u8, len: usize) -> TkyVal {
    let _ = (data, len);
    TkyVal { lo: 0, hi: 0 }
}

#[cfg(all(feature = "c-abi", test))]
fn tky_box_new_move_obj(kind: u32, tag: u32, nfields: u32, fields: *const TkyVal) -> *mut u8 {
    let _ = (kind, tag, nfields, fields);
    std::ptr::null_mut()
}

#[cfg(feature = "c-abi")]
fn tky_view(v: TkyVal) -> &'static [u8] {
    let mut cur = v;
    let mut depth = 0;
    while depth < 8 {
        if (cur.lo as u32) != 3 || cur.hi == 0 {
            break;
        }
        let obj = cur.hi as *const u8;
        // Object header: rc at 0, kind at 8. String and buffer lengths sit at 24.
        let kind = unsafe { std::ptr::read_unaligned(obj.add(8) as *const u32) };
        if kind == 1 {
            let len = unsafe { std::ptr::read_unaligned(obj.add(24) as *const usize) };
            if len == 0 {
                return b"";
            }
            return unsafe { std::slice::from_raw_parts(obj.add(32), len) };
        }
        if kind == 25 {
            let len = unsafe { std::ptr::read_unaligned(obj.add(24) as *const usize) };
            let data = unsafe { std::ptr::read_unaligned(obj.add(40) as *const *const u8) };
            if data.is_null() || len == 0 {
                return b"";
            }
            return unsafe { std::slice::from_raw_parts(data, len) };
        }
        if kind == 2 {
            let nfields = unsafe { std::ptr::read_unaligned(obj.add(24) as *const u32) };
            if nfields < 1 {
                break;
            }
            cur = unsafe { std::ptr::read_unaligned(obj.add(32) as *const TkyVal) };
            depth += 1;
            continue;
        }
        break;
    }
    b""
}

#[cfg(feature = "c-abi")]
fn tky_raw_record(buf: &[u8], written: usize) -> TkyVal {
    let len = if written > buf.len() { 0 } else { written };
    let s = unsafe { tky_str_new(buf.as_ptr(), len) };
    let fields = [s];
    let obj = unsafe { tky_box_new_move_obj(2, 0, 1, fields.as_ptr()) };
    TkyVal {
        lo: 3,
        hi: obj as u64,
    }
}

#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_value_sha256(
    _op: i64,
    a: TkyVal,
    _b: TkyVal,
    _c: TkyVal,
    _n: i64,
) -> TkyVal {
    let mut out = [0u8; 32];
    let n = sha256_into(tky_view(a), &mut out);
    tky_raw_record(&out, n)
}

#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_value_sha512(
    _op: i64,
    a: TkyVal,
    _b: TkyVal,
    _c: TkyVal,
    _n: i64,
) -> TkyVal {
    let mut out = [0u8; 64];
    let n = sha512_into(tky_view(a), &mut out);
    tky_raw_record(&out, n)
}

#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_value_hmac(
    op: i64,
    a: TkyVal,
    b: TkyVal,
    _c: TkyVal,
    _n: i64,
) -> TkyVal {
    let mut out = [0u8; 64];
    let n = hmac_into(op, tky_view(a), tky_view(b), &mut out);
    tky_raw_record(&out, n)
}

#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_value_ct_eq(
    _op: i64,
    a: TkyVal,
    b: TkyVal,
    _c: TkyVal,
    _n: i64,
) -> TkyVal {
    let mut out = [0u8; 1];
    let n = ct_eq_into(tky_view(a), tky_view(b), &mut out);
    tky_raw_record(&out, n)
}

#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_value_ed25519(
    op: i64,
    a: TkyVal,
    b: TkyVal,
    c: TkyVal,
    _n: i64,
) -> TkyVal {
    let mut out = [0u8; 64];
    let n = ed25519_into(op, tky_view(a), tky_view(b), tky_view(c), &mut out);
    tky_raw_record(&out, n)
}

#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_value_hkdf(
    _op: i64,
    a: TkyVal,
    b: TkyVal,
    _c: TkyVal,
    nlen: i64,
) -> TkyVal {
    let mut out = [0u8; 8160];
    let n = hkdf_into(tky_view(a), tky_view(b), nlen, &mut out);
    tky_raw_record(&out, n)
}

#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_value_legacy(
    op: i64,
    a: TkyVal,
    _b: TkyVal,
    _c: TkyVal,
    _n: i64,
) -> TkyVal {
    let mut out = [0u8; 20];
    let n = legacy_hash_into(op, tky_view(a), &mut out);
    tky_raw_record(&out, n)
}

#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_value_chacha20(
    _op: i64,
    a: TkyVal,
    _b: TkyVal,
    _c: TkyVal,
    n: i64,
) -> TkyVal {
    let mut out = [0u8; 64];
    let written = chacha20_into(tky_view(a), n, &mut out);
    tky_raw_record(&out, written)
}

#[cfg(feature = "c-abi")]
#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_value_rsa(
    op: i64,
    a: TkyVal,
    b: TkyVal,
    c: TkyVal,
    _n: i64,
) -> TkyVal {
    let mut out = [0u8; 1024];
    let n = rsa_into(op, tky_view(a), tky_view(b), tky_view(c), &mut out);
    tky_raw_record(&out, n)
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
    match op {
        1 => unsafe { tky_crypto_sha256_raw(a, al, out, cap) },
        2 => unsafe { tky_crypto_sha512_raw(a, al, out, cap) },
        3 | 4 => unsafe { tky_crypto_hmac_raw(op, a, al, b, bl, out, cap) },
        5 => unsafe { tky_crypto_ct_eq_raw(a, al, b, bl, out, cap) },
        6..=8 => unsafe { tky_crypto_ed25519_raw(op, a, al, b, bl, c, cl, out, cap) },
        9 => unsafe { tky_crypto_hkdf_raw(a, al, b, bl, n, out, cap) },
        10 | 11 => unsafe { tky_crypto_legacy_hash_raw(op, a, al, out, cap) },
        12 => unsafe { tky_crypto_chacha20_raw(a, al, n, out, cap) },
        13 | 14 => unsafe { tky_crypto_rsa_raw(op, a, al, b, bl, c, cl, out, cap) },
        _ => 0,
    }
}

#[cfg(all(test, feature = "e2e"))]
mod e2e;

const FILE_DIGEST_CHUNK_BYTES: usize = 65_536;
const FILE_DIGEST_STEP_BYTES: usize = 1_048_576;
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
    let mut ctx = std::mem::MaybeUninit::<lc::SHA256_CTX>::zeroed();
    // SAFETY: `ctx` is initialized by `SHA256_Init` before Update/Final.
    if unsafe { lc::SHA256_Init(ctx.as_mut_ptr()) } != 1 {
        return Err(std::io::Error::other("SHA256_Init failed"));
    }
    let mut buffer = vec![0u8; FILE_DIGEST_CHUNK_BYTES];
    let mut count = 0u64;
    loop {
        match reader.read(&mut buffer) {
            Ok(0) => break,
            Ok(n) => {
                if unsafe { lc::SHA256_Update(ctx.as_mut_ptr(), buffer.as_ptr().cast(), n) } != 1 {
                    return Err(std::io::Error::other("SHA256_Update failed"));
                }
                count = count.saturating_add(n as u64);
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    let mut out = [0u8; 32];
    if unsafe { lc::SHA256_Final(out.as_mut_ptr(), ctx.as_mut_ptr()) } != 1 {
        return Err(std::io::Error::other("SHA256_Final failed"));
    }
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

struct Sha256FileHasher {
    file: std::fs::File,
    ctx: lc::SHA256_CTX,
    path: String,
    buf: Vec<u8>,
}

// SAFETY: `lc::SHA256_CTX` is a plain C value struct containing only integer/byte arrays
// and no thread-affine pointers; access is serialized by the surrounding `Mutex`.
unsafe impl Send for Sha256FileHasher {}

static NEXT_FILE_DIGEST_HANDLE: std::sync::atomic::AtomicI64 =
    std::sync::atomic::AtomicI64::new(1);
static FILE_DIGEST_HANDLES: std::sync::OnceLock<
    std::sync::RwLock<std::collections::HashMap<i64, std::sync::Arc<std::sync::Mutex<Sha256FileHasher>>>>,
> = std::sync::OnceLock::new();

fn file_digest_handles() -> &'static std::sync::RwLock<
    std::collections::HashMap<i64, std::sync::Arc<std::sync::Mutex<Sha256FileHasher>>>,
> {
    FILE_DIGEST_HANDLES.get_or_init(std::sync::RwLock::default)
}

fn open_regular_file_for_digest(path_bytes: &[u8]) -> Result<(std::fs::File, String), FileDigestError> {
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
    Ok((file, path.to_owned()))
}

pub fn sha256_file_open_bytes(path_bytes: &[u8]) -> Result<i64, FileDigestError> {
    let (file, path) = open_regular_file_for_digest(path_bytes)?;
    let mut ctx = std::mem::MaybeUninit::<lc::SHA256_CTX>::zeroed();
    // SAFETY: `ctx` is initialized by `SHA256_Init` before any Update/Final call.
    if unsafe { lc::SHA256_Init(ctx.as_mut_ptr()) } != 1 {
        return Err(FileDigestError::new(
            FileDigestErrorKind::IoError,
            "SHA256_Init failed",
        ));
    }
    // SAFETY: `SHA256_Init` succeeded above.
    let ctx = unsafe { ctx.assume_init() };
    let hasher = std::sync::Arc::new(std::sync::Mutex::new(Sha256FileHasher {
        file,
        ctx,
        path,
        buf: vec![0u8; FILE_DIGEST_CHUNK_BYTES],
    }));
    let handle = NEXT_FILE_DIGEST_HANDLE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let mut guard = file_digest_handles().write().map_err(|_| {
        FileDigestError::new(
            FileDigestErrorKind::IoError,
            "file digest registry lock poisoned",
        )
    })?;
    guard.insert(handle, hasher);
    Ok(handle)
}

pub fn sha256_file_close_handle(handle: i64) -> i64 {
    if handle <= 0 {
        return 0;
    }
    if let Ok(mut guard) = file_digest_handles().write() {
        guard.remove(&handle);
    }
    0
}

pub fn sha256_file_step_handle(handle: i64) -> Result<Option<[u8; 32]>, FileDigestError> {
    use std::io::Read;
    if handle <= 0 {
        return Err(FileDigestError::new(
            FileDigestErrorKind::InvalidPath,
            "invalid file digest handle",
        ));
    }
    let entry = {
        let guard = file_digest_handles().read().map_err(|_| {
            FileDigestError::new(
                FileDigestErrorKind::IoError,
                "file digest registry lock poisoned",
            )
        })?;
        guard.get(&handle).cloned()
    }
    .ok_or_else(|| {
        FileDigestError::new(
            FileDigestErrorKind::InvalidPath,
            format!("unknown or closed file digest handle {handle}"),
        )
    })?;

    let step_res: Result<Option<[u8; 32]>, FileDigestError> = (|| {
        let mut st = entry.lock().map_err(|_| {
            FileDigestError::new(
                FileDigestErrorKind::IoError,
                "file digest handle lock poisoned",
            )
        })?;
        let mut processed = 0usize;
        let mut reached_eof = false;
        while processed < FILE_DIGEST_STEP_BYTES {
            let remaining = FILE_DIGEST_STEP_BYTES - processed;
            let to_read = remaining.min(st.buf.len());
            let read_res = {
                let Sha256FileHasher { file, buf, .. } = &mut *st;
                file.read(&mut buf[..to_read])
            };
            match read_res {
                Ok(0) => {
                    reached_eof = true;
                    break;
                }
                Ok(n) => {
                    // SAFETY: `st.ctx` was initialized by `SHA256_Init` and `st.buf[..n]` is valid.
                    if unsafe { lc::SHA256_Update(&mut st.ctx, st.buf.as_ptr().cast(), n) } != 1 {
                        return Err(FileDigestError::new(
                            FileDigestErrorKind::IoError,
                            "SHA256_Update failed",
                        ));
                    }
                    processed += n;
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(map_io_error(&st.path, &e)),
            }
        }
        if reached_eof {
            let mut out = [0u8; 32];
            // SAFETY: `st.ctx` was initialized by `SHA256_Init` and `out` is 32 bytes.
            if unsafe { lc::SHA256_Final(out.as_mut_ptr(), &mut st.ctx) } != 1 {
                return Err(FileDigestError::new(
                    FileDigestErrorKind::IoError,
                    "SHA256_Final failed",
                ));
            }
            Ok(Some(out))
        } else {
            Ok(None)
        }
    })();

    if matches!(step_res, Ok(Some(_)) | Err(_)) {
        sha256_file_close_handle(handle);
    }
    step_res
}

/// Binary wire ABI:
/// - ok (9 bytes): `[1u8, <u64 handle LE>]`
/// - err: `[0u8, <FileDigestErrorKind as u8>, <UTF-8 message bytes>]`
///
/// # Safety
/// `path_ptr` must be readable for `path_len` bytes when `path_len > 0`.
/// `out_ptr` and `out_len` must be valid writable pointers.
#[cfg(feature = "c-abi")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_sha256_file_open_bin(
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
        sha256_file_open_bytes(bytes)
    };
    LAST_FILE_DIGEST_BIN.with_borrow_mut(|buf| {
        buf.clear();
        match result {
            Ok(handle) => {
                buf.push(1);
                buf.extend_from_slice(&(handle as u64).to_le_bytes());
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

/// Binary wire ABI:
/// - ok more (2 bytes): `[1u8, 0u8]`
/// - ok done (34 bytes): `[1u8, 1u8, <32 SHA-256 bytes>]`
/// - err: `[0u8, <FileDigestErrorKind as u8>, <UTF-8 message bytes>]`
///
/// # Safety
/// `out_ptr` and `out_len` must be valid writable pointers.
#[cfg(feature = "c-abi")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tky_crypto_sha256_file_step_bin(
    handle: i64,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return STATUS_ERR;
    }
    let result = sha256_file_step_handle(handle);
    LAST_FILE_DIGEST_BIN.with_borrow_mut(|buf| {
        buf.clear();
        match result {
            Ok(None) => {
                buf.push(1);
                buf.push(0);
            }
            Ok(Some(hash)) => {
                buf.push(1);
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

#[cfg(feature = "c-abi")]
#[unsafe(no_mangle)]
pub extern "C" fn tky_crypto_sha256_file_close(handle: i64) -> i64 {
    sha256_file_close_handle(handle)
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

    #[test]
    fn split_c_abi_matches_aws_lc_rs_for_all_ops() {
        use aws_lc_rs::{
            digest, hmac,
            signature::{self, Ed25519KeyPair, KeyPair},
        };
        let msg = b"tsukuyomi-crypto-parity-message-0123456789";
        let key = b"super-secret-hmac-key";
        let seed = [0x42u8; 32];
        let mut out = [0u8; 8160];

        unsafe {
            // op 1: SHA-256
            assert_eq!(tky_crypto_sha256_raw(msg.as_ptr(), msg.len(), out.as_mut_ptr(), 16), 0);
            assert_eq!(tky_crypto_sha256_raw(msg.as_ptr(), msg.len(), out.as_mut_ptr(), 32), 32);
            assert_eq!(&out[..32], digest::digest(&digest::SHA256, msg).as_ref());
            assert_eq!(tky_crypto_sha256_raw(std::ptr::null(), 0, out.as_mut_ptr(), 32), 32);
            assert_eq!(&out[..32], digest::digest(&digest::SHA256, b"").as_ref());

            // op 2: SHA-512
            assert_eq!(tky_crypto_sha512_raw(msg.as_ptr(), msg.len(), out.as_mut_ptr(), 64), 64);
            assert_eq!(&out[..64], digest::digest(&digest::SHA512, msg).as_ref());

            // op 3/4: HMAC-SHA256 / HMAC-SHA512
            assert_eq!(
                tky_crypto_hmac_raw(3, key.as_ptr(), key.len(), msg.as_ptr(), msg.len(), out.as_mut_ptr(), 32),
                32
            );
            assert_eq!(&out[..32], hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, key), msg).as_ref());
            assert_eq!(
                tky_crypto_hmac_raw(4, key.as_ptr(), key.len(), msg.as_ptr(), msg.len(), out.as_mut_ptr(), 64),
                64
            );
            assert_eq!(&out[..64], hmac::sign(&hmac::Key::new(hmac::HMAC_SHA512, key), msg).as_ref());

            // op 5: ct_eq
            assert_eq!(tky_crypto_ct_eq_raw(msg.as_ptr(), msg.len(), msg.as_ptr(), msg.len(), out.as_mut_ptr(), 1), 1);
            assert_eq!(out[0], 1);
            assert_eq!(tky_crypto_ct_eq_raw(msg.as_ptr(), msg.len(), key.as_ptr(), key.len(), out.as_mut_ptr(), 1), 1);
            assert_eq!(out[0], 0);
            assert_eq!(tky_crypto_ct_eq_raw(std::ptr::null(), 0, std::ptr::null(), 0, out.as_mut_ptr(), 1), 1);
            assert_eq!(out[0], 1);

            // op 6/7/8: Ed25519
            let kp = Ed25519KeyPair::from_seed_unchecked(&seed).unwrap();
            let mut pub_buf = [0u8; 32];
            assert_eq!(
                tky_crypto_ed25519_raw(6, seed.as_ptr(), 32, std::ptr::null(), 0, std::ptr::null(), 0, pub_buf.as_mut_ptr(), 32),
                32
            );
            assert_eq!(&pub_buf[..], kp.public_key().as_ref());
            let mut sig_buf = [0u8; 64];
            assert_eq!(
                tky_crypto_ed25519_raw(7, seed.as_ptr(), 32, msg.as_ptr(), msg.len(), std::ptr::null(), 0, sig_buf.as_mut_ptr(), 64),
                64
            );
            assert_eq!(&sig_buf[..], kp.try_sign(msg).unwrap().as_ref());
            assert_eq!(
                tky_crypto_ed25519_raw(8, pub_buf.as_ptr(), 32, msg.as_ptr(), msg.len(), sig_buf.as_ptr(), 64, out.as_mut_ptr(), 1),
                1
            );
            assert_eq!(out[0], 1);
            sig_buf[0] ^= 1;
            assert_eq!(
                tky_crypto_ed25519_raw(8, pub_buf.as_ptr(), 32, msg.as_ptr(), msg.len(), sig_buf.as_ptr(), 64, out.as_mut_ptr(), 1),
                1
            );
            assert_eq!(out[0], 0);

            // op 9: HKDF expand
            assert_eq!(tky_crypto_hkdf_raw(key.as_ptr(), key.len(), msg.as_ptr(), msg.len(), 42, out.as_mut_ptr(), 42), 42);
            assert_eq!(tky_crypto_hkdf_raw(key.as_ptr(), key.len(), msg.as_ptr(), msg.len(), 8161, out.as_mut_ptr(), 8160), 0);

            // op 10/11: MD5 / SHA1
            assert_eq!(tky_crypto_legacy_hash_raw(10, b"abc".as_ptr(), 3, out.as_mut_ptr(), 16), 16);
            assert_eq!(to_hex(&out[..16]), "900150983cd24fb0d6963f7d28e17f72");
            assert_eq!(tky_crypto_legacy_hash_raw(11, msg.as_ptr(), msg.len(), out.as_mut_ptr(), 20), 20);
            assert_eq!(&out[..20], digest::digest(&digest::SHA1_FOR_LEGACY_USE_ONLY, msg).as_ref());

            // op 12: ChaCha20 block
            assert_eq!(tky_crypto_chacha20_raw(seed.as_ptr(), 32, 1, out.as_mut_ptr(), 64), 64);
            assert_eq!(tky_crypto_chacha20_raw(seed.as_ptr(), 32, -1, out.as_mut_ptr(), 64), 0);

            // op 13/14: RSA-2048 PKCS#8 sign & SPKI/raw verify vs aws_lc_rs
            let mut pkcs8_ptr: *mut u8 = std::ptr::null_mut();
            let mut pkcs8_len: usize = 0;
            let bn = lc::BN_new();
            assert!(!bn.is_null());
            assert_eq!(lc::BN_set_word(bn, lc::RSA_F4 as u64), 1);
            let rsa = lc::RSA_new();
            assert!(!rsa.is_null());
            assert_eq!(lc::RSA_generate_key_ex(rsa, 2048, bn, std::ptr::null_mut()), 1);
            lc::BN_free(bn);
            let pkey = lc::EVP_PKEY_new();
            assert!(!pkey.is_null());
            assert_eq!(lc::EVP_PKEY_assign_RSA(pkey, rsa), 1);
            let mut cbb = std::mem::MaybeUninit::<lc::CBB>::zeroed().assume_init();
            assert_eq!(lc::CBB_init(&mut cbb, 2048), 1);
            assert_eq!(lc::EVP_marshal_private_key(&mut cbb, pkey), 1);
            assert_eq!(lc::CBB_finish(&mut cbb, &mut pkcs8_ptr, &mut pkcs8_len), 1);
            let pkcs8 = std::slice::from_raw_parts(pkcs8_ptr, pkcs8_len).to_vec();
            lc::OPENSSL_free(pkcs8_ptr as *mut std::ffi::c_void);
            lc::EVP_PKEY_free(pkey);
            let rsa_kp = aws_lc_rs::rsa::KeyPair::from_pkcs8(&pkcs8).unwrap();
            let spki = rsa_kp.public_key().as_ref();
            let mut rsa_sig = [0u8; 1024];
            let slen = tky_crypto_rsa_raw(
                13,
                pkcs8.as_ptr(),
                pkcs8.len(),
                msg.as_ptr(),
                msg.len(),
                std::ptr::null(),
                0,
                rsa_sig.as_mut_ptr(),
                rsa_sig.len(),
            );
            assert_eq!(slen, 256);
            let verifier = signature::UnparsedPublicKey::new(&signature::RSA_PKCS1_2048_8192_SHA256, spki);
            assert!(verifier.verify(msg, &rsa_sig[..slen]).is_ok());

            // Verify raw RSAPublicKey DER (as returned by aws_lc_rs public_key().as_ref())
            assert_eq!(
                tky_crypto_rsa_raw(14, spki.as_ptr(), spki.len(), msg.as_ptr(), msg.len(), rsa_sig.as_ptr(), slen, out.as_mut_ptr(), 1),
                1
            );
            assert_eq!(out[0], 1);

            // Wrap RSAPublicKey DER in SubjectPublicKeyInfo DER (matching std/http/jwt.tky)
            let mut bits = Vec::with_capacity(1 + spki.len());
            bits.push(0);
            bits.extend_from_slice(spki);
            let der_field = |tag: u8, val: &[u8]| -> Vec<u8> {
                let mut v = vec![tag];
                if val.len() < 128 {
                    v.push(val.len() as u8);
                } else if val.len() < 256 {
                    v.push(0x81);
                    v.push(val.len() as u8);
                } else {
                    v.push(0x82);
                    v.push((val.len() >> 8) as u8);
                    v.push((val.len() & 0xff) as u8);
                }
                v.extend_from_slice(val);
                v
            };
            let mut spki_body = vec![48, 13, 6, 9, 42, 134, 72, 134, 247, 13, 1, 1, 1, 5, 0];
            spki_body.extend_from_slice(&der_field(3, &bits));
            let spki_der = der_field(48, &spki_body);
            assert_eq!(
                tky_crypto_rsa_raw(14, spki_der.as_ptr(), spki_der.len(), msg.as_ptr(), msg.len(), rsa_sig.as_ptr(), slen, out.as_mut_ptr(), 1),
                1
            );
            assert_eq!(out[0], 1);

            // Tampered signature and malformed DER
            rsa_sig[0] ^= 0xff;
            assert_eq!(
                tky_crypto_rsa_raw(14, spki_der.as_ptr(), spki_der.len(), msg.as_ptr(), msg.len(), rsa_sig.as_ptr(), slen, out.as_mut_ptr(), 1),
                1
            );
            assert_eq!(out[0], 0);
            let bad = [0x30u8, 0x00];
            assert_eq!(
                tky_crypto_rsa_raw(13, bad.as_ptr(), bad.len(), msg.as_ptr(), msg.len(), std::ptr::null(), 0, rsa_sig.as_mut_ptr(), rsa_sig.len()),
                0
            );
            assert_eq!(
                tky_crypto_rsa_raw(14, bad.as_ptr(), bad.len(), msg.as_ptr(), msg.len(), rsa_sig.as_ptr(), slen, out.as_mut_ptr(), 1),
                0
            );
            // Non-canonical length rejected
            let mut non_canon = pkcs8.clone();
            non_canon.push(0x00);
            assert_eq!(
                tky_crypto_rsa_raw(13, non_canon.as_ptr(), non_canon.len(), msg.as_ptr(), msg.len(), std::ptr::null(), 0, rsa_sig.as_mut_ptr(), rsa_sig.len()),
                0
            );
        }
    }

    #[test]
    fn incremental_sha256_file_matches_one_shot_and_supports_early_close() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path: PathBuf = std::env::temp_dir().join(format!("tky-crypto-step-{nanos}.bin"));
        // 2.5 MiB payload ensures at least 3 incremental 1 MiB steps before EOF.
        let mut payload = vec![0u8; 2 * 1024 * 1024 + 524_288];
        for (i, b) in payload.iter_mut().enumerate() {
            *b = ((i * 31 + 7) & 0xff) as u8;
        }
        fs::write(&path, &payload).unwrap();
        let path_bytes = path.to_str().unwrap().as_bytes();
        let expected = sha256_file_bytes(path_bytes).unwrap();

        let h = sha256_file_open_bytes(path_bytes).unwrap();
        let mut steps = 0usize;
        let final_hash = loop {
            steps += 1;
            if let Some(digest) = sha256_file_step_handle(h).unwrap() {
                break digest;
            }
        };
        assert!(steps >= 3, "expected >= 3 steps, got {steps}");
        assert_eq!(to_hex(&final_hash), to_hex(&expected));
        // Handle auto-closed at EOF; idempotent close succeeds, stepping again fails.
        assert_eq!(sha256_file_close_handle(h), 0);
        assert!(sha256_file_step_handle(h).is_err());

        // Early close mid-file releases handle cleanly.
        let h2 = sha256_file_open_bytes(path_bytes).unwrap();
        assert!(sha256_file_step_handle(h2).unwrap().is_none());
        assert_eq!(sha256_file_close_handle(h2), 0);
        assert_eq!(sha256_file_close_handle(h2), 0);
        assert!(sha256_file_step_handle(h2).is_err());

        let _ = fs::remove_file(&path);
    }

    #[test]
    fn incremental_sha256_file_error_auto_closes_handle() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path: PathBuf = std::env::temp_dir().join(format!("tky-crypto-step-err-{nanos}.bin"));
        let write_only = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(&path)
            .unwrap();
        let mut ctx = std::mem::MaybeUninit::<lc::SHA256_CTX>::zeroed();
        assert_eq!(unsafe { lc::SHA256_Init(ctx.as_mut_ptr()) }, 1);
        let ctx = unsafe { ctx.assume_init() };
        let handle = NEXT_FILE_DIGEST_HANDLE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let hasher = std::sync::Arc::new(std::sync::Mutex::new(Sha256FileHasher {
            file: write_only,
            ctx,
            path: path.to_string_lossy().into_owned(),
            buf: vec![0u8; FILE_DIGEST_CHUNK_BYTES],
        }));
        file_digest_handles()
            .write()
            .unwrap()
            .insert(handle, hasher);

        let err = sha256_file_step_handle(handle).expect_err("write-only file must fail read");
        assert_eq!(err.kind, FileDigestErrorKind::IoError);
        assert!(
            !file_digest_handles().read().unwrap().contains_key(&handle),
            "handle must be removed from FILE_DIGEST_HANDLES on read error"
        );
        let err2 = sha256_file_step_handle(handle).expect_err("auto-closed handle must fail");
        assert_eq!(err2.kind, FileDigestErrorKind::InvalidPath);

        let _ = fs::remove_file(&path);
    }
}
