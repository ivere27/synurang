import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)

public struct IpcHandshakeInfo: Sendable {
    public let version: UInt16
    public let flags: UInt16
    public let metadata: [IpcMetadataEntry]

    public init(version: UInt16, flags: UInt16, metadata: [IpcMetadataEntry]) {
        self.version = version
        self.flags = flags
        self.metadata = metadata
    }
}

public struct IpcHandshakeDecision: Sendable {
    public let status: UInt8
    public let message: String
    public let metadata: [IpcMetadataEntry]

    public init(status: UInt8 = 0, message: String = "", metadata: [IpcMetadataEntry] = []) {
        self.status = status
        self.message = message
        self.metadata = metadata
    }
}

public struct IpcServerOptions: Sendable {
    public var handshakeTimeoutMilliseconds: UInt64
    public var maxFramePayload: Int
    public var maxConnections: Int
    public var maxConcurrentCalls: Int
    public var handshake: (@Sendable (IpcHandshakeInfo) -> IpcHandshakeDecision)?

    public init(
        handshakeTimeoutMilliseconds: UInt64 = 5_000,
        maxFramePayload: Int = IpcWire.defaultMaxFramePayload,
        maxConnections: Int = 1024,
        maxConcurrentCalls: Int = 1024,
        handshake: (@Sendable (IpcHandshakeInfo) -> IpcHandshakeDecision)? = nil
    ) {
        self.handshakeTimeoutMilliseconds = handshakeTimeoutMilliseconds
        self.maxFramePayload = maxFramePayload
        self.maxConnections = max(1, maxConnections)
        self.maxConcurrentCalls = max(1, maxConcurrentCalls)
        self.handshake = handshake
    }
}

private enum IpcServerInboundItem: Sendable {
    case message(Data)
    case halfClose
}

public final class IpcServerCall: @unchecked Sendable {
    public let path: String
    public let requestStream: Bool
    public let responseStream: Bool
    public let metadata: [IpcMetadataEntry]

    fileprivate let id: UInt32
    private let maxPayload: Int
    private let sendRawFrame: @Sendable ([UInt8]) -> Bool

