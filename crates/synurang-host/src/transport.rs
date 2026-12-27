//! Transport-neutral RPC contract shared by native modules (`ModuleHost`) and
//! lightweight stream IPC (`IpcClient`).

pub use futures_core::Stream;
use futures_util::{stream, StreamExt};
use prost::Message;
use std::{
    future::Future,
    marker::PhantomData,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex, Weak,
    },
    time::Duration,
};
use tokio::sync::Notify;

/// Ordered key-value RPC metadata (supports UTF-8 text and binary `-bin` values).
pub type Metadata = Vec<(String, Vec<u8>)>;

#[derive(Debug, Clone, thiserror::Error)]
#[error("RPC {code}: {message}")]
pub struct RpcError {
    pub code: i32,
    pub message: String,
    /// Original serialized `core.v1.Error` protobuf bytes.
    pub details: Vec<u8>,
    request_closed: bool,
}

pub type RpcResult<T> = std::result::Result<T, RpcError>;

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
        Self {
            code,
            message: message.into(),
            details: Vec::new(),
            request_closed: false,
        }
    }

    pub fn with_details(code: i32, message: impl Into<String>, details: Vec<u8>) -> Self {
        Self {
            code,
            message: message.into(),
            details,
            request_closed: false,
        }
    }

    pub fn encode_core_error(code: i32, application_code: i32, message: &str) -> Vec<u8> {
        CoreError {
            application_code,
            message: message.to_string(),
            grpc_code: code,
        }
        .encode_to_vec()
    }

    /// The request side is closed while responses/status remain readable.
    /// This is distinct from a terminal RPC failure, despite sharing Result.
    pub fn is_request_closed(&self) -> bool {
        self.request_closed
    }

    pub(crate) fn request_closed() -> Self {
        let mut error = Self::new(9, "RPC request side is closed");
        error.request_closed = true;
        error
    }

    pub(crate) fn status(code: i32) -> Self {
        Self::new(
            code,
            match code {
                1 => "Call cancelled",
                4 => "Deadline exceeded",
                12 => "Unknown RPC method",
                14 => "Host is closed",
                _ => "RPC failed",
            },
        )
    }

    pub(crate) fn terminal(code: i32, details: Vec<u8>) -> Self {
        let code = if (1..=16).contains(&code) { code } else { 2 };
        fn varint(data: &[u8], pos: &mut usize) -> Option<u64> {
            let mut value = 0;
            for shift in (0..64).step_by(7) {
                let byte = *data.get(*pos)?;
                *pos += 1;
                if shift == 63 && byte > 1 {
                    return None;
                }
                value |= u64::from(byte & 127) << shift;
                if byte < 128 {
                    return Some(value);
                }
            }
            None
        }
        let mut error = Self::status(code);
        let mut pos = 0;
        while let Some(tag) = varint(&details, &mut pos) {
            match tag & 7 {
                0 => {
                    if varint(&details, &mut pos).is_none() {
                        break;
                    }
                }
                1 => pos = pos.saturating_add(8),
                2 => {
                    let Some(size) =
                        varint(&details, &mut pos).and_then(|n| usize::try_from(n).ok())
                    else {
                        break;
                    };
                    let Some(end) = pos.checked_add(size) else {
                        break;
                    };
                    let Some(bytes) = details.get(pos..end) else {
                        break;
                    };
                    if tag == 18 {
                        error.message = String::from_utf8_lossy(bytes).into_owned();
                    }
                    pos = end;
                }
                5 => pos = pos.saturating_add(4),
                _ => break,
            }
        }
        error.details = details;
        error
    }
}

#[derive(Clone, Default)]
pub struct CancellationToken(Arc<CancellationInner>);

#[derive(Default)]
struct CancellationInner {
    cancelled: AtomicBool,
    notify: Notify,
    waiters: Mutex<Vec<Weak<Notify>>>,
}

