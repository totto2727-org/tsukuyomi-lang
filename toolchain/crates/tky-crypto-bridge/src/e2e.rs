use super::dispatch;
use aws_lc_rs::{
    encoding::{AsDer, Pkcs8V1Der, PublicKeyX509Der},
    rsa::{KeyPair, KeySize},
    signature::KeyPair as _,
};

#[test]
fn rs256_der_roundtrip_and_errors() {
    let key = KeyPair::generate(KeySize::Rsa2048).unwrap();
    let private: Pkcs8V1Der = key.as_der().unwrap();
    let public: PublicKeyX509Der = key.public_key().as_der().unwrap();
    let sig = dispatch(13, private.as_ref(), b"message", &[], 0);
    assert_eq!(sig.len(), 256);
    assert_eq!(dispatch(14, public.as_ref(), b"message", &sig, 0), [1]);
    assert_eq!(dispatch(14, public.as_ref(), b"other", &sig, 0), [0]);
    assert!(dispatch(14, b"invalid", b"message", &sig, 0).is_empty());
    assert!(dispatch(13, b"invalid", b"message", &[], 0).is_empty());
}

#[test]
fn primitive_output_contracts() {
    let seed = [1; 32];
    for (op, size) in [
        (1, 32),
        (2, 64),
        (3, 32),
        (4, 64),
        (6, 32),
        (7, 64),
        (9, 42),
        (10, 16),
        (11, 20),
        (12, 64),
    ] {
        assert_eq!(dispatch(op, &seed, b"msg", &[], 42).len(), size);
    }
    assert_eq!(dispatch(5, b"msg", b"msg", &[], 0), [1]);
    assert_eq!(dispatch(5, b"msg", b"bad", &[], 0), [0]);
    let pk = dispatch(6, &seed, &[], &[], 0);
    let sig = dispatch(7, &seed, b"msg", &[], 0);
    assert_eq!(dispatch(8, &pk, b"msg", &sig, 0), [1]);
    assert_eq!(dispatch(8, &pk, b"bad", &sig, 0), [0]);
    assert!(dispatch(9, &seed, &[], &[], 8161).is_empty());
    assert!(dispatch(12, &[], &[], &[], 0).is_empty());
}
