package io.github.ivere27.synurang;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.Closeable;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Objects;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ForkJoinPool;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.Semaphore;
import java.util.concurrent.SynchronousQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Zero-gRPC SIPC v1 server. Pure-Java {@code listen("tcp://..." | "unix://...")}
 * never loads JNI; {@code serveChild()} loads JNI only when {@code SYNURANG_IPC}
 * specifies {@code fd:<N>} or {@code <N>}.
 */
public final class IpcServer implements AutoCloseable {
    private static final byte[] WRITE_POISON = new byte[0];
    private static final AtomicInteger THREAD_SEQ = new AtomicInteger();

    @FunctionalInterface
    public interface IpcHandler {
        void handle(IpcServerCall call) throws Exception;
    }

    private final IpcServerOptions options;
    private final ConcurrentHashMap<String, RegisteredMethod> methods = new ConcurrentHashMap<>();
    private final CopyOnWriteArrayList<Connection> connections = new CopyOnWriteArrayList<>();
    private final Set<Closeable> pendingStreams = ConcurrentHashMap.newKeySet();
    private final Semaphore connectionPermits;
    private final Semaphore callPermits;
    private final ExecutorService callExecutor;
    private final ScheduledExecutorService timerExecutor;
    private final AtomicBoolean draining = new AtomicBoolean();
    private final AtomicBoolean stopped = new AtomicBoolean();
    private volatile IpcEndpoint.Listener listener;
    private volatile Thread acceptThread;

    public IpcServer() {
        this(IpcServerOptions.DEFAULT);
    }

