using System.Text;
using Google.Protobuf;
using Grpc.Core;
using Synurang;
using Synurang.Test;

static class CSharpPeer
{
    private const string Prefix = "/synurang.test.Calls/";

    private static byte[] EncodeError(int appCode, string message, int grpcCode)
    {
        var ms = new MemoryStream();
        void Varint(ulong v) { while (v >= 0x80) { ms.WriteByte((byte)(v | 0x80)); v >>= 7; } ms.WriteByte((byte)v); }
        ms.WriteByte(0x08); Varint((ulong)(long)appCode);
        var msg = Encoding.UTF8.GetBytes(message);
        ms.WriteByte(0x12); Varint((ulong)msg.Length); ms.Write(msg);
        ms.WriteByte(0x18); Varint((ulong)(long)grpcCode);
        return ms.ToArray();
    }

    private static IpcServer BuildServer()
    {
        var srv = new IpcServer();
        srv.Register(Prefix + "Unary", false, false, async call =>
        {
            var reqBytes = await call.ReceiveOneAsync(call.CancellationToken);
            var tag = call.MetadataText("x-client-tag");
            if (tag != null) call.SetTrailerText("x-server-echo", tag);
            var bin = call.MetadataValue("x-bin-tag-bin");
            if (bin != null) call.SetTrailer("x-bin-echo-bin", bin);
            var req = Value.Parser.ParseFrom(reqBytes);
            if (req.Value_ == -1)
            {
                await call.SendAsync(reqBytes, call.CancellationToken);
                throw new ModuleRpcException(7, "Error after response", EncodeError(42, "Error after response", 7));
            }
            await call.SendAsync(req.ToByteArray(), call.CancellationToken);
        });
        srv.Register(Prefix + "Server", false, true, async call =>
        {
            var req = Value.Parser.ParseFrom(await call.ReceiveOneAsync(call.CancellationToken));
            for (int i = 0; i < req.Value_; i++)
                await call.SendAsync(new Value { Value_ = i }.ToByteArray(), call.CancellationToken);
        });
        srv.Register(Prefix + "Client", true, false, async call =>
        {
            int sum = 0;
            while (await call.ReceiveAsync(call.CancellationToken) is { } msg)
            {
                int v = Value.Parser.ParseFrom(msg).Value_;
                if (v == -2)
                {
                    await call.SendAsync(new Value { Value_ = 42 }.ToByteArray(), call.CancellationToken);
                    return;
                }
                sum += v;
            }
            await call.SendAsync(new Value { Value_ = sum }.ToByteArray(), call.CancellationToken);
        });
        srv.Register(Prefix + "Bidi", true, true, async call =>
        {
            while (await call.ReceiveAsync(call.CancellationToken) is { } msg)
                await call.SendAsync(msg, call.CancellationToken);
        });
        srv.Register(Prefix + "Wait", false, false, async call =>
        {
            var reqBytes = await call.ReceiveOneAsync(call.CancellationToken);
            var req = Value.Parser.ParseFrom(reqBytes);
            if (req.Value_ > 0)
            {
                await Task.Delay(req.Value_, call.CancellationToken);
                await call.SendAsync(reqBytes, call.CancellationToken);
            }
            else
            {
                await Task.Delay(Timeout.InfiniteTimeSpan, call.CancellationToken);
            }
        });
        srv.Register(Prefix + "Fail", false, false, async call =>
        {
            _ = await call.ReceiveOneAsync(call.CancellationToken);
            throw new ModuleRpcException(7, "Permission denied by provider", EncodeError(42, "Permission denied by provider", 7));
        });
        srv.Register(Prefix + "ErrorAfterResponse", false, false, async call =>
        {
            var reqBytes = await call.ReceiveOneAsync(call.CancellationToken);
            await call.SendAsync(reqBytes, call.CancellationToken);
            throw new ModuleRpcException(7, "Error after response", EncodeError(42, "Error after response", 7));
        });
        return srv;
    }

