package dev.tsukuyomi.e2e

import dev.tsukuyomi.bridge.HeadlessAndroidViewNode
import dev.tsukuyomi.bridge.TkyAndroidViewHost
import dev.tsukuyomi.bridge.TkyCancelToken
import dev.tsukuyomi.bridge.TkyCancelledException
import dev.tsukuyomi.bridge.TkyErrorTags
import dev.tsukuyomi.bridge.TkyHostEvent
import dev.tsukuyomi.bridge.TkyJniCallback
import dev.tsukuyomi.bridge.TkyLayoutFrame
import dev.tsukuyomi.bridge.TkyNative
import dev.tsukuyomi.bridge.TkyReturnValue
import dev.tsukuyomi.bridge.TkySlabView
import dev.tsukuyomi.bridge.TkyTypedException
import dev.tsukuyomi.bridge.TkyViewNode
import dev.tsukuyomi.bridge.TkyViewNodeKind
import dev.tsukuyomi.bridge.awaitCAsync
import dev.tsukuyomi.bridge.catchTkyError
import dev.tsukuyomi.bridge.dispatchSuspendToC
import java.nio.ByteOrder
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.Continuation
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine

object E2ENative {
    @JvmStatic external fun nativeE2EAsyncAdd(
        a: Long,
        b: Long,
        callback: TkyJniCallback,
        cancelTokenHandle: Long,
    )

    @JvmStatic external fun nativeE2EAsyncMakeSlab(
        base: Long,
        count: Long,
        callback: TkyJniCallback,
        cancelTokenHandle: Long,
    )

    @JvmStatic external fun nativeE2EAsyncFail(
        errorTag: Int,
        message: String,
        callback: TkyJniCallback,
        cancelTokenHandle: Long,
    )

    @JvmStatic external fun nativeE2EAsyncCancellable(
        sleepMs: Long,
        callback: TkyJniCallback,
        cancelTokenHandle: Long,
    )

    @JvmStatic external fun nativeE2ECVerifyAndMutateSlab(
        handle: Long,
        idx: Long,
        expected: Long,
        replacement: Long,
    ): Boolean

    @JvmStatic external fun nativeE2ERunFiberRoundtrip(dispatcher: FiberSuspendDispatcher): Long
}

class FiberSuspendDispatcher(
    private val executor: ExecutorService,
    val cancelObservedByKotlin: AtomicBoolean,
) {
    fun invokeSuspend(contHandle: Long, mode: Int) {
        dispatchSuspendToC(contHandle, executor) { isCancelled ->
            when (mode) {
                0 -> TkyReturnValue.IntVal(1234L)
                1 -> TkyReturnValue.StringVal("hello-from-kotlin-suspend")
                2 -> TkyReturnValue.SlabVal(TkySlabView.fromLongArray(longArrayOf(100L, 200L, 300L)))
                3 -> throw TkyTypedException(TkyErrorTags.IO_ERROR, "disk-offline")
                4 -> {
                    var spins = 0
                    while (!isCancelled() && spins < 400) {
                        Thread.sleep(5)
                        spins += 1
                    }
                    if (isCancelled()) {
                        cancelObservedByKotlin.set(true)
                        throw TkyCancelledException("fiber requested cancel")
                    }
                    TkyReturnValue.IntVal(999L)
                }
                else -> throw TkyTypedException(
                    TkyErrorTags.KOTLIN_BRIDGE_ERROR,
                    "unexpected mode: $mode",
                )
            }
        }
    }
}

private fun checkTrue(condition: Boolean, message: String) {
    if (!condition) {
        throw AssertionError("KOTLIN_E2E_FAIL: $message")
    }
}

private fun runBlockingSimple(block: suspend () -> Unit) {
    val latch = CountDownLatch(1)
    val failure = AtomicReference<Throwable?>(null)
    val completion = object : Continuation<Unit> {
        override val context: CoroutineContext = EmptyCoroutineContext
        override fun resumeWith(result: Result<Unit>) {
            result.exceptionOrNull()?.let { failure.set(it) }
            latch.countDown()
        }
    }
    block.startCoroutine(completion)
    checkTrue(latch.await(15, TimeUnit.SECONDS), "suspend test timed out")
    failure.get()?.let { throw it }
}

