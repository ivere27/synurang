// Zero-gRPC SIPC v1 process child server over synurang_call + synurang_host::ipc.

use prost::Message;
use std::sync::Arc;
use synurang_call::{Instance, RpcError};
use synurang_host::ipc::{IpcServer, IpcServerOptions};

pub mod core {
    pub mod v1 {
        include!(concat!(env!("OUT_DIR"), "/core.v1.rs"));
    }
}

pub mod example {
    pub mod v1 {
        include!(concat!(env!("OUT_DIR"), "/example.v1.rs"));
    }
}

use example::v1::{HelloRequest, HelloResponse};

const SOURCE: &str = "rust-process";

fn decode_req(bytes: Vec<u8>) -> Result<HelloRequest, RpcError> {
    HelloRequest::decode(bytes.as_slice())
        .map_err(|e| RpcError::new(3, format!("invalid HelloRequest: {e}")))
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut inst = Instance::new(16, 16);

    inst.register(
        "/example.v1.GoGreeterService/Bar",
        false,
        false,
        |_ctx, mut rx, tx| {
            Box::pin(async move {
                let bytes = rx
                    .recv_bytes()
                    .await?
                    .ok_or_else(|| RpcError::new(3, "missing unary request"))?;
                let req = decode_req(bytes)?;
                eprintln!("[{SOURCE}] Bar: {}", req.name);
                let resp = HelloResponse {
                    message: format!("Hello {}!", req.name),
                    from: SOURCE.to_string(),
                    timestamp: None,
                };
                tx.send_bytes(resp.encode_to_vec()).await
            })
        },
    )?;

    inst.register(
        "/example.v1.GoGreeterService/BarServerStream",
        false,
        true,
        |_ctx, mut rx, tx| {
            Box::pin(async move {
                let bytes = rx
                    .recv_bytes()
                    .await?
                    .ok_or_else(|| RpcError::new(3, "missing server-stream request"))?;
                let req = decode_req(bytes)?;
                eprintln!("[{SOURCE}] BarServerStream: {}", req.name);
                for i in 0..3 {
                    let resp = HelloResponse {
                        message: format!("Hello {} #{}", req.name, i + 1),
                        from: SOURCE.to_string(),
                        timestamp: None,
                    };
                    tx.send_bytes(resp.encode_to_vec()).await?;
                }
                Ok(())
            })
        },
    )?;

    inst.register(
        "/example.v1.GoGreeterService/BarClientStream",
        true,
        false,
        |_ctx, mut rx, tx| {
            Box::pin(async move {
                eprintln!("[{SOURCE}] BarClientStream started");
                let mut count = 0usize;
                while let Some(bytes) = rx.recv_bytes().await? {
                    let req = decode_req(bytes)?;
                    eprintln!("[{SOURCE}] BarClientStream received: {}", req.name);
                    count += 1;
                }
                let resp = HelloResponse {
                    message: format!("Received {count} messages"),
                    from: SOURCE.to_string(),
                    timestamp: None,
                };
                tx.send_bytes(resp.encode_to_vec()).await
            })
        },
    )?;

    inst.register(
        "/example.v1.GoGreeterService/BarBidiStream",
        true,
        true,
        |_ctx, mut rx, tx| {
            Box::pin(async move {
                while let Some(bytes) = rx.recv_bytes().await? {
                    let req = decode_req(bytes)?;
                    eprintln!("[{SOURCE}] BarBidiStream received: {}", req.name);
                    let resp = HelloResponse {
                        message: format!("Echo: {}", req.name),
                        from: SOURCE.to_string(),
                        timestamp: None,
                    };
                    tx.send_bytes(resp.encode_to_vec()).await?;
                }
                Ok(())
            })
        },
    )?;

    eprintln!("Rust process child: serving SIPC v1 over SYNURANG_IPC...");
    let router = Arc::new(inst.into_router());
    IpcServer::serve_child(router, IpcServerOptions::default()).await?;
    Ok(())
}
