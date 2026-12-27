//! The same async service runs on native and wasm32-unknown-unknown. The host
//! polls ready futures with a bounded budget; no executor thread is required.
//! Timers/I/O can use a platform executor and wake the supplied task waker.
//! Foreign entry calls on an instance must be serialized by its host.
use prost::Message;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::future::{poll_fn, Future};
use std::pin::Pin;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use std::task::{Context as TaskContext, Poll, Wake, Waker};

pub mod abi;
#[cfg(not(target_family = "wasm"))]
pub type BoxFuture<T> = Pin<Box<dyn Future<Output = T> + Send + 'static>>;
#[cfg(target_family = "wasm")]
pub type BoxFuture<T> = Pin<Box<dyn Future<Output = T> + 'static>>;
// Native hosts may serialize calls from different OS threads (Go, JVM, .NET).
// Browser futures may instead contain local JS values. Both use one executor.
#[cfg(not(target_family = "wasm"))]
pub trait Service: Send + Sync {}
#[cfg(not(target_family = "wasm"))]
impl<T: Send + Sync> Service for T {}
#[cfg(target_family = "wasm")]
pub trait Service {}
#[cfg(target_family = "wasm")]
impl<T> Service for T {}
#[cfg(not(target_family = "wasm"))]
pub trait ServiceFuture<T>: Future<Output = T> + Send {}
#[cfg(not(target_family = "wasm"))]
impl<T, F: Future<Output = T> + Send> ServiceFuture<T> for F {}
#[cfg(target_family = "wasm")]
pub trait ServiceFuture<T>: Future<Output = T> {}
#[cfg(target_family = "wasm")]
impl<T, F: Future<Output = T>> ServiceFuture<T> for F {}
pub type Result<T> = std::result::Result<T, RpcError>;

#[derive(Clone, Debug)]
pub struct RpcError {
    pub code: i32,
    pub message: String,
    pub details: Vec<u8>,
}
#[derive(Clone, PartialEq, Message)]
struct CoreError {
    #[prost(int32, tag = "1")]
    application_code: i32,
    #[prost(string, tag = "2")]
    message: String,
    #[prost(int32, tag = "3")]
    grpc_code: i32,
}
impl RpcError {
    pub fn new(code: i32, message: impl Into<String>) -> Self {
        Self::application(code, 0, message)
    }
    pub fn application(code: i32, application_code: i32, message: impl Into<String>) -> Self {
        let code = if (1..=16).contains(&code) { code } else { 2 };
        let message = message.into();
        let details = CoreError {
            application_code,
            message: message.clone(),
            grpc_code: code,
        }
        .encode_to_vec();
        Self {
            code,
            message,
            details,
        }
    }
}
impl std::fmt::Display for RpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.message.fmt(f)
    }
}
impl std::error::Error for RpcError {}

struct State {
    input: VecDeque<Vec<u8>>,
    output: VecDeque<Vec<u8>>,
    capacity_in: usize,
    capacity_out: usize,
    half_closed: bool,
    cancelled: Option<RpcError>,
    terminal: Option<Result<()>>,
    input_waker: Option<Waker>,
    output_wakers: Vec<Waker>,
    cancel_wakers: Vec<Waker>,
    caller_read_waker: Option<Waker>,
    caller_write_waker: Option<Waker>,
    timeout_ms: Option<u64>,
    metadata: Vec<(String, Vec<u8>)>,
    trailers: Vec<(String, Vec<u8>)>,
}
struct Shared {
    state: Mutex<State>,
    ready: AtomicBool,
    notification: Arc<Notification>,
}
#[derive(Default)]
struct Notification(Mutex<NotificationState>);
#[derive(Default)]
struct NotificationState {
    callback: Option<unsafe extern "C" fn(*mut std::ffi::c_void)>,
    user_data: usize,
    live: usize,
}
impl NotificationState {
    fn wake(&self) {
        if let Some(callback) = self.callback {
            unsafe { callback(self.user_data as *mut std::ffi::c_void) }
        }
    }
}
impl Notification {
    fn wake(&self) {
        self.0.lock().unwrap().wake();
    }
}
impl Drop for Shared {
    fn drop(&mut self) {
        let mut notification = self.notification.0.lock().unwrap();
        notification.live = notification.live.saturating_sub(1);
        notification.wake();
    }
}
impl Wake for Shared {
    fn wake(self: Arc<Self>) {
        self.wake_by_ref();
    }
    fn wake_by_ref(self: &Arc<Self>) {
        self.ready.store(true, Ordering::Release);
        self.notification.wake();
    }
}
impl Shared {
    fn stop_locked(&self, state: &mut State, error: RpcError) {
        state.cancelled = Some(error.clone());
        state.terminal = Some(Err(error));
        state.input.clear();
        state.output.clear();
        if let Some(waker) = state.input_waker.take() {
            waker.wake();
        }
        for waker in state.output_wakers.drain(..) {
            waker.wake();
        }
        for waker in state.cancel_wakers.drain(..) {
            waker.wake();
        }
        if let Some(waker) = state.caller_read_waker.take() {
            waker.wake();
        }
        if let Some(waker) = state.caller_write_waker.take() {
            waker.wake();
        }
        self.notification.wake();
    }