@Suppress("SameParameterValue")
private fun allocateAbandonedSlab(length: Int): Long {
    val temp = TkySlabView.allocate(length)
    temp[0] = 42L
    return temp.dataAddress
}

private fun testZeroCopySlab() {
    TkySlabView.fromLongArray(longArrayOf(10L, 20L, 30L, 40L)).use { slab ->
        checkTrue(slab.byteBuffer.isDirect, "DirectByteBuffer must be direct")
        checkTrue(
            slab.byteBuffer.order() == ByteOrder.nativeOrder(),
            "DirectByteBuffer must use native byte order",
        )
        checkTrue(slab.headerAddress % 64L == 0L, "IBSL header must be 64-byte aligned")
        checkTrue(slab.dataAddress % 64L == 0L, "IBSL data must be 64-byte aligned")
        checkTrue(
            slab.dataAddress == slab.headerAddress + 64L,
            "IBSL dataAddress must equal headerAddress + 64",
        )
        checkTrue(slab.length == 4, "slab length must be 4")
        checkTrue(slab.retainCount == 1L, "initial retainCount must be 1")

        // Verify IBSL v1 header layout (after 24-byte TkyObjHeader).
        val magic = ByteArray(4)
        val hdr = slab.headerBuffer.duplicate().order(ByteOrder.nativeOrder())
        hdr.position(24)
        hdr.get(magic)
        checkTrue(String(magic, Charsets.US_ASCII) == "IBSL", "IBSL header magic mismatch")
        checkTrue(hdr.getInt(28) == 1, "IBSL version must be 1")
        checkTrue(hdr.getLong(32) == 4L, "IBSL header len must be 4")
        checkTrue(hdr.getLong(40) == 8L, "IBSL header elem_size must be 8")

        // Bidirectional zero-copy mutation between Kotlin and C.
        slab[2] = 9999L
        checkTrue(
            E2ENative.nativeE2ECVerifyAndMutateSlab(slab.rawHandle, 2L, 9999L, 7777L),
            "C did not observe Kotlin write or failed mutate",
        )
        checkTrue(slab[2] == 7777L, "Kotlin did not observe C write via get()")
        checkTrue(slab.longBuffer.get(2) == 7777L, "Kotlin did not observe C write via longBuffer")
    }
    println("KOTLIN_E2E_OK: zero_copy_ibsl_v1_slab")
}

private fun testBidirectionalSuspendAndCancel() {
    runBlockingSimple {
        // 1) Kotlin suspend -> C async int
        val addRes = awaitCAsync { cb, tok ->
            E2ENative.nativeE2EAsyncAdd(19L, 23L, cb, tok)
        }
        checkTrue(addRes is TkyReturnValue.IntVal && addRes.value == 42L, "async add != 42")

        // 2) Kotlin suspend -> C async zero-copy slab
        val slabRes = awaitCAsync { cb, tok ->
            E2ENative.nativeE2EAsyncMakeSlab(100L, 4L, cb, tok)
        }
        checkTrue(slabRes is TkyReturnValue.SlabVal, "expected SlabVal from C")
        (slabRes as TkyReturnValue.SlabVal).slab.use { s ->
            checkTrue(s.length == 4, "async slab len != 4")
            checkTrue(s[0] == 100L && s[1] == 110L && s[2] == 120L && s[3] == 130L, "async slab values mismatch")
        }

        // 3) Typed error catch/recovery
        val recovered = catchTkyError(
            errorTag = TkyErrorTags.IO_ERROR,
            block = {
                awaitCAsync { cb, tok ->
                    E2ENative.nativeE2EAsyncFail(TkyErrorTags.IO_ERROR, "missing-file", cb, tok)
                }
                "unreachable"
            },
            recover = { ex ->
                checkTrue(ex.errorMessage == "missing-file", "unexpected error message: ${ex.errorMessage}")
                "recovered:${ex.errorTag}"
            },
        )
        checkTrue(recovered == "recovered:${TkyErrorTags.IO_ERROR}", "error recovery mismatch")

        // 4) Kotlin suspend -> C async cancellation
        val cancelScheduler = Executors.newSingleThreadScheduledExecutor()
        try {
            TkyCancelToken().use { token ->
                cancelScheduler.schedule({ token.cancel() }, 25L, TimeUnit.MILLISECONDS)
                var cancelled = false
                try {
                    awaitCAsync(token) { cb, tok ->
                        E2ENative.nativeE2EAsyncCancellable(5000L, cb, tok)
                    }
                } catch (_: TkyCancelledException) {
                    cancelled = true
                }
                checkTrue(cancelled, "expected TkyCancelledException from C async op")
                checkTrue(token.isCancelled, "cancel token should be cancelled")
            }
        } finally {
            cancelScheduler.shutdownNow()
            cancelScheduler.awaitTermination(5, TimeUnit.SECONDS)
        }
    }

    // 5) C Tsukuyomi M:N fiber inside tky_runtime_run -> Kotlin suspend (modes 0..4)
    val executor = Executors.newFixedThreadPool(2)
    try {
        val cancelObserved = AtomicBoolean(false)
        val dispatcher = FiberSuspendDispatcher(executor, cancelObserved)
        val rc = E2ENative.nativeE2ERunFiberRoundtrip(dispatcher)
        checkTrue(rc == 0L, "nativeE2ERunFiberRoundtrip failed with rc=$rc")
        executor.shutdown()
        checkTrue(executor.awaitTermination(5, TimeUnit.SECONDS), "executor failed to terminate")
        checkTrue(cancelObserved.get(), "Kotlin did not observe C fiber cancellation")
    } finally {
        executor.shutdownNow()
    }
    println("KOTLIN_E2E_OK: bidirectional_suspend_and_cancel")
}

