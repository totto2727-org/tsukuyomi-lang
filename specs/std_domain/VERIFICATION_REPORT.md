# Domain `std/` Packages FSL 5 Formal Verification Report

## Environment

- Verifier: `fslc-rust 5.3.0` (`/nix/store/lgzadd2s829pfkxhxd5bx0dh2k53rxj5-fsl-5.3.0/bin/fslc`)
- Core: `fsl-core 5.3.0`
- Solver: `Z3 4.16.0.0` (`native-z3`)
- Edition: `fsl 5` (`edition: next`, `fsl_edition: 5`)

## Summary Matrix

All five domain specifications pass **bare** `fslc check` (0 warnings), **bare** `fslc verify` (exit 0, `result: "verified"`), **bare** `fslc verify --engine induction` (exit 0, `result: "proved"`, `completeness: "unbounded"`), **bare** `fslc verify --engine explicit --deadlock error --vacuity error` (exit 0), and `fslc verify --engine explicit --deadlock error --vacuity error --depth 20` (exit 0, `result: "proved"`, full state closure, `deadlock.found == false`).

| Spec File | Spec Name | Reachable States | Depth Reached | Max Frontier | Full Closure | Deadlock | Domain Invariants (+ Bounds) | `trans` Props | Reachables | Actions Covered | Testplan Size | Testplan Cases (`setup` / `requires_failed`) |
| --- | --- | ---: | ---: | ---: | :---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `std_stream_backpressure.fsl` | `StdStreamBackpressure` | 39 | 9 | 7 | `true` | `false` | 4 (+5 = 9) | 1 | 5 | 12/12 | 391,363 B (382.2 KiB, `depth=4`) | 219 (601 / 219; 264 avail, 45 uncov) |
| `std_resilience.fsl` | `StdResilience` | 60 | 6 | 14 | `true` | `false` | 4 (+5 = 9) | 1 | 5 | 12/12 | 475,766 B (464.6 KiB, `depth=4`) | 275 (793 / 275; 492 avail, 217 uncov) |
| `std_sql_tx.fsl` | `StdSqlTx` | 33 | 7 | 9 | `true` | `false` | 3 (+6 = 9) | 2 | 5 | 13/13 | 462,945 B (452.1 KiB, `depth=4`) | 236 (668 / 236; 286 avail, 50 uncov) |
| `std_caseyard_vm.fsl` | `StdCaseyardVm` | 22 | 6 | 7 | `true` | `false` | 3 (+7 = 10) | 2 | 3 | 10/10 | 212,941 B (208.0 KiB, `depth=4`) | 96 (280 / 96; 130 avail, 34 uncov) |
| `std_ui_signal_scope.fsl` | `StdUiSignalScope` | 159 | 13 | 24 | `true` | `false` | 3 (+11 = 14) | 1 | 5 | 14/14 | 854,899 B (834.9 KiB, `depth=3`) | 327 (735 / 327; 378 avail, 51 uncov) |

Total across all 5 models: **313** distinct reachable states (all with full closure and 0 deadlocks), **17** domain invariants (+34 auto-generated type bound invariants = **51** total), **7** `trans` properties, **23** `reachable` witnesses, **61/61** actions covered, and **1,153** `test-plan.v1` cases (**3,077** positive `setup` transitions + **1,153** negative `requires_failed` guard rejections).

## Exact Per-Spec Verification Details

### 1. `std_stream_backpressure.fsl` (`StdStreamBackpressure`)

- Source mapping: `std/stream/stream.tky` (`StreamStep` / `fromPull` / `fromArrayChunked` / `take`, `mapPar` bounded `@semaphore` concurrency & ordered `doneQ` reassembly, structured `@fiber.zip` / `@fiber.all` cancellation drain).
- Invariants proved:
  - `_bounds_phase`, `_bounds_demand`, `_bounds_produced`, `_bounds_in_flight`, `_bounds_emitted`
  - `BoundedParallelConcurrency`
  - `PullDemandBackpressure`
  - `LosslessOrderedConservation`
  - `CancellationCleanupZeroLeaks`
