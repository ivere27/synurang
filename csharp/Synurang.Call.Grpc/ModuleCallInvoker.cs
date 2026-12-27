using System.Text;
using Grpc.Core;

namespace Synurang;

/// <summary>Optional gRPC generated-client adapter. The core module package has no gRPC dependency.</summary>
public sealed class ModuleCallInvoker : CallInvoker
{
    private readonly IModuleTransport _transport;
    public ModuleCallInvoker(IModuleTransport transport)
    {
        ArgumentNullException.ThrowIfNull(transport);
        _transport = transport;
    }

    private static StatusCode ToStatusCode(int code) =>
        code is >= 0 and <= 16 ? (StatusCode)code : StatusCode.Unknown;

    private static bool IsValidMetadataKey(string? key)
    {
        if (string.IsNullOrEmpty(key))
            return false;
        for (int i = 0; i < key.Length; i++)
        {
            char c = key[i];
            bool valid = (c >= 'a' && c <= 'z')
                || (c >= '0' && c <= '9')
                || c == '_'
                || c == '.'
                || c == '-';
            if (!valid)
                return false;
        }
        if (key.EndsWith("-bin", StringComparison.Ordinal) && key.Length <= 4)
            return false;
        return true;
    }

    private static bool HasTrailerKey(Metadata trailers, string key)
    {
        for (int i = 0; i < trailers.Count; i++)
        {
            if (string.Equals(trailers[i].Key, key, StringComparison.OrdinalIgnoreCase))
                return true;
        }
        return false;
    }

    private static void Observe(Task task) => _ = task.ContinueWith(
        completed => { _ = completed.Exception; },
        CancellationToken.None,
        TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously,
        TaskScheduler.Default);

    private sealed class State
    {
        internal readonly IModuleCall? Call;
        private readonly object _sync = new();
        private Status? _status;
        private Metadata _trailers = new();
        internal RpcException? OpenFailure { get; }

        internal State(IModuleCall call)
        {
            Call = call;
        }

        internal State(Exception openError)
        {
            Call = null;
            OpenFailure = Fail(openError);
        }

        internal Status Status { get { lock (_sync) return _status ?? throw new InvalidOperationException("Call has not finished"); } }
        internal Metadata Trailers { get { lock (_sync) { _ = Status; return _trailers; } } }

        private void AppendCallTrailers(Metadata target)
        {
            if (Call == null) return;
            foreach (var entry in Call.Trailers)
            {
                if (!IsValidMetadataKey(entry.Key))
                    continue;
                try
                {
                    if (entry.Key.EndsWith("-bin", StringComparison.Ordinal))
                        target.Add(entry.Key, entry.Value);
                    else
                        target.Add(entry.Key, Encoding.UTF8.GetString(entry.Value));
                }
                catch (ArgumentException)
                {
                    // Skip entries rejected by Grpc.Core.Metadata (e.g. invalid header values).
                }
            }
        }

        internal void Complete()
        {
            var trailers = new Metadata();
            AppendCallTrailers(trailers);
            lock (_sync)
            {
                if (_status == null)
                {
                    _status = Grpc.Core.Status.DefaultSuccess;
                    _trailers = trailers;
                }
            }
        }

        internal RpcException FailRequestClosed(ModuleRequestClosedException error)
        {
            var status = new Status(StatusCode.FailedPrecondition, error.Message);
            var trailers = new Metadata();
            AppendCallTrailers(trailers);
            lock (_sync)
            {
                if (_status == null)
                {
                    _status = status;
                    _trailers = trailers;
                    return new RpcException(status, trailers);
                }
                if (_status.Value.StatusCode != StatusCode.OK)
                    return new RpcException(_status.Value, _trailers);
                return new RpcException(status, _trailers);
            }
        }

