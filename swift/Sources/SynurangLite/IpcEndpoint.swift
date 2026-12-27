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

#if canImport(Glibc)
private let ipcSockStream: Int32 = Int32(SOCK_STREAM.rawValue)
#else
private let ipcSockStream: Int32 = SOCK_STREAM
#endif

#if os(Linux) || os(FreeBSD) || os(OpenBSD)
private let ipcSendFlags: Int32 = Int32(MSG_NOSIGNAL)
#else
private let ipcSendFlags: Int32 = 0
#endif

private func ipcCloseFD(_ fd: Int32) {
    #if canImport(Darwin)
    _ = Darwin.close(fd)
    #elseif canImport(Glibc)
    _ = Glibc.close(fd)
    #elseif canImport(Musl)
    _ = Musl.close(fd)
    #endif
}

private func ipcErrnoMessage(_ err: Int32) -> String {
    if let raw = strerror(err) {
        return String(cString: raw)
    }
    return "errno \(err)"
}

private func ipcSetNonBlocking(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFL, 0)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }
}

private func ipcSetCloExec(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFD, 0)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
    }
}

private func ipcConfigureSocket(_ fd: Int32, isTCP: Bool) {
    ipcSetCloExec(fd)
    ipcSetNonBlocking(fd)
    #if canImport(Darwin)
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, Int32(SOL_SOCKET), Int32(SO_NOSIGPIPE), &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    #endif
    if isTCP {
        var noDelay: Int32 = 1
        _ = setsockopt(fd, Int32(IPPROTO_TCP), Int32(TCP_NODELAY), &noDelay, socklen_t(MemoryLayout<Int32>.size))
    }
}

private func ipcMakeWakePipe() throws -> (readFD: Int32, writeFD: Int32) {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else {
        let err = errno
        throw ModuleRpcError(code: 14, message: "pipe() failed: \(ipcErrnoMessage(err))")
    }
    ipcSetCloExec(fds[0])
    ipcSetCloExec(fds[1])
    ipcSetNonBlocking(fds[0])
    ipcSetNonBlocking(fds[1])
    return (fds[0], fds[1])
}

private func ipcWriteWakeByte(_ writeFD: Int32) {
    var byte: UInt8 = 1
    _ = withUnsafePointer(to: &byte) { ptr in
        write(writeFD, ptr, 1)
    }
}

private final class IpcWorkerThread: Thread, @unchecked Sendable {
    private let lock = NSLock()
    private var body: (() -> Void)?

    init(_ body: @escaping () -> Void) {
        self.body = body
        super.init()
    }

    override func main() {
        lock.lock()
        let fn = body
        body = nil
        lock.unlock()
        fn?()
    }
}

enum IpcEndpoint: Sendable {
    case unix(path: String)
    case tcp(host: String, port: UInt16)

    static func parse(_ raw: String, allowPortZero: Bool) throws -> IpcEndpoint {
        guard !raw.isEmpty else {
            throw ModuleRpcError(code: 3, message: "IPC endpoint must not be empty")
        }
        guard !raw.utf8.contains(0) else {
            throw ModuleRpcError(code: 3, message: "IPC endpoint must not contain NUL")
        }
        if raw.hasPrefix("pipe://") || raw.hasPrefix("pipe:") || raw.hasPrefix(#"\\.\pipe\"#) {
            throw ModuleRpcError(code: 12, message: "Windows named pipes are not supported on this platform")
        }
        if raw.hasPrefix("unix://") {
            let path = String(raw.dropFirst("unix://".count))
            guard !path.isEmpty else {
                throw ModuleRpcError(code: 3, message: "Empty unix:// socket path")
            }
            return .unix(path: path)
        }
        if raw.hasPrefix("tcp://") {
            let addr = String(raw.dropFirst("tcp://".count))
            let host: String
            let portText: String
            if addr.hasPrefix("[") {
                guard let closeIdx = addr.firstIndex(of: "]") else {
                    throw ModuleRpcError(code: 3, message: "Malformed IPv6 TCP endpoint: \(raw)")
                }
                host = String(addr[addr.index(after: addr.startIndex)..<closeIdx])
                let afterBracket = addr.index(after: closeIdx)
                guard afterBracket < addr.endIndex, addr[afterBracket] == ":" else {
                    throw ModuleRpcError(code: 3, message: "Missing port in TCP endpoint: \(raw)")
                }
                portText = String(addr[addr.index(after: afterBracket)...])
            } else {
                guard let colonIdx = addr.lastIndex(of: ":") else {
                    throw ModuleRpcError(code: 3, message: "Missing port in TCP endpoint: \(raw)")
                }
                host = String(addr[..<colonIdx])
                guard !host.contains(":") else {
                    throw ModuleRpcError(code: 3, message: "Invalid TCP endpoint (bracket IPv6 addresses): \(raw)")
                }
                portText = String(addr[addr.index(after: colonIdx)...])
            }
            guard !host.isEmpty else {
                throw ModuleRpcError(code: 3, message: "Missing host in TCP endpoint: \(raw)")
            }
            guard !portText.isEmpty, portText.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let port = UInt16(portText), allowPortZero || port > 0 else {
                throw ModuleRpcError(code: 3, message: "Invalid port in TCP endpoint: \(raw)")
            }
            return .tcp(host: host, port: port)
        }
        if raw.contains("://") {
            throw ModuleRpcError(code: 3, message: "Unsupported IPC endpoint scheme: \(raw)")
        }
        if raw.hasPrefix("/") {
            return .unix(path: raw)
        }
        throw ModuleRpcError(code: 3, message: "Unsupported IPC endpoint: \(raw)")
    }
}

