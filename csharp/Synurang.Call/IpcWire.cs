using System.Buffers;
using System.Buffers.Binary;
using System.Text;

namespace Synurang;

internal static class IpcWire
{
    internal const string EnvVarIpc = "SYNURANG_IPC";

    internal const ushort ProtocolVersion = 1;
    internal const int MaxFramePayload = 16 * 1024 * 1024;
    internal const int MaxHandshakePayload = 64 * 1024;
    internal const int MinFramePayload = 1024;
    internal const int HeaderLen = 9;
    private const int ReadChunkSize = 64 * 1024;
    private const int DirectAllocThreshold = 4096;
    internal const int WriteCoalesceLimit = 64 * 1024;
    internal const int WriteBatchMaxFrames = 64;
    internal const int WriteBatchMaxBytes = 256 * 1024;

    internal const byte KindHello = 0x01;
    internal const byte KindHelloAck = 0x02;
    internal const byte KindOpen = 0x03;
    internal const byte KindMessage = 0x04;
    internal const byte KindHalfClose = 0x05;
    internal const byte KindCancel = 0x06;
    internal const byte KindTerminal = 0x07;
    internal const byte KindGoAway = 0x08;

    internal const byte OpenFlagRequestStream = 1 << 0;
    internal const byte OpenFlagResponseStream = 1 << 1;
    internal const byte OpenFlagHasShape = 1 << 2;

    internal const byte GoAwayDrain = 0;
    internal const byte GoAwayForce = 1;

    private static ReadOnlySpan<byte> Magic => "SIPC"u8;

    internal static readonly UTF8Encoding StrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    internal readonly record struct Frame(uint CallId, byte Kind, byte[] Payload);

    internal readonly record struct HelloPayload(ushort Version, ushort Flags, IReadOnlyList<IpcMetadataEntry> Metadata);

    internal readonly record struct HelloAckPayload(ushort Version, byte Status, string Message, IReadOnlyList<IpcMetadataEntry> Metadata);

    internal readonly record struct OpenPayload(
        bool RequestStream,
        bool ResponseStream,
        bool HasShape,
        bool HasTimeout,
        ulong TimeoutMs,
        string Path,
        IReadOnlyList<IpcMetadataEntry> Metadata);

    internal readonly record struct TerminalPayload(byte Code, byte[] Details, IReadOnlyList<IpcMetadataEntry> Trailers);

    internal readonly record struct GoAwayPayload(byte Reason, string Message);

    internal static int ClampMaxPayload(int maxPayload) =>
        Math.Clamp(maxPayload, MinFramePayload, MaxFramePayload);

    internal static byte[] EncodeUtf8(string value)
    {
        try
        {
            return StrictUtf8.GetBytes(value);
        }
        catch (EncoderFallbackException)
        {
            throw new ModuleRpcException(3, "Invalid UTF-16 string");
        }
    }

    internal static string DecodeUtf8(ReadOnlySpan<byte> bytes, string fieldName)
    {
        try
        {
            return StrictUtf8.GetString(bytes);
        }
        catch (DecoderFallbackException)
        {
            throw new ModuleRpcException(13, $"Invalid UTF-8 in {fieldName}");
        }
    }

    internal static byte[] EncodeFrame(uint callId, byte kind, ReadOnlySpan<byte> payload, int maxPayload)
    {
        if (payload.Length > maxPayload)
            throw new ModuleRpcException(8, $"IPC frame size {payload.Length} exceeds limit {maxPayload}");
        var buf = new byte[HeaderLen + payload.Length];
        BinaryPrimitives.WriteUInt32BigEndian(buf.AsSpan(0, 4), (uint)(5 + payload.Length));
        BinaryPrimitives.WriteUInt32BigEndian(buf.AsSpan(4, 4), callId);
        buf[8] = kind;
        if (!payload.IsEmpty)
            payload.CopyTo(buf.AsSpan(HeaderLen));
        return buf;
    }

