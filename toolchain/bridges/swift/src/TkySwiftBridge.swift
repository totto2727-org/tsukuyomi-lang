import Foundation

public struct TkyTypedError: Error, Equatable, Sendable {
    public static let refinementErrorTag: UInt32 = 900001
    public static let ioErrorTag: UInt32 = 900002
    public static let tsEvalErrorTag: UInt32 = 900003
    public static let timeoutErrorTag: UInt32 = 900004
    public static let swiftBridgeErrorTag: UInt32 = 900005
    public static let kotlinBridgeErrorTag: UInt32 = 900006

    public let tag: UInt32
    public let message: String

    public init(tag: UInt32 = TkyTypedError.swiftBridgeErrorTag, message: String) {
        self.tag = tag
        self.message = message
    }

    public func toTkyErrorVal() -> TkyVal {
        let utf8 = Array(message.utf8)
        return utf8.withUnsafeBufferPointer { buf in
            let ptr = buf.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }
            return tky_swift_error_new(tag, ptr, buf.count)
        }
    }

    /// Borrows `val` without releasing it; the caller remains responsible for releasing `val`.
    public static func fromTkyErrorVal(
        _ val: TkyVal,
        fallbackTag: UInt32 = TkyTypedError.swiftBridgeErrorTag
    ) -> TkyTypedError {
        var outTag: UInt32 = 0
        var outMsg = tky_swift_val_unit()
        let ok = tky_swift_error_read(val, &outTag, &outMsg)
        defer { tky_swift_release(outMsg) }

        if ok {
            let resolvedTag = outTag != 0 ? outTag : fallbackTag
            let msg = readTkyString(outMsg)
            return TkyTypedError(tag: resolvedTag, message: msg)
        }
        return TkyTypedError(
            tag: fallbackTag,
            message: "non-error TkyVal (tag=\(val.tag))"
        )
    }
}

private func readTkyString(_ val: TkyVal) -> String {
    let len = tky_swift_str_len(val)
    if len == 0 {
        return ""
    }
    guard let cstr = tky_swift_str_cstr(val) else {
        return ""
    }
    let bytes = UnsafeRawBufferPointer(start: cstr, count: len)
    return String(decoding: bytes, as: UTF8.self)
}

public final class TkyOwnedVal: @unchecked Sendable {
    private let lock = NSLock()
    private var raw: TkyVal
    private var released: Bool

    public init(takingOwnershipOf raw: TkyVal) {
        self.raw = raw
        self.released = false
    }

    public convenience init(retaining raw: TkyVal) {
        self.init(takingOwnershipOf: tky_swift_retain(raw))
    }

    public var isReleased: Bool {
        lock.lock()
        defer { lock.unlock() }
        return released
    }

    public func retainCopy() -> TkyVal {
        lock.lock()
        defer { lock.unlock() }
        if released {
            return tky_swift_val_unit()
        }
        return tky_swift_retain(raw)
    }

    public func takeRaw() -> TkyVal {
        lock.lock()
        defer { lock.unlock() }
        if released {
            return tky_swift_val_unit()
        }
        let value = raw
        raw = tky_swift_val_unit()
        released = true
        return value
    }

    public func release() {
        let toRelease: TkyVal?
        lock.lock()
        if released {
            toRelease = nil
        } else {
            toRelease = raw
            raw = tky_swift_val_unit()
            released = true
        }
        lock.unlock()

        if let value = toRelease {
            tky_swift_release(value)
        }
    }

    deinit {
        release()
    }
}

public final class TkySwiftSlab: @unchecked Sendable {
    private let lock = NSLock()
    private var raw: TkyVal
    private var info: TkySwiftSlabInfo
    private var released: Bool

    private init(validatedOwnershipOf rawVal: TkyVal, info: TkySwiftSlabInfo) {
        self.raw = rawVal
        self.info = info
        self.released = false
    }

