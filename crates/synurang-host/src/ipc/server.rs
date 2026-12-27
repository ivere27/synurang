//! Full-duplex multiplexed `SIPC` v1 server serving any `synurang_call::Router`.

use super::{
    endpoint::{open_child_stream, AsyncStream, IpcEndpoint, IpcListener},
    wire::{
        clamp_max_payload, decode_cancel, decode_hello, decode_open, read_frame, write_frame,
        Frame, FrameReader, FrameWriter, GOAWAY_DRAIN, GOAWAY_FORCE, HEADER_LEN, KIND_CANCEL,
        KIND_HALF_CLOSE, KIND_HELLO, KIND_MESSAGE, KIND_OPEN, KIND_TERMINAL, MAX_FRAME_PAYLOAD,
        MAX_HANDSHAKE_PAYLOAD, PROTOCOL_VERSION, WRITE_BATCH_MAX_BYTES, WRITE_BATCH_MAX_FRAMES,
    },
};
use crate::transport::{CancellationToken, Metadata, RpcError, RpcResult};
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use synurang_call::{AsyncCall, Router, RouterEvent};
use tokio::{
    sync::{mpsc, Notify, Semaphore},
    task::{AbortHandle, JoinHandle, JoinSet},
};

const DEFAULT_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);
const DEFAULT_MAX_CONNECTIONS: usize = 1024;
const DEFAULT_MAX_CONCURRENT_CALLS: usize = 1024;
const DEFAULT_MAX_CONNECTION_BUFFER_BYTES: usize = 64 * 1024 * 1024;
const OUTBOUND_QUEUE_CAPACITY: usize = 256;

/// Information presented by a client in its `HELLO` frame.
#[derive(Debug, Clone)]
pub struct HandshakeInfo {
    pub version: u16,
    pub flags: u16,
    pub metadata: Metadata,
}

/// Decision returned by an optional [`HandshakeHandler`].
#[derive(Debug, Clone)]
pub enum HandshakeDecision {
    Accept {
        metadata: Metadata,
    },
    Reject {
        status: u8,
        message: String,
        metadata: Metadata,
    },
}

pub type HandshakeHandler = Arc<dyn Fn(HandshakeInfo) -> HandshakeDecision + Send + Sync>;

#[derive(Clone)]
pub struct IpcServerOptions {
    pub handshake_timeout: Duration,
    pub max_frame_payload: usize,
    pub handshake: Option<HandshakeHandler>,
    pub max_connections: usize,
    pub max_concurrent_calls: usize,
    pub max_connection_buffer_bytes: usize,
}

impl Default for IpcServerOptions {
    fn default() -> Self {
        Self {
            handshake_timeout: DEFAULT_HANDSHAKE_TIMEOUT,
            max_frame_payload: MAX_FRAME_PAYLOAD,
            handshake: None,
            max_connections: DEFAULT_MAX_CONNECTIONS,
            max_concurrent_calls: DEFAULT_MAX_CONCURRENT_CALLS,
            max_connection_buffer_bytes: DEFAULT_MAX_CONNECTION_BUFFER_BYTES,
        }
    }
}

/// Coordinates graceful (`GOAWAY_DRAIN`) or forced (`GOAWAY_FORCE`) shutdown across connections.
#[derive(Clone, Default)]
pub struct ShutdownHandle {
    inner: Arc<ShutdownInner>,
}

#[derive(Default)]
struct ShutdownInner {
    draining: AtomicBool,
    forced: AtomicBool,
    notify: Notify,
}

impl ShutdownHandle {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn drain(&self) {
        if !self.inner.draining.swap(true, Ordering::AcqRel) {
            self.inner.notify.notify_waiters();
        }
    }

    pub fn force(&self) {
        self.inner.draining.store(true, Ordering::Release);
        self.inner.forced.store(true, Ordering::Release);
        self.inner.notify.notify_waiters();
    }

    pub fn is_draining(&self) -> bool {
        self.inner.draining.load(Ordering::Acquire)
    }

    pub fn is_forced(&self) -> bool {
        self.inner.forced.load(Ordering::Acquire)
    }

