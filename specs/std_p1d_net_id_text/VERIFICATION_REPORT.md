# P1-D `std/` Packages FSL 5 Formal Verification Report

## Environment

- Verifier: `fslc-rust 5.3.0` (`/nix/store/lgzadd2s829pfkxhxd5bx0dh2k53rxj5-fsl-5.3.0/bin/fslc`)
- Core: `fsl-core 5.3.0`
- Solver: `Z3 4.16.0.0` (`native-z3`)
- Edition: `fsl 5` (`edition: next`, `fsl_edition: 5`)

## Summary Matrix

All six P1-D specifications pass **bare** `fslc check` (0 warnings), **bare** `fslc verify` (exit 0, `result: "verified"`, depth 8), **bare** `fslc verify --engine induction` (exit 0, `result: "proved"`, `completeness: "unbounded"`), **bare** `fslc verify --engine explicit --deadlock error --vacuity error` (exit 0, full state closure, `deadlock.found == false`), and `fslc verify --engine explicit --deadlock error --vacuity error --depth 20` (exit 0, `result: "proved"`, full state closure, `deadlock.found == false`, all actions covered, all reachables witnessed).

| Spec File | Spec Name | Reachable States | Depth Reached | Max Frontier | Full Closure | Deadlock | Domain Invariants (+ Bounds) | `trans` Props | Reachables | Actions Covered | Testplan Size | Testplan Cases (`setup` / `requires_failed`) |
| --- | --- | ---: | ---: | ---: | :---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `std_glob_sandbox.fsl` | `StdGlobSandbox` | 60 | 6 | 16 | `true` | `false` | 3 (+4 = 7) | 1 | 4 | 10/10 | 397,278 B (388.0 KiB, `depth=4`) | 214 (626 / 214; 440 avail, 226 uncov) |
| `std_semver_order.fsl` | `StdSemverOrder` | 24 | 4 | 9 | `true` | `false` | 3 (+3 = 6) | 1 | 3 | 11/11 | 241,833 B (236.2 KiB, `depth=4`) | 180 (408 / 180; 264 avail, 84 uncov) |
| `std_ip_cidr.fsl` | `StdIpCidr` | 20 | 5 | 5 | `true` | `false` | 4 (+3 = 7) | 1 | 3 | 8/8 | 147,990 B (144.5 KiB, `depth=4`) | 87 (213 / 87; 144 avail, 57 uncov) |
| `std_uuid_v1_v8.fsl` | `StdUuidV1V8` | 36 | 4 | 10 | `true` | `false` | 3 (+5 = 8) | 1 | 3 | 10/10 | 80,778 B (78.9 KiB, `depth=4`) | 51 (125 / 51; 360 avail, 309 uncov) |
| `std_unicode_grapheme.fsl` | `StdUnicodeGrapheme` | 35 | 4 | 15 | `true` | `false` | 4 (+4 = 8) | 1 | 3 | 12/12 | 534,618 B (522.1 KiB, `depth=4`) | 297 (797 / 297; 420 avail, 123 uncov) |
| `std_varint_codec.fsl` | `StdVarintCodec` | 30 | 5 | 9 | `true` | `false` | 5 (+2 = 7) | 1 | 3 | 7/7 | 215,794 B (210.7 KiB, `depth=4`) | 133 (382 / 133; 196 avail, 63 uncov) |

Total across all 6 models: **205** distinct reachable states (all with full closure and 0 deadlocks), **22** domain invariants (+21 auto-generated type bound invariants = **43** total), **6** `trans` properties, **19** `reachable` witnesses, **58/58** actions covered, and **962** `test-plan.v1` cases (**2,551** positive `setup` transitions + **962** negative `requires_failed` guard rejections = **3,513** total replayed steps).

## Per-Spec Domain Invariants & Witnesses

