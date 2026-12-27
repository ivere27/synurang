import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'core.dart';

abstract interface class IpcByteStream {
  Stream<Uint8List> get incoming;
  void send(Uint8List frameBytes);
  Future<void> flush();
  Future<void> close();
}

final class _WriteItem {
  final Uint8List? bytes;
  final Completer<void>? barrier;
  const _WriteItem.bytes(Uint8List this.bytes) : barrier = null;
  const _WriteItem.barrier(Completer<void> this.barrier) : bytes = null;
}

/// Serializes all Socket.add() and Socket.flush() calls so dart:io never throws
/// "StreamSink is bound to a stream" under concurrent multiplexed writers.
final class SocketByteStream implements IpcByteStream {
  final Socket _socket;
  late final StreamController<Uint8List> _incoming;
  final Queue<_WriteItem> _queue = Queue<_WriteItem>();
  late final StreamSubscription<Uint8List> _sub;
  bool _pumping = false;
  Future<void>? _pumpFuture;
  bool _closed = false;
  bool _forceClosed = false;
  Object? _writeError;
  Future<void>? _closing;

  SocketByteStream(this._socket, {bool isTcp = false}) {
    if (isTcp) {
      try {
        _socket.setOption(SocketOption.tcpNoDelay, true);
      } on Object {
        // Best effort; keep connection usable if platform refuses TCP_NODELAY.
      }
    }
    _socket.done.catchError((Object _) {});
    _incoming = StreamController<Uint8List>(
      onListen: () {
        if (!_closed && _sub.isPaused) _sub.resume();
      },
      onPause: () {
        if (!_closed) _sub.pause();
      },
      onResume: () {
        if (!_closed) _sub.resume();
      },
    );
    _sub = _socket.listen(
      (data) {
        if (!_incoming.isClosed) _incoming.add(Uint8List.fromList(data));
      },
      onError: (Object error, StackTrace stack) {
        if (!_incoming.isClosed) {
          _incoming.addError(
            error is RpcError ? error : RpcError(14, 'IPC read error: $error'),
            stack,
          );
          unawaited(_incoming.close());
        }
      },
      onDone: () {
        if (!_incoming.isClosed) unawaited(_incoming.close());
      },
      cancelOnError: true,
    );
    _sub.pause();
  }

  @override
  Stream<Uint8List> get incoming => _incoming.stream;

  @override
  void send(Uint8List frameBytes) {
    if (_closed || _writeError != null) return;
    _queue.add(_WriteItem.bytes(frameBytes));
    _ensurePump();
  }

  @override
  Future<void> flush() {
    if (_writeError != null) {
      return Future.error(
        _writeError is RpcError
            ? _writeError!
            : RpcError(14, 'IPC write error: $_writeError'),
      );
    }
    if (_closed) {
      return Future.error(RpcError(14, 'IPC stream closed'));
    }
    final completer = Completer<void>();
    _queue.add(_WriteItem.barrier(completer));
    _ensurePump();
    return completer.future;
  }

  void _ensurePump() {
    if (_pumping) return;
    _pumping = true;
    _pumpFuture = _pump();
    unawaited(_pumpFuture);
  }

  Future<void> _pump() async {
    try {
      while (_queue.isNotEmpty) {
        final item = _queue.removeFirst();
        if (item.bytes != null) {
          if (_writeError != null) continue;
          try {
            _socket.add(item.bytes!);
          } on Object catch (error) {
            _writeError ??= RpcError(14, 'IPC write error: $error');
            _failPendingBarriers(_writeError!);
          }
        } else if (item.barrier != null) {
          if (_writeError != null) {
            if (!item.barrier!.isCompleted) {
              item.barrier!.completeError(_writeError!);
            }
            continue;
          }
          if (_forceClosed) {
            if (!item.barrier!.isCompleted) {
              item.barrier!.completeError(RpcError(14, 'IPC stream closed'));
            }
            continue;
          }
          try {
            await _socket.flush();
            if (!item.barrier!.isCompleted) {
              if (_forceClosed) {
                item.barrier!.completeError(RpcError(14, 'IPC stream closed'));
              } else {
                item.barrier!.complete();
              }
            }
          } on Object catch (error) {
            final rpcErr = RpcError(14, 'IPC flush error: $error');
            _writeError ??= rpcErr;
            if (!item.barrier!.isCompleted) item.barrier!.completeError(rpcErr);
            _failPendingBarriers(rpcErr);
          }
        }
      }
    } finally {
      _pumping = false;
      _pumpFuture = null;
      if (_queue.isNotEmpty) _ensurePump();
    }
  }

