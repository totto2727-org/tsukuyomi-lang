package dev.tsukuyomi.demo

import dev.tsukuyomi.bridge.TkyErrorTags
import dev.tsukuyomi.bridge.TkySlabView
import dev.tsukuyomi.bridge.TkyTypedException
import dev.tsukuyomi.generated.Kotlin_demoBridge
import java.nio.ByteOrder

suspend fun transformSlabWithAudit(
    slab: TkySlabView,
    factor: Long,
    caps: Kotlin_demoBridge.TkyCapProxy_2,
): TkySlabView {
    if (!slab.byteBuffer.isDirect) {
        throw TkyTypedException(
            TkyErrorTags.KOTLIN_BRIDGE_ERROR,
            "slab byteBuffer must be direct",
        )
    }
    if (slab.headerAddress % 64L != 0L) {
        throw TkyTypedException(
            TkyErrorTags.KOTLIN_BRIDGE_ERROR,
            "slab header not 64B aligned: ${slab.headerAddress}",
        )
    }
    if (slab.dataAddress != slab.headerAddress + 64L) {
        throw TkyTypedException(
            TkyErrorTags.KOTLIN_BRIDGE_ERROR,
            "slab dataAddress mismatch",
        )
    }
    if (slab.length != 4) {
        throw TkyTypedException(
            TkyErrorTags.KOTLIN_BRIDGE_ERROR,
            "expected 4 elements, got ${slab.length}",
        )
    }
    val magic = ByteArray(4)
    val hdr = slab.headerBuffer.duplicate().order(ByteOrder.nativeOrder())
    hdr.position(24)
    hdr.get(magic)
    if (String(magic, Charsets.US_ASCII) != "IBSL") {
        throw TkyTypedException(
            TkyErrorTags.KOTLIN_BRIDGE_ERROR,
            "IBSL header magic mismatch",
        )
    }
    if (hdr.getInt(28) != 1) {
        throw TkyTypedException(
            TkyErrorTags.KOTLIN_BRIDGE_ERROR,
            "unexpected IBSL version: ${hdr.getInt(28)}",
        )
    }

    val nowMs = caps.clockNowMs()
    if (nowMs < 0L) {
        throw TkyTypedException(
            TkyErrorTags.KOTLIN_BRIDGE_ERROR,
            "clockNowMs returned negative value",
        )
    }
    val seq = caps.AuditTrail_record("kotlin_slab_${slab.length}")

    val out = LongArray(slab.length) { idx ->
        slab[idx] * factor + seq
    }
    return TkySlabView.fromLongArray(out)
}

suspend fun failOnNegative(x: Long): Long {
    if (x < 0L) {
        throw TkyTypedException(
            TkyErrorTags.KOTLIN_BRIDGE_ERROR,
            "negative input rejected",
        )
    }
    return x * 2L
}
