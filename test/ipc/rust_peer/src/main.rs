use futures_util::{stream, StreamExt};
use std::{env, time::Duration};
use synurang_call::RpcError as CallError;
use synurang_host::{
    CallOptions, CancellationToken, IpcClient, IpcClientOptions, IpcServer, IpcServerOptions,
    Transport,
};

include!(concat!(env!("OUT_DIR"), "/synurang.test.rs"));
include!(concat!(env!("OUT_DIR"), "/conformance_ffi.rs"));
include!(concat!(env!("OUT_DIR"), "/conformance_client.rs"));

struct ServiceImpl;

impl CallsService for ServiceImpl {
    async fn unary(&self, ctx: Context, request: Value) -> Result<Value> {
        if let Some(tag) = ctx.metadata_value("x-client-tag") {
            ctx.set_trailer("x-server-echo", tag);
        }
        if let Some(bin) = ctx.metadata_value("x-bin-tag-bin") {
            ctx.set_trailer("x-bin-echo-bin", bin);
        }
        if request.value == -1 {
            return Err(CallError::application(7, 42, "Error after response"));
        }
        Ok(request)
    }

    async fn server(&self, _: Context, request: Value, responses: Sender<Value>) -> Result<()> {
        for value in 0..request.value {
            responses.send(Value { value }).await?;
        }
        Ok(())
    }

    async fn client(&self, _: Context, mut requests: Receiver<Value>) -> Result<Value> {
        let mut sum = 0;
        while let Some(v) = requests.recv().await? {
            if v.value == -2 {
                return Ok(Value { value: 42 });
            }
            sum += v.value;
        }
        Ok(Value { value: sum })
    }

    async fn bidi(
        &self,
        _: Context,
        mut requests: Receiver<Value>,
        responses: Sender<Value>,
    ) -> Result<()> {
        while let Some(v) = requests.recv().await? {
            responses.send(v).await?;
        }
        Ok(())
    }

    async fn wait(&self, ctx: Context, request: Value) -> Result<Value> {
        if request.value > 0 {
            tokio::select! {
                err = ctx.cancelled() => return Err(err),
                _ = tokio::time::sleep(Duration::from_millis(request.value as u64)) => {
                    return Ok(request);
                }
            }
        }
        Err(ctx.cancelled().await)
    }

    async fn fail(&self, _: Context, _: Value) -> Result<Value> {
        Err(CallError::application(
            7,
            42,
            "Permission denied by provider",
        ))
    }
}

fn build_router() -> Arc<synurang_call::Router> {
    let mut inst = Instance::new(16, 16);
    register_calls(&mut inst, Arc::new(ServiceImpl)).unwrap();
    inst.register(
        "/synurang.test.Calls/ErrorAfterResponse",
        false,
        false,
        |_, mut reqs, resps| {
            Box::pin(async move {
                let req = reqs.recv_bytes().await?.unwrap_or_default();
                resps.send_bytes(req).await?;
                Err(CallError::application(7, 42, "Error after response"))
            })
        },
    )
    .unwrap();
    Arc::new(inst.into_router())
}