impl CancellationToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancel(&self) {
        if !self.0.cancelled.swap(true, Ordering::AcqRel) {
            self.0.notify.notify_waiters();
            let waiters = self.0.waiters.lock().unwrap();
            for waiter in waiters.iter().filter_map(Weak::upgrade) {
                waiter.notify_one();
            }
        }
    }

    pub fn is_cancelled(&self) -> bool {
        self.0.cancelled.load(Ordering::Acquire)
    }

    pub async fn cancelled(&self) {
        loop {
            let notified = self.0.notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if self.is_cancelled() {
                return;
            }
            notified.await;
        }
    }

    #[cfg(feature = "module")]
    pub(crate) fn subscribe_notify(&self, target: &Arc<Notify>) {
        let mut waiters = self.0.waiters.lock().unwrap();
        waiters.retain(|w| w.strong_count() != 0);
        let weak = Arc::downgrade(target);
        if !waiters.iter().any(|w| w.ptr_eq(&weak)) {
            waiters.push(weak);
        }
        if self.is_cancelled() {
            target.notify_one();
        }
    }
}

#[derive(Clone, Default)]
pub struct CallOptions {
    pub timeout: Option<Duration>,
    pub cancellation: Option<CancellationToken>,
    pub metadata: Metadata,
}

impl CallOptions {
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = Some(timeout);
        self
    }

    pub fn with_cancellation(mut self, token: CancellationToken) -> Self {
        self.cancellation = Some(token);
        self
    }

    pub fn with_metadata(mut self, key: impl Into<String>, value: impl Into<Vec<u8>>) -> Self {
        self.metadata.push((key.into(), value.into()));
        self
    }
}

#[derive(Clone, Debug)]
pub struct Method {
    pub path: String,
    pub request_stream: bool,
    pub response_stream: bool,
}

impl Method {
    pub fn new(path: impl Into<String>, request_stream: bool, response_stream: bool) -> Self {
        Self {
            path: path.into(),
            request_stream,
            response_stream,
        }
    }
}

/// Compatibility type aliases matching the `ModuleHost` API.
pub type ModuleMethod = Method;
pub type ModuleCallOptions = CallOptions;

/// One active raw-byte RPC call on any Synurang [`Transport`].
pub trait CallStream: Clone + Send + Sync + 'static {
    fn send(&self, bytes: &[u8]) -> impl Future<Output = RpcResult<()>> + Send;
    fn half_close(&self) -> impl Future<Output = RpcResult<()>> + Send;
    fn recv(&self) -> impl Future<Output = RpcResult<Option<Vec<u8>>>> + Send;
    fn cancel(&self);
    fn cancel_with_code(&self, code: i32);
    fn close(&self) -> impl Future<Output = ()> + Send;
    fn trailers(&self) -> Metadata {
        Vec::new()
    }
}

