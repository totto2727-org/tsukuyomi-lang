# `std/` Priority 2 Shard C (`@cred` + Additive `@resilience`, `@cache`, `@config`, `@datetime`, `@random`) Verification Report

## Summary

All 6 packages (`std/cred/` new, plus purely backward-compatible additive upgrades to `std/resilience/`, `std/cache/`, `std/config/`, `std/datetime/`, and `std/random/`), all 4 FSL 5 specifications + conformance testplans (`specs/std_p2c_cred_core/`), all 4 wired `fsl-testgen` conformance harnesses, and the native `tky prove` + `@pbt`/`@oracle` + integration suite (`examples/std_p2c_cred_core_proof/`) pass every verification gate with **0 errors**, **0 warnings**, **0 failures**, **0 skips**, and **0 Perceus RC leaks**.

| Layer | Artifact | Tool / Command | Result |
| --- | --- | --- | --- |
| **FSL 5 JWT Verification** | `specs/std_p2c_cred_core/cred_jwt_verification.fsl` | `fslc check`, `verify`, `--engine induction`, `--engine explicit --depth 12 --deadlock error --vacuity error` | `ok` (0 warnings); `verified`; induction: **`proved`**; explicit: **`proved`** (73 states, depth 5, `closure: true`, deadlock: `false`, 8 invariants, 5 reachables) |
| **FSL 5 Resilience Schedule & Semaphore** | `specs/std_p2c_cred_core/resilience_schedule_semaphore.fsl` | `fslc check`, `verify`, `--engine induction`, `--engine explicit --depth 12 --deadlock error --vacuity error` | `ok` (0 warnings); `verified`; induction: **`proved`**; explicit: **`proved`** (24 states, depth 8, `closure: true`, deadlock: `false`, 7 invariants, 3 reachables) |
| **FSL 5 WeightedCache LRU & TTL** | `specs/std_p2c_cred_core/weighted_cache_lru_ttl.fsl` | `fslc check`, `verify`, `--engine induction`, `--engine explicit --depth 12 --deadlock error --vacuity error` | `ok` (0 warnings); `verified`; induction: **`proved`**; explicit: **`proved`** (23 states, depth 8, `closure: true`, deadlock: `false`, 5 invariants, 4 reachables) |
| **FSL 5 Cron Monotonicity** | `specs/std_p2c_cred_core/cron_schedule_monotonicity.fsl` | `fslc check`, `verify`, `--engine induction`, `--engine explicit --depth 12 --deadlock error --vacuity error` | `ok` (0 warnings); `verified`; induction: **`proved`**; explicit: **`proved`** (11 states, depth 4, `closure: true`, deadlock: `false`, 7 invariants, 3 reachables) |
| **FSL 5 Conformance Testplans** | `specs/std_p2c_cred_core/*.testplan.json` | `fslc testplan --depth 3` | `cred_jwt_verification`: 334 cases (551,586 bytes); `resilience_schedule_semaphore`: 53 cases (76,578 bytes); `weighted_cache_lru_ttl`: 53 cases (97,833 bytes); `cron_schedule_monotonicity`: 51 cases (64,373 bytes); total **491 cases / 790,370 bytes** (all `< 1 MB`) |
| **`fsl-testgen` Protocol 1 & Harnesses** | `examples/std_p2c_cred_core_proof/harness_{jwt,resilience,cache,cron}/` | `fsl-testgen plugin-check fsl-testgen-target-tky` + `fsl-testgen-target-tky --testplan <file> -o <out>` | Plugin check: **24 checks, 0 failed**; 4 wired harnesses replayed live against real `@cred`, `@resilience`, `@cache`, `@datetime` adapters: **334 + 53 + 53 + 51 = 491/491 PASS** (0 skips) |
| **Workspace Type-Check** | Repository `.` | `./_build/bin/tky check .` | Exit 0 (`OK: checked .`) |
| **Wasm Portability Check** | `examples/std_p2c_cred_core_proof` | `./_build/bin/tky check --target wasm examples/std_p2c_cred_core_proof` | Exit 0 (`OK: checked examples/std_p2c_cred_core_proof`); **0 `foreign` declarations** |
| **Native `tky prove`** | `examples/std_p2c_cred_core_proof/proofs.tky` | `./_build/bin/tky prove examples/std_p2c_cred_core_proof` | Exit 0: **17 contract obligations + 4 native flows PROVED** (`JwtVerifyLifecycle`, `BulkheadPermitLifecycle`, `WeightedCacheEntryLifecycle`, `CronEvalLifecycle`) |
| **Cranelift Run** | `examples/std_p2c_cred_core_proof/main.tky` | `./_build/bin/tky run --backend cranelift examples/std_p2c_cred_core_proof` | Exit 0 (`std_p2c_cred_core_proof: contracts OK`) |
| **Full Test Suite** | `examples/std_p2c_cred_core_proof` | `./_build/bin/tky test examples/std_p2c_cred_core_proof` | Exit 0: **751/751 PASS** (507 whitebox + 244 blackbox, 0 failures, 0 skips, 0 Perceus RC leaks) |