enum IpcChildEndpoint: Sendable {
    case fd(Int32)
    case endpoint(IpcEndpoint)

    static func parse(_ raw: String) throws -> IpcChildEndpoint {
        guard !raw.isEmpty else {
            throw ModuleRpcError(code: 9, message: "\(IpcWire.envVarIPC) is not set")
        }
        let candidate = raw.hasPrefix("fd:") ? String(raw.dropFirst(3)) : raw
        if !candidate.isEmpty && candidate.allSatisfy({ $0 >= "0" && $0 <= "9" }) {
            guard let fd = Int32(candidate), fd >= 0 else {
                throw ModuleRpcError(code: 3, message: "Invalid file descriptor in \(IpcWire.envVarIPC): \(raw)")
            }
            return .fd(fd)
        }
        return .endpoint(try IpcEndpoint.parse(raw, allowPortZero: false))
    }
}

enum IpcSocketIO {
    static func connect(endpoint: IpcEndpoint, timeoutMilliseconds: UInt64?) throws -> PosixStream {
        switch endpoint {
        case .unix(let path):
            return try connectUnix(path: path, timeoutMilliseconds: timeoutMilliseconds)
        case .tcp(let host, let port):
            return try connectTCP(host: host, port: port, timeoutMilliseconds: timeoutMilliseconds)
        }
    }

    static func connectAsync(endpoint: IpcEndpoint, timeoutMilliseconds: UInt64?) async throws -> PosixStream {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let stream = try connect(endpoint: endpoint, timeoutMilliseconds: timeoutMilliseconds)
                    cont.resume(returning: stream)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    static func listen(endpoint: IpcEndpoint) throws -> PosixListener {
        switch endpoint {
        case .unix(let path):
            return try listenUnix(path: path)
        case .tcp(let host, let port):
            return try listenTCP(host: host, port: port)
        }
    }

    static func listenAsync(endpoint: IpcEndpoint) async throws -> PosixListener {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let listener = try listen(endpoint: endpoint)
                    cont.resume(returning: listener)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private static func makeUnixAddress(_ path: String) throws -> sockaddr_un {
        let pathBytes = Array(path.utf8)
        guard !pathBytes.contains(0) else {
            throw ModuleRpcError(code: 3, message: "Unix socket path must not contain NUL")
        }
        var addr = sockaddr_un()
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count + 1 <= maxLen else {
            throw ModuleRpcError(code: 3, message: "Unix socket path exceeds \(maxLen - 1) bytes")
        }
        addr.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (idx, b) in pathBytes.enumerated() {
                buf[idx] = b
            }
            buf[pathBytes.count] = 0
        }
        return addr
    }

    private static func ensureParentDir0700(_ socketPath: String) throws {
        guard let slashIdx = socketPath.lastIndex(of: "/"), slashIdx != socketPath.startIndex else {
            return
        }
        let parent = String(socketPath[..<slashIdx])
        var current = parent.hasPrefix("/") ? "/" : ""
        let components = parent.split(separator: "/", omittingEmptySubsequences: true)
        for comp in components {
            if current.isEmpty || current == "/" {
                current += String(comp)
            } else {
                current += "/" + String(comp)
            }
            if mkdir(current, 0o700) == 0 {
                _ = chmod(current, 0o700)
            } else {
                let err = errno
                if err != EEXIST {
                    throw ModuleRpcError(code: 13, message: "mkdir(\(current)) failed: \(ipcErrnoMessage(err))")
                }
            }
        }
    }

    private static func isUnixSocketAlive(_ path: String) -> Bool {
        guard var addr = try? makeUnixAddress(path) else {
            return false
        }
        let probeFD = socket(AF_UNIX, ipcSockStream, 0)
        guard probeFD >= 0 else {
            return true
        }
        defer { ipcCloseFD(probeFD) }
        ipcConfigureSocket(probeFD, isTCP: false)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                DarwinOrPosixConnect(probeFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc == 0 {
            return true
        }
        let err = errno
        if err == ECONNREFUSED || err == ENOENT {
            return false
        }
        return true
    }

    private static func prepareUnixSocketPath(_ path: String) throws {
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK else {
                throw ModuleRpcError(code: 9, message: "Refusing to overwrite non-socket path: \(path)")
            }
            if isUnixSocketAlive(path) {
                throw ModuleRpcError(code: 9, message: "Unix socket is already in use: \(path)")
            }
            guard unlink(path) == 0 else {
                let err = errno
                throw ModuleRpcError(code: 13, message: "unlink(\(path)) failed: \(ipcErrnoMessage(err))")
            }
        } else {
            let err = errno
            if err != ENOENT {
                throw ModuleRpcError(code: 13, message: "lstat(\(path)) failed: \(ipcErrnoMessage(err))")
            }
        }
    }

    fileprivate static func computeDeadlineNs(_ timeoutMilliseconds: UInt64?) -> UInt64? {
        timeoutMilliseconds.map { ms in
            let now = monotonicNanoseconds()
            let (delta, overflow) = ms.multipliedReportingOverflow(by: 1_000_000)
            if overflow { return UInt64.max }
            let (end, endOverflow) = now.addingReportingOverflow(delta)
            return endOverflow ? UInt64.max : end
        }
    }

    private static func waitConnect(fd: Int32, deadlineNs: UInt64?) throws {
        while true {
            let pollTimeout: Int32
            if let deadlineNs {
                let now = monotonicNanoseconds()
                if now >= deadlineNs {
                    throw ModuleRpcError(code: 4, message: "IPC connect timed out")
                }
                let remainingMs = (deadlineNs - now + 999_999) / 1_000_000
                pollTimeout = remainingMs > UInt64(Int32.max) ? Int32.max : Int32(remainingMs)
            } else {
                pollTimeout = -1
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let rc = poll(&pfd, 1, pollTimeout)
            if rc < 0 {
                let err = errno
                if err == EINTR { continue }
                throw ModuleRpcError(code: 14, message: "poll() during connect failed: \(ipcErrnoMessage(err))")
            }
            if rc == 0 {
                throw ModuleRpcError(code: 4, message: "IPC connect timed out")
            }
            var sockErr: Int32 = 0
            var sockErrLen = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, Int32(SOL_SOCKET), Int32(SO_ERROR), &sockErr, &sockErrLen) == 0 else {
                let err = errno
                throw ModuleRpcError(code: 14, message: "getsockopt(SO_ERROR) failed: \(ipcErrnoMessage(err))")
            }
            if sockErr != 0 {
                throw ModuleRpcError(code: 14, message: "IPC connect failed: \(ipcErrnoMessage(sockErr))")
            }
            return
        }
    }

    private static func connectUnix(path: String, timeoutMilliseconds: UInt64?) throws -> PosixStream {
        var addr = try makeUnixAddress(path)
        let deadlineNs = computeDeadlineNs(timeoutMilliseconds)
        let fd = socket(AF_UNIX, ipcSockStream, 0)
        guard fd >= 0 else {
            let err = errno
            throw ModuleRpcError(code: 14, message: "socket(AF_UNIX) failed: \(ipcErrnoMessage(err))")
        }
        ipcConfigureSocket(fd, isTCP: false)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                DarwinOrPosixConnect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            let err = errno
            if err == EINPROGRESS || err == EINTR {
                do {
                    try waitConnect(fd: fd, deadlineNs: deadlineNs)
                } catch {
                    ipcCloseFD(fd)
                    throw error
                }
            } else {
                ipcCloseFD(fd)
                throw ModuleRpcError(code: 14, message: "connect(\(path)) failed: \(ipcErrnoMessage(err))")
            }
        }
        return try PosixStream(fd: fd)
    }

