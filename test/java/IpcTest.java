import io.github.ivere27.synurang.CallHandle;
import io.github.ivere27.synurang.FfiError;
import io.github.ivere27.synurang.IpcCall;
import io.github.ivere27.synurang.IpcClient;
import io.github.ivere27.synurang.IpcClientOptions;
import io.github.ivere27.synurang.IpcMetadataEntry;
import io.github.ivere27.synurang.IpcProcess;
import io.github.ivere27.synurang.IpcServer;
import io.github.ivere27.synurang.IpcServerCall;
import io.github.ivere27.synurang.IpcServerOptions;
import io.github.ivere27.synurang.ModuleChannel;
import io.github.ivere27.synurang.SynurangChannel;
import io.grpc.CallOptions;
import io.grpc.ClientCall;
import io.grpc.Metadata;
import io.grpc.MethodDescriptor;
import io.grpc.Status;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Unit tests covering all 14 Section 0.2 SIPC v1 scenarios plus
 * ModuleChannel metadata/trailers forwarding. Compiles with --release 8.
 */
public final class IpcTest {
    private static final String SVC = "/synurang.test.Calls/";

    private static final MethodDescriptor.Marshaller<byte[]> RAW_MARSHALLER =
            new MethodDescriptor.Marshaller<byte[]>() {
                @Override
                public InputStream stream(byte[] value) {
                    return new ByteArrayInputStream(value);
                }

                @Override
                public byte[] parse(InputStream stream) {
                    try {
                        ByteArrayOutputStream out = new ByteArrayOutputStream();
                        byte[] buf = new byte[1024];
                        int n;
                        while ((n = stream.read(buf)) != -1) {
                            out.write(buf, 0, n);
                        }
                        return out.toByteArray();
                    } catch (Exception e) {
                        throw new RuntimeException(e);
                    }
                }
            };

    private static byte[] encodeValue(int v) {
        if (v == 0) {
            return new byte[0];
        }
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write(0x08);
        long n = v;
        while ((n & ~0x7fL) != 0) {
            out.write((int) ((n & 0x7fL) | 0x80L));
            n >>>= 7;
        }
        out.write((int) n);
        return out.toByteArray();
    }

    private static int decodeValue(byte[] data) {
        if (data == null || data.length == 0) {
            return 0;
        }
        int i = 0;
        while (i < data.length) {
            int tag = data[i++] & 0xff;
            if ((tag >>> 3) == 1 && (tag & 0x07) == 0) {
                long v = 0;
                int shift = 0;
                while (i < data.length && shift < 64) {
                    int b = data[i++] & 0xff;
                    v |= (long) (b & 0x7f) << shift;
                    if ((b & 0x80) == 0) {
                        return (int) v;
                    }
                    shift += 7;
                }
            } else {
                break;
            }
        }
        return 0;
    }

    private static IpcServer buildTestServer(IpcServerOptions options, AtomicBoolean earlyStallObserved) {
        IpcServer server = new IpcServer(options);
        server.register(SVC + "Unary", false, false, call -> {
            byte[] req = call.receiveOne();
            if (call.receive() != null) {
                throw new FfiError("Unexpected extra request", 0, 3);
            }
            for (IpcMetadataEntry entry : call.getMetadata()) {
                if (entry.getKey().equals("x-client-tag")) {
                    call.setTrailer("x-server-echo", entry.getValue());
                }
            }
            int v = decodeValue(req);
            if (v == -1) {
                call.send(req);
                throw new FfiError("Error after response", 42, 7);
            }
            if (v == -99) {
                // Intentionally ignore cancel and return normally to test server invariant
                call.send(encodeValue(99));
                return;
            }
            call.send(req);
        });
        server.register(SVC + "Server", false, true, call -> {
            byte[] req = call.receiveOne();
            int n = decodeValue(req);
            for (int i = 0; i < n; i++) {
                if (call.isCancelled()) {
                    return;
                }
                call.send(encodeValue(i));
            }
        });
        server.register(SVC + "Client", true, false, call -> {
            int sum = 0;
            while (true) {
                byte[] msg = call.receive();
                if (msg == null) {
                    call.send(encodeValue(sum));
                    return;
                }
                int v = decodeValue(msg);
                if (v == -2) {
                    if (earlyStallObserved != null) {
                        earlyStallObserved.set(true);
                    }
                    call.send(encodeValue(42));
                    return;
                }
                sum += v;
            }
        });
        server.register(SVC + "Bidi", true, true, call -> {
            while (true) {
                byte[] msg = call.receive();
                if (msg == null) {
                    return;
                }
                call.send(msg);
            }
        });
        server.register(SVC + "Wait", false, false, call -> {
            byte[] req = call.receiveOne();
            int ms = decodeValue(req);
            if (ms > 0) {
                if (call.waitCancelled(ms)) {
                    throw call.getCancelError();
                }
                call.send(req);
            } else {
                call.waitCancelled(-1);
                throw call.getCancelError();
            }
        });
        server.register(SVC + "Fail", false, false, call -> {
            call.receiveOne();
            throw new FfiError("Permission denied by provider", 42, 7);
        });
        server.register(SVC + "Code256", false, false, call -> {
            call.receiveOne();
            throw new FfiError("Out of range error code", 99, 256);
        });
        server.register(SVC + "BigTrailer", false, false, call -> {
            call.receiveOne();
            call.setTrailer("x-huge-trailer", new byte[5000]);
            call.send(encodeValue(1));
        });
        server.register(SVC + "BadBinTrailer", false, false, call -> {
            byte[] req = call.receiveOne();
            call.setTrailer("-bin", new byte[]{1, 2, 3});
            call.setTrailer("x-valid-trailer", "ok");
            call.send(req);
        });
        return server;
    }

    private static <T> T await(CompletableFuture<T> future) throws Exception {
        return future.get(5, TimeUnit.SECONDS);
    }

    private static FfiError expectError(int grpcCode, CompletableFuture<?> future) throws Exception {
        try {
            await(future);
            throw new AssertionError("Expected gRPC code " + grpcCode + " but succeeded");
        } catch (ExecutionException e) {
            Throwable cause = unwrap(e);
            if (!(cause instanceof FfiError)) {
                throw new AssertionError("Expected FfiError(" + grpcCode + "), got " + cause, cause);
            }
            FfiError ffi = (FfiError) cause;
            if (ffi.getGrpcCode() != grpcCode) {
                throw new AssertionError("Expected gRPC code " + grpcCode + ", got " + ffi.getGrpcCode() + ": " + ffi.getMessage(), ffi);
            }
            return ffi;
        }
    }