    private let lock = NSLock()
    private var inboundQueue: [IpcServerInboundItem?] = []
    private var inboundHead = 0
    private var inboundClosed = false
    private var finished = false
    private var receivedCount = 0
    private var sentCount = 0
    private var receiveWaiter: CheckedContinuation<Data?, Error>?
    private var cancelWaiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]
    private var cancelTimers: [UInt64: Task<Void, Never>] = [:]
    private var nextWaiterID: UInt64 = 0
    private var cancelError: ModuleRpcError?
    private var storedTrailers: [IpcMetadataEntry] = []

    fileprivate init(
        id: UInt32,
        path: String,
        requestStream: Bool,
        responseStream: Bool,
        metadata: [IpcMetadataEntry],
        maxPayload: Int,
        sendRawFrame: @escaping @Sendable ([UInt8]) -> Bool
    ) {
        self.id = id
        self.path = path
        self.requestStream = requestStream
        self.responseStream = responseStream
        self.metadata = metadata
        self.maxPayload = maxPayload
        self.sendRawFrame = sendRawFrame
    }

    public func metadataValue(_ key: String) -> Data? {
        IpcWire.findMetadataValue(metadata, key: key)
    }

    public func setTrailer(_ key: String, value: Data) {
        lock.lock()
        storedTrailers.append(IpcMetadataEntry(key: key, value: value))
        lock.unlock()
    }

    public func setTrailer(_ key: String, text: String) {
        setTrailer(key, value: Data(text.utf8))
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelError != nil
    }

    fileprivate var recordedCancelError: ModuleRpcError? {
        lock.lock()
        defer { lock.unlock() }
        return cancelError
    }

    fileprivate var responseCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sentCount
    }

    fileprivate var trailersSnapshot: [IpcMetadataEntry] {
        lock.lock()
        defer { lock.unlock() }
        return storedTrailers
    }

    fileprivate func markFinished() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    public func waitCancelled(timeoutMilliseconds: UInt64? = nil) async -> Bool {
        if let timeoutMilliseconds, timeoutMilliseconds == 0 {
            return isCancelled
        }
        if Task.isCancelled {
            return isCancelled
        }
        let waiterID = allocateWaiterID()
        return await withTaskCancellationHandler(operation: {
            if Task.isCancelled {
                return isCancelled
            }
            return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                var timerToCancel: Task<Void, Never>?
                lock.lock()
                if cancelError != nil {
                    lock.unlock()
                    cont.resume(returning: true)
                    return
                }
                if Task.isCancelled {
                    lock.unlock()
                    cont.resume(returning: false)
                    return
                }
                cancelWaiters[waiterID] = cont
                if let timeoutMilliseconds {
                    let (ns, overflow) = timeoutMilliseconds.multipliedReportingOverflow(by: 1_000_000)
                    let delayNs = overflow ? UInt64.max : ns
                    let timer = Task { [weak self] in
                        do { try await Task.sleep(nanoseconds: delayNs) } catch { return }
                        self?.resolveCancelWaiter(id: waiterID, result: false)
                    }
                    if cancelWaiters[waiterID] != nil {
                        cancelTimers[waiterID] = timer
                    } else {
                        timerToCancel = timer
                    }
                }
                lock.unlock()
                timerToCancel?.cancel()
            }
        }, onCancel: {
            self.resolveCancelWaiter(id: waiterID, result: self.isCancelled)
        })
    }

    public func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if let err = cancelError {
                lock.unlock()
                cont.resume(throwing: err)
                return
            }
            if inboundHead < inboundQueue.count, let item = inboundQueue[inboundHead] {
                inboundQueue[inboundHead] = nil
                inboundHead += 1
                if inboundHead == inboundQueue.count {
                    inboundQueue.removeAll(keepingCapacity: inboundQueue.capacity <= 64)
                    inboundHead = 0
                } else if inboundHead >= 64 && inboundHead * 2 >= inboundQueue.count {
                    inboundQueue.removeFirst(inboundHead)
                    inboundHead = 0
                }
                lock.unlock()
                switch item {
                case .message(let data):
                    cont.resume(returning: data)
                case .halfClose:
                    cont.resume(returning: nil)
                }
                return
            }
            if inboundClosed {
                lock.unlock()
                cont.resume(returning: nil)
                return
            }
            if receiveWaiter != nil {
                lock.unlock()
                cont.resume(throwing: ModuleRpcError(code: 9, message: "Concurrent receive() calls are unsupported"))
                return
            }
            receiveWaiter = cont
            lock.unlock()
        }
    }

    public func receiveOne() async throws -> Data {
        guard let data = try await receive() else {
            throw ModuleRpcError(code: 3, message: "Missing request message")
        }
        return data
    }

    public func send(_ data: Data) async throws {
        lock.lock()
        if let err = cancelError {
            lock.unlock()
            throw err
        }
        if finished {
            lock.unlock()
            throw ModuleRpcError(code: 13, message: "RPC call has already finished")
        }
        if !responseStream && sentCount >= 1 {
            lock.unlock()
            let err = ModuleRpcError(code: 13, message: "Multiple responses for unary RPC")
            cancel(error: err)
            throw err
        }
        guard data.count <= maxPayload else {
            lock.unlock()
            throw ModuleRpcError(code: 8, message: "IPC frame size \(data.count) exceeds limit \(maxPayload)")
        }
        sentCount += 1
        lock.unlock()

        do {
            let frame = try IpcWire.encodeFrame(callID: id, kind: IpcWire.kindMessage, payload: data, maxPayload: maxPayload)
            if !sendRawFrame(frame) {
                lock.lock()
                sentCount -= 1
                lock.unlock()
                let err = ModuleRpcError(code: 14, message: "IPC connection closed")
                cancel(error: err)
                throw err
            }
        } catch {
            lock.lock()
            sentCount -= 1
            lock.unlock()
            throw error
        }
    }

    fileprivate func enqueueMessage(_ data: Data) {
        var waiter: CheckedContinuation<Data?, Error>?
        var protocolError: ModuleRpcError?

        lock.lock()
        if cancelError != nil || inboundClosed {
            lock.unlock()
            return
        }
        if !requestStream && receivedCount >= 1 {
            protocolError = ModuleRpcError(code: 3, message: "Multiple request messages for non-streaming RPC")
        } else {
            receivedCount += 1
            if let existing = receiveWaiter {
                receiveWaiter = nil
                waiter = existing
            } else {
                inboundQueue.append(.message(data))
            }
        }
        lock.unlock()

        if let protocolError {
            cancel(error: protocolError)
            return
        }
        waiter?.resume(returning: data)
    }

    fileprivate func enqueueHalfClose() {
        var waiter: CheckedContinuation<Data?, Error>?
        var protocolError: ModuleRpcError?

        lock.lock()
        if cancelError != nil || inboundClosed {
            lock.unlock()
            return
        }
        if !requestStream && receivedCount != 1 {
            protocolError = ModuleRpcError(code: 3, message: "Unary RPC requires exactly one request message")
        } else {
            inboundClosed = true
            if let existing = receiveWaiter {
                receiveWaiter = nil
                waiter = existing
            } else {
                inboundQueue.append(.halfClose)
            }
        }
        lock.unlock()

        if let protocolError {
            cancel(error: protocolError)
            return
        }
        waiter?.resume(returning: nil)
    }

    fileprivate func cancel(error: ModuleRpcError) {
        let waiter: CheckedContinuation<Data?, Error>?
        let waiters: [CheckedContinuation<Bool, Never>]
        let timers: [Task<Void, Never>]
        lock.lock()
        if cancelError != nil {
            lock.unlock()
            return
        }
        cancelError = error
        inboundClosed = true
        inboundQueue.removeAll(keepingCapacity: false)
        inboundHead = 0
        waiter = receiveWaiter
        receiveWaiter = nil
        waiters = Array(cancelWaiters.values)
        cancelWaiters.removeAll()
        timers = Array(cancelTimers.values)
        cancelTimers.removeAll()
        lock.unlock()

        for timer in timers {
            timer.cancel()
        }
        waiter?.resume(throwing: error)
        for w in waiters {
            w.resume(returning: true)
        }
    }

    private func allocateWaiterID() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        nextWaiterID &+= 1
        return nextWaiterID
    }

    private func resolveCancelWaiter(id: UInt64, result: Bool) {
        lock.lock()
        let cont = cancelWaiters.removeValue(forKey: id)
        let timer = cancelTimers.removeValue(forKey: id)
        lock.unlock()
        timer?.cancel()
        cont?.resume(returning: result)
    }
}

