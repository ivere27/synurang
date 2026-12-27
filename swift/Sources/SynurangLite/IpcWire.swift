import Foundation

public enum IpcWire {
    public static let envVarIPC = "SYNURANG_IPC"

    public static let protocolVersion: UInt16 = 1
    public static let defaultMaxFramePayload: Int = 16 * 1024 * 1024
    public static let maxFramePayload: Int = 16 * 1024 * 1024
    public static let maxHandshakePayload: Int = 64 * 1024
    public static let minMaxFramePayload: Int = 1024
    public static let headerLen: Int = 9

    public static let kindHello: UInt8 = 0x01
    public static let kindHelloAck: UInt8 = 0x02
    public static let kindOpen: UInt8 = 0x03
    public static let kindMessage: UInt8 = 0x04
    public static let kindHalfClose: UInt8 = 0x05
    public static let kindCancel: UInt8 = 0x06
    public static let kindTerminal: UInt8 = 0x07
    public static let kindGoAway: UInt8 = 0x08

    public static let openFlagRequestStream: UInt8 = 1 << 0
    public static let openFlagResponseStream: UInt8 = 1 << 1
    public static let openFlagHasShape: UInt8 = 1 << 2

    public static let goAwayDrain: UInt8 = 0
    public static let goAwayForce: UInt8 = 1

    private static let magicBytes: [UInt8] = [0x53, 0x49, 0x50, 0x43] // "SIPC"

    public static func clampMaxPayload(_ value: Int) -> Int {
        min(max(value, minMaxFramePayload), maxFramePayload)
    }

    public static func findMetadataValue(_ metadata: [IpcMetadataEntry], key: String) -> Data? {
        for entry in metadata where entry.key == key {
            return entry.value
        }
        return nil
    }

    public static func encodeCoreError(grpcCode: Int32, message: String, code: Int32 = 0) -> Data {
        var writer = ProtoWriter()
        if code != 0 {
            writer.writeInt32(fieldNumber: 1, value: code)
        }
        if !message.isEmpty {
            writer.writeString(fieldNumber: 2, value: message)
        }
        if grpcCode != 0 {
            writer.writeInt32(fieldNumber: 3, value: grpcCode)
        }
        return writer.data
    }

    public static func decodeCoreError(code: Int32, details: Data) -> ModuleRpcError {
        var message: String?
        if !details.isEmpty {
            var reader = ProtoReader(data: details)
            while true {
                do {
                    guard let tag = try reader.readTag() else { break }
                    if tag.fieldNumber == 2 && tag.wire == .lengthDelimited {
                        let parsed = try reader.readString()
                        if !parsed.isEmpty {
                            message = parsed
                        }
                    } else {
                        try reader.skip(wire: tag.wire)
                    }
                } catch {
                    break
                }
            }
        }
        let resolvedMessage: String
        if let message, !message.isEmpty {
            resolvedMessage = message
        } else if code == 1 {
            resolvedMessage = "Call cancelled"
        } else if code == 4 {
            resolvedMessage = "Deadline exceeded"
        } else {
            resolvedMessage = "RPC failed (\(code))"
        }
        return ModuleRpcError(code: code, message: resolvedMessage, details: details)
    }

    static func encodeFrame(callID: UInt32, kind: UInt8, payload: [UInt8], maxPayload: Int) throws -> [UInt8] {
        guard payload.count <= maxPayload else {
            throw ModuleRpcError(code: 8, message: "IPC frame size \(payload.count) exceeds limit \(maxPayload)")
        }
        let totalLen = UInt64(5) + UInt64(payload.count)
        guard totalLen <= UInt64(UInt32.max) else {
            throw ModuleRpcError(code: 8, message: "IPC frame size exceeds u32")
        }
        var out: [UInt8] = []
        out.reserveCapacity(headerLen + payload.count)
        appendU32BE(&out, UInt32(totalLen))
        appendU32BE(&out, callID)
        out.append(kind)
        out.append(contentsOf: payload)
        return out
    }