  void _failPendingBarriers(Object error) {
    while (_queue.isNotEmpty) {
      final item = _queue.removeFirst();
      final barrier = item.barrier;
      if (barrier != null && !barrier.isCompleted) {
        barrier.completeError(error);
      }
    }
  }

  @override
  Future<void> close() => _closing ??= _closeImpl();

  Future<void> _closeImpl() async {
    _closed = true;
    _forceClosed = true;
    // Fail any queued flush barriers immediately, while allowing already-queued
    // raw byte frames (such as GOAWAY) a brief chance to flush before destroy().
    final remainingBytes = Queue<_WriteItem>();
    while (_queue.isNotEmpty) {
      final item = _queue.removeFirst();
      if (item.barrier != null) {
        if (!item.barrier!.isCompleted) {
          item.barrier!.completeError(RpcError(14, 'IPC stream closed'));
        }
      } else if (item.bytes != null && _writeError == null) {
        remainingBytes.add(item);
      }
    }
    _queue.addAll(remainingBytes);
    if (_queue.isNotEmpty && !_pumping) {
      _ensurePump();
    }
    final pump = _pumpFuture;
    if (pump != null) {
      try {
        await pump.timeout(const Duration(milliseconds: 100));
      } on Object {
        // Proceed to force destroy if pump is stalled on a full send buffer.
      }
    }
    try {
      await _sub.cancel();
    } on Object {
      // Ignore cancellation errors on torn-down sockets.
    }
    if (!_pumping) {
      if (_writeError == null) {
        try {
          await _socket.flush().timeout(const Duration(milliseconds: 100));
        } on Object {
          // Ignore flush error or timeout on close.
        }
      }
      try {
        await _socket.close().timeout(const Duration(milliseconds: 100));
      } on Object {
        // Ignore close errors.
      }
    }
    _socket.destroy();
    if (!_incoming.isClosed) await _incoming.close();
  }
}

// ---- POSIX libc bindings (Unix only) ----

const int _pollIn = 0x0001;
const int _pollOut = 0x0004;
const int _pollErr = 0x0008;
const int _pollHup = 0x0010;
const int _pollNval = 0x0020;
const int _eIntr = 4;
const int _eNotSock = 88;
const int _shutRdWr = 2;
const int _linuxMsgNoSignal = 0x4000;
const int _macSolSocket = 0xFFFF;
const int _macSoNoSigpipe = 0x1022;
const int _fGetFd = 1;
const int _fSetFd = 2;
const int _fGetFl = 3;
const int _fSetFl = 4;
const int _fdCloExec = 1;

int get _oNonBlock => (Platform.isMacOS || Platform.isIOS) ? 0x0004 : 0x0800;

bool _isWouldBlock(int err) =>
    (Platform.isMacOS || Platform.isIOS) ? err == 35 : err == 11;

String _errnoSymbolName() {
  if (Platform.isAndroid) return '__errno';
  if (Platform.isMacOS || Platform.isIOS) return '__error';
  return '__errno_location';
}

final class _PollFd extends Struct {
  @Int32()
  external int fd;
  @Int16()
  external int events;
  @Int16()
  external int revents;
}

typedef _PollC = Int32 Function(Pointer<_PollFd>, UintPtr, Int32);
typedef _PollDart = int Function(Pointer<_PollFd>, int, int);
typedef _ReadWriteC = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _ReadWriteDart = int Function(int, Pointer<Uint8>, int);
typedef _SendC = IntPtr Function(Int32, Pointer<Uint8>, IntPtr, Int32);
typedef _SendDart = int Function(int, Pointer<Uint8>, int, int);
typedef _PipeC = Int32 Function(Pointer<Int32>);
typedef _PipeDart = int Function(Pointer<Int32>);
typedef _CloseC = Int32 Function(Int32);
typedef _CloseDart = int Function(int);
typedef _ShutdownC = Int32 Function(Int32, Int32);
typedef _ShutdownDart = int Function(int, int);
typedef _SetSockOptC = Int32 Function(
    Int32, Int32, Int32, Pointer<Int32>, Uint32);
