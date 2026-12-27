import io.github.ivere27.synurang.FfiError;
import io.github.ivere27.synurang.IpcClient;
import io.github.ivere27.synurang.IpcMetadataEntry;
import io.github.ivere27.synurang.IpcProcess;
import io.github.ivere27.synurang.IpcServer;
import io.github.ivere27.synurang.IpcServerCall;
import io.github.ivere27.synurang.ModuleChannel;
import io.github.ivere27.synurang.SynurangChannel;
import io.github.ivere27.synurang.TypedModuleCall;
import io.grpc.CallOptions;
import io.grpc.ClientCall;
import io.grpc.Metadata;
import io.grpc.MethodDescriptor;
import io.grpc.Status;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;
import synurang.test.CallsClient;
import synurang.test.Conformance.Value;

/**
 * Cross-language SIPC v1 peer implementing Section 0.3 CLI contract.
 * Uses generated CallsClient (CallTransport) and ModuleChannel (grpc-java).
 */
public final class JavaPeer {
    private static final String SVC = "/synurang.test.Calls/";

    private static final MethodDescriptor.Marshaller<Value> VALUE_MARSHALLER =
            new MethodDescriptor.Marshaller<Value>() {
                @Override
                public InputStream stream(Value value) {
                    return new ByteArrayInputStream(value.toByteArray());
                }

                @Override
                public Value parse(InputStream stream) {
                    try {
                        ByteArrayOutputStream out = new ByteArrayOutputStream();
                        byte[] buf = new byte[1024];
                        int n;
                        while ((n = stream.read(buf)) != -1) {
                            out.write(buf, 0, n);
                        }
                        return Value.parseFrom(out.toByteArray());
                    } catch (Exception e) {
                        throw new RuntimeException(e);
                    }
                }
            };

    private static IpcServer buildServer() {
        IpcServer server = new IpcServer();
        server.register(SVC + "Unary", false, false, call -> {
            byte[] data = call.receiveOne();
            for (IpcMetadataEntry entry : call.getMetadata()) {
                if (entry.getKey().equals("x-client-tag")) {
                    call.setTrailer("x-server-echo", entry.getValue());
                } else if (entry.getKey().equals("x-bin-tag-bin")) {
                    call.setTrailer("x-bin-echo-bin", entry.getValue());
                }
            }
            Value req = Value.parseFrom(data);
            if (req.getValue() == -1) {
                call.send(data);
                throw new FfiError("Error after response", 42, 7);
            }
            call.send(data);
        });
        server.register(SVC + "Server", false, true, call -> {
            Value req = Value.parseFrom(call.receiveOne());
            for (int i = 0; i < req.getValue(); i++) {
                if (call.isCancelled()) return;
                call.send(Value.newBuilder().setValue(i).build().toByteArray());
            }
        });
        server.register(SVC + "Client", true, false, call -> {
            int sum = 0;
            while (true) {
                byte[] msg = call.receive();
                if (msg == null) {
                    call.send(Value.newBuilder().setValue(sum).build().toByteArray());
                    return;
                }
                Value v = Value.parseFrom(msg);
                if (v.getValue() == -2) {
                    call.send(Value.newBuilder().setValue(42).build().toByteArray());
                    return;
                }
                sum += v.getValue();
            }
        });
        server.register(SVC + "Bidi", true, true, call -> {
            while (true) {
                byte[] msg = call.receive();
                if (msg == null) return;
                call.send(msg);
            }
        });
        server.register(SVC + "Wait", false, false, call -> {
            Value req = Value.parseFrom(call.receiveOne());
            if (req.getValue() > 0) {
                if (call.waitCancelled(req.getValue())) {
                    throw call.getCancelError();
                }
                call.send(req.toByteArray());
            } else {
                call.waitCancelled(-1);
                throw call.getCancelError();
            }
        });
        server.register(SVC + "Fail", false, false, call -> {
            call.receiveOne();
            throw new FfiError("Permission denied by provider", 42, 7);
        });
        server.register(SVC + "ErrorAfterResponse", false, false, call -> {
            byte[] data = call.receiveOne();
            call.send(data);
            throw new FfiError("Error after response", 42, 7);
        });
        return server;
    }

