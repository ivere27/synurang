#ifndef SYNURANG_IPC_HOST_HPP_
#define SYNURANG_IPC_HOST_HPP_

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#elif _WIN32_WINNT < 0x0600
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#endif
#endif

#include "module_host.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <exception>
#include <functional>
#include <future>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <stdexcept>
#include <string>
#include <system_error>
#include <thread>
#include <type_traits>
#include <unordered_map>
#include <utility>
#include <vector>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <cwchar>
#include <random>
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>
#if defined(__linux__)
#include <sys/syscall.h>
#endif
#if defined(__APPLE__)
#include <crt_externs.h>
#else
extern char** environ;
#endif
#endif

namespace synurang {

namespace ipc_detail {

inline constexpr const char* kEnvVarIpc = "SYNURANG_IPC";
inline constexpr std::uint16_t kProtocolVersion = 1;
inline constexpr std::size_t kMaxFramePayload = 16u * 1024u * 1024u;
inline constexpr std::size_t kDefaultMaxFramePayload = kMaxFramePayload;
inline constexpr std::size_t kMinFramePayload = 1024u;
inline constexpr std::size_t kMaxHandshakePayload = 64u * 1024u;
inline constexpr std::size_t kReadChunkSize = 64u * 1024u;
inline constexpr std::size_t kWriteCoalesceLimit = 64u * 1024u;
inline constexpr std::size_t kMaxWriteBatchFrames = 64u;
inline constexpr std::size_t kMaxWriteBatchBytes = 256u * 1024u;
inline constexpr std::size_t kMaxOutboundQueueBytes = 32u * 1024u * 1024u;
inline constexpr auto kMaxDeadlineOffset = std::chrono::hours(24 * 365 * 10);
inline constexpr std::size_t kHeaderLen = 9u;

inline std::string errno_message(int err) {
    return std::system_category().message(err);
}

inline std::uint8_t clamp_error_code(std::int32_t code) noexcept {
    return (code >= 1 && code <= 16) ? static_cast<std::uint8_t>(code) : static_cast<std::uint8_t>(2);
}

inline constexpr std::uint8_t kKindHello = 0x01;
inline constexpr std::uint8_t kKindHelloAck = 0x02;
inline constexpr std::uint8_t kKindOpen = 0x03;
inline constexpr std::uint8_t kKindMessage = 0x04;
inline constexpr std::uint8_t kKindHalfClose = 0x05;
inline constexpr std::uint8_t kKindCancel = 0x06;
inline constexpr std::uint8_t kKindTerminal = 0x07;
inline constexpr std::uint8_t kKindGoAway = 0x08;

inline constexpr std::uint8_t kOpenFlagRequestStream = 1u << 0;
inline constexpr std::uint8_t kOpenFlagResponseStream = 1u << 1;
inline constexpr std::uint8_t kOpenFlagHasShape = 1u << 2;

inline constexpr std::uint8_t kGoAwayDrain = 0;
inline constexpr std::uint8_t kGoAwayForce = 1;

inline constexpr std::uint64_t kNoTimeout = std::numeric_limits<std::uint64_t>::max();

struct Frame {
    std::uint32_t call_id = 0;
    std::uint8_t kind = 0;
    ModuleBytes payload;
};

struct HelloPayload {
    std::uint16_t version = kProtocolVersion;
    std::uint16_t flags = 0;
    IpcMetadata metadata;
};

struct HelloAckPayload {
    std::uint16_t version = kProtocolVersion;
    std::uint8_t status = 0;
    std::string message;
    IpcMetadata metadata;
};

struct OpenPayload {
    bool request_stream = false;
    bool response_stream = false;
    bool has_shape = true;
    bool has_timeout = false;
    std::uint64_t timeout_ms = kNoTimeout;
    std::string path;
    IpcMetadata metadata;
};

struct TerminalPayload {
    std::uint8_t code = 0;
    ModuleBytes details;
    IpcMetadata trailers;
};

struct GoAwayPayload {
    std::uint8_t reason = 0;
    std::string message;
};

inline bool is_valid_utf8(const std::uint8_t* data, std::size_t size) {
    std::size_t i = 0;
    while (i < size) {
        const std::uint8_t b0 = data[i];
        if (b0 <= 0x7Fu) {
            ++i;
        } else if ((b0 & 0xE0u) == 0xC0u) {
            if (b0 < 0xC2u || i + 1 >= size) return false;
            const std::uint8_t b1 = data[i + 1];
            if ((b1 & 0xC0u) != 0x80u) return false;
            i += 2;
        } else if ((b0 & 0xF0u) == 0xE0u) {
            if (i + 2 >= size) return false;
            const std::uint8_t b1 = data[i + 1];
            const std::uint8_t b2 = data[i + 2];
            if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u) return false;
            if (b0 == 0xE0u && b1 < 0xA0u) return false; // overlong
            if (b0 == 0xEDu && b1 >= 0xA0u) return false; // UTF-16 surrogate
            i += 3;
        } else if ((b0 & 0xF8u) == 0xF0u) {
            if (b0 > 0xF4u || i + 3 >= size) return false;
            const std::uint8_t b1 = data[i + 1];
            const std::uint8_t b2 = data[i + 2];
            const std::uint8_t b3 = data[i + 3];
            if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u || (b3 & 0xC0u) != 0x80u) return false;
            if (b0 == 0xF0u && b1 < 0x90u) return false; // overlong
            if (b0 == 0xF4u && b1 >= 0x90u) return false; // > U+10FFFF
            i += 4;
        } else {
            return false;
        }
    }
    return true;
}

inline void append_u16_be(ModuleBytes& dst, std::uint16_t v) {
    dst.push_back(static_cast<std::uint8_t>((v >> 8) & 0xFFu));
    dst.push_back(static_cast<std::uint8_t>(v & 0xFFu));
}

inline void append_u32_be(ModuleBytes& dst, std::uint32_t v) {
    dst.push_back(static_cast<std::uint8_t>((v >> 24) & 0xFFu));
    dst.push_back(static_cast<std::uint8_t>((v >> 16) & 0xFFu));
    dst.push_back(static_cast<std::uint8_t>((v >> 8) & 0xFFu));
    dst.push_back(static_cast<std::uint8_t>(v & 0xFFu));
}

inline void append_u64_be(ModuleBytes& dst, std::uint64_t v) {
    for (int shift = 56; shift >= 0; shift -= 8) {
        dst.push_back(static_cast<std::uint8_t>((v >> shift) & 0xFFu));
    }
}

inline std::uint16_t read_u16_be(const std::uint8_t* p) {
    return static_cast<std::uint16_t>((static_cast<std::uint16_t>(p[0]) << 8) | p[1]);
}

inline std::uint32_t read_u32_be(const std::uint8_t* p) {
    return (static_cast<std::uint32_t>(p[0]) << 24) |
           (static_cast<std::uint32_t>(p[1]) << 16) |
           (static_cast<std::uint32_t>(p[2]) << 8) |
           static_cast<std::uint32_t>(p[3]);
}

inline std::uint64_t read_u64_be(const std::uint8_t* p) {
    std::uint64_t v = 0;
    for (int i = 0; i < 8; ++i) {
        v = (v << 8) | static_cast<std::uint64_t>(p[i]);
    }
    return v;
}

inline void append_varint(ModuleBytes& dst, std::uint64_t v) {
    while (v >= 0x80u) {
        dst.push_back(static_cast<std::uint8_t>((v & 0x7Fu) | 0x80u));
        v >>= 7;
    }
    dst.push_back(static_cast<std::uint8_t>(v));
}

inline bool read_varint(const std::uint8_t* data, std::size_t size, std::size_t& pos, std::uint64_t& out) {
    out = 0;
    for (unsigned shift = 0; shift < 64 && pos < size; shift += 7) {
        const std::uint8_t b = data[pos++];
        if (shift == 63 && b > 1u) return false;
        out |= static_cast<std::uint64_t>(b & 0x7Fu) << shift;
        if ((b & 0x80u) == 0u) return true;
    }
    return false;
}

inline ModuleBytes encode_core_error(std::int32_t grpc_code, const std::string& message, std::int32_t app_code = 0) {
    ModuleBytes out;
    if (app_code != 0) {
        out.push_back(0x08u);
        append_varint(out, static_cast<std::uint64_t>(static_cast<std::int64_t>(app_code)));
    }
    if (!message.empty()) {
        out.push_back(0x12u);
        append_varint(out, static_cast<std::uint64_t>(message.size()));
        out.insert(out.end(), message.begin(), message.end());
    }
    if (grpc_code != 0) {
        out.push_back(0x18u);
        append_varint(out, static_cast<std::uint64_t>(static_cast<std::int64_t>(grpc_code)));
    }
    return out;
}

struct DecodedCoreError {
    std::int32_t app_code = 0;
    std::string message;
    std::int32_t grpc_code = 0;
};

inline DecodedCoreError parse_core_error(const ModuleBytes& details) {
    DecodedCoreError out;
    std::size_t pos = 0;
    while (pos < details.size()) {
        std::uint64_t tag = 0;
        if (!read_varint(details.data(), details.size(), pos, tag) || tag == 0) break;
        const std::uint64_t field = tag >> 3;
        const std::uint64_t wire = tag & 0x07u;
        if (wire == 0) {
            std::uint64_t v = 0;
            if (!read_varint(details.data(), details.size(), pos, v)) break;
            if (field == 1) out.app_code = static_cast<std::int32_t>(v);
            else if (field == 3) out.grpc_code = static_cast<std::int32_t>(v);
        } else if (wire == 2) {
            std::uint64_t len = 0;
            if (!read_varint(details.data(), details.size(), pos, len) || len > details.size() - pos) break;
            if (field == 2 && is_valid_utf8(details.data() + pos, static_cast<std::size_t>(len))) {
                out.message.assign(reinterpret_cast<const char*>(details.data() + pos), static_cast<std::size_t>(len));
            }
            pos += static_cast<std::size_t>(len);
        } else if (wire == 1 && details.size() - pos >= 8) {
            pos += 8;
        } else if (wire == 5 && details.size() - pos >= 4) {
            pos += 4;
        } else {
            break;
        }
    }
    return out;
}

inline ModuleError decode_core_error(std::int32_t code, ModuleBytes details) {
    const auto parsed = parse_core_error(details);
    std::string msg = parsed.message;
    if (msg.empty()) {
        if (code == 1) msg = "Call cancelled";
        else if (code == 4) msg = "Deadline exceeded";
        else msg = "RPC failed (" + std::to_string(code) + ")";
    }
    return ModuleError(code, msg, std::move(details));
}

inline void append_metadata(ModuleBytes& dst, const IpcMetadata& md) {
    if (md.empty()) return;
    if (md.size() > std::numeric_limits<std::uint16_t>::max()) {
        throw ModuleError(3, "metadata entry count exceeds u16");
    }
    append_u16_be(dst, static_cast<std::uint16_t>(md.size()));
    for (const auto& entry : md) {
        if (entry.first.size() > std::numeric_limits<std::uint16_t>::max()) {
            throw ModuleError(3, "metadata key exceeds u16");
        }
        if (entry.second.size() > std::numeric_limits<std::uint32_t>::max()) {
            throw ModuleError(3, "metadata value exceeds u32");
        }
        append_u16_be(dst, static_cast<std::uint16_t>(entry.first.size()));
        dst.insert(dst.end(), entry.first.begin(), entry.first.end());
        append_u32_be(dst, static_cast<std::uint32_t>(entry.second.size()));
        dst.insert(dst.end(), entry.second.begin(), entry.second.end());
    }
}

inline IpcMetadata decode_metadata(const ModuleBytes& buf, std::size_t& pos) {
    IpcMetadata out;
    if (pos == buf.size()) return out;
    if (buf.size() - pos < 2) throw ModuleError(13, "truncated metadata count");
    const std::size_t count = read_u16_be(buf.data() + pos);
    pos += 2;
    out.reserve(std::min<std::size_t>(count, 64));
    for (std::size_t i = 0; i < count; ++i) {
        if (buf.size() - pos < 2) throw ModuleError(13, "truncated metadata key length");
        const std::size_t klen = read_u16_be(buf.data() + pos);
        pos += 2;
        if (buf.size() - pos < 4 || klen > buf.size() - pos - 4) throw ModuleError(13, "truncated metadata entry");
        if (!is_valid_utf8(buf.data() + pos, klen)) throw ModuleError(13, "invalid UTF-8 in metadata key");
        std::string key(reinterpret_cast<const char*>(buf.data() + pos), klen);
        pos += klen;
        const std::size_t vlen = read_u32_be(buf.data() + pos);
        pos += 4;
        if (buf.size() - pos < vlen) throw ModuleError(13, "truncated metadata value");
        ModuleBytes val(buf.begin() + static_cast<std::ptrdiff_t>(pos),
                        buf.begin() + static_cast<std::ptrdiff_t>(pos + vlen));
        pos += vlen;
        out.emplace_back(std::move(key), std::move(val));
    }
    return out;
}

inline Frame encode_hello(std::uint16_t flags, const IpcMetadata& md) {
    ModuleBytes buf{'S', 'I', 'P', 'C'};
    append_u16_be(buf, kProtocolVersion);
    append_u16_be(buf, flags);
    append_metadata(buf, md);
    return {0u, kKindHello, std::move(buf)};
}

inline HelloPayload decode_hello(const ModuleBytes& buf) {
    if (buf.size() < 8) throw ModuleError(13, "truncated HELLO frame");
    if (buf[0] != 'S' || buf[1] != 'I' || buf[2] != 'P' || buf[3] != 'C') {
        throw ModuleError(13, "invalid SIPC magic");
    }
    HelloPayload out;
    out.version = read_u16_be(buf.data() + 4);
    out.flags = read_u16_be(buf.data() + 6);
    std::size_t pos = 8;
    out.metadata = decode_metadata(buf, pos);
    return out;
}

inline Frame encode_hello_ack(std::uint8_t status, const std::string& message, const IpcMetadata& md) {
    if (message.size() > std::numeric_limits<std::uint16_t>::max()) {
        throw ModuleError(3, "HELLO_ACK message exceeds u16");
    }
    ModuleBytes buf;
    append_u16_be(buf, kProtocolVersion);
    buf.push_back(status);
    append_u16_be(buf, static_cast<std::uint16_t>(message.size()));
    buf.insert(buf.end(), message.begin(), message.end());
    append_metadata(buf, md);
    return {0u, kKindHelloAck, std::move(buf)};
}

inline HelloAckPayload decode_hello_ack(const ModuleBytes& buf) {
    if (buf.size() < 5) throw ModuleError(13, "truncated HELLO_ACK frame");
    HelloAckPayload out;
    out.version = read_u16_be(buf.data());
    out.status = buf[2];
    const std::size_t mlen = read_u16_be(buf.data() + 3);
    if (mlen > buf.size() - 5) throw ModuleError(13, "truncated HELLO_ACK message");
    if (!is_valid_utf8(buf.data() + 5, mlen)) throw ModuleError(13, "invalid UTF-8 in HELLO_ACK message");
    out.message.assign(reinterpret_cast<const char*>(buf.data() + 5), mlen);
    std::size_t pos = 5 + mlen;
    out.metadata = decode_metadata(buf, pos);
    return out;
}

inline Frame encode_open(std::uint32_t call_id, const OpenPayload& p) {
    if (p.path.size() > std::numeric_limits<std::uint16_t>::max()) {
        throw ModuleError(3, "method path exceeds u16");
    }
    std::uint8_t flags = 0;
    if (p.request_stream) flags |= kOpenFlagRequestStream;
    if (p.response_stream) flags |= kOpenFlagResponseStream;
    if (p.has_shape) flags |= kOpenFlagHasShape;
    ModuleBytes buf;
    buf.push_back(flags);
    append_u64_be(buf, p.has_timeout ? p.timeout_ms : kNoTimeout);
    append_u16_be(buf, static_cast<std::uint16_t>(p.path.size()));
    buf.insert(buf.end(), p.path.begin(), p.path.end());
    append_metadata(buf, p.metadata);
    return {call_id, kKindOpen, std::move(buf)};
}

inline OpenPayload decode_open(const ModuleBytes& buf) {
    if (buf.size() < 11) throw ModuleError(13, "truncated OPEN frame");
    const std::uint8_t flags = buf[0];
    const std::uint64_t timeout_raw = read_u64_be(buf.data() + 1);
    const std::size_t plen = read_u16_be(buf.data() + 9);
    if (plen > buf.size() - 11) throw ModuleError(13, "truncated OPEN path");
    if (!is_valid_utf8(buf.data() + 11, plen)) throw ModuleError(13, "invalid UTF-8 in OPEN path");
    OpenPayload out;
    out.request_stream = (flags & kOpenFlagRequestStream) != 0;
    out.response_stream = (flags & kOpenFlagResponseStream) != 0;
    out.has_shape = (flags & kOpenFlagHasShape) != 0;
    out.has_timeout = timeout_raw != kNoTimeout;
    out.timeout_ms = timeout_raw;
    out.path.assign(reinterpret_cast<const char*>(buf.data() + 11), plen);
    std::size_t pos = 11 + plen;
    out.metadata = decode_metadata(buf, pos);
    return out;
}

inline Frame encode_cancel(std::uint32_t call_id, std::int32_t code) {
    if (code < 1 || code > 16) code = 1;
    return {call_id, kKindCancel, ModuleBytes{static_cast<std::uint8_t>(code)}};
}

inline std::int32_t decode_cancel(const ModuleBytes& buf) {
    if (!buf.empty() && buf[0] >= 1 && buf[0] <= 16) return static_cast<std::int32_t>(buf[0]);
    return 1;
}

inline Frame encode_terminal(std::uint32_t call_id, std::uint8_t code,
                             const ModuleBytes& details, const IpcMetadata& trailers) {
    if (details.size() > std::numeric_limits<std::uint32_t>::max()) {
        throw ModuleError(13, "terminal details exceed u32");
    }
    ModuleBytes buf;
    buf.push_back(code);
    append_u32_be(buf, static_cast<std::uint32_t>(details.size()));
    buf.insert(buf.end(), details.begin(), details.end());
    append_metadata(buf, trailers);
    return {call_id, kKindTerminal, std::move(buf)};
}

inline TerminalPayload decode_terminal(const ModuleBytes& buf) {
    if (buf.size() < 5) throw ModuleError(13, "truncated TERMINAL frame");
    TerminalPayload out;
    out.code = buf[0];
    const std::size_t dlen = read_u32_be(buf.data() + 1);
    if (dlen > buf.size() - 5) throw ModuleError(13, "truncated TERMINAL details");
    out.details.assign(buf.begin() + 5, buf.begin() + static_cast<std::ptrdiff_t>(5 + dlen));
    std::size_t pos = 5 + dlen;
    out.trailers = decode_metadata(buf, pos);
    return out;
}

inline Frame encode_go_away(std::uint8_t reason, const std::string& message) {
    if (message.size() > std::numeric_limits<std::uint16_t>::max()) {
        throw ModuleError(3, "GOAWAY message exceeds u16");
    }
    ModuleBytes buf;
    buf.push_back(reason);
    append_u16_be(buf, static_cast<std::uint16_t>(message.size()));
    buf.insert(buf.end(), message.begin(), message.end());
    return {0u, kKindGoAway, std::move(buf)};
}

inline GoAwayPayload decode_go_away(const ModuleBytes& buf) {
    if (buf.size() < 3) throw ModuleError(13, "truncated GOAWAY frame");
    GoAwayPayload out;
    out.reason = buf[0];
    const std::size_t mlen = read_u16_be(buf.data() + 1);
    if (mlen > buf.size() - 3) throw ModuleError(13, "truncated GOAWAY message");
    if (!is_valid_utf8(buf.data() + 3, mlen)) throw ModuleError(13, "invalid UTF-8 in GOAWAY message");
    out.message.assign(reinterpret_cast<const char*>(buf.data() + 3), mlen);
    return out;
}

inline void append_frame_parts(ModuleBytes& dst, std::uint32_t call_id, std::uint8_t kind,
                               const std::uint8_t* payload, std::size_t payload_len,
                               std::size_t max_payload) {
    if (payload_len > max_payload) {
        throw ModuleError(8, "IPC frame size " + std::to_string(payload_len) +
                                 " exceeds limit " + std::to_string(max_payload));
    }
    if (payload_len > std::numeric_limits<std::uint32_t>::max() - 5u) {
        throw ModuleError(8, "IPC frame size exceeds u32");
    }
    append_u32_be(dst, static_cast<std::uint32_t>(5u + payload_len));
    append_u32_be(dst, call_id);
    dst.push_back(kind);
    if (payload_len > 0) {
        dst.insert(dst.end(), payload, payload + payload_len);
    }
}

inline ModuleBytes serialize_frame_parts(std::uint32_t call_id, std::uint8_t kind,
                                         const std::uint8_t* payload, std::size_t payload_len,
                                         std::size_t max_payload) {
    if (payload_len > max_payload) {
        throw ModuleError(8, "IPC frame size " + std::to_string(payload_len) +
                                 " exceeds limit " + std::to_string(max_payload));
    }
    ModuleBytes out;
    out.reserve(kHeaderLen + payload_len);
    append_frame_parts(out, call_id, kind, payload, payload_len, max_payload);
    return out;
}

inline ModuleBytes serialize_frame(const Frame& frame, std::size_t max_payload) {
    return serialize_frame_parts(frame.call_id, frame.kind, frame.payload.data(), frame.payload.size(), max_payload);
}

inline void patch_frame_call_id(ModuleBytes& buf, std::size_t frame_offset, std::uint32_t call_id) noexcept {
    buf[frame_offset + 4] = static_cast<std::uint8_t>((call_id >> 24) & 0xFFu);
    buf[frame_offset + 5] = static_cast<std::uint8_t>((call_id >> 16) & 0xFFu);
    buf[frame_offset + 6] = static_cast<std::uint8_t>((call_id >> 8) & 0xFFu);
    buf[frame_offset + 7] = static_cast<std::uint8_t>(call_id & 0xFFu);
}

inline std::size_t normalize_max_payload(std::size_t n) {
    if (n < kMinFramePayload) return kMinFramePayload;
    if (n > kMaxFramePayload) return kMaxFramePayload;
    return n;
}

inline std::optional<std::chrono::steady_clock::time_point> make_deadline(std::chrono::milliseconds timeout) {
    if (timeout.count() <= 0) return std::nullopt;
    const auto now = std::chrono::steady_clock::now();
    const auto cap = std::chrono::duration_cast<std::chrono::milliseconds>(kMaxDeadlineOffset);
    const auto max_room = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::time_point::max() - now);
    const auto limit = std::min(cap, max_room);
    return timeout >= limit ? now + limit : now + timeout;
}

inline bool starts_with(const std::string& s, const char* prefix) {
    const std::size_t len = std::strlen(prefix);
    return s.size() >= len && s.compare(0, len, prefix) == 0;
}

enum class EndpointKind { unix_socket, tcp, named_pipe };

struct ParsedEndpoint {
    EndpointKind kind = EndpointKind::tcp;
    std::string path_or_host;
    std::string port;
    std::string canonical;
};

inline std::string normalize_pipe_name(const std::string& raw) {
    std::string name = raw;
    if (starts_with(name, "pipe://")) name = name.substr(7);
    else if (starts_with(name, "pipe:")) name = name.substr(5);
    std::string short_name = name;
    if (starts_with(short_name, "\\\\.\\pipe\\")) {
        short_name = short_name.substr(9);
    } else if (starts_with(short_name, "\\\\")) {
        throw ModuleError(3, "Remote or invalid named pipe endpoint");
    }
    if (short_name.empty() || short_name.find('\\') != std::string::npos ||
        short_name.find('/') != std::string::npos || short_name.find("..") != std::string::npos ||
        short_name.find('\0') != std::string::npos) {
        throw ModuleError(3, "Invalid named pipe endpoint");
    }
    return "\\\\.\\pipe\\" + short_name;
}

inline ParsedEndpoint parse_endpoint(const std::string& endpoint) {
    if (endpoint.empty()) throw ModuleError(3, "Empty IPC endpoint");
    if (endpoint.find('\0') != std::string::npos) {
        throw ModuleError(3, "IPC endpoint must not contain NUL bytes");
    }
    if (starts_with(endpoint, "pipe://")) {
#ifdef _WIN32
        const std::string pipe_name = normalize_pipe_name(endpoint);
        return {EndpointKind::named_pipe, pipe_name, "", "pipe://" + pipe_name};
#else
        throw ModuleError(12, "Windows named pipes are not supported on this platform");
#endif
    }
    if (starts_with(endpoint, "unix://")) {
        const std::string path = endpoint.substr(7);
        if (path.empty()) throw ModuleError(3, "Empty Unix socket path");
        return {EndpointKind::unix_socket, path, "", "unix://" + path};
    }
    if (starts_with(endpoint, "tcp://")) {
        const std::string addr = endpoint.substr(6);
        std::string host;
        std::string port;
        if (!addr.empty() && addr.front() == '[') {
            const auto close = addr.find(']');
            if (close == std::string::npos || close + 2 > addr.size() || addr[close + 1] != ':') {
                throw ModuleError(3, "Invalid IPv6 TCP endpoint: " + endpoint);
            }
            host = addr.substr(1, close - 1);
            port = addr.substr(close + 2);
        } else {
            const auto colon = addr.rfind(':');
            if (colon == std::string::npos || colon == 0 || colon + 1 >= addr.size()) {
                throw ModuleError(3, "Invalid TCP endpoint: " + endpoint);
            }
            host = addr.substr(0, colon);
            port = addr.substr(colon + 1);
        }
        return {EndpointKind::tcp, host, port, "tcp://" + addr};
    }
    if (endpoint.find("://") != std::string::npos) {
        throw ModuleError(3, "Unsupported IPC endpoint scheme: " + endpoint);
    }
    if (starts_with(endpoint, "pipe:") || starts_with(endpoint, "\\\\.\\pipe\\")) {
#ifdef _WIN32
        const std::string pipe_name = normalize_pipe_name(endpoint);
        return {EndpointKind::named_pipe, pipe_name, "", "pipe://" + pipe_name};
#else
        throw ModuleError(12, "Windows named pipes are not supported on this platform");
#endif
    }
    if (endpoint.front() == '/') {
        return {EndpointKind::unix_socket, endpoint, "", "unix://" + endpoint};
    }
    throw ModuleError(3, "Unsupported IPC endpoint: " + endpoint);
}

