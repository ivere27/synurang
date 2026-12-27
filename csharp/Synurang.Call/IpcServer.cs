using System.ComponentModel;
using System.Diagnostics;
using System.IO.Pipes;
using System.Net.Sockets;
using System.Text;

namespace Synurang;

public sealed record IpcHandshakeInfo(ushort Version, ushort Flags, IReadOnlyList<IpcMetadataEntry> Metadata);

public sealed record IpcHandshakeDecision(byte Status = 0, string Message = "", IReadOnlyList<IpcMetadataEntry>? Metadata = null);

public sealed record IpcServerOptions(
    TimeSpan? HandshakeTimeout = null,
    int MaxFramePayload = IpcWire.MaxFramePayload,
    Func<IpcHandshakeInfo, IpcHandshakeDecision>? Handshake = null,
    int MaxConcurrentCalls = 1024,
    int MaxConnections = 1024);

public sealed class IpcServerCall : IDisposable
{
    private readonly record struct InboundItem(bool IsHalfClose, byte[]? Data);

    private readonly IpcServer.ServerConn _conn;
    private readonly uint _callId;
    private readonly int _maxPayload;
    private readonly CancellationTokenSource _cts = new();
    private readonly Timer? _timer;
    private readonly long _started = Stopwatch.GetTimestamp();
    private readonly TimeSpan? _timeout;

    private readonly object _sync = new();
    private readonly Queue<InboundItem> _inbound = new();
    private TaskCompletionSource _inSignal = NewSignal();
    private bool _inClosed;
    private int _recvCount;
    private int _sentCount;
    private bool _terminalSent;
    private bool _disposed;
    private ModuleRpcException? _cancelError;
    private readonly List<IpcMetadataEntry> _trailers = new();

    public string Path { get; }
    public bool RequestStream { get; }
    public bool ResponseStream { get; }
    public IReadOnlyList<IpcMetadataEntry> Metadata { get; }
    public CancellationToken CancellationToken => _cts.Token;

    internal ModuleRpcException? CancelError
    {
        get { lock (_sync) return _cancelError; }
    }

    internal int SentCount
    {
        get { lock (_sync) return _sentCount; }
    }

    internal IReadOnlyList<IpcMetadataEntry> TrailersSnapshot
    {
        get { lock (_sync) return _trailers.Count == 0 ? Array.Empty<IpcMetadataEntry>() : _trailers.ToArray(); }
    }

    private static TaskCompletionSource NewSignal() => new(TaskCreationOptions.RunContinuationsAsynchronously);

    internal IpcServerCall(
        IpcServer.ServerConn conn,
        uint callId,
        int maxPayload,
        string path,
        bool requestStream,
        bool responseStream,
        IReadOnlyList<IpcMetadataEntry> metadata,
        TimeSpan? timeout)
    {
        _conn = conn;
        _callId = callId;
        _maxPayload = maxPayload;
        Path = path;
        RequestStream = requestStream;
        ResponseStream = responseStream;
        Metadata = metadata;
        _timeout = timeout;
        if (timeout is { } t)
            _timer = new Timer(_ => DeadlineTick(), null, TimerDelay(t), Timeout.InfiniteTimeSpan);
    }

    private static TimeSpan TimerDelay(TimeSpan remaining) =>
        remaining > TimeSpan.FromDays(1) ? TimeSpan.FromDays(1) : remaining;

    private void CancelCtsSafe()
    {
        try { _cts.Cancel(); }
        catch { }
    }

    private void DeadlineTick()
    {
        bool shouldCancel = false;
        lock (_sync)
        {
            if (_disposed || _terminalSent || _cancelError != null || _timeout == null) return;
            var remaining = _timeout.Value - Stopwatch.GetElapsedTime(_started);
            if (remaining <= TimeSpan.Zero)
            {
                shouldCancel = SetCancelLocked(new ModuleRpcException(4, "Deadline exceeded"));
            }
            else
            {
                try { _timer?.Change(TimerDelay(remaining), Timeout.InfiniteTimeSpan); }
                catch (ObjectDisposedException) { }
                return;
            }
        }
        if (shouldCancel)
            CancelCtsSafe();
    }

    public byte[]? MetadataValue(string key)
    {
        foreach (var entry in Metadata)
        {
            if (string.Equals(entry.Key, key, StringComparison.Ordinal))
                return entry.Value;
        }
        return null;
    }

    public string? MetadataText(string key)
    {
        var bytes = MetadataValue(key);
        return bytes == null ? null : Encoding.UTF8.GetString(bytes);
    }

    public void SetTrailer(string key, byte[] value)
    {
        ArgumentNullException.ThrowIfNull(key);
        ArgumentNullException.ThrowIfNull(value);
        lock (_sync) _trailers.Add(new IpcMetadataEntry(key, value));
    }

    public void SetTrailerText(string key, string value) =>
        SetTrailer(key, Encoding.UTF8.GetBytes(value ?? string.Empty));