async fn run_client_suite<T: Transport>(transport: T) {
    let client = CallsClient::new(transport.clone());

    assert_eq!(
        client
            .unary(Value { value: 0 }, Default::default())
            .await
            .unwrap()
            .value,
        0
    );
    assert_eq!(
        client
            .unary(Value { value: 42 }, Default::default())
            .await
            .unwrap()
            .value,
        42
    );

    // Metadata + binary -bin metadata -> trailer echo
    {
        let bin_tag = vec![0x00u8, 0xFF, 0xFE, 0x01];
        let call = transport
            .open(
                synurang_host::Method::new("/synurang.test.Calls/Unary", false, false),
                CallOptions::default()
                    .with_metadata("x-client-tag", b"rust-e2e".to_vec())
                    .with_metadata("x-bin-tag-bin", bin_tag.clone()),
            )
            .await
            .unwrap();
        use prost::Message;
        use synurang_host::CallStream;
        call.send(&Value { value: 7 }.encode_to_vec())
            .await
            .unwrap();
        call.half_close().await.unwrap();
        let resp = Value::decode(call.recv().await.unwrap().unwrap().as_slice()).unwrap();
        assert_eq!(resp.value, 7);
        assert!(call.recv().await.unwrap().is_none());
        let trailers = call.trailers();
        assert!(trailers
            .iter()
            .any(|(k, v)| k == "x-server-echo" && v.as_slice() == b"rust-e2e"));
        assert!(trailers
            .iter()
            .any(|(k, v)| k == "x-bin-echo-bin" && v.as_slice() == bin_tag.as_slice()));
        call.close().await;
    }

    // Server stream
    let rx = client
        .server(Value { value: 12 }, Default::default())
        .await
        .unwrap();
    let got: Vec<i32> = rx.responses().map(|r| r.unwrap().value).collect().await;
    assert_eq!(got, (0..12).collect::<Vec<_>>());

    // Client stream + early finish
    let sum = client
        .client(
            stream::iter((0..10).map(|value| Value { value })),
            Default::default(),
        )
        .await
        .unwrap();
    assert_eq!(sum.value, 45);
    let stalled = stream::once(async { Value { value: -2 } }).chain(stream::pending());
    let early = tokio::time::timeout(
        Duration::from_secs(3),
        client.client(stalled, Default::default()),
    )
    .await
    .expect("early finish timed out")
    .unwrap();
    assert_eq!(early.value, 42);

    // Bidi
    let bidi = client.bidi(Default::default()).await.unwrap();
    for value in 0..8 {
        bidi.send(&Value { value }).await.unwrap();
        assert_eq!(bidi.recv().await.unwrap().unwrap().value, value);
    }
    bidi.half_close().await.unwrap();
    assert!(bidi.recv().await.unwrap().is_none());
    bidi.close().await;

    // Concurrent unary
    let outs = futures_util::future::join_all((0..16).map(|value| {
        let c = client.clone();
        async move {
            c.unary(Value { value }, Default::default())
                .await
                .unwrap()
                .value
        }
    }))
    .await;
    assert_eq!(outs, (0..16).collect::<Vec<_>>());

    // Errors, unknown method, cancel, timeout
    let err = client
        .fail(Value { value: 0 }, Default::default())
        .await
        .unwrap_err();
    assert_eq!(err.code, 7);
    assert!(!err.details.is_empty());

    let err = client
        .unary(Value { value: -1 }, Default::default())
        .await
        .unwrap_err();
    assert_eq!(err.code, 7);

    let err = transport
        .unary(
            "/synurang.test.Calls/ErrorAfterResponse",
            &[0x08, 0x05],
            Default::default(),
        )
        .await
        .unwrap_err();
    assert_eq!(err.code, 7);

    let err = transport
        .unary("/unknown.Svc/X", &[], Default::default())
        .await
        .unwrap_err();
    assert_eq!(err.code, 12);

    let err = client
        .wait(
            Value { value: 0 },
            CallOptions::default().with_timeout(Duration::from_millis(40)),
        )
        .await
        .unwrap_err();
    assert_eq!(err.code, 4);

    let tok = CancellationToken::new();
    let t2 = tok.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(25)).await;
        t2.cancel();
    });
    let err = client
        .wait(
            Value { value: 0 },
            CallOptions::default().with_cancellation(tok),
        )
        .await
        .unwrap_err();
    assert_eq!(err.code, 1);
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("--listen") => {
            let ep = args.get(2).expect("missing endpoint");
            let srv = IpcServer::bind(ep, build_router(), IpcServerOptions::default())
                .await
                .unwrap();
            let sd = srv.shutdown_handle();
            println!("READY:{}", srv.local_endpoint());
            tokio::spawn(async move {
                #[cfg(unix)]
                {
                    let mut sig =
                        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                            .unwrap();
                    tokio::select! {
                        _ = tokio::signal::ctrl_c() => {}
                        _ = sig.recv() => {}
                    }
                }
                #[cfg(not(unix))]
                {
                    let _ = tokio::signal::ctrl_c().await;
                }
                sd.drain();
            });
            srv.serve().await.unwrap();
        }
        Some("--child") => {
            IpcServer::serve_child(build_router(), IpcServerOptions::default())
                .await
                .unwrap();
        }
        Some("--connect") => {
            let ep = args.get(2).expect("missing endpoint");
            let client = IpcClient::connect(ep, IpcClientOptions::default())
                .await
                .unwrap();
            run_client_suite(client.clone()).await;
            client.close();
        }
        Some("--spawn") => {
            let exe = args.get(2).expect("missing child executable");
            let child_args: Vec<&str> = args[3..].iter().map(String::as_str).collect();
            let mut proc = IpcClient::spawn(exe, &child_args, IpcClientOptions::default())
                .await
                .unwrap();
            let cli = proc.client();
            run_client_suite(cli.clone()).await;
            cli.close();
            let exit_code = proc.wait().unwrap_or(0);
            assert_eq!(exit_code, 0);
        }
        _ => {
            eprintln!("Usage: synurang-ipc-e2e --listen <ep> | --child | --connect <ep> | --spawn <exe> [args...]");
            std::process::exit(2);
        }
    }
}