    fn stop(&self, error: RpcError) {
        let mut state = self.state.lock().unwrap();
        if state.cancelled.is_some() {
            return;
        }
        self.stop_locked(&mut state, error);
    }

    fn stop_if_active(&self, error: RpcError) {
        let mut state = self.state.lock().unwrap();
        if state.cancelled.is_some() || state.terminal.is_some() {
            return;
        }
        self.stop_locked(&mut state, error);
    }
}

#[derive(Clone)]
pub struct Context {
    shared: Arc<Shared>,
}
impl Context {
    pub fn timeout_ms(&self) -> Option<u64> {
        self.shared.state.lock().unwrap().timeout_ms
    }
    pub fn metadata(&self) -> Vec<(String, Vec<u8>)> {
        self.shared.state.lock().unwrap().metadata.clone()
    }
    pub fn metadata_value(&self, key: &str) -> Option<Vec<u8>> {
        self.shared
            .state
            .lock()
            .unwrap()
            .metadata
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.clone())
    }
    pub fn set_trailer(&self, key: impl Into<String>, value: impl Into<Vec<u8>>) {
        self.shared
            .state
            .lock()
            .unwrap()
            .trailers
            .push((key.into(), value.into()));
    }
    pub fn is_cancelled(&self) -> bool {
        self.shared.state.lock().unwrap().cancelled.is_some()
    }
    pub async fn cancelled(&self) -> RpcError {
        poll_fn(|cx| {
            let mut state = self.shared.state.lock().unwrap();
            if let Some(error) = &state.cancelled {
                Poll::Ready(error.clone())
            } else {
                if !state
                    .cancel_wakers
                    .iter()
                    .any(|waker| waker.will_wake(cx.waker()))
                {
                    state.cancel_wakers.push(cx.waker().clone());
                }
                Poll::Pending
            }
        })
        .await
    }
}
pub struct Receiver<T> {
    shared: Arc<Shared>,
    marker: std::marker::PhantomData<T>,
}
pub struct Sender<T> {
    shared: Arc<Shared>,
    marker: std::marker::PhantomData<T>,
}
impl<T> Receiver<T> {
    pub fn typed<U>(self) -> Receiver<U> {
        Receiver {
            shared: self.shared,
            marker: std::marker::PhantomData,
        }
    }
    pub async fn recv_bytes(&mut self) -> Result<Option<Vec<u8>>> {
        poll_fn(|cx| {
            let mut state = self.shared.state.lock().unwrap();
            if let Some(error) = &state.cancelled {
                return Poll::Ready(Err(error.clone()));
            }
            if let Some(data) = state.input.pop_front() {
                if let Some(waker) = state.caller_write_waker.take() {
                    waker.wake();
                }
                self.shared.notification.wake();
                return Poll::Ready(Ok(Some(data)));
            }
            if state.half_closed {
                return Poll::Ready(Ok(None));
            }
            state.input_waker = Some(cx.waker().clone());
            Poll::Pending
        })
        .await
    }
}
impl<T: Message + Default> Receiver<T> {
    pub async fn recv(&mut self) -> Result<Option<T>> {
        self.recv_bytes()
            .await?
            .map(|data| {
                T::decode(data.as_slice()).map_err(|_| RpcError::new(3, "Malformed request"))
            })
            .transpose()
    }
    pub async fn one(&mut self) -> Result<T> {
        self.recv()
            .await?
            .ok_or_else(|| RpcError::new(3, "RPC requires one request"))
    }
}
impl<T> Clone for Sender<T> {
    fn clone(&self) -> Self {
        Self {
            shared: self.shared.clone(),
            marker: std::marker::PhantomData,
        }
    }
}
impl<T> Sender<T> {
    pub fn typed<U>(self) -> Sender<U> {
        Sender {
            shared: self.shared,
            marker: std::marker::PhantomData,
        }
    }
    pub async fn send_bytes(&self, data: Vec<u8>) -> Result<()> {
        let mut data = Some(data);
        poll_fn(|cx| {
            let mut state = self.shared.state.lock().unwrap();
            if let Some(error) = &state.cancelled {
                return Poll::Ready(Err(error.clone()));
            }
            if state.terminal.is_some() {
                return Poll::Ready(Err(RpcError::new(1, "Call is finished")));
            }
            if state.output.len() >= state.capacity_out {
                if !state
                    .output_wakers
                    .iter()
                    .any(|waker| waker.will_wake(cx.waker()))
                {
                    state.output_wakers.push(cx.waker().clone());
                }
                return Poll::Pending;
            }
            state.output.push_back(data.take().unwrap());
            if let Some(waker) = state.caller_read_waker.take() {
                waker.wake();
            }
            self.shared.notification.wake();
            Poll::Ready(Ok(()))
        })
        .await
    }
}
impl<T: Message> Sender<T> {
    pub async fn send(&self, response: T) -> Result<()> {
        self.send_bytes(response.encode_to_vec()).await
    }
}

#[cfg(not(target_family = "wasm"))]
type Handler =
    Box<dyn Fn(Context, Receiver<Vec<u8>>, Sender<Vec<u8>>) -> BoxFuture<Result<()>> + Send + Sync>;