enum class IoStatus { ok, eof, timeout, closed, error };

#ifdef _WIN32

struct WsaInit {
    WsaInit() {
        WSADATA data{};
        if (WSAStartup(MAKEWORD(2, 2), &data) != 0) {
            throw ModuleError(14, "WSAStartup failed");
        }
    }
};

inline void ensure_wsa() {
    static WsaInit init;
    (void)init;
}

inline std::wstring utf8_to_wide(const std::string& s) {
    if (s.empty()) return {};
    const int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (n <= 0) throw ModuleError(3, "Invalid UTF-8 string");
    std::wstring out(static_cast<std::size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s.data(), static_cast<int>(s.size()), out.data(), n);
    return out;
}

inline std::string wide_to_utf8(const std::wstring& w) {
    if (w.empty()) return {};
    const int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w.data(), static_cast<int>(w.size()),
                                      nullptr, 0, nullptr, nullptr);
    if (n <= 0) throw ModuleError(3, "Invalid UTF-16 string");
    std::string out(static_cast<std::size_t>(n), '\0');
    WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w.data(), static_cast<int>(w.size()),
                        out.data(), n, nullptr, nullptr);
    return out;
}

struct Advapi32Fns {
    using ConvertStringSdFn = BOOL (WINAPI*)(LPCWSTR, DWORD, PSECURITY_DESCRIPTOR*, PULONG);
    using ConvertSidToStringSidFn = BOOL (WINAPI*)(PSID, LPWSTR*);
    using OpenProcessTokenFn = BOOL (WINAPI*)(HANDLE, DWORD, PHANDLE);
    using GetTokenInfoFn = BOOL (WINAPI*)(HANDLE, TOKEN_INFORMATION_CLASS, LPVOID, DWORD, PDWORD);
    using RtlGenRandomFn = BOOLEAN (APIENTRY*)(PVOID, ULONG);

    ConvertStringSdFn convert_sd = nullptr;
    ConvertSidToStringSidFn convert_sid_to_str = nullptr;
    OpenProcessTokenFn open_process_token = nullptr;
    GetTokenInfoFn get_token_info = nullptr;
    RtlGenRandomFn rtl_gen_random = nullptr;

    Advapi32Fns() {
        HMODULE mod = GetModuleHandleW(L"advapi32.dll");
        if (mod == nullptr) {
            mod = LoadLibraryW(L"advapi32.dll");
        }
        if (mod != nullptr) {
            FARPROC p_sd = GetProcAddress(mod, "ConvertStringSecurityDescriptorToSecurityDescriptorW");
            if (p_sd != nullptr) std::memcpy(&convert_sd, &p_sd, sizeof(convert_sd));
            FARPROC p_sid = GetProcAddress(mod, "ConvertSidToStringSidW");
            if (p_sid != nullptr) std::memcpy(&convert_sid_to_str, &p_sid, sizeof(convert_sid_to_str));
            FARPROC p_opt = GetProcAddress(mod, "OpenProcessToken");
            if (p_opt != nullptr) std::memcpy(&open_process_token, &p_opt, sizeof(open_process_token));
            FARPROC p_gti = GetProcAddress(mod, "GetTokenInformation");
            if (p_gti != nullptr) std::memcpy(&get_token_info, &p_gti, sizeof(get_token_info));
            FARPROC p_rng = GetProcAddress(mod, "SystemFunction036");
            if (p_rng != nullptr) std::memcpy(&rtl_gen_random, &p_rng, sizeof(rtl_gen_random));
        }
    }
};

inline const Advapi32Fns& advapi32_fns() {
    static Advapi32Fns fns;
    return fns;
}

inline std::wstring current_process_owner_sddl() {
    static std::mutex sddl_mu;
    static std::wstring cached;
    {
        std::lock_guard<std::mutex> lock(sddl_mu);
        if (!cached.empty()) return cached;
    }

    const auto& fns = advapi32_fns();
    if (fns.open_process_token == nullptr || fns.get_token_info == nullptr ||
        fns.convert_sid_to_str == nullptr) {
        throw ModuleError(14, "Required Advapi32 token/SID functions unavailable");
    }

    HANDLE token = nullptr;
    if (!fns.open_process_token(GetCurrentProcess(), TOKEN_QUERY, &token) || token == nullptr) {
        throw ModuleError(14, "OpenProcessToken failed: " + std::to_string(GetLastError()));
    }
    struct TokenGuard {
        HANDLE h;
        ~TokenGuard() {
            if (h != nullptr && h != INVALID_HANDLE_VALUE) CloseHandle(h);
        }
    } token_guard{token};

    DWORD needed = 0;
    (void)fns.get_token_info(token, TokenUser, nullptr, 0, &needed);
    if (needed < sizeof(TOKEN_USER)) {
        throw ModuleError(14, "GetTokenInformation(TokenUser) size query failed: " +
                                  std::to_string(GetLastError()));
    }
    std::vector<std::uint64_t> buf((needed + sizeof(std::uint64_t) - 1) / sizeof(std::uint64_t));
    if (!fns.get_token_info(token, TokenUser, buf.data(),
                            static_cast<DWORD>(buf.size() * sizeof(std::uint64_t)), &needed)) {
        throw ModuleError(14, "GetTokenInformation(TokenUser) failed: " +
                                  std::to_string(GetLastError()));
    }
    const auto* tu = reinterpret_cast<const TOKEN_USER*>(buf.data());
    LPWSTR sid_wstr = nullptr;
    struct SidStrGuard {
        LPWSTR* ptr;
        ~SidStrGuard() {
            if (*ptr != nullptr) LocalFree(*ptr);
        }
    } sid_guard{&sid_wstr};
    if (!fns.convert_sid_to_str(tu->User.Sid, &sid_wstr) || sid_wstr == nullptr) {
        throw ModuleError(14, "ConvertSidToStringSidW failed: " + std::to_string(GetLastError()));
    }
    std::wstring user_sid(sid_wstr);
    if (user_sid.size() < 2 || user_sid[0] != L'S' || user_sid[1] != L'-') {
        throw ModuleError(14, "Unexpected user SID string format");
    }

    // Explicit owner + protected DACL: deny Network (NU), allow current token user SID & SYSTEM.
    // Avoids SDDL `OW` (OWNER RIGHTS) which maps to BUILTIN\Administrators under UAC elevation.
    std::wstring sddl = L"O:" + user_sid + L"D:P(D;;GA;;;NU)(A;;GA;;;" + user_sid + L")(A;;GA;;;SY)";
    std::lock_guard<std::mutex> lock(sddl_mu);
    if (cached.empty()) cached = std::move(sddl);
    return cached;
}

inline std::string random_pipe_hex() {
    std::array<std::uint8_t, 16> bytes{};
    const auto& fns = advapi32_fns();
    bool ok = false;
    if (fns.rtl_gen_random != nullptr) {
        ok = (fns.rtl_gen_random(bytes.data(), static_cast<ULONG>(bytes.size())) != 0);
    }
    if (!ok) {
        static std::atomic<std::uint64_t> counter{0};
        auto splitmix64 = [](std::uint64_t& x) {
            x += 0x9E3779B97F4A7C15ULL;
            std::uint64_t z = x;
            z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
            z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
            return z ^ (z >> 31);
        };
        std::uint64_t seed = static_cast<std::uint64_t>(GetCurrentProcessId()) ^
                             (static_cast<std::uint64_t>(GetCurrentThreadId()) << 32) ^
                             static_cast<std::uint64_t>(GetTickCount64()) ^
                             static_cast<std::uint64_t>(std::chrono::steady_clock::now().time_since_epoch().count()) ^
                             (++counter * 0x9E3779B97F4A7C15ULL);
        try {
            std::random_device rd;
            seed ^= (static_cast<std::uint64_t>(rd()) << 32) | static_cast<std::uint64_t>(rd());
        } catch (...) {}
        const std::uint64_t a = splitmix64(seed);
        const std::uint64_t b = splitmix64(seed);
        std::memcpy(bytes.data(), &a, 8);
        std::memcpy(bytes.data() + 8, &b, 8);
    }
    static constexpr char kHex[] = "0123456789abcdef";
    std::string out;
    out.reserve(32);
    for (std::uint8_t byte : bytes) {
        out.push_back(kHex[(byte >> 4) & 0x0Fu]);
        out.push_back(kHex[byte & 0x0Fu]);
    }
    return out;
}

inline bool iequals_ascii_prefix(const std::wstring& s, const wchar_t* prefix, std::size_t n) {
    if (s.size() < n) return false;
    for (std::size_t i = 0; i < n; ++i) {
        wchar_t a = s[i];
        wchar_t b = prefix[i];
        if (a >= L'A' && a <= L'Z') a = static_cast<wchar_t>(a - L'A' + L'a');
        if (b >= L'A' && b <= L'Z') b = static_cast<wchar_t>(b - L'A' + L'a');
        if (a != b) return false;
    }
    return true;
}

struct WinHandleGuard {
    HANDLE h = INVALID_HANDLE_VALUE;
    explicit WinHandleGuard(HANDLE handle = INVALID_HANDLE_VALUE) : h(handle) {}
    ~WinHandleGuard() { reset(); }
    WinHandleGuard(const WinHandleGuard&) = delete;
    WinHandleGuard& operator=(const WinHandleGuard&) = delete;
    void reset(HANDLE next = INVALID_HANDLE_VALUE) {
        if (h != nullptr && h != INVALID_HANDLE_VALUE) {
            CloseHandle(h);
        }
        h = next;
    }
    HANDLE release() {
        HANDLE out = h;
        h = INVALID_HANDLE_VALUE;
        return out;
    }
};

inline std::string format_tcp_canonical(const sockaddr_storage& ss, socklen_t len) {
    char host[NI_MAXHOST] = {};
    char port[NI_MAXSERV] = {};
    if (getnameinfo(reinterpret_cast<const sockaddr*>(&ss), len, host, sizeof(host), port, sizeof(port),
                    NI_NUMERICHOST | NI_NUMERICSERV) != 0) {
        return "tcp://0.0.0.0:0";
    }
    if (ss.ss_family == AF_INET6) {
        return std::string("tcp://[") + host + "]:" + port;
    }
    return std::string("tcp://") + host + ":" + port;
}

inline void set_tcp_nodelay(SOCKET s) {
    int one = 1;
    (void)setsockopt(s, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&one), sizeof(one));
}

inline void set_socket_nonblocking(SOCKET s) {
    u_long mode = 1;
    (void)ioctlsocket(s, FIONBIO, &mode);
}

inline HANDLE create_manual_event() {
    HANDLE ev = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (ev == nullptr) throw ModuleError(14, "CreateEventW failed");
    return ev;
}

class IpcStream : public std::enable_shared_from_this<IpcStream> {
public:
    static std::shared_ptr<IpcStream> from_socket(SOCKET s) {
        (void)WSAEventSelect(s, nullptr, 0);
        u_long mode = 0;
        (void)ioctlsocket(s, FIONBIO, &mode);
        return std::shared_ptr<IpcStream>(new IpcStream(s, INVALID_HANDLE_VALUE));
    }

    static std::shared_ptr<IpcStream> from_pipe(HANDLE h) {
        return std::shared_ptr<IpcStream>(new IpcStream(INVALID_SOCKET, h));
    }

    ~IpcStream() {
        close();
        if (sock_ != INVALID_SOCKET) {
            closesocket(sock_);
            sock_ = INVALID_SOCKET;
        }
        if (pipe_ != INVALID_HANDLE_VALUE) {
            CloseHandle(pipe_);
            pipe_ = INVALID_HANDLE_VALUE;
        }
        if (read_event_ != nullptr) CloseHandle(read_event_);
        if (write_event_ != nullptr) CloseHandle(write_event_);
        if (close_event_ != nullptr) CloseHandle(close_event_);
    }

    void close() {
        if (closed_.exchange(true)) return;
        if (close_event_ != nullptr) SetEvent(close_event_);
        if (sock_ != INVALID_SOCKET) {
            (void)shutdown(sock_, SD_BOTH);
            (void)CancelIoEx(reinterpret_cast<HANDLE>(sock_), nullptr);
        }
        if (pipe_ != INVALID_HANDLE_VALUE) {
            (void)CancelIoEx(pipe_, nullptr);
        }
    }

    IoStatus read_some(std::uint8_t* dst, std::size_t cap, std::size_t& out_read,
                       std::optional<std::chrono::steady_clock::time_point> deadline,
                       std::string* err_out = nullptr) {
        out_read = 0;
        if (cap == 0) return IoStatus::ok;
        if (closed_.load()) return IoStatus::closed;
        if (deadline && std::chrono::steady_clock::now() >= *deadline) return IoStatus::timeout;
        const DWORD chunk = static_cast<DWORD>(std::min<std::size_t>(cap, 1u << 20));
        if (sock_ != INVALID_SOCKET) {
            ResetEvent(read_event_);
            WSAOVERLAPPED ov{};
            ov.hEvent = read_event_;
            WSABUF wbuf{};
            wbuf.buf = reinterpret_cast<CHAR*>(dst);
            wbuf.len = chunk;
            DWORD flags = 0;
            DWORD got = 0;
            const int rc = WSARecv(sock_, &wbuf, 1, nullptr, &flags, &ov, nullptr);
            if (rc == SOCKET_ERROR) {
                const int err = WSAGetLastError();
                if (err == WSA_IO_PENDING) {
                    const auto status = wait_overlapped_sock(sock_, &ov, got, deadline, err_out);
                    if (status != IoStatus::ok) return status;
                } else if (closed_.load() || err == WSA_OPERATION_ABORTED || err == WSAEINTR) {
                    return IoStatus::closed;
                } else {
                    if (err_out) *err_out = "WSARecv failed: " + std::to_string(err);
                    return IoStatus::error;
                }
            } else {
                DWORD out_flags = 0;
                if (!WSAGetOverlappedResult(sock_, &ov, &got, FALSE, &out_flags)) {
                    const int err = WSAGetLastError();
                    if (closed_.load() || err == WSA_OPERATION_ABORTED || err == WSAEINTR) {
                        return IoStatus::closed;
                    }
                    if (err_out) *err_out = "WSAGetOverlappedResult(read) failed: " + std::to_string(err);
                    return IoStatus::error;
                }
            }
            if (got == 0) return closed_.load() ? IoStatus::closed : IoStatus::eof;
            out_read = static_cast<std::size_t>(got);
            return IoStatus::ok;
        }
        ResetEvent(read_event_);
        OVERLAPPED ov{};
        ov.hEvent = read_event_;
        DWORD got = 0;
        const BOOL ok = ReadFile(pipe_, dst, chunk, nullptr, &ov);
        if (!ok) {
            const DWORD err = GetLastError();
            if (err == ERROR_IO_PENDING) {
                const auto status = wait_overlapped_pipe(pipe_, &ov, got, deadline, err_out);
                if (status != IoStatus::ok) return status;
            } else if (err == ERROR_BROKEN_PIPE || err == ERROR_NO_DATA) {
                return IoStatus::eof;
            } else if (closed_.load() || err == ERROR_OPERATION_ABORTED) {
                return IoStatus::closed;
            } else {
                if (err_out) *err_out = "ReadFile failed: " + std::to_string(err);
                return IoStatus::error;
            }
        } else if (!GetOverlappedResult(pipe_, &ov, &got, FALSE)) {
            const DWORD err = GetLastError();
            if (err == ERROR_BROKEN_PIPE || err == ERROR_NO_DATA) {
                return IoStatus::eof;
            }
            if (closed_.load() || err == ERROR_OPERATION_ABORTED) {
                return IoStatus::closed;
            }
            if (err_out) *err_out = "GetOverlappedResult(read) failed: " + std::to_string(err);
            return IoStatus::error;
        }
        if (got == 0) return closed_.load() ? IoStatus::closed : IoStatus::eof;
        out_read = static_cast<std::size_t>(got);
        return IoStatus::ok;
    }

    IoStatus read_exact(std::uint8_t* dst, std::size_t n,
                        std::optional<std::chrono::steady_clock::time_point> deadline,
                        std::string* err_out = nullptr) {
        std::size_t done = 0;
        while (done < n) {
            std::size_t got = 0;
            const auto st = read_some(dst + done, n - done, got, deadline, err_out);
            if (st == IoStatus::eof) return done == 0 ? IoStatus::eof : IoStatus::error;
            if (st != IoStatus::ok) return st;
            done += got;
        }
        return IoStatus::ok;
    }

    IoStatus write_all(const std::uint8_t* src, std::size_t n,
                       std::optional<std::chrono::steady_clock::time_point> deadline,
                       std::string* err_out = nullptr) {
        std::size_t done = 0;
        while (done < n) {
            if (closed_.load()) return IoStatus::closed;
            if (deadline && std::chrono::steady_clock::now() >= *deadline) return IoStatus::timeout;
            const DWORD chunk = static_cast<DWORD>(std::min<std::size_t>(n - done, 1u << 20));
            if (sock_ != INVALID_SOCKET) {
                ResetEvent(write_event_);
                WSAOVERLAPPED ov{};
                ov.hEvent = write_event_;
                WSABUF wbuf{};
                wbuf.buf = const_cast<CHAR*>(reinterpret_cast<const CHAR*>(src + done));
                wbuf.len = chunk;
                DWORD sent = 0;
                const int rc = WSASend(sock_, &wbuf, 1, nullptr, 0, &ov, nullptr);
                if (rc == SOCKET_ERROR) {
                    const int err = WSAGetLastError();
                    if (err == WSA_IO_PENDING) {
                        const auto status = wait_overlapped_sock(sock_, &ov, sent, deadline, err_out);
                        if (status != IoStatus::ok) return status;
                    } else if (closed_.load() || err == WSA_OPERATION_ABORTED || err == WSAEINTR) {
                        return IoStatus::closed;
                    } else {
                        if (err_out) *err_out = "WSASend failed: " + std::to_string(err);
                        return IoStatus::error;
                    }
                } else {
                    DWORD out_flags = 0;
                    if (!WSAGetOverlappedResult(sock_, &ov, &sent, FALSE, &out_flags)) {
                        const int err = WSAGetLastError();
                        if (closed_.load() || err == WSA_OPERATION_ABORTED || err == WSAEINTR) {
                            return IoStatus::closed;
                        }
                        if (err_out) *err_out = "WSAGetOverlappedResult(write) failed: " + std::to_string(err);
                        return IoStatus::error;
                    }
                }
                if (sent == 0) return IoStatus::error;
                done += sent;
            } else {
                ResetEvent(write_event_);
                OVERLAPPED ov{};
                ov.hEvent = write_event_;
                DWORD sent = 0;
                const BOOL ok = WriteFile(pipe_, src + done, chunk, nullptr, &ov);
                if (!ok) {
                    const DWORD err = GetLastError();
                    if (err == ERROR_IO_PENDING) {
                        const auto status = wait_overlapped_pipe(pipe_, &ov, sent, deadline, err_out);
                        if (status != IoStatus::ok) return status;
                    } else if (closed_.load() || err == ERROR_OPERATION_ABORTED) {
                        return IoStatus::closed;
                    } else {
                        if (err_out) *err_out = "WriteFile failed: " + std::to_string(err);
                        return IoStatus::error;
                    }
                } else if (!GetOverlappedResult(pipe_, &ov, &sent, FALSE)) {
                    const DWORD err = GetLastError();
                    if (closed_.load() || err == ERROR_OPERATION_ABORTED) {
                        return IoStatus::closed;
                    }
                    if (err_out) *err_out = "GetOverlappedResult(write) failed: " + std::to_string(err);
                    return IoStatus::error;
                }
                done += sent;
            }
        }
        return IoStatus::ok;
    }

    IoStatus write_all_batch(const std::vector<ModuleBytes>& bufs, std::size_t count, std::size_t total_bytes,
                             ModuleBytes& scratch,
                             std::optional<std::chrono::steady_clock::time_point> deadline,
                             std::string* err_out = nullptr) {
        if (count == 0 || total_bytes == 0) return IoStatus::ok;
        if (count == 1) {
            return write_all(bufs[0].data(), bufs[0].size(), deadline, err_out);
        }
        if (total_bytes <= kWriteCoalesceLimit) {
            scratch.clear();
            if (scratch.capacity() < total_bytes) scratch.reserve(total_bytes);
            for (std::size_t i = 0; i < count; ++i) {
                if (!bufs[i].empty()) {
                    scratch.insert(scratch.end(), bufs[i].begin(), bufs[i].end());
                }
            }
            return write_all(scratch.data(), scratch.size(), deadline, err_out);
        }
        if (sock_ != INVALID_SOCKET) {
            std::size_t bi = 0;
            std::size_t boff = 0;
            while (bi < count) {
                if (closed_.load()) return IoStatus::closed;
                if (deadline && std::chrono::steady_clock::now() >= *deadline) return IoStatus::timeout;
                WSABUF wbufs[kMaxWriteBatchFrames];
                DWORD wcount = 0;
                std::size_t cur_i = bi;
                std::size_t cur_off = boff;
                while (cur_i < count && wcount < kMaxWriteBatchFrames) {
                    const auto& b = bufs[cur_i];
                    if (cur_off >= b.size()) {
                        ++cur_i;
                        cur_off = 0;
                        continue;
                    }
                    const std::size_t rem = b.size() - cur_off;
                    const ULONG chunk = static_cast<ULONG>(std::min<std::size_t>(rem, 1u << 20));
                    wbufs[wcount].buf = const_cast<CHAR*>(reinterpret_cast<const CHAR*>(b.data() + cur_off));
                    wbufs[wcount].len = chunk;
                    ++wcount;
                    cur_off += chunk;
                    if (cur_off >= b.size()) {
                        ++cur_i;
                        cur_off = 0;
                    }
                }
                if (wcount == 0) break;
                ResetEvent(write_event_);
                WSAOVERLAPPED ov{};
                ov.hEvent = write_event_;
                DWORD sent = 0;
                const int rc = WSASend(sock_, wbufs, wcount, nullptr, 0, &ov, nullptr);
                if (rc == SOCKET_ERROR) {
                    const int err = WSAGetLastError();
                    if (err == WSA_IO_PENDING) {
                        const auto status = wait_overlapped_sock(sock_, &ov, sent, deadline, err_out);
                        if (status != IoStatus::ok) return status;
                    } else if (closed_.load() || err == WSA_OPERATION_ABORTED || err == WSAEINTR) {
                        return IoStatus::closed;
                    } else {
                        if (err_out) *err_out = "WSASend failed: " + std::to_string(err);
                        return IoStatus::error;
                    }
                } else {
                    DWORD out_flags = 0;
                    if (!WSAGetOverlappedResult(sock_, &ov, &sent, FALSE, &out_flags)) {
                        const int err = WSAGetLastError();
                        if (closed_.load() || err == WSA_OPERATION_ABORTED || err == WSAEINTR) {
                            return IoStatus::closed;
                        }
                        if (err_out) *err_out = "WSAGetOverlappedResult(write) failed: " + std::to_string(err);
                        return IoStatus::error;
                    }
                }
                if (sent == 0) return IoStatus::error;
                std::size_t adv = static_cast<std::size_t>(sent);
                while (adv > 0 && bi < count) {
                    const std::size_t rem = bufs[bi].size() - boff;
                    if (adv >= rem) {
                        adv -= rem;
                        ++bi;
                        boff = 0;
                    } else {
                        boff += adv;
                        adv = 0;
                    }
                }
            }
            return IoStatus::ok;
        }
        // Named pipe: coalesce consecutive small frames up to kWriteCoalesceLimit, write large directly.
        scratch.clear();
        for (std::size_t i = 0; i < count; ++i) {
            const auto& b = bufs[i];
            if (b.empty()) continue;
            if (b.size() >= kWriteCoalesceLimit) {
                if (!scratch.empty()) {
                    const auto st = write_all(scratch.data(), scratch.size(), deadline, err_out);
                    scratch.clear();
                    if (st != IoStatus::ok) return st;
                }
                const auto st = write_all(b.data(), b.size(), deadline, err_out);
                if (st != IoStatus::ok) return st;
            } else {
                if (scratch.size() + b.size() > kWriteCoalesceLimit) {
                    const auto st = write_all(scratch.data(), scratch.size(), deadline, err_out);
                    scratch.clear();
                    if (st != IoStatus::ok) return st;
                }
                scratch.insert(scratch.end(), b.begin(), b.end());
            }
        }
        if (!scratch.empty()) {
            const auto st = write_all(scratch.data(), scratch.size(), deadline, err_out);
            scratch.clear();
            if (st != IoStatus::ok) return st;
        }
        return IoStatus::ok;
    }

private:
    IpcStream(SOCKET s, HANDLE p) : sock_(s), pipe_(p) {
        read_event_ = create_manual_event();
        try {
            write_event_ = create_manual_event();
            close_event_ = create_manual_event();
        } catch (...) {
            if (write_event_ != nullptr) CloseHandle(write_event_);
            if (read_event_ != nullptr) CloseHandle(read_event_);
            write_event_ = nullptr;
            read_event_ = nullptr;
            throw;
        }
    }

