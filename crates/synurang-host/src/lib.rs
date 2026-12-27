//! Synurang Host Library
//!
//! Provides one unified raw-byte async RPC [`Transport`] across:
//! - **Native modules (`module`)**: call C/C++/Rust/Go `.so`/`.a` modules via `Synurang_GetApi`
//! - **Lightweight stream & IPC (`ipc`)**: zero-gRPC `SIPC` v1 over UDS, Windows named pipes,
//!   1:1 child `socketpair`/pipes (`IpcClient::spawn`), TCP, or any custom async stream
//! - **Legacy FFI plugins (`plugin`)**: simple runtime-free synchronous `Synurang_Invoke_*` ABI
//!
//! # Lightweight IPC Example
//! ```no_run
//! # #[cfg(feature = "ipc")]
//! # async fn example() -> synurang_host::RpcResult<()> {
//! use synurang_host::{IpcClient, IpcClientOptions, Transport};
//!
//! let client = IpcClient::connect("unix:///tmp/service.sock", IpcClientOptions::default()).await?;
//! let reply = client.unary("/example.v1.Greeter/SayHello", &[], Default::default()).await?;
//! client.close();
//! # Ok(())
//! # }
//! ```
//!
//! # Plugin Mode Example (1st-gen runtime-free FFI)
//! ```no_run
//! # #[cfg(feature = "plugin")]
//! # fn example() -> synurang_host::Result<()> {
//! use synurang_host::PluginHost;
//!
//! let plugin = PluginHost::load("./libmyplugin.so")?;
//! let response = plugin.invoke("MyService", "/pkg.MyService/Method", &[])?;
//! plugin.close();
//! # Ok::<(), synurang_host::Error>(())
//! # }
//! ```

#[cfg(any(feature = "module", feature = "ipc"))]
pub mod transport;
#[cfg(feature = "module")]
pub mod module;
#[cfg(feature = "ipc")]
pub mod ipc;
#[cfg(feature = "plugin")]
mod plugin;

#[cfg(any(feature = "module", feature = "ipc"))]
pub use transport::{
    CallOptions, CallStream, CancellationToken, Metadata, Method, ModuleCallOptions, ModuleMethod,
    RpcError, RpcResult, Transport, TypedCall, TypedReceiver,
};
#[cfg(feature = "module")]
pub use module::{ModuleCall, ModuleHost, ModuleOptions};
#[cfg(feature = "ipc")]
pub use ipc::{
    HandshakeDecision, HandshakeHandler, HandshakeInfo, IpcCall, IpcClient, IpcClientOptions,
    IpcEndpoint, IpcListener, IpcProcess, IpcServer, IpcServerOptions, ShutdownHandle,
};
#[cfg(feature = "plugin")]
pub use plugin::{PluginHost, PluginStream};

use thiserror::Error;

/// Environment variable name carrying the 1:1 child IPC endpoint (`fd:<N>` on Unix, `pipe:...` on Windows).
pub const ENV_VAR_IPC: &str = "SYNURANG_IPC";

#[derive(Debug, Clone)]
pub struct FfiError {
    pub message: String,
    pub code: i32,
    pub grpc_code: i32,
    pub payload: Vec<u8>,
}

impl FfiError {
    pub fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            code: 0,
            grpc_code: 2, // UNKNOWN
            payload: Vec::new(),
        }
    }
}

/// Error type for legacy `PluginHost` operations.
#[derive(Error, Debug)]
pub enum Error {
    #[error("Failed to load plugin: {0}")]
    LoadError(String),

    #[error("Plugin is closed")]
    PluginClosed,

    #[error("Symbol not found: {0}")]
    SymbolNotFound(String),

    #[error("Service not found: {0}")]
    ServiceNotFound(String),

    #[error("Plugin error: {}", .0.message)]
    PluginError(FfiError),

    #[error("Stream error: {}", .0.message)]
    StreamError(FfiError),

    #[error("IO error: {0}")]
    IoError(#[from] std::io::Error),

    #[error("End of stream")]
    Eof,
}

pub type Result<T> = std::result::Result<T, Error>;
