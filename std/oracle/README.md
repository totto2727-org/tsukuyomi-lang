# `std/oracle` (`@oracle`)

Stateful Model-Based Testing (`StateMachine`, random + BFS exploration),
FSL `ConformanceAdapter` runtime, deterministic virtual clock, and
step-controlled concurrency schedule explorer with shrinking and replay tokens
(`tky-oracle-sched:v1:...`).

## Key Modules

- `model.tky`: `StateMachine`, `ModelConfig`, `TraceFailure`, `runRandomModel`,
  `runBfsModel`, and `ConformanceAdapter` helpers.
- `schedule.tky`: `VirtualClock`, deterministic fiber interleaving explorer,
  schedule shrinking, and replay tokens.

## Co-located Tests

- `oracle_test.tky`: Virtual clock, race exploration, shrinking, and MBT tests.
- `json_conformance_test.tky`: Conformance suite for `std/json` (hosted here to
  avoid a dependency cycle because `std/oracle` depends on `std/json`).