    static func encodeFrame(callID: UInt32, kind: UInt8, payload: Data, maxPayload: Int) throws -> [UInt8] {
        guard payload.count <= maxPayload else {
            throw ModuleRpcError(code: 8, message: "IPC frame size \(payload.count) exceeds limit \(maxPayload)")
        }
        let totalLen = UInt64(5) + UInt64(payload.count)
        guard totalLen <= UInt64(UInt32.max) else {
            throw ModuleRpcError(code: 8, message: "IPC frame size exceeds u32")
        }
        var out: [UInt8] = []
        out.reserveCapacity(headerLen + payload.count)
        appendU32BE(&out, UInt32(totalLen))
        appendU32BE(&out, callID)
        out.append(kind)
        out.append(contentsOf: payload)
        return out
    }

    static func encodeHello(flags: UInt16 = 0, metadata: [IpcMetadataEntry] = [], maxPayload: Int) throws -> [UInt8] {
        var payload: [UInt8] = []
        payload.reserveCapacity(8)
        payload.append(contentsOf: magicBytes)
        appendU16BE(&payload, protocolVersion)
        appendU16BE(&payload, flags)
        try appendMetadata(&payload, metadata)
        return try encodeFrame(callID: 0, kind: kindHello, payload: payload, maxPayload: maxPayload)
    }

    static func decodeHello(_ payload: [UInt8]) throws -> IpcHelloPayload {
        guard payload.count >= 8 else {
            throw ModuleRpcError(code: 13, message: "Truncated HELLO frame")
        }
        guard payload[0] == magicBytes[0],
              payload[1] == magicBytes[1],
              payload[2] == magicBytes[2],
              payload[3] == magicBytes[3] else {
            throw ModuleRpcError(code: 13, message: "Invalid SIPC magic")
        }
        let version = readU16BE(payload, at: 4)
        let flags = readU16BE(payload, at: 6)
        var pos = 8
        let metadata = try decodeMetadata(payload, pos: &pos)
        return IpcHelloPayload(version: version, flags: flags, metadata: metadata)
    }

    static func encodeHelloAck(
        status: UInt8,
        message: String,
        metadata: [IpcMetadataEntry] = [],
        maxPayload: Int
    ) throws -> [UInt8] {
        let msgBytes = Array(message.utf8)
        guard msgBytes.count <= Int(UInt16.max) else {
            throw ModuleRpcError(code: 3, message: "HELLO_ACK message exceeds u16")
        }
        var payload: [UInt8] = []
        payload.reserveCapacity(5 + msgBytes.count)
        appendU16BE(&payload, protocolVersion)
        payload.append(status)
        appendU16BE(&payload, UInt16(msgBytes.count))
        payload.append(contentsOf: msgBytes)
        try appendMetadata(&payload, metadata)
        return try encodeFrame(callID: 0, kind: kindHelloAck, payload: payload, maxPayload: maxPayload)
    }

    static func decodeHelloAck(_ payload: [UInt8]) throws -> IpcHelloAckPayload {
        guard payload.count >= 5 else {
            throw ModuleRpcError(code: 13, message: "Truncated HELLO_ACK frame")
        }
        let version = readU16BE(payload, at: 0)
        let status = payload[2]
        let msgLen = Int(readU16BE(payload, at: 3))
        guard payload.count - 5 >= msgLen else {
            throw ModuleRpcError(code: 13, message: "Truncated HELLO_ACK message")
        }
        let message = try decodeUTF8(payload, offset: 5, length: msgLen, label: "HELLO_ACK message")
        var pos = 5 + msgLen
        let metadata = try decodeMetadata(payload, pos: &pos)
        return IpcHelloAckPayload(version: version, status: status, message: message, metadata: metadata)
    }

    static func encodeOpen(
        callID: UInt32,
        path: String,
        requestStream: Bool,
        responseStream: Bool,
        hasShape: Bool = true,
        timeoutMilliseconds: UInt64? = nil,
        metadata: [IpcMetadataEntry] = [],
        maxPayload: Int
    ) throws -> [UInt8] {
        let pathBytes = Array(path.utf8)
        guard pathBytes.count <= Int(UInt16.max) else {
            throw ModuleRpcError(code: 3, message: "Method path exceeds u16")
        }
        var flags: UInt8 = 0
        if requestStream { flags |= openFlagRequestStream }
        if responseStream { flags |= openFlagResponseStream }
        if hasShape { flags |= openFlagHasShape }

        var payload: [UInt8] = []
        payload.reserveCapacity(11 + pathBytes.count)
        payload.append(flags)
        let encodedTimeout: UInt64
        if let timeoutMilliseconds {
            encodedTimeout = timeoutMilliseconds == UInt64.max ? UInt64.max - 1 : timeoutMilliseconds
        } else {
            encodedTimeout = UInt64.max
        }
        appendU64BE(&payload, encodedTimeout)
        appendU16BE(&payload, UInt16(pathBytes.count))
        payload.append(contentsOf: pathBytes)
        try appendMetadata(&payload, metadata)
        return try encodeFrame(callID: callID, kind: kindOpen, payload: payload, maxPayload: maxPayload)
    }