    public IpcServer(IpcServerOptions options) {
        this.options = options != null ? options : IpcServerOptions.DEFAULT;
        this.connectionPermits = new Semaphore(this.options.getMaxConnections());
        int maxCalls = this.options.getMaxConcurrentCalls();
        this.callPermits = new Semaphore(maxCalls);
        int seq = THREAD_SEQ.incrementAndGet();
        ThreadPoolExecutor pool = new ThreadPoolExecutor(
                maxCalls,
                maxCalls,
                60L,
                TimeUnit.SECONDS,
                new SynchronousQueue<Runnable>(),
                r -> {
                    Thread t = new Thread(r, "synurang-ipc-srv-call-" + THREAD_SEQ.incrementAndGet());
                    t.setDaemon(true);
                    return t;
                });
        pool.allowCoreThreadTimeOut(true);
        this.callExecutor = pool;
        this.timerExecutor = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread t = new Thread(r, "synurang-ipc-srv-timer-" + seq);
            t.setDaemon(true);
            return t;
        });
    }

    int getMaxFramePayload() {
        return options.getMaxFramePayload();
    }

    void dispatchCancel(Runnable task) {
        try {
            callExecutor.execute(task);
        } catch (RejectedExecutionException rejected) {
            ForkJoinPool.commonPool().execute(task);
        }
    }

    public IpcServer register(String path, boolean requestStream, boolean responseStream, IpcHandler handler) {
        Objects.requireNonNull(path, "path");
        Objects.requireNonNull(handler, "handler");
        methods.put(path, new RegisteredMethod(path, requestStream, responseStream, handler));
        return this;
    }

    public synchronized String listen(String endpoint) throws FfiError {
        if (stopped.get() || draining.get()) {
            throw new FfiError("Server is stopped", 0, 14);
        }
        if (this.listener != null) {
            throw new FfiError("Server is already listening", 0, 9);
        }
        IpcEndpoint.Listener bound = IpcEndpoint.bindListener(endpoint);
        this.listener = bound;
        if (stopped.get() || draining.get()) {
            this.listener = null;
            bound.close();
            throw new FfiError("Server is stopped", 0, 14);
        }
        Thread t = new Thread(() -> acceptLoop(bound), "synurang-ipc-accept-" + THREAD_SEQ.incrementAndGet());
        t.setDaemon(true);
        this.acceptThread = t;
        t.start();
        return bound.getLocalEndpoint();
    }

    private void acceptLoop(IpcEndpoint.Listener bound) {
        try {
            while (!draining.get() && !stopped.get()) {
                final IpcEndpoint.StreamConnection conn;
                try {
                    conn = bound.accept();
                } catch (IOException e) {
                    break;
                }
                if (draining.get() || stopped.get() || !connectionPermits.tryAcquire()) {
                    IpcEndpoint.closeQuietly(conn.closer);
                    continue;
                }
                try {
                    Thread worker = new Thread(
                            () -> serveStreamsInternal(conn.in, conn.out, conn.closer, true),
                            "synurang-ipc-conn-" + THREAD_SEQ.incrementAndGet());
                    worker.setDaemon(true);
                    worker.start();
                } catch (Throwable t) {
                    connectionPermits.release();
                    IpcEndpoint.closeQuietly(conn.closer);
                }
            }
        } finally {
            bound.close();
        }
    }

    public void serveStreams(InputStream in, OutputStream out, Closeable closer) {
        Objects.requireNonNull(in, "in");
        Objects.requireNonNull(out, "out");
        if (!connectionPermits.tryAcquire()) {
            IpcEndpoint.closeQuietly(closer);
            return;
        }
        serveStreamsInternal(in, out, closer, true);
    }

    private void serveStreamsInternal(InputStream in, OutputStream out, Closeable closer, boolean releasePermit) {
        ScheduledFuture<?> hsTimer = null;
        boolean trackedPending = false;
        try {
            if (stopped.get() || draining.get()) {
                IpcEndpoint.closeQuietly(closer);
                return;
            }
            if (closer != null) {
                pendingStreams.add(closer);
                trackedPending = true;
                if (stopped.get() || draining.get()) {
                    IpcEndpoint.closeQuietly(closer);
                    return;
                }
            }

            Duration hsTimeout = options.getHandshakeTimeout();
            long hsTimeoutMs = IpcWire.durationToPositiveMillis(hsTimeout);
            if (hsTimeout != null && hsTimeoutMs <= 0L) {
                // Duration.ZERO means immediate timeout, not infinite.
                IpcEndpoint.closeQuietly(closer);
                return;
            }
            if (hsTimeoutMs > 0L) {
                try {
                    hsTimer = timerExecutor.schedule(
                            () -> IpcEndpoint.closeQuietly(closer),
                            hsTimeoutMs,
                            TimeUnit.MILLISECONDS);
                } catch (RejectedExecutionException rejected) {
                    IpcEndpoint.closeQuietly(closer);
                    return;
                }
            }

            InputStream bufferedIn = (in instanceof BufferedInputStream)
                    ? in
                    : new BufferedInputStream(in, IpcWire.IO_BUFFER_SIZE);
            OutputStream bufferedOut = (out instanceof BufferedOutputStream)
                    ? out
                    : new BufferedOutputStream(out, IpcWire.IO_BUFFER_SIZE);
            IpcWire.FrameReader reader = new IpcWire.FrameReader(bufferedIn);

            int handshakeLimit = Math.min(IpcWire.MAX_HANDSHAKE_PAYLOAD, options.getMaxFramePayload());
            final IpcWire.Frame helloFrame;
            try {
                helloFrame = reader.readFrame(handshakeLimit);
            } catch (FfiError e) {
                IpcEndpoint.closeQuietly(closer);
                return;
            }
            if (hsTimer != null) {
                hsTimer.cancel(false);
                hsTimer = null;
            }
            if (helloFrame == null || helloFrame.callId != 0 || helloFrame.kind != IpcWire.KIND_HELLO) {
                IpcEndpoint.closeQuietly(closer);
                return;
            }

            final IpcWire.HelloPayload hello;
            try {
                hello = IpcWire.decodeHello(helloFrame.payload);
            } catch (FfiError e) {
                IpcEndpoint.closeQuietly(closer);
                return;
            }

            IpcServerOptions.HandshakeDecision decision;
            if (hello.version != IpcWire.PROTOCOL_VERSION) {
                decision = IpcServerOptions.HandshakeDecision.reject(
                        1,
                        "Unsupported SIPC version " + hello.version);
            } else if (options.getHandshakeHandler() != null) {
                try {
                    decision = options.getHandshakeHandler().onHandshake(
                            new IpcServerOptions.HandshakeInfo(hello.version, hello.flags, hello.metadata));
                    if (decision == null) {
                        decision = IpcServerOptions.HandshakeDecision.accept();
                    }
                } catch (Throwable e) {
                    decision = IpcServerOptions.HandshakeDecision.reject(1, e.getMessage());
                }
            } else {
                decision = IpcServerOptions.HandshakeDecision.accept();
            }

            try {
                byte[] ack = IpcWire.encodeHelloAckFrame(
                        decision.getStatus(),
                        decision.getMessage(),
                        decision.getMetadata(),
                        handshakeLimit);
                bufferedOut.write(ack);
                bufferedOut.flush();
            } catch (Throwable e) {
                IpcEndpoint.closeQuietly(closer);
                return;
            }
            if (decision.getStatus() != 0) {
                IpcEndpoint.closeQuietly(closer);
                return;
            }

            Connection conn = new Connection(this, reader, bufferedOut, closer);
            connections.add(conn);
            if (trackedPending) {
                pendingStreams.remove(closer);
                trackedPending = false;
            }
            if (stopped.get()) {
                connections.remove(conn);
                conn.forceClose("Server stopped");
                return;
            }
            conn.startWriter();
            if (draining.get()) {
                conn.sendGoAwayDrain();
            }
            try {
                conn.run();
            } finally {
                connections.remove(conn);
            }
        } finally {
            if (hsTimer != null) {
                hsTimer.cancel(false);
            }
            if (trackedPending) {
                pendingStreams.remove(closer);
            }
            if (releasePermit) {
                connectionPermits.release();
            }
        }
    }

    public void serveChild() throws FfiError {
        String env = System.getenv(IpcWire.ENV_VAR_IPC);
        IpcEndpoint.ParsedEndpoint ep = IpcEndpoint.parseChildEndpoint(env);
        if (ep.kind == IpcEndpoint.EndpointKind.FD) {
            if (!NativeLibLoader.tryLoad()) {
                throw new FfiError("Native JNI library is required for fd: IPC endpoints", 0, 12);
            }
            SocketPairSocket sock = new SocketPairSocket(ep.fd);
            try {
                serveStreams(sock.getInputStream(), sock.getOutputStream(), sock);
            } catch (IOException e) {
                IpcEndpoint.closeQuietly(sock);
                throw new FfiError("Failed to open inherited fd streams: " + e.getMessage(), 0, 14);
            }
        } else {
            IpcEndpoint.StreamConnection conn = IpcEndpoint.dial(ep);
            serveStreams(conn.in, conn.out, conn.closer);
        }
    }

    private void closePendingStreams() {
        for (Closeable pending : new ArrayList<>(pendingStreams)) {
            pendingStreams.remove(pending);
            IpcEndpoint.closeQuietly(pending);
        }
    }

    public void gracefulStop(Duration timeout) {
        if (stopped.get()) {
            return;
        }
        draining.set(true);
        IpcEndpoint.Listener bound = this.listener;
        if (bound != null) {
            bound.close();
        }
        closePendingStreams();
        for (Connection conn : new ArrayList<>(connections)) {
            conn.sendGoAwayDrain();
        }
        boolean hasDeadline = timeout != null;
        long deadline = 0L;
        if (hasDeadline) {
            long nanos;
            if (timeout.isNegative() || timeout.isZero()) {
                nanos = 0L;
            } else {
                try {
                    nanos = Math.min(timeout.toNanos(), Long.MAX_VALUE / 2L);
                } catch (ArithmeticException overflow) {
                    nanos = Long.MAX_VALUE / 2L;
                }
            }
            deadline = System.nanoTime() + nanos;
        }
        while (!connections.isEmpty()) {
            if (hasDeadline && (deadline - System.nanoTime()) <= 0L) {
                stop();
                return;
            }
            try {
                Thread.sleep(10);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                stop();
                return;
            }
        }
        stopped.set(true);
        closePendingStreams();
        finishExecutors();
    }

    public void stop() {
        if (!stopped.compareAndSet(false, true)) {
            return;
        }
        draining.set(true);
        IpcEndpoint.Listener bound = this.listener;
        if (bound != null) {
            bound.close();
        }
        closePendingStreams();
        for (Connection conn : new ArrayList<>(connections)) {
            conn.forceClose("Server forced shutdown");
        }
        finishExecutors();
    }

    private void finishExecutors() {
        callExecutor.shutdownNow();
        timerExecutor.shutdownNow();
    }

    @Override
    public void close() {
        stop();
    }

    private static final class RegisteredMethod {
        final String path;
        final boolean requestStream;
        final boolean responseStream;
        final IpcHandler handler;

        RegisteredMethod(String path, boolean requestStream, boolean responseStream, IpcHandler handler) {
            this.path = path;
            this.requestStream = requestStream;
            this.responseStream = responseStream;
            this.handler = handler;
        }
    }

    private static int clampWireTerminalCode(int code) {
        if (code == 0) {
            return 0;
        }
        return (code >= 1 && code <= 16) ? code : 2;
    }

    private static int normalizeHandlerErrorCode(int grpcCode, int zeroFallback) {
        if (grpcCode == 0) {
            return zeroFallback;
        }
        return (grpcCode >= 1 && grpcCode <= 16) ? grpcCode : 2;
    }

    final class Connection {
        final IpcServer server;
        private final IpcWire.FrameReader frameReader;
        private final OutputStream out;
        private final Closeable closer;
        private final LinkedBlockingQueue<byte[]> writeQueue = new LinkedBlockingQueue<>();
        private final ConcurrentHashMap<Integer, IpcServerCall> activeCalls = new ConcurrentHashMap<>();
        private final AtomicBoolean closed = new AtomicBoolean();
        private final AtomicBoolean drainingConn = new AtomicBoolean();
        private final Thread writerThread;

        Connection(IpcServer server, IpcWire.FrameReader frameReader, OutputStream out, Closeable closer) {
            this.server = server;
            this.frameReader = frameReader;
            this.out = out;
            this.closer = closer;
            this.writerThread = new Thread(this::writeLoop, "synurang-ipc-srv-writer-" + THREAD_SEQ.incrementAndGet());
            this.writerThread.setDaemon(true);
        }

        void startWriter() {
            writerThread.start();
        }

        void run() {
            try {
                while (!closed.get()) {
                    IpcWire.Frame frame = frameReader.readFrame(server.options.getMaxFramePayload());
                    if (frame == null) {
                        break;
                    }
                    switch (frame.kind) {
                        case IpcWire.KIND_OPEN:
                            handleOpen(frame.callId, frame.payload);
                            break;
                        case IpcWire.KIND_MESSAGE: {
                            IpcServerCall call = activeCalls.get(frame.callId);
                            if (call != null) {
                                call.onInboundMessage(frame.payload);
                            }
                            break;
                        }
                        case IpcWire.KIND_HALF_CLOSE: {
                            IpcServerCall call = activeCalls.get(frame.callId);
                            if (call != null) {
                                call.onInboundHalfClose();
                            }
                            break;
                        }
                        case IpcWire.KIND_CANCEL: {
                            IpcServerCall call = activeCalls.get(frame.callId);
                            if (call != null) {
                                int code = IpcWire.decodeCancel(frame.payload);
                                call.recordCancel(new FfiError(
                                        code == 4 ? "Deadline exceeded" : "Call cancelled",
                                        0,
                                        code));
                            }
                            break;
                        }
                        case IpcWire.KIND_GOAWAY: {
                            if (frame.callId != 0) {
                                forceClose("GOAWAY frame must use call_id 0");
                                break;
                            }
                            IpcWire.GoAwayPayload goAway = IpcWire.decodeGoAway(frame.payload);
                            if (goAway.reason == IpcWire.GOAWAY_DRAIN) {
                                drainingConn.set(true);
                                maybeFinishDrain();
                            } else {
                                forceClose(goAway.message.isEmpty() ? "Client forced shutdown" : goAway.message);
                            }
                            break;
                        }
                        default:
                            break;
                    }
                }
            } catch (Throwable ignored) {
                // Close connection and abort active calls below.
            } finally {
                boolean cleanDrain = drainingConn.get() && activeCalls.isEmpty();
                abortActiveCalls(new FfiError("Connection closed", 0, 14));
                if (cleanDrain) {
                    closeAndFlush();
                } else {
                    forceClose("Connection closed");
                }
            }
        }

        private void handleOpen(int callId, byte[] payload) {
            if (callId == 0) {
                return;
            }
            if (drainingConn.get() || server.draining.get() || server.stopped.get()) {
                sendTerminalRaw(callId, 14, FfiError.encodePayload(0, "Server is draining", 14), Collections.<IpcMetadataEntry>emptyList());
                return;
            }
            final IpcWire.OpenPayload open;
            try {
                open = IpcWire.decodeOpen(payload);
            } catch (FfiError e) {
                sendTerminalRaw(callId, 3, FfiError.encodePayload(0, e.getMessage(), 3), Collections.<IpcMetadataEntry>emptyList());
                return;
            }
            if (activeCalls.containsKey(callId)) {
                sendTerminalRaw(callId, 3, FfiError.encodePayload(0, "Duplicate call_id", 3), Collections.<IpcMetadataEntry>emptyList());
                return;
            }
            RegisteredMethod method = server.methods.get(open.path);
            if (method == null) {
                sendTerminalRaw(callId, 12, FfiError.encodePayload(0, "Unknown RPC method", 12), Collections.<IpcMetadataEntry>emptyList());
                return;
            }
            if (open.hasShape && (open.requestStream != method.requestStream || open.responseStream != method.responseStream)) {
                sendTerminalRaw(callId, 3, FfiError.encodePayload(0, "RPC cardinality does not match the service", 3), Collections.<IpcMetadataEntry>emptyList());
                return;
            }
            if (open.hasTimeout && open.timeoutMs == 0L) {
                sendTerminalRaw(callId, 4, FfiError.encodePayload(0, "Deadline exceeded", 4), Collections.<IpcMetadataEntry>emptyList());
                return;
            }
            if (!server.callPermits.tryAcquire()) {
                sendTerminalRaw(callId, 8, FfiError.encodePayload(0, "Max concurrent calls exceeded", 8), Collections.<IpcMetadataEntry>emptyList());
                return;
            }

            IpcServerCall call = new IpcServerCall(
                    this,
                    callId,
                    open.path,
                    method.requestStream,
                    method.responseStream,
                    open.metadata);
            if (activeCalls.putIfAbsent(callId, call) != null) {
                server.callPermits.release();
                sendTerminalRaw(callId, 3, FfiError.encodePayload(0, "Duplicate call_id", 3), Collections.<IpcMetadataEntry>emptyList());
                return;
            }

            ScheduledFuture<?> deadline = null;
            try {
                if (open.hasTimeout && open.timeoutMs > 0L) {
                    deadline = server.timerExecutor.schedule(
                            () -> call.recordCancel(new FfiError("Deadline exceeded", 0, 4)),
                            open.timeoutMs,
                            TimeUnit.MILLISECONDS);
                }
                final ScheduledFuture<?> activeDeadline = deadline;
                server.callExecutor.execute(() -> executeCall(callId, call, method, activeDeadline));
            } catch (RejectedExecutionException rejected) {
                if (deadline != null) {
                    deadline.cancel(false);
                }
                call.markClosed();
                activeCalls.remove(callId, call);
                server.callPermits.release();
                int rejCode = (server.stopped.get() || server.draining.get()) ? 14 : 8;
                String rejMsg = rejCode == 14 ? "Server is shutting down" : "Max concurrent calls exceeded";
                sendTerminalRaw(callId, rejCode, FfiError.encodePayload(0, rejMsg, rejCode), Collections.<IpcMetadataEntry>emptyList());
                maybeFinishDrain();
            }
        }

        private void executeCall(
                int callId,
                IpcServerCall call,
                RegisteredMethod method,
                ScheduledFuture<?> deadline) {
            int code = 0;
            byte[] details = new byte[0];
            try {
                method.handler.handle(call);
                FfiError cancelErr = call.getCancelError();
                if (cancelErr != null) {
                    code = normalizeHandlerErrorCode(cancelErr.getGrpcCode(), 1);
                    details = errorDetails(cancelErr, code);
                } else if (!method.responseStream && call.getSentCount() != 1) {
                    code = 13;
                    details = FfiError.encodePayload(0, "Non-streaming RPC must send exactly one response", 13);
                }
            } catch (Throwable t) {
                FfiError cancelErr = call.getCancelError();
                if (cancelErr != null) {
                    code = normalizeHandlerErrorCode(cancelErr.getGrpcCode(), 1);
                    details = errorDetails(cancelErr, code);
                } else if (t instanceof FfiError) {
                    FfiError ffi = (FfiError) t;
                    code = normalizeHandlerErrorCode(ffi.getGrpcCode(), 13);
                    details = errorDetails(ffi, code);
                } else {
                    code = 13;
                    String msg = t.getMessage() != null ? t.getMessage() : t.getClass().getSimpleName();
                    details = FfiError.encodePayload(0, msg, 13);
                }
            } finally {
                if (deadline != null) {
                    deadline.cancel(false);
                }
                call.markClosed();
                sendTerminalRaw(callId, code, details, call.getTrailers());
                activeCalls.remove(callId, call);
                server.callPermits.release();
                maybeFinishDrain();
            }
        }

        private byte[] errorDetails(FfiError err, int grpcCode) {
            byte[] existing = err.getPayload();
            if (existing != null && existing.length > 0) {
                return existing;
            }
            return FfiError.encodePayload(err.getCode(), err.getMessage(), grpcCode);
        }

        boolean enqueueFrame(byte[] frame) {
            if (closed.get()) {
                return false;
            }
            writeQueue.offer(frame);
            return !closed.get();
        }

        private void sendTerminalRaw(int callId, int code, byte[] details, List<IpcMetadataEntry> trailers) {
            int wireCode = clampWireTerminalCode(code);
            int maxPayload = server.options.getMaxFramePayload();
            try {
                byte[] frame = IpcWire.encodeTerminalFrame(callId, wireCode, details, trailers, maxPayload);
                enqueueFrame(frame);
            } catch (FfiError e) {
                byte[] fallbackDetails = FfiError.encodePayload(0, "Terminal frame exceeded maxFramePayload", 13);
                try {
                    byte[] fallback = IpcWire.encodeTerminalFrame(
                            callId,
                            13,
                            fallbackDetails,
                            Collections.<IpcMetadataEntry>emptyList(),
                            maxPayload);
                    enqueueFrame(fallback);
                } catch (FfiError ignored) {
                    try {
                        byte[] bare = IpcWire.encodeTerminalFrame(
                                callId,
                                13,
                                new byte[0],
                                Collections.<IpcMetadataEntry>emptyList(),
                                maxPayload);
                        enqueueFrame(bare);
                    } catch (FfiError ignored2) {}
                }
            }
        }

        void sendGoAwayDrain() {
            if (!drainingConn.compareAndSet(false, true)) {
                return;
            }
            try {
                byte[] frame = IpcWire.encodeGoAwayFrame(
                        IpcWire.GOAWAY_DRAIN,
                        "Server is draining",
                        server.options.getMaxFramePayload());
                enqueueFrame(frame);
            } catch (FfiError ignored) {}
            maybeFinishDrain();
        }

        private void maybeFinishDrain() {
            if (drainingConn.get() && activeCalls.isEmpty()) {
                closeAndFlush();
            }
        }

        void forceClose(String message) {
            drainingConn.set(true);
            if (!closed.compareAndSet(false, true)) {
                return;
            }
            abortActiveCalls(new FfiError(message, 0, 14));
            writeQueue.offer(WRITE_POISON);
            writerThread.interrupt();
            IpcEndpoint.closeQuietly(closer);
        }

        private void abortActiveCalls(FfiError error) {
            List<IpcServerCall> snapshot = new ArrayList<>(activeCalls.values());
            for (IpcServerCall call : snapshot) {
                call.recordCancel(error);
            }
        }

        private void closeAndFlush() {
            if (!closed.compareAndSet(false, true)) {
                return;
            }
            writeQueue.offer(WRITE_POISON);
            if (Thread.currentThread() != writerThread) {
                try {
                    writerThread.join(1000);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                }
            }
            IpcEndpoint.closeQuietly(closer);
        }

        private void writeLoop() {
            try {
                while (true) {
                    byte[] frame = writeQueue.take();
                    if (frame == WRITE_POISON) {
                        break;
                    }
                    int batchFrames = 0;
                    int batchBytes = 0;
                    boolean sawPoison = false;
                    while (true) {
                        out.write(frame);
                        batchFrames++;
                        batchBytes += frame.length;
                        if (batchFrames >= IpcWire.WRITE_BATCH_MAX_FRAMES
                                || batchBytes >= IpcWire.WRITE_BATCH_MAX_BYTES) {
                            break;
                        }
                        byte[] next = writeQueue.poll();
                        if (next == null) {
                            break;
                        }
                        if (next == WRITE_POISON) {
                            sawPoison = true;
                            break;
                        }
                        frame = next;
                    }
                    out.flush();
                    if (sawPoison) {
                        break;
                    }
                }
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            } catch (Throwable t) {
                abortActiveCalls(new FfiError("IPC write error: " + t.getMessage(), 0, 14));
            } finally {
                closed.set(true);
                IpcEndpoint.closeQuietly(closer);
            }
        }
    }
}