    private void PulseInboundLocked()
    {
        var prev = _inSignal;
        _inSignal = NewSignal();
        prev.TrySetResult();
    }

    internal void Cancel(int code, string? message = null)
    {
        string msg = message ?? (code == 4 ? "Deadline exceeded" : code == 14 ? "Server shutting down" : "Call cancelled");
        bool shouldCancel;
        lock (_sync)
        {
            shouldCancel = SetCancelLocked(new ModuleRpcException(code, msg));
        }
        if (shouldCancel)
            CancelCtsSafe();
    }

    private bool SetCancelLocked(ModuleRpcException error)
    {
        if (_cancelError != null) return false;
        _cancelError = error;
        _inClosed = true;
        _inbound.Clear();
        PulseInboundLocked();
        return !_disposed;
    }

    internal void EnqueueMessage(byte[] data)
    {
        bool shouldCancel = false;
        lock (_sync)
        {
            if (_disposed || _cancelError != null || _inClosed || _terminalSent) return;
            _recvCount++;
            if (!RequestStream && _recvCount > 1)
            {
                shouldCancel = SetCancelLocked(new ModuleRpcException(3, "Multiple unary requests"));
            }
            else
            {
                _inbound.Enqueue(new InboundItem(false, data));
                PulseInboundLocked();
            }
        }
        if (shouldCancel)
            CancelCtsSafe();
    }

    internal void EnqueueHalfClose()
    {
        bool shouldCancel = false;
        lock (_sync)
        {
            if (_disposed || _cancelError != null || _inClosed || _terminalSent) return;
            _inClosed = true;
            if (!RequestStream && _recvCount != 1)
            {
                shouldCancel = SetCancelLocked(new ModuleRpcException(3, "Unary RPC requires exactly one request"));
            }
            else
            {
                _inbound.Enqueue(new InboundItem(true, null));
                PulseInboundLocked();
            }
        }
        if (shouldCancel)
            CancelCtsSafe();
    }

    public async Task<byte[]?> ReceiveAsync(CancellationToken cancellationToken = default)
    {
        while (true)
        {
            Task wait;
            lock (_sync)
            {
                if (_cancelError != null) throw _cancelError;
                if (_inbound.Count > 0)
                {
                    var item = _inbound.Dequeue();
                    return item.IsHalfClose ? null : item.Data;
                }
                if (_inClosed) return null;
                wait = _inSignal.Task;
            }
            await wait.WaitAsync(cancellationToken).ConfigureAwait(false);
        }
    }

    public async Task<byte[]> ReceiveOneAsync(CancellationToken cancellationToken = default)
    {
        var first = await ReceiveAsync(cancellationToken).ConfigureAwait(false)
            ?? throw new ModuleRpcException(3, "Missing unary request");
        if (await ReceiveAsync(cancellationToken).ConfigureAwait(false) != null)
            throw new ModuleRpcException(3, "Multiple unary requests");
        return first;
    }

    public async Task SendAsync(byte[] data, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(data);
        lock (_sync)
        {
            if (_cancelError != null) throw _cancelError;
            if (_terminalSent) throw new ModuleRpcException(13, "Call already completed");
        }
        // Validate and encode payload BEFORE mutating _sentCount or acquiring the write gate.
        byte[] encoded = IpcWire.EncodeMessage(_callId, data, _maxPayload);

        // Per-call cancellationToken ONLY cancels waiting to acquire the connection write gate,
        // NEVER aborts a mid-frame Stream.WriteAsync on the shared multiplexed transport.
        await _conn.AcquireWriteGateAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            bool shouldCancel = false;
            ModuleRpcException? cardinalityError = null;
            lock (_sync)
            {
                if (_cancelError != null) throw _cancelError;
                if (_terminalSent) throw new ModuleRpcException(13, "Call already completed");
                if (!ResponseStream && _sentCount >= 1)
                {
                    cardinalityError = new ModuleRpcException(13, "Multiple unary responses");
                    shouldCancel = SetCancelLocked(cardinalityError);
                }
                else
                {
                    _sentCount++;
                }
            }
            if (cardinalityError != null)
            {
                if (shouldCancel) CancelCtsSafe();
                throw cardinalityError;
            }

            try
            {
                await _conn.WriteWhileLockedAsync(encoded).ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                _conn.AbortTransport();
                Cancel(14, ex.Message);
                throw;
            }
        }
        finally
        {
            _conn.ReleaseWriteGate();
        }
    }

    internal bool MarkTerminalSent()
    {
        lock (_sync)
        {
            if (_terminalSent) return false;
            _terminalSent = true;
            _inClosed = true;
            return true;
        }
    }

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed) return;
            _disposed = true;
        }
        _timer?.Dispose();
        _cts.Dispose();
    }
}

/// <summary>Zero-gRPC multiplexed SIPC v1 server.</summary>
public sealed class IpcServer : IAsyncDisposable
{
    private static readonly TimeSpan DefaultHandshakeTimeout = TimeSpan.FromSeconds(5);
    private static readonly TimeSpan ForceGoAwayTimeout = TimeSpan.FromMilliseconds(200);
    private const int DefaultMaxConcurrentCalls = 1024;
    private const int DefaultMaxConnections = 1024;