- Transition properties proved: `NoOutOfOrderEmission`.
- Reachable witnesses: `ReachFailedClean` (step 2), `ReachCancelledClean` (step 3), `ReachMaxConcurrency` (step 3), `ReachOutOfOrderBuffered` (step 4), `ReachLosslessCompleted` (step 8).

### 2. `std_resilience.fsl` (`StdResilience`)

- Source mapping: `std/resilience/resilience.tky` (`CircuitBreaker`, `RateLimiter`) and `@semaphore`/`@pool` bulkhead permit conservation.
- Invariants proved:
  - `_bounds_cb_state`, `_bounds_cb_failures`, `_bounds_rl_tokens`, `_bounds_bh_active`, `_bounds_bh_avail`
  - `CircuitBreakerStateCoherence`
  - `RejectionOnlyWhenOpen`
  - `RateLimiterTokenConservation`
  - `BulkheadPermitBound`
- Transition properties proved: `NoOpenDirectToClosed`.
- Reachable witnesses: `ReachBhFull` (step 2), `ReachCbHalfOpen` (step 3), `ReachCbOpenRejected` (step 3), `ReachRlEmpty` (step 3), `ReachComposedUnderLoad` (step 5).

### 3. `std_sql_tx.fsl` (`StdSqlTx`)

- Source mapping: `std/sql/sql.tky` (`withTransaction`, `withTransactionResult`, `@scope.onInterrupt safeRollback`), `std/sql_sqlite/sqlite_memory.tky`, and `std/sql_sqlite/sqlite_native.tky` (nested SQLite `SAVEPOINT` / `RELEASE SAVEPOINT` / `ROLLBACK TO SAVEPOINT`).
- Invariants proved:
  - `_bounds_phase`, `_bounds_depth`, `_bounds_committed_val`, `_bounds_working_val`, `_bounds_snap_outer`, `_bounds_snap_inner`
  - `ZeroLeakedDepthOnExit`
  - `SnapshotConsistency`
  - `ZeroDirtyWritesAfterRollback`
- Transition properties proved: `NoCommitOnErrorOrCancel`, `CommitOnlyFromActiveOk`.
- Reachable witnesses: `ReachRollbackSavepointKeepsOuter` (step 2), `ReachCommitOuterWrite` (step 3), `ReachRollbackOnCancel` (step 3), `ReachRollbackOnErr` (step 3), `ReachCommitNestedSavepoint` (step 5).

### 4. `std_caseyard_vm.fsl` (`StdCaseyardVm`)

- Source mapping: `std/caseyard/caseyard.tky`, `std/caseyard_local/caseyard_local.tky`, and `std/caseyard_unkernel/caseyard_unkernel.tky` (snapshot prepare/load/free, clone VM COW overlays, `@scope.acquireRelease` teardown).
- Invariants proved:
  - `_bounds_phase`, `_bounds_snap_base_data`, `_bounds_clone_a`, `_bounds_clone_a_data`, `_bounds_clone_b`, `_bounds_clone_b_data`, `_bounds_live_vms`
  - `ExactLiveVmAccounting`
  - `SnapshotCowIsolation`
  - `ScopeTeardownZeroLeaks`
- Transition properties proved: `NoCloneWithoutSnapshot`, `LifecycleMonotonicOrder`.
- Reachable witnesses: `ReachDestroyedZeroLeaks` (step 2), `ReachBothClonesDivergedCow` (step 6), `ReachCloneBAfterCloneADestroyed` (step 6).

### 5. `std_ui_signal_scope.fsl` (`StdUiSignalScope`)

- Source mapping: `std/ui/reactive.tky` (`batch`, `drainComputeds`, `drainEffects`, `disposeScope`), `std/ui/vocabulary.tky` (`virtualListVisibleRange`, `reportVirtualItemLayout`), and `std/ui/host.tky` (scoped host handles).
- Invariants proved:
  - `_bounds_phase`, `_bounds_src`, `_bounds_node_a`, `_bounds_node_b`, `_bounds_derived`, `_bounds_observed_derived`, `_bounds_vl_total`, `_bounds_vl_start`, `_bounds_vl_end`, `_bounds_live_reactive_handles`, `_bounds_live_host_handles`
  - `GlitchFreeDiamondSettled`
  - `VirtualListWindowBounds`
  - `ScopeZeroLeakedHandles`
