# `std/stream` (`@stream`)

Pure streams pull one chunk at a time. `merge` alternates between input
chunks until either input ends, then forwards the remaining stream.

`fromPull`, `mapPar` and `groupedWithin` return an effectful `PullStream`.
Use `takePull` to limit demand and `runCollectPull` to collect finite results.
Each `mapPar` pull runs a single ordered window of up to 256 jobs, bounded
by the requested concurrency and the remaining input chunk. A partial
final window may perform work beyond the last item requested by `takePull`.

## Co-located Proofs & Tests

- `std_stream_backpressure.{fsl,testplan.json}`: Formal FSL 5 specification for
  pull backpressure and slot accounting (synced via `tky prove`).
- `stream_test.tky`: Direct unit tests. Cross-package conformance replay with
  `@oracle` lives in `std/resilience/stream_resilience_conformance_test.tky`
  (because `std/json` and `std/oracle` depend on `std/stream`).
