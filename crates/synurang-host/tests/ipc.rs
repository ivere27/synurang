#![cfg(feature = "ipc")]

use futures_util::{stream, StreamExt};
use prost::Message;
use std::{
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use synurang_call::{Context, Instance, Receiver, RpcError as CallError, Sender};
#[cfg(unix)]
use synurang_host::ipc::IpcListener;
use synurang_host::{
    ipc::{
        serve_stream,
        wire::{
            decode_terminal, read_frame, write_frame, Frame, FrameReader, KIND_HELLO,
            KIND_HELLO_ACK, KIND_MESSAGE, KIND_TERMINAL, MAX_FRAME_PAYLOAD,
        },
        HandshakeDecision, IpcClient, IpcClientOptions, IpcEndpoint, IpcServer, IpcServerOptions,
        ShutdownHandle,
    },
    CallOptions, CallStream, CancellationToken, Method, Transport,
};

#[derive(Clone, PartialEq, Message)]
struct Value {
    #[prost(int32, tag = "1")]
    value: i32,
}

fn enc(v: i32) -> Vec<u8> {
    Value { value: v }.encode_to_vec()
}

fn dec(bytes: &[u8]) -> i32 {
    Value::decode(bytes).unwrap().value
}

fn build_test_router() -> Arc<synurang_call::Router> {
    let mut inst = Instance::new(8, 8);
    inst.register(
        "/synurang.test.Calls/Unary",
        false,
        false,
        |ctx: Context, reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let mut reqs = reqs.typed::<Value>();
                let resps = resps.typed::<Value>();
                let req = reqs.one().await?;
                if let Some(tag) = ctx.metadata_value("x-client-tag") {
                    ctx.set_trailer("x-server-echo", tag);
                }
                if req.value == -1 {
                    resps.send(Value { value: 999 }).await?;
                    return Err(CallError::application(7, 42, "Error after response"));
                }
                resps.send(req).await
            })
        },
    )
    .unwrap();

    inst.register(
        "/synurang.test.Calls/Server",
        false,
        true,
        |_ctx: Context, reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let mut reqs = reqs.typed::<Value>();
                let resps = resps.typed::<Value>();
                let req = reqs.one().await?;
                for value in 0..req.value {
                    resps.send(Value { value }).await?;
                }
                Ok(())
            })
        },
    )
    .unwrap();

    inst.register(
        "/synurang.test.Calls/Client",
        true,
        false,
        |_ctx: Context, reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let mut reqs = reqs.typed::<Value>();
                let resps = resps.typed::<Value>();
                let mut sum = 0;
                while let Some(v) = reqs.recv().await? {
                    if v.value == -2 {
                        return resps.send(Value { value: 42 }).await;
                    }
                    sum += v.value;
                }
                resps.send(Value { value: sum }).await
            })
        },
    )
    .unwrap();

    inst.register(
        "/synurang.test.Calls/Bidi",
        true,
        true,
        |_ctx: Context, reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let mut reqs = reqs.typed::<Value>();
                let resps = resps.typed::<Value>();
                while let Some(v) = reqs.recv().await? {
                    resps.send(v).await?;
                }
                Ok(())
            })
        },
    )
    .unwrap();

    inst.register(
        "/synurang.test.Calls/Wait",
        false,
        false,
        |ctx: Context, reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let mut reqs = reqs.typed::<Value>();
                let resps = resps.typed::<Value>();
                let req = reqs.one().await?;
                if req.value > 0 {
                    tokio::select! {
                        err = ctx.cancelled() => return Err(err),
                        _ = tokio::time::sleep(Duration::from_millis(req.value as u64)) => {
                            return resps.send(req).await;
                        }
                    }
                }
                Err(ctx.cancelled().await)
            })
        },
    )
    .unwrap();

    inst.register(
        "/synurang.test.Calls/Fail",
        false,
        false,
        |_ctx: Context, mut reqs: Receiver<Vec<u8>>, _resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let _ = reqs.recv_bytes().await?;
                Err(CallError::application(
                    7,
                    42,
                    "Permission denied by provider",
                ))
            })
        },
    )
    .unwrap();

    Arc::new(inst.into_router())
}