private struct IpcServerMethod: Sendable {
    let requestStream: Bool
    let responseStream: Bool
    let handler: @Sendable (IpcServerCall) async throws -> Void
}

private final class IpcServerConnection: @unchecked Sendable {
    private weak var server: IpcServer?
    private let stream: PosixStream
    private let maxPayload: Int
    private let maxConcurrentCalls: Int
    private let handshakeTimeoutMs: UInt64
    private let handshakeHandler: (@Sendable (IpcHandshakeInfo) -> IpcHandshakeDecision)?

    private let lock = NSLock()
    private var handshakeDone = false
    private var handshakeRejected = false
    private var draining = false
    private var closed = false
    private var calls: [UInt32: IpcServerCall] = [:]
    private var deadlineTasks: [UInt32: Task<Void, Never>] = [:]
    private var handshakeTimer: Task<Void, Never>?

    init(
        server: IpcServer,
        stream: PosixStream,
        maxPayload: Int,
        maxConcurrentCalls: Int,
        handshakeTimeoutMs: UInt64,
        handshakeHandler: (@Sendable (IpcHandshakeInfo) -> IpcHandshakeDecision)?
    ) {
        self.server = server
        self.stream = stream
        self.maxPayload = maxPayload
        self.maxConcurrentCalls = max(1, maxConcurrentCalls)
        self.handshakeTimeoutMs = handshakeTimeoutMs
        self.handshakeHandler = handshakeHandler
    }