    private sealed record HandlerEntry(bool RequestStream, bool ResponseStream, Func<IpcServerCall, Task> Handler);

    internal enum AddCallResult
    {
        Added,
        DuplicateId,
        LimitExceeded,
        Draining,
    }

    internal sealed class ServerConn
    {
        private readonly IpcServer _server;
        private readonly Stream _stream;
        private readonly SemaphoreSlim _writeGate = new(1);
        private readonly CancellationTokenSource _writeCts = new();
        private readonly object _sync = new();
        private readonly Dictionary<uint, IpcServerCall> _calls = new();
        private readonly HashSet<Task> _callTasks = new();
        private bool _draining;
        private bool _forced;
        private bool _drainGoAwaySent;
        private Task? _drainTask;
        private Task? _forceTask;
        private int _aborted;

        internal ServerConn(IpcServer server, Stream stream)
        {
            _server = server;
            _stream = stream;
        }

        internal void AbortTransport()
        {
            if (Interlocked.Exchange(ref _aborted, 1) != 0) return;
            try { _writeCts.Cancel(); } catch { }
            try { _stream.Dispose(); } catch { }
        }

        internal async Task AcquireWriteGateAsync(CancellationToken cancellationToken)
        {
            if (Volatile.Read(ref _aborted) != 0)
                throw new ModuleRpcException(14, "Connection closed");
            CancellationTokenSource? linked = null;
            try
            {
                CancellationToken token;
                if (cancellationToken.CanBeCanceled)
                {
                    linked = CancellationTokenSource.CreateLinkedTokenSource(_writeCts.Token, cancellationToken);
                    token = linked.Token;
                }
                else
                {
                    token = _writeCts.Token;
                }
                await _writeGate.WaitAsync(token).ConfigureAwait(false);
            }
            catch (ObjectDisposedException)
            {
                throw new ModuleRpcException(14, "Connection closed");
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                throw;
            }
            catch (OperationCanceledException)
            {
                throw new ModuleRpcException(14, "Connection closed");
            }
            finally
            {
                linked?.Dispose();
            }
        }

        internal void ReleaseWriteGate() => _writeGate.Release();

        internal Task WriteWhileLockedAsync(byte[] encoded) =>
            IpcWire.WriteEncodedAsync(_stream, encoded, _writeCts.Token);

        internal async Task SendTerminalAsync(IpcServerCall call, uint callId, byte termCode, byte[]? termDetails)
        {
            byte[] encoded;
            try
            {
                encoded = IpcWire.EncodeTerminal(callId, termCode, termDetails, call.TrailersSnapshot, _server._maxPayload);
            }
            catch
            {
                var fallbackDetails = IpcWire.EncodeCoreError(13, "Failed to encode terminal frame");
                encoded = IpcWire.EncodeTerminal(callId, 13, fallbackDetails, null, _server._maxPayload);
            }

            bool acquired = false;
            try
            {
                await _writeGate.WaitAsync(_writeCts.Token).ConfigureAwait(false);
                acquired = true;
                if (!call.MarkTerminalSent())
                    return;
                await IpcWire.WriteEncodedAsync(_stream, encoded, _writeCts.Token).ConfigureAwait(false);
            }
            catch
            {
                call.MarkTerminalSent();
                AbortTransport();
            }
            finally
            {
                if (acquired)
                    _writeGate.Release();
            }
        }

        internal void SendErrorTerminal(uint callId, int code, string message)
        {
            var details = IpcWire.EncodeCoreError(code, message);
            var encoded = IpcWire.EncodeTerminal(callId, (byte)code, details, null, _server._maxPayload);
            StartCallTask(() => SendEncodedSafelyAsync(encoded));
        }

        private async Task SendEncodedSafelyAsync(byte[] encoded)
        {
            bool acquired = false;
            try
            {
                await _writeGate.WaitAsync(_writeCts.Token).ConfigureAwait(false);
                acquired = true;
                await IpcWire.WriteEncodedAsync(_stream, encoded, _writeCts.Token).ConfigureAwait(false);
            }
            catch
            {
                AbortTransport();
            }
            finally
            {
                if (acquired)
                    _writeGate.Release();
            }
        }

        internal AddCallResult TryAddCall(uint id, IpcServerCall call)
        {
            lock (_sync)
            {
                if (_draining) return AddCallResult.Draining;
                if (_calls.ContainsKey(id)) return AddCallResult.DuplicateId;
                if (_calls.Count >= _server._maxConcurrentCalls) return AddCallResult.LimitExceeded;
                _calls[id] = call;
                return AddCallResult.Added;
            }
        }

