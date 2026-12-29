package dev.tsukuyomi.bridge

import java.lang.ref.Cleaner
import java.lang.ref.Reference
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.LongBuffer
import java.util.concurrent.ExecutorService
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock
import kotlin.coroutines.Continuation
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.coroutines.startCoroutine
import kotlin.coroutines.suspendCoroutine

// Host functions use distinct types even though JNI transports both handles as jlong.
class TkyValueHandle internal constructor(internal val rawHandle: Long)
class TkyBufferHandle internal constructor(internal val rawHandle: Long)

object TkyErrorTags {
    const val REFINEMENT_ERROR: Int = 900001
    const val IO_ERROR: Int = 900002
    const val TS_EVAL_ERROR: Int = 900003
    const val TIMEOUT_ERROR: Int = 900004
    const val SWIFT_BRIDGE_ERROR: Int = 900005
    const val KOTLIN_BRIDGE_ERROR: Int = 900006
}

class TkyTypedException(
    val errorTag: Int,
    val errorMessage: String,
) : Exception("Tsukuyomi error [$errorTag]: $errorMessage")

class TkyCancelledException(
    message: String = "Tsukuyomi operation cancelled",
) : Exception(message)

object TkyNative {
    fun loadLibrary(name: String) {
        System.loadLibrary(name)
    }

    fun loadPath(path: String) {
        System.load(path)
    }

    @JvmStatic external fun nativeSlabAlloc(len: Long): Long
    @JvmStatic external fun nativeSlabFromLongArray(values: LongArray): Long
    @JvmStatic external fun nativeSlabRetain(handle: Long)
    @JvmStatic external fun nativeSlabRelease(handle: Long)
    @JvmStatic external fun nativeSlabRc(handle: Long): Long
    @JvmStatic external fun nativeSlabLength(handle: Long): Long
    @JvmStatic external fun nativeSlabDataAddress(handle: Long): Long
    @JvmStatic external fun nativeSlabDirectBuffer(handle: Long): ByteBuffer
    @JvmStatic external fun nativeSlabHeaderDirectBuffer(handle: Long): ByteBuffer
    @JvmStatic external fun nativeSlabGetElement(handle: Long, idx: Long): Long
    @JvmStatic external fun nativeSlabSetElement(handle: Long, idx: Long, value: Long)
    @JvmStatic external fun nativeLiveAllocations(): Long

    @JvmStatic external fun nativeCancelTokenNew(): Long
    @JvmStatic external fun nativeCancelTokenCancel(handle: Long)
    @JvmStatic external fun nativeCancelTokenIsCancelled(handle: Long): Boolean
    @JvmStatic external fun nativeCancelTokenFree(handle: Long)

    @JvmStatic external fun nativeCompleteContinuationOkInt(contHandle: Long, value: Long)
    @JvmStatic external fun nativeCompleteContinuationOkString(contHandle: Long, value: String)
    @JvmStatic external fun nativeCompleteContinuationOkSlab(contHandle: Long, slabHandle: Long)
    @JvmStatic external fun nativeCompleteContinuationErr(
        contHandle: Long,
        errorTag: Int,
        message: String,
    )
    @JvmStatic external fun nativeCompleteContinuationCancel(contHandle: Long)
    @JvmStatic external fun nativeIsContinuationCancelled(contHandle: Long): Boolean
}

private val TKY_BRIDGE_CLEANER: Cleaner = Cleaner.create()

private class SlabReleaseAction(
    private val handle: Long,
    private val released: AtomicBoolean,
    private val lock: ReentrantLock,
) : Runnable {
    override fun run() {
        lock.withLock {
            if (released.compareAndSet(false, true)) {
                TkyNative.nativeSlabRelease(handle)
            }
        }
    }
}

private class CancelTokenFreeAction(
    private val handle: Long,
    private val freed: AtomicBoolean,
    private val lock: ReentrantLock,
) : Runnable {
    override fun run() {
        lock.withLock {
            if (freed.compareAndSet(false, true)) {
                TkyNative.nativeCancelTokenFree(handle)
            }
        }
    }
}

