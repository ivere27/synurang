package io.github.ivere27.synurang;

import io.grpc.CallOptions;
import io.grpc.Channel;
import io.grpc.ClientCall;
import io.grpc.MethodDescriptor;

/** gRPC stubs over a Synurang {@link CallTransport} (FFI module or SIPC IPC). */
public final class ModuleChannel extends Channel {
    private final CallTransport transport;
    public ModuleChannel(CallTransport transport) { this.transport = transport; }
    public ModuleChannel(ModuleHost host) { this((CallTransport) host); }
    @Override public <Request, Response> ClientCall<Request, Response> newCall(
            MethodDescriptor<Request, Response> method, CallOptions options) {
        return new ModuleClientCall<>(transport, method, options);
    }
    @Override public String authority() { return "synurang"; }
}
