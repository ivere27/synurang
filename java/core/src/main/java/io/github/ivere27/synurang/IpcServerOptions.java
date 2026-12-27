package io.github.ivere27.synurang;

import java.time.Duration;
import java.util.Collections;
import java.util.List;
import java.util.Objects;

/**
 * Configuration options for {@link IpcServer}.
 */
public final class IpcServerOptions {
    public static final IpcServerOptions DEFAULT = new Builder().build();

    @FunctionalInterface
    public interface HandshakeHandler {
        HandshakeDecision onHandshake(HandshakeInfo info);
    }

    public static final class HandshakeInfo {
        private final int version;
        private final int flags;
        private final List<IpcMetadataEntry> metadata;

        public HandshakeInfo(int version, int flags, List<IpcMetadataEntry> metadata) {
            this.version = version;
            this.flags = flags;
            this.metadata = metadata == null ? Collections.<IpcMetadataEntry>emptyList() : metadata;
        }

        public int getVersion() {
            return version;
        }

        public int getFlags() {
            return flags;
        }

        public List<IpcMetadataEntry> getMetadata() {
            return metadata;
        }
    }

    public static final class HandshakeDecision {
        private final int status;
        private final String message;
        private final List<IpcMetadataEntry> metadata;

        public HandshakeDecision(int status, String message, List<IpcMetadataEntry> metadata) {
            this.status = status;
            this.message = message == null ? "" : message;
            this.metadata = metadata == null ? Collections.<IpcMetadataEntry>emptyList() : metadata;
        }

        public static HandshakeDecision accept() {
            return new HandshakeDecision(0, "", Collections.<IpcMetadataEntry>emptyList());
        }

        public static HandshakeDecision accept(List<IpcMetadataEntry> metadata) {
            return new HandshakeDecision(0, "", metadata);
        }

        public static HandshakeDecision reject(int status, String message) {
            return new HandshakeDecision(status == 0 ? 1 : status, message, Collections.<IpcMetadataEntry>emptyList());
        }

        public int getStatus() {
            return status;
        }

        public String getMessage() {
            return message;
        }

        public List<IpcMetadataEntry> getMetadata() {
            return metadata;
        }
    }

    public static final int DEFAULT_MAX_CONNECTIONS = 1024;
    public static final int DEFAULT_MAX_CONCURRENT_CALLS = 1024;

    private final Duration handshakeTimeout;
    private final int maxFramePayload;
    private final int maxConnections;
    private final int maxConcurrentCalls;
    private final HandshakeHandler handshakeHandler;

    private IpcServerOptions(Builder builder) {
        this.handshakeTimeout = builder.handshakeTimeout;
        this.maxFramePayload = IpcWire.validateMaxPayload(builder.maxFramePayload);
        this.maxConnections = validatePositive(builder.maxConnections, "maxConnections");
        this.maxConcurrentCalls = validatePositive(builder.maxConcurrentCalls, "maxConcurrentCalls");
        this.handshakeHandler = builder.handshakeHandler;
    }

    private static int validatePositive(int value, String name) {
        if (value <= 0) {
            throw new IllegalArgumentException(name + " must be > 0, got " + value);
        }
        return value;
    }

    public static Builder newBuilder() {
        return new Builder();
    }

    public Duration getHandshakeTimeout() {
        return handshakeTimeout;
    }

    public int getMaxFramePayload() {
        return maxFramePayload;
    }

    public int getMaxConnections() {
        return maxConnections;
    }

    public int getMaxConcurrentCalls() {
        return maxConcurrentCalls;
    }

    public HandshakeHandler getHandshakeHandler() {
        return handshakeHandler;
    }

    public static final class Builder {
        private Duration handshakeTimeout = Duration.ofSeconds(5);
        private int maxFramePayload = IpcWire.DEFAULT_MAX_FRAME_PAYLOAD;
        private int maxConnections = DEFAULT_MAX_CONNECTIONS;
        private int maxConcurrentCalls = DEFAULT_MAX_CONCURRENT_CALLS;
        private HandshakeHandler handshakeHandler;

        public Builder handshakeTimeout(Duration timeout) {
            if (timeout != null && timeout.isNegative()) {
                throw new IllegalArgumentException("Negative handshakeTimeout");
            }
            this.handshakeTimeout = Objects.requireNonNull(timeout, "handshakeTimeout");
            return this;
        }

        public Builder maxFramePayload(int maxFramePayload) {
            this.maxFramePayload = IpcWire.validateMaxPayload(maxFramePayload);
            return this;
        }

        public Builder maxConnections(int maxConnections) {
            this.maxConnections = validatePositive(maxConnections, "maxConnections");
            return this;
        }

        public Builder maxConcurrentCalls(int maxConcurrentCalls) {
            this.maxConcurrentCalls = validatePositive(maxConcurrentCalls, "maxConcurrentCalls");
            return this;
        }

        public Builder handshakeHandler(HandshakeHandler handler) {
            this.handshakeHandler = handler;
            return this;
        }

        public IpcServerOptions build() {
            return new IpcServerOptions(this);
        }
    }
}