#[cfg(target_family = "wasm")]
type Handler = Box<dyn Fn(Context, Receiver<Vec<u8>>, Sender<Vec<u8>>) -> BoxFuture<Result<()>>>;
struct Method {
    request_stream: bool,
    response_stream: bool,
    handler: Handler,
}
struct Call {
    shared: Arc<Shared>,
    future: Option<BoxFuture<Result<()>>>,
    request_stream: bool,
    response_stream: bool,
    sent: u64,
    received: u64,
}
impl Call {
    fn cancel(&mut self, error: RpcError) {
        self.shared.stop(error);
        // Rust async cancellation drops the future. Outstanding platform work
        // must release its Context/Sender and task wakers before module unload.
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            self.future = None;
        }));
    }
}
pub struct Instance {
    methods: HashMap<String, Method>,
    calls: BTreeMap<u64, Call>,
    notification: Arc<Notification>,
    next: u64,
    capacity_in: usize,
    capacity_out: usize,
    closing: bool,
    cursor: u64,
}
impl Default for Instance {
    fn default() -> Self {
        Self::new(16, 16)
    }
}
impl Instance {
    pub fn new(capacity_in: usize, capacity_out: usize) -> Self {
        Self {
            methods: HashMap::new(),
            calls: BTreeMap::new(),
            notification: Arc::default(),
            next: 1,
            capacity_in: capacity_in.max(1),
            capacity_out: capacity_out.max(1),
            closing: false,
            cursor: 0,
        }
    }
    pub fn register<F>(
        &mut self,
        path: &str,
        request_stream: bool,
        response_stream: bool,
        handler: F,
    ) -> Result<()>
    where
        F: Fn(Context, Receiver<Vec<u8>>, Sender<Vec<u8>>) -> BoxFuture<Result<()>>
            + Service
            + 'static,
    {
        if self.next != 1
            || self.closing
            || !path.starts_with('/')
            || self.methods.contains_key(path)
        {
            return Err(RpcError::new(3, "Invalid or duplicate method registration"));
        }
        self.methods.insert(
            path.into(),
            Method {
                request_stream,
                response_stream,
                handler: Box::new(handler),
            },
        );
        Ok(())
    }
    fn open(&mut self, path: &str, shape: Option<(bool, bool)>, timeout_ms: Option<u64>) -> u64 {
        if self.closing || self.next == 0 {
            return 0;
        }
        let method = self.methods.get(path);
        let request_stream = method.is_some_and(|m| m.request_stream);
        let response_stream = method.is_some_and(|m| m.response_stream);
        self.notification.0.lock().unwrap().live += 1;
        let shared = Arc::new(Shared {
            notification: self.notification.clone(),
            ready: AtomicBool::new(true),
            state: Mutex::new(State {
                input: VecDeque::new(),
                output: VecDeque::new(),
                capacity_in: self.capacity_in,
                capacity_out: self.capacity_out,
                half_closed: false,
                cancelled: None,
                terminal: None,
                input_waker: None,
                output_wakers: Vec::new(),
                cancel_wakers: Vec::new(),
                caller_read_waker: None,
                caller_write_waker: None,
                timeout_ms,
                metadata: Vec::new(),
                trailers: Vec::new(),
            }),
        });
        let mut call = Call {
            shared: shared.clone(),
            future: None,
            request_stream,
            response_stream,
            sent: 0,
            received: 0,
        };
        if let Some(method) = method {
            if shape.is_some_and(|shape| shape != (request_stream, response_stream)) {
                call.cancel(RpcError::new(
                    3,
                    "RPC cardinality does not match the service",
                ));
            } else if timeout_ms == Some(0) {
                call.cancel(RpcError::new(4, "Deadline exceeded"));
            } else {
                match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    (method.handler)(
                        Context {
                            shared: shared.clone(),
                        },
                        Receiver {
                            shared: shared.clone(),
                            marker: std::marker::PhantomData,
                        },
                        Sender {
                            shared,
                            marker: std::marker::PhantomData,
                        },
                    )
                })) {
                    Ok(fut) => call.future = Some(fut),
                    Err(_) => call.cancel(RpcError::new(13, "Service panicked")),
                }
            }
        } else {
            call.cancel(RpcError::new(12, "Unknown RPC method"));
        }
        let id = self.next;
        self.next = self.next.wrapping_add(1);
        self.calls.insert(id, call);
        self.notification.wake();
        id
    }
    fn send(&mut self, id: u64, data: &[u8]) -> i32 {
        let Some(call) = self.calls.get_mut(&id) else {
            return -2;
        };
        let mut state = call.shared.state.lock().unwrap();
        if state.terminal.is_some() || state.half_closed {
            return -3;
        }
        if !call.request_stream && call.sent != 0 {
            drop(state);
            call.cancel(RpcError::new(3, "RPC accepts exactly one request"));
            return -3;
        }
        if state.input.len() >= state.capacity_in {
            return -4;
        }
        state.input.push_back(data.to_vec());
        call.sent += 1;
        if let Some(waker) = state.input_waker.take() {
            waker.wake();
        }
        0
    }
    fn half_close(&mut self, id: u64) -> i32 {
        let Some(call) = self.calls.get_mut(&id) else {
            return -2;
        };
        let mut state = call.shared.state.lock().unwrap();
        if state.terminal.is_some() || state.half_closed {
            return 0;
        }
        if !call.request_stream && call.sent != 1 {
            drop(state);
            call.cancel(RpcError::new(3, "RPC requires one request"));
            return -3;
        }
        state.half_closed = true;
        if let Some(waker) = state.input_waker.take() {
            waker.wake();
        }
        0
    }
    pub fn poll(&mut self, budget: u32) -> u32 {
        let budget = if budget == 0 { 64 } else { budget } as usize;
        // Round-robin across ready calls. A self-waking task cannot starve its
        // peers, and a perpetually ready task cannot monopolize a JS turn.
        let ids: Vec<_> = self
            .calls
            .range((
                std::ops::Bound::Excluded(self.cursor),
                std::ops::Bound::Unbounded,
            ))
            .chain(self.calls.range(..=self.cursor))
            .map(|(&id, _)| id)
            .collect();
        let mut count = 0;
        for id in ids {
            if count == budget {
                break;
            }
            let call = self.calls.get_mut(&id).unwrap();
            if !call.shared.ready.swap(false, Ordering::AcqRel) {
                continue;
            }
            let Some(future) = call.future.as_mut() else {
                continue;
            };
            let waker = Waker::from(call.shared.clone());
            let mut cx = TaskContext::from_waker(&waker);
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                future.as_mut().poll(&mut cx)
            }));
            let result = match result {
                Ok(result) => result,
                Err(_) => Poll::Ready(Err(RpcError::new(13, "Service panicked"))),
            };
            if let Poll::Ready(mut result) = result {
                if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    call.future = None;
                }))
                .is_err()
                    && result.is_ok()
                {
                    result = Err(RpcError::new(13, "Service panicked"));
                }
                let mut state = call.shared.state.lock().unwrap();
                state.terminal = Some(result);
                state.input.clear();
                state.input_waker = None;
                for waker in state.output_wakers.drain(..) {
                    waker.wake();
                }
                for waker in state.cancel_wakers.drain(..) {
                    waker.wake();
                }
                if let Some(waker) = state.caller_read_waker.take() {
                    waker.wake();
                }
                if let Some(waker) = state.caller_write_waker.take() {
                    waker.wake();
                }
                self.notification.wake();
            }
            self.cursor = id;
            count += 1;
        }
        count as u32
    }
    fn release(&mut self, id: u64) {
        if let Some(mut call) = self.calls.remove(&id) {
            call.cancel(RpcError::new(1, "Call released"));
        }
    }
    fn shutdown(&mut self) -> bool {
        self.closing = true;
        for id in self.calls.keys().copied().collect::<Vec<_>>() {
            self.release(id);
        }
        let mut notification = self.notification.0.lock().unwrap();
        if notification.live != 0 {
            return false;
        }
        notification.callback = None;
        true
    }

    /// Converts a registered [`Instance`] (before serving calls) into a `Send + Sync`
    /// async [`Router`] suitable for native executors such as IPC, TCP, or gRPC servers.
    pub fn into_router(self) -> Router {
        Router {
            methods: self.methods,
            capacity_in: self.capacity_in,
            capacity_out: self.capacity_out,
        }
    }
}