    func start() {
        if handshakeTimeoutMs > 0 {
            let (ns, overflow) = handshakeTimeoutMs.multipliedReportingOverflow(by: 1_000_000)
            let delayNs = overflow ? UInt64.max : ns
            let timer = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: delayNs) } catch { return }
                self?.onHandshakeTimeout()
            }
            lock.lock()
            handshakeTimer = timer
            lock.unlock()
        }

        let hsLimit = min(maxPayload, IpcWire.maxHandshakePayload)
        stream.start(
            maxPayload: maxPayload,
            initialMaxPayload: hsLimit,
            onFrame: { [weak self] frame in
                self?.handleFrame(frame)
            },
            onClose: { [weak self] _ in
                self?.handleStreamClosed()
            }
        )
    }

    func waitClosed() async {
        await stream.waitClosed()
    }

    func beginDrain(force: Bool) {
        let shouldSendGoAway: Bool
        let active: [IpcServerCall]
        let timers: [Task<Void, Never>]
        let shouldCloseGracefully: Bool

        lock.lock()
        let alreadyDraining = draining
        draining = true
        shouldSendGoAway = handshakeDone && !handshakeRejected && (!alreadyDraining || force)
        if force {
            active = Array(calls.values)
            timers = Array(deadlineTasks.values)
            calls.removeAll()
            deadlineTasks.removeAll()
            shouldCloseGracefully = false
        } else {
            active = []
            timers = []
            shouldCloseGracefully = handshakeDone && calls.isEmpty
        }
        let closeImmediately = force || (!handshakeDone && !handshakeRejected)
        lock.unlock()

        for timer in timers {
            timer.cancel()
        }
        if force {
            let err = ModuleRpcError(code: 14, message: "Server shutting down")
            for call in active {
                call.cancel(error: err)
            }
            if shouldSendGoAway,
               let goAway = try? IpcWire.encodeGoAway(
                   reason: IpcWire.goAwayForce,
                   message: "server shutting down",
                   maxPayload: maxPayload
               ) {
                stream.enqueueFinalAndClose(goAway, drainTimeoutMilliseconds: 200)
            } else {
                stream.close(graceful: false)
            }
            return
        }

        if shouldSendGoAway,
           let goAway = try? IpcWire.encodeGoAway(
               reason: IpcWire.goAwayDrain,
               message: "server shutting down",
               maxPayload: maxPayload
           ) {
            _ = stream.enqueue(goAway)
        }
        if closeImmediately {
            stream.close(graceful: false)
        } else if shouldCloseGracefully {
            stream.close(graceful: true, drainTimeoutMilliseconds: 500)
        }
    }

    private func onHandshakeTimeout() {
        lock.lock()
        let needClose = !handshakeDone && !closed
        handshakeRejected = true
        lock.unlock()
        if needClose {
            stream.close(graceful: false)
        }
    }

    private func handleFrame(_ frame: IpcFrame) {
        lock.lock()
        let isDone = handshakeDone
        let isRejected = handshakeRejected
        lock.unlock()

        if isRejected {
            return
        }
        if !isDone {
            handleHello(frame)
            return
        }

        switch frame.kind {
        case IpcWire.kindOpen:
            handleOpen(frame)
        case IpcWire.kindMessage:
            lock.lock()
            let call = calls[frame.callID]
            lock.unlock()
            call?.enqueueMessage(frame.payload.isEmpty ? Data() : Data(frame.payload))
        case IpcWire.kindHalfClose:
            lock.lock()
            let call = calls[frame.callID]
            lock.unlock()
            call?.enqueueHalfClose()
        case IpcWire.kindCancel:
            let code = IpcWire.decodeCancel(frame.payload)
            lock.lock()
            let call = calls[frame.callID]
            lock.unlock()
            call?.cancel(error: ModuleRpcError(
                code: code,
                message: code == 4 ? "Deadline exceeded" : "Call cancelled"
            ))
        default:
            break
        }
    }

    private func handleHello(_ frame: IpcFrame) {
        lock.lock()
        let timer = handshakeTimer
        handshakeTimer = nil
        lock.unlock()
        timer?.cancel()

        guard frame.callID == 0 && frame.kind == IpcWire.kindHello else {
            lock.lock()
            handshakeRejected = true
            lock.unlock()
            stream.close(graceful: false)
            return
        }

        let hello: IpcHelloPayload
        do {
            hello = try IpcWire.decodeHello(frame.payload)
        } catch {
            lock.lock()
            handshakeRejected = true
            lock.unlock()
            stream.close(graceful: false)
            return
        }

        let decision: IpcHandshakeDecision
        if hello.version != IpcWire.protocolVersion {
            decision = IpcHandshakeDecision(status: 1, message: "Unsupported SIPC version \(hello.version)")
        } else if let handshakeHandler {
            decision = handshakeHandler(IpcHandshakeInfo(
                version: hello.version,
                flags: hello.flags,
                metadata: hello.metadata
            ))
        } else {
            decision = IpcHandshakeDecision()
        }

        let hsLimit = min(maxPayload, IpcWire.maxHandshakePayload)
        guard let ackBytes = try? IpcWire.encodeHelloAck(
            status: decision.status,
            message: decision.message,
            metadata: decision.metadata,
            maxPayload: hsLimit
        ) else {
            lock.lock()
            handshakeRejected = true
            lock.unlock()
            stream.close(graceful: false)
            return
        }

        _ = stream.enqueue(ackBytes)
        if decision.status != 0 {
            lock.lock()
            handshakeRejected = true
            lock.unlock()
            stream.close(graceful: true, drainTimeoutMilliseconds: 500)
            return
        }

        let drainAction: (drain: Bool, force: Bool)
        lock.lock()
        handshakeDone = true
        let srvDraining = server?.isDraining ?? true
        let srvForced = server?.isForced ?? true
        drainAction = (draining || srvDraining, srvForced)
        lock.unlock()
        stream.setMaxPayload(maxPayload)
        if drainAction.force {
            beginDrain(force: true)
        } else if drainAction.drain {
            beginDrain(force: false)
        }
    }

    private func handleOpen(_ frame: IpcFrame) {
        let callID = frame.callID
        guard callID != 0 else { return }

        lock.lock()
        let isDraining = draining || (server?.isDraining ?? true)
        lock.unlock()
        if isDraining {
            sendTerminal(callID: callID, code: 14, message: "Server is draining", details: nil, trailers: [])
            return
        }

        let open: IpcOpenPayload
        do {
            open = try IpcWire.decodeOpen(frame.payload)
        } catch let err as ModuleRpcError {
            sendTerminal(callID: callID, code: err.code, message: err.description, details: nil, trailers: [])
            return
        } catch {
            sendTerminal(callID: callID, code: 3, message: String(describing: error), details: nil, trailers: [])
            return
        }

        lock.lock()
        let isDuplicate = calls[callID] != nil
        let isAtLimit = calls.count >= maxConcurrentCalls
        lock.unlock()
        if isDuplicate {
            sendTerminal(callID: callID, code: 3, message: "Duplicate call_id", details: nil, trailers: [])
            return
        }
        if isAtLimit {
            sendTerminal(callID: callID, code: 8, message: "Too many concurrent calls", details: nil, trailers: [])
            return
        }
        guard let method = server?.method(for: open.path) else {
            sendTerminal(callID: callID, code: 12, message: "Unknown RPC method", details: nil, trailers: [])
            return
        }
        if open.hasShape && (open.requestStream != method.requestStream || open.responseStream != method.responseStream) {
            sendTerminal(callID: callID, code: 3, message: "RPC cardinality does not match the service", details: nil, trailers: [])
            return
        }
        if open.timeoutMilliseconds == 0 {
            sendTerminal(callID: callID, code: 4, message: "Deadline exceeded", details: nil, trailers: [])
            return
        }

        let call = IpcServerCall(
            id: callID,
            path: open.path,
            requestStream: method.requestStream,
            responseStream: method.responseStream,
            metadata: open.metadata,
            maxPayload: maxPayload,
            sendRawFrame: { [weak stream] bytes in
                stream?.enqueue(bytes) ?? false
            }
        )

        lock.lock()
        if calls[callID] != nil {
            lock.unlock()
            sendTerminal(callID: callID, code: 3, message: "Duplicate call_id", details: nil, trailers: [])
            return
        }
        if calls.count >= maxConcurrentCalls {
            lock.unlock()
            sendTerminal(callID: callID, code: 8, message: "Too many concurrent calls", details: nil, trailers: [])
            return
        }
        if draining || (server?.isDraining ?? true) {
            lock.unlock()
            sendTerminal(callID: callID, code: 14, message: "Server is draining", details: nil, trailers: [])
            return
        }
        calls[callID] = call
        lock.unlock()

        if let timeoutMs = open.timeoutMilliseconds {
            let (ns, overflow) = timeoutMs.multipliedReportingOverflow(by: 1_000_000)
            let delayNs = overflow ? UInt64.max : ns
            let timer = Task { [weak call] in
                do { try await Task.sleep(nanoseconds: delayNs) } catch { return }
                call?.cancel(error: ModuleRpcError(code: 4, message: "Deadline exceeded"))
            }
            lock.lock()
            if calls[callID] === call {
                deadlineTasks[callID] = timer
            } else {
                timer.cancel()
            }
            lock.unlock()
        }

        Task { [weak self] in
            guard let self else { return }
            await self.runCall(call: call, handler: method.handler)
        }
    }

    private func runCall(call: IpcServerCall, handler: @escaping @Sendable (IpcServerCall) async throws -> Void) async {
        var handlerError: Error?
        do {
            try await handler(call)
        } catch {
            handlerError = error
        }

        call.markFinished()
        let trailers = call.trailersSnapshot
        // Preserve any recorded cancel, timeout, or protocol-violation error even if handler returned normally.
        if let recorded = call.recordedCancelError {
            let normCode: Int32 = (recorded.code >= 1 && recorded.code <= 16) ? recorded.code : 2
            let details = recorded.details.isEmpty
                ? IpcWire.encodeCoreError(grpcCode: normCode, message: recorded.description)
                : recorded.details
            sendTerminal(callID: call.id, code: normCode, message: recorded.description, details: details, trailers: trailers)
        } else if let rpcErr = handlerError as? ModuleRpcError {
            let normCode: Int32 = (rpcErr.code >= 1 && rpcErr.code <= 16) ? rpcErr.code : 2
            let details = rpcErr.details.isEmpty
                ? IpcWire.encodeCoreError(grpcCode: normCode, message: rpcErr.description)
                : rpcErr.details
            sendTerminal(callID: call.id, code: normCode, message: rpcErr.description, details: details, trailers: trailers)
        } else if handlerError is CancellationError {
            sendTerminal(callID: call.id, code: 1, message: "Call cancelled", details: nil, trailers: trailers)
        } else if let handlerError {
            sendTerminal(callID: call.id, code: 13, message: String(describing: handlerError), details: nil, trailers: trailers)
        } else if !call.responseStream && call.responseCount != 1 {
            sendTerminal(callID: call.id, code: 13, message: "Unary RPC must send exactly one response", details: nil, trailers: trailers)
        } else {
            sendTerminal(callID: call.id, code: 0, message: "", details: Data(), trailers: trailers)
        }

        let shouldCloseGracefully: Bool
        let timer: Task<Void, Never>?
        lock.lock()
        calls.removeValue(forKey: call.id)
        timer = deadlineTasks.removeValue(forKey: call.id)
        shouldCloseGracefully = draining && calls.isEmpty
        lock.unlock()
        timer?.cancel()

        if shouldCloseGracefully {
            stream.close(graceful: true, drainTimeoutMilliseconds: 500)
        }
    }

    private func sendTerminal(callID: UInt32, code: Int32, message: String, details: Data?, trailers: [IpcMetadataEntry]) {
        let codeByte: UInt8
        if code == 0 {
            codeByte = 0
        } else if code >= 1 && code <= 16 {
            codeByte = UInt8(code)
        } else {
            codeByte = 2
        }
        let resolvedDetails: Data
        if let details {
            resolvedDetails = details
        } else if codeByte == 0 {
            resolvedDetails = Data()
        } else {
            resolvedDetails = IpcWire.encodeCoreError(grpcCode: Int32(codeByte), message: message)
        }
        if let frame = try? IpcWire.encodeTerminal(
            callID: callID,
            code: codeByte,
            details: resolvedDetails,
            trailers: trailers,
            maxPayload: maxPayload
        ) {
            _ = stream.enqueue(frame)
            return
        }
        let fallbackDetails = IpcWire.encodeCoreError(grpcCode: 13, message: "Terminal frame exceeds max payload")
        if let fallback = try? IpcWire.encodeTerminal(
            callID: callID,
            code: 13,
            details: fallbackDetails,
            trailers: [],
            maxPayload: maxPayload
        ) {
            _ = stream.enqueue(fallback)
        }
    }

    private func handleStreamClosed() {
        let active: [IpcServerCall]
        let timers: [Task<Void, Never>]
        let hsTimer: Task<Void, Never>?
        lock.lock()
        closed = true
        active = Array(calls.values)
        calls.removeAll()
        timers = Array(deadlineTasks.values)
        deadlineTasks.removeAll()
        hsTimer = handshakeTimer
        handshakeTimer = nil
        lock.unlock()

        hsTimer?.cancel()
        for timer in timers {
            timer.cancel()
        }
        let err = ModuleRpcError(code: 14, message: "IPC connection closed")
        for call in active {
            call.cancel(error: err)
        }
        server?.removeConnection(self)
    }
}