class TkySlabView private constructor(
    val rawHandle: Long,
) : AutoCloseable {
    private val lock = ReentrantLock()
    private val released = AtomicBoolean(false)
    private val cleanable: Cleaner.Cleanable

    val length: Int
    val headerAddress: Long = rawHandle
    val dataAddress: Long
    private val byteBuffer: ByteBuffer
    private val longBuffer: LongBuffer
    private val headerBuffer: ByteBuffer

    init {
        require(rawHandle != 0L) { "IBSL v1 slab handle must be non-zero" }
        val nativeLen = TkyNative.nativeSlabLength(rawHandle)
        require(nativeLen in 0L..Int.MAX_VALUE.toLong()) {
            "IBSL v1 slab length out of Int range: $nativeLen"
        }
        length = nativeLen.toInt()
        dataAddress = TkyNative.nativeSlabDataAddress(rawHandle)
        byteBuffer = TkyNative.nativeSlabDirectBuffer(rawHandle).order(ByteOrder.nativeOrder())
        longBuffer = byteBuffer.duplicate().order(ByteOrder.nativeOrder()).asLongBuffer()
        headerBuffer = TkyNative.nativeSlabHeaderDirectBuffer(rawHandle).order(ByteOrder.nativeOrder())
        cleanable = TKY_BRIDGE_CLEANER.register(this, SlabReleaseAction(rawHandle, released, lock))
    }

    val isClosed: Boolean
        get() = lock.withLock { released.get() }

    val retainCount: Long
        get() = lock.withLock {
            try {
                if (released.get()) 0L else TkyNative.nativeSlabRc(rawHandle)
            } finally {
                Reference.reachabilityFence(this)
            }
        }

    private fun checkOpenLocked() {
        check(!released.get()) { "TkySlabView is already closed" }
    }

    private fun checkIndex(index: Int) {
        if (index < 0 || index >= length) {
            throw IndexOutOfBoundsException("IBSL v1 slab index $index out of bounds for length $length")
        }
    }

    fun <R> withByteBuffer(block: (ByteBuffer) -> R): R = lock.withLock {
        try {
            checkOpenLocked()
            block(byteBuffer.duplicate().order(ByteOrder.nativeOrder()))
        } finally {
            Reference.reachabilityFence(this)
        }
    }

    fun <R> withLongBuffer(block: (LongBuffer) -> R): R = lock.withLock {
        try {
            checkOpenLocked()
            block(longBuffer.duplicate())
        } finally {
            Reference.reachabilityFence(this)
        }
    }

    fun <R> withHeaderBuffer(block: (ByteBuffer) -> R): R = lock.withLock {
        try {
            checkOpenLocked()
            block(headerBuffer.duplicate().order(ByteOrder.nativeOrder()))
        } finally {
            Reference.reachabilityFence(this)
        }
    }

    internal fun <R> withRawHandle(block: (Long) -> R): R = lock.withLock {
        try {
            checkOpenLocked()
            block(rawHandle)
        } finally {
            Reference.reachabilityFence(this)
        }
    }

    operator fun get(index: Int): Long = lock.withLock {
        try {
            checkOpenLocked()
            checkIndex(index)
            longBuffer.get(index)
        } finally {
            Reference.reachabilityFence(this)
        }
    }

    operator fun set(index: Int, value: Long) = lock.withLock {
        try {
            checkOpenLocked()
            checkIndex(index)
            longBuffer.put(index, value)
        } finally {
            Reference.reachabilityFence(this)
        }
    }

    fun retain(): Long = lock.withLock {
        try {
            checkOpenLocked()
            TkyNative.nativeSlabRetain(rawHandle)
            TkyNative.nativeSlabRc(rawHandle)
        } finally {
            Reference.reachabilityFence(this)
        }
    }

    override fun close() {
        lock.withLock {
            cleanable.clean()
        }
    }

    companion object {
        fun allocate(length: Int): TkySlabView {
            require(length >= 0) { "IBSL v1 slab length must be non-negative: $length" }
            val handle = TkyNative.nativeSlabAlloc(length.toLong())
            return fromOwnedHandle(handle)
        }

        fun fromLongArray(values: LongArray): TkySlabView {
            val handle = TkyNative.nativeSlabFromLongArray(values)
            return fromOwnedHandle(handle)
        }

        fun fromOwnedHandle(handle: Long): TkySlabView {
            require(handle != 0L) { "IBSL v1 slab handle must be non-zero" }
            try {
                return TkySlabView(handle)
            } catch (ex: Throwable) {
                TkyNative.nativeSlabRelease(handle)
                throw ex
            }
        }

        fun fromRetainedHandle(handle: Long): TkySlabView {
            require(handle != 0L) { "IBSL v1 slab handle must be non-zero" }
            TkyNative.nativeSlabRetain(handle)
            return fromOwnedHandle(handle)
        }
    }
}

