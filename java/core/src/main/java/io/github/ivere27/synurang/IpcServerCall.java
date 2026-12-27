package io.github.ivere27.synurang;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Objects;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Server-side handle for one active SIPC v1 call.
 */
public final class IpcServerCall {
    private static final byte[] EMPTY = new byte[0];

    private final IpcServer.Connection connection;
    private final int callId;
    private final String path;
    private final boolean requestStream;
    private final boolean responseStream;
    private final List<IpcMetadataEntry> metadata;
    private final Object lock = new Object();
    private final ArrayDeque<byte[]> inbound = new ArrayDeque<>();
    private final List<IpcMetadataEntry> trailers = new CopyOnWriteArrayList<>();
    private final List<Runnable> cancelListeners = new CopyOnWriteArrayList<>();
    private final AtomicBoolean closed = new AtomicBoolean();
    private boolean halfClosed;
    private int recvCount;
    private int sentCount;
    private FfiError cancelError;

    IpcServerCall(
            IpcServer.Connection connection,
            int callId,
            String path,
            boolean requestStream,
            boolean responseStream,
            List<IpcMetadataEntry> metadata) {
        this.connection = connection;
        this.callId = callId;
        this.path = path;
        this.requestStream = requestStream;
        this.responseStream = responseStream;
        this.metadata = metadata == null ? Collections.<IpcMetadataEntry>emptyList() : metadata;
    }

    public String getPath() {
        return path;
    }

    public boolean isRequestStream() {
        return requestStream;
    }

    public boolean isResponseStream() {
        return responseStream;
    }

    public List<IpcMetadataEntry> getMetadata() {
        return metadata;
    }

    public byte[] getMetadataValue(String key) {
        for (IpcMetadataEntry entry : metadata) {
            if (entry.getKey().equals(key)) {
                return entry.getValue();
            }
        }
        return null;
    }

    public String getMetadataText(String key) {
        for (IpcMetadataEntry entry : metadata) {
            if (entry.getKey().equals(key)) {
                return entry.getTextValue();
            }
        }
        return null;
    }

    public void setTrailer(String key, byte[] value) {
        trailers.add(new IpcMetadataEntry(key, value));
    }

    public void setTrailer(String key, String value) {
        trailers.add(IpcMetadataEntry.of(key, value));
    }

    public List<IpcMetadataEntry> getTrailers() {
        return Collections.unmodifiableList(new ArrayList<>(trailers));
    }

    public boolean isCancelled() {
        synchronized (lock) {
            return cancelError != null;
        }
    }

    public FfiError getCancelError() {
        synchronized (lock) {
            return cancelError;
        }
    }

    public void onCancel(Runnable listener) {
        Objects.requireNonNull(listener, "listener");
        boolean runNow;
        synchronized (lock) {
            runNow = cancelError != null;
            if (!runNow) {
                cancelListeners.add(listener);
            }
        }
        if (runNow) {
            connection.server.dispatchCancel(() -> runCancelListener(listener));
        }
    }

    public boolean waitCancelled(long timeoutMillis) throws InterruptedException {
        long deadline = 0L;
        if (timeoutMillis >= 0L) {
            long timeoutNanos;
            if (timeoutMillis > (Long.MAX_VALUE / 2L) / 1_000_000L) {
                timeoutNanos = Long.MAX_VALUE / 2L;
            } else {
                timeoutNanos = timeoutMillis * 1_000_000L;
            }
            deadline = System.nanoTime() + timeoutNanos;
        }
        synchronized (lock) {
            while (cancelError == null) {
                if (closed.get()) {
                    return false;
                }
                if (timeoutMillis < 0L) {
                    lock.wait();
                } else {
                    long remNanos = deadline - System.nanoTime();
                    if (remNanos <= 0L) {
                        return false;
                    }
                    lock.wait(remNanos / 1_000_000L, (int) (remNanos % 1_000_000L));
                }
            }
            return true;
        }
    }