    pub async fn wait_drain(&self) {
        loop {
            let n = self.inner.notify.notified();
            tokio::pin!(n);
            n.as_mut().enable();
            if self.is_draining() {
                return;
            }
            n.await;
        }
    }

    pub async fn wait_force(&self) {
        loop {
            let n = self.inner.notify.notified();
            tokio::pin!(n);
            n.as_mut().enable();
            if self.is_forced() {
                return;
            }
            n.await;
        }
    }
}

struct ConnectionBuffer {
    used: AtomicUsize,
    limit: usize,
}

impl ConnectionBuffer {
    fn new(limit: usize) -> Self {
        Self {
            used: AtomicUsize::new(0),
            limit: limit.max(1),
        }
    }

    fn try_acquire(self: &Arc<Self>, bytes: usize) -> Option<BufferedBytes> {
        if bytes == 0 {
            return Some(BufferedBytes {
                buf: Arc::clone(self),
                len: 0,
            });
        }
        let mut cur = self.used.load(Ordering::Relaxed);
        loop {
            let next = cur.checked_add(bytes)?;
            if next > self.limit {
                return None;
            }
            match self
                .used
                .compare_exchange_weak(cur, next, Ordering::AcqRel, Ordering::Relaxed)
            {
                Ok(_) => {
                    return Some(BufferedBytes {
                        buf: Arc::clone(self),
                        len: bytes,
                    });
                }
                Err(actual) => cur = actual,
            }
        }
    }
}

struct BufferedBytes {
    buf: Arc<ConnectionBuffer>,
    len: usize,
}

impl Drop for BufferedBytes {
    fn drop(&mut self) {
        if self.len > 0 {
            self.buf.used.fetch_sub(self.len, Ordering::AcqRel);
        }
    }
}

fn build_terminal_frame(
    call_id: u32,
    code: u8,
    details: &[u8],
    trailers: &[(String, Vec<u8>)],
    max_payload: usize,
) -> Frame {
    if let Ok(frame) = Frame::terminal(call_id, code, details, trailers) {
        if frame.payload.len() <= max_payload {
            return frame;
        }
    }
    let fallback_details = RpcError::encode_core_error(13, 0, "Terminal frame exceeds limit");
    if let Ok(frame) = Frame::terminal(call_id, 13, &fallback_details, &[]) {
        if frame.payload.len() <= max_payload {
            return frame;
        }
    }
    Frame {
        call_id,
        kind: KIND_TERMINAL,
        payload: vec![13, 0, 0, 0, 0],
    }
}

async fn send_force_goaway(
    out_tx: &mpsc::Sender<Frame>,
    writer_task: &mut JoinHandle<()>,
    writer_exited: &mut bool,
) {
    if *writer_exited {
        return;
    }
    if let Ok(f) = Frame::goaway(GOAWAY_FORCE, "server forced shutdown") {
        tokio::select! {
            biased;
            _ = writer_task => {
                *writer_exited = true;
            }
            _ = tokio::time::sleep(Duration::from_millis(50)) => {}
            _ = out_tx.send(f) => {}
        }
    }
}

enum DrainGoAwayOutcome {
    Sent,
    TimedOut,
    Forced,
    Closed,
}

async fn send_drain_goaway(
    out_tx: &mpsc::Sender<Frame>,
    writer_task: &mut JoinHandle<()>,
    writer_exited: &mut bool,
    shutdown: &ShutdownHandle,
) -> DrainGoAwayOutcome {
    if *writer_exited {
        return DrainGoAwayOutcome::Closed;
    }
    let Ok(f) = Frame::goaway(GOAWAY_DRAIN, "server shutting down") else {
        return DrainGoAwayOutcome::Sent;
    };
    tokio::select! {
        biased;
        _ = shutdown.wait_force() => DrainGoAwayOutcome::Forced,
        _ = writer_task => {
            *writer_exited = true;
            DrainGoAwayOutcome::Closed
        }
        _ = tokio::time::sleep(Duration::from_millis(200)) => DrainGoAwayOutcome::TimedOut,
        res = out_tx.send(f) => {
            if res.is_ok() {
                DrainGoAwayOutcome::Sent
            } else {
                DrainGoAwayOutcome::Closed
            }
        }
    }
}

