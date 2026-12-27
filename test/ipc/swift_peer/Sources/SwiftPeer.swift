import Dispatch
import Foundation
import SynurangLite

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

private let prefix = "/synurang.test.Calls/"

private struct PeerError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { self.description = message }
}

private func makeValue(_ v: Int32) -> Value {
    var msg = Value()
    msg.value = v
    return msg
}

private func encodeValue(_ v: Int32) throws -> Data {
    try makeValue(v).serializedData()
}

private func decodeValue(_ data: Data) throws -> Int32 {
    try Value(serializedBytes: data).value
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
    guard actual == expected else {
        throw PeerError("\(label): expected \(expected), got \(actual)")
    }
}

private func expectCode(_ expected: Int32, details: Bool = false, _ label: String, _ op: () async throws -> Void) async throws {
    do {
        try await op()
    } catch let err as ModuleRpcError {
        guard err.code == expected else {
            throw PeerError("\(label): expected code \(expected), got \(err.code) (\(err.description))")
        }
        if details && err.details.isEmpty {
            throw PeerError("\(label): expected non-empty details")
        }
        return
    }
    throw PeerError("\(label): expected RPC code \(expected)")
}

private struct ValueInputs: AsyncSequence, Sendable {
    typealias Element = Value
    let count: Int32

    struct Iterator: AsyncIteratorProtocol {
        var current: Int32 = 0
        let count: Int32
        mutating func next() async -> Value? {
            if current >= count { return nil }
            defer { current += 1 }
            return makeValue(current)
        }
    }

    func makeAsyncIterator() -> Iterator { Iterator(count: count) }
}

private actor SuspendedInputState {
    private var continuation: CheckedContinuation<Value?, Never>?
    private(set) var cancelled = false

    func wait() async -> Value? {
        if cancelled { return nil }
        return await withCheckedContinuation { continuation = $0 }
    }

    func cancel() {
        cancelled = true
        continuation?.resume(returning: nil)
        continuation = nil
    }
}

private struct SuspendedInput: AsyncSequence, Sendable {
    typealias Element = Value
    let state: SuspendedInputState

    struct Iterator: AsyncIteratorProtocol {
        let state: SuspendedInputState
        var first = true