async fn run_suite(client: &IpcClient) {
    // 1. Unary (including empty protobuf message Value { value: 0 })
    assert_eq!(
        dec(&client
            .unary("/synurang.test.Calls/Unary", &enc(0), Default::default())
            .await
            .unwrap()),
        0
    );
    assert_eq!(
        dec(&client
            .unary("/synurang.test.Calls/Unary", &enc(42), Default::default())
            .await
            .unwrap()),
        42
    );

    // 2. Metadata & trailers round-trip
    let call = client
        .open(
            Method::new("/synurang.test.Calls/Unary", false, false),
            CallOptions::default().with_metadata("x-client-tag", b"hello-meta".to_vec()),
        )
        .await
        .unwrap();
    call.send(&enc(7)).await.unwrap();
    call.half_close().await.unwrap();
    assert_eq!(dec(&call.recv().await.unwrap().unwrap()), 7);
    assert!(call.recv().await.unwrap().is_none());
    assert_eq!(
        call.trailers(),
        vec![("x-server-echo".to_string(), b"hello-meta".to_vec())]
    );
    call.close().await;

    // 3. Server streaming
    let s = client
        .server_stream("/synurang.test.Calls/Server", &enc(25), Default::default())
        .await
        .unwrap();
    for i in 0..25 {
        assert_eq!(dec(&s.recv().await.unwrap().unwrap()), i);
    }
    assert!(s.recv().await.unwrap().is_none());
    s.close().await;

    // 4. Client streaming (normal + early finish with stalled input)
    let sum = client
        .client_stream(
            "/synurang.test.Calls/Client",
            stream::iter((0..30).map(enc)),
            Default::default(),
        )
        .await
        .unwrap();
    assert_eq!(dec(&sum), 435);

    let stalled = stream::once(async { enc(-2) }).chain(stream::pending());
    let early = tokio::time::timeout(
        Duration::from_secs(2),
        client.client_stream("/synurang.test.Calls/Client", stalled, Default::default()),
    )
    .await
    .expect("early finish should not block on stalled stream")
    .unwrap();
    assert_eq!(dec(&early), 42);

    // 5. Interactive bidi streaming
    let bidi = client
        .bidi("/synurang.test.Calls/Bidi", Default::default())
        .await
        .unwrap();
    for i in 0..20 {
        bidi.send(&enc(i)).await.unwrap();
        assert_eq!(dec(&bidi.recv().await.unwrap().unwrap()), i);
    }
    bidi.half_close().await.unwrap();
    assert!(bidi.recv().await.unwrap().is_none());
    bidi.close().await;

    // 6. Concurrent multiplexed calls on one connection
    let futs = (0..32).map(|i| {
        let c = client.clone();
        async move {
            let out = c
                .unary("/synurang.test.Calls/Unary", &enc(i), Default::default())
                .await
                .unwrap();
            assert_eq!(dec(&out), i);
        }
    });
    futures_util::future::join_all(futs).await;

    // 7. Errors: core.v1.Error details, error-after-response, unknown method, shape mismatch
    let err = client
        .unary("/synurang.test.Calls/Fail", &enc(0), Default::default())
        .await
        .unwrap_err();
    assert_eq!(err.code, 7);
    assert_eq!(err.message, "Permission denied by provider");
    assert!(!err.details.is_empty());

    let err = client
        .unary("/synurang.test.Calls/Unary", &enc(-1), Default::default())
        .await
        .unwrap_err();
    assert_eq!(err.code, 7);

    let err = client
        .unary("/unknown.Service/Nope", &enc(0), Default::default())
        .await
        .unwrap_err();
    assert_eq!(err.code, 12);

    let err = client
        .server_stream("/synurang.test.Calls/Unary", &enc(0), Default::default())
        .await
        .unwrap()
        .recv()
        .await
        .unwrap_err();
    assert_eq!(err.code, 3);

    // 8. Cancellation & timeout
    let token = CancellationToken::new();
    let t2 = token.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(25)).await;
        t2.cancel();
    });
    let err = client
        .unary(
            "/synurang.test.Calls/Wait",
            &enc(0),
            CallOptions::default().with_cancellation(token),
        )
        .await
        .unwrap_err();
    assert_eq!(err.code, 1);

    let err = client
        .unary(
            "/synurang.test.Calls/Wait",
            &enc(0),
            CallOptions::default().with_timeout(Duration::from_millis(30)),
        )
        .await
        .unwrap_err();
    assert_eq!(err.code, 4);
}

#[tokio::test]
async fn ipc_works_over_unix_socket_and_tcp_n_to_1() {
    let router = build_test_router();

    // A. TCP endpoint (network-ready, same protocol!)
    let tcp_srv = IpcServer::bind(
        "tcp://127.0.0.1:0",
        router.clone(),
        IpcServerOptions::default(),
    )
    .await
    .unwrap();
    let tcp_ep = tcp_srv.local_endpoint().to_string();
    let tcp_sd = tcp_srv.shutdown_handle();
    let tcp_task = tokio::spawn(async move { tcp_srv.serve().await });

    let c1 = IpcClient::connect(&tcp_ep, IpcClientOptions::default())
        .await
        .unwrap();
    let c2 = IpcClient::connect(&tcp_ep, IpcClientOptions::default())
        .await
        .unwrap();
    run_suite(&c1).await;
    run_suite(&c2).await;
    c1.close();
    c2.close();
    tcp_sd.drain();
    tcp_task.await.unwrap().unwrap();

    // B. Unix domain socket N:1 daemon
    #[cfg(unix)]
    {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let sock_path = std::env::temp_dir().join(format!(
            "synurang-ipc-test-{}-{nanos}.sock",
            std::process::id()
        ));
        let ep = format!("unix://{}", sock_path.display());
        let uds_srv = IpcServer::bind(&ep, router.clone(), IpcServerOptions::default())
            .await
            .unwrap();
        let uds_sd = uds_srv.shutdown_handle();
        let uds_task = tokio::spawn(async move { uds_srv.serve().await });

        let client = IpcClient::connect(&ep, IpcClientOptions::default())
            .await
            .unwrap();
        run_suite(&client).await;
        client.close();
        uds_sd.drain();
        uds_task.await.unwrap().unwrap();
        assert!(!sock_path.exists(), "listener drop should unlink socket");
    }
}

#[cfg(windows)]
#[tokio::test]
async fn ipc_works_over_windows_named_pipe_and_early_exit() {
    let router = build_test_router();
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let pipe_ep = format!(
        r"pipe://\\.\pipe\synurang-rust-ipc-test-{}-{nanos}",
        std::process::id()
    );

    let srv = IpcServer::bind(&pipe_ep, router.clone(), IpcServerOptions::default())
        .await
        .unwrap();
    let local_ep = srv.local_endpoint().to_string();
    let sd = srv.shutdown_handle();
    let srv_task = tokio::spawn(async move { srv.serve().await });

    let c1 = IpcClient::connect(&local_ep, IpcClientOptions::default())
        .await
        .unwrap();
    let c2 = IpcClient::connect(&pipe_ep, IpcClientOptions::default())
        .await
        .unwrap();
    run_suite(&c1).await;
    run_suite(&c2).await;

    // Early-exit child detection on Windows named pipe spawn.
    let err = IpcClient::spawn("cmd.exe", &["/C", "exit", "0"], IpcClientOptions::default())
        .await
        .err()
        .expect("expected early child exit error");
    assert_eq!(err.code, 14);

    // Graceful drain lets in-flight wait complete while rejecting new calls.
    let c1_clone = c1.clone();
    let in_flight = tokio::spawn(async move {
        c1_clone
            .unary("/synurang.test.Calls/Wait", &enc(80), Default::default())
            .await
    });
    tokio::time::sleep(Duration::from_millis(20)).await;
    sd.drain();
    tokio::time::sleep(Duration::from_millis(15)).await;
    let rejected = c1
        .unary("/synurang.test.Calls/Unary", &enc(1), Default::default())
        .await
        .unwrap_err();
    assert_eq!(rejected.code, 14);
    assert_eq!(dec(&in_flight.await.unwrap().unwrap()), 80);

    c1.close();
    c2.close();
    srv_task.await.unwrap().unwrap();
}

