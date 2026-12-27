# Tsukuyomi `foreign swift` & `foreign kotlin` Wrapper Codegen Specification

Status: Bridge runtime & ABI verified live (`2026-12-20`). Compiler integration pending P1 merge (`compiler/*`, `cmd/*`, `scripts/*`).

This document specifies the deterministic codegen templates, symbol naming rules, conditional link flags, `A ! E with R` error/capability marshalling, and UI static-plan slab protocol for integrating `foreign swift` and `foreign kotlin` into the self-hosted Tsukuyomi compiler.

---

## 1. Compiler Integration Surface & Common ABI

### 1.1 Syntax & AST (`compiler/syntax/ast.tky`, `lexer.tky`, `parser.tky`)

Extend `ForeignAbi` alongside `AbiC`, `AbiRust`, and `AbiTs`:

```text
pub(all) type ForeignAbi =
  | AbiC
  | AbiRust
  | AbiTs
  | AbiSwift
  | AbiKotlin
```

Surface declaration forms (matching existing `DeclForeign vis abi modPath sym name tyExpr sp`):

```text
pub foreign swift "./Sources/HostApi.swift" "computeScore"
  fn computeScore : Slab Int -> Int ! [SwiftBridgeError] with { Clock, AuditTrail }

pub foreign kotlin "./src/HostApi.kt" "computeScore"
  fn computeScore : Slab Int -> Int ! [KotlinBridgeError] with { Clock, AuditTrail }
```

Parser message updates: accept `"c"`, `"rust"`, `"ts"`, `"swift"`, or `"kotlin"` in `TKwForeign`.

### 1.2 MIR Representation (`compiler/mir/ir.tky`, `lower.tky`, `dce.tky`)

Add separate dead-code-eliminated declaration lists and call instructions (mirroring `tsForeignDecls` / `MCallForeignTs`):

- `swiftForeignDecls : Array MirSwiftForeignDecl`
- `kotlinForeignDecls : Array MirKotlinForeignDecl`
- `MCallForeignSwift Int Int (Array MirForeignArg) ForeignTy String`
- `MCallForeignKotlin Int Int (Array MirForeignArg) ForeignTy String`

Each foreign declaration carries:
- `id : Int` (0-based dense index)
- `modulePath : String` (relative `.swift` or `.kt`/package path)
- `exportName : String` (Swift function name / Kotlin top-level or object method name)
- `isAsync : Bool` (true when Swift `async throws` / Kotlin `suspend` thunk is generated)
- `params : Array ForeignTy`
- `ret : ForeignTy`
- `allowedCaps : Array MirCapDesc` (reuse `MirTsCapDesc` / `MirTsCapKind` or factor a shared `MirForeignCapDesc`)
- `bridgeErrorTag : Int` (`900005` for Swift, `900006` for Kotlin)

### 1.3 Built-in Error Tag Reservation (`compiler/types/builtins.tky`, `checker.tky`)

| Tag | Name | C Macro | Owner |
| --- | --- | --- | --- |
| `900001` | `RefinementError` | — | Compiler / stdlib |
| `900002` | `IoError` | `TKY_BUILTIN_IO_ERROR_TAG` | `tky_rt.h` |
| `900003` | `TsEvalError` | — | `tky-ibex-bridge` |
| `900004` | `TimeoutError` | `TKY_BUILTIN_TIMEOUT_ERROR_TAG` | `tky_rt.h` |
| `900005` | `SwiftBridgeError` | `TKY_BUILTIN_SWIFT_BRIDGE_ERROR_TAG` | `bridges/swift/include/tky_swift_bridge.h` |
| `900006` | `KotlinBridgeError` | `TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG` | `bridges/kotlin/csrc/tky_jni_bridge.h` |

### 1.4 `ForeignTy` Marshalling Matrix

Reuse `compiler/mir/ir.tky`'s `ForeignTy` codes (`0..5`):

| MIR `ForeignTy` | Code | C11 (`tky_rt.h`) | Swift (`TkySwiftBridge.swift`) | Kotlin (`TkyKotlinBridge.kt`) | JNI Signature |
| --- | --- | --- | --- | --- | --- |
| `FInt` | `0` | `int64_t` | `Int64` | `Long` | `J` |
| `FBool` | `1` | `bool` | `Bool` | `Boolean` | `Z` |
| `FString` | `2` | `const char*` / `TkyVal` (`TKY_OBJ_STRING`) | `String` | `String` | `Ljava/lang/String;` |
| `FUnit` | `3` | `void` / `tky_unit()` | `Void` | `Unit` | `V` |
| `FSlabInt` | `4` | `TkyVal` (`TKY_OBJ_SLAB`, IBSL v1) | `TkySwiftSlab` (zero-copy) | `TkySlabView` (`DirectByteBuffer`, zero-copy) | `J` (opaque `TkySlab*` handle) |
| `FVal` | `5` | `TkyVal` | `TkyOwnedVal` (Perceus-owned) | `Long` (opaque handle / tagged wrapper) | `J` |

