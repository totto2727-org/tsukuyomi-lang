# Compiler & Core `std/` Formal Verification Report

## Summary

All 7 FSL 5 specifications in `specs/compiler_and_core/` pass `fslc check`, exhaustive explicit model checking (`--engine explicit --depth 16 --deadlock error --vacuity error`), and 1-inductive proving (`--engine induction`) using `fslc` 5.3.0 (Z3 4.16.0.0) with zero warnings, zero errors, and zero counterexamples. Every generated `*.testplan.json` is under 1 MB.

The native proof & conformance replay package in `examples/formal_compiler_core_proof/` passes `tky check`, `tky prove` (13/13 contract obligations + 4/4 FSL 5 flows `PROVED`), and `tky test` (188/188 tests `PASS`, including all 12 new blackbox conformance tests, with 0 failures and 0 Perceus RC leaks).

## Tool Versions

- `fslc`: `5.3.0` (`/nix/store/lgzadd2s829pfkxhxd5bx0dh2k53rxj5-fsl-5.3.0/bin/fslc`, `fsl-core 5.3.0`, `Z3 4.16.0.0`)
- `tky`: `./_build/bin/tky`

## FSL 5 Specifications (`specs/compiler_and_core/`)

| Spec File | Explicit Closure | Reachable States | Closure Depth | User Invariants / Total (w/ `_bounds_*`) | `trans` | `reachable` | Induction (`k=1`) | `testplan` Depth | Vectors (Selected / Available) | `testplan` Size |
| --- | --- | ---: | ---: | :---: | ---: | ---: | --- | ---: | :---: | ---: |
| `compiler_build_cache.fsl` | `proved` (`unbounded`) | 84 | 7 | 5 / 10 | 1 | 4 | `proved` (`unbounded`) | 4 | 154 / 488 | 329,110 B |
| `compiler_wasm_target_matrix.fsl` | `proved` (`unbounded`) | 284 | 7 | 5 / 7 | 1 | 7 | `proved` (`unbounded`) | 2 | 272 / 660 | 427,763 B |
| `compiler_perceus_mir_cow.fsl` | `proved` (`unbounded`) | 19 | 6 | 6 / 16 | 0 | 4 | `proved` (`unbounded`)* | 4 | 151 / 180 | 488,936 B |
| `std_collections_cow.fsl` | `proved` (`unbounded`) | 380 | 9 | 5 / 14 | 2 | 4 | `proved` (`unbounded`) | 3 | 284 / 649 | 688,323 B |
| `std_schema_nullability.fsl` | `proved` (`unbounded`) | 50 | 5 | 7 / 12 | 0 | 6 | `proved` (`unbounded`) | 2 | 489 / 644 | 717,433 B |
| `std_cache_pool_pubsub.fsl` | `proved` (`unbounded`) | 40 | 6 | 4 / 14 | 1 | 7 | `proved` (`unbounded`)* | 2 | 202 / 225 | 550,107 B |
| `std_cli_resolution_editor.fsl` | `proved` (`unbounded`) | 119 | 9 | 4 / 10 | 2 | 7 | `proved` (`unbounded`) | 2 | 177 / 210 | 435,551 B |

\* `fslc verify --engine induction` reported `"not_covered": ["int_overflow"]` on bounded arithmetic fields in `compiler_perceus_mir_cow.fsl` and `std_cache_pool_pubsub.fsl`; all state invariants and `_bounds_*` checks proved with `k_used = 1`, zero warnings, and full explicit closure.

## Proved Properties per Spec

1. **`compiler_build_cache.fsl`** (`CompilerBuildCache`, maps to `compiler/cache/cache.tky` & `compiler/pkg/link_config.tky`)
   - Invariants: `ZeroStaleArtifactReuse`, `NoCacheNeverHits`, `LinkSaltMismatchInvalidatesHit`, `CommittedCacheCoherent`, `ClearedCacheDefaults`
   - `trans`: `HitOnlyFromFreshCache`
   - `reachable`: `ReachCacheHit`, `ReachSaltInvalidationRebuild`, `ReachNoCacheBypass`, `ReachMissingOutputMiss`