    private static Throwable unwrap(Throwable t) {
        while ((t instanceof ExecutionException || t instanceof CompletionException) && t.getCause() != null) {
            t = t.getCause();
        }
        return t;
    }

    private static void check(boolean cond, String msg) {
        if (!cond) {
            throw new AssertionError(msg);
        }
    }

    private static void runCoreSuite(String label, String listenEndpoint) throws Exception {
        AtomicBoolean earlyStall = new AtomicBoolean();
        IpcServerOptions srvOpts = IpcServerOptions.newBuilder()
                .handshakeHandler(info -> {
                    check(info.getVersion() == 1, "version");
                    List<IpcMetadataEntry> resp = new ArrayList<>();
                    for (IpcMetadataEntry e : info.getMetadata()) {
                        if (e.getKey().equals("x-hello-in")) {
                            resp.add(new IpcMetadataEntry("x-hello-out", e.getValue()));
                        }
                    }
                    return IpcServerOptions.HandshakeDecision.accept(resp);
                })
                .build();
        IpcServer server = buildTestServer(srvOpts, earlyStall);
        String endpoint = server.listen(listenEndpoint);
        try {
            IpcClientOptions cliOpts = IpcClientOptions.newBuilder()
                    .addHelloMetadata("x-hello-in", "from-java")
                    .maxFramePayload(4096)
                    .build();
            try (IpcClient client = IpcClient.connect(endpoint, cliOpts)) {
                // 1. Handshake metadata exchange
                check(client.getHelloMetadata().size() == 1
                        && client.getHelloMetadata().get(0).getKey().equals("x-hello-out")
                        && client.getHelloMetadata().get(0).getTextValue().equals("from-java"),
                        label + ": handshake metadata mismatch");

                // 4. Unary empty + non-empty
                byte[] r0 = await(client.unary(SVC + "Unary", new byte[0]));
                check(r0.length == 0, label + ": expected empty unary response");
                byte[] r42 = await(client.unary(SVC + "Unary", encodeValue(42)));
                check(decodeValue(r42) == 42, label + ": expected 42");

                // 5. Per-call metadata echoed as trailers (duplicate keys preserved!)
                List<IpcMetadataEntry> md = Arrays.asList(
                        IpcMetadataEntry.of("x-client-tag", "alpha"),
                        IpcMetadataEntry.of("x-client-tag", "beta"));
                try (IpcCall call = client.open(SVC + "Unary", false, false, null, md)) {
                    await(call.send(encodeValue(7)));
                    await(call.halfClose());
                    byte[] resp = await(call.result());
                    check(decodeValue(resp) == 7, label + ": md unary response");
                    List<IpcMetadataEntry> tr = call.trailers();
                    check(tr.size() == 2
                            && tr.get(0).getTextValue().equals("alpha")
                            && tr.get(1).getTextValue().equals("beta"),
                            label + ": duplicate trailers not preserved: " + tr);
                }

                // 6. Server streaming + early cancel
                try (IpcCall call = client.open(SVC + "Server", false, true)) {
                    await(call.send(encodeValue(15)));
                    await(call.halfClose());
                    for (int i = 0; i < 15; i++) {
                        check(decodeValue(await(call.receive())) == i, label + ": server stream " + i);
                    }
                    check(await(call.receive()) == null, label + ": server stream EOF");
                }
                try (IpcCall call = client.open(SVC + "Server", false, true)) {
                    await(call.send(encodeValue(10000)));
                    await(call.halfClose());
                    check(decodeValue(await(call.receive())) == 0, label + ": server early 0");
                    call.cancel();
                }

                // 7. Client streaming + early completion
                try (IpcCall call = client.open(SVC + "Client", true, false)) {
                    for (int i = 0; i < 10; i++) {
                        await(call.send(encodeValue(i)));
                    }
                    await(call.halfClose());
                    check(decodeValue(await(call.result())) == 45, label + ": client sum");
                }
                try (IpcCall call = client.open(SVC + "Client", true, false)) {
                    await(call.send(encodeValue(-2)));
                    check(decodeValue(await(call.result())) == 42, label + ": client early finish");
                    check(earlyStall.get(), label + ": early flag");
                }

                // 8. Bidi streaming interactive ping-pong
                try (IpcCall call = client.open(SVC + "Bidi", true, true)) {
                    for (int i = 0; i < 8; i++) {
                        await(call.send(encodeValue(i)));
                        check(decodeValue(await(call.receive())) == i, label + ": bidi " + i);
                    }
                    await(call.halfClose());
                    check(await(call.receive()) == null, label + ": bidi EOF");
                }

                // 9. Concurrent multiplexed unaries (16 parallel)
                List<CompletableFuture<byte[]>> many = new ArrayList<>();
                for (int i = 0; i < 16; i++) {
                    many.add(client.unary(SVC + "Unary", encodeValue(i)));
                }
                for (int i = 0; i < 16; i++) {
                    check(decodeValue(await(many.get(i))) == i, label + ": concurrent " + i);
                }

                // 10. Error propagation, Unary(-1), unknown method, cardinality mismatch,
                //     duplicate unary request, timeout == 0, active timeout, cancel
                FfiError failErr = expectError(7, client.unary(SVC + "Fail", new byte[0]));
                check(failErr.getCode() == 42 && failErr.getPayload() != null && failErr.getPayload().length > 0,
                        label + ": Fail error details lost");
                expectError(7, client.unary(SVC + "Unary", encodeValue(-1)));
                expectError(12, client.unary("/unknown.Svc/Nope", new byte[0]));
                try (IpcCall mismatch = client.open(SVC + "Unary", true, false)) {
                    expectError(3, mismatch.receive());
                }
                // Duplicate unary request must return 3 even if handler ignores cancel and returns normally
                try (IpcCall dup = client.open(SVC + "Unary", false, false)) {
                    await(dup.send(encodeValue(-99)));
                    try {
                        await(dup.send(encodeValue(1)));
                    } catch (ExecutionException ignored) {}
                    await(dup.halfClose());
                    // First message might be buffered; drain until terminal error 3
                    FfiError dupErr = null;
                    for (int attempt = 0; attempt < 3; attempt++) {
                        try {
                            byte[] m = await(dup.receive());
                            if (m == null) break;
                        } catch (ExecutionException e) {
                            Throwable c = unwrap(e);
                            if (c instanceof FfiError) dupErr = (FfiError) c;
                            break;
                        }
                    }
                    check(dupErr != null && dupErr.getGrpcCode() == 3, label + ": duplicate unary expected code 3, got " + dupErr);
                }
                expectError(4, client.unary(SVC + "Unary", encodeValue(1), Duration.ZERO));
                expectError(4, client.unary(SVC + "Wait", encodeValue(0), Duration.ofMillis(40)));
                try (IpcCall waiting = client.open(SVC + "Wait", false, false)) {
                    await(waiting.send(encodeValue(0)));
                    await(waiting.halfClose());
                    CompletableFuture<byte[]> resp = waiting.receive();
                    Thread.sleep(25);
                    waiting.cancel();
                    expectError(1, resp);
                }

                // 11. Oversized OPEN fails immediately with code 8 without breaking connection
                byte[] huge = new byte[5000];
                List<IpcMetadataEntry> bigMd = Collections.singletonList(new IpcMetadataEntry("x-big", huge));
                expectError(8, client.unary(SVC + "Unary", encodeValue(1), null, bigMd));
                check(decodeValue(await(client.unary(SVC + "Unary", encodeValue(123)))) == 123,
                        label + ": connection corrupted after oversized OPEN");

                // ModuleChannel over IpcClient forwards gRPC headers & trailers
                ModuleChannel channel = SynurangChannel.create(client);
                MethodDescriptor<byte[], byte[]> desc = MethodDescriptor.<byte[], byte[]>newBuilder()
                        .setType(MethodDescriptor.MethodType.UNARY)
                        .setFullMethodName("synurang.test.Calls/Unary")
                        .setRequestMarshaller(RAW_MARSHALLER)
                        .setResponseMarshaller(RAW_MARSHALLER)
                        .build();
                Metadata headers = new Metadata();
                Metadata.Key<String> tagKey = Metadata.Key.of("x-client-tag", Metadata.ASCII_STRING_MARSHALLER);
                headers.put(tagKey, "via-grpc");
                CompletableFuture<Status> grpcStatus = new CompletableFuture<>();
                CompletableFuture<Metadata> grpcTrailers = new CompletableFuture<>();
                List<byte[]> grpcMsgs = Collections.synchronizedList(new ArrayList<>());
                ClientCall<byte[], byte[]> grpcCall = channel.newCall(desc, CallOptions.DEFAULT);
                grpcCall.start(new ClientCall.Listener<byte[]>() {
                    @Override
                    public void onMessage(byte[] message) {
                        grpcMsgs.add(message);
                    }

                    @Override
                    public void onClose(Status status, Metadata trailers) {
                        grpcTrailers.complete(trailers);
                        grpcStatus.complete(status);
                    }
                }, headers);
                grpcCall.request(1);
                grpcCall.sendMessage(encodeValue(77));
                grpcCall.halfClose();
                Status st = grpcStatus.get(5, TimeUnit.SECONDS);
                check(st.isOk(), label + ": ModuleChannel status " + st);
                check(grpcMsgs.size() == 1 && decodeValue(grpcMsgs.get(0)) == 77, label + ": ModuleChannel value");
                Metadata.Key<String> echoKey = Metadata.Key.of("x-server-echo", Metadata.ASCII_STRING_MARSHALLER);
                check("via-grpc".equals(grpcTrailers.get(5, TimeUnit.SECONDS).get(echoKey)),
                        label + ": ModuleChannel trailer echo missing");
            }
        } finally {
            server.stop();
        }
        System.out.println("PASS: core suite (" + label + ")");
    }