/// Unified raw-byte RPC transport implemented by [`ModuleHost`] (FFI) and [`IpcClient`] (IPC/TCP).
pub trait Transport: Clone + Send + Sync + 'static {
    type Call: CallStream;

    fn open(
        &self,
        method: Method,
        options: CallOptions,
    ) -> impl Future<Output = RpcResult<Self::Call>> + Send;

    fn unary(
        &self,
        path: impl Into<String> + Send,
        request: &[u8],
        options: CallOptions,
    ) -> impl Future<Output = RpcResult<Vec<u8>>> + Send {
        let path = path.into();
        let request = request.to_vec();
        async move {
            let call = self.open(Method::new(path, false, false), options).await?;
            let result = async {
                match call.send(&request).await {
                    Ok(()) => {}
                    Err(e) if e.is_request_closed() => {}
                    Err(e) => return Err(e),
                }
                match call.half_close().await {
                    Ok(()) => {}
                    Err(e) if e.is_request_closed() => {}
                    Err(e) => return Err(e),
                }
                single_response(&call).await
            }
            .await;
            call.close().await;
            result
        }
    }

    fn server_stream(
        &self,
        path: impl Into<String> + Send,
        request: &[u8],
        options: CallOptions,
    ) -> impl Future<Output = RpcResult<Self::Call>> + Send {
        let path = path.into();
        let request = request.to_vec();
        async move {
            let call = self.open(Method::new(path, false, true), options).await?;
            if let Err(error) = async {
                match call.send(&request).await {
                    Ok(()) => {}
                    Err(e) if e.is_request_closed() => return Ok(()),
                    Err(e) => return Err(e),
                }
                match call.half_close().await {
                    Ok(()) => Ok(()),
                    Err(e) if e.is_request_closed() => Ok(()),
                    Err(e) => Err(e),
                }
            }
            .await
            {
                call.close().await;
                return Err(error);
            }
            Ok(call)
        }
    }

    fn client_stream<S>(
        &self,
        path: impl Into<String> + Send,
        requests: S,
        options: CallOptions,
    ) -> impl Future<Output = RpcResult<Vec<u8>>> + Send
    where
        S: Stream<Item = Vec<u8>> + Send,
    {
        let path = path.into();
        async move {
            let call = self.open(Method::new(path, true, false), options).await?;
            let sending = async {
                futures_util::pin_mut!(requests);
                while let Some(request) = requests.next().await {
                    call.send(&request).await?;
                }
                call.half_close().await
            };
            let receiving = single_response(&call);
            tokio::pin!(sending, receiving);
            let result = tokio::select! {
                result = &mut receiving => result,
                result = &mut sending => match result {
                    Ok(()) => receiving.await,
                    Err(error) if error.is_request_closed() => receiving.await,
                    Err(error) => Err(error),
                },
            };
            call.close().await;
            result
        }
    }

    fn bidi(
        &self,
        path: impl Into<String> + Send,
        options: CallOptions,
    ) -> impl Future<Output = RpcResult<Self::Call>> + Send {
        let path = path.into();
        async move { self.open(Method::new(path, true, true), options).await }
    }
}

pub(crate) async fn single_response<C: CallStream>(call: &C) -> RpcResult<Vec<u8>> {
    let response = call
        .recv()
        .await?
        .ok_or_else(|| RpcError::new(13, "RPC completed without a response"))?;
    if call.recv().await?.is_some() {
        return Err(RpcError::new(13, "RPC produced multiple responses"));
    }
    Ok(response)
}

/// Typed protobuf unary helper used by generated `mode=client` stubs.
pub async fn typed_unary<T, Req, Resp>(
    transport: &T,
    path: &'static str,
    request: Req,
    options: CallOptions,
) -> RpcResult<Resp>
where
    T: Transport,
    Req: Message,
    Resp: Message + Default,
{
    let bytes = transport
        .unary(path, &request.encode_to_vec(), options)
        .await?;
    Resp::decode(bytes.as_slice())
        .map_err(|e| RpcError::new(13, format!("Decode response failed: {e}")))
}

/// Typed protobuf server-streaming helper used by generated `mode=client` stubs.
pub async fn typed_server_stream<T, Req, Resp>(
    transport: &T,
    path: &'static str,
    request: Req,
    options: CallOptions,
) -> RpcResult<TypedReceiver<T::Call, Resp>>
where
    T: Transport,
    Req: Message,
    Resp: Message + Default,
{
    let call = transport
        .server_stream(path, &request.encode_to_vec(), options)
        .await?;
    Ok(TypedReceiver {
        call,
        marker: PhantomData,
    })
}

