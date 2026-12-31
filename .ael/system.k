import ael
import ael.ref
import ael.impl

# ---- Runtime Invariants ----

ael.Invariant("exclusive_stack_ownership") {
    title = "Exclusive fiber frame ownership"
    statement = "At most one OS worker thread executes a fiber's CoroFrame stack at any instant; a yielding fiber is never enqueued or timer-parked until after its resume_fn returns to the worker scheduler loop."
    category = "safety"
    scope = [ref.component("tky_runtime")]
}

ael.Invariant("scope_lifo_finalizers") {
    title = "Deterministic uninterruptible LIFO Scope finalizers"
    statement = "Every acquired @scope.acquireRelease resource runs its release finalizer exactly once in LIFO order across Ok, Err, and Cancelled exits, masked against interruption via cancel_mask_depth."
    category = "safety"
    scope = [ref.component("tky_runtime")]
}

ael.Invariant("structured_join_completion") {
    title = "Structured concurrency join completion"
    statement = "Parent @fiber.zip and @fiber.all never return while any child fiber is still active, and sibling errors propagate cancellation and take priority over TKY_DONE_CANCELLED."
    category = "consistency"
    scope = [ref.component("tky_runtime")]
}

ael.Invariant("no_lost_wakeup") {
    title = "No lost wakeup and clean M:N termination"
    statement = "The M:N scheduler never parks all worker threads while an unfinished fiber remains outside the timer heap; under fairness all fibers complete and workers shut down cleanly."
    category = "liveness"
    scope = [ref.component("tky_runtime")]
}

ael.Invariant("perceus_rc_safety_and_zero_leak") {
    title = "Perceus RC no-UAF, unique non-aliasing, and zero-leak"
    statement = "Atomic reference counts match live roots plus parent-child edges, tky_is_unique holds only when rc == 1 without aliasing, and live_allocations returns to zero when all roots release."
    category = "safety"
    scope = [ref.component("tky_runtime")]
}

# ---- Subsystem Invariants ----

ael.Invariant("mir_pgo_fail_closed") {
    title = "Proof-guided MIR optimization fails closed"
    statement = "Bounds-check elision, zero-divisor elision, and SIMD lowering occur only for statically proved facts; unproven, aliased, or budget-exceeded sites keep full runtime checks."
    category = "safety"
    scope = [ref.component("tky_compiler_core")]
}

ael.Invariant("wasmtime_sandbox_and_zero_leak") {
    title = "Wasmtime sandbox capability isolation and zero RC leak"
    statement = "The Wasmtime host enforces fuel limits and import allow-lists for check plugins and verifies live_allocations returns to zero after each plugin invocation that exports the counter."
    category = "security"
    scope = [ref.component("tky_wasmtime_host")]
}

ael.Invariant("compiler_build_cache_soundness") {
    title = "Incremental build cache content and option soundness"
    statement = "Cached artifacts are reused only when source hashes, tky.pkg link options, and output files all match; --no-cache bypasses cached outputs unconditionally."
    category = "safety"
    scope = [ref.component("tky_compiler_core")]
}

ael.Invariant("perceus_mir_cow_balance") {
    title = "MIR Perceus release balance and COW isolation"
    statement = "Last-use MRelease insertion balances retains and releases, reuses buffers in place only when rc == 1, and clones when rc > 1."
    category = "safety"
    scope = [ref.component("tky_compiler_core")]
}

ael.Invariant("wasm_two_target_exclusivity") {
    title = "Explicit two-target WebAssembly matrix"
    statement = "Select wasm-jspi for JSPI or wasm-cm for components. Only JSPI accepts --emit-js and only components accept --emit-wit. Check plugins use internal Core Wasm."
    category = "consistency"
    scope = [ref.component("tky_compiler_core")]
}

ael.Invariant("std_core_collections_schema_cli_contracts") {
    title = "Core collections, schema nullability, cache/pool/pubsub, and CLI contracts"
    statement = "Immutable collections preserve snapshot isolation, schema codecs distinguish Option/Nullable/Nullish states, pool permits conserve capacity, and CLI precedence follows argv > env > config > default."
    category = "consistency"
    scope = [ref.component("tky_compiler_core")]
}

ael.Invariant("foreign_go_cgo_ownership") {
    title = "Unified foreign Go c-archive ownership and GoError mapping"
    statement = "Go interop compiles into one unified c-archive without escaping Go GC pointers into C heap memory, releases every TkyGoResult exactly once, and maps Go failures to GoError."
    category = "safety"
    scope = [ref.component("tky_foreign_go")]
}

ael.Invariant("std_domain_safety_contracts") {
    title = "Domain stdlib safety for Sandbox, Resilience, SQL, Stream, and UI"
    statement = "Sandbox VMs isolate snapshots and release via Scope, Resilience bounds permits, SQL transactions roll back on Err/Cancel, Streams obey pull backpressure, and UI views compile to static Signal plans."
    category = "safety"
    scope = [ref.component("std_domain_runtime")]
}

ael.Invariant("quote_sql_db_integrity") {
    title = "Pure @quote skeletons, RLS SQL plans, and chained migration checksums"
    statement = "@quote separates static skeletons from capture slots and rejects impure nodes, @sql parameterizes captures and composes RLS, and db_cli detects tampered migration checksums."
    category = "safety"
    scope = [ref.component("std_quote_sql_db")]
}

ael.Invariant("cloudflare_per_request_env_isolation") {
    title = "Per-request Cloudflare env isolation and Build Output / dev server safety"
    statement = "Shared static routers receive env and bindings per request with strict missing-secret failure, deterministic scope disposal, and zero-vp/zero-wrangler Build Output v1 miniflare/workerd dev server execution."
    category = "security"
    scope = [ref.component("std_cloudflare_workerd")]
}

ael.Invariant("host_boundary_hot_reload_safety") {
    title = "Host-boundary hot-reload state validation and LIFO scope fold"
    statement = "Hot reload keeps runtime and validated pure state in the host boundary, folds @scope cleanups LIFO before guest swap, falls back cleanly on schema/layout mismatch (TKY-HR-001..004), and maintains zero Perceus RC leak."
    category = "safety"
    scope = [ref.component("std_hot_reload")]
}

ael.Invariant("lsp_vscode_scope_and_framing") {
    title = "JSON-RPC framing, LSP lifecycle, and VS Code Scope disposal"
    statement = "JSON-RPC validates Content-Length framing, LSP enforces initialize/shutdown state transitions, and VS Code disposables release in deterministic LIFO order via Effect Scope."
    category = "safety"
    scope = [ref.component("std_lsp_vscode")]
}

ael.Invariant("std_p1a_p1b_parsing_and_crypto_safety") {
    title = "P1-A/P1-B parser, linear regex, binary bounds, compress, and crypto safety"
    statement = "Encoding/CSV/TOML/URL round-trip deterministically, regex executes in linear NFA time, binary decoders check bounds, compression verifies frame integrity, and crypto enforces Ed25519/MAC checks."
    category = "security"
    scope = [ref.component("std_p1_foundations")]
}

ael.Invariant("std_p1c_p1d_formats_and_sandbox_safety") {
    title = "P1-C/P1-D format parsing, glob sandboxing, IP/SemVer/UUID/Unicode safety"
    statement = "YAML/XML/Markdown/MIME bound recursion and structure, glob enforces sandbox path checks, and IP/CIDR, SemVer, UUID v1-v8, Unicode grapheme, and varint codecs preserve exact invariants."
    category = "security"
    scope = [ref.component("std_p1_foundations")]
}

ael.Invariant("std_p2a_p2b_service_and_algorithm_contracts") {
    title = "P2-A/P2-B HTTP, metrics, OTEL, RPC, numeric, graph, parser, and i18n contracts"
    statement = "HTTP middleware, metrics registries, OTEL spans, RPC streams, decimal/rational math, topological graphs, chunk parsers, and BCP47 plural rules maintain declared formal contracts."
    category = "consistency"
    scope = [ref.component("std_p2_services")]
}

ael.Invariant("std_p2c_cred_and_core_security") {
    title = "P2-C JWT verification, cron monotonicity, semaphore bounds, and weighted cache"
    statement = "JWT rejects alg=none, tampered signatures, expired clocks, and bad issuer/audience claims; cron stays strictly monotonic; semaphores bound permits; weighted caches enforce count, weight, LRU, and TTL."
    category = "security"
    scope = [ref.component("std_p2_services")]
}

ael.Invariant("std_http_tls_security_and_h2_dos_guards") {
    title = "HTTP/TLS SSRF, header injection, redirect stripping, and HTTP/2 DoS guards"
    statement = "HTTP/TLS clients allow only http/https schemes, reject CR/LF/NUL headers, strip Authorization and Cookie on cross-origin redirects, enforce timeouts and streaming body limits, and HTTP/2 servers bound streams, Rapid Reset bursts, CONTINUATION frames, and HPACK dynamic tables."
    category = "security"
    scope = [ref.component("std_p2_services")]
}

ael.Invariant("std_p3_archive_proto_mcp_safety") {
    title = "P3-A/P3-B archive traversal guard, Protobuf, and MCP lifecycle"
    statement = "TAR/ZIP reject path traversal and verify checksums, Deque/Heap preserve ordering, Protobuf round-trips wire fields losslessly, and MCP gates session capabilities via Scope."
    category = "security"
    scope = [ref.component("std_p3_protocols_and_archives")]
}

ael.Invariant("std_cli_foundation_contracts") {
    title = "CLI foundation SIMD byte scan, gitignore walk, UTF-8/NDJSON, and color policy contracts"
    statement = "std/bytes SIMD lanes and 8192-byte NUL prefix cap stay bounded, std/fs_walk prunes excluded parents and guards symlinks and duplicate (dev, ino) inodes, std/json decodes valid UTF-8 and surrogate pairs while framing NDJSON cleanly, and std/term resolves color gating deterministically."
    category = "safety"
    scope = [ref.component("std_cli_foundation")]
}

ael.Invariant("std_concurrent_thread_safety") {
    title = "std/concurrent atomic memory ordering, cache-line stripe padding, and deadlock-free locking"
    statement = "AtomicIntArray backs native storage with 64-byte-aligned C11 _Atomic uint64_t slots using conservative ordering promotion, wrapping arithmetic, and custom Perceus cleanup; ConcurrentMap guards power-of-2 stripes with per-stripe semaphores, isolates counters at 128-byte stride, and acquires stripes in ascending order."
    category = "safety"
    scope = [ref.component("std_concurrent")]
}

# ---- Interfaces ----

ael.Interface("tky_rt_abi") {
    title = "Tsukuyomi C11 Runtime ABI"
    statement = "C11 static library ABI exposing Perceus RC, pure stackless CoroFrame M:N fibers, structured concurrency, and Scope finalizers to compiled Tsukuyomi programs."
    mechanism = "api"
    preserves = [
        ref.invariant("exclusive_stack_ownership"),
        ref.invariant("scope_lifo_finalizers"),
        ref.invariant("structured_join_completion"),
        ref.invariant("perceus_rc_safety_and_zero_leak"),
    ]
}

ael.Interface("tky_optional_bridge_abi") {
    title = "Optional Native Bridge C/JNI ABI"
    statement = "Selectively-linked C-ABI and JNI bridges for Swift 6.3, Kotlin/JVM, SQLite, unkernel-rs Sandbox VMs, Taffy UI layout, stateless offscreen raster/PNG, and optional JS/TS engine."
    mechanism = "api"
    preserves = [ref.invariant("perceus_rc_safety_and_zero_leak")]
}

ael.Interface("tky_wasmtime_abi") {
    title = "Wasmtime Check Plugin ABI"
    statement = "Check plugin evaluation and module cache C ABI. The compiler bootstraps through the WASI Command with upstream Wasmtime."
    mechanism = "api"
    preserves = [ref.invariant("wasmtime_sandbox_and_zero_leak")]
}

ael.Interface("tky_compiler_cli_surface") {
    title = "Tsukuyomi Compiler and Tooling Surface"
    statement = "Self-hosted compiler pipeline, unified CLI/tkyx script runners, LSP server, IDE/explain tools, and fsl-testgen target plugin."
    mechanism = "api"
    preserves = [
        ref.invariant("compiler_build_cache_soundness"),
        ref.invariant("perceus_mir_cow_balance"),
        ref.invariant("wasm_two_target_exclusivity"),
        ref.invariant("std_core_collections_schema_cli_contracts"),
    ]
}

ael.Interface("tky_go_c_archive_abi") {
    title = "Foreign Go Unified c-archive ABI"
    statement = "C-ABI bridge and tkygo helper package supporting bidirectional Go calls through a single unified c-archive."
    mechanism = "api"
    preserves = [ref.invariant("foreign_go_cgo_ownership")]
}

# ---- Components ----

ael.Component("tky_runtime") {
    title = "Tsukuyomi C11 M:N Fiber & Perceus Runtime"
    statement = "Implements pure stackless CoroFrame M:N cooperative fiber scheduling, structured @fiber.zip/@fiber.all concurrency, uninterruptible LIFO @scope.acquireRelease finalizers, and thread-safe Perceus reference counting."
    implements = [ref.interface("tky_rt_abi")]
    preserves = [
        ref.invariant("exclusive_stack_ownership"),
        ref.invariant("scope_lifo_finalizers"),
        ref.invariant("structured_join_completion"),
        ref.invariant("no_lost_wakeup"),
        ref.invariant("perceus_rc_safety_and_zero_leak"),
    ]
}

ael.Component("tky_optional_bridges") {
    title = "Selectively-Linked Optional Native Bridges"
    statement = "Provides Swift, Kotlin/JNI, SQLite, unkernel-rs, Taffy UI layout/PNG, and optional optional JS/TS engine static libraries linked only when imported by user programs."
    implements = [ref.interface("tky_optional_bridge_abi")]
    preserves = [ref.invariant("perceus_rc_safety_and_zero_leak")]
}

ael.Component("tky_wasmtime_host") {
    title = "Wasmtime Check Plugin Sandbox"
    statement = "Provides internal Wasmtime 51 Component Model embedding with bindgen! zero-runtime-import sandboxing, raw binary transfer, and reusable plugin sessions matching toolchain/wit/check-plugin.wit and std/check_plugin. CLI component execution uses upstream wasmtime and JSPI execution uses Node.js."
    implements = [ref.interface("tky_wasmtime_abi")]
    preserves = [ref.invariant("wasmtime_sandbox_and_zero_leak")]
}

ael.Component("tky_compiler_core") {
    title = "Self-Hosted Tsukuyomi Compiler & Tooling"
    statement = "Implements package discovery, offside parsing, type/effect/comptime checking, MIR lowering, formal proving, C11/Wasm codegen, incremental cache, LSP, IDE/explain, tkyx, and fsl-testgen target."
    implements = [ref.interface("tky_compiler_cli_surface")]
    preserves = [
        ref.invariant("mir_pgo_fail_closed"),
        ref.invariant("compiler_build_cache_soundness"),
        ref.invariant("perceus_mir_cow_balance"),
        ref.invariant("wasm_two_target_exclusivity"),
        ref.invariant("std_core_collections_schema_cli_contracts"),
    ]
}

ael.Component("tky_foreign_go") {
    title = "Foreign Go Bridge & Unified c-archive Planner"
    statement = "Plans unified Go c-archive builds, isolates Go GC pointers from C memory, emits Go client wrappers (--emit-go), and verifies exact-once handle cleanup."
    implements = [ref.interface("tky_go_c_archive_abi")]
    preserves = [ref.invariant("foreign_go_cgo_ownership")]
}

ael.Component("std_domain_runtime") {
    title = "Domain Standard Library (Sandbox, Resilience, SQL, Stream, UI)"
    statement = "Provides Effect-native Sandbox VM orchestration, resilience primitives, SQL transaction abstractions, pull-based streams, static UI Signal template plans, and the Linux guest syscall driver."
    preserves = [ref.invariant("std_domain_safety_contracts")]
}

ael.Component("std_quote_sql_db") {
    title = "Typed Quoting, Typed Relational SQL, and Declarative Migrations"
    statement = "Provides static-skeleton @quote expressions, parameterized RLS-aware @sql query plans, and Declarative compiler/db_cli schema diff, checksum, and migration execution."
    preserves = [ref.invariant("quote_sql_db_integrity")]
}

ael.Component("std_cloudflare_workerd") {
    title = "Cloudflare Workers SDK, Build Output v1 & direct miniflare/workerd dev server"
    statement = "Implements strict per-request Cloudflare env injection, Build Output Specification v1 emission, and direct miniflare/workerd local dev server orchestration (zero vp/wrangler)."
    preserves = [ref.invariant("cloudflare_per_request_env_isolation")]
}

ael.Component("std_hot_reload") {
    title = "Host-boundary hot reload (Web HTTP/WS + Wasm, Native .dylib/.so)"
    statement = "Implements Schema/layout-hash-validated state handoff, LIFO @scope fold registry, native dynamic-module reload (.dylib/.so), and built-in loopback HTTP/WebSocket dev server for Web apps."
    preserves = [ref.invariant("host_boundary_hot_reload_safety")]
}

ael.Component("std_lsp_vscode") {
    title = "JSON-RPC, LSP, and VS Code Effect Host Bridge"
    statement = "Provides Content-Length JSON-RPC framing, LSP lifecycle state machines, and Effect Scope LIFO disposal across the VS Code host bridge."
    preserves = [ref.invariant("lsp_vscode_scope_and_framing")]
}

ael.Component("std_p1_foundations") {
    title = "P1 Standard Library Foundations (Formats, Crypto, Net, ID, Text)"
    statement = "Covers formal specifications and conformance proofs for CSV/TOML/Encoding/Regex/URL, Binary/Compress/Crypto, Markdown/MIME/XML/YAML, and Glob/IP/SemVer/Unicode/UUID/Varint."
    preserves = [
        ref.invariant("std_p1a_p1b_parsing_and_crypto_safety"),
        ref.invariant("std_p1c_p1d_formats_and_sandbox_safety"),
    ]
}

ael.Component("std_p2_services") {
    title = "P2 Standard Library Services (Obs, HTTP, RPC, Num, Graph, Cred)"
    statement = "Covers formal specifications and conformance proofs for HTTP/Metrics/OTEL/RPC, Graph/i18n/Num/Parser, and JWT/Cron/Semaphore/WeightedCache."
    preserves = [
        ref.invariant("std_p2a_p2b_service_and_algorithm_contracts"),
        ref.invariant("std_p2c_cred_and_core_security"),
        ref.invariant("std_http_tls_security_and_h2_dos_guards"),
    ]
}

ael.Component("std_p3_protocols_and_archives") {
    title = "P3 Standard Library Archives & Protocols (Deque, Heap, Proto, MCP)"
    statement = "Covers formal specifications and conformance proofs for TAR/ZIP archives, Deque/Heap collections, Protobuf v3 codecs, and MCP sessions."
    preserves = [ref.invariant("std_p3_archive_proto_mcp_safety")]
}

ael.Component("std_cli_foundation") {
    title = "CLI Dogfooding Standard Library Foundation (bytes, term, fs_walk, json)"
    statement = "Provides SIMD-accelerated byte scanning, Effect-native terminal color policy and formatting, hierarchical gitignore and parallel directory walking, and UTF-8 surrogate-pair plus order- and float-preserving JsonDoc/NDJSON parsing."
    preserves = [ref.invariant("std_cli_foundation_contracts")]
}

ael.Component("std_concurrent") {
    title = "Thread-Safe Atomic Arrays and Striped Concurrent Maps (std/concurrent)"
    statement = "Provides C11 <stdatomic.h>-backed AtomicIntArray (with sequential Wasm fallback) and cache-line-padded striped ConcurrentMap with deadlock-free ascending-order snapshots and clears."
    preserves = [ref.invariant("std_concurrent_thread_safety")]
}

# ---- States ----

ael.State(ref.component("tky_runtime"), "fiber_scheduler") {
    title = "M:N Fiber Scheduler State"
    statement = "Global runnable FIFO queue, monotonic timer min-heap, per-fiber join waiter state, and atomic shutdown flag coordinating worker OS threads and the timer thread."
    form = "pool"
    persistence = "memory"
    access = "shared_write"
    concurrency = "mutex"
    preserves = [
        ref.invariant("exclusive_stack_ownership"),
        ref.invariant("no_lost_wakeup"),
        ref.invariant("structured_join_completion"),
    ]
}

