# `std/` Priority 1 Shard B (`@binary`, `@crypto`, `@compress`) Verification Report

## Summary

All three pure portable `.tky` standard library packages (`std/binary/`, `std/crypto/`, `std/compress/`), all three FSL 5 specifications (`specs/std_p1b/*.fsl` + `*.testplan.json`), and the native `tky prove` + conformance replay suite (`examples/std_p1b_formal_proof/`) pass every verification layer with **0 errors**, **0 warnings**, **0 counterexamples**, **0 failures**, and **0 Perceus RC leaks**.

| Layer | Artifact | Tool / Command | Result |
| --- | --- | --- | --- |
| **FSL 5 Binary Bounds** | `specs/std_p1b/std_binary_bounds.fsl` | `fslc check`, `verify --engine explicit --deadlock error --vacuity error`, `verify --engine induction` | `ok` (0 warnings); explicit: **`proved`** (72 states, depth 5, unbounded closure); induction: **`proved`** (unbounded); 4 invariants + 5 type bounds, 4 reachables |
| **FSL 5 Crypto MAC & Ed25519** | `specs/std_p1b/std_crypto_mac_ed25519.fsl` | `fslc check`, `verify --engine explicit --deadlock error --vacuity error`, `verify --engine induction` | `ok` (0 warnings); explicit: **`proved`** (18 states, depth 6, unbounded closure); induction: **`proved`** (unbounded); 5 invariants + 6 type bounds, 4 reachables |
| **FSL 5 Compress Frame Integrity** | `specs/std_p1b/std_compress_frame_integrity.fsl` | `fslc check`, `verify --engine explicit --deadlock error --vacuity error`, `verify --engine induction` | `ok` (0 warnings); explicit: **`proved`** (9 states, depth 4, unbounded closure); induction: **`proved`** (unbounded); 4 invariants + 6 type bounds, 5 reachables |
| **FSL 5 Conformance Testplans** | `specs/std_p1b/*.testplan.json` | `fslc testplan --depth 4` | `std_binary_bounds`: 364 cases (519,435 bytes); `std_crypto_mac_ed25519`: 92 cases (171,240 bytes); `std_compress_frame_integrity`: 68 cases (105,747 bytes); total 796,422 bytes (all strictly < 1 MB) |
| **Native `tky prove`** | `examples/std_p1b_formal_proof/proofs.tky` | `./_build/bin/tky prove examples/std_p1b_formal_proof` | Exit 0: **14 contract obligations + 3 native flows PROVED** (`BinaryCursorLifecycle`, `CryptoVerifyLifecycle`, `CompressFrameLifecycle`) |
| **Wasm Portability Check** | `examples/std_p1b_formal_proof` | `./_build/bin/tky check --target wasm examples/std_p1b_formal_proof` | Exit 0 (`OK: checked examples/std_p1b_formal_proof`); **0 `foreign` declarations** across all 3 packages |
| **Conformance Replay & Integration Tests** | `examples/std_p1b_formal_proof/` | `./_build/bin/tky run examples/std_p1b_formal_proof` & `./_build/bin/tky test examples/std_p1b_formal_proof` | Exit 0: `binary_replay=364/364`, `crypto_replay=92/92`, `compress_replay=68/68`; **197/197 PASS**, 0 failures, 0 Perceus leaks |
| **Full Workspace Tests** | Repository `.` | `./_build/bin/tky test .` | Exit 0: **266/266 PASS**, 0 failures, 0 Perceus leaks |

## Package Deliverables & Effect-ization Design

All packages are **100% pure portable `.tky`** (zero `foreign` declarations, zero `allow(`, zero shell heredocs `<<`, immutable-by-default `Array`/`Map`/`Set`, explicit `MutableArray`/`MutableBuffer` only for local construction):

1. **`std/binary/` (`@binary`)**:
   - Branchless arithmetic bitwise ops (`u32And`/`Or`/`Xor`/`Not`/`Rotr`/`Rotl`, two-limb overflow-free `u64*Limbs`), IEEE-754 `F32`/`F64` bit conversion helpers, bounds-checked `Reader`, immutable COW `Writer`, explicit `MutableWriter`, `Array Int` / `MutableBuffer` / zero-copy `Slab Int` (slot & packed 8-byte LE) / `String`, strict ULEB128/SLEB128 varints, length-prefixed bytes/strings, IEEE 802.3 `crc32`, RFC 1950 `adler32`, and hex codec.
   - Effect-ization: typed `BinaryError` (`orRaise`, `binaryErrorKind`, `binaryErrorMessage`, `*Effect` entrypoints with `! [BinaryError]`), Scope-safe `withScopedWriter` via `@scope.acquireRelease`, and pure `@stream.Stream` adapters (`chunkBytes`, `collectByteStream`, `crc32Stream`, `adler32Stream`).