    static func decodeOpen(_ payload: [UInt8]) throws -> IpcOpenPayload {
        guard payload.count >= 11 else {
            throw ModuleRpcError(code: 13, message: "Truncated OPEN frame")
        }
        let flags = payload[0]
        let timeoutRaw = readU64BE(payload, at: 1)
        let pathLen = Int(readU16BE(payload, at: 9))
        guard payload.count - 11 >= pathLen else {
            throw ModuleRpcError(code: 13, message: "Truncated OPEN path")
        }
        let path = try decodeUTF8(payload, offset: 11, length: pathLen, label: "OPEN path")
        var pos = 11 + pathLen
        let metadata = try decodeMetadata(payload, pos: &pos)
        return IpcOpenPayload(
            requestStream: (flags & openFlagRequestStream) != 0,
            responseStream: (flags & openFlagResponseStream) != 0,
            hasShape: (flags & openFlagHasShape) != 0,
            timeoutMilliseconds: timeoutRaw == UInt64.max ? nil : timeoutRaw,
            path: path,
            metadata: metadata
        )
    }

    static func encodeCancel(callID: UInt32, code: Int32, maxPayload: Int) throws -> [UInt8] {
        let clamped: UInt8 = (code >= 1 && code <= 16) ? UInt8(code) : 1
        return try encodeFrame(callID: callID, kind: kindCancel, payload: [clamped], maxPayload: maxPayload)
    }

    static func decodeCancel(_ payload: [UInt8]) -> Int32 {
        if let first = payload.first, first >= 1 && first <= 16 {
            return Int32(first)
        }
        return 1
    }

    static func encodeTerminal(
        callID: UInt32,
        code: UInt8,
        details: Data,
        trailers: [IpcMetadataEntry] = [],
        maxPayload: Int
    ) throws -> [UInt8] {
        guard UInt64(details.count) <= UInt64(UInt32.max) else {
            throw ModuleRpcError(code: 13, message: "TERMINAL details exceed u32")
        }
        var payload: [UInt8] = []
        payload.reserveCapacity(5 + details.count)
        payload.append(code)
        appendU32BE(&payload, UInt32(details.count))
        payload.append(contentsOf: details)
        try appendMetadata(&payload, trailers)
        return try encodeFrame(callID: callID, kind: kindTerminal, payload: payload, maxPayload: maxPayload)
    }

    static func decodeTerminal(_ payload: [UInt8]) throws -> IpcTerminalPayload {
        guard payload.count >= 5 else {
            throw ModuleRpcError(code: 13, message: "Truncated TERMINAL frame")
        }
        let code = payload[0]
        let detailsLen = readU32BE(payload, at: 1)
        guard UInt64(payload.count - 5) >= UInt64(detailsLen) else {
            throw ModuleRpcError(code: 13, message: "Truncated TERMINAL details")
        }
        let dLen = Int(detailsLen)
        let details = dLen == 0 ? Data() : Data(payload[5..<(5 + dLen)])
        var pos = 5 + dLen
        let trailers = try decodeMetadata(payload, pos: &pos)
        return IpcTerminalPayload(code: code, details: details, trailers: trailers)
    }

    static func encodeGoAway(reason: UInt8, message: String, maxPayload: Int) throws -> [UInt8] {
        let msgBytes = Array(message.utf8)
        guard msgBytes.count <= Int(UInt16.max) else {
            throw ModuleRpcError(code: 3, message: "GOAWAY message exceeds u16")
        }
        var payload: [UInt8] = []
        payload.reserveCapacity(3 + msgBytes.count)
        payload.append(reason)
        appendU16BE(&payload, UInt16(msgBytes.count))
        payload.append(contentsOf: msgBytes)
        return try encodeFrame(callID: 0, kind: kindGoAway, payload: payload, maxPayload: maxPayload)
    }

