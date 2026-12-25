# Wasm crypto hosts

The compiler emits the `crypto_dispatch` import only when the program uses
`sys.cryptoDispatch`. JSPI exports that can reach this import return an Effect
on both Node and browsers. Run the Effect to obtain the result. The Wasm
signature stays the same across hosts.

| Operation | Node | Browser with JSPI and WebCrypto |
| --- | --- | --- |
| SHA-256, SHA-512 and SHA-1 | Node crypto | SubtleCrypto digest |
| HMAC-SHA256 and HMAC-SHA512 | Node crypto | SubtleCrypto sign with a nonempty key |
| Ed25519 | Node crypto | SubtleCrypto Ed25519 where available |
| RS256 | Node crypto | SubtleCrypto RSASSA-PKCS1-v1_5 |
| HKDF-SHA256 Expand | [Noble expand](https://github.com/paulmillr/noble-hashes/tree/d30e0707258f4cf0d4fb5dd6062436f8c1e997eb) | Backend error |
| Timing-safe comparison, MD5 and ChaCha20 block | Node crypto | Unsupported operation error |

For Node consumers, install `@noble/hashes@2.0.1` alongside Effect for HKDF.
The workspace supplies both packages through `nix run .#setup-js`.
The host passes the PRK directly to Expand. A missing package raises a load
error. WebCrypto HKDF includes Extract, so the browser rejects Expand alone.

Browsers require a secure context. The host copies the inputs before it
suspends and reads the current memory buffer after it resumes.
For Ed25519 public key derivation, the provider must support JWK export.
For RS256, supply a PKCS#8 DER private key or an SPKI DER public key
with a modulus of 2048 to 8192 bits.

The host returns an empty array for provider or key errors on operations
6, 9, 13 and 14. The standard library maps these failures to errors.
Signature verification returns one byte for a valid or invalid signature.
Other unsupported operations throw. No host retries with another provider.

The WASI Command adapter has no crypto provider. It reports
`WASI command unsupported: crypto_dispatch` and traps when called.
This restriction also applies to compiler paths that need a digest.
The Wasmtime core runner uses the native bridge separately.

Run `tky test --e2e --no-sync compiler/codegen_wasm` from `toolchain/`.
The crypto host test uses a small Wasm module to call the suspending import
with Node WebCrypto. It also checks the Node host against RFC 5869 A.1.
