# `std/stream` (`@stream`)

Pull-based lazy chunked `Stream` with explicit typed error channels, bounded
backpressure concurrency, and `Scope`-backed resource cleanup on completion,
failure, or downstream cancellation.

## Co-located Proofs & Tests

- `std_stream_backpressure.{fsl,testplan.json}`: Formal FSL 5 specification for
  pull backpressure and slot accounting (synced via `tky prove`).
- `stream_test.tky`: Direct unit tests. Cross-package conformance replay with
  `@oracle` lives in `std/resilience/stream_resilience_conformance_test.tky`
  (because `std/json` and `std/oracle` depend on `std/stream`).
