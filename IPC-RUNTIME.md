# Lightweight Stream & IPC Runtime (`synurang-ipc` v1)

One zero-gRPC multiplexed RPC protocol over any full-duplex byte stream:

- **N:1 local daemons**: Unix domain sockets (`unix:///path/to.sock`) and Windows named pipes (`pipe://\\.\pipe\name`)
- **1:1 isolated child processes**: Unix `socketpair` (`SYNURANG_IPC=fd:<N>`) and Windows named pipes (`SYNURANG_IPC=pipe:\\.\pipe\...`)
- **Network services**: plain TCP (`tcp://host:port`) or any custom stream (TLS, QUIC, in-memory duplex)

The same `.proto` service implementation (`mode=module`) and generated typed client (`mode=client`) run unchanged across **FFI (`.so`/`.a`)**, **WASM**, **Workers**, **local IPC**, and **network TCP/TLS**. When you later need standard HTTP/2 gRPC interoperability (`grpcurl`, Envoy, external gRPC clients), attach a thin bridge adapter (such as `pkg/callgrpc` in Go) without rewriting service code.

> **1st-gen `plugin` ABI** (`PluginHost`, `Synurang_Invoke_*`) remains untouched for runtime-free synchronous FFI integrations. **1st-gen gRPC `process` mode** (`ProcessHost` / `SynurangProcess` / `StartProcess` / `NewIPCListener`) has been removed across Rust, Go, C#, Dart, Java, and C++ and replaced by this runtime; see [Migrating from 1st-gen Process Mode](#migrating-from-1st-gen-process-mode).

---

## Architecture at a Glance

```text
                    [ .proto Service Definition ]
                                  │
                     protoc-gen-synurang-ffi
                  ┌───────────────┴───────────────┐
                  ▼                               ▼
      Server (mode=module)              Client (mode=client)
   synurang-call / pkg/module        Rust / Go / TS / Python / ...
                  │                               │
       Common Call Contract: open / send / half_close / recv / cancel
                  │                               │
   ┌──────────────┼───────────────┬───────────────┴───────────────┐
   ▼              ▼               ▼                               ▼
FFI / WASM   N:1 Daemon IPC   1:1 Child Spawn            Network / gRPC
(.so / .a)   (UDS / Pipe)     (socketpair / Pipe)        (TCP / TLS / callgrpc)
```

---

## Wire Protocol (`SIPC` v1)

Every message on a stream is a **9-byte big-endian frame header** followed by a payload bounded by `max_frame_payload` (configurable within **`[1024, 16 MiB]`** (`1024..=16_777_216` bytes), defaulting to **16 MiB**):

```text
+--------------------+--------------------+-----------+-------------------+
| total_len (u32 BE) | call_id (u32 BE)   | kind (u8) | payload (bytes)   |
+--------------------+--------------------+-----------+-------------------+
  total_len = 5 + len(payload)      (must be >= 5; payload <= 16 MiB)
```

- `call_id == 0`: connection-level control frames (`HELLO`, `HELLO_ACK`, `GOAWAY`).
- `call_id >= 1`: client-allocated call identifier, unique among active calls on the connection.

### Metadata Encoding

`HELLO`, `HELLO_ACK`, `OPEN`, and `TERMINAL` may carry trailing key-value metadata. If zero bytes remain at the end of the frame payload, metadata is empty. Otherwise:

```text
count:   u16 BE
repeat count times:
  key_len: u16 BE,  key: [u8; key_len] (UTF-8)
  val_len: u32 BE,  val: [u8; val_len] (raw bytes; supports UTF-8 text and binary `-bin`)
```

### Frame Kinds