    static DWORD compute_wait_ms(std::optional<std::chrono::steady_clock::time_point> deadline, bool& expired) {
        expired = false;
        if (!deadline) return INFINITE;
        const auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(
            *deadline - std::chrono::steady_clock::now());
        if (rem.count() <= 0) {
            expired = true;
            return 0;
        }
        return rem.count() >= static_cast<std::int64_t>(0xFFFFFFFEu)
                   ? static_cast<DWORD>(0xFFFFFFFEu)
                   : static_cast<DWORD>(rem.count());
    }

    IoStatus wait_overlapped_pipe(HANDLE h, OVERLAPPED* ov, DWORD& bytes,
                                  std::optional<std::chrono::steady_clock::time_point> deadline,
                                  std::string* err_out) {
        HANDLE handles[2] = {ov->hEvent, close_event_};
        for (;;) {
            if (closed_.load()) {
                CancelIoEx(h, ov);
                (void)GetOverlappedResult(h, ov, &bytes, TRUE);
                return IoStatus::closed;
            }
            bool expired = false;
            const DWORD wait_ms = compute_wait_ms(deadline, expired);
            if (expired) {
                CancelIoEx(h, ov);
                (void)GetOverlappedResult(h, ov, &bytes, TRUE);
                return IoStatus::timeout;
            }
            const DWORD wr = WaitForMultipleObjects(2, handles, FALSE, wait_ms);
            if (wr == WAIT_OBJECT_0) {
                if (!GetOverlappedResult(h, ov, &bytes, FALSE)) {
                    const DWORD err = GetLastError();
                    if (err == ERROR_BROKEN_PIPE || err == ERROR_NO_DATA) return IoStatus::eof;
                    if (closed_.load() || err == ERROR_OPERATION_ABORTED) return IoStatus::closed;
                    if (err_out) *err_out = "GetOverlappedResult failed: " + std::to_string(err);
                    return IoStatus::error;
                }
                return IoStatus::ok;
            }
            if (wr == WAIT_OBJECT_0 + 1) {
                CancelIoEx(h, ov);
                (void)GetOverlappedResult(h, ov, &bytes, TRUE);
                return IoStatus::closed;
            }
            if (wr == WAIT_TIMEOUT) continue;
            CancelIoEx(h, ov);
            (void)GetOverlappedResult(h, ov, &bytes, TRUE);
            if (err_out) *err_out = "WaitForMultipleObjects failed: " + std::to_string(GetLastError());
            return IoStatus::error;
        }
    }

    IoStatus wait_overlapped_sock(SOCKET s, WSAOVERLAPPED* ov, DWORD& bytes,
                                  std::optional<std::chrono::steady_clock::time_point> deadline,
                                  std::string* err_out) {
        HANDLE handles[2] = {ov->hEvent, close_event_};
        DWORD out_flags = 0;
        for (;;) {
            if (closed_.load()) {
                CancelIoEx(reinterpret_cast<HANDLE>(s), ov);
                (void)WSAGetOverlappedResult(s, ov, &bytes, TRUE, &out_flags);
                return IoStatus::closed;
            }
            bool expired = false;
            const DWORD wait_ms = compute_wait_ms(deadline, expired);
            if (expired) {
                CancelIoEx(reinterpret_cast<HANDLE>(s), ov);
                (void)WSAGetOverlappedResult(s, ov, &bytes, TRUE, &out_flags);
                return IoStatus::timeout;
            }
            const DWORD wr = WaitForMultipleObjects(2, handles, FALSE, wait_ms);
            if (wr == WAIT_OBJECT_0) {
                if (!WSAGetOverlappedResult(s, ov, &bytes, FALSE, &out_flags)) {
                    const int err = WSAGetLastError();
                    if (closed_.load() || err == WSA_OPERATION_ABORTED || err == WSAEINTR) return IoStatus::closed;
                    if (err_out) *err_out = "WSAGetOverlappedResult failed: " + std::to_string(err);
                    return IoStatus::error;
                }
                return IoStatus::ok;
            }
            if (wr == WAIT_OBJECT_0 + 1) {
                CancelIoEx(reinterpret_cast<HANDLE>(s), ov);
                (void)WSAGetOverlappedResult(s, ov, &bytes, TRUE, &out_flags);
                return IoStatus::closed;
            }
            if (wr == WAIT_TIMEOUT) continue;
            CancelIoEx(reinterpret_cast<HANDLE>(s), ov);
            (void)WSAGetOverlappedResult(s, ov, &bytes, TRUE, &out_flags);
            if (err_out) *err_out = "WaitForMultipleObjects failed: " + std::to_string(GetLastError());
            return IoStatus::error;
        }
    }

    SOCKET sock_ = INVALID_SOCKET;
    HANDLE pipe_ = INVALID_HANDLE_VALUE;
    HANDLE read_event_ = nullptr;
    HANDLE write_event_ = nullptr;
    HANDLE close_event_ = nullptr;
    std::atomic_bool closed_{false};
};

inline HANDLE create_named_pipe(const std::wstring& pipe_name, DWORD max_instances, bool first) {
    DWORD open_mode = PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED;
    if (first) open_mode |= FILE_FLAG_FIRST_PIPE_INSTANCE;
    static constexpr DWORD kPipeRejectRemoteClients = 0x00000008u;
    const DWORD pipe_mode = PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | kPipeRejectRemoteClients;

    PSECURITY_DESCRIPTOR sd = nullptr;
    struct SdGuard {
        PSECURITY_DESCRIPTOR* ptr;
        ~SdGuard() {
            if (*ptr != nullptr) LocalFree(*ptr);
        }
    } sd_guard{&sd};

    const auto& fns = advapi32_fns();
    const std::wstring sddl = current_process_owner_sddl();
    if (fns.convert_sd == nullptr ||
        fns.convert_sd(sddl.c_str(), 1u, &sd, nullptr) == 0 ||
        sd == nullptr) {
        throw ModuleError(14, "Failed to construct owner-only security descriptor for named pipe");
    }

    SECURITY_ATTRIBUTES sa{};
    sa.nLength = sizeof(sa);
    sa.lpSecurityDescriptor = sd;
    sa.bInheritHandle = FALSE;

    HANDLE h = CreateNamedPipeW(pipe_name.c_str(), open_mode, pipe_mode,
                                max_instances, 64 * 1024, 64 * 1024, 0, &sa);
    if (h == INVALID_HANDLE_VALUE) {
        throw ModuleError(14, "CreateNamedPipeW failed: " + std::to_string(GetLastError()));
    }
    return h;
}

inline IoStatus connect_socket_win(SOCKET s, const sockaddr* addr, int addrlen,
                                   std::optional<std::chrono::steady_clock::time_point> deadline,
                                   int& err_out) {
    err_out = 0;
    WinHandleGuard ev(create_manual_event());
    struct EventDetachGuard {
        SOCKET sock;
        ~EventDetachGuard() { (void)WSAEventSelect(sock, nullptr, 0); }
    } detach_guard{s};
    if (WSAEventSelect(s, ev.h, FD_CONNECT) == SOCKET_ERROR) {
        err_out = WSAGetLastError();
        return IoStatus::error;
    }
    if (::connect(s, addr, addrlen) == 0) return IoStatus::ok;
    const int err = WSAGetLastError();
    if (err != WSAEWOULDBLOCK && err != WSAEINPROGRESS && err != WSAEALREADY) {
        err_out = err;
        return IoStatus::error;
    }
    for (;;) {
        DWORD wait_ms = INFINITE;
        if (deadline) {
            const auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(
                *deadline - std::chrono::steady_clock::now());
            if (rem.count() <= 0) return IoStatus::timeout;
            wait_ms = rem.count() >= static_cast<std::int64_t>(0xFFFFFFFEu)
                          ? static_cast<DWORD>(0xFFFFFFFEu)
                          : static_cast<DWORD>(rem.count());
        }
        const DWORD wr = WaitForSingleObject(ev.h, wait_ms);
        if (wr == WAIT_TIMEOUT) {
            if (deadline && std::chrono::steady_clock::now() >= *deadline) return IoStatus::timeout;
            continue;
        }
        if (wr != WAIT_OBJECT_0) {
            err_out = static_cast<int>(GetLastError());
            return IoStatus::error;
        }
        WSANETWORKEVENTS ne{};
        if (WSAEnumNetworkEvents(s, ev.h, &ne) == SOCKET_ERROR) {
            err_out = WSAGetLastError();
            return IoStatus::error;
        }
        if ((ne.lNetworkEvents & FD_CONNECT) != 0) {
            if (ne.iErrorCode[FD_CONNECT_BIT] != 0) {
                err_out = ne.iErrorCode[FD_CONNECT_BIT];
                return IoStatus::error;
            }
            return IoStatus::ok;
        }
    }
}

inline std::shared_ptr<IpcStream> dial_endpoint(
    const std::string& endpoint,
    std::optional<std::chrono::steady_clock::time_point> deadline = std::nullopt) {
    const auto parsed = parse_endpoint(endpoint);
    if (parsed.kind == EndpointKind::named_pipe) {
        const std::wstring wname = utf8_to_wide(parsed.path_or_host);
        const auto wait_deadline = deadline
                                       ? *deadline
                                       : std::chrono::steady_clock::now() + std::chrono::milliseconds(500);
        for (;;) {
            HANDLE h = CreateFileW(wname.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                                   OPEN_EXISTING,
                                   FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_ANONYMOUS,
                                   nullptr);
            if (h != INVALID_HANDLE_VALUE) {
                try {
                    return IpcStream::from_pipe(h);
                } catch (...) {
                    CloseHandle(h);
                    throw;
                }
            }
            const DWORD err = GetLastError();
            if ((err == ERROR_FILE_NOT_FOUND || err == ERROR_PIPE_BUSY) &&
                std::chrono::steady_clock::now() < wait_deadline) {
                Sleep(10);
                continue;
            }
            if ((err == ERROR_FILE_NOT_FOUND || err == ERROR_PIPE_BUSY) && deadline &&
                std::chrono::steady_clock::now() >= *deadline) {
                throw ModuleError(4, "Deadline exceeded");
            }
            throw ModuleError(14, "Failed to connect named pipe: " + std::to_string(err));
        }
    }
    if (parsed.kind == EndpointKind::tcp) {
        ensure_wsa();
        addrinfo hints{};
        hints.ai_family = AF_UNSPEC;
        hints.ai_socktype = SOCK_STREAM;
        addrinfo* res = nullptr;
        if (getaddrinfo(parsed.path_or_host.c_str(), parsed.port.c_str(), &hints, &res) != 0) {
            throw ModuleError(14, "Failed to resolve TCP endpoint: " + endpoint);
        }
        SOCKET connected = INVALID_SOCKET;
        bool timed_out = false;
        for (addrinfo* p = res; p != nullptr; p = p->ai_next) {
            SOCKET s = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
            if (s == INVALID_SOCKET) continue;
            int cerr = 0;
            const auto st = connect_socket_win(s, p->ai_addr, static_cast<int>(p->ai_addrlen), deadline, cerr);
            if (st == IoStatus::ok) {
                set_tcp_nodelay(s);
                connected = s;
                break;
            }
            closesocket(s);
            if (st == IoStatus::timeout) {
                timed_out = true;
                break;
            }
        }
        freeaddrinfo(res);
        if (timed_out) {
            throw ModuleError(4, "Deadline exceeded");
        }
        if (connected == INVALID_SOCKET) {
            throw ModuleError(14, "Failed to connect TCP endpoint: " + endpoint);
        }
        try {
            return IpcStream::from_socket(connected);
        } catch (...) {
            closesocket(connected);
            throw;
        }
    }
    throw ModuleError(12, "Unix domain sockets are not supported on Windows");
}

class IpcListener {
public:
    static std::unique_ptr<IpcListener> bind(const std::string& endpoint) {
        const auto parsed = parse_endpoint(endpoint);
        if (parsed.kind == EndpointKind::named_pipe) {
            const std::wstring wname = utf8_to_wide(parsed.path_or_host);
            HANDLE first = create_named_pipe(wname, PIPE_UNLIMITED_INSTANCES, true);
            try {
                return std::unique_ptr<IpcListener>(new IpcListener(wname, first, parsed.canonical));
            } catch (...) {
                CloseHandle(first);
                throw;
            }
        }
        if (parsed.kind == EndpointKind::tcp) {
            ensure_wsa();
            addrinfo hints{};
            hints.ai_family = AF_UNSPEC;
            hints.ai_socktype = SOCK_STREAM;
            hints.ai_flags = AI_PASSIVE;
            addrinfo* res = nullptr;
            if (getaddrinfo(parsed.path_or_host.c_str(), parsed.port.c_str(), &hints, &res) != 0) {
                throw ModuleError(14, "Failed to resolve listen endpoint: " + endpoint);
            }
            SOCKET s = INVALID_SOCKET;
            for (addrinfo* p = res; p != nullptr; p = p->ai_next) {
                s = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
                if (s == INVALID_SOCKET) continue;
                int one = 1;
                (void)setsockopt(s, SOL_SOCKET, SO_EXCLUSIVEADDRUSE,
                                 reinterpret_cast<const char*>(&one), sizeof(one));
                if (::bind(s, p->ai_addr, static_cast<int>(p->ai_addrlen)) == 0 && ::listen(s, 128) == 0) {
                    break;
                }
                closesocket(s);
                s = INVALID_SOCKET;
            }
            freeaddrinfo(res);
            if (s == INVALID_SOCKET) throw ModuleError(14, "Failed to bind TCP endpoint: " + endpoint);
            sockaddr_storage ss{};
            int slen = sizeof(ss);
            (void)getsockname(s, reinterpret_cast<sockaddr*>(&ss), &slen);
            try {
                return std::unique_ptr<IpcListener>(new IpcListener(s, format_tcp_canonical(ss, slen)));
            } catch (...) {
                closesocket(s);
                throw;
            }
        }
        throw ModuleError(12, "Unix domain sockets are not supported on Windows");
    }

    ~IpcListener() {
        close();
        if (sock_ != INVALID_SOCKET) {
            (void)WSAEventSelect(sock_, nullptr, 0);
            closesocket(sock_);
        }
        {
            std::lock_guard<std::mutex> lock(pipe_mutex_);
            if (pipe_ != INVALID_HANDLE_VALUE) {
                CloseHandle(pipe_);
                pipe_ = INVALID_HANDLE_VALUE;
            }
        }
        if (accept_event_ != nullptr) CloseHandle(accept_event_);
        if (close_event_ != nullptr) CloseHandle(close_event_);
    }

    const std::string& canonical_endpoint() const { return canonical_; }

    void close() {
        if (closed_.exchange(true)) return;
        if (close_event_ != nullptr) SetEvent(close_event_);
        std::lock_guard<std::mutex> lock(pipe_mutex_);
        if (accepting_pipe_ != INVALID_HANDLE_VALUE) {
            (void)CancelIoEx(accepting_pipe_, nullptr);
        }
        if (pipe_ != INVALID_HANDLE_VALUE) {
            (void)CancelIoEx(pipe_, nullptr);
            CloseHandle(pipe_);
            pipe_ = INVALID_HANDLE_VALUE;
        }
    }

    std::shared_ptr<IpcStream> accept() {
        if (sock_ != INVALID_SOCKET) {
            for (;;) {
                if (closed_.load()) return nullptr;
                SOCKET c = ::accept(sock_, nullptr, nullptr);
                if (c != INVALID_SOCKET) {
                    try {
                        set_tcp_nodelay(c);
                        return IpcStream::from_socket(c);
                    } catch (...) {
                        closesocket(c);
                        throw;
                    }
                }
                const int err = WSAGetLastError();
                if (err == WSAEINTR || err == WSAECONNRESET) continue;
                if (err != WSAEWOULDBLOCK) return nullptr;
                HANDLE wait_handles[2] = {accept_event_, close_event_};
                const DWORD wr = WaitForMultipleObjects(2, wait_handles, FALSE, INFINITE);
                if (wr != WAIT_OBJECT_0 || closed_.load()) return nullptr;
                WSANETWORKEVENTS ne{};
                if (WSAEnumNetworkEvents(sock_, accept_event_, &ne) == SOCKET_ERROR) {
                    if (closed_.load()) return nullptr;
                    return nullptr;
                }
            }
        }

        for (;;) {
            HANDLE current = INVALID_HANDLE_VALUE;
            {
                std::lock_guard<std::mutex> lock(pipe_mutex_);
                if (closed_.load()) return nullptr;
                current = pipe_;
                pipe_ = INVALID_HANDLE_VALUE;
            }
            if (current == INVALID_HANDLE_VALUE) {
                try {
                    current = create_named_pipe(pipe_name_, PIPE_UNLIMITED_INSTANCES, false);
                } catch (...) {
                    if (closed_.load()) return nullptr;
                    Sleep(20);
                    continue;
                }
            }
            {
                std::lock_guard<std::mutex> lock(pipe_mutex_);
                if (closed_.load()) {
                    CloseHandle(current);
                    return nullptr;
                }
                accepting_pipe_ = current;
            }

            ResetEvent(accept_event_);
            OVERLAPPED ov{};
            ov.hEvent = accept_event_;
            BOOL ok = ConnectNamedPipe(current, &ov);
            if (!ok) {
                const DWORD err = GetLastError();
                if (err == ERROR_PIPE_CONNECTED) {
                    ok = TRUE;
                } else if (err == ERROR_IO_PENDING) {
                    HANDLE wait_handles[2] = {accept_event_, close_event_};
                    const DWORD wr = WaitForMultipleObjects(2, wait_handles, FALSE, INFINITE);
                    if (wr == WAIT_OBJECT_0 && !closed_.load()) {
                        DWORD n = 0;
                        ok = GetOverlappedResult(current, &ov, &n, FALSE);
                    } else {
                        CancelIoEx(current, &ov);
                        DWORD n = 0;
                        (void)GetOverlappedResult(current, &ov, &n, TRUE);
                        ok = FALSE;
                    }
                }
            }

            {
                std::lock_guard<std::mutex> lock(pipe_mutex_);
                accepting_pipe_ = INVALID_HANDLE_VALUE;
            }

            // Replenish the next listening instance BEFORE closing `current` (even on transient
            // ConnectNamedPipe errors) so kernel pipe instance count stays 1 -> 2 -> 1.
            if (!closed_.load()) {
                try {
                    HANDLE next = create_named_pipe(pipe_name_, PIPE_UNLIMITED_INSTANCES, false);
                    std::lock_guard<std::mutex> lock(pipe_mutex_);
                    if (!closed_.load() && pipe_ == INVALID_HANDLE_VALUE) {
                        pipe_ = next;
                    } else {
                        CloseHandle(next);
                    }
                } catch (...) {}
            }

            if (!ok || closed_.load()) {
                CloseHandle(current);
                if (closed_.load()) return nullptr;
                continue;
            }
            try {
                return IpcStream::from_pipe(current);
            } catch (...) {
                CloseHandle(current);
                throw;
            }
        }
    }

private:
    IpcListener(SOCKET s, std::string canonical) : sock_(s), canonical_(std::move(canonical)) {
        accept_event_ = create_manual_event();
        try {
            close_event_ = create_manual_event();
            if (WSAEventSelect(sock_, accept_event_, FD_ACCEPT | FD_CLOSE) == SOCKET_ERROR) {
                throw ModuleError(14, "WSAEventSelect failed: " + std::to_string(WSAGetLastError()));
            }
        } catch (...) {
            if (close_event_ != nullptr) CloseHandle(close_event_);
            if (accept_event_ != nullptr) CloseHandle(accept_event_);
            close_event_ = nullptr;
            accept_event_ = nullptr;
            throw;
        }
    }
    IpcListener(std::wstring wname, HANDLE first, std::string canonical)
        : pipe_name_(std::move(wname)), pipe_(first), canonical_(std::move(canonical)) {
        accept_event_ = create_manual_event();
        try {
            close_event_ = create_manual_event();
        } catch (...) {
            CloseHandle(accept_event_);
            accept_event_ = nullptr;
            throw;
        }
    }

    SOCKET sock_ = INVALID_SOCKET;
    std::wstring pipe_name_;
    std::mutex pipe_mutex_;
    HANDLE pipe_ = INVALID_HANDLE_VALUE;
    HANDLE accepting_pipe_ = INVALID_HANDLE_VALUE;
    std::string canonical_;
    HANDLE accept_event_ = nullptr;
    HANDLE close_event_ = nullptr;
    std::atomic_bool closed_{false};
};

struct SpawnedChild {
    std::shared_ptr<IpcStream> stream;
    HANDLE process = nullptr;
};

inline std::wstring quote_win_arg(const std::string& arg) {
    const std::wstring w = utf8_to_wide(arg);
    if (!w.empty() && w.find_first_of(L" \t\n\v\"") == std::wstring::npos) return w;
    std::wstring out = L"\"";
    std::size_t backslashes = 0;
    for (wchar_t c : w) {
        if (c == L'\\') {
            ++backslashes;
        } else if (c == L'"') {
            out.append(backslashes * 2 + 1, L'\\');
            out.push_back(L'"');
            backslashes = 0;
        } else {
            out.append(backslashes, L'\\');
            out.push_back(c);
            backslashes = 0;
        }
    }
    out.append(backslashes * 2, L'\\');
    out.push_back(L'"');
    return out;
}

inline void terminate_child(HANDLE proc) {
    if (proc == nullptr) return;
    if (WaitForSingleObject(proc, 100) == WAIT_TIMEOUT) {
        TerminateProcess(proc, 1);
        WaitForSingleObject(proc, INFINITE);
    }
    CloseHandle(proc);
}

inline std::vector<wchar_t> build_child_env_block(const std::wstring& ipc_value) {
    std::vector<wchar_t> block;
    LPWCH env_raw = GetEnvironmentStringsW();
    struct EnvGuard {
        LPWCH ptr;
        ~EnvGuard() {
            if (ptr != nullptr) FreeEnvironmentStringsW(ptr);
        }
    } env_guard{env_raw};

    if (env_raw != nullptr) {
        const wchar_t* p = env_raw;
        while (*p != L'\0') {
            const std::size_t len = std::wcslen(p);
            std::wstring entry(p, len);
            if (!iequals_ascii_prefix(entry, L"SYNURANG_IPC=", 13)) {
                block.insert(block.end(), entry.begin(), entry.end());
                block.push_back(L'\0');
            }
            p += len + 1;
        }
    }
    const std::wstring entry = L"SYNURANG_IPC=" + ipc_value;
    block.insert(block.end(), entry.begin(), entry.end());
    block.push_back(L'\0');
    block.push_back(L'\0');
    return block;
}

