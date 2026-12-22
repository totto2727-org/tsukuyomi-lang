# Item 362 — Incremental package checking

## Scheduling and ownership

- `compiler/types/checker.tky` — `checkPackagesIncrementalLoop` consumes one ordered batch at a time. `checkSinglePackageFresh` publishes sources, parse diagnostics and syntax-error flags at the original package index. A missing batch takes the existing serial parse path.
- `compiler/types/package_wave.tky` — `freshWaveEnd` and `independentImports` select a contiguous antichain in graph order. Every explicit dependency must precede the batch. Standard packages are barriers because of implicit imports. A possible interface hit is also a barrier, including an invalid or missing interface at a supplied path. Test mode and cache bypass ignore interface paths as before.
- `compiler/types/tky.pkg` imports `std/parallelism`. `prepareWave` batches 4 to 32 eligible packages. The runtime uses the inherited worker budget and falls back to serial execution at one job. The cap bounds retained ASTs independently of the worker count.
- `snapshotWave` and `snapshotFiles` perform filesystem reads and source cache updates on the caller. `preparePackage` parses source and white-box files in order, indexes constructors and collects declaration references in private maps. The Item 350 port uses `@mut.withLocalMut` for scratch maps. The result retains the original immutable source pairs so that publication never substitutes a missing file with an empty string. Only immutable input and output records cross the array parallel map boundary. Timings below predate the port to 7e22ef6.
- `compiler/types/unused.tky` — `checkPkgUnusedPrepared` restores membership sets from immutable key lists. The serial path uses the original constructor map and reference walk. Syntax-error suppression and unused diagnostics stay ordered.

## Serial constraints

`pass1aStubs` still allocates error tags and capability slots in declaration order. Interface deserialization validates the original input counters and restores the cached outputs, fast signatures and arities. The checker publishes checked packages and diagnostics in graph order. Import independence alone cannot justify independent inference because `checker_numeric.tky` searches all earlier packages for trait implementations. `CheckedPkg`, effect rows, the unifier and checker context also contain fiber-local state. This change parallelizes preparation and reference analysis only. Black-box tests still run after package publication.

## Verification

`compiler/types/package_wave_wbtest.tky` covers the import and interface barriers and mixed empty/nonempty tag prefixes. The package check with plugins disabled, formatting check and FSL sync passed. Full `tky test --no-sync compiler/types` stopped on pre-existing TKY-FSL-003 for compiler_effect_row_soundness (recorded f868bfe2455e, computed 9ff9e451aef5). Generated oracles were left untouched.

## Measurements

A native C backend harness called `checkWorkspaceIncrementalWithDiagnostics` in normal mode with cache bypass, source strings already in memory and four runtime workers (`TKY_FIBER_WORKERS=4`). Each independent package contained 80 public functions of the form `pub fn f0 x = x + 0` through `f79`. The harness failed on diagnostics. It timed only repeated checks with the millisecond clock. Separate executables used the baseline types package in `_build/base` and the edited package with otherwise identical dependencies. Three runs per build alternated before/after, after/before, before/after.

| Workload               | Before (ms)      | After (ms)       | Median before → after |
| ---------------------- | ---------------- | ---------------- | --------------------- |
| 1 package × 20 checks  | 417, 350, 274    | 461, 314, 298    | 350 → 314             |
| 16 packages × 5 checks | 2527, 2336, 2197 | 1165, 1155, 1157 | 2336 → 1157           |

The small case stayed serial and varied with host load. The wide case took about half the baseline time on this synthetic workload. These measurements exclude discovery, linking and filesystem latency.

## File batches outside package waves

In `compiler/types/checker.tky`, `parseFilesIntoCached` dispatches full lists of at least eight files when the resolved job budget exceeds one. Partial ranges and smaller lists remain serial. The caller reuses cached sources, reads misses in file order and freezes the pairs into an array. In `compiler/types/package_wave.tky`, `parseOneSnapshot` runs through a chunked parallel map with the shared auto budget and ceiling(files / jobs) chunk size. `publishParsedFiles` and `publishParsedFile` append diagnostics and declarations by original index. Package waves bypass this path, avoiding nested dispatch. Source, white-box and black-box lists retain their separate boundaries.

The same four-worker harness with one package, 16 files of 40 distinct functions each and five checks took 614, 582, 582 ms before and 512, 459, 536 ms after (median 582 → 512 ms). The one-file case above remains below the threshold. The file benchmark ran on the final code and emitted no diagnostics.

An isolated native C test run including the new wave test, existing fiber safety tests and dependencies passed 39 tests before the file batching addition. The final package passed check, formatting, FSL sync and the file benchmark. See the [integration results](parallelization-report.md) for the subsequent generated suite run after synchronizing the oracle headers.