    private static func inspectValidated(_ rawVal: TkyVal) throws -> TkySwiftSlabInfo {
        var info = TkySwiftSlabInfo()
        guard tky_swift_slab_inspect(rawVal, &info), info.valid else {
            throw TkyTypedError(
                tag: TkyTypedError.swiftBridgeErrorTag,
                message: "invalid IBSL v1 slab"
            )
        }
        guard info.raw_addr % 64 == 0 else {
            throw TkyTypedError(
                tag: TkyTypedError.swiftBridgeErrorTag,
                message: "IBSL v1 slab header is not 64-byte aligned (addr=\(info.raw_addr))"
            )
        }
        guard info.data_addr == info.raw_addr &+ 64 else {
            throw TkyTypedError(
                tag: TkyTypedError.swiftBridgeErrorTag,
                message: "IBSL v1 slab payload offset mismatch (raw=\(info.raw_addr), data=\(info.data_addr))"
            )
        }
        guard info.version == 1 && info.elem_size == 8 else {
            throw TkyTypedError(
                tag: TkyTypedError.swiftBridgeErrorTag,
                message: "unsupported IBSL version/elem_size (\(info.version)/\(info.elem_size))"
            )
        }
        guard info.len <= UInt64(Int.max) else {
            throw TkyTypedError(
                tag: TkyTypedError.swiftBridgeErrorTag,
                message: "IBSL v1 slab length exceeds Int.max"
            )
        }
        guard info.raw_base != nil && info.data_ptr != nil else {
            throw TkyTypedError(
                tag: TkyTypedError.swiftBridgeErrorTag,
                message: "IBSL v1 slab returned null base or payload pointer"
            )
        }
        return info
    }

    public convenience init(retaining rawVal: TkyVal) throws {
        let info = try TkySwiftSlab.inspectValidated(rawVal)
        self.init(validatedOwnershipOf: tky_swift_retain(rawVal), info: info)
    }

    public convenience init(takingOwnershipOf rawVal: TkyVal) throws {
        do {
            let info = try TkySwiftSlab.inspectValidated(rawVal)
            self.init(validatedOwnershipOf: rawVal, info: info)
        } catch {
            tky_swift_release(rawVal)
            throw error
        }
    }

    public convenience init(count: Int) throws {
        guard count >= 0 else {
            throw TkyTypedError(
                tag: TkyTypedError.swiftBridgeErrorTag,
                message: "IBSL v1 slab count must be non-negative (got \(count))"
            )
        }
        let rawVal = tky_swift_slab_alloc(UInt64(count))
        try self.init(takingOwnershipOf: rawVal)
    }

    public convenience init(values: [Int64]) throws {
        let rawVal = values.withUnsafeBufferPointer { buf in
            tky_swift_slab_from_i64(buf.baseAddress, UInt64(buf.count))
        }
        try self.init(takingOwnershipOf: rawVal)
    }

    public var isReleased: Bool {
        lock.lock()
        defer { lock.unlock() }
        return released
    }