#[tokio::test]
async fn ipc_custom_handshake_and_graceful_goaway_drain() {
    let router = build_test_router();
    let (s_stream, c_stream) = tokio::io::duplex(64 * 1024);

    let opts = IpcServerOptions {
        handshake: Some(Arc::new(|info| {
            let ok = info
                .metadata
                .iter()
                .any(|(k, v)| k == "build_id" && v == b"v1");
            if ok {
                HandshakeDecision::Accept {
                    metadata: vec![("instance".to_string(), b"inst-42".to_vec())],
                }
            } else {
                HandshakeDecision::Reject {
                    status: 2,
                    message: "version mismatch".to_string(),
                    metadata: Vec::new(),
                }
            }
        })),
        ..Default::default()
    };

    // 1. Rejected handshake
    let bad_srv = tokio::spawn(serve_stream(
        s_stream,
        router.clone(),
        opts.clone(),
        ShutdownHandle::new(),
    ));
    let err = IpcClient::from_stream(
        c_stream,
        IpcClientOptions {
            hello_metadata: vec![("build_id".to_string(), b"v0".to_vec())],
            ..Default::default()
        },
    )
    .await
    .err()
    .expect("expected handshake rejection");
    assert_eq!(err.code, 7);
    assert!(err.message.contains("version mismatch"));
    bad_srv.await.unwrap().unwrap();

    // 2. Accepted handshake + graceful GOAWAY drain lets in-flight call complete
    let (s_stream, c_stream) = tokio::io::duplex(64 * 1024);
    let sd = ShutdownHandle::new();
    let srv_task = tokio::spawn(serve_stream(s_stream, router, opts, sd.clone()));

    let client = IpcClient::from_stream(
        c_stream,
        IpcClientOptions {
            hello_metadata: vec![("build_id".to_string(), b"v1".to_vec())],
            ..Default::default()
        },
    )
    .await
    .unwrap();
    assert_eq!(
        client.hello_metadata(),
        &[("instance".to_string(), b"inst-42".to_vec())]
    );

    // Start an in-flight call that sleeps 80ms on the server.
    let c_clone = client.clone();
    let in_flight = tokio::spawn(async move {
        c_clone
            .unary("/synurang.test.Calls/Wait", &enc(80), Default::default())
            .await
    });
    tokio::time::sleep(Duration::from_millis(20)).await;
    // Trigger graceful drain while call is in flight.
    sd.drain();
    tokio::time::sleep(Duration::from_millis(15)).await;
    assert!(client.is_draining());
    // New calls must be rejected while draining.
    let rejected = client
        .unary("/synurang.test.Calls/Unary", &enc(1), Default::default())
        .await
        .unwrap_err();
    assert_eq!(rejected.code, 14);
    // In-flight call finishes cleanly!
    assert_eq!(dec(&in_flight.await.unwrap().unwrap()), 80);
    srv_task.await.unwrap().unwrap();
}

#[tokio::test]
async fn ipc_close_disconnects_and_avoids_hol_or_full_channel_hang() {
    let mut inst = Instance::new(4, 4);
    inst.register(
        "/synurang.test.Calls/Unary",
        false,
        false,
        |_, reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let mut reqs = reqs.typed::<Value>();
                let resps = resps.typed::<Value>();
                let req = reqs.one().await?;
                resps.send(req).await
            })
        },
    )
    .unwrap();
    inst.register(
        "/synurang.test.Calls/Flood",
        false,
        true,
        |_, reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let mut reqs = reqs.typed::<Value>();
                let resps = resps.typed::<Value>();
                let n = reqs.one().await?.value;
                for i in 0..n {
                    resps.send(Value { value: i }).await?;
                }
                Ok(())
            })
        },
    )
    .unwrap();
    inst.register(
        "/synurang.test.Calls/SlowSink",
        true,
        true,
        |ctx: Context, _reqs: Receiver<Vec<u8>>, _resps: Sender<Vec<u8>>| {
            Box::pin(async move { Err(ctx.cancelled().await) })
        },
    )
    .unwrap();
    let router = Arc::new(inst.into_router());

    // 1. Client close() must disconnect the server stream promptly (no Arc cycle / FD leak).
    let (s_stream, c_stream) = tokio::io::duplex(64 * 1024);
    let srv_task = tokio::spawn(serve_stream(
        s_stream,
        router.clone(),
        IpcServerOptions::default(),
        ShutdownHandle::new(),
    ));
    let client = IpcClient::from_stream(c_stream, IpcClientOptions::default())
        .await
        .unwrap();
    assert_eq!(
        dec(&client
            .unary("/synurang.test.Calls/Unary", &enc(5), Default::default())
            .await
            .unwrap()),
        5
    );
    client.close();
    tokio::time::timeout(Duration::from_secs(2), srv_task)
        .await
        .expect("server stream should exit promptly after client.close()")
        .unwrap()
        .unwrap();

    // 2. Flooded unread server stream (>64 msgs) + flooded unconsumed client stream (>capacity_in=4)
    //    must NOT HoL-block concurrent unary RPCs, and client.close() must not hang recv().
    let (s_stream, c_stream) = tokio::io::duplex(256 * 1024);
    let srv_task = tokio::spawn(serve_stream(
        s_stream,
        router.clone(),
        IpcServerOptions::default(),
        ShutdownHandle::new(),
    ));
    let client = IpcClient::from_stream(c_stream, IpcClientOptions::default())
        .await
        .unwrap();

    let flood = client
        .server_stream("/synurang.test.Calls/Flood", &enc(120), Default::default())
        .await
        .unwrap();
    let sink = client
        .bidi("/synurang.test.Calls/SlowSink", Default::default())
        .await
        .unwrap();
    for i in 0..32 {
        sink.send(&enc(i)).await.unwrap();
    }
    tokio::time::sleep(Duration::from_millis(30)).await;

    // Concurrent unary must succeed immediately without HoL blocking.
    let ok = tokio::time::timeout(
        Duration::from_secs(2),
        client.unary("/synurang.test.Calls/Unary", &enc(99), Default::default()),
    )
    .await
    .expect("unary was HoL-blocked by flooded streams")
    .unwrap();
    assert_eq!(dec(&ok), 99);

    // Close client while flood stream has unread buffered messages -> draining flood must terminate.
    client.close();
    let drain_res = tokio::time::timeout(Duration::from_secs(2), async {
        let mut count = 0;
        loop {
            match flood.recv().await {
                Ok(Some(_)) => count += 1,
                Ok(None) => return Ok(count),
                Err(e) => return Err(e),
            }
        }
    })
    .await
    .expect("flood.recv() hung after client.close()");
    assert!(drain_res.is_ok() || drain_res.as_ref().is_err_and(|e| e.code == 14));
    tokio::time::timeout(Duration::from_secs(2), srv_task)
        .await
        .expect("server should finish after client close")
        .unwrap()
        .unwrap();

    // 3. Peer disconnect during graceful drain must cancel in-flight calls rather than hanging.
    let (s_stream, c_stream) = tokio::io::duplex(64 * 1024);
    let sd = ShutdownHandle::new();
    let srv_task = tokio::spawn(serve_stream(
        s_stream,
        router,
        IpcServerOptions::default(),
        sd.clone(),
    ));
    let client = IpcClient::from_stream(c_stream, IpcClientOptions::default())
        .await
        .unwrap();
    let bidi = client
        .bidi("/synurang.test.Calls/SlowSink", Default::default())
        .await
        .unwrap();
    bidi.send(&enc(1)).await.unwrap();
    tokio::time::sleep(Duration::from_millis(20)).await;
    sd.drain();
    tokio::time::sleep(Duration::from_millis(20)).await;
    drop(bidi);
    client.close();
    tokio::time::timeout(Duration::from_secs(2), srv_task)
        .await
        .expect("serve_stream hung when peer disconnected during drain")
        .unwrap()
        .unwrap();
}