public final class IpcServer: @unchecked Sendable {
    private let options: IpcServerOptions
    private let maxPayload: Int

    private let lock = NSLock()
    private var methods: [String: IpcServerMethod] = [:]
    private var listeners: [PosixListener] = []
    private var connections: [ObjectIdentifier: IpcServerConnection] = [:]
    private var draining = false
    private var forced = false

    public init(options: IpcServerOptions = .init()) {
        self.options = options
        self.maxPayload = IpcWire.clampMaxPayload(options.maxFramePayload)
    }

    deinit {
        lock.lock()
        draining = true
        forced = true
        let listenerSnapshot = listeners
        listeners.removeAll()
        let connSnapshot = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        for listener in listenerSnapshot {
            listener.stop()
        }
        for conn in connSnapshot {
            conn.beginDrain(force: true)
        }
    }

    fileprivate var isDraining: Bool {
        lock.lock()
        defer { lock.unlock() }
        return draining
    }

    fileprivate var isForced: Bool {
        lock.lock()
        defer { lock.unlock() }
        return forced
    }

    fileprivate func method(for path: String) -> IpcServerMethod? {
        lock.lock()
        defer { lock.unlock() }
        return methods[path]
    }

    public func register(
        path: String,
        requestStream: Bool,
        responseStream: Bool,
        handler: @escaping @Sendable (IpcServerCall) async throws -> Void
    ) {
        precondition(!path.isEmpty && path.hasPrefix("/") && !path.utf8.contains(0), "Method path must start with '/' and contain no NUL")
        lock.lock()
        methods[path] = IpcServerMethod(
            requestStream: requestStream,
            responseStream: responseStream,
            handler: handler
        )
        lock.unlock()
    }