        mutating func next() async -> Value? {
            if first {
                first = false
                return makeValue(-2)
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

private func registerService(_ server: IpcServer) {
    server.register(path: prefix + "Unary", requestStream: false, responseStream: false) { call in
        if let tag = call.metadataValue("x-client-tag") {
            call.setTrailer("x-server-echo", value: tag)
        }
        if let bin = call.metadataValue("x-bin-tag-bin") {
            call.setTrailer("x-bin-echo-bin", value: bin)
        }
        let req = try await call.receiveOne()
        if try decodeValue(req) == -1 {
            try await call.send(req)
            throw ModuleRpcError(
                code: 7,
                message: "Error after response",
                details: IpcWire.encodeCoreError(grpcCode: 7, message: "Error after response", code: 42)
            )
        }
        try await call.send(req)
    }

    server.register(path: prefix + "Server", requestStream: false, responseStream: true) { call in
        let count = try decodeValue(try await call.receiveOne())
        for i in 0..<count {
            if call.isCancelled { return }
            try await call.send(try encodeValue(i))
        }
    }

    server.register(path: prefix + "Client", requestStream: true, responseStream: false) { call in
        var sum: Int32 = 0
        while let data = try await call.receive() {
            let v = try decodeValue(data)
            if v == -2 {
                try await call.send(try encodeValue(42))
                return
            }
            sum += v
        }
        try await call.send(try encodeValue(sum))
    }

    server.register(path: prefix + "Bidi", requestStream: true, responseStream: true) { call in
        while let data = try await call.receive() {
            try await call.send(data)
        }
    }

    server.register(path: prefix + "Wait", requestStream: false, responseStream: false) { call in
        let ms = try decodeValue(try await call.receiveOne())
        if ms > 0 {
            if await call.waitCancelled(timeoutMilliseconds: UInt64(ms)) {
                throw ModuleRpcError(code: 1, message: "Cancelled")
            }
            try await call.send(try encodeValue(ms))
            return
        }
        _ = await call.waitCancelled()
        throw ModuleRpcError(code: 1, message: "Cancelled")
    }

    server.register(path: prefix + "Fail", requestStream: false, responseStream: false) { call in
        _ = try await call.receiveOne()
        throw ModuleRpcError(
            code: 7,
            message: "Permission denied by provider",
            details: IpcWire.encodeCoreError(grpcCode: 7, message: "Permission denied by provider", code: 42)
        )
    }

    server.register(path: prefix + "ErrorAfterResponse", requestStream: false, responseStream: false) { call in
        let req = try await call.receiveOne()
        try await call.send(req)
        throw ModuleRpcError(
            code: 7,
            message: "Error after response",
            details: IpcWire.encodeCoreError(grpcCode: 7, message: "Error after response", code: 42)
        )
    }
}

private func runClientSuite(_ client: IpcClient) async throws {
    let stub = CallsClient(transport: client)
    try expectEqual(try await stub.unary(makeValue(0)).value, 0, "unary(0)")
    try expectEqual(try await stub.unary(makeValue(42)).value, 42, "unary(42)")

    // Metadata + binary -bin metadata -> trailer echo
    let binTag = Data([0x00, 0xFF, 0xFE, 0x01])
    let mdCall = try await client.open(
        path: prefix + "Unary",
        requestStream: false,
        responseStream: false,
        options: ModuleCallOptions(metadata: [
            .text("x-client-tag", "swift"),
            ModuleMetadataEntry(key: "x-bin-tag-bin", value: binTag),
        ])
    )
    try await mdCall.send(try encodeValue(7))
    try await mdCall.halfClose()
    guard let mdResp = try await mdCall.receive() else {
        throw PeerError("metadata unary missing response")
    }
    try expectEqual(try decodeValue(mdResp), 7, "metadata unary resp")
    guard try await mdCall.receive() == nil else {
        throw PeerError("metadata unary expected EOF")
    }
    let mdTrailers = await mdCall.trailers()
    let echo = IpcWire.findMetadataValue(mdTrailers, key: "x-server-echo")
    try expectEqual(echo, Data("swift".utf8), "x-server-echo")
    let binEcho = IpcWire.findMetadataValue(mdTrailers, key: "x-bin-echo-bin")
    try expectEqual(binEcho, binTag, "x-bin-echo-bin")
    await mdCall.close()

    // Server stream
    var expected: Int32 = 0
    for try await msg in stub.server(makeValue(12)) {
        try expectEqual(msg.value, expected, "server stream")
        expected += 1
    }
    try expectEqual(expected, 12, "server stream count")

    // Client stream + early completion with stalled input
    let sum = try await stub.client(ValueInputs(count: 10))
    try expectEqual(sum.value, 45, "client sum")

    let stalled = SuspendedInputState()
    let early = try await stub.client(SuspendedInput(state: stalled), options: ModuleCallOptions(timeoutMilliseconds: 2_000))
    try expectEqual(early.value, 42, "early client resp")
    for _ in 0..<100 {
        if await stalled.cancelled { break }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    try expectEqual(await stalled.cancelled, true, "stalled input cancelled")

    // Bidi interactive ping-pong
    let bidi = try await stub.bidi()
    for i: Int32 in 0..<8 {
        try await bidi.send(makeValue(i))
        guard let got = try await bidi.receive() else {
            throw PeerError("bidi missing echo")
        }
        try expectEqual(got.value, i, "bidi echo")
    }
    try await bidi.halfClose()
    guard try await bidi.receive() == nil else {
        throw PeerError("bidi expected EOF")
    }
    await bidi.close()

    // 16 concurrent unaries
    try await withThrowingTaskGroup(of: Void.self) { group in
        for i: Int32 in 0..<16 {
            group.addTask {
                try expectEqual(try await stub.unary(makeValue(i)).value, i, "concurrent(\(i))")
            }
        }
        try await group.waitForAll()
    }

    // Errors, unknown method, timeout, cancel
    try await expectCode(7, details: true, "Fail") {
        _ = try await stub.fail(makeValue(0))
    }
    try await expectCode(7, "Unary(-1)") {
        _ = try await stub.unary(makeValue(-1))
    }
    try await expectCode(7, "ErrorAfterResponse") {
        _ = try await client.unary(path: prefix + "ErrorAfterResponse", request: try encodeValue(5))
    }
    try await expectCode(12, "unknown method") {
        _ = try await client.unary(path: "/unknown.Svc/X", request: Data())
    }
    try await expectCode(4, "timeout") {
        _ = try await stub.wait(makeValue(0), options: ModuleCallOptions(timeoutMilliseconds: 40))
    }
    let waiting = Task { try await stub.wait(makeValue(0)) }
    try await Task.sleep(nanoseconds: 25_000_000)
    waiting.cancel()
    try await expectCode(1, "cancel") {
        _ = try await waiting.value
    }
}

private func waitForShutdownSignal() async {
    final class SignalBox: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private let termSource: DispatchSourceSignal
        private let intSource: DispatchSourceSignal
        private let continuation: CheckedContinuation<Void, Never>

        init(continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
            self.termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue.global())
            self.intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue.global())
        }

        func start() {
            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)
            termSource.setEventHandler { [self] in finish() }
            intSource.setEventHandler { [self] in finish() }
            termSource.resume()
            intSource.resume()
        }

        private func finish() {
            lock.lock()
            let shouldResume = !resumed
            resumed = true
            lock.unlock()
            guard shouldResume else { return }
            termSource.cancel()
            intSource.cancel()
            continuation.resume()
        }
    }

    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        SignalBox(continuation: continuation).start()
    }
}

@main
struct SwiftPeerMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let mode = args.first else {
            fputs("Usage: swift_peer --listen <ep> | --child | --connect <ep> | --spawn <exe> [args...]\n", stderr)
            exit(2)
        }
        do {
            switch mode {
            case "--listen":
                guard args.count >= 2 else { exit(2) }
                let server = IpcServer()
                registerService(server)
                let ep = try await server.listen(args[1])
                print("READY:\(ep)")
                fflush(stdout)
                await waitForShutdownSignal()
                await server.gracefulStop(timeoutMilliseconds: 3_000)
            case "--child":
                let server = IpcServer()
                registerService(server)
                try await server.serveChild()
            case "--connect":
                guard args.count >= 2 else { exit(2) }
                let client = try await IpcClient.connect(args[1])
                do {
                    try await runClientSuite(client)
                    await client.close()
                } catch {
                    await client.close()
                    throw error
                }
            case "--spawn":
                guard args.count >= 2 else { exit(2) }
                let exe = args[1]
                let childArgs = Array(args.dropFirst(2))
                let proc = try await IpcClient.spawn(exe, arguments: childArgs)
                do {
                    try await runClientSuite(proc.client)
                    await proc.close()
                } catch {
                    await proc.close()
                    throw error
                }
            default:
                exit(2)
            }
        } catch {
            fputs("swift_peer error: \(error)\n", stderr)
            exit(1)
        }
    }
}