class TkyCancelToken : AutoCloseable {
    val rawHandle: Long = TkyNative.nativeCancelTokenNew()
    private val lock = ReentrantLock()
    private val freed = AtomicBoolean(false)
    private val cleanable: Cleaner.Cleanable

    init {
        require(rawHandle != 0L) { "failed to allocate TkyCancelToken" }
        cleanable = TKY_BRIDGE_CLEANER.register(this, CancelTokenFreeAction(rawHandle, freed, lock))
    }

    val isClosed: Boolean
        get() = lock.withLock { freed.get() }

    val isCancelled: Boolean
        get() = lock.withLock {
            try {
                freed.get() || TkyNative.nativeCancelTokenIsCancelled(rawHandle)
            } finally {
                Reference.reachabilityFence(this)
            }
        }

    internal fun <R> withRawHandle(block: (Long) -> R): R = lock.withLock {
        try {
            check(!freed.get()) { "TkyCancelToken is already closed" }
            block(rawHandle)
        } finally {
            Reference.reachabilityFence(this)
        }
    }

    fun cancel() {
        lock.withLock {
            try {
                if (!freed.get()) {
                    TkyNative.nativeCancelTokenCancel(rawHandle)
                }
            } finally {
                Reference.reachabilityFence(this)
            }
        }
    }

    override fun close() {
        lock.withLock {
            cleanable.clean()
        }
    }
}

sealed class TkyReturnValue {
    data class IntVal(val value: Long) : TkyReturnValue()
    data class StringVal(val value: String) : TkyReturnValue()
    class SlabVal(val slab: TkySlabView) : TkyReturnValue()
}

interface TkyJniCallback {
    fun onOkInt(value: Long)
    fun onOkString(value: String)
    /** Takes ownership of one retained reference to [slabHandle]. */
    fun onOkSlab(slabHandle: Long)
    fun onError(errorTag: Int, message: String)
    fun onCancel()
}

class TkyCallbackBridge(
    private val continuation: Continuation<TkyReturnValue>,
) : TkyJniCallback {
    private val completed = AtomicBoolean(false)

    override fun onOkInt(value: Long) {
        if (completed.compareAndSet(false, true)) {
            continuation.resume(TkyReturnValue.IntVal(value))
        }
    }

    override fun onOkString(value: String) {
        if (completed.compareAndSet(false, true)) {
            continuation.resume(TkyReturnValue.StringVal(value))
        }
    }

    override fun onOkSlab(slabHandle: Long) {
        if (!completed.compareAndSet(false, true)) {
            if (slabHandle != 0L) {
                TkyNative.nativeSlabRelease(slabHandle)
            }
            return
        }
        try {
            val slab = TkySlabView.fromOwnedHandle(slabHandle)
            continuation.resume(TkyReturnValue.SlabVal(slab))
        } catch (ex: Throwable) {
            continuation.resumeWithException(
                TkyTypedException(
                    TkyErrorTags.KOTLIN_BRIDGE_ERROR,
                    ex.message ?: "failed to wrap IBSL v1 slab handle",
                ),
            )
        }
    }

    override fun onError(errorTag: Int, message: String) {
        if (completed.compareAndSet(false, true)) {
            continuation.resumeWithException(TkyTypedException(errorTag, message))
        }
    }

    override fun onCancel() {
        if (completed.compareAndSet(false, true)) {
            continuation.resumeWithException(TkyCancelledException())
        }
    }
}

