import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:synurang/module.dart';

import 'conformance.pb.dart';
import 'conformance_client.dart';

Value _val(int n) => Value(value: n);

void _equal(Object? actual, Object? expected, String label) {
  if (actual != expected) {
    throw StateError('$label: expected $expected, got $actual');
  }
}

Future<RpcError> _expectCode(
  Future<Object?> future,
  int code,
  String label,
) async {
  try {
    await future;
  } on RpcError catch (error) {
    if (error.code != code) {
      throw StateError('$label: expected code $code, got $error');
    }
    return error;
  }
  throw StateError('$label: expected RpcError($code), got success');
}

final class _CallsImpl implements CallsService {
  @override
  Future<Value> unary(Value request, CallContext context) async {
    for (final entry in context.metadata) {
      if (entry.key == 'x-client-tag') {
        context.setTrailer('x-server-echo', entry.value);
      } else if (entry.key == 'x-bin-tag-bin') {
        context.setTrailer('x-bin-echo-bin', entry.value);
      }
    }
    if (request.value == -1) {
      throw RpcError(
        7,
        'Error after response',
        encodeCoreError(7, 'Error after response', code: 42),
      );
    }
    return request;
  }

  @override
  Stream<Value> server(Value request, CallContext context) async* {
    for (var i = 0; i < request.value; i++) {
      context.throwIfCancelled();
      yield _val(i);
    }
  }

  @override
  Future<Value> client(Stream<Value> request, CallContext context) async {
    var sum = 0;
    await for (final item in request) {
      if (item.value == -2) return _val(42);
      sum += item.value;
    }
    return _val(sum);
  }

  @override
  Stream<Value> bidi(Stream<Value> request, CallContext context) => request;

  @override
  Future<Value> wait(Value request, CallContext context) async {
    if (request.value > 0) {
      await Future.any([
        context.cancelled,
        Future<void>.delayed(Duration(milliseconds: request.value)),
      ]);
      context.throwIfCancelled();
      return request;
    }
    await context.cancelled;
    context.throwIfCancelled();
    return request;
  }

  @override
  Future<Value> fail(Value request, CallContext context) async {
    throw RpcError(
      7,
      'Permission denied by provider',
      encodeCoreError(7, 'Permission denied by provider', code: 42),
    );
  }
}

IpcServer _buildServer() {
  final transport = InProcessTransport();
  registerCalls(transport, _CallsImpl());
  transport.register(const Method('/synurang.test.Calls/ErrorAfterResponse'),
      (call) async {
    final req = await call.recv() ?? Uint8List(0);
    await call.send(req);
    throw RpcError(
      7,
      'Error after response',
      encodeCoreError(7, 'Error after response', code: 42),
    );
  });
  return IpcServer(transport);
}