        internal void StartCallTask(Func<Task> work)
        {
            lock (_sync)
            {
                Task? task = null;
                task = Task.Run(async () =>
                {
                    try
                    {
                        await work().ConfigureAwait(false);
                    }
                    finally
                    {
                        lock (_sync) _callTasks.Remove(task!);
                    }
                });
                _callTasks.Add(task);
            }
        }

        internal IpcServerCall? GetCall(uint id)
        {
            lock (_sync)
            {
                _calls.TryGetValue(id, out var call);
                return call;
            }
        }

        internal void FinishCall(uint id)
        {
            bool shouldClose;
            lock (_sync)
            {
                _calls.Remove(id);
                shouldClose = _draining && _drainGoAwaySent && _calls.Count == 0;
            }
            if (shouldClose)
                AbortTransport();
        }

        internal bool IsDraining
        {
            get { lock (_sync) return _draining; }
        }

        internal Task BeginDrainAsync(bool force, bool boundedDrain = false)
        {
            bool sendDrain = false;
            bool sendForce = false;
            IpcServerCall[] active = Array.Empty<IpcServerCall>();
            TaskCompletionSource? doneTcs = null;

            lock (_sync)
            {
                if (force)
                {
                    if (_forced)
                        return _forceTask ?? Task.CompletedTask;
                    _draining = true;
                    _forced = true;
                    active = _calls.Values.ToArray();
                    _calls.Clear();
                    doneTcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                    _forceTask = doneTcs.Task;
                    sendForce = true;
                }
                else
                {
                    if (_draining)
                        return _drainTask ?? Task.CompletedTask;
                    _draining = true;
                    doneTcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                    _drainTask = doneTcs.Task;
                    sendDrain = true;
                }
            }

            if (sendForce)
            {
                _ = ForceCloseCoreAsync(active, doneTcs!);
                return doneTcs!.Task;
            }
            if (sendDrain)
            {
                _ = DrainCoreAsync(boundedDrain, doneTcs!);
                return doneTcs!.Task;
            }
            return Task.CompletedTask;
        }

        private async Task DrainCoreAsync(bool bounded, TaskCompletionSource done)
        {
            try
            {
                var goAway = IpcWire.EncodeGoAway(IpcWire.GoAwayDrain, "Server shutting down", _server._maxPayload);
                if (bounded)
                {
                    await SendControlBoundedAsync(goAway, ForceGoAwayTimeout).ConfigureAwait(false);
                }
                else
                {
                    bool acquired = false;
                    try
                    {
                        await _writeGate.WaitAsync(_writeCts.Token).ConfigureAwait(false);
                        acquired = true;
                        await IpcWire.WriteEncodedAsync(_stream, goAway, _writeCts.Token).ConfigureAwait(false);
                    }
                    catch
                    {
                        AbortTransport();
                    }
                    finally
                    {
                        if (acquired)
                            _writeGate.Release();
                    }
                }
            }
            catch { }
            finally
            {
                bool shouldClose;
                lock (_sync)
                {
                    _drainGoAwaySent = true;
                    shouldClose = _calls.Count == 0;
                }
                if (shouldClose)
                    AbortTransport();
                done.TrySetResult();
            }
        }

        private async Task ForceCloseCoreAsync(IpcServerCall[] active, TaskCompletionSource done)
        {
            // Cancel active handlers immediately so they don't block waiting for GOAWAY flush.
            foreach (var call in active)
                call.Cancel(14, "Server shutting down");
            try
            {
                var goAway = IpcWire.EncodeGoAway(IpcWire.GoAwayForce, "Server shutting down", _server._maxPayload);
                await SendControlBoundedAsync(goAway, ForceGoAwayTimeout).ConfigureAwait(false);
            }
            catch { }
            finally
            {
                AbortTransport();
                done.TrySetResult();
            }
        }

        private async Task SendControlBoundedAsync(byte[] encoded, TimeSpan timeout)
        {
            if (Volatile.Read(ref _aborted) != 0)
                return;
            using var cts = new CancellationTokenSource(timeout);
            bool acquired = false;
            try
            {
                acquired = await _writeGate.WaitAsync(timeout).ConfigureAwait(false);
                if (!acquired || Volatile.Read(ref _aborted) != 0)
                    return;
                using var abortReg = cts.Token.Register(AbortTransport);
                await IpcWire.WriteEncodedAsync(_stream, encoded, cts.Token).ConfigureAwait(false);
            }
            catch
            {
                AbortTransport();
            }
            finally
            {
                if (acquired)
                    _writeGate.Release();
            }
        }

        internal async Task WaitCallsAndCancelRemainingAsync()
        {
            while (true)
            {
                IpcServerCall[] remaining;
                Task[] tasks;
                Task? drainTask;
                Task? forceTask;
                lock (_sync)
                {
                    remaining = _calls.Values.ToArray();
                    _calls.Clear();
                    tasks = _callTasks.ToArray();
                    drainTask = _drainTask;
                    forceTask = _forceTask;
                }
                foreach (var call in remaining)
                    call.Cancel(1, "Connection closed");
                if (tasks.Length > 0)
                {
                    try { await Task.WhenAll(tasks).ConfigureAwait(false); } catch { }
                    continue;
                }
                if (drainTask != null)
                {
                    try { await drainTask.ConfigureAwait(false); } catch { }
                }
                if (forceTask != null)
                {
                    try { await forceTask.ConfigureAwait(false); } catch { }
                }
                break;
            }
        }
    }