suspend fun <T> catchTkyError(
    errorTag: Int,
    block: suspend () -> T,
    recover: suspend (TkyTypedException) -> T,
): T {
    return try {
        block()
    } catch (ex: TkyTypedException) {
        if (ex.errorTag == errorTag) {
            recover(ex)
        } else {
            throw ex
        }
    }
}

fun dispatchSuspendToC(
    contHandle: Long,
    executor: ExecutorService,
    block: suspend (isCancelled: () -> Boolean) -> TkyReturnValue,
) {
    if (contHandle == 0L) {
        return
    }
    val lock = ReentrantLock()
    var completed = false

    val isCancelled: () -> Boolean = {
        lock.withLock {
            if (completed) true else TkyNative.nativeIsContinuationCancelled(contHandle)
        }
    }

    fun finish(action: () -> Unit) {
        lock.withLock {
            if (completed) {
                return
            }
            completed = true
            action()
        }
    }

    fun completeWithFailure(ex: Throwable) {
        when (ex) {
            is TkyTypedException -> finish {
                TkyNative.nativeCompleteContinuationErr(contHandle, ex.errorTag, ex.errorMessage)
            }
            is TkyCancelledException -> finish {
                TkyNative.nativeCompleteContinuationCancel(contHandle)
            }
            else -> finish {
                val msg = ex.message ?: ex::class.java.simpleName
                TkyNative.nativeCompleteContinuationErr(
                    contHandle,
                    TkyErrorTags.KOTLIN_BRIDGE_ERROR,
                    msg,
                )
            }
        }
    }

    val completion = object : Continuation<TkyReturnValue> {
        override val context: CoroutineContext = EmptyCoroutineContext

        override fun resumeWith(result: Result<TkyReturnValue>) {
            result.fold(
                onSuccess = { value ->
                    when (value) {
                        is TkyReturnValue.IntVal -> finish {
                            TkyNative.nativeCompleteContinuationOkInt(contHandle, value.value)
                        }
                        is TkyReturnValue.StringVal -> finish {
                            TkyNative.nativeCompleteContinuationOkString(contHandle, value.value)
                        }
                        is TkyReturnValue.SlabVal -> {
                            val slab = value.slab
                            try {
                                slab.use {
                                    it.withRawHandle { handle ->
                                        finish {
                                            TkyNative.nativeCompleteContinuationOkSlab(
                                                contHandle,
                                                handle,
                                            )
                                        }
                                    }
                                }
                            } catch (_: IllegalStateException) {
                                finish {
                                    TkyNative.nativeCompleteContinuationErr(
                                        contHandle,
                                        TkyErrorTags.KOTLIN_BRIDGE_ERROR,
                                        "returned TkySlabView is already closed",
                                    )
                                }
                            }
                        }
                    }
                },
                onFailure = { ex ->
                    completeWithFailure(ex)
                },
            )
        }
    }

    try {
        executor.execute {
            try {
                block.startCoroutine(isCancelled, completion)
            } catch (ex: Throwable) {
                completeWithFailure(ex)
            }
        }
    } catch (ex: Throwable) {
        completeWithFailure(ex)
    }
}

suspend fun awaitCAsync(
    invoke: (TkyJniCallback, Long) -> Unit,
): TkyReturnValue {
    return awaitCAsync(cancelToken = null, invoke = invoke)
}

suspend fun awaitCAsync(
    cancelToken: TkyCancelToken?,
    invoke: (TkyJniCallback, Long) -> Unit,
): TkyReturnValue {
    return suspendCoroutine { continuation ->
        val bridge = TkyCallbackBridge(continuation)
        try {
            if (cancelToken != null) {
                cancelToken.withRawHandle { tokenHandle ->
                    invoke(bridge, tokenHandle)
                }
            } else {
                invoke(bridge, 0L)
            }
        } catch (ex: Throwable) {
            when (ex) {
                is TkyTypedException -> bridge.onError(ex.errorTag, ex.errorMessage)
                is TkyCancelledException -> bridge.onCancel()
                else -> bridge.onError(
                    TkyErrorTags.KOTLIN_BRIDGE_ERROR,
                    ex.message ?: ex::class.java.simpleName,
                )
            }
        }
    }
}
