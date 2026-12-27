package io.github.ivere27.synurang;

import java.time.Duration;
import java.util.List;
import java.util.concurrent.CompletableFuture;

/**
 * Common transport abstraction implemented by both FFI {@link ModuleHost}
 * and SIPC v1 {@link IpcClient}.
 */
public interface CallTransport extends AutoCloseable {
    CallHandle open(String method, boolean requestStream, boolean responseStream);

    CallHandle open(String method, boolean requestStream, boolean responseStream, Duration timeout);

    default CallHandle open(
            String method,
            boolean requestStream,
            boolean responseStream,
            Duration timeout,
            List<IpcMetadataEntry> metadata) {
        if (metadata != null && !metadata.isEmpty()) {
            throw new IllegalStateException(
                    new FfiError("Transport does not support request metadata", 0, 12));
        }
        return open(method, requestStream, responseStream, timeout);
    }

    default boolean supportsMetadata() {
        return false;
    }

    CompletableFuture<byte[]> unary(String method, byte[] request);

    CompletableFuture<byte[]> unary(String method, byte[] request, Duration timeout);

    default CompletableFuture<byte[]> unary(
            String method,
            byte[] request,
            Duration timeout,
            List<IpcMetadataEntry> metadata) {
        if (metadata != null && !metadata.isEmpty()) {
            CompletableFuture<byte[]> failed = new CompletableFuture<>();
            failed.completeExceptionally(
                    new FfiError("Transport does not support request metadata", 0, 12));
            return failed;
        }
        return unary(method, request, timeout);
    }

    CompletableFuture<Void> closeAsync();

    @Override
    void close();
}
