import 'dart:convert';
import 'dart:typed_data';

import 'core.dart';

const String envVarIpc = 'SYNURANG_IPC';

const int ipcProtocolVersion = 1;
const int maxIpcFramePayload = 16 * 1024 * 1024;
const int maxHandshakePayload = 64 * 1024;
const int minIpcFramePayload = 1024;
const int ipcHeaderLen = 9;

const int ipcKindHello = 0x01;
const int ipcKindHelloAck = 0x02;
const int ipcKindOpen = 0x03;
const int ipcKindMessage = 0x04;
const int ipcKindHalfClose = 0x05;
const int ipcKindCancel = 0x06;
const int ipcKindTerminal = 0x07;
const int ipcKindGoAway = 0x08;

const int ipcOpenFlagRequestStream = 1 << 0;
const int ipcOpenFlagResponseStream = 1 << 1;
const int ipcOpenFlagHasShape = 1 << 2;

const int ipcGoAwayDrain = 0;
const int ipcGoAwayForce = 1;

const int _magic0 = 0x53; // 'S'
const int _magic1 = 0x49; // 'I'
const int _magic2 = 0x50; // 'P'
const int _magic3 = 0x43; // 'C'

const int _u32Max = 0xFFFFFFFF;
const int _u16Max = 0xFFFF;
const int _maxDurationMsHi = 0x000000FF; // ~34 years, safe for int64 microseconds

final class IpcFrame {
  final int callId;
  final int kind;
  final Uint8List payload;
  const IpcFrame(this.callId, this.kind, this.payload);
}

final class HelloPayload {
  final int version;
  final int flags;
  final List<MetadataEntry> metadata;
  const HelloPayload(this.version, this.flags, this.metadata);
}

final class HelloAckPayload {
  final int version;
  final int status;
  final String message;
  final List<MetadataEntry> metadata;
  const HelloAckPayload(this.version, this.status, this.message, this.metadata);
}

final class OpenPayload {
  final bool requestStream;
  final bool responseStream;
  final bool hasShape;
  final bool hasTimeout;
  final int timeoutMs;
  final String path;
  final List<MetadataEntry> metadata;
  const OpenPayload({
    required this.requestStream,
    required this.responseStream,
    required this.hasShape,
    required this.hasTimeout,
    required this.timeoutMs,
    required this.path,
    this.metadata = const [],
  });

  Duration? get timeout {
    if (!hasTimeout) return null;
    if (timeoutMs == 0) return Duration.zero;
    if (timeoutMs < 0 || (timeoutMs ~/ 0x100000000) > _maxDurationMsHi) {
      return null;
    }
    return Duration(milliseconds: timeoutMs);
  }
}

final class TerminalPayload {
  final int code;
  final Uint8List details;
  final List<MetadataEntry> trailers;
  const TerminalPayload(this.code, this.details, this.trailers);
}

final class GoAwayPayload {
  final int reason;
  final String message;
  const GoAwayPayload(this.reason, this.message);
}

int validateIpcMaxPayload(int maxFramePayload) {
  if (maxFramePayload < minIpcFramePayload ||
      maxFramePayload > maxIpcFramePayload) {
    throw RangeError.range(
      maxFramePayload,
      minIpcFramePayload,
      maxIpcFramePayload,
      'maxFramePayload',
    );
  }
  return maxFramePayload;
}

int durationToTimeoutMs(Duration timeout) {
  if (timeout <= Duration.zero) return 0;
  final us = timeout.inMicroseconds;
  final ms = us ~/ 1000;
  return (us % 1000) != 0 ? ms + 1 : ms;
}

String _decodeUtf8Strict(Uint8List bytes, int start, int end, String field) {
  try {
    return utf8.decode(
      Uint8List.sublistView(bytes, start, end),
      allowMalformed: false,
    );
  } on FormatException {
    throw RpcError(13, 'Invalid UTF-8 in $field');
  }
}

void _appendU16(BytesBuilder builder, int value) {
  builder.addByte((value >> 8) & 0xFF);
  builder.addByte(value & 0xFF);
}

void _appendU32(BytesBuilder builder, int value) {
  builder.addByte((value >> 24) & 0xFF);
  builder.addByte((value >> 16) & 0xFF);
  builder.addByte((value >> 8) & 0xFF);
  builder.addByte(value & 0xFF);
}

void _appendU64(BytesBuilder builder, int hi, int lo) {
  _appendU32(builder, hi);
  _appendU32(builder, lo);
}

int _readU16(Uint8List buf, int offset) =>
    (buf[offset] << 8) | buf[offset + 1];

int _readU32(Uint8List buf, int offset) =>
    ((buf[offset] << 24) |
        (buf[offset + 1] << 16) |
        (buf[offset + 2] << 8) |
        buf[offset + 3]) &
    _u32Max;