#[test]
fn wire_decode_terminal_handles_u32_max_without_overflow() {
    let err = decode_terminal(&[1, 0xFF, 0xFF, 0xFF, 0xFF]).unwrap_err();
    assert_eq!(err.code, 13);

    let err = decode_terminal(&[2, 0xFF, 0xFF, 0xFF, 0xFC, 0xAA, 0xBB]).unwrap_err();
    assert_eq!(err.code, 13);
}

#[tokio::test]
async fn wire_incremental_frame_reader_partial_and_cancelled_reads() {
    use tokio::io::AsyncWriteExt;

    // Frame larger than the 64 KiB read chunk size written in tiny slices while cancelling read_frame.
    let payload_len = 150 * 1024;
    let payload: Vec<u8> = (0..payload_len).map(|i| (i % 251) as u8).collect();
    let expected = Frame::message(42, payload.clone());

    let (mut writer, reader) = tokio::io::duplex(4096);
    let writer_task = tokio::spawn(async move {
        let total_len = (5 + payload.len()) as u32;
        let mut raw = Vec::with_capacity(9 + payload.len());
        raw.extend_from_slice(&total_len.to_be_bytes());
        raw.extend_from_slice(&42u32.to_be_bytes());
        raw.push(KIND_MESSAGE);
        raw.extend_from_slice(&payload);

        // Split header across multiple writes (3 + 6 bytes), then stream body in uneven slices.
        writer.write_all(&raw[..3]).await.unwrap();
        tokio::time::sleep(Duration::from_millis(5)).await;
        writer.write_all(&raw[3..9]).await.unwrap();
        tokio::time::sleep(Duration::from_millis(5)).await;
        let mut offset = 9;
        while offset < raw.len() {
            let end = (offset + 1337).min(raw.len());
            writer.write_all(&raw[offset..end]).await.unwrap();
            offset = end;
            tokio::task::yield_now().await;
        }
        writer.shutdown().await.unwrap();
    });

    let mut frame_reader = FrameReader::new(reader, MAX_FRAME_PAYLOAD);
    let mut tick = tokio::time::interval(Duration::from_millis(2));
    let got = loop {
        tokio::select! {
            _ = tick.tick() => {
                // Cancel and re-poll read_frame across select! iterations.
            }
            res = frame_reader.read_frame() => {
                break res.unwrap().unwrap();
            }
        }
    };
    assert_eq!(got, expected);
    assert!(frame_reader.read_frame().await.unwrap().is_none());
    writer_task.await.unwrap();

    // Truncated header claiming 4 MiB payload must fail cleanly on EOF without upfront allocation.
    let (mut writer, mut reader) = tokio::io::duplex(1024);
    let claimed_total = (5 + 4 * 1024 * 1024) as u32;
    let mut partial = Vec::new();
    partial.extend_from_slice(&claimed_total.to_be_bytes());
    partial.extend_from_slice(&7u32.to_be_bytes());
    partial.push(KIND_MESSAGE);
    partial.extend_from_slice(&[1, 2, 3, 4]);
    writer.write_all(&partial).await.unwrap();
    drop(writer);
    let err = read_frame(&mut reader, MAX_FRAME_PAYLOAD)
        .await
        .unwrap_err();
    assert_eq!(err.code, 14);
}

#[test]
fn endpoint_parse_rejects_unknown_uri_schemes() {
    for bad in [
        "http://127.0.0.1:8080",
        "https://example.com",
        "ws://localhost/ipc",
        "tls://127.0.0.1:443",
        "ftp://host/path",
    ] {
        let err = IpcEndpoint::parse(bad).unwrap_err();
        assert_eq!(err.code, 3, "expected INVALID_ARGUMENT for {bad}");
        assert!(
            err.message.contains("Unsupported IPC endpoint scheme"),
            "unexpected message for {bad}: {}",
            err.message
        );
    }

    assert_eq!(
        IpcEndpoint::parse("tcp://127.0.0.1:9000").unwrap(),
        IpcEndpoint::Tcp("127.0.0.1:9000".to_string())
    );
    assert_eq!(
        IpcEndpoint::parse("unix:///tmp/test.sock").unwrap(),
        IpcEndpoint::Unix("/tmp/test.sock".into())
    );
    assert_eq!(
        IpcEndpoint::parse(r"pipe://\\.\pipe\demo").unwrap(),
        IpcEndpoint::Pipe(r"\\.\pipe\demo".to_string())
    );
    assert_eq!(
        IpcEndpoint::parse("pipe://demo").unwrap(),
        IpcEndpoint::Pipe(r"\\.\pipe\demo".to_string())
    );
    assert_eq!(
        IpcEndpoint::parse("pipe:demo").unwrap(),
        IpcEndpoint::Pipe(r"\\.\pipe\demo".to_string())
    );
    for bad_pipe in [
        r"pipe://\\evil-host\pipe\demo",
        "pipe://sub/dir",
        r"pipe://sub\dir",
        "pipe://..",
        "pipe://.",
        "pipe://bad\0name",
    ] {
        let err = IpcEndpoint::parse(bad_pipe).unwrap_err();
        assert_eq!(err.code, 3, "expected INVALID_ARGUMENT for {bad_pipe}");
    }
}

