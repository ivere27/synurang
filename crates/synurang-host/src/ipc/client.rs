//! Full-duplex multiplexed `SIPC` v1 client (`IpcClient`, `IpcCall`, `IpcProcess`).

use super::{
    endpoint::{connect_endpoint, spawn_child_stream, AsyncStream, IpcEndpoint},
    wire::{
        clamp_max_payload, decode_goaway, decode_hello_ack, decode_terminal, read_frame,
        write_frame, Frame, FrameReader, FrameWriter, HelloAckPayload, OpenPayload, GOAWAY_FORCE,
        HEADER_LEN, KIND_GOAWAY, KIND_HELLO_ACK, KIND_MESSAGE, KIND_TERMINAL, MAX_FRAME_PAYLOAD,
        MAX_HANDSHAKE_PAYLOAD, PROTOCOL_VERSION, WRITE_BATCH_MAX_BYTES, WRITE_BATCH_MAX_FRAMES,
    },
};
use crate::transport::{
    CallOptions, CallStream, CancellationToken, Metadata, Method, RpcError, RpcResult, Transport,
};
use std::{
    collections::HashMap,
    ffi::OsStr,
    process::Child,
    sync::{
        atomic::{AtomicBool, AtomicU32, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use tokio::sync::mpsc;

const DEFAULT_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);
const OUTBOUND_QUEUE_CAPACITY: usize = 256;

#[derive(Debug, Clone)]
pub struct IpcClientOptions {
    pub hello_metadata: Metadata,
    pub handshake_timeout: Duration,
    pub max_frame_payload: usize,
}

impl Default for IpcClientOptions {
    fn default() -> Self {
        Self {
            hello_metadata: Vec::new(),
            handshake_timeout: DEFAULT_HANDSHAKE_TIMEOUT,
            max_frame_payload: MAX_FRAME_PAYLOAD,
        }
    }
}

enum CallEvent {
    Message(Vec<u8>),
    Terminal {
        result: RpcResult<()>,
        trailers: Metadata,
    },
}

struct ActiveCall {
    tx: mpsc::UnboundedSender<CallEvent>,
    request_closed: Arc<AtomicBool>,
    server_terminated: Arc<AtomicBool>,
    watch_stop: CancellationToken,
}

struct ClientInner {
    out_tx: Mutex<Option<mpsc::Sender<Frame>>>,
    next_id: AtomicU32,
    calls: Mutex<HashMap<u32, ActiveCall>>,
    alive: AtomicBool,
    draining: AtomicBool,
    hello_ack: HelloAckPayload,
    max_frame_payload: usize,
    shutdown: CancellationToken,
    shutdown_hook: Option<Arc<dyn Fn() + Send + Sync>>,
}

impl Drop for ClientInner {
    fn drop(&mut self) {
        self.alive.store(false, Ordering::Release);
        *self.out_tx.lock().unwrap() = None;
        self.shutdown.cancel();
        if let Some(hook) = &self.shutdown_hook {
            hook();
        }
    }
}

impl ClientInner {
    async fn send_frame(&self, frame: Frame) -> RpcResult<()> {
        if frame.payload.len() > self.max_frame_payload {
            return Err(RpcError::new(
                8,
                format!(
                    "IPC frame size {} exceeds limit {}",
                    frame.payload.len(),
                    self.max_frame_payload
                ),
            ));
        }
        if !self.alive.load(Ordering::Acquire) {
            return Err(RpcError::new(14, "IPC connection closed"));
        }
        let tx = {
            let guard = self.out_tx.lock().unwrap();
            guard.clone()
        };
        let Some(tx) = tx else {
            return Err(RpcError::new(14, "IPC connection closed"));
        };
        tokio::select! {
            biased;
            _ = self.shutdown.cancelled() => Err(RpcError::new(14, "IPC connection closed")),
            res = tx.send(frame) => res.map_err(|_| RpcError::new(14, "IPC connection closed")),
        }
    }

    fn send_cancel(&self, frame: Frame) {
        if !self.alive.load(Ordering::Acquire) {
            return;
        }
        let tx = {
            let guard = self.out_tx.lock().unwrap();
            guard.clone()
        };
        let Some(tx) = tx else {
            return;
        };
        if let Err(mpsc::error::TrySendError::Full(frame)) = tx.try_send(frame) {
            if let Ok(handle) = tokio::runtime::Handle::try_current() {
                let shutdown = self.shutdown.clone();
                handle.spawn(async move {
                    tokio::select! {
                        biased;
                        _ = shutdown.cancelled() => {}
                        _ = tx.send(frame) => {}
                    }
                });
            }
        }
    }

    fn fail_all(&self, err: RpcError) {
        if !self.alive.swap(false, Ordering::AcqRel) {
            return;
        }
        *self.out_tx.lock().unwrap() = None;
        let calls: Vec<ActiveCall> = {
            let mut map = self.calls.lock().unwrap();
            map.drain().map(|(_, v)| v).collect()
        };
        for call in calls {
            call.request_closed.store(true, Ordering::Release);
            call.watch_stop.cancel();
            let _ = call.tx.send(CallEvent::Terminal {
                result: Err(err.clone()),
                trailers: Vec::new(),
            });
        }
        self.shutdown.cancel();
        if let Some(hook) = &self.shutdown_hook {
            hook();
        }
    }
}

/// Cloneable multiplexed client over any `SIPC` v1 byte stream.
#[derive(Clone)]
pub struct IpcClient {
    inner: Arc<ClientInner>,
}

impl IpcClient {
    /// Performs the `HELLO` / `HELLO_ACK` handshake on an established stream.
    pub async fn from_stream<S: AsyncStream>(
        stream: S,
        options: IpcClientOptions,
    ) -> RpcResult<Self> {
        Self::from_stream_with_shutdown(stream, options, None).await
    }

    async fn from_stream_with_shutdown<S: AsyncStream>(
        mut stream: S,
        options: IpcClientOptions,
        shutdown_hook: Option<Arc<dyn Fn() + Send + Sync>>,
    ) -> RpcResult<Self> {
        let max_payload = clamp_max_payload(options.max_frame_payload);
        let handshake_max = MAX_HANDSHAKE_PAYLOAD.min(max_payload);
        let hello = Frame::hello(0, &options.hello_metadata)?;
        let ack = tokio::time::timeout(options.handshake_timeout, async {
            write_frame(&mut stream, &hello, handshake_max).await?;
            let frame = read_frame(&mut stream, handshake_max)
                .await?
                .ok_or_else(|| RpcError::new(14, "IPC server closed before HELLO_ACK"))?;
            if frame.call_id != 0 || frame.kind != KIND_HELLO_ACK {
                return Err(RpcError::new(
                    13,
                    format!("Unexpected handshake frame kind {}", frame.kind),
                ));
            }
            decode_hello_ack(&frame.payload)
        })
        .await
        .map_err(|_| RpcError::new(4, "IPC handshake timed out"))??;

        if ack.version != PROTOCOL_VERSION {
            return Err(RpcError::new(
                13,
                format!("Unsupported SIPC version {}", ack.version),
            ));
        }
        if ack.status != 0 {
            let msg = if ack.message.is_empty() {
                format!("IPC handshake rejected (status={})", ack.status)
            } else {
                ack.message
            };
            return Err(RpcError::new(7, msg));
        }

        let (reader, writer) = tokio::io::split(stream);
        let (out_tx, mut out_rx) = mpsc::channel::<Frame>(OUTBOUND_QUEUE_CAPACITY);
        let shutdown = CancellationToken::new();

        let inner = Arc::new(ClientInner {
            out_tx: Mutex::new(Some(out_tx)),
            next_id: AtomicU32::new(1),
            calls: Mutex::new(HashMap::new()),
            alive: AtomicBool::new(true),
            draining: AtomicBool::new(false),
            hello_ack: ack,
            max_frame_payload: max_payload,
            shutdown: shutdown.clone(),
            shutdown_hook,
        });

        let w_inner = Arc::downgrade(&inner);
        let w_shutdown = shutdown.clone();
        tokio::spawn(async move {
            let mut frame_writer = FrameWriter::new(writer, max_payload);
            let mut batch: Vec<Frame> = Vec::with_capacity(WRITE_BATCH_MAX_FRAMES);
            loop {
                batch.clear();
                let first = tokio::select! {
                    biased;
                    _ = w_shutdown.cancelled() => break,
                    frame = out_rx.recv() => match frame {
                        Some(f) => f,
                        None => break,
                    }
                };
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
                let write_res = tokio::select! {
                    biased;
                    _ = w_shutdown.cancelled() => break,
                    res = frame_writer.write_batch(&batch) => res,
                };
                if let Err(err) = write_res {
                    if let Some(strong) = w_inner.upgrade() {
                        strong.fail_all(err);
                    }
                    break;
                }
            }
            let _ = tokio::select! {
                biased;
                _ = w_shutdown.cancelled() => Ok(()),
                res = frame_writer.shutdown() => res,
            };
        });

        let r_inner = Arc::downgrade(&inner);
        let r_shutdown = shutdown;
        tokio::spawn(async move {
            let mut frame_reader = FrameReader::new(reader, max_payload);
            loop {
                let frame = tokio::select! {
                    biased;
                    _ = r_shutdown.cancelled() => return,
                    res = frame_reader.read_frame() => match res {
                        Ok(Some(f)) => f,
                        Ok(None) => {
                            if let Some(strong) = r_inner.upgrade() {
                                strong.fail_all(RpcError::new(14, "IPC connection closed"));
                            }
                            return;
                        }
                        Err(err) => {
                            if let Some(strong) = r_inner.upgrade() {
                                strong.fail_all(err);
                            }
                            return;
                        }
                    }
                };

                let Some(strong) = r_inner.upgrade() else {
                    return;
                };

                match frame.kind {
                    KIND_MESSAGE => {
                        let mut calls = strong.calls.lock().unwrap();
                        if let Some(entry) = calls.get(&frame.call_id) {
                            if entry.tx.send(CallEvent::Message(frame.payload)).is_err() {
                                calls.remove(&frame.call_id);
                            }
                        }
                    }
                    KIND_TERMINAL => {
                        let entry = {
                            let mut calls = strong.calls.lock().unwrap();
                            let entry = calls.remove(&frame.call_id);
                            if let Some(ref e) = entry {
                                e.server_terminated.store(true, Ordering::Release);
                                e.request_closed.store(true, Ordering::Release);
                            }
                            entry
                        };
                        if let Some(entry) = entry {
                            entry.watch_stop.cancel();
                            let event = match decode_terminal(&frame.payload) {
                                Ok(term) => {
                                    let result = if term.code == 0 {
                                        Ok(())
                                    } else {
                                        Err(RpcError::terminal(i32::from(term.code), term.details))
                                    };
                                    CallEvent::Terminal {
                                        result,
                                        trailers: term.trailers,
                                    }
                                }
                                Err(err) => CallEvent::Terminal {
                                    result: Err(err),
                                    trailers: Vec::new(),
                                },
                            };
                            let _ = entry.tx.send(event);
                        }
                    }
                    KIND_GOAWAY if frame.call_id == 0 => {
                        strong.draining.store(true, Ordering::Release);
                        if let Ok(go) = decode_goaway(&frame.payload) {
                            if go.reason == GOAWAY_FORCE {
                                let msg = if go.message.is_empty() {
                                    "Server forced shutdown".to_string()
                                } else {
                                    go.message
                                };
                                strong.fail_all(RpcError::new(14, msg));
                                return;
                            }
                        }
                    }
                    _ => {}
                }
            }
        });

        Ok(Self { inner })
    }

    /// Connects to `unix://`, `tcp://`, or `pipe://` and completes the `SIPC` v1 handshake.
    pub async fn connect(endpoint: &str, options: IpcClientOptions) -> RpcResult<Self> {
        let ep = IpcEndpoint::parse(endpoint)?;
        let mut stream = connect_endpoint(&ep).await?;
        let hook = stream.take_shutdown_hook();
        Self::from_stream_with_shutdown(stream, options, hook).await
    }

    /// Spawns a 1:1 child process over Unix `socketpair` / Windows named pipe.
    pub async fn spawn<S: AsRef<OsStr>>(
        executable: impl AsRef<OsStr>,
        args: &[S],
        options: IpcClientOptions,
    ) -> RpcResult<IpcProcess> {
        struct ChildGuard(Option<Child>);
        impl Drop for ChildGuard {
            fn drop(&mut self) {
                if let Some(mut child) = self.0.take() {
                    let _ = child.kill();
                    let _ = child.wait();
                }
            }
        }

        let (child, mut stream) =
            spawn_child_stream(executable, args, options.handshake_timeout).await?;
        let mut guard = ChildGuard(Some(child));
        let hook = stream.take_shutdown_hook();
        let client = Self::from_stream_with_shutdown(stream, options, hook).await?;
        let child = guard.0.take().unwrap();
        Ok(IpcProcess { child, client })
    }

    pub fn is_alive(&self) -> bool {
        self.inner.alive.load(Ordering::Acquire)
    }

    pub fn is_draining(&self) -> bool {
        self.inner.draining.load(Ordering::Acquire)
    }

    pub fn hello_metadata(&self) -> &[(String, Vec<u8>)] {
        &self.inner.hello_ack.metadata
    }

    pub fn close(&self) {
        self.inner.fail_all(RpcError::new(14, "IPC client closed"));
    }
}

struct IpcCallInner {
    client: Arc<ClientInner>,
    call_id: u32,
    request_closed: Arc<AtomicBool>,
    server_terminated: Arc<AtomicBool>,
    rx: tokio::sync::Mutex<mpsc::UnboundedReceiver<CallEvent>>,
    send_mu: tokio::sync::Mutex<()>,
    state: Mutex<IpcCallState>,
    watch_stop: CancellationToken,
}

struct IpcCallState {
    ended: bool,
    closed: bool,
    half_closed: bool,
    terminal: Option<RpcResult<()>>,
    trailers: Metadata,
}

impl Drop for IpcCallInner {
    fn drop(&mut self) {
        self.watch_stop.cancel();
        let should_cancel = {
            let mut st = self.state.lock().unwrap();
            let send = !st.ended && !st.closed && !self.server_terminated.load(Ordering::Acquire);
            st.closed = true;
            send
        };
        if should_cancel
            && self
                .client
                .calls
                .lock()
                .unwrap()
                .remove(&self.call_id)
                .is_some()
        {
            self.client.send_cancel(Frame::cancel(self.call_id, 1));
        }
    }
}

/// Active multiplexed call on an [`IpcClient`].
#[derive(Clone)]
pub struct IpcCall {
    inner: Arc<IpcCallInner>,
}

impl IpcCall {
    fn check_send_open(&self) -> RpcResult<()> {
        let st = self.inner.state.lock().unwrap();
        if let Some(Err(err)) = &st.terminal {
            return Err(err.clone());
        }
        if st.closed {
            return Err(RpcError::status(1));
        }
        if st.ended || st.half_closed || self.inner.request_closed.load(Ordering::Acquire) {
            return Err(RpcError::request_closed());
        }
        Ok(())
    }
}

impl CallStream for IpcCall {
    async fn send(&self, bytes: &[u8]) -> RpcResult<()> {
        if bytes.len() > self.inner.client.max_frame_payload {
            return Err(RpcError::new(
                8,
                format!(
                    "IPC frame size {} exceeds limit {}",
                    bytes.len(),
                    self.inner.client.max_frame_payload
                ),
            ));
        }
        let _guard = self.inner.send_mu.lock().await;
        self.check_send_open()?;
        self.inner
            .client
            .send_frame(Frame::message(self.inner.call_id, bytes.to_vec()))
            .await
    }

    async fn half_close(&self) -> RpcResult<()> {
        let _guard = self.inner.send_mu.lock().await;
        {
            let mut st = self.inner.state.lock().unwrap();
            if let Some(Err(err)) = &st.terminal {
                return Err(err.clone());
            }
            if st.closed {
                return Err(RpcError::status(1));
            }
            if st.half_closed || st.ended || self.inner.request_closed.load(Ordering::Acquire) {
                return Ok(());
            }
            st.half_closed = true;
        }
        self.inner
            .client
            .send_frame(Frame::half_close(self.inner.call_id))
            .await
    }

    async fn recv(&self) -> RpcResult<Option<Vec<u8>>> {
        let mut rx = self
            .inner
            .rx
            .try_lock()
            .map_err(|_| RpcError::new(9, "Only one receive may be pending per call"))?;
        {
            let st = self.inner.state.lock().unwrap();
            if let Some(term) = &st.terminal {
                return match term {
                    Ok(()) => Ok(None),
                    Err(err) => Err(err.clone()),
                };
            }
        }
        match rx.recv().await {
            Some(CallEvent::Message(bytes)) => Ok(Some(bytes)),
            Some(CallEvent::Terminal { result, trailers }) => {
                let mut st = self.inner.state.lock().unwrap();
                st.ended = true;
                st.trailers = trailers;
                if st.terminal.is_none() {
                    st.terminal = Some(result.clone());
                }
                self.inner.watch_stop.cancel();
                match st.terminal.clone().unwrap() {
                    Ok(()) => Ok(None),
                    Err(err) => Err(err),
                }
            }
            None => {
                let mut st = self.inner.state.lock().unwrap();
                st.ended = true;
                self.inner.watch_stop.cancel();
                let err = st
                    .terminal
                    .clone()
                    .unwrap_or_else(|| Err(RpcError::new(14, "IPC stream closed")));
                match err {
                    Ok(()) => Ok(None),
                    Err(e) => Err(e),
                }
            }
        }
    }

    fn cancel(&self) {
        self.cancel_with_code(1);
    }

    fn cancel_with_code(&self, code: i32) {
        let code = if (1..=16).contains(&code) { code } else { 1 };
        if self.inner.server_terminated.load(Ordering::Acquire) {
            return;
        }
        let entry = self
            .inner
            .client
            .calls
            .lock()
            .unwrap()
            .remove(&self.inner.call_id);
        if self.inner.server_terminated.load(Ordering::Acquire) {
            return;
        }
        let Some(entry) = entry else {
            return;
        };
        let should_send = {
            let mut st = self.inner.state.lock().unwrap();
            if st.ended || st.terminal.is_some() {
                false
            } else {
                st.ended = true;
                st.terminal = Some(Err(RpcError::status(code)));
                true
            }
        };
        if should_send {
            self.inner.request_closed.store(true, Ordering::Release);
            self.inner.watch_stop.cancel();
            let _ = entry.tx.send(CallEvent::Terminal {
                result: Err(RpcError::status(code)),
                trailers: Vec::new(),
            });
            self.inner
                .client
                .send_cancel(Frame::cancel(self.inner.call_id, code));
        }
    }

    async fn close(&self) {
        self.cancel();
        let mut st = self.inner.state.lock().unwrap();
        st.closed = true;
    }

    fn trailers(&self) -> Metadata {
        self.inner.state.lock().unwrap().trailers.clone()
    }
}

impl Transport for IpcClient {
    type Call = IpcCall;

    async fn open(&self, method: Method, options: CallOptions) -> RpcResult<Self::Call> {
        if !self.is_alive() {
            return Err(RpcError::status(14));
        }
        if self.is_draining() {
            return Err(RpcError::new(14, "IPC server is draining"));
        }
        if !method.path.starts_with('/') || method.path.contains('\0') {
            return Err(RpcError::new(3, "Method path must start with '/'"));
        }
        if options
            .cancellation
            .as_ref()
            .is_some_and(|t| t.is_cancelled())
        {
            return Err(RpcError::status(1));
        }
        let timeout_ms = options
            .timeout
            .map(|d| {
                let ms = d.as_nanos().div_ceil(1_000_000);
                u64::try_from(ms)
                    .ok()
                    .filter(|&v| v != u64::MAX)
                    .ok_or_else(|| RpcError::new(3, "Timeout is too large"))
            })
            .transpose()?;
        if timeout_ms == Some(0) {
            return Err(RpcError::status(4));
        }

        // Build & validate OPEN frame BEFORE inserting into `calls` so encoding or
        // size errors never leak entries in the active call map.
        let mut open_frame = Frame::open(
            0,
            &OpenPayload {
                request_stream: method.request_stream,
                response_stream: method.response_stream,
                has_shape: true,
                timeout_ms,
                path: method.path,
                metadata: options.metadata,
            },
        )?;
        if open_frame.payload.len() > self.inner.max_frame_payload {
            return Err(RpcError::new(
                8,
                format!(
                    "IPC frame size {} exceeds limit {}",
                    open_frame.payload.len(),
                    self.inner.max_frame_payload
                ),
            ));
        }

        let (tx, rx) = mpsc::unbounded_channel();
        let request_closed = Arc::new(AtomicBool::new(false));
        let server_terminated = Arc::new(AtomicBool::new(false));
        let watch_stop = CancellationToken::new();
        let call_id = {
            let mut calls = self.inner.calls.lock().unwrap();
            if !self.is_alive() {
                return Err(RpcError::status(14));
            }
            let mut allocated = 0u32;
            for _ in 0..=u32::MAX {
                let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
                if id != 0 && !calls.contains_key(&id) {
                    allocated = id;
                    break;
                }
            }
            if allocated == 0 {
                return Err(RpcError::new(8, "Exhausted active IPC call IDs"));
            }
            calls.insert(
                allocated,
                ActiveCall {
                    tx,
                    request_closed: request_closed.clone(),
                    server_terminated: server_terminated.clone(),
                    watch_stop: watch_stop.clone(),
                },
            );
            allocated
        };

        struct OpenEntryGuard<'a> {
            client: &'a ClientInner,
            call_id: u32,
            armed: bool,
        }
        impl Drop for OpenEntryGuard<'_> {
            fn drop(&mut self) {
                if self.armed {
                    self.client.calls.lock().unwrap().remove(&self.call_id);
                }
            }
        }

        let mut entry_guard = OpenEntryGuard {
            client: &self.inner,
            call_id,
            armed: true,
        };
        open_frame.call_id = call_id;
        self.inner.send_frame(open_frame).await?;
        entry_guard.armed = false;

        let call = IpcCall {
            inner: Arc::new(IpcCallInner {
                client: self.inner.clone(),
                call_id,
                request_closed,
                server_terminated,
                rx: tokio::sync::Mutex::new(rx),
                send_mu: tokio::sync::Mutex::new(()),
                state: Mutex::new(IpcCallState {
                    ended: false,
                    closed: false,
                    half_closed: false,
                    terminal: None,
                    trailers: Vec::new(),
                }),
                watch_stop: watch_stop.clone(),
            }),
        };

        // Background watcher propagates local CancellationToken or timeout to server via CANCEL
        // without holding a strong Arc to IpcCallInner (so Drop still cancels promptly).
        if options.timeout.is_some() || options.cancellation.is_some() {
            let weak = Arc::downgrade(&call.inner);
            let token = options.cancellation;
            let timeout = options.timeout;
            tokio::spawn(async move {
                let cancel_fut = async {
                    match token {
                        Some(ref t) => t.cancelled().await,
                        None => std::future::pending::<()>().await,
                    }
                };
                let timer_fut = async {
                    match timeout {
                        Some(d) => tokio::time::sleep(d).await,
                        None => std::future::pending::<()>().await,
                    }
                };
                tokio::select! {
                    biased;
                    _ = watch_stop.cancelled() => {}
                    _ = cancel_fut => {
                        if let Some(strong) = weak.upgrade() {
                            IpcCall { inner: strong }.cancel_with_code(1);
                        }
                    }
                    _ = timer_fut => {
                        if let Some(strong) = weak.upgrade() {
                            IpcCall { inner: strong }.cancel_with_code(4);
                        }
                    }
                }
            });
        }

        Ok(call)
    }
}

/// Owned 1:1 spawned child process communicating over lightweight `SIPC` v1 IPC.
/// Replaces the 1st-gen gRPC `ProcessHost`.
pub struct IpcProcess {
    child: Child,
    client: IpcClient,
}

impl IpcProcess {
    pub fn client(&self) -> IpcClient {
        self.client.clone()
    }

    pub fn pid(&self) -> u32 {
        self.child.id()
    }

    pub fn is_running(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    pub fn wait(&mut self) -> RpcResult<i32> {
        let status = self
            .child
            .wait()
            .map_err(|e| RpcError::new(14, format!("Wait child failed: {e}")))?;
        Ok(status.code().unwrap_or(-1))
    }

    pub fn terminate(&mut self) -> RpcResult<()> {
        self.client.close();
        let _ = self.child.kill();
        let _ = self.child.wait();
        Ok(())
    }
}

impl Drop for IpcProcess {
    fn drop(&mut self) {
        self.client.close();
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
