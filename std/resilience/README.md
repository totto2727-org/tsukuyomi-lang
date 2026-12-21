# `std/resilience` (`@resilience`)

Effect-native retry schedules, token-bucket rate limiting, bounded bulkhead
permit semaphores, and circuit breakers (`Closed` -> `Open` -> `HalfOpen`).

## Co-located Proofs & Tests

- `std_resilience.{fsl,testplan.json}` and
  `resilience_schedule_semaphore.{fsl,testplan.json}`: Formal FSL 5 specs for
  circuit-breaker transitions, rate limits, and bulkhead permit conservation
  (synced via `tky prove`).
- `resilience_test.tky`, `resilience_wbtest.tky`,
  `resilience_conformance_test.tky`, `stream_resilience_conformance_test.tky`,
  `p2c_compat_test.tky`, `p2c_pbt_oracle_test.tky`: Unit, conformance,
  compatibility, `@pbt`, and `@oracle` suites.