#[cfg(unix)]
#[tokio::test]
async fn unix_listener_protects_active_socket_and_inode_on_drop() {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let sock_path = std::env::temp_dir().join(format!(
        "synurang-ipc-active-{}-{nanos}.sock",
        std::process::id()
    ));
    let ep = IpcEndpoint::Unix(sock_path.clone());

    // 1. Binding while another listener is active must fail with FAILED_PRECONDITION (9).
    let l1 = IpcListener::bind(&ep).await.unwrap();
    let err = IpcListener::bind(&ep)
        .await
        .err()
        .expect("second bind on active socket must fail");
    assert_eq!(err.code, 9);
    assert!(sock_path.exists());

    // 2. Replacing the path with a different file/inode means dropping l1 must NOT delete it.
    std::fs::remove_file(&sock_path).unwrap();
    std::fs::write(&sock_path, b"replacement").unwrap();
    drop(l1);
    assert!(
        sock_path.exists(),
        "dropping listener with stale inode must not remove replacement file"
    );
    std::fs::remove_file(&sock_path).unwrap();

    // 3. Stale socket left on disk (no active listener) is cleaned up and re-bound cleanly.
    {
        let _stale = std::os::unix::net::UnixListener::bind(&sock_path).unwrap();
        // Dropping std::os::unix::net::UnixListener leaves the socket file behind.
    }
    assert!(sock_path.exists());
    let l2 = IpcListener::bind(&ep).await.unwrap();
    drop(l2);
    assert!(!sock_path.exists());
}

#[tokio::test]
async fn server_enforces_max_concurrent_calls_and_buffer_limits() {
    let mut inst = Instance::new(2, 2);
    inst.register(
        "/synurang.test.Calls/Wait",
        false,
        false,
        |ctx: Context, reqs: Receiver<Vec<u8>>, _resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let mut reqs = reqs.typed::<Value>();
                let _ = reqs.one().await?;
                Err(ctx.cancelled().await)
            })
        },
    )
    .unwrap();
    inst.register(
        "/synurang.test.Calls/Unary",
        false,
        false,
        |_, reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let mut reqs = reqs.typed::<Value>();
                let resps = resps.typed::<Value>();
                resps.send(reqs.one().await?).await
            })
        },
    )
    .unwrap();
    inst.register(
        "/synurang.test.Calls/SlowSink",
        true,
        true,
        |ctx: Context, _reqs: Receiver<Vec<u8>>, _resps: Sender<Vec<u8>>| {
            Box::pin(async move { Err(ctx.cancelled().await) })
        },
    )
    .unwrap();
    let router = Arc::new(inst.into_router());

    // A. max_concurrent_calls = 2
    let (s_stream, c_stream) = tokio::io::duplex(64 * 1024);
    let srv_task = tokio::spawn(serve_stream(
        s_stream,
        router.clone(),
        IpcServerOptions {
            max_concurrent_calls: 2,
            ..Default::default()
        },
        ShutdownHandle::new(),
    ));
    let client = IpcClient::from_stream(c_stream, IpcClientOptions::default())
        .await
        .unwrap();

    let w1 = client
        .open(
            Method::new("/synurang.test.Calls/Wait", false, false),
            Default::default(),
        )
        .await
        .unwrap();
    w1.send(&enc(0)).await.unwrap();
    w1.half_close().await.unwrap();
    let w2 = client
        .open(
            Method::new("/synurang.test.Calls/Wait", false, false),
            Default::default(),
        )
        .await
        .unwrap();
    w2.send(&enc(0)).await.unwrap();
    w2.half_close().await.unwrap();
    tokio::time::sleep(Duration::from_millis(20)).await;

    // 3rd concurrent call must fail with RESOURCE_EXHAUSTED (8).
    let err = client
        .unary("/synurang.test.Calls/Unary", &enc(1), Default::default())
        .await
        .unwrap_err();
    assert_eq!(err.code, 8);

    // Cancel one slot -> subsequent call succeeds!
    w1.close().await;
    tokio::time::sleep(Duration::from_millis(20)).await;
    assert_eq!(
        dec(&client
            .unary("/synurang.test.Calls/Unary", &enc(123), Default::default())
            .await
            .unwrap()),
        123
    );

    w2.close().await;
    client.close();
    srv_task.await.unwrap().unwrap();

    // B. max_connection_buffer_bytes cancels offending slow-sink stream with RESOURCE_EXHAUSTED (8).
    let (s_stream, c_stream) = tokio::io::duplex(64 * 1024);
    let srv_task = tokio::spawn(serve_stream(
        s_stream,
        router,
        IpcServerOptions {
            max_connection_buffer_bytes: 2048,
            ..Default::default()
        },
        ShutdownHandle::new(),
    ));
    let client = IpcClient::from_stream(c_stream, IpcClientOptions::default())
        .await
        .unwrap();
    let sink = client
        .bidi("/synurang.test.Calls/SlowSink", Default::default())
        .await
        .unwrap();
    let chunk = vec![0x5Au8; 600];
    for _ in 0..8 {
        if sink.send(&chunk).await.is_err() {
            break;
        }
    }
    let err = tokio::time::timeout(Duration::from_secs(2), sink.recv())
        .await
        .expect("slow sink should terminate on buffer limit")
        .unwrap_err();
    assert_eq!(err.code, 8);
    // Connection remains alive for sibling RPCs!
    assert_eq!(
        dec(&client
            .unary("/synurang.test.Calls/Unary", &enc(77), Default::default())
            .await
            .unwrap()),
        77
    );
    client.close();
    srv_task.await.unwrap().unwrap();
}