1. **`std_glob_sandbox.fsl` (`StdGlobSandbox`)** -> `std/glob/{path,glob,gitignore}.tky`
   - Invariants: `SandboxConfinement`, `RejectedRootDepthBound`, `GitignoreStateCoherence`
   - Transition property: `NoEscapeDirectToResolved`
   - Reachables: `ReachTraversalRejected` (step 1), `ReachDirIgnored` (step 2), `ReachGitignoreNegated` (step 2), `ReachSandboxDepthMax` (step 2)
2. **`std_semver_order.fsl` (`StdSemverOrder`)** -> `std/semver/{version,range}.tky`
   - Invariants: `PrereleaseGateSoundness`, `RejectionOnlyWhenPreGated`, `BuildFlagBinary`
   - Transition property: `BuildMetadataOrderInvariant`
   - Reachables: `ReachPreNumRejected` (step 2), `ReachReleaseWithBuild` (step 2), `ReachPreAlphaAccepted` (step 3)
3. **`std_ip_cidr.fsl` (`StdIpCidr`)** -> `std/ip/{ipv4,ipv6,cidr}.tky`
   - Invariants: `SubnetNarrowingMonotone`, `CrossFamilyDisjoint`, `HitRequiresOuterMatch`, `CrossFamFlagCoherence`
   - Transition property: `NoCrossFamilyContainment`
   - Reachables: `ReachCrossFamRejected` (step 1), `ReachInnerAndOuterHit` (step 2), `ReachIpv6Hit` (step 4)
4. **`std_uuid_v1_v8.fsl` (`StdUuidV1V8`)** -> `std/uuid/{uuid,hash}.tky`
   - Invariants: `ExactVersionNibble`, `Rfc9562VariantCoherence`, `V7TimestampMonotone`
   - Transition property: `V7StrictTickOrder`
   - Reachables: `ReachMaxSentinel` (step 1), `ReachV8Rfc` (step 1), `ReachV7MaxTick` (step 3)
5. **`std_unicode_grapheme.fsl` (`StdUnicodeGrapheme`)** -> `std/unicode/{utf8,ucd,norm,grapheme}.tky`
   - Invariants: `ClustersLeScalars`, `WaitContPendingCoherence`, `PicZwjStateCoherence`, `ErrorClearsPending`
   - Transition property: `NoClusterWithoutScalar`
   - Reachables: `ReachTruncatedError` (step 1), `ReachCrlfCluster` (step 2), `ReachZwjCluster` (step 3)
6. **`std_varint_codec.fsl` (`StdVarintCodec`)** -> `std/varint/{fixed,leb128,stream_codec}.tky`
   - Invariants: `ByteCountBounded`, `DecodedCoherence`, `OverflowOnlyAtTenth`, `TruncatedStateCoherence`, `DecodingStateCoherence`
   - Transition property: `NoRoundtripOnError`
   - Reachables: `ReachTruncatedRejected` (step 3), `ReachMaxTenByteDecoded` (step 4), `ReachOverflowRejected` (step 4)

## Tsukuyomi Verification Results

- `tky check .`: exit 0 (`OK: checked .`).
- `tky prove examples/std_p1d_net_id_text_proof`: exit 0 — **33** contract obligations and **6** flows (`SandboxGuardFlow`, `SemverPromotionFlow`, `IpCidrNarrowFlow`, `UuidLifecycleFlow`, `UnicodeUtf8Flow`, `VarintCodecFlow`) — all `PROVED`.
- `tky test examples/std_p1d_net_id_text_proof`: exit 0 — **195 PASS**, **0 FAIL**, **0 Perceus RC leaks** (includes all 3 existing `std/uuid/uuid_test.tky` tests, 180 existing `std/` tests, 6 FSL 5 conformance replay tests covering 962 cases / 3,513 steps, and 6 comprehensive P1-D blackbox tests).
- `tky run --backend cranelift examples/std_p1d_net_id_text_proof`: exit 0 (`std_p1d_net_id_text_proof contracts OK`).