2. **`std/crypto/` (`@crypto`)**:
   - Pure FIPS 180-4 SHA-256 & SHA-512, RFC 2104 HMAC-SHA256 & HMAC-SHA512, RFC 5869 HKDF-SHA256, constant-time `timingSafeEqual` (full-length XOR accumulator, zero early exit on equal-length inputs), CSPRNG (SHA-256 CTR-DRBG over `@random` and `/dev/urandom` via `@platform.CommandExecutor`), and pure-`.tky` RFC 8032 **Ed25519** (16-limb TweetNaCl-style `GF(2^255 - 19)` arithmetic over SHA-512, verified against official Test 1/Test 2/Test 3 vectors, 1-bit tamper rejection, and non-canonical `S >= L` rejection).
   - Effect-ization: typed `CryptoError` (`orRaise`, `cryptoErrorKind`, `cryptoErrorMessage`, `VerificationFailed`, `*Effect` entrypoints with `! [CryptoError]`), `Csprng` capability with `ScopedCsprngLayer` (deterministic zeroizing `release` on scope exit) and `PlatformCsprngLayer` (DI via `@platform.CommandExecutor` + `@random.Random`), and incremental Sans-IO `Sha256Hasher` / `Sha512Hasher` + `@stream.Stream` adapters (`sha256Stream`, `sha256StreamHex`, `sha512Stream`, `sha512StreamHex`, `hmacSha256Stream`, `hmacSha256StreamHex`).

3. **`std/compress/` (`@compress`)**:
   - Pure RFC 1951 Deflate (stored `BTYPE=0`, LZ77 + fixed Huffman `BTYPE=1` compression, full stored/fixed/dynamic Huffman `BTYPE=2` decompression), RFC 1950 Zlib (`adler32` verified), RFC 1952 Gzip (`FEXTRA`/`FNAME`/`FCOMMENT`/`FHCRC` parsing, `CRC32` + `ISIZE` verified), pure two-limb `xxHash64`, and RFC 8878 Zstd (`0xFD2FB528` magic, frame header descriptor, Raw & RLE block encode/decode, compressed-block header/bounds validation, `FCS` + `xxHash64` low-32 content checksum verified).
   - Live interoperability verified in `std/compress/compress_test.tky` against Apple `/usr/bin/gzip` (`@compress.gzipCompress` -> `/usr/bin/gzip -dc` for text & binary with NUL/`0xFF`; `/usr/bin/gzip -c` and `/usr/bin/gzip -9 -c` dynamic Huffman -> `@compress.gzipDecompress`).
   - Effect-ization: typed `CompressError` (`orRaise`, `compressErrorKind`, `compressErrorMessage`, `*Effect` entrypoints with `! [CompressError]`) and `@stream.Stream` pipe adapters (`deflateCompressStream`, `deflateDecompressStream`, `gzipCompressStream`, `gzipDecompressStream`, `zstdCompressStream`, `zstdDecompressStream`).

## Proven `tky prove` Obligations (`examples/std_p1b_formal_proof/proofs.tky`)

- Refinement types: `ByteVal`, `ReadWidth`, `HkdfOutLen`, `KeyLen32`, `ZstdBlockLen`
- Contracts (14/14 PROVED): `advanceCursor`, `remainingAfterRead`, `safeDecodeAndAdvance`, `hkdfRemainingCapacity`, `decodeHkdfLenSafe`, `ed25519SigBytes`, `zstdFrameUpperBound`, and `main` call-site obligations
- Flows (3/3 PROVED): `BinaryCursorLifecycle`, `CryptoVerifyLifecycle`, `CompressFrameLifecycle`

## Hygiene & Boundary Verification

- Writable boundary: strictly `std/binary/`, `std/crypto/`, `std/compress/`, `specs/std_p1b/`, and `examples/std_p1b_formal_proof/`.
- `grep -rn "allow("` -> 0 matches.
- `grep -rn --exclude-dir=_build "foreign "` -> 0 matches.
- `grep -rn --exclude-dir=_build "<<"` -> 0 matches.
- No `_build/`, `target/`, or binaries committed.
