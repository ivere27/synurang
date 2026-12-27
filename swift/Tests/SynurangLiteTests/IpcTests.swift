import XCTest
@testable import SynurangLite

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)

private func encodeValue(_ value: Int32) -> Data {
    if value == 0 { return Data() }
    var w = ProtoWriter()
    w.writeInt32(fieldNumber: 1, value: value)
    return w.data
}

private func decodeValue(_ data: Data) throws -> Int32 {
    if data.isEmpty { return 0 }
    var r = ProtoReader(data: data)
    while let tag = try r.readTag() {
        if tag.fieldNumber == 1 && tag.wire == .varint {
            return try r.readInt32()
        }
        try r.skip(wire: tag.wire)
    }
    return 0
}

private func decodeErrorAppCode(_ details: Data) -> Int32 {
    var r = ProtoReader(data: details)
    while true {
        do {
            guard let tag = try r.readTag() else { break }
            if tag.fieldNumber == 1 && tag.wire == .varint {
                return try r.readInt32()
            }
            try r.skip(wire: tag.wire)
        } catch {
            break
        }
    }
    return 0
}

private struct ValueSequence: AsyncSequence, Sendable {
    typealias Element = Int32
    let values: [Int32]

    struct Iterator: AsyncIteratorProtocol {
        let values: [Int32]
        var index = 0
        mutating func next() async -> Int32? {
            guard index < values.count else { return nil }
            defer { index += 1 }
            return values[index]
        }
    }

    func makeAsyncIterator() -> Iterator { Iterator(values: values) }
}

private actor StalledInputState {
    private var continuation: CheckedContinuation<Int32?, Never>?
    private(set) var cancelled = false

    func wait() async -> Int32? {
        if cancelled { return nil }
        return await withCheckedContinuation { continuation = $0 }
    }

    func cancel() {
        cancelled = true
        continuation?.resume(returning: nil)
        continuation = nil
    }
}

private struct StalledInput: AsyncSequence, Sendable {
    typealias Element = Int32
    let state: StalledInputState

    struct Iterator: AsyncIteratorProtocol {
        let state: StalledInputState
        var first = true

        mutating func next() async -> Int32? {
            if first {
                first = false
                return -2
            }
            let state = state
            return await withTaskCancellationHandler(
                operation: { await state.wait() },
                onCancel: { Task { await state.cancel() } }
            )
        }
    }

    func makeAsyncIterator() -> Iterator { Iterator(state: state) }
}