    public var headerAddress: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return released ? 0 : info.raw_addr
    }

    public var dataAddress: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return released ? 0 : info.data_addr
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return released ? 0 : Int(info.len)
    }

    public var byteLength: Int {
        lock.lock()
        defer { lock.unlock() }
        return released ? 0 : Int(info.byte_len)
    }

    public var version: UInt32 {
        lock.lock()
        defer { lock.unlock() }
        return released ? 0 : info.version
    }

    public var retainCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return released ? 0 : tky_swift_slab_rc(raw)
    }

    public var rawBytes: UnsafeRawBufferPointer {
        lock.lock()
        defer { lock.unlock() }
        guard !released, let base = info.raw_base else {
            return UnsafeRawBufferPointer(start: nil, count: 0)
        }
        return UnsafeRawBufferPointer(start: base, count: 64 + Int(info.byte_len))
    }

    public var payloadBytes: UnsafeMutableRawBufferPointer {
        lock.lock()
        defer { lock.unlock() }
        guard !released, let data = info.data_ptr else {
            return UnsafeMutableRawBufferPointer(start: nil, count: 0)
        }
        return UnsafeMutableRawBufferPointer(start: data, count: Int(info.byte_len))
    }

    public var int64Buffer: UnsafeMutableBufferPointer<Int64> {
        lock.lock()
        defer { lock.unlock() }
        guard !released, let data = info.data_ptr else {
            return UnsafeMutableBufferPointer(start: nil, count: 0)
        }
        return UnsafeMutableBufferPointer(start: data, count: Int(info.len))
    }

    public subscript(index: Int) -> Int64 {
        get {
            lock.lock()
            defer { lock.unlock() }
            precondition(!released, "accessed released TkySwiftSlab")
            precondition(index >= 0 && UInt64(index) < info.len, "TkySwiftSlab index out of bounds")
            return info.data_ptr[index]
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            precondition(!released, "mutated released TkySwiftSlab")
            precondition(index >= 0 && UInt64(index) < info.len, "TkySwiftSlab index out of bounds")
            info.data_ptr[index] = newValue
        }
    }

    public func retainRaw() -> TkyVal {
        lock.lock()
        defer { lock.unlock() }
        if released {
            return tky_swift_val_unit()
        }
        return tky_swift_retain(raw)
    }

    public func release() {
        let toRelease: TkyVal?
        lock.lock()
        if released {
            toRelease = nil
        } else {
            toRelease = raw
            raw = tky_swift_val_unit()
            info = TkySwiftSlabInfo()
            released = true
        }
        lock.unlock()

        if let value = toRelease {
            tky_swift_release(value)
        }
    }

    deinit {
        release()
    }
}

private final class TkyContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let userData: UnsafeMutableRawPointer?
    private let onOk: TkySwiftOnOkFn?
    private let onErr: TkySwiftOnErrFn?
    private let onCancel: TkySwiftOnCancelFn?
    private var cancelToken: OpaquePointer?

    init(_ cont: TkySwiftContinuation) {
        self.userData = cont.user_data
        self.onOk = cont.on_ok
        self.onErr = cont.on_err
        self.onCancel = cont.on_cancel
        self.cancelToken = cont.cancel_token
    }

    func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed {
            return true
        }
        guard let token = cancelToken else {
            return false
        }
        return tky_swift_cancel_token_is_cancelled(token)
    }

    func finishOk(_ value: TkyVal) {
        let callback: TkySwiftOnOkFn?
        let ud: UnsafeMutableRawPointer?
        let alreadyDone: Bool

        lock.lock()
        alreadyDone = completed
        if !alreadyDone {
            completed = true
            cancelToken = nil
            callback = onOk
            ud = userData
        } else {
            callback = nil
            ud = nil
        }
        lock.unlock()

        if alreadyDone {
            tky_swift_release(value)
            return
        }
        if let callback {
            callback(ud, value)
        } else {
            tky_swift_release(value)
        }
    }

    func finishErr(tag: UInt32, errorVal: TkyVal) {
        let callback: TkySwiftOnErrFn?
        let ud: UnsafeMutableRawPointer?
        let alreadyDone: Bool

        lock.lock()
        alreadyDone = completed
        if !alreadyDone {
            completed = true
            cancelToken = nil
            callback = onErr
            ud = userData
        } else {
            callback = nil
            ud = nil
        }
        lock.unlock()

        if alreadyDone {
            tky_swift_release(errorVal)
            return
        }
        if let callback {
            callback(ud, tag, errorVal)
        } else {
            tky_swift_release(errorVal)
        }
    }

    func finishCancel() {
        let callback: TkySwiftOnCancelFn?
        let ud: UnsafeMutableRawPointer?
        let alreadyDone: Bool

        lock.lock()
        alreadyDone = completed
        if !alreadyDone {
            completed = true
            cancelToken = nil
            callback = onCancel
            ud = userData
        } else {
            callback = nil
            ud = nil
        }
        lock.unlock()

        if !alreadyDone {
            callback?(ud)
        }
    }
}