#[tokio::test]
async fn oversized_response_and_terminal_fallback_isolate_single_call() {
    let mut inst = Instance::new(4, 4);
    inst.register(
        "/synurang.test.Calls/Unary",
        false,
        false,
        |_, reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let mut reqs = reqs.typed::<Value>();
                let resps = resps.typed::<Value>();
                resps.send(reqs.one().await?).await
            })
        },
    )
    .unwrap();
    inst.register(
        "/synurang.test.Calls/BigResp",
        false,
        false,
        |_, mut reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let _ = reqs.recv_bytes().await?;
                resps.send_bytes(vec![0xAB; 8192]).await
            })
        },
    )
    .unwrap();
    inst.register(
        "/synurang.test.Calls/BigTrailer",
        false,
        false,
        |ctx: Context, mut reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let _ = reqs.recv_bytes().await?;
                ctx.set_trailer("x-huge", vec![b'z'; 8192]);
                resps.send_bytes(enc(1)).await
            })
        },
    )
    .unwrap();
    inst.register(
        "/synurang.test.Calls/BigErrorDetails",
        false,
        false,
        |_, mut reqs: Receiver<Vec<u8>>, _resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let _ = reqs.recv_bytes().await?;
                Err(CallError::new(7, "e".repeat(8192)))
            })
        },
    )
    .unwrap();
    let router = Arc::new(inst.into_router());

    let (s_stream, c_stream) = tokio::io::duplex(64 * 1024);
    let srv_task = tokio::spawn(serve_stream(
        s_stream,
        router,
        IpcServerOptions {
            max_frame_payload: 4096,
            ..Default::default()
        },
        ShutdownHandle::new(),
    ));
    let client = IpcClient::from_stream(
        c_stream,
        IpcClientOptions {
            max_frame_payload: 4096,
            ..Default::default()
        },
    )
    .await
    .unwrap();

    // 1. Oversized server response fails ONLY that call with RESOURCE_EXHAUSTED(8);
    //    connection stays healthy and sibling RPC succeeds.
    let req0 = enc(0);
    let req42 = enc(42);
    let (big_res, sibling_res) = tokio::join!(
        client.unary("/synurang.test.Calls/BigResp", &req0, Default::default()),
        client.unary("/synurang.test.Calls/Unary", &req42, Default::default()),
    );
    assert_eq!(big_res.unwrap_err().code, 8);
    assert_eq!(dec(&sibling_res.unwrap()), 42);
    assert!(client.is_alive());

    // 2. Oversized TERMINAL (huge trailers or huge error details) falls back to INTERNAL(13)
    //    instead of hanging the client or tearing down the connection.
    let err = tokio::time::timeout(
        Duration::from_secs(2),
        client.unary(
            "/synurang.test.Calls/BigTrailer",
            &enc(0),
            Default::default(),
        ),
    )
    .await
    .expect("BigTrailer must not hang")
    .unwrap_err();
    assert_eq!(err.code, 13);

    let err = tokio::time::timeout(
        Duration::from_secs(2),
        client.unary(
            "/synurang.test.Calls/BigErrorDetails",
            &enc(0),
            Default::default(),
        ),
    )
    .await
    .expect("BigErrorDetails must not hang")
    .unwrap_err();
    assert_eq!(err.code, 13);

    // 3. Client-side oversized send is rejected with code 8 without poisoning connection.
    let call = client
        .bidi("/synurang.test.Calls/Unary", Default::default())
        .await
        .unwrap();
    assert_eq!(call.send(&vec![0u8; 8192]).await.unwrap_err().code, 8);
    call.close().await;
    // half_close after close must return CANCELLED (1), not Ok(()).
    assert_eq!(call.half_close().await.unwrap_err().code, 1);

    // Connection still works after all isolated errors.
    assert_eq!(
        dec(&client
            .unary("/synurang.test.Calls/Unary", &enc(99), Default::default())
            .await
            .unwrap()),
        99
    );

    client.close();
    srv_task.await.unwrap().unwrap();
}