    private static void testHandshakeRejectAndTimeout() throws Exception {
        IpcServer rejectServer = new IpcServer(IpcServerOptions.newBuilder()
                .handshakeHandler(info -> IpcServerOptions.HandshakeDecision.reject(1, "bad token"))
                .build());
        String ep = rejectServer.listen("tcp://127.0.0.1:0");
        try {
            try {
                IpcClient.connect(ep);
                throw new AssertionError("Expected handshake rejection");
            } catch (FfiError e) {
                check(e.getGrpcCode() == 7 && e.getMessage().contains("bad token"),
                        "Expected code 7 'bad token', got " + e.getGrpcCode() + ": " + e.getMessage());
            }
        } finally {
            rejectServer.stop();
        }

        // Silent server -> handshake timeout code 4
        try (ServerSocket silent = new ServerSocket()) {
            silent.bind(new InetSocketAddress("127.0.0.1", 0));
            CompletableFuture<Socket> accepted = CompletableFuture.supplyAsync(() -> {
                try {
                    return silent.accept();
                } catch (Exception e) {
                    return null;
                }
            });
            try {
                IpcClientOptions opts = IpcClientOptions.newBuilder()
                        .handshakeTimeout(Duration.ofMillis(120))
                        .build();
                IpcClient.connect("tcp://127.0.0.1:" + silent.getLocalPort(), opts);
                throw new AssertionError("Expected handshake timeout");
            } catch (FfiError e) {
                check(e.getGrpcCode() == 4, "Expected code 4 handshake timeout, got " + e.getGrpcCode());
            } finally {
                Socket s = accepted.getNow(null);
                if (s != null) s.close();
            }
        }
        System.out.println("PASS: handshake reject & timeout");
    }

    private static void testUnixRefuseRegularFile() throws Exception {
        Path tmp = Files.createTempFile("synurang-not-a-sock-", ".txt");
        Files.write(tmp, "keep-me".getBytes(StandardCharsets.UTF_8));
        IpcServer srv = new IpcServer();
        try {
            try {
                srv.listen("unix://" + tmp.toAbsolutePath());
                throw new AssertionError("Expected code 9 refusing regular file");
            } catch (FfiError e) {
                check(e.getGrpcCode() == 9, "Expected code 9, got " + e.getGrpcCode());
            }
            check("keep-me".equals(new String(Files.readAllBytes(tmp), StandardCharsets.UTF_8)),
                    "Regular file was modified or removed!");
        } finally {
            srv.stop();
            Files.deleteIfExists(tmp);
        }
        System.out.println("PASS: unix refuse regular file");
    }

