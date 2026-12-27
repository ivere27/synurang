package io.github.ivere27.synurang;

import java.util.Collections;
import java.util.List;
import java.util.concurrent.CompletableFuture;

/**
 * Common asynchronous handle implemented by both FFI {@link ModuleCall}
 * and SIPC v1 {@link IpcCall}.
 */
public interface CallHandle extends AutoCloseable {
    CompletableFuture<Void> send(byte[] bytes);

    CompletableFuture<Void> halfClose();

    /** Empty bytes represent a message. Null represents successful EOF. */
    CompletableFuture<byte[]> receive();

    /** A unary response is published only after the terminal status succeeds. */
    CompletableFuture<byte[]> result();

    /** Completes on terminal RPC status; successful completion follows EOF. */
    CompletableFuture<Void> status();

    default List<IpcMetadataEntry> trailers() {
        return Collections.emptyList();
    }

    void cancel();

    void cancel(int code);

    @Override
    void close();
}