    private static void Equal<T>(T actual, T expected, string label)
    {
        if (!EqualityComparer<T>.Default.Equals(actual, expected))
            throw new Exception($"{label}: expected {expected}, got {actual}");
    }

    private static async Task Fails(Task task, int code, bool details, string label)
    {
        try { await task; }
        catch (ModuleRpcException ex)
        {
            Equal(ex.Code, code, label);
            if (details && ex.Details.Length == 0) throw new Exception($"{label}: missing error details");
            return;
        }
        throw new Exception($"{label}: expected code {code}");
    }

    private sealed class StalledInput : IAsyncEnumerable<Value>, IAsyncEnumerator<Value>
    {
        private readonly TaskCompletionSource<bool> _tcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private bool _first = true;
        public Value Current => new() { Value_ = -2 };
        public IAsyncEnumerator<Value> GetAsyncEnumerator(CancellationToken token = default) => this;
        public ValueTask<bool> MoveNextAsync()
        {
            if (_first) { _first = false; return ValueTask.FromResult(true); }
            return new ValueTask<bool>(_tcs.Task);
        }
        public ValueTask DisposeAsync() { _tcs.TrySetResult(false); return ValueTask.CompletedTask; }
    }

    private static async Task RunClientSuiteAsync(IpcClient transport)
    {
        var client = new CallsClient(transport);

        // Unary empty & non-empty
        Equal((await client.UnaryAsync(new Value { Value_ = 0 })).Value_, 0, "unary(0)");
        Equal((await client.UnaryAsync(new Value { Value_ = 42 })).Value_, 42, "unary(42)");

        // Metadata + binary -bin metadata -> trailer echo
        byte[] binTag = new byte[] { 0x00, 0xFF, 0xFE, 0x01 };
        await using (var metaCall = transport.Open(Prefix + "Unary", false, false,
                         new ModuleCallOptions(Metadata: new[]
                         {
                             IpcMetadataEntry.Text("x-client-tag", "cs-tag"),
                             new IpcMetadataEntry("x-bin-tag-bin", binTag),
                         })))
        {
            await metaCall.SendAsync(new Value { Value_ = 11 }.ToByteArray());
            await metaCall.HalfCloseAsync();
            Equal(Value.Parser.ParseFrom((await metaCall.ReceiveAsync())!).Value_, 11, "meta unary");
            Equal(await metaCall.ReceiveAsync(), null, "meta unary eof");
            var echo = metaCall.Trailers.FirstOrDefault(t => t.Key == "x-server-echo");
            if (echo.Key != "x-server-echo" || Encoding.UTF8.GetString(echo.Value) != "cs-tag")
                throw new Exception("Missing or mismatched x-server-echo trailer");
            var binEcho = metaCall.Trailers.FirstOrDefault(t => t.Key == "x-bin-echo-bin");
            if (binEcho.Key != "x-bin-echo-bin" || !binEcho.Value.SequenceEqual(binTag))
                throw new Exception("Missing or mismatched x-bin-echo-bin trailer");
        }

        // Also verify ModuleCallInvoker unary over IpcClient
        var invoker = new ModuleCallInvoker(transport);
        var codec = Marshallers.Create<Value>(v => v.ToByteArray(), Value.Parser.ParseFrom);
        var method = new Method<Value, Value>(MethodType.Unary, "synurang.test.Calls", "Unary", codec, codec);
        using (var grpcCall = invoker.AsyncUnaryCall(method, null, default, new Value { Value_ = 77 }))
        {
            Equal((await grpcCall.ResponseAsync).Value_, 77, "callinvoker unary(77)");
            Equal(grpcCall.GetStatus().StatusCode, StatusCode.OK, "callinvoker status");
        }

        // Server stream
        int count = 0;
        await foreach (var v in client.Server(new Value { Value_ = 12 }))
            Equal(v.Value_, count++, $"server[{count - 1}]");
        Equal(count, 12, "server count");

        // Client stream + early completion with stalled input
        async IAsyncEnumerable<Value> Seq()
        {
            for (int i = 0; i < 10; i++) { yield return new Value { Value_ = i }; await Task.CompletedTask; }
        }
        Equal((await client.ClientAsync(Seq())).Value_, 45, "client sum");
        Equal((await client.ClientAsync(new StalledInput()).WaitAsync(TimeSpan.FromSeconds(2))).Value_, 42, "client early");

        // Bidi
        await using (var bidi = client.Bidi())
        await using (var reader = bidi.ReadAllAsync().GetAsyncEnumerator())
        {
            for (int i = 0; i < 8; i++)
            {
                await bidi.SendAsync(new Value { Value_ = i });
                if (!await reader.MoveNextAsync()) throw new Exception($"bidi[{i}] ended early");
                Equal(reader.Current.Value_, i, $"bidi[{i}]");
            }
            await bidi.HalfCloseAsync();
            if (await reader.MoveNextAsync()) throw new Exception("bidi expected EOF");
        }

        // 16 concurrent unary calls
        var conc = await Task.WhenAll(Enumerable.Range(0, 16).Select(i => client.UnaryAsync(new Value { Value_ = i })));
        for (int i = 0; i < 16; i++) Equal(conc[i].Value_, i, $"concurrent[{i}]");

        // Errors, unknown method, timeout, cancel
        await Fails(client.FailAsync(new Value()), 7, true, "Fail");
        await Fails(client.UnaryAsync(new Value { Value_ = -1 }), 7, false, "Unary(-1)");
        await Fails(transport.UnaryAsync(Prefix + "ErrorAfterResponse", new Value { Value_ = 5 }.ToByteArray()), 7, false, "ErrorAfterResponse");
        await Fails(transport.UnaryAsync("/unknown.Svc/X", Array.Empty<byte>()), 12, false, "Unknown");
        await Fails(client.WaitAsync(new Value(), new ModuleCallOptions(Timeout: TimeSpan.FromMilliseconds(40))), 4, false, "Wait timeout");
        using (var cts = new CancellationTokenSource(25))
            await Fails(client.WaitAsync(new Value(), new ModuleCallOptions(CancellationToken: cts.Token)), 1, false, "Wait cancel");
    }