inline SpawnedChild spawn_child(const std::string& executable,
                                const std::vector<std::string>& args,
                                std::chrono::milliseconds connect_timeout = std::chrono::milliseconds(5000)) {
    if (executable.empty() || executable.find('\0') != std::string::npos) {
        throw ModuleError(3, "Invalid executable path");
    }
    for (const auto& a : args) {
        if (a.find('\0') != std::string::npos) {
            throw ModuleError(3, "Process argument must not contain NUL bytes");
        }
    }

    const std::string pipe_name = "\\\\.\\pipe\\synurang-ipc-" + random_pipe_hex();
    const std::wstring wpipe = utf8_to_wide(pipe_name);
    WinHandleGuard hpipe(create_named_pipe(wpipe, 1, true));
    WinHandleGuard ev(create_manual_event());

    std::wstring cmdline = quote_win_arg(executable);
    for (const auto& a : args) {
        cmdline.push_back(L' ');
        cmdline += quote_win_arg(a);
    }
    std::vector<wchar_t> cmdbuf(cmdline.begin(), cmdline.end());
    cmdbuf.push_back(L'\0');

    std::vector<wchar_t> env_block = build_child_env_block(utf8_to_wide("pipe:" + pipe_name));

    STARTUPINFOW si{};
    si.cb = sizeof(si);
    PROCESS_INFORMATION pi{};
    const BOOL created = CreateProcessW(nullptr, cmdbuf.data(), nullptr, nullptr, FALSE,
                                        CREATE_UNICODE_ENVIRONMENT, env_block.data(), nullptr, &si, &pi);
    if (!created) {
        throw ModuleError(14, "CreateProcessW failed: " + std::to_string(GetLastError()));
    }
    CloseHandle(pi.hThread);

    struct ProcGuard {
        HANDLE proc = nullptr;
        explicit ProcGuard(HANDLE p) : proc(p) {}
        ~ProcGuard() {
            if (proc != nullptr) terminate_child(proc);
        }
        HANDLE release() {
            HANDLE out = proc;
            proc = nullptr;
            return out;
        }
    } proc_guard(pi.hProcess);

    const auto deadline = make_deadline(connect_timeout);
    OVERLAPPED ov{};
    ov.hEvent = ev.h;
    BOOL ok = ConnectNamedPipe(hpipe.h, &ov);
    if (!ok) {
        const DWORD err = GetLastError();
        if (err == ERROR_PIPE_CONNECTED) {
            ok = TRUE;
        } else if (err == ERROR_IO_PENDING) {
            HANDLE wait_handles[2] = {ev.h, proc_guard.proc};
            DWORD wait_ms = INFINITE;
            if (deadline) {
                const auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(
                    *deadline - std::chrono::steady_clock::now());
                if (rem.count() <= 0) {
                    CancelIoEx(hpipe.h, &ov);
                    DWORD n = 0;
                    (void)GetOverlappedResult(hpipe.h, &ov, &n, TRUE);
                    throw ModuleError(4, "Timed out waiting for child IPC pipe connection");
                }
                wait_ms = rem.count() >= static_cast<std::int64_t>(0xFFFFFFFEu)
                              ? static_cast<DWORD>(0xFFFFFFFEu)
                              : static_cast<DWORD>(rem.count());
            }
            const DWORD wr = WaitForMultipleObjects(2, wait_handles, FALSE, wait_ms);
            if (wr == WAIT_OBJECT_0) {
                DWORD n = 0;
                ok = GetOverlappedResult(hpipe.h, &ov, &n, FALSE);
            } else if (wr == WAIT_OBJECT_0 + 1) {
                CancelIoEx(hpipe.h, &ov);
                DWORD n = 0;
                (void)GetOverlappedResult(hpipe.h, &ov, &n, TRUE);
                throw ModuleError(14, "Child exited before connecting to IPC pipe");
            } else if (wr == WAIT_TIMEOUT) {
                CancelIoEx(hpipe.h, &ov);
                DWORD n = 0;
                (void)GetOverlappedResult(hpipe.h, &ov, &n, TRUE);
                throw ModuleError(4, "Timed out waiting for child IPC pipe connection");
            } else {
                CancelIoEx(hpipe.h, &ov);
                DWORD n = 0;
                (void)GetOverlappedResult(hpipe.h, &ov, &n, TRUE);
                throw ModuleError(14, "WaitForMultipleObjects failed: " + std::to_string(GetLastError()));
            }
        }
    }
    if (!ok) {
        throw ModuleError(14, "ConnectNamedPipe failed");
    }
    auto stream = IpcStream::from_pipe(hpipe.h);
    (void)hpipe.release();
    return {std::move(stream), proc_guard.release()};
}

#else // POSIX

inline int kSendFlags() {
#ifdef MSG_NOSIGNAL
    return MSG_NOSIGNAL;
#else
    return 0;
#endif
}

inline void set_nosigpipe(int fd) {
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#else
    (void)fd;
#endif
}

inline void set_tcp_nodelay(int fd) {
    int one = 1;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
}

inline void set_cloexec(int fd) {
    const int flags = fcntl(fd, F_GETFD);
    if (flags >= 0) (void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}

inline void set_nonblocking(int fd) {
    const int flags = fcntl(fd, F_GETFL);
    if (flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

inline void create_wake_pipe(int (&fds)[2]) {
#if defined(__linux__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
    if (::pipe2(fds, O_CLOEXEC | O_NONBLOCK) == 0) return;
    if (errno != ENOSYS) {
        throw ModuleError(14, "pipe2() failed: " + errno_message(errno));
    }
#endif
    if (::pipe(fds) != 0) throw ModuleError(14, "pipe() failed: " + errno_message(errno));
    set_cloexec(fds[0]);
    set_cloexec(fds[1]);
    set_nonblocking(fds[0]);
    set_nonblocking(fds[1]);
}

inline char** get_environ() noexcept {
#if defined(__APPLE__)
    char*** ep = _NSGetEnviron();
    return ep ? *ep : nullptr;
#else
    return environ;
#endif
}

inline int open_socket_cloexec(int domain, int type, int protocol) {
#ifdef SOCK_CLOEXEC
    {
        const int fd = ::socket(domain, type | SOCK_CLOEXEC, protocol);
        if (fd >= 0 || (errno != EINVAL && errno != EPROTOTYPE)) return fd;
    }
#endif
    const int fd = ::socket(domain, type, protocol);
    if (fd >= 0) set_cloexec(fd);
    return fd;
}

inline void wake_pipe(int fd) {
    const std::uint8_t byte = 1;
    ssize_t rc = 0;
    do {
        rc = ::write(fd, &byte, 1);
    } while (rc < 0 && errno == EINTR);
}

inline std::string format_tcp_canonical(const sockaddr_storage& ss, socklen_t len) {
    char host[NI_MAXHOST] = {};
    char port[NI_MAXSERV] = {};
    if (getnameinfo(reinterpret_cast<const sockaddr*>(&ss), len, host, sizeof(host), port, sizeof(port),
                    NI_NUMERICHOST | NI_NUMERICSERV) != 0) {
        return "tcp://0.0.0.0:0";
    }
    if (ss.ss_family == AF_INET6) {
        return std::string("tcp://[") + host + "]:" + port;
    }
    return std::string("tcp://") + host + ":" + port;
}

class IpcStream {
public:
    static std::shared_ptr<IpcStream> from_fd(int fd) {
        if (fd < 0) throw ModuleError(3, "Invalid IPC file descriptor");
        set_cloexec(fd);
        set_nonblocking(fd);
        struct stat st{};
        const bool is_sock = (::fstat(fd, &st) == 0 && S_ISSOCK(st.st_mode));
        if (is_sock) set_nosigpipe(fd);
        return std::shared_ptr<IpcStream>(new IpcStream(fd, is_sock));
    }

    ~IpcStream() {
        close();
        if (fd_ >= 0) ::close(fd_);
        if (wake_[0] >= 0) ::close(wake_[0]);
        if (wake_[1] >= 0) ::close(wake_[1]);
    }

    void close() {
        if (closed_.exchange(true)) return;
        if (is_socket_ && fd_ >= 0) {
            (void)::shutdown(fd_, SHUT_RDWR);
        }
        if (wake_[1] >= 0) wake_pipe(wake_[1]);
    }

    IoStatus read_some(std::uint8_t* dst, std::size_t cap, std::size_t& out_read,
                       std::optional<std::chrono::steady_clock::time_point> deadline,
                       std::string* err_out = nullptr) {
        out_read = 0;
        if (cap == 0) return IoStatus::ok;
        for (;;) {
            if (closed_.load()) return IoStatus::closed;
            ssize_t got = 0;
            if (is_socket_) {
                got = ::recv(fd_, dst, cap, 0);
            } else {
                got = ::read(fd_, dst, cap);
            }
            if (got > 0) {
                out_read = static_cast<std::size_t>(got);
                return IoStatus::ok;
            }
            if (got == 0) {
                return closed_.load() ? IoStatus::closed : IoStatus::eof;
            }
            if (errno == EINTR) continue;
            if (errno != EAGAIN && errno != EWOULDBLOCK) {
                if (closed_.load()) return IoStatus::closed;
                if (err_out) *err_out = errno_message(errno);
                return IoStatus::error;
            }
            const auto st = wait_poll(POLLIN, deadline);
            if (st != IoStatus::ok) return st;
        }
    }

    IoStatus read_exact(std::uint8_t* dst, std::size_t n,
                        std::optional<std::chrono::steady_clock::time_point> deadline,
                        std::string* err_out = nullptr) {
        std::size_t done = 0;
        while (done < n) {
            std::size_t got = 0;
            const auto st = read_some(dst + done, n - done, got, deadline, err_out);
            if (st == IoStatus::eof) return done == 0 ? IoStatus::eof : IoStatus::error;
            if (st != IoStatus::ok) return st;
            done += got;
        }
        return IoStatus::ok;
    }

    IoStatus write_all(const std::uint8_t* src, std::size_t n,
                       std::optional<std::chrono::steady_clock::time_point> deadline,
                       std::string* err_out = nullptr) {
        std::size_t done = 0;
        while (done < n) {
            if (closed_.load()) return IoStatus::closed;
            ssize_t sent = 0;
            if (is_socket_) {
                sent = ::send(fd_, src + done, n - done, kSendFlags());
            } else {
                sent = ::write(fd_, src + done, n - done);
            }
            if (sent > 0) {
                done += static_cast<std::size_t>(sent);
                continue;
            }
            if (sent < 0 && errno == EINTR) continue;
            if (sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
                if (closed_.load()) return IoStatus::closed;
                if (err_out) *err_out = errno_message(errno);
                return IoStatus::error;
            }
            const auto st = wait_poll(POLLOUT, deadline);
            if (st != IoStatus::ok) return st;
        }
        return IoStatus::ok;
    }

    IoStatus write_all_batch(const std::vector<ModuleBytes>& bufs, std::size_t count, std::size_t total_bytes,
                             ModuleBytes& scratch,
                             std::optional<std::chrono::steady_clock::time_point> deadline,
                             std::string* err_out = nullptr) {
        if (count == 0 || total_bytes == 0) return IoStatus::ok;
        if (count == 1) {
            return write_all(bufs[0].data(), bufs[0].size(), deadline, err_out);
        }
        if (total_bytes <= kWriteCoalesceLimit) {
            scratch.clear();
            if (scratch.capacity() < total_bytes) scratch.reserve(total_bytes);
            for (std::size_t i = 0; i < count; ++i) {
                if (!bufs[i].empty()) {
                    scratch.insert(scratch.end(), bufs[i].begin(), bufs[i].end());
                }
            }
            return write_all(scratch.data(), scratch.size(), deadline, err_out);
        }
        struct iovec iovs[kMaxWriteBatchFrames];
        std::size_t bi = 0;
        while (bi < count) {
            std::size_t iov_count = 0;
            while (bi < count && iov_count < kMaxWriteBatchFrames) {
                if (!bufs[bi].empty()) {
                    iovs[iov_count].iov_base = const_cast<std::uint8_t*>(bufs[bi].data());
                    iovs[iov_count].iov_len = bufs[bi].size();
                    ++iov_count;
                }
                ++bi;
            }
            std::size_t idx = 0;
            while (idx < iov_count) {
                if (closed_.load()) return IoStatus::closed;
                ssize_t sent = 0;
                if (is_socket_) {
                    struct msghdr msg{};
                    msg.msg_iov = &iovs[idx];
                    msg.msg_iovlen = static_cast<decltype(msg.msg_iovlen)>(iov_count - idx);
                    sent = ::sendmsg(fd_, &msg, kSendFlags());
                } else {
                    sent = ::writev(fd_, &iovs[idx], static_cast<int>(iov_count - idx));
                }
                if (sent > 0) {
                    std::size_t adv = static_cast<std::size_t>(sent);
                    while (adv > 0 && idx < iov_count) {
                        if (adv >= iovs[idx].iov_len) {
                            adv -= iovs[idx].iov_len;
                            ++idx;
                        } else {
                            iovs[idx].iov_base = static_cast<std::uint8_t*>(iovs[idx].iov_base) + adv;
                            iovs[idx].iov_len -= adv;
                            adv = 0;
                        }
                    }
                    continue;
                }
                if (sent < 0 && errno == EINTR) continue;
                if (sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
                    if (closed_.load()) return IoStatus::closed;
                    if (err_out) *err_out = errno_message(errno);
                    return IoStatus::error;
                }
                const auto st = wait_poll(POLLOUT, deadline);
                if (st != IoStatus::ok) return st;
            }
        }
        return IoStatus::ok;
    }

private:
    IpcStream(int fd, bool is_socket) : fd_(fd), is_socket_(is_socket) {
        create_wake_pipe(wake_);
    }

    IoStatus wait_poll(short events, std::optional<std::chrono::steady_clock::time_point> deadline) {
        for (;;) {
            if (closed_.load()) return IoStatus::closed;
            int timeout_ms = -1;
            if (deadline) {
                const auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(
                    *deadline - std::chrono::steady_clock::now());
                if (rem.count() <= 0) return IoStatus::timeout;
                timeout_ms = rem.count() > std::numeric_limits<int>::max()
                                 ? std::numeric_limits<int>::max()
                                 : static_cast<int>(rem.count());
            }
            struct pollfd pfds[2] = {
                {fd_, events, 0},
                {wake_[0], POLLIN, 0},
            };
            const int rc = ::poll(pfds, 2, timeout_ms);
            if (rc < 0) {
                if (errno == EINTR) continue;
                return IoStatus::error;
            }
            if (rc == 0) return IoStatus::timeout;
            if ((pfds[1].revents & POLLIN) != 0) {
                std::uint8_t drain[32];
                while (::read(wake_[0], drain, sizeof(drain)) > 0) {}
                if (closed_.load()) return IoStatus::closed;
            }
            if ((pfds[0].revents & (events | POLLERR | POLLHUP | POLLNVAL)) != 0) {
                return IoStatus::ok;
            }
        }
    }

    int fd_ = -1;
    bool is_socket_ = false;
    int wake_[2] = {-1, -1};
    std::atomic_bool closed_{false};
};

inline void ensure_parent_dir_0700(const std::string& path) {
    const auto slash = path.rfind('/');
    if (slash == std::string::npos || slash == 0) return;
    const std::string parent = path.substr(0, slash);
    std::string cur;
    std::size_t pos = 0;
    if (parent[0] == '/') {
        cur = "/";
        pos = 1;
    }
    while (pos <= parent.size()) {
        const auto next = parent.find('/', pos);
        const std::string part = next == std::string::npos ? parent.substr(pos) : parent.substr(pos, next - pos);
        if (!part.empty()) {
            if (!cur.empty() && cur.back() != '/') cur.push_back('/');
            cur += part;
            struct stat st{};
            if (::lstat(cur.c_str(), &st) != 0) {
                if (::mkdir(cur.c_str(), 0700) != 0 && errno != EEXIST) {
                    throw ModuleError(14, "Failed to create Unix socket parent dir: " + cur + ": " + errno_message(errno));
                }
                (void)::chmod(cur.c_str(), 0700);
            }
        }
        if (next == std::string::npos) break;
        pos = next + 1;
    }
}

inline IoStatus connect_nonblocking(int fd, const sockaddr* addr, socklen_t len,
                                    std::optional<std::chrono::steady_clock::time_point> deadline,
                                    int& err_out) {
    err_out = 0;
    set_nonblocking(fd);
    const int rc = ::connect(fd, addr, len);
    if (rc == 0) return IoStatus::ok;
    const int err = errno;
    if (err != EINPROGRESS && err != EINTR && err != EALREADY) {
        err_out = err;
        return IoStatus::error;
    }
    for (;;) {
        int timeout_ms = -1;
        if (deadline) {
            const auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(
                *deadline - std::chrono::steady_clock::now());
            if (rem.count() <= 0) return IoStatus::timeout;
            timeout_ms = rem.count() > std::numeric_limits<int>::max()
                             ? std::numeric_limits<int>::max()
                             : static_cast<int>(rem.count());
        }
        struct pollfd pfd{fd, POLLOUT, 0};
        const int prc = ::poll(&pfd, 1, timeout_ms);
        if (prc < 0) {
            if (errno == EINTR) continue;
            err_out = errno;
            return IoStatus::error;
        }
        if (prc == 0) return IoStatus::timeout;
        int so_err = 0;
        socklen_t so_len = sizeof(so_err);
        if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &so_len) != 0) {
            err_out = errno;
            return IoStatus::error;
        }
        if (so_err != 0) {
            err_out = so_err;
            return IoStatus::error;
        }
        return IoStatus::ok;
    }
}

inline std::shared_ptr<IpcStream> dial_endpoint(
    const std::string& endpoint,
    std::optional<std::chrono::steady_clock::time_point> deadline = std::nullopt) {
    const auto parsed = parse_endpoint(endpoint);
    if (parsed.kind == EndpointKind::unix_socket) {
        sockaddr_un addr{};
        if (parsed.path_or_host.size() >= sizeof(addr.sun_path)) {
            throw ModuleError(3, "Unix socket path too long");
        }
        const int fd = open_socket_cloexec(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) throw ModuleError(14, "socket(AF_UNIX) failed: " + errno_message(errno));
        set_nosigpipe(fd);
        addr.sun_family = AF_UNIX;
        std::memcpy(addr.sun_path, parsed.path_or_host.c_str(), parsed.path_or_host.size() + 1);
        int cerr = 0;
        const auto st = connect_nonblocking(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr), deadline, cerr);
        if (st == IoStatus::timeout) {
            ::close(fd);
            throw ModuleError(4, "Deadline exceeded");
        }
        if (st != IoStatus::ok) {
            ::close(fd);
            throw ModuleError(14, "connect(unix) failed: " + errno_message(cerr));
        }
        try {
            return IpcStream::from_fd(fd);
        } catch (...) {
            ::close(fd);
            throw;
        }
    }
    if (parsed.kind == EndpointKind::tcp) {
        addrinfo hints{};
        hints.ai_family = AF_UNSPEC;
        hints.ai_socktype = SOCK_STREAM;
        addrinfo* res = nullptr;
        const int gai = ::getaddrinfo(parsed.path_or_host.c_str(), parsed.port.c_str(), &hints, &res);
        if (gai != 0) {
            throw ModuleError(14, "getaddrinfo failed for " + endpoint + ": " + gai_strerror(gai));
        }
        int connected = -1;
        int last_err = 0;
        bool timed_out = false;
        for (addrinfo* p = res; p != nullptr; p = p->ai_next) {
            const int fd = open_socket_cloexec(p->ai_family, p->ai_socktype, p->ai_protocol);
            if (fd < 0) {
                last_err = errno;
                continue;
            }
            set_nosigpipe(fd);
            int cerr = 0;
            const auto st = connect_nonblocking(fd, p->ai_addr, p->ai_addrlen, deadline, cerr);
            if (st == IoStatus::ok) {
                set_tcp_nodelay(fd);
                connected = fd;
                break;
            }
            ::close(fd);
            if (st == IoStatus::timeout) {
                timed_out = true;
                break;
            }
            last_err = cerr;
        }
        ::freeaddrinfo(res);
        if (timed_out) {
            throw ModuleError(4, "Deadline exceeded");
        }
        if (connected < 0) {
            throw ModuleError(14, "connect(tcp) failed for " + endpoint + ": " + errno_message(last_err));
        }
        try {
            return IpcStream::from_fd(connected);
        } catch (...) {
            ::close(connected);
            throw;
        }
    }
    throw ModuleError(12, "Unsupported endpoint kind");
}

class IpcListener {
public:
    static std::unique_ptr<IpcListener> bind(const std::string& endpoint) {
        const auto parsed = parse_endpoint(endpoint);
        if (parsed.kind == EndpointKind::unix_socket) {
            sockaddr_un addr{};
            if (parsed.path_or_host.size() >= sizeof(addr.sun_path)) {
                throw ModuleError(3, "Unix socket path too long");
            }
            addr.sun_family = AF_UNIX;
            std::memcpy(addr.sun_path, parsed.path_or_host.c_str(), parsed.path_or_host.size() + 1);
            ensure_parent_dir_0700(parsed.path_or_host);
            struct stat st{};
            if (::lstat(parsed.path_or_host.c_str(), &st) == 0) {
                if (!S_ISSOCK(st.st_mode)) {
                    throw ModuleError(9, "Refusing to overwrite non-socket path: " + parsed.path_or_host);
                }
                const int probe_fd = open_socket_cloexec(AF_UNIX, SOCK_STREAM, 0);
                if (probe_fd < 0) {
                    throw ModuleError(14, "socket(AF_UNIX) probe failed: " + errno_message(errno));
                }
                set_nonblocking(probe_fd);
                const int prc = ::connect(probe_fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr));
                const int perr = (prc == 0) ? 0 : errno;
                ::close(probe_fd);
                if (prc == 0 || perr == EINPROGRESS || perr == EAGAIN || perr == EWOULDBLOCK) {
                    throw ModuleError(9, "Unix socket is already in use: " + parsed.path_or_host);
                }
                if (perr == ECONNREFUSED) {
                    if (::unlink(parsed.path_or_host.c_str()) != 0 && errno != ENOENT) {
                        throw ModuleError(14, "Failed to unlink stale socket: " + errno_message(errno));
                    }
                } else if (perr != ENOENT) {
                    throw ModuleError(14, "Failed to probe existing socket: " + errno_message(perr));
                }
            } else if (errno != ENOENT) {
                throw ModuleError(14, "lstat(unix socket) failed: " + errno_message(errno));
            }
            const int fd = open_socket_cloexec(AF_UNIX, SOCK_STREAM, 0);
            if (fd < 0) throw ModuleError(14, "socket(AF_UNIX) failed: " + errno_message(errno));
            if (::bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) {
                const int err = errno;
                ::close(fd);
                throw ModuleError(14, "bind(unix) failed: " + errno_message(err));
            }
            if (::chmod(parsed.path_or_host.c_str(), 0600) != 0) {
                const int err = errno;
                ::close(fd);
                (void)::unlink(parsed.path_or_host.c_str());
                throw ModuleError(14, "chmod(unix socket) failed: " + errno_message(err));
            }
            if (::listen(fd, 128) != 0) {
                const int err = errno;
                ::close(fd);
                (void)::unlink(parsed.path_or_host.c_str());
                throw ModuleError(14, "listen(unix) failed: " + errno_message(err));
            }
            struct stat bound_st{};
            const bool has_id = (::lstat(parsed.path_or_host.c_str(), &bound_st) == 0);
            set_nonblocking(fd);
            try {
                return std::unique_ptr<IpcListener>(
                    new IpcListener(fd, parsed.canonical, parsed.path_or_host, false,
                                    has_id, bound_st.st_dev, bound_st.st_ino));
            } catch (...) {
                ::close(fd);
                (void)::unlink(parsed.path_or_host.c_str());
                throw;
            }
        }
        if (parsed.kind == EndpointKind::tcp) {
            addrinfo hints{};
            hints.ai_family = AF_UNSPEC;
            hints.ai_socktype = SOCK_STREAM;
            hints.ai_flags = AI_PASSIVE;
            addrinfo* res = nullptr;
            const int gai = ::getaddrinfo(parsed.path_or_host.c_str(), parsed.port.c_str(), &hints, &res);
            if (gai != 0) {
                throw ModuleError(14, "getaddrinfo failed for " + endpoint + ": " + gai_strerror(gai));
            }
            int fd = -1;
            int last_err = 0;
            for (addrinfo* p = res; p != nullptr; p = p->ai_next) {
                fd = open_socket_cloexec(p->ai_family, p->ai_socktype, p->ai_protocol);
                if (fd < 0) {
                    last_err = errno;
                    continue;
                }
                int one = 1;
                (void)::setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
                if (::bind(fd, p->ai_addr, p->ai_addrlen) == 0 && ::listen(fd, 128) == 0) {
                    break;
                }
                last_err = errno;
                ::close(fd);
                fd = -1;
            }
            ::freeaddrinfo(res);
            if (fd < 0) {
                throw ModuleError(14, "bind/listen(tcp) failed for " + endpoint + ": " + errno_message(last_err));
            }
            sockaddr_storage ss{};
            socklen_t slen = sizeof(ss);
            (void)::getsockname(fd, reinterpret_cast<sockaddr*>(&ss), &slen);
            set_nonblocking(fd);
            try {
                return std::unique_ptr<IpcListener>(
                    new IpcListener(fd, format_tcp_canonical(ss, slen), "", true, false, 0, 0));
            } catch (...) {
                ::close(fd);
                throw;
            }
        }
        throw ModuleError(12, "Unsupported listener endpoint kind");
    }

    ~IpcListener() {
        close();
        if (fd_ >= 0) ::close(fd_);
        if (wake_[0] >= 0) ::close(wake_[0]);
        if (wake_[1] >= 0) ::close(wake_[1]);
        if (!unix_path_.empty() && has_unix_id_) {
            struct stat st{};
            if (::lstat(unix_path_.c_str(), &st) == 0 &&
                S_ISSOCK(st.st_mode) &&
                st.st_dev == unix_dev_ &&
                st.st_ino == unix_ino_) {
                (void)::unlink(unix_path_.c_str());
            }
        }
    }

    const std::string& canonical_endpoint() const { return canonical_; }

    void close() {
        if (closed_.exchange(true)) return;
        if (wake_[1] >= 0) wake_pipe(wake_[1]);
    }

    std::shared_ptr<IpcStream> accept() {
        for (;;) {
            if (closed_.load()) return nullptr;
#if defined(__linux__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
            int cfd = ::accept4(fd_, nullptr, nullptr, SOCK_CLOEXEC | SOCK_NONBLOCK);
            if (cfd < 0 && errno == ENOSYS) {
                cfd = ::accept(fd_, nullptr, nullptr);
                if (cfd >= 0) set_cloexec(cfd);
            }
#else
            const int cfd = ::accept(fd_, nullptr, nullptr);
            if (cfd >= 0) set_cloexec(cfd);
#endif
            if (cfd >= 0) {
                try {
                    set_nosigpipe(cfd);
                    if (is_tcp_) set_tcp_nodelay(cfd);
                    return IpcStream::from_fd(cfd);
                } catch (...) {
                    ::close(cfd);
                    throw;
                }
            }
            const int err = errno;
            if (err == EINTR) continue;
            if (err == ECONNABORTED || err == ECONNRESET || err == ENETDOWN || err == EHOSTUNREACH
#ifdef EPROTO
                || err == EPROTO
#endif
            ) {
                continue;
            }
            if (err == EMFILE || err == ENFILE || err == ENOMEM || err == ENOBUFS) {
                struct pollfd wpfd{wake_[0], POLLIN, 0};
                (void)::poll(&wpfd, 1, 20);
                if ((wpfd.revents & POLLIN) != 0) {
                    std::uint8_t drain[32];
                    while (::read(wake_[0], drain, sizeof(drain)) > 0) {}
                }
                if (closed_.load()) return nullptr;
                continue;
            }
            if (err != EAGAIN && err != EWOULDBLOCK) return nullptr;
            struct pollfd pfds[2] = {
                {fd_, POLLIN, 0},
                {wake_[0], POLLIN, 0},
            };
            const int rc = ::poll(pfds, 2, -1);
            if (rc < 0) {
                if (errno == EINTR) continue;
                return nullptr;
            }
            if ((pfds[1].revents & POLLIN) != 0) {
                std::uint8_t drain[32];
                while (::read(wake_[0], drain, sizeof(drain)) > 0) {}
                if (closed_.load()) return nullptr;
            }
        }
    }

