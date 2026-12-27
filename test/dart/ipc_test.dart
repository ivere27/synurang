import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:synurang/module.dart';
import 'package:synurang/src/module/ipc_fd_ffi.dart';
import 'package:synurang/src/module/ipc_wire.dart'
    hide maxHandshakePayload, maxIpcFramePayload;
import 'package:test/test.dart';

const _unaryMethod = Method('/synurang.test.Calls/Unary');
const _serverMethod = Method('/synurang.test.Calls/Server', responseStream: true);
const _clientMethod = Method('/synurang.test.Calls/Client', requestStream: true);
const _bidiMethod = Method(
  '/synurang.test.Calls/Bidi',
  requestStream: true,
  responseStream: true,
);
const _waitMethod = Method('/synurang.test.Calls/Wait');
const _failMethod = Method('/synurang.test.Calls/Fail');

final _intCodec = Codec<int>(
  encode: (value) {
    if (value == 0) return Uint8List(0);
    final data = ByteData(4)..setInt32(0, value, Endian.big);
    return data.buffer.asUint8List();
  },
  decode: (bytes) {
    if (bytes.isEmpty) return 0;
    return ByteData.sublistView(bytes).getInt32(0, Endian.big);
  },
);

InProcessTransport _buildTransport({Completer<void>? cancelSeen}) {
  final transport = InProcessTransport();
  transport.register(_unaryMethod, (call) async {
    final raw = await call.recv();
    if (raw == null) throw RpcError(3, 'Missing request');
    final value = _intCodec.decode(raw);
    for (final entry in call.context.metadata) {
      if (entry.key == 'x-client-tag') {
        call.context.setTrailer('x-server-echo', entry.value);
      }
    }
    if (value == -1) {
      await call.send(_intCodec.encode(value));
      throw RpcError(
        7,
        'Error after response',
        encodeCoreError(7, 'Error after response', code: 42),
      );
    }
    if (value == -99) {
      // Handler ignores cancellation and returns normally after protocol error.
      try {
        await call.context.cancelled;
      } on Object {
        // Intentionally ignored.
      }
      await call.send(_intCodec.encode(123));
      return;
    }
    await call.send(_intCodec.encode(value));
  });
  transport.register(_serverMethod, (call) async {
    final raw = await call.recv();
    if (raw == null) throw RpcError(3, 'Missing request');
    final count = _intCodec.decode(raw);
    for (var i = 0; i < count; i++) {
      if (call.context.isCancelled) {
        cancelSeen?.complete();
        return;
      }
      await call.send(_intCodec.encode(i));
      if (count > 100) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
    }
  });
  transport.register(_clientMethod, (call) async {
    var sum = 0;
    await for (final raw in call.requests) {
      final v = _intCodec.decode(raw);
      if (v == -2) {
        await call.send(_intCodec.encode(42));
        return;
      }
      sum += v;
    }
    await call.send(_intCodec.encode(sum));
  });
  transport.register(_bidiMethod, (call) async {
    await for (final raw in call.requests) {
      await call.send(raw);
    }
  });
  transport.register(_waitMethod, (call) async {
    final raw = await call.recv();
    if (raw == null) throw RpcError(3, 'Missing request');
    final ms = _intCodec.decode(raw);
    if (ms > 0) {
      await Future.any([
        call.context.cancelled,
        Future<void>.delayed(Duration(milliseconds: ms)),
      ]);
      call.context.throwIfCancelled();
      await call.send(_intCodec.encode(ms));
      return;
    }
    await call.context.cancelled;
    call.context.throwIfCancelled();
  });
  transport.register(_failMethod, (call) async {
    await call.recv();
    throw RpcError(
      7,
      'Permission denied by provider',
      encodeCoreError(7, 'Permission denied by provider', code: 42),
    );
  });
  return transport;
}

Future<RpcError> _expectRpcCode(Future<Object?> future, int code) async {
  try {
    await future;
  } on RpcError catch (error) {
    expect(error.code, equals(code), reason: 'Unexpected error: $error');
    return error;
  }
  fail('Expected RpcError($code), but future succeeded');
}

typedef _SocketPairC = Int32 Function(Int32, Int32, Int32, Pointer<Int32>);
typedef _SocketPairDart = int Function(int, int, int, Pointer<Int32>);
typedef _CloseFdC = Int32 Function(Int32);
typedef _CloseFdDart = int Function(int);