    private static func connectTCP(host: String, port: UInt16, timeoutMilliseconds: UInt64?) throws -> PosixStream {
        let deadlineNs = computeDeadlineNs(timeoutMilliseconds)
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = ipcSockStream
        var result: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let gai = getaddrinfo(host, portStr, &hints, &result)
        guard gai == 0, let head = result else {
            let msg = gai_strerror(gai).map { String(cString: $0) } ?? "getaddrinfo failed"
            throw ModuleRpcError(code: 14, message: "Resolve \(host):\(port) failed: \(msg)")
        }
        defer { freeaddrinfo(head) }

        var lastError: Error = ModuleRpcError(code: 14, message: "Failed to connect to \(host):\(port)")
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let info = cursor {
            defer { cursor = info.pointee.ai_next }
            if let deadlineNs, monotonicNanoseconds() >= deadlineNs {
                throw ModuleRpcError(code: 4, message: "IPC connect timed out")
            }
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else {
                lastError = ModuleRpcError(code: 14, message: "socket() failed: \(ipcErrnoMessage(errno))")
                continue
            }
            ipcConfigureSocket(fd, isTCP: true)
            let rc = DarwinOrPosixConnect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if rc == 0 {
                return try PosixStream(fd: fd)
            }
            let err = errno
            if err == EINPROGRESS || err == EINTR {
                do {
                    try waitConnect(fd: fd, deadlineNs: deadlineNs)
                    return try PosixStream(fd: fd)
                } catch {
                    ipcCloseFD(fd)
                    lastError = error
                    if let rpc = error as? ModuleRpcError, rpc.code == 4 {
                        throw error
                    }
                    continue
                }
            }
            ipcCloseFD(fd)
            lastError = ModuleRpcError(code: 14, message: "connect(\(host):\(port)) failed: \(ipcErrnoMessage(err))")
        }
        throw lastError
    }

