import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)

public struct IpcClientOptions: Sendable {
    public var helloMetadata: [IpcMetadataEntry]
    public var handshakeTimeoutMilliseconds: UInt64
    public var maxFramePayload: Int

    public init(
        helloMetadata: [IpcMetadataEntry] = [],
        handshakeTimeoutMilliseconds: UInt64 = 5_000,
        maxFramePayload: Int = IpcWire.defaultMaxFramePayload
    ) {
        self.helloMetadata = helloMetadata
        self.handshakeTimeoutMilliseconds = handshakeTimeoutMilliseconds
        self.maxFramePayload = maxFramePayload
    }
}

private enum IpcCallEvent: Sendable {
    case message(Data)
    case terminal(ModuleRpcError?, [IpcMetadataEntry])
}

private final class HandshakeWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    private var pending: Result<IpcHelloAckPayload, Error>?
    private var continuation: CheckedContinuation<IpcHelloAckPayload, Error>?

    func complete(_ result: Result<IpcHelloAckPayload, Error>) {
        let cont: CheckedContinuation<IpcHelloAckPayload, Error>?
        lock.lock()
        if resolved {
            lock.unlock()
            return
        }
        resolved = true
        cont = continuation
        continuation = nil
        if cont == nil {
            pending = result
        }
        lock.unlock()
        cont?.resume(with: result)
    }

    func wait() async throws -> IpcHelloAckPayload {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if let result = pending {
                pending = nil
                lock.unlock()
                cont.resume(with: result)
            } else {
                continuation = cont
                lock.unlock()
            }
        }
    }
}

private func ipcNanoseconds(forMilliseconds ms: UInt64) -> UInt64 {
    let (ns, overflow) = ms.multipliedReportingOverflow(by: 1_000_000)
    return overflow ? UInt64.max : ns
}

private final class WeakIpcCall: @unchecked Sendable {
    let token: UInt64
    weak var value: IpcCall?

    init(_ value: IpcCall, token: UInt64) {
        self.token = token
        self.value = value
    }
}

public final class IpcClient: ModuleCallTransport, @unchecked Sendable {
    private let stream: PosixStream
    private let maxPayload: Int

    private let lock = NSLock()
    private var alive = true
    private var draining = false
    private var handshakeDone = false
    private var helloAckMetadata: [IpcMetadataEntry] = []
    private var nextCallID: UInt32 = 0
    private var nextCallToken: UInt64 = 0
    private var calls: [UInt32: WeakIpcCall] = [:]
    private let handshakeWaiter = HandshakeWaiter()

    private init(stream: PosixStream, maxPayload: Int) {
        self.stream = stream
        self.maxPayload = IpcWire.clampMaxPayload(maxPayload)
    }

    deinit {
        stream.close(graceful: false)
    }

