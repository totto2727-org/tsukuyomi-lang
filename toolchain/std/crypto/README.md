# `std/crypto`

Cryptographic primitives and OS-entropy helpers routed through the `CryptoBackend` capability and target-scoped `std/crypto_backend`.

OS entropy (`randomBytes`, `randomHex`, `osRandomBytes`, `osRandomHex`) requires `PlatformRandom`, distinct from injectable test `Random`.

## Key API

- Capability: `CryptoBackend`
- Randomness: `randomBytes`, `randomHex`, `osRandomBytes`, `osRandomHex` (`PlatformRandom`)
- Signing: `rsaSha256SignRaw`, `rsaSha256SignBytes`