    private static func listenUnix(path: String) throws -> PosixListener {
        try ensureParentDir0700(path)
        try prepareUnixSocketPath(path)
        var addr = try makeUnixAddress(path)
        let fd = socket(AF_UNIX, ipcSockStream, 0)
        guard fd >= 0 else {
            let err = errno
            throw ModuleRpcError(code: 14, message: "socket(AF_UNIX) failed: \(ipcErrnoMessage(err))")
        }
        ipcConfigureSocket(fd, isTCP: false)
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                DarwinOrPosixBind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            ipcCloseFD(fd)
            throw ModuleRpcError(code: 14, message: "bind(\(path)) failed: \(ipcErrnoMessage(err))")
        }
        guard chmod(path, 0o600) == 0 else {
            let err = errno
            _ = unlink(path)
            ipcCloseFD(fd)
            throw ModuleRpcError(code: 13, message: "chmod(\(path), 0600) failed: \(ipcErrnoMessage(err))")
        }
        guard DarwinOrPosixListen(fd, 128) == 0 else {
            let err = errno
            _ = unlink(path)
            ipcCloseFD(fd)
            throw ModuleRpcError(code: 14, message: "listen(\(path)) failed: \(ipcErrnoMessage(err))")
        }
        do {
            return try PosixListener(listenFD: fd, isTCP: false, unixPath: path, canonicalEndpoint: "unix://\(path)")
        } catch {
            _ = unlink(path)
            ipcCloseFD(fd)
            throw error
        }
    }

    private static func listenTCP(host: String, port: UInt16) throws -> PosixListener {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = ipcSockStream
        hints.ai_flags = AI_PASSIVE
        var result: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let gai = getaddrinfo(host, portStr, &hints, &result)
        guard gai == 0, let head = result else {
            let msg = gai_strerror(gai).map { String(cString: $0) } ?? "getaddrinfo failed"
            throw ModuleRpcError(code: 14, message: "Resolve \(host):\(port) failed: \(msg)")
        }
        defer { freeaddrinfo(head) }

        var lastError: Error = ModuleRpcError(code: 14, message: "Failed to bind \(host):\(port)")
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let info = cursor {
            defer { cursor = info.pointee.ai_next }
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else {
                lastError = ModuleRpcError(code: 14, message: "socket() failed: \(ipcErrnoMessage(errno))")
                continue
            }
            ipcConfigureSocket(fd, isTCP: true)
            var reuse: Int32 = 1
            _ = setsockopt(fd, Int32(SOL_SOCKET), Int32(SO_REUSEADDR), &reuse, socklen_t(MemoryLayout<Int32>.size))
            if DarwinOrPosixBind(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) != 0 {
                let err = errno
                ipcCloseFD(fd)
                lastError = ModuleRpcError(code: 14, message: "bind(\(host):\(port)) failed: \(ipcErrnoMessage(err))")
                continue
            }
            if DarwinOrPosixListen(fd, 128) != 0 {
                let err = errno
                ipcCloseFD(fd)
                lastError = ModuleRpcError(code: 14, message: "listen(\(host):\(port)) failed: \(ipcErrnoMessage(err))")
                continue
            }
            do {
                let canonical = try canonicalTCPEndpoint(fd: fd)
                return try PosixListener(listenFD: fd, isTCP: true, unixPath: nil, canonicalEndpoint: canonical)
            } catch {
                ipcCloseFD(fd)
                throw error
            }
        }
        throw lastError
    }

    private static func canonicalTCPEndpoint(fd: Int32) throws -> String {
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let rc = withUnsafeMutablePointer(to: &storage) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &len)
            }
        }
        guard rc == 0 else {
            let err = errno
            throw ModuleRpcError(code: 14, message: "getsockname() failed: \(ipcErrnoMessage(err))")
        }
        let family = Int32(storage.ss_family)
        if family == AF_INET {
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addr = withUnsafePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            }
            guard inet_ntop(AF_INET, &addr.sin_addr, &buf, socklen_t(buf.count)) != nil else {
                throw ModuleRpcError(code: 14, message: "inet_ntop(AF_INET) failed")
            }
            let ip = String(cString: buf)
            let port = UInt16(bigEndian: addr.sin_port)
            return "tcp://\(ip):\(port)"
        }
        if family == AF_INET6 {
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            var addr = withUnsafePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            }
            guard inet_ntop(AF_INET6, &addr.sin6_addr, &buf, socklen_t(buf.count)) != nil else {
                throw ModuleRpcError(code: 14, message: "inet_ntop(AF_INET6) failed")
            }
            let ip = String(cString: buf)
            let port = UInt16(bigEndian: addr.sin6_port)
            return "tcp://[\(ip)]:\(port)"
        }
        throw ModuleRpcError(code: 13, message: "Unsupported address family \(family)")
    }

    static func adoptFD(_ fd: Int32) throws -> PosixStream {
        ipcConfigureSocket(fd, isTCP: false)
        return try PosixStream(fd: fd)
    }

    static func monotonicNanoseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    private static func DarwinOrPosixConnect(_ fd: Int32, _ addr: UnsafePointer<sockaddr>?, _ len: socklen_t) -> Int32 {
        #if canImport(Darwin)
        return Darwin.connect(fd, addr, len)
        #elseif canImport(Glibc)
        return Glibc.connect(fd, addr, len)
        #elseif canImport(Musl)
        return Musl.connect(fd, addr, len)
        #endif
    }

    private static func DarwinOrPosixBind(_ fd: Int32, _ addr: UnsafePointer<sockaddr>?, _ len: socklen_t) -> Int32 {
        #if canImport(Darwin)
        return Darwin.bind(fd, addr, len)
        #elseif canImport(Glibc)
        return Glibc.bind(fd, addr, len)
        #elseif canImport(Musl)
        return Musl.bind(fd, addr, len)
        #endif
    }

    private static func DarwinOrPosixListen(_ fd: Int32, _ backlog: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.listen(fd, backlog)
        #elseif canImport(Glibc)
        return Glibc.listen(fd, backlog)
        #elseif canImport(Musl)
        return Musl.listen(fd, backlog)
        #endif
    }

    fileprivate static func platformAccept(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.accept(fd, nil, nil)
        #elseif canImport(Glibc)
        return Glibc.accept(fd, nil, nil)
        #elseif canImport(Musl)
        return Musl.accept(fd, nil, nil)
        #endif
    }

    fileprivate static func platformSend(_ fd: Int32, _ ptr: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.send(fd, ptr, count, ipcSendFlags)
        #elseif canImport(Glibc)
        return Glibc.send(fd, ptr, count, ipcSendFlags)
        #elseif canImport(Musl)
        return Musl.send(fd, ptr, count, ipcSendFlags)
        #endif
    }

    fileprivate static func platformWrite(_ fd: Int32, _ ptr: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.write(fd, ptr, count)
        #elseif canImport(Glibc)
        return Glibc.write(fd, ptr, count)
        #elseif canImport(Musl)
        return Musl.write(fd, ptr, count)
        #endif
    }

    fileprivate static func platformRead(_ fd: Int32, _ ptr: UnsafeMutableRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.read(fd, ptr, count)
        #elseif canImport(Glibc)
        return Glibc.read(fd, ptr, count)
        #elseif canImport(Musl)
        return Musl.read(fd, ptr, count)
        #endif
    }
}

