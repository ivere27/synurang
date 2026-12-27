package io.github.ivere27.synurang;

import java.util.ArrayDeque;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;

/**
 * Asynchronous SIPC v1 call handle implementing {@link CallHandle}.
 */
public final class IpcCall implements CallHandle {
    private static final byte[] EMPTY = new byte[0];

    private final IpcClient client;
    private final int callId;
    private final Object lock = new Object();
    private final ArrayDeque<Event> inbound = new ArrayDeque<>();
    private final CompletableFuture<Void> status = new CompletableFuture<>();
    private volatile List<IpcMetadataEntry> trailers = Collections.emptyList();
    private CompletableFuture<byte[]> receiver;
    private boolean requestClosed;
    private boolean halfClosed;
    private boolean terminalReceived;
    private boolean finished;
    private Throwable terminalError;
    private ScheduledFuture<?> deadlineTask;

    IpcCall(IpcClient client, int callId) {
        this.client = client;
        this.callId = callId;
        status.whenComplete((v, err) -> {
            if (status.isCancelled()) {
                cancel();
            }
        });
    }

    static IpcCall failed(IpcClient client, FfiError error) {
        IpcCall call = new IpcCall(client, 0);
        call.failLocal(error, false);
        return call;
    }

    int getCallId() {
        return callId;
    }

    boolean isRequestSideEnded() {
        synchronized (lock) {
            return finished || requestClosed || halfClosed || terminalReceived;
        }
    }

    void armDeadline(long timeoutMs) {
        if (timeoutMs == IpcWire.NO_DEADLINE_TIMEOUT_MS || timeoutMs <= 0L) {
            return;
        }
        ScheduledFuture<?> task = client.schedule(
                () -> cancel(4),
                timeoutMs,
                TimeUnit.MILLISECONDS);
        synchronized (lock) {
            if (finished || terminalReceived) {
                if (task != null) task.cancel(false);
            } else {
                deadlineTask = task;
            }
        }
    }

    @Override
    public CompletableFuture<Void> status() {
        return status;
    }

    @Override
    public List<IpcMetadataEntry> trailers() {
        return trailers;
    }

    @Override
    public CompletableFuture<Void> send(byte[] bytes) {
        CompletableFuture<Void> out = cancellable();
        final byte[] frame;
        try {
            frame = IpcWire.encodeMessageFrame(callId, bytes == null ? EMPTY : bytes, client.getMaxFramePayload());
        } catch (FfiError e) {
            client.complete(out, null, e);
            return out;
        }

        final boolean reserved;
        try {
            reserved = client.reserveWriteBudget(frame.length, this);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            client.complete(out, null, new FfiError("Interrupted while sending IPC frame", 0, 1));
            return out;
        }

        Throwable sendError = null;
        boolean releaseBudget = false;
        synchronized (lock) {
            if (finished) {
                releaseBudget = reserved;
                sendError = terminalError != null
                        ? terminalError
                        : new FfiError("Request side is closed", 0, 9);
            } else if (requestClosed || terminalReceived) {
                releaseBudget = reserved;
                sendError = new RequestClosedException();
            } else if (halfClosed) {
                releaseBudget = reserved;
                sendError = new FfiError("Request side is closed", 0, 9);
            } else if (!reserved) {
                sendError = new FfiError("IPC client is closed", 0, 14);
            } else if (!client.enqueueReservedFrame(frame)) {
                releaseBudget = true;
                sendError = new FfiError("IPC client is closed", 0, 14);
            }
        }
        if (releaseBudget) {
            client.releaseWriteBudget(frame.length);
        }
        client.complete(out, null, sendError);
        return out;
    }

    @Override
    public CompletableFuture<Void> halfClose() {
        CompletableFuture<Void> out = cancellable();
        final byte[] frame;
        try {
            frame = IpcWire.encodeHalfCloseFrame(callId, client.getMaxFramePayload());
        } catch (FfiError e) {
            client.complete(out, null, e);
            return out;
        }
        Throwable halfCloseError = null;
        boolean transitioned = false;
        synchronized (lock) {
            if (finished) {
                halfCloseError = terminalError;
            } else if (!halfClosed && !requestClosed && !terminalReceived) {
                halfClosed = true;
                transitioned = true;
                if (!client.enqueueControlFrame(frame)) {
                    halfCloseError = new FfiError("IPC client is closed", 0, 14);
                }
            }
        }
        if (transitioned) {
            client.wakeWriteWaiters();
        }
        client.complete(out, null, halfCloseError);
        return out;
    }