    static func decodeGoAway(_ payload: [UInt8]) throws -> IpcGoAwayPayload {
        guard payload.count >= 3 else {
            throw ModuleRpcError(code: 13, message: "Truncated GOAWAY frame")
        }
        let reason = payload[0]
        let msgLen = Int(readU16BE(payload, at: 1))
        guard payload.count - 3 >= msgLen else {
            throw ModuleRpcError(code: 13, message: "Truncated GOAWAY message")
        }
        let message = try decodeUTF8(payload, offset: 3, length: msgLen, label: "GOAWAY message")
        return IpcGoAwayPayload(reason: reason, message: message)
    }

    private static func appendMetadata(_ out: inout [UInt8], _ metadata: [IpcMetadataEntry]) throws {
        if metadata.isEmpty {
            return
        }
        guard metadata.count <= Int(UInt16.max) else {
            throw ModuleRpcError(code: 3, message: "Metadata entry count exceeds u16")
        }
        appendU16BE(&out, UInt16(metadata.count))
        for entry in metadata {
            let keyBytes = Array(entry.key.utf8)
            guard keyBytes.count <= Int(UInt16.max) else {
                throw ModuleRpcError(code: 3, message: "Metadata key exceeds u16")
            }
            guard UInt64(entry.value.count) <= UInt64(UInt32.max) else {
                throw ModuleRpcError(code: 3, message: "Metadata value exceeds u32")
            }
            appendU16BE(&out, UInt16(keyBytes.count))
            out.append(contentsOf: keyBytes)
            appendU32BE(&out, UInt32(entry.value.count))
            out.append(contentsOf: entry.value)
        }
    }

    private static func decodeMetadata(_ payload: [UInt8], pos: inout Int) throws -> [IpcMetadataEntry] {
        if pos == payload.count {
            return []
        }
        guard payload.count - pos >= 2 else {
            throw ModuleRpcError(code: 13, message: "Truncated metadata count")
        }
        let count = Int(readU16BE(payload, at: pos))
        pos += 2
        var result: [IpcMetadataEntry] = []
        result.reserveCapacity(min(count, 64))
        for _ in 0..<count {
            guard payload.count - pos >= 2 else {
                throw ModuleRpcError(code: 13, message: "Truncated metadata key length")
            }
            let keyLen = Int(readU16BE(payload, at: pos))
            pos += 2
            guard payload.count - pos >= keyLen else {
                throw ModuleRpcError(code: 13, message: "Truncated metadata key")
            }
            let key = try decodeUTF8(payload, offset: pos, length: keyLen, label: "metadata key")
            pos += keyLen
            guard payload.count - pos >= 4 else {
                throw ModuleRpcError(code: 13, message: "Truncated metadata value length")
            }
            let valLen = readU32BE(payload, at: pos)
            pos += 4
            guard UInt64(payload.count - pos) >= UInt64(valLen) else {
                throw ModuleRpcError(code: 13, message: "Truncated metadata value")
            }
            let vLen = Int(valLen)
            let value = vLen == 0 ? Data() : Data(payload[pos..<(pos + vLen)])
            pos += vLen
            result.append(IpcMetadataEntry(key: key, value: value))
        }
        return result
    }

    private static func decodeUTF8(_ bytes: [UInt8], offset: Int, length: Int, label: String) throws -> String {
        if length == 0 {
            return ""
        }
        guard let str = String(bytes: bytes[offset..<(offset + length)], encoding: .utf8) else {
            throw ModuleRpcError(code: 13, message: "Invalid UTF-8 in \(label)")
        }
        return str
    }

    private static func appendU16BE(_ out: inout [UInt8], _ value: UInt16) {
        out.append(UInt8(truncatingIfNeeded: value >> 8))
        out.append(UInt8(truncatingIfNeeded: value))
    }

    private static func appendU32BE(_ out: inout [UInt8], _ value: UInt32) {
        out.append(UInt8(truncatingIfNeeded: value >> 24))
        out.append(UInt8(truncatingIfNeeded: value >> 16))
        out.append(UInt8(truncatingIfNeeded: value >> 8))
        out.append(UInt8(truncatingIfNeeded: value))
    }