void _appendMetadata(BytesBuilder builder, List<MetadataEntry> metadata) {
  if (metadata.isEmpty) return;
  if (metadata.length > _u16Max) {
    throw RpcError(3, 'Metadata entry count exceeds u16');
  }
  _appendU16(builder, metadata.length);
  for (final entry in metadata) {
    final keyBytes = utf8.encode(entry.key);
    if (keyBytes.length > _u16Max) {
      throw RpcError(3, 'Metadata key exceeds u16');
    }
    if (entry.value.length > _u32Max) {
      throw RpcError(3, 'Metadata value exceeds u32');
    }
    _appendU16(builder, keyBytes.length);
    builder.add(keyBytes);
    _appendU32(builder, entry.value.length);
    builder.add(entry.value);
  }
}

List<MetadataEntry> _decodeMetadata(Uint8List buf, int offset) {
  if (offset == buf.length) return const [];
  if (buf.length - offset < 2) {
    throw RpcError(13, 'Truncated metadata count');
  }
  final count = _readU16(buf, offset);
  offset += 2;
  final out = <MetadataEntry>[];
  for (var i = 0; i < count; i++) {
    if (buf.length - offset < 2) {
      throw RpcError(13, 'Truncated metadata key length');
    }
    final keyLen = _readU16(buf, offset);
    offset += 2;
    if (buf.length - offset < keyLen + 4) {
      throw RpcError(13, 'Truncated metadata entry');
    }
    final key = _decodeUtf8Strict(buf, offset, offset + keyLen, 'metadata key');
    offset += keyLen;
    final valLen = _readU32(buf, offset);
    offset += 4;
    if (buf.length - offset < valLen) {
      throw RpcError(13, 'Truncated metadata value');
    }
    final val = Uint8List.fromList(
      Uint8List.sublistView(buf, offset, offset + valLen),
    );
    offset += valLen;
    out.add(MetadataEntry(key, val));
  }
  return out;
}

IpcFrame encodeHelloFrame({
  int flags = 0,
  List<MetadataEntry> metadata = const [],
}) {
  final builder = BytesBuilder(copy: false)
    ..addByte(_magic0)
    ..addByte(_magic1)
    ..addByte(_magic2)
    ..addByte(_magic3);
  _appendU16(builder, ipcProtocolVersion);
  _appendU16(builder, flags);
  _appendMetadata(builder, metadata);
  return IpcFrame(0, ipcKindHello, builder.takeBytes());
}

HelloPayload decodeHelloPayload(Uint8List buf) {
  if (buf.length < 8) {
    throw RpcError(13, 'Truncated HELLO frame');
  }
  if (buf[0] != _magic0 ||
      buf[1] != _magic1 ||
      buf[2] != _magic2 ||
      buf[3] != _magic3) {
    throw RpcError(13, 'Invalid SIPC magic');
  }
  final version = _readU16(buf, 4);
  final flags = _readU16(buf, 6);
  final md = _decodeMetadata(buf, 8);
  return HelloPayload(version, flags, md);
}

IpcFrame encodeHelloAckFrame(
  int status,
  String message, {
  List<MetadataEntry> metadata = const [],
}) {
  final msgBytes = utf8.encode(message);
  if (msgBytes.length > _u16Max) {
    throw RpcError(3, 'HELLO_ACK message exceeds u16');
  }
  var wireStatus = status & 0xFF;
  if (status != 0 && wireStatus == 0) {
    wireStatus = 1;
  }
  final builder = BytesBuilder(copy: false);
  _appendU16(builder, ipcProtocolVersion);
  builder.addByte(wireStatus);
  _appendU16(builder, msgBytes.length);
  builder.add(msgBytes);
  _appendMetadata(builder, metadata);
  return IpcFrame(0, ipcKindHelloAck, builder.takeBytes());
}

HelloAckPayload decodeHelloAckPayload(Uint8List buf) {
  if (buf.length < 5) {
    throw RpcError(13, 'Truncated HELLO_ACK frame');
  }
  final version = _readU16(buf, 0);
  final status = buf[2];
  final msgLen = _readU16(buf, 3);
  if (buf.length < 5 + msgLen) {
    throw RpcError(13, 'Truncated HELLO_ACK message');
  }
  final message = _decodeUtf8Strict(buf, 5, 5 + msgLen, 'HELLO_ACK message');
  final md = _decodeMetadata(buf, 5 + msgLen);
  return HelloAckPayload(version, status, message, md);
}

