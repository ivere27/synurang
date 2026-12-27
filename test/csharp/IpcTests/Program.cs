using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using Grpc.Core;
using Synurang;

static class IpcTests
{
    private const string Prefix = "/synurang.test.Calls/";

    private static byte[] EncodeValue(int value)
    {
        if (value == 0) return Array.Empty<byte>();
        var bytes = new List<byte> { 8 };
        ulong n = unchecked((ulong)(long)value);
        while (n >= 128) { bytes.Add((byte)((n & 127) | 128)); n >>= 7; }
        bytes.Add((byte)n);
        return bytes.ToArray();
    }

    private static int DecodeValue(byte[] data)
    {
        if (data.Length == 0) return 0;
        if (data[0] != 8) throw new Exception("Invalid Value protobuf");
        ulong n = 0; int shift = 0;
        foreach (var b in data.Skip(1))
        {
            n |= (ulong)(b & 127) << shift;
            if (b < 128) return unchecked((int)n);
            shift += 7;
        }
        throw new Exception("Invalid Value protobuf");
    }

    private static void Equal<T>(T actual, T expected, string label = "")
    {
        if (!EqualityComparer<T>.Default.Equals(actual, expected))
            throw new Exception($"{(label.Length > 0 ? label + ": " : "")}Expected {expected}, got {actual}");
    }

    private static void True(bool cond, string msg)
    {
        if (!cond) throw new Exception(msg);
    }

    private static async Task Fails(Task task, int code, bool details = false, string label = "")
    {
        try
        {
            await task;
        }
        catch (ModuleRpcException ex)
        {
            Equal(ex.Code, code, label);
            if (details) True(ex.Details.Length > 0, $"{label}: expected non-empty error details");
            return;
        }
        throw new Exception($"{(label.Length > 0 ? label + ": " : "")}Expected ModuleRpcException({code})");
    }

