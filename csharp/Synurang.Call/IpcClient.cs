using System.Buffers;
using System.Diagnostics;
using System.IO.Pipes;
using System.Threading.Channels;

namespace Synurang;

public sealed record IpcClientOptions(
    IReadOnlyList<IpcMetadataEntry>? HelloMetadata = null,
    TimeSpan? HandshakeTimeout = null,
    int MaxFramePayload = IpcWire.MaxFramePayload);

/// <summary>Full-duplex multiplexed SIPC v1 client implementing <see cref="IModuleTransport"/>.</summary>
public sealed class IpcClient : IModuleTransport, IAsyncDisposable
{
    private static readonly TimeSpan DefaultHandshakeTimeout = TimeSpan.FromSeconds(5);

    private readonly Stream _stream;
    private readonly IpcWire.BufferedFrameReader _frameReader;
    private readonly int _maxPayload;
    private readonly Channel<byte[]> _outbound;
    private readonly CancellationTokenSource _ioCts = new();
    private readonly Task _readerTask;
    private readonly Task _writerTask;

    private readonly object _sync = new();
    private readonly Dictionary<uint, IpcCall> _calls = new();
    private uint _nextId;
    private int _alive = 1;
    private int _draining;
    private Task? _disposeTask;

    public bool IsAlive => Volatile.Read(ref _alive) != 0;
    public bool IsDraining => Volatile.Read(ref _draining) != 0;
    public IReadOnlyList<IpcMetadataEntry> HelloMetadata { get; }
    internal int MaxFramePayload => _maxPayload;