private:
    IpcListener(int fd, std::string canonical, std::string unix_path, bool is_tcp,
                bool has_unix_id, dev_t unix_dev, ino_t unix_ino)
        : fd_(fd),
          canonical_(std::move(canonical)),
          unix_path_(std::move(unix_path)),
          is_tcp_(is_tcp),
          has_unix_id_(has_unix_id),
          unix_dev_(unix_dev),
          unix_ino_(unix_ino) {
        create_wake_pipe(wake_);
    }

    int fd_ = -1;
    int wake_[2] = {-1, -1};
    std::string canonical_;
    std::string unix_path_;
    bool is_tcp_ = false;
    bool has_unix_id_ = false;
    dev_t unix_dev_ = 0;
    ino_t unix_ino_ = 0;
    std::atomic_bool closed_{false};
};

struct SpawnedChild {
    std::shared_ptr<IpcStream> stream;
    pid_t pid = -1;
};

inline std::string resolve_executable(const std::string& exe) {
    if (exe.empty()) throw ModuleError(3, "Empty executable path");
    if (exe.find('/') != std::string::npos) {
        struct stat st{};
        if (::stat(exe.c_str(), &st) == 0 && !S_ISDIR(st.st_mode) && ::access(exe.c_str(), X_OK) == 0) {
            return exe;
        }
        throw ModuleError(14, "Executable not found or not executable: " + exe);
    }
    const char* path_env = std::getenv("PATH");
    const std::string paths = (path_env && path_env[0] != '\0') ? path_env : "/bin:/usr/bin";
    std::size_t start = 0;
    while (start <= paths.size()) {
        const auto sep = paths.find(':', start);
        const std::string dir = sep == std::string::npos ? paths.substr(start) : paths.substr(start, sep - start);
        const std::string candidate = (dir.empty() ? "." : dir) + "/" + exe;
        struct stat st{};
        if (::stat(candidate.c_str(), &st) == 0 && !S_ISDIR(st.st_mode) && ::access(candidate.c_str(), X_OK) == 0) {
            return candidate;
        }
        if (sep == std::string::npos) break;
        start = sep + 1;
    }
    throw ModuleError(14, "Executable not found on PATH: " + exe);
}