    public func listen(_ endpoint: String) async throws -> String {
        let parsed = try IpcEndpoint.parse(endpoint, allowPortZero: true)
        lock.lock()
        let alreadyDraining = draining
        lock.unlock()
        guard !alreadyDraining else {
            throw ModuleRpcError(code: 14, message: "IPC server is stopped")
        }

        let listener = try await IpcSocketIO.listenAsync(endpoint: parsed)
        lock.lock()
        if draining {
            lock.unlock()
            listener.stop()
            throw ModuleRpcError(code: 14, message: "IPC server is stopped")
        }
        listeners.append(listener)
        lock.unlock()

        listener.start { [weak self] stream in
            self?.accept(stream: stream)
        }
        return listener.canonicalEndpoint
    }

    public func serveChild() async throws {
        let raw = ProcessInfo.processInfo.environment[IpcWire.envVarIPC] ?? ""
        let target = try IpcChildEndpoint.parse(raw)
        let stream: PosixStream
        switch target {
        case .fd(let fd):
            stream = try IpcSocketIO.adoptFD(fd)
        case .endpoint(let ep):
            stream = try await IpcSocketIO.connectAsync(endpoint: ep, timeoutMilliseconds: nil)
        }
        if let conn = attach(stream: stream, enforceLimit: false) {
            await conn.waitClosed()
        }
    }