IpcFrame encodeOpenFrame(int callId, OpenPayload payload) {
  final pathBytes = utf8.encode(payload.path);
  if (pathBytes.length > _u16Max) {
    throw RpcError(3, 'Method path exceeds u16');
  }
  var flags = 0;
  if (payload.requestStream) flags |= ipcOpenFlagRequestStream;
  if (payload.responseStream) flags |= ipcOpenFlagResponseStream;
  if (payload.hasShape) flags |= ipcOpenFlagHasShape;
  final builder = BytesBuilder(copy: false)..addByte(flags);
  if (payload.hasTimeout) {
    final hi = (payload.timeoutMs >>> 32) & _u32Max;
    final lo = payload.timeoutMs & _u32Max;
    _appendU64(builder, hi, lo);
  } else {
    _appendU64(builder, _u32Max, _u32Max);
  }
  _appendU16(builder, pathBytes.length);
  builder.add(pathBytes);
  _appendMetadata(builder, payload.metadata);
  return IpcFrame(callId, ipcKindOpen, builder.takeBytes());
}

OpenPayload decodeOpenPayload(Uint8List buf) {
  if (buf.length < 11) {
    throw RpcError(13, 'Truncated OPEN frame');
  }
  final flags = buf[0];
  final hi = _readU32(buf, 1);
  final lo = _readU32(buf, 5);
  final hasTimeout = hi != _u32Max || lo != _u32Max;
  final timeoutMs = hasTimeout ? hi * 0x100000000 + lo : 0;
  final pathLen = _readU16(buf, 9);
  if (buf.length < 11 + pathLen) {
    throw RpcError(13, 'Truncated OPEN path');
  }
  final path = _decodeUtf8Strict(buf, 11, 11 + pathLen, 'OPEN path');
  final metadata = _decodeMetadata(buf, 11 + pathLen);
  return OpenPayload(
    requestStream: (flags & ipcOpenFlagRequestStream) != 0,
    responseStream: (flags & ipcOpenFlagResponseStream) != 0,
    hasShape: (flags & ipcOpenFlagHasShape) != 0,
    hasTimeout: hasTimeout,
    timeoutMs: timeoutMs,
    path: path,
    metadata: metadata,
  );
}

IpcFrame encodeCancelFrame(int callId, int code) {
  final valid = (code >= 1 && code <= 16) ? code : 1;
  return IpcFrame(callId, ipcKindCancel, Uint8List.fromList([valid]));
}

int decodeCancelPayload(Uint8List buf) {
  if (buf.isNotEmpty && buf[0] >= 1 && buf[0] <= 16) return buf[0];
  return 1;
}

IpcFrame encodeTerminalFrame(
  int callId,
  int code, {
  Uint8List? details,
  List<MetadataEntry> trailers = const [],
}) {
  final detailBytes = details ?? Uint8List(0);
  if (detailBytes.length > _u32Max) {
    throw RpcError(13, 'Terminal details exceed u32');
  }
  final builder = BytesBuilder(copy: false)..addByte(code & 0xFF);
  _appendU32(builder, detailBytes.length);
  builder.add(detailBytes);
  _appendMetadata(builder, trailers);
  return IpcFrame(callId, ipcKindTerminal, builder.takeBytes());
}

TerminalPayload decodeTerminalPayload(Uint8List buf) {
  if (buf.length < 5) {
    throw RpcError(13, 'Truncated TERMINAL frame');
  }
  final code = buf[0];
  final detailsLen = _readU32(buf, 1);
  if (buf.length < 5 + detailsLen) {
    throw RpcError(13, 'Truncated TERMINAL details');
  }
  final details = Uint8List.fromList(
    Uint8List.sublistView(buf, 5, 5 + detailsLen),
  );
  final trailers = _decodeMetadata(buf, 5 + detailsLen);
  return TerminalPayload(code, details, trailers);
}

IpcFrame encodeGoAwayFrame(int reason, String message) {
  final msgBytes = utf8.encode(message);
  if (msgBytes.length > _u16Max) {
    throw RpcError(3, 'GOAWAY message exceeds u16');
  }
  final builder = BytesBuilder(copy: false)..addByte(reason & 0xFF);
  _appendU16(builder, msgBytes.length);
  builder.add(msgBytes);
  return IpcFrame(0, ipcKindGoAway, builder.takeBytes());
}

GoAwayPayload decodeGoAwayPayload(Uint8List buf) {
  if (buf.length < 3) {
    throw RpcError(13, 'Truncated GOAWAY frame');
  }
  final reason = buf[0];
  final msgLen = _readU16(buf, 1);
  if (buf.length < 3 + msgLen) {
    throw RpcError(13, 'Truncated GOAWAY message');
  }
  final message = _decodeUtf8Strict(buf, 3, 3 + msgLen, 'GOAWAY message');
  return GoAwayPayload(reason, message);
}