inline void close_fds_above(int min_keep_fd) noexcept {
#if defined(__linux__) && defined(__NR_close_range) && (!defined(__ANDROID__) || __ANDROID_API__ >= 31)
    if (::syscall(__NR_close_range, static_cast<unsigned int>(min_keep_fd + 1), ~0u, 0u) == 0) {
        return;
    }
#endif
#if defined(__linux__) && defined(SYS_getdents64)
    {
        const int dir_fd = ::open("/proc/self/fd", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (dir_fd >= 0) {
            struct LinuxDirent64 {
                std::uint64_t d_ino;
                std::int64_t d_off;
                std::uint16_t d_reclen;
                std::uint8_t d_type;
                char d_name[1];
            };
            alignas(8) char buf[4096];
            bool ok = true;
            for (;;) {
                const long nread = ::syscall(SYS_getdents64, dir_fd, buf, sizeof(buf));
                if (nread < 0) {
                    if (errno == EINTR) continue;
                    ok = false;
                    break;
                }
                if (nread == 0) break;
                long pos = 0;
                while (pos < nread) {
                    const auto* ent = reinterpret_cast<const LinuxDirent64*>(buf + pos);
                    if (ent->d_reclen == 0) {
                        ok = false;
                        break;
                    }
                    const char* name = ent->d_name;
                    int fd_val = 0;
                    bool valid = (name[0] >= '0' && name[0] <= '9');
                    for (const char* p = name; valid && *p != '\0'; ++p) {
                        if (*p < '0' || *p > '9') {
                            valid = false;
                            break;
                        }
                        if (fd_val > (std::numeric_limits<int>::max() - (*p - '0')) / 10) {
                            valid = false;
                            break;
                        }
                        fd_val = fd_val * 10 + (*p - '0');
                    }
                    if (valid && fd_val > min_keep_fd && fd_val != dir_fd) {
                        (void)::close(fd_val);
                    }
                    pos += ent->d_reclen;
                }
                if (!ok) break;
            }
            (void)::close(dir_fd);
            if (ok) return;
        }
    }
#endif
    long max_fd = ::sysconf(_SC_OPEN_MAX);
    if (max_fd < 0 || max_fd > 65536) max_fd = 65536;
    for (int fd = min_keep_fd + 1; fd < static_cast<int>(max_fd); ++fd) {
        (void)::close(fd);
    }
}

inline void terminate_child(pid_t pid) noexcept {
    if (pid <= 0) return;
    int status = 0;
    pid_t r = 0;
    do {
        r = ::waitpid(pid, &status, WNOHANG);
    } while (r < 0 && errno == EINTR);
    if (r == pid || (r < 0 && errno == ECHILD)) return;
    if (::kill(pid, SIGTERM) != 0 && errno == ESRCH) {
        while (::waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        return;
    }
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(150);
    while (std::chrono::steady_clock::now() < deadline) {
        r = ::waitpid(pid, &status, WNOHANG);
        if (r == pid || (r < 0 && errno != EINTR)) return;
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    (void)::kill(pid, SIGKILL);
    while (::waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
}

inline SpawnedChild spawn_child(const std::string& executable,
                                const std::vector<std::string>& args,
                                std::chrono::milliseconds connect_timeout = std::chrono::milliseconds(5000)) {
    (void)connect_timeout;
    if (executable.empty() || executable.find('\0') != std::string::npos) {
        throw ModuleError(3, "Invalid executable path");
    }
    for (const auto& a : args) {
        if (a.find('\0') != std::string::npos) {
            throw ModuleError(3, "Process argument must not contain NUL bytes");
        }
    }

    const std::string resolved = resolve_executable(executable);
    std::vector<std::string> argv_storage;
    argv_storage.reserve(1 + args.size());
    argv_storage.push_back(executable);
    for (const auto& a : args) argv_storage.push_back(a);
    std::vector<char*> argv_ptrs;
    argv_ptrs.reserve(argv_storage.size() + 1);
    for (auto& s : argv_storage) argv_ptrs.push_back(s.data());
    argv_ptrs.push_back(nullptr);

    std::vector<std::string> env_storage;
    char** envp = get_environ();
    if (envp != nullptr) {
        for (char** p = envp; *p != nullptr; ++p) {
            if (std::strncmp(*p, "SYNURANG_IPC=", 13) != 0) {
                env_storage.emplace_back(*p);
            }
        }
    }
    env_storage.emplace_back("SYNURANG_IPC=fd:3");
    std::vector<char*> env_ptrs;
    env_ptrs.reserve(env_storage.size() + 1);
    for (auto& s : env_storage) env_ptrs.push_back(s.data());
    env_ptrs.push_back(nullptr);

    int fds[2] = {-1, -1};
    int sp_type = SOCK_STREAM;
#ifdef SOCK_CLOEXEC
    sp_type |= SOCK_CLOEXEC;
#endif
    if (::socketpair(AF_UNIX, sp_type, 0, fds) != 0) {
#ifdef SOCK_CLOEXEC
        if (errno != EINVAL && errno != EPROTOTYPE) {
            throw ModuleError(14, "socketpair() failed: " + errno_message(errno));
        }
        if (::socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
            throw ModuleError(14, "socketpair() failed: " + errno_message(errno));
        }
#else
        throw ModuleError(14, "socketpair() failed: " + errno_message(errno));
#endif
    }
    set_cloexec(fds[0]);
    set_cloexec(fds[1]);

    const pid_t pid = ::fork();
    if (pid < 0) {
        const int err = errno;
        ::close(fds[0]);
        ::close(fds[1]);
        throw ModuleError(14, "fork() failed: " + errno_message(err));
    }
    if (pid == 0) {
        if (fds[1] != 3) {
            if (::dup2(fds[1], 3) != 3) ::_exit(127);
            if (fds[0] != 3 && fds[0] != fds[1]) (void)::close(fds[0]);
            (void)::close(fds[1]);
        } else {
            if (fds[0] != 3) (void)::close(fds[0]);
            (void)::fcntl(3, F_SETFD, 0);
        }
        close_fds_above(3);
        ::execve(resolved.c_str(), argv_ptrs.data(), env_ptrs.data());
        ::_exit(127);
    }
    ::close(fds[1]);
    try {
        return {IpcStream::from_fd(fds[0]), pid};
    } catch (...) {
        ::close(fds[0]);
        terminate_child(pid);
        throw;
    }
}

#endif // _WIN32

class BufferedFrameReader {
public:
    BufferedFrameReader() : buf_(kReadChunkSize) {}

    Frame read_frame(IpcStream& stream, std::size_t max_payload,
                     std::optional<std::chrono::steady_clock::time_point> deadline,
                     bool* clean_eof = nullptr) {
        if (clean_eof) *clean_eof = false;
        std::array<std::uint8_t, kHeaderLen> hdr{};
        std::string err;
        const auto hst = read_exact_buffered(stream, hdr.data(), hdr.size(), deadline, &err, true);
        if (hst == IoStatus::eof) {
            if (clean_eof) *clean_eof = true;
            throw ModuleError(14, "IPC connection closed");
        }
        if (hst == IoStatus::timeout) throw ModuleError(4, "Deadline exceeded");
        if (hst != IoStatus::ok) throw ModuleError(14, err.empty() ? "IPC read header failed" : err);

        const std::uint32_t total_len = read_u32_be(hdr.data());
        if (total_len < 5u) {
            throw ModuleError(3, "Invalid IPC frame length " + std::to_string(total_len));
        }
        const std::size_t payload_len = static_cast<std::size_t>(total_len - 5u);
        if (payload_len > max_payload) {
            throw ModuleError(8, "IPC frame payload " + std::to_string(payload_len) +
                                     " exceeds limit " + std::to_string(max_payload));
        }
        Frame out;
        out.call_id = read_u32_be(hdr.data() + 4);
        out.kind = hdr[8];
        if (payload_len > 0) {
            if (payload_len <= kReadChunkSize) {
                out.payload.resize(payload_len);
                const auto pst = read_exact_buffered(stream, out.payload.data(), payload_len, deadline, &err, false);
                if (pst == IoStatus::timeout) throw ModuleError(4, "Deadline exceeded");
                if (pst != IoStatus::ok) throw ModuleError(14, err.empty() ? "IPC read payload failed" : err);
            } else {
                // Progressive allocation in kReadChunkSize increments (DoS defense).
                std::size_t offset = 0;
                const std::size_t avail = end_ - pos_;
                if (avail > 0) {
                    const std::size_t take = std::min(avail, payload_len);
                    out.payload.resize(take);
                    std::memcpy(out.payload.data(), buf_.data() + pos_, take);
                    pos_ += take;
                    if (pos_ == end_) {
                        pos_ = 0;
                        end_ = 0;
                    }
                    offset = take;
                }
                while (offset < payload_len) {
                    const std::size_t chunk = std::min<std::size_t>(payload_len - offset, kReadChunkSize);
                    const std::size_t need = offset + chunk;
                    if (out.payload.capacity() < need) {
                        const std::size_t doubled = out.payload.capacity() <= (payload_len / 2u)
                                                        ? out.payload.capacity() * 2u
                                                        : payload_len;
                        out.payload.reserve(std::min(payload_len, std::max(need, doubled)));
                    }
                    out.payload.resize(need);
                    const auto pst = stream.read_exact(out.payload.data() + offset, chunk, deadline, &err);
                    if (pst == IoStatus::timeout) throw ModuleError(4, "Deadline exceeded");
                    if (pst != IoStatus::ok) throw ModuleError(14, err.empty() ? "IPC read payload failed" : err);
                    offset += chunk;
                }
            }
        }
        return out;
    }

private:
    IoStatus read_exact_buffered(IpcStream& stream, std::uint8_t* dst, std::size_t n,
                                 std::optional<std::chrono::steady_clock::time_point> deadline,
                                 std::string* err_out, bool allow_clean_eof) {
        std::size_t done = 0;
        while (done < n) {
            const std::size_t avail = end_ - pos_;
            if (avail > 0) {
                const std::size_t take = std::min(avail, n - done);
                std::memcpy(dst + done, buf_.data() + pos_, take);
                pos_ += take;
                if (pos_ == end_) {
                    pos_ = 0;
                    end_ = 0;
                }
                done += take;
                continue;
            }
            if (n - done >= buf_.size() / 2u) {
                std::size_t got = 0;
                const auto st = stream.read_some(dst + done, n - done, got, deadline, err_out);
                if (st == IoStatus::eof) {
                    return (allow_clean_eof && done == 0) ? IoStatus::eof : IoStatus::error;
                }
                if (st != IoStatus::ok) return st;
                done += got;
                continue;
            }
            std::size_t got = 0;
            const auto st = stream.read_some(buf_.data(), buf_.size(), got, deadline, err_out);
            if (st == IoStatus::eof) {
                return (allow_clean_eof && done == 0) ? IoStatus::eof : IoStatus::error;
            }
            if (st != IoStatus::ok) return st;
            pos_ = 0;
            end_ = got;
        }
        return IoStatus::ok;
    }

    std::vector<std::uint8_t> buf_;
    std::size_t pos_ = 0;
    std::size_t end_ = 0;
};

class IpcWorkerPool {
public:
    IpcWorkerPool(std::size_t core_threads, std::size_t max_threads,
                  std::chrono::milliseconds idle_ttl = std::chrono::seconds(30))
        : core_threads_(std::max<std::size_t>(1u, core_threads)),
          max_threads_(std::max(core_threads_, max_threads)),
          idle_ttl_(idle_ttl) {}

    ~IpcWorkerPool() noexcept {
        shutdown();
    }

    IpcWorkerPool(const IpcWorkerPool&) = delete;
    IpcWorkerPool& operator=(const IpcWorkerPool&) = delete;

    bool submit(std::function<void()> task) {
        reap_finished();
        std::lock_guard<std::mutex> lock(mu_);
        if (shutdown_) return false;
        tasks_.push_back(std::move(task));
        if (tasks_.size() > idle_workers_ && total_workers_ < max_threads_) {
            const std::uint64_t seq = ++next_seq_;
            try {
                workers_.emplace(seq, std::thread([this, seq] { worker_loop(seq); }));
                ++total_workers_;
            } catch (...) {
                if (total_workers_ == 0) {
                    tasks_.pop_back();
                    return false;
                }
            }
        }
        cv_.notify_one();
        return true;
    }

    void shutdown() noexcept {
        std::vector<std::thread> to_join;
        {
            std::lock_guard<std::mutex> lock(mu_);
            shutdown_ = true;
            cv_.notify_all();
            to_join.swap(finished_);
            for (auto& kv : workers_) {
                to_join.push_back(std::move(kv.second));
            }
            workers_.clear();
            total_workers_ = 0;
        }
        const auto self_id = std::this_thread::get_id();
        for (auto& t : to_join) {
            if (!t.joinable()) continue;
            if (t.get_id() == self_id) t.detach();
            else t.join();
        }
    }

private:
    void reap_finished() noexcept {
        std::vector<std::thread> finished;
        {
            std::lock_guard<std::mutex> lock(mu_);
            if (finished_.empty()) return;
            finished.swap(finished_);
        }
        const auto self_id = std::this_thread::get_id();
        for (auto& t : finished) {
            if (!t.joinable()) continue;
            if (t.get_id() == self_id) t.detach();
            else t.join();
        }
    }

    void retire_locked(std::uint64_t seq) noexcept {
        auto it = workers_.find(seq);
        if (it != workers_.end()) {
            finished_.push_back(std::move(it->second));
            workers_.erase(it);
            if (total_workers_ > 0) --total_workers_;
        }
    }

    void worker_loop(std::uint64_t seq) {
        for (;;) {
            std::function<void()> task;
            {
                std::unique_lock<std::mutex> lock(mu_);
                if (tasks_.empty()) {
                    if (shutdown_) {
                        retire_locked(seq);
                        return;
                    }
                    ++idle_workers_;
                    bool timed_out = false;
                    if (total_workers_ > core_threads_) {
                        timed_out = !cv_.wait_for(lock, idle_ttl_, [&] {
                            return shutdown_ || !tasks_.empty();
                        });
                    } else {
                        cv_.wait(lock, [&] {
                            return shutdown_ || !tasks_.empty();
                        });
                    }
                    --idle_workers_;
                    if (tasks_.empty()) {
                        if (shutdown_ || (timed_out && total_workers_ > core_threads_)) {
                            retire_locked(seq);
                            return;
                        }
                        continue;
                    }
                }
                task = std::move(tasks_.front());
                tasks_.pop_front();
            }
            try {
                task();
            } catch (...) {}
        }
    }

    std::size_t core_threads_;
    std::size_t max_threads_;
    std::chrono::milliseconds idle_ttl_;
    std::mutex mu_;
    std::condition_variable cv_;
    std::deque<std::function<void()>> tasks_;
    std::unordered_map<std::uint64_t, std::thread> workers_;
    std::vector<std::thread> finished_;
    std::uint64_t next_seq_ = 0;
    std::size_t total_workers_ = 0;
    std::size_t idle_workers_ = 0;
    bool shutdown_ = false;
};

inline Frame read_frame(IpcStream& stream, std::size_t max_payload,
                        std::optional<std::chrono::steady_clock::time_point> deadline,
                        bool* clean_eof = nullptr) {
    if (clean_eof) *clean_eof = false;
    std::array<std::uint8_t, kHeaderLen> hdr{};
    std::string err;
    const auto hst = stream.read_exact(hdr.data(), hdr.size(), deadline, &err);
    if (hst == IoStatus::eof) {
        if (clean_eof) *clean_eof = true;
        throw ModuleError(14, "IPC connection closed");
    }
    if (hst == IoStatus::timeout) throw ModuleError(4, "Deadline exceeded");
    if (hst != IoStatus::ok) throw ModuleError(14, err.empty() ? "IPC read header failed" : err);

    const std::uint32_t total_len = read_u32_be(hdr.data());
    if (total_len < 5u) {
        throw ModuleError(3, "Invalid IPC frame length " + std::to_string(total_len));
    }
    const std::size_t payload_len = static_cast<std::size_t>(total_len - 5u);
    if (payload_len > max_payload) {
        throw ModuleError(8, "IPC frame payload " + std::to_string(payload_len) +
                                 " exceeds limit " + std::to_string(max_payload));
    }
    Frame out;
    out.call_id = read_u32_be(hdr.data() + 4);
    out.kind = hdr[8];
    if (payload_len > 0) {
        std::size_t offset = 0;
        while (offset < payload_len) {
            const std::size_t chunk = std::min<std::size_t>(payload_len - offset, kReadChunkSize);
            const std::size_t need = offset + chunk;
            if (out.payload.capacity() < need) {
                const std::size_t doubled = out.payload.capacity() <= (payload_len / 2u)
                                                ? out.payload.capacity() * 2u
                                                : payload_len;
                out.payload.reserve(std::min(payload_len, std::max(need, doubled)));
            }
            out.payload.resize(need);
            const auto pst = stream.read_exact(out.payload.data() + offset, chunk, deadline, &err);
            if (pst == IoStatus::timeout) throw ModuleError(4, "Deadline exceeded");
            if (pst != IoStatus::ok) throw ModuleError(14, err.empty() ? "IPC read payload failed" : err);
            offset += chunk;
        }
    }
    return out;
}

inline void write_frame_blocking(IpcStream& stream, const Frame& frame, std::size_t max_payload,
                                 std::optional<std::chrono::steady_clock::time_point> deadline = std::nullopt) {
    const auto bytes = serialize_frame(frame, max_payload);
    std::string err;
    const auto st = stream.write_all(bytes.data(), bytes.size(), deadline, &err);
    if (st == IoStatus::timeout) throw ModuleError(4, "Deadline exceeded");
    if (st != IoStatus::ok) throw ModuleError(14, err.empty() ? "IPC write failed" : err);
}

inline std::optional<ModuleBytes> find_metadata_value(const IpcMetadata& md, const std::string& key) {
    for (const auto& entry : md) {
        if (entry.first == key) return entry.second;
    }
    return std::nullopt;
}

} // namespace ipc_detail

struct IpcClientOptions {
    IpcMetadata hello_metadata;
    std::chrono::milliseconds handshake_timeout{5000};
    std::size_t max_frame_payload = ipc_detail::kDefaultMaxFramePayload;
};

struct IpcHandshakeInfo {
    std::uint16_t version = ipc_detail::kProtocolVersion;
    std::uint16_t flags = 0;
    IpcMetadata metadata;
};

struct IpcHandshakeDecision {
    std::uint8_t status = 0;
    std::string message;
    IpcMetadata metadata;
};

struct IpcServerOptions {
    std::chrono::milliseconds handshake_timeout{5000};
    std::size_t max_frame_payload = ipc_detail::kDefaultMaxFramePayload;
    std::function<IpcHandshakeDecision(const IpcHandshakeInfo&)> handshake;
    std::size_t max_connections = 1024;
    std::size_t max_concurrent_calls = 1024;
    std::size_t worker_threads = 0; // 0 = auto (max(4, hardware_concurrency * 2))
};

class IpcClient;
class IpcProcess;
class IpcServer;

namespace ipc_detail {

struct ClientEvent {
    bool is_terminal = false;
    ModuleBytes data;
    std::optional<ModuleError> error;
    IpcMetadata trailers;
};

struct ClientState : std::enable_shared_from_this<ClientState> {
    struct CallState;
    struct CallController;

    ClientState(std::shared_ptr<IpcStream> s, std::size_t max_p, HelloAckPayload ack,
                BufferedFrameReader fr = BufferedFrameReader{})
        : stream(std::move(s)), max_payload(max_p), hello_ack(std::move(ack)), frame_reader(std::move(fr)) {}

    ~ClientState() noexcept {
        try { close(); } catch (...) {}
    }

    void start_threads() {
        try {
            writer = std::thread([this] {
                try { write_loop(); } catch (...) {}
            });
            reader = std::thread([this] {
                try { read_loop(); } catch (...) {}
            });
            timer = std::thread([this] {
                try { timer_loop(); } catch (...) {}
            });
        } catch (...) {
            close();
            throw;
        }
    }

    void enqueue_bytes(ModuleBytes bytes) {
        std::lock_guard<std::mutex> lock(mutex);
        if (!alive.load() || stop_writer) throw ModuleError(14, "IPC connection closed");
        write_queue_bytes += bytes.size();
        write_queue.push_back(std::move(bytes));
        write_cv.notify_one();
    }

    void enqueue_frame(const Frame& frame) {
        enqueue_bytes(serialize_frame(frame, max_payload));
    }

    void enqueue_frame_best_effort(const Frame& frame) noexcept {
        try {
            auto bytes = serialize_frame(frame, max_payload);
            std::lock_guard<std::mutex> lock(mutex);
            if (!alive.load() || stop_writer) return;
            write_queue_bytes += bytes.size();
            write_queue.push_back(std::move(bytes));
            write_cv.notify_one();
        } catch (...) {}
    }

    bool enqueue_message_bytes(ModuleBytes bytes, const CallState& call);

    void notify_write_space() noexcept {
        std::lock_guard<std::mutex> lock(mutex);
        write_space_cv.notify_all();
    }

    std::uint32_t allocate_id_locked() {
        for (std::uint32_t i = 0; i < 65536u; ++i) {
            std::uint32_t id = ++next_id;
            if (id == 0) id = ++next_id;
            auto it = calls.find(id);
            if (it == calls.end()) return id;
            if (it->second.expired()) {
                calls.erase(it);
                return id;
            }
        }
        throw ModuleError(8, "Exhausted active IPC call IDs");
    }

    void remove_call(std::uint32_t id) {
        std::lock_guard<std::mutex> lock(mutex);
        calls.erase(id);
    }

    void wake_timer() {
        std::lock_guard<std::mutex> lock(mutex);
        timer_cv.notify_one();
    }

    void fail_all(const ModuleError& err);
    void write_loop();
    void read_loop();
    void timer_loop();
    void close();

    std::shared_ptr<IpcStream> stream;
    std::size_t max_payload;
    HelloAckPayload hello_ack;
    BufferedFrameReader frame_reader;

    std::atomic_bool alive{true};
    std::atomic_bool draining{false};
    std::uint32_t next_id = 0;

    std::mutex mutex;
    std::condition_variable write_cv;
    std::condition_variable write_space_cv;
    std::condition_variable timer_cv;
    bool stop_writer = false;
    bool stop_timer = false;
    std::size_t write_queue_bytes = 0;
    std::deque<ModuleBytes> write_queue;
    std::unordered_map<std::uint32_t, std::weak_ptr<CallState>> calls;

    std::mutex close_mutex;
    bool closed_joined = false;
    std::thread reader;
    std::thread writer;
    std::thread timer;
};

struct ClientState::CallState : std::enable_shared_from_this<ClientState::CallState> {
    CallState(std::weak_ptr<ClientState> c,
              std::optional<std::chrono::steady_clock::time_point> dl,
              std::shared_ptr<ModuleCancellationToken> tok)
        : client(std::move(c)), deadline(dl), cancel_token(std::move(tok)) {}

    ~CallState() noexcept {
        unsubscribe_token();
    }

    bool is_send_aborted() const noexcept {
        return send_aborted.load(std::memory_order_acquire);
    }

    void unsubscribe_token() noexcept {
        std::uint64_t sub = 0;
        {
            std::lock_guard<std::mutex> lock(mutex);
            sub = cancel_sub_id;
            cancel_sub_id = 0;
        }
        if (sub != 0 && cancel_token) {
            cancel_token->unsubscribe_callback(sub);
        }
    }

    void deliver_message(ModuleBytes data) {
        std::lock_guard<std::mutex> lock(mutex);
        if (ended || req_closed) return;
        ClientEvent ev;
        ev.data = std::move(data);
        queue.push_back(std::move(ev));
        cv.notify_all();
    }

    void deliver_terminal(ClientState* cl, std::optional<ModuleError> err, IpcMetadata tr) {
        {
            std::lock_guard<std::mutex> lock(mutex);
            if (req_closed) return;
            req_closed = true;
            server_ended = true;
            send_aborted.store(true, std::memory_order_release);
            ClientEvent ev;
            ev.is_terminal = true;
            ev.error = std::move(err);
            ev.trailers = std::move(tr);
            queue.push_back(std::move(ev));
            cv.notify_all();
        }
        unsubscribe_token();
        if (cl != nullptr) cl->notify_write_space();
    }

    void cancel_with_client(ClientState* cl, std::int32_t code) {
        if (code < 1 || code > 16) code = 1;
        bool should_send = false;
        {
            std::lock_guard<std::mutex> lock(mutex);
            if (ended) return;
            ended = true;
            req_closed = true;
            send_aborted.store(true, std::memory_order_release);
            if (!term_error) {
                term_error.emplace(code, code == 4 ? "Deadline exceeded" : "Call cancelled");
            }
            should_send = !server_ended;
            cv.notify_all();
        }
        unsubscribe_token();
        if (cl != nullptr) {
            if (id != 0) {
                cl->remove_call(id);
                cl->wake_timer();
                cl->notify_write_space();
                if (should_send) {
                    cl->enqueue_frame_best_effort(encode_cancel(id, code));
                }
            } else {
                cl->notify_write_space();
            }
        }
    }

    void cancel(std::int32_t code) {
        auto cl = client.lock();
        cancel_with_client(cl.get(), code);
    }

    void close() {
        bool need_cancel = false;
        {
            std::lock_guard<std::mutex> lock(mutex);
            if (!ended && !closed) {
                closed = true;
                send_aborted.store(true, std::memory_order_release);
                need_cancel = true;
            }
        }
        if (need_cancel) cancel(1);
    }

    void send(const ModuleBytes& data) {
        std::lock_guard<std::mutex> direction(send_mutex);
        auto cl = client.lock();
        if (!cl) throw ModuleError(14, "IPC connection closed");
        auto check_send_state = [&] {
            std::lock_guard<std::mutex> lock(mutex);
            if (term_error) throw *term_error;
            if (ended || half_closed || req_closed) throw ModuleRequestClosedError();
            if (closed) throw ModuleError(1, "Call is closed");
        };
        check_send_state();
        auto bytes = serialize_frame_parts(id, kKindMessage, data.data(), data.size(), cl->max_payload);
        if (!cl->enqueue_message_bytes(std::move(bytes), *this)) {
            check_send_state();
            throw ModuleRequestClosedError();
        }
    }

    void half_close() {
        std::lock_guard<std::mutex> direction(send_mutex);
        auto cl = client.lock();
        if (!cl) throw ModuleError(14, "IPC connection closed");
        {
            std::lock_guard<std::mutex> lock(mutex);
            if (term_error) throw *term_error;
            if (closed) throw ModuleError(1, "Call is closed");
            if (half_closed || ended || req_closed) return;
            half_closed = true;
        }
        cl->enqueue_frame(Frame{id, kKindHalfClose, {}});
    }

    std::optional<ModuleBytes> receive() {
        std::lock_guard<std::mutex> direction(recv_mutex);
        std::unique_lock<std::mutex> lock(mutex);
        for (;;) {
            if (ended) {
                if (term_error) throw *term_error;
                return std::nullopt;
            }
            if (!queue.empty()) {
                auto ev = std::move(queue.front());
                queue.pop_front();
                if (!ev.is_terminal) {
                    return std::move(ev.data);
                }
                ended = true;
                trailers = std::move(ev.trailers);
                if (!term_error && ev.error) {
                    term_error = std::move(ev.error);
                }
                auto err = term_error;
                lock.unlock();
                unsubscribe_token();
                if (auto cl = client.lock()) cl->wake_timer();
                if (err) throw *err;
                return std::nullopt;
            }
            cv.wait(lock);
        }
    }

    IpcMetadata get_trailers() {
        std::lock_guard<std::mutex> lock(mutex);
        return trailers;
    }

    std::weak_ptr<ClientState> client;
    std::uint32_t id = 0;
    std::optional<std::chrono::steady_clock::time_point> deadline;
    std::shared_ptr<ModuleCancellationToken> cancel_token;

    std::mutex send_mutex;
    std::mutex recv_mutex;

    std::mutex mutex;
    std::condition_variable cv;
    std::deque<ClientEvent> queue;
    std::uint64_t cancel_sub_id = 0;
    std::atomic_bool send_aborted{false};
    bool half_closed = false;
    bool req_closed = false;
    bool server_ended = false;
    bool ended = false;
    bool closed = false;
    std::optional<ModuleError> term_error;
    IpcMetadata trailers;
};

struct ClientState::CallController {
    std::shared_ptr<ClientState> client;
    std::shared_ptr<CallState> state;

    CallController(std::shared_ptr<ClientState> c, std::shared_ptr<CallState> s)
        : client(std::move(c)), state(std::move(s)) {}

    ~CallController() noexcept {
        try {
            if (state) state->close();
        } catch (...) {}
    }
};

inline bool ClientState::enqueue_message_bytes(ModuleBytes bytes, const CallState& call) {
    std::unique_lock<std::mutex> lock(mutex);
    write_space_cv.wait(lock, [&] {
        return !alive.load() || stop_writer || call.is_send_aborted() ||
               write_queue.empty() || write_queue_bytes < kMaxOutboundQueueBytes;
    });
    if (call.is_send_aborted()) return false;
    if (!alive.load() || stop_writer) throw ModuleError(14, "IPC connection closed");
    write_queue_bytes += bytes.size();
    write_queue.push_back(std::move(bytes));
    write_cv.notify_one();
    return true;
}

inline void ClientState::fail_all(const ModuleError& err) {
    if (!alive.exchange(false)) return;
    std::vector<std::shared_ptr<CallState>> active;
    {
        std::lock_guard<std::mutex> lock(mutex);
        stop_writer = true;
        stop_timer = true;
        active.reserve(calls.size());
        for (auto& kv : calls) {
            if (auto c = kv.second.lock()) active.push_back(std::move(c));
        }
        calls.clear();
        write_cv.notify_all();
        write_space_cv.notify_all();
        timer_cv.notify_all();
    }
    for (auto& c : active) c->deliver_terminal(this, err, {});
}

inline void ClientState::write_loop() {
    std::vector<ModuleBytes> batch;
    batch.reserve(kMaxWriteBatchFrames);
    ModuleBytes scratch;
    scratch.reserve(kWriteCoalesceLimit);
    for (;;) {
        batch.clear();
        std::size_t total_bytes = 0;
        {
            std::unique_lock<std::mutex> lock(mutex);
            write_cv.wait(lock, [&] { return stop_writer || !write_queue.empty(); });
            if (write_queue.empty()) {
                write_space_cv.notify_all();
                return;
            }
            while (!write_queue.empty() && batch.size() < kMaxWriteBatchFrames) {
                const std::size_t next_sz = write_queue.front().size();
                if (!batch.empty() && total_bytes + next_sz > kMaxWriteBatchBytes) break;
                total_bytes += next_sz;
                write_queue_bytes -= next_sz;
                batch.push_back(std::move(write_queue.front()));
                write_queue.pop_front();
            }
            write_space_cv.notify_all();
        }
        std::string err;
        const auto st = stream->write_all_batch(batch, batch.size(), total_bytes, scratch, std::nullopt, &err);
        if (st != IoStatus::ok) {
            fail_all(ModuleError(14, err.empty() ? "IPC write failed" : err));
            stream->close();
            return;
        }
    }
}

inline void ClientState::read_loop() {
    for (;;) {
        bool clean_eof = false;
        Frame frame;
        try {
            frame = frame_reader.read_frame(*stream, max_payload, std::nullopt, &clean_eof);
        } catch (const ModuleError& err) {
            fail_all(err);
            stream->close();
            return;
        } catch (...) {
            fail_all(ModuleError(14, "IPC read failed"));
            stream->close();
            return;
        }
        if (frame.kind == kKindMessage) {
            std::shared_ptr<CallState> call;
            {
                std::lock_guard<std::mutex> lock(mutex);
                auto it = calls.find(frame.call_id);
                if (it != calls.end()) {
                    call = it->second.lock();
                    if (!call) calls.erase(it);
                }
            }
            if (call) call->deliver_message(std::move(frame.payload));
        } else if (frame.kind == kKindTerminal) {
            std::shared_ptr<CallState> call;
            {
                std::lock_guard<std::mutex> lock(mutex);
                auto it = calls.find(frame.call_id);
                if (it != calls.end()) {
                    call = it->second.lock();
                    calls.erase(it);
                }
            }
            if (call) {
                try {
                    auto term = decode_terminal(frame.payload);
                    if (term.code != 0) {
                        const std::int32_t clamped = term.code <= 16 ? static_cast<std::int32_t>(term.code) : 2;
                        call->deliver_terminal(
                            this,
                            decode_core_error(clamped, std::move(term.details)),
                            std::move(term.trailers));
                    } else {
                        call->deliver_terminal(this, std::nullopt, std::move(term.trailers));
                    }
                } catch (const ModuleError& err) {
                    call->deliver_terminal(this, err, {});
                }
            }
        } else if (frame.kind == kKindGoAway && frame.call_id == 0) {
            draining.store(true);
            try {
                auto ga = decode_go_away(frame.payload);
                if (ga.reason == kGoAwayForce) {
                    fail_all(ModuleError(14, ga.message.empty() ? "Server forced shutdown" : ga.message));
                    stream->close();
                    return;
                }
            } catch (const ModuleError&) {}
        }
    }
}

inline void ClientState::timer_loop() {
    for (;;) {
        std::vector<std::shared_ptr<CallState>> expired;
        {
            std::unique_lock<std::mutex> lock(mutex);
            if (stop_timer) return;
            std::optional<std::chrono::steady_clock::time_point> earliest;
            const auto now = std::chrono::steady_clock::now();
            for (auto it = calls.begin(); it != calls.end();) {
                auto c = it->second.lock();
                if (!c) {
                    it = calls.erase(it);
                    continue;
                }
                ++it;
                if (!c->deadline) continue;
                if (*c->deadline <= now) {
                    expired.push_back(std::move(c));
                } else if (!earliest || *c->deadline < *earliest) {
                    earliest = c->deadline;
                }
            }
            if (expired.empty()) {
                if (earliest) timer_cv.wait_until(lock, *earliest);
                else timer_cv.wait(lock);
                continue;
            }
        }
        for (auto& c : expired) c->cancel_with_client(this, 4);
    }
}

inline void ClientState::close() {
    fail_all(ModuleError(14, "IPC client closed"));
    if (stream) stream->close();
    std::lock_guard<std::mutex> lock(close_mutex);
    if (closed_joined) return;
    closed_joined = true;
    const auto self_id = std::this_thread::get_id();
    auto join_or_detach = [&](std::thread& t) {
        if (!t.joinable()) return;
        if (t.get_id() == self_id) t.detach();
        else t.join();
    };
    join_or_detach(reader);
    join_or_detach(writer);
    join_or_detach(timer);
}

} // namespace ipc_detail

class IpcCall {
public:
    void send(const ModuleBytes& bytes) const { require_ctrl()->state->send(bytes); }
    void half_close() const { require_ctrl()->state->half_close(); }
    std::optional<ModuleBytes> receive() const { return require_ctrl()->state->receive(); }
    std::future<void> send_async(ModuleBytes bytes) const {
        auto ctrl = require_ctrl();
        return std::async(std::launch::async, [call = IpcCall(std::move(ctrl)), bytes = std::move(bytes)] {
            call.send(bytes);
        });
    }
    std::future<std::optional<ModuleBytes>> receive_async() const {
        auto ctrl = require_ctrl();
        return std::async(std::launch::async, [call = IpcCall(std::move(ctrl))] {
            return call.receive();
        });
    }
    void cancel(std::int32_t code = 1) const {
        if (code < 1 || code > 16) throw std::invalid_argument("Invalid RPC cancellation status");
        require_ctrl()->state->cancel(code);
    }
    void close() const {
        if (ctrl_) ctrl_->state->close();
    }
    IpcMetadata trailers() const { return require_ctrl()->state->get_trailers(); }

private:
    friend class IpcClient;
    explicit IpcCall(std::shared_ptr<ipc_detail::ClientState::CallController> ctrl) : ctrl_(std::move(ctrl)) {}
    const std::shared_ptr<ipc_detail::ClientState::CallController>& require_ctrl() const {
        if (!ctrl_) throw ModuleError(1, "IPC call is moved-from or closed");
        return ctrl_;
    }
    std::shared_ptr<ipc_detail::ClientState::CallController> ctrl_;
};

class IpcClient {
public:
    static IpcClient connect(const std::string& endpoint, const IpcClientOptions& options = {}) {
        const auto deadline = ipc_detail::make_deadline(options.handshake_timeout);
        auto stream = ipc_detail::dial_endpoint(endpoint, deadline);
        return from_stream(std::move(stream), options, deadline);
    }

#ifndef _WIN32
    static IpcClient from_fd(int fd, const IpcClientOptions& options = {}) {
        return from_stream(ipc_detail::IpcStream::from_fd(fd), options,
                           ipc_detail::make_deadline(options.handshake_timeout));
    }
#endif

    static IpcProcess spawn(const std::string& executable,
                            const std::vector<std::string>& args = {},
                            const IpcClientOptions& options = {});

    bool is_alive() const { return state_ ? state_->alive.load() : false; }
    bool is_draining() const { return state_ ? state_->draining.load() : false; }
    IpcMetadata hello_metadata() const { return require_state()->hello_ack.metadata; }

    IpcCall open(const std::string& path, bool request_stream, bool response_stream,
                 const ModuleCallOptions& options = {}) const {
        auto st = require_state();
        if (path.empty() || path.front() != '/' || path.find('\0') != std::string::npos) {
            throw ModuleError(3, "Method path must start with '/' and contain no NUL bytes");
        }
        if (options.timeout && options.timeout->count() < 0) {
            throw std::invalid_argument("Negative call timeout");
        }
        if (options.timeout && options.timeout->count() == 0) {
            throw ModuleError(4, "Deadline exceeded");
        }
        if (options.cancelled && options.cancelled->is_cancelled()) {
            throw ModuleError(1, "Call cancelled");
        }
        if (!st->alive.load()) throw ModuleError(14, "IPC connection closed");
        if (st->draining.load()) throw ModuleError(14, "IPC server is draining");

        ipc_detail::OpenPayload open_payload;
        open_payload.request_stream = request_stream;
        open_payload.response_stream = response_stream;
        open_payload.has_shape = true;
        if (options.timeout) {
            open_payload.has_timeout = true;
            open_payload.timeout_ms = static_cast<std::uint64_t>(options.timeout->count());
        }
        open_payload.path = path;
        open_payload.metadata = options.metadata;

        // Pre-serialize with call_id 0 to verify max_frame_payload before mutating active calls.
        const auto probe_frame = ipc_detail::encode_open(0u, open_payload);
        auto wire_bytes = ipc_detail::serialize_frame(probe_frame, st->max_payload);

        std::optional<std::chrono::steady_clock::time_point> deadline;
        if (options.timeout) deadline = ipc_detail::make_deadline(*options.timeout);
        auto call = std::make_shared<ipc_detail::ClientState::CallState>(st, deadline, options.cancelled);

        std::uint32_t id = 0;
        {
            std::lock_guard<std::mutex> lock(st->mutex);
            if (!st->alive.load() || st->stop_writer) throw ModuleError(14, "IPC connection closed");
            if (st->draining.load()) throw ModuleError(14, "IPC server is draining");
            id = st->allocate_id_locked();
            call->id = id;
            // Patch call_id (bytes 4..7, BE) in the pre-serialized header.
            wire_bytes[4] = static_cast<std::uint8_t>((id >> 24) & 0xFFu);
            wire_bytes[5] = static_cast<std::uint8_t>((id >> 16) & 0xFFu);
            wire_bytes[6] = static_cast<std::uint8_t>((id >> 8) & 0xFFu);
            wire_bytes[7] = static_cast<std::uint8_t>(id & 0xFFu);
            st->calls.emplace(id, call);
            st->write_queue_bytes += wire_bytes.size();
            st->write_queue.push_back(std::move(wire_bytes));
            st->write_cv.notify_one();
            if (deadline) st->timer_cv.notify_one();
        }
        auto ctrl = std::make_shared<ipc_detail::ClientState::CallController>(st, call);

        if (options.cancelled) {
            std::weak_ptr<ipc_detail::ClientState::CallState> weak_call = call;
            const auto sub_id = options.cancelled->subscribe_callback([weak_call] {
                if (auto c = weak_call.lock()) c->cancel(1);
            });
            bool already_done = false;
            {
                std::lock_guard<std::mutex> lock(call->mutex);
                if (call->ended) already_done = true;
                else call->cancel_sub_id = sub_id;
            }
            if (already_done && sub_id != 0) options.cancelled->unsubscribe_callback(sub_id);
        }

        return IpcCall(std::move(ctrl));
    }

    ModuleBytes unary(const std::string& path, const ModuleBytes& request,
                      const ModuleCallOptions& options = {}) const {
        auto st = require_state();
        if (path.empty() || path.front() != '/' || path.find('\0') != std::string::npos) {
            throw ModuleError(3, "Method path must start with '/' and contain no NUL bytes");
        }
        if (options.timeout && options.timeout->count() < 0) {
            throw std::invalid_argument("Negative call timeout");
        }
        if (options.timeout && options.timeout->count() == 0) {
            throw ModuleError(4, "Deadline exceeded");
        }
        if (options.cancelled && options.cancelled->is_cancelled()) {
            throw ModuleError(1, "Call cancelled");
        }
        if (!st->alive.load()) throw ModuleError(14, "IPC connection closed");
        if (st->draining.load()) throw ModuleError(14, "IPC server is draining");
        if (request.size() > st->max_payload) {
            throw ModuleError(8, "IPC frame size " + std::to_string(request.size()) +
                                     " exceeds limit " + std::to_string(st->max_payload));
        }

        ipc_detail::OpenPayload open_payload;
        open_payload.request_stream = false;
        open_payload.response_stream = false;
        open_payload.has_shape = true;
        if (options.timeout) {
            open_payload.has_timeout = true;
            open_payload.timeout_ms = static_cast<std::uint64_t>(options.timeout->count());
        }
        open_payload.path = path;
        open_payload.metadata = options.metadata;

        const auto open_frame = ipc_detail::encode_open(0u, open_payload);
        if (open_frame.payload.size() > st->max_payload) {
            throw ModuleError(8, "IPC frame size " + std::to_string(open_frame.payload.size()) +
                                     " exceeds limit " + std::to_string(st->max_payload));
        }

        const std::size_t open_wire_len = ipc_detail::kHeaderLen + open_frame.payload.size();
        const std::size_t msg_wire_len = ipc_detail::kHeaderLen + request.size();
        const std::size_t hc_wire_len = ipc_detail::kHeaderLen;
        ModuleBytes wire_bytes;
        wire_bytes.reserve(open_wire_len + msg_wire_len + hc_wire_len);
        ipc_detail::append_frame_parts(wire_bytes, 0u, ipc_detail::kKindOpen,
                                       open_frame.payload.data(), open_frame.payload.size(), st->max_payload);
        ipc_detail::append_frame_parts(wire_bytes, 0u, ipc_detail::kKindMessage,
                                       request.data(), request.size(), st->max_payload);
        ipc_detail::append_frame_parts(wire_bytes, 0u, ipc_detail::kKindHalfClose,
                                       nullptr, 0u, st->max_payload);

        std::optional<std::chrono::steady_clock::time_point> deadline;
        if (options.timeout) deadline = ipc_detail::make_deadline(*options.timeout);

        std::shared_ptr<ipc_detail::ClientState::CallState> call;
        bool coalesced_enqueued = false;
        {
            std::lock_guard<std::mutex> lock(st->mutex);
            if (!st->alive.load() || st->stop_writer) throw ModuleError(14, "IPC connection closed");
            if (st->draining.load()) throw ModuleError(14, "IPC server is draining");
            if (st->write_queue.empty() || st->write_queue_bytes < ipc_detail::kMaxOutboundQueueBytes) {
                call = std::make_shared<ipc_detail::ClientState::CallState>(st, deadline, options.cancelled);
                const std::uint32_t id = st->allocate_id_locked();
                call->id = id;
                call->half_closed = true;
                ipc_detail::patch_frame_call_id(wire_bytes, 0u, id);
                ipc_detail::patch_frame_call_id(wire_bytes, open_wire_len, id);
                ipc_detail::patch_frame_call_id(wire_bytes, open_wire_len + msg_wire_len, id);
                st->calls.emplace(id, call);
                st->write_queue_bytes += wire_bytes.size();
                st->write_queue.push_back(std::move(wire_bytes));
                st->write_cv.notify_one();
                if (deadline) st->timer_cv.notify_one();
                coalesced_enqueued = true;
            }
        }

        if (coalesced_enqueued) {
            auto ctrl = std::make_shared<ipc_detail::ClientState::CallController>(st, call);
            if (options.cancelled) {
                std::weak_ptr<ipc_detail::ClientState::CallState> weak_call = call;
                const auto sub_id = options.cancelled->subscribe_callback([weak_call] {
                    if (auto c = weak_call.lock()) c->cancel(1);
                });
                bool already_done = false;
                {
                    std::lock_guard<std::mutex> lock(call->mutex);
                    if (call->ended) already_done = true;
                    else call->cancel_sub_id = sub_id;
                }
                if (already_done && sub_id != 0) options.cancelled->unsubscribe_callback(sub_id);
            }
            IpcCall ipc_call(std::move(ctrl));
            struct CloseGuard {
                IpcCall& c;
                ~CloseGuard() noexcept {
                    try { c.close(); } catch (...) {}
                }
            } close_guard{ipc_call};
            auto response = ipc_call.receive();
            if (!response) throw ModuleError(13, "Missing unary response");
            if (ipc_call.receive()) throw ModuleError(13, "Multiple unary responses");
            return std::move(*response);
        }

        // Backpressure fallback when outbound queue is already at capacity.
        auto fallback_call = open(path, false, false, options);
        struct CloseGuard {
            IpcCall& c;
            ~CloseGuard() noexcept {
                try { c.close(); } catch (...) {}
            }
        } close_guard{fallback_call};
        try {
            fallback_call.send(request);
            fallback_call.half_close();
        } catch (const ModuleRequestClosedError&) {
            // Surface server's immediate TERMINAL error from receive().
        }
        auto response = fallback_call.receive();
        if (!response) throw ModuleError(13, "Missing unary response");
        if (fallback_call.receive()) throw ModuleError(13, "Multiple unary responses");
        return std::move(*response);
    }

    std::future<ModuleBytes> unary_async(std::string path, ModuleBytes request,
                                         ModuleCallOptions options = {}) const {
        auto st = require_state();
        return std::async(std::launch::async,
                          [client = IpcClient(std::move(st)), path = std::move(path),
                           request = std::move(request), options = std::move(options)] {
                              return client.unary(path, request, options);
                          });
    }

    void close() const {
        if (state_) state_->close();
    }

private:
    friend class IpcProcess;
    explicit IpcClient(std::shared_ptr<ipc_detail::ClientState> state) : state_(std::move(state)) {}

    const std::shared_ptr<ipc_detail::ClientState>& require_state() const {
        if (!state_) throw ModuleError(14, "IPC client is moved-from or closed");
        return state_;
    }

    static IpcClient from_stream(std::shared_ptr<ipc_detail::IpcStream> stream,
                                 const IpcClientOptions& options,
                                 std::optional<std::chrono::steady_clock::time_point> deadline) {
        const std::size_t max_payload = ipc_detail::normalize_max_payload(options.max_frame_payload);
        const std::size_t hs_limit = std::min(max_payload, ipc_detail::kMaxHandshakePayload);
        try {
            const auto hello = ipc_detail::encode_hello(0u, options.hello_metadata);
            ipc_detail::write_frame_blocking(*stream, hello, hs_limit, deadline);
            ipc_detail::BufferedFrameReader frame_reader;
            bool clean_eof = false;
            const auto ack_frame = frame_reader.read_frame(*stream, hs_limit, deadline, &clean_eof);
            if (clean_eof) throw ModuleError(14, "IPC server closed before HELLO_ACK");
            if (ack_frame.call_id != 0 || ack_frame.kind != ipc_detail::kKindHelloAck) {
                throw ModuleError(13, "Unexpected handshake frame kind " + std::to_string(ack_frame.kind));
            }
            auto ack = ipc_detail::decode_hello_ack(ack_frame.payload);
            if (ack.version != ipc_detail::kProtocolVersion) {
                throw ModuleError(13, "Unsupported SIPC version " + std::to_string(ack.version));
            }
            if (ack.status != 0) {
                const std::string msg = ack.message.empty()
                                            ? "IPC handshake rejected (status=" + std::to_string(ack.status) + ")"
                                            : ack.message;
                throw ModuleError(7, msg);
            }
            auto state = std::make_shared<ipc_detail::ClientState>(
                std::move(stream), max_payload, std::move(ack), std::move(frame_reader));
            state->start_threads();
            return IpcClient(std::move(state));
        } catch (...) {
            if (stream) stream->close();
            throw;
        }
    }

    std::shared_ptr<ipc_detail::ClientState> state_;
};

class IpcProcess {
public:
    IpcProcess(const IpcProcess&) = delete;
    IpcProcess& operator=(const IpcProcess&) = delete;
    IpcProcess(IpcProcess&& other) noexcept
        : client_(std::move(other.client_)),
#ifdef _WIN32
          process_(other.process_)
#else
          pid_(other.pid_)
#endif
    {
#ifdef _WIN32
        other.process_ = nullptr;
#else
        other.pid_ = -1;
#endif
    }
    IpcProcess& operator=(IpcProcess&& other) noexcept {
        if (this != &other) {
            close();
            client_ = std::move(other.client_);
#ifdef _WIN32
            process_ = other.process_;
            other.process_ = nullptr;
#else
            pid_ = other.pid_;
            other.pid_ = -1;
#endif
        }
        return *this;
    }
    ~IpcProcess() noexcept { close(); }

    const IpcClient& client() const {
        if (!client_) throw ModuleError(14, "IPC process is closed");
        return *client_;
    }
    IpcClient& client() {
        if (!client_) throw ModuleError(14, "IPC process is closed");
        return *client_;
    }

    void close() noexcept {
        if (client_) {
            try { client_->close(); } catch (...) {}
            client_.reset();
        }
#ifdef _WIN32
        if (process_ != nullptr) {
            ipc_detail::terminate_child(process_);
            process_ = nullptr;
        }
#else
        if (pid_ > 0) {
            ipc_detail::terminate_child(pid_);
            pid_ = -1;
        }
#endif
    }

private:
    friend class IpcClient;
#ifdef _WIN32
    IpcProcess(IpcClient client, HANDLE process) : client_(std::move(client)), process_(process) {}
    std::optional<IpcClient> client_;
    HANDLE process_ = nullptr;
#else
    IpcProcess(IpcClient client, pid_t pid) : client_(std::move(client)), pid_(pid) {}
    std::optional<IpcClient> client_;
    pid_t pid_ = -1;
#endif
};

inline IpcProcess IpcClient::spawn(const std::string& executable,
                                   const std::vector<std::string>& args,
                                   const IpcClientOptions& options) {
    const auto deadline = ipc_detail::make_deadline(options.handshake_timeout);
    auto spawned = ipc_detail::spawn_child(executable, args, options.handshake_timeout);
    try {
        auto client = from_stream(std::move(spawned.stream), options, deadline);
#ifdef _WIN32
        return IpcProcess(std::move(client), spawned.process);
#else
        return IpcProcess(std::move(client), spawned.pid);
#endif
    } catch (...) {
#ifdef _WIN32
        ipc_detail::terminate_child(spawned.process);
#else
        ipc_detail::terminate_child(spawned.pid);
#endif
        throw;
    }
}

namespace ipc_detail {

template <typename Host, typename = void>
struct has_open_with_shape : std::false_type {};

template <typename Host>
struct has_open_with_shape<
    Host,
    std::void_t<decltype(std::declval<const Host&>().open(
        std::declval<const std::string&>(), false, false,
        std::declval<const ModuleCallOptions&>(), true))>> : std::true_type {};

template <typename Host>
auto open_module_call(const Host& host, const OpenPayload& open, const ModuleCallOptions& opts) {
    if constexpr (has_open_with_shape<Host>::value) {
        return host.open(open.path, open.request_stream, open.response_stream, opts, open.has_shape);
    } else {
        return host.open(open.path, open.request_stream, open.response_stream, opts);
    }
}

} // namespace ipc_detail

class IpcServerCall {
public:
    const std::string& path() const { return path_; }
    bool request_stream() const { return request_stream_; }
    bool response_stream() const { return response_stream_; }
    const IpcMetadata& metadata() const { return metadata_; }

    std::optional<ModuleBytes> metadata_value(const std::string& key) const {
        return ipc_detail::find_metadata_value(metadata_, key);
    }

    void set_trailer(const std::string& key, ModuleBytes value) {
        std::lock_guard<std::mutex> lock(mutex_);
        trailers_.emplace_back(key, std::move(value));
    }

    void set_trailer_text(const std::string& key, const std::string& value) {
        set_trailer(key, ModuleBytes(value.begin(), value.end()));
    }

    bool is_cancelled() const {
        return cancelled_.load(std::memory_order_acquire);
    }

    bool wait_cancelled(std::chrono::milliseconds timeout) const {
        if (timeout.count() <= 0) return cancelled_.load(std::memory_order_acquire);
        const auto dl = ipc_detail::make_deadline(timeout);
        std::unique_lock<std::mutex> lock(mutex_);
        if (!dl) return cancelled_.load(std::memory_order_acquire);
        return cv_.wait_until(lock, *dl, [&] { return cancelled_.load(std::memory_order_acquire); });
    }

    void wait_cancelled() const {
        std::unique_lock<std::mutex> lock(mutex_);
        cv_.wait(lock, [&] { return cancelled_.load(std::memory_order_acquire); });
    }

    std::optional<ModuleBytes> recv() {
        std::unique_lock<std::mutex> lock(mutex_);
        for (;;) {
            if (!queue_.empty()) {
                auto item = std::move(queue_.front());
                queue_.pop_front();
                if (item.is_half_close) return std::nullopt;
                return std::move(item.data);
            }
            if (cancel_error_) throw *cancel_error_;
            if (in_closed_) return std::nullopt;
            cv_.wait(lock);
        }
    }

    ModuleBytes recv_one() {
        auto first = recv();
        if (!first) throw ModuleError(3, "RPC requires one request");
        if (recv().has_value()) {
            record_error(ModuleError(3, "RPC accepts exactly one request"));
            throw ModuleError(3, "RPC accepts exactly one request");
        }
        return std::move(*first);
    }

    void send(const ModuleBytes& data) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (cancel_error_) throw *cancel_error_;
            if (enforce_shape_ && !response_stream_ && sent_count_ >= 1) {
                ModuleError err(13, "RPC produced more than one response");
                if (!cancel_error_) cancel_error_ = err;
                throw err;
            }
            ++sent_count_;
        }
        try {
            send_fn_(data);
        } catch (const ModuleError& err) {
            record_error(err);
            throw;
        }
    }

    std::optional<ModuleError> cancel_error() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return cancel_error_;
    }

    IpcMetadata trailers() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return trailers_;
    }

    std::size_t sent_count() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return sent_count_;
    }