`FUnit` parameters are elided from foreign call signatures just like `codegen_c.tky` does for `AbiC`/`AbiRust`/`AbiTs`.

### 1.5 IBSL v1 Zero-Copy Slab Binary Layout

Both bridges validate this exact 64-byte-aligned layout (defined in `crates/tky-runtime/csrc/tky_rt.h`):

| Byte Offset | Size | Field | Value / Constraint |
| --- | --- | --- | --- |
| `0..8` | 8 | `hdr.rc` | `_Atomic uint64_t` Perceus refcount |
| `8..12` | 4 | `hdr.kind` | `TKY_OBJ_SLAB` (`7`) |
| `12..16` | 4 | `hdr.tag` | `0` |
| `16..24` | 8 | `hdr.drop_fn` | `NULL` |
| `24..28` | 4 | `magic` | ASCII `"IBSL"` (`0x49, 0x42, 0x53, 0x4C`) |
| `28..32` | 4 | `version` | `1` (little-endian `uint32_t`) |
| `32..40` | 8 | `len` | element count (little-endian `uint64_t`) |
| `40..48` | 8 | `elem_size` | `8` (little-endian `uint64_t`) |
| `48..64` | 16 | `_pad` | zero padding |
| `64..` | `8 * len` | `data[]` | `int64_t` elements, native little-endian |

Header alignment invariant: `headerAddr % 64 == 0`, `dataAddr == headerAddr + 64`.
Neither bridge ever reads `magic` from offset `0`; `TkyObjHeader` occupies bytes `0..24`.

---

## 2. Swift Wrapper Codegen (`foreign swift`)

### 2.1 Bridge Runtime Files (reused verbatim)