    public var isAlive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return alive
    }

    public var isDraining: Bool {
        lock.lock()
        defer { lock.unlock() }
        return draining
    }

    public var helloMetadata: [IpcMetadataEntry] {
        lock.lock()
        defer { lock.unlock() }
        return helloAckMetadata
    }

    public static func connect(_ endpoint: String, options: IpcClientOptions = .init()) async throws -> IpcClient {
        if Task.isCancelled {
            throw ModuleRpcError(code: 1, message: "Call cancelled")
        }
        let parsed = try IpcEndpoint.parse(endpoint, allowPortZero: false)
        let timeoutMs = options.handshakeTimeoutMilliseconds > 0 ? options.handshakeTimeoutMilliseconds : nil
        let stream = try await IpcSocketIO.connectAsync(endpoint: parsed, timeoutMilliseconds: timeoutMs)
        if Task.isCancelled {
            stream.close(graceful: false)
            throw ModuleRpcError(code: 1, message: "Call cancelled")
        }
        return try await fromStream(stream, options: options)
    }

    public static func fromFileDescriptor(_ fd: Int32, options: IpcClientOptions = .init()) async throws -> IpcClient {
        let stream = try IpcSocketIO.adoptFD(fd)
        return try await fromStream(stream, options: options)
    }

    #if os(macOS) || os(Linux)
    public static func spawn(
        _ executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        options: IpcClientOptions = .init()
    ) async throws -> IpcProcess {
        let (parentFD, pid) = try IpcPosixSpawn.spawnSocketpair(
            executable: executable,
            arguments: arguments,
            environment: environment
        )
        let stream: PosixStream
        do {
            stream = try PosixStream(fd: parentFD)
        } catch {
            #if canImport(Darwin)
            _ = Darwin.close(parentFD)
            #elseif canImport(Glibc)
            _ = Glibc.close(parentFD)
            #elseif canImport(Musl)
            _ = Musl.close(parentFD)
            #endif
            await IpcProcess.terminateAsync(pid: pid)
            throw error
        }
        do {
            let client = try await fromStream(stream, options: options)
            return IpcProcess(client: client, pid: pid)
        } catch {
            await IpcProcess.terminateAsync(pid: pid)
            throw error
        }
    }
    #endif

    static func fromStream(_ stream: PosixStream, options: IpcClientOptions) async throws -> IpcClient {
        let maxPayload = IpcWire.clampMaxPayload(options.maxFramePayload)
        let hsLimit = min(maxPayload, IpcWire.maxHandshakePayload)
        // Validate HELLO frame size synchronously before starting worker threads.
        let helloBytes: [UInt8]
        do {
            helloBytes = try IpcWire.encodeHello(metadata: options.helloMetadata, maxPayload: hsLimit)
        } catch {
            stream.close(graceful: false)
            throw error
        }

        let client = IpcClient(stream: stream, maxPayload: maxPayload)
        stream.start(
            maxPayload: maxPayload,
            initialMaxPayload: hsLimit,
            onFrame: { [weak client] frame in
                client?.handleFrame(frame)
            },
            onClose: { [weak client] error in
                client?.failAll(error)
            }
        )

        guard stream.enqueue(helloBytes) else {
            stream.close(graceful: false)
            await stream.waitClosed()
            throw ModuleRpcError(code: 14, message: "IPC connection closed before HELLO")
        }

        var timeoutTask: Task<Void, Never>?
        if options.handshakeTimeoutMilliseconds > 0 {
            let delayNs = ipcNanoseconds(forMilliseconds: options.handshakeTimeoutMilliseconds)
            timeoutTask = Task { [weak client] in
                do { try await Task.sleep(nanoseconds: delayNs) } catch { return }
                client?.handshakeWaiter.complete(.failure(ModuleRpcError(code: 4, message: "IPC handshake timed out")))
                stream.close(graceful: false)
            }
        }
        defer { timeoutTask?.cancel() }

        do {
            _ = try await withTaskCancellationHandler(operation: {
                if Task.isCancelled {
                    throw ModuleRpcError(code: 1, message: "Call cancelled")
                }
                return try await client.handshakeWaiter.wait()
            }, onCancel: {
                client.handshakeWaiter.complete(.failure(ModuleRpcError(code: 1, message: "Call cancelled")))
                stream.close(graceful: false)
            })
            return client
        } catch {
            client.failAll(error as? ModuleRpcError ?? ModuleRpcError(code: 14, message: String(describing: error)))
            stream.close(graceful: false)
            await stream.waitClosed()
            throw error
        }
    }

    public func open(
        path: String,
        requestStream: Bool,
        responseStream: Bool,
        options: ModuleCallOptions = .init()
    ) async throws -> any ModuleCallChannel {
        if Task.isCancelled {
            throw ModuleRpcError(code: 1, message: "Call cancelled")
        }
        guard !path.isEmpty, path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw ModuleRpcError(code: 3, message: "Method path must start with '/' and contain no NUL")
        }
        if options.timeoutMilliseconds == 0 {
            throw ModuleRpcError(code: 4, message: "Deadline exceeded")
        }
        let normalizedTimeout = options.timeoutMilliseconds.map { $0 == UInt64.max ? UInt64.max - 1 : $0 }

        // Encode and validate OPEN payload against maxPayload before registering any call ID.
        var openBytes = try IpcWire.encodeOpen(
            callID: 1,
            path: path,
            requestStream: requestStream,
            responseStream: responseStream,
            hasShape: true,
            timeoutMilliseconds: normalizedTimeout,
            metadata: options.metadata,
            maxPayload: maxPayload
        )

        let call: IpcCall
        let callID: UInt32
        let callToken: UInt64
        lock.lock()
        guard alive else {
            lock.unlock()
            throw ModuleRpcError(code: 14, message: "IPC connection closed")
        }
        guard !draining else {
            lock.unlock()
            throw ModuleRpcError(code: 14, message: "IPC server is draining")
        }
        guard let allocated = allocateCallIDLocked() else {
            lock.unlock()
            throw ModuleRpcError(code: 8, message: "Exhausted active IPC call IDs")
        }
        callID = allocated
        nextCallToken &+= 1
        callToken = nextCallToken
        call = IpcCall(client: self, id: callID, token: callToken, maxPayload: maxPayload)
        calls[callID] = WeakIpcCall(call, token: callToken)
        lock.unlock()

        openBytes[4] = UInt8(truncatingIfNeeded: callID >> 24)
        openBytes[5] = UInt8(truncatingIfNeeded: callID >> 16)
        openBytes[6] = UInt8(truncatingIfNeeded: callID >> 8)
        openBytes[7] = UInt8(truncatingIfNeeded: callID)

        guard stream.enqueue(openBytes) else {
            removeCall(callID, token: callToken)
            throw ModuleRpcError(code: 14, message: "IPC connection closed")
        }

        if let timeoutMs = normalizedTimeout {
            call.startDeadline(timeoutMilliseconds: timeoutMs)
        }
        if Task.isCancelled {
            call.cancelSync(code: 1)
            throw ModuleRpcError(code: 1, message: "Call cancelled")
        }
        return call
    }

    public func unary(path: String, request: Data, options: ModuleCallOptions = .init()) async throws -> Data {
        try await ModuleClient.unary(
            transport: self,
            path: path,
            request: request,
            encode: { $0 },
            decode: { $0 },
            options: options
        )
    }

    public func close() async {
        failAll(ModuleRpcError(code: 14, message: "IPC client closed"))
        stream.close(graceful: false)
        await stream.waitClosed()
    }

    fileprivate func sendFrame(_ bytes: [UInt8]) -> Bool {
        stream.enqueue(bytes)
    }

    fileprivate func removeCall(_ id: UInt32, token: UInt64) {
        lock.lock()
        if calls[id]?.token == token {
            calls.removeValue(forKey: id)
        }
        lock.unlock()
    }

    private func allocateCallIDLocked() -> UInt32? {
        for _ in 0..<65_536 {
            nextCallID &+= 1
            if nextCallID == 0 {
                continue
            }
            if let existing = calls[nextCallID] {
                if existing.value == nil {
                    calls.removeValue(forKey: nextCallID)
                    return nextCallID
                }
                continue
            }
            return nextCallID
        }
        return nil
    }

    private func handleFrame(_ frame: IpcFrame) {
        lock.lock()
        let isHandshakeDone = handshakeDone
        lock.unlock()

        if !isHandshakeDone {
            guard frame.callID == 0 && frame.kind == IpcWire.kindHelloAck else {
                handshakeWaiter.complete(.failure(ModuleRpcError(
                    code: 13,
                    message: "Unexpected handshake frame kind \(frame.kind)"
                )))
                stream.close(graceful: false)
                return
            }
            do {
                let ack = try IpcWire.decodeHelloAck(frame.payload)
                guard ack.version == IpcWire.protocolVersion else {
                    throw ModuleRpcError(code: 13, message: "Unsupported SIPC version \(ack.version)")
                }
                guard ack.status == 0 else {
                    let msg = ack.message.isEmpty ? "IPC handshake rejected (status=\(ack.status))" : ack.message
                    throw ModuleRpcError(code: 7, message: msg)
                }
                lock.lock()
                handshakeDone = true
                helloAckMetadata = ack.metadata
                lock.unlock()
                stream.setMaxPayload(maxPayload)
                handshakeWaiter.complete(.success(ack))
            } catch {
                handshakeWaiter.complete(.failure(error))
                stream.close(graceful: false)
            }
            return
        }

        switch frame.kind {
        case IpcWire.kindMessage:
            lock.lock()
            let call = calls[frame.callID]?.value
            lock.unlock()
            call?.deliverMessage(frame.payload.isEmpty ? Data() : Data(frame.payload))

        case IpcWire.kindTerminal:
            lock.lock()
            let call = calls.removeValue(forKey: frame.callID)?.value
            lock.unlock()
            guard let call else { return }
            do {
                let term = try IpcWire.decodeTerminal(frame.payload)
                if term.code != 0 {
                    let normCode: Int32 = (term.code >= 1 && term.code <= 16) ? Int32(term.code) : 2
                    call.deliverTerminal(
                        error: IpcWire.decodeCoreError(code: normCode, details: term.details),
                        trailers: term.trailers
                    )
                } else {
                    call.deliverTerminal(error: nil, trailers: term.trailers)
                }
            } catch let err as ModuleRpcError {
                call.deliverTerminal(error: err, trailers: [])
            } catch {
                call.deliverTerminal(
                    error: ModuleRpcError(code: 13, message: String(describing: error)),
                    trailers: []
                )
            }

        case IpcWire.kindGoAway:
            guard frame.callID == 0 else { return }
            let ga: IpcGoAwayPayload
            do {
                ga = try IpcWire.decodeGoAway(frame.payload)
            } catch let err as ModuleRpcError {
                failAll(err)
                stream.close(graceful: false)
                return
            } catch {
                failAll(ModuleRpcError(code: 13, message: String(describing: error)))
                stream.close(graceful: false)
                return
            }
            lock.lock()
            draining = true
            lock.unlock()
            if ga.reason == IpcWire.goAwayForce {
                let msg = ga.message.isEmpty ? "Server forced shutdown" : ga.message
                failAll(ModuleRpcError(code: 14, message: msg))
                stream.close(graceful: false)
            }

        default:
            break
        }
    }

    private func failAll(_ error: ModuleRpcError) {
        let active: [IpcCall]
        let notifyHandshake: Bool
        lock.lock()
        notifyHandshake = !handshakeDone
        if !alive {
            lock.unlock()
            if notifyHandshake {
                handshakeWaiter.complete(.failure(error))
            }
            return
        }
        alive = false
        active = calls.values.compactMap { $0.value }
        calls.removeAll()
        lock.unlock()

        if notifyHandshake {
            handshakeWaiter.complete(.failure(error))
        }
        for call in active {
            call.deliverTerminal(error: error, trailers: [])
        }
    }
}