final class PosixStream: @unchecked Sendable {
    private let fd: Int32
    private let wakeReadFD: Int32
    private let wakeWriteFD: Int32

    private let cond = NSCondition()
    private var started = false
    private var activeWorkers = 0
    private var fdsClosed = false
    private var wakeSignaled = false
    private var writeClosed = false
    private var drainAndClose = false
    private var drainDeadlineNs: UInt64?
    private var closeNotified = false
    private var closeError: ModuleRpcError?
    private var writeQueue: [[UInt8]] = []
    private var writeHead = 0
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    private var onFrame: (@Sendable (IpcFrame) -> Void)?
    private var onClose: (@Sendable (ModuleRpcError) -> Void)?
    private var maxPayload: Int = IpcWire.defaultMaxFramePayload
    private var activeMaxPayload: Int = IpcWire.defaultMaxFramePayload

    init(fd: Int32) throws {
        let wake = try ipcMakeWakePipe()
        self.fd = fd
        self.wakeReadFD = wake.readFD
        self.wakeWriteFD = wake.writeFD
    }

    deinit {
        cond.lock()
        let needClose = !started && !fdsClosed
        if needClose {
            fdsClosed = true
        }
        cond.unlock()
        if needClose {
            ipcCloseFD(fd)
            ipcCloseFD(wakeWriteFD)
            ipcCloseFD(wakeReadFD)
        }
    }

    func start(
        maxPayload: Int,
        initialMaxPayload: Int? = nil,
        onFrame: @escaping @Sendable (IpcFrame) -> Void,
        onClose: @escaping @Sendable (ModuleRpcError) -> Void
    ) {
        cond.lock()
        precondition(!started, "PosixStream started twice")
        let clamped = IpcWire.clampMaxPayload(maxPayload)
        self.maxPayload = clamped
        if let initialMaxPayload {
            self.activeMaxPayload = min(IpcWire.clampMaxPayload(initialMaxPayload), clamped)
        } else {
            self.activeMaxPayload = clamped
        }
        self.onFrame = onFrame
        self.onClose = onClose
        started = true
        activeWorkers = 2
        cond.unlock()

        IpcWorkerThread { self.readLoop() }.start()
        IpcWorkerThread { self.writeLoop() }.start()
    }

    func setMaxPayload(_ limit: Int) {
        cond.lock()
        activeMaxPayload = min(IpcWire.clampMaxPayload(limit), maxPayload)
        cond.unlock()
    }

    @discardableResult
    func enqueue(_ bytes: [UInt8]) -> Bool {
        cond.lock()
        if writeClosed || drainAndClose || fdsClosed {
            cond.unlock()
            return false
        }
        writeQueue.append(bytes)
        cond.signal()
        cond.unlock()
        return true
    }

    func enqueueFinalAndClose(_ bytes: [UInt8], drainTimeoutMilliseconds: UInt64 = 200) {
        cond.lock()
        if !writeClosed && !fdsClosed {
            writeQueue.removeAll(keepingCapacity: false)
            writeHead = 0
            writeQueue.append(bytes)
            drainAndClose = true
            let deadline = IpcSocketIO.computeDeadlineNs(drainTimeoutMilliseconds)
            if let existing = drainDeadlineNs, let deadline {
                drainDeadlineNs = min(existing, deadline)
            } else {
                drainDeadlineNs = deadline
            }
            if !wakeSignaled && started {
                wakeSignaled = true
                ipcWriteWakeByte(wakeWriteFD)
            }
        }
        let closeUnstarted = !started && !fdsClosed
        if closeUnstarted {
            fdsClosed = true
        }
        cond.signal()
        cond.unlock()

        if closeUnstarted {
            ipcCloseFD(fd)
            ipcCloseFD(wakeWriteFD)
            ipcCloseFD(wakeReadFD)
        }
    }

    func close(graceful: Bool = false, drainTimeoutMilliseconds: UInt64 = 500) {
        cond.lock()
        if graceful {
            drainAndClose = true
            let deadline = IpcSocketIO.computeDeadlineNs(drainTimeoutMilliseconds)
            if let existing = drainDeadlineNs, let deadline {
                drainDeadlineNs = min(existing, deadline)
            } else {
                drainDeadlineNs = deadline
            }
        } else {
            writeClosed = true
            writeQueue.removeAll(keepingCapacity: false)
            writeHead = 0
        }
        if !wakeSignaled && !fdsClosed && started {
            wakeSignaled = true
            ipcWriteWakeByte(wakeWriteFD)
        }
        let closeUnstarted = !started && !fdsClosed
        if closeUnstarted {
            fdsClosed = true
        }
        cond.signal()
        cond.unlock()

        if closeUnstarted {
            ipcCloseFD(fd)
            ipcCloseFD(wakeWriteFD)
            ipcCloseFD(wakeReadFD)
        }
    }