Future<void> _runClientSuite(IpcClient client) async {
  final calls = CallsClient(client);

  // Unary empty & non-empty
  _equal((await calls.unary(_val(0))).value, 0, 'unary(0)');
  _equal((await calls.unary(_val(42))).value, 42, 'unary(42)');

  // Metadata + binary -bin metadata -> trailer echo
  final binTag = Uint8List.fromList([0x00, 0xFF, 0xFE, 0x01]);
  final mdCall = await client.open(
    const Method('/synurang.test.Calls/Unary'),
    options: CallOptions(
      metadata: [
        MetadataEntry.text('x-client-tag', 'dart-e2e'),
        MetadataEntry('x-bin-tag-bin', binTag),
      ],
    ),
  );
  await mdCall.send(_val(7).writeToBuffer());
  await mdCall.halfClose();
  _equal(Value.fromBuffer((await mdCall.recv())!).value, 7, 'md unary');
  _equal(await mdCall.recv(), null, 'md eof');
  final echoed = mdCall.trailers
      .where((e) => e.key == 'x-server-echo')
      .map((e) => e.textValue)
      .toList();
  _equal(echoed.join(','), 'dart-e2e', 'md trailer');
  final binEcho = mdCall.trailers
      .where((e) => e.key == 'x-bin-echo-bin')
      .map((e) => e.value)
      .toList();
  if (binEcho.length != 1 || binEcho[0].length != binTag.length) {
    throw StateError('x-bin-echo-bin missing or wrong length');
  }
  for (var i = 0; i < binTag.length; i++) {
    _equal(binEcho[0][i], binTag[i], 'x-bin-echo-bin[$i]');
  }
  await mdCall.close();

  // Server stream
  var count = 0;
  await for (final item in calls.server(_val(12))) {
    _equal(item.value, count++, 'server stream');
  }
  _equal(count, 12, 'server stream count');

  // Client stream + early finish with stalled input
  _equal(
    (await calls.client(Stream.fromIterable(List.generate(10, _val)))).value,
    45,
    'client stream sum',
  );
  final stalled = StreamController<Value>();
  stalled.add(_val(-2));
  _equal(
    (await calls.client(stalled.stream).timeout(const Duration(seconds: 2)))
        .value,
    42,
    'client early finish',
  );
  await stalled.close();

  // Bidi
  final bidi = await calls.bidi();
  try {
    for (var i = 0; i < 8; i++) {
      await bidi.send(_val(i));
      _equal((await bidi.recv())?.value, i, 'bidi[$i]');
    }
    await bidi.halfClose();
    _equal(await bidi.recv(), null, 'bidi eof');
  } finally {
    await bidi.close();
  }

  // Concurrent unary (16)
  final parallel = await Future.wait(
    List.generate(16, (i) => calls.unary(_val(i))),
  );
  for (var i = 0; i < 16; i++) {
    _equal(parallel[i].value, i, 'concurrent[$i]');
  }

  // Errors, unknown method, timeout, cancel
  final failErr = await _expectCode(calls.fail(_val(0)), 7, 'fail');
  if (failErr.details.isEmpty) {
    throw StateError('fail: expected non-empty core.v1.Error details');
  }
  await _expectCode(calls.unary(_val(-1)), 7, 'unary(-1)');
  final rawCodec = Codec<Uint8List>(encode: (b) => b, decode: (b) => b);
  await _expectCode(
    unary(
      client,
      const Method('/synurang.test.Calls/ErrorAfterResponse'),
      _val(5).writeToBuffer(),
      rawCodec,
      rawCodec,
    ),
    7,
    'ErrorAfterResponse',
  );
  await _expectCode(
    unary(
      client,
      const Method('/unknown.Svc/X'),
      Uint8List(0),
      rawCodec,
      rawCodec,
    ),
    12,
    'unknown method',
  );
  await _expectCode(
    calls.wait(
      _val(0),
      options: const CallOptions(timeout: Duration(milliseconds: 40)),
    ),
    4,
    'timeout',
  );
  final token = CancellationToken();
  final cancelFuture = _expectCode(
    calls.wait(_val(0), options: CallOptions(cancellation: token)),
    1,
    'cancel',
  );
  Timer(const Duration(milliseconds: 25), token.cancel);
  await cancelFuture;
}

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln(
      'Usage: dart_peer.dart --listen <ep> | --child | --connect <ep> | --spawn <exe> [args...]',
    );
    exit(2);
  }
  switch (args[0]) {
    case '--listen':
      final server = _buildServer();
      final ep = await server.listen(args[1]);
      stdout.writeln('READY:$ep');
      await stdout.flush();
      final done = Completer<void>();
      final subs = <StreamSubscription<ProcessSignal>>[];
      void onSignal(ProcessSignal _) {
        if (done.isCompleted) return;
        done.complete();
        unawaited(server.gracefulStop(timeout: const Duration(seconds: 3)));
      }
      subs.add(ProcessSignal.sigint.watch().listen(onSignal));
      if (!Platform.isWindows) {
        subs.add(ProcessSignal.sigterm.watch().listen(onSignal));
      }
      await done.future;
      for (final sub in subs) {
        await sub.cancel();
      }
    case '--child':
      await _buildServer().serveChild();
    case '--connect':
      final client = await IpcClient.connect(args[1]);
      try {
        await _runClientSuite(client);
      } finally {
        await client.close();
      }
    case '--spawn':
      final proc = await IpcClient.spawn(
        args[1],
        arguments: args.sublist(2),
      );
      try {
        await _runClientSuite(proc.client);
      } finally {
        await proc.close();
      }
    default:
      stderr.writeln('Unknown flag: ${args[0]}');
      exit(2);
  }
}