/// Output event yielded by [`AsyncCall::next_event`].
#[derive(Debug)]
pub enum RouterEvent {
    Message(Vec<u8>),
    Terminal {
        result: Result<()>,
        trailers: Vec<(String, Vec<u8>)>,
    },
}

/// Error returned by [`AsyncCall::send`] when the call is no longer accepting requests.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RequestClosed;

/// Async handle to one active RPC opened against a [`Router`].
pub struct AsyncCall {
    shared: Arc<Shared>,
    request_stream: bool,
    response_stream: bool,
    sent: Mutex<u64>,
    received: Mutex<u64>,
}

impl Drop for AsyncCall {
    fn drop(&mut self) {
        self.cancel(1);
    }
}

impl AsyncCall {
    pub fn request_stream(&self) -> bool {
        self.request_stream
    }

    pub fn response_stream(&self) -> bool {
        self.response_stream
    }

    /// Enqueues one serialized protobuf request, awaiting backpressure if the inbound queue is full.
    pub async fn send(&self, data: Vec<u8>) -> std::result::Result<(), RequestClosed> {
        let mut data = Some(data);
        poll_fn(|cx| {
            let mut state = self.shared.state.lock().unwrap();
            if state.terminal.is_some() || state.half_closed {
                return Poll::Ready(Err(RequestClosed));
            }
            let mut sent = self.sent.lock().unwrap();
            if !self.request_stream && *sent != 0 {
                drop(sent);
                drop(state);
                self.shared
                    .stop_if_active(RpcError::new(3, "RPC accepts exactly one request"));
                return Poll::Ready(Err(RequestClosed));
            }
            if state.input.len() >= state.capacity_in {
                state.caller_write_waker = Some(cx.waker().clone());
                return Poll::Pending;
            }
            state.input.push_back(data.take().unwrap());
            *sent += 1;
            if let Some(waker) = state.input_waker.take() {
                waker.wake();
            }
            Poll::Ready(Ok(()))
        })
        .await
    }