ael.State(ref.component("tky_runtime"), "perceus_heap") {
    title = "Perceus Atomic Reference-Counted Heap"
    statement = "Heap objects prefixed with atomic rc headers and tracked by atomic g_live_allocs."
    form = "store"
    persistence = "memory"
    access = "shared_write"
    concurrency = "atomic"
    preserves = [ref.invariant("perceus_rc_safety_and_zero_leak")]
}

# ---- Operations ----

ael.Operation(ref.component("tky_runtime"), "run_scheduler") {
    interface = ref.interface("tky_rt_abi")
    title = "Run M:N scheduler"
    statement = "Spawns OS worker threads and timer thread, executes the main fiber, and joins all threads cleanly on shutdown."
    writes = [ref.component("tky_runtime").state("fiber_scheduler")]
    effects = ["blocking", "allocates", "unsafe"]
    preserves = [
        ref.invariant("exclusive_stack_ownership"),
        ref.invariant("no_lost_wakeup"),
    ]
}

ael.Operation(ref.component("tky_runtime"), "fiber_zip") {
    interface = ref.interface("tky_rt_abi")
    title = "Structured @fiber.zip"
    statement = "Spawns sibling fibers in a shared cancellation group and awaits both before returning."
    reads = [ref.component("tky_runtime").state("fiber_scheduler")]
    writes = [ref.component("tky_runtime").state("fiber_scheduler")]
    effects = ["allocates", "unsafe"]
    preserves = [
        ref.invariant("structured_join_completion"),
        ref.invariant("exclusive_stack_ownership"),
    ]
}

ael.Operation(ref.component("tky_runtime"), "scope_acquire_release") {
    interface = ref.interface("tky_rt_abi")
    title = "Scoped LIFO resource management"
    statement = "Acquires a resource, runs the user closure, and unconditionally executes the release finalizer with cancel_mask_depth incremented."
    reads = [ref.component("tky_runtime").state("fiber_scheduler")]
    writes = [ref.component("tky_runtime").state("fiber_scheduler")]
    effects = ["unsafe"]
    preserves = [ref.invariant("scope_lifo_finalizers")]
}

ael.Operation(ref.component("tky_runtime"), "perceus_rc") {
    interface = ref.interface("tky_rt_abi")
    title = "Perceus retain, release, and uniqueness check"
    statement = "Maintains atomic object reference counts, checks uniqueness for safe in-place reuse, and cascades drops to child fields."
    reads = [ref.component("tky_runtime").state("perceus_heap")]
    writes = [ref.component("tky_runtime").state("perceus_heap")]
    effects = ["allocates", "unsafe"]
    preserves = [ref.invariant("perceus_rc_safety_and_zero_leak")]
}

# ---- Architectural Decisions ----

ael.Decision("pthread_key_worker_tls") {
    title = "Use pthread_getspecific for current worker lookup across fiber migrations"
    statement = "Look up the current OS worker thread via a noinline pthread_getspecific helper instead of _Thread_local."
    rationale = "Avoids stale TLS caching across migrating fibers and worker-thread suspension boundaries under optimizing compilers."
    governs = [ref.component("tky_runtime")]
    rejected_alternatives = {
        c11_thread_local = "Can be cached in callee-saved registers across suspension boundaries on arm64, causing TSan crashes and cross-worker corruption."
    }
}

ael.Decision("cancel_mask_depth_finalizers") {
    title = "Use atomic cancel_mask_depth for uninterruptible Scope finalizers"
    statement = "Mask cancellation during @scope.acquireRelease finalizers by incrementing _Atomic uint32_t cancel_mask_depth rather than clearing ctx->cancelled."
    rationale = "Clearing ctx->cancelled drops concurrent sibling cancellations and breaks nested scopes; cancel_mask_depth preserves pending cancellations while keeping finalizers uninterruptible."
    governs = [ref.component("tky_runtime")]
    rejected_alternatives = {
        clear_and_restore_cancelled = "Races with concurrent sibling tky_fiber_cancel calls and breaks nested Scope finalizer masking."
    }
}

ael.Decision("hotspot_jni_pthread_trampoline") {
    title = "Trampoline JNI calls from M:N fibers onto an OS pthread"
    statement = "Marshal HotSpot JNI calls originating from Tsukuyomi M:N fibers through a dedicated OS pthread while parking the fiber on tky_jni_awaiter_wait."
    rationale = "Running blocking JNI work on a dedicated OS pthread avoids stalling M:N scheduler workers and preserves zero Perceus leaks."
    governs = [ref.component("tky_optional_bridges")]
    rejected_alternatives = {
        direct_fiber_attach = "Blocks scheduler worker threads and attaches transient OS contexts directly to HotSpot JVM."
    }
}

ael.Decision("selective_optional_bridge_linking") {
    title = "Link optional native bridges only when imported"
    statement = "Keep Swift/Kotlin/SQLite/unkernel-rs/Taffy/JS/TS bridge native libraries outside libtky_rt.a and link them only for programs importing the corresponding stdlib module."
    rationale = "Guarantees zero unused native symbol leakage in minimal native binaries and pure tky.wasm builds."
    governs = [ref.component("tky_optional_bridges")]
    rejected_alternatives = {
        always_link_bridges = "Bloats minimal native executables and leaks unrequested native symbols into non-UI/non-DB/non-Sandbox builds."
    }
}

# ---- Implementation & Formal Verification Bindings: Runtime ----