async fn send_call_terminal(
    otx: &mpsc::Sender<Frame>,
    frame: Frame,
    shutdown: &ShutdownHandle,
    conn_cancel: &CancellationToken,
) {
    if conn_cancel.is_cancelled() {
        return;
    }
    if shutdown.is_forced() {
        let _ = otx.try_send(frame);
        return;
    }
    tokio::select! {
        biased;
        _ = conn_cancel.cancelled() => {}
        _ = shutdown.wait_force() => {
            let _ = otx.try_send(frame);
        }
        res = otx.reserve() => {
            if let Ok(permit) = res {
                permit.send(frame);
            }
        }
    }
}

async fn send_main_frame(
    out_tx: &mpsc::Sender<Frame>,
    frame: Frame,
    writer_task: &mut JoinHandle<()>,
    writer_exited: &mut bool,
    shutdown: &ShutdownHandle,
) -> bool {
    if *writer_exited {
        return false;
    }
    tokio::select! {
        biased;
        _ = shutdown.wait_force() => false,
        _ = writer_task => {
            *writer_exited = true;
            false
        }
        _ = tokio::time::sleep(Duration::from_secs(2)) => false,
        res = out_tx.send(frame) => res.is_ok(),
    }
}

/// Serves one established `SIPC` v1 connection against `router`.
pub async fn serve_stream<S: AsyncStream>(
    mut stream: S,
    router: Arc<Router>,
    options: IpcServerOptions,
    shutdown: ShutdownHandle,
) -> RpcResult<()> {
    let max_payload = clamp_max_payload(options.max_frame_payload);
    let handshake_max = MAX_HANDSHAKE_PAYLOAD.min(max_payload);
    let max_concurrent_calls = options.max_concurrent_calls.max(1);

    let accepted = tokio::select! {
        biased;
        _ = shutdown.wait_force() => return Ok(()),
        res = tokio::time::timeout(options.handshake_timeout, async {
            let frame = read_frame(&mut stream, handshake_max)
                .await?
                .ok_or_else(|| RpcError::new(14, "Client closed before HELLO"))?;
            if frame.call_id != 0 || frame.kind != KIND_HELLO {
                return Err(RpcError::new(
                    13,
                    format!("Expected HELLO frame, got kind {}", frame.kind),
                ));
            }
            let hello = decode_hello(&frame.payload)?;

            let decision = if shutdown.is_draining() {
                HandshakeDecision::Reject {
                    status: 1,
                    message: "Server is draining".to_string(),
                    metadata: Vec::new(),
                }
            } else if hello.version != PROTOCOL_VERSION {
                HandshakeDecision::Reject {
                    status: 1,
                    message: format!("Unsupported SIPC version {}", hello.version),
                    metadata: Vec::new(),
                }
            } else if let Some(hook) = &options.handshake {
                hook(HandshakeInfo {
                    version: hello.version,
                    flags: hello.flags,
                    metadata: hello.metadata,
                })
            } else {
                HandshakeDecision::Accept {
                    metadata: Vec::new(),
                }
            };

            match decision {
                HandshakeDecision::Reject {
                    status,
                    message,
                    metadata,
                } => {
                    let status = if status == 0 { 1 } else { status };
                    let ack = Frame::hello_ack(status, &message, &metadata)?;
                    let _ = write_frame(&mut stream, &ack, handshake_max).await;
                    Ok(false)
                }
                HandshakeDecision::Accept { metadata } => {
                    let ack = Frame::hello_ack(0, "", &metadata)?;
                    write_frame(&mut stream, &ack, handshake_max).await?;
                    Ok(true)
                }
            }
        }) => res.map_err(|_| RpcError::new(4, "IPC handshake timed out"))??,
    };

    if !accepted {
        return Ok(());
    }

    enum InboundCmd {
        Message(Vec<u8>, BufferedBytes),
        HalfClose,
    }

    struct ActiveServerCall {
        call: Arc<AsyncCall>,
        in_tx: mpsc::UnboundedSender<InboundCmd>,
    }

    struct ServeStreamGuard {
        active_calls: Arc<Mutex<HashMap<u32, ActiveServerCall>>>,
        conn_cancel: CancellationToken,
        writer_abort: AbortHandle,
        finished: bool,
    }

    impl Drop for ServeStreamGuard {
        fn drop(&mut self) {
            if !self.finished {
                self.conn_cancel.cancel();
                let calls: Vec<ActiveServerCall> = self
                    .active_calls
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .drain()
                    .map(|(_, c)| c)
                    .collect();
                for entry in calls {
                    entry.call.cancel(1);
                }
                self.writer_abort.abort();
            }
        }
    }

    struct CallTaskGuard {
        call_id: u32,
        call: Arc<AsyncCall>,
        active_calls: Arc<Mutex<HashMap<u32, ActiveServerCall>>>,
        feeder_abort: AbortHandle,
    }

    impl Drop for CallTaskGuard {
        fn drop(&mut self) {
            self.feeder_abort.abort();
            self.call.cancel(1);
            let mut map = self.active_calls.lock().unwrap_or_else(|e| e.into_inner());
            if map
                .get(&self.call_id)
                .is_some_and(|entry| Arc::ptr_eq(&entry.call, &self.call))
            {
                map.remove(&self.call_id);
            }
        }
    }

    let (reader, writer) = tokio::io::split(stream);
    let mut frame_reader = FrameReader::new(reader, max_payload);
    let (out_tx, mut out_rx) = mpsc::channel::<Frame>(OUTBOUND_QUEUE_CAPACITY);

    let mut writer_task = tokio::spawn(async move {
        let mut frame_writer = FrameWriter::new(writer, max_payload);
        let mut batch: Vec<Frame> = Vec::with_capacity(WRITE_BATCH_MAX_FRAMES);
        while let Some(first) = out_rx.recv().await {
            batch.clear();
            let mut total_bytes = HEADER_LEN + first.payload.len();
            batch.push(first);
            while batch.len() < WRITE_BATCH_MAX_FRAMES && total_bytes < WRITE_BATCH_MAX_BYTES {
                match out_rx.try_recv() {
                    Ok(f) => {
                        total_bytes += HEADER_LEN + f.payload.len();
                        batch.push(f);
                    }
                    Err(_) => break,
                }
            }
            if frame_writer.write_batch(&batch).await.is_err() {
                break;
            }
        }
        let _ = frame_writer.shutdown().await;
    });
    let mut writer_exited = false;

    let active_calls: Arc<Mutex<HashMap<u32, ActiveServerCall>>> =
        Arc::new(Mutex::new(HashMap::new()));
    let conn_buf = Arc::new(ConnectionBuffer::new(options.max_connection_buffer_bytes));
    let conn_cancel = CancellationToken::new();
    let mut stream_guard = ServeStreamGuard {
        active_calls: active_calls.clone(),
        conn_cancel: conn_cancel.clone(),
        writer_abort: writer_task.abort_handle(),
        finished: false,
    };
    let mut call_tasks: JoinSet<()> = JoinSet::new();
    let mut goaway_sent = false;
    let mut peer_closed = false;

    loop {
        while call_tasks.try_join_next().is_some() {}
        let frame_res = if !goaway_sent {
            tokio::select! {
                biased;
                _ = shutdown.wait_drain() => {
                    goaway_sent = true;
                    if shutdown.is_forced() {
                        send_force_goaway(&out_tx, &mut writer_task, &mut writer_exited).await;
                        break;
                    }
                    match send_drain_goaway(&out_tx, &mut writer_task, &mut writer_exited, &shutdown).await {
                        DrainGoAwayOutcome::Sent | DrainGoAwayOutcome::TimedOut => {}
                        DrainGoAwayOutcome::Forced => {
                            send_force_goaway(&out_tx, &mut writer_task, &mut writer_exited).await;
                            break;
                        }
                        DrainGoAwayOutcome::Closed => {
                            peer_closed = true;
                            break;
                        }
                    }
                    if active_calls.lock().unwrap().is_empty() {
                        break;
                    }
                    continue;
                }
                _ = &mut writer_task => {
                    writer_exited = true;
                    peer_closed = true;
                    break;
                }
                res = frame_reader.read_frame() => res,
            }
        } else {
            if active_calls.lock().unwrap().is_empty() {
                break;
            }
            tokio::select! {
                biased;
                _ = shutdown.wait_force() => {
                    send_force_goaway(&out_tx, &mut writer_task, &mut writer_exited).await;
                    break;
                }
                _ = &mut writer_task => {
                    writer_exited = true;
                    peer_closed = true;
                    break;
                }
                _ = call_tasks.join_next(), if !call_tasks.is_empty() => {
                    if active_calls.lock().unwrap().is_empty() {
                        break;
                    }
                    continue;
                }
                res = frame_reader.read_frame() => res,
            }
        };

        let frame = match frame_res {
            Ok(Some(f)) => f,
            Ok(None) | Err(_) => {
                peer_closed = true;
                break;
            }
        };

        match frame.kind {
            KIND_OPEN => {
                let call_id = frame.call_id;
                if call_id == 0 {
                    continue;
                }
                if shutdown.is_draining() {
                    let details = RpcError::encode_core_error(14, 0, "Server is draining");
                    let t = build_terminal_frame(call_id, 14, &details, &[], max_payload);
                    if !send_main_frame(&out_tx, t, &mut writer_task, &mut writer_exited, &shutdown)
                        .await
                    {
                        if shutdown.is_forced() {
                            send_force_goaway(&out_tx, &mut writer_task, &mut writer_exited).await;
                        } else {
                            peer_closed = true;
                        }
                        break;
                    }
                    continue;
                }
                let open = match decode_open(&frame.payload) {
                    Ok(o) => o,
                    Err(err) => {
                        let details = RpcError::encode_core_error(3, 0, &err.message);
                        let t = build_terminal_frame(call_id, 3, &details, &[], max_payload);
                        if !send_main_frame(
                            &out_tx,
                            t,
                            &mut writer_task,
                            &mut writer_exited,
                            &shutdown,
                        )
                        .await
                        {
                            if shutdown.is_forced() {
                                send_force_goaway(&out_tx, &mut writer_task, &mut writer_exited)
                                    .await;
                            } else {
                                peer_closed = true;
                            }
                            break;
                        }
                        continue;
                    }
                };

                // Validate duplicate call_id and max_concurrent_calls BEFORE invoking router.open.
                let reject = {
                    let map = active_calls.lock().unwrap();
                    if map.contains_key(&call_id) {
                        Some((3u8, "Duplicate call_id"))
                    } else if map.len() >= max_concurrent_calls {
                        Some((8u8, "Too many concurrent IPC calls on connection"))
                    } else {
                        None
                    }
                };
                if let Some((code, msg)) = reject {
                    let details = RpcError::encode_core_error(i32::from(code), 0, msg);
                    let t = build_terminal_frame(call_id, code, &details, &[], max_payload);
                    if !send_main_frame(&out_tx, t, &mut writer_task, &mut writer_exited, &shutdown)
                        .await
                    {
                        if shutdown.is_forced() {
                            send_force_goaway(&out_tx, &mut writer_task, &mut writer_exited).await;
                        } else {
                            peer_closed = true;
                        }
                        break;
                    }
                    continue;
                }

                let shape = open
                    .has_shape
                    .then_some((open.request_stream, open.response_stream));
                let (call, task) = router.open(&open.path, shape, open.timeout_ms, open.metadata);
                let call = Arc::new(call);
                let (in_tx, mut in_rx) = mpsc::unbounded_channel::<InboundCmd>();
                active_calls.lock().unwrap().insert(
                    call_id,
                    ActiveServerCall {
                        call: call.clone(),
                        in_tx,
                    },
                );

                if let Some(fut) = task {
                    tokio::spawn(fut);
                }

                let otx = out_tx.clone();
                let map_ref = active_calls.clone();
                let call_shutdown = shutdown.clone();
                let call_conn_cancel = conn_cancel.clone();
                let timeout_ms = open.timeout_ms.filter(|&ms| ms > 0);
                call_tasks.spawn(async move {
                    let in_call = call.clone();
                    let feeder = tokio::spawn(async move {
                        while let Some(cmd) = in_rx.recv().await {
                            match cmd {
                                InboundCmd::Message(bytes, lease) => {
                                    let res = in_call.send(bytes).await;
                                    drop(lease);
                                    if res.is_err() {
                                        break;
                                    }
                                }
                                InboundCmd::HalfClose => {
                                    in_call.half_close();
                                    break;
                                }
                            }
                        }
                    });
                    let _task_guard = CallTaskGuard {
                        call_id,
                        call: call.clone(),
                        active_calls: map_ref.clone(),
                        feeder_abort: feeder.abort_handle(),
                    };
                    let mut timer = timeout_ms
                        .and_then(|ms| {
                            tokio::time::Instant::now().checked_add(Duration::from_millis(ms))
                        })
                        .map(|dl| Box::pin(tokio::time::sleep_until(dl)));
                    let mut timed_out = false;
                    loop {
                        let ev = if let Some(sleep) = timer.as_mut().filter(|_| !timed_out) {
                            tokio::select! {
                                biased;
                                _ = call_conn_cancel.cancelled() => {
                                    call.cancel(1);
                                    break;
                                }
                                ev = call.next_event() => ev,
                                _ = sleep => {
                                    timed_out = true;
                                    call.cancel(4);
                                    continue;
                                }
                            }
                        } else {
                            tokio::select! {
                                biased;
                                _ = call_conn_cancel.cancelled() => {
                                    call.cancel(1);
                                    break;
                                }
                                ev = call.next_event() => ev,
                            }
                        };
                        match ev {
                            RouterEvent::Message(bytes) => {
                                if bytes.len() > max_payload {
                                    call.cancel(8);
                                    let msg = format!(
                                        "Response payload {} exceeds frame limit {max_payload}",
                                        bytes.len()
                                    );
                                    let details = RpcError::encode_core_error(8, 0, &msg);
                                    let term = build_terminal_frame(
                                        call_id,
                                        8,
                                        &details,
                                        &[],
                                        max_payload,
                                    );
                                    {
                                        let mut map = map_ref.lock().unwrap();
                                        if map
                                            .get(&call_id)
                                            .is_some_and(|e| Arc::ptr_eq(&e.call, &call))
                                        {
                                            map.remove(&call_id);
                                        }
                                    }
                                    send_call_terminal(
                                        &otx,
                                        term,
                                        &call_shutdown,
                                        &call_conn_cancel,
                                    )
                                    .await;
                                    break;
                                }
                                let sent = tokio::select! {
                                    biased;
                                    _ = call_conn_cancel.cancelled() => false,
                                    _ = call_shutdown.wait_force() => false,
                                    res = otx.send(Frame::message(call_id, bytes)) => res.is_ok(),
                                };
                                if !sent {
                                    call.cancel(1);
                                    break;
                                }
                            }
                            RouterEvent::Terminal { result, trailers } => {
                                let frame = match result {
                                    Ok(()) => build_terminal_frame(
                                        call_id,
                                        0,
                                        &[],
                                        &trailers,
                                        max_payload,
                                    ),
                                    Err(err) => {
                                        let code = if (1..=16).contains(&err.code) {
                                            err.code as u8
                                        } else {
                                            2
                                        };
                                        let encoded_fallback;
                                        let details: &[u8] =
                                            if err.details.is_empty() && !err.message.is_empty() {
                                                encoded_fallback = RpcError::encode_core_error(
                                                    i32::from(code),
                                                    0,
                                                    &err.message,
                                                );
                                                &encoded_fallback
                                            } else {
                                                &err.details
                                            };
                                        build_terminal_frame(
                                            call_id,
                                            code,
                                            details,
                                            &trailers,
                                            max_payload,
                                        )
                                    }
                                };
                                // Remove from active_calls BEFORE sending TERMINAL so immediate
                                // call_id reuse by the client cannot race with this call's cleanup.
                                {
                                    let mut map = map_ref.lock().unwrap();
                                    if map
                                        .get(&call_id)
                                        .is_some_and(|e| Arc::ptr_eq(&e.call, &call))
                                    {
                                        map.remove(&call_id);
                                    }
                                }
                                send_call_terminal(&otx, frame, &call_shutdown, &call_conn_cancel)
                                    .await;
                                break;
                            }
                        }
                    }
                });
            }
            KIND_MESSAGE => {
                let target = {
                    let map = active_calls.lock().unwrap();
                    map.get(&frame.call_id)
                        .map(|entry| (entry.call.clone(), entry.in_tx.clone()))
                };
                if let Some((call, in_tx)) = target {
                    if let Some(lease) = conn_buf.try_acquire(frame.payload.len()) {
                        let _ = in_tx.send(InboundCmd::Message(frame.payload, lease));
                    } else {
                        call.cancel_with_error(synurang_call::RpcError::new(
                            8,
                            "Connection inbound buffer limit exceeded",
                        ));
                    }
                }
            }
            KIND_HALF_CLOSE => {
                if let Some(entry) = active_calls.lock().unwrap().get(&frame.call_id) {
                    let _ = entry.in_tx.send(InboundCmd::HalfClose);
                }
            }
            KIND_CANCEL => {
                let call = active_calls
                    .lock()
                    .unwrap()
                    .get(&frame.call_id)
                    .map(|e| e.call.clone());
                if let Some(call) = call {
                    call.cancel(decode_cancel(&frame.payload));
                }
            }
            _ => {
                peer_closed = true;
                break;
            }
        }

        if goaway_sent && active_calls.lock().unwrap().is_empty() {
            break;
        }
    }

    if shutdown.is_forced() {
        conn_cancel.cancel();
        let calls: Vec<ActiveServerCall> = active_calls
            .lock()
            .unwrap()
            .drain()
            .map(|(_, c)| c)
            .collect();
        for entry in calls {
            entry.call.cancel(14);
        }
    } else if peer_closed || writer_exited {
        // Peer disconnected (before or during drain) or writer failed: unblock any
        // call tasks waiting on a saturated outbound queue BEFORE joining them.
        conn_cancel.cancel();
        let calls: Vec<ActiveServerCall> = active_calls
            .lock()
            .unwrap()
            .drain()
            .map(|(_, c)| c)
            .collect();
        for entry in calls {
            entry.call.cancel(1);
        }
        if !writer_exited {
            writer_task.abort();
            let _ = (&mut writer_task).await;
            writer_exited = true;
        }
    } else {
        // Graceful drain: wait for finishing call tasks to enqueue their final TERMINALs,
        // while continuing to watch force shutdown, writer exit, and peer EOF so a stalled
        // peer cannot deadlock connection shutdown.
        while !call_tasks.is_empty() {
            tokio::select! {
                biased;
                _ = shutdown.wait_force() => {
                    send_force_goaway(&out_tx, &mut writer_task, &mut writer_exited).await;
                    conn_cancel.cancel();
                    let calls: Vec<ActiveServerCall> = active_calls
                        .lock()
                        .unwrap()
                        .drain()
                        .map(|(_, c)| c)
                        .collect();
                    for entry in calls {
                        entry.call.cancel(14);
                    }
                    break;
                }
                _ = &mut writer_task, if !writer_exited => {
                    writer_exited = true;
                    conn_cancel.cancel();
                    break;
                }
                res = frame_reader.read_frame() => {
                    if matches!(res, Ok(None) | Err(_)) {
                        conn_cancel.cancel();
                        if !writer_exited {
                            writer_task.abort();
                            let _ = (&mut writer_task).await;
                            writer_exited = true;
                        }
                        break;
                    }
                }
                _ = call_tasks.join_next() => {}
            }
        }
    }

    while call_tasks.join_next().await.is_some() {}
    drop(out_tx);
    if !writer_exited
        && tokio::time::timeout(Duration::from_millis(500), &mut writer_task)
            .await
            .is_err()
    {
        writer_task.abort();
        let _ = (&mut writer_task).await;
    }
    stream_guard.finished = true;
    Ok(())
}