typedef _SetSockOptDart = int Function(int, int, int, Pointer<Int32>, int);
typedef _FcntlGetC = Int32 Function(Int32, Int32, VarArgs<()>);
typedef _FcntlGetDart = int Function(int, int);
typedef _FcntlSetC = Int32 Function(Int32, Int32, VarArgs<(Int32,)>);
typedef _FcntlSetDart = int Function(int, int, int);
typedef _ErrnoLocC = Pointer<Int32> Function();
typedef _ErrnoLocDart = Pointer<Int32> Function();
typedef _ChmodC = Int32 Function(Pointer<Utf8>, Uint32);
typedef _ChmodDart = int Function(Pointer<Utf8>, int);

final class _PosixLibc {
  final _PollDart poll;
  final _ReadWriteDart read;
  final _ReadWriteDart write;
  final _SendDart send;
  final _PipeDart pipe;
  final _CloseDart close;
  final _ShutdownDart shutdown;
  final _SetSockOptDart? setsockopt;
  final _FcntlGetDart fcntlGet;
  final _FcntlSetDart fcntlSet;
  final _ErrnoLocDart errnoLoc;

  _PosixLibc._({
    required this.poll,
    required this.read,
    required this.write,
    required this.send,
    required this.pipe,
    required this.close,
    required this.shutdown,
    required this.setsockopt,
    required this.fcntlGet,
    required this.fcntlSet,
    required this.errnoLoc,
  });

  static _PosixLibc open() {
    final lib = DynamicLibrary.process();
    final errnoSym = _errnoSymbolName();
    _SetSockOptDart? setOpt;
    try {
      setOpt = lib.lookupFunction<_SetSockOptC, _SetSockOptDart>('setsockopt');
    } on Object {
      setOpt = null;
    }
    return _PosixLibc._(
      poll: lib.lookupFunction<_PollC, _PollDart>('poll'),
      read: lib.lookupFunction<_ReadWriteC, _ReadWriteDart>('read'),
      write: lib.lookupFunction<_ReadWriteC, _ReadWriteDart>('write'),
      send: lib.lookupFunction<_SendC, _SendDart>('send'),
      pipe: lib.lookupFunction<_PipeC, _PipeDart>('pipe'),
      close: lib.lookupFunction<_CloseC, _CloseDart>('close'),
      shutdown: lib.lookupFunction<_ShutdownC, _ShutdownDart>('shutdown'),
      setsockopt: setOpt,
      fcntlGet: lib.lookupFunction<_FcntlGetC, _FcntlGetDart>('fcntl'),
      fcntlSet: lib.lookupFunction<_FcntlSetC, _FcntlSetDart>('fcntl'),
      errnoLoc: lib.lookupFunction<_ErrnoLocC, _ErrnoLocDart>(errnoSym),
    );
  }

  int get errno => errnoLoc().value;
}

void chmodUnixPath(String path, int mode) {
  if (Platform.isWindows) return;
  final lib = DynamicLibrary.process();
  final chmodFn = lib.lookupFunction<_ChmodC, _ChmodDart>('chmod');
  final errnoLoc =
      lib.lookupFunction<_ErrnoLocC, _ErrnoLocDart>(_errnoSymbolName());
  final cPath = path.toNativeUtf8();
  try {
    final rc = chmodFn(cPath, mode);
    if (rc != 0) {
      throw RpcError(13, 'chmod($path) failed with errno ${errnoLoc().value}');
    }
  } finally {
    malloc.free(cPath);
  }
}

(int, int) _createWakePipe(_PosixLibc libc) {
  final pipeFds = calloc<Int32>(2);
  try {
    if (libc.pipe(pipeFds) != 0) {
      throw RpcError(14, 'pipe() failed with errno ${libc.errno}');
    }
    final readFd = pipeFds[0];
    final writeFd = pipeFds[1];
    for (final pfd in [readFd, writeFd]) {
      final fdFlags = libc.fcntlGet(pfd, _fGetFd);
      if (fdFlags >= 0) {
        libc.fcntlSet(pfd, _fSetFd, fdFlags | _fdCloExec);
      }
      final fl = libc.fcntlGet(pfd, _fGetFl);
      if (fl >= 0) {
        libc.fcntlSet(pfd, _fSetFl, fl | _oNonBlock);
      }
    }
    return (readFd, writeFd);
  } finally {
    calloc.free(pipeFds);
  }
}

