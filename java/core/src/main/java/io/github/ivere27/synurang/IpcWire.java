package io.github.ivere27.synurang;

import java.io.ByteArrayOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CharsetDecoder;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * Zero-dependency SIPC v1 wire codec (Java 8 compatible).
 */
final class IpcWire {
    static final String ENV_VAR_IPC = "SYNURANG_IPC";

    static final int PROTOCOL_VERSION = 1;
    static final int MAX_FRAME_PAYLOAD = 16 * 1024 * 1024;
    static final int DEFAULT_MAX_FRAME_PAYLOAD = MAX_FRAME_PAYLOAD;
    static final int MIN_MAX_FRAME_PAYLOAD = 1024;
    static final int MAX_HANDSHAKE_PAYLOAD = 64 * 1024;
    static final int HEADER_LEN = 9;
    static final int IO_BUFFER_SIZE = 64 * 1024;
    static final int WRITE_BATCH_MAX_FRAMES = 64;
    static final int WRITE_BATCH_MAX_BYTES = 256 * 1024;
    private static final int READ_CHUNK_SIZE = 64 * 1024;

    static final byte KIND_HELLO = 0x01;
    static final byte KIND_HELLO_ACK = 0x02;
    static final byte KIND_OPEN = 0x03;
    static final byte KIND_MESSAGE = 0x04;
    static final byte KIND_HALF_CLOSE = 0x05;
    static final byte KIND_CANCEL = 0x06;
    static final byte KIND_TERMINAL = 0x07;
    static final byte KIND_GOAWAY = 0x08;

    static final byte OPEN_FLAG_REQUEST_STREAM = 1 << 0;
    static final byte OPEN_FLAG_RESPONSE_STREAM = 1 << 1;
    static final byte OPEN_FLAG_HAS_SHAPE = 1 << 2;

    static final byte GOAWAY_DRAIN = 0;
    static final byte GOAWAY_FORCE = 1;

    static final long NO_DEADLINE_TIMEOUT_MS = -1L; // 0xFFFF_FFFF_FFFF_FFFF

    private static final byte[] MAGIC = new byte[]{'S', 'I', 'P', 'C'};
    private static final byte[] EMPTY_BYTES = new byte[0];

    private IpcWire() {}

    static int validateMaxPayload(int maxPayload) {
        if (maxPayload < MIN_MAX_FRAME_PAYLOAD || maxPayload > MAX_FRAME_PAYLOAD) {
            throw new IllegalArgumentException(
                    "maxFramePayload must be between " + MIN_MAX_FRAME_PAYLOAD
                            + " and " + MAX_FRAME_PAYLOAD + ", got " + maxPayload);
        }
        return maxPayload;
    }

    static long durationToPositiveMillis(Duration timeout) {
        if (timeout == null || timeout.isZero() || timeout.isNegative()) {
            return 0L;
        }
        try {
            long seconds = timeout.getSeconds();
            int nanos = timeout.getNano();
            long extraMs = nanos == 0 ? 0L : 1L + (nanos - 1L) / 1_000_000L;
            return Math.addExact(Math.multiplyExact(seconds, 1000L), extraMs);
        } catch (ArithmeticException overflow) {
            return Long.MAX_VALUE;
        }
    }

    static long encodeTimeoutMs(Duration timeout) {
        if (timeout == null) {
            return NO_DEADLINE_TIMEOUT_MS;
        }
        if (timeout.isNegative()) {
            throw new IllegalArgumentException("Negative timeout");
        }
        if (timeout.isZero()) {
            return 0L;
        }
        return durationToPositiveMillis(timeout);
    }

