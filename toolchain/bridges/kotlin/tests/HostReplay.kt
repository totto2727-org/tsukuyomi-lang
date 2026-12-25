import dev.tsukuyomi.bridge.*

private external fun errorHandle(): Long
private external fun errorCount(): Int

suspend fun main(args: Array<String>) {
    TkyNative.loadPath(args.single())
    val token = TkyCancelToken()
    check(!token.isClosed && !token.isCancelled)
    token.cancel()
    check(token.isCancelled)
    token.close()
    token.cancel()
    check(token.isClosed && token.isCancelled)
    check(awaitCAsync { callback, handle ->
        check(handle == 0L)
        callback.onOkString("winner")
        callback.onOkString("late")
        callback.onOkInt(0)
        callback.onError(42, "late")
        callback.onCancel()
        callback.onOkSlab(0)
        callback.onOkSlab(TkyNative.nativeSlabAlloc(1))
    } == TkyReturnValue.StringVal("winner"))
    check(runCatching { awaitCAsync { cb, _ -> cb.onOkSlab(0) } }
        .exceptionOrNull() is TkyTypedException)
    check(runCatching { awaitCAsync { _, _ -> throw TkyCancelledException() } }
        .exceptionOrNull() is TkyCancelledException)
    check(runCatching { awaitCAsync { _, _ -> error("unexpected") } }
        .exceptionOrNull() is TkyTypedException)
    check(runCatching {
        catchTkyError(1, { awaitCAsync { _, _ -> throw TkyTypedException(2, "pass") } },
            { TkyReturnValue.IntVal(0) })
    }.exceptionOrNull() is TkyTypedException)
    val hostForBounds = TkyAndroidViewHost()
    check(!hostForBounds.dispatchKey(404, 0))
    val detached = HeadlessAndroidViewNode(1, TkyViewNodeKind.Button)
    detached.layout(1, 2, 5, 6)
    check(detached.children.isEmpty() && detached.width == 4 && detached.height == 4)
    detached.detach()
    detached.setOnClickListener { error("detached click") }
    detached.setOnKeyDownListener { _, _, _ -> error("detached key") }
    check(!detached.performClick() && !detached.performKeyDown(1))
    check(!detached.performTextChange("late"))
    val executor = java.util.concurrent.Executors.newSingleThreadExecutor()
    check(TkyValueHandle(1).rawHandle == 1L && TkyBufferHandle(2).rawHandle == 2L)
    dispatchSuspendToC(errorHandle(), executor) { error("failure") }
    dispatchSuspendToC(errorHandle(), executor) {
        val closed = TkySlabView.allocate(1)
        closed.close()
        TkyReturnValue.SlabVal(closed)
    }
    executor.shutdown()
    check(executor.awaitTermination(10, java.util.concurrent.TimeUnit.SECONDS))
    check(errorCount() == 2)
    dispatchSuspendToC(errorHandle(), executor) { error("rejected") }
    check(errorCount() == 3)
    dispatchSuspendToC(0, executor) { error("no continuation") }
    check(runCatching { TkySlabView.allocate(-1) }.isFailure)
    check(runCatching { TkySlabView.fromRetainedHandle(0) }.isFailure)
    check(runCatching { TkySlabView.fromOwnedHandle(0) }.isFailure)
    check(runCatching { TkyNative.nativeSlabAlloc(-1) }.isFailure)
    check(runCatching { TkyNative.nativeSlabGetElement(0, 0) }.isFailure)
    val slab = TkySlabView.allocate(1)
    check(runCatching { slab[-1] }.isFailure)
    check(runCatching { slab[1] = 0 }.isFailure)
    check(runCatching { hostForBounds.applyLayoutFrames(slab) }.isFailure)
    TkySlabView.fromRetainedHandle(slab.rawHandle).use { it[0] = 42 }
    check(slab[0] == 42L)
    check(slab.retain() == 2L)
    TkyNative.nativeSlabRelease(slab.rawHandle)
    slab.close()
    check(slab.retainCount == 0L)
    check(runCatching { slab[0] }.isFailure)
    check(runCatching { hostForBounds.applyLayoutFrames(slab) }.isFailure)
    check(TkyNative.nativeLiveAllocations() == 0L)
    generateSequence(::readlnOrNull).forEach { line ->
        val (trace, mounted, count) = line.split(" ")
        var clicks = 0
        val host = TkyAndroidViewHost { clicks++ }
        var view: TkyPlatformView? = null
        for (step in trace) {
            when (step) {
                'm' -> {
                    val frame = TkyLayoutFrame(1, 0, 0, 5, 6)
                    view = host.mount(TkyViewNode(1, TkyViewNodeKind.Button, frame))
                    check(host.updateFrames(listOf(frame)) == 1)
                }
                'c' -> check(host.dispatchClick(1))
                't' -> host.teardown()
                's' -> check(!view!!.performClick())
                else -> error("Unknown host action")
            }
        }
        check((host.rootView != null) == (mounted == "1"))
        check(clicks == count.toInt())
        host.teardown()
    }
}