## Package Deliverables & Effect-ization

All code is pure portable `.tky` (zero FFI declarations, zero lint-suppression attributes, zero `Layer` merge-all helpers, zero shell heredocs, zero reserved keyword `error` identifiers):

1. **`std/cred/` (`@cred`, NEW)**:
   - `errors.tky`: Schema-derived `CredErrorKind`, `CredError`, `CredErrorInfo`, `toErrorInfo`, `orRaise`.
   - `clock.tky`: `CredClock` and `FixedClockConfig` capabilities with `SystemCredClockLayer` (`Clock`) and `FixedCredClockLayer`.
   - `crypto_random.tky`: `CsprngEntropyLayer` and scoped zeroizing `CsprngRandomLayer` bridging `@crypto.Csprng` into `@random.EntropySource` / `@random.Random` without introducing a `std/crypto <-> std/random` cycle.
   - `jwt.tky`: `HS256`, `HS512`, `EdDSA` sign/verify (`! [CredError] with { Clock }` / `with { CredClock }`), strict rejection of `alg:none`, algorithm mismatch, tampered signatures, expired/not-yet-valid/future-`iat`, `iss`, and `aud` claims.
   - `jwk.tky`: JWK/JWKS parser, lookup by `kid` or thumbprint, RFC 7638 canonical SHA-256 thumbprint (verified against RFC 8037 Appendix A.1/A.3 Ed25519 vector `kPrK_qmxVWaYVA9wwBF6Iuo3vVzz7TxHCTwXBygrS4k`), and `verifyJwtWithJwks` / `verifyJwtWithJwksWithClock`.
   - `x509.tky`: Pure ASN.1 DER TLV parser, PEM certificate decoder, `UTCTime` & `GeneralizedTime` parsing via `@datetime`, validity-window / subject-issuer checks, `isCertIssuedBy`, SHA-256 fingerprint, and pure Ed25519 X.509 v3 DER/PEM builder helpers.
2. **`std/resilience/` (additive)**:
   - `errors.tky`: Schema-derived `ResilienceErrorKind`, `ResilienceError`, `ResilienceErrorInfo`.
   - `schedule.tky`: `RetrySchedule` (`spaced`, `spacedMs`, `exponential`, `exponentialMs`, `recurs`, `upTo`, `upToMs`, `jittered`, `union`, `intersect`), `nextDelayPure`, `nextDelay` (`@random.Random`), `retryOrRaise`, `retryEffectOrRaise`, `retryWithCount`.
   - `bulkhead.tky`: Scope-safe `PermitSemaphore` (`@scope.acquireRelease` `withPermits` / `withPermitsWait`), `Bulkhead` / `BulkheadLayer`, `LoadShedder` / `LoadShedding` / `LoadShedderLayer`, `Deadline` / `withDeadline` / `withTimeout`.