    static FfiError decodeTerminalError(int grpcCode, byte[] details) {
        String message = null;
        int appCode = 0;
        if (details != null && details.length > 0) {
            int index = 0;
            while (index < details.length) {
                long[] tag = readVarint(details, index);
                if (tag == null || tag[0] == 0) break;
                index = (int) tag[1];
                int field = (int) (tag[0] >>> 3);
                int wire = (int) (tag[0] & 0x07);
                if (field == 1 && wire == 0) {
                    long[] val = readVarint(details, index);
                    if (val == null) break;
                    appCode = (int) val[0];
                    index = (int) val[1];
                } else if (field == 2 && wire == 2) {
                    long[] lenRes = readVarint(details, index);
                    if (lenRes == null) break;
                    long lenU = lenRes[0];
                    index = (int) lenRes[1];
                    if (lenU < 0 || lenU > (long) (details.length - index)) break;
                    int len = (int) lenU;
                    try {
                        message = decodeUtf8(details, index, len);
                    } catch (FfiError ignored) {
                        message = null;
                    }
                    index += len;
                } else if (field == 3 && wire == 0) {
                    long[] val = readVarint(details, index);
                    if (val == null) break;
                    index = (int) val[1];
                } else {
                    index = skipField(details, index, wire);
                }
            }
        }
        if (message == null || message.isEmpty()) {
            if (grpcCode == 1) message = "Call cancelled";
            else if (grpcCode == 4) message = "Deadline exceeded";
            else message = "RPC failed (" + grpcCode + ")";
        }
        return new FfiError(message, appCode, grpcCode, details, null);
    }

    private static long[] readVarint(byte[] data, int index) {
        long value = 0;
        int shift = 0;
        while (index < data.length && shift < 64) {
            int b = data[index++] & 0xff;
            value |= (long) (b & 0x7f) << shift;
            if ((b & 0x80) == 0) {
                return new long[]{value, index};
            }
            shift += 7;
        }
        return null;
    }

    private static int skipField(byte[] data, int index, int wireType) {
        switch (wireType) {
            case 0: {
                long[] v = readVarint(data, index);
                return v == null ? data.length : (int) v[1];
            }
            case 1:
                return data.length - index < 8 ? data.length : index + 8;
            case 2: {
                long[] v = readVarint(data, index);
                if (v == null) return data.length;
                long lenU = v[0];
                int nextBase = (int) v[1];
                if (lenU < 0 || lenU > (long) (data.length - nextBase)) return data.length;
                return nextBase + (int) lenU;
            }
            case 5:
                return data.length - index < 4 ? data.length : index + 4;
            default:
                return data.length;
        }
    }