| Kind | Hex | `call_id` | Direction | Payload Layout |
|---|---:|---|---|---|
| `HELLO` | `0x01` | `0` | C → S | `magic[4]="SIPC"`, `version: u16 BE (1)`, `flags: u16 BE (0)`, optional `Metadata` |
| `HELLO_ACK` | `0x02` | `0` | S → C | `version: u16 BE (1)`, `status: u8 (0=OK, non-zero=REJECTED)`, `msg_len: u16 BE`, `msg: UTF-8`, optional `Metadata` |
| `OPEN` | `0x03` | `>= 1` | C → S | `flags: u8`, `timeout_ms: u64 BE`, `path_len: u16 BE`, `path: UTF-8`, optional `Metadata` |
| `MESSAGE` | `0x04` | `>= 1` | C ↔ S | Raw Protobuf message bytes (0-byte payload is a valid empty message) |
| `HALF_CLOSE` | `0x05` | `>= 1` | C → S | Empty (`0` bytes) |
| `CANCEL` | `0x06` | `>= 1` | C → S | Empty (defaults to code `1 = CANCELLED`) or `[code: u8]` (`1..=16`) |
| `TERMINAL` | `0x07` | `>= 1` | S → C | `code: u8 (0=OK, 1..=16=gRPC error)`, `details_len: u32 BE`, `details: core.v1.Error bytes`, optional trailing `Metadata` |
| `GOAWAY` | `0x08` | `0` | S → C | `reason: u8 (0=DRAIN, 1=FORCE)`, `msg_len: u16 BE`, `msg: UTF-8` |

### Semantics

1. **Handshake (`HELLO` → `HELLO_ACK`)**:
   - The client sends `HELLO` as the very first frame on every connection.
   - `HELLO` and `HELLO_ACK` frame payloads are capped at **`64 KiB`** (`min(65_536, max_frame_payload)`) to bound pre-authentication memory before handshake validation completes.
   - The server validates `magic == "SIPC"` and `version == 1`, optionally runs an application handshake hook (for `build_id`, `schema_hash`, auth token, `config_dir`, etc.), and replies with `HELLO_ACK`.
   - If `status != 0`, both peers close the connection immediately.
2. **Call Lifecycle (`OPEN` → `MESSAGE`* → `HALF_CLOSE` / `CANCEL` → `TERMINAL`)**:
   - `OPEN.flags`: `bit 0` = `request_stream`, `bit 1` = `response_stream`, `bit 2` = `has_shape` (when set, server rejects mismatched cardinality with code `3 = INVALID_ARGUMENT`).
   - `OPEN.timeout_ms`: `0xFFFF_FFFF_FFFF_FFFF` (`u64::MAX`) means no deadline; `0` fails immediately with `4 = DEADLINE_EXCEEDED`.
   - `OPEN.path`: full gRPC-style path starting with `/` (e.g. `/synurang.test.Calls/Unary`). Unknown paths complete with `12 = UNIMPLEMENTED`.
   - Unary & server-streaming RPCs require exactly one `MESSAGE` before `HALF_CLOSE`. Sending a second request or half-closing without a request fails with `3 = INVALID_ARGUMENT`.
   - Unary & client-streaming RPCs must produce exactly one response `MESSAGE` before `TERMINAL(0)`; otherwise `13 = INTERNAL`.
   - A response `MESSAGE` followed by `TERMINAL(code != 0)` is an error; unary callers always observe `TERMINAL` before returning success.
   - `TERMINAL.code`: `0` is `OK`; non-OK status codes are normalized to `1..=16` (any non-zero code outside `1..=16` maps to `2 = UNKNOWN`).
   - `TERMINAL.details` carries the standard `core.v1.Error` protobuf (`field 1: int32 code`, `field 2: string message`, `field 3: int32 grpc_code`), identical to the FFI/WASM module ABI. If serialized `TERMINAL` error details and trailers exceed `max_frame_payload`, the server falls back to sending a `TERMINAL` frame with status `13` (`INTERNAL`), a short fallback `core.v1.Error` message, and empty trailers (or raw `[13, 0, 0, 0, 0]` in Rust if even the fallback exceeds `max_frame_payload`) so the call always terminates cleanly instead of hanging or dropping the connection.
3. **Graceful Drain (`GOAWAY`)**:
   - When shutting down gracefully, the server sends `GOAWAY(reason=0)` on active connections and stops accepting new `OPEN` frames (rejecting any late `OPEN` with `14 = UNAVAILABLE`) while letting in-flight calls complete.
   - `GOAWAY(reason=1)` indicates immediate forced shutdown; clients fail in-flight calls with `14 = UNAVAILABLE`.