    private readonly IpcServerOptions _options;
    private readonly int _maxPayload;
    private readonly int _maxConcurrentCalls;
    private readonly int _maxConnections;
    private readonly TimeSpan _handshakeTimeout;
    private readonly Dictionary<string, HandlerEntry> _handlers = new(StringComparer.Ordinal);
    private readonly object _sync = new();
    private readonly HashSet<IIpcListener> _listeners = new();
    private readonly HashSet<ServerConn> _conns = new();
    private readonly HashSet<Stream> _activeStreams = new();
    private readonly HashSet<Stream> _handshakingStreams = new();
    private readonly HashSet<Task> _tasks = new();
    private int _draining;
    private int _forced;

    public IpcServer(IpcServerOptions? options = null)
    {
        _options = options ?? new IpcServerOptions();
        _maxPayload = IpcWire.ClampMaxPayload(_options.MaxFramePayload);
        _handshakeTimeout = _options.HandshakeTimeout ?? DefaultHandshakeTimeout;
        if (_handshakeTimeout < TimeSpan.Zero)
            throw new ArgumentOutOfRangeException(nameof(options), "HandshakeTimeout must not be negative");
        if (_options.MaxConcurrentCalls < 0)
            throw new ArgumentOutOfRangeException(nameof(options), "MaxConcurrentCalls must not be negative");
        if (_options.MaxConnections < 0)
            throw new ArgumentOutOfRangeException(nameof(options), "MaxConnections must not be negative");
        _maxConcurrentCalls = _options.MaxConcurrentCalls == 0 ? DefaultMaxConcurrentCalls : _options.MaxConcurrentCalls;
        _maxConnections = _options.MaxConnections == 0 ? DefaultMaxConnections : _options.MaxConnections;
    }

    // Must be called while holding lock (_sync).
    private void StartTrackedTaskLocked(Func<Task> work)
    {
        Task? task = null;
        task = Task.Run(async () =>
        {
            try
            {
                await work().ConfigureAwait(false);
            }
            finally
            {
                lock (_sync) _tasks.Remove(task!);
            }
        });
        _tasks.Add(task);
    }

    public IpcServer Register(string path, bool requestStream, bool responseStream, Func<IpcServerCall, Task> handler)
    {
        if (string.IsNullOrEmpty(path) || !path.StartsWith('/'))
            throw new ArgumentException("Method path must start with '/'", nameof(path));
        ArgumentNullException.ThrowIfNull(handler);
        lock (_sync)
            _handlers[path] = new HandlerEntry(requestStream, responseStream, handler);
        return this;
    }

    public Task<string> ListenAsync(string endpoint, CancellationToken cancellationToken = default)
    {
        try
        {
            cancellationToken.ThrowIfCancellationRequested();
            var listener = IpcEndpoint.BindListener(endpoint);
            lock (_sync)
            {
                if (Volatile.Read(ref _draining) != 0)
                {
                    listener.Dispose();
                    return Task.FromException<string>(new ModuleRpcException(14, "Server is shutting down"));
                }
                _listeners.Add(listener);
                StartTrackedTaskLocked(() => AcceptLoopAsync(listener, cancellationToken));
            }
            return Task.FromResult(listener.LocalEndpoint);
        }
        catch (Exception ex)
        {
            return Task.FromException<string>(ex);
        }
    }

    internal static bool IsTransientAcceptException(Exception ex)
    {
        for (Exception? cur = ex; cur != null; cur = cur.InnerException)
        {
            if (cur is ObjectDisposedException or OperationCanceledException)
                return false;
            if (cur is SocketException se)
            {
                return se.SocketErrorCode is SocketError.ConnectionReset
                    or SocketError.ConnectionAborted
                    or SocketError.ConnectionRefused
                    or SocketError.Interrupted
                    or SocketError.WouldBlock
                    or SocketError.TimedOut
                    or SocketError.TooManyOpenSockets
                    or SocketError.NoBufferSpaceAvailable;
            }
            if (cur is Win32Exception w32)
            {
                return w32.NativeErrorCode is 109 or 232 or 233 or 535 or 995 or 10024 or 10054 or 10055;
            }
            if (cur is IOException ioe)
            {
                uint hr = unchecked((uint)ioe.HResult);
                if ((hr >> 16) == 0x8007u)
                {
                    int win32 = (int)(hr & 0xFFFFu);
                    if (win32 is 109 or 232 or 233 or 535 or 995)
                        return true;
                }
            }
        }
        return false;
    }