    public static async Task<int> Main(string[] args)
    {
        if (args.Length < 1)
        {
            Console.Error.WriteLine("Usage: CSharpPeer --listen <ep> | --child | --connect <ep> | --spawn <exe> [args...]");
            return 2;
        }
        try
        {
            switch (args[0])
            {
                case "--listen":
                {
                    await using var srv = BuildServer();
                    var ep = await srv.ListenAsync(args[1]);
                    Console.Out.WriteLine($"READY:{ep}");
                    await Console.Out.FlushAsync();

                    var shutdown = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                    AppDomain.CurrentDomain.ProcessExit += (_, _) => shutdown.TrySetResult();
                    Console.CancelKeyPress += (_, e) => { e.Cancel = true; shutdown.TrySetResult(); };
                    using var sigterm = !OperatingSystem.IsWindows()
                        ? System.Runtime.InteropServices.PosixSignalRegistration.Create(
                            System.Runtime.InteropServices.PosixSignal.SIGTERM,
                            ctx => { ctx.Cancel = true; shutdown.TrySetResult(); })
                        : null;

                    await shutdown.Task;
                    await srv.GracefulStopAsync(TimeSpan.FromSeconds(3));
                    return 0;
                }
                case "--child":
                {
                    await using var srv = BuildServer();
                    await srv.ServeChildAsync();
                    return 0;
                }
                case "--connect":
                {
                    await using var cli = await IpcClient.ConnectAsync(args[1]);
                    await RunClientSuiteAsync(cli);
                    return 0;
                }
                case "--spawn":
                {
                    await using var proc = await IpcClient.SpawnAsync(args[1], args.Skip(2).ToArray());
                    await RunClientSuiteAsync(proc.Client);
                    return 0;
                }
                default:
                    return 2;
            }
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"csharp_peer error: {ex}");
            return 1;
        }
    }
}