4. **Extensibility & Flow Control Notes (`SIPC` v1)**:
   - Trailing bytes after optional `Metadata` / `GOAWAY` / `CANCEL` payloads are ignored in v1 for forward compatibility. `HELLO.flags` bits are reserved (`0` in v1).
   - `SIPC` v1 intentionally omits per-stream window/credit frames (`WINDOW_UPDATE`) to stay minimal. To prevent cross-stream head-of-line deadlocks over a shared connection, multiplexed readers enqueue inbound frames per call asynchronously; if you need strict bounded memory against an untrusted or slow streaming consumer, isolate that stream on a dedicated connection.

---

## Endpoint Schemes & Child Spawn Contract

All 9 languages share the same URI schemes:

| Scheme | Example | Transport | Language Support |
|---|---|---|---|
| `unix://` | `unix:///tmp/my-daemon.sock` | Unix domain socket | Rust, Go, TypeScript, Python, C#, Dart, Java (16+ reflective), C++, Swift |
| `pipe://` | `pipe://\\.\pipe\my-daemon` | Windows named pipe | Rust, Go, TypeScript, Python (zero-dep `ctypes`), C#, C++ *(Dart, Java, Swift reject with code `12`)* |
| `tcp://` | `tcp://127.0.0.1:9000` | TCP socket (local or network) | All 9 languages |
| Custom stream | `from_stream`/`serve_stream`, `NewClient`/`ServeConn`, `fromStream`/`serveStream`, `FromStreamAsync`/`ServeStreamAsync`, `fromStreams`/`serveStreams` | Any duplex stream (TLS, QUIC, in-memory) | Full duplex stream: Rust, Go, TypeScript, C#, Java. Async-only: Python (`AsyncIpcClient.from_streams` / `IpcServer.serve_streams`). Socket-based: Dart (`fromSocket` / `serveSocket`). FD-based: C++ (`IpcClient::from_fd`), Swift (`IpcClient.fromFileDescriptor`) |

### 1:1 Spawned Child Environment (`SYNURANG_IPC`)

When a parent spawns a child process via `spawn(exe, args)`:

- **Unix**: Rust, Go, TypeScript, Python, C++, Swift, and JNI-enabled Java (when no custom `workingDirectory` or `environment` options are set) create `socketpair(AF_UNIX, SOCK_STREAM)`, pass the child socket on FD 3 (or an inherited FD), and set `SYNURANG_IPC=fd:<N>`. C# (`SpawnAsync`), pure-Java (without JNI, or when `workingDirectory` / custom `environment` is set), and pure-Dart create a `0700` temp-dir `unix://` socket and pass `SYNURANG_IPC=unix://<path>` (while their child servers — including C# `ServeChildAsync` — accept `fd:<N>`, `unix://`, `pipe:` where supported, and `tcp://`).
- **Windows**: Rust, Go, TypeScript, Python, C#, and C++ create a unique named pipe `\\.\pipe\synurang-ipc-<unique-id>` (128-bit random hex on Go, C#, Python, Rust, and C++; 96-bit random hex on TypeScript), set `SYNURANG_IPC=pipe:\\.\pipe\synurang-ipc-<unique-id>`, spawn the child, and wait for connection (polling child exit for early-exit detection). Pure-Dart and Java bind loopback `tcp://127.0.0.1:0` and pass `SYNURANG_IPC=tcp://127.0.0.1:<port>`.
- **Child**: Calls `serve_child` / `ServeChild` / `serveChild` / `ServeChildAsync`, which reads `SYNURANG_IPC` (accepting `fd:<N>`, plain `<N>`, `pipe:<name>`, `pipe://<name>`, `unix://<path>`, or `tcp://<addr>`) and serves until EOF or shutdown.

---

## Language Usage

### Rust (`synurang-call` + `synurang-host` + `mode=client`)

Generate server traits (`mode=module`) and typed clients (`mode=client`):

```sh
protoc --synurang-ffi_out=lang=rust,mode=module:src/gen service.proto
protoc --synurang-ffi_out=lang=rust,mode=client:src/gen service.proto
```

Serve the exact same `synurang_call::Instance` over IPC/TCP or FFI:

```rust
use std::sync::Arc;
use synurang_call::Instance;
use synurang_host::ipc::{IpcClient, IpcClientOptions, IpcServer, IpcServerOptions};

let mut instance = Instance::default();
register_calls(&mut instance, Arc::new(MyCallsService))?;
let router = Arc::new(instance.into_router());

// Option A: N:1 daemon on UDS / Named Pipe / TCP
let server = IpcServer::bind("unix:///tmp/calls.sock", router.clone(), IpcServerOptions::default()).await?;
tokio::spawn(async move { let _ = server.serve().await; });

// Option B: 1:1 spawned child reading SYNURANG_IPC
// IpcServer::serve_child(router, IpcServerOptions::default()).await?;

// Typed client works over BOTH IpcClient and ModuleHost (FFI):
let transport = IpcClient::connect("unix:///tmp/calls.sock", IpcClientOptions::default()).await?;
let client = CallsClient::new(transport);
let reply = client.unary(Value { value: 42 }, Default::default()).await?;
```

### Go (`pkg/module` + `pkg/ipc` + `pkg/callgrpc`)

Generate server interfaces (`mode=module`) and optional zero-gRPC clients (`mode=client`):

```sh
protoc --go_out=paths=source_relative:. \
  --synurang-ffi_out=lang=go,mode=module:. \
  --synurang-ffi_out=lang=go,mode=client:. service.proto
```

```go
// Serve pkg/module.Instance over IPC/TCP, FFI, OR standard HTTP/2 gRPC:
inst := module.New()
pb.RegisterCallsModule(inst, myService{})

// 1. Lightweight IPC / TCP server (zero gRPC):
srv := ipc.NewServer(inst)
go srv.ListenAndServe("unix:///tmp/calls.sock") // or "tcp://127.0.0.1:9000" or srv.ServeChild(ctx)

// 2. Standard HTTP/2 gRPC server over the EXACT SAME module.Instance
//    (installs both callgrpc.RawCodec() and callgrpc.ServerHandler(inst)):
grpcSrv := callgrpc.NewServer(inst)

// 3. Client (works with both zero-gRPC generated clients AND standard gRPC stubs):
client, _ := ipc.Connect(ctx, "unix:///tmp/calls.sock")
defer client.Close()
typed := pb.NewCallsCallClient(client)               // zero-gRPC typed client (mode=client)
grpcClient := pb.NewCallsClient(callgrpc.New(client)) // standard protoc-gen-go-grpc client
```

### TypeScript (`@synurang/runtime/ipc`)

`IpcClient` implements the exact same `Transport` interface as `Host` (FFI/WASM) and `WorkerHost`:

```ts
import { connectIpc, spawnIpc, IpcServer } from '@synurang/runtime/ipc';
import { CallsClient } from './conformance_ffi.js';

const transport = await connectIpc('unix:///tmp/calls.sock'); // or 'tcp://127.0.0.1:9000'
const client = new CallsClient(transport);
const reply = await client.unary(new Value({ value: 42 }));
await transport.close();
```

### Python (`synurang.ipc`)

`IpcClient` (sync) and `AsyncIpcClient` (asyncio) match `ModuleHost` / `AsyncModuleHost`, so generated `mode=client` classes work unchanged:

```python
from synurang import IpcClient, AsyncIpcClient, IpcServer
from conformance_client import CallsClient, CallsAsyncClient

with IpcClient.connect("unix:///tmp/calls.sock") as host:
    client = CallsClient(host)
    reply = client.unary(Value(value=42))
```

On Windows, Python supports `pipe://\\.\pipe\...` and 1:1 `spawn()` over Named Pipes via zero-dependency `ctypes` bindings to `kernel32.dll`.

### C# (.NET 8 — `Synurang.Call` + `Synurang.Call.Grpc`)

`IpcClient` implements `IModuleTransport` with zero `unsafe` blocks (`<AllowUnsafeBlocks>false</AllowUnsafeBlocks>`), supporting `unix://`, `pipe://`, `tcp://`, and 1:1 `SpawnAsync`:

```csharp
using Synurang;

await using var proc = await IpcClient.SpawnAsync("./child-process");
// Or: await using var ipc = await IpcClient.ConnectAsync("unix:///tmp/calls.sock");
var client = new CallsClient(proc.Client);                  // zero-gRPC (mode=client)
var grpcClient = new Calls.CallsClient(new ModuleCallInvoker(proc.Client)); // optional gRPC stub
var reply = await client.UnaryAsync(new Value { Value_ = 42 });
```