    func waitClosed() async {
        await withCheckedContinuation { continuation in
            cond.lock()
            if fdsClosed || !started {
                cond.unlock()
                continuation.resume()
            } else {
                closeWaiters.append(continuation)
                cond.unlock()
            }
        }
    }

    private func triggerFailure(_ error: ModuleRpcError) {
        var notifyCallback: (@Sendable (ModuleRpcError) -> Void)?

        cond.lock()
        if closeError == nil {
            closeError = error
        }
        writeClosed = true
        writeQueue.removeAll(keepingCapacity: false)
        writeHead = 0
        if !wakeSignaled && !fdsClosed {
            wakeSignaled = true
            ipcWriteWakeByte(wakeWriteFD)
        }
        if !closeNotified {
            closeNotified = true
            notifyCallback = onClose
        }
        let resolved = closeError ?? error
        cond.signal()
        cond.unlock()

        notifyCallback?(resolved)
    }

    private func workerFinished() {
        var shouldCloseFDs = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        cond.lock()
        activeWorkers -= 1
        if activeWorkers == 0 && !fdsClosed {
            fdsClosed = true
            shouldCloseFDs = true
            waiters = closeWaiters
            closeWaiters.removeAll()
            onFrame = nil
            onClose = nil
        }
        cond.unlock()

        if shouldCloseFDs {
            ipcCloseFD(fd)
            ipcCloseFD(wakeWriteFD)
            ipcCloseFD(wakeReadFD)
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    private func readLoop() {
        defer { workerFinished() }
        cond.lock()
        let initialLimit = activeMaxPayload
        cond.unlock()
        let decoder = IpcFrameDecoder(maxPayload: initialLimit)
        var scratch = [UInt8](repeating: 0, count: 65_536)

        while true {
            var pfds = [
                pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
            ]
            let rc = poll(&pfds, 2, -1)
            if rc < 0 {
                let err = errno
                if err == EINTR { continue }
                triggerFailure(ModuleRpcError(code: 14, message: "IPC poll failed: \(ipcErrnoMessage(err))"))
                return
            }
            if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                cond.lock()
                let drainingOnly = drainAndClose && !writeClosed
                cond.unlock()
                if drainingOnly {
                    return
                }
                triggerFailure(ModuleRpcError(code: 14, message: "IPC connection closed"))
                return
            }
            if (pfds[0].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) == 0 {
                continue
            }

            while true {
                cond.lock()
                let stopBeforeRead = writeClosed || drainAndClose
                cond.unlock()
                if stopBeforeRead {
                    return
                }
                let n = scratch.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return IpcSocketIO.platformRead(fd, base, raw.count)
                }
                if n > 0 {
                    do {
                        scratch.withUnsafeBufferPointer { buf in
                            let slice = UnsafeBufferPointer(start: buf.baseAddress, count: n)
                            decoder.append(slice)
                        }
                        while true {
                            cond.lock()
                            let handler = onFrame
                            let stopped = writeClosed || drainAndClose
                            let curLimit = activeMaxPayload
                            cond.unlock()
                            if stopped {
                                return
                            }
                            decoder.updateMaxPayload(curLimit)
                            guard let frame = try decoder.nextFrame() else {
                                break
                            }
                            handler?(frame)
                        }
                    } catch let err as ModuleRpcError {
                        triggerFailure(err)
                        return
                    } catch {
                        triggerFailure(ModuleRpcError(code: 13, message: String(describing: error)))
                        return
                    }
                    continue
                }
                if n == 0 {
                    cond.lock()
                    let drainingOnly = drainAndClose && !writeClosed
                    cond.unlock()
                    if drainingOnly {
                        return
                    }
                    triggerFailure(ModuleRpcError(code: 14, message: "IPC connection closed"))
                    return
                }
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { break }
                triggerFailure(ModuleRpcError(code: 14, message: "IPC read failed: \(ipcErrnoMessage(err))"))
                return
            }
        }
    }