fn is_transient_accept_error(err: &std::io::Error) -> bool {
    use std::io::ErrorKind;
    if matches!(
        err.kind(),
        ErrorKind::ConnectionRefused
            | ErrorKind::ConnectionAborted
            | ErrorKind::ConnectionReset
            | ErrorKind::Interrupted
            | ErrorKind::WouldBlock
            | ErrorKind::TimedOut
    ) {
        return true;
    }
    #[cfg(unix)]
    if let Some(code) = err.raw_os_error() {
        if matches!(
            code,
            libc::EMFILE
                | libc::ENFILE
                | libc::ENOBUFS
                | libc::ENOMEM
                | libc::ECONNABORTED
                | libc::EINTR
        ) {
            return true;
        }
    }
    #[cfg(windows)]
    if let Some(code) = err.raw_os_error() {
        // ERROR_NO_DATA (232), ERROR_PIPE_CONNECTED (535), ERROR_OPERATION_ABORTED (995),
        // WSAEMFILE (10024), WSAECONNRESET (10054), WSAENOBUFS (10055)
        if matches!(code, 232 | 535 | 995 | 10024 | 10054 | 10055) {
            return true;
        }
    }
    false
}

/// N:1 IPC / TCP server wrapping [`IpcListener`] and [`Router`].
pub struct IpcServer {
    listener: IpcListener,
    router: Arc<Router>,
    options: IpcServerOptions,
    shutdown: ShutdownHandle,
}