Uint8List encodeIpcFrame(IpcFrame frame, int maxFramePayload) {
  if (frame.payload.length > maxFramePayload) {
    throw RpcError(
      8,
      'IPC frame size ${frame.payload.length} exceeds limit $maxFramePayload',
    );
  }
  final totalLen = 5 + frame.payload.length;
  final out = Uint8List(ipcHeaderLen + frame.payload.length);
  final view = ByteData.sublistView(out);
  view.setUint32(0, totalLen, Endian.big);
  view.setUint32(4, frame.callId & _u32Max, Endian.big);
  out[8] = frame.kind & 0xFF;
  if (frame.payload.isNotEmpty) {
    out.setRange(ipcHeaderLen, out.length, frame.payload);
  }
  return out;
}

/// Incremental decoder that handles arbitrary TCP/UDS chunk boundaries with
/// O(N) copying, validates frame length headers before allocating payload,
/// and grows payload storage incrementally as bytes actually arrive.
final class FrameDecoder {
  static const int _minInitialAlloc = 1024;

  int _maxFramePayload;
  final Uint8List _header = Uint8List(ipcHeaderLen);
  int _headerPos = 0;
  int _callId = 0;
  int _kind = 0;
  bool _readingPayload = false;
  int _expectedPayloadLen = 0;
  Uint8List? _payload;
  int _payloadPos = 0;

  FrameDecoder(int maxFramePayload)
      : _maxFramePayload = validateIpcMaxPayload(maxFramePayload);

  int get maxFramePayload => _maxFramePayload;

  set maxFramePayload(int value) {
    _maxFramePayload = validateIpcMaxPayload(value);
  }

  bool get hasPartialFrame => _headerPos > 0 || _readingPayload;

  List<IpcFrame> addChunk(Uint8List chunk) {
    final frames = <IpcFrame>[];
    feed(chunk, (frame) {
      frames.add(frame);
      return true;
    });
    return frames;
  }

  /// Feeds [chunk] into the decoder, invoking [onFrame] immediately as each
  /// complete frame is decoded. If [onFrame] returns `false`, decoding stops
  /// immediately without parsing any further pipelined frames.
  void feed(Uint8List chunk, bool Function(IpcFrame frame) onFrame) {
    var offset = 0;
    while (offset < chunk.length) {
      if (!_readingPayload) {
        final need = ipcHeaderLen - _headerPos;
        final avail = chunk.length - offset;
        final take = avail < need ? avail : need;
        _header.setRange(_headerPos, _headerPos + take, chunk, offset);
        _headerPos += take;
        offset += take;
        if (_headerPos == ipcHeaderLen) {
          final totalLen = _readU32(_header, 0);
          if (totalLen < 5) {
            throw RpcError(3, 'Invalid IPC frame length $totalLen');
          }
          final payloadLen = totalLen - 5;
          if (payloadLen > _maxFramePayload) {
            throw RpcError(
              8,
              'IPC frame payload $payloadLen exceeds limit $_maxFramePayload',
            );
          }
          _callId = _readU32(_header, 4);
          _kind = _header[8];
          _headerPos = 0;
          if (payloadLen == 0) {
            if (!onFrame(IpcFrame(_callId, _kind, Uint8List(0)))) return;
          } else {
            _readingPayload = true;
            _expectedPayloadLen = payloadLen;
            _payload = null;
            _payloadPos = 0;
          }
        }
      } else {
        final need = _expectedPayloadLen - _payloadPos;
        final avail = chunk.length - offset;
        final take = avail < need ? avail : need;
        var payload = _payload;
        if (payload == null) {
          if (take == _expectedPayloadLen) {
            // Fast path: full payload already arrived in this chunk.
            payload = Uint8List(_expectedPayloadLen);
          } else {
            var initCap = take > _minInitialAlloc ? take : _minInitialAlloc;
            if (initCap > _expectedPayloadLen) initCap = _expectedPayloadLen;
            payload = Uint8List(initCap);
          }
          _payload = payload;
        } else if (_payloadPos + take > payload.length) {
          final required = _payloadPos + take;
          // Double capacity (O(N) amortized, never > 2x received bytes or > expected).
          var nextCap = payload.length * 2;
          if (nextCap < required) nextCap = required;
          if (nextCap > _expectedPayloadLen) nextCap = _expectedPayloadLen;
          final grown = Uint8List(nextCap);
          grown.setRange(0, _payloadPos, payload);
          payload = grown;
          _payload = payload;
        }
        payload.setRange(_payloadPos, _payloadPos + take, chunk, offset);
        _payloadPos += take;
        offset += take;
        if (_payloadPos == _expectedPayloadLen) {
          final complete = payload.length == _expectedPayloadLen
              ? payload
              : Uint8List.fromList(
                  Uint8List.sublistView(payload, 0, _expectedPayloadLen),
                );
          final frame = IpcFrame(_callId, _kind, complete);
          _readingPayload = false;
          _expectedPayloadLen = 0;
          _payload = null;
          _payloadPos = 0;
          if (!onFrame(frame)) return;
        }
      }
    }
  }
}