    /// Signals that no more request messages will be sent.
    pub fn half_close(&self) {
        let mut state = self.shared.state.lock().unwrap();
        if state.terminal.is_some() || state.half_closed {
            return;
        }
        let sent = *self.sent.lock().unwrap();
        if !self.request_stream && sent != 1 {
            drop(state);
            self.shared
                .stop_if_active(RpcError::new(3, "RPC requires one request"));
            return;
        }
        state.half_closed = true;
        if let Some(waker) = state.input_waker.take() {
            waker.wake();
        }
    }

    /// Cancels the call with a gRPC status code (`1..=16`).
    /// No-op if the call has already produced a terminal status.
    pub fn cancel(&self, code: i32) {
        let code = if (1..=16).contains(&code) { code } else { 1 };
        let msg = if code == 4 {
            "Deadline exceeded"
        } else {
            "Call cancelled"
        };
        self.cancel_with_error(RpcError::new(code, msg));
    }

    /// Cancels the call with an explicit [`RpcError`] if not yet terminated.
    pub fn cancel_with_error(&self, error: RpcError) {
        self.shared.stop_if_active(error);
    }

    /// Awaits the next response message or the final terminal status.
    pub async fn next_event(&self) -> RouterEvent {
        poll_fn(|cx| {
            let mut state = self.shared.state.lock().unwrap();
            if let Some(data) = state.output.pop_front() {
                let mut received = self.received.lock().unwrap();
                *received += 1;
                if !self.response_stream && *received > 1 {
                    drop(received);
                    drop(state);
                    self.shared
                        .stop(RpcError::new(13, "RPC produced more than one response"));
                    state = self.shared.state.lock().unwrap();
                } else {
                    for waker in state.output_wakers.drain(..) {
                        waker.wake();
                    }
                    return Poll::Ready(RouterEvent::Message(data));
                }
            }
            if let Some(terminal) = state.terminal.clone() {
                let received = *self.received.lock().unwrap();
                let result = match terminal {
                    Ok(()) if !self.response_stream && received != 1 => {
                        Err(RpcError::new(13, "RPC completed without a response"))
                    }
                    Err(mut err) => {
                        if !(1..=16).contains(&err.code) {
                            err = RpcError::new(2, err.message);
                        }
                        Err(err)
                    }
                    Ok(()) => Ok(()),
                };
                let trailers = state.trailers.clone();
                return Poll::Ready(RouterEvent::Terminal { result, trailers });
            }
            state.caller_read_waker = Some(cx.waker().clone());
            Poll::Pending
        })
        .await
    }
}

/// Executor-agnostic, `Send + Sync` service router built from an [`Instance`].
///
/// Allows the exact same `mode=module` service implementation to serve native async
/// transports (IPC, TCP, TLS, gRPC) without manual polling.
pub struct Router {
    methods: HashMap<String, Method>,
    capacity_in: usize,
    capacity_out: usize,
}

impl Default for Router {
    fn default() -> Self {
        Self::new(16, 16)
    }
}

impl Router {
    pub fn new(capacity_in: usize, capacity_out: usize) -> Self {
        Self {
            methods: HashMap::new(),
            capacity_in: capacity_in.max(1),
            capacity_out: capacity_out.max(1),
        }
    }

    pub fn register<F>(
        &mut self,
        path: &str,
        request_stream: bool,
        response_stream: bool,
        handler: F,
    ) -> Result<()>
    where
        F: Fn(Context, Receiver<Vec<u8>>, Sender<Vec<u8>>) -> BoxFuture<Result<()>>
            + Service
            + 'static,
    {
        if !path.starts_with('/') || self.methods.contains_key(path) {
            return Err(RpcError::new(3, "Invalid or duplicate method registration"));
        }
        self.methods.insert(
            path.into(),
            Method {
                request_stream,
                response_stream,
                handler: Box::new(handler),
            },
        );
        Ok(())
    }

    /// Looks up method streaming shape `(request_stream, response_stream)`.
    pub fn method_shape(&self, path: &str) -> Option<(bool, bool)> {
        self.methods
            .get(path)
            .map(|m| (m.request_stream, m.response_stream))
    }