/// Typed protobuf client-streaming helper used by generated `mode=client` stubs.
pub async fn typed_client_stream<T, Req, Resp, S>(
    transport: &T,
    path: &'static str,
    requests: S,
    options: CallOptions,
) -> RpcResult<Resp>
where
    T: Transport,
    Req: Message + Send,
    Resp: Message + Default,
    S: Stream<Item = Req> + Send,
{
    let encoded = requests.map(|req| req.encode_to_vec());
    let bytes = transport.client_stream(path, encoded, options).await?;
    Resp::decode(bytes.as_slice())
        .map_err(|e| RpcError::new(13, format!("Decode response failed: {e}")))
}

/// Typed protobuf bidirectional-streaming helper used by generated `mode=client` stubs.
pub async fn typed_bidi<T, Req, Resp>(
    transport: &T,
    path: &'static str,
    options: CallOptions,
) -> RpcResult<TypedCall<T::Call, Req, Resp>>
where
    T: Transport,
    Req: Message,
    Resp: Message + Default,
{
    let call = transport.bidi(path, options).await?;
    Ok(TypedCall {
        call,
        marker: PhantomData,
    })
}

/// Typed receive-only handle for server-streaming calls.
#[derive(Clone)]
pub struct TypedReceiver<C: CallStream, Resp> {
    call: C,
    marker: PhantomData<fn() -> Resp>,
}

impl<C: CallStream, Resp: Message + Default + 'static> TypedReceiver<C, Resp> {
    pub async fn recv(&self) -> RpcResult<Option<Resp>> {
        match self.call.recv().await? {
            Some(bytes) => Resp::decode(bytes.as_slice())
                .map(Some)
                .map_err(|e| RpcError::new(13, format!("Decode response failed: {e}"))),
            None => Ok(None),
        }
    }

    pub fn responses(self) -> impl Stream<Item = RpcResult<Resp>> {
        stream::try_unfold(self, |rx| async move {
            match rx.recv().await {
                Ok(Some(msg)) => Ok(Some((msg, rx))),
                Ok(None) => {
                    rx.close().await;
                    Ok(None)
                }
                Err(err) => {
                    rx.close().await;
                    Err(err)
                }
            }
        })
    }

    pub fn cancel(&self) {
        self.call.cancel();
    }

    pub fn cancel_with_code(&self, code: i32) {
        self.call.cancel_with_code(code);
    }

    pub async fn close(&self) {
        self.call.close().await;
    }

    pub fn trailers(&self) -> Metadata {
        self.call.trailers()
    }
}

/// Typed bidirectional stream handle for generated `mode=client` stubs.
#[derive(Clone)]
pub struct TypedCall<C: CallStream, Req, Resp> {
    call: C,
    marker: PhantomData<fn(Req) -> Resp>,
}

impl<C: CallStream, Req: Message, Resp: Message + Default + 'static> TypedCall<C, Req, Resp> {
    pub async fn send(&self, message: &Req) -> RpcResult<()> {
        self.call.send(&message.encode_to_vec()).await
    }

    pub async fn half_close(&self) -> RpcResult<()> {
        self.call.half_close().await
    }

    pub async fn recv(&self) -> RpcResult<Option<Resp>> {
        match self.call.recv().await? {
            Some(bytes) => Resp::decode(bytes.as_slice())
                .map(Some)
                .map_err(|e| RpcError::new(13, format!("Decode response failed: {e}"))),
            None => Ok(None),
        }
    }

    pub fn responses(self) -> impl Stream<Item = RpcResult<Resp>> {
        stream::try_unfold(self, |call| async move {
            match call.recv().await {
                Ok(Some(msg)) => Ok(Some((msg, call))),
                Ok(None) => {
                    call.close().await;
                    Ok(None)
                }
                Err(err) => {
                    call.close().await;
                    Err(err)
                }
            }
        })
    }

    pub fn cancel(&self) {
        self.call.cancel();
    }

    pub fn cancel_with_code(&self, code: i32) {
        self.call.cancel_with_code(code);
    }

    pub async fn close(&self) {
        self.call.close().await;
    }

    pub fn trailers(&self) -> Metadata {
        self.call.trailers()
    }
}