    private static void testGoAwayDrainAndForce() throws Exception {
        // DRAIN lets in-flight Wait(80ms) complete while rejecting new OPEN with code 14
        IpcServer drainSrv = buildTestServer(IpcServerOptions.DEFAULT, null);
        String ep1 = drainSrv.listen("tcp://127.0.0.1:0");
        try (IpcClient client = IpcClient.connect(ep1)) {
            CompletableFuture<byte[]> inflight = client.unary(SVC + "Wait", encodeValue(80));
            Thread.sleep(20);
            CompletableFuture<Void> stopping = CompletableFuture.runAsync(() -> drainSrv.gracefulStop(Duration.ofSeconds(3)));
            Thread.sleep(20);
            expectError(14, client.unary(SVC + "Unary", encodeValue(1)));
            check(decodeValue(await(inflight)) == 80, "in-flight Wait during DRAIN failed");
            stopping.get(3, TimeUnit.SECONDS);
        }

        // FORCE / stop() fails in-flight with code 14
        IpcServer forceSrv = buildTestServer(IpcServerOptions.DEFAULT, null);
        String ep2 = forceSrv.listen("tcp://127.0.0.1:0");
        try (IpcClient client = IpcClient.connect(ep2)) {
            CompletableFuture<byte[]> inflight = client.unary(SVC + "Wait", encodeValue(0));
            Thread.sleep(25);
            forceSrv.stop();
            expectError(14, inflight);
        }
        System.out.println("PASS: GOAWAY DRAIN & FORCE");
    }

    private static List<String> selfChildCommand(String modeFlag) {
        String javaBin = System.getProperty("java.home") + "/bin/java";
        String cp = System.getProperty("java.class.path");
        String libProp = System.getProperty("synurang.library.path");
        List<String> cmd = new ArrayList<>();
        cmd.add(javaBin);
        if (libProp != null && !libProp.isEmpty()) {
            cmd.add("-Dsynurang.library.path=" + libProp);
        }
        cmd.add("-cp");
        cmd.add(cp);
        cmd.add("IpcTest");
        cmd.add(modeFlag);
        return cmd;
    }

    private static void testSpawnAndEarlyExit() throws Exception {
        // Self-spawn using --child mode on this test class (JNI socketpair path on Linux/macOS)
        List<String> cmd = selfChildCommand("--child");

        IpcProcess proc = IpcClient.spawn(cmd);
        try {
            check(proc.isAlive(), "JNI spawned child should be alive");
            IpcClient client = proc.getClient();
            check(decodeValue(await(client.unary(SVC + "Unary", encodeValue(42)))) == 42, "spawn unary");
            try (IpcCall ss = client.open(SVC + "Server", false, true)) {
                await(ss.send(encodeValue(5)));
                await(ss.halfClose());
                for (int i = 0; i < 5; i++) {
                    check(decodeValue(await(ss.receive())) == i, "spawn server " + i);
                }
                check(await(ss.receive()) == null, "spawn server EOF");
            }
            try (IpcCall cs = client.open(SVC + "Client", true, false)) {
                await(cs.send(encodeValue(10)));
                await(cs.send(encodeValue(20)));
                await(cs.halfClose());
                check(decodeValue(await(cs.result())) == 30, "spawn client");
            }
            try (IpcCall bidi = client.open(SVC + "Bidi", true, true)) {
                await(bidi.send(encodeValue(9)));
                check(decodeValue(await(bidi.receive())) == 9, "spawn bidi");
                await(bidi.halfClose());
                check(await(bidi.receive()) == null, "spawn bidi EOF");
            }

            // Close client so child exits cleanly; verify isAlive() detects & reaps zombie (no 2s hang)
            client.close();
            long waitDeadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(2);
            while (proc.isAlive() && (waitDeadline - System.nanoTime()) > 0) {
                Thread.sleep(10);
            }
            check(!proc.isAlive(), "JNI IpcProcess.isAlive() stayed true on exited child (zombie)");
            long t0 = System.nanoTime();
            proc.close();
            long closeMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - t0);
            check(closeMs < 500, "JNI IpcProcess.close() after clean exit took " + closeMs + "ms (expected < 500ms)");
        } finally {
            proc.close();
        }