    static String decodeUtf8(byte[] buf, int offset, int length) throws FfiError {
        CharsetDecoder decoder = StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT);
        try {
            return decoder.decode(ByteBuffer.wrap(buf, offset, length)).toString();
        } catch (CharacterCodingException e) {
            throw new FfiError("Invalid UTF-8 in SIPC frame", 0, 13);
        }
    }

    static void putU16(ByteArrayOutputStream out, int value) {
        out.write((value >>> 8) & 0xff);
        out.write(value & 0xff);
    }

    static void putU32(ByteArrayOutputStream out, int value) {
        out.write((value >>> 24) & 0xff);
        out.write((value >>> 16) & 0xff);
        out.write((value >>> 8) & 0xff);
        out.write(value & 0xff);
    }

    static void putU64(ByteArrayOutputStream out, long value) {
        for (int shift = 56; shift >= 0; shift -= 8) {
            out.write((int) ((value >>> shift) & 0xff));
        }
    }

    static int readU16(byte[] buf, int offset) {
        return ((buf[offset] & 0xff) << 8) | (buf[offset + 1] & 0xff);
    }

    static long readU32Unsigned(byte[] buf, int offset) {
        return ((long) (buf[offset] & 0xff) << 24)
                | ((long) (buf[offset + 1] & 0xff) << 16)
                | ((long) (buf[offset + 2] & 0xff) << 8)
                | (long) (buf[offset + 3] & 0xff);
    }

    static int readI32BE(byte[] buf, int offset) {
        return ((buf[offset] & 0xff) << 24)
                | ((buf[offset + 1] & 0xff) << 16)
                | ((buf[offset + 2] & 0xff) << 8)
                | (buf[offset + 3] & 0xff);
    }

    static long readI64BE(byte[] buf, int offset) {
        long value = 0;
        for (int i = 0; i < 8; i++) {
            value = (value << 8) | (buf[offset + i] & 0xffL);
        }
        return value;
    }

    static void appendMetadata(ByteArrayOutputStream out, List<IpcMetadataEntry> metadata) throws FfiError {
        if (metadata == null || metadata.isEmpty()) {
            return;
        }
        if (metadata.size() > 0xffff) {
            throw new FfiError("Metadata entry count exceeds u16", 0, 3);
        }
        putU16(out, metadata.size());
        for (IpcMetadataEntry entry : metadata) {
            if (entry == null) {
                throw new FfiError("Metadata entry must not be null", 0, 3);
            }
            byte[] keyBytes = entry.getKey().getBytes(StandardCharsets.UTF_8);
            if (keyBytes.length > 0xffff) {
                throw new FfiError("Metadata key exceeds u16", 0, 3);
            }
            byte[] valBytes = entry.getValue();
            putU16(out, keyBytes.length);
            out.write(keyBytes, 0, keyBytes.length);
            putU32(out, valBytes.length);
            out.write(valBytes, 0, valBytes.length);
        }
    }

    static List<IpcMetadataEntry> decodeMetadata(byte[] buf, int[] posRef) throws FfiError {
        int pos = posRef[0];
        if (pos == buf.length) {
            return Collections.emptyList();
        }
        if (buf.length - pos < 2) {
            throw new FfiError("Truncated metadata count", 0, 13);
        }
        int count = readU16(buf, pos);
        pos += 2;
        if (count == 0) {
            posRef[0] = pos;
            return Collections.emptyList();
        }
        List<IpcMetadataEntry> out = new ArrayList<>(Math.min(count, 64));
        for (int i = 0; i < count; i++) {
            if (buf.length - pos < 2) {
                throw new FfiError("Truncated metadata key length", 0, 13);
            }
            int klen = readU16(buf, pos);
            pos += 2;
            if (buf.length - pos < klen + 4) {
                throw new FfiError("Truncated metadata entry", 0, 13);
            }
            String key = decodeUtf8(buf, pos, klen);
            pos += klen;
            long vlenU = readU32Unsigned(buf, pos);
            pos += 4;
            if (vlenU > buf.length - pos) {
                throw new FfiError("Truncated metadata value", 0, 13);
            }
            int vlen = (int) vlenU;
            byte[] val = new byte[vlen];
            System.arraycopy(buf, pos, val, 0, vlen);
            pos += vlen;
            out.add(new IpcMetadataEntry(key, val));
        }
        posRef[0] = pos;
        return Collections.unmodifiableList(out);
    }

    static byte[] encodeHelloFrame(int flags, List<IpcMetadataEntry> metadata, int maxPayload) throws FfiError {
        ByteArrayOutputStream out = new ByteArrayOutputStream(32);
        out.write(MAGIC, 0, MAGIC.length);
        putU16(out, PROTOCOL_VERSION);
        putU16(out, flags);
        appendMetadata(out, metadata);
        return encodeFrameBytes(0, KIND_HELLO, out.toByteArray(), maxPayload);
    }

    static HelloPayload decodeHello(byte[] buf) throws FfiError {
        if (buf.length < 8) {
            throw new FfiError("Truncated HELLO frame", 0, 13);
        }
        if (buf[0] != MAGIC[0] || buf[1] != MAGIC[1] || buf[2] != MAGIC[2] || buf[3] != MAGIC[3]) {
            throw new FfiError("Invalid SIPC magic", 0, 13);
        }
        int version = readU16(buf, 4);
        int flags = readU16(buf, 6);
        int[] pos = new int[]{8};
        List<IpcMetadataEntry> md = decodeMetadata(buf, pos);
        return new HelloPayload(version, flags, md);
    }

    static byte[] encodeHelloAckFrame(int status, String message, List<IpcMetadataEntry> metadata, int maxPayload) throws FfiError {
        byte[] msgBytes = (message == null ? "" : message).getBytes(StandardCharsets.UTF_8);
        if (msgBytes.length > 0xffff) {
            throw new FfiError("HELLO_ACK message exceeds u16", 0, 3);
        }
        ByteArrayOutputStream out = new ByteArrayOutputStream(16 + msgBytes.length);
        putU16(out, PROTOCOL_VERSION);
        out.write(status & 0xff);
        putU16(out, msgBytes.length);
        out.write(msgBytes, 0, msgBytes.length);
        appendMetadata(out, metadata);
        return encodeFrameBytes(0, KIND_HELLO_ACK, out.toByteArray(), maxPayload);
    }

    static HelloAckPayload decodeHelloAck(byte[] buf) throws FfiError {
        if (buf.length < 5) {
            throw new FfiError("Truncated HELLO_ACK frame", 0, 13);
        }
        int version = readU16(buf, 0);
        int status = buf[2] & 0xff;
        int mlen = readU16(buf, 3);
        if (buf.length < 5 + mlen) {
            throw new FfiError("Truncated HELLO_ACK message", 0, 13);
        }
        String msg = decodeUtf8(buf, 5, mlen);
        int[] pos = new int[]{5 + mlen};
        List<IpcMetadataEntry> md = decodeMetadata(buf, pos);
        return new HelloAckPayload(version, status, msg, md);
    }

    static byte[] encodeOpenFrame(
            int callId,
            boolean requestStream,
            boolean responseStream,
            boolean hasShape,
            long timeoutMs,
            String path,
            List<IpcMetadataEntry> metadata,
            int maxPayload) throws FfiError {
        byte[] pathBytes = path.getBytes(StandardCharsets.UTF_8);
        if (pathBytes.length > 0xffff) {
            throw new FfiError("Method path exceeds u16", 0, 3);
        }
        int flags = 0;
        if (requestStream) flags |= OPEN_FLAG_REQUEST_STREAM;
        if (responseStream) flags |= OPEN_FLAG_RESPONSE_STREAM;
        if (hasShape) flags |= OPEN_FLAG_HAS_SHAPE;

        ByteArrayOutputStream out = new ByteArrayOutputStream(16 + pathBytes.length);
        out.write(flags);
        putU64(out, timeoutMs);
        putU16(out, pathBytes.length);
        out.write(pathBytes, 0, pathBytes.length);
        appendMetadata(out, metadata);
        return encodeFrameBytes(callId, KIND_OPEN, out.toByteArray(), maxPayload);
    }

    static OpenPayload decodeOpen(byte[] buf) throws FfiError {
        if (buf.length < 11) {
            throw new FfiError("Truncated OPEN frame", 0, 13);
        }
        int flags = buf[0] & 0xff;
        long timeoutRaw = readI64BE(buf, 1);
        int plen = readU16(buf, 9);
        if (buf.length < 11 + plen) {
            throw new FfiError("Truncated OPEN path", 0, 13);
        }
        String path = decodeUtf8(buf, 11, plen);
        int[] pos = new int[]{11 + plen};
        List<IpcMetadataEntry> md = decodeMetadata(buf, pos);
        return new OpenPayload(
                (flags & OPEN_FLAG_REQUEST_STREAM) != 0,
                (flags & OPEN_FLAG_RESPONSE_STREAM) != 0,
                (flags & OPEN_FLAG_HAS_SHAPE) != 0,
                timeoutRaw != NO_DEADLINE_TIMEOUT_MS,
                timeoutRaw,
                path,
                md);
    }

    static byte[] encodeMessageFrame(int callId, byte[] payload, int maxPayload) throws FfiError {
        return encodeFrameBytes(callId, KIND_MESSAGE, payload == null ? EMPTY_BYTES : payload, maxPayload);
    }

    static byte[] encodeHalfCloseFrame(int callId, int maxPayload) throws FfiError {
        return encodeFrameBytes(callId, KIND_HALF_CLOSE, EMPTY_BYTES, maxPayload);
    }

    static byte[] encodeCancelFrame(int callId, int code, int maxPayload) throws FfiError {
        int c = (code >= 1 && code <= 16) ? code : 1;
        return encodeFrameBytes(callId, KIND_CANCEL, new byte[]{(byte) c}, maxPayload);
    }

    static int decodeCancel(byte[] buf) {
        if (buf.length > 0) {
            int code = buf[0] & 0xff;
            if (code >= 1 && code <= 16) {
                return code;
            }
        }
        return 1;
    }

    static byte[] encodeTerminalFrame(
            int callId,
            int code,
            byte[] details,
            List<IpcMetadataEntry> trailers,
            int maxPayload) throws FfiError {
        int wireCode = code == 0 ? 0 : ((code >= 1 && code <= 16) ? code : 2);
        byte[] d = details == null ? EMPTY_BYTES : details;
        ByteArrayOutputStream out = new ByteArrayOutputStream(8 + d.length);
        out.write(wireCode & 0xff);
        putU32(out, d.length);
        out.write(d, 0, d.length);
        appendMetadata(out, trailers);
        return encodeFrameBytes(callId, KIND_TERMINAL, out.toByteArray(), maxPayload);
    }

    static TerminalPayload decodeTerminal(byte[] buf) throws FfiError {
        if (buf.length < 5) {
            throw new FfiError("Truncated TERMINAL frame", 0, 13);
        }
        int rawCode = buf[0] & 0xff;
        int code = (rawCode == 0 || (rawCode >= 1 && rawCode <= 16)) ? rawCode : 2;
        long dlenU = readU32Unsigned(buf, 1);
        if (dlenU > buf.length - 5) {
            throw new FfiError("Truncated TERMINAL details", 0, 13);
        }
        int dlen = (int) dlenU;
        byte[] details = new byte[dlen];
        System.arraycopy(buf, 5, details, 0, dlen);
        int[] pos = new int[]{5 + dlen};
        List<IpcMetadataEntry> trailers = decodeMetadata(buf, pos);
        return new TerminalPayload(code, details, trailers);
    }

    static byte[] encodeGoAwayFrame(byte reason, String message, int maxPayload) throws FfiError {
        byte[] msgBytes = (message == null ? "" : message).getBytes(StandardCharsets.UTF_8);
        if (msgBytes.length > 0xffff) {
            throw new FfiError("GOAWAY message exceeds u16", 0, 3);
        }
        ByteArrayOutputStream out = new ByteArrayOutputStream(3 + msgBytes.length);
        out.write(reason & 0xff);
        putU16(out, msgBytes.length);
        out.write(msgBytes, 0, msgBytes.length);
        return encodeFrameBytes(0, KIND_GOAWAY, out.toByteArray(), maxPayload);
    }

    static GoAwayPayload decodeGoAway(byte[] buf) throws FfiError {
        if (buf.length < 3) {
            throw new FfiError("Truncated GOAWAY frame", 0, 13);
        }
        int reason = buf[0] & 0xff;
        int mlen = readU16(buf, 1);
        if (buf.length < 3 + mlen) {
            throw new FfiError("Truncated GOAWAY message", 0, 13);
        }
        String msg = decodeUtf8(buf, 3, mlen);
        return new GoAwayPayload(reason, msg);
    }

    static byte[] encodeFrameBytes(int callId, byte kind, byte[] payload, int maxPayload) throws FfiError {
        int payloadLen = payload == null ? 0 : payload.length;
        if (payloadLen > maxPayload) {
            throw new FfiError(
                    "IPC frame size " + payloadLen + " exceeds limit " + maxPayload,
                    0,
                    8);
        }
        int totalLen = 5 + payloadLen;
        byte[] frame = new byte[HEADER_LEN + payloadLen];
        frame[0] = (byte) ((totalLen >>> 24) & 0xff);
        frame[1] = (byte) ((totalLen >>> 16) & 0xff);
        frame[2] = (byte) ((totalLen >>> 8) & 0xff);
        frame[3] = (byte) (totalLen & 0xff);
        frame[4] = (byte) ((callId >>> 24) & 0xff);
        frame[5] = (byte) ((callId >>> 16) & 0xff);
        frame[6] = (byte) ((callId >>> 8) & 0xff);
        frame[7] = (byte) (callId & 0xff);
        frame[8] = kind;
        if (payloadLen > 0) {
            System.arraycopy(payload, 0, frame, HEADER_LEN, payloadLen);
        }
        return frame;
    }

    /**
     * Stateful per-connection SIPC frame reader reusing its header and large-chunk scratch buffers.
     */
    static final class FrameReader {
        private final InputStream in;
        private final byte[] hdr = new byte[HEADER_LEN];
        private byte[] largeChunk;

        FrameReader(InputStream in) {
            this.in = in;
        }

        Frame readFrame(int maxPayload) throws FfiError {
            try {
                int firstRead = 0;
                while (firstRead == 0) {
                    firstRead = in.read(hdr, 0, HEADER_LEN);
                    if (firstRead < 0) {
                        return null;
                    }
                }
                if (firstRead < HEADER_LEN) {
                    readFully(in, hdr, firstRead, HEADER_LEN - firstRead);
                }
            } catch (IOException e) {
                throw new FfiError("IPC read header: " + e.getMessage(), 0, 14);
            }
            long totalLenU = readU32Unsigned(hdr, 0);
            if (totalLenU < 5) {
                throw new FfiError("Invalid IPC frame length " + totalLenU, 0, 3);
            }
            long payloadLenU = totalLenU - 5;
            if (payloadLenU > maxPayload) {
                throw new FfiError(
                        "IPC frame payload " + payloadLenU + " exceeds limit " + maxPayload,
                        0,
                        8);
            }
            int callId = readI32BE(hdr, 4);
            byte kind = hdr[8];
            int payloadLen = (int) payloadLenU;
            byte[] payload = EMPTY_BYTES;
            if (payloadLen > 0) {
                try {
                    if (payloadLen <= READ_CHUNK_SIZE) {
                        payload = new byte[payloadLen];
                        readFully(in, payload, 0, payloadLen);
                    } else {
                        if (largeChunk == null) {
                            largeChunk = new byte[READ_CHUNK_SIZE];
                        }
                        ByteArrayOutputStream baos = new ByteArrayOutputStream(READ_CHUNK_SIZE);
                        int remaining = payloadLen;
                        while (remaining > 0) {
                            int want = Math.min(largeChunk.length, remaining);
                            int n = in.read(largeChunk, 0, want);
                            if (n < 0) {
                                throw new EOFException("Unexpected EOF in SIPC frame");
                            }
                            if (n > 0) {
                                baos.write(largeChunk, 0, n);
                                remaining -= n;
                            }
                        }
                        payload = baos.toByteArray();
                    }
                } catch (IOException e) {
                    throw new FfiError("IPC read payload: " + e.getMessage(), 0, 14);
                }
            }
            return new Frame(callId, kind, payload);
        }
    }

    /**
     * Reads one SIPC frame. Returns null on clean EOF at a frame boundary.
     */
    static Frame readFrame(InputStream in, int maxPayload) throws FfiError {
        return new FrameReader(in).readFrame(maxPayload);
    }

    private static void readFully(InputStream in, byte[] buf, int offset, int length) throws IOException {
        int read = 0;
        while (read < length) {
            int n = in.read(buf, offset + read, length - read);
            if (n < 0) {
                throw new EOFException("Unexpected EOF in SIPC frame");
            }
            read += n;
        }
    }

    static final class Frame {
        final int callId;
        final byte kind;
        final byte[] payload;

        Frame(int callId, byte kind, byte[] payload) {
            this.callId = callId;
            this.kind = kind;
            this.payload = payload;
        }
    }

    static final class HelloPayload {
        final int version;
        final int flags;
        final List<IpcMetadataEntry> metadata;

        HelloPayload(int version, int flags, List<IpcMetadataEntry> metadata) {
            this.version = version;
            this.flags = flags;
            this.metadata = metadata;
        }
    }

    static final class HelloAckPayload {
        final int version;
        final int status;
        final String message;
        final List<IpcMetadataEntry> metadata;

        HelloAckPayload(int version, int status, String message, List<IpcMetadataEntry> metadata) {
            this.version = version;
            this.status = status;
            this.message = message;
            this.metadata = metadata;
        }
    }

    static final class OpenPayload {
        final boolean requestStream;
        final boolean responseStream;
        final boolean hasShape;
        final boolean hasTimeout;
        final long timeoutMs;
        final String path;
        final List<IpcMetadataEntry> metadata;

        OpenPayload(
                boolean requestStream,
                boolean responseStream,
                boolean hasShape,
                boolean hasTimeout,
                long timeoutMs,
                String path,
                List<IpcMetadataEntry> metadata) {
            this.requestStream = requestStream;
            this.responseStream = responseStream;
            this.hasShape = hasShape;
            this.hasTimeout = hasTimeout;
            this.timeoutMs = timeoutMs;
            this.path = path;
            this.metadata = metadata;
        }
    }

    static final class TerminalPayload {
        final int code;
        final byte[] details;
        final List<IpcMetadataEntry> trailers;

        TerminalPayload(int code, byte[] details, List<IpcMetadataEntry> trailers) {
            this.code = code;
            this.details = details;
            this.trailers = trailers;
        }
    }

    static final class GoAwayPayload {
        final int reason;
        final String message;

        GoAwayPayload(int reason, String message) {
            this.reason = reason;
            this.message = message;
        }
    }
}