    @Override
    public CompletableFuture<byte[]> receive() {
        CompletableFuture<byte[]> out = cancellable();
        Event immediate = null;
        CompletableFuture<Void> statusToComplete = null;
        Throwable terminalToDeliver = null;
        boolean finishNow = false;
        synchronized (lock) {
            if (!inbound.isEmpty()) {
                immediate = inbound.removeFirst();
                if (immediate.isTerminal) {
                    if (!finished) {
                        finished = true;
                        terminalError = immediate.error;
                        if (deadlineTask != null) {
                            deadlineTask.cancel(false);
                            deadlineTask = null;
                        }
                        statusToComplete = status;
                        terminalToDeliver = immediate.error;
                        finishNow = true;
                    }
                }
            } else if (finished) {
                client.complete(out, null, terminalError);
                return out;
            } else if (receiver != null) {
                client.complete(out, null, new IllegalStateException("Only one receive may be pending"));
                return out;
            } else {
                receiver = out;
                return out;
            }
        }
        if (finishNow) {
            client.removeCall(callId, this);
            client.complete(out, null, terminalToDeliver);
            client.complete(statusToComplete, null, terminalToDeliver);
        } else {
            client.complete(out, immediate.data, null);
        }
        return out;
    }

    @Override
    public CompletableFuture<byte[]> result() {
        CompletableFuture<byte[]> out = receive().thenCompose(first -> {
            if (first == null) {
                CompletableFuture<byte[]> missing = new CompletableFuture<>();
                missing.completeExceptionally(new FfiError("Missing unary response", 0, 13));
                return missing;
            }
            return receive().thenApply(second -> {
                if (second != null) {
                    throw new CompletionException(new FfiError("Multiple unary responses", 0, 13));
                }
                return first;
            });
        });
        out.whenComplete((value, error) -> {
            if (error != null) {
                close();
            }
        });
        return out;
    }

    @Override
    public void cancel() {
        cancel(1);
    }

    @Override
    public void cancel(int code) {
        if (code < 1 || code > 16) {
            throw new IllegalArgumentException("Status must be 1..16");
        }
        FfiError err = new FfiError(code == 4 ? "Deadline exceeded" : "Call cancelled", 0, code);
        failLocal(err, true);
    }

    @Override
    public void close() {
        cancel(1);
    }

    void onMessage(byte[] data) {
        CompletableFuture<byte[]> pending = null;
        synchronized (lock) {
            if (finished || terminalReceived) {
                return;
            }
            if (receiver != null) {
                pending = receiver;
                receiver = null;
            } else {
                inbound.addLast(Event.message(data));
                return;
            }
        }
        client.complete(pending, data, null);
    }

    void onTerminal(int code, byte[] details, List<IpcMetadataEntry> trailers) {
        FfiError error = code == 0 ? null : IpcWire.decodeTerminalError(code, details);
        CompletableFuture<byte[]> pending = null;
        boolean finishNow = false;
        synchronized (lock) {
            if (finished || terminalReceived) {
                return;
            }
            terminalReceived = true;
            this.trailers = trailers == null ? Collections.<IpcMetadataEntry>emptyList() : trailers;
            this.requestClosed = true;
            if (deadlineTask != null) {
                deadlineTask.cancel(false);
                deadlineTask = null;
            }
            if (receiver != null) {
                pending = receiver;
                receiver = null;
                finished = true;
                terminalError = error;
                finishNow = true;
            } else if (inbound.isEmpty()) {
                finished = true;
                terminalError = error;
                finishNow = true;
            } else {
                inbound.addLast(Event.terminal(error));
            }
        }
        client.removeCall(callId, this);
        client.wakeWriteWaiters();
        if (finishNow) {
            if (pending != null) {
                client.complete(pending, null, error);
            }
            client.complete(status, null, error);
        }
    }

    void onTransportError(FfiError error) {
        failLocal(error, false);
    }

    private void failLocal(FfiError error, boolean sendCancel) {
        CompletableFuture<byte[]> pending;
        synchronized (lock) {
            if (finished) {
                return;
            }
            finished = true;
            boolean shouldSend = sendCancel && !requestClosed && !terminalReceived && callId != 0;
            requestClosed = true;
            terminalError = error;
            inbound.clear();
            if (deadlineTask != null) {
                deadlineTask.cancel(false);
                deadlineTask = null;
            }
            pending = receiver;
            receiver = null;
            if (shouldSend) {
                try {
                    byte[] frame = IpcWire.encodeCancelFrame(callId, error.getGrpcCode(), client.getMaxFramePayload());
                    client.enqueueControlFrame(frame);
                } catch (FfiError ignored) {}
            }
        }
        if (callId != 0) {
            client.removeCall(callId, this);
        }
        client.wakeWriteWaiters();
        if (pending != null) {
            client.complete(pending, null, error);
        }
        client.complete(status, null, error);
    }

    private <T> CompletableFuture<T> cancellable() {
        CompletableFuture<T> future = new CompletableFuture<>();
        future.whenComplete((value, error) -> {
            if (future.isCancelled()) {
                cancel();
            }
        });
        return future;
    }

    private static final class Event {
        final boolean isTerminal;
        final byte[] data;
        final FfiError error;

        private Event(boolean isTerminal, byte[] data, FfiError error) {
            this.isTerminal = isTerminal;
            this.data = data;
            this.error = error;
        }

        static Event message(byte[] data) {
            return new Event(false, data == null ? EMPTY : data, null);
        }

        static Event terminal(FfiError error) {
            return new Event(true, null, error);
        }
    }
}