impl.Bind(ref.component("tky_runtime")) {
    owns = [
        impl.glob("toolchain/crates/tky-runtime/zig/**", "Zig 0.17.1 modular runtime (pure stackless M:N scheduler, Perceus RC, collections, buffers, strings, and OS)"),
        impl.glob("toolchain/crates/tky-runtime/csrc/**", "Public C11 runtime ABI headers (tky_rt.h, tky_ibsl.h, tky_foreign.h)"),
        impl.glob("toolchain/specs/*.fsl", "Formal FSL 5 runtime fiber and Perceus RC specifications"),
    ]
    code = [
        impl.file("toolchain/crates/tky-runtime/csrc/tky_rt.h", "Public C11 runtime ABI"),
        impl.file("toolchain/crates/tky-runtime/zig/root.zig", "Zig runtime root module exporting C11 ABI"),
        impl.file("toolchain/crates/tky-runtime/zig/abi.zig", "C11 ABI struct mirror and comptime layout assertions"),
        impl.file("toolchain/crates/tky-runtime/zig/rc.zig", "Perceus RC, pools, anti-CSE TLS barrier, boxes, closures, and layers"),
        impl.file("toolchain/crates/tky-runtime/zig/fiber.zig", "Pure stackless M:N fiber scheduler, timers, Scope finalizers, and sync primitives"),
        impl.file("toolchain/crates/tky-runtime/zig/buffer.zig", "64-byte aligned MutableBuffer, IBSL v1 Slab, and SIMD helpers"),
        impl.file("toolchain/crates/tky-runtime/zig/collections.zig", "Perceus COW Array, Map, Set, and Mutable collections"),
        impl.file("toolchain/crates/tky-runtime/zig/string.zig", "UTF-8 String, integer/float math, formatting, and parsing"),
        impl.file("toolchain/crates/tky-runtime/zig/os.zig", "OS, stdio, filesystem, process spawn, and atomic cache primitives"),
        impl.file("toolchain/crates/tky-runtime/zig/fiber_wasm32.zig", "Wasm32 cooperative single-threaded fiber and coroutine runtime"),
        impl.file("toolchain/crates/tky-runtime/zig/iface.zig", "Runtime interface contract and cross-target ABI verification helpers"),
        impl.file("toolchain/crates/tky-runtime/zig/libc_wasm32.zig", "Wasm32 freestanding libc and allocator shim for unified Zig runtime"),
        impl.file("toolchain/crates/tky-runtime/zig/os_wasm32.zig", "Wasm32 WASI OS, stdio, filesystem, and cache runtime backend"),
        impl.file("toolchain/crates/tky-runtime/zig/wasi.zig", "WASI preview1 syscall declarations for unified wasm32 runtime"),
    ]
    verified_by = [
        impl.file("toolchain/specs/runtime_fiber_lifecycle.fsl", "FSL 5 fiber lifecycle, structured zip, and LIFO finalizer proof"),
        impl.file("toolchain/specs/runtime_perceus_rc.fsl", "FSL 5 bounded Perceus RC and zero-leak proof"),
        impl.file("toolchain/specs/mn_scheduler_wakeup.tla", "TLA+ multi-worker stack safety, no-lost-wakeup, and termination proof"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_conformance.zig", "FSL testplan replay and real M:N runtime conformance tests"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_tsan.zig", "6-worker ThreadSanitizer stress and frozen-array sharing suites"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_runtime.zig", "Runtime boundaries, COW, SIMD, CLI foundation FS/OS, and atomic cache tests"),
    ]
}

impl.Bind(ref.invariant("exclusive_stack_ownership")) {
    verified_by = [
        impl.file("toolchain/specs/runtime_fiber_lifecycle.fsl", "ExclusiveStackOwnership and NoDirectRescheduleFromYieldingStack"),
        impl.file("toolchain/specs/mn_scheduler_wakeup.tla", "NoStackRace invariant checked exhaustively by TLC"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_tsan.zig", "TSan fiber-annotated multi-worker context-switch stress"),
    ]
}

impl.Bind(ref.invariant("scope_lifo_finalizers")) {
    verified_by = [
        impl.file("toolchain/specs/runtime_fiber_lifecycle.fsl", "ScopeFinalizerLifoConservation invariant"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_conformance.zig", "Real runtime LIFO finalizer witnesses across Ok/Err/Cancelled"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_tsan.zig", "Concurrent nested Scope finalizer stress under sibling cancellation"),
    ]
}

impl.Bind(ref.invariant("structured_join_completion")) {
    verified_by = [
        impl.file("toolchain/specs/runtime_fiber_lifecycle.fsl", "StructuredJoinCompletion and ParentJoinsOnlyAfterBothChildrenComplete"),
        impl.file("toolchain/specs/mn_scheduler_wakeup.tla", "StructuredMainCompletion invariant"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_conformance.zig", "Structured join and fiber_all error-priority witnesses"),
    ]
}

impl.Bind(ref.invariant("no_lost_wakeup")) {
    verified_by = [
        impl.file("toolchain/specs/mn_scheduler_wakeup.tla", "NoLostWakeup invariant and Termination liveness property"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_tsan.zig", "Multi-worker timer/join/cancel stress under TSan"),
    ]
}

impl.Bind(ref.invariant("perceus_rc_safety_and_zero_leak")) {
    verified_by = [
        impl.file("toolchain/specs/runtime_perceus_rc.fsl", "NoUseAfterFree, ExactRcConservation, UniqueReuseNeverAliases, ZeroLeakWhenAllRootsReleased"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_conformance.zig", "FSL Perceus RC conformance replay against Zig runtime"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_tsan.zig", "24-fiber concurrent Perceus retain/release/is_unique stress with live_allocations == 0"),
    ]
}

# ---- Bindings: Optional Native Bridges ----

impl.Bind(ref.component("tky_optional_bridges")) {
    owns = [
        impl.glob("toolchain/bridges/host_lifecycle.fsl", "Swift and Kotlin host lifecycle specification"),
        impl.glob("toolchain/bridges/swift/**", "Swift 6.3 zero-copy IBSL v1 bridge"),
        impl.glob("toolchain/bridges/kotlin/**", "Kotlin/JNI DirectByteBuffer bridge and pthread trampoline"),
        impl.glob("toolchain/std/bridges/tky-sqlite-bridge/**", "Selective rusqlite 0.41 C-ABI bridge"),
        impl.glob("toolchain/std/bridges/tky-tls-bridge/**", "Selective rustls + HTTP/2 + loopback transport C-ABI bridge"),
        impl.glob("toolchain/std/bridges/tky-crypto-bridge/**", "Native AWS-LC cryptography bridge and its E2E tests"),
        impl.glob("toolchain/std/bridges/tky-compress-bridge/**", "Selective audited flate2/zlib-rs + zstd + brotli C-ABI bridge"),
        impl.glob("toolchain/std/bridges/tky-clipboard-bridge/**", "Selective arboard cross-platform clipboard C-ABI bridge"),
        impl.glob("toolchain/std/bridges/tky-treesitter-bridge/**", "Selective Tree-sitter multi-language syntax highlighting C-ABI bridge"),
        impl.glob("toolchain/std/bridges/tky-git-bridge/**", "Selective pure-Rust gix local Git C-ABI bridge"),
        impl.glob("toolchain/std/bridges/tky-unkernel-bridge/**", "Selective unkernel-rs 0.12.0 Sandbox C-ABI bridge"),
        impl.glob("toolchain/std/bridges/tky-offscreen-core/**", "Shared pure-Rust stateless SVG, TCNV v1 CanvasOp, image codec, and Lanczos3 resize core"),
        impl.glob("toolchain/std/bridges/tky-ui-layout-bridge/**", "Selective Taffy 0.15.1 layout C-ABI bridge"),
        impl.glob("toolchain/std/bridges/tky-ui-offscreen-bridge/**", "Selective stateless tky-offscreen-core raster/SVG/PNG C-ABI bridge"),
        impl.glob("toolchain/crates/tky-ibex-bridge/**", "Optional JS/TS engine CapSec foreign ts staticlib bridge"),
    ]
    verified_by = [
        impl.file("toolchain/tests/foreign_swift_kotlin_rt_check/swift_e2e_test.tky", "Swift 6.3 zero-copy IBSL v1 Slab, async throws, AppKit host, and live_allocations == 0 E2E"),
        impl.file("toolchain/tests/foreign_swift_kotlin_rt_check/kotlin_e2e_test.tky", "Kotlin/JNI DirectByteBuffer Slab, pthread trampoline, Android view host, and live_allocations == 0 E2E"),
        impl.file("toolchain/std/bridges/tky-sqlite-bridge/src/lib.rs", "SQLite bridge unit and memory/file persistence tests"),
        impl.file("toolchain/std/bridges/tky-compress-bridge/src/lib.rs", "flate2/zlib-rs, zstd, and brotli bridge unit, bomb-cap, and C-ABI tests"),
        impl.file("toolchain/std/bridges/tky-tls-bridge/src/lib.rs", "rustls + HTTP/2 + loopback transport bridge unit and integration tests"),
        impl.file("toolchain/std/bridges/tky-clipboard-bridge/src/lib.rs", "arboard cross-platform clipboard C-ABI bridge unit tests"),
        impl.file("toolchain/std/bridges/tky-treesitter-bridge/src/lib.rs", "Tree-sitter multi-language highlighting C-ABI bridge unit tests"),
        impl.file("toolchain/std/bridges/tky-git-bridge/src/lib.rs", "Pure-Rust gix local Git C-ABI bridge unit and FFI safety tests"),
        impl.file("toolchain/std/clipboard/clipboard_e2e_test.tky", "@clipboard selective-link tests"),
        impl.file("toolchain/std/clipboard/clipboard_wbtest.tky", "std/ external-binary regression guardrail tests"),
        impl.file("toolchain/std/bridges/tky-unkernel-bridge/src/lib.rs", "unkernel-rs thin C-ABI snapshot/clone/exec/isolation tests"),
        impl.file("toolchain/std/bridges/tky-offscreen-core/src/lib.rs", "Shared offscreen core unit tests for SVG, TCNV v1 CanvasOp, codecs, and Lanczos3 resize"),
        impl.file("toolchain/std/bridges/tky-ui-layout-bridge/src/lib.rs", "Taffy layout bridge unit tests"),
        impl.file("toolchain/std/bridges/tky-ui-offscreen-bridge/src/lib.rs", "Stateless offscreen raster/SVG/PNG bridge unit tests"),
    ]
}

impl.Bind(ref.invariant("mir_pgo_fail_closed")) {
    verified_by = [
        impl.file("toolchain/compiler/mir/compiler_perceus_mir_cow.fsl", "Fail-closed Perceus and COW preservation model"),
        impl.file("toolchain/compiler/mir/compiler_pgo_fact_invalidation.fsl", "FSL 5 path-sensitive PGO fact invalidation and fail-closed proof"),
        impl.file("toolchain/compiler/prove/compiler_lia_solver_contracts.fsl", "FSL 5 3-state LIA solver and depth-4 contract inlining proof"),
        impl.file("toolchain/compiler/simd_opt/compiler_simd_autovec_safety.fsl", "FSL 5 SIMD autovectorization and strip-mining safety proof"),
        impl.file("toolchain/compiler/mir/backend_differential_e2e_test.tky", "E2E coverage for C11 and Wasm dev/release differential, PBT, and trap parity suite"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_runtime.zig", "SIMD runtime parity checks"),
        impl.file("toolchain/std/simd/simd_test.tky", "SIMD unit tests"),
    ]
}

# ---- Bindings: Wasmtime Host ----

impl.Bind(ref.component("tky_wasmtime_host")) {
    owns = [
        impl.glob("toolchain/compiler/wasm_runner/**", "Check plugin capability"),
        impl.glob("toolchain/compiler/wasm_runner_native/**", "Check plugin native adapter"),
        impl.glob("toolchain/compiler/wasm_runner_host/**", "Check plugin host adapter"),
        impl.glob("toolchain/crates/tky-wasmtime-bridge/**", "Wasmtime 51 check plugin sandbox"),
    ]
    code = [
        impl.file("toolchain/wit/check-plugin.wit", "Canonical WIT world contract for check plugins"),
        impl.file("toolchain/std/check_plugin/check_plugin.tky", "Standard check plugin SDK and TKAR v1 ast-arena cursor"),
        impl.file("toolchain/crates/tky-wasmtime-bridge/include/tky_wasmtime_bridge.h", "Wasmtime bridge C-ABI header"),
        impl.file("toolchain/crates/tky-wasmtime-bridge/src/lib.rs", "Session lifecycle, raw transfer binary frames, and component cache C ABI"),
        impl.file("toolchain/compiler/wasm_runner/wasm_runner.tky", "WasmRunner session capability interface"),
        impl.file("toolchain/compiler/wasm_runner_native/wasm_runner_native.tky", "Native Wasmtime WasmRunner layer"),
        impl.file("toolchain/compiler/wasm_runner_host/wasm_runner_host.tky", "Wasm-hosted WasmRunner layer"),
        impl.file("toolchain/compiler/check_plugin/wasm_sandbox.tky", "Check plugin Wasm Component Model sandbox policy"),
    ]
    verified_by = [
        impl.file("toolchain/crates/tky-wasmtime-bridge/src/lib.rs", "Plugin import, memory, table and cache tests"),
        impl.file("toolchain/compiler/pkg/compiler_wasm_target_matrix.fsl", "FSL 5 Wasm two-target matrix specification"),
        impl.file("toolchain/std/wasm/wasm_test.tky", "@wasm stdlib unit tests"),
    ]
}

impl.Bind(ref.invariant("wasmtime_sandbox_and_zero_leak")) {
    verified_by = [
        impl.file("toolchain/crates/tky-wasmtime-bridge/src/plugin_sandbox.rs", "Plugin fuel and allocation leak tests"),
        impl.file("toolchain/crates/tky-wasmtime-bridge/src/lib.rs", "Sandbox import and store limit tests"),
        impl.file("toolchain/compiler/pkg/compiler_wasm_target_matrix.fsl", "FSL 5 Wasm target exclusivity model"),
        impl.file("toolchain/std/wasm/wasm_test.tky", "@wasm unit tests"),
    ]
}

# ---- Bindings: Compiler Core ----

impl.Bind(ref.component("tky_compiler_core")) {
    owns = [
        impl.glob("toolchain/compiler/llvm_inproc/**", "In-process libLLVM-23 dlopen bridge and ThinLTO summary helper"),
        impl.glob("toolchain/compiler/ide/hints.tky", "Scoped inferred type and effect hints"),
        impl.glob("toolchain/compiler/app_cli/webext_bundler.mjs", "Manifest V3 extension packaging and scoped browser services"),
        impl.glob("toolchain/compiler/app_cli/vscode_bundler.mjs", "VS Code extension VSIX packaging and CommonJS bundling"),
        impl.glob("toolchain/cmd/tky/preview.zig", "Native Zig socket boundary for the documentation preview server"),
        impl.glob("toolchain/cmd/tky/preview.h", "Logic-free C ABI header for the documentation preview server"),
        impl.glob("toolchain/std/wasm-components/**", "Zero-import pure-Rust WebAssembly Component providers for compress and image"),
        impl.glob("toolchain/wit/**", "Canonical WIT contracts for Tsukuyomi WebAssembly Components"),
        impl.glob("toolchain/compiler/cache/compiler_build_cache.fsl", "Formal FSL 5 incremental build cache spec"),
        impl.glob("toolchain/compiler/mir/compiler_perceus_mir_cow.fsl", "Formal FSL 5 MIR Perceus RC/COW spec"),
        impl.glob("toolchain/compiler/types/compiler_effect_row_soundness.fsl", "Formal FSL 5 effect row soundness and occurs-check spec"),
        impl.glob("toolchain/compiler/types/compiler_fiber_local_and_refinement.fsl", "Formal FSL 5 @fiber_local boundary and refinement purity spec"),
        impl.glob("toolchain/compiler/mir/compiler_pgo_fact_invalidation.fsl", "Formal FSL 5 path-sensitive PGO fact invalidation spec"),
        impl.glob("toolchain/compiler/prove/compiler_lia_solver_contracts.fsl", "Formal FSL 5 3-state LIA solver and contract inlining spec"),
        impl.glob("toolchain/compiler/simd_opt/compiler_simd_autovec_safety.fsl", "Formal FSL 5 SIMD autovectorization and strip-mining safety spec"),
        impl.glob("toolchain/compiler/pkg/compiler_wasm_target_matrix.fsl", "Formal FSL 5 Wasm two-target matrix spec"),
        impl.glob("toolchain/std/array/array_parallel_dispatch.fsl", "Formal FSL 5 std/array data-parallel dispatch spec"),
        impl.glob("toolchain/std/integration/std_collections_cow.fsl", "Formal FSL 5 immutable collection COW spec"),
        impl.glob("toolchain/std/sorted_map/sorted_map_invariants.fsl", "Formal FSL 5 persistent weight-balanced SortedMap invariants spec"),
        impl.glob("toolchain/std/cache/std_cache_lifecycle.fsl", "FSL 5 cache contract"),
        impl.glob("toolchain/std/pool/std_pool_lifecycle.fsl", "FSL 5 pool contract"),
        impl.glob("toolchain/std/pubsub/std_pubsub_lifecycle.fsl", "FSL 5 pubsub contract"),
        impl.glob("toolchain/std/cli/std_cli_resolution_editor.fsl", "Formal FSL 5 CLI resolution and Editor order spec"),
        impl.glob("toolchain/std/schema/std_schema_nullability.fsl", "Formal FSL 5 schema nullability spec"),
    ]
    code = [
        impl.file("toolchain/compiler/pkg/pkg.tky", "Module/package manifest parser and topological discovery"),
        impl.file("toolchain/compiler/pkg/manifest_parse.tky", "Legacy and target-aware tky.pkg manifest parser and validators"),
        impl.file("toolchain/compiler/pkg/pkg_fast.tky", "Targeted workspace package discovery and wave-batched parallel ref scanning"),
        impl.file("toolchain/compiler/diag/diag.tky", "Unified structured diagnostic data model and JSON codec"),
        impl.file("toolchain/compiler/diag/render.tky", "Rust/Elm-style snippet renderer and bounded Damerau-Levenshtein suggester"),
        impl.file("toolchain/compiler/syntax/parser.tky", "Offside-rule parser core, types, patterns, and public entrypoints"),
        impl.file("toolchain/compiler/syntax/parser_expr.tky", "Offside-rule expression parser and desugaring"),
        impl.file("toolchain/compiler/syntax/parser_decl.tky", "Offside-rule top-level declaration parser"),
        impl.file("toolchain/compiler/types_wire/wire_prim.tky", "Primitive wire codec and semantic AST hashing for .iface v13"),
        impl.file("toolchain/compiler/types_wire/wire_ty.tky", "Handle-based TyView and SchemaDeriveOpts wire codec for .iface v13"),
        impl.file("toolchain/compiler/types_num/num_rules.tky", "Numeric, builtin, SIMD, trait, and foreign ABI classification tables"),
        impl.file("toolchain/compiler/types_num/ty_mangle.tky", "TyView-based type mangling, formatting, and numeric family analysis"),
        impl.file("toolchain/compiler/types_comptime/ct_eval.tky", "Host-abstracted compile-time folding and @quote/@ui static plan evaluator"),
        impl.file("toolchain/compiler/types_ast/ast_scan.tky", "AST scanning, todo collection, exhaustiveness, unused checks, and package prep"),
        impl.file("toolchain/compiler/types_builtins/builtin_host.tky", "Decomposed mono, poly, and SIMD builtin checkers via BuiltinHost"),
        impl.file("toolchain/compiler/types_fiber/fiber_captures.tky", "@fiber_local and local-mut escape safety analysis via FiberHost"),
        impl.file("toolchain/compiler/types_validate/oblig_solver.tky", "Obligation solving, SIMD, foreign ABI, and deriving(Schema) validation"),
        impl.file("toolchain/compiler/types/check_expr.tky", "Bidirectional Hindley-Milner expression, application, and effect checking"),
        impl.file("toolchain/compiler/types/check_pass_driver.tky", "Declaration passes, workspace wave inference, and .iface v15 bridge"),
        impl.file("toolchain/compiler/types/iface_write.tky", "Per-package typed interface serializer (.iface v15)"),
        impl.file("toolchain/compiler/types/iface_read.tky", "Per-package typed interface deserializer (.iface v15)"),
        impl.file("toolchain/compiler/types/comptime_bridge.tky", "Public CtVal/Quote API bridge to compiler/types_comptime"),
        impl.file("toolchain/compiler/mir_wire/wire.tky", "Primitive length-prefixed wire codec for .mir units"),
        impl.file("toolchain/compiler/mir_facts/pgo_facts.tky", "Fail-closed PGO facts, invalidation state, and builtin classifiers"),
        impl.file("toolchain/compiler/mir_facts/pgo_transfer.tky", "Fail-closed PGO transfer functions and refinement decoder elision checks"),
        impl.file("toolchain/compiler/mir_facts/fast_builtins.tky", "Fast-path builtin allowlist and lattice return type codes"),
        impl.file("toolchain/compiler/mir_type/mir_type.tky", "MIR semantic types, inference env, and symbol naming helpers"),
        impl.file("toolchain/compiler/mir_type/mono_match.tky", "Concrete generic monomorphization matching and type-level suspendability checks"),
        impl.file("toolchain/compiler/mir_ui/template_ast.tky", "Pure static TemplatePlan AST builder for declarative view functions"),
        impl.file("toolchain/compiler/mir_schema/schema_lower.tky", "Deriving (Schema(...)) MIR lowering via MirLowerEmit"),
        impl.file("toolchain/compiler/mir_lower_ext/lower_simd.tky", "Portable fixed-lane SIMD MIR lowering via MirSimdEmit"),
        impl.file("toolchain/compiler/mir_lower_ext/lower_numeric.tky", "Numeric, trait-impl, and sort MIR lowering via MirLowerEmit"),
        impl.file("toolchain/compiler/mir_lower_ext/lower_hof.tky", "Release-mode typed @array HOF loops and non-template generic monomorphization"),
        impl.file("toolchain/compiler/mir_lower_ext/lower_containers.tky", "Pure std container monomorphization and static keyHash/keyEq/keyCmp lowering"),
        impl.file("toolchain/compiler/mir_lower_ext/lower_eq.tky", "Order-independent Map, transitive-Map, PartialEq/Eq, and assertEq MIR lowering"),
        impl.file("toolchain/compiler/mir/lower_expr.tky", "Core expression, call, lambda, and UI view MIR lowering"),
        impl.file("toolchain/compiler/mir/lower_control.tky", "One-shot continuation, handle, catch, and match cascade MIR lowering"),
        impl.file("toolchain/compiler/mir/lower_driver.tky", "Package/impl/monomorphization lowering, assembly, and workspace pipeline"),
        impl.file("toolchain/compiler/mir/perceus.tky", "Perceus last-use MRelease insertion pass"),
        impl.file("toolchain/compiler/mir_coro/coro_ir.tky", "Stackless coroutine CFG IR, frame slots, and drop-map representation"),
        impl.file("toolchain/compiler/mir_coro/coro_analyze.tky", "Effect-row canSuspend fixed-point analysis"),
        impl.file("toolchain/compiler/mir_coro/coro_closure.tky", "Per-closure origin tracking for coroutine suspendability specialization"),
        impl.file("toolchain/compiler/mir_coro/coro_lower.tky", "Structured MIR to continuation-frame state-machine lowering and drop maps"),
        impl.file("toolchain/compiler/mir_coro/coro_wbtest.tky", "Unit tests for mir_coro effect-row analysis and frame lowering"),
        impl.file("toolchain/compiler/mir/fast_analysis.tky", "Worker/wrapper unboxed fast-path analysis"),
        impl.file("toolchain/compiler/mir/pgo.tky", "Fail-closed proof-guided MIR optimizer"),
        impl.file("toolchain/compiler/mir/liveness_dce.tky", "Shared MIR backward liveness analysis, copy propagation, DCE, and local compaction"),
        impl.file("toolchain/compiler/mir_facts/parity_facts.tky", "Shared MIR parity stats, builtin purity/COW/ABI facts, and integer liveness helpers"),
        impl.file("toolchain/compiler/simd_opt/autovec.tky", "Portable 128-bit SIMD auto-vectorizer"),
        impl.file("toolchain/compiler/mir_codec/mir_codec.tky", "Per-package lowered MIR unit serializer and deserializer (.mir v8)"),
        impl.file("toolchain/compiler/mir_parity/abi_slim.tky", "Internal slow-function env/ctx slimming and non-escaping closure direct-call analysis"),
        impl.file("toolchain/compiler/mir_parity/release_prune.tky", "Post-Perceus dead and duplicate MRelease elimination"),
        impl.file("toolchain/compiler/mir_parity/fast_ctx.tky", "Internal-only fast-path needsCtx analysis and post-Perceus parity entrypoints"),
        impl.file("toolchain/compiler/prove/solver.tky", "Fourier-Motzkin linear arithmetic solver for tky prove"),
        impl.file("toolchain/compiler/prove/contracts_prop.tky", "Contract proof data types, LIA translation, and witness formatting"),
        impl.file("toolchain/compiler/prove/contracts_check.tky", "Contract obligation collection and call-site verification"),
        impl.file("toolchain/compiler/prove/contracts.tky", "Public contract verification, release escape analysis, and proof reporting"),
        impl.file("toolchain/compiler/prove/testgen.tky", "Automated @oracle and constraint test generator for tky test --gen"),
        impl.file("toolchain/compiler/codegen_llvm_rt/llvm_target_abi.tky", "LLVM 21/23 target ABI descriptor, layout offsets, and C-ABI TkyVal rules"),
        impl.file("toolchain/compiler/codegen_llvm_rt/llvm_runtime_decls.tky", "LLVM IR declarations for tky_rt, Phase O2-B coro, and Phase O2-A flat array APIs"),
        impl.file("toolchain/compiler/codegen_llvm_rt/llvm_runtime_helpers.tky", "Shared non-alwaysinline LLVM IR helpers with flat-array tag dispatch"),
        impl.file("toolchain/compiler/codegen_llvm_rt/llvm_chunk_split.tky", "Deterministic automatic LLVM IR chunk splitting"),
        impl.file("toolchain/compiler/codegen_llvm_rt/llvm_rc_state.tky", "Fail-closed 3-state RC lattice and slimmed signature helpers for LLVM IR"),
        impl.file("toolchain/compiler/codegen_llvm_rt/llvm_opt_plan.tky", "LLVM switch jump-table classification, linkage internalization, and ref splitting"),
        impl.file("toolchain/compiler/codegen_llvm_rt/llvm_bridge_wrappers.tky", "Inline LLVM IR crypto, compression, and raw byte-view bridge wrappers"),
        impl.file("toolchain/compiler/codegen_llvm_rt/llvm_aos_desc.tky", "LLVM IR Stage 3 flat AoS descriptors, RC/box/unbox/eq callbacks, and fastcc AoS Array helpers"),
        impl.file("toolchain/compiler/codegen_llvm_rt/llvm_hash_emit.tky", "LLVM IR static key hash and string equality emitters for pure std containers"),
        impl.file("toolchain/compiler/codegen_llvm_opt/llvm_flat_layout_emit.tky", "Sink-based LLVM IR emitters for MvFlatLayout values, MMakeBox, MBoxGet, MBoxTag, eq, and AoS arrays"),
        impl.file("toolchain/compiler/codegen_llvm_opt/llvm_adt_opt.tky", "LLVM IR ADT reuse planning, unit-boxed layout fast paths, and move-eligibility analysis"),
        impl.file("toolchain/compiler/codegen_llvm_opt/llvm_opt_int_emit.tky", "Sink-based LLVM IR emitters for unboxed Option Int conversions and equality"),
        impl.file("toolchain/compiler/codegen_llvm_opt/llvm_simd_wasm.tky", "Wasm32 SIMD128 branchless F32 FMA, swizzle, and bitmask LLVM IR helpers"),
        impl.file("toolchain/compiler/codegen_llvm/codegen_llvm.tky", "LLVM 21/23 IR backend top-level emission and public entrypoints"),
        impl.file("toolchain/compiler/codegen_llvm/llvm_abi.tky", "LLVM module/function SSA contexts, 64-local cap, and TkyVal marshaling"),
        impl.file("toolchain/compiler/codegen_llvm/llvm_builtins.tky", "LLVM IR lowering for stdlib and runtime builtins"),
        impl.file("toolchain/compiler/codegen_llvm/llvm_emit_boxed.tky", "Boxed and shared LLVM IR statement, match/catch, foreign, and closure emission"),
        impl.file("toolchain/compiler/codegen_llvm/llvm_emit_coro.tky", "LLVM IR Phase O2-B stackless continuation-frame emitter"),
        impl.file("toolchain/compiler/codegen_llvm/llvm_emit_fast.tky", "Fast unboxed fastcc/musttail/readonly LLVM IR worker/wrapper emitter"),
        impl.file("toolchain/compiler/codegen_llvm/llvm_emit_unbox.tky", "LLVM IR Phase O2-A Option Int, FlatBox, flat array, and stack box emitter"),
        impl.file("toolchain/compiler/codegen_llvm/llvm_lit_pool.tky", "Immortal static LLVM IR literal pool with 48B/40B coro closure layout"),
        impl.file("toolchain/compiler/codegen_llvm/llvm_numeric.tky", "LLVM IR lowering for numeric constants, arithmetic, math intrinsics, and casts"),
        impl.file("toolchain/compiler/codegen_llvm/llvm_runtime.tky", "LLVM IR runtime decl forwarding, helper module, and main/wasm_run wrappers"),
        impl.file("toolchain/compiler/codegen_llvm/llvm_simd.tky", "LLVM IR native vector SIMD emission"),
        impl.file("toolchain/compiler/cli_driver/build_llvm.tky", "Native and Wasm32 LLVM IR build pipeline, .bc assembly, and ThinLTO cache"),
        impl.file("toolchain/compiler/cli_driver/llvm_tools.tky", "Policy-neutral clang-free hermetic-llvm 23.1.8 tool resolution and executors"),
        impl.file("toolchain/compiler/cli_driver/sanitizer.tky", "Pure clang-free LLVM sanitizer mode validation, pass selection, runtime lookup, and cache isolation"),
        impl.file("toolchain/compiler/cli_driver_util/path_util.tky", "Shared CLI path joining, toolchain discovery, cleanup, and LPT ordering"),
        impl.file("toolchain/compiler/cli_driver_frontend/incremental_frontend.tky", "Incremental wave-parallel frontend and MIR cache reuse"),
        impl.file("toolchain/compiler/cli_driver_foreign/foreign_live.tky", "Live native/foreign link library and flag resolution"),
        impl.file("toolchain/compiler/cli_driver_check/check_lint_runner.tky", "Parallel check/lint execution and Wasm plugin session runner"),
        impl.file("toolchain/compiler/cli_driver_check/test_policy_plan.tky", "Shared test filtering and static TestPolicy Layer watchdog planner"),
        impl.file("toolchain/compiler/cli_driver_tools/sign_helpers.tky", "Artifact signing, verification, revocation, and OTA manifest helpers"),
        impl.file("toolchain/compiler/cli_driver/driver.tky", "Top-level CLI driver entrypoints and 4-stage env/config resolution"),
        impl.file("toolchain/compiler/cli_driver/build_exec.tky", "Build and run executors and public driver facade helpers"),
        impl.file("toolchain/compiler/cli_driver/snapshot_exec.tky", "Snapshot session context setup and opt-in Git snapshot upload"),
        impl.file("toolchain/compiler/cli_driver/run_store_exec.tky", "CLI glue for generic RunStore persistence, statistical compare, and ide ir"),
        impl.file("toolchain/compiler/run_store/model.tky", "Generic RunStore schema, partitioning, provenance, raw samples, and JSON codec"),
        impl.file("toolchain/compiler/run_store/store.tky", "Pluggable RunStore capability, immutable layout, clean-only baselines, and Git store"),
        impl.file("toolchain/compiler/run_store/stats.tky", "Deterministic integer MAD, IQR, Hodges-Lehmann, exact DP and normal Mann-Whitney U"),
        impl.file("toolchain/compiler/run_store/compare.tky", "3-tier significant vs strict comparison, inconclusive bucket, and report formatters"),
        impl.file("toolchain/compiler/run_store/cli_helpers.tky", "Effective RunStore plan resolution, record/compare orchestration, and ref comparison"),
        impl.file("toolchain/compiler/bench/adapter.tky", "Declarative external language adapter boundary and subprocess layer"),
        impl.file("toolchain/compiler/bench/runner_core.tky", "Generic ABBA interleaved benchmark runner and RunStore record conversion"),
        impl.file("toolchain/compiler/bench/harness.tky", "Synthetic harness materializer and result parser for tky test --bench"),
        impl.file("toolchain/std/bench/bench.tky", "Pure BenchPolicy and ComparePolicy capabilities, layers, and measurement helpers"),
        impl.file("toolchain/compiler/ide_ir/inspect.tky", "Loosely coupled partial MIR and normalized LLVM IR inspector"),
        impl.file("toolchain/compiler/ide_ir/diff.tky", "Pure unified line diff for partial MIR and LLVM IR inspection"),
        impl.file("toolchain/std/expect/snapshot_store.tky", "Pluggable SnapshotStore capability, local store, and external Git store"),
        impl.file("toolchain/std/expect/snapshot_api.tky", "Snapshot diff formatting, metric ratchets, and @expect snapshot matchers"),
        impl.file("toolchain/std/expect/test_policy.tky", "Per-test TestPolicy timeout capability, preset layers, precedence, and enforcement"),
        impl.file("toolchain/compiler/wasm_glue/jspi_wrapper.tky", "Wasm JSPI/Web JavaScript and TypeScript declaration wrapper generator"),
        impl.file("toolchain/compiler/wasm_glue/wasm_cm_wrap.tky", "Wasm Component Model WIT wrapping and plug composition glue"),
        impl.file("toolchain/compiler/wasm_glue/llvm_cm_exports.tky", "LLVM IR Wasm Component Model Canonical ABI export wrappers"),
        impl.file("toolchain/compiler/wasm_cm/component_enc.tky", "WebAssembly Component Model binary encoder"),
        impl.file("toolchain/compiler/cache/cache.tky", "Content-hashed incremental build cache and CacheOs/PureCacheOs"),
        impl.file("toolchain/compiler/cache_native/cache_native.tky", "Native POSIX CacheOs layer (atomic rename, content digest, dir stats, prune)"),
        impl.file("toolchain/compiler/mir_facts/escape_meta.tky", "Backend-neutral escape analysis metadata types"),
        impl.file("toolchain/compiler/mir_facts/unbox_codes.tky", "Canonical unboxed Option Int and flat scalar box value-type code codecs"),
        impl.file("toolchain/compiler/mir_facts/layout_meta.tky", "Stage 3 prefix-free flat AoS layout key codec, hash, and target-aware physical layout calculator"),
        impl.file("toolchain/compiler/mir_facts/layout_fast.tky", "Stage 3 fast-analysis interner, AoS builtin signatures, and flat-layout lattice helpers"),
        impl.file("toolchain/compiler/mir_layout/policy.tky", "Stage 3 hybrid flat AoS layout size and RC-field thresholds"),
        impl.file("toolchain/compiler/mir_layout/scc.tky", "Stage 3 Tarjan SCC recursion cycle-edge detector with canonical Option cycle breaking"),
        impl.file("toolchain/compiler/mir_layout/classify.tky", "Stage 3 Rules 1-4 flat AoS layout classifier and Array/MutableArray AoS specialization helpers"),
        impl.file("toolchain/compiler/mir_layout/layout_wbtest.tky", "Whitebox tests for Stage 3 layout packing, SCC cycle breaking, and classification rules"),
        impl.file("toolchain/compiler/mir_layout/stage3_aos_e2e_test.tky", "End-to-end runtime and ASan tests covering all four Stage 3 hybrid layout and Perceus RC rules"),
        impl.file("toolchain/compiler/mir_layout/stage4_containers_e2e_test.tky", "End-to-end Stage 4 pure container, SlotSlab, generic container flat layout, and IR verification tests"),
        impl.file("toolchain/compiler/mir_type/unbox_type.tky", "Unboxed Option Int, pure scalar record, and flat array builtin specialization classifier"),
        impl.file("toolchain/compiler/mir_opt/opt_driver.tky", "Phase O2-A MIR optimization driver (SROA, closure devirt, escape analysis)"),
        impl.file("toolchain/compiler/mir_opt/escape.tky", "Fail-closed interprocedural escape analysis and stack-box eligibility"),
        impl.file("toolchain/compiler/mir_opt/escape_codec.tky", "Length-prefixed codec for cached per-unit escape metadata"),
        impl.file("toolchain/compiler/mir_opt/sroa.tky", "Fail-closed scalar replacement of non-escaping temporary boxes"),
        impl.file("toolchain/compiler/mir_opt/clos_elim.tky", "Fail-closed non-escaping closure devirtualization"),
        impl.file("toolchain/compiler/mir_opt/mono_closure.tky", "Tier 2 interprocedural HOF, comparator, and closure specialization"),
        impl.file("toolchain/compiler/mir_opt/flat_borrow.tky", "Borrow-propagating Perceus RC elision for flat ADT destructuring"),
        impl.file("toolchain/compiler/mir_opt/range_coalesce.tky", "Unit and accumulator binary-range wrapper loop coalescing"),
        impl.file("toolchain/compiler/check_lint/check_lint.tky", "Unified tky check lint pass"),
        impl.file("toolchain/compiler/check_lint/suppress.tky", "Shared suppression comment parser and require-disable-reason lint rule"),
        impl.file("toolchain/compiler/check_lint/layer_lint.tky", "AST-based no-dynamic-layer-provide lint rule"),
        impl.file("toolchain/compiler/check_lint/concat_lint.tky", "AST-based no-manual-url-assembly and no-template-path-concat lint rules"),
        impl.file("toolchain/compiler/check_lint/internal_lint.tky", "AST-based package-wide no-unused-internal lint rule"),
        impl.file("toolchain/compiler/check_lint/alias_lint.tky", "Line-based no-redundant-alias lint rule"),
        impl.file("toolchain/compiler/check_lint/size_lint.tky", "Physical-line max-file-lines and max-package-lines lint rules"),
        impl.file("toolchain/compiler/fmt/fmt.tky", "Tsukuyomi formatter"),
        impl.file("toolchain/compiler/ide/ide.tky", "Semantic IDE query engine"),
        impl.file("toolchain/compiler/tkyi/tkyi.tky", "Package interface inspector (tky info)"),
        impl.file("toolchain/compiler/explain/explain.tky", "Diagnostic and attribute explainer"),
        impl.file("toolchain/compiler/docgen/write.tky", "HTTP subrouter and static documentation export"),
        impl.file("toolchain/compiler/docgen/fsl_svg.tky", "Inline SVG state-transition diagram generator from co-located *.fsl specs for tky doc build --html"),
        impl.file("toolchain/compiler/prove/fsl_test_sync.tky", "Hash-cached two-file FSL @oracle conformance suite synchronization for tky fsl test sync and tky test"),
        impl.file("toolchain/compiler/prove/synth_constraints.tky", "Option A in-cache .tky constraint test synthesis (boundary-first + seeded PRNG) excluded from coverage denominator"),
        impl.file("toolchain/compiler/lsp/server.tky", "Pure-.tky LSP stdio server"),
        impl.file("toolchain/compiler/tkyx/runner.tky", "Single-file .tkyx script runner"),
        impl.file("toolchain/compiler/fsl_target/codegen.tky", "fsl-testgen target code generator"),
        impl.file("toolchain/cmd/tkyx/main.tky", "tkyx CLI entrypoint"),
        impl.file("toolchain/std/array/array.tky", "@array immutable helpers and data-parallel primitives"),
        impl.file("toolchain/std/map/map.tky", "Canonical 32-way CHAMP persistent @map implementation"),
        impl.file("toolchain/std/sorted_map/sorted_map.tky", "Persistent Hirai-Yamamoto (3,2) weight-balanced BST @sorted_map implementation"),
        impl.file("toolchain/std/set/set.tky", "Canonical 32-way CHAMP persistent @set implementation"),
        impl.file("toolchain/std/mutable_map/mutable_map.tky", "Dense SoA open-addressed @mutableMap implementation"),
        impl.file("toolchain/std/mutable_set/mutable_set.tky", "Dense SoA open-addressed @mutableSet implementation"),
        impl.file("toolchain/std/slab/slab.tky", "Pure .tky generic SlotSlab with narrow I32 free-list"),
        impl.file("toolchain/cmd/fsl_testgen_target_tky/main.tky", "fsl-testgen-target-tky CLI entrypoint"),
    ]
    verified_by = [
        impl.file("toolchain/compiler/cache/compiler_build_cache.fsl", "FSL 5 incremental build cache proof"),
        impl.file("toolchain/compiler/mir/compiler_perceus_mir_cow.fsl", "FSL 5 MIR Perceus RC and COW proof"),
        impl.file("toolchain/compiler/pkg/compiler_wasm_target_matrix.fsl", "FSL 5 Wasm two-target matrix proof"),
        impl.file("toolchain/std/cache/std_cache_lifecycle.fsl", "FSL 5 cache contract"),
        impl.file("toolchain/std/pool/std_pool_lifecycle.fsl", "FSL 5 pool contract"),
        impl.file("toolchain/std/pubsub/std_pubsub_lifecycle.fsl", "FSL 5 pubsub contract"),
        impl.file("toolchain/std/cli/std_cli_resolution_editor.fsl", "FSL 5 CLI resolution and Editor order proof"),
        impl.file("toolchain/std/integration/std_collections_cow.fsl", "FSL 5 immutable collections COW isolation proof"),
        impl.file("toolchain/std/array/array_parallel_dispatch.fsl", "FSL 5 std/array data-parallel chunk dispatch and structured cancellation proof"),
        impl.file("toolchain/std/schema/std_schema_nullability.fsl", "FSL 5 schema nullability proof"),
        impl.file("toolchain/compiler/cache/cache_conformance_wbtest.tky", "Compiler cache, Perceus, and Wasm matrix conformance tests"),
        impl.file("toolchain/compiler/syntax/qualified_operator_wbtest.tky", "Qualified predicate names and private binding rules"),
        impl.file("toolchain/compiler/docgen/docgen_test.tky", "Documentation routes, shared navigation and CLI export"),
        impl.file("toolchain/compiler/docgen/docgen_e2e_test.tky", "E2E coverage for Documentation routes, shared navigation and CLI export"),
        impl.file("toolchain/compiler/cache/compiler_build_cache_fsl_oracle_test.tky", "FSL oracle conformance suite for CompilerBuildCache"),
        impl.file("toolchain/compiler/pkg/compiler_wasm_target_matrix_fsl_oracle_test.tky", "FSL oracle conformance suite for CompilerWasmTargetMatrix"),
        impl.file("toolchain/compiler/db_cli/db_migrate_checksum_lint_fsl_oracle_e2e_test.tky", "FSL oracle conformance suite for DbMigrateChecksumLint"),
        impl.file("toolchain/compiler/foreign_go/foreign_go_cgo_ownership_fsl_oracle_test.tky", "FSL oracle conformance suite for ForeignGoCgoOwnership"),
        impl.file("toolchain/compiler/mir/compiler_perceus_mir_cow_fsl_oracle_test.tky", "FSL oracle conformance suite for CompilerPerceusMirCow"),
        impl.file("toolchain/compiler/diag/diag_test.tky", "Unified diagnostic model, renderer, and edit-distance tests"),
        impl.file("toolchain/compiler/check_lint/check_lint_test.tky", "Unified tky check lint and no-dynamic-layer-provide tests"),
        impl.file("toolchain/compiler/check_lint/lint_rules_test.tky", "Tests for TKY-LINT-012..016 curated lint rules"),
        impl.file("toolchain/compiler/check_lint/size_lint_test.tky", "Tests for TKY-LINT-017..018 max-file-lines and max-package-lines rules"),
        impl.file("toolchain/compiler/check_lint/size_lint_wbtest.tky", "Whitebox workspace-mode tests for TKY-LINT-017..018 size limits"),
        impl.file("toolchain/compiler/cli_driver/size_lint_e2e_test.tky", "E2E enforcement tests for TKY-LINT-017..018 DiagError promotion"),
        impl.file("toolchain/compiler/types/todo_wbtest.tky", "Polymorphic todo placeholder diagnostic and release-gate tests"),
        impl.file("toolchain/compiler/types/comptime_depth_wbtest.tky", "Compile-time call depth guard whitebox tests"),
        impl.file("examples/advanced_demo/order_lifecycle.fsl", "Co-located FSL 5 OrderLifecycle spec auto-synced from .tky types via tky prove"),
        impl.file("toolchain/std/schema/schema_conformance_wbtest.tky", "Collections COW and schema nullability conformance tests"),
        impl.file("toolchain/std/integration/schema_conformance_test.tky", "Collection snapshot isolation"),
        impl.file("toolchain/std/integration/collections_test.tky", "Collection copy-on-write and conversions"),
        impl.file("toolchain/std/map/map_test.tky", "@map CHAMP persistence, COW, canonical equality, and flat key tests"),
        impl.file("toolchain/std/map/map_eq_regression_test.tky", "@map order-independent Map, nested-Map, and transitive-Map equality regression tests"),
        impl.file("toolchain/std/sorted_map/sorted_map_invariants.fsl", "FSL 5 persistent SortedMap balance, order, min/max, and snapshot isolation proof"),
        impl.file("toolchain/std/sorted_map/sorted_map_test.tky", "@sorted_map public API, range, equal/PartialEq/Eq, ordered keys, and COW tests"),
        impl.file("toolchain/std/sorted_map/sorted_map_wbtest.tky", "@sorted_map whitebox BST, size, (3,2) balance, height, and PBT invariant tests"),
        impl.file("toolchain/std/sorted_map/sorted_map_oracle_test.tky", "@sorted_map oracle StateMachine, BFS, COW snapshot, and String PBT tests"),
        impl.file("toolchain/std/sorted_map/sorted_map_oracle_e2e_test.tky", "@sorted_map E2E 200-key random oracle and 2000-entry parity stress tests"),
        impl.file("toolchain/std/set/set_test.tky", "@set CHAMP persistence, COW, union/diff, and canonical equality tests"),
        impl.file("toolchain/std/mutable_map/mutable_map_test.tky", "@mutableMap Dense SoA rehash, tombstone, swap-remove, and flat key tests"),
        impl.file("toolchain/std/mutable_set/mutable_set_test.tky", "@mutableSet Dense SoA rehash, tombstone, swap-remove, and conversion tests"),
        impl.file("toolchain/std/slab/slab_wbtest.tky", "@slab SlotSlab free-list reuse and flat struct tests"),
        impl.file("toolchain/std/option/schema_conformance_test.tky", "option contract tests"),
        impl.file("toolchain/std/json/combinator_test.tky", "json contract tests"),
        impl.file("toolchain/std/result/combinator_test.tky", "result contract tests"),
        impl.file("toolchain/std/nullable/combinator_test.tky", "nullable contract tests"),
        impl.file("toolchain/std/nullish/combinator_test.tky", "nullish contract tests"),
        impl.file("toolchain/std/cache/runtime_core_conformance_test.tky", "Cache, pool, pubsub, and CLI precedence conformance tests"),
        impl.file("toolchain/std/config/runtime_core_conformance_test.tky", "config contract tests"),
        impl.file("toolchain/std/datetime/runtime_core_conformance_test.tky", "datetime contract tests"),
        impl.file("toolchain/std/duration/runtime_core_conformance_test.tky", "duration contract tests"),
        impl.file("toolchain/std/pool/runtime_core_conformance_test.tky", "pool conformance tests"),
        impl.file("toolchain/std/pubsub/runtime_core_conformance_test.tky", "pubsub conformance tests"),
        impl.file("toolchain/std/cache/cache_test.tky", "@cache unit tests"),
        impl.file("toolchain/std/pool/pool_test.tky", "@pool unit tests"),
        impl.file("toolchain/std/pubsub/pubsub_test.tky", "@pubsub unit tests"),
        impl.file("toolchain/std/cli/cli_test.tky", "@cli unit tests"),
        impl.file("toolchain/std/array/array_test.tky", "@array data-parallel unit and differential tests"),
        impl.file("toolchain/std/array/array_differential_test.tky", "std/array data-parallel conformance and differential proof suite"),
        impl.file("toolchain/compiler/types/compiler_effect_row_soundness.fsl", "FSL 5 effect row soundness and occurs-check proof"),
        impl.file("toolchain/compiler/types/compiler_effect_row_soundness_fsl_oracle_test.tky", "FSL oracle conformance suite for CompilerEffectRowSoundness"),
        impl.file("toolchain/compiler/types/compiler_fiber_local_and_refinement.fsl", "FSL 5 @fiber_local boundary and refinement purity proof"),
        impl.file("toolchain/compiler/types/compiler_fiber_local_and_refinement_fsl_oracle_test.tky", "FSL oracle conformance suite for CompilerFiberLocalAndRefinement"),
        impl.file("toolchain/compiler/mir/compiler_pgo_fact_invalidation.fsl", "FSL 5 PGO fact invalidation and fail-closed proof"),
        impl.file("toolchain/compiler/mir/compiler_pgo_fact_invalidation_fsl_oracle_test.tky", "FSL oracle conformance suite for CompilerPgoFactInvalidation"),
        impl.file("toolchain/compiler/prove/compiler_lia_solver_contracts.fsl", "FSL 5 3-state LIA solver and contract inlining proof"),
        impl.file("toolchain/compiler/prove/compiler_lia_solver_contracts_fsl_oracle_test.tky", "FSL oracle conformance suite for CompilerLiaSolverContracts"),
        impl.file("toolchain/compiler/simd_opt/compiler_simd_autovec_safety.fsl", "FSL 5 SIMD autovectorization and strip-mining safety proof"),
        impl.file("toolchain/compiler/simd_opt/compiler_simd_autovec_safety_fsl_oracle_test.tky", "FSL oracle conformance suite for CompilerSimdAutovecSafety"),
        impl.file("toolchain/compiler/mir/backend_differential_e2e_test.tky", "E2E coverage for C11 and Wasm dev/release differential, PBT, and trap parity suite"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_runtime.zig", "SIMD runtime helper parity tests"),
        impl.file("toolchain/std/simd/simd_test.tky", "Portable @simd stdlib unit tests"),
        impl.file("toolchain/compiler/types/types_soundness_wbtest.tky", "Type checker soundness, Maranget exhaustiveness, value restriction, and effect row whitebox tests"),
        impl.file("toolchain/compiler/types/types_soundness_e2e_wbtest.tky", "E2E coverage for Type checker soundness, Maranget exhaustiveness, value restriction, and effect row whitebox tests"),
        impl.file("toolchain/compiler/mir/mir_passes_wbtest.tky", "MIR inline, DCE, fast_analysis, lower, and adversarial PGO whitebox tests"),
        impl.file("toolchain/compiler/mir/mir_eq_lowering_wbtest.tky", "MIR lowering whitebox tests for Map, transitive-Map, and non-Map equality and assertEq"),
        impl.file("toolchain/compiler/mir_lower_ext/lower_eq_wbtest.tky", "Whitebox tests for transitive Map containment detection and depth limits"),
        impl.file("toolchain/compiler/mir/mir_parity_wbtest.tky", "MIR liveness DCE, COW copy preservation, Perceus MIf, and per-package PGO regression tests"),
        impl.file("toolchain/compiler/mir_codec/mir_codec_wbtest.tky", "MIR v9 codec round-trip and nesting-limit whitebox tests"),
        impl.file("toolchain/compiler/mir_codec/native_live_codec_test.tky", "Native reachability and cached MIR live dependency tests"),
        impl.file("toolchain/compiler/mir_parity/mir_parity_wbtest.tky", "Post-Perceus release pruning, fast needsCtx, and ABI slimming whitebox tests"),
        impl.file("toolchain/compiler/mir_opt/mir_opt_wbtest.tky", "Phase O2-A escape analysis, SROA, closure devirt, and escape codec whitebox tests"),
        impl.file("toolchain/compiler/mir_opt/o2a_differential_e2e_test.tky", "E2E coverage for Phase O2-A flat arrays, unboxed Option/records, fail-closed escape, fiber, and C FFI differential parity"),
        impl.file("toolchain/compiler/prove/prove_wbtest.tky", "LIA solver, contracts fail-closed, and synth_constraints whitebox tests"),
        impl.file("toolchain/compiler/simd_opt/simd_opt_wbtest.tky", "SIMD autovec, tail parity, and LLVM vector whitebox tests"),
        impl.file("toolchain/compiler/codegen_llvm/codegen_llvm_wbtest.tky", "LLVM IR ABI, intrinsics, SIMD, O2-B coro, O2-A unbox/escape, and 64-local cap tests"),
        impl.file("toolchain/compiler/codegen_llvm/codegen_llvm_e2e_wbtest.tky", "E2E llvm-as assembly verification for repeated bridge calls and helpers across all 4 ABIs"),
        impl.file("toolchain/compiler/cli_driver_util/util_wbtest.tky", "CLI path joining, temp cleanup, LPT ordering, and unit basename whitebox tests"),
        impl.file("toolchain/compiler/cli_driver_frontend/frontend_wbtest.tky", "CLI frontend gate and todo enforcement whitebox tests"),
        impl.file("toolchain/compiler/cli_driver_foreign/foreign_wbtest.tky", "Native extra validation, link signatures, and reverse Go ABI whitebox tests"),
        impl.file("toolchain/compiler/cli_driver_check/check_wbtest.tky", "Plugin limits, test batch planning, and ordered publication whitebox tests"),
        impl.file("toolchain/compiler/cli_driver_tools/tools_wbtest.tky", "Migration filename, SQL dialect, and version padding whitebox tests"),
        impl.file("toolchain/compiler/cli_driver_tools/tools_e2e_wbtest.tky", "E2E coverage for missing revocation list verification failure"),
        impl.file("toolchain/compiler/pkg/pkg_snapshot_wbtest.tky", "Manifest parsing and validation tests for snapshots and run_store blocks"),
        impl.file("toolchain/std/expect/snapshot_test.tky", "Unit tests for SnapshotStore layers, diffs, ratchets, and offline refusal"),
        impl.file("toolchain/std/expect/test_policy_test.tky", "Unit tests for TestPolicy layers, precedence, and cooperative timeout enforcement"),
        impl.file("toolchain/std/bench/bench_test.tky", "Unit tests for std/bench policy layers, precedence, and measurement JSON"),
        impl.file("toolchain/compiler/run_store/run_store_wbtest.tky", "Unit tests for RunStore partitions, MWU stats, 3-tier significant/strict compare, and overrides"),
        impl.file("toolchain/compiler/bench/adapter_wbtest.tky", "Unit tests for external bench adapter boundary, ABBA order, and gates"),
        impl.file("toolchain/compiler/ide_ir/ide_ir_wbtest.tky", "Unit tests for partial MIR/LLVM IR inspection, normalization, and diff"),
        impl.file("toolchain/compiler/cli_driver/snapshot_e2e_test.tky", "Local bare Git E2E test for snapshot upload, ancestor fallback, diff, and re-upload"),
        impl.file("toolchain/compiler/cli_driver/run_store_e2e_test.tky", "Local bare Git E2E test for RunStore, dirty guard, compare, partitions, and ide ir"),
        impl.file("toolchain/compiler/codegen_llvm/ir_metrics_snapshot_wbtest.tky", "MIR, CoroPlan, and LLVM IR structural metrics ratchets and normalized IR snapshots"),
        impl.file("toolchain/compiler/codegen_llvm/abi_safety_reg_wbtest.tky", "Regression tests for wide SIMD boxing, musttail register budget, and FString C-str NUL safety"),
        impl.file("toolchain/compiler/mir/perceus_cow_reg_wbtest.tky", "Regression tests for Perceus RC unwinding, COW ownership, and zero-leak balance"),
    ]
}

impl.Bind(ref.invariant("compiler_build_cache_soundness")) {
    verified_by = [
        impl.file("toolchain/compiler/cache/compiler_build_cache.fsl", "FSL 5 incremental build cache proof"),
        impl.file("toolchain/compiler/cache/cache_conformance_wbtest.tky", "Build cache invalidation conformance tests"),
        impl.file("toolchain/compiler/cache/cache_test.tky", "Build cache hashing, BuildTimings, and stats JSON unit tests"),
        impl.file("toolchain/compiler/cache_native/cache_native_e2e_test.tky", "NativeCacheOs atomic file, content-digest, and prune E2E tests"),
        impl.file("toolchain/crates/tky-runtime/zig/tests_runtime.zig", "Zig runtime atomic write, content-digest, and cache prune integration tests"),
    ]
}

impl.Bind(ref.invariant("perceus_mir_cow_balance")) {
    verified_by = [
        impl.file("toolchain/compiler/mir/compiler_perceus_mir_cow.fsl", "FSL 5 MIR Perceus RC and COW proof"),
        impl.file("toolchain/compiler/cache/cache_conformance_wbtest.tky", "Perceus MIR COW conformance tests"),
    ]
}

impl.Bind(ref.invariant("wasm_two_target_exclusivity")) {
    verified_by = [
        impl.file("toolchain/compiler/pkg/compiler_wasm_target_matrix.fsl", "FSL 5 Wasm two-target matrix proof"),
        impl.file("toolchain/compiler/pkg/wasm_target_conformance_test.tky", "pkg conformance tests"),
    ]
}

impl.Bind(ref.invariant("std_core_collections_schema_cli_contracts")) {
    verified_by = [
        impl.file("toolchain/std/cache/std_cache_lifecycle.fsl", "FSL 5 cache contract"),
        impl.file("toolchain/std/pool/std_pool_lifecycle.fsl", "FSL 5 pool contract"),
        impl.file("toolchain/std/pubsub/std_pubsub_lifecycle.fsl", "FSL 5 pubsub contract"),
        impl.file("toolchain/std/cli/std_cli_resolution_editor.fsl", "FSL 5 CLI resolution lattice proof"),
        impl.file("toolchain/std/integration/std_collections_cow.fsl", "FSL 5 collections COW proof"),
        impl.file("toolchain/std/schema/std_schema_nullability.fsl", "FSL 5 schema nullability proof"),
        impl.file("toolchain/std/schema/schema_conformance_wbtest.tky", "Collections and schema conformance tests"),
        impl.file("toolchain/std/integration/schema_conformance_test.tky", "Collection snapshot isolation"),
        impl.file("toolchain/std/integration/collections_test.tky", "Collection copy-on-write and conversions"),
        impl.file("toolchain/std/map/map_test.tky", "@map CHAMP persistence, COW, canonical equality, and flat key tests"),
        impl.file("toolchain/std/map/map_eq_regression_test.tky", "@map order-independent Map, nested-Map, and transitive-Map equality regression tests"),
        impl.file("toolchain/std/sorted_map/sorted_map_invariants.fsl", "FSL 5 persistent SortedMap balance, order, min/max, and snapshot isolation proof"),
        impl.file("toolchain/std/sorted_map/sorted_map_test.tky", "@sorted_map public API, range, equal/PartialEq/Eq, ordered keys, and COW tests"),
        impl.file("toolchain/std/sorted_map/sorted_map_wbtest.tky", "@sorted_map whitebox BST, size, (3,2) balance, height, and PBT invariant tests"),
        impl.file("toolchain/std/sorted_map/sorted_map_oracle_test.tky", "@sorted_map oracle StateMachine, BFS, COW snapshot, and String PBT tests"),
        impl.file("toolchain/std/sorted_map/sorted_map_oracle_e2e_test.tky", "@sorted_map E2E 200-key random oracle and 2000-entry parity stress tests"),
        impl.file("toolchain/std/set/set_test.tky", "@set CHAMP persistence, COW, union/diff, and canonical equality tests"),
        impl.file("toolchain/std/mutable_map/mutable_map_test.tky", "@mutableMap Dense SoA rehash, tombstone, swap-remove, and flat key tests"),
        impl.file("toolchain/std/mutable_set/mutable_set_test.tky", "@mutableSet Dense SoA rehash, tombstone, swap-remove, and conversion tests"),
        impl.file("toolchain/std/slab/slab_wbtest.tky", "@slab SlotSlab free-list reuse and flat struct tests"),
        impl.file("toolchain/std/option/schema_conformance_test.tky", "option contract tests"),
        impl.file("toolchain/std/json/combinator_test.tky", "json contract tests"),
        impl.file("toolchain/std/result/combinator_test.tky", "result contract tests"),
        impl.file("toolchain/std/nullable/combinator_test.tky", "nullable contract tests"),
        impl.file("toolchain/std/nullish/combinator_test.tky", "nullish contract tests"),
        impl.file("toolchain/std/cache/runtime_core_conformance_test.tky", "Cache, pool, pubsub, and CLI conformance tests"),
        impl.file("toolchain/std/config/runtime_core_conformance_test.tky", "config contract tests"),
        impl.file("toolchain/std/datetime/runtime_core_conformance_test.tky", "datetime contract tests"),
        impl.file("toolchain/std/duration/runtime_core_conformance_test.tky", "duration contract tests"),
        impl.file("toolchain/std/pool/runtime_core_conformance_test.tky", "pool conformance tests"),
        impl.file("toolchain/std/pubsub/runtime_core_conformance_test.tky", "pubsub conformance tests"),
    ]
}

# ---- Bindings: Foreign Go ----

impl.Bind(ref.component("tky_foreign_go")) {
    owns = [
        impl.glob("toolchain/bridges/go/**", "Go C-ABI bridge and tkygo runtime package"),
        impl.glob("toolchain/compiler/foreign_go/foreign_go_cgo_ownership.fsl", "Formal FSL 5 foreign go cgo ownership spec"),
    ]
    code = [
        impl.file("toolchain/bridges/go/include/tky_go_bridge.h", "Go C-ABI bridge header"),
        impl.file("toolchain/bridges/go/csrc/tky_go_bridge.zig", "Go C-ABI bridge implementation"),
        impl.file("toolchain/bridges/go/tkygo/tkygo.go", "Go helper runtime package"),
        impl.file("toolchain/compiler/foreign_go/planner.tky", "Unified Go c-archive build planner"),
        impl.file("toolchain/compiler/foreign_go/reverse_emit.tky", "Reverse --emit-go wrapper emitter"),
        impl.file("toolchain/std/go_bridge/go_bridge.tky", "@go_bridge stdlib module"),
    ]
    verified_by = [
        impl.file("toolchain/compiler/foreign_go/foreign_go_cgo_ownership.fsl", "FSL 5 foreign Go cgo ownership proof"),
        impl.file("toolchain/tests/foreign_go_demo/conformance/foreign_go_cgo_ownership_conformance.tky", "Foreign Go conformance replay"),
    ]
}

impl.Bind(ref.invariant("foreign_go_cgo_ownership")) {
    verified_by = [
        impl.file("toolchain/compiler/foreign_go/foreign_go_cgo_ownership.fsl", "FSL 5 foreign Go cgo ownership proof"),
        impl.file("toolchain/tests/foreign_go_demo/conformance/foreign_go_cgo_ownership_conformance.tky", "Foreign Go conformance replay"),
    ]
}

# ---- Bindings: Domain Stdlib ----

impl.Bind(ref.component("std_domain_runtime")) {
    owns = [
        impl.glob("toolchain/std/webext/**", "Manifest V3 extension packaging and scoped browser services"),
        impl.glob("toolchain/std/sandbox_vm/**", "Formal FSL 5 domain specs for Sandbox, Resilience, SQL tx, Stream, and UI Signal"),
        impl.glob("toolchain/std/sandbox_guest_driver/**", "Sandbox Linux guest syscall Zig driver"),
        impl.glob("toolchain/std/resilience/std_resilience.fsl", "Formal FSL 5 Resilience permit conservation spec"),
        impl.glob("toolchain/std/sql_sqlite/std_sql_tx.fsl", "Formal FSL 5 SQL nested SAVEPOINT atomicity spec"),
        impl.glob("toolchain/std/stream/std_stream_backpressure.fsl", "Formal FSL 5 Stream backpressure spec"),
        impl.glob("toolchain/std/content/**", "Typed Markdown collections and route handlers"),
        impl.glob("toolchain/std/content_nav/**", "Navigation shared by guides and API references"),
        impl.glob("toolchain/std/ui_web/boot.mjs", "Browser entry point for UI island hydration"),
        impl.glob("toolchain/std/ui_web/canvas_2d.mjs", "Browser CanvasRenderingContext2D TCNV v1 replay and SVG createElementNS DOM batch bridge"),
        impl.glob("toolchain/std/ui_web/web_canvas.mjs", "Browser-only LayerWebCanvas service provider (zero Rust/Skia/image.core.wasm)"),
        impl.glob("toolchain/std/ui_web/offscreen_media.mjs", "Offscreen LayerOffscreen (0-import image.core.wasm) and layerJsHostOffscreen adapter loader"),
        impl.glob("toolchain/std/ui_web/web_host.mjs", "Wasm JSPI DOM/SSR/SVG/Canvas2D wrapper host extension for std/ui_web"),
        impl.glob("toolchain/std/ui_web/web_host.d.ts", "TypeScript declarations for std/ui_web wasm-jspi wrapper host"),
        impl.glob("toolchain/std/ui_web/offscreen_host.mjs", "Wasm JSPI 0-import image.core.wasm host bridge for std/ui_web"),
        impl.glob("toolchain/std/ui_media/image.wit", "Canonical WIT contract for tsukuyomi:image@0.1.0 component plug"),
        impl.glob("toolchain/std/highlight/**", "Multi-language @highlight package, JSPI web-tree-sitter host, and highlight.wit contract"),
        impl.glob("toolchain/std/git/**", "Local @git package, JSPI git_host.mjs, and git.wit host contract"),
        impl.glob("toolchain/std/ui/std_ui_markdown.fsl", "Formal FSL 5 @ui Markdown URL sanitization and HTML escaping spec"),
        impl.glob("toolchain/std/ui/std_ui_signal_scope.fsl", "Formal FSL 5 UI Signal Scope spec"),
        impl.glob("toolchain/std/ui/svg_sanitize.fsl", "Formal FSL 5 @ui inline SVG fail-closed sanitization spec"),
        impl.glob("toolchain/std/ui/html_doc_sanitize.fsl", "Formal FSL 5 @ui HTML document sanitization and depth bound spec"),
        impl.glob("toolchain/std/ui/focus_overlay.fsl", "Formal FSL 5 @ui focus trap and dismissible overlay stack spec"),
        impl.glob("toolchain/std/ui_canvas/**", "Pure internal TCNV v1 wire codec, geometry, PNG codec, and software raster helpers for @ui"),
        impl.glob("toolchain/std/ui_markup/**", "Pure internal XML/SVG sanitizer, HTML policy, and Markdown lexer helpers for @ui"),
        impl.glob("toolchain/std/ui_base_core/**", "Pure internal color math, collection navigation, calendar math, and data-grid helpers for @ui_base"),
    ]
    code = [
        impl.file("toolchain/std/sandbox_guest_driver/guest_sys.zig", "Sandbox Linux guest syscall Zig implementation"),
        impl.file("toolchain/std/sandbox_guest_driver/guest_sys.h", "Logic-free C ABI header for the sandbox guest driver"),
        impl.file("toolchain/std/sandbox/sandbox.tky", "@sandbox VM capability API"),
        impl.file("toolchain/std/resilience/resilience.tky", "@resilience circuit breaker and rate limiter"),
        impl.file("toolchain/std/sql/sql.tky", "@sql transaction and query interface"),
        impl.file("toolchain/std/stream/stream.tky", "@stream pull-based backpressure stream"),
        impl.file("toolchain/std/stream_pubsub/stream_pubsub.tky", "@stream_pubsub adapters from @pubsub to @stream.PullStream"),
        impl.file("toolchain/std/ui/view.tky", "@ui static compile-time view entrypoints"),
        impl.file("toolchain/std/content/collection.tky", "Schema validation for selected Markdown files"),
        impl.file("toolchain/std/content/router.tky", "Collection index and detail routes"),
        impl.file("toolchain/std/ui/markdown.tky", "@ui XSS-safe Markdown parser and renderer"),
        impl.file("toolchain/std/ai/decision.tky", "@ai typed probability DecisionModel, v1 SHA-256 cache keys, and strict 5-field cache record codec"),
        impl.file("toolchain/std/ai/decision_cache.tky", "@ai pluggable in-memory and directory DecisionCache layers"),
        impl.file("toolchain/std/ai_openai/decision_wire.tky", "@ai_openai decision-kit compatible remote @platform.HttpClient wire layer"),
        impl.file("toolchain/compiler/ui_plan/ui_plan.tky", "Static Signal TemplatePlan model, scope, dependency extraction, and UI form recognition"),
        impl.file("toolchain/compiler/ui_plan/plan_lower.tky", "Static Signal TemplatePlan lowering, metrics, op emission, and JSON serialization"),
        impl.file("toolchain/compiler/ui_plan/lowered_view.tky", "AST-preserving LoweredViewPlan and fail-closed static view validator"),
    ]
    verified_by = [
        impl.file("toolchain/std/sandbox_vm/std_sandbox_vm.fsl", "FSL 5 Sandbox VM lifecycle proof"),
        impl.file("toolchain/std/resilience/std_resilience.fsl", "FSL 5 Resilience permit conservation proof"),
        impl.file("toolchain/std/sql_sqlite/std_sql_tx.fsl", "FSL 5 SQL nested SAVEPOINT atomicity proof"),
        impl.file("toolchain/std/stream/std_stream_backpressure.fsl", "FSL 5 Stream backpressure proof"),
        impl.file("toolchain/std/ui/std_ui_signal_scope.fsl", "FSL 5 UI Signal Scope proof"),
        impl.file("toolchain/std/sandbox_local/sandbox_conformance_test.tky", "Sandbox conformance tests"),
        impl.file("toolchain/std/sandbox_local/sandbox_conformance_e2e_test.tky", "E2E coverage for Sandbox conformance tests"),
        impl.file("toolchain/std/content_nav/nav_test.tky", "Shared guide and API navigation"),
        impl.file("toolchain/std/content/collection_test.tky", "Collection discovery, validation and navigation"),
        impl.file("toolchain/std/content/collection_e2e_test.tky", "E2E coverage for Collection discovery, validation and navigation"),
        impl.file("toolchain/std/ui_test/ui_signal_conformance_test.tky", "ui_test contract tests"),
        impl.file("toolchain/std/ui/signal_bounds_test.tky", "ui contract tests"),
        impl.file("toolchain/std/ui/ui_signal_conformance_test.tky", "ui conformance tests"),
        impl.file("toolchain/std/ai_openai/sql_ai_conformance_test.tky", "ai_openai conformance tests"),
        impl.file("toolchain/std/ai/decision_test.tky", "@ai DecisionModel, Unicode v1 vectors, TTL boundaries, and fail-closed cache tests"),
        impl.file("toolchain/std/ai_openai/decision_wire_test.tky", "@ai_openai remote decision wire, header/URL security, and redirect rejection tests"),
        impl.file("toolchain/std/sql_sqlite/transaction_conformance_e2e_test.tky", "sql_sqlite conformance tests"),
        impl.file("toolchain/std/resilience/stream_resilience_conformance_test.tky", "resilience contract tests"),
        impl.file("toolchain/std/pool/bulkhead_test.tky", "pool contract tests"),
        impl.file("toolchain/std/stream/stream_resilience_conformance_test.tky", "stream conformance tests"),
        impl.file("toolchain/std/sandbox/sandbox_test.tky", "@sandbox unit tests"),
        impl.file("toolchain/std/resilience/resilience_test.tky", "@resilience unit tests"),
        impl.file("toolchain/std/stream/stream_test.tky", "@stream unit tests"),
        impl.file("toolchain/std/stream_pubsub/stream_pubsub_test.tky", "@stream_pubsub adapter tests"),
        impl.file("toolchain/std/ui/ui_test.tky", "@ui unit tests"),
        impl.file("toolchain/std/ui/std_ui_markdown.fsl", "Co-located FSL 5 specification for @ui Markdown URL sanitization and HTML escaping"),
        impl.file("toolchain/std/ui/markdown_test.tky", "@ui Markdown XSS sanitization tests"),
        impl.file("toolchain/std/ui/svg_sanitize.fsl", "Co-located FSL 5 specification for @ui inline SVG sanitization"),
        impl.file("toolchain/std/ui/svg_test.tky", "@ui inline SVG sanitization and builder tests"),
        impl.file("toolchain/std/ui/canvas_test.tky", "@ui CanvasOp display list and TCNV v1 wire tests"),
        impl.file("toolchain/std/ui/canvas_media_test.tky", "@ui CanvasMediaHost and PNG codec tests"),
        impl.file("toolchain/std/ui/html_doc_sanitize.fsl", "Co-located FSL 5 specification for @ui HTML document sanitization"),
        impl.file("toolchain/std/ui/focus_overlay.fsl", "Co-located FSL 5 specification for @ui focus trap and overlay stack"),
        impl.file("toolchain/std/ui/html_doc_test.tky", "@ui HTML document XSS sanitization tests"),
        impl.file("toolchain/std/ui/headless_test.tky", "@ui headless keys, focus, positioning, and selection tests"),
        impl.file("toolchain/std/ui/primitives_test.tky", "@ui nsh primitives tests"),
        impl.file("toolchain/std/ui_canvas/ui_canvas_test.tky", "@ui_canvas wire codec, geometry, PNG, and raster tests"),
        impl.file("toolchain/std/ui_markup/ui_markup_test.tky", "@ui_markup XML/SVG sanitizer, HTML policy, and Markdown lexer tests"),
        impl.file("toolchain/std/ui_base_core/ui_base_core_test.tky", "@ui_base_core color math, collection nav, calendar math, and data-grid tests"),
        impl.file("toolchain/std/ui_base/wave_a_test.tky", "@ui_base Wave A unstyled headless component tests"),
        impl.file("toolchain/std/ui_base/wave_b_test.tky", "@ui_base Wave B unstyled headless component tests"),
        impl.file("toolchain/std/ui_plot/ui_plot_test.tky", "@ui_plot scales, marks, SVG, TCNV v1, and CanvasMediaHost tests"),
        impl.file("toolchain/std/ui_editor/ui_editor_test.tky", "@ui_editor buffer, diff, and rich editor tests"),
        impl.file("toolchain/std/ui_editor/ui_editor_highlight_live_test.tky", "@ui_editor Tree-sitter LayerLive integration test"),
        impl.file("toolchain/std/highlight/highlight_test.tky", "@highlight pure LayerMemory/LayerPlain, XSS escape, UTF-8, and line-span tests"),
        impl.file("toolchain/std/highlight/highlight_live_test.tky", "@highlight native Tree-sitter LayerLive multi-language tests"),
        impl.file("toolchain/std/git/git_test.tky", "@git pure LayerMemory, LayerJsHost, Schema, validation, and formatting tests"),
        impl.file("toolchain/std/git/git_live_test.tky", "@git native pure-Rust gix LayerLive local lifecycle tests"),
        impl.file("toolchain/std/git/git_wasm_e2e_test.tky", "@git wasm-jspi and wasm-cm HostUnavailable and LIVE_ALLOCS=0 E2E tests"),
        impl.file("toolchain/std/ui_term/ui_term_test.tky", "@ui_term VT parser, input encoding, and PtyHost tests"),
    ]
}

impl.Bind(ref.invariant("std_domain_safety_contracts")) {
    verified_by = [
        impl.file("toolchain/std/sandbox_vm/std_sandbox_vm.fsl", "FSL 5 Sandbox VM proof"),
        impl.file("toolchain/std/resilience/std_resilience.fsl", "FSL 5 Resilience proof"),
        impl.file("toolchain/std/sql_sqlite/std_sql_tx.fsl", "FSL 5 SQL tx proof"),
        impl.file("toolchain/std/stream/std_stream_backpressure.fsl", "FSL 5 Stream proof"),
        impl.file("toolchain/std/ui/std_ui_signal_scope.fsl", "FSL 5 UI Signal Scope proof"),
        impl.file("toolchain/std/ui/svg_sanitize.fsl", "FSL 5 @ui inline SVG fail-closed sanitization proof"),
        impl.file("toolchain/std/ui/html_doc_sanitize.fsl", "FSL 5 @ui HTML document sanitization proof"),
        impl.file("toolchain/std/ui/focus_overlay.fsl", "FSL 5 @ui focus trap and overlay stack proof"),
        impl.file("toolchain/std/sandbox_local/sandbox_conformance_test.tky", "Sandbox conformance tests"),
        impl.file("toolchain/std/sandbox_local/sandbox_conformance_e2e_test.tky", "E2E coverage for Sandbox conformance tests"),
        impl.file("toolchain/std/ui_test/ui_signal_conformance_test.tky", "ui_test contract tests"),
        impl.file("toolchain/std/ui/signal_bounds_test.tky", "ui contract tests"),
        impl.file("toolchain/std/ui/ui_signal_conformance_test.tky", "ui conformance tests"),
        impl.file("toolchain/std/ai_openai/sql_ai_conformance_test.tky", "ai_openai conformance tests"),
        impl.file("toolchain/std/ai/decision_test.tky", "@ai DecisionModel, Unicode v1 vectors, TTL boundaries, and fail-closed cache tests"),
        impl.file("toolchain/std/ai_openai/decision_wire_test.tky", "@ai_openai remote decision wire, header/URL security, and redirect rejection tests"),
        impl.file("toolchain/std/sql_sqlite/transaction_conformance_e2e_test.tky", "sql_sqlite conformance tests"),
        impl.file("toolchain/std/resilience/stream_resilience_conformance_test.tky", "resilience contract tests"),
        impl.file("toolchain/std/pool/bulkhead_test.tky", "pool contract tests"),
        impl.file("toolchain/std/stream/stream_resilience_conformance_test.tky", "stream conformance tests"),
    ]
}

# ---- Bindings: Quote, SQL, and db_cli ----

impl.Bind(ref.component("std_quote_sql_db")) {
    owns = [
        impl.glob("toolchain/std/quote/quote_capture_purity.fsl", "Formal FSL 5 @quote capture purity spec"),
        impl.glob("toolchain/std/sql/sql_query_rls_join.fsl", "Formal FSL 5 @sql RLS/join spec"),
        impl.glob("toolchain/compiler/db_cli/db_migrate_checksum_lint.fsl", "Formal FSL 5 migration checksum/lint spec"),
    ]
    code = [
        impl.file("toolchain/std/quote/quote.tky", "Typed static-skeleton @quote expression library"),
        impl.file("toolchain/std/sql/sql.tky", "Typed relational @sql query and RLS API"),
        impl.file("toolchain/compiler/db_cli/migrate.tky", "Declarative migration checksum and lint engine"),
        impl.file("toolchain/compiler/db_cli/diff.tky", "Schema diff planner"),
        impl.file("toolchain/compiler/mir_lower_ext/quote_lower.tky", "MIR lowering for @quote expressions"),
    ]
    verified_by = [
        impl.file("toolchain/compiler/db_cli/db_migrate_checksum_lint.fsl", "FSL 5 migration checksum and lint proof"),
        impl.file("toolchain/std/quote/quote_capture_purity.fsl", "FSL 5 @quote capture purity proof"),
        impl.file("toolchain/std/sql/sql_query_rls_join.fsl", "FSL 5 @sql RLS and join proof"),
        impl.file("toolchain/std/sql_sqlite/sql_rls_conformance_e2e_test.tky", "RLS and join plans executed against native SQLite"),
        impl.file("toolchain/std/sql_sqlite/live_sqlite_conformance_e2e_test.tky", "SQL and quote evaluation parity"),
        impl.file("toolchain/std/sql_sqlite/sql_rls_conformance_e2e_test.tky", "RLS and join plans executed against native SQLite"),
        impl.file("toolchain/std/sql_sqlite/live_sqlite_conformance_e2e_test.tky", "SQL and quote evaluation parity"),
        impl.file("toolchain/compiler/db_cli/quote_sql_db_pbt_test.tky", "Quote, SQL, and db_cli PBT/oracle tests"),
        impl.file("toolchain/std/quote/quote_sql_db_pbt_test.tky", "quote conformance tests"),
        impl.file("toolchain/std/quote/quote_test.tky", "@quote unit tests"),
        impl.file("toolchain/std/sql/schema_query_test.tky", "@sql schema query tests"),
        impl.file("toolchain/std/sql/sql_test.tky", "@sql unit tests"),
    ]
}

impl.Bind(ref.invariant("quote_sql_db_integrity")) {
    verified_by = [
        impl.file("toolchain/compiler/db_cli/db_migrate_checksum_lint.fsl", "FSL 5 migration checksum and lint proof"),
        impl.file("toolchain/std/quote/quote_capture_purity.fsl", "FSL 5 @quote capture purity proof"),
        impl.file("toolchain/std/sql/sql_query_rls_join.fsl", "FSL 5 @sql RLS and join proof"),
        impl.file("toolchain/std/sql_sqlite/sql_rls_conformance_e2e_test.tky", "RLS and join plans executed against native SQLite"),
        impl.file("toolchain/std/sql_sqlite/live_sqlite_conformance_e2e_test.tky", "SQL and quote evaluation parity"),
        impl.file("toolchain/std/sql_sqlite/sql_rls_conformance_e2e_test.tky", "RLS and join plans executed against native SQLite"),
        impl.file("toolchain/std/sql_sqlite/live_sqlite_conformance_e2e_test.tky", "SQL and quote evaluation parity"),
        impl.file("toolchain/compiler/db_cli/quote_sql_db_pbt_test.tky", "Quote, SQL, and db_cli PBT/oracle tests"),
        impl.file("toolchain/std/quote/quote_sql_db_pbt_test.tky", "quote conformance tests"),
    ]
}

# ---- Bindings: Cloudflare Workers, Build Output v1 & direct miniflare/workerd dev server ----

impl.Bind(ref.component("std_cloudflare_workerd")) {
    owns = [
        impl.glob("toolchain/std/cloudflare/per_request_env_isolation.fsl", "Formal FSL 5 per-request env isolation spec"),
    ]
    code = [
        impl.file("toolchain/std/cloudflare/env.tky", "Per-request Cloudflare env injection"),
        impl.file("toolchain/std/cloudflare/bindings.tky", "Cloudflare binding descriptors"),
        impl.file("toolchain/compiler/cf_deploy/build_output.tky", "Cloudflare Build Output Specification v1 emitter"),
        impl.file("toolchain/compiler/cf_deploy/dev_server.tky", "Direct miniflare and workerd local dev server"),
    ]
    verified_by = [
        impl.file("toolchain/std/cloudflare/per_request_env_isolation.fsl", "FSL 5 per-request env isolation proof"),
        impl.file("toolchain/std/cloudflare/cloudflare_e2e_pbt_oracle_test.tky", "Cloudflare E2E PBT/oracle tests"),
        impl.file("toolchain/std/cloudflare/cloudflare_test.tky", "@cloudflare unit tests"),
        impl.file("toolchain/compiler/cf_deploy/build_output_e2e_test.tky", "Build Output v1 cf CLI E2E test"),
        impl.file("toolchain/compiler/cf_deploy/dev_server_e2e_test.tky", "Direct miniflare/workerd dev server HTTP and hot-reload E2E test"),
    ]
}

impl.Bind(ref.invariant("cloudflare_per_request_env_isolation")) {
    verified_by = [
        impl.file("toolchain/std/cloudflare/per_request_env_isolation.fsl", "FSL 5 per-request env isolation proof"),
        impl.file("toolchain/std/cloudflare/cloudflare_e2e_pbt_oracle_test.tky", "Cloudflare E2E PBT/oracle tests"),
        impl.file("toolchain/compiler/cf_deploy/dev_server_e2e_test.tky", "Direct miniflare/workerd dev server HTTP and hot-reload E2E test"),
    ]
}

# ---- Bindings: Host-boundary hot reload ----

impl.Bind(ref.component("std_hot_reload")) {
    owns = [
        impl.glob("toolchain/std/hot_reload/**", "Host-boundary hot-reload protocol, native loader, Web dev server, and tests"),
    ]
    code = [
        impl.file("toolchain/std/hot_reload/protocol.tky", "Pure Schema state handoff, LIFO @scope registry, SHA-1, HTTP/WS helpers"),
        impl.file("toolchain/std/hot_reload/host_native.tky", "Native .dylib/.so loader and built-in loopback HTTP/WS dev server"),
        impl.file("toolchain/std/hot_reload/host_wasm.tky", "Wasm-safe stubs for @hot_reload"),
        impl.file("toolchain/std/hot_reload/hot_reload_native.zig", "Zig dlopen/dlclose and loopback HTTP/WS native bridge"),
    ]
    verified_by = [
        impl.file("toolchain/std/hot_reload/hot_reload_test.tky", "Pure unit tests for Schema handoff, LIFO fold, and RFC 6455 vectors"),
        impl.file("toolchain/std/hot_reload/hot_reload_e2e_test.tky", "Native .dylib/.so and Web HTTP/WS hot-reload E2E tests"),
    ]
}

impl.Bind(ref.invariant("host_boundary_hot_reload_safety")) {
    verified_by = [
        impl.file("toolchain/std/hot_reload/hot_reload_test.tky", "Pure unit tests for Schema handoff, LIFO fold, and RFC 6455 vectors"),
        impl.file("toolchain/std/hot_reload/hot_reload_e2e_test.tky", "Native .dylib/.so and Web HTTP/WS hot-reload E2E tests"),
    ]
}

# ---- Bindings: JSON-RPC, LSP, and VS Code ----

impl.Bind(ref.component("std_lsp_vscode")) {
    owns = [
        impl.glob("toolchain/std/lsp/**", "Formal FSL 5 specs for JSON-RPC framing, LSP lifecycle, and VS Code Scope disposal"),
        impl.glob("toolchain/std/jsonrpc/std_jsonrpc_framing.fsl", "Formal FSL 5 JSON-RPC framing spec"),
        impl.glob("toolchain/std/vscode/**", "VS Code Effect v4 host bridge JS module"),
    ]
    code = [
        impl.file("toolchain/std/vscode/host_bridge.mjs", "VS Code Effect v4 Scope host bridge"),
        impl.file("toolchain/std/jsonrpc/framing.tky", "Content-Length JSON-RPC framing"),
        impl.file("toolchain/std/lsp/protocol.tky", "LSP protocol types and lifecycle"),
        impl.file("toolchain/std/vscode/scope.tky", "VS Code disposable Scope manager"),
    ]
    verified_by = [
        impl.file("toolchain/std/jsonrpc/std_jsonrpc_framing.fsl", "FSL 5 JSON-RPC framing proof"),
        impl.file("toolchain/std/lsp/std_lsp_lifecycle.fsl", "FSL 5 LSP lifecycle proof"),
        impl.file("toolchain/std/vscode/std_vscode_scope_disposal.fsl", "FSL 5 VS Code Scope disposal proof"),
        impl.file("toolchain/std/jsonrpc/lsp_vscode_conformance_test.tky", "jsonrpc contract tests"),
        impl.file("toolchain/std/lsp/lsp_vscode_conformance_test.tky", "lsp contract tests"),
        impl.file("toolchain/std/vscode/lsp_vscode_conformance_test.tky", "vscode contract tests"),
        impl.file("toolchain/std/jsonrpc/jsonrpc_test.tky", "@jsonrpc unit tests"),
        impl.file("toolchain/std/lsp/lsp_test.tky", "@lsp unit tests"),
        impl.file("toolchain/std/vscode/vscode_test.tky", "@vscode unit tests"),
    ]
}

impl.Bind(ref.invariant("lsp_vscode_scope_and_framing")) {
    verified_by = [
        impl.file("toolchain/std/jsonrpc/std_jsonrpc_framing.fsl", "FSL 5 JSON-RPC framing proof"),
        impl.file("toolchain/std/lsp/std_lsp_lifecycle.fsl", "FSL 5 LSP lifecycle proof"),
        impl.file("toolchain/std/vscode/std_vscode_scope_disposal.fsl", "FSL 5 VS Code Scope disposal proof"),
        impl.file("toolchain/std/jsonrpc/lsp_vscode_conformance_test.tky", "jsonrpc contract tests"),
        impl.file("toolchain/std/lsp/lsp_vscode_conformance_test.tky", "lsp contract tests"),
        impl.file("toolchain/std/vscode/lsp_vscode_conformance_test.tky", "vscode contract tests"),
    ]
}

# ---- Bindings: P1 Foundations ----

impl.Bind(ref.component("std_p1_foundations")) {
    owns = [
        impl.glob("toolchain/std/csv/std_csv_parser.fsl", "FSL 5 csv contract"),
        impl.glob("toolchain/std/toml/std_toml_parser.fsl", "FSL 5 toml contract"),
        impl.glob("toolchain/std/encoding/std_encoding_roundtrip.fsl", "Formal FSL 5 encoding round-trip spec"),
        impl.glob("toolchain/std/regex/std_regex_linear_nfa.fsl", "Formal FSL 5 linear NFA regex spec"),
        impl.glob("toolchain/std/url/std_url_normalization.fsl", "Formal FSL 5 URL normalization spec"),
        impl.glob("toolchain/std/binary/std_binary_bounds.fsl", "Formal FSL 5 binary bounds spec"),
        impl.glob("toolchain/std/compress/std_compress_frame_integrity.fsl", "Formal FSL 5 compression frame spec"),
        impl.glob("toolchain/std/crypto/std_crypto_mac_ed25519.fsl", "Formal FSL 5 crypto MAC/Ed25519 spec"),
        impl.glob("toolchain/std/crypto_backend/crypto_host.mjs", "Wasm JSPI crypto host bridge for std/crypto_backend"),
        impl.glob("toolchain/std/compress/compress_host.mjs", "Wasm JSPI compression host bridge for std/compress"),
        impl.glob("toolchain/std/compress/compress.wit", "Canonical WIT contract for tsukuyomi:compress@0.1.0 component plug"),
        impl.glob("toolchain/std/markdown/std_markdown_stream.fsl", "Formal FSL 5 Markdown stream spec"),
        impl.glob("toolchain/std/mime/std_mime_multipart.fsl", "Formal FSL 5 MIME multipart spec"),
        impl.glob("toolchain/std/xml/std_xml_stack.fsl", "Formal FSL 5 XML stack spec"),
        impl.glob("toolchain/std/yaml/std_yaml_anchors.fsl", "Formal FSL 5 YAML anchor spec"),
        impl.glob("toolchain/std/glob/std_glob_sandbox.fsl", "Formal FSL 5 glob sandbox spec"),
        impl.glob("toolchain/std/ip/std_ip_cidr.fsl", "Formal FSL 5 IP/CIDR spec"),
        impl.glob("toolchain/std/semver/std_semver_order.fsl", "Formal FSL 5 SemVer order spec"),
        impl.glob("toolchain/std/unicode/std_unicode_grapheme.fsl", "Formal FSL 5 Unicode grapheme spec"),
        impl.glob("toolchain/std/uuid/std_uuid_v1_v8.fsl", "Formal FSL 5 UUID v1-v8 spec"),
        impl.glob("toolchain/std/varint/std_varint_codec.fsl", "Formal FSL 5 varint codec spec"),
    ]
    verified_by = [
        impl.file("toolchain/std/csv/std_csv_parser.fsl", "FSL 5 csv contract"),
        impl.file("toolchain/std/toml/std_toml_parser.fsl", "FSL 5 toml contract"),
        impl.file("toolchain/std/encoding/std_encoding_roundtrip.fsl", "FSL 5 encoding round-trip proof"),
        impl.file("toolchain/std/regex/std_regex_linear_nfa.fsl", "FSL 5 linear NFA regex proof"),
        impl.file("toolchain/std/url/std_url_normalization.fsl", "FSL 5 URL normalization proof"),
        impl.file("toolchain/std/binary/std_binary_bounds.fsl", "FSL 5 binary decoder bounds proof"),
        impl.file("toolchain/std/compress/std_compress_frame_integrity.fsl", "FSL 5 compression frame integrity proof"),
        impl.file("toolchain/std/crypto/std_crypto_mac_ed25519.fsl", "FSL 5 crypto MAC/Ed25519 proof"),
        impl.file("toolchain/std/markdown/std_markdown_stream.fsl", "FSL 5 Markdown stream proof"),
        impl.file("toolchain/std/mime/std_mime_multipart.fsl", "FSL 5 MIME multipart proof"),
        impl.file("toolchain/std/xml/std_xml_stack.fsl", "FSL 5 XML stack proof"),
        impl.file("toolchain/std/yaml/std_yaml_anchors.fsl", "FSL 5 YAML anchor proof"),
        impl.file("toolchain/std/glob/std_glob_sandbox.fsl", "FSL 5 glob sandbox proof"),
        impl.file("toolchain/std/ip/std_ip_cidr.fsl", "FSL 5 IP/CIDR proof"),
        impl.file("toolchain/std/semver/std_semver_order.fsl", "FSL 5 SemVer order proof"),
        impl.file("toolchain/std/unicode/std_unicode_grapheme.fsl", "FSL 5 Unicode grapheme proof"),
        impl.file("toolchain/std/uuid/std_uuid_v1_v8.fsl", "FSL 5 UUID v1-v8 proof"),
        impl.file("toolchain/std/varint/std_varint_codec.fsl", "FSL 5 varint codec proof"),
        impl.file("toolchain/std/csv/p1a_conformance_test.tky", "csv contract tests"),
        impl.file("toolchain/std/toml/p1a_conformance_test.tky", "toml contract tests"),
        impl.file("toolchain/std/encoding/p1a_conformance_test.tky", "encoding conformance tests"),
        impl.file("toolchain/std/regex/p1a_conformance_test.tky", "regex conformance tests"),
        impl.file("toolchain/std/url/p1a_conformance_test.tky", "url conformance tests"),
        impl.file("toolchain/std/binary/p1b_conformance_test.tky", "P1-B binary conformance tests"),
        impl.file("toolchain/std/compress/p1b_conformance_test.tky", "P1-B compress conformance tests"),
        impl.file("toolchain/std/crypto/p1b_conformance_test.tky", "P1-B crypto conformance tests"),
        impl.file("toolchain/std/crypto/p1b_conformance_e2e_test.tky", "E2E coverage for P1-B conformance tests"),
        impl.file("toolchain/std/markdown/markdown_mime_conformance_test.tky", "P1-C Markdown/MIME conformance tests"),
        impl.file("toolchain/std/mime/markdown_mime_conformance_test.tky", "mime conformance tests"),
        impl.file("toolchain/std/yaml/yaml_xml_conformance_test.tky", "P1-C YAML/XML conformance tests"),
        impl.file("toolchain/std/xml/yaml_xml_conformance_test.tky", "xml conformance tests"),
        impl.file("toolchain/std/glob/glob_semver_ip_conformance_test.tky", "P1-D Glob/SemVer/IP conformance tests"),
        impl.file("toolchain/std/ip/glob_semver_ip_conformance_test.tky", "ip conformance tests"),
        impl.file("toolchain/std/semver/glob_semver_ip_conformance_test.tky", "semver conformance tests"),
        impl.file("toolchain/std/uuid/uuid_unicode_varint_conformance_test.tky", "P1-D UUID/Unicode/Varint conformance tests"),
        impl.file("toolchain/std/unicode/uuid_unicode_varint_conformance_test.tky", "unicode conformance tests"),
        impl.file("toolchain/std/varint/uuid_unicode_varint_conformance_test.tky", "varint conformance tests"),
        impl.file("toolchain/std/uuid/uuid_unicode_varint_conformance_e2e_test.tky", "E2E coverage for P1-D UUID/Unicode/Varint conformance tests"),
        impl.file("toolchain/std/csv/csv_test.tky", "@csv unit tests"),
        impl.file("toolchain/std/toml/toml_test.tky", "@toml unit tests"),
        impl.file("toolchain/std/encoding/encoding_test.tky", "@encoding unit tests"),
        impl.file("toolchain/std/regex/regex_test.tky", "@regex unit tests"),
        impl.file("toolchain/std/url/url_test.tky", "@url unit tests"),
        impl.file("toolchain/std/binary/binary_test.tky", "@binary unit tests"),
        impl.file("toolchain/std/compress/compress_test.tky", "@compress unit tests"),
        impl.file("toolchain/std/compress/compress_e2e_test.tky", "E2E coverage for @compress unit tests"),
        impl.file("toolchain/std/crypto/crypto_test.tky", "@crypto unit tests"),
        impl.file("toolchain/std/crypto/crypto_e2e_test.tky", "E2E coverage for @crypto unit tests"),
        impl.file("toolchain/std/uuid/uuid_test.tky", "@uuid unit tests"),
        impl.file("toolchain/std/uuid/uuid_e2e_test.tky", "E2E coverage for @uuid unit tests"),
    ]
}

impl.Bind(ref.invariant("std_p1a_p1b_parsing_and_crypto_safety")) {
    verified_by = [
        impl.file("toolchain/std/csv/std_csv_parser.fsl", "FSL 5 csv contract"),
        impl.file("toolchain/std/toml/std_toml_parser.fsl", "FSL 5 toml contract"),
        impl.file("toolchain/std/encoding/std_encoding_roundtrip.fsl", "FSL 5 encoding round-trip proof"),
        impl.file("toolchain/std/regex/std_regex_linear_nfa.fsl", "FSL 5 linear NFA regex proof"),
        impl.file("toolchain/std/url/std_url_normalization.fsl", "FSL 5 URL normalization proof"),
        impl.file("toolchain/std/binary/std_binary_bounds.fsl", "FSL 5 binary decoder bounds proof"),
        impl.file("toolchain/std/compress/std_compress_frame_integrity.fsl", "FSL 5 compression frame integrity proof"),
        impl.file("toolchain/std/crypto/std_crypto_mac_ed25519.fsl", "FSL 5 crypto MAC/Ed25519 proof"),
        impl.file("toolchain/std/csv/p1a_conformance_test.tky", "csv contract tests"),
        impl.file("toolchain/std/toml/p1a_conformance_test.tky", "toml contract tests"),
        impl.file("toolchain/std/encoding/p1a_conformance_test.tky", "encoding conformance tests"),
        impl.file("toolchain/std/regex/p1a_conformance_test.tky", "regex conformance tests"),
        impl.file("toolchain/std/url/p1a_conformance_test.tky", "url conformance tests"),
        impl.file("toolchain/std/binary/p1b_conformance_test.tky", "P1-B binary conformance tests"),
        impl.file("toolchain/std/compress/p1b_conformance_test.tky", "P1-B compress conformance tests"),
        impl.file("toolchain/std/crypto/p1b_conformance_test.tky", "P1-B crypto conformance tests"),
        impl.file("toolchain/std/crypto/p1b_conformance_e2e_test.tky", "E2E coverage for P1-B conformance tests"),
    ]
}

impl.Bind(ref.invariant("std_p1c_p1d_formats_and_sandbox_safety")) {
    verified_by = [
        impl.file("toolchain/std/markdown/std_markdown_stream.fsl", "FSL 5 Markdown stream proof"),
        impl.file("toolchain/std/mime/std_mime_multipart.fsl", "FSL 5 MIME multipart proof"),
        impl.file("toolchain/std/xml/std_xml_stack.fsl", "FSL 5 XML stack proof"),
        impl.file("toolchain/std/yaml/std_yaml_anchors.fsl", "FSL 5 YAML anchor proof"),
        impl.file("toolchain/std/glob/std_glob_sandbox.fsl", "FSL 5 glob sandbox proof"),
        impl.file("toolchain/std/ip/std_ip_cidr.fsl", "FSL 5 IP/CIDR proof"),
        impl.file("toolchain/std/semver/std_semver_order.fsl", "FSL 5 SemVer order proof"),
        impl.file("toolchain/std/unicode/std_unicode_grapheme.fsl", "FSL 5 Unicode grapheme proof"),
        impl.file("toolchain/std/uuid/std_uuid_v1_v8.fsl", "FSL 5 UUID v1-v8 proof"),
        impl.file("toolchain/std/varint/std_varint_codec.fsl", "FSL 5 varint codec proof"),
        impl.file("toolchain/std/markdown/markdown_mime_conformance_test.tky", "P1-C Markdown/MIME conformance tests"),
        impl.file("toolchain/std/mime/markdown_mime_conformance_test.tky", "mime conformance tests"),
        impl.file("toolchain/std/yaml/yaml_xml_conformance_test.tky", "P1-C YAML/XML conformance tests"),
        impl.file("toolchain/std/xml/yaml_xml_conformance_test.tky", "xml conformance tests"),
        impl.file("toolchain/std/glob/glob_semver_ip_conformance_test.tky", "P1-D Glob/SemVer/IP conformance tests"),
        impl.file("toolchain/std/ip/glob_semver_ip_conformance_test.tky", "ip conformance tests"),
        impl.file("toolchain/std/semver/glob_semver_ip_conformance_test.tky", "semver conformance tests"),
        impl.file("toolchain/std/uuid/uuid_unicode_varint_conformance_test.tky", "P1-D UUID/Unicode/Varint conformance tests"),
        impl.file("toolchain/std/unicode/uuid_unicode_varint_conformance_test.tky", "unicode conformance tests"),
        impl.file("toolchain/std/varint/uuid_unicode_varint_conformance_test.tky", "varint conformance tests"),
        impl.file("toolchain/std/uuid/uuid_unicode_varint_conformance_e2e_test.tky", "E2E coverage for P1-D UUID/Unicode/Varint conformance tests"),
    ]
}

# ---- Bindings: P2 Services ----

impl.Bind(ref.component("std_p2_services")) {
    owns = [
        impl.glob("toolchain/std/http/typed*.tky", "Typed HTTP endpoints, projections and round trips"),
        impl.glob("toolchain/std/http/router_client.tky", "In-memory HTTP client adapter"),
        impl.glob("toolchain/std/rpc/client_transport*.tky", "Platform HTTP transport and RPC round trips"),
        impl.glob("toolchain/std/http/ssg*.tky", "Static rendering through the HTTP router"),
        impl.glob("toolchain/std/http_native/**", "Native rustls/reqwest HTTP client, ntex loopback server, and TLS proxy transports"),
        impl.glob("toolchain/std/platform_wasm/http_host.mjs", "Wasm JSPI HTTP fetch host bridge for std/platform_wasm"),
        impl.glob("toolchain/std/http/std_http_router_middleware.fsl", "Formal FSL 5 HTTP router middleware spec"),
        impl.glob("toolchain/std/metrics/std_metrics_registry.fsl", "Formal FSL 5 metrics registry spec"),
        impl.glob("toolchain/std/otel/std_otel_span_scope.fsl", "Formal FSL 5 OTEL span Scope spec"),
        impl.glob("toolchain/std/rpc/std_rpc_protocol_stream.fsl", "Formal FSL 5 RPC protocol stream spec"),
        impl.glob("toolchain/std/graph/std_graph_topo_rbt.fsl", "Formal FSL 5 graph topo/RBT spec"),
        impl.glob("toolchain/std/i18n/std_i18n_bcp47_plural.fsl", "Formal FSL 5 i18n BCP47 plural spec"),
        impl.glob("toolchain/std/num/std_num_decimal_rational.fsl", "Formal FSL 5 decimal/rational math spec"),
        impl.glob("toolchain/std/parser/std_parser_chunk_attempt.fsl", "Formal FSL 5 chunk parser attempt spec"),
        impl.glob("toolchain/std/cred/cred_jwt_verification.fsl", "Formal FSL 5 JWT verification spec"),
        impl.glob("toolchain/std/datetime/cron_schedule_monotonicity.fsl", "Formal FSL 5 cron monotonicity spec"),
        impl.glob("toolchain/std/resilience/resilience_schedule_semaphore.fsl", "Formal FSL 5 semaphore spec"),
        impl.glob("toolchain/std/cache/weighted_cache_lru_ttl.fsl", "Formal FSL 5 weighted cache LRU/TTL spec"),
        impl.glob("toolchain/std/http_native/http_client_security_guard.fsl", "Formal FSL 5 HTTP/TLS client security guard spec"),
        impl.glob("toolchain/std/http/http2_frame_dos_guard.fsl", "Formal FSL 5 HTTP/2 DoS guard spec"),
        impl.glob("toolchain/std/http/std_http_websocket.fsl", "Formal FSL 5 RFC 6455 WebSocket lifecycle spec"),
        impl.glob("toolchain/std/http/std_http_conditional_cache.fsl", "Formal FSL 5 HTTP conditional cache and compression spec"),
        impl.glob("toolchain/std/http/std_http_security_pipeline.fsl", "Formal FSL 5 HTTP security gate pipeline spec"),
    ]
    verified_by = [
        impl.file("toolchain/std/http/std_http_router_middleware.fsl", "FSL 5 HTTP router middleware proof"),
        impl.file("toolchain/std/metrics/std_metrics_registry.fsl", "FSL 5 metrics registry proof"),
        impl.file("toolchain/std/otel/std_otel_span_scope.fsl", "FSL 5 OTEL span Scope proof"),
        impl.file("toolchain/std/rpc/std_rpc_protocol_stream.fsl", "FSL 5 RPC protocol stream proof"),
        impl.file("toolchain/std/graph/std_graph_topo_rbt.fsl", "FSL 5 graph topo/RBT proof"),
        impl.file("toolchain/std/i18n/std_i18n_bcp47_plural.fsl", "FSL 5 i18n BCP47 plural proof"),
        impl.file("toolchain/std/num/std_num_decimal_rational.fsl", "FSL 5 decimal/rational math proof"),
        impl.file("toolchain/std/parser/std_parser_chunk_attempt.fsl", "FSL 5 chunk parser attempt proof"),
        impl.file("toolchain/std/cred/cred_jwt_verification.fsl", "FSL 5 JWT verification proof"),
        impl.file("toolchain/std/datetime/cron_schedule_monotonicity.fsl", "FSL 5 cron schedule monotonicity proof"),
        impl.file("toolchain/std/resilience/resilience_schedule_semaphore.fsl", "FSL 5 resilience semaphore proof"),
        impl.file("toolchain/std/cache/weighted_cache_lru_ttl.fsl", "FSL 5 weighted cache LRU/TTL proof"),
        impl.file("toolchain/std/rpc/p2a_pbt_oracle_test.tky", "rpc contract tests"),
        impl.file("toolchain/std/integration/rpc_telemetry_test.tky", "integration contract tests"),
        impl.file("toolchain/std/metrics/registry_model_test.tky", "metrics contract tests"),
        impl.file("toolchain/std/metrics/schema_property_test.tky", "metrics contract tests"),
        impl.file("toolchain/std/otel/schema_property_test.tky", "otel contract tests"),
        impl.file("toolchain/std/metrics/p2a_pbt_oracle_test.tky", "metrics conformance tests"),
        impl.file("toolchain/std/oracle/p2a_pbt_oracle_test.tky", "oracle conformance tests"),
        impl.file("toolchain/std/otel/p2a_pbt_oracle_test.tky", "otel conformance tests"),
        impl.file("toolchain/std/i18n/p2b_pbt_oracle_test.tky", "i18n contract tests"),
        impl.file("toolchain/std/integration/parser_locale_test.tky", "integration contract tests"),
        impl.file("toolchain/std/parser/chunk_property_test.tky", "parser contract tests"),
        impl.file("toolchain/std/graph/p2b_pbt_oracle_test.tky", "graph conformance tests"),
        impl.file("toolchain/std/num/p2b_pbt_oracle_test.tky", "num conformance tests"),
        impl.file("toolchain/std/resilience/p2c_compat_test.tky", "P2-C integration tests"),
        impl.file("toolchain/std/resilience/p2c_pbt_oracle_test.tky", "P2-C PBT/oracle tests"),
        impl.file("toolchain/std/config/p2c_pbt_oracle_test.tky", "config conformance tests"),
        impl.file("toolchain/std/datetime/p2c_pbt_oracle_test.tky", "datetime conformance tests"),
        impl.file("toolchain/std/oracle/p2c_pbt_oracle_test.tky", "oracle conformance tests"),
        impl.file("toolchain/std/random/p2c_pbt_oracle_test.tky", "random conformance tests"),
        impl.file("toolchain/std/http/ssg_test.tky", "HTTP route enumeration and deterministic export"),
        impl.file("toolchain/std/http/ssg_e2e_test.tky", "E2E coverage for HTTP route enumeration and deterministic export"),
        impl.file("toolchain/std/http_native/transport_e2e_test.tky", "E2E coverage for Native TLS loopback and proxy behavior"),
        impl.file("toolchain/std/http/http_server_test.tky", "@http unit tests"),
        impl.file("toolchain/std/http/typed_api_test.tky", "@http typed endpoint and OpenAPI tests"),
        impl.file("toolchain/std/http/http_security_test.tky", "@http security and JWT/JWKS tests"),
        impl.file("toolchain/std/http/http_perf_ops_test.tky", "@http performance and ops middleware tests"),
        impl.file("toolchain/std/http/http_helpers_test.tky", "@http HTTP helper module tests"),
        impl.file("toolchain/std/http/std_http_websocket.fsl", "FSL 5 WebSocket lifecycle proof"),
        impl.file("toolchain/std/http/std_http_conditional_cache.fsl", "FSL 5 HTTP conditional cache proof"),
        impl.file("toolchain/std/http/std_http_security_pipeline.fsl", "FSL 5 HTTP security gate pipeline proof"),
        impl.file("toolchain/std/metrics/metrics_test.tky", "@metrics unit tests"),
        impl.file("toolchain/std/otel/otel_test.tky", "@otel unit tests"),
        impl.file("toolchain/std/rpc/rpc_test.tky", "@rpc unit tests"),
        impl.file("toolchain/std/rpc/client_transport_test.tky", "@rpc HttpClientRpcTransportLayer tests"),
        impl.file("toolchain/std/graph/graph_test.tky", "@graph unit tests"),
        impl.file("toolchain/std/i18n/i18n_test.tky", "@i18n unit tests"),
        impl.file("toolchain/std/num/num_test.tky", "@num unit tests"),
        impl.file("toolchain/std/num/complex_test.tky", "@num generic Complex unit tests"),
        impl.file("toolchain/std/parser/parser_test.tky", "@parser unit tests"),
        impl.file("toolchain/std/cred/cred_test.tky", "@cred unit tests"),
        impl.file("toolchain/std/cred/cred_e2e_test.tky", "E2E coverage for @cred unit tests"),
        impl.file("toolchain/std/datetime/datetime_test.tky", "@datetime unit tests"),
        impl.file("toolchain/std/http_native/http_client_security_guard.fsl", "FSL 5 HTTP/TLS client security guard proof"),
        impl.file("toolchain/std/http/http2_frame_dos_guard.fsl", "FSL 5 HTTP/2 DoS guard proof"),
        impl.file("toolchain/std/http_native/loopback_router_integration_e2e_test.tky", "HTTP/TLS and loopback server integration tests"),
        impl.file("toolchain/std/http_native/http_tls_integration_e2e_test.tky", "http_native conformance tests"),
        impl.file("toolchain/std/http_native/fullstack_e2e_test.tky", "Typed endpoint and RPC loopback E2E tests"),
        impl.file("toolchain/std/platform_native/http_tls_integration_e2e_test.tky", "platform_native conformance tests"),
        impl.file("toolchain/std/bridges/tky-tls-bridge/src/lib.rs", "rustls + HTTP/2 bridge tests"),
        impl.file("toolchain/std/http_native/http_tls_test.tky", "@http_native unit tests"),
        impl.file("toolchain/std/http_native/http_tls_e2e_test.tky", "E2E coverage for @http_native unit tests"),
    ]
}

impl.Bind(ref.invariant("std_p2a_p2b_service_and_algorithm_contracts")) {
    verified_by = [
        impl.file("toolchain/std/http/std_http_router_middleware.fsl", "FSL 5 HTTP router middleware proof"),
        impl.file("toolchain/std/metrics/std_metrics_registry.fsl", "FSL 5 metrics registry proof"),
        impl.file("toolchain/std/otel/std_otel_span_scope.fsl", "FSL 5 OTEL span Scope proof"),
        impl.file("toolchain/std/rpc/std_rpc_protocol_stream.fsl", "FSL 5 RPC protocol stream proof"),
        impl.file("toolchain/std/graph/std_graph_topo_rbt.fsl", "FSL 5 graph topo/RBT proof"),
        impl.file("toolchain/std/i18n/std_i18n_bcp47_plural.fsl", "FSL 5 i18n BCP47 plural proof"),
        impl.file("toolchain/std/num/std_num_decimal_rational.fsl", "FSL 5 decimal/rational math proof"),
        impl.file("toolchain/std/parser/std_parser_chunk_attempt.fsl", "FSL 5 chunk parser attempt proof"),
        impl.file("toolchain/std/rpc/p2a_pbt_oracle_test.tky", "rpc contract tests"),
        impl.file("toolchain/std/integration/rpc_telemetry_test.tky", "integration contract tests"),
        impl.file("toolchain/std/metrics/registry_model_test.tky", "metrics contract tests"),
        impl.file("toolchain/std/metrics/schema_property_test.tky", "metrics contract tests"),
        impl.file("toolchain/std/otel/schema_property_test.tky", "otel contract tests"),
        impl.file("toolchain/std/metrics/p2a_pbt_oracle_test.tky", "metrics conformance tests"),
        impl.file("toolchain/std/oracle/p2a_pbt_oracle_test.tky", "oracle conformance tests"),
        impl.file("toolchain/std/otel/p2a_pbt_oracle_test.tky", "otel conformance tests"),
        impl.file("toolchain/std/i18n/p2b_pbt_oracle_test.tky", "i18n contract tests"),
        impl.file("toolchain/std/integration/parser_locale_test.tky", "integration contract tests"),
        impl.file("toolchain/std/parser/chunk_property_test.tky", "parser contract tests"),
        impl.file("toolchain/std/graph/p2b_pbt_oracle_test.tky", "graph conformance tests"),
        impl.file("toolchain/std/num/p2b_pbt_oracle_test.tky", "num conformance tests"),
        impl.file("toolchain/std/num/complex_test.tky", "@num generic Complex unit tests"),
    ]
}

impl.Bind(ref.invariant("std_p2c_cred_and_core_security")) {
    verified_by = [
        impl.file("toolchain/std/cred/cred_jwt_verification.fsl", "FSL 5 JWT verification proof"),
        impl.file("toolchain/std/datetime/cron_schedule_monotonicity.fsl", "FSL 5 cron schedule monotonicity proof"),
        impl.file("toolchain/std/resilience/resilience_schedule_semaphore.fsl", "FSL 5 resilience semaphore proof"),
        impl.file("toolchain/std/cache/weighted_cache_lru_ttl.fsl", "FSL 5 weighted cache LRU/TTL proof"),
        impl.file("toolchain/std/resilience/p2c_compat_test.tky", "P2-C integration tests"),
        impl.file("toolchain/std/resilience/p2c_pbt_oracle_test.tky", "P2-C PBT/oracle tests"),
        impl.file("toolchain/std/config/p2c_pbt_oracle_test.tky", "config conformance tests"),
        impl.file("toolchain/std/datetime/p2c_pbt_oracle_test.tky", "datetime conformance tests"),
        impl.file("toolchain/std/oracle/p2c_pbt_oracle_test.tky", "oracle conformance tests"),
        impl.file("toolchain/std/random/p2c_pbt_oracle_test.tky", "random conformance tests"),
    ]
}

impl.Bind(ref.invariant("std_http_tls_security_and_h2_dos_guards")) {
    verified_by = [
        impl.file("toolchain/std/http_native/http_client_security_guard.fsl", "FSL 5 HTTP/TLS client security guard proof"),
        impl.file("toolchain/std/http/http2_frame_dos_guard.fsl", "FSL 5 HTTP/2 DoS guard proof"),
        impl.file("toolchain/std/http_native/loopback_router_integration_e2e_test.tky", "HTTP/TLS and loopback server integration tests"),
        impl.file("toolchain/std/http_native/http_tls_integration_e2e_test.tky", "http_native conformance tests"),
        impl.file("toolchain/std/platform_native/http_tls_integration_e2e_test.tky", "platform_native conformance tests"),
        impl.file("toolchain/std/bridges/tky-tls-bridge/src/lib.rs", "rustls + HTTP/2 bridge tests"),
        impl.file("toolchain/std/http_native/http_tls_test.tky", "@http_native unit tests"),
        impl.file("toolchain/std/http_native/http_tls_e2e_test.tky", "E2E coverage for @http_native unit tests"),
    ]
}

# ---- Bindings: P3 Archives & Protocols ----

impl.Bind(ref.component("std_p3_protocols_and_archives")) {
    owns = [
        impl.glob("toolchain/std/math/stats/infer.tky", "Pure Array F64 robust and non-parametric statistics (median, quantile, IQR, MAD, Hodges-Lehmann, erfc, normalCdf, MWU)"),
        impl.glob("toolchain/std/archive/archive_tar_zip_roundtrip_traversal_guard.fsl", "Formal FSL 5 archive traversal guard spec"),
        impl.glob("toolchain/std/deque/deque_fifo_lifo_invariants.fsl", "Formal FSL 5 Deque FIFO/LIFO spec"),
        impl.glob("toolchain/std/heap/heap_priority_order.fsl", "Formal FSL 5 Heap priority order spec"),
        impl.glob("toolchain/std/mcp/mcp_session_capability_lifecycle.fsl", "Formal FSL 5 MCP session capability spec"),
        impl.glob("toolchain/std/proto/proto_wire_roundtrip.fsl", "Formal FSL 5 Protobuf wire round-trip spec"),
    ]
    verified_by = [
        impl.file("toolchain/std/archive/archive_tar_zip_roundtrip_traversal_guard.fsl", "FSL 5 archive traversal guard proof"),
        impl.file("toolchain/std/deque/deque_fifo_lifo_invariants.fsl", "FSL 5 Deque FIFO/LIFO proof"),
        impl.file("toolchain/std/heap/heap_priority_order.fsl", "FSL 5 Heap priority order proof"),
        impl.file("toolchain/std/mcp/mcp_session_capability_lifecycle.fsl", "FSL 5 MCP session capability lifecycle proof"),
        impl.file("toolchain/std/proto/proto_wire_roundtrip.fsl", "FSL 5 Protobuf wire round-trip proof"),
        impl.file("toolchain/std/archive/p3a_pbt_oracle_test.tky", "P3-A PBT/oracle tests"),
        impl.file("toolchain/std/deque/p3a_pbt_oracle_test.tky", "deque conformance tests"),
        impl.file("toolchain/std/heap/p3a_pbt_oracle_test.tky", "heap conformance tests"),
        impl.file("toolchain/std/math/p3a_pbt_oracle_test.tky", "math conformance tests"),
        impl.file("toolchain/std/math/spatial/spatial_test.tky", "@spatial vector unit tests"),
        impl.file("toolchain/std/math/spatial/spatial_pbt_test.tky", "@spatial vector PBT tests"),
        impl.file("toolchain/std/math/stats/stats_test.tky", "@stats descriptive statistics tests"),
        impl.file("toolchain/std/math/stats/infer_test.tky", "@stats robust and Mann-Whitney U inference tests"),
        impl.file("toolchain/std/mcp/p3b_pbt_oracle_test.tky", "mcp contract tests"),
        impl.file("toolchain/std/integration/proto_mcp_session_test.tky", "integration contract tests"),
        impl.file("toolchain/std/proto/field_refinement_test.tky", "proto contract tests"),
        impl.file("toolchain/std/oracle/p3b_pbt_oracle_test.tky", "oracle conformance tests"),
        impl.file("toolchain/std/proto/p3b_pbt_oracle_test.tky", "proto conformance tests"),
        impl.file("toolchain/std/heap/heap_test.tky", "@heap unit tests"),
        impl.file("toolchain/std/mcp/mcp_test.tky", "@mcp unit tests"),
        impl.file("toolchain/std/proto/proto_test.tky", "@proto unit tests"),
    ]
}

impl.Bind(ref.invariant("std_p3_archive_proto_mcp_safety")) {
    verified_by = [
        impl.file("toolchain/std/archive/archive_tar_zip_roundtrip_traversal_guard.fsl", "FSL 5 archive traversal guard proof"),
        impl.file("toolchain/std/deque/deque_fifo_lifo_invariants.fsl", "FSL 5 Deque FIFO/LIFO proof"),
        impl.file("toolchain/std/heap/heap_priority_order.fsl", "FSL 5 Heap priority order proof"),
        impl.file("toolchain/std/mcp/mcp_session_capability_lifecycle.fsl", "FSL 5 MCP session capability lifecycle proof"),
        impl.file("toolchain/std/proto/proto_wire_roundtrip.fsl", "FSL 5 Protobuf wire round-trip proof"),
        impl.file("toolchain/std/archive/p3a_pbt_oracle_test.tky", "P3-A PBT/oracle tests"),
        impl.file("toolchain/std/deque/p3a_pbt_oracle_test.tky", "deque conformance tests"),
        impl.file("toolchain/std/heap/p3a_pbt_oracle_test.tky", "heap conformance tests"),
        impl.file("toolchain/std/math/p3a_pbt_oracle_test.tky", "math conformance tests"),
        impl.file("toolchain/std/math/spatial/spatial_test.tky", "@spatial vector unit tests"),
        impl.file("toolchain/std/math/spatial/spatial_pbt_test.tky", "@spatial vector PBT tests"),
        impl.file("toolchain/std/math/stats/stats_test.tky", "@stats descriptive statistics tests"),
        impl.file("toolchain/std/math/stats/infer_test.tky", "@stats robust and Mann-Whitney U inference tests"),
        impl.file("toolchain/std/mcp/p3b_pbt_oracle_test.tky", "mcp contract tests"),
        impl.file("toolchain/std/integration/proto_mcp_session_test.tky", "integration contract tests"),
        impl.file("toolchain/std/proto/field_refinement_test.tky", "proto contract tests"),
        impl.file("toolchain/std/oracle/p3b_pbt_oracle_test.tky", "oracle conformance tests"),
        impl.file("toolchain/std/proto/p3b_pbt_oracle_test.tky", "proto conformance tests"),
    ]
}

# ---- Bindings: CLI Foundation ----

impl.Bind(ref.component("std_cli_foundation")) {
    owns = [
        impl.glob("toolchain/std/bytes/std_bytes_simd_search.fsl", "Formal FSL 5 SIMD byte search spec"),
        impl.glob("toolchain/std/fs_walk/std_fs_ignore_walk.fsl", "Formal FSL 5 gitignore walk spec"),
        impl.glob("toolchain/std/json/std_json_utf8_ndjson.fsl", "Formal FSL 5 UTF-8/NDJSON spec"),
        impl.glob("toolchain/std/term/std_term_color_policy.fsl", "Formal FSL 5 term color policy spec"),
    ]
    code = [
        impl.file("toolchain/std/bytes/bytes.tky", "Portable SIMD and unrolled byte/string scanner with zero-alloc line/field ranges"),
        impl.file("toolchain/std/term/term.tky", "Effect-native Terminal capability, ANSI SGR helpers, size formatters, and bar renderer"),
        impl.file("toolchain/std/fs_walk/fs_walk.tky", "Effect-native FsMetadata capability, gitignore stack, InodeSet, and parallel directory walker"),
        impl.file("toolchain/std/json/json.tky", "Backward-compatible JsonValue AST, RFC 8259 UTF-8 surrogate-pair decoder, and pretty printer"),
        impl.file("toolchain/std/json/doc.tky", "Order- and float-lexeme-preserving JsonDoc, NDJSON, multi-doc, and stream adapter"),
        impl.file("toolchain/std/json/pointer.tky", "RFC 6901 JSON Pointer escaping, formatting, parsing, and schema-path conversion"),
        impl.file("toolchain/std/json/lens.tky", "Typed JSON path traversal, 3-state optional/nullable/nullish presence, and cycle-free custom codec adapters"),
        impl.file("toolchain/std/json/builder.tky", "Persistent non-destructive atomic JsonBuilder with RFC 6901 conflict reporting"),
        impl.file("toolchain/std/json/validate.tky", "Aggregate check-only JSON validation preserving all failures in input order"),
        impl.file("toolchain/std/num/float64.tky", "Exact IEEE-754 binary64 parsing, safe i64 arithmetic, Dragon4 shortest round-trip formatting, and printf"),
        impl.file("toolchain/std/str/tky.pkg", "std/str package manifest"),
        impl.file("toolchain/std/str/str.tky", "Pure .tky Bucket P1a string algorithms built on Zig microkernel byte primitives"),
        impl.file("toolchain/std/str/README.md", "std/str API summary and Bucket P1b hold notes"),
        impl.file("toolchain/std/mutable_buffer/tky.pkg", "std/mutable_buffer package manifest"),
        impl.file("toolchain/std/mutable_buffer/mutable_buffer.tky", "Pure .tky Bucket P1a MutableBuffer algorithms built on Zig microkernel byte primitives"),
        impl.file("toolchain/std/mutable_buffer/README.md", "std/mutable_buffer API summary and Bucket P1b hold notes"),
    ]
    verified_by = [
        impl.file("toolchain/std/bytes/std_bytes_simd_search.fsl", "FSL 5 SIMD byte search and 8192-byte NUL prefix cap proof"),
        impl.file("toolchain/std/fs_walk/std_fs_ignore_walk.fsl", "FSL 5 hierarchical gitignore, symlink guard, and inode dedup proof"),
        impl.file("toolchain/std/json/std_json_utf8_ndjson.fsl", "FSL 5 UTF-8 surrogate-pair decoder and NDJSON carry framing proof"),
        impl.file("toolchain/std/term/std_term_color_policy.fsl", "FSL 5 terminal color policy lattice and ANSI gating proof"),
        impl.file("toolchain/std/cli/cli_foundation_pbt_test.tky", "cli contract tests"),
        impl.file("toolchain/std/bytes/foundation_test.tky", "bytes contract tests"),
        impl.file("toolchain/std/regex/foundation_test.tky", "regex contract tests"),
        impl.file("toolchain/std/compress/foundation_test.tky", "compress contract tests"),
        impl.file("toolchain/std/bytes/cli_foundation_pbt_test.tky", "bytes conformance tests"),
        impl.file("toolchain/std/json/cli_foundation_pbt_test.tky", "json conformance tests"),
        impl.file("toolchain/std/num/cli_foundation_pbt_test.tky", "num conformance tests"),
        impl.file("toolchain/std/bytes/derived_schema_test.tky", "bytes contract tests"),
        impl.file("toolchain/std/term/derived_schema_test.tky", "term contract tests"),
        impl.file("toolchain/std/fs_walk/derived_schema_test.tky", "fs_walk contract tests"),
        impl.file("toolchain/std/term/cli_foundation_pbt_test.tky", "term conformance tests"),
        impl.file("toolchain/std/fs_walk/cli_foundation_pbt_e2e_test.tky", "fs_walk conformance tests"),
        impl.file("toolchain/std/bytes/bytes_test.tky", "@bytes unit tests"),
        impl.file("toolchain/std/term/term_test.tky", "@term blackbox unit tests"),
        impl.file("toolchain/std/term/term_e2e_test.tky", "E2E coverage for @term blackbox unit tests"),
        impl.file("toolchain/std/term/term_wbtest.tky", "@term whitebox MockTerminalLayer DI tests"),
        impl.file("toolchain/std/fs_walk/fs_walk_test.tky", "@fs_walk blackbox unit tests"),
        impl.file("toolchain/std/fs_walk/fs_walk_e2e_test.tky", "E2E coverage for @fs_walk blackbox unit tests"),
        impl.file("toolchain/std/fs_walk/fs_walk_wbtest.tky", "@fs_walk whitebox MockFsMetadataLayer, gitignore, symlink, and parallel walk tests"),
        impl.file("toolchain/std/fs_walk/fs_walk_e2e_wbtest.tky", "E2E coverage for @fs_walk whitebox MockFsMetadataLayer, gitignore, symlink, and parallel walk tests"),
        impl.file("toolchain/std/json/json_test.tky", "@json UTF-8 surrogate, pretty-print, JsonDoc, and NDJSON unit tests"),
        impl.file("toolchain/std/json/json_eq_regression_test.tky", "@json order-independent JsonValue, JObject, nested JArray, and transitive equality regression tests"),
        impl.file("toolchain/std/json/lens_test.tky", "@json RFC 6901 pointer, typed lens, 3-state presence, atomic JsonBuilder, and aggregate validate tests"),
        impl.file("toolchain/std/str/str_wbtest.tky", "Whitebox differential parity and 0-leak tests for pure .tky std/str"),
        impl.file("toolchain/std/mutable_buffer/mutable_buffer_test.tky", "Blackbox differential parity and 0-leak tests for pure .tky std/mutable_buffer"),
        impl.file("toolchain/std/mutable_buffer/mutable_buffer_wbtest.tky", "Whitebox boundary checks for pure .tky std/mutable_buffer"),
    ]
}

impl.Bind(ref.invariant("std_cli_foundation_contracts")) {
    verified_by = [
        impl.file("toolchain/std/bytes/std_bytes_simd_search.fsl", "FSL 5 SIMD byte search proof"),
        impl.file("toolchain/std/fs_walk/std_fs_ignore_walk.fsl", "FSL 5 gitignore walk proof"),
        impl.file("toolchain/std/json/std_json_utf8_ndjson.fsl", "FSL 5 UTF-8/NDJSON proof"),
        impl.file("toolchain/std/term/std_term_color_policy.fsl", "FSL 5 term color policy proof"),
        impl.file("toolchain/std/cli/cli_foundation_pbt_test.tky", "cli contract tests"),
        impl.file("toolchain/std/bytes/foundation_test.tky", "bytes contract tests"),
        impl.file("toolchain/std/regex/foundation_test.tky", "regex contract tests"),
        impl.file("toolchain/std/compress/foundation_test.tky", "compress contract tests"),
        impl.file("toolchain/std/bytes/cli_foundation_pbt_test.tky", "bytes conformance tests"),
        impl.file("toolchain/std/json/cli_foundation_pbt_test.tky", "json conformance tests"),
        impl.file("toolchain/std/json/lens_test.tky", "@json RFC 6901 pointer, typed lens, 3-state presence, atomic JsonBuilder, and aggregate validate tests"),
        impl.file("toolchain/std/str/str_wbtest.tky", "Whitebox differential parity and 0-leak tests for pure .tky std/str"),
        impl.file("toolchain/std/mutable_buffer/mutable_buffer_test.tky", "Blackbox differential parity and 0-leak tests for pure .tky std/mutable_buffer"),
        impl.file("toolchain/std/mutable_buffer/mutable_buffer_wbtest.tky", "Whitebox boundary checks for pure .tky std/mutable_buffer"),
        impl.file("toolchain/std/num/cli_foundation_pbt_test.tky", "num conformance tests"),
        impl.file("toolchain/std/bytes/derived_schema_test.tky", "bytes contract tests"),
        impl.file("toolchain/std/term/derived_schema_test.tky", "term contract tests"),
        impl.file("toolchain/std/fs_walk/derived_schema_test.tky", "fs_walk contract tests"),
        impl.file("toolchain/std/term/cli_foundation_pbt_test.tky", "term conformance tests"),
        impl.file("toolchain/std/fs_walk/cli_foundation_pbt_e2e_test.tky", "fs_walk conformance tests"),
    ]
}

# ---- Bindings: std/concurrent ----

impl.Bind(ref.component("std_concurrent")) {
    code = [
        impl.file("toolchain/crates/tky-runtime/csrc/tky_rt.h", "C11 raw-bytes helpers and <stdatomic.h> AtomicIntArray inline runtime helpers"),
        impl.file("toolchain/std/concurrent/tky.pkg", "std/concurrent package manifest and target-scoped backend selection"),
        impl.file("toolchain/std/concurrent/ordering.tky", "MemoryOrder ADT and C11 ordering code mapping"),
        impl.file("toolchain/std/concurrent/backend_native.tky", "Native C11 <stdatomic.h> AtomicArrayHandle foreign bindings"),
        impl.file("toolchain/std/concurrent/backend_wasm.tky", "Single-threaded Wasm Array Ref AtomicArrayHandle backend"),
        impl.file("toolchain/std/concurrent/atomic_array.tky", "Opaque AtomicIntArray API with bounds checks and length clamping"),
        impl.file("toolchain/std/concurrent/concurrent_map.tky", "Cache-line-padded striped ConcurrentMap with ascending-order snapshots and clears"),
        impl.file("toolchain/std/concurrent/fiber_combinators.tky", "Pure .tky Bucket P1a RetryPolicy and non-cancelling Fiber combinators"),
        impl.file("toolchain/std/concurrent/README.md", "Usage, memory ordering promotion table, design, and Wasm backend notes"),
    ]
    verified_by = [
        impl.file("toolchain/std/concurrent/concurrent_test.tky", "AtomicIntArray and ConcurrentMap unit, 8-fiber stress, and RC balance tests"),
        impl.file("toolchain/std/concurrent/concurrent_wbtest.tky", "Whitebox checks for orderCode, clampLength, counter stride, roundUpPow2, and stripeIndex"),
        impl.file("toolchain/std/concurrent/fiber_combinators_test.tky", "Blackbox tests for pure .tky RetryPolicy, forkJoinPair, and mapBounded with 0 RC leaks"),
    ]
}

impl.Bind(ref.invariant("std_concurrent_thread_safety")) {
    verified_by = [
        impl.file("toolchain/std/concurrent/concurrent_test.tky", "AtomicIntArray and ConcurrentMap unit, 8-fiber stress, and RC balance tests"),
        impl.file("toolchain/std/concurrent/concurrent_wbtest.tky", "Whitebox checks for orderCode, clampLength, counter stride, roundUpPow2, and stripeIndex"),
        impl.file("toolchain/std/concurrent/fiber_combinators_test.tky", "Blackbox tests for pure .tky RetryPolicy, forkJoinPair, and mapBounded with 0 RC leaks"),
    ]
}
