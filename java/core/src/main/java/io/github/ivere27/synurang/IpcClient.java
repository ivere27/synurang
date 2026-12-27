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
import java.util.Locale;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.Executor;
import java.util.concurrent.Executors;
import java.util.concurrent.ForkJoinPool;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Zero-gRPC SIPC v1 client implementing {@link CallTransport}.
 * Pure-Java {@code connect("tcp://..." | "unix://...")} never loads JNI.
 */
public final class IpcClient implements CallTransport {
    private static final WriteItem WRITE_POISON = new WriteItem(new byte[0], false);
    private static final int MAX_CALL_ID_PROBES = 65536;
    private static final int MAX_PENDING_WRITE_FRAMES = 256;
    private static final long MIN_WRITE_BUDGET_BYTES = 4L * 1024 * 1024;
    private static final AtomicInteger THREAD_SEQ = new AtomicInteger();

    private final IpcWire.FrameReader frameReader;
    private final OutputStream out;
    private final Closeable closer;
    private final int maxFramePayload;
    private final long maxPendingWriteBytes;
    private final Executor completions;
    private final List<IpcMetadataEntry> helloMetadata;
    private final ConcurrentHashMap<Integer, IpcCall> activeCalls = new ConcurrentHashMap<>();
    private final LinkedBlockingQueue<WriteItem> writeQueue = new LinkedBlockingQueue<>();
    private final Object writeBudgetLock = new Object();
    private int pendingDataFrames;
    private long pendingDataBytes;
    private final ScheduledExecutorService scheduler;
    private final CompletableFuture<Void> closedFuture = new CompletableFuture<>();
    private final AtomicBoolean closed = new AtomicBoolean();
    private volatile boolean draining;
    private int nextCallId = 1;
    private final Object idLock = new Object();
    private final Thread readerThread;
    private final Thread writerThread;

