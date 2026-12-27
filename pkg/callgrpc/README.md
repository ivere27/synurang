# gRPC Client & Server Adapters over Synurang Modules and IPC

`pkg/callgrpc` bridges standard `google.golang.org/grpc` clients and servers
onto the zero-gRPC Synurang call runtime (`pkg/call`, `pkg/module`, `pkg/ipc`):

## 1. Standard gRPC Clients over FFI or Lightweight IPC (`callgrpc.New`)

`callgrpc.Conn` implements `grpc.ClientConnInterface` over any `call.Transport`
(`*call.Module` for in-process FFI, or `*ipc.Client` for UDS/Named Pipe/socketpair/TCP):

```go
// In-process FFI module:
mod, _ := call.Load("./greeter.so", 16)
defer mod.Close()
client := pb.NewGreeterClient(callgrpc.New(mod))

// Or lightweight zero-gRPC IPC/TCP daemon or spawned child:
ipcClient, _ := ipc.Connect(ctx, "unix:///tmp/greeter.sock")
defer ipcClient.Close()
client = pb.NewGreeterClient(callgrpc.New(ipcClient))
```

All four RPC shapes use the same call lifecycle. Bidi streams exchange messages
before `CloseSend`. Context deadlines and cancellation reach the provider and
release the call. Provider failures preserve their gRPC status and decode
`core.v1.Error` into standard gRPC status details (`synurang-error-bin` and
`grpc-status-details-bin`).

## 2. Standard HTTP/2 gRPC Server over `pkg/module.Instance` (`callgrpc.NewServer`)

Expose any `mode=module` service registered on a `*module.Instance` directly as
a standard HTTP/2 gRPC server (compatible with `grpcurl`, Envoy, and external
gRPC clients) without rewriting service handlers:

```go
inst := module.New()
pb.RegisterGreeterModule(inst, myService{})

// Serve simultaneously over lightweight IPC AND standard HTTP/2 gRPC:
go ipc.NewServer(inst).ListenAndServe("unix:///tmp/greeter.sock")
grpcSrv := callgrpc.NewServer(inst)
grpcSrv.Serve(tcpListener)
```

`callgrpc.NewServer` installs a hybrid protobuf/raw-bytes codec (`RawCodec()`)
and `ServerHandler(inst)` so standard gRPC services (such as `grpc_health_v1`)
can also be registered alongside `module.Instance` on the same `*grpc.Server`.