    internal sealed class BufferedFrameReader : IDisposable
    {
        private readonly Stream _stream;
        private readonly byte[] _hdr = new byte[HeaderLen];
        private byte[]? _buf;
        private int _pos;
        private int _end;

        internal BufferedFrameReader(Stream stream)
        {
            _stream = stream;
            _buf = ArrayPool<byte>.Shared.Rent(ReadChunkSize);
        }

        internal async Task<Frame?> ReadFrameAsync(int maxPayload, CancellationToken cancellationToken)
        {
            var buf = _buf ?? throw new ObjectDisposedException(nameof(BufferedFrameReader));
            if (!await ReadExactOrEofAsync(buf, _hdr, 0, HeaderLen, cancellationToken).ConfigureAwait(false))
                return null;

            uint totalLen = BinaryPrimitives.ReadUInt32BigEndian(_hdr.AsSpan(0, 4));
            if (totalLen < 5)
                throw new ModuleRpcException(3, $"Invalid IPC frame length {totalLen}");
            long payloadLenLong = totalLen - 5L;
            if (payloadLenLong > maxPayload)
                throw new ModuleRpcException(8, $"IPC frame payload {payloadLenLong} exceeds limit {maxPayload}");

            int payloadLen = (int)payloadLenLong;
            uint callId = BinaryPrimitives.ReadUInt32BigEndian(_hdr.AsSpan(4, 4));
            byte kind = _hdr[8];
            if (payloadLen == 0)
                return new Frame(callId, kind, Array.Empty<byte>());

            if (payloadLen <= ReadChunkSize)
            {
                var payload = new byte[payloadLen];
                await ReadExactAsync(buf, payload, 0, payloadLen, "payload", cancellationToken).ConfigureAwait(false);
                return new Frame(callId, kind, payload);
            }

            // Read larger payloads incrementally in 64 KiB chunks so a malicious 9-byte header
            // cannot force a 16 MiB upfront allocation before bytes actually arrive.
            using var ms = new MemoryStream(ReadChunkSize);
            int remaining = payloadLen;
            int avail = _end - _pos;
            if (avail > 0)
            {
                int take = Math.Min(avail, remaining);
                ms.Write(buf, _pos, take);
                _pos += take;
                if (_pos == _end) { _pos = 0; _end = 0; }
                remaining -= take;
            }
            while (remaining > 0)
            {
                int toRead = Math.Min(buf.Length, remaining);
                int read;
                try
                {
                    read = await _stream.ReadAsync(buf.AsMemory(0, toRead), cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new ModuleRpcException(14, $"IPC read payload: {ex.Message}");
                }
                if (read == 0)
                    throw new ModuleRpcException(14, "IPC unexpected EOF while reading payload");
                ms.Write(buf, 0, read);
                remaining -= read;
            }
            if (ms.TryGetBuffer(out var seg) && seg.Offset == 0 && seg.Array != null && seg.Count == seg.Array.Length && seg.Count == payloadLen)
                return new Frame(callId, kind, seg.Array);
            return new Frame(callId, kind, ms.ToArray());
        }

        private async Task<bool> ReadExactOrEofAsync(byte[] buf, byte[] dst, int offset, int count, CancellationToken cancellationToken)
        {
            int done = 0;
            while (done < count)
            {
                int avail = _end - _pos;
                if (avail > 0)
                {
                    int take = Math.Min(avail, count - done);
                    Buffer.BlockCopy(buf, _pos, dst, offset + done, take);
                    _pos += take;
                    if (_pos == _end) { _pos = 0; _end = 0; }
                    done += take;
                    continue;
                }
                int read;
                try
                {
                    read = await _stream.ReadAsync(buf.AsMemory(0, buf.Length), cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new ModuleRpcException(14, $"IPC read header: {ex.Message}");
                }
                if (read == 0)
                {
                    if (done == 0) return false;
                    throw new ModuleRpcException(14, "IPC unexpected EOF while reading header");
                }
                _pos = 0;
                _end = read;
            }
            return true;
        }

        private async Task ReadExactAsync(byte[] buf, byte[] dst, int offset, int count, string part, CancellationToken cancellationToken)
        {
            int done = 0;
            while (done < count)
            {
                int avail = _end - _pos;
                if (avail > 0)
                {
                    int take = Math.Min(avail, count - done);
                    Buffer.BlockCopy(buf, _pos, dst, offset + done, take);
                    _pos += take;
                    if (_pos == _end) { _pos = 0; _end = 0; }
                    done += take;
                    continue;
                }
                int remaining = count - done;
                if (remaining >= buf.Length / 2)
                {
                    int read;
                    try
                    {
                        read = await _stream.ReadAsync(dst.AsMemory(offset + done, remaining), cancellationToken).ConfigureAwait(false);
                    }
                    catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                    {
                        throw;
                    }
                    catch (Exception ex)
                    {
                        throw new ModuleRpcException(14, $"IPC read {part}: {ex.Message}");
                    }
                    if (read == 0)
                        throw new ModuleRpcException(14, $"IPC unexpected EOF while reading {part}");
                    done += read;
                    continue;
                }
                int filled;
                try
                {
                    filled = await _stream.ReadAsync(buf.AsMemory(0, buf.Length), cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new ModuleRpcException(14, $"IPC read {part}: {ex.Message}");
                }
                if (filled == 0)
                    throw new ModuleRpcException(14, $"IPC unexpected EOF while reading {part}");
                _pos = 0;
                _end = filled;
            }
        }

        public void Dispose()
        {
            var buf = Interlocked.Exchange(ref _buf, null);
            if (buf != null)
                ArrayPool<byte>.Shared.Return(buf);
        }
    }

    internal static async Task WriteBatchAsync(Stream stream, List<byte[]> batch, byte[] scratch, CancellationToken cancellationToken)
    {
        try
        {
            if (batch.Count == 1)
            {
                await stream.WriteAsync(batch[0], cancellationToken).ConfigureAwait(false);
                await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
                return;
            }
            int pos = 0;
            for (int i = 0; i < batch.Count; i++)
            {
                var frame = batch[i];
                if (frame.Length == 0) continue;
                if (frame.Length >= scratch.Length)
                {
                    if (pos > 0)
                    {
                        await stream.WriteAsync(scratch.AsMemory(0, pos), cancellationToken).ConfigureAwait(false);
                        pos = 0;
                    }
                    await stream.WriteAsync(frame, cancellationToken).ConfigureAwait(false);
                }
                else
                {
                    if (pos + frame.Length > scratch.Length)
                    {
                        await stream.WriteAsync(scratch.AsMemory(0, pos), cancellationToken).ConfigureAwait(false);
                        pos = 0;
                    }
                    Buffer.BlockCopy(frame, 0, scratch, pos, frame.Length);
                    pos += frame.Length;
                }
            }
            if (pos > 0)
                await stream.WriteAsync(scratch.AsMemory(0, pos), cancellationToken).ConfigureAwait(false);
            await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new ModuleRpcException(14, $"IPC write: {ex.Message}");
        }
    }

    internal static async Task<Frame?> ReadFrameAsync(Stream stream, int maxPayload, CancellationToken cancellationToken)
    {
        // Read and validate the 4-byte total_len prefix before reading the rest of the header or payload.
        var lenBuf = new byte[4];
        if (!await ReadExactOrEofAsync(stream, lenBuf, cancellationToken).ConfigureAwait(false))
            return null;

        uint totalLen = BinaryPrimitives.ReadUInt32BigEndian(lenBuf);
        if (totalLen < 5)
            throw new ModuleRpcException(3, $"Invalid IPC frame length {totalLen}");
        long payloadLenLong = totalLen - 5L;
        if (payloadLenLong > maxPayload)
            throw new ModuleRpcException(8, $"IPC frame payload {payloadLenLong} exceeds limit {maxPayload}");

        var metaBuf = new byte[5];
        await ReadExactAsync(stream, metaBuf, "header", cancellationToken).ConfigureAwait(false);

        int payloadLen = (int)payloadLenLong;
        uint callId = BinaryPrimitives.ReadUInt32BigEndian(metaBuf.AsSpan(0, 4));
        byte kind = metaBuf[4];
        if (payloadLen == 0)
            return new Frame(callId, kind, Array.Empty<byte>());

        if (payloadLen <= DirectAllocThreshold)
        {
            var smallPayload = new byte[payloadLen];
            await ReadExactAsync(stream, smallPayload, "payload", cancellationToken).ConfigureAwait(false);
            return new Frame(callId, kind, smallPayload);
        }

        // Read larger payloads incrementally in 64 KiB chunks so a malicious 9-byte header
        // cannot force a 16 MiB upfront allocation before bytes actually arrive.
        var chunk = ArrayPool<byte>.Shared.Rent(ReadChunkSize);
        try
        {
            using var ms = new MemoryStream();
            int remaining = payloadLen;
            while (remaining > 0)
            {
                int toRead = Math.Min(ReadChunkSize, remaining);
                int read;
                try
                {
                    read = await stream.ReadAsync(chunk.AsMemory(0, toRead), cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new ModuleRpcException(14, $"IPC read payload: {ex.Message}");
                }
                if (read == 0)
                    throw new ModuleRpcException(14, "IPC unexpected EOF while reading payload");
                ms.Write(chunk, 0, read);
                remaining -= read;
            }
            if (ms.TryGetBuffer(out var seg) && seg.Offset == 0 && seg.Array != null && seg.Count == seg.Array.Length && seg.Count == payloadLen)
                return new Frame(callId, kind, seg.Array);
            return new Frame(callId, kind, ms.ToArray());
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(chunk);
        }
    }

    private static async Task<bool> ReadExactOrEofAsync(Stream stream, byte[] buffer, CancellationToken cancellationToken)
    {
        int offset = 0;
        while (offset < buffer.Length)
        {
            int read;
            try
            {
                read = await stream.ReadAsync(buffer.AsMemory(offset), cancellationToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                throw;
            }
            catch (Exception ex)
            {
                throw new ModuleRpcException(14, $"IPC read header: {ex.Message}");
            }
            if (read == 0)
            {
                if (offset == 0) return false;
                throw new ModuleRpcException(14, "IPC unexpected EOF while reading header");
            }
            offset += read;
        }
        return true;
    }

    private static async Task ReadExactAsync(Stream stream, byte[] buffer, string part, CancellationToken cancellationToken)
    {
        int offset = 0;
        while (offset < buffer.Length)
        {
            int read;
            try
            {
                read = await stream.ReadAsync(buffer.AsMemory(offset), cancellationToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                throw;
            }
            catch (Exception ex)
            {
                throw new ModuleRpcException(14, $"IPC read {part}: {ex.Message}");
            }
            if (read == 0)
                throw new ModuleRpcException(14, $"IPC unexpected EOF while reading {part}");
            offset += read;
        }
    }

    internal static async Task WriteEncodedAsync(Stream stream, byte[] encoded, CancellationToken cancellationToken)
    {
        try
        {
            await stream.WriteAsync(encoded, cancellationToken).ConfigureAwait(false);
            await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new ModuleRpcException(14, $"IPC write: {ex.Message}");
        }
    }

    private static void WriteMetadata(MemoryStream ms, IReadOnlyList<IpcMetadataEntry>? metadata)
    {
        if (metadata == null || metadata.Count == 0) return;
        if (metadata.Count > ushort.MaxValue)
            throw new ModuleRpcException(3, "Metadata entry count exceeds u16");

        Span<byte> len2 = stackalloc byte[2];
        Span<byte> len4 = stackalloc byte[4];
        BinaryPrimitives.WriteUInt16BigEndian(len2, (ushort)metadata.Count);
        ms.Write(len2);
        foreach (var entry in metadata)
        {
            if (entry.Key == null)
                throw new ModuleRpcException(3, "Metadata key must not be null");
            var keyBytes = EncodeUtf8(entry.Key);
            if (keyBytes.Length > ushort.MaxValue)
                throw new ModuleRpcException(3, "Metadata key exceeds u16");
            var valBytes = entry.Value ?? Array.Empty<byte>();
            if ((uint)valBytes.Length > uint.MaxValue)
                throw new ModuleRpcException(3, "Metadata value exceeds u32");

            BinaryPrimitives.WriteUInt16BigEndian(len2, (ushort)keyBytes.Length);
            ms.Write(len2);
            ms.Write(keyBytes);
            BinaryPrimitives.WriteUInt32BigEndian(len4, (uint)valBytes.Length);
            ms.Write(len4);
            if (valBytes.Length > 0)
                ms.Write(valBytes);
        }
    }

    private static IReadOnlyList<IpcMetadataEntry> ReadMetadata(ReadOnlySpan<byte> buf, ref int pos)
    {
        if (pos == buf.Length)
            return Array.Empty<IpcMetadataEntry>();
        if (buf.Length - pos < 2)
            throw new ModuleRpcException(13, "Truncated metadata count");
        int count = BinaryPrimitives.ReadUInt16BigEndian(buf.Slice(pos, 2));
        pos += 2;
        if (count == 0)
            return Array.Empty<IpcMetadataEntry>();

        var result = new List<IpcMetadataEntry>(Math.Min(count, 64));
        for (int i = 0; i < count; i++)
        {
            if (buf.Length - pos < 2)
                throw new ModuleRpcException(13, "Truncated metadata key length");
            int keyLen = BinaryPrimitives.ReadUInt16BigEndian(buf.Slice(pos, 2));
            pos += 2;
            if (buf.Length - pos < keyLen + 4)
                throw new ModuleRpcException(13, "Truncated metadata entry");
            string key = DecodeUtf8(buf.Slice(pos, keyLen), "metadata key");
            pos += keyLen;
            uint valLenU = BinaryPrimitives.ReadUInt32BigEndian(buf.Slice(pos, 4));
            pos += 4;
            if (valLenU > (uint)(buf.Length - pos))
                throw new ModuleRpcException(13, "Truncated metadata value");
            int valLen = (int)valLenU;
            byte[] val = valLen == 0 ? Array.Empty<byte>() : buf.Slice(pos, valLen).ToArray();
            pos += valLen;
            result.Add(new IpcMetadataEntry(key, val));
        }
        return result;
    }

    internal static byte[] EncodeHello(ushort flags, IReadOnlyList<IpcMetadataEntry>? metadata, int maxPayload)
    {
        using var ms = new MemoryStream(16);
        ms.Write(Magic);
        Span<byte> hdr = stackalloc byte[4];
        BinaryPrimitives.WriteUInt16BigEndian(hdr.Slice(0, 2), ProtocolVersion);
        BinaryPrimitives.WriteUInt16BigEndian(hdr.Slice(2, 2), flags);
        ms.Write(hdr);
        WriteMetadata(ms, metadata);
        return EncodeFrame(0, KindHello, ms.GetBuffer().AsSpan(0, (int)ms.Length), maxPayload);
    }

    internal static HelloPayload DecodeHello(ReadOnlySpan<byte> buf)
    {
        if (buf.Length < 8)
            throw new ModuleRpcException(13, "Truncated HELLO frame");
        if (!buf.Slice(0, 4).SequenceEqual(Magic))
            throw new ModuleRpcException(13, "Invalid SIPC magic");
        ushort version = BinaryPrimitives.ReadUInt16BigEndian(buf.Slice(4, 2));
        ushort flags = BinaryPrimitives.ReadUInt16BigEndian(buf.Slice(6, 2));
        int pos = 8;
        var metadata = ReadMetadata(buf, ref pos);
        return new HelloPayload(version, flags, metadata);
    }

    internal static byte[] EncodeHelloAck(byte status, string message, IReadOnlyList<IpcMetadataEntry>? metadata, int maxPayload)
    {
        var msgBytes = EncodeUtf8(message ?? string.Empty);
        if (msgBytes.Length > ushort.MaxValue)
            throw new ModuleRpcException(3, "HELLO_ACK message exceeds u16");
        using var ms = new MemoryStream(5 + msgBytes.Length);
        Span<byte> hdr = stackalloc byte[5];
        BinaryPrimitives.WriteUInt16BigEndian(hdr.Slice(0, 2), ProtocolVersion);
        hdr[2] = status;
        BinaryPrimitives.WriteUInt16BigEndian(hdr.Slice(3, 2), (ushort)msgBytes.Length);
        ms.Write(hdr);
        if (msgBytes.Length > 0)
            ms.Write(msgBytes);
        WriteMetadata(ms, metadata);
        return EncodeFrame(0, KindHelloAck, ms.GetBuffer().AsSpan(0, (int)ms.Length), maxPayload);
    }

    internal static HelloAckPayload DecodeHelloAck(ReadOnlySpan<byte> buf)
    {
        if (buf.Length < 5)
            throw new ModuleRpcException(13, "Truncated HELLO_ACK frame");
        ushort version = BinaryPrimitives.ReadUInt16BigEndian(buf.Slice(0, 2));
        byte status = buf[2];
        int msgLen = BinaryPrimitives.ReadUInt16BigEndian(buf.Slice(3, 2));
        if (buf.Length < 5 + msgLen)
            throw new ModuleRpcException(13, "Truncated HELLO_ACK message");
        string message = DecodeUtf8(buf.Slice(5, msgLen), "HELLO_ACK message");
        int pos = 5 + msgLen;
        var metadata = ReadMetadata(buf, ref pos);
        return new HelloAckPayload(version, status, message, metadata);
    }

    internal static byte[] EncodeOpen(uint callId, OpenPayload open, int maxPayload)
    {
        var pathBytes = EncodeUtf8(open.Path);
        if (pathBytes.Length > ushort.MaxValue)
            throw new ModuleRpcException(3, "Method path exceeds u16");
        byte flags = 0;
        if (open.RequestStream) flags |= OpenFlagRequestStream;
        if (open.ResponseStream) flags |= OpenFlagResponseStream;
        if (open.HasShape) flags |= OpenFlagHasShape;
        ulong timeoutRaw = open.HasTimeout ? open.TimeoutMs : ulong.MaxValue;

        using var ms = new MemoryStream(11 + pathBytes.Length);
        Span<byte> hdr = stackalloc byte[11];
        hdr[0] = flags;
        BinaryPrimitives.WriteUInt64BigEndian(hdr.Slice(1, 8), timeoutRaw);
        BinaryPrimitives.WriteUInt16BigEndian(hdr.Slice(9, 2), (ushort)pathBytes.Length);
        ms.Write(hdr);
        ms.Write(pathBytes);
        WriteMetadata(ms, open.Metadata);
        return EncodeFrame(callId, KindOpen, ms.GetBuffer().AsSpan(0, (int)ms.Length), maxPayload);
    }

    internal static OpenPayload DecodeOpen(ReadOnlySpan<byte> buf)
    {
        if (buf.Length < 11)
            throw new ModuleRpcException(13, "Truncated OPEN frame");
        byte flags = buf[0];
        ulong timeoutRaw = BinaryPrimitives.ReadUInt64BigEndian(buf.Slice(1, 8));
        int pathLen = BinaryPrimitives.ReadUInt16BigEndian(buf.Slice(9, 2));
        if (buf.Length < 11 + pathLen)
            throw new ModuleRpcException(13, "Truncated OPEN path");
        string path = DecodeUtf8(buf.Slice(11, pathLen), "OPEN path");
        int pos = 11 + pathLen;
        var metadata = ReadMetadata(buf, ref pos);
        return new OpenPayload(
            (flags & OpenFlagRequestStream) != 0,
            (flags & OpenFlagResponseStream) != 0,
            (flags & OpenFlagHasShape) != 0,
            timeoutRaw != ulong.MaxValue,
            timeoutRaw,
            path,
            metadata);
    }

    internal static byte[] EncodeMessage(uint callId, byte[] payload, int maxPayload) =>
        EncodeFrame(callId, KindMessage, payload, maxPayload);

    internal static byte[] EncodeHalfClose(uint callId, int maxPayload) =>
        EncodeFrame(callId, KindHalfClose, ReadOnlySpan<byte>.Empty, maxPayload);

    internal static byte[] EncodeCancel(uint callId, int code, int maxPayload)
    {
        byte b = (byte)(code is >= 1 and <= 16 ? code : 1);
        Span<byte> payload = stackalloc byte[1] { b };
        return EncodeFrame(callId, KindCancel, payload, maxPayload);
    }

    internal static int DecodeCancel(ReadOnlySpan<byte> buf) =>
        buf.Length > 0 && buf[0] is >= 1 and <= 16 ? buf[0] : 1;

    internal static byte[] EncodeTerminal(uint callId, byte code, byte[]? details, IReadOnlyList<IpcMetadataEntry>? trailers, int maxPayload)
    {
        var detailBytes = details ?? Array.Empty<byte>();
        using var ms = new MemoryStream(5 + detailBytes.Length);
        Span<byte> hdr = stackalloc byte[5];
        hdr[0] = code;
        BinaryPrimitives.WriteUInt32BigEndian(hdr.Slice(1, 4), (uint)detailBytes.Length);
        ms.Write(hdr);
        if (detailBytes.Length > 0)
            ms.Write(detailBytes);
        WriteMetadata(ms, trailers);
        return EncodeFrame(callId, KindTerminal, ms.GetBuffer().AsSpan(0, (int)ms.Length), maxPayload);
    }

    internal static TerminalPayload DecodeTerminal(ReadOnlySpan<byte> buf)
    {
        if (buf.Length < 5)
            throw new ModuleRpcException(13, "Truncated TERMINAL frame");
        byte code = buf[0];
        uint detailsLenU = BinaryPrimitives.ReadUInt32BigEndian(buf.Slice(1, 4));
        if (detailsLenU > (uint)(buf.Length - 5))
            throw new ModuleRpcException(13, "Truncated TERMINAL details");
        int detailsLen = (int)detailsLenU;
        byte[] details = detailsLen == 0 ? Array.Empty<byte>() : buf.Slice(5, detailsLen).ToArray();
        int pos = 5 + detailsLen;
        var trailers = ReadMetadata(buf, ref pos);
        return new TerminalPayload(code, details, trailers);
    }

    internal static byte[] EncodeGoAway(byte reason, string message, int maxPayload)
    {
        var msgBytes = EncodeUtf8(message ?? string.Empty);
        if (msgBytes.Length > ushort.MaxValue)
            throw new ModuleRpcException(3, "GOAWAY message exceeds u16");
        using var ms = new MemoryStream(3 + msgBytes.Length);
        Span<byte> hdr = stackalloc byte[3];
        hdr[0] = reason;
        BinaryPrimitives.WriteUInt16BigEndian(hdr.Slice(1, 2), (ushort)msgBytes.Length);
        ms.Write(hdr);
        if (msgBytes.Length > 0)
            ms.Write(msgBytes);
        return EncodeFrame(0, KindGoAway, ms.GetBuffer().AsSpan(0, (int)ms.Length), maxPayload);
    }

    internal static GoAwayPayload DecodeGoAway(ReadOnlySpan<byte> buf)
    {
        if (buf.Length < 3)
            throw new ModuleRpcException(13, "Truncated GOAWAY frame");
        byte reason = buf[0];
        int msgLen = BinaryPrimitives.ReadUInt16BigEndian(buf.Slice(1, 2));
        if (buf.Length < 3 + msgLen)
            throw new ModuleRpcException(13, "Truncated GOAWAY message");
        string message = DecodeUtf8(buf.Slice(3, msgLen), "GOAWAY message");
        return new GoAwayPayload(reason, message);
    }

    internal static byte[] EncodeCoreError(int grpcCode, string message, int appCode = 0)
    {
        using var ms = new MemoryStream(32);
        if (appCode != 0)
        {
            ms.WriteByte(0x08);
            WriteVarint(ms, unchecked((ulong)(long)appCode));
        }
        if (!string.IsNullOrEmpty(message))
        {
            var msgBytes = Encoding.UTF8.GetBytes(message);
            ms.WriteByte(0x12);
            WriteVarint(ms, (ulong)msgBytes.Length);
            ms.Write(msgBytes);
        }
        if (grpcCode != 0)
        {
            ms.WriteByte(0x18);
            WriteVarint(ms, unchecked((ulong)(long)grpcCode));
        }
        return ms.ToArray();
    }

    internal static ModuleRpcException DecodeCoreError(int code, byte[] details)
    {
        string? message = null;
        if (details.Length > 0)
        {
            try
            {
                int pos = 0;
                while (pos < details.Length)
                {
                    ulong tag = ReadVarint(details, ref pos);
                    ulong fieldNum = tag >> 3;
                    if (fieldNum == 0 || fieldNum > int.MaxValue)
                        throw new InvalidDataException();
                    int field = (int)fieldNum;
                    int wire = (int)(tag & 0x7);
                    switch (wire)
                    {
                        case 0:
                            _ = ReadVarint(details, ref pos);
                            break;
                        case 2:
                            ulong len = ReadVarint(details, ref pos);
                            if (len > (ulong)(details.Length - pos))
                                throw new InvalidDataException();
                            if (field == 2)
                                message = StrictUtf8.GetString(details, pos, (int)len);
                            pos += (int)len;
                            break;
                        case 1:
                            if (details.Length - pos < 8) throw new InvalidDataException();
                            pos += 8;
                            break;
                        case 5:
                            if (details.Length - pos < 4) throw new InvalidDataException();
                            pos += 4;
                            break;
                        default:
                            throw new InvalidDataException();
                    }
                }
            }
            catch
            {
                message = null;
            }
        }
        if (string.IsNullOrEmpty(message))
            message = code == 1 ? "Call cancelled" : code == 4 ? "Deadline exceeded" : $"RPC failed ({code})";
        return new ModuleRpcException(code, message, details);
    }

    private static void WriteVarint(Stream stream, ulong value)
    {
        while (value >= 0x80)
        {
            stream.WriteByte((byte)(value | 0x80));
            value >>= 7;
        }
        stream.WriteByte((byte)value);
    }

    private static ulong ReadVarint(byte[] data, ref int pos)
    {
        ulong result = 0;
        int shift = 0;
        while (pos < data.Length)
        {
            byte b = data[pos++];
            if (shift == 63 && b > 0x01)
                throw new InvalidDataException("Varint overflow");
            result |= (ulong)(b & 0x7F) << shift;
            if ((b & 0x80) == 0)
                return result;
            shift += 7;
            if (shift >= 64)
                throw new InvalidDataException("Varint overflow");
        }
        throw new InvalidDataException("Truncated varint");
    }
}