    /// Opens an RPC call and returns `(AsyncCall, Option<BoxFuture<()>>)`.
    /// Spawn or drive the returned future (if `Some`) on any async executor (e.g. Tokio).
    pub fn open(
        &self,
        path: &str,
        shape: Option<(bool, bool)>,
        timeout_ms: Option<u64>,
        metadata: Vec<(String, Vec<u8>)>,
    ) -> (AsyncCall, Option<BoxFuture<()>>) {
        let method = self.methods.get(path);
        let request_stream = method.is_some_and(|m| m.request_stream);
        let response_stream = method.is_some_and(|m| m.response_stream);
        let notification = Arc::new(Notification(Mutex::new(NotificationState {
            callback: None,
            user_data: 0,
            live: 1,
        })));
        let shared = Arc::new(Shared {
            notification,
            ready: AtomicBool::new(true),
            state: Mutex::new(State {
                input: VecDeque::new(),
                output: VecDeque::new(),
                capacity_in: self.capacity_in,
                capacity_out: self.capacity_out,
                half_closed: false,
                cancelled: None,
                terminal: None,
                input_waker: None,
                output_wakers: Vec::new(),
                cancel_wakers: Vec::new(),
                caller_read_waker: None,
                caller_write_waker: None,
                timeout_ms,
                metadata,
                trailers: Vec::new(),
            }),
        });
        let call = AsyncCall {
            shared: shared.clone(),
            request_stream,
            response_stream,
            sent: Mutex::new(0),
            received: Mutex::new(0),
        };
        let task = match method {
            None => {
                shared.stop(RpcError::new(12, "Unknown RPC method"));
                None
            }
            Some(m) if shape.is_some_and(|s| s != (m.request_stream, m.response_stream)) => {
                shared.stop(RpcError::new(3, "RPC cardinality does not match the service"));
                None
            }
            Some(_) if timeout_ms == Some(0) => {
                shared.stop(RpcError::new(4, "Deadline exceeded"));
                None
            }
            Some(m) => {
                let fut = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    (m.handler)(
                        Context {
                            shared: shared.clone(),
                        },
                        Receiver {
                            shared: shared.clone(),
                            marker: std::marker::PhantomData,
                        },
                        Sender {
                            shared: shared.clone(),
                            marker: std::marker::PhantomData,
                        },
                    )
                })) {
                    Ok(fut) => fut,
                    Err(_) => {
                        shared.stop(RpcError::new(13, "Service panicked"));
                        return (call, None);
                    }
                };
                let runner = Box::pin(async move {
                    struct TerminalGuard {
                        shared: Arc<Shared>,
                        finished: bool,
                    }
                    impl Drop for TerminalGuard {
                        fn drop(&mut self) {
                            if !self.finished {
                                let mut st = self
                                    .shared
                                    .state
                                    .lock()
                                    .unwrap_or_else(|e| e.into_inner());
                                if st.terminal.is_none() {
                                    st.terminal =
                                        Some(Err(RpcError::new(13, "Service panicked")));
                                }
                                st.input.clear();
                                st.input_waker = None;
                                for waker in st.output_wakers.drain(..) {
                                    waker.wake();
                                }
                                for waker in st.cancel_wakers.drain(..) {
                                    waker.wake();
                                }
                                if let Some(waker) = st.caller_read_waker.take() {
                                    waker.wake();
                                }
                                if let Some(waker) = st.caller_write_waker.take() {
                                    waker.wake();
                                }
                            }
                        }
                    }

                    let mut guard = TerminalGuard {
                        shared: shared.clone(),
                        finished: false,
                    };
                    let mut fut = fut;
                    let mut result = poll_fn(|cx| {
                        {
                            let mut st = shared.state.lock().unwrap();
                            if st.cancelled.is_some() {
                                return Poll::Ready(None);
                            }
                            if !st
                                .cancel_wakers
                                .iter()
                                .any(|w| w.will_wake(cx.waker()))
                            {
                                st.cancel_wakers.push(cx.waker().clone());
                            }
                        }
                        match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                            fut.as_mut().poll(cx)
                        })) {
                            Ok(Poll::Ready(res)) => Poll::Ready(Some(res)),
                            Ok(Poll::Pending) => Poll::Pending,
                            Err(_) => {
                                Poll::Ready(Some(Err(RpcError::new(13, "Service panicked"))))
                            }
                        }
                    })
                    .await;
                    // Drop the handler future before marking terminal so resources are released,
                    // catching drop panics so state.terminal is always populated.
                    if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(fut))).is_err()
                        && (result.is_none() || matches!(result, Some(Ok(()))))
                    {
                        result = Some(Err(RpcError::new(13, "Service panicked")));
                    }
                    guard.finished = true;
                    if let Some(res) = result {
                        let mut st = shared.state.lock().unwrap();
                        if st.terminal.is_none() {
                            st.terminal = Some(res);
                        }
                        st.input.clear();
                        st.input_waker = None;
                        for waker in st.output_wakers.drain(..) {
                            waker.wake();
                        }
                        for waker in st.cancel_wakers.drain(..) {
                            waker.wake();
                        }
                        if let Some(waker) = st.caller_read_waker.take() {
                            waker.wake();
                        }
                        if let Some(waker) = st.caller_write_waker.take() {
                            waker.wake();
                        }
                    }
                });
                Some(runner as BoxFuture<()>)
            }
        };
        (call, task)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    unsafe extern "C" fn unused_factory(_: *const abi::RuntimeOptions) -> *mut Instance {
        std::ptr::null_mut()
    }

    fn read(api: &abi::Api, instance: &mut Instance, id: u64) -> (u32, i32, Vec<u8>) {
        let mut result = abi::ReadResult {
            kind: 0,
            code: 0,
            data: std::ptr::null_mut(),
            size: 0,
        };
        unsafe {
            assert_eq!((api.receive)(instance, id, &mut result), 0);
            let data = if result.size == 0 {
                Vec::new()
            } else {
                std::slice::from_raw_parts(result.data, result.size as usize).to_vec()
            };
            (api.free_buffer)(result.data.cast());
            (result.kind, result.code, data)
        }
    }

    #[test]
    fn external_waker_notifies_ready_work_and_final_retirement() {
        use std::sync::mpsc;
        use std::time::Duration;

        unsafe extern "C" fn notify(data: *mut std::ffi::c_void) {
            let _ = (&*data.cast::<mpsc::Sender<()>>()).send(());
        }

        // The callback only records readiness; the host owns all ABI entries.
        let (signal, notifications) = mpsc::channel();
        let signal = Box::new(signal);
        let options = abi::RuntimeOptions {
            struct_size: std::mem::size_of::<abi::RuntimeOptions>(),
            execution_mode: 1,
            worker_count: 0,
            inbound_queue_capacity: 1,
            outbound_queue_capacity: 1,
            wakeup: Some(notify),
            wakeup_user_data: (&*signal as *const mpsc::Sender<()>).cast_mut().cast(),
        };
        let api = abi::Api::new(unused_factory);
        let instance = unsafe { &mut *abi::create(&options, Instance::default) };
        let ready = Arc::new(AtomicBool::new(false));
        let parked = Arc::new(Mutex::new(None::<Waker>));
        let handler_ready = ready.clone();
        let handler_parked = parked.clone();
        instance
            .register("/test/External", false, false, move |_, _, responses| {
                let ready = handler_ready.clone();
                let parked = handler_parked.clone();
                Box::pin(async move {
                    poll_fn(|cx| {
                        if ready.load(Ordering::Acquire) {
                            Poll::Ready(())
                        } else {
                            *parked.lock().unwrap() = Some(cx.waker().clone());
                            Poll::Pending
                        }
                    })
                    .await;
                    responses.send_bytes(vec![7]).await
                })
            })
            .unwrap();
        let id = instance.open("/test/External", Some((false, false)), None);
        assert_eq!(instance.send(id, &[]), 0);
        assert_eq!(instance.half_close(id), 0);
        assert_eq!(instance.poll(64), 1);
        notifications.try_iter().for_each(drop);
        assert_eq!(instance.poll(64), 0);
        assert!(
            notifications.try_recv().is_err(),
            "idle poll notified itself"
        );
        unsafe { assert_eq!((api.has_work)(instance), 0) };

        let waker = parked.lock().unwrap().take().unwrap();
        let producer = std::thread::spawn(move || {
            ready.store(true, Ordering::Release);
            waker.wake_by_ref();
            waker
        });
        notifications.recv_timeout(Duration::from_secs(1)).unwrap();
        unsafe { assert_eq!((api.has_work)(instance), 1) };
        assert_eq!(instance.poll(64), 1);
        assert_eq!(read(&api, instance, id), (1, 0, vec![7]));
        assert_eq!(read(&api, instance, id), (2, 0, vec![]));

        // Retained platform wakers keep destroy pending after call release.
        let waker = producer.join().unwrap();
        instance.release(id);
        unsafe { assert_eq!((api.destroy)(instance), 3) };
        notifications.try_iter().for_each(drop);
        std::thread::spawn(move || drop(waker)).join().unwrap();
        notifications.recv_timeout(Duration::from_secs(1)).unwrap();
        // The final external release wakes destroy without another poll.
        unsafe { assert_eq!((api.destroy)(instance), 0) };
        assert!(notifications.try_recv().is_err());
    }

    #[test]
    fn completed_unary_is_immutable_after_send_half_close_and_cancel() {
        let api = abi::Api::new(unused_factory);
        let mut instance = Instance::default();
        instance
            .register("/test/Unary", false, false, |_, mut requests, responses| {
                Box::pin(async move {
                    let data = requests.recv_bytes().await?.unwrap();
                    responses.send_bytes(data).await
                })
            })
            .unwrap();
        let id = instance.open("/test/Unary", Some((false, false)), None);
        assert_eq!(instance.send(id, &[1, 2, 3]), 0);
        assert_eq!(instance.half_close(id), 0);
        assert_eq!(instance.poll(1), 1);

        // Cancellation after provider completion must preserve queued output,
        // even before the consumer observes the terminal status.
        unsafe { assert_eq!((api.cancel)(&mut instance, id, 1), 0) };
        assert_eq!(read(&api, &mut instance, id), (1, 0, vec![1, 2, 3]));
        assert_eq!(read(&api, &mut instance, id), (2, 0, vec![]));
        assert_eq!(instance.send(id, &[]), -3);
        assert_eq!(read(&api, &mut instance, id), (2, 0, vec![]));
        assert_eq!(instance.half_close(id), 0);
        unsafe { assert_eq!((api.cancel)(&mut instance, id, 4), 0) };
        assert_eq!(read(&api, &mut instance, id), (2, 0, vec![]));
        instance.release(id);
        assert!(instance.shutdown());
    }

    #[test]
    fn early_provider_error_is_immutable_when_requests_arrive_late() {
        let api = abi::Api::new(unused_factory);
        let mut instance = Instance::default();
        instance
            .register("/test/Fail", false, false, |_, _, _| {
                Box::pin(async { Err(RpcError::application(7, 42, "Denied")) })
            })
            .unwrap();
        let id = instance.open("/test/Fail", Some((false, false)), None);
        assert_eq!(instance.poll(1), 1);
        let terminal = read(&api, &mut instance, id);
        assert_eq!((terminal.0, terminal.1), (2, 7));
        // No request was sent; the missing-request check must not replace an
        // error which the provider has already committed.
        assert_eq!(instance.half_close(id), 0);
        assert_eq!(instance.send(id, &[]), -3);
        unsafe { assert_eq!((api.cancel)(&mut instance, id, 1), 0) };
        assert_eq!(read(&api, &mut instance, id), terminal);
        instance.release(id);
        assert!(instance.shutdown());
    }

    #[test]
    fn invalid_public_error_codes_become_unknown_at_the_abi_boundary() {
        let api = abi::Api::new(unused_factory);
        for invalid in [0, -1, 17, i32::MAX] {
            let mut instance = Instance::default();
            instance
                .register("/test/InvalidError", false, false, move |_, _, _| {
                    Box::pin(async move {
                        let mut error = RpcError::new(2, "Invalid service status");
                        error.code = invalid;
                        Err(error)
                    })
                })
                .unwrap();
            let id = instance.open("/test/InvalidError", Some((false, false)), None);
            assert_eq!(instance.poll(1), 1);
            let terminal = read(&api, &mut instance, id);
            assert_eq!((terminal.0, terminal.1), (2, 2));
            assert!(!terminal.2.is_empty());
            instance.release(id);
            assert!(instance.shutdown());
        }
    }

    fn poll_to_completion<F: Future + ?Sized>(mut fut: Pin<&mut F>) -> F::Output {
        let waker = Waker::noop();
        let mut cx = TaskContext::from_waker(waker);
        for _ in 0..1024 {
            if let Poll::Ready(out) = fut.as_mut().poll(&mut cx) {
                return out;
            }
        }
        panic!("future did not complete within poll budget");
    }

    #[test]
    fn async_call_cancel_with_error_is_immutable_after_completion() {
        let mut router = Router::default();
        router
            .register("/test/Unary", false, false, |_, mut reqs, resps| {
                Box::pin(async move {
                    let req = reqs.recv_bytes().await?.unwrap();
                    resps.send_bytes(req).await
                })
            })
            .unwrap();

        let (call, task) = router.open("/test/Unary", Some((false, false)), None, Vec::new());
        let mut task = task.unwrap();

        let send_fut = call.send(vec![9, 8, 7]);
        tokio_free_ready(send_fut).unwrap();
        call.half_close();
        poll_to_completion(task.as_mut());

        // Attempting to cancel after completion must NOT clear output or overwrite Ok(()).
        call.cancel_with_error(RpcError::new(1, "Late cancel"));
        call.cancel_with_error(RpcError::new(4, "Late timeout"));

        match tokio_free_ready(call.next_event()) {
            RouterEvent::Message(bytes) => assert_eq!(bytes, vec![9, 8, 7]),
            other => panic!("expected response message, got {other:?}"),
        }
        match tokio_free_ready(call.next_event()) {
            RouterEvent::Terminal { result, .. } => assert!(result.is_ok()),
            other => panic!("expected Ok terminal, got {other:?}"),
        }
    }

    #[test]
    fn router_catches_sync_handler_panic_and_drop_panic() {
        struct PanicOnDrop;
        impl Drop for PanicOnDrop {
            fn drop(&mut self) {
                panic!("boom on drop");
            }
        }

        let mut router = Router::default();
        router
            .register("/test/SyncPanic", false, false, |_, _, _| {
                panic!("boom synchronously in handler");
            })
            .unwrap();
        router
            .register("/test/DropPanic", false, false, |_, _, resps| {
                Box::pin(async move {
                    let _guard = PanicOnDrop;
                    resps.send_bytes(vec![1]).await
                })
            })
            .unwrap();

        let (call, task) = router.open("/test/SyncPanic", Some((false, false)), None, Vec::new());
        assert!(task.is_none());
        match tokio_free_ready(call.next_event()) {
            RouterEvent::Terminal { result: Err(err), .. } => assert_eq!(err.code, 13),
            other => panic!("expected INTERNAL terminal from sync panic, got {other:?}"),
        }

        let (call, task) = router.open("/test/DropPanic", Some((false, false)), None, Vec::new());
        let mut task = task.unwrap();
        poll_to_completion(task.as_mut());

        // Drain queued message then observe INTERNAL(13) from drop panic (never hangs).
        let _ = tokio_free_ready(call.next_event());
        match tokio_free_ready(call.next_event()) {
            RouterEvent::Terminal { result: Err(err), .. } => assert_eq!(err.code, 13),
            other => panic!("expected INTERNAL terminal from drop panic, got {other:?}"),
        }
    }

    fn tokio_free_ready<F: Future>(fut: F) -> F::Output {
        let mut fut = Box::pin(fut);
        poll_to_completion(fut.as_mut())
    }
}