    private static <T> T await(CompletableFuture<T> future) throws Exception {
        return future.get(15, TimeUnit.SECONDS);
    }

    private static void check(boolean cond, String msg) {
        if (!cond) {
            throw new AssertionError(msg);
        }
    }

    private static FfiError expectError(int grpcCode, CompletableFuture<?> future) throws Exception {
        try {
            await(future);
            throw new AssertionError("Expected gRPC code " + grpcCode);
        } catch (ExecutionException e) {
            Throwable cause = e;
            while ((cause instanceof ExecutionException || cause instanceof CompletionException) && cause.getCause() != null) {
                cause = cause.getCause();
            }
            if (!(cause instanceof FfiError) || ((FfiError) cause).getGrpcCode() != grpcCode) {
                throw new AssertionError("Expected code " + grpcCode + ", got " + cause, cause);
            }
            return (FfiError) cause;
        }
    }

    private static void runClientSuite(IpcClient transport) throws Exception {
        CallsClient client = new CallsClient(transport);

        // Unary empty & non-empty
        check(await(client.Unary(Value.newBuilder().setValue(0).build())).getValue() == 0, "unary(0)");
        check(await(client.Unary(Value.newBuilder().setValue(42).build())).getValue() == 42, "unary(42)");

        // ModuleChannel unary + metadata/trailer echo
        ModuleChannel channel = SynurangChannel.create(transport);
        MethodDescriptor<Value, Value> unaryDesc = MethodDescriptor.<Value, Value>newBuilder()
                .setType(MethodDescriptor.MethodType.UNARY)
                .setFullMethodName("synurang.test.Calls/Unary")
                .setRequestMarshaller(VALUE_MARSHALLER)
                .setResponseMarshaller(VALUE_MARSHALLER)
                .build();
        Metadata headers = new Metadata();
        Metadata.Key<String> tagKey = Metadata.Key.of("x-client-tag", Metadata.ASCII_STRING_MARSHALLER);
        Metadata.Key<byte[]> binTagKey = Metadata.Key.of("x-bin-tag-bin", Metadata.BINARY_BYTE_MARSHALLER);
        byte[] binTag = new byte[] { 0x00, (byte) 0xFF, (byte) 0xFE, 0x01 };
        headers.put(tagKey, "java-peer");
        headers.put(binTagKey, binTag);
        CompletableFuture<Status> stFuture = new CompletableFuture<>();
        CompletableFuture<Metadata> trFuture = new CompletableFuture<>();
        List<Value> got = Collections.synchronizedList(new ArrayList<>());
        ClientCall<Value, Value> gc = channel.newCall(unaryDesc, CallOptions.DEFAULT);
        gc.start(new ClientCall.Listener<Value>() {
            @Override
            public void onMessage(Value message) {
                got.add(message);
            }

            @Override
            public void onClose(Status status, Metadata trailers) {
                trFuture.complete(trailers);
                stFuture.complete(status);
            }
        }, headers);
        gc.request(1);
        gc.sendMessage(Value.newBuilder().setValue(77).build());
        gc.halfClose();
        check(stFuture.get(10, TimeUnit.SECONDS).isOk(), "ModuleChannel unary status");
        check(got.size() == 1 && got.get(0).getValue() == 77, "ModuleChannel unary value");
        Metadata gotTrailers = trFuture.get(10, TimeUnit.SECONDS);
        Metadata.Key<String> echoKey = Metadata.Key.of("x-server-echo", Metadata.ASCII_STRING_MARSHALLER);
        Metadata.Key<byte[]> binEchoKey = Metadata.Key.of("x-bin-echo-bin", Metadata.BINARY_BYTE_MARSHALLER);
        check("java-peer".equals(gotTrailers.get(echoKey)), "metadata echo trailer");
        check(Arrays.equals(binTag, gotTrailers.get(binEchoKey)), "binary metadata echo trailer");

        // Server stream
        try (TypedModuleCall<Value, Value> ss = client.Server()) {
            await(ss.send(Value.newBuilder().setValue(12).build()));
            await(ss.halfClose());
            for (int i = 0; i < 12; i++) {
                check(await(ss.receive()).getValue() == i, "server[" + i + "]");
            }
            check(await(ss.receive()) == null, "server EOF");
        }

        // Client stream + early finish
        try (TypedModuleCall<Value, Value> cs = client.Client()) {
            for (int i = 0; i < 10; i++) {
                await(cs.send(Value.newBuilder().setValue(i).build()));
            }
            await(cs.halfClose());
            check(await(cs.result()).getValue() == 45, "client sum");
        }
        try (TypedModuleCall<Value, Value> early = client.Client()) {
            await(early.send(Value.newBuilder().setValue(-2).build()));
            check(await(early.result()).getValue() == 42, "client early finish");
        }

        // Bidi stream
        try (TypedModuleCall<Value, Value> bidi = client.Bidi()) {
            for (int i = 0; i < 8; i++) {
                await(bidi.send(Value.newBuilder().setValue(i).build()));
                check(await(bidi.receive()).getValue() == i, "bidi[" + i + "]");
            }
            await(bidi.halfClose());
            check(await(bidi.receive()) == null, "bidi EOF");
        }

        // 16 concurrent unaries
        List<CompletableFuture<Value>> concurrent = new ArrayList<>();
        for (int i = 0; i < 16; i++) {
            concurrent.add(client.Unary(Value.newBuilder().setValue(i).build()));
        }
        for (int i = 0; i < 16; i++) {
            check(await(concurrent.get(i)).getValue() == i, "concurrent[" + i + "]");
        }

        // Errors, unknown method, timeout, cancel
        FfiError failErr = expectError(7, client.Fail(Value.getDefaultInstance()));
        check(failErr.getPayload() != null && failErr.getPayload().length > 0, "Fail details missing");
        expectError(7, client.Unary(Value.newBuilder().setValue(-1).build()));
        expectError(7, transport.unary(SVC + "ErrorAfterResponse", Value.newBuilder().setValue(5).build().toByteArray()));
        expectError(12, transport.unary("/unknown.Svc/X", new byte[0]));
        expectError(4, client.Wait(Value.getDefaultInstance(), Duration.ofMillis(40)));
        try (io.github.ivere27.synurang.IpcCall waitCall = transport.open(SVC + "Wait", false, false)) {
            await(waitCall.send(Value.getDefaultInstance().toByteArray()));
            await(waitCall.halfClose());
            CompletableFuture<byte[]> waitRes = waitCall.result();
            Thread.sleep(25);
            waitCall.cancel();
            expectError(1, waitRes);
        }
    }