        internal RpcException Fail(Exception error)
        {
            if (error is RpcException rpcEx)
            {
                lock (_sync)
                {
                    if (_status == null)
                    {
                        _status = rpcEx.Status;
                        _trailers = rpcEx.Trailers;
                    }
                }
                return rpcEx;
            }
            var status = error is ModuleRpcException rpc ? new Status(ToStatusCode(rpc.Code), rpc.Message) :
                error is OperationCanceledException ? new Status(StatusCode.Cancelled, "Call cancelled") :
                new Status(StatusCode.Internal, error.Message);
            var trailers = new Metadata();
            AppendCallTrailers(trailers);
            if (error is ModuleRpcException { Details.Length: > 0 } details
                && !HasTrailerKey(trailers, "synurang-error-bin"))
            {
                trailers.Add("synurang-error-bin", details.Details);
            }
            lock (_sync)
            {
                if (_status == null)
                {
                    _status = status;
                    _trailers = trailers;
                }
            }
            return new RpcException(status, trailers);
        }

        internal void Dispose()
        {
            if (Call != null)
            {
                Call.Cancel();
                _ = Call.DisposeAsync();
            }
        }
    }

    private State Open<TRequest, TResponse>(Method<TRequest, TResponse> method, CallOptions options)
        where TRequest : class where TResponse : class
    {
        ArgumentNullException.ThrowIfNull(method);
        TimeSpan? timeout = null;
        if (options.Deadline is { } deadline && deadline != DateTime.MaxValue)
        {
            timeout = deadline.ToUniversalTime() - DateTime.UtcNow;
            if (timeout < TimeSpan.Zero) timeout = TimeSpan.Zero;
        }
        List<IpcMetadataEntry>? metadata = null;
        if (options.Headers is { Count: > 0 } headers)
        {
            metadata = new List<IpcMetadataEntry>(headers.Count);
            foreach (var entry in headers)
            {
                metadata.Add(entry.IsBinary
                    ? new IpcMetadataEntry(entry.Key, entry.ValueBytes)
                    : IpcMetadataEntry.Text(entry.Key, entry.Value));
            }
        }
        try
        {
            var call = _transport.Open(
                method.FullName,
                method.Type is MethodType.ClientStreaming or MethodType.DuplexStreaming,
                method.Type is MethodType.ServerStreaming or MethodType.DuplexStreaming,
                new ModuleCallOptions(options.CancellationToken, timeout, metadata));
            return new State(call);
        }
        catch (Exception error)
        {
            return new State(error);
        }
    }

    private static async Task<TResponse> One<TRequest, TResponse>(State state, Method<TRequest, TResponse> method,
        TRequest? request = null) where TRequest : class where TResponse : class
    {
        if (state.OpenFailure != null)
            throw state.OpenFailure;
        try
        {
            if (request != null)
            {
                try
                {
                    await state.Call!.SendAsync(method.RequestMarshaller.Serializer(request)).ConfigureAwait(false);
                    await state.Call.HalfCloseAsync().ConfigureAwait(false);
                }
                catch (ModuleRequestClosedException) { /* The receive path owns final status. */ }
            }
            var data = await state.Call!.ReceiveAsync().ConfigureAwait(false);
            if (data == null || await state.Call.ReceiveAsync().ConfigureAwait(false) != null)
                throw new ModuleRpcException(13, "Invalid unary response count");
            var response = method.ResponseMarshaller.Deserializer(data);
            state.Complete();
            return response;
        }
        catch (Exception error) { throw state.Fail(error); }
        finally { await state.Call!.DisposeAsync().ConfigureAwait(false); }
    }

    public override TResponse BlockingUnaryCall<TRequest, TResponse>(Method<TRequest, TResponse> method,
        string? host, CallOptions options, TRequest request) =>
        AsyncUnaryCall(method, host, options, request).ResponseAsync.GetAwaiter().GetResult();

    public override AsyncUnaryCall<TResponse> AsyncUnaryCall<TRequest, TResponse>(Method<TRequest, TResponse> method,
        string? host, CallOptions options, TRequest request)
    {
        var state = Open(method, options);
        Task<TResponse> responseTask = state.OpenFailure != null
            ? Task.FromException<TResponse>(state.OpenFailure)
            : One(state, method, request);
        if (state.OpenFailure != null)
            Observe(responseTask);
        return new(responseTask, Task.FromResult(new Metadata()), () => state.Status, () => state.Trailers, state.Dispose);
    }