    private async Task AcceptLoopAsync(IIpcListener listener, CancellationToken cancellationToken)
    {
        try
        {
            while (Volatile.Read(ref _draining) == 0 && !cancellationToken.IsCancellationRequested)
            {
                Stream stream;
                try
                {
                    stream = await listener.AcceptAsync(cancellationToken).ConfigureAwait(false);
                }
                catch (ObjectDisposedException)
                {
                    break;
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch (Exception ex) when (IsTransientAcceptException(ex) && Volatile.Read(ref _draining) == 0 && !cancellationToken.IsCancellationRequested)
                {
                    try { await Task.Delay(20, cancellationToken).ConfigureAwait(false); }
                    catch (OperationCanceledException) { break; }
                    continue;
                }
                catch
                {
                    break;
                }

                bool accepted = false;
                bool drainingNow;
                lock (_sync)
                {
                    drainingNow = Volatile.Read(ref _draining) != 0 || cancellationToken.IsCancellationRequested;
                    if (!drainingNow && _activeStreams.Count < _maxConnections)
                    {
                        _activeStreams.Add(stream);
                        _handshakingStreams.Add(stream);
                        StartTrackedTaskLocked(() => ServeAcceptedStreamAsync(stream, cancellationToken));
                        accepted = true;
                    }
                }
                if (!accepted)
                {
                    try { await stream.DisposeAsync().ConfigureAwait(false); } catch { }
                    if (drainingNow)
                        break;
                }
            }
        }
        finally
        {
            lock (_sync) _listeners.Remove(listener);
            listener.Dispose();
        }
    }

    private async Task ServeAcceptedStreamAsync(Stream stream, CancellationToken cancellationToken)
    {
        try
        {
            await ServeStreamCoreAsync(stream, alreadyRegistered: true, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            // Accepted peer errors (timeout, invalid HELLO, forced shutdown) must not become unobserved exceptions.
        }
    }

    public async Task ServeChildAsync(CancellationToken cancellationToken = default)
    {
        var raw = (Environment.GetEnvironmentVariable(IpcWire.EnvVarIpc) ?? string.Empty).Trim();
        if (raw.Length == 0)
            throw new ModuleRpcException(9, $"{IpcWire.EnvVarIpc} environment variable not set");

        Stream stream;
        string? fdText = raw.StartsWith("fd:", StringComparison.Ordinal) ? raw["fd:".Length..] : null;
        if (fdText == null && int.TryParse(raw, out _))
            fdText = raw;

        if (fdText != null)
        {
            if (!int.TryParse(fdText, out int fd) || fd < 0)
                throw new ModuleRpcException(3, $"Invalid {IpcWire.EnvVarIpc} fd '{raw}'");
            stream = IpcEndpoint.OpenInheritedFdStream(fd);
        }
        else
        {
            stream = await IpcEndpoint.DialAsync(raw, cancellationToken).ConfigureAwait(false);
        }

        await ServeStreamAsync(stream, cancellationToken).ConfigureAwait(false);
    }

    public Task ServeStreamAsync(Stream stream, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(stream);
        return ServeStreamCoreAsync(stream, alreadyRegistered: false, cancellationToken);
    }

    private async Task ServeStreamCoreAsync(Stream stream, bool alreadyRegistered, CancellationToken cancellationToken)
    {
        if (!alreadyRegistered)
        {
            bool allowed;
            lock (_sync)
            {
                allowed = Volatile.Read(ref _forced) == 0 && _activeStreams.Count < _maxConnections;
                if (allowed)
                {
                    _activeStreams.Add(stream);
                    _handshakingStreams.Add(stream);
                }
            }
            if (!allowed)
            {
                try { await stream.DisposeAsync().ConfigureAwait(false); } catch { }
                return;
            }
        }

        try
        {
            using var frameReader = new IpcWire.BufferedFrameReader(stream);
            // Handshake phase with timeout and capped handshake payload size.
            int handshakeMaxPayload = Math.Min(IpcWire.MaxHandshakePayload, _maxPayload);
            using (var hsTimeout = _handshakeTimeout == TimeSpan.Zero
                       ? new CancellationTokenSource()
                       : new CancellationTokenSource(_handshakeTimeout))
            using (var hsCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, hsTimeout.Token))
            {
                int hsState = 0; // 0 = active, 1 = completed, 2 = aborted
                using var hsAbortReg = hsCts.Token.Register(() =>
                {
                    if (Interlocked.CompareExchange(ref hsState, 2, 0) == 0)
                    {
                        try { stream.Dispose(); } catch { }
                    }
                });
                if (_handshakeTimeout == TimeSpan.Zero)
                    hsTimeout.Cancel();

                var helloFrame = await frameReader.ReadFrameAsync(handshakeMaxPayload, hsCts.Token).ConfigureAwait(false);
                if (helloFrame == null) return;
                if (helloFrame.Value.CallId != 0 || helloFrame.Value.Kind != IpcWire.KindHello)
                    throw new ModuleRpcException(13, $"Expected HELLO, got kind {helloFrame.Value.Kind}");
                var hello = IpcWire.DecodeHello(helloFrame.Value.Payload);

                IpcHandshakeDecision decision;
                if (hello.Version != IpcWire.ProtocolVersion)
                {
                    decision = new IpcHandshakeDecision(1, $"Unsupported SIPC version {hello.Version}");
                }
                else if (_options.Handshake != null)
                {
                    decision = _options.Handshake(new IpcHandshakeInfo(hello.Version, hello.Flags, hello.Metadata));
                }
                else
                {
                    decision = new IpcHandshakeDecision(0);
                }

                var ackBytes = IpcWire.EncodeHelloAck(decision.Status, decision.Message, decision.Metadata, handshakeMaxPayload);
                await IpcWire.WriteEncodedAsync(stream, ackBytes, hsCts.Token).ConfigureAwait(false);
                if (decision.Status != 0)
                    return;
                if (Interlocked.CompareExchange(ref hsState, 1, 0) != 0)
                    return;
            }

            var conn = new ServerConn(this, stream);
            bool forced;
            bool draining;
            lock (_sync)
            {
                _handshakingStreams.Remove(stream);
                forced = Volatile.Read(ref _forced) != 0;
                draining = Volatile.Read(ref _draining) != 0;
                if (!forced && !draining)
                    _conns.Add(conn);
            }
            if (forced || draining)
            {
                await conn.BeginDrainAsync(force: forced, boundedDrain: true).ConfigureAwait(false);
                return;
            }

            using var watchReg = cancellationToken.Register(() => _ = conn.BeginDrainAsync(true));
            try
            {
                while (true)
                {
                    IpcWire.Frame? maybeFrame;
                    try
                    {
                        maybeFrame = await frameReader.ReadFrameAsync(_maxPayload, CancellationToken.None).ConfigureAwait(false);
                    }
                    catch
                    {
                        break;
                    }
                    if (maybeFrame == null) break;
                    var f = maybeFrame.Value;

                    switch (f.Kind)
                    {
                        case IpcWire.KindOpen:
                            HandleOpen(conn, f);
                            break;
                        case IpcWire.KindMessage:
                            conn.GetCall(f.CallId)?.EnqueueMessage(f.Payload);
                            break;
                        case IpcWire.KindHalfClose:
                            conn.GetCall(f.CallId)?.EnqueueHalfClose();
                            break;
                        case IpcWire.KindCancel:
                            conn.GetCall(f.CallId)?.Cancel(IpcWire.DecodeCancel(f.Payload));
                            break;
                    }
                }
            }
            finally
            {
                // Abort transport BEFORE awaiting call tasks so any handler blocked in
                // Stream.WriteAsync on a saturated send buffer (e.g. peer write half-close
                // without reading) unblocks immediately instead of deadlocking.
                conn.AbortTransport();
                await conn.WaitCallsAndCancelRemainingAsync().ConfigureAwait(false);
                lock (_sync) _conns.Remove(conn);
            }
        }
        finally
        {
            lock (_sync)
            {
                _handshakingStreams.Remove(stream);
                _activeStreams.Remove(stream);
            }
            try { await stream.DisposeAsync().ConfigureAwait(false); } catch { }
        }
    }

    private void HandleOpen(ServerConn conn, IpcWire.Frame f)
    {
        uint callId = f.CallId;
        if (callId == 0) return;

        if (conn.IsDraining || Volatile.Read(ref _draining) != 0)
        {
            conn.SendErrorTerminal(callId, 14, "Server is draining");
            return;
        }

        IpcWire.OpenPayload open;
        try
        {
            open = IpcWire.DecodeOpen(f.Payload);
        }
        catch (ModuleRpcException ex)
        {
            conn.SendErrorTerminal(callId, 3, ex.Message);
            return;
        }

        HandlerEntry? entry;
        lock (_sync) _handlers.TryGetValue(open.Path, out entry);
        if (entry == null)
        {
            conn.SendErrorTerminal(callId, 12, "Unknown RPC method");
            return;
        }

        if (open.HasShape && (open.RequestStream != entry.RequestStream || open.ResponseStream != entry.ResponseStream))
        {
            conn.SendErrorTerminal(callId, 3, "RPC cardinality does not match the service");
            return;
        }

        TimeSpan? timeout = null;
        if (open.HasTimeout)
        {
            if (open.TimeoutMs == 0)
            {
                conn.SendErrorTerminal(callId, 4, "Deadline exceeded");
                return;
            }
            double maxMs = TimeSpan.MaxValue.TotalMilliseconds - 1;
            if (open.TimeoutMs <= maxMs)
                timeout = TimeSpan.FromMilliseconds(open.TimeoutMs);
        }

        // Use the registered handler's authoritative cardinality so OPEN frames with has_shape == false
        // still enforce streaming/unary semantics accurately.
        var serverCall = new IpcServerCall(
            conn,
            callId,
            _maxPayload,
            open.Path,
            entry.RequestStream,
            entry.ResponseStream,
            open.Metadata,
            timeout);
        var addResult = conn.TryAddCall(callId, serverCall);
        if (addResult != AddCallResult.Added)
        {
            serverCall.Dispose();
            switch (addResult)
            {
                case AddCallResult.Draining:
                    conn.SendErrorTerminal(callId, 14, "Server is draining");
                    break;
                case AddCallResult.LimitExceeded:
                    conn.SendErrorTerminal(callId, 8, "Max concurrent calls exceeded");
                    break;
                default:
                    conn.SendErrorTerminal(callId, 3, "Duplicate call_id");
                    break;
            }
            return;
        }

        conn.StartCallTask(() => RunHandlerAsync(conn, callId, serverCall, entry));
    }

    private async Task RunHandlerAsync(ServerConn conn, uint callId, IpcServerCall call, HandlerEntry entry)
    {
        try
        {
            byte termCode = 0;
            byte[]? termDetails = null;
            try
            {
                await entry.Handler(call).ConfigureAwait(false);
            }
            catch (ModuleRpcException ex)
            {
                termCode = (byte)(ex.Code is >= 1 and <= 16 ? ex.Code : 13);
                termDetails = ex.Details.Length > 0 ? ex.Details : IpcWire.EncodeCoreError(termCode, ex.Message);
            }
            catch (OperationCanceledException)
            {
                termCode = 1;
                termDetails = IpcWire.EncodeCoreError(1, "Call cancelled");
            }
            catch (Exception ex)
            {
                termCode = 13;
                termDetails = IpcWire.EncodeCoreError(13, ex.Message);
            }

            // Critical invariant: if cancelled/timed out/protocol-errored before handler finished,
            // NEVER send code 0 even if the handler swallowed cancellation and returned normally.
            if (call.CancelError is { } cancelErr)
            {
                termCode = (byte)(cancelErr.Code is >= 1 and <= 16 ? cancelErr.Code : 1);
                termDetails = cancelErr.Details.Length > 0 ? cancelErr.Details : IpcWire.EncodeCoreError(termCode, cancelErr.Message);
            }
            else if (termCode == 0 && !entry.ResponseStream && call.SentCount != 1)
            {
                termCode = 13;
                termDetails = IpcWire.EncodeCoreError(13, "Missing unary response");
            }

            await conn.SendTerminalAsync(call, callId, termCode, termDetails).ConfigureAwait(false);
        }
        finally
        {
            call.Dispose();
            conn.FinishCall(callId);
        }
    }

    public async Task GracefulStopAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default)
    {
        if (timeout is { } t && t < TimeSpan.Zero)
            throw new ArgumentOutOfRangeException(nameof(timeout), "Timeout must not be negative");

        IIpcListener[] listeners;
        ServerConn[] conns;
        Task[] tasks;
        lock (_sync)
        {
            Volatile.Write(ref _draining, 1);
            listeners = _listeners.ToArray();
            _listeners.Clear();
            conns = _conns.ToArray();
            tasks = _tasks.ToArray();
        }
        foreach (var l in listeners) l.Dispose();
        foreach (var c in conns) _ = c.BeginDrainAsync(false);

        if (tasks.Length == 0) return;

        var waitAll = Task.WhenAll(tasks);
        if (timeout == null && !cancellationToken.CanBeCanceled)
        {
            try { await waitAll.ConfigureAwait(false); } catch { }
            return;
        }

        if (timeout is { } tv && tv == TimeSpan.Zero)
        {
            await StopAsync().ConfigureAwait(false);
            return;
        }

        using var timeoutCts = timeout is { } tVal ? new CancellationTokenSource(tVal) : null;
        using var cts = timeoutCts != null
            ? CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, timeoutCts.Token)
            : CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        try
        {
            await waitAll.WaitAsync(cts.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            await StopAsync().ConfigureAwait(false);
        }
        catch { }
    }

    public async Task StopAsync()
    {
        IIpcListener[] listeners;
        ServerConn[] conns;
        Stream[] handshaking;
        Task[] tasks;
        lock (_sync)
        {
            Volatile.Write(ref _draining, 1);
            Volatile.Write(ref _forced, 1);
            listeners = _listeners.ToArray();
            _listeners.Clear();
            conns = _conns.ToArray();
            handshaking = _handshakingStreams.ToArray();
            tasks = _tasks.ToArray();
        }
        foreach (var l in listeners) l.Dispose();
        foreach (var hs in handshaking)
        {
            try { hs.Dispose(); } catch { }
        }
        var forceTasks = conns.Select(c => c.BeginDrainAsync(true)).ToArray();
        if (forceTasks.Length > 0)
        {
            try { await Task.WhenAll(forceTasks).ConfigureAwait(false); } catch { }
        }
        if (tasks.Length > 0)
        {
            try { await Task.WhenAll(tasks).ConfigureAwait(false); } catch { }
        }
    }

    public async ValueTask DisposeAsync()
    {
        await StopAsync().ConfigureAwait(false);
    }
}