2. **`compiler_wasm_target_matrix.fsl`** (`CompilerWasmTargetMatrix`, maps to `compiler/wasm_cm/{targets,sync_guard,asyncify}.tky`)
   - Invariants: `NoBareWasmAliasAccepted`, `EmitJsWitAsyncifyExclusivity`, `SyncGuardEnforcedOnWasmCore`, `AsyncifyExcludesReturnCall`, `RejectionsMatchExactCauses`
   - `trans`: `AsyncifyLoweringEliminatesReturnCall`
   - `reachable`: `ReachRejectedAlias`, `ReachRejectedFlagConflict`, `ReachRejectedSyncGuard`, `ReachWasmCoreSyncAccepted`, `ReachWasmCoreAsyncifyLowered`, `ReachWasmJspiAccepted`, `ReachWasmCmWitAccepted`
3. **`compiler_perceus_mir_cow.fsl`** (`CompilerPerceusMirCow`, maps to `compiler/mir/lower.tky` & `crates/tky-runtime/csrc/tky_rt.c`)
   - Invariants: `ExactRcFromLocals`, `NoUseAfterFree`, `ExactMReleaseBalance`, `CowInPlaceRequiresUniqueRc`, `CowCloneIsolatesAlias`, `ZeroLeakOnScopeExit`
   - `reachable`: `ReachUniqueCowReuse`, `ReachReleaseEnablesUniqueReuse`, `ReachSharedCowClone`, `ReachCleanScopeExitZeroLeak`
4. **`std_collections_cow.fsl`** (`StdCollectionsCow`, maps to `crates/tky-runtime/csrc/tky_rt.c`)
   - Invariants: `ImmutableSnapshotIsolationA`, `ImmutableSnapshotIsolationB`, `AliasedBuffersNeverDiverge`, `CowReuseOnlyWhenUnaliased`, `MutableFreezeBoundaryIsolated`
   - `trans`: `MutableWriteNeverMutatesFrozenSnapshot`, `AliasedWriteNeverMutatesPeerSnapshot`
   - `reachable`: `ReachUniqueCowReuse`, `ReachAliasedClonePreservesPeer`, `ReachDivergedReusesInPlace`, `ReachMutableIsolatedFromFrozen`
5. **`std_schema_nullability.fsl`** (`StdSchemaNullability`, maps to `std/schema`, `std/option`, `std/nullable`, `std/nullish`)
   - Invariants: `ReadyStateClean`, `NeverConflateOptionNullAndAbsent`, `NeverConflateNullableAbsentAndNull`, `OptNullableThreeWayDistinct`, `NullishAbsorbsAbsentAndNull`, `RequiredRejectsAbsentAndNull`, `RoundTripWirePreservation`
   - `reachable`: `ReachOptionRejectsNull`, `ReachNullableRejectsAbsent`, `ReachOptNullableRoundTripNull`, `ReachOptNullableRoundTripAbsent`, `ReachNullishAsNullEncode`, `ReachNullishDefaultOmit`
6. **`std_cache_pool_pubsub.fsl`** (`StdCachePoolPubsub`, maps to `std/cache`, `std/pool`, `std/pubsub`, bounded runtime queue)
   - Invariants: `IdleStateClean`, `CacheBoundedCapacityAndTtl`, `PoolPermitConservation`, `PubsubBoundedQueueAndCleanup`
   - `trans`: `PoolExitAlwaysRestoresPermit`
   - `reachable`: `ReachCacheTtlReload`, `ReachCacheLruEvictBKeepMruA`, `ReachPoolReleaseOnErr`, `ReachPoolReleaseOnCancel`, `ReachPoolShutdownClean`, `ReachPubsubBackpressure`, `ReachPubsubCancelCleanup`
7. **`std_cli_resolution_editor.fsl`** (`StdCliResolutionEditor`, contract model for parallel `std/cli`)
   - Invariants: `ModeStateClean`, `PrecedenceLatticeExact`, `EditorStrictOrderRootToSubAndOptToPos`, `PreHandlerAbortNeverRunsHandler`
   - `trans`: `HandlerOnlyRunsAfterSubPositional`, `NoAdvanceAfterAbort`
   - `reachable`: `ReachExplicitFalseArgvOverridesEnvTrue`, `ReachEnvOverridesConfig`, `ReachConfigOverridesDefault`, `ReachDefaultFallback`, `ReachHandlerAfterFullOrder`, `ReachPreHandlerAbortOnError`, `ReachPreHandlerAbortOnCancel`

## Exact Verification Commands & Outputs

### `fslc` 5.3.0