#[tokio::test]
async fn drain_escalating_to_force_sends_goaway_force() {
    let router = build_test_router();
    let (s_stream, c_stream) = tokio::io::duplex(64 * 1024);
    let sd = ShutdownHandle::new();
    let srv_task = tokio::spawn(serve_stream(
        s_stream,
        router,
        IpcServerOptions::default(),
        sd.clone(),
    ));

    let client = IpcClient::from_stream(c_stream, IpcClientOptions::default())
        .await
        .unwrap();

    // Start an indefinite Wait call.
    let c_clone = client.clone();
    let in_flight = tokio::spawn(async move {
        c_clone
            .unary("/synurang.test.Calls/Wait", &enc(0), Default::default())
            .await
    });
    tokio::time::sleep(Duration::from_millis(20)).await;

    // First enter graceful drain -> GOAWAY_DRAIN; in-flight call remains running.
    sd.drain();
    tokio::time::sleep(Duration::from_millis(20)).await;
    assert!(client.is_draining());
    assert!(!in_flight.is_finished());

    // Now escalate to force() -> server MUST emit GOAWAY_FORCE and abort in-flight call.
    sd.force();
    let err = tokio::time::timeout(Duration::from_secs(2), in_flight)
        .await
        .expect("in-flight call should fail promptly on drain->force")
        .unwrap()
        .unwrap_err();
    assert_eq!(err.code, 14);
    assert!(
        err.message.contains("forced") || err.message.contains("closed"),
        "unexpected error message: {}",
        err.message
    );
    assert!(!client.is_alive());

    tokio::time::timeout(Duration::from_secs(2), srv_task)
        .await
        .expect("serve_stream should exit promptly after force()")
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn terminal_received_before_timeout_is_not_overwritten_by_watcher() {
    let router = build_test_router();
    let (s_stream, c_stream) = tokio::io::duplex(64 * 1024);
    let srv_task = tokio::spawn(serve_stream(
        s_stream,
        router,
        IpcServerOptions::default(),
        ShutdownHandle::new(),
    ));
    let client = IpcClient::from_stream(c_stream, IpcClientOptions::default())
        .await
        .unwrap();

    // Open a fast unary call with a 35ms timeout, wait 80ms BEFORE calling recv().
    // Because reader_task already processed TERMINAL(0), the watcher must be cancelled
    // and never overwrite TERMINAL(0) with DEADLINE_EXCEEDED(4).
    let call = client
        .open(
            Method::new("/synurang.test.Calls/Unary", false, false),
            CallOptions::default().with_timeout(Duration::from_millis(35)),
        )
        .await
        .unwrap();
    call.send(&enc(555)).await.unwrap();
    call.half_close().await.unwrap();
    tokio::time::sleep(Duration::from_millis(80)).await;

    assert_eq!(dec(&call.recv().await.unwrap().unwrap()), 555);
    assert!(call.recv().await.unwrap().is_none());
    call.close().await;

    client.close();
    srv_task.await.unwrap().unwrap();
}

#[tokio::test]
async fn remote_out_of_range_terminal_code_clamps_to_unknown_and_unknown_kind_closes() {
    // 1. Remote TERMINAL with invalid status code 200 must clamp to UNKNOWN (2).
    let (mut server_io, client_io) = tokio::io::duplex(64 * 1024);
    let fake_server = tokio::spawn(async move {
        let hello = read_frame(&mut server_io, MAX_FRAME_PAYLOAD)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(hello.kind, KIND_HELLO);
        let ack = Frame::hello_ack(0, "", &[]).unwrap();
        write_frame(&mut server_io, &ack, MAX_FRAME_PAYLOAD)
            .await
            .unwrap();
        let open = read_frame(&mut server_io, MAX_FRAME_PAYLOAD)
            .await
            .unwrap()
            .unwrap();
        let bad_term = Frame {
            call_id: open.call_id,
            kind: KIND_TERMINAL,
            payload: vec![200, 0, 0, 0, 0],
        };
        write_frame(&mut server_io, &bad_term, MAX_FRAME_PAYLOAD)
            .await
            .unwrap();
    });
    let client = IpcClient::from_stream(client_io, IpcClientOptions::default())
        .await
        .unwrap();
    let err = client
        .unary("/test/BadCode", &enc(1), Default::default())
        .await
        .unwrap_err();
    assert_eq!(err.code, 2);
    client.close();
    fake_server.await.unwrap();

    // 2. Sending an unknown frame kind to serve_stream closes the connection promptly.
    let router = build_test_router();
    let (s_stream, mut c_stream) = tokio::io::duplex(64 * 1024);
    let srv_task = tokio::spawn(serve_stream(
        s_stream,
        router,
        IpcServerOptions::default(),
        ShutdownHandle::new(),
    ));
    let hello = Frame::hello(0, &[]).unwrap();
    write_frame(&mut c_stream, &hello, MAX_FRAME_PAYLOAD)
        .await
        .unwrap();
    let ack = read_frame(&mut c_stream, MAX_FRAME_PAYLOAD)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(ack.kind, KIND_HELLO_ACK);
    let bogus = Frame {
        call_id: 0,
        kind: 0xEE,
        payload: vec![1, 2, 3],
    };
    write_frame(&mut c_stream, &bogus, MAX_FRAME_PAYLOAD)
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(2), srv_task)
        .await
        .expect("serve_stream should close on unknown frame kind")
        .unwrap()
        .unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn ipc_unix_spawn_and_serve_child() {
    // When re-exec'd by IpcClient::spawn below, SYNURANG_IPC is set to "fd:3".
    if std::env::var(synurang_host::ENV_VAR_IPC).as_deref() == Ok("fd:3") {
        let router = build_test_router();
        IpcServer::serve_child(router, IpcServerOptions::default())
            .await
            .unwrap();
        return;
    }

    let exe = std::env::current_exe().unwrap();
    let mut proc = IpcClient::spawn(
        &exe,
        &[
            "--exact",
            "ipc_unix_spawn_and_serve_child",
            "--test-threads=1",
        ],
        IpcClientOptions::default(),
    )
    .await
    .unwrap();
    assert!(proc.pid() > 0);
    assert!(proc.is_running());

    let client = proc.client();
    run_suite(&client).await;
    client.close();

    let exit_code = proc.wait().unwrap();
    assert_eq!(exit_code, 0);
}

#[tokio::test]
async fn ipc_large_vectored_frames_and_batched_concurrent_unaries() {
    let mut inst = Instance::new(64, 64);
    inst.register(
        "/synurang.test.Calls/RawEcho",
        false,
        false,
        |_, mut reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let first = reqs
                    .recv_bytes()
                    .await?
                    .ok_or_else(|| synurang_call::RpcError::new(3, "missing request"))?;
                resps.send_bytes(first).await
            })
        },
    )
    .unwrap();
    let router = Arc::new(inst.into_router());
    let server = IpcServer::bind("tcp://127.0.0.1:0", router, IpcServerOptions::default())
        .await
        .unwrap();
    let ep = server.local_endpoint().to_string();
    let srv_task = tokio::spawn(server.serve());

    let client = IpcClient::connect(&ep, IpcClientOptions::default())
        .await
        .unwrap();

    // 1. Large payload > 64 KiB (exercises vectored IoSlice writes + progressive FrameReader)
    let big: Vec<u8> = (0..(300 * 1024))
        .map(|i| ((i * 31 + 7) & 0xff) as u8)
        .collect();
    let got = client
        .unary("/synurang.test.Calls/RawEcho", &big, Default::default())
        .await
        .unwrap();
    assert_eq!(got, big);

    // 2. Concurrent burst of mixed small + medium frames (exercises FrameWriter batching)
    let mut handles = Vec::new();
    for i in 0..32u8 {
        let cli = client.clone();
        handles.push(tokio::spawn(async move {
            let payload = vec![i.wrapping_add(1); if i % 4 == 0 { 96 * 1024 } else { 512 }];
            let resp = cli
                .unary("/synurang.test.Calls/RawEcho", &payload, Default::default())
                .await
                .unwrap();
            assert_eq!(resp, payload);
        }));
    }
    for h in handles {
        h.await.unwrap();
    }

    client.close();
    srv_task.abort();
}