void _readerIsolateMain(List<Object> args) {
  final sendPort = args[0] as SendPort;
  final fd = args[1] as int;
  final wakeReadFd = args[2] as int;
  final libc = _PosixLibc.open();
  final pollfds = calloc<_PollFd>(2);
  const bufSize = 65536;
  final buf = malloc<Uint8>(bufSize);
  try {
    pollfds[0].fd = fd;
    pollfds[0].events = _pollIn;
    pollfds[1].fd = wakeReadFd;
    pollfds[1].events = _pollIn;
    while (true) {
      pollfds[0].revents = 0;
      pollfds[1].revents = 0;
      final rc = libc.poll(pollfds, 2, -1);
      if (rc < 0) {
        if (libc.errno == _eIntr) continue;
        sendPort.send(['error', 'IPC poll failed (errno ${libc.errno})']);
        break;
      }
      if ((pollfds[1].revents &
              (_pollIn | _pollHup | _pollErr | _pollNval)) !=
          0) {
        break;
      }
      final rev = pollfds[0].revents;
      if ((rev & _pollNval) != 0) {
        sendPort.send(['error', 'IPC fd $fd is invalid (POLLNVAL)']);
        break;
      }
      if ((rev & _pollIn) != 0) {
        final n = libc.read(fd, buf, bufSize);
        if (n > 0) {
          final chunk = Uint8List.fromList(buf.asTypedList(n));
          sendPort.send(TransferableTypedData.fromList([chunk]));
          continue;
        }
        if (n == 0) break;
        final err = libc.errno;
        if (err == _eIntr || _isWouldBlock(err)) {
          if ((rev & _pollErr) != 0) {
            sendPort.send(['error', 'IPC fd error (POLLERR)']);
            break;
          }
          if ((rev & _pollHup) != 0) break;
          continue;
        }
        sendPort.send(['error', 'IPC read failed (errno $err)']);
        break;
      }
      if ((rev & _pollErr) != 0) {
        sendPort.send(['error', 'IPC fd error (POLLERR)']);
        break;
      }
      if ((rev & _pollHup) != 0) {
        break;
      }
    }
  } finally {
    malloc.free(buf);
    calloc.free(pollfds);
    sendPort.send(null);
  }
}

void _writerIsolateMain(List<Object> args) {
  final replyPort = args[0] as SendPort;
  final fd = args[1] as int;
  final wakeReadFd = args[2] as int;
  final isMac = Platform.isMacOS || Platform.isIOS;
  final libc = _PosixLibc.open();
  if (isMac && libc.setsockopt != null) {
    final one = calloc<Int32>();
    one.value = 1;
    try {
      libc.setsockopt!(fd, _macSolSocket, _macSoNoSigpipe, one, 4);
    } finally {
      calloc.free(one);
    }
  }

  final pollfds = calloc<_PollFd>(2);
  pollfds[0].fd = fd;
  pollfds[0].events = _pollOut;
  pollfds[1].fd = wakeReadFd;
  pollfds[1].events = _pollIn;
  var pollfdsFreed = false;

  void freePollfds() {
    if (!pollfdsFreed) {
      pollfdsFreed = true;
      calloc.free(pollfds);
    }
  }

  final inbox = ReceivePort();
  replyPort.send(inbox.sendPort);
  String? writeError;
  var stopped = false;
  var useWrite = isMac;

  void setWriteError(String err) {
    if (writeError != null) return;
    writeError = err;
    replyPort.send(['write_error', err]);
  }

  bool waitWritable() {
    while (true) {
      pollfds[0].revents = 0;
      pollfds[1].revents = 0;
      final rc = libc.poll(pollfds, 2, -1);
      if (rc < 0) {
        final err = libc.errno;
        if (err == _eIntr) continue;
        setWriteError('IPC write poll failed (errno $err)');
        return false;
      }
      if ((pollfds[1].revents &
              (_pollIn | _pollHup | _pollErr | _pollNval)) !=
          0) {
        stopped = true;
        setWriteError('IPC stream closed');
        return false;
      }
      final rev = pollfds[0].revents;
      if ((rev & _pollNval) != 0) {
        setWriteError('IPC write fd $fd is invalid (POLLNVAL)');
        return false;
      }
      if ((rev & (_pollErr | _pollHup)) != 0) {
        setWriteError('IPC write failed (peer closed or error)');
        return false;
      }
      if ((rev & _pollOut) != 0) {
        return true;
      }
    }
  }

  void writeAll(Uint8List bytes) {
    if (stopped || writeError != null || bytes.isEmpty) return;
    final ptr = malloc<Uint8>(bytes.length);
    try {
      ptr.asTypedList(bytes.length).setAll(0, bytes);
      var offset = 0;
      while (offset < bytes.length) {
        final remaining = bytes.length - offset;
        final chunkPtr = ptr + offset;
        final int n;
        if (useWrite) {
          n = libc.write(fd, chunkPtr, remaining);
        } else {
          n = libc.send(fd, chunkPtr, remaining, _linuxMsgNoSignal);
          if (n < 0 && libc.errno == _eNotSock) {
            useWrite = true;
            continue;
          }
        }
        if (n > 0) {
          offset += n;
        } else if (n == 0) {
          setWriteError('IPC write returned 0 bytes');
          return;
        } else {
          final err = libc.errno;
          if (err == _eIntr) continue;
          if (_isWouldBlock(err)) {
            if (!waitWritable()) return;
            continue;
          }
          setWriteError('IPC write failed (errno $err)');
          return;
        }
      }
    } finally {
      malloc.free(ptr);
    }
  }

  inbox.listen(
    (message) {
      if (message is TransferableTypedData) {
        if (!stopped && writeError == null) {
          writeAll(message.materialize().asUint8List());
        }
      } else if (message is List &&
          message.isNotEmpty &&
          message[0] == 'flush') {
        final seq = message[1] as int;
        replyPort.send(['flushed', seq, writeError]);
      } else if (message == 'stop') {
        stopped = true;
        freePollfds();
        inbox.close();
        replyPort.send('writer_done');
      }
    },
    onDone: freePollfds,
  );
}