    /**
     * Receives the next request message, or {@code null} on clean half-close EOF.
     */
    public byte[] receive() throws FfiError {
        synchronized (lock) {
            while (true) {
                if (cancelError != null) {
                    throw cancelError;
                }
                if (!inbound.isEmpty()) {
                    return inbound.removeFirst();
                }
                if (halfClosed) {
                    return null;
                }
                try {
                    lock.wait();
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    throw new FfiError("Interrupted while waiting for message", 0, 1);
                }
            }
        }
    }

    public byte[] receiveOne() throws FfiError {
        byte[] msg = receive();
        if (msg == null) {
            throw new FfiError("Missing request message", 0, 3);
        }
        return msg;
    }

    public void send(byte[] data) throws FfiError {
        byte[] frame = IpcWire.encodeMessageFrame(
                callId,
                data == null ? EMPTY : data,
                connection.server.getMaxFramePayload());
        FfiError toThrow = null;
        boolean notifyCancel = false;
        synchronized (lock) {
            if (cancelError != null) {
                throw cancelError;
            }
            if (closed.get()) {
                throw new FfiError("Call is closed", 0, 9);
            }
            if (!responseStream && sentCount >= 1) {
                toThrow = new FfiError("Multiple responses sent for non-streaming RPC", 0, 13);
                notifyCancel = recordCancelLocked(toThrow);
            } else if (!connection.enqueueFrame(frame)) {
                toThrow = new FfiError("Connection closed", 0, 14);
                notifyCancel = recordCancelLocked(toThrow);
            } else {
                sentCount++;
            }
        }
        if (notifyCancel) {
            notifyCancelListeners();
        }
        if (toThrow != null) {
            throw toThrow;
        }
    }

    void onInboundMessage(byte[] data) {
        synchronized (lock) {
            if (cancelError != null || closed.get()) {
                return;
            }
            if (!requestStream && recvCount >= 1) {
                recordCancelLocked(new FfiError("Multiple requests sent for non-streaming RPC", 0, 3));
            } else if (halfClosed) {
                recordCancelLocked(new FfiError("Message received after half-close", 0, 3));
            } else {
                recvCount++;
                inbound.addLast(data == null ? EMPTY : data);
                lock.notifyAll();
                return;
            }
        }
        notifyCancelListeners();
    }

    void onInboundHalfClose() {
        boolean fire = false;
        synchronized (lock) {
            if (cancelError != null || closed.get()) {
                return;
            }
            if (!requestStream && recvCount != 1) {
                recordCancelLocked(new FfiError("Unary request requires exactly one message", 0, 3));
                fire = true;
            } else {
                halfClosed = true;
                lock.notifyAll();
            }
        }
        if (fire) {
            notifyCancelListeners();
        }
    }

    void recordCancel(FfiError error) {
        boolean fire;
        synchronized (lock) {
            fire = recordCancelLocked(error);
        }
        if (fire) {
            notifyCancelListeners();
        }
    }

    private boolean recordCancelLocked(FfiError error) {
        if (cancelError != null) {
            return false;
        }
        cancelError = error;
        lock.notifyAll();
        return true;
    }

    private void notifyCancelListeners() {
        if (cancelListeners.isEmpty()) {
            return;
        }
        List<Runnable> snapshot = new ArrayList<>(cancelListeners);
        cancelListeners.clear();
        connection.server.dispatchCancel(() -> {
            for (Runnable listener : snapshot) {
                runCancelListener(listener);
            }
        });
    }

    private static void runCancelListener(Runnable listener) {
        try {
            listener.run();
        } catch (Throwable ignored) {}
    }

    int getSentCount() {
        synchronized (lock) {
            return sentCount;
        }
    }

    void markClosed() {
        synchronized (lock) {
            closed.set(true);
            lock.notifyAll();
        }
    }
}