private:
    friend class IpcServer;
    struct InboundItem {
        bool is_half_close = false;
        ModuleBytes data;
    };

    IpcServerCall(std::string path, bool req_stream, bool resp_stream, bool enforce_shape,
                  IpcMetadata metadata, std::function<void(const ModuleBytes&)> send_fn)
        : path_(std::move(path)),
          request_stream_(req_stream),
          response_stream_(resp_stream),
          enforce_shape_(enforce_shape),
          metadata_(std::move(metadata)),
          send_fn_(std::move(send_fn)) {}

    void set_abort_wakeup(std::function<void()> wakeup) {
        std::lock_guard<std::mutex> lock(mutex_);
        abort_wakeup_ = std::move(wakeup);
    }

    void set_cancel_callback(std::function<void(std::int32_t)> cb) {
        std::optional<ModuleError> immediate;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (cancel_error_) immediate = cancel_error_;
            else cancel_cb_ = std::move(cb);
        }
        if (immediate && cb) {
            try { cb(immediate->code()); } catch (...) {}
        }
    }

    void enqueue_message(ModuleBytes data) {
        bool too_many = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (in_closed_ || cancelled_.load(std::memory_order_acquire)) return;
            ++wire_recv_count_;
            if (enforce_shape_ && !request_stream_ && wire_recv_count_ > 1) {
                too_many = true;
            } else {
                queue_.push_back({false, std::move(data)});
                cv_.notify_all();
            }
        }
        if (too_many) cancel(3, "RPC accepts exactly one request");
    }

    void enqueue_half_close() {
        bool wrong_count = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (in_closed_ || cancelled_.load(std::memory_order_acquire)) return;
            in_closed_ = true;
            if (enforce_shape_ && !request_stream_ && wire_recv_count_ != 1) {
                wrong_count = true;
            } else {
                queue_.push_back({true, {}});
                cv_.notify_all();
            }
        }
        if (wrong_count) cancel(3, "RPC requires one request");
    }

    void record_error(const ModuleError& err) {
        std::function<void(std::int32_t)> cb;
        std::function<void()> wakeup;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (!cancel_error_) cancel_error_ = err;
            cancelled_.store(true, std::memory_order_release);
            in_closed_ = true;
            cb = cancel_cb_;
            wakeup = abort_wakeup_;
            cv_.notify_all();
        }
        if (wakeup) {
            try { wakeup(); } catch (...) {}
        }
        if (cb) {
            try { cb(err.code()); } catch (...) {}
        }
    }

    void cancel(std::int32_t code, const std::string& message = "") {
        if (code < 1 || code > 16) code = 1;
        const std::string msg = message.empty() ? (code == 4 ? "Deadline exceeded" : "Call cancelled") : message;
        record_error(ModuleError(code, msg, ipc_detail::encode_core_error(code, msg)));
    }

    std::string path_;
    bool request_stream_ = false;
    bool response_stream_ = false;
    bool enforce_shape_ = true;
    IpcMetadata metadata_;
    std::function<void(const ModuleBytes&)> send_fn_;

    mutable std::mutex mutex_;
    mutable std::condition_variable cv_;
    std::atomic_bool cancelled_{false};
    bool in_closed_ = false;
    std::size_t wire_recv_count_ = 0;
    std::size_t sent_count_ = 0;
    std::deque<InboundItem> queue_;
    std::optional<ModuleError> cancel_error_;
    std::function<void(std::int32_t)> cancel_cb_;
    std::function<void()> abort_wakeup_;
    IpcMetadata trailers_;
};

class IpcServer {
public:
    using Handler = std::function<void(IpcServerCall&)>;

    explicit IpcServer(IpcServerOptions options = {})
        : options_(std::move(options)),
          worker_pool_(resolve_core_workers(options_), resolve_max_workers(options_)) {
        options_.max_frame_payload = ipc_detail::normalize_max_payload(options_.max_frame_payload);
    }

    ~IpcServer() noexcept {
        try { stop(); } catch (...) {}
    }

    void register_method(const std::string& path, bool request_stream, bool response_stream, Handler handler) {
        if (path.empty() || path.front() != '/' || !handler) {
            throw std::invalid_argument("Invalid IPC method registration");
        }
        std::lock_guard<std::mutex> lock(mutex_);
        methods_[path] = MethodEntry{request_stream, response_stream, std::move(handler)};
    }

    template <typename Host = ModuleHost>
    void mount_module(Host host) {
        std::lock_guard<std::mutex> lock(mutex_);
        module_launcher_ = [host = std::move(host)](
                               const std::shared_ptr<ServerConn>& conn,
                               std::uint32_t call_id,
                               const std::shared_ptr<IpcServerCall>& call,
                               const ipc_detail::OpenPayload& open) {
            execute_module(conn, call_id, call, host, open);
        };
    }

    std::string listen(const std::string& endpoint) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (draining_.load()) throw ModuleError(14, "Server is draining");
        if (listener_) throw ModuleError(9, "Server is already listening");
        listener_ = ipc_detail::IpcListener::bind(endpoint);
        return listener_->canonical_endpoint();
    }

    void serve() {
        std::shared_ptr<ipc_detail::IpcListener> ln;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            ln = listener_;
        }
        if (!ln) throw ModuleError(9, "Server is not listening");
        for (;;) {
            std::shared_ptr<ipc_detail::IpcStream> stream;
            try {
                stream = ln->accept();
            } catch (...) {
                if (draining_.load() || forced_.load()) break;
                std::this_thread::sleep_for(std::chrono::milliseconds(20));
                continue;
            }
            if (!stream) break;
            if (draining_.load()) {
                stream->close();
                break;
            }
            spawn_conn(std::move(stream));
        }
        wait_all_conns();
    }

    void start() {
        std::lock_guard<std::mutex> accept_lock(accept_join_mutex_);
        std::lock_guard<std::mutex> lock(mutex_);
        if (!listener_) throw ModuleError(9, "Server is not listening");
        if (accept_thread_.joinable()) throw ModuleError(9, "Server already started");
        accept_thread_ = std::thread([this] {
            try { serve(); } catch (...) {}
        });
    }

    void serve_child() {
        std::string raw;
#ifdef _WIN32
        const DWORD needed = GetEnvironmentVariableW(L"SYNURANG_IPC", nullptr, 0);
        if (needed > 1) {
            std::wstring wraw(needed, L'\0');
            const DWORD got = GetEnvironmentVariableW(L"SYNURANG_IPC", &wraw[0], needed);
            if (got > 0 && got < needed) {
                wraw.resize(got);
                raw = ipc_detail::wide_to_utf8(wraw);
            }
        }
#else
        const char* env = std::getenv(ipc_detail::kEnvVarIpc);
        if (env != nullptr) {
            raw.assign(env);
        }
#endif
        if (raw.empty()) {
            throw ModuleError(9, "SYNURANG_IPC is not set");
        }
        std::shared_ptr<ipc_detail::IpcStream> stream;
        auto parse_fd = [](const std::string& s) -> std::optional<int> {
            if (s.empty()) return std::nullopt;
            for (char c : s) {
                if (c < '0' || c > '9') return std::nullopt;
            }
            errno = 0;
            char* end = nullptr;
            const long v = std::strtol(s.c_str(), &end, 10);
            if (errno == ERANGE || end != s.c_str() + s.size() || v < 0 || v > std::numeric_limits<int>::max()) {
                return std::nullopt;
            }
            return static_cast<int>(v);
        };
        std::optional<int> fd;
        if (ipc_detail::starts_with(raw, "fd:")) {
            fd = parse_fd(raw.substr(3));
            if (!fd) throw ModuleError(3, "Invalid SYNURANG_IPC fd: " + raw);
        } else {
            fd = parse_fd(raw);
        }
        if (fd) {
#ifdef _WIN32
            throw ModuleError(12, "Inherited FD IPC is not supported on Windows");
#else
            stream = ipc_detail::IpcStream::from_fd(*fd);
#endif
        } else {
            stream = ipc_detail::dial_endpoint(raw, ipc_detail::make_deadline(options_.handshake_timeout));
        }

        {
            std::lock_guard<std::mutex> lock(mutex_);
            ++active_conn_threads_;
        }
        struct ActiveGuard {
            IpcServer* srv;
            ~ActiveGuard() noexcept {
                std::lock_guard<std::mutex> lock(srv->mutex_);
                --srv->active_conn_threads_;
                srv->conns_cv_.notify_all();
            }
        } active_guard{this};

        serve_stream(std::move(stream));
    }

    void graceful_stop(std::chrono::milliseconds timeout = std::chrono::seconds(5)) {
        std::shared_ptr<ipc_detail::IpcListener> ln;
        std::vector<std::shared_ptr<ipc_detail::IpcStream>> pending;
        std::vector<std::shared_ptr<ServerConn>> conns;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            draining_.store(true);
            ln = listener_;
            pending.reserve(pending_streams_.size());
            for (const auto& kv : pending_streams_) pending.push_back(kv.second);
            conns.reserve(conns_.size());
            for (const auto& kv : conns_) conns.push_back(kv.second);
        }
        if (ln) ln->close();
        for (const auto& s : pending) s->close();
        for (const auto& c : conns) c->begin_drain(false);
        const auto deadline = ipc_detail::make_deadline(timeout);
        bool timed_out = false;
        {
            std::unique_lock<std::mutex> lock(mutex_);
            if (deadline) {
                timed_out = !conns_cv_.wait_until(lock, *deadline, [&] { return active_conn_threads_ == 0; });
            } else {
                timed_out = (active_conn_threads_ != 0);
            }
        }
        if (timed_out) {
            stop();
            return;
        }
        join_accept_thread();
        join_finished_conns();
        worker_pool_.shutdown();
    }

    void stop() {
        std::shared_ptr<ipc_detail::IpcListener> ln;
        std::vector<std::shared_ptr<ipc_detail::IpcStream>> pending;
        std::vector<std::shared_ptr<ServerConn>> conns;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            draining_.store(true);
            forced_.store(true);
            ln = listener_;
            pending.reserve(pending_streams_.size());
            for (const auto& kv : pending_streams_) pending.push_back(kv.second);
            conns.reserve(conns_.size());
            for (const auto& kv : conns_) conns.push_back(kv.second);
        }
        if (ln) ln->close();
        for (const auto& s : pending) s->close();
        for (const auto& c : conns) c->begin_drain(true);
        join_accept_thread();
        wait_all_conns();
        worker_pool_.shutdown();
    }