/// Wraps an inherited Unix socketpair/pipe FD (`SYNURANG_IPC=fd:<N>`) using
/// dedicated reader/writer helper isolates so blocking syscalls never stall
/// the main Dart isolate.
final class FdByteStream implements IpcByteStream {
  final int _fd;
  final int _readerWakeReadFd;
  final int _readerWakeWriteFd;
  final int _writerWakeReadFd;
  final int _writerWakeWriteFd;
  final ReceivePort _readerPort;
  final ReceivePort _readerErrorPort;
  final ReceivePort _readerExitPort;
  final ReceivePort _writerPort;
  final ReceivePort _writerErrorPort;
  final ReceivePort _writerExitPort;
  final SendPort _writerSendPort;
  final StreamController<Uint8List> _incoming = StreamController<Uint8List>();
  final Completer<void> _readerDone = Completer<void>();
  final Completer<void> _writerDone = Completer<void>();
  final Map<int, Completer<void>> _pendingFlushes = {};
  int _nextFlushSeq = 1;
  bool _closed = false;
  bool _wokeReader = false;
  bool _wokeWriter = false;
  String? _writeError;
  Future<void>? _closing;

  FdByteStream._({
    required int fd,
    required int readerWakeReadFd,
    required int readerWakeWriteFd,
    required int writerWakeReadFd,
    required int writerWakeWriteFd,
    required ReceivePort readerPort,
    required ReceivePort readerErrorPort,
    required ReceivePort readerExitPort,
    required ReceivePort writerPort,
    required ReceivePort writerErrorPort,
    required ReceivePort writerExitPort,
    required SendPort writerSendPort,
  })  : _fd = fd,
        _readerWakeReadFd = readerWakeReadFd,
        _readerWakeWriteFd = readerWakeWriteFd,
        _writerWakeReadFd = writerWakeReadFd,
        _writerWakeWriteFd = writerWakeWriteFd,
        _readerPort = readerPort,
        _readerErrorPort = readerErrorPort,
        _readerExitPort = readerExitPort,
        _writerPort = writerPort,
        _writerErrorPort = writerErrorPort,
        _writerExitPort = writerExitPort,
        _writerSendPort = writerSendPort {
    _readerPort.listen((message) {
      if (message is TransferableTypedData) {
        if (!_incoming.isClosed) {
          _incoming.add(message.materialize().asUint8List());
        }
      } else if (message is List &&
          message.isNotEmpty &&
          message[0] == 'error') {
        final msg = message[1] as String;
        if (!_incoming.isClosed) {
          _incoming.addError(RpcError(14, msg));
        }
      } else if (message == null) {
        _finishReader();
      }
    });
  }