- Transition properties proved: `NoEffectRunBeforeTopologicalSettle`.
- Reachable witnesses: `ReachDisposedZeroLeaks` (step 1), `ReachVirtualListEmpty` (step 1), `ReachLevel1OutOfOrderRightFirst` (step 2), `ReachVirtualListScrolledEnd` (step 2), `ReachDiamondMaxSettled` (step 6).
- Testplan note: regenerated with `--depth 3` (834.9 KiB) so the artifact stays under 1 MiB (`--depth 4` was 1,294.4 KiB).

## Exact `fslc` 5.3.0 Verification Commands & Outputs

```text
FSLC=/nix/store/lgzadd2s829pfkxhxd5bx0dh2k53rxj5-fsl-5.3.0/bin/fslc

=== std_stream_backpressure ===
$FSLC check specs/std_domain/std_stream_backpressure.fsl
  -> stream check: ok warnings: []
$FSLC verify specs/std_domain/std_stream_backpressure.fsl
  -> stream verify(bare): verified depth: 8 checked_to: 8 completeness: bounded
$FSLC verify --engine induction specs/std_domain/std_stream_backpressure.fsl
  -> stream induction(bare): proved completeness: unbounded checked_to: 8
$FSLC verify --engine explicit --deadlock error --vacuity error specs/std_domain/std_stream_backpressure.fsl
  -> stream explicit(bare): verified states: 38 depth_reached: 8 closure: False deadlock: {'found': False}
$FSLC verify --engine explicit --deadlock error --vacuity error --depth 20 specs/std_domain/std_stream_backpressure.fsl
  -> stream explicit(d=20): proved states: 39 depth_reached: 9 max_frontier: 7 closure: True deadlock: {'found': False} invs: 9 trans: 1 reach: {'ReachCancelledClean': 3, 'ReachFailedClean': 2, 'ReachLosslessCompleted': 8, 'ReachMaxConcurrency': 3, 'ReachOutOfOrderBuffered': 4} actions: 12 all_cov: True
$FSLC testplan specs/std_domain/std_stream_backpressure.fsl > specs/std_domain/std_stream_backpressure.testplan.json
  -> 391363 B (382.2 KiB), depth=4, avail=264, sel=219, setup=601, total_steps=820, unc=45

=== std_resilience ===
$FSLC check specs/std_domain/std_resilience.fsl
  -> check: ok warnings: []
$FSLC verify specs/std_domain/std_resilience.fsl
  -> verify(bare): verified depth: 8 checked_to: 8 completeness: bounded
$FSLC verify --engine induction specs/std_domain/std_resilience.fsl
  -> induction(bare): proved completeness: unbounded checked_to: 8
$FSLC verify --engine explicit --deadlock error --vacuity error specs/std_domain/std_resilience.fsl
  -> explicit(bare): proved states: 60 depth_reached: 6 closure: True deadlock: {'found': False}
$FSLC verify --engine explicit --deadlock error --vacuity error --depth 20 specs/std_domain/std_resilience.fsl
  -> explicit(d=20): proved states: 60 depth_reached: 6 max_frontier: 14 closure: True deadlock: {'found': False} invs: 9 trans: 1 reach: {'ReachBhFull': 2, 'ReachCbHalfOpen': 3, 'ReachCbOpenRejected': 3, 'ReachComposedUnderLoad': 5, 'ReachRlEmpty': 3} actions: 12 all_cov: True
$FSLC testplan specs/std_domain/std_resilience.fsl > specs/std_domain/std_resilience.testplan.json
  -> 475766 B (464.6 KiB), depth=4, avail=492, sel=275, setup=793, total_steps=1068, unc=217

=== std_sql_tx ===
$FSLC check specs/std_domain/std_sql_tx.fsl
  -> check: ok warnings: []
$FSLC verify specs/std_domain/std_sql_tx.fsl
  -> verify(bare): verified depth: 8 checked_to: 8 completeness: bounded
$FSLC verify --engine induction specs/std_domain/std_sql_tx.fsl
  -> induction(bare): proved completeness: unbounded checked_to: 8
$FSLC verify --engine explicit --deadlock error --vacuity error specs/std_domain/std_sql_tx.fsl
  -> explicit(bare): proved states: 33 depth_reached: 7 closure: True deadlock: {'found': False}
$FSLC verify --engine explicit --deadlock error --vacuity error --depth 20 specs/std_domain/std_sql_tx.fsl
  -> explicit(d=20): proved states: 33 depth_reached: 7 max_frontier: 9 closure: True deadlock: {'found': False} invs: 9 trans: 2 reach: {'ReachCommitNestedSavepoint': 5, 'ReachCommitOuterWrite': 3, 'ReachRollbackOnCancel': 3, 'ReachRollbackOnErr': 3, 'ReachRollbackSavepointKeepsOuter': 2} actions: 13 all_cov: True
$FSLC testplan specs/std_domain/std_sql_tx.fsl > specs/std_domain/std_sql_tx.testplan.json
  -> 462945 B (452.1 KiB), depth=4, avail=286, sel=236, setup=668, total_steps=904, unc=50

=== std_caseyard_vm ===
$FSLC check specs/std_domain/std_caseyard_vm.fsl
  -> check: ok warnings: []
$FSLC verify specs/std_domain/std_caseyard_vm.fsl
  -> verify(bare): verified depth: 8 checked_to: 8 completeness: bounded
$FSLC verify --engine induction specs/std_domain/std_caseyard_vm.fsl
  -> induction(bare): proved completeness: unbounded checked_to: 8
$FSLC verify --engine explicit --deadlock error --vacuity error specs/std_domain/std_caseyard_vm.fsl
  -> explicit(bare): proved states: 22 depth_reached: 6 closure: True deadlock: {'found': False}
$FSLC verify --engine explicit --deadlock error --vacuity error --depth 20 specs/std_domain/std_caseyard_vm.fsl
  -> explicit(d=20): proved states: 22 depth_reached: 6 max_frontier: 7 closure: True deadlock: {'found': False} invs: 10 trans: 2 reach: {'ReachBothClonesDivergedCow': 6, 'ReachCloneBAfterCloneADestroyed': 6, 'ReachDestroyedZeroLeaks': 2} actions: 10 all_cov: True
$FSLC testplan specs/std_domain/std_caseyard_vm.fsl > specs/std_domain/std_caseyard_vm.testplan.json
  -> 212941 B (208.0 KiB), depth=4, avail=130, sel=96, setup=280, total_steps=376, unc=34

=== std_ui_signal_scope ===
$FSLC check specs/std_domain/std_ui_signal_scope.fsl
  -> check: ok warnings: []
$FSLC verify specs/std_domain/std_ui_signal_scope.fsl
  -> verify(bare): verified depth: 8 checked_to: 8 completeness: bounded
$FSLC verify --engine induction specs/std_domain/std_ui_signal_scope.fsl
  -> induction(bare): proved completeness: unbounded checked_to: 8
$FSLC verify --engine explicit --deadlock error --vacuity error specs/std_domain/std_ui_signal_scope.fsl
  -> explicit(bare): verified states: 83 depth_reached: 8 closure: False deadlock: {'found': False}
$FSLC verify --engine explicit --deadlock error --vacuity error --depth 20 specs/std_domain/std_ui_signal_scope.fsl
  -> explicit(d=20): proved states: 159 depth_reached: 13 max_frontier: 24 closure: True deadlock: {'found': False} invs: 14 trans: 1 reach: {'ReachDiamondMaxSettled': 6, 'ReachDisposedZeroLeaks': 1, 'ReachLevel1OutOfOrderRightFirst': 2, 'ReachVirtualListEmpty': 1, 'ReachVirtualListScrolledEnd': 2} actions: 14 all_cov: True
$FSLC testplan --depth 3 specs/std_domain/std_ui_signal_scope.fsl > specs/std_domain/std_ui_signal_scope.testplan.json
  -> 854899 B (834.9 KiB), depth=3, avail=378, sel=327, setup=735, total_steps=1062, unc=51
```