public final class IpcCall: ModuleCallChannel, @unchecked Sendable {
    private let client: IpcClient
    private let id: UInt32
    private let token: UInt64
    private let maxPayload: Int

    private let lock = NSLock()
    private var queue: [IpcCallEvent?] = []
    private var queueHead = 0
    private var waiter: CheckedContinuation<IpcCallEvent, Error>?
    private var requestClosed = false
    private var halfClosed = false
    private var ended = false
    private var localError: ModuleRpcError?
    private var remoteError: ModuleRpcError?
    private var storedTrailers: [IpcMetadataEntry] = []
    private var deadlineTask: Task<Void, Never>?

    fileprivate init(client: IpcClient, id: UInt32, token: UInt64, maxPayload: Int) {
        self.client = client
        self.id = id
        self.token = token
        self.maxPayload = maxPayload
    }

    deinit {
        cancelSync(code: 1)
        client.removeCall(id, token: token)
    }

    fileprivate func startDeadline(timeoutMilliseconds: UInt64) {
        let delayNs = ipcNanoseconds(forMilliseconds: timeoutMilliseconds)
        let task = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delayNs) } catch { return }
            self?.cancelSync(code: 4)
        }
        lock.lock()
        if requestClosed || ended {
            lock.unlock()
            task.cancel()
            return
        }
        deadlineTask = task
        lock.unlock()
    }

    public func send(_ data: Data) async throws {
        if Task.isCancelled {
            cancelSync(code: 1)
            throw ModuleRpcError(code: 1, message: "Call cancelled")
        }
        lock.lock()
        if let localError {
            lock.unlock()
            throw localError
        }
        if requestClosed || halfClosed || ended {
            lock.unlock()
            throw ModuleRequestClosedError()
        }
        lock.unlock()

        let frame = try IpcWire.encodeFrame(callID: id, kind: IpcWire.kindMessage, payload: data, maxPayload: maxPayload)
        if !client.sendFrame(frame) {
            throw ModuleRpcError(code: 14, message: "IPC connection closed")
        }
    }

    public func halfClose() async throws {
        if Task.isCancelled {
            cancelSync(code: 1)
            throw ModuleRpcError(code: 1, message: "Call cancelled")
        }
        lock.lock()
        if let localError {
            lock.unlock()
            throw localError
        }
        if requestClosed || halfClosed || ended {
            lock.unlock()
            return
        }
        halfClosed = true
        lock.unlock()

        let frame = try IpcWire.encodeFrame(callID: id, kind: IpcWire.kindHalfClose, payload: [], maxPayload: maxPayload)
        if !client.sendFrame(frame) {
            throw ModuleRpcError(code: 14, message: "IPC connection closed")
        }
    }

    public func receive() async throws -> Data? {
        try await withTaskCancellationHandler(operation: {
            if Task.isCancelled {
                cancelSync(code: 1)
                throw ModuleRpcError(code: 1, message: "Call cancelled")
            }

            let event: IpcCallEvent = try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if let localError {
                    lock.unlock()
                    cont.resume(returning: .terminal(localError, storedTrailers))
                    return
                }
                if queueHead < queue.count, let next = queue[queueHead] {
                    queue[queueHead] = nil
                    queueHead += 1
                    if queueHead == queue.count {
                        queue.removeAll(keepingCapacity: queue.capacity <= 64)
                        queueHead = 0
                    } else if queueHead >= 64 && queueHead * 2 >= queue.count {
                        queue.removeFirst(queueHead)
                        queueHead = 0
                    }
                    lock.unlock()
                    cont.resume(returning: next)
                    return
                }
                if ended {
                    let err = remoteError
                    let tr = storedTrailers
                    lock.unlock()
                    cont.resume(returning: .terminal(err, tr))
                    return
                }
                if waiter != nil {
                    lock.unlock()
                    cont.resume(throwing: ModuleRpcError(code: 9, message: "Concurrent receive() calls are unsupported"))
                    return
                }
                if Task.isCancelled {
                    lock.unlock()
                    cancelSync(code: 1)
                    cont.resume(throwing: ModuleRpcError(code: 1, message: "Call cancelled"))
                    return
                }
                waiter = cont
                lock.unlock()
            }

            switch event {
            case .message(let data):
                return data
            case .terminal(let err, let tr):
                lock.lock()
                ended = true
                if !tr.isEmpty {
                    storedTrailers = tr
                }
                if remoteError == nil {
                    remoteError = err
                }
                let finalError = localError ?? err
                let timer = deadlineTask
                deadlineTask = nil
                lock.unlock()
                timer?.cancel()
                if let finalError {
                    throw finalError
                }
                return nil
            }
        }, onCancel: {
            self.cancelSync(code: 1)
        })
    }

    public func trailers() async -> [IpcMetadataEntry] {
        lock.lock()
        defer { lock.unlock() }
        return storedTrailers
    }

    public func cancel() async {
        cancelSync(code: 1)
    }

    public func close() async {
        cancelSync(code: 1)
    }

    fileprivate func deliverMessage(_ data: Data) {
        let cont: CheckedContinuation<IpcCallEvent, Error>?
        lock.lock()
        if requestClosed || ended {
            lock.unlock()
            return
        }
        if let waiting = waiter {
            waiter = nil
            cont = waiting
        } else {
            queue.append(.message(data))
            cont = nil
        }
        lock.unlock()
        cont?.resume(returning: .message(data))
    }

    fileprivate func deliverTerminal(error: ModuleRpcError?, trailers: [IpcMetadataEntry]) {
        let cont: CheckedContinuation<IpcCallEvent, Error>?
        let timer: Task<Void, Never>?
        lock.lock()
        if requestClosed {
            lock.unlock()
            return
        }
        requestClosed = true
        timer = deadlineTask
        deadlineTask = nil
        let event = IpcCallEvent.terminal(error, trailers)
        if let waiting = waiter {
            waiter = nil
            cont = waiting
        } else {
            queue.append(event)
            cont = nil
        }
        lock.unlock()
        timer?.cancel()
        cont?.resume(returning: event)
    }

    fileprivate func cancelSync(code: Int32) {
        let normalized: Int32 = (code >= 1 && code <= 16) ? code : 1
        let shouldSendCancel: Bool
        let cont: CheckedContinuation<IpcCallEvent, Error>?
        let timer: Task<Void, Never>?
        let err: ModuleRpcError

        lock.lock()
        timer = deadlineTask
        deadlineTask = nil
        if ended || requestClosed {
            lock.unlock()
            timer?.cancel()
            return
        }
        shouldSendCancel = true
        requestClosed = true
        ended = true
        queue.removeAll(keepingCapacity: false)
        queueHead = 0
        err = ModuleRpcError(code: normalized, message: normalized == 4 ? "Deadline exceeded" : "Call cancelled")
        if localError == nil {
            localError = err
        }
        cont = waiter
        waiter = nil
        lock.unlock()

        timer?.cancel()
        cont?.resume(returning: .terminal(err, []))
        if shouldSendCancel {
            client.removeCall(id, token: token)
            if let frame = try? IpcWire.encodeCancel(callID: id, code: normalized, maxPayload: maxPayload) {
                _ = client.sendFrame(frame)
            }
        }
    }
}

#if os(macOS) || os(Linux)
public final class IpcProcess: @unchecked Sendable {
    public let client: IpcClient
    public let processIdentifier: Int32

    private let pid: pid_t
    private let lock = NSLock()
    private var reaped = false

    fileprivate init(client: IpcClient, pid: pid_t) {
        self.client = client
        self.pid = pid
        self.processIdentifier = Int32(pid)
    }

    deinit {
        let shouldReap: Bool
        lock.lock()
        shouldReap = !reaped
        reaped = true
        lock.unlock()
        if shouldReap {
            let pid = self.pid
            DispatchQueue.global().async {
                IpcPosixSpawn.terminateAndReap(pid: pid)
            }
        }
    }

    public func close() async {
        await client.close()
        let shouldReap: Bool
        lock.lock()
        shouldReap = !reaped
        reaped = true
        lock.unlock()
        if shouldReap {
            await Self.terminateAsync(pid: pid)
        }
    }

    fileprivate static func terminateAsync(pid: pid_t) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                IpcPosixSpawn.terminateAndReap(pid: pid)
                continuation.resume()
            }
        }
    }
}
#endif

#endif