    private IpcClient(Stream stream, IpcWire.BufferedFrameReader frameReader, int maxPayload, IReadOnlyList<IpcMetadataEntry> helloMetadata)
    {
        _stream = stream;
        _frameReader = frameReader;
        _maxPayload = maxPayload;
        HelloMetadata = helloMetadata;
        _outbound = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(256)
        {
            SingleReader = true,
            SingleWriter = false,
            AllowSynchronousContinuations = false,
            FullMode = BoundedChannelFullMode.Wait,
        });
        _readerTask = Task.Run(ReadLoopAsync);
        _writerTask = Task.Run(WriteLoopAsync);
    }

    public static async Task<IpcClient> ConnectAsync(
        string endpoint,
        IpcClientOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        var stream = await IpcEndpoint.DialAsync(endpoint, cancellationToken).ConfigureAwait(false);
        try
        {
            return await FromStreamAsync(stream, options, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            await stream.DisposeAsync().ConfigureAwait(false);
            throw;
        }
    }

    private static ModuleRpcException HandshakeAbortException(
        CancellationTokenSource timeoutCts,
        CancellationToken cancellationToken)
    {
        if (cancellationToken.IsCancellationRequested)
            return new ModuleRpcException(1, "Call cancelled");
        if (timeoutCts.IsCancellationRequested)
            return new ModuleRpcException(4, "IPC handshake deadline exceeded");
        return new ModuleRpcException(1, "Call cancelled");
    }

    public static async Task<IpcClient> FromStreamAsync(
        Stream stream,
        IpcClientOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(stream);
        options ??= new IpcClientOptions();
        int maxPayload = IpcWire.ClampMaxPayload(options.MaxFramePayload);
        int handshakeMaxPayload = Math.Min(IpcWire.MaxHandshakePayload, maxPayload);
        TimeSpan handshakeTimeout = options.HandshakeTimeout ?? DefaultHandshakeTimeout;
        if (handshakeTimeout < TimeSpan.Zero)
            throw new ArgumentOutOfRangeException(nameof(options), "HandshakeTimeout must not be negative");

        var helloBytes = IpcWire.EncodeHello(0, options.HelloMetadata, handshakeMaxPayload);

        using var timeoutCts = handshakeTimeout == TimeSpan.Zero
            ? new CancellationTokenSource()
            : new CancellationTokenSource(handshakeTimeout);
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, timeoutCts.Token);

        // 0 = active, 1 = completed, 2 = aborted
        int handshakeState = 0;

        // Force-close stream if handshake times out or is cancelled so blocking reads wake immediately,
        // without racing against a completed handshake handing off the stream to IpcClient.
        using var abortReg = linkedCts.Token.Register(() =>
        {
            if (Interlocked.CompareExchange(ref handshakeState, 2, 0) == 0)
            {
                try { stream.Dispose(); } catch { }
            }
        });
        if (handshakeTimeout == TimeSpan.Zero)
            timeoutCts.Cancel();

        var frameReader = new IpcWire.BufferedFrameReader(stream);
        bool readerTransferred = false;
        try
        {
            await IpcWire.WriteEncodedAsync(stream, helloBytes, linkedCts.Token).ConfigureAwait(false);
            var ackFrame = await frameReader.ReadFrameAsync(handshakeMaxPayload, linkedCts.Token).ConfigureAwait(false);
            if (ackFrame == null)
            {
                if (Volatile.Read(ref handshakeState) == 2)
                    throw HandshakeAbortException(timeoutCts, cancellationToken);
                throw new ModuleRpcException(14, "IPC server closed before HELLO_ACK");
            }
            if (ackFrame.Value.CallId != 0 || ackFrame.Value.Kind != IpcWire.KindHelloAck)
                throw new ModuleRpcException(13, $"Unexpected handshake frame kind {ackFrame.Value.Kind}");
            var ack = IpcWire.DecodeHelloAck(ackFrame.Value.Payload);
            if (ack.Version != IpcWire.ProtocolVersion)
                throw new ModuleRpcException(13, $"Unsupported SIPC version {ack.Version}");
            if (ack.Status != 0)
            {
                var msg = string.IsNullOrEmpty(ack.Message)
                    ? $"IPC handshake rejected (status={ack.Status})"
                    : ack.Message;
                throw new ModuleRpcException(7, msg);
            }
            if (Interlocked.CompareExchange(ref handshakeState, 1, 0) != 0)
                throw HandshakeAbortException(timeoutCts, cancellationToken);
            var client = new IpcClient(stream, frameReader, maxPayload, ack.Metadata);
            readerTransferred = true;
            return client;
        }
        catch (ModuleRpcException ex) when (ex.Code == 14 && Volatile.Read(ref handshakeState) == 2)
        {
            throw HandshakeAbortException(timeoutCts, cancellationToken);
        }
        catch (ModuleRpcException)
        {
            throw;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw new ModuleRpcException(1, "Call cancelled");
        }
        catch (OperationCanceledException) when (timeoutCts.IsCancellationRequested)
        {
            throw new ModuleRpcException(4, "IPC handshake deadline exceeded");
        }
        catch (Exception) when (Volatile.Read(ref handshakeState) == 2)
        {
            throw HandshakeAbortException(timeoutCts, cancellationToken);
        }
        finally
        {
            if (!readerTransferred)
                frameReader.Dispose();
        }
    }

    public static async Task<IpcProcess> SpawnAsync(
        string executable,
        IReadOnlyList<string>? args = null,
        IpcClientOptions? options = null,
        string? workingDirectory = null,
        IReadOnlyDictionary<string, string>? environment = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(executable))
            throw new ArgumentException("Executable path must not be empty", nameof(executable));

        options ??= new IpcClientOptions();
        TimeSpan handshakeTimeout = options.HandshakeTimeout ?? DefaultHandshakeTimeout;
        if (handshakeTimeout < TimeSpan.Zero)
            throw new ArgumentOutOfRangeException(nameof(options), "HandshakeTimeout must not be negative");

        long started = Stopwatch.GetTimestamp();
        var (process, stream) = OperatingSystem.IsWindows()
            ? await SpawnWindowsAsync(executable, args, workingDirectory, environment, handshakeTimeout, cancellationToken).ConfigureAwait(false)
            : await SpawnUnixAsync(executable, args, workingDirectory, environment, handshakeTimeout, cancellationToken).ConfigureAwait(false);

        try
        {
            var remaining = handshakeTimeout - Stopwatch.GetElapsedTime(started);
            if (remaining < TimeSpan.Zero)
                remaining = TimeSpan.Zero;
            var client = await FromStreamAsync(stream, options with { HandshakeTimeout = remaining }, cancellationToken).ConfigureAwait(false);
            return new IpcProcess(process, client);
        }
        catch
        {
            await stream.DisposeAsync().ConfigureAwait(false);
            await IpcProcess.KillAndWaitAsync(process).ConfigureAwait(false);
            process.Dispose();
            throw;
        }
    }

    private static ProcessStartInfo BuildStartInfo(
        string executable,
        IReadOnlyList<string>? args,
        string? workingDirectory,
        IReadOnlyDictionary<string, string>? environment,
        string ipcEndpoint)
    {
        var psi = new ProcessStartInfo(executable)
        {
            UseShellExecute = false,
            WorkingDirectory = string.IsNullOrEmpty(workingDirectory) ? string.Empty : workingDirectory,
        };
        if (args != null)
        {
            foreach (var arg in args)
                psi.ArgumentList.Add(arg);
        }
        if (environment != null)
        {
            foreach (var kv in environment)
                psi.Environment[kv.Key] = kv.Value;
        }
        psi.Environment[IpcWire.EnvVarIpc] = ipcEndpoint;
        return psi;
    }

    private static async Task<(Process Process, Stream Stream)> SpawnUnixAsync(
        string executable,
        IReadOnlyList<string>? args,
        string? workingDirectory,
        IReadOnlyDictionary<string, string>? environment,
        TimeSpan handshakeTimeout,
        CancellationToken cancellationToken)
    {
        var dir = Directory.CreateTempSubdirectory("synurang-ipc-");
        if (!OperatingSystem.IsWindows())
            IpcEndpoint.SetUnixMode0700(dir.FullName);
        var sockPath = Path.Combine(dir.FullName, "ipc.sock");
        var endpoint = "unix://" + sockPath;
        IIpcListener? listener = null;
        Process? process = null;
        try
        {
            listener = IpcEndpoint.BindListener(endpoint);
            var psi = BuildStartInfo(executable, args, workingDirectory, environment, endpoint);
            try
            {
                process = Process.Start(psi) ?? throw new ModuleRpcException(14, $"Failed to start child process '{executable}'");
            }
            catch (ModuleRpcException) { throw; }
            catch (Exception ex)
            {
                throw new ModuleRpcException(14, $"Failed to start child process '{executable}': {ex.Message}");
            }

            var stream = await WaitForChildConnectionAsync(
                listener.AcceptAsync,
                process,
                handshakeTimeout,
                cancellationToken).ConfigureAwait(false);
            return (process, stream);
        }
        catch
        {
            if (process != null)
            {
                await IpcProcess.KillAndWaitAsync(process).ConfigureAwait(false);
                process.Dispose();
            }
            throw;
        }
        finally
        {
            listener?.Dispose();
            try { Directory.Delete(dir.FullName, recursive: true); } catch { }
        }
    }

    private static async Task<(Process Process, Stream Stream)> SpawnWindowsAsync(
        string executable,
        IReadOnlyList<string>? args,
        string? workingDirectory,
        IReadOnlyDictionary<string, string>? environment,
        TimeSpan handshakeTimeout,
        CancellationToken cancellationToken)
    {
        if (!OperatingSystem.IsWindows())
            throw new PlatformNotSupportedException();
        var shortName = $"synurang-ipc-{Guid.NewGuid():N}";
        var endpoint = $@"pipe:\\.\pipe\{shortName}";
        var pipeServer = new NamedPipeServerStream(
            shortName,
            PipeDirection.InOut,
            1,
            PipeTransmissionMode.Byte,
            PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly | PipeOptions.FirstPipeInstance);
        Process? process = null;
        bool transferred = false;
        try
        {
            var psi = BuildStartInfo(executable, args, workingDirectory, environment, endpoint);
            try
            {
                process = Process.Start(psi) ?? throw new ModuleRpcException(14, $"Failed to start child process '{executable}'");
            }
            catch (ModuleRpcException) { throw; }
            catch (Exception ex)
            {
                throw new ModuleRpcException(14, $"Failed to start child process '{executable}': {ex.Message}");
            }

            await WaitForChildConnectionAsync(
                async ct =>
                {
                    await pipeServer.WaitForConnectionAsync(ct).ConfigureAwait(false);
                    return pipeServer;
                },
                process,
                handshakeTimeout,
                cancellationToken).ConfigureAwait(false);
            transferred = true;
            return (process, pipeServer);
        }
        catch
        {
            if (process != null)
            {
                await IpcProcess.KillAndWaitAsync(process).ConfigureAwait(false);
                process.Dispose();
            }
            throw;
        }
        finally
        {
            if (!transferred)
                pipeServer.Dispose();
        }
    }

    private static async Task<Stream> WaitForChildConnectionAsync(
        Func<CancellationToken, Task<Stream>> acceptAsync,
        Process process,
        TimeSpan handshakeTimeout,
        CancellationToken cancellationToken)
    {
        using var timeoutCts = handshakeTimeout == TimeSpan.Zero
            ? new CancellationTokenSource()
            : new CancellationTokenSource(handshakeTimeout);
        if (handshakeTimeout == TimeSpan.Zero)
            timeoutCts.Cancel();
        using var acceptCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, timeoutCts.Token);
        var acceptTask = acceptAsync(acceptCts.Token);
        var exitTask = process.WaitForExitAsync(acceptCts.Token);

        var finished = await Task.WhenAny(acceptTask, exitTask).ConfigureAwait(false);
        if (finished == exitTask)
        {
            acceptCts.Cancel();
            try
            {
                var acceptedStream = await acceptTask.ConfigureAwait(false);
                try { await acceptedStream.DisposeAsync().ConfigureAwait(false); } catch { }
            }
            catch { }
            if (cancellationToken.IsCancellationRequested)
                throw new ModuleRpcException(1, "Call cancelled");
            if (timeoutCts.IsCancellationRequested)
                throw new ModuleRpcException(4, "IPC handshake deadline exceeded");
            int exitCode = process.HasExited ? process.ExitCode : -1;
            throw new ModuleRpcException(14, $"Child process exited before connecting (exit code {exitCode})");
        }

        acceptCts.Cancel();
        try { return await acceptTask.ConfigureAwait(false); }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw new ModuleRpcException(1, "Call cancelled");
        }
        catch (OperationCanceledException) when (timeoutCts.IsCancellationRequested)
        {
            throw new ModuleRpcException(4, "IPC handshake deadline exceeded");
        }
        catch (ModuleRpcException)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new ModuleRpcException(14, $"Child IPC accept failed: {ex.Message}");
        }
    }

    public IModuleCall Open(string path, bool requestStream, bool responseStream, ModuleCallOptions? options = null)
    {
        options ??= new ModuleCallOptions();
        if (options.Timeout is { } timeout && timeout < TimeSpan.Zero)
            throw new ArgumentOutOfRangeException(nameof(options), "Timeout must not be negative");
        if (string.IsNullOrEmpty(path) || !path.StartsWith('/') || path.Contains('\0'))
            throw new ModuleRpcException(3, "Method path must start with '/'");
        if (options.CancellationToken.IsCancellationRequested)
            throw new ModuleRpcException(1, "Call cancelled");
        if (!IsAlive)
            throw new ModuleRpcException(14, "IPC connection closed");
        if (IsDraining)
            throw new ModuleRpcException(14, "IPC server is draining");

        bool hasTimeout = false;
        ulong timeoutMs = ulong.MaxValue;
        if (options.Timeout is { } t)
        {
            if (t == TimeSpan.Zero)
                throw new ModuleRpcException(4, "Deadline exceeded");
            hasTimeout = true;
            timeoutMs = (ulong)Math.Ceiling(t.TotalMilliseconds);
        }

        uint id;
        byte[] openBytes;
        IpcCall call;
        lock (_sync)
        {
            if (!IsAlive)
                throw new ModuleRpcException(14, "IPC connection closed");
            if (IsDraining)
                throw new ModuleRpcException(14, "IPC server is draining");
            id = AllocateIdLocked();
            var openPayload = new IpcWire.OpenPayload(
                requestStream,
                responseStream,
                HasShape: true,
                hasTimeout,
                timeoutMs,
                path,
                options.Metadata ?? Array.Empty<IpcMetadataEntry>());
            // Encode and validate frame size synchronously BEFORE registering the call.
            openBytes = IpcWire.EncodeOpen(id, openPayload, _maxPayload);
            call = new IpcCall(this, id, options);
            _calls[id] = call;
        }

        try
        {
            EnqueueOpenBlocking(openBytes, options.CancellationToken);
        }
        catch
        {
            RemoveCall(id);
            throw;
        }

        // Register cancellation token and deadline timer ONLY after OPEN is enqueued so
        // CANCEL can never be enqueued before OPEN.
        call.Activate(options);
        return call;
    }

    public Task<byte[]> UnaryAsync(string path, byte[] request, ModuleCallOptions? options = null) =>
        ModuleClient.UnaryAsync(this, path, request, static b => b, static b => b, options);

    private uint AllocateIdLocked()
    {
        for (int i = 0; i < 65536; i++)
        {
            uint id = unchecked(++_nextId);
            if (id == 0) continue;
            if (!_calls.ContainsKey(id)) return id;
        }
        throw new ModuleRpcException(8, "Exhausted active IPC call IDs");
    }

    internal bool TryEnqueue(byte[] encodedFrame) =>
        IsAlive && _outbound.Writer.TryWrite(encodedFrame);

    private void EnqueueOpenBlocking(byte[] openBytes, CancellationToken cancellationToken)
    {
        while (true)
        {
            if (!IsAlive)
                throw new ModuleRpcException(14, "IPC connection closed");
            if (cancellationToken.IsCancellationRequested)
                throw new ModuleRpcException(1, "Call cancelled");
            if (_outbound.Writer.TryWrite(openBytes))
                return;

            CancellationTokenSource? linked = null;
            try
            {
                CancellationToken token;
                if (cancellationToken.CanBeCanceled)
                {
                    linked = CancellationTokenSource.CreateLinkedTokenSource(_ioCts.Token, cancellationToken);
                    token = linked.Token;
                }
                else
                {
                    token = _ioCts.Token;
                }
                if (!_outbound.Writer.WaitToWriteAsync(token).AsTask().GetAwaiter().GetResult())
                    throw new ModuleRpcException(14, "IPC connection closed");
            }
            catch (ObjectDisposedException)
            {
                throw new ModuleRpcException(14, "IPC connection closed");
            }
            catch (ChannelClosedException)
            {
                throw new ModuleRpcException(14, "IPC connection closed");
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                throw new ModuleRpcException(1, "Call cancelled");
            }
            catch (OperationCanceledException)
            {
                throw new ModuleRpcException(14, "IPC connection closed");
            }
            finally
            {
                linked?.Dispose();
            }
        }
    }

    internal async Task<bool> WaitToWriteAsync(CancellationToken cancellationToken)
    {
        if (!IsAlive) return false;
        CancellationTokenSource? linked = null;
        try
        {
            CancellationToken token;
            if (cancellationToken.CanBeCanceled)
            {
                linked = CancellationTokenSource.CreateLinkedTokenSource(_ioCts.Token, cancellationToken);
                token = linked.Token;
            }
            else
            {
                token = _ioCts.Token;
            }
            return await _outbound.Writer.WaitToWriteAsync(token).ConfigureAwait(false);
        }
        catch (ObjectDisposedException)
        {
            return false;
        }
        catch (ChannelClosedException)
        {
            return false;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        finally
        {
            linked?.Dispose();
        }
    }

    internal void EnqueueControl(byte[] encodedFrame)
    {
        if (!IsAlive) return;
        if (_outbound.Writer.TryWrite(encodedFrame)) return;
        _ = EnqueueControlBackgroundAsync(encodedFrame);
    }

    private async Task EnqueueControlBackgroundAsync(byte[] encodedFrame)
    {
        try
        {
            await _outbound.Writer.WriteAsync(encodedFrame, _ioCts.Token).ConfigureAwait(false);
        }
        catch
        {
            // Connection closed or channel completed.
        }
    }

    internal void RemoveCall(uint id)
    {
        lock (_sync) _calls.Remove(id);
    }

    private async Task WriteLoopAsync()
    {
        var scratch = ArrayPool<byte>.Shared.Rent(IpcWire.WriteCoalesceLimit);
        var batch = new List<byte[]>(IpcWire.WriteBatchMaxFrames);
        try
        {
            while (await _outbound.Reader.WaitToReadAsync(_ioCts.Token).ConfigureAwait(false))
            {
                while (_outbound.Reader.TryRead(out var first))
                {
                    batch.Clear();
                    batch.Add(first);
                    int totalBytes = first.Length;
                    while (batch.Count < IpcWire.WriteBatchMaxFrames
                           && totalBytes < IpcWire.WriteBatchMaxBytes
                           && _outbound.Reader.TryRead(out var next))
                    {
                        batch.Add(next);
                        totalBytes += next.Length;
                    }
                    await IpcWire.WriteBatchAsync(_stream, batch, scratch, _ioCts.Token).ConfigureAwait(false);
                }
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            var err = ex as ModuleRpcException ?? new ModuleRpcException(14, $"IPC write failed: {ex.Message}");
            FailAll(err);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(scratch);
        }
    }

    private async Task ReadLoopAsync()
    {
        try
        {
            while (true)
            {
                var frame = await _frameReader.ReadFrameAsync(_maxPayload, _ioCts.Token).ConfigureAwait(false);
                if (frame == null)
                {
                    FailAll(new ModuleRpcException(14, "IPC connection closed"));
                    return;
                }
                var f = frame.Value;
                switch (f.Kind)
                {
                    case IpcWire.KindMessage:
                    {
                        IpcCall? call;
                        lock (_sync) _calls.TryGetValue(f.CallId, out call);
                        call?.DeliverMessage(f.Payload);
                        break;
                    }
                    case IpcWire.KindTerminal:
                    {
                        IpcCall? call;
                        lock (_sync)
                        {
                            _calls.TryGetValue(f.CallId, out call);
                            _calls.Remove(f.CallId);
                        }
                        if (call != null)
                        {
                            try
                            {
                                var term = IpcWire.DecodeTerminal(f.Payload);
                                ModuleRpcException? err = null;
                                if (term.Code != 0)
                                {
                                    int code = term.Code is >= 1 and <= 16 ? term.Code : 2;
                                    err = IpcWire.DecodeCoreError(code, term.Details);
                                }
                                call.DeliverTerminal(err, term.Trailers);
                            }
                            catch (ModuleRpcException decErr)
                            {
                                call.DeliverTerminal(decErr, Array.Empty<IpcMetadataEntry>());
                            }
                        }
                        break;
                    }
                    case IpcWire.KindGoAway:
                    {
                        if (f.CallId == 0)
                        {
                            Volatile.Write(ref _draining, 1);
                            try
                            {
                                var ga = IpcWire.DecodeGoAway(f.Payload);
                                if (ga.Reason == IpcWire.GoAwayForce)
                                {
                                    var msg = string.IsNullOrEmpty(ga.Message) ? "Server forced shutdown" : ga.Message;
                                    FailAll(new ModuleRpcException(14, msg));
                                    return;
                                }
                            }
                            catch (ModuleRpcException decErr)
                            {
                                FailAll(decErr);
                                return;
                            }
                        }
                        break;
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            FailAll(new ModuleRpcException(14, "IPC client closed"));
        }
        catch (Exception ex)
        {
            var err = ex as ModuleRpcException ?? new ModuleRpcException(14, $"IPC read failed: {ex.Message}");
            FailAll(err);
        }
        finally
        {
            _frameReader.Dispose();
        }
    }

    private void FailAll(ModuleRpcException error)
    {
        if (Interlocked.Exchange(ref _alive, 0) == 0) return;
        IpcCall[] active;
        lock (_sync)
        {
            active = _calls.Values.ToArray();
            _calls.Clear();
        }
        _outbound.Writer.TryComplete();
        try { _ioCts.Cancel(); } catch (ObjectDisposedException) { }
        foreach (var call in active)
            call.DeliverTerminal(error, Array.Empty<IpcMetadataEntry>());
    }

    public ValueTask DisposeAsync()
    {
        TaskCompletionSource? tcs = null;
        Task disposeTask;
        lock (_sync)
        {
            if (_disposeTask == null)
            {
                tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                _disposeTask = tcs.Task;
            }
            disposeTask = _disposeTask;
        }
        if (tcs != null)
            _ = DisposeCoreAsync(tcs);
        return new ValueTask(disposeTask);
    }

    private async Task DisposeCoreAsync(TaskCompletionSource completion)
    {
        try
        {
            FailAll(new ModuleRpcException(14, "IPC client closed"));
            try { _ioCts.Cancel(); } catch (ObjectDisposedException) { }
            try { await _stream.DisposeAsync().ConfigureAwait(false); } catch { }
            try { await _readerTask.ConfigureAwait(false); } catch { }
            try { await _writerTask.ConfigureAwait(false); } catch { }
            _ioCts.Dispose();
        }
        finally
        {
            completion.TrySetResult();
        }
    }
}

public sealed class IpcCall : IModuleCall
{
    private readonly record struct CallEvent(bool IsTerminal, byte[]? Data, ModuleRpcException? Error, IReadOnlyList<IpcMetadataEntry> Trailers);

    private readonly IpcClient _client;
    private readonly uint _id;
    private readonly SemaphoreSlim _sendGate = new(1);
    private readonly SemaphoreSlim _recvGate = new(1);
    private CancellationTokenRegistration _registration;
    private Timer? _timer;
    private readonly long _started = Stopwatch.GetTimestamp();
    private readonly TimeSpan? _timeout;

    private readonly object _sync = new();
    private readonly Queue<CallEvent> _events = new();
    private readonly TaskCompletionSource _closed = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private TaskCompletionSource _signal = NewSignal();
    private bool _halfClosed;
    private bool _reqClosed;
    private bool _serverTerminated;
    private bool _ended;
    private bool _disposed;
    private ModuleRpcException? _localError;
    private ModuleRpcException? _terminalError;
    private IReadOnlyList<IpcMetadataEntry> _trailers = Array.Empty<IpcMetadataEntry>();

    private static TaskCompletionSource NewSignal() => new(TaskCreationOptions.RunContinuationsAsynchronously);

    internal IpcCall(IpcClient client, uint id, ModuleCallOptions options)
    {
        _client = client;
        _id = id;
        _timeout = options.Timeout;
    }

    internal void Activate(ModuleCallOptions options)
    {
        bool sendCancel = false;
        lock (_sync)
        {
            if (_ended || _serverTerminated || _disposed)
                return;
            if (options.CancellationToken.IsCancellationRequested)
            {
                sendCancel = CancelLocked(1, ignoreIfServerTerminated: true);
            }
            else if (options.Timeout is { } timeout)
            {
                _timer = new Timer(_ => DeadlineTick(), null, TimerDelay(timeout), Timeout.InfiniteTimeSpan);
            }
        }
        if (sendCancel)
        {
            SendCancelFrame(1);
            return;
        }
        if (options.CancellationToken.CanBeCanceled)
        {
            var reg = options.CancellationToken.Register(() => CancelInternal(1, ignoreIfServerTerminated: true));
            bool alreadyDone;
            lock (_sync)
            {
                alreadyDone = _ended || _serverTerminated || _disposed;
                if (!alreadyDone)
                    _registration = reg;
            }
            if (alreadyDone)
                reg.Unregister();
        }
    }

    public IReadOnlyList<IpcMetadataEntry> Trailers
    {
        get { lock (_sync) return _trailers; }
    }

    private static TimeSpan TimerDelay(TimeSpan remaining) =>
        remaining > TimeSpan.FromDays(1) ? TimeSpan.FromDays(1) : remaining;

    private void DeadlineTick()
    {
        bool sendCancel;
        lock (_sync)
        {
            if (_ended || _serverTerminated || _disposed || _timeout == null) return;
            var remaining = _timeout.Value - Stopwatch.GetElapsedTime(_started);
            if (remaining <= TimeSpan.Zero)
            {
                sendCancel = CancelLocked(4, ignoreIfServerTerminated: true);
            }
            else
            {
                try { _timer?.Change(TimerDelay(remaining), Timeout.InfiniteTimeSpan); }
                catch (ObjectDisposedException) { }
                return;
            }
        }
        if (sendCancel)
            SendCancelFrame(4);
    }

    private void PulseLocked()
    {
        var prev = _signal;
        _signal = NewSignal();
        prev.TrySetResult();
    }

    internal void DeliverMessage(byte[] data)
    {
        lock (_sync)
        {
            if (_ended || _reqClosed || _localError != null) return;
            _events.Enqueue(new CallEvent(false, data, null, Array.Empty<IpcMetadataEntry>()));
            PulseLocked();
        }
    }

    internal void DeliverTerminal(ModuleRpcException? error, IReadOnlyList<IpcMetadataEntry> trailers)
    {
        lock (_sync)
        {
            if (_serverTerminated || _reqClosed || _localError != null) return;
            _serverTerminated = true;
            _reqClosed = true;
            _closed.TrySetResult();
            DisposeResourcesLocked();
            _events.Enqueue(new CallEvent(true, null, error, trailers));
            PulseLocked();
        }
    }

    public async Task SendAsync(byte[] message, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(message);
        if (cancellationToken.IsCancellationRequested)
        {
            Cancel(1);
            throw new ModuleRpcException(1, "Call cancelled");
        }
        byte[] encoded = IpcWire.EncodeMessage(_id, message, _client.MaxFramePayload);
        await EnterAsync(_sendGate, cancellationToken).ConfigureAwait(false);
        try
        {
            while (true)
            {
                bool sendCancel = false;
                ModuleRpcException? cancelErr = null;
                lock (_sync)
                {
                    if (cancellationToken.IsCancellationRequested)
                    {
                        sendCancel = CancelLocked(1, ignoreIfServerTerminated: false);
                        cancelErr = _localError!;
                    }
                    else if (_localError != null)
                    {
                        throw _localError;
                    }
                    else if (_halfClosed || _reqClosed || _ended)
                    {
                        throw new ModuleRequestClosedException();
                    }
                    else if (_client.TryEnqueue(encoded))
                    {
                        return;
                    }
                    else if (!_client.IsAlive)
                    {
                        throw new ModuleRequestClosedException();
                    }
                }
                if (cancelErr != null)
                {
                    if (sendCancel) SendCancelFrame(1);
                    throw cancelErr;
                }

                using var waitCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
                var waitTask = _client.WaitToWriteAsync(waitCts.Token);
                var finished = await Task.WhenAny(waitTask, _closed.Task).ConfigureAwait(false);
                if (finished == _closed.Task)
                {
                    waitCts.Cancel();
                    try { await waitTask.ConfigureAwait(false); } catch { }
                    continue;
                }
                try
                {
                    bool canWrite = await waitTask.ConfigureAwait(false);
                    if (!canWrite)
                    {
                        lock (_sync)
                        {
                            if (_localError != null) throw _localError;
                        }
                        throw new ModuleRequestClosedException();
                    }
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    Cancel(1);
                    throw new ModuleRpcException(1, "Call cancelled");
                }
            }
        }
        finally
        {
            _sendGate.Release();
        }
    }

    public async Task HalfCloseAsync(CancellationToken cancellationToken = default)
    {
        if (cancellationToken.IsCancellationRequested)
        {
            Cancel(1);
            throw new ModuleRpcException(1, "Call cancelled");
        }
        byte[] encoded = IpcWire.EncodeHalfClose(_id, _client.MaxFramePayload);
        await EnterAsync(_sendGate, cancellationToken).ConfigureAwait(false);
        try
        {
            while (true)
            {
                bool sendCancel = false;
                ModuleRpcException? cancelErr = null;
                lock (_sync)
                {
                    if (cancellationToken.IsCancellationRequested)
                    {
                        sendCancel = CancelLocked(1, ignoreIfServerTerminated: false);
                        cancelErr = _localError!;
                    }
                    else if (_localError != null)
                    {
                        throw _localError;
                    }
                    else if (_halfClosed || _reqClosed || _ended)
                    {
                        return;
                    }
                    else if (_client.TryEnqueue(encoded))
                    {
                        _halfClosed = true;
                        return;
                    }
                    else if (!_client.IsAlive)
                    {
                        _halfClosed = true;
                        return;
                    }
                }
                if (cancelErr != null)
                {
                    if (sendCancel) SendCancelFrame(1);
                    throw cancelErr;
                }

                using var waitCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
                var waitTask = _client.WaitToWriteAsync(waitCts.Token);
                var finished = await Task.WhenAny(waitTask, _closed.Task).ConfigureAwait(false);
                if (finished == _closed.Task)
                {
                    waitCts.Cancel();
                    try { await waitTask.ConfigureAwait(false); } catch { }
                    continue;
                }
                try
                {
                    bool canWrite = await waitTask.ConfigureAwait(false);
                    if (!canWrite)
                    {
                        lock (_sync)
                        {
                            if (_localError != null) throw _localError;
                            _halfClosed = true;
                            return;
                        }
                    }
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    Cancel(1);
                    throw new ModuleRpcException(1, "Call cancelled");
                }
            }
        }
        finally
        {
            _sendGate.Release();
        }
    }

    public async Task<byte[]?> ReceiveAsync(CancellationToken cancellationToken = default)
    {
        await EnterAsync(_recvGate, cancellationToken).ConfigureAwait(false);
        try
        {
            using var cancelReg = cancellationToken.Register(() => Cancel(1));
            while (true)
            {
                Task wait;
                lock (_sync)
                {
                    if (_localError != null) throw _localError;
                    if (_ended)
                    {
                        if (_terminalError != null) throw _terminalError;
                        return null;
                    }
                    if (_events.Count > 0)
                    {
                        var ev = _events.Dequeue();
                        if (!ev.IsTerminal) return ev.Data;
                        _ended = true;
                        _trailers = ev.Trailers;
                        _terminalError = ev.Error;
                        DisposeResourcesLocked();
                        if (_terminalError != null) throw _terminalError;
                        return null;
                    }
                    wait = _signal.Task;
                }
                await wait.ConfigureAwait(false);
            }
        }
        finally
        {
            _recvGate.Release();
        }
    }

    private async Task EnterAsync(SemaphoreSlim gate, CancellationToken cancellationToken)
    {
        try
        {
            await gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            Cancel(1);
            throw new ModuleRpcException(1, "Call cancelled");
        }
    }

    public void Cancel(int code = 1)
    {
        if (code is < 1 or > 16) throw new ArgumentOutOfRangeException(nameof(code));
        CancelInternal(code, ignoreIfServerTerminated: false);
    }

    private void CancelInternal(int code, bool ignoreIfServerTerminated)
    {
        bool sendCancel;
        lock (_sync)
        {
            sendCancel = CancelLocked(code, ignoreIfServerTerminated);
        }
        if (sendCancel)
            SendCancelFrame(code);
    }

    private bool CancelLocked(int code, bool ignoreIfServerTerminated)
    {
        if (_ended) return false;
        if (ignoreIfServerTerminated && _serverTerminated) return false;
        bool shouldSendWireCancel = !_serverTerminated;
        _ended = true;
        _reqClosed = true;
        _closed.TrySetResult();
        _localError ??= new ModuleRpcException(code, code == 4 ? "Deadline exceeded" : "Call cancelled");
        _events.Clear();
        DisposeResourcesLocked();
        PulseLocked();
        return shouldSendWireCancel;
    }

    private void SendCancelFrame(int code)
    {
        _client.RemoveCall(_id);
        var encoded = IpcWire.EncodeCancel(_id, code, _client.MaxFramePayload);
        _client.EnqueueControl(encoded);
    }

    internal void DisposeResources()
    {
        lock (_sync) DisposeResourcesLocked();
    }

    private void DisposeResourcesLocked()
    {
        var timer = _timer;
        _timer = null;
        timer?.Dispose();
        var reg = _registration;
        _registration = default;
        reg.Unregister();
    }

    public ValueTask DisposeAsync()
    {
        bool sendCancel = false;
        lock (_sync)
        {
            if (_disposed) return ValueTask.CompletedTask;
            _disposed = true;
            if (!_ended)
                sendCancel = CancelLocked(1, ignoreIfServerTerminated: false);
            else
                DisposeResourcesLocked();
        }
        if (sendCancel)
            SendCancelFrame(1);
        return ValueTask.CompletedTask;
    }
}

public sealed class IpcProcess : IAsyncDisposable
{
    private static readonly TimeSpan GracefulExitTimeout = TimeSpan.FromMilliseconds(500);
    private readonly object _sync = new();
    private Task? _disposeTask;

    public Process Process { get; }
    public IpcClient Client { get; }

    internal IpcProcess(Process process, IpcClient client)
    {
        Process = process;
        Client = client;
    }

    internal static async Task KillAndWaitAsync(Process process)
    {
        try
        {
            if (!process.HasExited)
                process.Kill(entireProcessTree: true);
        }
        catch { }
        try
        {
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            await process.WaitForExitAsync(cts.Token).ConfigureAwait(false);
        }
        catch { }
    }

    public ValueTask DisposeAsync()
    {
        TaskCompletionSource? tcs = null;
        Task disposeTask;
        lock (_sync)
        {
            if (_disposeTask == null)
            {
                tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                _disposeTask = tcs.Task;
            }
            disposeTask = _disposeTask;
        }
        if (tcs != null)
            _ = DisposeCoreAsync(tcs);
        return new ValueTask(disposeTask);
    }

    private async Task DisposeCoreAsync(TaskCompletionSource completion)
    {
        try
        {
            await Client.DisposeAsync().ConfigureAwait(false);
            try
            {
                if (!Process.HasExited)
                {
                    using var graceCts = new CancellationTokenSource(GracefulExitTimeout);
                    await Process.WaitForExitAsync(graceCts.Token).ConfigureAwait(false);
                }
            }
            catch { }
            await KillAndWaitAsync(Process).ConfigureAwait(false);
            Process.Dispose();
        }
        finally
        {
            completion.TrySetResult();
        }
    }
}
