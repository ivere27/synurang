import 'dart:async';
import 'dart:typed_data';

import 'core.dart';
import 'in_process.dart';

const String envVarIpc = 'SYNURANG_IPC';
const int ipcProtocolVersion = 1;
const int maxIpcFramePayload = 16 * 1024 * 1024;
const int maxHandshakePayload = 64 * 1024;
const int minIpcFramePayload = 1024;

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

final class IpcCall implements ByteCall {
  IpcCall._();
  List<MetadataEntry> get trailers => const [];
  @override
  Future<void> send(Uint8List bytes) =>
      throw UnsupportedError('SIPC IPC requires dart:io');
  @override
  Future<void> halfClose() =>
      throw UnsupportedError('SIPC IPC requires dart:io');
  @override
  Future<Uint8List?> recv() =>
      throw UnsupportedError('SIPC IPC requires dart:io');
  @override
  void cancel([int code = 1]) =>
      throw UnsupportedError('SIPC IPC requires dart:io');
  @override
  Future<void> close() => throw UnsupportedError('SIPC IPC requires dart:io');
}

final class IpcProcess {
  IpcProcess._();
  Object get process => throw UnsupportedError('SIPC IPC requires dart:io');
  IpcClient get client => throw UnsupportedError('SIPC IPC requires dart:io');
  Future<void> close() => throw UnsupportedError('SIPC IPC requires dart:io');
}

final class IpcClient implements ModuleHost {
  IpcClient._();
  bool get isAlive => false;
  bool get isDraining => false;
  List<MetadataEntry> get helloMetadata => const [];

  static Future<IpcClient> connect(
    String endpoint, {
    IpcClientOptions options = const IpcClientOptions(),
  }) =>
      throw UnsupportedError('SIPC IPC requires dart:io');

  static Future<IpcClient> fromSocket(
    Object socket, {
    IpcClientOptions options = const IpcClientOptions(),
  }) =>
      throw UnsupportedError('SIPC IPC requires dart:io');

  static Future<IpcProcess> spawn(
    String executable, {
    List<String> arguments = const [],
    String? workingDirectory,
    Map<String, String>? environment,
    IpcClientOptions options = const IpcClientOptions(),
  }) =>
      throw UnsupportedError('SIPC IPC requires dart:io');

  @override
  Future<IpcCall> open(
    Method method, {
    CallOptions options = const CallOptions(),
  }) =>
      throw UnsupportedError('SIPC IPC requires dart:io');

  @override
  Future<void> close() => throw UnsupportedError('SIPC IPC requires dart:io');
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

final class IpcServer {
  IpcServer(
    InProcessTransport transport, {
    IpcServerOptions options = const IpcServerOptions(),
  }) {
    throw UnsupportedError('SIPC IPC requires dart:io');
  }

  void register(Method method, CallHandler handler) =>
      throw UnsupportedError('SIPC IPC requires dart:io');
  Future<String> listen(String endpoint) =>
      throw UnsupportedError('SIPC IPC requires dart:io');
  Future<void> serveSocket(Object socket) =>
      throw UnsupportedError('SIPC IPC requires dart:io');
  Future<void> serveChild() =>
      throw UnsupportedError('SIPC IPC requires dart:io');
  Future<void> gracefulStop({Duration? timeout}) =>
      throw UnsupportedError('SIPC IPC requires dart:io');
  Future<void> stop() => throw UnsupportedError('SIPC IPC requires dart:io');
}