    private sealed class Writer<T> : IClientStreamWriter<T>
    {
        private readonly State _state;
        private readonly Func<T, byte[]> _encode;
        public WriteOptions? WriteOptions { get; set; }
        internal Writer(State state, Func<T, byte[]> encode) { _state = state; _encode = encode; }

        public async Task WriteAsync(T message)
        {
            if (_state.OpenFailure != null) throw _state.OpenFailure;
            try
            {
                await _state.Call!.SendAsync(_encode(message)).ConfigureAwait(false);
            }
            catch (ModuleRequestClosedException e)
            {
                throw _state.FailRequestClosed(e);
            }
            catch (Exception e)
            {
                throw _state.Fail(e);
            }
        }

        public async Task CompleteAsync()
        {
            if (_state.OpenFailure != null) throw _state.OpenFailure;
            try
            {
                await _state.Call!.HalfCloseAsync().ConfigureAwait(false);
            }
            catch (ModuleRequestClosedException e)
            {
                throw _state.FailRequestClosed(e);
            }
            catch (Exception e)
            {
                throw _state.Fail(e);
            }
        }
    }

    private sealed class Reader<T> : IAsyncStreamReader<T>
    {
        private readonly State _state;
        private readonly Func<byte[], T> _decode;
        private readonly Task _started;
        public T Current { get; private set; } = default!;
        internal Reader(State state, Func<byte[], T> decode, Task? started = null)
        { _state = state; _decode = decode; _started = started ?? Task.CompletedTask; }
        public async Task<bool> MoveNext(CancellationToken token)
        {
            if (_state.OpenFailure != null) throw _state.OpenFailure;
            try
            {
                await _started.ConfigureAwait(false);
                var data = await _state.Call!.ReceiveAsync(token).ConfigureAwait(false);
                if (data == null)
                {
                    _state.Complete();
                    await _state.Call.DisposeAsync().ConfigureAwait(false);
                    return false;
                }
                Current = _decode(data);
                return true;
            }
            catch (Exception e)
            {
                if (_state.Call != null)
                    await _state.Call.DisposeAsync().ConfigureAwait(false);
                throw _state.Fail(e);
            }
        }
    }

    public override AsyncServerStreamingCall<TResponse> AsyncServerStreamingCall<TRequest, TResponse>(Method<TRequest, TResponse> method,
        string? host, CallOptions options, TRequest request)
    {
        var state = Open(method, options);
        Task startTask;
        if (state.OpenFailure != null)
        {
            startTask = Task.CompletedTask;
        }
        else
        {
            async Task Start()
            {
                try
                {
                    await state.Call!.SendAsync(method.RequestMarshaller.Serializer(request)).ConfigureAwait(false);
                    await state.Call.HalfCloseAsync().ConfigureAwait(false);
                }
                catch (ModuleRequestClosedException) { /* The receive loop owns final status. */ }
            }
            startTask = Start();
            Observe(startTask);
        }
        return new(new Reader<TResponse>(state, method.ResponseMarshaller.Deserializer, startTask), Task.FromResult(new Metadata()),
            () => state.Status, () => state.Trailers, state.Dispose);
    }

    public override AsyncClientStreamingCall<TRequest, TResponse> AsyncClientStreamingCall<TRequest, TResponse>(Method<TRequest, TResponse> method,
        string? host, CallOptions options)
    {
        var state = Open(method, options);
        Task<TResponse> responseTask = state.OpenFailure != null
            ? Task.FromException<TResponse>(state.OpenFailure)
            : One(state, method);
        if (state.OpenFailure != null)
            Observe(responseTask);
        return new(new Writer<TRequest>(state, method.RequestMarshaller.Serializer), responseTask, Task.FromResult(new Metadata()),
            () => state.Status, () => state.Trailers, state.Dispose);
    }

    public override AsyncDuplexStreamingCall<TRequest, TResponse> AsyncDuplexStreamingCall<TRequest, TResponse>(Method<TRequest, TResponse> method,
        string? host, CallOptions options)
    {
        var state = Open(method, options);
        return new(new Writer<TRequest>(state, method.RequestMarshaller.Serializer), new Reader<TResponse>(state, method.ResponseMarshaller.Deserializer),
            Task.FromResult(new Metadata()), () => state.Status, () => state.Trailers, state.Dispose);
    }
}