### Dart / Flutter (`package:synurang/module.dart`)

`IpcClient` implements `ModuleHost` (`Transport`) for `unix://`, `tcp://`, and `spawn()` (with `ipc_stub.dart` keeping `dart compile js` / `dart compile wasm` clean). On Windows, pure Dart uses `tcp://` loopback for `spawn()` and rejects `pipe://` with code `12`:

```dart
import 'package:synurang/module.dart';
import 'generated/calls_client.dart';

final proc = await IpcClient.spawn('./child-process');
// Or: final host = await IpcClient.connect('unix:///tmp/calls.sock');
final client = CallsClient(proc.client);
try {
  final reply = await client.unary(Value(value: 42));
} finally {
  await proc.close();
}
```

### Java / Kotlin (Java 8+ / Android — `io.github.ivere27.synurang`)

`IpcClient` implements `CallTransport` with zero JNI required for `tcp://` and reflective Java 16+ `unix://` connections. When `libsynurang_jni` is available on Unix, `IpcClient.spawn` uses `socketpair` (`fd:3`), otherwise falling back to a `0700` temp-dir UDS (or loopback `tcp://` on Windows):

```java
try (IpcProcess proc = IpcClient.spawn(Collections.singletonList("./child-process"))) {
    CallsClient client = new CallsClient(proc.getClient());           // zero-gRPC (mode=client)
    Channel channel = new ModuleChannel(proc.getClient());            // optional grpc-java adapter
    Value reply = client.Unary(Value.newBuilder().setValue(42).build()).join();
}
```

### C++17 Header-Only (`include/synurang/ipc_host.hpp`)

Zero external dependencies (POSIX sockets on Unix, Winsock2 + overlapped Named Pipes on Windows):

```cpp
#include "synurang/ipc_host.hpp"

auto child = synurang::IpcClient::spawn("./child-process");
// Or: auto client = synurang::IpcClient::connect("unix:///tmp/calls.sock");
synurang::IpcServer server;
server.register_method("/pkg.Calls/Unary", false, false, [](synurang::IpcServerCall& call) {
    call.send(call.recv_one());
});
// server.mount_module(module_host);  // Bridge a C/C++/Rust/Go ModuleHost directly
server.serve_child();
```

### Swift (`SynurangLite`)

Zero external Swift package dependencies; uses dedicated I/O threads with `poll()` wakeup pipes so Swift's cooperative thread pool is never blocked. Supports `unix://`, `tcp://`, and Unix `socketpair` `spawn` (`fd:3`); rejects `pipe://` with code `12`:

```swift
let proc = try await IpcClient.spawn("./child-process")
// Or: let host = try await IpcClient.connect("unix:///tmp/calls.sock")
let client = CallsClient(transport: proc.client)
let reply = try await client.unary(Value(value: 42))
await proc.close()
```

---

## Migrating from 1st-gen Process Mode

1st-gen Process Mode (`ProcessHost` / `SynurangProcess` / `StartProcess` / `NewIPCListener`) required full gRPC on both ends and only supported 1:1 parent-child processes. 1st-gen `PluginHost` (runtime-free synchronous FFI) is preserved across all languages.

### Rust Migration

| 1st-gen (removed) | 2nd-gen (`synurang-host` `ipc` feature) |
|---|---|
| `synurang-host = { features = ["process"] }` (`tonic` + `hyper`) | `synurang-host = { default-features = false, features = ["ipc"] }` (zero gRPC) |
| `ProcessHost::start(exe, args).await` | `IpcClient::spawn(exe, args, IpcClientOptions::default()).await` (1:1 child) or `IpcClient::connect(endpoint, opts).await` (N:1 daemon / TCP) |
| `process.channel()` (`tonic::Channel`) | `process.client()` (`IpcClient: Transport`), usable with generated `mode=client` `<Service>Client<T>` |
| `new_ipc_listener()` + `tonic::Server` | `IpcServer::serve_child(router, IpcServerOptions::default()).await` (or `IpcServer::bind(endpoint, router, opts)`) |
| `#[tonic::async_trait] impl MyService` | `mode=module` `impl MyServiceService` registered on `synurang_call::Instance` |

