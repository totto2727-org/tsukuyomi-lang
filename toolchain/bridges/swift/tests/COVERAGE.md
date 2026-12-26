# Foreign bridge verification on arm64 macOS

Run from `toolchain` with `JAVA_HOME`, `JACOCO_AGENT` (runtime JAR) and
`JACOCO_CLI` (standalone JAR) set to absolute paths.

```sh
zsh bridges/swift/tests/coverage.zsh
TKY_BIN=_build/bin/tky TKY_GO_REPLAY_RUN=1 _build/bin/tky test --no-sync --e2e tests/bridge_replay
```

The coverage script uses the Xcode command line tools, FSL 5, Kotlin, Go,
tkyx and an existing CLI at `_build/bin/tky`. It prints its output
directory and keeps the profiles there for inspection. The Go replay
temporarily creates a companion test in `compiler/foreign_go`. Run it
without concurrent package edits. It derives the omitted vector IDs from
the checked-in plan and uses the existing adapter for exact state checks.

## Measurements

The run combined 17 raw profiles with llvm-profdata. It included completion
and host replays, the three language E2E suites, real JVM callbacks, invalid
inputs, allocation and pthread initialization failure injection, and a
Deferred race. Swift used source-based instrumentation. JaCoCo 0.8.14 appended
the JVM E2E and host replay data for the same 27 classes. The table uses
the JaCoCo XML package counter so lines shared by nested classes count once.
Go 1.26.4 used a fresh race-enabled run. No exclusions or adjusted rates.

The table below preserves the historical pre-Zig C line-coverage baseline; the
bridge implementations now live in `tky_swift_bridge.zig`, `tky_jni_bridge.zig`,
and `tky_go_bridge.zig`.

| Source (historical C baseline / current `.zig` target) | Lines or Go statements | Branches |
| --- | ---: | ---: |
| tky_ibsl.h | 16/17 (94.12%) | 17/20 |
| tky_foreign.h | 217/221 (98.19%) | 74/86 |
| tky_swift_bridge.zig (pre-migration C) | 138/138 (100%) | 34/42 |
| tky_jni_bridge.zig (pre-migration C) | 675/715 (94.41%) | 239/314 |
| tky_go_bridge.zig (pre-migration C) | 426/428 (99.53%) | 186/198 |
| TkySwiftBridge.swift | 505/551 (91.65%) | unavailable |
| TkyAppKitHost.swift | 161/164 (98.17%) | unavailable |
| Kotlin bridge package | 356/364 (97.80%) | 115/140 |
| tkygo | 100% | unavailable |

## Remaining paths

- LLVM's per-file summary and combined source view differ across translation
  units. The combined `llvm-cov show` view had no zero-count executable
  source lines in either header, Go C, Swift C or AppKit. JNI showed a
  zero at the closing brace on line 437. Keep the lower raw report values.
  The difference does not establish that all branches were taken.
- `tky_ibsl.h` lines 10–11 and 22–25 include independent size and field
  guards. The signed bound already implies the size_t bound on arm64.
  Truncation, trailing bytes, overflow and malformed fields were tested.
  A 32-bit target would exercise the narrower size_t limit.
- `tky_foreign.h` lines 28–36 and 175–192 use injected allocation and
  mutex/condition failures. Lines 216–246 were exercised with real fibers,
  cancellation, missing output and repeated consumption. The asynchronous
  test ran 128 iterations plus already-cancelled context handling under TSan.
- `tky_jni_bridge.zig` (pre-migration C lines 63–88, 161–190, 225–227, 540–550, 592–603
  and 742–745 were exercised using missing classes or controlled JNI and
  allocator failures. The real JVM covered UTF-8, callback exceptions and
  reference disposal. Actual VM exhaustion was not induced. The range at
  592 cannot overflow the IBSL bound with a valid nonnegative jsize.
- `tky_go_bridge.zig` (pre-migration C lines 38–46, 74–96, 113–114 and 434–504) have
  allocation or copy failures covered by the failure harness. The tests
  do not force real system allocation exhaustion.
- `TkySwiftBridge.swift` lines 55, 319–322, 340–353, 369–382, 398–400,
  425–426, 470–507 and 527–545 include missing callbacks, late or repeated
  completion, null context and cancellation after successful operation.
  These remain gaps. Calling a consumed one-shot pointer again is unsafe.
  The C race instead delivers one late callback after waiter cancellation.
- `TkyKotlinBridge.kt` lines 121, 185–187, 327, 400–401 and
  `TkyAndroidViewHost.kt` line 173 remain uncovered. These include
  out-of-range slab construction, cleanup after construction failure,
  duplicate completion, synchronous coroutine startup failure and a
  constructor path. Tests covered closed slabs, cancellation, executor
  rejection and errors delivered through the continuation.
- The host model has four enabled edges at depth four. Both AppKit and
  headless Android replayed all four, including a click on a detached view.
  Disabled actions were not sent as native operations. Device Android
  rendering is outside this measurement.