    private func writeLoop() {
        defer { workerFinished() }
        while true {
            var item: [UInt8]?

            cond.lock()
            while writeHead >= writeQueue.count && !writeClosed && !drainAndClose {
                cond.wait()
            }
            if writeClosed {
                cond.unlock()
                triggerFailure(ModuleRpcError(code: 14, message: "IPC connection closed"))
                return
            }
            if writeHead < writeQueue.count {
                item = writeQueue[writeHead]
                writeQueue[writeHead] = []
                writeHead += 1
                if writeHead == writeQueue.count {
                    writeQueue.removeAll(keepingCapacity: writeQueue.capacity <= 64)
                    writeHead = 0
                } else if writeHead >= 64 && writeHead * 2 >= writeQueue.count {
                    writeQueue.removeFirst(writeHead)
                    writeHead = 0
                }
            } else if drainAndClose {
                cond.unlock()
                triggerFailure(ModuleRpcError(code: 14, message: "IPC connection closed"))
                return
            }
            cond.unlock()

            guard let bytes = item else { continue }
            var offset = 0
            while offset < bytes.count {
                let remaining = bytes.count - offset
                let sent = bytes.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    let ptr = base.advanced(by: offset)
                    let s = IpcSocketIO.platformSend(fd, ptr, remaining)
                    if s == -1 && errno == ENOTSOCK {
                        return IpcSocketIO.platformWrite(fd, ptr, remaining)
                    }
                    return s
                }
                if sent > 0 {
                    offset += sent
                    continue
                }
                let err = errno
                if sent == -1 && err == EINTR {
                    continue
                }
                if sent == -1 && (err == EAGAIN || err == EWOULDBLOCK) {
                    cond.lock()
                    let isClosed = writeClosed
                    let isDraining = drainAndClose
                    let deadline = drainDeadlineNs
                    cond.unlock()
                    if isClosed {
                        triggerFailure(ModuleRpcError(code: 14, message: "IPC connection closed"))
                        return
                    }
                    if isDraining {
                        let pollMs: Int32
                        if let deadline {
                            let now = IpcSocketIO.monotonicNanoseconds()
                            if now >= deadline {
                                triggerFailure(ModuleRpcError(code: 14, message: "IPC drain write timed out"))
                                return
                            }
                            let remMs = (deadline - now + 999_999) / 1_000_000
                            pollMs = Int32(min(remMs, 50))
                        } else {
                            pollMs = 50
                        }
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let prc = poll(&pfd, 1, pollMs)
                        if prc < 0 {
                            if errno == EINTR { continue }
                            triggerFailure(ModuleRpcError(code: 14, message: "IPC drain poll failed: \(ipcErrnoMessage(errno))"))
                            return
                        }
                        continue
                    } else {
                        var pfds = [
                            pollfd(fd: fd, events: Int16(POLLOUT), revents: 0),
                            pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
                        ]
                        let prc = poll(&pfds, 2, -1)
                        if prc < 0 {
                            if errno == EINTR { continue }
                            triggerFailure(ModuleRpcError(code: 14, message: "IPC write poll failed: \(ipcErrnoMessage(errno))"))
                            return
                        }
                        if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                            cond.lock()
                            let nowClosed = writeClosed
                            cond.unlock()
                            if nowClosed {
                                triggerFailure(ModuleRpcError(code: 14, message: "IPC connection closed"))
                                return
                            }
                            continue
                        }
                    }
                    continue
                }
                triggerFailure(ModuleRpcError(code: 14, message: "IPC write failed: \(ipcErrnoMessage(err))"))
                return
            }
        }
    }
}

final class PosixListener: @unchecked Sendable {
    let canonicalEndpoint: String

    private let listenFD: Int32
    private let isTCP: Bool
    private let unixPath: String?
    private let wakeReadFD: Int32
    private let wakeWriteFD: Int32

    private let lock = NSLock()
    private var started = false
    private var stopped = false
    private var closed = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []

    init(listenFD: Int32, isTCP: Bool, unixPath: String?, canonicalEndpoint: String) throws {
        let wake = try ipcMakeWakePipe()
        self.listenFD = listenFD
        self.isTCP = isTCP
        self.unixPath = unixPath
        self.canonicalEndpoint = canonicalEndpoint
        self.wakeReadFD = wake.readFD
        self.wakeWriteFD = wake.writeFD
    }

    deinit {
        lock.lock()
        let needClose = !started && !closed
        if needClose { closed = true }
        lock.unlock()
        if needClose {
            if let unixPath { _ = unlink(unixPath) }
            ipcCloseFD(listenFD)
            ipcCloseFD(wakeWriteFD)
            ipcCloseFD(wakeReadFD)
        }
    }

    func start(onAccept: @escaping @Sendable (PosixStream) -> Void) {
        lock.lock()
        precondition(!started, "PosixListener started twice")
        started = true
        lock.unlock()

        IpcWorkerThread {
            self.acceptLoop(onAccept: onAccept)
        }.start()
    }

    func stop() {
        var closeUnstarted = false
        lock.lock()
        if !stopped {
            stopped = true
            if started && !closed {
                ipcWriteWakeByte(wakeWriteFD)
            } else if !started && !closed {
                closed = true
                closeUnstarted = true
            }
        }
        lock.unlock()

        if closeUnstarted {
            if let unixPath { _ = unlink(unixPath) }
            ipcCloseFD(listenFD)
            ipcCloseFD(wakeWriteFD)
            ipcCloseFD(wakeReadFD)
        }
    }

    func waitClosed() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if closed || !started {
                lock.unlock()
                continuation.resume()
            } else {
                stopWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    private func acceptLoop(onAccept: @escaping @Sendable (PosixStream) -> Void) {
        defer {
            var waiters: [CheckedContinuation<Void, Never>] = []
            lock.lock()
            if !closed {
                closed = true
                waiters = stopWaiters
                stopWaiters.removeAll()
            }
            lock.unlock()
            if let unixPath { _ = unlink(unixPath) }
            ipcCloseFD(listenFD)
            ipcCloseFD(wakeWriteFD)
            ipcCloseFD(wakeReadFD)
            for waiter in waiters {
                waiter.resume()
            }
        }

        while true {
            var pfds = [
                pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
            ]
            let rc = poll(&pfds, 2, -1)
            if rc < 0 {
                if errno == EINTR { continue }
                return
            }
            if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                return
            }
            lock.lock()
            let shouldStop = stopped
            lock.unlock()
            if shouldStop { return }

            if (pfds[0].revents & Int16(POLLERR | POLLNVAL)) != 0 {
                return
            }
            if (pfds[0].revents & Int16(POLLIN)) == 0 {
                continue
            }
            while true {
                let clientFD = IpcSocketIO.platformAccept(listenFD)
                if clientFD < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK { break }
                    if err == ECONNABORTED || err == ECONNRESET || err == EPROTO
                        || err == ENETDOWN || err == EHOSTUNREACH {
                        continue
                    }
                    if err == EMFILE || err == ENFILE || err == ENOMEM || err == ENOBUFS {
                        usleep(20_000)
                        break
                    }
                    return
                }
                ipcConfigureSocket(clientFD, isTCP: isTCP)
                if let stream = try? PosixStream(fd: clientFD) {
                    onAccept(stream)
                } else {
                    ipcCloseFD(clientFD)
                }
            }
        }
    }
}

