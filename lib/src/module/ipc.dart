import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'core.dart';
import 'in_process.dart';
import 'ipc_fd_ffi.dart';
import 'ipc_wire.dart';

export 'ipc_wire.dart'
    show
        envVarIpc,
        ipcProtocolVersion,
        maxHandshakePayload,
        maxIpcFramePayload,
        minIpcFramePayload;

int _normalizeErrorCode(int code) => (code >= 1 && code <= 16) ? code : 2;

int _handshakeMaxPayload(int maxFramePayload) =>
    maxFramePayload < maxHandshakePayload
        ? maxFramePayload
        : maxHandshakePayload;

final class _ParsedEndpoint {
  final bool isUnix;
  final String host;
  final int port;
  const _ParsedEndpoint.unix(this.host)
      : isUnix = true,
        port = 0;
  const _ParsedEndpoint.tcp(this.host, this.port) : isUnix = false;
}

_ParsedEndpoint _parseEndpoint(String raw) {
  final endpoint = raw.trim();
  if (endpoint.isEmpty) {
    throw RpcError(3, 'Empty IPC endpoint');
  }
  if (endpoint.startsWith('pipe://') ||
      endpoint.startsWith('pipe:') ||
      endpoint.startsWith(r'\\.\pipe\')) {
    throw RpcError(
      12,
      'Named pipe IPC is not supported by pure Dart dart:io',
    );
  }
  if (endpoint.startsWith('unix://')) {
    final path = endpoint.substring('unix://'.length);
    if (path.isEmpty) {
      throw RpcError(3, 'Empty unix socket path');
    }
    return _ParsedEndpoint.unix(path);
  }
  if (endpoint.startsWith('tcp://')) {
    final addr = endpoint.substring('tcp://'.length);
    if (addr.isEmpty) {
      throw RpcError(3, 'Empty TCP address');
    }
    late final String host;
    late final String portStr;
    if (addr.startsWith('[')) {
      final closeIdx = addr.indexOf(']');
      if (closeIdx < 0 ||
          closeIdx + 1 >= addr.length ||
          addr[closeIdx + 1] != ':') {
        throw RpcError(3, 'Invalid IPv6 TCP endpoint: $endpoint');
      }
      host = addr.substring(1, closeIdx);
      portStr = addr.substring(closeIdx + 2);
    } else {
      final colonIdx = addr.lastIndexOf(':');
      if (colonIdx <= 0) {
        throw RpcError(3, 'Invalid TCP endpoint (expected host:port): $endpoint');
      }
      host = addr.substring(0, colonIdx);
      portStr = addr.substring(colonIdx + 1);
    }
    final port = int.tryParse(portStr);
    if (port == null || port < 0 || port > 65535) {
      throw RpcError(3, 'Invalid TCP port in endpoint: $endpoint');
    }
    return _ParsedEndpoint.tcp(host, port);
  }
  if (endpoint.contains('://')) {
    throw RpcError(3, 'Unsupported IPC endpoint scheme: $endpoint');
  }
  return _ParsedEndpoint.unix(endpoint);
}

String _formatTcpEndpoint(InternetAddress address, int port) {
  final host = address.address;
  return address.type == InternetAddressType.IPv6
      ? 'tcp://[$host]:$port'
      : 'tcp://$host:$port';
}

Future<SocketByteStream> _dialEndpoint(_ParsedEndpoint parsed) async {
  try {
    if (parsed.isUnix) {
      final socket = await Socket.connect(
        InternetAddress(parsed.host, type: InternetAddressType.unix),
        0,
      );
      return SocketByteStream(socket, isTcp: false);
    }
    final socket = await Socket.connect(parsed.host, parsed.port);
    return SocketByteStream(socket, isTcp: true);
  } on SocketException catch (error) {
    throw RpcError(14, 'IPC connect failed: ${error.message}');
  }
}

Future<void> _prepareUnixSocketPath(String path) async {
  final parent = File(path).parent;
  if (!parent.existsSync()) {
    try {
      parent.createSync(recursive: true);
    } on Object catch (error) {
      throw RpcError(13, 'Failed to create socket directory: $error');
    }
    chmodUnixPath(parent.path, 0x1C0); // 0700
  }
  final entityType = FileSystemEntity.typeSync(path, followLinks: false);
  if (entityType == FileSystemEntityType.notFound) return;
  if (entityType == FileSystemEntityType.unixDomainSock) {
    Socket? probe;
    try {
      probe = await Socket.connect(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
        timeout: const Duration(milliseconds: 200),
      );
    } on SocketException catch (error) {
      final errno = error.osError?.errorCode;
      // ECONNREFUSED (111 Linux/Android, 61 macOS/iOS) or ENOENT (2) -> stale.
      if (errno == 111 || errno == 61 || errno == 2) {
        try {
          File(path).deleteSync();
        } on Object catch (delErr) {
          throw RpcError(13, 'Failed to remove stale socket $path: $delErr');
        }
        return;
      }
      throw RpcError(
        9,
        'Refusing to unlink Unix socket $path (probe failed: ${error.message})',
      );
    }
    probe.destroy();
    throw RpcError(9, 'Unix socket already in use by live server: $path');
  }
  throw RpcError(9, 'Refusing to overwrite non-socket path: $path');
}

final class IpcClientOptions {
  final List<MetadataEntry> helloMetadata;
  final Duration handshakeTimeout;
  final int maxFramePayload;
  const IpcClientOptions({
    this.helloMetadata = const [],
    this.handshakeTimeout = const Duration(seconds: 5),
    this.maxFramePayload = maxIpcFramePayload,
  });
}

final class _CallEvent {
  final Uint8List? data;
  final TerminalPayload? terminal;
  const _CallEvent.data(Uint8List this.data) : terminal = null;
  const _CallEvent.terminal(TerminalPayload this.terminal) : data = null;
}

final class IpcCall implements ByteCall {
  final IpcClient _client;
  final int _callId;
  final CallOptions _options;
  final Queue<_CallEvent> _events = Queue<_CallEvent>();
  Completer<void>? _waiter;
  Timer? _timer;
  bool _requestClosed = false;
  bool _halfClosed = false;
  bool _terminalObserved = false;
  bool _reading = false;
  bool _closed = false;
  RpcError? _localError;
  List<MetadataEntry> _trailers = const [];

  IpcCall._(this._client, this._callId, this._options) {
    _options.cancellation?.addListener(_onCancelToken);
    final timeout = _options.timeout;
    if (timeout != null) {
      if (timeout == Duration.zero) {
        cancel(4);
      } else {
        _timer = Timer(timeout, () => cancel(4));
      }
    }
  }

  List<MetadataEntry> get trailers => _trailers;

  void _onCancelToken() => cancel(1);

  void _detach() {
    _timer?.cancel();
    _timer = null;
    _options.cancellation?.removeListener(_onCancelToken);
  }

  void _wake() {
    final waiter = _waiter;
    _waiter = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
  }

  void _onData(Uint8List bytes) {
    if (_localError != null || _closed) return;
    _events.add(_CallEvent.data(bytes));
    _wake();
  }

  void _onTerminal(TerminalPayload payload) {
    _requestClosed = true;
    _detach();
    if (_localError != null || _closed) return;
    _events.add(_CallEvent.terminal(payload));
    _wake();
  }

  void _onTransportFailure(RpcError error) {
    _requestClosed = true;
    _detach();
    if (_terminalObserved || _events.any((e) => e.terminal != null)) return;
    _localError ??= error;
    _wake();
  }

  @override
  Future<void> send(Uint8List bytes) async {
    if (_localError != null) throw _localError!;
    if (_closed) throw rpcStatus(1);
    if (_requestClosed || _halfClosed) throw RequestClosedError();
    final frame = encodeIpcFrame(
      IpcFrame(_callId, ipcKindMessage, bytes),
      _client._maxFramePayload,
    );
    _client._sendRaw(frame);
  }

  @override
  Future<void> halfClose() async {
    if (_localError != null) throw _localError!;
    if (_closed) throw rpcStatus(1);
    if (_requestClosed || _halfClosed) return;
    _halfClosed = true;
    final frame = encodeIpcFrame(
      IpcFrame(_callId, ipcKindHalfClose, Uint8List(0)),
      _client._maxFramePayload,
    );
    _client._sendRaw(frame);
  }

  @override
  Future<Uint8List?> recv() async {
    if (_reading) throw StateError('Only one receive may be pending per call');
    _reading = true;
    try {
      while (true) {
        if (_localError != null) throw _localError!;
        if (_events.isNotEmpty) {
          final event = _events.removeFirst();
          if (event.data != null) return event.data!;
          final terminal = event.terminal!;
          _terminalObserved = true;
          _requestClosed = true;
          _trailers = terminal.trailers.isEmpty
              ? const []
              : List.unmodifiable(terminal.trailers);
          _detach();
          if (terminal.code != 0) {
            final wireCode = _normalizeErrorCode(terminal.code);
            _localError = rpcStatus(wireCode, terminal.details);
            throw _localError!;
          }
          return null;
        }
        if (_terminalObserved) return null;
        if (_closed) throw rpcStatus(1);
        final waiter = _waiter ??= Completer<void>();
        await waiter.future;
      }
    } finally {
      _reading = false;
    }
  }

  @override
  void cancel([int code = 1]) {
    if (_terminalObserved || _localError != null || _closed) return;
    final validCode = (code >= 1 && code <= 16) ? code : 1;
    _localError = rpcStatus(validCode);
    _requestClosed = true;
    _detach();
    _client._removeCall(_callId);
    _client._sendCancelBestEffort(_callId, validCode);
    _wake();
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    if (!_terminalObserved && _localError == null) {
      cancel(1);
    }
    _closed = true;
    _detach();
    _client._removeCall(_callId);
    _wake();
  }
}

final class IpcProcess {
  final Process process;
  final IpcClient client;
  Future<void>? _closeFuture;

  IpcProcess._(this.process, this.client);

  Future<void> close() => _closeFuture ??= _closeImpl();

  Future<void> _closeImpl() async {
    try {
      await client.close();
    } on Object {
      // Proceed to terminate child process.
    }
    try {
      process.kill();
    } on Object {
      // Process may already have exited.
    }
    try {
      await process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      try {
        process.kill(ProcessSignal.sigkill);
      } on Object {
        // Ignore.
      }
      await process.exitCode.catchError((Object _) => -1);
    }
  }
}

final class IpcClient implements ModuleHost {
  final IpcByteStream _stream;
  final int _maxFramePayload;
  final FrameDecoder _decoder;
  final Map<int, IpcCall> _calls = {};
  Completer<HelloAckPayload>? _handshakeCompleter;
  List<MetadataEntry> _helloMetadata = const [];
  int _nextCallId = 1;
  bool _draining = false;
  bool _closed = false;
  Future<void>? _closing;

  IpcClient._(this._stream, this._maxFramePayload)
      : _decoder = FrameDecoder(_handshakeMaxPayload(_maxFramePayload));

  bool get isAlive => !_closed;
  bool get isDraining => _draining;
  List<MetadataEntry> get helloMetadata => _helloMetadata;

  static Future<IpcClient> connect(
    String endpoint, {
    IpcClientOptions options = const IpcClientOptions(),
  }) async {
    validateIpcMaxPayload(options.maxFramePayload);
    final parsed = _parseEndpoint(endpoint);
    final stream = await _dialEndpoint(parsed);
    return _fromStream(stream, options);
  }

  static Future<IpcClient> fromSocket(
    Socket socket, {
    IpcClientOptions options = const IpcClientOptions(),
  }) async {
    validateIpcMaxPayload(options.maxFramePayload);
    final isTcp = socket.address.type == InternetAddressType.IPv4 ||
        socket.address.type == InternetAddressType.IPv6;
    return _fromStream(SocketByteStream(socket, isTcp: isTcp), options);
  }

  static Future<IpcProcess> spawn(
    String executable, {
    List<String> arguments = const [],
    String? workingDirectory,
    Map<String, String>? environment,
    IpcClientOptions options = const IpcClientOptions(),
  }) async {
    validateIpcMaxPayload(options.maxFramePayload);
    Directory? tempDir;
    ServerSocket? server;
    Process? process;
    Socket? acceptedSocket;
    try {
      final String endpoint;
      if (Platform.isWindows) {
        server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        endpoint = 'tcp://127.0.0.1:${server.port}';
      } else {
        tempDir = Directory.systemTemp.createTempSync('synurang-ipc-');
        chmodUnixPath(tempDir.path, 0x1C0); // 0700
        final sockPath = '${tempDir.path}/ipc.sock';
        server = await ServerSocket.bind(
          InternetAddress(sockPath, type: InternetAddressType.unix),
          0,
        );
        chmodUnixPath(sockPath, 0x180); // 0600
        endpoint = 'unix://$sockPath';
      }

      final env = <String, String>{
        ...Platform.environment,
        if (environment != null) ...environment,
        envVarIpc: endpoint,
      };
      final acceptFuture = server.first.then((socket) {
        acceptedSocket = socket;
        return socket;
      });
      unawaited(acceptFuture.then((_) {}, onError: (Object _) {}));

      process = await Process.start(
        executable,
        arguments,
        workingDirectory: workingDirectory,
        environment: env,
        mode: ProcessStartMode.inheritStdio,
      );
      final exitFuture = process.exitCode;

      final firstResult = await Future.any<Object>([
        acceptFuture.then<Object>((socket) => socket),
        exitFuture.then<Object>((code) => code),
      ]).timeout(
        options.handshakeTimeout,
        onTimeout: () => throw RpcError(
          4,
          'Timed out waiting for child process to connect',
        ),
      );
      if (firstResult is int) {
        throw RpcError(
          14,
          'Child process exited with code $firstResult before connecting',
        );
      }
      final socket = firstResult as Socket;
      if (Platform.isWindows && !socket.remoteAddress.isLoopback) {
        socket.destroy();
        acceptedSocket = null;
        throw RpcError(7, 'Rejected non-loopback IPC spawn connection');
      }
      await server.close();
      server = null;
      if (tempDir != null) {
        try {
          tempDir.deleteSync(recursive: true);
        } on Object {
          // Best effort cleanup after socket is accepted.
        }
        tempDir = null;
      }
      final isTcp = Platform.isWindows;
      // Ownership transfers to SocketByteStream/_fromStream.
      acceptedSocket = null;
      final client = await _fromStream(
        SocketByteStream(socket, isTcp: isTcp),
        options,
      );
      return IpcProcess._(process, client);
    } on Object {
      if (acceptedSocket != null) {
        try {
          acceptedSocket!.destroy();
        } on Object {
          // Ignore.
        }
      }
      if (server != null) {
        try {
          await server.close();
        } on Object {
          // Ignore.
        }
      }
      if (process != null) {
        try {
          process.kill();
        } on Object {
          // Ignore.
        }
        unawaited(process.exitCode.catchError((Object _) => -1));
      }
      if (tempDir != null) {
        try {
          tempDir.deleteSync(recursive: true);
        } on Object {
          // Ignore.
        }
      }
      rethrow;
    }
  }

  static Future<IpcClient> _fromStream(
    IpcByteStream stream,
    IpcClientOptions options,
  ) async {
    final client = IpcClient._(stream, options.maxFramePayload);
    final ackCompleter = Completer<HelloAckPayload>();
    unawaited(ackCompleter.future.then((_) {}, onError: (Object _) {}));
    client._handshakeCompleter = ackCompleter;
    client._startReader();

    try {
      final helloFrame = encodeIpcFrame(
        encodeHelloFrame(metadata: options.helloMetadata),
        _handshakeMaxPayload(options.maxFramePayload),
      );
      stream.send(helloFrame);
      await stream.flush();

      final ack = await ackCompleter.future.timeout(
        options.handshakeTimeout,
        onTimeout: () => throw RpcError(4, 'SIPC handshake timed out'),
      );
      if (ack.version != ipcProtocolVersion) {
        throw RpcError(13, 'Unsupported SIPC version: ${ack.version}');
      }
      if (ack.status != 0) {
        throw RpcError(
          7,
          ack.message.isEmpty ? 'Handshake rejected' : ack.message,
        );
      }
      client._helloMetadata = ack.metadata.isEmpty
          ? const []
          : List.unmodifiable(ack.metadata);
      return client;
    } on Object {
      client._handshakeCompleter = null;
      await client.close();
      rethrow;
    } finally {
      client._handshakeCompleter = null;
    }
  }

  void _startReader() {
    _stream.incoming.listen(
      (chunk) {
        if (_closed) return;
        try {
          _decoder.feed(chunk, (frame) {
            if (_closed) return false;
            _handleFrame(frame);
            return !_closed;
          });
        } on RpcError catch (error) {
          _failConnection(error);
        } on Object catch (error) {
          _failConnection(RpcError(14, 'IPC decode error: $error'));
        }
      },
      onError: (Object error) {
        _failConnection(
          error is RpcError ? error : RpcError(14, 'IPC read error: $error'),
        );
      },
      onDone: () {
        _failConnection(RpcError(14, 'IPC connection closed'));
      },
      cancelOnError: true,
    );
  }

  void _handleFrame(IpcFrame frame) {
    final handshake = _handshakeCompleter;
    if (handshake != null && !handshake.isCompleted) {
      if (frame.callId != 0 || frame.kind != ipcKindHelloAck) {
        _handshakeCompleter = null;
        handshake.completeError(
          RpcError(13, 'Expected HELLO_ACK frame during handshake'),
        );
        return;
      }
      try {
        final ack = decodeHelloAckPayload(frame.payload);
        _handshakeCompleter = null;
        if (ack.version == ipcProtocolVersion && ack.status == 0) {
          _decoder.maxFramePayload = _maxFramePayload;
        } else {
          _closed = true;
        }
        handshake.complete(ack);
      } on Object catch (error) {
        _handshakeCompleter = null;
        handshake.completeError(error);
      }
      return;
    }

    switch (frame.kind) {
      case ipcKindMessage:
        final call = _calls[frame.callId];
        if (call != null) call._onData(frame.payload);
      case ipcKindTerminal:
        final call = _calls.remove(frame.callId);
        if (call != null) {
          try {
            call._onTerminal(decodeTerminalPayload(frame.payload));
          } on RpcError catch (error) {
            call._onTransportFailure(error);
          }
        }
      case ipcKindGoAway:
        if (frame.callId != 0) {
          _failConnection(RpcError(13, 'GOAWAY frame must use call_id 0'));
          return;
        }
        try {
          final goAway = decodeGoAwayPayload(frame.payload);
          if (goAway.reason == ipcGoAwayDrain) {
            _draining = true;
          } else if (goAway.reason == ipcGoAwayForce) {
            final msg =
                goAway.message.isEmpty ? 'Server forced shutdown' : goAway.message;
            _failConnection(RpcError(14, msg));
          } else {
            _draining = true;
          }
        } on RpcError catch (error) {
          _failConnection(error);
        }
      default:
        break;
    }
  }

  void _failConnection(RpcError error) {
    final handshake = _handshakeCompleter;
    if (handshake != null && !handshake.isCompleted) {
      handshake.completeError(error);
    }
    if (_closed) return;
    _closed = true;
    final active = List.of(_calls.values);
    _calls.clear();
    for (final call in active) {
      call._onTransportFailure(error);
    }
    unawaited(_stream.close());
  }

  void _sendRaw(Uint8List frameBytes) {
    if (_closed) throw RpcError(14, 'IPC connection is closed');
    _stream.send(frameBytes);
  }

  void _sendCancelBestEffort(int callId, int code) {
    if (_closed) return;
    try {
      final frame = encodeIpcFrame(
        encodeCancelFrame(callId, code),
        _maxFramePayload,
      );
      _stream.send(frame);
    } on Object {
      // Best effort on cancel.
    }
  }

  void _removeCall(int callId) {
    _calls.remove(callId);
  }

  int _allocateCallId() {
    for (var i = 0; i < 65536; i++) {
      final id = _nextCallId;
      _nextCallId = (_nextCallId + 1) & 0xFFFFFFFF;
      if (_nextCallId == 0) _nextCallId = 1;
      if (id != 0 && !_calls.containsKey(id)) return id;
    }
    throw RpcError(8, 'Exhausted IPC call IDs');
  }

  @override
  Future<IpcCall> open(
    Method method, {
    CallOptions options = const CallOptions(),
  }) async {
    if (!method.path.startsWith('/') || method.path.contains('\x00')) {
      throw ArgumentError.value(method.path, 'method', 'Invalid RPC method path');
    }
    options.validate();
    if (_closed) throw RpcError(14, 'IPC connection is closed');
    if (_draining) throw RpcError(14, 'IPC server is draining');
    if (options.timeout == Duration.zero) {
      throw RpcError(4, 'Deadline exceeded');
    }

    final callId = _allocateCallId();
    // Validate and encode OPEN synchronously BEFORE registering the call so an
    // oversized OPEN fails immediately with code 8 without dangling state.
    final openFrame = encodeIpcFrame(
      encodeOpenFrame(
        callId,
        OpenPayload(
          requestStream: method.requestStream,
          responseStream: method.responseStream,
          hasShape: true,
          hasTimeout: options.timeout != null,
          timeoutMs:
              options.timeout != null ? durationToTimeoutMs(options.timeout!) : 0,
          path: method.path,
          metadata: options.metadata,
        ),
      ),
      _maxFramePayload,
    );

    final call = IpcCall._(this, callId, options);
    _calls[callId] = call;
    try {
      _sendRaw(openFrame);
    } on Object {
      _calls.remove(callId);
      call._detach();
      rethrow;
    }
    return call;
  }

  @override
  Future<void> close() => _closing ??= _closeImpl();

  Future<void> _closeImpl() async {
    _failConnection(RpcError(14, 'IPC client closed'));
    await _stream.close();
  }
}

final class IpcHandshakeInfo {
  final int version;
  final int flags;
  final List<MetadataEntry> metadata;
  const IpcHandshakeInfo(this.version, this.flags, this.metadata);
}

final class IpcHandshakeDecision {
  final int status;
  final String message;
  final List<MetadataEntry> metadata;
  const IpcHandshakeDecision({
    this.status = 0,
    this.message = '',
    this.metadata = const [],
  });
}

final class IpcServerOptions {
  final Duration handshakeTimeout;
  final int maxFramePayload;
  final int maxConnections;
  final int maxConcurrentCalls;
  final IpcHandshakeDecision Function(IpcHandshakeInfo info)? handshake;
  const IpcServerOptions({
    this.handshakeTimeout = const Duration(seconds: 5),
    this.maxFramePayload = maxIpcFramePayload,
    this.maxConnections = 1024,
    this.maxConcurrentCalls = 1024,
    this.handshake,
  });
}

final class _ServerCallEntry {
  final int callId;
  final _ServerConn conn;
  DirectByteCall? call;
  Future<void> sendTail = Future.value();
  RpcError? cancelError;
  bool terminalSent = false;

  _ServerCallEntry(this.callId, this.conn);

  void enqueue(Future<void> Function() op) {
    final next = sendTail.then((_) => op());
    sendTail = next.then((_) {}, onError: (Object _, StackTrace __) {});
  }
}

final class _ServerConn {
  final IpcServer server;
  final IpcByteStream stream;
  final FrameDecoder decoder;
  final Map<int, _ServerCallEntry> activeCalls = {};
  final Completer<void> done = Completer<void>();
  bool handshakeDone = false;
  bool draining = false;
  bool _closing = false;
  bool closed = false;
  Timer? handshakeTimer;

  _ServerConn(this.server, this.stream)
      : decoder = FrameDecoder(
          _handshakeMaxPayload(server._options.maxFramePayload),
        );

  Future<void> run() async {
    handshakeTimer = Timer(server._options.handshakeTimeout, () {
      if (!handshakeDone && !closed && !_closing) {
        unawaited(close());
      }
    });

    final sub = stream.incoming.listen(
      (chunk) {
        if (closed || _closing) return;
        try {
          decoder.feed(chunk, (frame) {
            if (closed || _closing) return false;
            _handleFrame(frame);
            return !closed && !_closing;
          });
        } on RpcError catch (error) {
          if (!handshakeDone) {
            unawaited(_rejectAndClose(1, error.message));
          } else {
            unawaited(close());
          }
        } on Object {
          unawaited(close());
        }
      },
      onError: (Object _) => unawaited(close()),
      onDone: () => unawaited(close()),
      cancelOnError: true,
    );

    await done.future;
    handshakeTimer?.cancel();
    await sub.cancel().catchError((Object _) {});
  }

  void _handleFrame(IpcFrame frame) {
    if (!handshakeDone) {
      handshakeTimer?.cancel();
      handshakeTimer = null;
      if (frame.callId != 0 || frame.kind != ipcKindHello) {
        unawaited(_rejectAndClose(1, 'Expected HELLO frame'));
        return;
      }
      final HelloPayload hello;
      try {
        hello = decodeHelloPayload(frame.payload);
      } on RpcError catch (error) {
        unawaited(_rejectAndClose(1, error.message));
        return;
      }
      if (hello.version != ipcProtocolVersion) {
        unawaited(
          _rejectAndClose(1, 'Unsupported SIPC version ${hello.version}'),
        );
        return;
      }
      final IpcHandshakeDecision decision;
      try {
        decision = server._options.handshake?.call(
              IpcHandshakeInfo(
                hello.version,
                hello.flags,
                List.unmodifiable(hello.metadata),
              ),
            ) ??
            const IpcHandshakeDecision();
      } on RpcError catch (error) {
        unawaited(_rejectAndClose(1, error.message));
        return;
      } on Object catch (error) {
        unawaited(_rejectAndClose(1, 'Handshake failed: $error'));
        return;
      }
      if (decision.status != 0) {
        unawaited(
          _rejectAndClose(
            decision.status,
            decision.message,
            metadata: decision.metadata,
          ),
        );
        return;
      }
      handshakeDone = true;
      decoder.maxFramePayload = server._options.maxFramePayload;
      try {
        final ack = encodeIpcFrame(
          encodeHelloAckFrame(0, decision.message, metadata: decision.metadata),
          _handshakeMaxPayload(server._options.maxFramePayload),
        );
        stream.send(ack);
      } on Object {
        unawaited(close());
      }
      return;
    }

    switch (frame.kind) {
      case ipcKindOpen:
        _handleOpen(frame);
      case ipcKindMessage:
        final entry = activeCalls[frame.callId];
        if (entry != null && !entry.terminalSent) {
          entry.enqueue(() async {
            final call = entry.call;
            if (entry.terminalSent || call == null) return;
            try {
              await call.send(frame.payload);
            } on RequestClosedError {
              // Handler finished or closed early.
            } on RpcError catch (error) {
              _cancelEntry(entry, error);
            }
          });
        }
      case ipcKindHalfClose:
        final entry = activeCalls[frame.callId];
        if (entry != null && !entry.terminalSent) {
          entry.enqueue(() async {
            final call = entry.call;
            if (entry.terminalSent || call == null) return;
            try {
              await call.halfClose();
            } on RequestClosedError {
              // Handler finished or closed early.
            } on RpcError catch (error) {
              _cancelEntry(entry, error);
            }
          });
        }
      case ipcKindCancel:
        final entry = activeCalls[frame.callId];
        if (entry != null && !entry.terminalSent) {
          final code = decodeCancelPayload(frame.payload);
          _cancelEntry(entry, rpcStatus(code));
        }
      default:
        break;
    }
  }

  void _handleOpen(IpcFrame frame) {
    final callId = frame.callId;
    if (callId == 0) return;
    if (activeCalls.containsKey(callId)) {
      _sendTerminal(callId, 3, encodeCoreError(3, 'Duplicate call_id'));
      return;
    }
    if (draining || server._draining) {
      _sendTerminal(
        callId,
        14,
        encodeCoreError(14, 'Server is draining'),
      );
      return;
    }
    if (activeCalls.length >= server._options.maxConcurrentCalls) {
      _sendTerminal(
        callId,
        8,
        encodeCoreError(8, 'Too many concurrent calls'),
      );
      return;
    }
    final OpenPayload open;
    try {
      open = decodeOpenPayload(frame.payload);
    } on RpcError catch (error) {
      _sendTerminal(callId, 3, encodeCoreError(3, error.message));
      return;
    }
    if (open.hasTimeout && open.timeoutMs == 0) {
      _sendTerminal(callId, 4, encodeCoreError(4, 'Deadline exceeded'));
      return;
    }
    final method = Method(
      open.path,
      requestStream: open.requestStream,
      responseStream: open.responseStream,
    );
    final options = CallOptions(
      timeout: open.timeout,
      metadata: open.metadata,
    );
    // Register entry synchronously before opening so MESSAGE/HALF_CLOSE/CANCEL
    // frames arriving in the same chunk stay strictly ordered after open.
    final entry = _ServerCallEntry(callId, this);
    activeCalls[callId] = entry;
    entry.enqueue(() => _startCall(entry, method, options, open.hasShape));
  }

  Future<void> _startCall(
    _ServerCallEntry entry,
    Method method,
    CallOptions options,
    bool hasShape,
  ) async {
    if (entry.terminalSent || closed) return;
    final DirectByteCall call;
    try {
      call = await server._transport.openDirect(
        method,
        options: options,
        hasShape: hasShape,
      );
    } on RpcError catch (error) {
      final code = _normalizeErrorCode(error.code);
      final details = error.details.isNotEmpty
          ? error.details
          : encodeCoreError(code, error.message);
      _finishEntry(entry, code, details);
      return;
    } on Object catch (error) {
      _finishEntry(entry, 13, encodeCoreError(13, '$error'));
      return;
    }

    if (closed || entry.terminalSent) {
      await call.close();
      return;
    }
    entry.call = call;
    unawaited(_pumpCall(entry, call));
  }

  Future<void> _pumpCall(_ServerCallEntry entry, DirectByteCall call) async {
    try {
      while (!closed && !entry.terminalSent) {
        final bytes = await call.recv();
        if (bytes == null) break;
        if (closed || entry.terminalSent) break;
        final msgFrame = encodeIpcFrame(
          IpcFrame(entry.callId, ipcKindMessage, bytes),
          server._options.maxFramePayload,
        );
        stream.send(msgFrame);
      }
      if (!entry.terminalSent) {
        final recorded = entry.cancelError;
        if (recorded != null) {
          final code = _normalizeErrorCode(recorded.code);
          _finishEntry(
            entry,
            code,
            recorded.details.isNotEmpty
                ? recorded.details
                : encodeCoreError(code, recorded.message),
          );
        } else {
          _finishEntry(entry, 0, Uint8List(0));
        }
      }
    } on RpcError catch (error) {
      final finalErr = entry.cancelError ?? error;
      if (!entry.terminalSent) {
        final code = _normalizeErrorCode(finalErr.code);
        final details = finalErr.details.isNotEmpty
            ? finalErr.details
            : encodeCoreError(code, finalErr.message);
        _finishEntry(entry, code, details);
      }
    } on Object catch (error) {
      final finalErr = entry.cancelError;
      if (!entry.terminalSent) {
        if (finalErr != null) {
          final code = _normalizeErrorCode(finalErr.code);
          final details = finalErr.details.isNotEmpty
              ? finalErr.details
              : encodeCoreError(code, finalErr.message);
          _finishEntry(entry, code, details);
        } else {
          _finishEntry(entry, 13, encodeCoreError(13, '$error'));
        }
      }
    } finally {
      if (identical(activeCalls[entry.callId], entry)) {
        activeCalls.remove(entry.callId);
      }
      await call.close();
      _maybeCloseIfDrained();
    }
  }

  void _cancelEntry(_ServerCallEntry entry, RpcError error) {
    entry.cancelError ??= error;
    final code = _normalizeErrorCode(entry.cancelError!.code);
    entry.call?.cancel(code);
    if (!entry.terminalSent) {
      final details = entry.cancelError!.details.isNotEmpty
          ? entry.cancelError!.details
          : encodeCoreError(code, entry.cancelError!.message);
      _finishEntry(entry, code, details);
    }
  }

  void _finishEntry(_ServerCallEntry entry, int code, Uint8List details) {
    if (entry.terminalSent) return;
    entry.terminalSent = true;
    if (identical(activeCalls[entry.callId], entry)) {
      activeCalls.remove(entry.callId);
    }
    _sendTerminal(
      entry.callId,
      code,
      details,
      trailers: entry.call?.trailers ?? const [],
    );
    _maybeCloseIfDrained();
  }

  void _sendTerminal(
    int callId,
    int code,
    Uint8List details, {
    List<MetadataEntry> trailers = const [],
  }) {
    if (closed) return;
    final wireCode = code == 0 ? 0 : _normalizeErrorCode(code);
    try {
      final frame = encodeIpcFrame(
        encodeTerminalFrame(
          callId,
          wireCode,
          details: details,
          trailers: trailers,
        ),
        server._options.maxFramePayload,
      );
      stream.send(frame);
    } on RpcError catch (error) {
      if (error.code == 8) {
        try {
          final fallback = encodeIpcFrame(
            encodeTerminalFrame(
              callId,
              8,
              details: encodeCoreError(
                8,
                'Terminal frame exceeds max payload',
              ),
            ),
            server._options.maxFramePayload,
          );
          stream.send(fallback);
          return;
        } on Object {
          // Fall through to close.
        }
      }
      unawaited(close());
    } on Object {
      unawaited(close());
    }
  }

  void sendGoAwayDrain(String message) {
    draining = true;
    if (closed || _closing) return;
    if (!handshakeDone) {
      unawaited(close());
      return;
    }
    try {
      final frame = encodeIpcFrame(
        encodeGoAwayFrame(ipcGoAwayDrain, message),
        server._options.maxFramePayload,
      );
      stream.send(frame);
    } on Object {
      // Ignore.
    }
    _maybeCloseIfDrained();
  }

  Future<void> sendGoAwayForceAndClose(String message) async {
    draining = true;
    if (closed) return;
    if (!handshakeDone) {
      await close();
      return;
    }
    if (!_closing) {
      _closing = true;
      try {
        final frame = encodeIpcFrame(
          encodeGoAwayFrame(ipcGoAwayForce, message),
          server._options.maxFramePayload,
        );
        stream.send(frame);
        await stream.flush().timeout(const Duration(milliseconds: 100));
      } on Object {
        // Ignore flush errors/timeouts during forced shutdown.
      }
      for (final entry in List.of(activeCalls.values)) {
        _cancelEntry(entry, RpcError(14, message));
      }
    }
    await close();
  }

  void _maybeCloseIfDrained() {
    if (draining && activeCalls.isEmpty && !closed && !_closing) {
      _closing = true;
      unawaited(() async {
        try {
          await stream.flush().timeout(const Duration(milliseconds: 200));
        } on Object {
          // Ignore flush error on drain shutdown.
        }
        await close();
      }());
    }
  }

  Future<void> _rejectAndClose(
    int status,
    String message, {
    List<MetadataEntry> metadata = const [],
  }) async {
    if (closed || _closing) return;
    _closing = true;
    handshakeTimer?.cancel();
    handshakeTimer = null;
    try {
      final frame = encodeIpcFrame(
        encodeHelloAckFrame(status, message, metadata: metadata),
        _handshakeMaxPayload(server._options.maxFramePayload),
      );
      stream.send(frame);
      await stream.flush().timeout(const Duration(milliseconds: 200));
    } on Object {
      // Best effort.
    }
    await close();
  }

  Future<void> close() async {
    if (closed) return;
    _closing = true;
    closed = true;
    handshakeTimer?.cancel();
    handshakeTimer = null;
    final active = List.of(activeCalls.values);
    activeCalls.clear();
    for (final entry in active) {
      entry.cancelError ??= RpcError(14, 'Connection closed');
      entry.terminalSent = true;
      entry.call?.cancel(14);
    }
    await stream.close();
    if (!done.isCompleted) done.complete();
  }
}

final class IpcServer {
  final InProcessTransport _transport;
  final IpcServerOptions _options;
  final Set<_ServerConn> _conns = {};
  final List<ServerSocket> _listeners = [];
  final List<String> _unixSocketPaths = [];
  bool _draining = false;
  bool _stopped = false;
  Future<void>? _gracefulStopping;
  Future<void>? _stopping;

  IpcServer(
    this._transport, {
    IpcServerOptions options = const IpcServerOptions(),
  }) : _options = options {
    validateIpcMaxPayload(options.maxFramePayload);
    if (options.maxConnections < 1) {
      throw RangeError.value(
        options.maxConnections,
        'maxConnections',
        'Must be >= 1',
      );
    }
    if (options.maxConcurrentCalls < 1) {
      throw RangeError.value(
        options.maxConcurrentCalls,
        'maxConcurrentCalls',
        'Must be >= 1',
      );
    }
  }

  void register(Method method, CallHandler handler) {
    _transport.register(method, handler);
  }

  Future<String> listen(String endpoint) async {
    if (_stopped || _draining) {
      throw RpcError(9, 'IPC server is already stopping or stopped');
    }
    final parsed = _parseEndpoint(endpoint);
    if (parsed.isUnix) {
      await _prepareUnixSocketPath(parsed.host);
      if (_stopped || _draining) {
        throw RpcError(9, 'IPC server is already stopping or stopped');
      }
      final ServerSocket server;
      try {
        server = await ServerSocket.bind(
          InternetAddress(parsed.host, type: InternetAddressType.unix),
          0,
        );
      } on Object catch (error) {
        throw RpcError(14, 'IPC listen failed on $endpoint: $error');
      }
      if (_stopped || _draining) {
        await server.close();
        try {
          if (FileSystemEntity.typeSync(parsed.host, followLinks: false) ==
              FileSystemEntityType.unixDomainSock) {
            File(parsed.host).deleteSync();
          }
        } on Object {
          // Ignore cleanup errors.
        }
        throw RpcError(9, 'IPC server is already stopping or stopped');
      }
      try {
        chmodUnixPath(parsed.host, 0x180); // 0600
      } on Object {
        await server.close();
        try {
          if (FileSystemEntity.typeSync(parsed.host, followLinks: false) ==
              FileSystemEntityType.unixDomainSock) {
            File(parsed.host).deleteSync();
          }
        } on Object {
          // Ignore cleanup errors.
        }
        rethrow;
      }
      _listeners.add(server);
      _unixSocketPaths.add(parsed.host);
      _acceptLoop(server, isTcp: false);
      return 'unix://${parsed.host}';
    }
    final ServerSocket server;
    try {
      server = await ServerSocket.bind(parsed.host, parsed.port);
    } on Object catch (error) {
      throw RpcError(14, 'IPC listen failed on $endpoint: $error');
    }
    if (_stopped || _draining) {
      await server.close();
      throw RpcError(9, 'IPC server is already stopping or stopped');
    }
    _listeners.add(server);
    _acceptLoop(server, isTcp: true);
    return _formatTcpEndpoint(server.address, server.port);
  }

  void _acceptLoop(ServerSocket server, {required bool isTcp}) {
    unawaited(() async {
      try {
        await for (final socket in server) {
          if (_draining || _stopped || _conns.length >= _options.maxConnections) {
            socket.destroy();
            continue;
          }
          unawaited(_serveStream(SocketByteStream(socket, isTcp: isTcp)));
        }
      } on Object {
        // Listener closed or errored.
      }
    }());
  }

  Future<void> serveSocket(Socket socket) {
    final isTcp = socket.address.type == InternetAddressType.IPv4 ||
        socket.address.type == InternetAddressType.IPv6;
    return _serveStream(SocketByteStream(socket, isTcp: isTcp));
  }

  Future<void> serveChild() async {
    final raw = Platform.environment[envVarIpc]?.trim();
    if (raw == null || raw.isEmpty) {
      throw RpcError(9, '$envVarIpc environment variable is not set');
    }
    final IpcByteStream stream;
    if (raw.startsWith('fd:')) {
      final fdStr = raw.substring(3);
      if (!RegExp(r'^\d+$').hasMatch(fdStr)) {
        throw RpcError(3, 'Invalid $envVarIpc file descriptor: $raw');
      }
      final fd = int.tryParse(fdStr);
      if (fd == null || fd < 0) {
        throw RpcError(3, 'Invalid $envVarIpc file descriptor: $raw');
      }
      stream = await FdByteStream.fromFd(fd);
    } else if (RegExp(r'^\d+$').hasMatch(raw)) {
      final fd = int.tryParse(raw);
      if (fd == null || fd < 0) {
        throw RpcError(3, 'Invalid $envVarIpc file descriptor: $raw');
      }
      stream = await FdByteStream.fromFd(fd);
    } else {
      stream = await _dialEndpoint(_parseEndpoint(raw));
    }
    await _serveStream(stream);
  }

  Future<void> _serveStream(IpcByteStream stream) async {
    if (_draining || _stopped || _conns.length >= _options.maxConnections) {
      await stream.close();
      return;
    }
    final conn = _ServerConn(this, stream);
    _conns.add(conn);
    try {
      await conn.run();
    } finally {
      _conns.remove(conn);
    }
  }

  Future<void> _closeListeners() async {
    final listeners = List.of(_listeners);
    _listeners.clear();
    for (final listener in listeners) {
      try {
        await listener.close();
      } on Object {
        // Ignore.
      }
    }
    final paths = List.of(_unixSocketPaths);
    _unixSocketPaths.clear();
    for (final path in paths) {
      try {
        if (FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.unixDomainSock) {
          File(path).deleteSync();
        }
      } on Object {
        // Ignore.
      }
    }
  }

  Future<void> gracefulStop({Duration? timeout}) =>
      _gracefulStopping ??= _gracefulStopImpl(timeout: timeout);

  Future<void> _gracefulStopImpl({Duration? timeout}) async {
    if (_stopped) return;
    _draining = true;
    await _closeListeners();
    final conns = List.of(_conns);
    for (final conn in conns) {
      conn.sendGoAwayDrain('Server is draining');
    }
    if (conns.isNotEmpty) {
      final allDone = Future.wait(conns.map((c) => c.done.future));
      if (timeout != null) {
        try {
          await allDone.timeout(timeout);
        } on TimeoutException {
          await stop();
          return;
        }
      } else {
        await allDone;
      }
    }
    await stop();
  }

  Future<void> stop() => _stopping ??= _stopImpl();

  Future<void> _stopImpl() async {
    if (_stopped) return;
    _stopped = true;
    _draining = true;
    await _closeListeners();
    final conns = List.of(_conns);
    await Future.wait(
      conns.map((c) => c.sendGoAwayForceAndClose('Server stopped')),
    );
    await _transport.close();
  }
}