public func tkyBridgeSwiftAsyncToC(
    _ cont: TkySwiftContinuation,
    operation: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) async throws -> TkyVal
) {
    let box = TkyContinuationBox(cont)
    Task {
        let checkCancelled: @Sendable () -> Bool = {
            Task.isCancelled || box.isCancelled()
        }
        if checkCancelled() {
            box.finishCancel()
            return
        }
        do {
            let value = try await operation(checkCancelled)
            if checkCancelled() {
                tky_swift_release(value)
                box.finishCancel()
            } else {
                box.finishOk(value)
            }
        } catch let typedError as TkyTypedError {
            box.finishErr(tag: typedError.tag, errorVal: typedError.toTkyErrorVal())
        } catch is CancellationError {
            box.finishCancel()
        } catch {
            let wrapped = TkyTypedError(
                tag: TkyTypedError.swiftBridgeErrorTag,
                message: String(describing: error)
            )
            box.finishErr(tag: wrapped.tag, errorVal: wrapped.toTkyErrorVal())
        }
    }
}

private final class TkyCAwaitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<TkyVal, Error>?
    private var completed = false
    let cancelToken: OpaquePointer?

    init() {
        self.cancelToken = tky_swift_cancel_token_new()
    }

    func setContinuation(_ continuation: CheckedContinuation<TkyVal, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func triggerCancel() {
        if let token = cancelToken {
            tky_swift_cancel_token_cancel(token)
        }
    }

    func succeed(_ value: TkyVal) {
        let cont: CheckedContinuation<TkyVal, Error>?
        lock.lock()
        if completed {
            cont = nil
        } else {
            completed = true
            cont = continuation
            continuation = nil
        }
        lock.unlock()

        if let cont {
            cont.resume(returning: value)
        } else {
            tky_swift_release(value)
        }
    }

    func fail(tag: UInt32, errorVal: TkyVal) {
        let err = TkyTypedError.fromTkyErrorVal(errorVal, fallbackTag: tag)
        tky_swift_release(errorVal)

        let cont: CheckedContinuation<TkyVal, Error>?
        lock.lock()
        if completed {
            cont = nil
        } else {
            completed = true
            cont = continuation
            continuation = nil
        }
        lock.unlock()

        cont?.resume(throwing: err)
    }

    func cancel() {
        let cont: CheckedContinuation<TkyVal, Error>?
        lock.lock()
        if completed {
            cont = nil
        } else {
            completed = true
            cont = continuation
            continuation = nil
        }
        lock.unlock()

        cont?.resume(throwing: CancellationError())
    }

    deinit {
        if let token = cancelToken {
            tky_swift_cancel_token_free(token)
        }
    }
}

private func tkyCAwaitOnOk(userData: UnsafeMutableRawPointer?, value: TkyVal) {
    guard let userData else {
        tky_swift_release(value)
        return
    }
    let box = Unmanaged<TkyCAwaitBox>.fromOpaque(userData).takeRetainedValue()
    box.succeed(value)
}

private func tkyCAwaitOnErr(userData: UnsafeMutableRawPointer?, errorTag: UInt32, errorVal: TkyVal) {
    guard let userData else {
        tky_swift_release(errorVal)
        return
    }
    let box = Unmanaged<TkyCAwaitBox>.fromOpaque(userData).takeRetainedValue()
    box.fail(tag: errorTag, errorVal: errorVal)
}

private func tkyCAwaitOnCancel(userData: UnsafeMutableRawPointer?) {
    guard let userData else {
        return
    }
    let box = Unmanaged<TkyCAwaitBox>.fromOpaque(userData).takeRetainedValue()
    box.cancel()
}

public func tkyAwaitCAsync(
    invoke: @escaping @Sendable (TkySwiftContinuation) -> Void
) async throws -> TkyVal {
    let box = TkyCAwaitBox()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            box.setContinuation(continuation)
            let cont = TkySwiftContinuation(
                user_data: Unmanaged.passRetained(box).toOpaque(),
                on_ok: tkyCAwaitOnOk,
                on_err: tkyCAwaitOnErr,
                on_cancel: tkyCAwaitOnCancel,
                cancel_token: box.cancelToken
            )
            invoke(cont)
        }
    } onCancel: {
        box.triggerCancel()
    }
}