    public static void main(String[] args) throws Exception {
        if (args.length < 1) {
            System.err.println("Usage: JavaPeer --listen <ep> | --child | --connect <ep> | --spawn <exe> [args...]");
            System.exit(2);
        }
        switch (args[0]) {
            case "--listen": {
                IpcServer server = buildServer();
                String endpoint = server.listen(args[1]);
                Object keepAlive = new Object();
                Runtime.getRuntime().addShutdownHook(new Thread(() -> {
                    server.gracefulStop(Duration.ofSeconds(3));
                    synchronized (keepAlive) {
                        keepAlive.notifyAll();
                    }
                }));
                System.out.println("READY:" + endpoint);
                System.out.flush();
                synchronized (keepAlive) {
                    keepAlive.wait();
                }
                break;
            }
            case "--child": {
                buildServer().serveChild();
                break;
            }
            case "--connect": {
                try (IpcClient client = IpcClient.connect(args[1])) {
                    runClientSuite(client);
                }
                break;
            }
            case "--spawn": {
                List<String> cmd = Arrays.asList(args).subList(1, args.length);
                try (IpcProcess proc = IpcClient.spawn(cmd)) {
                    runClientSuite(proc.getClient());
                }
                break;
            }
            default:
                System.exit(2);
        }
    }
}