  void _onReaderIsolateError(Object? error) {
    if (!_incoming.isClosed) {
      _incoming.addError(RpcError(14, 'IPC reader isolate error: $error'));
    }
    _finishReader();
  }

  void _finishReader() {
    if (!_incoming.isClosed) unawaited(_incoming.close());
    if (!_readerDone.isCompleted) _readerDone.complete();
    _readerPort.close();
    _readerErrorPort.close();
    _readerExitPort.close();
  }

  void _onWriterError(String err) {
    _writeError ??= err;
    _failPendingFlushes(RpcError(14, _writeError!));
  }

  void _finishWriter() {
    _failPendingFlushes(RpcError(14, _writeError ?? 'IPC stream closed'));
    if (!_writerDone.isCompleted) _writerDone.complete();
    _writerPort.close();
    _writerErrorPort.close();
    _writerExitPort.close();
  }

  void _failPendingFlushes(RpcError error) {
    if (_pendingFlushes.isEmpty) return;
    final pending = List.of(_pendingFlushes.values);
    _pendingFlushes.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
    }
  }

  void _handleWriterMessage(dynamic message) {
    if (message is List && message.length == 2 && message[0] == 'write_error') {
      _onWriterError(message[1] as String);
    } else if (message is List &&
        message.length == 3 &&
        message[0] == 'flushed') {
      final seq = message[1] as int;
      final err = message[2] as String?;
      if (err != null) _writeError ??= err;
      final completer = _pendingFlushes.remove(seq);
      if (completer != null && !completer.isCompleted) {
        if (err != null) {
          completer.completeError(RpcError(14, err));
        } else {
          completer.complete();
        }
      }
    } else if (message == 'writer_done') {
      _finishWriter();
    }
  }

  static Future<FdByteStream> fromFd(int fd) async {
    if (Platform.isWindows) {
      throw RpcError(12, 'Raw FD IPC is not supported on Windows');
    }
    if (fd < 0) {
      throw RpcError(3, 'Invalid IPC file descriptor: $fd');
    }
    final libc = _PosixLibc.open();
    if (libc.fcntlGet(fd, _fGetFd) < 0) {
      throw RpcError(
        3,
        'Invalid IPC file descriptor $fd (errno ${libc.errno})',
      );
    }
    final fl = libc.fcntlGet(fd, _fGetFl);
    if (fl < 0) {
      throw RpcError(
        14,
        'fcntl(F_GETFL) on fd $fd failed (errno ${libc.errno})',
      );
    }
    if ((fl & _oNonBlock) == 0) {
      if (libc.fcntlSet(fd, _fSetFl, fl | _oNonBlock) < 0) {
        throw RpcError(
          14,
          'fcntl(F_SETFL, O_NONBLOCK) on fd $fd failed (errno ${libc.errno})',
        );
      }
    }

    final (readerWakeReadFd, readerWakeWriteFd) = _createWakePipe(libc);
    int? writerWakeReadFd;
    int? writerWakeWriteFd;
    try {
      final pair = _createWakePipe(libc);
      writerWakeReadFd = pair.$1;
      writerWakeWriteFd = pair.$2;
    } on Object {
      libc.close(readerWakeReadFd);
      libc.close(readerWakeWriteFd);
      rethrow;
    }

    final readerPort = ReceivePort();
    final readerErrorPort = ReceivePort();
    final readerExitPort = ReceivePort();
    final writerPort = ReceivePort();
    final writerErrorPort = ReceivePort();
    final writerExitPort = ReceivePort();

    Isolate? writerIsolate;
    Isolate? readerIsolate;
    FdByteStream? stream;

    final writerReady = Completer<SendPort>();
    unawaited(writerReady.future.then((_) {}, onError: (Object _) {}));

    writerPort.listen((message) {
      if (!writerReady.isCompleted) {
        if (message is SendPort) {
          writerReady.complete(message);
        } else {
          writerReady.completeError(
            RpcError(14, 'Unexpected startup message from IPC writer isolate'),
          );
        }
        return;
      }
      stream?._handleWriterMessage(message);
    });
    writerErrorPort.listen((error) {
      if (!writerReady.isCompleted) {
        writerReady.completeError(
          RpcError(14, 'IPC writer isolate error: $error'),
        );
      } else {
        stream?._onWriterError('IPC writer isolate error: $error');
      }
    });
    writerExitPort.listen((_) {
      if (!writerReady.isCompleted) {
        writerReady.completeError(
          RpcError(14, 'IPC writer isolate exited before ready'),
        );
      } else {
        stream?._finishWriter();
      }
    });
    readerErrorPort.listen((error) {
      stream?._onReaderIsolateError(error);
    });
    readerExitPort.listen((_) {
      stream?._finishReader();
    });

    try {
      writerIsolate = await Isolate.spawn(
        _writerIsolateMain,
        [writerPort.sendPort, fd, writerWakeReadFd],
        onError: writerErrorPort.sendPort,
        onExit: writerExitPort.sendPort,
        errorsAreFatal: true,
      );
      final writerSendPort = await writerReady.future;
      stream = FdByteStream._(
        fd: fd,
        readerWakeReadFd: readerWakeReadFd,
        readerWakeWriteFd: readerWakeWriteFd,
        writerWakeReadFd: writerWakeReadFd,
        writerWakeWriteFd: writerWakeWriteFd,
        readerPort: readerPort,
        readerErrorPort: readerErrorPort,
        readerExitPort: readerExitPort,
        writerPort: writerPort,
        writerErrorPort: writerErrorPort,
        writerExitPort: writerExitPort,
        writerSendPort: writerSendPort,
      );
      readerIsolate = await Isolate.spawn(
        _readerIsolateMain,
        [readerPort.sendPort, fd, readerWakeReadFd],
        onError: readerErrorPort.sendPort,
        onExit: readerExitPort.sendPort,
        errorsAreFatal: true,
      );
      return stream;
    } on Object {
      writerIsolate?.kill(priority: Isolate.immediate);
      readerIsolate?.kill(priority: Isolate.immediate);
      readerPort.close();
      readerErrorPort.close();
      readerExitPort.close();
      writerPort.close();
      writerErrorPort.close();
      writerExitPort.close();
      libc.close(readerWakeReadFd);
      libc.close(readerWakeWriteFd);
      libc.close(writerWakeReadFd);
      libc.close(writerWakeWriteFd);
      rethrow;
    }
  }

  @override
  Stream<Uint8List> get incoming => _incoming.stream;

  @override
  void send(Uint8List frameBytes) {
    if (_closed || _writeError != null) return;
    _writerSendPort.send(TransferableTypedData.fromList([frameBytes]));
  }

  @override
  Future<void> flush() {
    if (_writeError != null) {
      return Future.error(RpcError(14, _writeError!));
    }
    if (_closed) {
      return Future.error(RpcError(14, 'IPC stream closed'));
    }
    final seq = _nextFlushSeq++;
    final completer = Completer<void>();
    _pendingFlushes[seq] = completer;
    _writerSendPort.send(['flush', seq]);
    return completer.future;
  }

  void _writeWakeByte(int wakeWriteFd) {
    final libc = _PosixLibc.open();
    final byte = calloc<Uint8>(1);
    byte.value = 1;
    try {
      while (true) {
        final n = libc.write(wakeWriteFd, byte, 1);
        if (n < 0 && libc.errno == _eIntr) continue;
        break;
      }
    } finally {
      calloc.free(byte);
    }
  }

  void _wakeReader() {
    if (_wokeReader) return;
    _wokeReader = true;
    _writeWakeByte(_readerWakeWriteFd);
  }

  void _wakeWriter() {
    if (_wokeWriter) return;
    _wokeWriter = true;
    _writeWakeByte(_writerWakeWriteFd);
  }

  @override
  Future<void> close() => _closing ??= _closeImpl();

  Future<void> _closeImpl() async {
    _closed = true;
    _failPendingFlushes(RpcError(14, _writeError ?? 'IPC stream closed'));
    _writerSendPort.send('stop');
    _wakeWriter();
    await _writerDone.future;
    _wakeReader();
    await _readerDone.future;
    _readerPort.close();
    _readerErrorPort.close();
    _readerExitPort.close();
    _writerPort.close();
    _writerErrorPort.close();
    _writerExitPort.close();
    final libc = _PosixLibc.open();
    libc.shutdown(_fd, _shutRdWr);
    libc.close(_fd);
    libc.close(_readerWakeReadFd);
    libc.close(_readerWakeWriteFd);
    libc.close(_writerWakeReadFd);
    libc.close(_writerWakeWriteFd);
    if (!_incoming.isClosed) await _incoming.close();
  }
}