    private static func appendU64BE(_ out: inout [UInt8], _ value: UInt64) {
        out.append(UInt8(truncatingIfNeeded: value >> 56))
        out.append(UInt8(truncatingIfNeeded: value >> 48))
        out.append(UInt8(truncatingIfNeeded: value >> 40))
        out.append(UInt8(truncatingIfNeeded: value >> 32))
        out.append(UInt8(truncatingIfNeeded: value >> 24))
        out.append(UInt8(truncatingIfNeeded: value >> 16))
        out.append(UInt8(truncatingIfNeeded: value >> 8))
        out.append(UInt8(truncatingIfNeeded: value))
    }

    fileprivate static func readU16BE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    fileprivate static func readU32BE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    fileprivate static func readU64BE(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        (UInt64(bytes[offset]) << 56)
            | (UInt64(bytes[offset + 1]) << 48)
            | (UInt64(bytes[offset + 2]) << 40)
            | (UInt64(bytes[offset + 3]) << 32)
            | (UInt64(bytes[offset + 4]) << 24)
            | (UInt64(bytes[offset + 5]) << 16)
            | (UInt64(bytes[offset + 6]) << 8)
            | UInt64(bytes[offset + 7])
    }
}

struct IpcFrame: Sendable {
    let callID: UInt32
    let kind: UInt8
    let payload: [UInt8]
}

struct IpcHelloPayload: Sendable {
    let version: UInt16
    let flags: UInt16
    let metadata: [IpcMetadataEntry]
}

struct IpcHelloAckPayload: Sendable {
    let version: UInt16
    let status: UInt8
    let message: String
    let metadata: [IpcMetadataEntry]
}

struct IpcOpenPayload: Sendable {
    let requestStream: Bool
    let responseStream: Bool
    let hasShape: Bool
    let timeoutMilliseconds: UInt64?
    let path: String
    let metadata: [IpcMetadataEntry]
}

struct IpcTerminalPayload: Sendable {
    let code: UInt8
    let details: Data
    let trailers: [IpcMetadataEntry]
}

struct IpcGoAwayPayload: Sendable {
    let reason: UInt8
    let message: String
}

final class IpcFrameDecoder {
    private var maxPayload: Int
    private var buffer: [UInt8] = []
    private var head: Int = 0

    init(maxPayload: Int) {
        self.maxPayload = IpcWire.clampMaxPayload(maxPayload)
    }

    func updateMaxPayload(_ limit: Int) {
        self.maxPayload = IpcWire.clampMaxPayload(limit)
    }

    func append(_ chunk: UnsafeBufferPointer<UInt8>) {
        guard chunk.count > 0 else { return }
        buffer.append(contentsOf: chunk)
    }

    func nextFrame() throws -> IpcFrame? {
        guard buffer.count - head >= IpcWire.headerLen else {
            compact()
            return nil
        }
        let totalLen = IpcWire.readU32BE(buffer, at: head)
        guard totalLen >= 5 else {
            throw ModuleRpcError(code: 3, message: "Invalid IPC frame length \(totalLen)")
        }
        let payloadLen = UInt64(totalLen - 5)
        guard payloadLen <= UInt64(maxPayload) else {
            throw ModuleRpcError(code: 8, message: "IPC frame payload \(payloadLen) exceeds limit \(maxPayload)")
        }
        let frameLen = IpcWire.headerLen + Int(payloadLen)
        guard buffer.count - head >= frameLen else {
            compact()
            return nil
        }
        let callID = IpcWire.readU32BE(buffer, at: head + 4)
        let kind = buffer[head + 8]
        let pStart = head + IpcWire.headerLen
        let pEnd = pStart + Int(payloadLen)
        let payload = payloadLen == 0 ? [] : Array(buffer[pStart..<pEnd])
        head = pEnd
        compact()
        return IpcFrame(callID: callID, kind: kind, payload: payload)
    }

    func push(_ chunk: UnsafeBufferPointer<UInt8>) throws -> [IpcFrame] {
        guard chunk.count > 0 else { return [] }
        append(chunk)
        var frames: [IpcFrame] = []
        while let frame = try nextFrame() {
            frames.append(frame)
        }
        return frames
    }

    private func compact() {
        if head == buffer.count {
            let keep = buffer.capacity <= 131_072
            buffer.removeAll(keepingCapacity: keep)
            head = 0
        } else if head >= 65_536 && head * 2 >= buffer.count {
            buffer.removeFirst(head)
            head = 0
        }
    }
}
