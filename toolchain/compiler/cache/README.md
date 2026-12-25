# `compiler/cache` (`@cache`)

Content-addressed incremental build cache storing typed interfaces, lowered
MIR, link-option salts, and atomic cross-worktree artifacts with `--no-cache`
bypass and timing/stats reporting.

## Co-located Proofs & Tests

- `compiler_build_cache.{fsl,testplan.json}`: Formal FSL 5 specification for
  build-cache invalidation and eviction invariants (synced via
  `tky prove`).
- `cache_test.tky`, `rt_stats_cache_test.tky`, `cache_conformance_wbtest.tky`:
  Unit, runtime-stats, and build-cache invalidation conformance tests.