### Go Migration

| 1st-gen (removed) | 2nd-gen (`pkg/ipc` + `pkg/module` + `pkg/callgrpc`) |
|---|---|
| `synurang.StartProcess(ctx, cmd)` (`*grpc.ClientConn`) | `proc, err := ipc.Spawn(ctx, cmd)` → `proc.Client()` (zero-gRPC `call.Transport`) or `callgrpc.New(proc.Client())` (`grpc.ClientConnInterface`) |
| `synurang.NewIPCListener()` + `grpc.NewServer()` | `inst := module.New(); pb.RegisterXModule(inst, impl); ipc.NewServer(inst).ServeChild(ctx)` |
| N/A (1:1 child only) | `ipc.NewServer(inst).ListenAndServe("unix:///...")` + `ipc.Connect(ctx, "unix:///...")` (N:1 daemon & TCP) |
| Network gRPC server | `callgrpc.NewServer(inst)` (or `grpc.NewServer(grpc.ForceServerCodec(callgrpc.RawCodec()), grpc.UnknownServiceHandler(callgrpc.ServerHandler(inst)))`) |

### C# Migration

| 1st-gen (removed) | 2nd-gen (`Synurang.Call` + `Synurang.Call.Grpc`) |
|---|---|
| `ProcessHost.Start(exe, args)` (`GrpcChannel`) | `await using var proc = await IpcClient.SpawnAsync(exe, args)` → `proc.Client` (`IModuleTransport`) or `new ModuleCallInvoker(proc.Client)` |
| `SYNURANG_PORT:<port>` / `SYNURANG_PIPE:<name>` stdout handshake | `SYNURANG_IPC=unix://...` / `fd:<N>` / `pipe:<name>` + `server.ServeChildAsync()` |
| N/A (1:1 child only) | `server.ListenAsync("unix:///..." | "pipe://..." | "tcp://...")` + `IpcClient.ConnectAsync(...)` |

### Dart Migration

| 1st-gen (removed) | 2nd-gen (`package:synurang/module.dart`) |
|---|---|
| `SynurangProcess.start(exe)` (`ClientChannel`) | `final proc = await IpcClient.spawn(exe)` → `proc.client` (`ModuleHost`) with generated `mode=client` |
| `SYNURANG_PORT:<port>` stdout handshake | `SYNURANG_IPC=unix://...` / `tcp://...` / `fd:<N>` + `server.serveChild()` |
| N/A (1:1 child only) | `server.listen("unix://..." | "tcp://...")` + `IpcClient.connect(...)` |

### Java / Kotlin Migration

| 1st-gen (removed) | 2nd-gen (`io.github.ivere27.synurang`) |
|---|---|
| `ProcessHost.start(exe, args)` + `grpc-okhttp` reflection | `IpcClient.spawn(Arrays.asList(exe, ...))` (or `Collections.singletonList(exe)`) → `proc.getClient()` (`CallTransport`) or `new ModuleChannel(proc.getClient())` |
| `SYNURANG_PORT:<port>` stdout handshake | `SYNURANG_IPC=fd:<N>` / `unix://...` / `tcp://...` + `server.serveChild()` |
| N/A (1:1 child only) | `server.listen("unix://..." | "tcp://...")` + `IpcClient.connect(...)` |

### C++ Migration

| 1st-gen (removed) | 2nd-gen (`include/synurang/ipc_host.hpp`) |
|---|---|
| `ProcessHost::start(exe, args)` + `grpc++` (`AddInsecureChannelFromFd`) | `synurang::IpcClient::spawn(exe, args)` (zero-gRPC, header-only C++17) |
| `SYNURANG_PORT:<port>` stdout handshake | `SYNURANG_IPC=fd:<N>` / `pipe:<name>` / `tcp://...` + `server.serve_child()` |
| N/A (1:1 child only) | `server.listen("unix://..." | "pipe://..." | "tcp://...")` + `IpcClient::connect(...)` |

---

## Verification

```sh
# Run per-language IPC suites and the cross-language E2E matrix:
make test_ipc

# Or run only the cross-language E2E matrix directly:
bash test/ipc/run_e2e.sh
```