    private IpcClient(
            IpcWire.FrameReader frameReader,
            OutputStream out,
            Closeable closer,
            IpcClientOptions options,
            List<IpcMetadataEntry> helloMetadata) {
        this.frameReader = frameReader;
        this.out = out;
        this.closer = closer;
        this.maxFramePayload = options.getMaxFramePayload();
        this.maxPendingWriteBytes = Math.max(MIN_WRITE_BUDGET_BYTES, (long) this.maxFramePayload);
        this.completions = options.getCompletions();
        this.helloMetadata = helloMetadata == null
                ? Collections.<IpcMetadataEntry>emptyList()
                : helloMetadata;
        int seq = THREAD_SEQ.incrementAndGet();
        this.scheduler = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread t = new Thread(r, "synurang-ipc-timer-" + seq);
            t.setDaemon(true);
            return t;
        });
        this.writerThread = new Thread(this::writeLoop, "synurang-ipc-writer-" + seq);
        this.writerThread.setDaemon(true);
        this.readerThread = new Thread(this::readLoop, "synurang-ipc-reader-" + seq);
        this.readerThread.setDaemon(true);
        this.writerThread.start();
        this.readerThread.start();
    }

    public static IpcClient connect(String endpoint) throws FfiError {
        return connect(endpoint, IpcClientOptions.DEFAULT);
    }

    public static IpcClient connect(String endpoint, IpcClientOptions options) throws FfiError {
        IpcClientOptions opts = options != null ? options : IpcClientOptions.DEFAULT;
        IpcEndpoint.StreamConnection conn = IpcEndpoint.dial(endpoint, opts.getHandshakeTimeout());
        return fromStreams(conn.in, conn.out, conn.closer, opts);
    }

    public static IpcClient fromStreams(
            InputStream in,
            OutputStream out,
            Closeable closer,
            IpcClientOptions options) throws FfiError {
        Objects.requireNonNull(in, "in");
        Objects.requireNonNull(out, "out");
        IpcClientOptions opts = options != null ? options : IpcClientOptions.DEFAULT;
        InputStream bufferedIn = (in instanceof BufferedInputStream)
                ? in
                : new BufferedInputStream(in, IpcWire.IO_BUFFER_SIZE);
        OutputStream bufferedOut = (out instanceof BufferedOutputStream)
                ? out
                : new BufferedOutputStream(out, IpcWire.IO_BUFFER_SIZE);
        IpcWire.FrameReader reader = new IpcWire.FrameReader(bufferedIn);
        int handshakeLimit = Math.min(IpcWire.MAX_HANDSHAKE_PAYLOAD, opts.getMaxFramePayload());
        try {
            byte[] helloFrame = IpcWire.encodeHelloFrame(0, opts.getHelloMetadata(), handshakeLimit);
            bufferedOut.write(helloFrame);
            bufferedOut.flush();
        } catch (FfiError e) {
            IpcEndpoint.closeQuietly(closer);
            throw e;
        } catch (IOException e) {
            IpcEndpoint.closeQuietly(closer);
            throw new FfiError("Failed to write SIPC HELLO: " + e.getMessage(), 0, 14);
        }

        IpcWire.Frame ackFrame = readHandshakeFrame(reader, closer, opts, handshakeLimit);
        if (ackFrame.callId != 0 || ackFrame.kind != IpcWire.KIND_HELLO_ACK) {
            IpcEndpoint.closeQuietly(closer);
            throw new FfiError("Expected SIPC HELLO_ACK on call_id 0", 0, 13);
        }
        final IpcWire.HelloAckPayload ack;
        try {
            ack = IpcWire.decodeHelloAck(ackFrame.payload);
        } catch (FfiError e) {
            IpcEndpoint.closeQuietly(closer);
            throw e;
        }
        if (ack.version != IpcWire.PROTOCOL_VERSION) {
            IpcEndpoint.closeQuietly(closer);
            throw new FfiError("Unsupported SIPC version: " + ack.version, 0, 13);
        }
        if (ack.status != 0) {
            IpcEndpoint.closeQuietly(closer);
            String msg = ack.message.isEmpty() ? "Handshake rejected" : ack.message;
            throw new FfiError(msg, 0, 7);
        }
        return new IpcClient(reader, bufferedOut, closer, opts, ack.metadata);
    }

    public static IpcProcess spawn(List<String> command) throws FfiError {
        return spawn(command, IpcClientOptions.DEFAULT);
    }

    public static IpcProcess spawn(List<String> command, IpcClientOptions options) throws FfiError {
        if (command == null || command.isEmpty()) {
            throw new IllegalArgumentException("command must not be empty");
        }
        IpcClientOptions opts = options != null ? options : IpcClientOptions.DEFAULT;
        boolean isWindows = System.getProperty("os.name", "").toLowerCase(Locale.ROOT).contains("win");
        boolean customProcessOpts = opts.getWorkingDirectory() != null || !opts.getEnvironment().isEmpty();

        if (!isWindows && !customProcessOpts && NativeLibLoader.tryLoad()) {
            return spawnWithJniSocketpair(command, opts);
        }
        return spawnWithProcessBuilder(command, opts, isWindows);
    }

    private static IpcProcess spawnWithJniSocketpair(List<String> command, IpcClientOptions opts) throws FfiError {
        int[] fds = SynurangJni.nativeSocketpair();
        int parentFd = fds[0];
        int childFd = fds[1];
        String executable = command.get(0);
        String[] args = command.subList(1, command.size()).toArray(new String[0]);
        final int pid;
        try {
            pid = SynurangJni.nativeForkExec(executable, args, childFd);
        } catch (FfiError e) {
            SynurangJni.nativeCloseFd(parentFd);
            SynurangJni.nativeCloseFd(childFd);
            throw e;
        }
        SocketPairSocket socket = new SocketPairSocket(parentFd);
        try {
            IpcClient client = fromStreams(socket.getInputStream(), socket.getOutputStream(), socket, opts);
            return new IpcProcess(client, null, pid, null);
        } catch (Throwable e) {
            IpcEndpoint.closeQuietly(socket);
            try {
                if (SynurangJni.nativeTryWaitPid(pid) == -2) {
                    SynurangJni.nativeKill(pid, 9);
                    SynurangJni.nativeWaitPid(pid);
                }
            } catch (Throwable ignored) {}
            if (e instanceof FfiError) throw (FfiError) e;
            if (e instanceof Error) throw (Error) e;
            throw new FfiError("Failed to initialize spawned child IPC: " + e.getMessage(), 0, 14);
        }
    }

    private static IpcProcess spawnWithProcessBuilder(
            List<String> command,
            IpcClientOptions opts,
            boolean isWindows) throws FfiError {
        long acceptTimeoutMs = IpcWire.durationToPositiveMillis(opts.getHandshakeTimeout());
        if (acceptTimeoutMs <= 0L) {
            throw new FfiError("Timed out waiting for spawned child connection", 0, 4);
        }
        IpcEndpoint.Listener listener = null;
        IpcEndpoint.StreamConnection conn = null;
        Process process = null;
        Thread watcher = null;
        try {
            if (isWindows || !IpcEndpoint.isUnixDomainSupported()) {
                listener = IpcEndpoint.bindTcp("127.0.0.1", 0);
            } else {
                listener = IpcEndpoint.bindTempUnix();
            }

            ProcessBuilder pb = new ProcessBuilder(new ArrayList<>(command));
            if (opts.getWorkingDirectory() != null) {
                pb.directory(opts.getWorkingDirectory());
            }
            Map<String, String> env = pb.environment();
            env.putAll(opts.getEnvironment());
            env.put(IpcWire.ENV_VAR_IPC, listener.getLocalEndpoint());
            pb.redirectOutput(ProcessBuilder.Redirect.INHERIT);
            pb.redirectError(ProcessBuilder.Redirect.INHERIT);

            process = pb.start();
            final Process startedProcess = process;
            final IpcEndpoint.Listener activeListener = listener;
            final AtomicBoolean accepted = new AtomicBoolean();
            final AtomicBoolean childExited = new AtomicBoolean();
            final AtomicBoolean timedOut = new AtomicBoolean();

            watcher = new Thread(() -> {
                try {
                    boolean exited = startedProcess.waitFor(acceptTimeoutMs, TimeUnit.MILLISECONDS);
                    if (exited) {
                        childExited.set(true);
                    } else if (!accepted.get()) {
                        timedOut.set(true);
                    }
                } catch (InterruptedException ignored) {
                    return;
                }
                if (!accepted.get()) {
                    activeListener.close();
                }
            }, "synurang-ipc-spawn-watch");
            watcher.setDaemon(true);
            watcher.start();

            if (!process.isAlive()) {
                throw new FfiError(
                        "Child process exited before connecting (exit=" + process.exitValue() + ")",
                        0,
                        14);
            }

            try {
                conn = listener.accept();
                accepted.set(true);
                watcher.interrupt();
            } catch (IOException e) {
                if (childExited.get() || !process.isAlive()) {
                    String exitSuffix = process.isAlive() ? "" : " (exit=" + process.exitValue() + ")";
                    throw new FfiError("Child process exited before connecting" + exitSuffix, 0, 14);
                }
                if (timedOut.get()) {
                    throw new FfiError("Timed out waiting for spawned child connection", 0, 4);
                }
                throw new FfiError("Failed waiting for spawned child connection: " + e.getMessage(), 0, 14);
            }

            listener.close();
            listener = null;

            IpcClient client = fromStreams(conn.in, conn.out, conn.closer, opts);
            conn = null;
            return new IpcProcess(client, process, -1, null);
        } catch (Throwable t) {
            if (watcher != null) {
                watcher.interrupt();
            }
            cleanupSpawnFailure(listener, conn, process);
            if (t instanceof FfiError) throw (FfiError) t;
            if (t instanceof Error) throw (Error) t;
            throw new FfiError("Failed to spawn child process: " + t.getMessage(), 0, 14);
        }
    }

    private static void cleanupSpawnFailure(
            IpcEndpoint.Listener listener,
            IpcEndpoint.StreamConnection conn,
            Process process) {
        if (listener != null) {
            listener.close();
        }
        if (conn != null) {
            conn.close();
        }
        if (process != null) {
            process.destroyForcibly();
            try {
                process.waitFor(1, TimeUnit.SECONDS);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
    }

    private static IpcWire.Frame readHandshakeFrame(
            IpcWire.FrameReader reader,
            Closeable closer,
            IpcClientOptions opts,
            int maxHandshakePayload) throws FfiError {
        long timeoutMs = IpcWire.durationToPositiveMillis(opts.getHandshakeTimeout());
        if (timeoutMs <= 0L) {
            IpcEndpoint.closeQuietly(closer);
            throw new FfiError("SIPC handshake timed out", 0, 4);
        }
        CompletableFuture<IpcWire.Frame> future = new CompletableFuture<>();
        Thread t = new Thread(() -> {
            try {
                IpcWire.Frame frame = reader.readFrame(maxHandshakePayload);
                if (frame == null) {
                    future.completeExceptionally(new FfiError("EOF waiting for SIPC HELLO_ACK", 0, 14));
                } else {
                    future.complete(frame);
                }
            } catch (Throwable e) {
                future.completeExceptionally(e);
            }
        }, "synurang-ipc-handshake");
        t.setDaemon(true);
        t.start();
        try {
            return future.get(timeoutMs, TimeUnit.MILLISECONDS);
        } catch (TimeoutException e) {
            IpcEndpoint.closeQuietly(closer);
            t.interrupt();
            throw new FfiError("SIPC handshake timed out", 0, 4);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            IpcEndpoint.closeQuietly(closer);
            t.interrupt();
            throw new FfiError("Interrupted during SIPC handshake", 0, 1);
        } catch (ExecutionException e) {
            IpcEndpoint.closeQuietly(closer);
            Throwable cause = e.getCause();
            if (cause instanceof FfiError) throw (FfiError) cause;
            throw new FfiError("SIPC handshake failed: " + cause.getMessage(), 0, 14);
        }
    }

    public boolean isAlive() {
        return !closed.get();
    }

    public boolean isDraining() {
        return draining;
    }

    public List<IpcMetadataEntry> getHelloMetadata() {
        return helloMetadata;
    }

    int getMaxFramePayload() {
        return maxFramePayload;
    }

    @Override
    public boolean supportsMetadata() {
        return true;
    }

    @Override
    public IpcCall open(String method, boolean requestStream, boolean responseStream) {
        return open(method, requestStream, responseStream, null, Collections.<IpcMetadataEntry>emptyList());
    }

    @Override
    public IpcCall open(String method, boolean requestStream, boolean responseStream, Duration timeout) {
        return open(method, requestStream, responseStream, timeout, Collections.<IpcMetadataEntry>emptyList());
    }

    @Override
    public IpcCall open(
            String method,
            boolean requestStream,
            boolean responseStream,
            Duration timeout,
            List<IpcMetadataEntry> metadata) {
        if (method == null || !method.startsWith("/") || method.indexOf('\0') >= 0) {
            throw new IllegalArgumentException("Expected /package.Service/Method");
        }
        long timeoutMs = IpcWire.encodeTimeoutMs(timeout);
        if (closed.get() || draining) {
            return IpcCall.failed(this, new FfiError("IPC connection is closing", 0, 14));
        }
        if (timeoutMs == 0L) {
            return IpcCall.failed(this, new FfiError("Deadline exceeded", 0, 4));
        }

        final int callId;
        try {
            callId = allocateCallId();
        } catch (FfiError e) {
            return IpcCall.failed(this, e);
        }

        final byte[] openFrame;
        try {
            openFrame = IpcWire.encodeOpenFrame(
                    callId,
                    requestStream,
                    responseStream,
                    true,
                    timeoutMs,
                    method,
                    metadata,
                    maxFramePayload);
        } catch (FfiError e) {
            return IpcCall.failed(this, e);
        }

        IpcCall call = new IpcCall(this, callId);
        activeCalls.put(callId, call);
        if (closed.get() || draining) {
            activeCalls.remove(callId, call);
            call.onTransportError(new FfiError("IPC connection is closing", 0, 14));
            return call;
        }
        if (!enqueueControlFrame(openFrame)) {
            activeCalls.remove(callId, call);
            call.onTransportError(new FfiError("IPC client is closed", 0, 14));
            return call;
        }
        call.armDeadline(timeoutMs);
        return call;
    }

    @Override
    public CompletableFuture<byte[]> unary(String method, byte[] request) {
        return unary(method, request, null, Collections.<IpcMetadataEntry>emptyList());
    }

    @Override
    public CompletableFuture<byte[]> unary(String method, byte[] request, Duration timeout) {
        return unary(method, request, timeout, Collections.<IpcMetadataEntry>emptyList());
    }

    @Override
    public CompletableFuture<byte[]> unary(
            String method,
            byte[] request,
            Duration timeout,
            List<IpcMetadataEntry> metadata) {
        IpcCall call = open(method, false, false, timeout, metadata);
        CompletableFuture<byte[]> result = ignoreRequestClosed(call.send(request))
                .thenCompose(ignored -> ignoreRequestClosed(call.halfClose()))
                .thenCompose(ignored -> call.result());
        result.whenComplete((value, error) -> {
            if (error != null) {
                call.close();
            }
        });
        return result;
    }

    private static CompletableFuture<Void> ignoreRequestClosed(CompletableFuture<Void> future) {
        CompletableFuture<Void> out = new CompletableFuture<>();
        future.whenComplete((value, error) -> {
            if (error == null) {
                out.complete(null);
                return;
            }
            Throwable cause = error;
            while (cause instanceof CompletionException && cause.getCause() != null) {
                cause = cause.getCause();
            }
            if (cause instanceof RequestClosedException) {
                out.complete(null);
            } else {
                out.completeExceptionally(cause);
            }
        });
        return out;
    }

    private int allocateCallId() throws FfiError {
        synchronized (idLock) {
            for (int i = 0; i < MAX_CALL_ID_PROBES; i++) {
                int candidate = nextCallId++;
                if (nextCallId == 0) {
                    nextCallId = 1;
                }
                if (candidate == 0) {
                    continue;
                }
                if (!activeCalls.containsKey(candidate)) {
                    return candidate;
                }
            }
            throw new FfiError("IPC call ID space exhausted", 0, 8);
        }
    }

    void removeCall(int callId, IpcCall call) {
        activeCalls.remove(callId, call);
    }

    boolean reserveWriteBudget(int frameBytes, IpcCall call) throws InterruptedException {
        synchronized (writeBudgetLock) {
            while (!closed.get()
                    && !call.isRequestSideEnded()
                    && (pendingDataFrames >= MAX_PENDING_WRITE_FRAMES
                            || (pendingDataFrames > 0 && pendingDataBytes + frameBytes > maxPendingWriteBytes))) {
                writeBudgetLock.wait();
            }
            if (closed.get() || call.isRequestSideEnded()) {
                return false;
            }
            pendingDataFrames++;
            pendingDataBytes += frameBytes;
            return true;
        }
    }

    void releaseWriteBudget(int frameBytes) {
        synchronized (writeBudgetLock) {
            if (pendingDataFrames > 0) {
                pendingDataFrames--;
            }
            pendingDataBytes -= frameBytes;
            if (pendingDataBytes < 0) {
                pendingDataBytes = 0;
            }
            writeBudgetLock.notifyAll();
        }
    }

    void wakeWriteWaiters() {
        synchronized (writeBudgetLock) {
            writeBudgetLock.notifyAll();
        }
    }

    boolean enqueueReservedFrame(byte[] frame) {
        if (closed.get()) {
            return false;
        }
        WriteItem item = new WriteItem(frame, true);
        writeQueue.offer(item);
        if (closed.get()) {
            if (writeQueue.remove(item)) {
                return false;
            }
        }
        return true;
    }

    boolean enqueueControlFrame(byte[] frame) {
        if (closed.get()) {
            return false;
        }
        writeQueue.offer(new WriteItem(frame, false));
        return !closed.get();
    }

    ScheduledFuture<?> schedule(Runnable task, long delay, TimeUnit unit) {
        if (closed.get()) {
            return null;
        }
        try {
            return scheduler.schedule(task, delay, unit);
        } catch (RejectedExecutionException ignored) {
            return null;
        }
    }

    <T> void complete(CompletableFuture<T> future, T value, Throwable error) {
        Runnable task = () -> {
            if (error == null) {
                future.complete(value);
            } else {
                future.completeExceptionally(error);
            }
        };
        try {
            completions.execute(task);
        } catch (RejectedExecutionException rejected) {
            ForkJoinPool.commonPool().execute(task);
        }
    }

    private void writeLoop() {
        try {
            while (true) {
                WriteItem item = writeQueue.take();
                if (item == WRITE_POISON) {
                    break;
                }
                int batchFrames = 0;
                int batchBytes = 0;
                boolean sawPoison = false;
                while (true) {
                    if (item.budgeted) {
                        releaseWriteBudget(item.frame.length);
                    }
                    out.write(item.frame);
                    batchFrames++;
                    batchBytes += item.frame.length;
                    if (batchFrames >= IpcWire.WRITE_BATCH_MAX_FRAMES
                            || batchBytes >= IpcWire.WRITE_BATCH_MAX_BYTES) {
                        break;
                    }
                    WriteItem next = writeQueue.poll();
                    if (next == null) {
                        break;
                    }
                    if (next == WRITE_POISON) {
                        sawPoison = true;
                        break;
                    }
                    item = next;
                }
                out.flush();
                if (sawPoison) {
                    break;
                }
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            shutdown(new FfiError("IPC writer interrupted", 0, 14));
        } catch (Throwable t) {
            shutdown(new FfiError("IPC write error: " + t.getMessage(), 0, 14));
        }
    }

    private void readLoop() {
        FfiError exitError = new FfiError("IPC connection closed", 0, 14);
        try {
            while (!closed.get()) {
                IpcWire.Frame frame = frameReader.readFrame(maxFramePayload);
                if (frame == null) {
                    break;
                }
                if (frame.kind == IpcWire.KIND_GOAWAY) {
                    if (frame.callId != 0) {
                        exitError = new FfiError("GOAWAY frame must use call_id 0", 0, 13);
                        break;
                    }
                    IpcWire.GoAwayPayload goAway = IpcWire.decodeGoAway(frame.payload);
                    if (goAway.reason == IpcWire.GOAWAY_DRAIN) {
                        draining = true;
                        continue;
                    }
                    String msg = goAway.message.isEmpty() ? "Server forced shutdown" : goAway.message;
                    exitError = new FfiError(msg, 0, 14);
                    break;
                }
                IpcCall call = activeCalls.get(frame.callId);
                if (call == null) {
                    continue;
                }
                switch (frame.kind) {
                    case IpcWire.KIND_MESSAGE:
                        call.onMessage(frame.payload);
                        break;
                    case IpcWire.KIND_TERMINAL: {
                        IpcWire.TerminalPayload term = IpcWire.decodeTerminal(frame.payload);
                        call.onTerminal(term.code, term.details, term.trailers);
                        break;
                    }
                    default:
                        break;
                }
            }
        } catch (FfiError e) {
            exitError = e;
        } catch (Throwable t) {
            exitError = new FfiError("IPC read error: " + t.getMessage(), 0, 14);
        } finally {
            shutdown(exitError);
        }
    }

    private void shutdown(FfiError error) {
        if (!closed.compareAndSet(false, true)) {
            return;
        }
        draining = true;
        writeQueue.offer(WRITE_POISON);
        wakeWriteWaiters();
        IpcEndpoint.closeQuietly(closer);
        scheduler.shutdownNow();
        List<IpcCall> calls = new ArrayList<>(activeCalls.values());
        activeCalls.clear();
        for (IpcCall call : calls) {
            call.onTransportError(error);
        }
        closedFuture.complete(null);
    }

    @Override
    public CompletableFuture<Void> closeAsync() {
        shutdown(new FfiError("IPC client closed", 0, 14));
        return closedFuture;
    }

    @Override
    public void close() {
        closeAsync().join();
    }

    private static final class WriteItem {
        final byte[] frame;
        final boolean budgeted;

        WriteItem(byte[] frame, boolean budgeted) {
            this.frame = frame;
            this.budgeted = budgeted;
        }
    }
}