List<int> _createUnixSocketPair() {
  final lib = DynamicLibrary.process();
  final socketpair =
      lib.lookupFunction<_SocketPairC, _SocketPairDart>('socketpair');
  final fds = calloc<Int32>(2);
  try {
    // AF_UNIX = 1, SOCK_STREAM = 1 on Linux
    final rc = socketpair(Platform.isMacOS ? 1 : 1, 1, 0, fds);
    if (rc != 0) throw StateError('socketpair failed: $rc');
    return [fds[0], fds[1]];
  } finally {
    calloc.free(fds);
  }
}

void _closeRawFd(int fd) {
  final lib = DynamicLibrary.process();
  final closeFn = lib.lookupFunction<_CloseFdC, _CloseFdDart>('close');
  closeFn(fd);
}

void main() {
  group('SIPC v1 wire framing', () {
    test('FrameDecoder handles 1-byte chunks, limits, UTF-8, trailing bytes', () {
      final decoder = FrameDecoder(1024);
      final open = encodeOpenFrame(
        7,
        OpenPayload(
          requestStream: false,
          responseStream: true,
          hasShape: true,
          hasTimeout: true,
          timeoutMs: 250,
          path: '/pkg.Svc/Run',
          metadata: [
            MetadataEntry.text('k', 'v1'),
            MetadataEntry.text('k', 'v2'),
          ],
        ),
      );
      final bytes = encodeIpcFrame(open, 1024);
      final decoded = <IpcFrame>[];
      for (var i = 0; i < bytes.length; i++) {
        decoded.addAll(decoder.addChunk(Uint8List.sublistView(bytes, i, i + 1)));
      }
      expect(decoded, hasLength(1));
      final p = decodeOpenPayload(decoded.single.payload);
      expect(p.path, equals('/pkg.Svc/Run'));
      expect(p.requestStream, isFalse);
      expect(p.responseStream, isTrue);
      expect(p.hasShape, isTrue);
      expect(p.timeoutMs, equals(250));
      expect(p.metadata.map((e) => e.textValue).toList(), equals(['v1', 'v2']));

      // Trailing bytes ignored on GOAWAY and CANCEL
      final cancelBytes = Uint8List.fromList([3, 99, 100]);
      expect(decodeCancelPayload(cancelBytes), equals(3));
      final goAwayPayload = encodeGoAwayFrame(ipcGoAwayDrain, 'bye').payload;
      final goAwayWithTrail = Uint8List.fromList([...goAwayPayload, 1, 2, 3]);
      expect(decodeGoAwayPayload(goAwayWithTrail).message, equals('bye'));

      // Invalid UTF-8 rejected with code 13
      final badUtf8 = Uint8List.fromList([0, 0, 2, 0xFF, 0xFE]);
      expect(
        () => decodeGoAwayPayload(badUtf8),
        throwsA(isA<RpcError>().having((e) => e.code, 'code', 13)),
      );

      // total_len < 5 rejected with code 3
      final badLen = Uint8List.fromList([0, 0, 0, 4, 0, 0, 0, 1, 4]);
      expect(
        () => FrameDecoder(1024).addChunk(badLen),
        throwsA(isA<RpcError>().having((e) => e.code, 'code', 3)),
      );

      // payload > maxFramePayload rejected with code 8
      final hugeLen = Uint8List.fromList([0, 0, 5, 0, 0, 0, 0, 1, 4]);
      expect(
        () => FrameDecoder(1024).addChunk(hugeLen),
        throwsA(isA<RpcError>().having((e) => e.code, 'code', 8)),
      );

      // validateIpcMaxPayload enforces [1024, maxIpcFramePayload]
      expect(() => validateIpcMaxPayload(1023), throwsRangeError);
      expect(
        () => validateIpcMaxPayload(maxIpcFramePayload + 1),
        throwsRangeError,
      );
      expect(validateIpcMaxPayload(maxIpcFramePayload), maxIpcFramePayload);

      // HELLO_ACK status truncation guard (256 -> 1, never 0)
      final ack256 = decodeHelloAckPayload(
        encodeHelloAckFrame(256, 'denied').payload,
      );
      expect(ack256.status, equals(1));
      expect(ack256.message, equals('denied'));

      // durationToTimeoutMs guards against int64 microsecond overflow
      const maxInt64Us = 0x7FFFFFFFFFFFFFFF;
      expect(
        durationToTimeoutMs(const Duration(microseconds: maxInt64Us)),
        equals((maxInt64Us ~/ 1000) + 1),
      );
    });

    test('rpcStatus decodes 10-byte negative core.v1.Error.code varint', () {
      final details = encodeCoreError(7, 'negative app code msg', code: -42);
      final err = rpcStatus(7, details);
      expect(err.code, equals(7));
      expect(err.message, equals('negative app code msg'));
      expect(err.details, equals(details));

      // Also verify -1 (all 1s in 64-bit two's complement, byte 10 == 0x01)
      final detailsNeg1 = encodeCoreError(13, 'minus one', code: -1);
      final errNeg1 = rpcStatus(13, detailsNeg1);
      expect(errNeg1.message, equals('minus one'));

      // Malformed 10-byte varint with byte 10 > 0x01 must fail cleanly
      final badByte10 = Uint8List.fromList([
        0x08,
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02,
        0x12, 0x04, 0x67, 0x6f, 0x6f, 0x64,
      ]);
      final errBad10 = rpcStatus(7, badByte10);
      expect(errBad10.code, equals(7));
      expect(errBad10.message, equals('RPC failed (7)'));

      // Malformed 10-byte varint with continuation bit (>= 0x80) on byte 10
      final badCont = Uint8List.fromList([
        0x08,
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x80, 0x01,
        0x12, 0x04, 0x67, 0x6f, 0x6f, 0x64,
      ]);
      final errBadCont = rpcStatus(7, badCont);
      expect(errBadCont.message, equals('RPC failed (7)'));
    });

    test('OpenPayload.timeout handles bit-63-set uint64 (no negative Duration)',
        () {
      // timeout_ms = 0x8000000000000000 (bit 63 set)
      final rawBit63 = Uint8List.fromList([
        ipcOpenFlagHasShape,
        0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x02, 0x2F, 0x61, // "/a"
      ]);
      final p1 = decodeOpenPayload(rawBit63);
      expect(p1.hasTimeout, isTrue);
      expect(p1.timeout, isNull);

      // timeout_ms = 0xFFFFFFFFFFFFFFFE (-2 in signed int64)
      final rawNeg2 = Uint8List.fromList([
        ipcOpenFlagHasShape,
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE,
        0x00, 0x02, 0x2F, 0x61, // "/a"
      ]);
      final p2 = decodeOpenPayload(rawNeg2);
      expect(p2.hasTimeout, isTrue);
      expect(p2.timeout, isNull);

      // FrameDecoder dynamic limit + partial large header without OOM
      final dec = FrameDecoder(maxHandshakePayload);
      // 9-byte header claiming 64 KiB payload: must not pre-allocate full size or fail
      final bigHdr = Uint8List.fromList([0, 1, 0, 5, 0, 0, 0, 1, ipcKindMessage]);
      expect(dec.addChunk(bigHdr), isEmpty);
      expect(dec.hasPartialFrame, isTrue);
      dec.maxFramePayload = maxIpcFramePayload;
      expect(dec.maxFramePayload, equals(maxIpcFramePayload));
    });
  });

  group('SIPC v1 Dart runtime (Section 0.2)', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('synurang-dart-ipc-test-');
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('1. handshake metadata exchange and rejection (code 7)', () async {
      final server = IpcServer(
        _buildTransport(),
        options: IpcServerOptions(
          handshake: (info) {
            final token = info.metadata
                .where((e) => e.key == 'x-token')
                .map((e) => e.textValue)
                .firstOrNull;
            if (token != 'secret') {
              return const IpcHandshakeDecision(status: 1, message: 'bad token');
            }
            return IpcHandshakeDecision(
              metadata: [MetadataEntry.text('x-server', 'dart-sipc')],
            );
          },
        ),
      );
      final ep = await server.listen('tcp://127.0.0.1:0');
      try {
        final ok = await IpcClient.connect(
          ep,
          options: IpcClientOptions(
            helloMetadata: [MetadataEntry.text('x-token', 'secret')],
          ),
        );
        expect(ok.helloMetadata.single.key, equals('x-server'));
        expect(ok.helloMetadata.single.textValue, equals('dart-sipc'));
        await ok.close();

        final err = await _expectRpcCode(
          IpcClient.connect(
            ep,
            options: IpcClientOptions(
              helloMetadata: [MetadataEntry.text('x-token', 'wrong')],
            ),
          ),
          7,
        );
        expect(err.message, contains('bad token'));
      } finally {
        await server.stop();
      }
    });

    test('2. handshake timeout against silent server (code 4)', () async {
      final rawServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = <Socket>[];
      final sub = rawServer.listen(accepted.add);
      try {
        await _expectRpcCode(
          IpcClient.connect(
            'tcp://127.0.0.1:${rawServer.port}',
            options: const IpcClientOptions(
              handshakeTimeout: Duration(milliseconds: 80),
            ),
          ),
          4,
        );
      } finally {
        await sub.cancel();
        for (final s in accepted) {
          s.destroy();
        }
        await rawServer.close();
      }
    });

    test('3-10. UDS and TCP full RPC, metadata, errors, cancel, concurrency',
        () async {
      for (final target in [
        if (!Platform.isWindows) 'unix://${tempDir.path}/server.sock',
        'tcp://127.0.0.1:0',
      ]) {
        final cancelSeen = Completer<void>();
        final server = IpcServer(_buildTransport(cancelSeen: cancelSeen));
        final ep = await server.listen(target);
        final client = await IpcClient.connect(ep);
        try {
          // 4. Unary empty and non-empty payloads
          expect(
            await unary(client, _unaryMethod, 0, _intCodec, _intCodec),
            equals(0),
          );
          expect(
            await unary(client, _unaryMethod, 42, _intCodec, _intCodec),
            equals(42),
          );

          // 5. Per-call duplicate-preserving metadata echoed in trailers
          final mdCall = await client.open(
            _unaryMethod,
            options: CallOptions(
              metadata: [
                MetadataEntry.text('x-client-tag', 'first'),
                MetadataEntry.text('x-client-tag', 'second'),
              ],
            ),
          );
          await mdCall.send(_intCodec.encode(7));
          await mdCall.halfClose();
          expect(_intCodec.decode((await mdCall.recv())!), equals(7));
          expect(await mdCall.recv(), isNull);
          expect(
            mdCall.trailers
                .where((e) => e.key == 'x-server-echo')
                .map((e) => e.textValue)
                .toList(),
            equals(['first', 'second']),
          );
          await mdCall.close();

          // 6. Server stream + early break cancels server
          final items = await serverStream(
            client,
            _serverMethod,
            15,
            _intCodec,
            _intCodec,
          ).toList();
          expect(items, equals(List.generate(15, (i) => i)));

          await for (final item in serverStream(
            client,
            _serverMethod,
            1000,
            _intCodec,
            _intCodec,
          )) {
            expect(item, equals(0));
            break;
          }
          await cancelSeen.future.timeout(const Duration(seconds: 2));

          // 7. Client stream sum + early finish with stalled iterator
          expect(
            await clientStream(
              client,
              _clientMethod,
              Stream.fromIterable(List.generate(10, (i) => i)),
              _intCodec,
              _intCodec,
            ),
            equals(45),
          );
          var cancelledSource = false;
          final stalled = StreamController<int>(
            onCancel: () => cancelledSource = true,
          );
          stalled.add(-2);
          final early = await clientStream(
            client,
            _clientMethod,
            stalled.stream,
            _intCodec,
            _intCodec,
          ).timeout(const Duration(seconds: 2));
          expect(early, equals(42));
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(cancelledSource, isTrue);
          await stalled.close();

          // 8. Bidi interactive ping-pong
          final bidi = await duplex(client, _bidiMethod, _intCodec, _intCodec);
          for (var i = 0; i < 8; i++) {
            await bidi.send(i);
            expect(await bidi.recv(), equals(i));
          }
          await bidi.halfClose();
          expect(await bidi.recv(), isNull);
          await bidi.close();

          // 9. Concurrent multiplexed unary calls (16)
          final results = await Future.wait(
            List.generate(
              16,
              (i) => unary(client, _unaryMethod, i, _intCodec, _intCodec),
            ),
          );
          expect(results, equals(List.generate(16, (i) => i)));

          // 10. Error propagation
          final failErr = await _expectRpcCode(
            unary(client, _failMethod, 0, _intCodec, _intCodec),
            7,
          );
          expect(failErr.message, contains('Permission denied'));
          expect(failErr.details, isNotEmpty);

          final afterResp = await _expectRpcCode(
            unary(client, _unaryMethod, -1, _intCodec, _intCodec),
            7,
          );
          expect(afterResp.message, contains('Error after response'));

          await _expectRpcCode(
            unary(
              client,
              const Method('/unknown.Svc/Missing'),
              0,
              _intCodec,
              _intCodec,
            ),
            12,
          );

          await _expectRpcCode(
            unary(
              client,
              const Method('/synurang.test.Calls/Unary', responseStream: true),
              1,
              _intCodec,
              _intCodec,
            ),
            3,
          );

          // Duplicate unary request -> code 3 even if handler ignores cancel.
          final dupCall = await client.open(_unaryMethod);
          await dupCall.send(_intCodec.encode(-99));
          await dupCall.send(_intCodec.encode(2));
          await _expectRpcCode(dupCall.recv(), 3);
          await dupCall.close();

          // Timeout 0 and active expiry -> code 4
          await _expectRpcCode(
            unary(
              client,
              _waitMethod,
              0,
              _intCodec,
              _intCodec,
              options: const CallOptions(timeout: Duration.zero),
            ),
            4,
          );
          await _expectRpcCode(
            unary(
              client,
              _waitMethod,
              0,
              _intCodec,
              _intCodec,
              options: const CallOptions(timeout: Duration(milliseconds: 40)),
            ),
            4,
          );

          // Explicit cancellation -> code 1
          final token = CancellationToken();
          final cancelFuture = _expectRpcCode(
            unary(
              client,
              _waitMethod,
              0,
              _intCodec,
              _intCodec,
              options: CallOptions(cancellation: token),
            ),
            1,
          );
          Timer(const Duration(milliseconds: 25), token.cancel);
          await cancelFuture;
        } finally {
          await client.close();
          await server.stop();
        }
      }
    });

    test('11. oversized OPEN fails immediately with code 8 without corruption',
        () async {
      final server = IpcServer(
        _buildTransport(),
        options: const IpcServerOptions(maxFramePayload: 1024),
      );
      final ep = await server.listen('tcp://127.0.0.1:0');
      final client = await IpcClient.connect(
        ep,
        options: const IpcClientOptions(maxFramePayload: 1024),
      );
      try {
        await _expectRpcCode(
          client.open(
            _unaryMethod,
            options: CallOptions(
              metadata: [MetadataEntry('x-big', Uint8List(2048))],
            ),
          ),
          8,
        );
        expect(
          await unary(client, _unaryMethod, 99, _intCodec, _intCodec),
          equals(99),
        );
      } finally {
        await client.close();
        await server.stop();
      }
    });

    test('12. unix listen refuses regular file and symlink (code 9)', () async {
      final regFile = File('${tempDir.path}/keep.txt')
        ..writeAsStringSync('keep me');
      final link = Link('${tempDir.path}/link.sock')..createSync(regFile.path);
      final server = IpcServer(_buildTransport());
      try {
        await _expectRpcCode(server.listen('unix://${regFile.path}'), 9);
        expect(regFile.existsSync(), isTrue);
        expect(regFile.readAsStringSync(), equals('keep me'));

        await _expectRpcCode(server.listen('unix://${link.path}'), 9);
        expect(
          FileSystemEntity.typeSync(link.path, followLinks: false),
          equals(FileSystemEntityType.link),
        );
      } finally {
        await server.stop();
      }
    });

    test('13. GOAWAY(DRAIN) drains in-flight; GOAWAY(FORCE) aborts (code 14)',
        () async {
      final drainServer = IpcServer(_buildTransport());
      final drainEp = await drainServer.listen('tcp://127.0.0.1:0');
      final drainClient = await IpcClient.connect(drainEp);
      try {
        final inFlight =
            unary(drainClient, _waitMethod, 80, _intCodec, _intCodec);
        await Future<void>.delayed(const Duration(milliseconds: 15));
        final stopping =
            drainServer.gracefulStop(timeout: const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 15));
        await _expectRpcCode(
          drainClient.open(_unaryMethod),
          14,
        );
        expect(await inFlight, equals(80));
        await stopping;
      } finally {
        await drainClient.close();
        await drainServer.stop();
      }

      final forceServer = IpcServer(_buildTransport());
      final forceEp = await forceServer.listen('tcp://127.0.0.1:0');
      final forceClient = await IpcClient.connect(forceEp);
      try {
        final inFlight = _expectRpcCode(
          unary(forceClient, _waitMethod, 0, _intCodec, _intCodec),
          14,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await forceServer.stop();
        await inFlight;
      } finally {
        await forceClient.close();
      }
    });

    test('14. spawn + serveChild round-trip and early child exit detection',
        () async {
      final childScript = File('${tempDir.path}/child.dart')
        ..writeAsStringSync('''
import 'dart:typed_data';
import 'package:synurang/module.dart';

Future<void> main() async {
  final t = InProcessTransport();
  final srv = IpcServer(t);
  srv.register(const Method('/echo/Unary'), (call) async {
    final req = await call.recv();
    await call.send(req ?? Uint8List(0));
  });
  srv.register(const Method('/echo/Server', responseStream: true), (call) async {
    await call.recv();
    for (var i = 0; i < 3; i++) {
      await call.send(Uint8List.fromList([i]));
    }
  });
  srv.register(const Method('/echo/Client', requestStream: true), (call) async {
    var sum = 0;
    await for (final chunk in call.requests) {
      if (chunk.isNotEmpty) sum += chunk[0];
    }
    await call.send(Uint8List.fromList([sum]));
  });
  srv.register(
    const Method('/echo/Bidi', requestStream: true, responseStream: true),
    (call) async {
      await for (final chunk in call.requests) {
        await call.send(chunk);
      }
    },
  );
  await srv.serveChild();
}
''');
      final proc = await IpcClient.spawn(
        Platform.resolvedExecutable,
        arguments: [
          '--packages=${Directory.current.path}/.dart_tool/package_config.json',
          childScript.path,
        ],
      );
      try {
        final rawCodec = Codec<Uint8List>(encode: (b) => b, decode: (b) => b);
        expect(
          await unary(
            proc.client,
            const Method('/echo/Unary'),
            Uint8List.fromList([1, 2, 3]),
            rawCodec,
            rawCodec,
          ),
          equals(Uint8List.fromList([1, 2, 3])),
        );
        final ss = await serverStream(
          proc.client,
          const Method('/echo/Server', responseStream: true),
          Uint8List(0),
          rawCodec,
          rawCodec,
        ).toList();
        expect(ss.map((b) => b.single).toList(), equals([0, 1, 2]));
        final cs = await clientStream(
          proc.client,
          const Method('/echo/Client', requestStream: true),
          Stream.fromIterable([
            Uint8List.fromList([10]),
            Uint8List.fromList([20]),
            Uint8List.fromList([15]),
          ]),
          rawCodec,
          rawCodec,
        );
        expect(cs.single, equals(45));
        final bidi = await duplex(
          proc.client,
          const Method('/echo/Bidi', requestStream: true, responseStream: true),
          rawCodec,
          rawCodec,
        );
        await bidi.send(Uint8List.fromList([99]));
        expect((await bidi.recv())!.single, equals(99));
        await bidi.halfClose();
        expect(await bidi.recv(), isNull);
        await bidi.close();
      } finally {
        await proc.close();
      }

      // Early exit detection
      await _expectRpcCode(
        IpcClient.spawn(
          Platform.isWindows ? 'cmd' : '/bin/sh',
          arguments: Platform.isWindows ? ['/c', 'exit 7'] : ['-c', 'exit 7'],
        ),
        14,
      );
    });

    test(
      'FdByteStream socketpair round-trip',
      skip: Platform.isWindows ? 'Raw FD IPC is Unix-only' : false,
      () async {
      final pair = _createUnixSocketPair();
      final a = await FdByteStream.fromFd(pair[0]);
      final b = await FdByteStream.fromFd(pair[1]);
      try {
        final received = Completer<Uint8List>();
        final sub = b.incoming.listen(
          (data) {
            if (!received.isCompleted) received.complete(data);
          },
          onError: (Object err) {
            if (!received.isCompleted) received.completeError(err);
          },
        );
        final payload = Uint8List.fromList(utf8.encode('hello-socketpair'));
        a.send(payload);
        await a.flush();
        expect(await received.future.timeout(const Duration(seconds: 2)),
            equals(payload));
        await sub.cancel();
      } finally {
        await a.close();
        await b.close();
      }
    });

    test('InProcessTransport openDirect metadata, trailers, and hasShape=false',
        () async {
      final transport = _buildTransport();
      try {
        final call = await transport.openDirect(
          const Method('/synurang.test.Calls/Unary', responseStream: true),
          options: CallOptions(
            metadata: [MetadataEntry.text('x-client-tag', 'inproc')],
          ),
          hasShape: false,
        );
        await call.send(_intCodec.encode(5));
        await call.halfClose();
        expect(_intCodec.decode((await call.recv())!), equals(5));
        expect(await call.recv(), isNull);
        expect(
          call.trailers.single.textValue,
          equals('inproc'),
        );
        await call.close();
      } finally {
        await transport.close();
      }
    });

    test(
      'regression: UDS .sock deleted after stop() and live UDS refused',
      skip: Platform.isWindows ? 'Unix domain sockets are Unix-only in Dart' : false,
      () async {
      final sockPath = '${tempDir.path}/lifecycle.sock';
      final server1 = IpcServer(_buildTransport());
      final ep = await server1.listen('unix://$sockPath');
      expect(ep, equals('unix://$sockPath'));
      expect(
        FileSystemEntity.typeSync(sockPath, followLinks: false),
        equals(FileSystemEntityType.unixDomainSock),
      );

      // Second server refusing to overwrite a LIVE listening Unix socket -> code 9
      final server2 = IpcServer(_buildTransport());
      try {
        await _expectRpcCode(server2.listen('unix://$sockPath'), 9);
      } finally {
        await server2.stop();
      }

      // First server is still serving cleanly
      final client = await IpcClient.connect(ep);
      try {
        expect(
          await unary(client, _unaryMethod, 17, _intCodec, _intCodec),
          equals(17),
        );
      } finally {
        await client.close();
      }

      // After stop(), UDS .sock file MUST be unlinked!
      await server1.stop();
      expect(
        FileSystemEntity.typeSync(sockPath, followLinks: false),
        equals(FileSystemEntityType.notFound),
      );
    });

    test('regression: oversized helloMetadata fails cleanly (no unhandled error)',
        () async {
      final server = IpcServer(
        _buildTransport(),
        options: const IpcServerOptions(maxFramePayload: 1024),
      );
      final ep = await server.listen('tcp://127.0.0.1:0');
      final unhandledErrors = <Object>[];
      try {
        await runZonedGuarded(
          () async {
            await _expectRpcCode(
              IpcClient.connect(
                ep,
                options: IpcClientOptions(
                  maxFramePayload: 1024,
                  helloMetadata: [MetadataEntry('x-huge', Uint8List(4096))],
                ),
              ),
              8,
            );
            // Allow microtasks/timers to settle to catch any leaked async errors.
            await Future<void>.delayed(const Duration(milliseconds: 50));
          },
          (error, stack) => unhandledErrors.add(error),
        );
        expect(unhandledErrors, isEmpty);
      } finally {
        await server.stop();
      }
    });

    test('regression: pipelined second HELLO cannot bypass handshake rejection',
        () async {
      final server = IpcServer(
        _buildTransport(),
        options: IpcServerOptions(
          handshake: (info) {
            final ok = info.metadata.any(
              (e) => e.key == 'x-token' && e.textValue == 'good',
            );
            return ok
                ? const IpcHandshakeDecision(status: 0)
                : const IpcHandshakeDecision(status: 256, message: 'nope');
          },
        ),
      );
      final ep = await server.listen('tcp://127.0.0.1:0');
      final uri = Uri.parse(ep);
      final raw = await Socket.connect(uri.host, uri.port);
      try {
        final badHello = encodeIpcFrame(
          encodeHelloFrame(metadata: [MetadataEntry.text('x-token', 'bad')]),
          maxHandshakePayload,
        );
        final goodHello = encodeIpcFrame(
          encodeHelloFrame(metadata: [MetadataEntry.text('x-token', 'good')]),
          maxHandshakePayload,
        );
        final openFrame = encodeIpcFrame(
          encodeOpenFrame(
            1,
            const OpenPayload(
              requestStream: false,
              responseStream: false,
              hasShape: true,
              hasTimeout: false,
              timeoutMs: 0,
              path: '/synurang.test.Calls/Unary',
            ),
          ),
          maxIpcFramePayload,
        );
        // Send bad HELLO + good HELLO + OPEN in a single pipelined TCP write.
        raw.add(Uint8List.fromList([...badHello, ...goodHello, ...openFrame]));
        await raw.flush();

        final decoder = FrameDecoder(maxIpcFramePayload);
        final received = <IpcFrame>[];
        await for (final chunk in raw.timeout(const Duration(seconds: 2))) {
          received.addAll(decoder.addChunk(Uint8List.fromList(chunk)));
        }
        // Server must emit ONLY the single rejecting HELLO_ACK (status normalized to 1).
        expect(received, hasLength(1));
        expect(received.single.kind, equals(ipcKindHelloAck));
        final ack = decodeHelloAckPayload(received.single.payload);
        expect(ack.status, equals(1));
        expect(ack.message, equals('nope'));
      } finally {
        raw.destroy();
        await server.stop();
      }
    });

    test('regression: RpcError(0)/RpcError(256) clamped to 2 and 2nd recv() rethrows',
        () async {
      final transport = InProcessTransport();
      const zeroMethod = Method('/test/Zero');
      const overflowMethod = Method('/test/Overflow');
      transport.register(zeroMethod, (call) async {
        await call.recv();
        throw RpcError(0, 'zero error code');
      });
      transport.register(overflowMethod, (call) async {
        await call.recv();
        throw RpcError(256, 'overflow error code');
      });

      final server = IpcServer(transport);
      final ep = await server.listen('tcp://127.0.0.1:0');
      final client = await IpcClient.connect(ep);
      try {
        final err0 = await _expectRpcCode(
          unary(client, zeroMethod, 1, _intCodec, _intCodec),
          2,
        );
        expect(err0.message, contains('zero error code'));

        final err256 = await _expectRpcCode(
          unary(client, overflowMethod, 1, _intCodec, _intCodec),
          2,
        );
        expect(err256.message, contains('overflow error code'));

        // Second IpcCall.recv() after terminal error must rethrow, not return null.
        final call = await client.open(overflowMethod);
        await call.send(_intCodec.encode(1));
        await call.halfClose();
        final first = await _expectRpcCode(call.recv(), 2);
        final second = await _expectRpcCode(call.recv(), 2);
        expect(second.message, equals(first.message));
        await call.close();
      } finally {
        await client.close();
        await server.stop();
      }
    });

    test('regression: oversized TERMINAL trailers fallback keeps connection alive',
        () async {
      final transport = InProcessTransport();
      const bigTrailerMethod = Method('/test/BigTrailer');
      transport.register(bigTrailerMethod, (call) async {
        await call.recv();
        call.context.setTrailer('x-huge', Uint8List(2048));
        await call.send(_intCodec.encode(1));
      });
      transport.register(_unaryMethod, (call) async {
        final raw = await call.recv();
        await call.send(raw ?? Uint8List(0));
      });

      final server = IpcServer(
        transport,
        options: const IpcServerOptions(maxFramePayload: 1024),
      );
      final ep = await server.listen('tcp://127.0.0.1:0');
      final client = await IpcClient.connect(
        ep,
        options: const IpcClientOptions(maxFramePayload: 1024),
      );
      try {
        await _expectRpcCode(
          unary(client, bigTrailerMethod, 1, _intCodec, _intCodec),
          8,
        );
        // Multiplexed connection must remain healthy for subsequent RPCs!
        expect(
          await unary(client, _unaryMethod, 55, _intCodec, _intCodec),
          equals(55),
        );
      } finally {
        await client.close();
        await server.stop();
      }
    });

    test('regression: maxConcurrentCalls limit and slowloris pre-handshake stop()',
        () async {
      final server = IpcServer(
        _buildTransport(),
        options: const IpcServerOptions(maxConcurrentCalls: 1),
      );
      final ep = await server.listen('tcp://127.0.0.1:0');
      final uri = Uri.parse(ep);
      final slowloris = await Socket.connect(uri.host, uri.port);
      final client = await IpcClient.connect(ep);
      try {
        final holdCall = await client.open(_waitMethod);
        await holdCall.send(_intCodec.encode(0));
        await holdCall.halfClose();
        await Future<void>.delayed(const Duration(milliseconds: 25));

        // Second concurrent call rejected with code 8
        await _expectRpcCode(
          unary(client, _unaryMethod, 5, _intCodec, _intCodec),
          8,
        );

        holdCall.cancel();
        await holdCall.close();

        // stop() must close slowloris pre-handshake connection promptly without GOAWAY
        final slowBytes = <int>[];
        final slowDone = slowloris.listen(slowBytes.addAll).asFuture<void>();
        await server.stop().timeout(const Duration(seconds: 2));
        await slowDone.timeout(const Duration(seconds: 2));
        expect(slowBytes, isEmpty);
      } finally {
        slowloris.destroy();
        await client.close();
        await server.stop();
      }
    });

    test('regression: invalid FD rejected and FdByteStream close under full buffer',
        () async {
      if (Platform.isWindows) {
        await _expectRpcCode(FdByteStream.fromFd(0), 12);
        return;
      }
      // Negative FD and invalid/unopened FD both rejected with code 3
      await _expectRpcCode(FdByteStream.fromFd(-1), 3);
      await _expectRpcCode(FdByteStream.fromFd(999999), 3);

      // Fill kernel send buffer on a socketpair with nobody reading, then close()
      // must wake writer isolate immediately and fail pending flush with code 14!
      final pair = _createUnixSocketPair();
      final writer = await FdByteStream.fromFd(pair[0]);
      try {
        final chunk = Uint8List(65536);
        for (var i = 0; i < 128; i++) {
          writer.send(chunk);
        }
        final pendingFlush = writer.flush();
        // Attach error handler immediately so it never becomes unhandled.
        final flushResult = _expectRpcCode(pendingFlush, 14);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await writer.close().timeout(const Duration(seconds: 2));
        await flushResult.timeout(const Duration(seconds: 2));
      } finally {
        await writer.close();
        _closeRawFd(pair[1]);
      }
    });

    test('regression: spawn() applies handshakeTimeout to hung child', () async {
      await _expectRpcCode(
        IpcClient.spawn(
          Platform.isWindows ? 'cmd' : '/bin/sh',
          arguments: Platform.isWindows
              ? ['/c', 'ping -n 11 127.0.0.1 >nul']
              : ['-c', 'sleep 10'],
          options: const IpcClientOptions(
            handshakeTimeout: Duration(milliseconds: 120),
          ),
        ),
        4,
      );
    });
  });
}
