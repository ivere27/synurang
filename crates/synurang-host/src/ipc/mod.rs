//! Zero-gRPC multiplexed stream & IPC runtime (`SIPC` v1).
//!
//! Works uniformly over Unix domain sockets (`unix://`), Windows named pipes (`pipe://`),
//! 1:1 child `socketpair`/pipes (`spawn` / `serve_child`), TCP (`tcp://`), and any custom
//! `AsyncRead + AsyncWrite` stream (TLS, QUIC, in-memory duplex).

pub mod client;
pub mod endpoint;
pub mod server;
pub mod wire;

pub use client::{IpcCall, IpcClient, IpcClientOptions, IpcProcess};
pub use endpoint::{
    connect_endpoint, open_child_stream, AsyncStream, BoxedStream, IpcEndpoint, IpcListener,
};
pub use server::{
    serve_stream, HandshakeDecision, HandshakeHandler, HandshakeInfo, IpcServer, IpcServerOptions,
    ShutdownHandle,
};