private fun testDetachedClick() {
    // fslc testgen --target kotlin, HostLifecycle.scenario_cover_stale_click
    data class Step(val action: String, val mounted: Boolean, val clicks: Int, val detached: Boolean)
    val steps = listOf(
        Step("mount", true, 0, false),
        Step("click", true, 1, false),
        Step("teardown", false, 1, true),
        Step("stale_click", false, 1, true),
    )
    var clicks = 0
    val host = TkyAndroidViewHost(onEvent = { clicks += 1 })
    lateinit var button: HeadlessAndroidViewNode
    for (step in steps) {
        when (step.action) {
            "mount" -> {
                val node = TkyViewNode(5L, TkyViewNodeKind.Button, TkyLayoutFrame(5L, 0, 0, 10, 10))
                button = host.mount(node) as HeadlessAndroidViewNode
            }
            "click" -> checkTrue(host.dispatchClick(5L), "missing click")
            "teardown" -> host.teardown()
            "stale_click" -> {
                checkTrue(!host.dispatchClick(5L), "stale dispatch")
                checkTrue(!button.performClick(), "detached view delivered a click")
            }
            else -> error("unknown host action")
        }
        checkTrue((host.findViewById(5L) != null) == step.mounted, step.action)
        checkTrue(clicks == step.clicks, step.action)
        checkTrue(button.isDetached == step.detached, step.action)
    }
}