#[tokio::test]
async fn peer_write_half_close_with_saturated_outbound_queue_releases_permit_and_drains() {
    use synurang_host::ipc::wire::OpenPayload;
    use tokio::io::AsyncWriteExt;

    let mut inst = Instance::new(8, 8);
    inst.register(
        "/synurang.test.Calls/Unary",
        false,
        false,
        |_, reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let mut reqs = reqs.typed::<Value>();
                let resps = resps.typed::<Value>();
                resps.send(reqs.one().await?).await
            })
        },
    )
    .unwrap();
    inst.register(
        "/synurang.test.Calls/BigFlood",
        false,
        true,
        |_, mut reqs: Receiver<Vec<u8>>, resps: Sender<Vec<u8>>| {
            Box::pin(async move {
                let _ = reqs.recv_bytes().await?;
                let chunk = vec![0xABu8; 32 * 1024];
                for _ in 0..1000 {
                    resps.send_bytes(chunk.clone()).await?;
                }
                Ok(())
            })
        },
    )
    .unwrap();
    let router = Arc::new(inst.into_router());

    // A. Real TCP IpcServer with max_connections = 1:
    //    Client 1 triggers a large server stream, stops reading so kernel send buffer +
    //    OUTBOUND_QUEUE_CAPACITY (256) fill completely, then performs write half-close (SHUT_WR)
    //    while keeping the socket open. Server must exit serve_stream promptly, release the
    //    sole conn_sem permit so Client 2 succeeds, and finish shutdown.drain() cleanly.
    let srv = IpcServer::bind(
        "tcp://127.0.0.1:0",
        router.clone(),
        IpcServerOptions {
            max_connections: 1,
            ..Default::default()
        },
    )
    .await
    .unwrap();
    let ep = srv.local_endpoint().to_string();
    let addr = ep.strip_prefix("tcp://").unwrap().to_string();
    let sd = srv.shutdown_handle();
    let srv_task = tokio::spawn(async move { srv.serve().await });

    let mut raw = tokio::net::TcpStream::connect(&addr).await.unwrap();
    let _ = raw.set_nodelay(true);
    let hello = Frame::hello(0, &[]).unwrap();
    write_frame(&mut raw, &hello, MAX_FRAME_PAYLOAD)
        .await
        .unwrap();
    let ack = read_frame(&mut raw, MAX_FRAME_PAYLOAD)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(ack.kind, KIND_HELLO_ACK);

    let open = Frame::open(
        1,
        &OpenPayload {
            request_stream: false,
            response_stream: true,
            has_shape: true,
            timeout_ms: None,
            path: "/synurang.test.Calls/BigFlood".to_string(),
            metadata: Vec::new(),
        },
    )
    .unwrap();
    write_frame(&mut raw, &open, MAX_FRAME_PAYLOAD)
        .await
        .unwrap();
    write_frame(&mut raw, &Frame::message(1, enc(1)), MAX_FRAME_PAYLOAD)
        .await
        .unwrap();
    write_frame(&mut raw, &Frame::half_close(1), MAX_FRAME_PAYLOAD)
        .await
        .unwrap();

    // Let server saturate the socket send buffer and the 256-frame outbound queue without reading.
    tokio::time::sleep(Duration::from_millis(120)).await;

    // Write half-close ONLY (keep `raw` alive so the server cannot observe read-side reset).
    raw.shutdown().await.unwrap();

    // Client 2 requires the max_connections = 1 permit to be returned promptly.
    let c2 = tokio::time::timeout(
        Duration::from_secs(3),
        IpcClient::connect(&ep, IpcClientOptions::default()),
    )
    .await
    .expect("IpcServer leaked max_connections permit after peer write half-close")
    .unwrap();
    let reply = tokio::time::timeout(
        Duration::from_secs(3),
        c2.unary("/synurang.test.Calls/Unary", &enc(77), Default::default()),
    )
    .await
    .expect("second client unary timed out")
    .unwrap();
    assert_eq!(dec(&reply), 77);

    c2.close();
    sd.drain();
    tokio::time::timeout(Duration::from_secs(3), srv_task)
        .await
        .expect("IpcServer::serve hung during shutdown.drain()")
        .unwrap()
        .unwrap();
    drop(raw);

    // B. shutdown.drain() triggered while outbound queue is saturated, then peer write half-closes:
    //    GOAWAY_DRAIN send must not block indefinitely and serve_stream must exit promptly on EOF.
    let (s_stream, mut c_stream) = tokio::io::duplex(4096);
    let sd2 = ShutdownHandle::new();
    let srv_task2 = tokio::spawn(serve_stream(
        s_stream,
        router,
        IpcServerOptions::default(),
        sd2.clone(),
    ));
    write_frame(&mut c_stream, &hello, MAX_FRAME_PAYLOAD)
        .await
        .unwrap();
    let ack = read_frame(&mut c_stream, MAX_FRAME_PAYLOAD)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(ack.kind, KIND_HELLO_ACK);
    write_frame(&mut c_stream, &open, MAX_FRAME_PAYLOAD)
        .await
        .unwrap();
    write_frame(&mut c_stream, &Frame::message(1, enc(1)), MAX_FRAME_PAYLOAD)
        .await
        .unwrap();
    write_frame(&mut c_stream, &Frame::half_close(1), MAX_FRAME_PAYLOAD)
        .await
        .unwrap();

    // Saturate the 4 KiB duplex buffer + 256-frame outbound channel.
    tokio::time::sleep(Duration::from_millis(80)).await;
    sd2.drain();
    tokio::time::sleep(Duration::from_millis(250)).await;
    // Write half-close while keeping c_stream alive and unread.
    c_stream.shutdown().await.unwrap();

    tokio::time::timeout(Duration::from_secs(3), srv_task2)
        .await
        .expect("serve_stream deadlocked when peer half-closed during saturated drain")
        .unwrap()
        .unwrap();
    drop(c_stream);
}
