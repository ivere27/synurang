package io.github.ivere27.synurang;

import java.io.File;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.Executor;
import java.util.concurrent.ForkJoinPool;

/**
 * Configuration options for {@link IpcClient}.
 */
public final class IpcClientOptions {
    public static final IpcClientOptions DEFAULT = new Builder().build();

    private final List<IpcMetadataEntry> helloMetadata;
    private final Duration handshakeTimeout;
    private final int maxFramePayload;
    private final Executor completions;
    private final File workingDirectory;
    private final Map<String, String> environment;

    private IpcClientOptions(Builder builder) {
        this.helloMetadata = builder.helloMetadata.isEmpty()
                ? Collections.<IpcMetadataEntry>emptyList()
                : Collections.unmodifiableList(new ArrayList<>(builder.helloMetadata));
        this.handshakeTimeout = builder.handshakeTimeout;
        this.maxFramePayload = IpcWire.validateMaxPayload(builder.maxFramePayload);
        this.completions = builder.completions != null ? builder.completions : ForkJoinPool.commonPool();
        this.workingDirectory = builder.workingDirectory;
        this.environment = builder.environment.isEmpty()
                ? Collections.<String, String>emptyMap()
                : Collections.unmodifiableMap(new LinkedHashMap<>(builder.environment));
    }

    public static Builder newBuilder() {
        return new Builder();
    }

    public List<IpcMetadataEntry> getHelloMetadata() {
        return helloMetadata;
    }

    public Duration getHandshakeTimeout() {
        return handshakeTimeout;
    }

    public int getMaxFramePayload() {
        return maxFramePayload;
    }

    public Executor getCompletions() {
        return completions;
    }

    public File getWorkingDirectory() {
        return workingDirectory;
    }

    public Map<String, String> getEnvironment() {
        return environment;
    }

    public static final class Builder {
        private final List<IpcMetadataEntry> helloMetadata = new ArrayList<>();
        private Duration handshakeTimeout = Duration.ofSeconds(5);
        private int maxFramePayload = IpcWire.DEFAULT_MAX_FRAME_PAYLOAD;
        private Executor completions;
        private File workingDirectory;
        private final Map<String, String> environment = new LinkedHashMap<>();

        public Builder helloMetadata(List<IpcMetadataEntry> entries) {
            helloMetadata.clear();
            if (entries != null) {
                helloMetadata.addAll(entries);
            }
            return this;
        }

        public Builder addHelloMetadata(String key, String value) {
            helloMetadata.add(IpcMetadataEntry.of(key, value));
            return this;
        }

        public Builder addHelloMetadata(String key, byte[] value) {
            helloMetadata.add(new IpcMetadataEntry(key, value));
            return this;
        }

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

        public Builder completions(Executor completions) {
            this.completions = Objects.requireNonNull(completions, "completions");
            return this;
        }

        public Builder workingDirectory(File workingDirectory) {
            this.workingDirectory = workingDirectory;
            return this;
        }

        public Builder environment(Map<String, String> environment) {
            this.environment.clear();
            if (environment != null) {
                this.environment.putAll(environment);
            }
            return this;
        }

        public Builder putEnvironment(String key, String value) {
            environment.put(Objects.requireNonNull(key, "key"), Objects.requireNonNull(value, "value"));
            return this;
        }

        public IpcClientOptions build() {
            return new IpcClientOptions(this);
        }
    }
}