    private static IpcServer CreateCallsServer(IpcServerOptions? options = null)
    {
        var srv = new IpcServer(options);
        srv.Register(Prefix + "Unary", false, false, async call =>
        {
            var req = await call.ReceiveOneAsync(call.CancellationToken);
            var tag = call.MetadataText("x-client-tag");
            if (tag != null)
                call.SetTrailerText("x-server-echo", tag);
            int val = DecodeValue(req);
            if (val == -1)
            {
                await call.SendAsync(EncodeValue(-1), call.CancellationToken);
                throw new ModuleRpcException(7, "Error after response", EncodeError(42, "Error after response", 7));
            }
            await call.SendAsync(req, call.CancellationToken);
        });
        srv.Register(Prefix + "Server", false, true, async call =>
        {
            var req = await call.ReceiveOneAsync(call.CancellationToken);
            int n = DecodeValue(req);
            for (int i = 0; i < n; i++)
                await call.SendAsync(EncodeValue(i), call.CancellationToken);
        });
        srv.Register(Prefix + "Client", true, false, async call =>
        {
            int sum = 0;
            while (await call.ReceiveAsync(call.CancellationToken) is { } msg)
            {
                int v = DecodeValue(msg);
                if (v == -2)
                {
                    await call.SendAsync(EncodeValue(42), call.CancellationToken);
                    return;
                }
                sum += v;
            }
            await call.SendAsync(EncodeValue(sum), call.CancellationToken);
        });
        srv.Register(Prefix + "Bidi", true, true, async call =>
        {
            while (await call.ReceiveAsync(call.CancellationToken) is { } msg)
                await call.SendAsync(msg, call.CancellationToken);
        });
        srv.Register(Prefix + "Wait", false, false, async call =>
        {
            var req = await call.ReceiveOneAsync(call.CancellationToken);
            int ms = DecodeValue(req);
            if (ms > 0)
            {
                await Task.Delay(ms, call.CancellationToken);
                await call.SendAsync(req, call.CancellationToken);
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
        srv.Register("/test/SwallowCancel", false, false, async call =>
        {
            // Intentionally ignore duplicate unary request and return normally with a response.
            await Task.Delay(30);
            try { await call.SendAsync(EncodeValue(99)); } catch { }
        });
        return srv;
    }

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

    private sealed class SuspendedInput : IAsyncEnumerable<int>, IAsyncEnumerator<int>
    {
        private readonly TaskCompletionSource<bool> _next = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private bool _first = true;
        public bool Disposed { get; private set; }
        public int Current => -2;
        public IAsyncEnumerator<int> GetAsyncEnumerator(CancellationToken token = default) => this;
        public ValueTask<bool> MoveNextAsync()
        {
            if (_first) { _first = false; return ValueTask.FromResult(true); }
            return new ValueTask<bool>(_next.Task);
        }
        public ValueTask DisposeAsync()
        {
            Disposed = true;
            _next.TrySetResult(false);
            return ValueTask.CompletedTask;
        }
    }

    private sealed record Box(int Value);

    public static async Task Main(string[] args)
    {
        if (args.Length == 1 && args[0] == "--child-stub")
        {
            await using var childSrv = CreateCallsServer();
            await childSrv.ServeChildAsync();
            return;
        }
        if (args.Length == 1 && args[0] == "--child-exit-immediately")
        {
            return;
        }
        if (args.Length == 2 && args[0] == "--create-stale-sock")
        {
            var raw = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
            raw.Bind(new UnixDomainSocketEndPoint(args[1]));
            Environment.Exit(0);
        }

        await TestHandshakeAndRejection();
        await TestHandshakeTimeout();
        await TestEndpointValidation();
        await TestTransportsAndCoreMatrix("tcp://127.0.0.1:0");
        var tempDir = Directory.CreateTempSubdirectory("synurang-cs-ipc-test-");
        try
        {
            await TestTransportsAndCoreMatrix("unix://" + Path.Combine(tempDir.FullName, "test.sock"));
            await TestRefuseNonSocketFile(tempDir.FullName);
            await TestLiveUnixSocketAndFifoProtection(tempDir.FullName);
        }
        finally
        {
            try { Directory.Delete(tempDir.FullName, recursive: true); } catch { }
        }
        await TestMaxFramePayload();
        await TestOversizedTerminalTrailersFallback();
        await TestHasShapeFalseStreaming();
        await TestConcurrentCancelCompleteStress();
        await TestGoAwayDrainAndForce();
        await TestStalledClientAndSlowlorisStop();
        await TestPeerWriteHalfCloseSaturatedOutbound();
        TestTransientAcceptExceptionClassification();
        await TestServerTaskCleanupAndLimits();
        await TestSpawnAndEarlyExit();
        await TestGrpcCallInvokerMetadata();
        await TestGrpcCallInvokerEdgeCases();
        Console.WriteLine("All C# SIPC v1 tests passed!");
    }

    private static async Task TestHandshakeAndRejection()
    {
        IpcHandshakeInfo? seen = null;
        await using var srv = CreateCallsServer(new IpcServerOptions(Handshake: info =>
        {
            seen = info;
            return new IpcHandshakeDecision(0, "", new[] { IpcMetadataEntry.Text("x-srv", "ok") });
        }));
        var ep = await srv.ListenAsync("tcp://127.0.0.1:0");
        await using (var cli = await IpcClient.ConnectAsync(ep, new IpcClientOptions(
            HelloMetadata: new[] { IpcMetadataEntry.Text("x-cli", "hi"), IpcMetadataEntry.Text("x-dup", "1"), IpcMetadataEntry.Text("x-dup", "2") })))
        {
            True(seen != null && seen.Metadata.Count == 3, "Handshake client metadata missing or collapsed");
            Equal(Encoding.UTF8.GetString(seen!.Metadata[1].Value), "1", "dup[0]");
            Equal(Encoding.UTF8.GetString(seen.Metadata[2].Value), "2", "dup[1]");
            Equal(cli.HelloMetadata.Count, 1, "server hello meta");
            Equal(Encoding.UTF8.GetString(cli.HelloMetadata[0].Value), "ok", "server hello value");
        }
        await srv.GracefulStopAsync();

        await using var rejectSrv = CreateCallsServer(new IpcServerOptions(Handshake: _ =>
            new IpcHandshakeDecision(1, "bad token")));
        var rejectEp = await rejectSrv.ListenAsync("tcp://127.0.0.1:0");
        try
        {
            await IpcClient.ConnectAsync(rejectEp);
            throw new Exception("Expected handshake rejection");
        }
        catch (ModuleRpcException ex)
        {
            Equal(ex.Code, 7, "handshake reject code");
            True(ex.Message.Contains("bad token"), $"unexpected reject msg: {ex.Message}");
        }
    }

    private static async Task TestHandshakeTimeout()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        var acceptTask = Task.Run(async () =>
        {
            using var client = await listener.AcceptTcpClientAsync();
            await Task.Delay(1000);
        });
        await Fails(
            IpcClient.ConnectAsync($"tcp://127.0.0.1:{port}", new IpcClientOptions(HandshakeTimeout: TimeSpan.FromMilliseconds(80))),
            4,
            label: "handshake timeout");
        await acceptTask;
    }

    private static async Task TestTransportsAndCoreMatrix(string listenEndpoint)
    {
        await using var srv = CreateCallsServer();
        var ep = await srv.ListenAsync(listenEndpoint);
        await using var cli = await IpcClient.ConnectAsync(ep);

        // Unary empty & non-empty
        Equal(DecodeValue(await cli.UnaryAsync(Prefix + "Unary", EncodeValue(0))), 0, "unary(0)");
        Equal(DecodeValue(await cli.UnaryAsync(Prefix + "Unary", EncodeValue(42))), 42, "unary(42)");

        // Per-call metadata echoed as trailers
        await using (var call = cli.Open(Prefix + "Unary", false, false,
                         new ModuleCallOptions(Metadata: new[] { IpcMetadataEntry.Text("x-client-tag", "tag-123") })))
        {
            await call.SendAsync(EncodeValue(7));
            await call.HalfCloseAsync();
            Equal(DecodeValue((await call.ReceiveAsync())!), 7, "meta unary");
            Equal(await call.ReceiveAsync(), null, "meta unary eof");
            var echo = call.Trailers.FirstOrDefault(t => t.Key == "x-server-echo");
            True(echo.Key == "x-server-echo" && Encoding.UTF8.GetString(echo.Value) == "tag-123", "trailer echo");
        }

        // Server streaming + early break
        int count = 0;
        await foreach (var v in ModuleClient.ServerStreamAsync(cli, Prefix + "Server", 15, EncodeValue, DecodeValue))
            Equal(v, count++, "server stream");
        Equal(count, 15, "server stream count");

        await foreach (var v in ModuleClient.ServerStreamAsync(cli, Prefix + "Server", 1000, EncodeValue, DecodeValue))
        {
            Equal(v, 0, "early break first");
            break;
        }

        // Client streaming + early completion with stalled input iterator
        async IAsyncEnumerable<int> Range(int n)
        {
            for (int i = 0; i < n; i++) { yield return i; await Task.CompletedTask; }
        }
        Equal(await ModuleClient.ClientStreamAsync(cli, Prefix + "Client", Range(10), EncodeValue, DecodeValue), 45, "client sum");

        var stalled = new SuspendedInput();
        Equal(await ModuleClient.ClientStreamAsync(cli, Prefix + "Client", stalled, EncodeValue, DecodeValue)
            .WaitAsync(TimeSpan.FromSeconds(2)), 42, "client early finish");
        for (int i = 0; i < 100 && !stalled.Disposed; i++) await Task.Delay(5);
        True(stalled.Disposed, "stalled input iterator was not disposed");

        // Bidi ping-pong before halfClose
        await using (var bidi = ModuleClient.Duplex<int, int>(cli, Prefix + "Bidi", EncodeValue, DecodeValue))
        await using (var reader = bidi.ReadAllAsync().GetAsyncEnumerator())
        {
            for (int i = 0; i < 8; i++)
            {
                await bidi.SendAsync(i);
                True(await reader.MoveNextAsync(), "bidi move next");
                Equal(reader.Current, i, "bidi echo");
            }
            await bidi.HalfCloseAsync();
            True(!await reader.MoveNextAsync(), "bidi eof");
        }

        // 16 concurrent unary calls
        var concurrent = await Task.WhenAll(Enumerable.Range(0, 16).Select(async n =>
            DecodeValue(await cli.UnaryAsync(Prefix + "Unary", EncodeValue(n)))));
        for (int i = 0; i < 16; i++) Equal(concurrent[i], i, $"concurrent[{i}]");

        // Errors, Unary(-1), unknown method, cardinality mismatch, duplicate unary request, timeout, cancel
        await Fails(cli.UnaryAsync(Prefix + "Fail", Array.Empty<byte>()), 7, details: true, label: "Fail");
        await Fails(cli.UnaryAsync(Prefix + "Unary", EncodeValue(-1)), 7, details: true, label: "Unary(-1)");
        await Fails(cli.UnaryAsync("/unknown.Svc/X", Array.Empty<byte>()), 12, label: "Unknown");
        await using (var badShape = cli.Open(Prefix + "Unary", true, false))
            await Fails(badShape.ReceiveAsync(), 3, label: "Cardinality mismatch");
        await using (var dup = cli.Open("/test/SwallowCancel", false, false))
        {
            await dup.SendAsync(EncodeValue(1));
            await dup.SendAsync(EncodeValue(2));
            await dup.HalfCloseAsync();
            await Fails(dup.ReceiveAsync(), 3, label: "Duplicate unary request");
        }
        await Fails(cli.UnaryAsync(Prefix + "Wait", Array.Empty<byte>(), new ModuleCallOptions(Timeout: TimeSpan.Zero)), 4, label: "Zero timeout");
        await Fails(cli.UnaryAsync(Prefix + "Wait", Array.Empty<byte>(), new ModuleCallOptions(Timeout: TimeSpan.FromMilliseconds(40))), 4, label: "Active timeout");
        using (var cts = new CancellationTokenSource(25))
        {
            await Fails(cli.UnaryAsync(Prefix + "Wait", Array.Empty<byte>(), new ModuleCallOptions(CancellationToken: cts.Token)), 1, label: "Cancel");
        }

        // Client RequestClosed on server streaming after half-close
        await using (var ss = cli.Open(Prefix + "Server", false, true))
        {
            await ss.SendAsync(EncodeValue(5));
            await ss.HalfCloseAsync();
            bool sawClosed = false;
            try { await ss.SendAsync(EncodeValue(1)); }
            catch (ModuleRequestClosedException) { sawClosed = true; }
            True(sawClosed, "Expected ModuleRequestClosedException after HalfClose");
            for (int i = 0; i < 5; i++) Equal(DecodeValue((await ss.ReceiveAsync())!), i, "ss after reqclosed");
            Equal(await ss.ReceiveAsync(), null, "ss eof");
        }

        await srv.GracefulStopAsync();
    }

    private static async Task TestRefuseNonSocketFile(string dir)
    {
        var regFile = Path.Combine(dir, "regular.txt");
        await File.WriteAllTextAsync(regFile, "keep-me");
        await using var srv = CreateCallsServer();
        await Fails(srv.ListenAsync("unix://" + regFile), 9, label: "refuse regular file");
        Equal(await File.ReadAllTextAsync(regFile), "keep-me", "regular file untouched");

        var linkPath = Path.Combine(dir, "link.sock");
        try
        {
            File.CreateSymbolicLink(linkPath, regFile);
        }
        catch (UnauthorizedAccessException) when (OperatingSystem.IsWindows())
        {
            return;
        }
        catch (IOException) when (OperatingSystem.IsWindows())
        {
            return;
        }
        await Fails(srv.ListenAsync("unix://" + linkPath), 9, label: "refuse symlink");
    }

    private static async Task TestMaxFramePayload()
    {
        await using var srv = CreateCallsServer(new IpcServerOptions(MaxFramePayload: 1024));
        var ep = await srv.ListenAsync("tcp://127.0.0.1:0");
        await using var cli = await IpcClient.ConnectAsync(ep, new IpcClientOptions(MaxFramePayload: 1024));

        var bigMeta = new[] { new IpcMetadataEntry("x-big", new byte[2048]) };
        bool failed = false;
        try
        {
            _ = cli.Open(Prefix + "Unary", false, false, new ModuleCallOptions(Metadata: bigMeta));
        }
        catch (ModuleRpcException ex)
        {
            Equal(ex.Code, 8, "oversized OPEN code");
            failed = true;
        }
        True(failed, "Expected oversized OPEN to fail synchronously");
        // Connection must remain usable after rejected OPEN.
        Equal(DecodeValue(await cli.UnaryAsync(Prefix + "Unary", EncodeValue(19))), 19, "post-oversized unary");
    }

    private static async Task TestGoAwayDrainAndForce()
    {
        // DRAIN
        await using (var srv = CreateCallsServer())
        {
            var ep = await srv.ListenAsync("tcp://127.0.0.1:0");
            await using var cli = await IpcClient.ConnectAsync(ep);
            var inFlight = cli.UnaryAsync(Prefix + "Wait", EncodeValue(80));
            await Task.Delay(15);
            var stopTask = srv.GracefulStopAsync(TimeSpan.FromSeconds(3));
            for (int i = 0; i < 100 && !cli.IsDraining; i++) await Task.Delay(5);
            True(cli.IsDraining, "client should observe GOAWAY(DRAIN)");
            await Fails(cli.UnaryAsync(Prefix + "Unary", EncodeValue(1)), 14, label: "open during drain");
            Equal(DecodeValue(await inFlight), 80, "in-flight completed during drain");
            await stopTask;
        }

        // FORCE
        await using (var srv = CreateCallsServer())
        {
            var ep = await srv.ListenAsync("tcp://127.0.0.1:0");
            await using var cli = await IpcClient.ConnectAsync(ep);
            var inFlight = cli.UnaryAsync(Prefix + "Wait", EncodeValue(0));
            await Task.Delay(15);
            await srv.StopAsync();
            await Fails(inFlight, 14, label: "in-flight failed on force stop");
        }
    }

    private static async Task TestSpawnAndEarlyExit()
    {
        var selfDll = typeof(IpcTests).Assembly.Location;
        await using (var proc = await IpcClient.SpawnAsync("dotnet", new[] { selfDll, "--child-stub" }))
        {
            Equal(DecodeValue(await proc.Client.UnaryAsync(Prefix + "Unary", EncodeValue(55))), 55, "spawn unary");
            int n = 0;
            await foreach (var v in ModuleClient.ServerStreamAsync(proc.Client, Prefix + "Server", 5, EncodeValue, DecodeValue))
                Equal(v, n++, "spawn server stream");
            Equal(n, 5, "spawn ss count");
            async IAsyncEnumerable<int> Seq() { for (int i = 0; i < 5; i++) { yield return i; await Task.CompletedTask; } }
            Equal(await ModuleClient.ClientStreamAsync(proc.Client, Prefix + "Client", Seq(), EncodeValue, DecodeValue), 10, "spawn client stream");
            await using (var bidi = ModuleClient.Duplex<int, int>(proc.Client, Prefix + "Bidi", EncodeValue, DecodeValue))
            await using (var r = bidi.ReadAllAsync().GetAsyncEnumerator())
            {
                await bidi.SendAsync(99);
                True(await r.MoveNextAsync(), "spawn bidi move");
                Equal(r.Current, 99, "spawn bidi echo");
                await bidi.HalfCloseAsync();
                True(!await r.MoveNextAsync(), "spawn bidi eof");
            }
        }

        // Early child exit must fail promptly instead of hanging.
        await Fails(
            IpcClient.SpawnAsync("dotnet", new[] { selfDll, "--child-exit-immediately" }).WaitAsync(TimeSpan.FromSeconds(5)),
            14,
            label: "early child exit");
    }

    private static async Task TestGrpcCallInvokerMetadata()
    {
        await using var srv = CreateCallsServer();
        var ep = await srv.ListenAsync("tcp://127.0.0.1:0");
        await using var cli = await IpcClient.ConnectAsync(ep);
        var invoker = new ModuleCallInvoker(cli);
        var codec = Marshallers.Create<Box>(b => EncodeValue(b.Value), d => new Box(DecodeValue(d)));
        var unaryMethod = new Method<Box, Box>(MethodType.Unary, "synurang.test.Calls", "Unary", codec, codec);
        var failMethod = new Method<Box, Box>(MethodType.Unary, "synurang.test.Calls", "Fail", codec, codec);
        var headers = new Metadata { { "x-client-tag", "grpc-tag" } };
        using (var call = invoker.AsyncUnaryCall(unaryMethod, null, new CallOptions(headers), new Box(77)))
        {
            Equal((await call.ResponseAsync).Value, 77, "grpc invoker unary");
            Equal(call.GetStatus().StatusCode, StatusCode.OK, "grpc invoker status");
            Equal(call.GetTrailers().GetValue("x-server-echo"), "grpc-tag", "grpc invoker trailer echo");
        }
        using (var fail = invoker.AsyncUnaryCall(failMethod, null, default, new Box(0)))
        {
            try { await fail.ResponseAsync; throw new Exception("Expected RpcException"); }
            catch (RpcException ex)
            {
                Equal(ex.StatusCode, StatusCode.PermissionDenied, "grpc invoker fail code");
                True(ex.Trailers.GetValueBytes("synurang-error-bin")!.Length > 0, "grpc invoker error-bin");
            }
        }
        await srv.GracefulStopAsync();
    }

    private sealed class WrappingTransport : IModuleTransport
    {
        private readonly IModuleTransport _inner;
        public WrappingTransport(IModuleTransport inner) => _inner = inner;
        public IModuleCall Open(string path, bool requestStream, bool responseStream, ModuleCallOptions? options = null) =>
            _inner.Open(path, requestStream, responseStream, options);
    }

    private static async Task TestEndpointValidation()
    {
        await using var srv = CreateCallsServer();
        await Fails(IpcClient.ConnectAsync("http://127.0.0.1:8080"), 3, label: "invalid scheme connect");
        await Fails(srv.ListenAsync("ftp://127.0.0.1:8080"), 3, label: "invalid scheme listen");
        await Fails(IpcClient.ConnectAsync("tcp://127.0.0.1:0"), 3, label: "dial port 0");
    }

    private static async Task TestLiveUnixSocketAndFifoProtection(string dir)
    {
        var liveSock = Path.Combine(dir, "live.sock");
        await using (var srv1 = CreateCallsServer())
        {
            var ep = await srv1.ListenAsync("unix://" + liveSock);
            await using var srv2 = CreateCallsServer();
            await Fails(srv2.ListenAsync("unix://" + liveSock), 9, label: "refuse live UDS");

            // Ensure srv1 is still intact and serving connections.
            await using var cli = await IpcClient.ConnectAsync(ep);
            Equal(DecodeValue(await cli.UnaryAsync(Prefix + "Unary", EncodeValue(123))), 123, "live UDS intact");
            await srv1.GracefulStopAsync();
        }

        if (!OperatingSystem.IsWindows())
        {
            // Stale Unix socket cleanup: bind in a child that exits without unlinking.
            var staleSock = Path.Combine(dir, "stale.sock");
            var selfDll = typeof(IpcTests).Assembly.Location;
            using (var proc = Process.Start(new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false,
                ArgumentList = { selfDll, "--create-stale-sock", staleSock },
            })!)
            {
                await proc.WaitForExitAsync();
                Equal(proc.ExitCode, 0, "create-stale-sock exit code");
            }
            True(File.Exists(staleSock), "stale socket should exist on disk");
            await using (var srv = CreateCallsServer())
            {
                var ep = await srv.ListenAsync("unix://" + staleSock);
                await using var cli = await IpcClient.ConnectAsync(ep);
                Equal(DecodeValue(await cli.UnaryAsync(Prefix + "Unary", EncodeValue(77))), 77, "rebound stale UDS");
                await srv.GracefulStopAsync();
            }

            // FIFO must be rejected promptly without hanging!
            var fifoPath = Path.Combine(dir, "named.fifo");
            using var mkfifo = Process.Start(new ProcessStartInfo("mkfifo", fifoPath)
            {
                UseShellExecute = false,
                RedirectStandardError = true,
            });
            if (mkfifo != null)
            {
                await mkfifo.WaitForExitAsync();
                if (mkfifo.ExitCode == 0)
                {
                    await using var fifoSrv = CreateCallsServer();
                    await Fails(
                        fifoSrv.ListenAsync("unix://" + fifoPath).WaitAsync(TimeSpan.FromSeconds(2)),
                        9,
                        label: "refuse FIFO without hang");
                    True(File.Exists(fifoPath), "FIFO must not be deleted");
                }
            }
        }
    }

    private static async Task TestOversizedTerminalTrailersFallback()
    {
        await using var srv = CreateCallsServer(new IpcServerOptions(MaxFramePayload: 1024));
        srv.Register("/test/HugeTrailers", false, false, async call =>
        {
            var req = await call.ReceiveOneAsync(call.CancellationToken);
            call.SetTrailer("x-huge", new byte[4096]);
            await call.SendAsync(req, call.CancellationToken);
        });
        var ep = await srv.ListenAsync("tcp://127.0.0.1:0");
        await using var cli = await IpcClient.ConnectAsync(ep, new IpcClientOptions(MaxFramePayload: 1024));

        await Fails(
            cli.UnaryAsync("/test/HugeTrailers", EncodeValue(5)).WaitAsync(TimeSpan.FromSeconds(3)),
            13,
            label: "oversized terminal trailers fallback");

        // Connection remains healthy and GracefulStop completes promptly (call was cleaned up in finally).
        Equal(DecodeValue(await cli.UnaryAsync(Prefix + "Unary", EncodeValue(88))), 88, "post oversized trailers unary");
        await srv.GracefulStopAsync(TimeSpan.FromSeconds(2));
    }

    private static byte[] RawFrame(uint callId, byte kind, ReadOnlySpan<byte> payload)
    {
        var buf = new byte[9 + payload.Length];
        BinaryPrimitives.WriteUInt32BigEndian(buf.AsSpan(0, 4), (uint)(5 + payload.Length));
        BinaryPrimitives.WriteUInt32BigEndian(buf.AsSpan(4, 4), callId);
        buf[8] = kind;
        payload.CopyTo(buf.AsSpan(9));
        return buf;
    }

    private static async Task<(uint CallId, byte Kind, byte[] Payload)> ReadRawFrameAsync(Stream stream)
    {
        var hdr = new byte[9];
        await stream.ReadExactlyAsync(hdr);
        uint totalLen = BinaryPrimitives.ReadUInt32BigEndian(hdr.AsSpan(0, 4));
        uint callId = BinaryPrimitives.ReadUInt32BigEndian(hdr.AsSpan(4, 4));
        byte kind = hdr[8];
        int payloadLen = checked((int)(totalLen - 5));
        var payload = payloadLen == 0 ? Array.Empty<byte>() : new byte[payloadLen];
        if (payloadLen > 0)
            await stream.ReadExactlyAsync(payload);
        return (callId, kind, payload);
    }

    private static byte[] RawOpenWithoutShape(uint callId, string path)
    {
        var pathBytes = Encoding.UTF8.GetBytes(path);
        var payload = new byte[11 + pathBytes.Length];
        payload[0] = 0; // has_shape = false, request_stream = false, response_stream = false
        BinaryPrimitives.WriteUInt64BigEndian(payload.AsSpan(1, 8), ulong.MaxValue);
        BinaryPrimitives.WriteUInt16BigEndian(payload.AsSpan(9, 2), (ushort)pathBytes.Length);
        pathBytes.CopyTo(payload.AsSpan(11));
        return RawFrame(callId, 0x03, payload);
    }

    private static async Task TestHasShapeFalseStreaming()
    {
        await using var srv = CreateCallsServer();
        var ep = await srv.ListenAsync("tcp://127.0.0.1:0");
        var hostPort = ep["tcp://".Length..].Split(':');
        using var tcp = new TcpClient();
        await tcp.ConnectAsync(hostPort[0], int.Parse(hostPort[1]));
        await using var stream = tcp.GetStream();

        // HELLO
        var helloPayload = new byte[8];
        "SIPC"u8.CopyTo(helloPayload);
        BinaryPrimitives.WriteUInt16BigEndian(helloPayload.AsSpan(4, 2), 1);
        BinaryPrimitives.WriteUInt16BigEndian(helloPayload.AsSpan(6, 2), 0);
        await stream.WriteAsync(RawFrame(0, 0x01, helloPayload));
        await stream.FlushAsync();
        var ack = await ReadRawFrameAsync(stream);
        Equal(ack.Kind, (byte)0x02, "has_shape=false hello_ack");
        Equal(ack.Payload[2], (byte)0, "has_shape=false hello_ack status");

        // 1. Server streaming with has_shape == false
        await stream.WriteAsync(RawOpenWithoutShape(1, Prefix + "Server"));
        await stream.WriteAsync(RawFrame(1, 0x04, EncodeValue(4)));
        await stream.WriteAsync(RawFrame(1, 0x05, ReadOnlySpan<byte>.Empty));
        await stream.FlushAsync();
        for (int i = 0; i < 4; i++)
        {
            var msg = await ReadRawFrameAsync(stream);
            Equal(msg.CallId, 1u, "has_shape=false ss callId");
            Equal(msg.Kind, (byte)0x04, "has_shape=false ss kind");
            Equal(DecodeValue(msg.Payload), i, $"has_shape=false ss[{i}]");
        }
        var ssTerm = await ReadRawFrameAsync(stream);
        Equal(ssTerm.Kind, (byte)0x07, "has_shape=false ss term kind");
        Equal(ssTerm.Payload[0], (byte)0, "has_shape=false ss term code");

        // 2. Client streaming with has_shape == false
        await stream.WriteAsync(RawOpenWithoutShape(2, Prefix + "Client"));
        await stream.WriteAsync(RawFrame(2, 0x04, EncodeValue(10)));
        await stream.WriteAsync(RawFrame(2, 0x04, EncodeValue(20)));
        await stream.WriteAsync(RawFrame(2, 0x04, EncodeValue(30)));
        await stream.WriteAsync(RawFrame(2, 0x05, ReadOnlySpan<byte>.Empty));
        await stream.FlushAsync();
        var csMsg = await ReadRawFrameAsync(stream);
        Equal(csMsg.CallId, 2u, "has_shape=false cs callId");
        Equal(csMsg.Kind, (byte)0x04, "has_shape=false cs msg kind");
        Equal(DecodeValue(csMsg.Payload), 60, "has_shape=false cs sum");
        var csTerm = await ReadRawFrameAsync(stream);
        Equal(csTerm.Kind, (byte)0x07, "has_shape=false cs term kind");
        Equal(csTerm.Payload[0], (byte)0, "has_shape=false cs term code");

        // 3. Bidi streaming with has_shape == false
        await stream.WriteAsync(RawOpenWithoutShape(3, Prefix + "Bidi"));
        for (int i = 1; i <= 3; i++)
        {
            await stream.WriteAsync(RawFrame(3, 0x04, EncodeValue(i * 10)));
            await stream.FlushAsync();
            var echo = await ReadRawFrameAsync(stream);
            Equal(echo.CallId, 3u, "has_shape=false bidi callId");
            Equal(echo.Kind, (byte)0x04, "has_shape=false bidi kind");
            Equal(DecodeValue(echo.Payload), i * 10, $"has_shape=false bidi[{i}]");
        }
        await stream.WriteAsync(RawFrame(3, 0x05, ReadOnlySpan<byte>.Empty));
        await stream.FlushAsync();
        var bidiTerm = await ReadRawFrameAsync(stream);
        Equal(bidiTerm.Kind, (byte)0x07, "has_shape=false bidi term kind");
        Equal(bidiTerm.Payload[0], (byte)0, "has_shape=false bidi term code");

        tcp.Close();
        await srv.GracefulStopAsync(TimeSpan.FromSeconds(2));
    }

    private static async Task TestConcurrentCancelCompleteStress()
    {
        await using var srv = CreateCallsServer();
        var ep = await srv.ListenAsync("tcp://127.0.0.1:0");
        await using var cli = await IpcClient.ConnectAsync(ep);

        async Task RunStressAsync()
        {
            var tasks = Enumerable.Range(0, 120).Select(async i =>
            {
                using var cts = new CancellationTokenSource();
                var cancelTask = Task.Run(() =>
                {
                    if ((i & 1) == 0) Thread.SpinWait((i % 17) * 50);
                    cts.Cancel();
                });
                try
                {
                    await cli.UnaryAsync(
                        Prefix + "Unary",
                        EncodeValue(i),
                        new ModuleCallOptions(CancellationToken: cts.Token, Timeout: TimeSpan.FromMilliseconds(5 + (i % 5))));
                }
                catch (ModuleRpcException ex) when (ex.Code is 1 or 4)
                {
                    // Expected when cancel or timeout wins the race.
                }
                await cancelTask;
            });
            await Task.WhenAll(tasks);
        }

        await RunStressAsync().WaitAsync(TimeSpan.FromSeconds(10));
        // Client must still be healthy after stress.
        Equal(DecodeValue(await cli.UnaryAsync(Prefix + "Unary", EncodeValue(321))), 321, "post-stress unary");
        await srv.GracefulStopAsync(TimeSpan.FromSeconds(2));
    }

    private static async Task TestStalledClientAndSlowlorisStop()
    {
        await using var srv = CreateCallsServer(new IpcServerOptions(HandshakeTimeout: TimeSpan.FromSeconds(30)));
        srv.Register("/test/Flood", false, true, async call =>
        {
            _ = await call.ReceiveOneAsync(call.CancellationToken);
            var chunk = new byte[16 * 1024];
            for (int i = 0; i < 4096; i++)
                await call.SendAsync(chunk, call.CancellationToken);
        });
        var ep = await srv.ListenAsync("tcp://127.0.0.1:0");
        var hostPort = ep["tcp://".Length..].Split(':');

        // 1. Pre-handshake slowloris TCP client (connects, sends nothing).
        using var slowloris = new TcpClient();
        await slowloris.ConnectAsync(hostPort[0], int.Parse(hostPort[1]));

        // 2. Post-handshake stalled client that triggers Flood and stops reading.
        using var stalled = new TcpClient();
        await stalled.ConnectAsync(hostPort[0], int.Parse(hostPort[1]));
        var stalledStream = stalled.GetStream();
        var helloPayload = new byte[8];
        "SIPC"u8.CopyTo(helloPayload);
        BinaryPrimitives.WriteUInt16BigEndian(helloPayload.AsSpan(4, 2), 1);
        await stalledStream.WriteAsync(RawFrame(0, 0x01, helloPayload));
        await stalledStream.FlushAsync();
        _ = await ReadRawFrameAsync(stalledStream);
        await stalledStream.WriteAsync(RawOpenWithoutShape(1, "/test/Flood"));
        await stalledStream.WriteAsync(RawFrame(1, 0x04, EncodeValue(1)));
        await stalledStream.WriteAsync(RawFrame(1, 0x05, ReadOnlySpan<byte>.Empty));
        await stalledStream.FlushAsync();

        // 3. Normal client: verify negative GracefulStop timeout throws without putting server in draining state.
        await using var normalCli = await IpcClient.ConnectAsync(ep);
        bool threwArg = false;
        try
        {
            await srv.GracefulStopAsync(TimeSpan.FromMilliseconds(-1));
        }
        catch (ArgumentOutOfRangeException)
        {
            threwArg = true;
        }
        True(threwArg, "Expected ArgumentOutOfRangeException for negative GracefulStop timeout");
        Equal(DecodeValue(await normalCli.UnaryAsync(Prefix + "Unary", EncodeValue(42))), 42, "server healthy after negative stop timeout");

        var waitCall = normalCli.UnaryAsync(Prefix + "Wait", EncodeValue(0));
        await Task.Delay(50);

        // StopAsync MUST abort both slowloris and stalled clients promptly (not hang 30s or forever).
        await srv.StopAsync().WaitAsync(TimeSpan.FromSeconds(3));
        await Fails(waitCall.WaitAsync(TimeSpan.FromSeconds(2)), 14, label: "wait call aborted by StopAsync");
    }

    private static async Task TestPeerWriteHalfCloseSaturatedOutbound()
    {
        await using var srv = CreateCallsServer(new IpcServerOptions(MaxConnections: 1));
        srv.Register("/test/BigFlood", false, true, async call =>
        {
            _ = await call.ReceiveOneAsync(call.CancellationToken);
            var chunk = new byte[32 * 1024];
            Array.Fill(chunk, (byte)0xAB);
            for (int i = 0; i < 1000; i++)
                await call.SendAsync(chunk, call.CancellationToken);
        });
        var ep = await srv.ListenAsync("tcp://127.0.0.1:0");
        var hostPort = ep["tcp://".Length..].Split(':');

        using var raw = new TcpClient();
        await raw.ConnectAsync(hostPort[0], int.Parse(hostPort[1]));
        raw.NoDelay = true;
        var stream = raw.GetStream();

        var helloPayload = new byte[8];
        "SIPC"u8.CopyTo(helloPayload);
        BinaryPrimitives.WriteUInt16BigEndian(helloPayload.AsSpan(4, 2), 1);
        await stream.WriteAsync(RawFrame(0, 0x01, helloPayload));
        await stream.FlushAsync();
        var ack = await ReadRawFrameAsync(stream);
        Equal(ack.Kind, (byte)0x02, "peer half-close HELLO_ACK");

        await stream.WriteAsync(RawOpenWithoutShape(1, "/test/BigFlood"));
        await stream.WriteAsync(RawFrame(1, 0x04, EncodeValue(1)));
        await stream.WriteAsync(RawFrame(1, 0x05, ReadOnlySpan<byte>.Empty));
        await stream.FlushAsync();

        // Let server saturate the socket send buffer without reading.
        await Task.Delay(120);

        // Write half-close ONLY while keeping socket open and unread.
        raw.Client.Shutdown(SocketShutdown.Send);

        // Because MaxConnections == 1, client 2 can only succeed if the first connection exited promptly.
        bool c2Ok = false;
        var sw = Stopwatch.StartNew();
        while (sw.Elapsed < TimeSpan.FromSeconds(3))
        {
            try
            {
                await using var c2 = await IpcClient.ConnectAsync(ep, new IpcClientOptions(HandshakeTimeout: TimeSpan.FromSeconds(1)));
                Equal(DecodeValue(await c2.UnaryAsync(Prefix + "Unary", EncodeValue(77))), 77, "client 2 unary after peer half-close");
                c2Ok = true;
                break;
            }
            catch
            {
                await Task.Delay(25);
            }
        }
        True(c2Ok, "second client failed: MaxConnections=1 slot leaked or deadlocked after peer write half-close");

        await srv.GracefulStopAsync().WaitAsync(TimeSpan.FromSeconds(3));
    }

    private static async Task TestServerTaskCleanupAndLimits()
    {
        await using var srv = CreateCallsServer(new IpcServerOptions(MaxConcurrentCalls: 2));
        var ep = await srv.ListenAsync("tcp://127.0.0.1:0");

        // Verify MaxConcurrentCalls rejects 3rd concurrent call with RESOURCE_EXHAUSTED (8).
        await using (var cli = await IpcClient.ConnectAsync(ep))
        {
            await using var w1 = cli.Open(Prefix + "Wait", false, false);
            await w1.SendAsync(EncodeValue(0));
            await w1.HalfCloseAsync();
            await using var w2 = cli.Open(Prefix + "Wait", false, false);
            await w2.SendAsync(EncodeValue(0));
            await w2.HalfCloseAsync();
            // Ensure both calls are registered on the server before opening the 3rd.
            await Task.Delay(30);
            await Fails(cli.UnaryAsync(Prefix + "Unary", EncodeValue(1)), 8, label: "MaxConcurrentCalls limit");
        }

        // Churn 100 connections & 200 calls and verify _tasks does not grow unboundedly.
        for (int i = 0; i < 100; i++)
        {
            await using var cli = await IpcClient.ConnectAsync(ep);
            Equal(DecodeValue(await cli.UnaryAsync(Prefix + "Unary", EncodeValue(i))), i, "churn unary 1");
            Equal(DecodeValue(await cli.UnaryAsync(Prefix + "Unary", EncodeValue(i + 1))), i + 1, "churn unary 2");
        }

        var tasksField = typeof(IpcServer).GetField("_tasks", BindingFlags.NonPublic | BindingFlags.Instance)!;
        var syncField = typeof(IpcServer).GetField("_sync", BindingFlags.NonPublic | BindingFlags.Instance)!;
        var tasksObj = (HashSet<Task>)tasksField.GetValue(srv)!;
        var syncObj = syncField.GetValue(srv)!;
        int remaining = int.MaxValue;
        for (int attempt = 0; attempt < 200; attempt++)
        {
            lock (syncObj) remaining = tasksObj.Count;
            if (remaining <= 2) break;
            await Task.Delay(10);
        }
        True(remaining <= 2, $"Expected <= 2 tracked server tasks after churn, found {remaining}");
        await srv.GracefulStopAsync(TimeSpan.FromSeconds(2));
    }

    private static async Task TestGrpcCallInvokerEdgeCases()
    {
        await using var srv = CreateCallsServer();
        srv.Register("/synurang.test.Calls/BadTrailers", false, false, async call =>
        {
            var req = await call.ReceiveOneAsync(call.CancellationToken);
            call.SetTrailer("-bin", new byte[] { 1, 2, 3 });
            call.SetTrailer("UPPER", Encoding.UTF8.GetBytes("bad"));
            call.SetTrailer("bad key", Encoding.UTF8.GetBytes("bad"));
            call.SetTrailerText("x-good", "ok-value");
            call.SetTrailer("x-good-bin", new byte[] { 9, 8 });
            await call.SendAsync(req, call.CancellationToken);
        });
        srv.Register("/synurang.test.Calls/DupErrorBin", false, false, async call =>
        {
            _ = await call.ReceiveOneAsync(call.CancellationToken);
            call.SetTrailer("synurang-error-bin", new byte[] { 1, 2, 3 });
            throw new ModuleRpcException(7, "Dup error bin", EncodeError(99, "Dup error bin", 7));
        });

        var ep = await srv.ListenAsync("tcp://127.0.0.1:0");
        await using var cli = await IpcClient.ConnectAsync(ep);
        // Use a wrapped IModuleTransport to prove metadata/trailers work without `is IpcClient`.
        var invoker = new ModuleCallInvoker(new WrappingTransport(cli));
        var codec = Marshallers.Create<Box>(b => EncodeValue(b.Value), d => new Box(DecodeValue(d)));
        Method<Box, Box> Make(string name, MethodType type) => new(type, "synurang.test.Calls", name, codec, codec);

        // 1. Metadata/trailers via wrapped IModuleTransport + DateTime.MaxValue deadline
        var headers = new Metadata { { "x-client-tag", "wrapped-tag" } };
        using (var call = invoker.AsyncUnaryCall(Make("Unary", MethodType.Unary), null,
                   new CallOptions(headers: headers, deadline: DateTime.MaxValue), new Box(66)))
        {
            Equal((await call.ResponseAsync).Value, 66, "wrapped unary DateTime.MaxValue");
            Equal(call.GetStatus().StatusCode, StatusCode.OK, "wrapped status");
            Equal(call.GetTrailers().GetValue("x-server-echo"), "wrapped-tag", "wrapped trailer echo");
        }

        // 2. Expired deadline throws Grpc.Core.RpcException (not raw ModuleRpcException)
        bool sawBlockingDeadline = false;
        try
        {
            _ = invoker.BlockingUnaryCall(Make("Unary", MethodType.Unary), null,
                new CallOptions(deadline: DateTime.UtcNow.AddMilliseconds(-50)), new Box(1));
        }
        catch (RpcException ex)
        {
            Equal(ex.StatusCode, StatusCode.DeadlineExceeded, "expired blocking deadline status");
            sawBlockingDeadline = true;
        }
        True(sawBlockingDeadline, "Expected RpcException for expired BlockingUnaryCall deadline");

        using (var expiredAsync = invoker.AsyncUnaryCall(Make("Unary", MethodType.Unary), null,
                   new CallOptions(deadline: DateTime.UtcNow.AddMilliseconds(-50)), new Box(1)))
        {
            Equal(expiredAsync.GetStatus().StatusCode, StatusCode.DeadlineExceeded, "pre-failed AsyncUnaryCall GetStatus");
            bool sawAsyncDeadline = false;
            try { await expiredAsync.ResponseAsync; }
            catch (RpcException ex)
            {
                Equal(ex.StatusCode, StatusCode.DeadlineExceeded, "expired async deadline status");
                sawAsyncDeadline = true;
            }
            True(sawAsyncDeadline, "Expected RpcException for expired AsyncUnaryCall deadline");
        }

        // 3. Invalid trailer keys ("-bin", uppercase, spaces) do not crash; valid trailers preserved
        using (var badT = invoker.AsyncUnaryCall(Make("BadTrailers", MethodType.Unary), null, default, new Box(5)))
        {
            Equal((await badT.ResponseAsync).Value, 5, "bad trailers unary");
            var trailers = badT.GetTrailers();
            Equal(trailers.GetValue("x-good"), "ok-value", "valid text trailer preserved");
            Equal(trailers.GetValueBytes("x-good-bin")!.Length, 2, "valid bin trailer preserved");
        }

        // 4. Duplicate synurang-error-bin is not added twice
        using (var dupErr = invoker.AsyncUnaryCall(Make("DupErrorBin", MethodType.Unary), null, default, new Box(1)))
        {
            try { await dupErr.ResponseAsync; throw new Exception("Expected RpcException"); }
            catch (RpcException ex)
            {
                Equal(ex.StatusCode, StatusCode.PermissionDenied, "dup error bin status");
                int errBinCount = ex.Trailers.Count(e => string.Equals(e.Key, "synurang-error-bin", StringComparison.OrdinalIgnoreCase));
                Equal(errBinCount, 1, "synurang-error-bin should not be duplicated");
            }
        }

        // 5. Streaming RPCs via ModuleCallInvoker (Server, Client, Bidi) + Writer closed translation
        using (var ss = invoker.AsyncServerStreamingCall(Make("Server", MethodType.ServerStreaming), null, default, new Box(6)))
        {
            int idx = 0;
            while (await ss.ResponseStream.MoveNext(CancellationToken.None))
                Equal(ss.ResponseStream.Current.Value, idx++, "invoker server stream");
            Equal(idx, 6, "invoker server stream count");
            Equal(ss.GetStatus().StatusCode, StatusCode.OK, "invoker server stream status");
        }

        using (var cs = invoker.AsyncClientStreamingCall(Make("Client", MethodType.ClientStreaming), null, default))
        {
            for (int i = 1; i <= 5; i++)
                await cs.RequestStream.WriteAsync(new Box(i));
            await cs.RequestStream.CompleteAsync();
            Equal((await cs.ResponseAsync).Value, 15, "invoker client stream sum");
            Equal(cs.GetStatus().StatusCode, StatusCode.OK, "invoker client stream status");
        }

        using (var bidi = invoker.AsyncDuplexStreamingCall(Make("Bidi", MethodType.DuplexStreaming), null, default))
        {
            for (int i = 0; i < 4; i++)
            {
                await bidi.RequestStream.WriteAsync(new Box(i * 3));
                True(await bidi.ResponseStream.MoveNext(CancellationToken.None), "invoker bidi moveNext");
                Equal(bidi.ResponseStream.Current.Value, i * 3, "invoker bidi echo");
            }
            await bidi.RequestStream.CompleteAsync();
            // Writing after CompleteAsync must throw RpcException (not raw ModuleRequestClosedException) and allow GetStatus().
            bool sawClosedRpc = false;
            try
            {
                await bidi.RequestStream.WriteAsync(new Box(999));
            }
            catch (RpcException)
            {
                sawClosedRpc = true;
            }
            True(sawClosedRpc, "Expected RpcException from Writer after CompleteAsync");
            _ = bidi.GetStatus();
        }

        // 6. Large (>64 KiB) + concurrent batched payloads over pooled BufferedFrameReader & batched writer
        {
            var big = new byte[300 * 1024];
            for (int i = 0; i < big.Length; i++) big[i] = (byte)((i * 31 + 7) & 0xFF);
            var bigCall = cli.Open("/synurang.test.Calls/Bidi", true, true);
            await bigCall.SendAsync(big);
            await bigCall.HalfCloseAsync();
            var bigResp = await bigCall.ReceiveAsync();
            True(bigResp != null && bigResp.SequenceEqual(big), "300 KiB bidi round-trip");
            True(await bigCall.ReceiveAsync() == null, "300 KiB bidi eof");
            await bigCall.DisposeAsync();

            var batchTasks = new Task[32];
            for (int i = 0; i < batchTasks.Length; i++)
            {
                int idx = i;
                batchTasks[i] = Task.Run(async () =>
                {
                    var payload = new byte[(idx % 4 == 0) ? (96 * 1024) : 512];
                    Array.Fill(payload, (byte)(idx + 1));
                    var c = cli.Open("/synurang.test.Calls/Bidi", true, true);
                    await c.SendAsync(payload);
                    await c.HalfCloseAsync();
                    var r = await c.ReceiveAsync();
                    True(r != null && r.SequenceEqual(payload), $"batched payload {idx}");
                    True(await c.ReceiveAsync() == null, $"batched eof {idx}");
                    await c.DisposeAsync();
                });
            }
            await Task.WhenAll(batchTasks);
        }

        await srv.GracefulStopAsync(TimeSpan.FromSeconds(2));
    }

    private static void TestTransientAcceptExceptionClassification()
    {
        var mi = typeof(IpcServer).GetMethod("IsTransientAcceptException", BindingFlags.Static | BindingFlags.NonPublic);
        True(mi != null, "IsTransientAcceptException helper must exist");
        bool Check(Exception ex) => (bool)mi!.Invoke(null, new object[] { ex })!;

        True(Check(new IOException("ERROR_NO_DATA", unchecked((int)0x800700E8))), "ERROR_NO_DATA should be transient");
        True(Check(new IOException("ERROR_BROKEN_PIPE", unchecked((int)0x8007006D))), "ERROR_BROKEN_PIPE should be transient");
        True(Check(new IOException("ERROR_PIPE_NOT_CONNECTED", unchecked((int)0x800700E9))), "ERROR_PIPE_NOT_CONNECTED should be transient");
        True(Check(new IOException("ERROR_OPERATION_ABORTED", unchecked((int)0x800703E3))), "ERROR_OPERATION_ABORTED should be transient");
        True(Check(new SocketException((int)SocketError.ConnectionReset)), "SocketError.ConnectionReset should be transient");
        True(Check(new SocketException((int)SocketError.ConnectionAborted)), "SocketError.ConnectionAborted should be transient");
        True(!Check(new ObjectDisposedException("PipeListener")), "ObjectDisposedException must not be transient");
        True(!Check(new OperationCanceledException()), "OperationCanceledException must not be transient");
        True(!Check(new IOException("ERROR_ACCESS_DENIED", unchecked((int)0x80070005))), "ERROR_ACCESS_DENIED must not be transient");
    }
}