impl IpcServer {
    pub async fn bind(
        endpoint: &str,
        router: Arc<Router>,
        options: IpcServerOptions,
    ) -> RpcResult<Self> {
        let ep = IpcEndpoint::parse(endpoint)?;
        let listener = IpcListener::bind(&ep).await?;
        Ok(Self {
            listener,
            router,
            options,
            shutdown: ShutdownHandle::new(),
        })
    }

    pub fn local_endpoint(&self) -> &str {
        self.listener.local_endpoint()
    }

    pub fn shutdown_handle(&self) -> ShutdownHandle {
        self.shutdown.clone()
    }

    /// Runs the accept loop until [`ShutdownHandle::drain`] or [`ShutdownHandle::force`] is called,
    /// then waits for active connections to drain.
    pub async fn serve(mut self) -> RpcResult<()> {
        let max_conns = self.options.max_connections.max(1);
        let conn_sem = Arc::new(Semaphore::new(max_conns));
        let mut conns: JoinSet<()> = JoinSet::new();
        let mut accept_error: Option<RpcError> = None;

        loop {
            while conns.try_join_next().is_some() {}
            let permit = tokio::select! {
                biased;
                _ = self.shutdown.wait_drain() => break,
                res = conn_sem.clone().acquire_owned() => match res {
                    Ok(p) => p,
                    Err(_) => break,
                },
            };
            tokio::select! {
                biased;
                _ = self.shutdown.wait_drain() => {
                    drop(permit);
                    break;
                }
                res = self.listener.accept_io() => {
                    match res {
                        Ok(stream) => {
                            let router = self.router.clone();
                            let opts = self.options.clone();
                            let sd = self.shutdown.clone();
                            conns.spawn(async move {
                                let _permit = permit;
                                let _ = serve_stream(stream, router, opts, sd).await;
                            });
                        }
                        Err(err) if is_transient_accept_error(&err) => {
                            drop(permit);
                            tokio::select! {
                                biased;
                                _ = self.shutdown.wait_drain() => break,
                                _ = tokio::time::sleep(Duration::from_millis(20)) => {}
                            }
                        }
                        Err(err) => {
                            drop(permit);
                            self.shutdown.drain();
                            accept_error = Some(RpcError::new(14, format!("IPC accept failed: {err}")));
                            break;
                        }
                    }
                }
            }
        }
        drop(self.listener);
        while conns.join_next().await.is_some() {}
        match accept_error {
            Some(err) => Err(err),
            None => Ok(()),
        }
    }

    /// Child-side entrypoint for 1:1 `IpcClient::spawn` processes reading `SYNURANG_IPC`.
    pub async fn serve_child(router: Arc<Router>, options: IpcServerOptions) -> RpcResult<()> {
        Self::serve_child_with_shutdown(router, options, ShutdownHandle::new()).await
    }

    /// Child-side entrypoint for 1:1 `IpcClient::spawn` processes with an explicit [`ShutdownHandle`].
    pub async fn serve_child_with_shutdown(
        router: Arc<Router>,
        options: IpcServerOptions,
        shutdown: ShutdownHandle,
    ) -> RpcResult<()> {
        let stream = open_child_stream().await?;
        serve_stream(stream, router, options, shutdown).await
    }
}