private:
    static std::size_t resolve_core_workers(const IpcServerOptions& opts) noexcept {
        if (opts.worker_threads > 0) return opts.worker_threads;
        const std::size_t hc = static_cast<std::size_t>(std::thread::hardware_concurrency());
        return std::max<std::size_t>(4u, hc * 2u);
    }

    static std::size_t resolve_max_workers(const IpcServerOptions& opts) noexcept {
        const std::size_t core = resolve_core_workers(opts);
        const std::size_t per_conn = opts.max_concurrent_calls > 0 ? opts.max_concurrent_calls : 1024u;
        const std::size_t conns = opts.max_connections > 0 ? opts.max_connections : 1024u;
        const std::size_t cap = 4096u;
        const std::size_t product = (per_conn > cap / conns) ? cap : (per_conn * conns);
        const std::size_t with_feeders = (per_conn > (cap - 8u) / 2u) ? cap : (per_conn * 2u + 8u);
        return std::max(core, std::min<std::size_t>(std::max(product, with_feeders), cap));
    }
    struct MethodEntry {
        bool request_stream = false;
        bool response_stream = false;
        Handler handler;
    };

    struct ServerConn;
    using ModuleLauncher = std::function<void(const std::shared_ptr<ServerConn>&,
                                              std::uint32_t,
                                              const std::shared_ptr<IpcServerCall>&,
                                              const ipc_detail::OpenPayload&)>;

    struct ServerConn : std::enable_shared_from_this<ServerConn> {
        ServerConn(IpcServer* srv, std::shared_ptr<ipc_detail::IpcStream> s)
            : server(srv), stream(std::move(s)) {}

        ~ServerConn() noexcept {
            try {
                if (stream) stream->close();
                stop_timer_and_join();
                wait_inflight_workers();
                stop_writer_and_join();
            } catch (...) {}
        }

        void start_io_threads() {
            try {
                writer = std::thread([this] {
                    try { write_loop(); } catch (...) {}
                });
                timer = std::thread([this] {
                    try { timer_loop(); } catch (...) {}
                });
            } catch (...) {
                if (stream) stream->close();
                stop_timer_and_join();
                stop_writer_and_join();
                throw;
            }
        }

        void stop_timer_and_join() {
            {
                std::lock_guard<std::mutex> lock(calls_mutex);
                stop_timer = true;
                timer_cv.notify_all();
            }
            if (timer.joinable()) {
                if (timer.get_id() == std::this_thread::get_id()) timer.detach();
                else timer.join();
            }
        }

        void stop_writer_and_join() {
            {
                std::lock_guard<std::mutex> lock(write_mutex);
                stop_writer = true;
                write_cv.notify_all();
                write_space_cv.notify_all();
                write_drained_cv.notify_all();
            }
            if (writer.joinable()) {
                if (writer.get_id() == std::this_thread::get_id()) writer.detach();
                else writer.join();
            }
        }

        void acquire_inflight_worker() noexcept {
            std::lock_guard<std::mutex> lock(worker_mutex);
            ++inflight_workers;
        }

        void release_inflight_worker() noexcept {
            std::lock_guard<std::mutex> lock(worker_mutex);
            if (inflight_workers > 0) --inflight_workers;
            if (inflight_workers == 0) workers_done_cv.notify_all();
        }

        void wait_inflight_workers() noexcept {
            std::unique_lock<std::mutex> lock(worker_mutex);
            workers_done_cv.wait(lock, [&] { return inflight_workers == 0; });
        }

        void notify_write_space() noexcept {
            std::lock_guard<std::mutex> lock(write_mutex);
            write_space_cv.notify_all();
        }

        void enqueue_control_bytes(ModuleBytes bytes) {
            std::lock_guard<std::mutex> lock(write_mutex);
            if (writer_stopped || stop_writer) return;
            write_queue_bytes += bytes.size();
            write_queue.push_back(std::move(bytes));
            write_cv.notify_one();
        }

        void enqueue_control_frame(const ipc_detail::Frame& frame) noexcept {
            try {
                enqueue_control_bytes(ipc_detail::serialize_frame(frame, server->options_.max_frame_payload));
            } catch (...) {}
        }

        void enqueue_message(std::uint32_t call_id, const ModuleBytes& data,
                             const std::shared_ptr<IpcServerCall>& call) {
            auto bytes = ipc_detail::serialize_frame_parts(
                call_id, ipc_detail::kKindMessage, data.data(), data.size(),
                server->options_.max_frame_payload);
            std::unique_lock<std::mutex> lock(write_mutex);
            write_space_cv.wait(lock, [&] {
                return writer_stopped || stop_writer || (call && call->is_cancelled()) ||
                       write_queue.empty() || write_queue_bytes < ipc_detail::kMaxOutboundQueueBytes;
            });
            if (call && call->is_cancelled()) {
                if (auto err = call->cancel_error()) throw *err;
                throw ModuleError(1, "Call cancelled");
            }
            if (writer_stopped || stop_writer) {
                throw ModuleError(14, "IPC connection closed");
            }
            write_queue_bytes += bytes.size();
            write_queue.push_back(std::move(bytes));
            write_cv.notify_one();
        }

        void send_terminal_raw(std::uint32_t call_id, std::uint8_t code,
                               const ModuleBytes& details, const IpcMetadata& trailers = {}) noexcept {
            try {
                const auto frame = ipc_detail::encode_terminal(call_id, code, details, trailers);
                auto bytes = ipc_detail::serialize_frame(frame, server->options_.max_frame_payload);
                enqueue_control_bytes(std::move(bytes));
                return;
            } catch (const ModuleError& err) {
                if (err.code() == 8 || err.code() == 3 || err.code() == 13) {
                    try {
                        const std::uint8_t fallback_code = code != 0 ? code : static_cast<std::uint8_t>(8);
                        const auto fallback_details = ipc_detail::encode_core_error(
                            fallback_code, "Terminal frame exceeds max payload");
                        const auto fallback = ipc_detail::encode_terminal(
                            call_id, fallback_code, fallback_details, {});
                        auto bytes = ipc_detail::serialize_frame(fallback, server->options_.max_frame_payload);
                        enqueue_control_bytes(std::move(bytes));
                    } catch (...) {}
                }
            } catch (...) {}
        }

        void send_terminal(std::uint32_t call_id, std::int32_t code,
                           const std::string& message, const IpcMetadata& trailers = {}) noexcept {
            if (code == 0) {
                send_terminal_raw(call_id, 0u, {}, trailers);
                return;
            }
            const std::uint8_t wire_code = ipc_detail::clamp_error_code(code);
            const auto details = ipc_detail::encode_core_error(wire_code, message);
            send_terminal_raw(call_id, wire_code, details, trailers);
        }

        void write_loop() {
            std::vector<ModuleBytes> batch;
            batch.reserve(ipc_detail::kMaxWriteBatchFrames);
            ModuleBytes scratch;
            scratch.reserve(ipc_detail::kWriteCoalesceLimit);
            for (;;) {
                batch.clear();
                std::size_t total_bytes = 0;
                {
                    std::unique_lock<std::mutex> lock(write_mutex);
                    writing = false;
                    if (write_queue.empty()) {
                        write_drained_cv.notify_all();
                    }
                    write_cv.wait(lock, [&] { return stop_writer || !write_queue.empty(); });
                    if (write_queue.empty()) {
                        writer_stopped = true;
                        write_drained_cv.notify_all();
                        write_space_cv.notify_all();
                        return;
                    }
                    while (!write_queue.empty() && batch.size() < ipc_detail::kMaxWriteBatchFrames) {
                        const std::size_t next_sz = write_queue.front().size();
                        if (!batch.empty() && total_bytes + next_sz > ipc_detail::kMaxWriteBatchBytes) break;
                        total_bytes += next_sz;
                        write_queue_bytes -= next_sz;
                        batch.push_back(std::move(write_queue.front()));
                        write_queue.pop_front();
                    }
                    writing = true;
                    write_space_cv.notify_all();
                }
                std::string err;
                const auto st = stream->write_all_batch(batch, batch.size(), total_bytes, scratch, std::nullopt, &err);
                if (st != ipc_detail::IoStatus::ok) {
                    std::lock_guard<std::mutex> lock(write_mutex);
                    writing = false;
                    writer_stopped = true;
                    write_queue.clear();
                    write_queue_bytes = 0;
                    write_drained_cv.notify_all();
                    write_space_cv.notify_all();
                    return;
                }
            }
        }

        void timer_loop() {
            for (;;) {
                std::vector<std::shared_ptr<IpcServerCall>> expired;
                {
                    std::unique_lock<std::mutex> lock(calls_mutex);
                    if (stop_timer) return;
                    std::optional<std::chrono::steady_clock::time_point> earliest;
                    const auto now = std::chrono::steady_clock::now();
                    for (auto it = call_deadlines.begin(); it != call_deadlines.end();) {
                        auto cit = calls.find(it->first);
                        if (cit == calls.end()) {
                            it = call_deadlines.erase(it);
                            continue;
                        }
                        if (it->second <= now) {
                            expired.push_back(cit->second);
                            it = call_deadlines.erase(it);
                        } else {
                            if (!earliest || it->second < *earliest) earliest = it->second;
                            ++it;
                        }
                    }
                    if (expired.empty()) {
                        if (earliest) timer_cv.wait_until(lock, *earliest);
                        else timer_cv.wait(lock);
                        continue;
                    }
                }
                for (auto& c : expired) {
                    c->cancel(4, "Deadline exceeded");
                }
            }
        }

        void begin_drain(bool force) {
            bool send_ga = false;
            bool close_now = false;
            std::vector<std::shared_ptr<IpcServerCall>> active;
            {
                std::lock_guard<std::mutex> lock(calls_mutex);
                const bool already = draining;
                draining = true;
                send_ga = !already || force;
                if (force) {
                    for (auto& kv : calls) active.push_back(std::move(kv.second));
                    calls.clear();
                    call_deadlines.clear();
                    close_now = true;
                } else if (calls.empty()) {
                    close_now = true;
                }
            }
            if (send_ga) {
                try {
                    const std::uint8_t reason = force ? ipc_detail::kGoAwayForce : ipc_detail::kGoAwayDrain;
                    enqueue_control_frame(ipc_detail::encode_go_away(reason, "Server shutting down"));
                } catch (...) {}
            }
            if (force) {
                for (auto& c : active) c->cancel(14, "Server shutting down");
                // Allow writer a tiny opportunity to flush GOAWAY before closing.
                wait_write_drain(std::chrono::milliseconds(50));
                stream->close();
            } else if (close_now) {
                wait_write_drain(std::chrono::milliseconds(200));
                stream->close();
            }
        }

        void wait_write_drain(std::chrono::milliseconds timeout) {
            const auto dl = ipc_detail::make_deadline(timeout);
            std::unique_lock<std::mutex> lock(write_mutex);
            auto pred = [&] { return writer_stopped || (write_queue.empty() && !writing); };
            if (dl) {
                write_drained_cv.wait_until(lock, *dl, pred);
            } else {
                write_drained_cv.wait(lock, pred);
            }
        }

        void finish_call(std::uint32_t call_id) {
            bool close_now = false;
            {
                std::lock_guard<std::mutex> lock(calls_mutex);
                calls.erase(call_id);
                call_deadlines.erase(call_id);
                if (draining && calls.empty()) close_now = true;
            }
            if (close_now) {
                wait_write_drain(std::chrono::milliseconds(200));
                stream->close();
            }
        }

        IpcServer* server = nullptr;
        std::shared_ptr<ipc_detail::IpcStream> stream;

        std::mutex write_mutex;
        std::condition_variable write_cv;
        std::condition_variable write_drained_cv;
        std::condition_variable write_space_cv;
        std::deque<ModuleBytes> write_queue;
        std::size_t write_queue_bytes = 0;
        bool writing = false;
        bool stop_writer = false;
        bool writer_stopped = false;
        std::thread writer;

        std::mutex calls_mutex;
        std::condition_variable timer_cv;
        std::unordered_map<std::uint32_t, std::shared_ptr<IpcServerCall>> calls;
        std::unordered_map<std::uint32_t, std::chrono::steady_clock::time_point> call_deadlines;
        bool draining = false;
        bool stop_timer = false;
        std::thread timer;

        std::mutex worker_mutex;
        std::condition_variable workers_done_cv;
        std::size_t inflight_workers = 0;
    };

    void join_accept_thread() {
        std::lock_guard<std::mutex> lock(accept_join_mutex_);
        if (accept_thread_.joinable()) {
            if (accept_thread_.get_id() == std::this_thread::get_id()) accept_thread_.detach();
            else accept_thread_.join();
        }
    }

    void reap_finished_conns() {
        std::vector<std::thread> finished;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            finished.swap(finished_conn_threads_);
        }
        for (auto& t : finished) {
            if (!t.joinable()) continue;
            if (t.get_id() == std::this_thread::get_id()) t.detach();
            else t.join();
        }
    }

    void spawn_conn(std::shared_ptr<ipc_detail::IpcStream> stream) {
        reap_finished_conns();
        std::lock_guard<std::mutex> lock(mutex_);
        if (draining_.load() || forced_.load() ||
            (options_.max_connections > 0 && active_conn_threads_ >= options_.max_connections)) {
            stream->close();
            return;
        }
        const std::uint64_t seq = ++next_conn_seq_;
        ++active_conn_threads_;
        auto stream_copy = stream;
        try {
            conn_threads_.emplace(seq, std::thread([this, seq, s = std::move(stream)]() mutable {
                try { serve_stream(std::move(s)); } catch (...) {}
                std::lock_guard<std::mutex> l(mutex_);
                auto it = conn_threads_.find(seq);
                if (it != conn_threads_.end()) {
                    finished_conn_threads_.push_back(std::move(it->second));
                    conn_threads_.erase(it);
                }
                --active_conn_threads_;
                conns_cv_.notify_all();
            }));
        } catch (...) {
            --active_conn_threads_;
            conns_cv_.notify_all();
            if (stream_copy) stream_copy->close();
        }
    }

    void join_finished_conns() {
        std::vector<std::thread> threads;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            threads.swap(finished_conn_threads_);
            for (auto& kv : conn_threads_) {
                threads.push_back(std::move(kv.second));
            }
            conn_threads_.clear();
        }
        for (auto& t : threads) {
            if (!t.joinable()) continue;
            if (t.get_id() == std::this_thread::get_id()) t.detach();
            else t.join();
        }
    }

    void wait_all_conns() {
        {
            std::unique_lock<std::mutex> lock(mutex_);
            conns_cv_.wait(lock, [&] { return active_conn_threads_ == 0; });
        }
        join_finished_conns();
    }

    void serve_stream(std::shared_ptr<ipc_detail::IpcStream> stream) {
        const std::size_t max_payload = options_.max_frame_payload;
        const std::size_t hs_limit = std::min(max_payload, ipc_detail::kMaxHandshakePayload);
        const auto hs_deadline = ipc_detail::make_deadline(options_.handshake_timeout);

        ipc_detail::IpcStream* raw_stream = stream.get();
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (draining_.load() || forced_.load()) {
                stream->close();
                return;
            }
            pending_streams_.emplace(raw_stream, stream);
        }
        bool pending_registered = true;
        struct PendingGuard {
            IpcServer* srv;
            ipc_detail::IpcStream* key;
            bool* active;
            ~PendingGuard() noexcept {
                if (*active) {
                    std::lock_guard<std::mutex> lock(srv->mutex_);
                    srv->pending_streams_.erase(key);
                }
            }
        } pending_guard{this, raw_stream, &pending_registered};

        ipc_detail::BufferedFrameReader frame_reader;
        try {
            bool clean_eof = false;
            const auto hello_frame = frame_reader.read_frame(*stream, hs_limit, hs_deadline, &clean_eof);
            if (clean_eof || hello_frame.call_id != 0 || hello_frame.kind != ipc_detail::kKindHello) {
                stream->close();
                return;
            }
            const auto hello = ipc_detail::decode_hello(hello_frame.payload);
            IpcHandshakeDecision decision;
            if (hello.version != ipc_detail::kProtocolVersion) {
                decision.status = 1;
                decision.message = "Unsupported SIPC version " + std::to_string(hello.version);
            } else if (options_.handshake) {
                decision = options_.handshake(IpcHandshakeInfo{hello.version, hello.flags, hello.metadata});
            }
            const auto ack = ipc_detail::encode_hello_ack(decision.status, decision.message, decision.metadata);
            ipc_detail::write_frame_blocking(*stream, ack, hs_limit, hs_deadline);
            if (decision.status != 0) {
                stream->close();
                return;
            }
        } catch (...) {
            stream->close();
            return;
        }

        auto conn = std::make_shared<ServerConn>(this, std::move(stream));
        bool already_forced = false;
        bool already_draining = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            pending_streams_.erase(raw_stream);
            pending_registered = false;
            already_forced = forced_.load();
            already_draining = draining_.load();
            conns_.emplace(conn.get(), conn);
        }

        struct ConnCleanupGuard {
            IpcServer* srv;
            std::shared_ptr<ServerConn> conn;
            ~ConnCleanupGuard() noexcept {
                try {
                    std::vector<std::shared_ptr<IpcServerCall>> remaining;
                    {
                        std::lock_guard<std::mutex> lock(conn->calls_mutex);
                        for (auto& kv : conn->calls) remaining.push_back(std::move(kv.second));
                        conn->calls.clear();
                        conn->call_deadlines.clear();
                    }
                    for (auto& c : remaining) {
                        try { c->cancel(14, "IPC connection closed"); } catch (...) {}
                    }
                    if (conn->stream) conn->stream->close();
                    conn->stop_timer_and_join();
                    conn->wait_inflight_workers();
                    conn->stop_writer_and_join();
                } catch (...) {}
                std::lock_guard<std::mutex> lock(srv->mutex_);
                srv->conns_.erase(conn.get());
            }
        } cleanup_guard{this, conn};

        conn->start_io_threads();
        if (already_forced) {
            conn->begin_drain(true);
            return;
        }
        if (already_draining) {
            conn->begin_drain(false);
            return;
        }

        for (;;) {
            ipc_detail::Frame frame;
            try {
                frame = frame_reader.read_frame(*conn->stream, max_payload, std::nullopt);
            } catch (...) {
                break;
            }
            if (frame.kind == ipc_detail::kKindOpen) {
                handle_open(conn, frame.call_id, frame.payload);
            } else if (frame.kind == ipc_detail::kKindMessage) {
                std::shared_ptr<IpcServerCall> call;
                {
                    std::lock_guard<std::mutex> lock(conn->calls_mutex);
                    auto it = conn->calls.find(frame.call_id);
                    if (it != conn->calls.end()) call = it->second;
                }
                if (call) call->enqueue_message(std::move(frame.payload));
            } else if (frame.kind == ipc_detail::kKindHalfClose) {
                std::shared_ptr<IpcServerCall> call;
                {
                    std::lock_guard<std::mutex> lock(conn->calls_mutex);
                    auto it = conn->calls.find(frame.call_id);
                    if (it != conn->calls.end()) call = it->second;
                }
                if (call) call->enqueue_half_close();
            } else if (frame.kind == ipc_detail::kKindCancel) {
                std::shared_ptr<IpcServerCall> call;
                {
                    std::lock_guard<std::mutex> lock(conn->calls_mutex);
                    auto it = conn->calls.find(frame.call_id);
                    if (it != conn->calls.end()) call = it->second;
                }
                if (call) call->cancel(ipc_detail::decode_cancel(frame.payload));
            }
        }
    }

    void handle_open(const std::shared_ptr<ServerConn>& conn, std::uint32_t call_id, const ModuleBytes& payload) {
        if (call_id == 0) return;
        {
            std::lock_guard<std::mutex> lock(conn->calls_mutex);
            if (conn->draining || draining_.load()) {
                conn->send_terminal(call_id, 14, "Server is draining");
                return;
            }
        }
        ipc_detail::OpenPayload open;
        try {
            open = ipc_detail::decode_open(payload);
        } catch (const ModuleError& err) {
            conn->send_terminal(call_id, 3, err.what());
            return;
        }
        if (open.path.empty() || open.path.front() != '/' || open.path.find('\0') != std::string::npos) {
            conn->send_terminal(call_id, 3, "Invalid RPC method path");
            return;
        }

        std::optional<MethodEntry> method;
        ModuleLauncher launcher;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            auto it = methods_.find(open.path);
            if (it != methods_.end()) method = it->second;
            else if (module_launcher_) launcher = module_launcher_;
        }

        if (!method && !launcher) {
            conn->send_terminal(call_id, 12, "Unknown RPC method");
            return;
        }
        if (method && open.has_shape &&
            (open.request_stream != method->request_stream || open.response_stream != method->response_stream)) {
            conn->send_terminal(call_id, 3, "RPC cardinality does not match the service");
            return;
        }
        if (open.has_timeout && open.timeout_ms == 0) {
            conn->send_terminal(call_id, 4, "Deadline exceeded");
            return;
        }

        const bool enforce_shape = method.has_value() || open.has_shape;
        const bool req_stream = method ? method->request_stream : open.request_stream;
        const bool resp_stream = method ? method->response_stream : open.response_stream;

        std::weak_ptr<ServerConn> weak_conn = conn;
        auto call_holder = std::make_shared<std::weak_ptr<IpcServerCall>>();
        auto send_fn = [weak_conn, call_id, call_holder](const ModuleBytes& data) {
            auto c = weak_conn.lock();
            if (!c) throw ModuleError(14, "IPC connection closed");
            c->enqueue_message(call_id, data, call_holder->lock());
        };
        std::shared_ptr<IpcServerCall> call(new IpcServerCall(open.path, req_stream, resp_stream, enforce_shape,
                                                              open.metadata, std::move(send_fn)));
        *call_holder = call;
        call->set_abort_wakeup([weak_conn] {
            if (auto c = weak_conn.lock()) c->notify_write_space();
        });

        std::optional<std::chrono::steady_clock::time_point> deadline;
        if (open.has_timeout) {
            const auto max_ms = static_cast<std::uint64_t>(
                std::chrono::duration_cast<std::chrono::milliseconds>(ipc_detail::kMaxDeadlineOffset).count());
            const auto clamped_ms = std::min<std::uint64_t>(open.timeout_ms, max_ms);
            deadline = ipc_detail::make_deadline(std::chrono::milliseconds(static_cast<std::int64_t>(clamped_ms)));
        }

        {
            std::lock_guard<std::mutex> lock(conn->calls_mutex);
            if (conn->draining || draining_.load()) {
                conn->send_terminal(call_id, 14, "Server is draining");
                return;
            }
            if (options_.max_concurrent_calls > 0 && conn->calls.size() >= options_.max_concurrent_calls) {
                conn->send_terminal(call_id, 8, "Too many concurrent calls");
                return;
            }
            if (conn->calls.find(call_id) != conn->calls.end()) {
                conn->send_terminal(call_id, 3, "Duplicate call_id");
                return;
            }
            conn->calls.emplace(call_id, call);
            if (method && deadline) {
                conn->call_deadlines.emplace(call_id, *deadline);
                conn->timer_cv.notify_one();
            }
        }

        conn->acquire_inflight_worker();
        bool submitted = false;
        try {
            if (method) {
                submitted = worker_pool_.submit([conn, call_id, call, m = *method]() mutable {
                    ServerConn* raw_conn = conn.get();
                    struct InflightGuard {
                        ServerConn* c;
                        ~InflightGuard() noexcept { c->release_inflight_worker(); }
                    } ig{raw_conn};
                    auto local_conn = std::move(conn);
                    try {
                        execute_handler(local_conn, call_id, call, m.handler);
                    } catch (...) {}
                    local_conn.reset();
                });
            } else {
                submitted = worker_pool_.submit([conn, call_id, call, launcher = std::move(launcher),
                                                 open = std::move(open)]() mutable {
                    ServerConn* raw_conn = conn.get();
                    struct InflightGuard {
                        ServerConn* c;
                        ~InflightGuard() noexcept { c->release_inflight_worker(); }
                    } ig{raw_conn};
                    auto local_conn = std::move(conn);
                    try {
                        launcher(local_conn, call_id, call, open);
                    } catch (...) {}
                    local_conn.reset();
                });
            }
        } catch (...) {
            submitted = false;
        }
        if (!submitted) {
            conn->release_inflight_worker();
            conn->send_terminal(call_id, 8, "Failed to start call worker task");
            conn->finish_call(call_id);
        }
    }

    static void execute_handler(const std::shared_ptr<ServerConn>& conn, std::uint32_t call_id,
                                const std::shared_ptr<IpcServerCall>& call, const Handler& handler) {
        struct FinishGuard {
            const std::shared_ptr<ServerConn>& c;
            std::uint32_t id;
            ~FinishGuard() noexcept {
                try { c->finish_call(id); } catch (...) {}
            }
        } finish_guard{conn, call_id};

        std::optional<ModuleError> outcome;
        try {
            handler(*call);
        } catch (const ModuleError& err) {
            outcome = err;
        } catch (const std::exception& ex) {
            outcome = ModuleError(13, ex.what(), ipc_detail::encode_core_error(13, ex.what()));
        } catch (...) {
            outcome = ModuleError(13, "Unknown handler exception",
                                  ipc_detail::encode_core_error(13, "Unknown handler exception"));
        }

        // Critical invariant: recorded cancel/timeout/protocol error always wins over normal return.
        if (auto recorded = call->cancel_error()) {
            outcome = recorded;
        } else if (!outcome && !call->response_stream() && call->sent_count() != 1) {
            outcome = ModuleError(13, "RPC completed without a response",
                                  ipc_detail::encode_core_error(13, "RPC completed without a response"));
        }

        const auto trailers = call->trailers();
        if (outcome) {
            const std::uint8_t wire_code = ipc_detail::clamp_error_code(outcome->code());
            const auto details = outcome->details().empty()
                                     ? ipc_detail::encode_core_error(wire_code, outcome->what())
                                     : outcome->details();
            conn->send_terminal_raw(call_id, wire_code, details, trailers);
        } else {
            conn->send_terminal_raw(call_id, 0u, {}, trailers);
        }
    }

    template <typename Host>
    static void execute_module(const std::shared_ptr<ServerConn>& conn, std::uint32_t call_id,
                               const std::shared_ptr<IpcServerCall>& call, const Host& host,
                               const ipc_detail::OpenPayload& open) {
        struct FinishGuard {
            const std::shared_ptr<ServerConn>& c;
            std::uint32_t id;
            ~FinishGuard() noexcept {
                try { c->finish_call(id); } catch (...) {}
            }
        } finish_guard{conn, call_id};

        using CallType = decltype(ipc_detail::open_module_call(host, open, ModuleCallOptions{}));

        struct CancelRelay {
            std::mutex mu;
            std::optional<CallType> target;
            std::optional<std::int32_t> pending_code;
            bool closed = false;

            void trigger(std::int32_t code) {
                const std::int32_t clamped = (code >= 1 && code <= 16) ? code : 1;
                std::optional<CallType> call_ref;
                {
                    std::lock_guard<std::mutex> lock(mu);
                    if (closed) return;
                    if (!pending_code) pending_code = clamped;
                    if (target) call_ref = target;
                }
                if (call_ref) {
                    try { call_ref->cancel(clamped); } catch (...) {}
                }
            }

            void attach(const CallType& mc) {
                std::optional<std::int32_t> code;
                {
                    std::lock_guard<std::mutex> lock(mu);
                    if (closed) return;
                    target = mc;
                    code = pending_code;
                }
                if (code) {
                    try { mc.cancel(*code); } catch (...) {}
                }
            }

            void detach() {
                std::lock_guard<std::mutex> lock(mu);
                closed = true;
                target.reset();
            }
        };

        std::optional<ModuleError> outcome;
        auto relay = std::make_shared<CancelRelay>();
        call->set_cancel_callback([relay](std::int32_t code) { relay->trigger(code); });

        std::optional<CallType> mod_call;
        if (auto pre_err = call->cancel_error()) {
            outcome = pre_err;
        } else {
            try {
                ModuleCallOptions opts;
                opts.metadata = open.metadata;
                if (open.has_timeout) {
                    const auto max_ms = static_cast<std::uint64_t>(
                        std::chrono::duration_cast<std::chrono::milliseconds>(ipc_detail::kMaxDeadlineOffset).count());
                    const auto clamped = std::min<std::uint64_t>(open.timeout_ms, max_ms);
                    opts.timeout = std::chrono::milliseconds(static_cast<std::int64_t>(clamped));
                }
                mod_call = ipc_detail::open_module_call(host, open, opts);
            } catch (const ModuleError& err) {
                outcome = err;
            } catch (const std::exception& ex) {
                outcome = ModuleError(13, ex.what(), ipc_detail::encode_core_error(13, ex.what()));
            } catch (...) {
                outcome = ModuleError(13, "Unknown module open exception",
                                      ipc_detail::encode_core_error(13, "Unknown module open exception"));
            }
        }

        if (mod_call) {
            relay->attach(*mod_call);
            struct FeederSync {
                std::atomic_bool stop{false};
                std::mutex mu;
                std::condition_variable cv;
                bool done = false;
                void mark_done() noexcept {
                    std::lock_guard<std::mutex> l(mu);
                    done = true;
                    cv.notify_all();
                }
                void wait() noexcept {
                    std::unique_lock<std::mutex> l(mu);
                    cv.wait(l, [&] { return done; });
                }
            };
            auto feeder_sync = std::make_shared<FeederSync>();
            bool feeder_started = false;
            try {
                feeder_started = conn->server->worker_pool_.submit([call, mc = *mod_call, feeder_sync]() mutable {
                    struct DoneGuard {
                        std::shared_ptr<FeederSync> s;
                        ~DoneGuard() noexcept { s->mark_done(); }
                    } dg{feeder_sync};
                    try {
                        while (!feeder_sync->stop.load(std::memory_order_acquire)) {
                            auto item = call->recv();
                            if (feeder_sync->stop.load(std::memory_order_acquire)) break;
                            if (!item) {
                                mc.half_close();
                                break;
                            }
                            mc.send(*item);
                        }
                    } catch (const ModuleRequestClosedError&) {
                    } catch (const ModuleError&) {
                    } catch (...) {}
                });
            } catch (...) {
                feeder_started = false;
            }
            if (!feeder_started) {
                relay->detach();
                try { mod_call->close(); } catch (...) {}
                outcome = ModuleError(8, "Failed to start module feeder task",
                                      ipc_detail::encode_core_error(8, "Failed to start module feeder task"));
            }

            if (feeder_started) {
                try {
                    while (auto resp = mod_call->receive()) {
                        conn->enqueue_message(call_id, *resp, call);
                    }
                } catch (const ModuleError& err) {
                    outcome = err;
                } catch (const std::exception& ex) {
                    outcome = ModuleError(13, ex.what(), ipc_detail::encode_core_error(13, ex.what()));
                } catch (...) {
                    outcome = ModuleError(13, "Unknown module bridge exception",
                                          ipc_detail::encode_core_error(13, "Unknown module bridge exception"));
                }

                // Preserve any client/protocol cancel error BEFORE waking the feeder.
                if (auto pre_cancel = call->cancel_error()) {
                    outcome = pre_cancel;
                }
                relay->detach();
                feeder_sync->stop.store(true, std::memory_order_release);
                call->cancel(1); // Wake feeder if blocked waiting on client input.
                try { mod_call->close(); } catch (...) {}
                feeder_sync->wait();
            }
        } else {
            relay->detach();
        }

        if (outcome) {
            const std::uint8_t wire_code = ipc_detail::clamp_error_code(outcome->code());
            const auto details = outcome->details().empty()
                                     ? ipc_detail::encode_core_error(wire_code, outcome->what())
                                     : outcome->details();
            conn->send_terminal_raw(call_id, wire_code, details);
        } else {
            conn->send_terminal_raw(call_id, 0u, {});
        }
    }

    IpcServerOptions options_;
    ipc_detail::IpcWorkerPool worker_pool_;
    std::mutex accept_join_mutex_;
    std::mutex mutex_;
    std::condition_variable conns_cv_;
    std::unordered_map<std::string, MethodEntry> methods_;
    ModuleLauncher module_launcher_;
    std::shared_ptr<ipc_detail::IpcListener> listener_;
    std::unordered_map<ipc_detail::IpcStream*, std::shared_ptr<ipc_detail::IpcStream>> pending_streams_;
    std::unordered_map<ServerConn*, std::shared_ptr<ServerConn>> conns_;
    std::uint64_t next_conn_seq_ = 0;
    std::unordered_map<std::uint64_t, std::thread> conn_threads_;
    std::vector<std::thread> finished_conn_threads_;
    std::size_t active_conn_threads_ = 0;
    std::thread accept_thread_;
    std::atomic_bool draining_{false};
    std::atomic_bool forced_{false};
};

} // namespace synurang

#endif // SYNURANG_IPC_HOST_HPP_