        // Direct proc.close() while child is running must also complete quickly (< 500ms, no 2s zombie wait)
        IpcProcess proc2 = IpcClient.spawn(cmd);
        try {
            check(decodeValue(await(proc2.getClient().unary(SVC + "Unary", encodeValue(11)))) == 11, "spawn2 unary");
            long t0 = System.nanoTime();
            proc2.close();
            long closeMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - t0);
            check(closeMs < 500, "Direct JNI IpcProcess.close() took " + closeMs + "ms (expected < 500ms)");
            check(!proc2.isAlive(), "proc2 should not be alive after close");
        } finally {
            proc2.close();
        }

        // Pure-Java spawnWithProcessBuilder path (via workingDirectory + environment)
        IpcClientOptions pbOpts = IpcClientOptions.newBuilder()
                .workingDirectory(new File("."))
                .putEnvironment("SYNURANG_TEST_PB", "1")
                .build();
        try (IpcProcess pbProc = IpcClient.spawn(cmd, pbOpts)) {
            check(pbProc.isAlive(), "ProcessBuilder spawned child should be alive");
            check(decodeValue(await(pbProc.getClient().unary(SVC + "Unary", encodeValue(88)))) == 88,
                    "ProcessBuilder spawn unary");
        }

        // Child writing > 128 KiB to stdout under spawnWithProcessBuilder must NOT deadlock on 64 KiB pipe
        List<String> noisyParentCmd = selfChildCommand("--noisy-parent");
        ProcessBuilder noisyPb = new ProcessBuilder(noisyParentCmd);
        boolean isWindows = System.getProperty("os.name", "").toLowerCase(Locale.ROOT).contains("win");
        noisyPb.redirectOutput(ProcessBuilder.Redirect.to(new File(isWindows ? "NUL" : "/dev/null")));
        noisyPb.redirectError(ProcessBuilder.Redirect.INHERIT);
        Process noisyParent = noisyPb.start();
        try {
            boolean done = noisyParent.waitFor(10, TimeUnit.SECONDS);
            check(done, "Child writing > 128 KiB to stdout deadlocked under ProcessBuilder");
            check(noisyParent.exitValue() == 0, "Noisy stdout child test failed with exit=" + noisyParent.exitValue());
        } finally {
            noisyParent.destroyForcibly();
        }

        // Early child exit fails cleanly instead of hanging
        List<String> exitCmd = Arrays.asList("/bin/sh", "-c", "exit 3");
        try {
            IpcClient.spawn(exitCmd);
            throw new AssertionError("Expected spawn failure on early child exit");
        } catch (FfiError e) {
            check(e.getGrpcCode() == 14, "Expected code 14 on early exit, got " + e.getGrpcCode());
        }
        System.out.println("PASS: spawn + JNI zombie/fast-close + ProcessBuilder + noisy stdout + early exit");
    }

    private static void testOnTerminalBeforeReceiveShortDeadline() throws Exception {
        IpcServer srv = buildTestServer(IpcServerOptions.DEFAULT, null);
        String ep = srv.listen("tcp://127.0.0.1:0");
        try (IpcClient client = IpcClient.connect(ep)) {
            // Fast OK response arrives well before 40ms deadline; wait 100ms BEFORE calling receive/result.
            try (IpcCall call = client.open(SVC + "Unary", false, false, Duration.ofMillis(40))) {
                await(call.send(encodeValue(55)));
                await(call.halfClose());
                Thread.sleep(100);
                check(decodeValue(await(call.result())) == 55,
                        "Buffered OK response expired despite onTerminal arriving before deadline");
            }
            // Fast ERROR response with no inbound messages must complete status() immediately and not turn into code 4.
            try (IpcCall call = client.open(SVC + "Fail", false, false, Duration.ofMillis(40))) {
                await(call.send(new byte[0]));
                await(call.halfClose());
                Thread.sleep(100);
                check(call.status().isDone(), "status() should be complete immediately on empty-inbound onTerminal");
                expectError(7, call.status());
                expectError(7, call.receive());
            }
        } finally {
            srv.stop();
        }
        System.out.println("PASS: IpcCall.onTerminal before receive with short deadline");
    }

    private static void testOversizedTrailersAndOutOfRangeErrorCode() throws Exception {
        IpcServerOptions srvOpts = IpcServerOptions.newBuilder().maxFramePayload(4096).build();
        IpcServer srv = buildTestServer(srvOpts, null);
        String ep = srv.listen("tcp://127.0.0.1:0");
        try {
            IpcClientOptions cliOpts = IpcClientOptions.newBuilder().maxFramePayload(4096).build();
            try (IpcClient client = IpcClient.connect(ep, cliOpts)) {
                // Oversized TERMINAL trailers must fall back to minimal TERMINAL(13) instead of hanging.
                expectError(13, client.unary(SVC + "BigTrailer", encodeValue(1)));
                // Connection must remain healthy afterwards.
                check(decodeValue(await(client.unary(SVC + "Unary", encodeValue(21)))) == 21,
                        "connection unhealthy after oversized TERMINAL fallback");

                // FfiError with grpcCode = 256 must NOT wrap to 0 (OK); must clamp to 1..16 (2 = UNKNOWN).
                FfiError err256 = expectError(2, client.unary(SVC + "Code256", encodeValue(1)));
                check(err256.getCode() == 99 && err256.getMessage().contains("Out of range"),
                        "Unexpected Code256 error payload: " + err256);
            }
        } finally {
            srv.stop();
        }
        System.out.println("PASS: oversized TERMINAL trailers fallback & FfiError grpcCode=256 clamping");
    }

    private static void testFfiErrorDecodeAndMalformedTerminalDetails() throws Exception {
        // 1. Empty message with code/grpcCode must decode to "", NOT raw protobuf binary garbage.
        byte[] emptyMsgEncoded = FfiError.encodePayload(42, "", 7);
        FfiError emptyDecoded = FfiError.fromPayload(emptyMsgEncoded);
        check(emptyDecoded.getCode() == 42 && emptyDecoded.getGrpcCode() == 7
                        && "".equals(emptyDecoded.getMessage()),
                "Empty message decoded improperly: '" + emptyDecoded.getMessage() + "'");

        // Plain-text non-protobuf fallback still decodes cleanly.
        FfiError plain = FfiError.fromPayload("plain error text".getBytes(StandardCharsets.UTF_8));
        check("plain error text".equals(plain.getMessage()), "Plain text fallback broken: " + plain.getMessage());

        // 2. Malformed protobuf with field 2 length = Integer.MAX_VALUE (0x7fffffff) must not overflow/crash.
        byte[] malformed = new byte[]{
                0x08, 0x2a,                                         // field 1 (code) = 42
                0x12, (byte) 0xff, (byte) 0xff, (byte) 0xff, (byte) 0xff, 0x07, // field 2 len = Integer.MAX_VALUE
                0x61, 0x62
        };
        FfiError decodedMalformed = FfiError.fromPayload(malformed);
        check(decodedMalformed.getCode() == 42, "Expected code=42 before malformed field, got " + decodedMalformed.getCode());

        // 3. Same malformed TERMINAL.details over real SIPC wire must not crash IpcClient reader thread.
        try (ServerSocket rawSrv = new ServerSocket()) {
            rawSrv.bind(new InetSocketAddress("127.0.0.1", 0));
            CompletableFuture<Void> serverTask = CompletableFuture.runAsync(() -> {
                try (Socket s = rawSrv.accept()) {
                    InputStream in = s.getInputStream();
                    OutputStream out = s.getOutputStream();
                    // Read HELLO header+payload
                    readRawFrameHeader(in);
                    // Write HELLO_ACK(version=1, status=0, msg="")
                    writeRawFrame(out, 0, (byte) 0x02, new byte[]{0x00, 0x01, 0x00, 0x00, 0x00});
                    int opensSeen = 0;
                    while (true) {
                        int[] hdr = readRawFrameHeader(in);
                        if (hdr == null) break;
                        int callId = hdr[0];
                        int kind = hdr[1];
                        if (kind == 0x03) { // OPEN
                            opensSeen++;
                            if (opensSeen == 1) {
                                // Write TERMINAL(code=7, details=malformed)
                                ByteArrayOutputStream term = new ByteArrayOutputStream();
                                term.write(7);
                                DataOutputStream dos = new DataOutputStream(term);
                                dos.writeInt(malformed.length);
                                dos.write(malformed);
                                writeRawFrame(out, callId, (byte) 0x07, term.toByteArray());
                            } else {
                                // Second call succeeds to prove reader thread survived
                                writeRawFrame(out, callId, (byte) 0x04, encodeValue(99));
                                writeRawFrame(out, callId, (byte) 0x07, new byte[]{0x00, 0x00, 0x00, 0x00, 0x00});
                            }
                        }
                    }
                } catch (Exception ignored) {}
            });
            try (IpcClient cli = IpcClient.connect("tcp://127.0.0.1:" + rawSrv.getLocalPort())) {
                FfiError err = expectError(7, cli.unary(SVC + "Unary", encodeValue(1)));
                check(err.getCode() == 42, "Wire malformed TERMINAL expected code=42, got " + err.getCode());
                check(decodeValue(await(cli.unary(SVC + "Unary", encodeValue(2)))) == 99,
                        "IpcClient reader died after malformed TERMINAL.details");
            }
            serverTask.get(5, TimeUnit.SECONDS);
        }
        System.out.println("PASS: FfiError empty message decode & malformed TERMINAL.details overflow safety");
    }

    private static void readFullyRaw(InputStream in, byte[] buf) throws Exception {
        int off = 0;
        while (off < buf.length) {
            int n = in.read(buf, off, buf.length - off);
            if (n < 0) throw new java.io.EOFException();
            off += n;
        }
    }

    private static int[] readRawFrameHeader(InputStream in) throws Exception {
        byte[] hdr = new byte[9];
        int first = in.read(hdr, 0, 9);
        if (first < 0) return null;
        int off = first;
        while (off < 9) {
            int n = in.read(hdr, off, 9 - off);
            if (n < 0) throw new java.io.EOFException();
            off += n;
        }
        int totalLen = ((hdr[0] & 0xff) << 24) | ((hdr[1] & 0xff) << 16) | ((hdr[2] & 0xff) << 8) | (hdr[3] & 0xff);
        int callId = ((hdr[4] & 0xff) << 24) | ((hdr[5] & 0xff) << 16) | ((hdr[6] & 0xff) << 8) | (hdr[7] & 0xff);
        int kind = hdr[8] & 0xff;
        byte[] payload = new byte[totalLen - 5];
        readFullyRaw(in, payload);
        return new int[]{callId, kind};
    }

    private static void writeRawFrame(OutputStream out, int callId, byte kind, byte[] payload) throws Exception {
        DataOutputStream dos = new DataOutputStream(out);
        dos.writeInt(5 + payload.length);
        dos.writeInt(callId);
        dos.writeByte(kind);
        dos.write(payload);
        dos.flush();
    }

    private static void testModuleClientCallRegressions() throws Exception {
        IpcServer srv = buildTestServer(IpcServerOptions.DEFAULT, null);
        String ep = srv.listen("tcp://127.0.0.1:0");
        try (IpcClient client = IpcClient.connect(ep)) {
            ModuleChannel channel = SynurangChannel.create(client);
            MethodDescriptor<byte[], byte[]> badBinDesc = MethodDescriptor.<byte[], byte[]>newBuilder()
                    .setType(MethodDescriptor.MethodType.UNARY)
                    .setFullMethodName("synurang.test.Calls/BadBinTrailer")
                    .setRequestMarshaller(RAW_MARSHALLER)
                    .setResponseMarshaller(RAW_MARSHALLER)
                    .build();

            // 1. Trailer key "-bin" must be skipped cleanly instead of hanging onClose!
            CompletableFuture<Status> st1 = new CompletableFuture<>();
            CompletableFuture<Metadata> tr1 = new CompletableFuture<>();
            ClientCall<byte[], byte[]> c1 = channel.newCall(badBinDesc, CallOptions.DEFAULT);
            c1.start(new ClientCall.Listener<byte[]>() {
                @Override
                public void onClose(Status status, Metadata trailers) {
                    tr1.complete(trailers);
                    st1.complete(status);
                }
            }, new Metadata());
            c1.request(1);
            c1.sendMessage(encodeValue(77));
            c1.halfClose();
            check(st1.get(5, TimeUnit.SECONDS).isOk(), "BadBinTrailer call should succeed without hanging");
            Metadata.Key<String> validKey = Metadata.Key.of("x-valid-trailer", Metadata.ASCII_STRING_MARSHALLER);
            check("ok".equals(tr1.get(5, TimeUnit.SECONDS).get(validKey)), "Valid trailer should still be copied");

            // 2. Expired deadline must NEVER invoke onHeaders or onReady AFTER onClose!
            MethodDescriptor<byte[], byte[]> unaryDesc = MethodDescriptor.<byte[], byte[]>newBuilder()
                    .setType(MethodDescriptor.MethodType.UNARY)
                    .setFullMethodName("synurang.test.Calls/Unary")
                    .setRequestMarshaller(RAW_MARSHALLER)
                    .setResponseMarshaller(RAW_MARSHALLER)
                    .build();
            List<String> events = Collections.synchronizedList(new ArrayList<>());
            CompletableFuture<Status> st2 = new CompletableFuture<>();
            ClientCall<byte[], byte[]> c2 = channel.newCall(
                    unaryDesc,
                    CallOptions.DEFAULT.withDeadlineAfter(0, TimeUnit.MILLISECONDS));
            c2.start(new ClientCall.Listener<byte[]>() {
                @Override
                public void onHeaders(Metadata headers) {
                    events.add("headers");
                }

                @Override
                public void onReady() {
                    events.add("ready");
                }

                @Override
                public void onClose(Status status, Metadata trailers) {
                    events.add("close");
                    st2.complete(status);
                }
            }, new Metadata());
            Status expiredSt = st2.get(5, TimeUnit.SECONDS);
            check(expiredSt.getCode() == Status.Code.DEADLINE_EXCEEDED,
                    "Expected DEADLINE_EXCEEDED, got " + expiredSt);
            Thread.sleep(50);
            int closeIdx = events.indexOf("close");
            check(closeIdx >= 0 && closeIdx == events.size() - 1,
                    "Callbacks arrived after onClose: " + events);

            // 3. Shut-down executor in CallOptions must fall back cleanly instead of stranding onClose!
            ExecutorService deadExec = Executors.newSingleThreadExecutor();
            deadExec.shutdownNow();
            CompletableFuture<Status> st3 = new CompletableFuture<>();
            ClientCall<byte[], byte[]> c3 = channel.newCall(
                    unaryDesc,
                    CallOptions.DEFAULT.withExecutor(deadExec));
            c3.start(new ClientCall.Listener<byte[]>() {
                @Override
                public void onClose(Status status, Metadata trailers) {
                    st3.complete(status);
                }
            }, new Metadata());
            c3.request(1);
            c3.sendMessage(encodeValue(12));
            c3.halfClose();
            check(st3.get(5, TimeUnit.SECONDS).isOk(), "RejectedExecutionException fallback failed");
        } finally {
            srv.stop();
        }
        System.out.println("PASS: ModuleClientCall -bin trailer, expired deadline ordering & rejected executor");
    }

    private static void testActiveUdsRefusalAndInvalidSchemes() throws Exception {
        // Invalid URI schemes must throw FfiError code 3
        IpcServer tmpSrv = new IpcServer();
        try {
            try {
                IpcClient.connect("http://127.0.0.1:8080");
                throw new AssertionError("Expected code 3 for http://");
            } catch (FfiError e) {
                check(e.getGrpcCode() == 3, "Expected code 3 for http://, got " + e.getGrpcCode());
            }
            try {
                tmpSrv.listen("ftp://127.0.0.1:0");
                throw new AssertionError("Expected code 3 for ftp://");
            } catch (FfiError e) {
                check(e.getGrpcCode() == 3, "Expected code 3 for ftp://, got " + e.getGrpcCode());
            }
            try {
                IpcClientOptions.newBuilder().maxFramePayload(16 * 1024 * 1024 + 1).build();
                throw new AssertionError("Expected IllegalArgumentException for maxFramePayload > 16 MiB");
            } catch (IllegalArgumentException expected) {
                // ok
            }
        } finally {
            tmpSrv.stop();
        }

        // Active UDS refusal: second server on same socket must fail with code 9 without deleting active socket
        Path dir = Files.createTempDirectory("sy-active-");
        Path sock = dir.resolve("s.sock");
        IpcServer srv1 = buildTestServer(IpcServerOptions.DEFAULT, null);
        IpcServer srv2 = new IpcServer();
        try {
            String ep = srv1.listen("unix://" + sock);
            try {
                srv2.listen("unix://" + sock);
                throw new AssertionError("Expected code 9 refusing active UDS");
            } catch (FfiError e) {
                check(e.getGrpcCode() == 9, "Expected code 9 for active UDS, got " + e.getGrpcCode());
            }
            check(Files.exists(sock), "Active UDS file was deleted by failed second listen!");
            try (IpcClient cli = IpcClient.connect(ep)) {
                check(decodeValue(await(cli.unary(SVC + "Unary", encodeValue(33)))) == 33,
                        "Active UDS server broken after refused second bind");
            }
        } finally {
            srv2.stop();
            srv1.stop();
            Files.deleteIfExists(sock);
            Files.deleteIfExists(dir);
        }
        System.out.println("PASS: active UDS refusal & invalid URI scheme rejection");
    }

    private static void testSlowlorisPreHandshakeStop() throws Exception {
        IpcServerOptions opts = IpcServerOptions.newBuilder()
                .handshakeTimeout(Duration.ofSeconds(30))
                .build();
        IpcServer srv = buildTestServer(opts, null);
        String ep = srv.listen("tcp://127.0.0.1:0");
        int port = Integer.parseInt(ep.substring(ep.lastIndexOf(':') + 1));
        try (Socket slowClient = new Socket()) {
            slowClient.connect(new InetSocketAddress("127.0.0.1", port), 2000);
            slowClient.setSoTimeout(500);
            // Send 1 byte and stall mid-header (slowloris pre-handshake)
            slowClient.getOutputStream().write(0x00);
            slowClient.getOutputStream().flush();
            Thread.sleep(40);

            long t0 = System.nanoTime();
            srv.stop();
            long stopMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - t0);
            check(stopMs < 500, "Slowloris pre-handshake stop() took " + stopMs + "ms (expected < 500ms)");

            // Server must have closed the pending pre-handshake socket immediately.
            try {
                int r = slowClient.getInputStream().read();
                check(r == -1, "Expected EOF on closed slowloris socket, got " + r);
            } catch (java.net.SocketTimeoutException timeout) {
                throw new AssertionError("Slowloris pre-handshake socket was NOT closed by server.stop()!");
            } catch (java.io.IOException closedOk) {
                // Connection reset / broken pipe is also valid immediate closure.
            }
        }
        System.out.println("PASS: slowloris pre-handshake stop()");
    }

    public static void main(String[] args) throws Exception {
        if (args.length > 0 && args[0].equals("--child")) {
            IpcServer srv = buildTestServer(IpcServerOptions.DEFAULT, null);
            srv.serveChild();
            return;
        }
        if (args.length > 0 && args[0].equals("--child-noisy")) {
            byte[] block = new byte[4096];
            Arrays.fill(block, (byte) 'x');
            for (int i = 0; i < 40; i++) { // 160 KiB > 128 KiB (> 64 KiB OS pipe buffer)
                System.out.write(block);
            }
            System.out.flush();
            IpcServer srv = buildTestServer(IpcServerOptions.DEFAULT, null);
            srv.serveChild();
            return;
        }
        if (args.length > 0 && args[0].equals("--noisy-parent")) {
            List<String> childCmd = selfChildCommand("--child-noisy");
            IpcClientOptions pbOpts = IpcClientOptions.newBuilder()
                    .putEnvironment("SYNURANG_TEST_NOISY", "1")
                    .handshakeTimeout(Duration.ofSeconds(5))
                    .build();
            try (IpcProcess proc = IpcClient.spawn(childCmd, pbOpts)) {
                check(decodeValue(await(proc.getClient().unary(SVC + "Unary", encodeValue(64)))) == 64,
                        "noisy child unary failed");
            }
            return;
        }
        testHandshakeRejectAndTimeout();
        runCoreSuite("tcp", "tcp://127.0.0.1:0");
        Path dir = Files.createTempDirectory("synurang-java-uds-");
        try {
            runCoreSuite("unix", "unix://" + dir.resolve("test.sock"));
        } finally {
            Files.deleteIfExists(dir.resolve("test.sock"));
            Files.deleteIfExists(dir);
        }
        testUnixRefuseRegularFile();
        testGoAwayDrainAndForce();
        testSpawnAndEarlyExit();
        testOnTerminalBeforeReceiveShortDeadline();
        testOversizedTrailersAndOutOfRangeErrorCode();
        testFfiErrorDecodeAndMalformedTerminalDetails();
        testModuleClientCallRegressions();
        testActiveUdsRefusalAndInvalidSchemes();
        testSlowlorisPreHandshakeStop();
        testLargePayloadAndBatchedConcurrency();
        testPeerWriteHalfCloseSaturatedOutbound();
        System.out.println("ALL JAVA IPC TESTS PASSED");
    }

    private static void testPeerWriteHalfCloseSaturatedOutbound() throws Exception {
        IpcServerOptions opts = IpcServerOptions.newBuilder().maxConnections(1).build();
        IpcServer srv = buildTestServer(opts, null);
        srv.register(SVC + "BigFlood", false, true, call -> {
            call.receiveOne();
            byte[] chunk = new byte[32 * 1024];
            Arrays.fill(chunk, (byte) 0xAB);
            for (int i = 0; i < 1000; i++) {
                call.send(chunk);
            }
        });
        String ep = srv.listen("tcp://127.0.0.1:0");
        int port = Integer.parseInt(ep.substring(ep.lastIndexOf(':') + 1));

        try (Socket raw = new Socket()) {
            raw.connect(new InetSocketAddress("127.0.0.1", port), 2000);
            raw.setTcpNoDelay(true);
            InputStream in = raw.getInputStream();
            OutputStream out = raw.getOutputStream();

            writeRawFrame(out, 0, (byte) 0x01, new byte[]{'S', 'I', 'P', 'C', 0, 1, 0, 0});
            int[] ackHdr = readRawFrameHeader(in);
            check(ackHdr != null && ackHdr[1] == 0x02, "expected HELLO_ACK");

            byte[] pathBytes = (SVC + "BigFlood").getBytes(StandardCharsets.UTF_8);
            ByteArrayOutputStream openBuf = new ByteArrayOutputStream();
            DataOutputStream dos = new DataOutputStream(openBuf);
            dos.writeByte((1 << 1) | (1 << 2));
            dos.writeLong(-1L);
            dos.writeShort(pathBytes.length);
            dos.write(pathBytes);
            writeRawFrame(out, 1, (byte) 0x03, openBuf.toByteArray());
            writeRawFrame(out, 1, (byte) 0x04, encodeValue(1));
            writeRawFrame(out, 1, (byte) 0x05, new byte[0]);

            // Let server saturate send buffer without reading.
            Thread.sleep(120);
            // Write half-close ONLY while keeping socket open and unread.
            raw.shutdownOutput();

            long t0 = System.nanoTime();
            boolean c2Ok = false;
            while (System.nanoTime() - t0 < TimeUnit.SECONDS.toNanos(3)) {
                try (IpcClient c2 = IpcClient.connect(ep, IpcClientOptions.newBuilder()
                        .handshakeTimeout(Duration.ofSeconds(1)).build())) {
                    check(decodeValue(await(c2.unary(SVC + "Unary", encodeValue(77)))) == 77,
                            "client 2 unary after peer half-close");
                    c2Ok = true;
                    break;
                } catch (Exception retry) {
                    Thread.sleep(25);
                }
            }
            check(c2Ok, "second client failed after peer write half-close with maxConnections=1");

            long stopT0 = System.nanoTime();
            srv.gracefulStop(Duration.ofSeconds(3));
            long stopMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - stopT0);
            check(stopMs < 2000, "gracefulStop took " + stopMs + "ms after peer half-close");
        } finally {
            srv.stop();
        }
        System.out.println("PASS: peer write half-close with saturated outbound queue");
    }

    private static void testLargePayloadAndBatchedConcurrency() throws Exception {
        IpcServer srv = buildTestServer(IpcServerOptions.DEFAULT, null);
        String ep = srv.listen("tcp://127.0.0.1:0");
        try (IpcClient cli = IpcClient.connect(ep)) {
            byte[] big = new byte[300 * 1024];
            for (int i = 0; i < big.length; i++) {
                big[i] = (byte) ((i * 31 + 7) & 0xff);
            }
            IpcCall bigCall = cli.open(SVC + "Bidi", true, true);
            await(bigCall.send(big));
            await(bigCall.halfClose());
            byte[] got = await(bigCall.receive());
            check(Arrays.equals(big, got), "300 KiB bidi round-trip mismatch");
            check(await(bigCall.receive()) == null, "300 KiB bidi expected EOF");

            List<CompletableFuture<Void>> futures = new ArrayList<>();
            for (int i = 0; i < 32; i++) {
                final int idx = i;
                futures.add(CompletableFuture.runAsync(() -> {
                    try {
                        byte[] payload = new byte[(idx % 4 == 0) ? (96 * 1024) : 512];
                        Arrays.fill(payload, (byte) (idx + 1));
                        IpcCall c = cli.open(SVC + "Bidi", true, true);
                        await(c.send(payload));
                        await(c.halfClose());
                        byte[] r = await(c.receive());
                        check(Arrays.equals(payload, r), "batched payload mismatch " + idx);
                        check(await(c.receive()) == null, "batched expected EOF " + idx);
                    } catch (Exception e) {
                        throw new CompletionException(e);
                    }
                }));
            }
            CompletableFuture.allOf(futures.toArray(new CompletableFuture<?>[0])).get(15, TimeUnit.SECONDS);
        } finally {
            srv.gracefulStop(Duration.ofSeconds(2));
        }
        System.out.println("PASS: large (>64 KiB) & batched concurrent payloads");
    }
}