private final class FrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [IpcFrame] = []
    private var waiters: [CheckedContinuation<IpcFrame?, Never>] = []
    private var closed = false

    func push(_ frame: IpcFrame) {
        let waiter: CheckedContinuation<IpcFrame?, Never>?
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        if !waiters.isEmpty {
            waiter = waiters.removeFirst()
        } else {
            queue.append(frame)
            waiter = nil
        }
        lock.unlock()
        waiter?.resume(returning: frame)
    }

    func close() {
        let pending: [CheckedContinuation<IpcFrame?, Never>]
        lock.lock()
        closed = true
        pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
            waiter.resume(returning: nil)
        }
    }

    func next() async -> IpcFrame? {
        await withCheckedContinuation { cont in
            lock.lock()
            if !queue.isEmpty {
                let frame = queue.removeFirst()
                lock.unlock()
                cont.resume(returning: frame)
            } else if closed {
                lock.unlock()
                cont.resume(returning: nil)
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }
}

private let testPrefix = "/synurang.test.Calls/"

private func registerCalls(_ server: IpcServer) {
    server.register(path: testPrefix + "Unary", requestStream: false, responseStream: false) { call in
        if let tag = call.metadataValue("x-client-tag") {
            call.setTrailer("x-server-echo", value: tag)
        }
        for entry in call.metadata where entry.key == "x-multi" {
            call.setTrailer("x-multi-echo", value: entry.value)
        }
        let req = try await call.receiveOne()
        let val = try decodeValue(req)
        if val == -1 {
            try await call.send(req)
            throw ModuleRpcError(
                code: 7,
                message: "Error after response",
                details: IpcWire.encodeCoreError(grpcCode: 7, message: "Error after response", code: 42)
            )
        }
        try await call.send(req)
    }

    server.register(path: testPrefix + "Server", requestStream: false, responseStream: true) { call in
        let count = try decodeValue(try await call.receiveOne())
        for i in 0..<count {
            if call.isCancelled { return }
            try await call.send(encodeValue(i))
        }
    }

    server.register(path: testPrefix + "Client", requestStream: true, responseStream: false) { call in
        var sum: Int32 = 0
        while let data = try await call.receive() {
            let v = try decodeValue(data)
            if v == -2 {
                try await call.send(encodeValue(42))
                return
            }
            sum += v
        }
        try await call.send(encodeValue(sum))
    }

    server.register(path: testPrefix + "Bidi", requestStream: true, responseStream: true) { call in
        while let data = try await call.receive() {
            try await call.send(data)
        }
    }

    server.register(path: testPrefix + "Wait", requestStream: false, responseStream: false) { call in
        let ms = try decodeValue(try await call.receiveOne())
        if ms > 0 {
            if await call.waitCancelled(timeoutMilliseconds: UInt64(ms)) {
                throw ModuleRpcError(code: 1, message: "Cancelled")
            }
            try await call.send(encodeValue(ms))
            return
        }
        _ = await call.waitCancelled()
        throw ModuleRpcError(code: 1, message: "Cancelled")
    }

    server.register(path: testPrefix + "Fail", requestStream: false, responseStream: false) { call in
        _ = try await call.receiveOne()
        throw ModuleRpcError(
            code: 7,
            message: "Permission denied by provider",
            details: IpcWire.encodeCoreError(grpcCode: 7, message: "Permission denied by provider", code: 42)
        )
    }
}

private func makeTempDir() throws -> String {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("synurang-swift-ipc-\(UUID().uuidString)")
        .path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

final class IpcTests: XCTestCase {

    // Scenario 1: Handshake metadata exchange & rejection (code 7)
    func testHandshakeMetadataAndRejection() async throws {
        let server = IpcServer(options: IpcServerOptions(handshake: { info in
            let token = IpcWire.findMetadataValue(info.metadata, key: "x-auth")
                .flatMap { String(data: $0, encoding: .utf8) }
            if token == "secret" {
                return IpcHandshakeDecision(status: 0, message: "", metadata: [.text("x-server", "ok")])
            }
            return IpcHandshakeDecision(status: 1, message: "bad token")
        }))
        registerCalls(server)
        let ep = try await server.listen("tcp://127.0.0.1:0")

        do {
            let client = try await IpcClient.connect(ep, options: IpcClientOptions(helloMetadata: [.text("x-auth", "secret")]))
            XCTAssertEqual(client.helloMetadata, [.text("x-server", "ok")])
            await client.close()

            do {
                _ = try await IpcClient.connect(ep, options: IpcClientOptions(helloMetadata: [.text("x-auth", "wrong")]))
                XCTFail("Expected handshake rejection")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 7)
                XCTAssertTrue(err.description.contains("bad token"))
            }
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    // Scenario 2: Handshake timeout against a silent server (code 4)
    func testHandshakeTimeoutAgainstSilentServer() async throws {
        final class StreamBox: @unchecked Sendable {
            private let lock = NSLock()
            private var streams: [PosixStream] = []
            func append(_ stream: PosixStream) {
                lock.lock()
                streams.append(stream)
                lock.unlock()
            }
            func closeAll() {
                lock.lock()
                let snapshot = streams
                streams.removeAll()
                lock.unlock()
                for s in snapshot { s.close(graceful: false) }
            }
        }
        let listener = try IpcSocketIO.listen(endpoint: .tcp(host: "127.0.0.1", port: 0))
        let held = StreamBox()
        listener.start { stream in
            held.append(stream)
        }

        do {
            do {
                _ = try await IpcClient.connect(
                    listener.canonicalEndpoint,
                    options: IpcClientOptions(handshakeTimeoutMilliseconds: 80)
                )
                XCTFail("Expected handshake timeout")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 4)
            }
            held.closeAll()
            listener.stop()
            await listener.waitClosed()
        } catch {
            held.closeAll()
            listener.stop()
            await listener.waitClosed()
            throw error
        }
    }

    // Scenario 3: Both UDS (with 0600 permissions) and TCP, plus pipe:// rejection (code 12)
    func testUnixAndTcpRoundTripAndPipeRejected() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let sockPath = "\(dir)/ipc.sock"

        let server = IpcServer()
        registerCalls(server)
        let udsEp = try await server.listen("unix://\(sockPath)")
        let tcpEp = try await server.listen("tcp://127.0.0.1:0")

        var st = stat()
        XCTAssertEqual(lstat(sockPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        do {
            for ep in [udsEp, tcpEp] {
                let client = try await IpcClient.connect(ep)
                let out = try await client.unary(path: testPrefix + "Unary", request: encodeValue(42))
                XCTAssertEqual(try decodeValue(out), 42)
                await client.close()
            }
            do {
                _ = try await IpcClient.connect("pipe://synurang-unsupported")
                XCTFail("Expected pipe:// UNIMPLEMENTED")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 12)
            }
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    // Scenarios 4 & 5: Empty unary payload + metadata & duplicate trailers echo
    func testUnaryEmptyPayloadAndDuplicateMetadataTrailers() async throws {
        let server = IpcServer()
        registerCalls(server)
        let ep = try await server.listen("tcp://127.0.0.1:0")
        let client = try await IpcClient.connect(ep)
        do {
            let emptyOut = try await client.unary(path: testPrefix + "Unary", request: Data())
            XCTAssertEqual(try decodeValue(emptyOut), 0)
            let valOut = try await client.unary(path: testPrefix + "Unary", request: encodeValue(42))
            XCTAssertEqual(try decodeValue(valOut), 42)

            let call = try await client.open(
                path: testPrefix + "Unary",
                requestStream: false,
                responseStream: false,
                options: ModuleCallOptions(metadata: [
                    .text("x-client-tag", "swift"),
                    .text("x-multi", "first"),
                    .text("x-multi", "second"),
                ])
            )
            try await call.send(encodeValue(7))
            try await call.halfClose()
            let resp = try await call.receive()
            XCTAssertEqual(try decodeValue(try XCTUnwrap(resp)), 7)
            let eof = try await call.receive()
            XCTAssertNil(eof)
            let trailers = await call.trailers()
            XCTAssertEqual(IpcWire.findMetadataValue(trailers, key: "x-server-echo"), Data("swift".utf8))
            let multis = trailers.filter { $0.key == "x-multi-echo" }.map { String(data: $0.value, encoding: .utf8) }
            XCTAssertEqual(multis, ["first", "second"])
            await call.close()
            await client.close()
            await server.stop()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }
    }

    // Scenario 6: Server streaming and early client break
    func testServerStreamAndEarlyBreak() async throws {
        let server = IpcServer()
        registerCalls(server)
        let ep = try await server.listen("tcp://127.0.0.1:0")
        let client = try await IpcClient.connect(ep)
        do {
            var expected: Int32 = 0
            for try await item in ModuleClient.serverStream(
                transport: client,
                path: testPrefix + "Server",
                request: Int32(15),
                encode: { encodeValue($0) },
                decode: { try decodeValue($0) }
            ) {
                XCTAssertEqual(item, expected)
                expected += 1
            }
            XCTAssertEqual(expected, 15)

            for try await item in ModuleClient.serverStream(
                transport: client,
                path: testPrefix + "Server",
                request: Int32(5000),
                encode: { encodeValue($0) },
                decode: { try decodeValue($0) }
            ) {
                XCTAssertEqual(item, 0)
                break
            }
            await client.close()
            await server.stop()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }
    }

    // Scenario 7: Client streaming + early completion with stalled input iterator
    func testClientStreamAndEarlyCompletion() async throws {
        let server = IpcServer()
        registerCalls(server)
        let ep = try await server.listen("tcp://127.0.0.1:0")
        let client = try await IpcClient.connect(ep)
        do {
            let sum = try await ModuleClient.clientStream(
                transport: client,
                path: testPrefix + "Client",
                requests: ValueSequence(values: Array(0..<10)),
                encode: { encodeValue($0) },
                decode: { try decodeValue($0) }
            )
            XCTAssertEqual(sum, 45)

            let state = StalledInputState()
            let early = try await ModuleClient.clientStream(
                transport: client,
                path: testPrefix + "Client",
                requests: StalledInput(state: state),
                encode: { encodeValue($0) },
                decode: { try decodeValue($0) },
                options: ModuleCallOptions(timeoutMilliseconds: 2_000)
            )
            XCTAssertEqual(early, 42)
            for _ in 0..<100 {
                if await state.cancelled { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let wasCancelled = await state.cancelled
            XCTAssertTrue(wasCancelled)
            await client.close()
            await server.stop()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }
    }

    // Scenario 8: Bidi streaming interactive ping-pong before halfClose
    func testBidiInteractivePingPong() async throws {
        let server = IpcServer()
        registerCalls(server)
        let ep = try await server.listen("tcp://127.0.0.1:0")
        let client = try await IpcClient.connect(ep)
        do {
            let bidi = try await ModuleClient.duplex(
                transport: client,
                path: testPrefix + "Bidi",
                encode: { encodeValue($0) },
                decode: { try decodeValue($0) }
            )
            for n: Int32 in 0..<8 {
                try await bidi.send(n)
                let echoed = try await bidi.receive()
                XCTAssertEqual(echoed, n)
            }
            try await bidi.halfClose()
            let eof = try await bidi.receive()
            XCTAssertNil(eof)
            await bidi.close()
            await client.close()
            await server.stop()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }
    }

    // Scenario 9: 16 concurrent multiplexed unary calls
    func testConcurrentMultiplexedUnary() async throws {
        let server = IpcServer()
        registerCalls(server)
        let ep = try await server.listen("tcp://127.0.0.1:0")
        let client = try await IpcClient.connect(ep)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for n: Int32 in 0..<16 {
                    group.addTask {
                        let out = try decodeValue(try await client.unary(path: testPrefix + "Unary", request: encodeValue(n)))
                        XCTAssertEqual(out, n)
                    }
                }
                try await group.waitForAll()
            }
            await client.close()
            await server.stop()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }
    }

    // Scenario 10: Errors, cardinality mismatch, duplicate unary message (handler swallows cancel), timeout, cancel
    func testErrorsCardinalityTimeoutAndCancel() async throws {
        let server = IpcServer()
        registerCalls(server)
        server.register(path: "/test/SwallowCancel", requestStream: false, responseStream: false) { call in
            _ = try? await call.receiveOne()
            try? await Task.sleep(nanoseconds: 30_000_000)
            try? await call.send(encodeValue(99))
        }
        let ep = try await server.listen("tcp://127.0.0.1:0")
        let client = try await IpcClient.connect(ep)
        do {
            // Fail -> code 7 + app code 42 in details
            do {
                _ = try await client.unary(path: testPrefix + "Fail", request: Data())
                XCTFail("Expected Fail error")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 7)
                XCTAssertFalse(err.details.isEmpty)
                XCTAssertEqual(decodeErrorAppCode(err.details), 42)
            }

            // Unary(-1) -> response MESSAGE followed by TERMINAL(7)
            do {
                _ = try await client.unary(path: testPrefix + "Unary", request: encodeValue(-1))
                XCTFail("Expected Unary(-1) error")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 7)
                XCTAssertFalse(err.details.isEmpty)
            }

            // Unknown method -> code 12
            do {
                _ = try await client.unary(path: "/unknown.Svc/X", request: Data())
                XCTFail("Expected unknown method error")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 12)
            }

            // Cardinality mismatch (has_shape=true) -> code 3
            let mismatch = try await client.open(path: testPrefix + "Unary", requestStream: true, responseStream: false)
            do {
                try await mismatch.send(encodeValue(1))
                try await mismatch.halfClose()
                _ = try await mismatch.receive()
                XCTFail("Expected cardinality mismatch")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 3)
            }
            await mismatch.close()

            // Duplicate unary request -> code 3 even if handler swallows cancellation and returns normally
            let rawStream = try IpcSocketIO.connect(endpoint: try IpcEndpoint.parse(ep, allowPortZero: false), timeoutMilliseconds: 1000)
            let inbox = FrameBox()
            rawStream.start(maxPayload: IpcWire.defaultMaxFramePayload, onFrame: { inbox.push($0) }, onClose: { _ in inbox.close() })
            XCTAssertTrue(rawStream.enqueue(try IpcWire.encodeHello(maxPayload: IpcWire.defaultMaxFramePayload)))
            let maybeAck = await inbox.next()
            let ack = try XCTUnwrap(maybeAck)
            XCTAssertEqual(ack.kind, IpcWire.kindHelloAck)
            XCTAssertTrue(rawStream.enqueue(try IpcWire.encodeOpen(
                callID: 1,
                path: "/test/SwallowCancel",
                requestStream: false,
                responseStream: false,
                hasShape: true,
                maxPayload: IpcWire.defaultMaxFramePayload
            )))
            XCTAssertTrue(rawStream.enqueue(try IpcWire.encodeFrame(callID: 1, kind: IpcWire.kindMessage, payload: encodeValue(1), maxPayload: IpcWire.defaultMaxFramePayload)))
            XCTAssertTrue(rawStream.enqueue(try IpcWire.encodeFrame(callID: 1, kind: IpcWire.kindMessage, payload: encodeValue(2), maxPayload: IpcWire.defaultMaxFramePayload)))
            XCTAssertTrue(rawStream.enqueue(try IpcWire.encodeFrame(callID: 1, kind: IpcWire.kindHalfClose, payload: [], maxPayload: IpcWire.defaultMaxFramePayload)))
            var termCode: UInt8?
            while let frame = await inbox.next() {
                if frame.kind == IpcWire.kindTerminal && frame.callID == 1 {
                    termCode = try IpcWire.decodeTerminal(frame.payload).code
                    break
                }
            }
            XCTAssertEqual(termCode, 3)
            rawStream.close(graceful: false)
            await rawStream.waitClosed()

            // timeout == 0 -> code 4
            do {
                _ = try await client.unary(path: testPrefix + "Wait", request: Data(), options: ModuleCallOptions(timeoutMilliseconds: 0))
                XCTFail("Expected immediate deadline exceeded")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 4)
            }

            // Active timeout expiry -> code 4
            do {
                _ = try await client.unary(path: testPrefix + "Wait", request: encodeValue(500), options: ModuleCallOptions(timeoutMilliseconds: 40))
                XCTFail("Expected deadline exceeded")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 4)
            }

            // Explicit cancellation -> code 1
            let task = Task {
                try await client.unary(path: testPrefix + "Wait", request: encodeValue(500))
            }
            try await Task.sleep(nanoseconds: 25_000_000)
            task.cancel()
            do {
                _ = try await task.value
                XCTFail("Expected cancellation")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 1)
            }

            await client.close()
            await server.stop()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }
    }

    // Scenario 11: Oversized OPEN fails immediately with code 8 without corrupting the connection
    func testOversizedOpenFailsWithoutCorruptingConnection() async throws {
        let server = IpcServer()
        registerCalls(server)
        let ep = try await server.listen("tcp://127.0.0.1:0")
        let client = try await IpcClient.connect(ep, options: IpcClientOptions(maxFramePayload: 1024))
        do {
            let big = Data(repeating: 0x41, count: 2048)
            do {
                _ = try await client.open(
                    path: testPrefix + "Unary",
                    requestStream: false,
                    responseStream: false,
                    options: ModuleCallOptions(metadata: [IpcMetadataEntry(key: "x-big", value: big)])
                )
                XCTFail("Expected RESOURCE_EXHAUSTED")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 8)
            }
            let out = try await client.unary(path: testPrefix + "Unary", request: encodeValue(77))
            XCTAssertEqual(try decodeValue(out), 77)
            await client.close()
            await server.stop()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }
    }

    // Scenario 12: listen("unix://...") refuses to overwrite an existing regular file (code 9)
    func testListenRefusesRegularFile() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let regularPath = "\(dir)/keep.txt"
        try Data("keep-me".utf8).write(to: URL(fileURLWithPath: regularPath))

        let server = IpcServer()
        do {
            _ = try await server.listen("unix://\(regularPath)")
            XCTFail("Expected FAILED_PRECONDITION")
        } catch let err as ModuleRpcError {
            XCTAssertEqual(err.code, 9)
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: regularPath)), Data("keep-me".utf8))
    }

    // Scenario 13: GOAWAY(DRAIN) completes in-flight and rejects late OPEN (14); GOAWAY(FORCE) fails in-flight (14)
    func testGoAwayDrainAndForce() async throws {
        // DRAIN
        do {
            let server = IpcServer()
            registerCalls(server)
            let ep = try await server.listen("tcp://127.0.0.1:0")
            let client = try await IpcClient.connect(ep)

            let inflight = Task {
                try await client.unary(path: testPrefix + "Wait", request: encodeValue(120))
            }
            try await Task.sleep(nanoseconds: 25_000_000)
            let drainTask = Task {
                await server.gracefulStop(timeoutMilliseconds: 2_000)
            }
            try await Task.sleep(nanoseconds: 25_000_000)
            do {
                _ = try await client.unary(path: testPrefix + "Unary", request: encodeValue(1))
                XCTFail("Expected late call rejection during drain")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 14)
            }
            let inflightOut = try await inflight.value
            XCTAssertEqual(try decodeValue(inflightOut), 120)
            await drainTask.value
            await client.close()
        }

        // FORCE
        do {
            let server = IpcServer()
            registerCalls(server)
            let ep = try await server.listen("tcp://127.0.0.1:0")
            let client = try await IpcClient.connect(ep)

            let inflight = Task {
                try await client.unary(path: testPrefix + "Wait", request: encodeValue(5_000))
            }
            try await Task.sleep(nanoseconds: 25_000_000)
            await server.stop()
            do {
                _ = try await inflight.value
                XCTFail("Expected UNAVAILABLE on force stop")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 14)
            }
            await client.close()
        }
    }

    // Scenario 14: Child endpoint parsing, serveChild over socketpair FD, and early child exit detection
    func testServeChildSocketpairAndEarlyExit() async throws {
        var fds: [Int32] = [-1, -1]
        #if canImport(Glibc)
        let rc = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &fds)
        #else
        let rc = socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        #endif
        XCTAssertEqual(rc, 0)

        let server = IpcServer()
        registerCalls(server)
        setenv(IpcWire.envVarIPC, "fd:\(fds[1])", 1)
        defer { unsetenv(IpcWire.envVarIPC) }
        let serverTask = Task {
            try await server.serveChild()
        }

        let client = try await IpcClient.fromFileDescriptor(fds[0])
        let out = try await client.unary(path: testPrefix + "Unary", request: encodeValue(55))
        XCTAssertEqual(try decodeValue(out), 55)
        await client.close()
        try await serverTask.value

        #if os(macOS) || os(Linux)
        do {
            _ = try await IpcClient.spawn("/bin/sh", arguments: ["-c", "exit 0"])
            XCTFail("Expected early child exit failure")
        } catch let err as ModuleRpcError {
            XCTAssertEqual(err.code, 14)
        }
        #endif
    }

    // Scenario 15: ProtoReader overflowing varint & TERMINAL.details safety (no Int trap)
    func testProtoReaderOverflowingVarintAndTerminalDetailsSafety() {
        let maxVarint: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]

        // 1. readLengthDelimited with UInt64.max length must throw malformedVarint (not trap)
        var r1 = ProtoReader(data: Data(maxVarint))
        XCTAssertThrowsError(try r1.readLengthDelimited()) { err in
            guard case ProtoReaderError.malformedVarint = err else {
                return XCTFail("Expected malformedVarint, got \(err)")
            }
        }

        // 2. skip(.lengthDelimited) with UInt64.max length must throw malformedVarint (not trap)
        var r2 = ProtoReader(data: Data(maxVarint))
        XCTAssertThrowsError(try r2.skip(wire: .lengthDelimited)) { err in
            guard case ProtoReaderError.malformedVarint = err else {
                return XCTFail("Expected malformedVarint, got \(err)")
            }
        }

        // 3. decodeCoreError with field 2 (string) having overflowing varint length must not trap
        var badDetails = Data([0x12]) // field 2, wire type 2 (length-delimited)
        badDetails.append(contentsOf: maxVarint)
        let decoded = IpcWire.decodeCoreError(code: 13, details: badDetails)
        XCTAssertEqual(decoded.code, 13)
        XCTAssertEqual(decoded.description, "RPC failed (13)")

        // 4. Unknown endpoint scheme rejected with code 3
        XCTAssertThrowsError(try IpcEndpoint.parse("http://127.0.0.1:8080", allowPortZero: false)) { err in
            guard let rpc = err as? ModuleRpcError else {
                return XCTFail("Expected ModuleRpcError, got \(err)")
            }
            XCTAssertEqual(rpc.code, 3)
        }
    }

    // Scenario 16: HELLO_ACK + GOAWAY arriving in the same read burst
    func testHelloAckAndGoAwayBurst() async throws {
        var fds: [Int32] = [-1, -1]
        #if canImport(Glibc)
        let rc = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &fds)
        #else
        let rc = socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        #endif
        XCTAssertEqual(rc, 0)

        let peerStream = try IpcSocketIO.adoptFD(fds[1])
        let inbox = FrameBox()
        peerStream.start(
            maxPayload: IpcWire.defaultMaxFramePayload,
            onFrame: { inbox.push($0) },
            onClose: { _ in inbox.close() }
        )

        let responder = Task {
            guard let hello = await inbox.next() else { return }
            XCTAssertEqual(hello.kind, IpcWire.kindHello)
            let ack = try IpcWire.encodeHelloAck(
                status: 0,
                message: "",
                metadata: [.text("x-burst", "yes")],
                maxPayload: IpcWire.defaultMaxFramePayload
            )
            let goAway = try IpcWire.encodeGoAway(
                reason: IpcWire.goAwayDrain,
                message: "draining immediately",
                maxPayload: IpcWire.defaultMaxFramePayload
            )
            // Send HELLO_ACK and GOAWAY together in a single write syscall.
            _ = peerStream.enqueue(ack + goAway)
        }

        let client = try await IpcClient.fromFileDescriptor(fds[0])
        try await responder.value
        XCTAssertEqual(client.helloMetadata, [.text("x-burst", "yes")])
        for _ in 0..<50 {
            if client.isDraining { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(client.isDraining)

        await client.close()
        peerStream.close(graceful: false)
        await peerStream.waitClosed()
    }

    // Scenario 17: IpcServerCall.waitCancelled timeout, cancellation, and task cancellation safety
    func testServerCallWaitCancelledSafety() async throws {
        let server = IpcServer()
        server.register(path: "/test/WaitCancelledRace", requestStream: false, responseStream: false) { call in
            let mode = try decodeValue(try await call.receiveOne())
            if mode == 1 {
                // Short timeout expires without cancellation -> false
                let cancelled = await call.waitCancelled(timeoutMilliseconds: 20)
                try await call.send(encodeValue(cancelled ? 1 : 0))
                return
            }
            // Cancel a child task awaiting waitCancelled(timeoutMilliseconds:) -> returns promptly
            let child = Task {
                await call.waitCancelled(timeoutMilliseconds: 5_000)
            }
            try await Task.sleep(nanoseconds: 15_000_000)
            child.cancel()
            let res = await child.value
            try await call.send(encodeValue(res ? 1 : 0))
        }
        let ep = try await server.listen("tcp://127.0.0.1:0")
        let client = try await IpcClient.connect(ep)
        do {
            let r1 = try decodeValue(try await client.unary(path: "/test/WaitCancelledRace", request: encodeValue(1)))
            XCTAssertEqual(r1, 0)
            let r2 = try decodeValue(try await client.unary(path: "/test/WaitCancelledRace", request: encodeValue(2)))
            XCTAssertEqual(r2, 0)
            await client.close()
            await server.stop()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }
    }

    // Scenario 18: Concurrent receive() rejected with code 9 on both client and server
    func testConcurrentReceiveRejected() async throws {
        let server = IpcServer()
        registerCalls(server)
        server.register(path: "/test/ServerConcurrentRecv", requestStream: true, responseStream: false) { call in
            let first = Task {
                try await call.receive()
            }
            try await Task.sleep(nanoseconds: 20_000_000)
            var rejectedCode: Int32 = 0
            do {
                _ = try await call.receive()
            } catch let err as ModuleRpcError {
                rejectedCode = err.code
            }
            _ = try? await first.value
            try await call.send(encodeValue(rejectedCode))
        }
        let ep = try await server.listen("tcp://127.0.0.1:0")
        let client = try await IpcClient.connect(ep)
        do {
            // 1. Client-side concurrent receive()
            let call = try await client.open(path: testPrefix + "Wait", requestStream: false, responseStream: false)
            try await call.send(encodeValue(500))
            try await call.halfClose()
            let firstRecv = Task {
                try await call.receive()
            }
            try await Task.sleep(nanoseconds: 20_000_000)
            do {
                _ = try await call.receive()
                XCTFail("Expected concurrent client receive() rejection")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 9)
            }
            await call.cancel()
            _ = try? await firstRecv.value
            await call.close()

            // 2. Server-side concurrent receive()
            let srvCall = try await client.open(path: "/test/ServerConcurrentRecv", requestStream: true, responseStream: false)
            try await Task.sleep(nanoseconds: 50_000_000)
            try await srvCall.send(encodeValue(1))
            try await srvCall.halfClose()
            let maybeResp = try await srvCall.receive()
            let resp = try XCTUnwrap(maybeResp)
            XCTAssertEqual(try decodeValue(resp), 9)
            let srvEof = try await srvCall.receive()
            XCTAssertNil(srvEof)
            await srvCall.close()

            await client.close()
            await server.stop()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }
    }

    // Scenario 19: ModuleRpcError(code: 0) clamped to UNKNOWN (2) & oversized TERMINAL trailers fallback (13)
    func testZeroCodeClampedAndOversizedTerminalFallback() async throws {
        let server = IpcServer(options: IpcServerOptions(maxFramePayload: 2048))
        server.register(path: "/test/ZeroCode", requestStream: false, responseStream: false) { call in
            _ = try await call.receiveOne()
            throw ModuleRpcError(code: 0, message: "unexpected zero status")
        }
        server.register(path: "/test/HugeTrailer", requestStream: false, responseStream: false) { call in
            _ = try await call.receiveOne()
            call.setTrailer("x-huge", value: Data(repeating: 0x42, count: 4096))
            try await call.send(encodeValue(1))
        }
        let ep = try await server.listen("tcp://127.0.0.1:0")
        let client = try await IpcClient.connect(ep, options: IpcClientOptions(maxFramePayload: 2048))
        do {
            do {
                _ = try await client.unary(path: "/test/ZeroCode", request: encodeValue(1))
                XCTFail("Expected error for thrown ModuleRpcError(code: 0)")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 2)
            }

            do {
                _ = try await client.unary(path: "/test/HugeTrailer", request: encodeValue(1))
                XCTFail("Expected INTERNAL fallback for oversized TERMINAL trailers")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 13)
            }

            await client.close()
            await server.stop()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }
    }

    // Scenario 20: Sustained streaming queue compaction (> 64 items) and maxConcurrentCalls limit
    func testSustainedStreamingQueueCompactionAndLimits() async throws {
        let server = IpcServer(options: IpcServerOptions(maxConcurrentCalls: 2))
        registerCalls(server)
        let ep = try await server.listen("tcp://127.0.0.1:0")
        let client = try await IpcClient.connect(ep)
        do {
            // 1. Server stream of 256 messages exercises IpcCall.queue compaction
            var count: Int32 = 0
            for try await item in ModuleClient.serverStream(
                transport: client,
                path: testPrefix + "Server",
                request: Int32(256),
                encode: { encodeValue($0) },
                decode: { try decodeValue($0) }
            ) {
                XCTAssertEqual(item, count)
                count += 1
            }
            XCTAssertEqual(count, 256)

            // 2. Client stream of 256 messages exercises IpcServerCall.inboundQueue compaction
            let values: [Int32] = Array(1...256)
            let sum = try await ModuleClient.clientStream(
                transport: client,
                path: testPrefix + "Client",
                requests: ValueSequence(values: values),
                encode: { encodeValue($0) },
                decode: { try decodeValue($0) }
            )
            XCTAssertEqual(sum, 256 * 257 / 2)

            // 3. maxConcurrentCalls = 2 rejects 3rd concurrent call with RESOURCE_EXHAUSTED (8)
            let c1 = Task { try await client.unary(path: testPrefix + "Wait", request: encodeValue(120)) }
            let c2 = Task { try await client.unary(path: testPrefix + "Wait", request: encodeValue(120)) }
            try await Task.sleep(nanoseconds: 25_000_000)
            do {
                _ = try await client.unary(path: testPrefix + "Unary", request: encodeValue(1))
                XCTFail("Expected RESOURCE_EXHAUSTED on 3rd concurrent call")
            } catch let err as ModuleRpcError {
                XCTAssertEqual(err.code, 8)
            }
            let v1 = try await c1.value
            let v2 = try await c2.value
            XCTAssertEqual(try decodeValue(v1), 120)
            XCTAssertEqual(try decodeValue(v2), 120)

            await client.close()
            await server.stop()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }
    }
}

#endif