#if os(macOS) || os(Linux)
enum IpcPosixSpawn {
    static func spawnSocketpair(
        executable: String,
        arguments: [String],
        environment: [String: String]?
    ) throws -> (parentFD: Int32, pid: pid_t) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, ipcSockStream, 0, &fds) == 0 else {
            let err = errno
            throw ModuleRpcError(code: 14, message: "socketpair() failed: \(ipcErrnoMessage(err))")
        }
        var parentFD = fds[0]
        var childFD = fds[1]
        ipcSetCloExec(parentFD)
        ipcSetCloExec(childFD)

        if parentFD == 3 {
            let moved = fcntl(parentFD, F_DUPFD_CLOEXEC, 4)
            guard moved >= 0 else {
                let err = errno
                ipcCloseFD(parentFD)
                ipcCloseFD(childFD)
                throw ModuleRpcError(code: 14, message: "fcntl(F_DUPFD_CLOEXEC) failed: \(ipcErrnoMessage(err))")
            }
            ipcCloseFD(parentFD)
            parentFD = moved
        }
        if childFD == 3 {
            let moved = fcntl(childFD, F_DUPFD_CLOEXEC, 4)
            guard moved >= 0 else {
                let err = errno
                ipcCloseFD(parentFD)
                ipcCloseFD(childFD)
                throw ModuleRpcError(code: 14, message: "fcntl(F_DUPFD_CLOEXEC) failed: \(ipcErrnoMessage(err))")
            }
            ipcCloseFD(childFD)
            childFD = moved
        }
        ipcConfigureSocket(parentFD, isTCP: false)

        let argvStrings = [executable] + arguments
        var argvPtrs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argvPtrs.append(nil)
        defer {
            for case let ptr? in argvPtrs {
                free(ptr)
            }
        }

        var envDict = ProcessInfo.processInfo.environment
        if let environment {
            for (k, v) in environment {
                envDict[k] = v
            }
        }
        envDict[IpcWire.envVarIPC] = "fd:3"
        let envStrings = envDict.map { "\($0.key)=\($0.value)" }
        var envPtrs: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        envPtrs.append(nil)
        defer {
            for case let ptr? in envPtrs {
                free(ptr)
            }
        }

        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t? = nil
        #else
        var actions = posix_spawn_file_actions_t()
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            ipcCloseFD(parentFD)
            ipcCloseFD(childFD)
            throw ModuleRpcError(code: 14, message: "posix_spawn_file_actions_init failed")
        }
        defer { _ = posix_spawn_file_actions_destroy(&actions) }

        let dupRC = posix_spawn_file_actions_adddup2(&actions, childFD, 3)
        let closeRC = posix_spawn_file_actions_addclose(&actions, childFD)
        if dupRC != 0 || closeRC != 0 {
            ipcCloseFD(parentFD)
            ipcCloseFD(childFD)
            throw ModuleRpcError(code: 14, message: "posix_spawn file actions setup failed")
        }

        var pid: pid_t = 0
        let spawnRC = executable.withCString { exePtr in
            argvPtrs.withUnsafeMutableBufferPointer { argvBuf in
                envPtrs.withUnsafeMutableBufferPointer { envBuf in
                    guard let argvBase = argvBuf.baseAddress, let envBase = envBuf.baseAddress else {
                        return EINVAL
                    }
                    return posix_spawnp(&pid, exePtr, &actions, nil, argvBase, envBase)
                }
            }
        }
        ipcCloseFD(childFD)
        guard spawnRC == 0 else {
            ipcCloseFD(parentFD)
            throw ModuleRpcError(code: 14, message: "posix_spawnp(\(executable)) failed: \(ipcErrnoMessage(spawnRC))")
        }
        return (parentFD, pid)
    }

    private static func pollReaped(pid: pid_t) -> Bool {
        var status: Int32 = 0
        while true {
            let rc = waitpid(pid, &status, WNOHANG)
            if rc > 0 {
                return true
            }
            if rc == 0 {
                return false
            }
            let err = errno
            if err == EINTR {
                continue
            }
            return err == ECHILD
        }
    }

    static func terminateAndReap(pid: pid_t) {
        if pollReaped(pid: pid) {
            return
        }
        _ = kill(pid, SIGTERM)
        for _ in 0..<15 {
            if pollReaped(pid: pid) {
                return
            }
            usleep(10_000)
        }
        _ = kill(pid, SIGKILL)
        var status: Int32 = 0
        while true {
            let rc = waitpid(pid, &status, 0)
            if rc > 0 || (rc < 0 && errno != EINTR) {
                return
            }
        }
    }
}
#endif

#endif