- Header: `bridges/swift/include/tky_swift_bridge.h` (includes `tky_rt.h`; hides `_Atomic` and `pthread_*` behind opaque `TkySwiftCancelToken` and `TkySwiftAwaiter` so Swift 6's Clang importer succeeds cleanly)
- Zig implementation: `bridges/swift/csrc/tky_swift_bridge.zig` (compiled with `zig build-obj`)
- Swift runtime: `bridges/swift/src/TkySwiftBridge.swift`
- AppKit host: `bridges/swift/src/TkyAppKitHost.swift` (zero WebView, headless-safe `@MainActor` `NSView` tree host)

### 2.2 Symbol Naming

For module stem `<Stem>` (`@pkg.sanitizeIdent last`) and foreign declaration id `<id>`:

- Generated file: `<buildDir>/swift/TkySwiftGenerated_<Stem>.swift`
- Exported C-ABI thunk symbol: `tky_swift_thunk_<id>_<sanitizedExportName>`
- Forward declaration emitted into generated C11 file (only when `swiftForeignDecls.len > 0`):

```c
/* Sync variant */
TkyStatus tky_swift_thunk_0_computeScore(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal arg_0,
    TkyOutcome* out
);

/* Async variant */
void tky_swift_thunk_0_computeScore_async(
    TkyVal arg_0,
    TkySwiftContinuation cont
);
```

### 2.3 Generated `.swift` Wrapper Templates

#### 2.3.1 `@_cdecl` Sync Wrapper

Use `@_cdecl` for direct C11 linkage without Objective-C message dispatch overhead. Optionally emit `@objc` only when exposing a class/delegate to Objective-C callers (e.g., AppKit target-action adapters or Cocoa frameworks).

```swift
import Foundation

@_cdecl("tky_swift_thunk_0_computeScore")
public func tkySwiftThunk_0_computeScore(
    _ ctx: UnsafeMutablePointer<TkyFiberCtx>?,
    _ env: UnsafePointer<TkyEnv>?,
    _ arg0: TkyVal,
    _ out: UnsafeMutablePointer<TkyOutcome>?
) -> TkyStatus {
    guard let out = out else {
        return TKY_DONE_ERR
    }
    _ = ctx
    _ = env
    do {
        let slab0 = try TkySwiftSlab(retaining: arg0)
        let result: Int64 = try computeScore(slab0)
        out.pointee.value = tky_swift_val_int(result)
        return TKY_DONE_OK
    } catch let err as TkyTypedError {
        out.pointee.value = err.toTkyErrorVal()
        return TKY_DONE_ERR
    } catch is CancellationError {
        out.pointee.value = tky_swift_val_unit()
        return TKY_DONE_CANCELLED
    } catch {
        let wrapped = TkyTypedError(
            tag: TkyTypedError.swiftBridgeErrorTag,
            message: String(describing: error)
        )
        out.pointee.value = wrapped.toTkyErrorVal()
        return TKY_DONE_ERR
    }
}
```

Ownership contract:
- Incoming `TkyVal` arguments are **borrowed** from the caller. Wrap `FSlabInt` with `TkySwiftSlab(retaining: arg)` (which increments Perceus `rc` and deterministically calls `tky_swift_release` on `deinit`). Wrap `FVal` with `TkyOwnedVal(retaining: arg)`.
- Outgoing `out->value` is **owned** by the caller (callee produces `+1`). For returning a `TkySwiftSlab`, return `slab.retainRaw()`. For `String`, allocate via `tky_swift_str_from_utf8`. For errors, allocate via `err.toTkyErrorVal()`.
- To read a `TkyVal` string without releasing the borrowed argument, copy UTF-8 bytes from `tky_swift_str_cstr(v)` / `tky_swift_str_len(v)`.

#### 2.3.2 `@_cdecl` Async (`async throws`) Wrapper

On the C11 call site inside a Tsukuyomi M:N fiber:

```c
TkySwiftAwaiter* _aw = tky_swift_awaiter_new(ctx);
tky_swift_thunk_0_computeScore_async(v[0], tky_swift_awaiter_continuation(_aw));
st = tky_swift_awaiter_wait(_aw, &tmp_out);
tky_swift_awaiter_free(_aw);
```

When `ctx != NULL && ctx->fiber != NULL`, `tky_swift_awaiter_wait` parks the M:N fiber on `tky_deferred_await` (zero OS thread blocking). When `ctx == NULL || ctx->fiber == NULL`, it falls back to `pthread_cond_wait`. `tky_swift_awaiter_wait` and `tky_swift_awaiter_free` detach `fiber_ctx` before returning/freeing so cancelled Swift tasks never dereference a stale `TkyFiberCtx*`.

On the Swift side, delegate to `tkyBridgeSwiftAsyncToC`:

```swift
@_cdecl("tky_swift_thunk_0_computeScore_async")
public func tkySwiftThunk_0_computeScoreAsync(
    _ arg0: TkyVal,
    _ cont: TkySwiftContinuation
) {
    let ownedSlab0 = TkyOwnedVal(retaining: arg0)
    tkyBridgeSwiftAsyncToC(cont) { isCancelled in
        if isCancelled() {
            throw CancellationError()
        }
        let slab0 = try TkySwiftSlab(retaining: ownedSlab0.retainCopy())
        let result: Int64 = try await computeScoreAsync(slab0, isCancelled: isCancelled)
        return tky_swift_val_int(result)
    }
}
```

(When a capability is required, pass an explicit `CapProxy` struct constructed from `ctx` and `env` — see Section 4.2.)

#### 2.3.3 `@objc` Interop Boundary (Optional, When Required by Apple Frameworks)

Emit `@objc` only when wrapping Objective-C delegates (e.g., `NSControl` target-action or `NSTextFieldDelegate`):

```swift
@MainActor
@objc final class TkyActionTrampoline: NSObject {
    private let handler: () -> Void
    init(handler: @escaping () -> Void) { self.handler = handler }
    @objc func fire(_ sender: Any?) { _ = sender; handler() }
}
```

#### 2.3.4 Calling Back from Swift `async throws` into C/Tsukuyomi

Use `tkyAwaitCAsync`, which stores `TkySwiftCancelToken` inside an `Unmanaged`-retained one-shot box freed in `deinit` and propagates Swift structured-concurrency cancellation via `withTaskCancellationHandler`:

```swift
let rawVal = try await tkyAwaitCAsync { cont in
    tky_some_async_c_op(arg, cont)
}
let owned = TkyOwnedVal(takingOwnershipOf: rawVal)
```

### 2.4 Conditional Build & Link Rules (`foreign swift`)

**Gate**: Emit `#include "tky_swift_bridge.h"`, compile `bridges/swift/csrc/tky_swift_bridge.zig` + Swift sources, and link Swift/AppKit frameworks **ONLY** when `prog.swiftForeignDecls.len > 0` (or when `--target macos-app` enables `TkyAppKitHost`). Non-Swift binaries MUST contain zero `tky_swift_` symbols (matching the existing `tky_ibex_` gate in `scripts/test.sh`).

Exact commands (verified on Apple Swift 6.3.3 + Apple Clang 21.0.0 + Zig 0.17.1, `arm64-apple-macosx28.0`):

1. Compile Zig bridge object:
   ```sh
   zig build-obj -j1 -O ReleaseSafe -fPIC -lc \
     <repoRoot>/bridges/swift/csrc/tky_swift_bridge.zig \
     -femit-bin=<buildDir>/swift/tky_swift_bridge.o
   ```
2. Compile generated C11 program object (`-DTKY_BUILD_LIB` only if Swift owns `@main`; otherwise C owns `main`):
   ```sh
   /usr/bin/clang -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter \
     -Werror=unused-variable -Werror=unused-label -Werror=unused-function \
     -I<rtIncDir> -I<repoRoot>/bridges/swift/include \
     -c <buildDir>/c/<stem>.c -o <buildDir>/c/<stem>.o
   ```
3. Compile Swift bridge + generated wrapper (+ user `.swift` files) as a static library or object using the bridging header:
   ```sh
   /usr/bin/swiftc -swift-version 6 -O -parse-as-library \
     -emit-object -whole-module-optimization \
     -I <rtIncDir> \
     -I <repoRoot>/bridges/swift/include \
     -import-objc-header <repoRoot>/bridges/swift/include/tky_swift_bridge.h \
     <repoRoot>/bridges/swift/src/TkySwiftBridge.swift \
     [<repoRoot>/bridges/swift/src/TkyAppKitHost.swift] \
     <userSwiftFiles...> \
     <buildDir>/swift/TkySwiftGenerated_<Stem>.swift \
     -o <buildDir>/swift/tky_swift_generated.o
   ```
   (Add `-framework AppKit` at link time when `TkyAppKitHost.swift` is included.)
4. Link final binary with `clang` (or `swiftc` with `-L`/`-Xlinker`):
   ```sh
   /usr/bin/swiftc -swift-version 6 -O \
     <buildDir>/c/<stem>.o \
     <buildDir>/swift/tky_swift_bridge.o \
     <buildDir>/swift/tky_swift_generated.o \
     <rtLibPath> \
     -lpthread \
     [-framework AppKit] \
     -o <binPath>
   ```
   When linking with `/usr/bin/clang` instead of `swiftc`, pass `-L"$(dirname "$(xcrun --find swiftc)")/../lib/swift/macosx" -Wl,-rpath,/usr/lib/swift -framework Foundation` (plus `-framework AppKit` if UI host is enabled).

Note: When Swift owns `@main` (e.g., native AppKit GUI executable), compile C with `-DTKY_BUILD_LIB` and launch `tky_runtime_run(entry)` on a background pthread/DispatchQueue so `@MainActor` remains unblocked for AppKit event delivery.

---

## 3. Kotlin Wrapper Codegen (`foreign kotlin`)

### 3.1 Bridge Runtime Files (reused verbatim)

- Header: `bridges/kotlin/csrc/tky_jni_bridge.h`
- Zig JNI implementation: `bridges/kotlin/csrc/tky_jni_bridge.zig` (uses `?*anyopaque` for `AttachCurrentThread` matching OpenJDK 21 and Android NDK ABI; compiled with `zig build-obj`)
- Kotlin core runtime: `bridges/kotlin/src/TkyKotlinBridge.kt` (`package dev.tsukuyomi.bridge`, pure `kotlin-stdlib` + `java.lang.ref.Cleaner`, zero external Maven dependencies)
- Android View host: `bridges/kotlin/src/TkyAndroidViewHost.kt` (`package dev.tsukuyomi.bridge`, pure-JVM testable headless via `HeadlessAndroidViewFactory` and Android `View`/`ViewGroup` compatible via `TkyPlatformViewFactory`)

### 3.2 JNI Symbol Naming & Mangling Rules

Follow standard JNI name mangling (`_1` = `_`, `_2` = `;`, `_3` = `[`, `_0XXXX` = UTF-16 code unit):

- Canonical bridge native class: `dev.tsukuyomi.bridge.TkyNative`
  - Prefix: `Java_dev_tsukuyomi_bridge_TkyNative_`
  - Verified exported methods (22 total):
    - Slab: `nativeSlabAlloc`, `nativeSlabFromLongArray`, `nativeSlabRetain`, `nativeSlabRelease`, `nativeSlabRc`, `nativeSlabLength`, `nativeSlabDataAddress`, `nativeSlabDirectBuffer`, `nativeSlabHeaderDirectBuffer`, `nativeSlabGetElement`, `nativeSlabSetElement`
    - Runtime: `nativeLiveAllocations`
    - Cancel token: `nativeCancelTokenNew`, `nativeCancelTokenCancel`, `nativeCancelTokenIsCancelled`, `nativeCancelTokenFree`
    - Continuation: `nativeCompleteContinuationOkInt`, `nativeCompleteContinuationOkString`, `nativeCompleteContinuationOkSlab`, `nativeCompleteContinuationErr`, `nativeCompleteContinuationCancel`, `nativeIsContinuationCancelled`
- Generated per-module Kotlin class: `dev.tsukuyomi.generated.<Stem>Bridge`
  - Generated native loader/entrypoint prefix: `Java_dev_tsukuyomi_generated_<MangledStem>Bridge_`
  - For Tsukuyomi -> Kotlin invocations, cache `jclass` (via `NewGlobalRef`) and `jmethodID` once during bridge init (or lazily under mutex) for static entrypoints on `dev.tsukuyomi.generated.<Stem>Bridge`:
    - Sync method: `tkyThunk_<id>_<sanitizedExportName>`
    - Async method: `tkyThunk_<id>_<sanitizedExportName>_async`

### 3.3 Critical Runtime Rule: OS-Pthread Trampoline for M:N Fiber Stacks

**Observed live on Zulu OpenJDK 21.0.13.1**: HotSpot (and ART) reject `AttachCurrentThread` when called from an `mmap`-allocated Tsukuyomi M:N fiber stack (`tky_runtime_run`).

Therefore, every generated C11 call site for `foreign kotlin` running on a Tsukuyomi fiber **MUST**:
1. Allocate a `TkyJniAwaiter* aw = tky_jni_awaiter_new(ctx)`.
2. Create a `TkyJniContHandle* h = tky_jni_cont_handle_new(tky_jni_awaiter_continuation(aw))` (retains `cancel_token` + enforces atomic one-shot completion).
3. Spawn/submit the JNI invocation (`tky_jni_attach_current_thread` -> `CallStaticVoidMethod` -> `tky_jni_detach_current_thread`) onto a normal **OS pthread** (or dedicated JVM-dispatch thread pool).
4. Park the Tsukuyomi M:N fiber with `st = tky_jni_awaiter_wait(aw, &tmp_out)` (uses `tky_deferred_await` internally; zero OS thread blocking inside the fiber scheduler).
5. Call `tky_jni_awaiter_free(aw)` after wait returns.

Generated C11 helper pattern:

```c
typedef struct {
    TkyJniContHandle* cont_handle;
    jlong slab_handle; /* retained +1 for callee, or owned via TkySlabView */
} TkyKtCall_0_Args;

static void* tky_kt_trampoline_0(void* arg) {
    TkyKtCall_0_Args* a = (TkyKtCall_0_Args*)arg;
    JNIEnv* env = NULL;
    bool did_attach = false;
    if (!tky_jni_attach_current_thread(&env, &did_attach)) {
        TkyVal err = tky_box_new(TKY_OBJ_ERROR, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, 0, NULL);
        a->cont_handle->cont.on_err(a->cont_handle->cont.user_data, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, err);
        tky_jni_cont_handle_free(a->cont_handle);
        tky_release(err);
        free(a);
        return NULL;
    }
    (*env)->CallStaticVoidMethod(env, g_bridge_cls, g_mid_thunk_0, a->slab_handle, (jlong)(uintptr_t)a->cont_handle);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        /* complete continuation with KOTLIN_BRIDGE_ERROR if not yet completed */
    }
    if (did_attach) {
        tky_jni_detach_current_thread();
    }
    free(a);
    return NULL;
}
```

(The callee frees `cont_handle` when completing via `nativeCompleteContinuation*`, or on exception fallback if still uncompleted.)

### 3.4 Generated `.kt` Wrapper Template

```kotlin
package dev.tsukuyomi.generated

import dev.tsukuyomi.bridge.TkyCancelToken
import dev.tsukuyomi.bridge.TkyErrorTags
import dev.tsukuyomi.bridge.TkyJniCallback
import dev.tsukuyomi.bridge.TkyNative
import dev.tsukuyomi.bridge.TkyReturnValue
import dev.tsukuyomi.bridge.TkySlabView
import dev.tsukuyomi.bridge.TkyTypedException
import dev.tsukuyomi.bridge.awaitCAsync
import dev.tsukuyomi.bridge.dispatchSuspendToC
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

object SampleBridge {
    private val executor: ExecutorService = Executors.newCachedThreadPool { r ->
        Thread(r, "tky-kotlin-bridge").apply { isDaemon = true }
    }

    @JvmStatic
    fun tkyThunk_0_computeScore_async(slabHandle: Long, contHandle: Long) {
        dispatchSuspendToC(contHandle, executor) { isCancelled ->
            TkySlabView.fromOwnedHandle(slabHandle).use { slab ->
                if (isCancelled()) {
                    throw dev.tsukuyomi.bridge.TkyCancelledException()
                }
                val result: Long = computeScore(slab)
                TkyReturnValue.IntVal(result)
            }
        }
    }

    @JvmStatic
    suspend fun callHostAsync(
        slab: TkySlabView,
        cancelToken: TkyCancelToken? = null,
        invoke: (TkyJniCallback, Long) -> Unit
    ): TkyReturnValue {
        require(!slab.isClosed) { "slab must remain open during async call" }
        return awaitCAsync(cancelToken, invoke)
    }

    @JvmStatic
    fun shutdown() {
        executor.shutdown()
    }
}
```

Ownership contract:
- `TkySlabView` wraps the raw `TkySlab*` pointer with `java.nio.ByteBuffer` via JNI `NewDirectByteBuffer(env, slab->data, len * 8)` (zero byte copy, `ByteOrder.nativeOrder()` = little-endian) and `LongBuffer` over `byteBuffer.duplicate().order(ByteOrder.nativeOrder()).asLongBuffer()`.
- `headerBuffer` maps `[slab, 64 + len * 8)` with zero copy for inspecting the `IBSL` magic (`24..28`), `version` (`28..32`), `len` (`32..40`), and `elem_size` (`40..48`).
- Deterministic release: prefer `use { }` (`AutoCloseable.close()`). For unclosed views, `java.lang.ref.Cleaner` runs a static non-capturing `SlabReleaseAction(handle, AtomicBoolean)` calling `TkyNative.nativeSlabRelease(handle)` idempotently.
- Returning a slab to C via `nativeCompleteContinuationOkSlab(contHandle, slab.rawHandle)` retains `+1` on the C side inside JNI, so Kotlin's `dispatchSuspendToC` safely closes `SlabVal.slab` immediately afterwards.

### 3.5 Conditional Build & Link Rules (`foreign kotlin`)

**Gate**: Emit JNI glue, compile `bridges/kotlin/csrc/tky_jni_bridge.zig` + Kotlin sources, and link `-shared` / `-dynamiclib` **ONLY** when `prog.kotlinForeignDecls.len > 0` (or when `--target android` enables `TkyAndroidViewHost`). Non-Kotlin binaries MUST contain zero `tky_jni_` and zero `Java_dev_tsukuyomi_` symbols.

Exact desktop JVM commands (verified with Determinate Nix `nixpkgs#jdk` Zulu `21.0.13.1` + `nixpkgs#kotlin` `2.5.0`):

1. Resolve `JDK_HOME` and `KOTLIN_LIB` inside `nix shell nixpkgs#jdk nixpkgs#kotlin --command sh -c '...'` (`JAVA_HOME` is empty inside `nix shell`):
   ```sh
   JDK_HOME="$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")"
   KOTLIN_LIB="$(dirname "$(dirname "$(readlink -f "$(command -v kotlinc)")")")/lib"
   JNI_OS_DIR="darwin" # "linux" on Linux
   SHARED_EXT="dylib"  # "so" on Linux
   ```
2. Compile Zig JNI bridge object (`zig build-obj -j1 -O ReleaseSafe -fPIC -lc <repoRoot>/bridges/kotlin/csrc/tky_jni_bridge.zig -femit-bin=<buildDir>/kotlin/tky_jni_bridge.o`), then compile generated C11 module (`-DTKY_BUILD_LIB -fPIC`) and link shared library:
   ```sh
   /usr/bin/clang -std=c11 -O2 -Wall -Wextra -Werror -fPIC -dynamiclib \
     -I<rtIncDir> \
     -I<repoRoot>/bridges/kotlin/csrc \
     -I"$JDK_HOME/include" \
     -I"$JDK_HOME/include/$JNI_OS_DIR" \
     -DTKY_BUILD_LIB \
     <buildDir>/kotlin/tky_jni_bridge.o \
     <buildDir>/c/<stem>.c \
     <buildDir>/kotlin/tky_kotlin_glue.c \
     <rtLibPath> \
     -lpthread \
     -o "<buildDir>/kotlin/libtky_<stem>.$SHARED_EXT"
   ```
   (On Linux, replace `-dynamiclib` with `-shared`.)
3. Compile Kotlin bridge + generated wrapper (+ user `.kt` files):
   ```sh
   kotlinc \
     <repoRoot>/bridges/kotlin/src/TkyKotlinBridge.kt \
     [<repoRoot>/bridges/kotlin/src/TkyAndroidViewHost.kt] \
     <userKtFiles...> \
     <buildDir>/kotlin/<Stem>Bridge.kt \
     -d <buildDir>/kotlin/<stem>_bridge.jar
   ```
4. Execute on JVM:
   ```sh
   java \
     -Djava.library.path="<buildDir>/kotlin" \
     -cp "<buildDir>/kotlin/<stem>_bridge.jar:$KOTLIN_LIB/kotlin-stdlib.jar" \
     <MainClass>
   ```
5. Android NDK cross-compile deltas:
   - Use NDK `clang` (`aarch64-linux-android28-clang` / `x86_64-linux-android28-clang`) with `-shared -fPIC -llog`.
   - `tky_jni_bridge.zig` passes `&env_raw` (`*?*anyopaque`) to `AttachCurrentThread(vm, &env_raw, null)` for both OpenJDK 21 and Android NDK compatibility.
   - Package `libtky_<stem>.so` under `jniLibs/<abi>/` and load via `TkyNative.loadLibrary("tky_<stem>")`.
   - Implement `TkyPlatformView` / `TkyPlatformViewFactory` over `android.view.View` / `android.view.ViewGroup` / `android.widget.*` (no WebView).

---

## 4. `A ! E with R` Error & Capability Mapping

### 4.1 Typed Errors (`! E`) & Cancellation

| Tsukuyomi Outcome | C11 (`TkyStatus`) | Swift (`TkySwiftBridge.swift`) | Kotlin (`TkyKotlinBridge.kt`) |
| --- | --- | --- | --- |
| Success `A` | `TKY_DONE_OK` (`0`), `out->value` | returns `TkyVal` / `on_ok` | `TkyReturnValue.*` / `onOk*` |
| Built-in or User Error `E` | `TKY_DONE_ERR` (`1`), `TKY_OBJ_ERROR` box with `tag` | `TkyTypedError(tag:message:)` (`on_err`) | `TkyTypedException(errorTag, errorMessage)` (`onError`) |
| Unmapped Foreign Exception | `TKY_DONE_ERR` (`1`), tag `900005` / `900006` | `TkyTypedError(tag: 900005, message: ...)` | `TkyTypedException(900006, ...)` |
| Fiber / Task Cancellation | `TKY_DONE_CANCELLED` (`2`) | `CancellationError` (`on_cancel`) | `TkyCancelledException` (`onCancel`) |

Error box layout in `tky_rt.h`: `TkyBox` with `kind = TKY_OBJ_ERROR (8)`, `tag = errorTag`, `len = 1`, `fields[0] = TkyString (message)`.

User-defined errors (`tag` assigned deterministically by `checker.tky`, non-colliding with `900001..900006`):
- Compiler emits a tag-name table (`ERROR_META`) in the generated Swift/Kotlin file mirroring `compiler/codegen_wasm/js_wrapper.tky`.
- Structured `catch` in Tsukuyomi matches `tky_box_tag(err_val)` directly without string parsing.
- Structured catch in Kotlin uses `catchTkyError(errorTag, block, recover)`.
- Structured catch in Swift matches `catch let err as TkyTypedError where err.tag == ...`.
- Cancellation is strictly separate from typed error channels (`TKY_DONE_CANCELLED` never becomes `TkyTypedError`/`TkyTypedException`).

### 4.2 Capabilities (`with { R }`) & CapSec Isolation

Mirror `crates/tky-ibex-bridge` CapSec guarantees:
- **Zero ambient authority**: generated wrappers expose ONLY the capabilities declared in the `.tky` `with { ... }` clause.
- **Explicit capability proxy**: for each user capability `Cap` at `env` slot `cap_slot`, emit a typed proxy struct/interface forwarding each operation `op_idx` through `tky_env_get_cap_op(env, cap_slot, op_idx)` -> `tky_closure_call(ctx, env, closure, argc, argv, &out)` and releasing both `closure` and `out.value`.
- **Re-entrant `TkyFiberCtx` safety**:
  - Swift: keep `ctx` and `env` inside a `@unchecked Sendable` handle tied to the active awaiter/call; detach before return so late async tasks cannot read freed stack/fiber state.
  - Kotlin: invoke capability callbacks on the C side via a registered trampoline table keyed by call-id (same atomic lifecycle as `TkyJniContHandle`), never passing raw `TkyFiberCtx*` into long-lived Kotlin objects.
- **Built-in capabilities**:
  - `Clock`: forward `nowMs()` to `tky_clock_now_ms()`.
  - `Io`: forward `println(msg)` to `tky_io_println(str_val)` (releasing `str_val`).
  - All other capabilities (`Fs`, `Env`, `Proc`, custom): deny unless explicitly listed in `with { ... }`.
- **Perceus RC leak invariant**: every generated entrypoint and E2E test verifies `tky_live_allocations() == 0` at exit.

---

## 5. UI Static Plan Slab Protocol & CLI `--target` Notes

Both `TkyAppKitHost.applyLayoutFrames(from: TkySwiftSlab)` (Swift) and `TkyAndroidViewHost.applyLayoutFrames(slab: TkySlabView)` (Kotlin) consume the exact same zero-copy `IBSL v1` 5-word record format (stride = `5` `Int64`/`Long` elements = `40` bytes per node):

| Slot Offset | Field | Meaning |
| --- | --- | --- |
| `base + 0` | `nodeId` | Stable UI node identifier (`UInt64` / `Long`) |
| `base + 1` | `x` | Left coordinate relative to parent (`isFlipped == true` on AppKit, top-left origin matching Android) |
| `base + 2` | `y` | Top coordinate relative to parent |
| `base + 3` | `width` | Frame width |
| `base + 4` | `height` | Frame height |

Event callbacks flow back to Tsukuyomi through `TkyHostEvent`:
- `Click(nodeId)`
- `TextChanged(nodeId, text)`
- `KeyDown(nodeId, key, keyCode)`

Zero WebView / WebKit dependencies are permitted in either native host.

Planned CLI `--target` wiring (post-P1 merge):
- `--target native` (default): C11; links `bridges/swift/` iff `swiftForeignDecls.len > 0`, links `bridges/kotlin/` iff `kotlinForeignDecls.len > 0`.
- `--target macos-app`: emits `TkyAppKitHost` wiring + `.app` bundle layout with Swift 6 `@MainActor` entry launching `tky_runtime_run` off-main.
- `--target android`: emits `libtky_<stem>.so` JNI artifact + `dev.tsukuyomi.bridge` JAR/Kotlin sources with `TkyAndroidViewHost` hooks.

---

## 6. Observed Toolchain Versions (for `docs/REFERENCES.md`)

Recorded `2026-12-20` during live bridge verification on macOS `arm64`:

| Tool | Exact Version / Revision | Source |
| --- | --- | --- |
| `swiftc` | `Apple Swift version 6.3.3 (swiftlang-6.3.3.1.3 clang-2100.1.1.101)`, `swift-driver version: 1.148.6`, target `arm64-apple-macosx28.0` | `/usr/bin/swiftc` |
| `clang` | `Apple clang version 21.0.0 (clang-2100.1.1.101)` | `/usr/bin/clang` |
| `jdk` (`java`/`javac`) | `openjdk version "21.0.13.1" 2026-11-17 LTS`, `OpenJDK Runtime Environment Zulu21.54+201-CA (build 21.0.13.1+2-LTS)` | `nixpkgs#jdk` |
| `kotlin` (`kotlinc`) | `kotlinc-jvm 2.5.0 (JRE 21.0.13.1+2-LTS)` | `nixpkgs#kotlin` |

Live E2E runners:
- Swift: `tky test --e2e tests/foreign_swift_kotlin_rt_check` (`swift_e2e_test.tky`) -> asserts `SWIFT_E2E_LIVE_ALLOCATIONS=0`.
- Kotlin: `tky test --e2e tests/foreign_swift_kotlin_rt_check` (`kotlin_e2e_test.tky`) -> asserts `KOTLIN_E2E_LIVE_ALLOCATIONS=0`.

## 7. Bridge regression tests

`nix run .#test-tky` compares the compiler output with the three wrapper snapshots.
It also runs the foreign language demos and the Swift and Kotlin runtime checks.
The Kotlin checks require `kotlinc` and a JDK with JNI headers in `JAVA_HOME`.
For Go, set `TKY_GO_BIN` or put Go on `PATH`.

The UI host checks use the actions and expected states from
`HostLifecycle.scenario_cover_stale_click`. Generate the Swift and Kotlin
scenarios from the repository root with FSL 5.3.0 and fsl-testgen.

```sh
fslc testgen --depth 4 --target swift bridges/host_lifecycle.fsl -o _build/HostLifecycle.swift
fslc testgen --depth 4 --target kotlin bridges/host_lifecycle.fsl -o _build/HostLifecycle.kt
```

Keep the four steps in each `testDetachedClick` in sync with the generated scenario.
The existing E2E tests supply the host operations and check the native callbacks.

Swift slabs, Go result buffers and Rust SQLite handles share a release plan.
Regenerate it with [Xiryu](https://github.com/CAPHTECH/xiryu/tree/fb7f71fa14982c8dc59fbdb1cb0fba729987a659).
Review the cases before replacing `bridges/ownership/plan.json`.

```sh
xiryu test plan generate --domain workflow --req bridges/ownership/requirements.txt \
  bridges/ownership/resource.dsl bridges/ownership/observations.toml > _build/plan.json
diff -u bridges/ownership/plan.json _build/plan.json
```