private fun testAndroidViewHost() {
    val events = mutableListOf<TkyHostEvent>()
    val host = TkyAndroidViewHost(onEvent = { events.add(it) })
    val tree = TkyViewNode(
        id = 1L,
        kind = TkyViewNodeKind.Container,
        frame = TkyLayoutFrame(1L, 0, 0, 400, 600),
        children = listOf(
            TkyViewNode(
                id = 2L,
                kind = TkyViewNodeKind.Text,
                frame = TkyLayoutFrame(2L, 10, 10, 200, 40),
                text = "Title",
            ),
            TkyViewNode(
                id = 3L,
                kind = TkyViewNodeKind.Button,
                frame = TkyLayoutFrame(3L, 10, 60, 120, 48),
                text = "Go",
            ),
            TkyViewNode(
                id = 4L,
                kind = TkyViewNodeKind.TextInput,
                frame = TkyLayoutFrame(4L, 10, 120, 240, 44),
                text = "",
            ),
        ),
    )
    host.mount(tree)

    // Zero-copy 5-long IBSL v1 frame records: [nodeId, x, y, width, height].
    TkySlabView.fromLongArray(
        longArrayOf(
            2L, 20L, 24L, 300L, 48L,
            3L, 20L, 84L, 160L, 52L,
            4L, 20L, 148L, 280L, 48L,
        ),
    ).use { frameSlab ->
        val updated = host.applyLayoutFrames(frameSlab)
        checkTrue(updated == 3, "expected 3 updated layout frames, got $updated")
    }

    val title = host.findViewById(2L) as HeadlessAndroidViewNode
    checkTrue(title.left == 20 && title.top == 24 && title.right == 320 && title.bottom == 72, "title bounds mismatch")
    val input = host.findViewById(4L) as HeadlessAndroidViewNode
    checkTrue(input.left == 20 && input.top == 148 && input.right == 300 && input.bottom == 196, "input bounds mismatch")

    checkTrue(host.dispatchClick(3L), "dispatchClick failed")
    checkTrue(host.dispatchText(4L, "hello"), "dispatchText failed")
    checkTrue(host.dispatchKey(4L, 66, "ENTER"), "dispatchKey failed")
    checkTrue(input.text == "hello", "input text not updated")
    checkTrue(
        events == listOf(
            TkyHostEvent.Click(3L),
            TkyHostEvent.TextChanged(4L, "hello"),
            TkyHostEvent.KeyDown(4L, 66, "ENTER"),
        ),
        "unexpected host events: $events",
    )

    host.teardown()
    checkTrue(host.rootView == null, "rootView must be null after teardown")
    checkTrue(host.findViewById(3L) == null, "views must be cleared after teardown")
    checkTrue(title.isDetached && input.isDetached, "views must be marked detached after teardown")
    println("KOTLIN_E2E_OK: android_view_host")
}

private fun testLifecycleAndCleaner() {
    val baseline = TkyNative.nativeLiveAllocations()

    // 1) Deterministic close + double-close idempotency
    val slab = TkySlabView.allocate(8)
    checkTrue(TkyNative.nativeLiveAllocations() == baseline + 1L, "expected +1 live alloc")
    slab.close()
    slab.close()
    checkTrue(slab.isClosed, "slab should be closed")
    checkTrue(slab.retainCount == 0L, "closed slab retainCount should be 0")
    checkTrue(TkyNative.nativeLiveAllocations() == baseline, "double close must release exactly once")

    // 2) Retain/release refcount safety
    TkySlabView.allocate(4).use { primary ->
        TkySlabView.fromRetainedHandle(primary.rawHandle).use { alias ->
            checkTrue(primary.retainCount == 2L, "retained slab rc should be 2")
            checkTrue(alias.retainCount == 2L, "alias slab rc should be 2")
        }
        checkTrue(primary.retainCount == 1L, "rc should drop back to 1 after alias close")
    }
    checkTrue(TkyNative.nativeLiveAllocations() == baseline, "retain/release balance mismatch")

    // 3) Cleaner GC-triggered release of unclosed slab
    val leakedAddr = allocateAbandonedSlab(16)
    checkTrue(leakedAddr != 0L, "abandoned slab address must be non-zero")
    checkTrue(TkyNative.nativeLiveAllocations() == baseline + 1L, "abandoned slab should still be live before GC")

    var cleaned = false
    for (attempt in 0 until 80) {
        System.gc()
        Thread.sleep(25L)
        if (TkyNative.nativeLiveAllocations() == baseline) {
            cleaned = true
            break
        }
    }
    checkTrue(cleaned, "Cleaner did not release unclosed TkySlabView (live=${TkyNative.nativeLiveAllocations()})")
    println("KOTLIN_E2E_OK: lifecycle_and_cleaner")
}

fun main() {
    TkyNative.loadLibrary("tky_kotlin_e2e")
    testZeroCopySlab()
    testBidirectionalSuspendAndCancel()
    testDetachedClick()
    testAndroidViewHost()
    testLifecycleAndCleaner()

    val live = TkyNative.nativeLiveAllocations()
    checkTrue(live == 0L, "memory leak detected: live allocations = $live")
    println("KOTLIN_E2E_LIVE_ALLOCATIONS=$live")
}