Commands executed per `<stem>` in the table above:
- `/nix/store/lgzadd2s829pfkxhxd5bx0dh2k53rxj5-fsl-5.3.0/bin/fslc check specs/compiler_and_core/<stem>.fsl` -> `"result": "ok"`, `"warnings": []` (7/7)
- `/nix/store/lgzadd2s829pfkxhxd5bx0dh2k53rxj5-fsl-5.3.0/bin/fslc verify --no-cache --engine explicit --depth 16 --deadlock error --vacuity error specs/compiler_and_core/<stem>.fsl` -> `"result": "proved"`, `"completeness": "unbounded"`, `"warnings": []` (7/7)
- `/nix/store/lgzadd2s829pfkxhxd5bx0dh2k53rxj5-fsl-5.3.0/bin/fslc verify --no-cache --engine induction specs/compiler_and_core/<stem>.fsl` -> `"result": "proved"`, `"completeness": "unbounded"`, `"warnings": []` (7/7)
- `/nix/store/lgzadd2s829pfkxhxd5bx0dh2k53rxj5-fsl-5.3.0/bin/fslc testplan --depth <d> specs/compiler_and_core/<stem>.fsl > specs/compiler_and_core/<stem>.testplan.json` -> all 7 files under 1 MB (329,110 B – 717,433 B)

Fixes made during verification:
- `std_collections_cow.fsl`: parenthesized the first conjunct of `CowReuseOnlyWhenUnaliased` so FSL 5 implication precedence enforces both clauses during 1-induction.
- `std_cache_pool_pubsub.fsl`: removed an over-constrained `cache_c => (not cache_a_expired and cache_mru == MruC)` conjunct in `CacheBoundedCapacityAndTtl` because valid hits or TTL expirations on key `A` can occur while key `C` remains cached.

### `./_build/bin/tky check` & `./_build/bin/tky prove`

```text
OK: checked examples/formal_compiler_core_proof
[contract] cacheNextSizeAfterEvict (ensures #1): PROVED (PROVED)
[contract] cacheNextSizeAfterEvict (ensures #1): PROVED (PROVED)
[contract] cacheRebuiltCount (ensures #1): PROVED (PROVED)
[contract] cliAdvanceStage (ensures #1): PROVED (PROVED)
[contract] cliRemainingStages (ensures #1): PROVED (PROVED)
[contract] perceusLiveAfterDrop (ensures #1): PROVED (PROVED)
[contract] perceusReleaseSharedRc (ensures #1): PROVED (PROVED)
[contract] perceusRetainRc (ensures #1): PROVED (PROVED)
[contract] poolCheckoutCheckedOut (ensures #1): PROVED (PROVED)
[contract] poolReleaseCheckedOut (ensures #1): PROVED (PROVED)
[contract] poolRemainingPermits (ensures #1): PROVED (PROVED)
[contract] pubsubDequeueLen (ensures #1): PROVED (PROVED)
[contract] pubsubEnqueueLen (ensures #1): PROVED (PROVED)
[flow] BuildCacheLifecycle: PROVED (exit 0)
[flow] CliEditorFlow: PROVED (exit 0)
[flow] PerceusCowFlow: PROVED (exit 0)
[flow] WasmTargetValidationFlow: PROVED (exit 0)
OK: proved 13 contract obligation(s) and 4 flow(s) in examples/formal_compiler_core_proof
```

### `./_build/bin/tky test examples/formal_compiler_core_proof`

Exited `0` with `188` `PASS` lines across the workspace stdlib suite and all 12 new blackbox conformance tests, `0` failures, and `0` Perceus RC leaks:

```text
PASS [blackbox] build cache contract replay covers hit, source/salt/output invalidation, no-cache, and purge
PASS [blackbox] wasm target matrix contract replay enforces alias ban, flag exclusivity, sync guard, and tail-call lowering
PASS [blackbox] cli precedence lattice exhaustive 54-case replay and Editor order/abort contract
PASS [blackbox] proved refinement BoundedCap and LIA contract helpers satisfy boundaries
PASS [blackbox] immutable Array, Map, and Set reuse in place when unique and isolate aliases on write
PASS [blackbox] MutableArray, MutableMap, and MutableSet freeze/thaw clone boundary isolates immutable snapshots
PASS [blackbox] schema 4-way nullability and Option (Nullable T) never conflate absent, null, and value
PASS [blackbox] option, result, nullable, nullish, and json combinator roundtrips
PASS [blackbox] cache coalesces concurrent loads, skips caching Err, expires TTL, and evicts LRU
PASS [blackbox] pool conserves permits across Ok, Err, Cancel, concurrent contention, and idempotent shutdown
PASS [blackbox] pubsub broadcasts in order, unsubscribes on exit/cancel, and bounded queue enforces backpressure
PASS [blackbox] duration, datetime, and config enforce normalization, ISO-8601 validity, and strict Missing/Invalid errors
```