    public func gracefulStop(timeoutMilliseconds: UInt64 = 5_000) async {
        let listenerSnapshot: [PosixListener]
        lock.lock()
        draining = true
        listenerSnapshot = listeners
        listeners.removeAll()
        lock.unlock()

        for listener in listenerSnapshot {
            listener.stop()
        }
        for listener in listenerSnapshot {
            await listener.waitClosed()
        }

        let connSnapshot: [IpcServerConnection]
        lock.lock()
        connSnapshot = Array(connections.values)
        lock.unlock()
        for conn in connSnapshot {
            conn.beginDrain(force: false)
        }

        let waiter = Task {
            for conn in connSnapshot {
                await conn.waitClosed()
            }
        }
        var timeoutTask: Task<Void, Never>?
        if timeoutMilliseconds > 0 {
            let (ns, overflow) = timeoutMilliseconds.multipliedReportingOverflow(by: 1_000_000)
            let delayNs = overflow ? UInt64.max : ns
            timeoutTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: delayNs) } catch { return }
                await self?.stop()
            }
        }
        await waiter.value
        timeoutTask?.cancel()
    }

    public func stop() async {
        let listenerSnapshot: [PosixListener]
        let initialConns: [IpcServerConnection]
        lock.lock()
        draining = true
        forced = true
        listenerSnapshot = listeners
        listeners.removeAll()
        initialConns = Array(connections.values)
        lock.unlock()

        for listener in listenerSnapshot {
            listener.stop()
        }
        for conn in initialConns {
            conn.beginDrain(force: true)
        }
        for listener in listenerSnapshot {
            await listener.waitClosed()
        }

        let finalConns: [IpcServerConnection]
        lock.lock()
        finalConns = Array(connections.values)
        lock.unlock()
        for conn in finalConns {
            conn.beginDrain(force: true)
        }
        for conn in finalConns {
            await conn.waitClosed()
        }
        for conn in initialConns {
            await conn.waitClosed()
        }
    }

    private func accept(stream: PosixStream) {
        _ = attach(stream: stream, enforceLimit: true)
    }

    private func attach(stream: PosixStream, enforceLimit: Bool) -> IpcServerConnection? {
        let conn = IpcServerConnection(
            server: self,
            stream: stream,
            maxPayload: maxPayload,
            maxConcurrentCalls: options.maxConcurrentCalls,
            handshakeTimeoutMs: options.handshakeTimeoutMilliseconds,
            handshakeHandler: options.handshake
        )
        let id = ObjectIdentifier(conn)
        let drainNow: (drain: Bool, force: Bool)
        lock.lock()
        if enforceLimit && !draining && connections.count >= options.maxConnections {
            lock.unlock()
            stream.close(graceful: false)
            return nil
        }
        connections[id] = conn
        drainNow = (draining, forced)
        lock.unlock()

        conn.start()
        if drainNow.force {
            conn.beginDrain(force: true)
        } else if drainNow.drain {
            conn.beginDrain(force: false)
        }
        return conn
    }

    fileprivate func removeConnection(_ conn: IpcServerConnection) {
        lock.lock()
        connections.removeValue(forKey: ObjectIdentifier(conn))
        lock.unlock()
    }
}

#endif
