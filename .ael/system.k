import ael
import ael.ref
import ael.impl

# ---- Invariants ----

ael.Invariant("exclusive_stack_ownership") {
    title = "Exclusive fiber stack ownership"
    statement = "At most one OS worker thread owns a fiber stack at any instant; a yielding fiber is never enqueued or timer-parked until after tky_ctx_switch returns to the worker scheduler stack."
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

# ---- Interface ----

ael.Interface("tky_rt_abi") {
    title = "Tsukuyomi C11 Runtime ABI"
    statement = "C11 static library ABI exposing Perceus RC, M:N stackful fibers, structured concurrency, and Scope finalizers to compiled Tsukuyomi programs."
    mechanism = "api"
    preserves = [
        ref.invariant("exclusive_stack_ownership"),
        ref.invariant("scope_lifo_finalizers"),
        ref.invariant("structured_join_completion"),
        ref.invariant("perceus_rc_safety_and_zero_leak"),
    ]
}

# ---- Component ----

ael.Component("tky_runtime") {
    title = "Tsukuyomi C11 M:N Fiber & Perceus Runtime"
    statement = "Implements stackful M:N cooperative fiber scheduling, structured @fiber.zip/@fiber.all concurrency, uninterruptible LIFO @scope.acquireRelease finalizers, and thread-safe Perceus reference counting."
    implements = [ref.interface("tky_rt_abi")]
    preserves = [
        ref.invariant("exclusive_stack_ownership"),
        ref.invariant("scope_lifo_finalizers"),
        ref.invariant("structured_join_completion"),
        ref.invariant("no_lost_wakeup"),
        ref.invariant("perceus_rc_safety_and_zero_leak"),
    ]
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
    title = "Use pthread_getspecific for current worker lookup across fiber switches"
    statement = "Look up the current OS worker thread via a noinline pthread_getspecific helper instead of _Thread_local."
    rationale = "Clang CSEs _Thread_local addresses across tky_ctx_switch at -O1/-O2, causing migrated fibers to read the previous worker's TLS and corrupt its scheduler stack."
    governs = [ref.component("tky_runtime")]
    rejected_alternatives = {
        c11_thread_local = "Cached in callee-saved registers across stackful context switches on arm64, causing TSan crashes and cross-worker stack corruption."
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

# ---- Implementation & Formal Verification Bindings ----

impl.Bind(ref.component("tky_runtime")) {
    owns = [
        impl.glob("crates/tky-runtime/src/**", "Rust crate wrapper and archive path helpers"),
        impl.glob("crates/tky-runtime/csrc/**", "C11 runtime header, M:N scheduler, Perceus RC, and assembly context switch"),
        impl.glob("crates/tky-runtime/build.rs", "Compiles tky_rt.c and tky_ctx_switch.S into libtky_rt.a"),
        impl.glob("specs/**", "Formal FSL 5 and TLA+ runtime specifications"),
    ]
    code = [
        impl.file("crates/tky-runtime/csrc/tky_rt.h", "Public C11 runtime ABI"),
        impl.file("crates/tky-runtime/csrc/tky_rt.c", "M:N fiber scheduler, Scope finalizers, and Perceus RC"),
        impl.file("crates/tky-runtime/csrc/tky_ctx_switch.S", "aarch64/x86_64 callee-saved register context switch"),
    ]
    verified_by = [
        impl.file("specs/runtime_fiber_lifecycle.fsl", "FSL 5 fiber lifecycle, structured zip, and LIFO finalizer proof"),
        impl.file("specs/runtime_perceus_rc.fsl", "FSL 5 bounded Perceus RC and zero-leak proof"),
        impl.file("specs/mn_scheduler_wakeup.tla", "TLA+ multi-worker stack safety, no-lost-wakeup, and termination proof"),
        impl.file("crates/tky-runtime/tests/formal_conformance.rs", "FSL testplan replay and real M:N runtime conformance tests"),
        impl.file("crates/tky-runtime/tests/tsan_stress.c", "6-worker ThreadSanitizer stress suite"),
    ]
}

impl.Bind(ref.invariant("exclusive_stack_ownership")) {
    verified_by = [
        impl.file("specs/runtime_fiber_lifecycle.fsl", "ExclusiveStackOwnership and NoDirectRescheduleFromYieldingStack"),
        impl.file("specs/mn_scheduler_wakeup.tla", "NoStackRace invariant checked exhaustively by TLC"),
        impl.file("crates/tky-runtime/tests/tsan_stress.c", "TSan fiber-annotated multi-worker context-switch stress"),
    ]
}

impl.Bind(ref.invariant("scope_lifo_finalizers")) {
    verified_by = [
        impl.file("specs/runtime_fiber_lifecycle.fsl", "ScopeFinalizerLifoConservation invariant"),
        impl.file("crates/tky-runtime/tests/formal_conformance.rs", "Real runtime LIFO finalizer witnesses across Ok/Err/Cancelled"),
        impl.file("crates/tky-runtime/tests/tsan_stress.c", "Concurrent nested Scope finalizer stress under sibling cancellation"),
    ]
}

impl.Bind(ref.invariant("structured_join_completion")) {
    verified_by = [
        impl.file("specs/runtime_fiber_lifecycle.fsl", "StructuredJoinCompletion and ParentJoinsOnlyAfterBothChildrenComplete"),
        impl.file("specs/mn_scheduler_wakeup.tla", "StructuredMainCompletion invariant"),
        impl.file("crates/tky-runtime/tests/formal_conformance.rs", "Structured join and fiber_all error-priority witnesses"),
    ]
}

impl.Bind(ref.invariant("no_lost_wakeup")) {
    verified_by = [
        impl.file("specs/mn_scheduler_wakeup.tla", "NoLostWakeup invariant and Termination liveness property"),
        impl.file("crates/tky-runtime/tests/tsan_stress.c", "Multi-worker timer/join/cancel stress under TSan"),
    ]
}

impl.Bind(ref.invariant("perceus_rc_safety_and_zero_leak")) {
    verified_by = [
        impl.file("specs/runtime_perceus_rc.fsl", "NoUseAfterFree, ExactRcConservation, UniqueReuseNeverAliases, ZeroLeakWhenAllRootsReleased"),
        impl.file("crates/tky-runtime/tests/formal_conformance.rs", "228-case FSL Perceus RC conformance replay against libtky_rt.a"),
        impl.file("crates/tky-runtime/tests/tsan_stress.c", "24-fiber concurrent Perceus retain/release/is_unique stress with live_allocations == 0"),
    ]
}