3. **`std/cache/` (additive)**:
   - `weighted.tky`: Schema-derived `CacheErrorKind`, `CacheError`, `CacheErrorInfo`, `EvictionReason`, `CacheStats`; `WeightedCache` enforcing count + weight caps, TTL expiry, LRU eviction, Effect `! [CacheError]` `weightedGetOrLoadOrRaise` memoization, `onEvict` listeners, and eviction history.
4. **`std/config/` (additive + internal prefix threading)**:
   - `layered.tky`: `ConfigErrorInfo`, opaque `Secret` with constant-time `secretEquals` and `"[REDACTED]"` redaction, `ProviderSource` (`orElse`, `layered`, `nestedProvider`, `providerFromJson`, `providerFromToml`, `providerFromEnv`, `providerFromMap`), `ProviderStack` / `LayeredConfigLayer` / `PureLayeredConfigLayer` via `Layer.provideMerge`, and `nestedWithSep` / `nested` / `nestedEnv`.
   - `config.tky`: Opaque `Config a` threads `(sep, prefix)` internally without changing any public signature, eliminating the `handle` self-recursion trap and enabling `nested` across every `ConfigProvider` layer.
5. **`std/datetime/` (additive)**:
   - `civil.tky`: `DateTimeErrorKind` / `DateTimeErrorInfo` (`deriving (Schema)`), `YearMonthDayHMS`, `dayOfWeek`, `UtcOffset` parse/format/convert, `toIso8601WithOffset`.
   - `cron.tky`: 5-field Vixie Cron parser + macros, `matchesCron`, `matchesCronWithOffset`, bounded field-jumping `nextCronOccurrence`, `nextCronOccurrenceWithOffset`, `nextCronOccurrences`.
6. **`std/random/` (additive)**:
   - `sampling.tky`: `nextBytes`, immutable `shuffle` / `shuffleList`, `choose` / `chooseList` / `chooseWeighted` / `tryChooseWeighted`, `sampleWithoutReplacement`, `EntropySource`, pure ChaCha20-20 `CryptoPrng`, and scoped zeroizing `CryptoRandomLayer` / `DeterministicCryptoRandomLayer`.

## Notes on Pre-existing Compiler Findings Worked Around Within Boundary

- **No `handle` outer-env dispatch**: `tky_env_apply_layer` invokes `handle` arms with the inner `&env_1`, so self-delegating `ConfigProvider.lookup` inside a `handle` arm recursed infinitely. Solved cleanly inside `std/config/` by threading `(sep, prefix)` inside the opaque `Config a` closure (0 public signature changes).
- **Flat record field lookup in untyped lambdas**: In `adapters/adapters.tky`, `st.nowMs` inside an untyped `step` lambda collided with `@oracle.VirtualClock.nowMs` (slot 0). Caught directly by the generated `WeightedCacheLruTtl [testplan] failure_s5_v40` conformance test and fixed by renaming adapter-local fields (`nowMs` -> `cacheClockMs`, `alg` -> `algName`, `nextDelay` -> `delayVal`).
- **`fsl-testgen` CLI input format**: `fsl-testgen generate --target tky` accepts `testgen-input` JSON (not raw `test-plan.v1` JSON), while `./_build/bin/fsl-testgen-target-tky --testplan <file.testplan.json> -o <out>` generates directly from `test-plan.v1`. Both `fsl-testgen plugin-check fsl-testgen-target-tky` (24/24) and standalone generation across all 4 `.testplan.json` files succeeded with 0 errors.

## Hygiene & Boundary Verification

- Strict 8-directory boundary: `std/cred/`, `std/resilience/`, `std/cache/`, `std/config/`, `std/datetime/`, `std/random/`, `specs/std_p2c_cred_core/`, `examples/std_p2c_cred_core_proof/`.
- Lint-suppression, heredoc, FFI, and `Layer` merge-all scans: **0 matches** across all 8 directories.
- No `_build/`, `target/`, or compiled binaries tracked in Git.
