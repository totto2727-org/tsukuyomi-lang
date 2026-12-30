import Foundation
#if canImport(Darwin)
import Darwin
#endif

public func transformSlabWithAudit(
    _ slab: TkySwiftSlab,
    _ factor: Int64,
    caps: TkyCapProxy_2,
    isCancelled: () -> Bool
) async throws -> TkySwiftSlab {
    guard slab.headerAddress % 64 == 0 else {
        throw TkyTypedError(
            tag: TkyTypedError.swiftBridgeErrorTag,
            message: "slab header not 64B aligned: \(slab.headerAddress)"
        )
    }
    guard slab.dataAddress == slab.headerAddress &+ 64 else {
        throw TkyTypedError(
            tag: TkyTypedError.swiftBridgeErrorTag,
            message: "slab data offset mismatch"
        )
    }
    guard slab.version == 1 else {
        throw TkyTypedError(
            tag: TkyTypedError.swiftBridgeErrorTag,
            message: "unexpected IBSL version: \(slab.version)"
        )
    }
    guard slab.count == 4 else {
        throw TkyTypedError(
            tag: TkyTypedError.swiftBridgeErrorTag,
            message: "expected 4 elements, got \(slab.count)"
        )
    }
    let magic = slab.withUnsafeRawBytes { Array($0[24..<28]) }
    guard magic == Array("IBSL".utf8) else {
        throw TkyTypedError(
            tag: TkyTypedError.swiftBridgeErrorTag,
            message: "IBSL magic mismatch"
        )
    }

    let nowMs = caps.clockNowMs()
    guard nowMs >= 0 else {
        throw TkyTypedError(
            tag: TkyTypedError.swiftBridgeErrorTag,
            message: "clockNowMs returned negative value"
        )
    }
    let seq = try caps.AuditTrail_record("swift_slab_\(slab.count)")

    try await Task.sleep(nanoseconds: 1_000_000)
    if isCancelled() {
        throw CancellationError()
    }

    var outValues: [Int64] = []
    outValues.reserveCapacity(slab.count)
    for idx in 0..<slab.count {
        outValues.append(slab[idx] * factor + seq)
    }
    return try TkySwiftSlab(values: outValues)
}

public func failOnNegative(
    _ x: Int64,
    isCancelled: () -> Bool
) async throws -> Int64 {
    if isCancelled() {
        throw CancellationError()
    }
    try await Task.sleep(nanoseconds: 1_000_000)
    if x < 0 {
        throw TkyTypedError(
            tag: TkyTypedError.swiftBridgeErrorTag,
            message: "negative input rejected"
        )
    }
    return x * 2
}

public func zzProbeMainThreadOnOsThread0(
    isCancelled: () -> Bool
) async throws -> Int64 {
    if isCancelled() {
        throw CancellationError()
    }
    return try tkyRunOnMainThread {
        let isMain = Thread.isMainThread ? Int64(1) : Int64(0)
        #if canImport(Darwin)
        let np = pthread_main_np() == 1 ? Int64(1) : Int64(0)
        return (isMain == 1 && np == 1) ? 1 : 0
        #else
        return isMain
        #endif
    }
}
