//! Endpoint parsing, Unix/TCP/Named-Pipe listeners & connectors, and 1:1 child spawn streams.

use crate::transport::{RpcError, RpcResult};
use crate::ENV_VAR_IPC;
use std::{
    ffi::OsStr,
    path::PathBuf,
    pin::Pin,
    process::{Child, Command, Stdio},
    sync::{Arc, Mutex},
    task::{Context, Poll},
    time::Duration,
};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

#[cfg(unix)]
struct FdShutdownGuard {
    fd: Mutex<Option<std::os::unix::io::RawFd>>,
}

#[cfg(unix)]
impl FdShutdownGuard {
    fn shutdown_now(&self) {
        let guard = self.fd.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(fd) = *guard {
            unsafe {
                libc::shutdown(fd, libc::SHUT_RDWR);
            }
        }
    }
}

#[cfg(unix)]
struct UnixShutdownStream<S> {
    guard: Arc<FdShutdownGuard>,
    inner: S,
}

#[cfg(unix)]
impl<S> Drop for UnixShutdownStream<S> {
    fn drop(&mut self) {
        // Clear the fd under lock BEFORE `self.inner` drops and closes the OS fd.
        *self.guard.fd.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }
}

#[cfg(unix)]
impl<S: AsyncRead + Unpin> AsyncRead for UnixShutdownStream<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

#[cfg(unix)]
impl<S: AsyncWrite + Unpin> AsyncWrite for UnixShutdownStream<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

#[cfg(unix)]
fn boxed_unix_socket<S: AsyncStream + std::os::unix::io::AsRawFd>(stream: S) -> BoxedStream {
    let guard = Arc::new(FdShutdownGuard {
        fd: Mutex::new(Some(stream.as_raw_fd())),
    });
    let hook_guard = Arc::clone(&guard);
    BoxedStream::with_shutdown_hook(
        UnixShutdownStream {
            guard,
            inner: stream,
        },
        Arc::new(move || hook_guard.shutdown_now()),
    )
}

#[cfg(windows)]
struct PipeShutdownGuard {
    handle: Mutex<Option<usize>>,
}

#[cfg(windows)]
impl PipeShutdownGuard {
    fn shutdown_now(&self) {
        use windows::Win32::Foundation::HANDLE;
        use windows::Win32::System::Pipes::DisconnectNamedPipe;
        let guard = self.handle.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(raw) = *guard {
            unsafe {
                let _ = DisconnectNamedPipe(HANDLE(raw as *mut std::ffi::c_void));
            }
        }
    }
}

#[cfg(windows)]
struct WindowsPipeShutdownStream {
    guard: Arc<PipeShutdownGuard>,
    inner: tokio::net::windows::named_pipe::NamedPipeServer,
}

#[cfg(windows)]
impl Drop for WindowsPipeShutdownStream {
    fn drop(&mut self) {
        *self.guard.handle.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }
}

#[cfg(windows)]
impl AsyncRead for WindowsPipeShutdownStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

#[cfg(windows)]
impl AsyncWrite for WindowsPipeShutdownStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

#[cfg(windows)]
fn boxed_windows_pipe_server(
    server: tokio::net::windows::named_pipe::NamedPipeServer,
) -> BoxedStream {
    use std::os::windows::io::AsRawHandle;
    let guard = Arc::new(PipeShutdownGuard {
        handle: Mutex::new(Some(server.as_raw_handle() as usize)),
    });
    let hook_guard = Arc::clone(&guard);
    BoxedStream::with_shutdown_hook(
        WindowsPipeShutdownStream {
            guard,
            inner: server,
        },
        Arc::new(move || hook_guard.shutdown_now()),
    )
}

#[cfg(unix)]
fn set_cloexec(fd: std::os::unix::io::RawFd) -> std::io::Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
    if flags < 0 {
        return Err(std::io::Error::last_os_error());
    }
    if unsafe { libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC) } < 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(unix)]
fn set_nosigpipe(fd: std::os::unix::io::RawFd) {
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
    unsafe {
        let one: libc::c_int = 1;
        let _ = libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_NOSIGPIPE,
            (&one as *const libc::c_int).cast(),
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
    }
    #[cfg(not(any(target_os = "macos", target_os = "ios", target_os = "freebsd")))]
    let _ = fd;
}

#[cfg(windows)]
fn current_process_owner_sddl() -> std::io::Result<&'static [u16]> {
    use std::os::windows::ffi::OsStrExt;
    use std::sync::OnceLock;
    use windows::core::PWSTR;
    use windows::Win32::Foundation::{
        CloseHandle, LocalFree, ERROR_INSUFFICIENT_BUFFER, HANDLE, HLOCAL,
    };
    use windows::Win32::Security::{
        Authorization::ConvertSidToStringSidW, GetTokenInformation, TokenUser, TOKEN_QUERY,
        TOKEN_USER,
    };
    use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};

    static CACHED_SDDL: OnceLock<Vec<u16>> = OnceLock::new();
    if let Some(sddl) = CACHED_SDDL.get() {
        return Ok(sddl.as_slice());
    }

    struct HandleGuard(HANDLE);
    impl Drop for HandleGuard {
        fn drop(&mut self) {
            if !self.0.is_invalid() && !self.0 .0.is_null() {
                unsafe {
                    let _ = CloseHandle(self.0);
                }
            }
        }
    }

    struct SidStrGuard(PWSTR);
    impl Drop for SidStrGuard {
        fn drop(&mut self) {
            if !self.0 .0.is_null() {
                unsafe {
                    let _ = LocalFree(HLOCAL(self.0 .0.cast()));
                }
            }
        }
    }

    let mut token = HANDLE::default();
    unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) }.map_err(|e| {
        std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            format!("OpenProcessToken failed: {e}"),
        )
    })?;
    let _token_guard = HandleGuard(token);

    let mut needed: u32 = 0;
    let probe = unsafe { GetTokenInformation(token, TokenUser, None, 0, &mut needed) };
    if let Err(err) = probe {
        if err.code() != ERROR_INSUFFICIENT_BUFFER.to_hresult() || needed == 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                format!("GetTokenInformation(TokenUser) size query failed: {err}"),
            ));
        }
    }
    if (needed as usize) < std::mem::size_of::<TOKEN_USER>() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "GetTokenInformation(TokenUser) returned invalid buffer size",
        ));
    }

    // u64 backing guarantees pointer alignment for TOKEN_USER.
    let mut buf = vec![0u64; (needed as usize).div_ceil(std::mem::size_of::<u64>())];
    let buf_len = (buf.len() * std::mem::size_of::<u64>()) as u32;
    unsafe {
        GetTokenInformation(
            token,
            TokenUser,
            Some(buf.as_mut_ptr().cast()),
            buf_len,
            &mut needed,
        )
    }
    .map_err(|e| {
        std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            format!("GetTokenInformation(TokenUser) failed: {e}"),
        )
    })?;

    let token_user = unsafe { &*(buf.as_ptr() as *const TOKEN_USER) };
    let mut sid_pwstr = PWSTR::null();
    unsafe { ConvertSidToStringSidW(token_user.User.Sid, &mut sid_pwstr) }.map_err(|e| {
        std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            format!("ConvertSidToStringSidW failed: {e}"),
        )
    })?;
    let _sid_guard = SidStrGuard(sid_pwstr);
    let user_sid = unsafe { sid_pwstr.to_string() }.map_err(|e| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("Invalid UTF-16 user SID: {e}"),
        )
    })?;
    if !user_sid.starts_with("S-") {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("Unexpected user SID format: {user_sid}"),
        ));
    }

    // Explicit owner + protected DACL: deny Network (NU), allow current token user SID & SYSTEM.
    // Avoids SDDL `OW` (OWNER RIGHTS) which maps to BUILTIN\Administrators under UAC elevation.
    let sddl_text = format!("O:{user_sid}D:P(D;;GA;;;NU)(A;;GA;;;{user_sid})(A;;GA;;;SY)");
    let sddl_wide: Vec<u16> = OsStr::new(&sddl_text)
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    let _ = CACHED_SDDL.set(sddl_wide);
    Ok(CACHED_SDDL.get().unwrap().as_slice())
}

#[cfg(windows)]
fn create_owner_only_pipe(
    opts: &tokio::net::windows::named_pipe::ServerOptions,
    name: &str,
) -> std::io::Result<tokio::net::windows::named_pipe::NamedPipeServer> {
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::{LocalFree, BOOL, HLOCAL};
    use windows::Win32::Security::{
        Authorization::{ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1},
        PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES,
    };

    struct SdGuard(PSECURITY_DESCRIPTOR);
    impl Drop for SdGuard {
        fn drop(&mut self) {
            if !self.0 .0.is_null() {
                unsafe {
                    let _ = LocalFree(HLOCAL(self.0 .0));
                }
            }
        }
    }

    let sddl = current_process_owner_sddl()?;
    let mut sd = PSECURITY_DESCRIPTOR::default();
    unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            PCWSTR::from_raw(sddl.as_ptr()),
            SDDL_REVISION_1,
            &mut sd,
            None,
        )
    }
    .map_err(|e| std::io::Error::new(std::io::ErrorKind::PermissionDenied, e.to_string()))?;
    let _guard = SdGuard(sd);

    let mut sa = SECURITY_ATTRIBUTES {
        nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: sd.0,
        bInheritHandle: BOOL(0),
    };
    unsafe {
        opts.create_with_security_attributes_raw(name, (&mut sa as *mut SECURITY_ATTRIBUTES).cast())
    }
}

#[cfg(windows)]
fn random_pipe_hex() -> RpcResult<String> {
    use std::fmt::Write;
    use windows::Win32::Security::Cryptography::{
        BCryptGenRandom, BCRYPT_ALG_HANDLE, BCRYPT_USE_SYSTEM_PREFERRED_RNG,
    };

    let mut bytes = [0u8; 16];
    let status = unsafe {
        BCryptGenRandom(
            BCRYPT_ALG_HANDLE(std::ptr::null_mut()),
            &mut bytes,
            BCRYPT_USE_SYSTEM_PREFERRED_RNG,
        )
    };
    if status.0 < 0 {
        return Err(RpcError::new(
            14,
            format!(
                "BCryptGenRandom failed: NTSTATUS(0x{:08x})",
                status.0 as u32
            ),
        ));
    }
    let mut hex = String::with_capacity(32);
    for b in bytes {
        let _ = write!(&mut hex, "{b:02x}");
    }
    Ok(hex)
}

/// Parsed IPC or network stream endpoint.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IpcEndpoint {
    Unix(PathBuf),
    Tcp(String),
    Pipe(String),
}

fn normalize_pipe_name(raw: &str) -> RpcResult<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.contains('\0') {
        return Err(RpcError::new(3, "Invalid Windows named pipe name"));
    }
    let suffix = if trimmed.len() >= 9 && trimmed[..9].eq_ignore_ascii_case(r"\\.\pipe\") {
        &trimmed[9..]
    } else if trimmed.starts_with(r"\\") || trimmed.starts_with("//") {
        return Err(RpcError::new(
            3,
            "Remote Windows named pipes are not permitted; use a local \\\\.\\pipe\\<name>",
        ));
    } else {
        trimmed
    };
    if suffix.is_empty()
        || suffix == "."
        || suffix == ".."
        || suffix.contains('\\')
        || suffix.contains('/')
    {
        return Err(RpcError::new(3, "Invalid Windows named pipe name"));
    }
    Ok(format!(r"\\.\pipe\{suffix}"))
}

impl IpcEndpoint {
    /// Parses `unix:///path`, `tcp://host:port`, `pipe://\\.\pipe\name`,
    /// `pipe://<name>`, or a bare OS path (`\\.\pipe\...` on Windows, `/path/...` on Unix).
    pub fn parse(raw: &str) -> RpcResult<Self> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(RpcError::new(3, "IPC endpoint must not be empty"));
        }
        if let Some(rest) = trimmed.strip_prefix("unix://") {
            if rest.is_empty() {
                return Err(RpcError::new(3, "unix:// endpoint path is empty"));
            }
            return Ok(Self::Unix(PathBuf::from(rest)));
        }
        if let Some(rest) = trimmed.strip_prefix("tcp://") {
            if rest.is_empty() {
                return Err(RpcError::new(3, "tcp:// endpoint address is empty"));
            }
            return Ok(Self::Tcp(rest.to_string()));
        }
        if let Some(rest) = trimmed.strip_prefix("pipe://") {
            return Ok(Self::Pipe(normalize_pipe_name(rest)?));
        }
        if trimmed.contains("://") {
            return Err(RpcError::new(3, "Unsupported IPC endpoint scheme"));
        }
        if let Some(rest) = trimmed.strip_prefix("pipe:") {
            return Ok(Self::Pipe(normalize_pipe_name(rest)?));
        }
        if trimmed.len() >= 9 && trimmed[..9].eq_ignore_ascii_case(r"\\.\pipe\") {
            return Ok(Self::Pipe(normalize_pipe_name(trimmed)?));
        }
        Ok(Self::Unix(PathBuf::from(trimmed)))
    }
}

/// Type-erased full-duplex async byte stream (UDS, Named Pipe, TCP, TLS, in-memory duplex).
pub trait AsyncStream: AsyncRead + AsyncWrite + Unpin + Send + 'static {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send + 'static> AsyncStream for T {}

pub struct BoxedStream {
    inner: Pin<Box<dyn AsyncStream>>,
    shutdown_hook: Option<Arc<dyn Fn() + Send + Sync>>,
}

impl BoxedStream {
    pub fn new<S: AsyncStream>(stream: S) -> Self {
        Self {
            inner: Box::pin(stream),
            shutdown_hook: None,
        }
    }

    fn with_shutdown_hook<S: AsyncStream>(stream: S, hook: Arc<dyn Fn() + Send + Sync>) -> Self {
        Self {
            inner: Box::pin(stream),
            shutdown_hook: Some(hook),
        }
    }

    pub(crate) fn take_shutdown_hook(&mut self) -> Option<Arc<dyn Fn() + Send + Sync>> {
        self.shutdown_hook.take()
    }
}

impl AsyncRead for BoxedStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        self.inner.as_mut().poll_read(cx, buf)
    }
}

impl AsyncWrite for BoxedStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        self.inner.as_mut().poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        self.inner.as_mut().poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        self.inner.as_mut().poll_shutdown(cx)
    }
}

/// Connects to `unix://`, `tcp://`, or `pipe://`.
pub async fn connect_endpoint(endpoint: &IpcEndpoint) -> RpcResult<BoxedStream> {
    match endpoint {
        IpcEndpoint::Tcp(addr) => {
            let stream = tokio::net::TcpStream::connect(addr)
                .await
                .map_err(|e| RpcError::new(14, format!("TCP connect {addr}: {e}")))?;
            let _ = stream.set_nodelay(true);
            #[cfg(unix)]
            {
                Ok(boxed_unix_socket(stream))
            }
            #[cfg(not(unix))]
            {
                Ok(BoxedStream::new(stream))
            }
        }
        #[cfg(unix)]
        IpcEndpoint::Unix(path) => {
            use std::os::unix::io::AsRawFd;
            let stream = tokio::net::UnixStream::connect(path)
                .await
                .map_err(|e| RpcError::new(14, format!("Unix connect {}: {e}", path.display())))?;
            set_nosigpipe(stream.as_raw_fd());
            Ok(boxed_unix_socket(stream))
        }
        #[cfg(not(unix))]
        IpcEndpoint::Unix(_) => Err(RpcError::new(
            12,
            "Unix domain sockets are not supported on this platform",
        )),
        #[cfg(windows)]
        IpcEndpoint::Pipe(name) => {
            use tokio::net::windows::named_pipe::ClientOptions;
            const SECURITY_SQOS_PRESENT: u32 = 0x0010_0000;
            let normalized = normalize_pipe_name(name)?;
            let deadline = tokio::time::Instant::now() + Duration::from_millis(500);
            loop {
                let mut opts = ClientOptions::new();
                opts.security_qos_flags(SECURITY_SQOS_PRESENT);
                match opts.open(&normalized) {
                    Ok(client) => return Ok(BoxedStream::new(client)),
                    Err(e)
                        if matches!(e.raw_os_error(), Some(2) | Some(231))
                            && tokio::time::Instant::now() < deadline =>
                    {
                        tokio::time::sleep(Duration::from_millis(10)).await;
                    }
                    Err(e) => {
                        return Err(RpcError::new(
                            14,
                            format!("Named pipe connect {normalized}: {e}"),
                        ))
                    }
                }
            }
        }
        #[cfg(not(windows))]
        IpcEndpoint::Pipe(_) => Err(RpcError::new(
            12,
            "Windows named pipes are only supported on Windows",
        )),
    }
}

/// Listener accepting full-duplex streams on `unix://`, `tcp://`, or `pipe://`.
pub struct IpcListener {
    inner: ListenerInner,
    local_endpoint: String,
}

enum ListenerInner {
    Tcp(tokio::net::TcpListener),
    #[cfg(unix)]
    Unix {
        listener: tokio::net::UnixListener,
        path: PathBuf,
        dev: u64,
        ino: u64,
        remove_on_drop: bool,
    },
    #[cfg(windows)]
    Pipe {
        name: String,
        next: Option<tokio::net::windows::named_pipe::NamedPipeServer>,
    },
}

impl Drop for IpcListener {
    fn drop(&mut self) {
        #[cfg(unix)]
        if let ListenerInner::Unix {
            path,
            dev,
            ino,
            remove_on_drop: true,
            ..
        } = &self.inner
        {
            use std::os::unix::fs::MetadataExt;
            if let Ok(meta) = std::fs::symlink_metadata(path) {
                if meta.dev() == *dev && meta.ino() == *ino {
                    let _ = std::fs::remove_file(path);
                }
            }
        }
    }
}

impl IpcListener {
    pub async fn bind(endpoint: &IpcEndpoint) -> RpcResult<Self> {
        match endpoint {
            IpcEndpoint::Tcp(addr) => {
                let listener = tokio::net::TcpListener::bind(addr)
                    .await
                    .map_err(|e| RpcError::new(14, format!("TCP bind {addr}: {e}")))?;
                let local = listener
                    .local_addr()
                    .map(|a| format!("tcp://{a}"))
                    .unwrap_or_else(|_| format!("tcp://{addr}"));
                Ok(Self {
                    inner: ListenerInner::Tcp(listener),
                    local_endpoint: local,
                })
            }
            #[cfg(unix)]
            IpcEndpoint::Unix(path) => {
                use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
                if let Some(parent) = path.parent() {
                    if !parent.as_os_str().is_empty() {
                        std::fs::create_dir_all(parent).map_err(|e| {
                            RpcError::new(
                                14,
                                format!("Create socket dir {}: {e}", parent.display()),
                            )
                        })?;
                    }
                }
                if let Ok(meta) = std::fs::symlink_metadata(path) {
                    if meta.file_type().is_socket() {
                        match std::os::unix::net::UnixStream::connect(path) {
                            Ok(_) => {
                                return Err(RpcError::new(9, "Unix socket is already in use"));
                            }
                            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                                return Err(RpcError::new(9, "Unix socket is already in use"));
                            }
                            Err(e)
                                if matches!(
                                    e.kind(),
                                    std::io::ErrorKind::ConnectionRefused
                                        | std::io::ErrorKind::NotFound
                                ) =>
                            {
                                if let Err(rm_err) = std::fs::remove_file(path) {
                                    if rm_err.kind() != std::io::ErrorKind::NotFound {
                                        return Err(RpcError::new(
                                            14,
                                            format!(
                                                "Remove stale Unix socket {}: {rm_err}",
                                                path.display()
                                            ),
                                        ));
                                    }
                                }
                            }
                            Err(e) => {
                                return Err(RpcError::new(
                                    14,
                                    format!("Probe Unix socket {}: {e}", path.display()),
                                ));
                            }
                        }
                    }
                }
                let listener = tokio::net::UnixListener::bind(path)
                    .map_err(|e| RpcError::new(14, format!("Unix bind {}: {e}", path.display())))?;
                if let Err(e) =
                    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
                {
                    let _ = std::fs::remove_file(path);
                    return Err(RpcError::new(
                        14,
                        format!("Set Unix socket permissions {}: {e}", path.display()),
                    ));
                }
                let meta = match std::fs::symlink_metadata(path) {
                    Ok(m) => m,
                    Err(e) => {
                        let _ = std::fs::remove_file(path);
                        return Err(RpcError::new(
                            14,
                            format!("Stat Unix socket {}: {e}", path.display()),
                        ));
                    }
                };
                let local = format!("unix://{}", path.display());
                Ok(Self {
                    inner: ListenerInner::Unix {
                        listener,
                        path: path.clone(),
                        dev: meta.dev(),
                        ino: meta.ino(),
                        remove_on_drop: true,
                    },
                    local_endpoint: local,
                })
            }
            #[cfg(not(unix))]
            IpcEndpoint::Unix(_) => Err(RpcError::new(
                12,
                "Unix domain sockets are not supported on this platform",
            )),
            #[cfg(windows)]
            IpcEndpoint::Pipe(name) => {
                use tokio::net::windows::named_pipe::ServerOptions;
                let normalized = normalize_pipe_name(name)?;
                let mut opts = ServerOptions::new();
                opts.first_pipe_instance(true).reject_remote_clients(true);
                let next = create_owner_only_pipe(&opts, &normalized)
                    .map_err(|e| RpcError::new(14, format!("Named pipe bind {normalized}: {e}")))?;
                Ok(Self {
                    inner: ListenerInner::Pipe {
                        name: normalized.clone(),
                        next: Some(next),
                    },
                    local_endpoint: format!("pipe://{normalized}"),
                })
            }
            #[cfg(not(windows))]
            IpcEndpoint::Pipe(_) => Err(RpcError::new(
                12,
                "Windows named pipes are only supported on Windows",
            )),
        }
    }

    /// Returns the canonical bound endpoint string (useful with `tcp://127.0.0.1:0`).
    pub fn local_endpoint(&self) -> &str {
        &self.local_endpoint
    }

    pub(crate) async fn accept_io(&mut self) -> std::io::Result<BoxedStream> {
        match &mut self.inner {
            ListenerInner::Tcp(l) => {
                let (stream, _) = l.accept().await?;
                let _ = stream.set_nodelay(true);
                Ok(BoxedStream::new(stream))
            }
            #[cfg(unix)]
            ListenerInner::Unix { listener, .. } => {
                use std::os::unix::io::AsRawFd;
                let (stream, _) = listener.accept().await?;
                set_nosigpipe(stream.as_raw_fd());
                Ok(BoxedStream::new(stream))
            }
            #[cfg(windows)]
            ListenerInner::Pipe { name, next } => {
                use tokio::net::windows::named_pipe::ServerOptions;
                let server = match next.take() {
                    Some(s) => s,
                    None => {
                        let mut opts = ServerOptions::new();
                        opts.first_pipe_instance(false).reject_remote_clients(true);
                        create_owner_only_pipe(&opts, name.as_str())?
                    }
                };
                let connect_res = server.connect().await;
                // Always replenish the next listening instance BEFORE dropping `server`
                // (even on transient connect() errors) so kernel pipe count stays 1 -> 2 -> 1
                // instead of dropping to 0 and risking ERROR_FILE_NOT_FOUND or name hijack.
                let mut opts = ServerOptions::new();
                opts.first_pipe_instance(false).reject_remote_clients(true);
                if let Ok(fresh) = create_owner_only_pipe(&opts, name.as_str()) {
                    *next = Some(fresh);
                }
                connect_res?;
                Ok(BoxedStream::new(server))
            }
        }
    }

    pub async fn accept(&mut self) -> RpcResult<BoxedStream> {
        self.accept_io()
            .await
            .map_err(|e| RpcError::new(14, format!("IPC accept: {e}")))
    }
}

/// Spawns a 1:1 child process connected via Unix `socketpair` (FD 3) or Windows named pipe.
#[cfg(unix)]
pub async fn spawn_child_stream<S: AsRef<OsStr>>(
    executable: impl AsRef<OsStr>,
    args: &[S],
    handshake_timeout: Duration,
) -> RpcResult<(Child, BoxedStream)> {
    use std::os::unix::io::FromRawFd;
    use std::os::unix::process::CommandExt;

    let _ = handshake_timeout;

    #[cfg(any(
        target_os = "linux",
        target_os = "android",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd"
    ))]
    let sock_type = libc::SOCK_STREAM | libc::SOCK_CLOEXEC;
    #[cfg(not(any(
        target_os = "linux",
        target_os = "android",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd"
    )))]
    let sock_type = libc::SOCK_STREAM;

    let mut fds = [-1i32; 2];
    let rc = unsafe { libc::socketpair(libc::AF_UNIX, sock_type, 0, fds.as_mut_ptr()) };
    if rc != 0 {
        return Err(RpcError::new(
            14,
            format!("socketpair failed: {}", std::io::Error::last_os_error()),
        ));
    }
    let parent_fd = fds[0];
    let mut child_fd = fds[1];

    if let Err(e) = set_cloexec(parent_fd).and_then(|()| set_cloexec(child_fd)) {
        unsafe {
            libc::close(parent_fd);
            libc::close(child_fd);
        }
        return Err(RpcError::new(14, format!("set FD_CLOEXEC failed: {e}")));
    }

    // Ensure child_fd > 2 so Command::spawn's stdio setup (FDs 0, 1, 2) cannot clobber it.
    if child_fd <= 2 {
        let new_fd = unsafe { libc::fcntl(child_fd, libc::F_DUPFD_CLOEXEC, 3) };
        unsafe { libc::close(child_fd) };
        if new_fd < 0 {
            let err = std::io::Error::last_os_error();
            unsafe { libc::close(parent_fd) };
            return Err(RpcError::new(14, format!("F_DUPFD_CLOEXEC failed: {err}")));
        }
        child_fd = new_fd;
    }

    set_nosigpipe(parent_fd);

    let mut cmd = Command::new(executable);
    cmd.args(args)
        .env(ENV_VAR_IPC, "fd:3")
        .stdin(Stdio::null())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit());

    unsafe {
        cmd.pre_exec(move || {
            if child_fd != 3 {
                if libc::dup2(child_fd, 3) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                libc::close(child_fd);
            } else {
                // Ensure FD 3 is NOT CLOEXEC so it survives exec.
                let flags = libc::fcntl(3, libc::F_GETFD);
                if flags < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                if libc::fcntl(3, libc::F_SETFD, flags & !libc::FD_CLOEXEC) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
            }
            Ok(())
        });
    }

    let child_res = cmd.spawn();
    unsafe {
        libc::close(child_fd);
    }
    let mut child = match child_res {
        Ok(c) => c,
        Err(e) => {
            unsafe {
                libc::close(parent_fd);
            }
            return Err(RpcError::new(14, format!("Spawn child failed: {e}")));
        }
    };

    let std_stream = unsafe { std::os::unix::net::UnixStream::from_raw_fd(parent_fd) };
    if let Err(e) = std_stream.set_nonblocking(true) {
        let _ = child.kill();
        let _ = child.wait();
        return Err(RpcError::new(14, format!("set_nonblocking: {e}")));
    }
    let tokio_stream = match tokio::net::UnixStream::from_std(std_stream) {
        Ok(s) => s,
        Err(e) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(RpcError::new(14, format!("UnixStream::from_std: {e}")));
        }
    };
    Ok((child, boxed_unix_socket(tokio_stream)))
}

#[cfg(windows)]
pub async fn spawn_child_stream<S: AsRef<OsStr>>(
    executable: impl AsRef<OsStr>,
    args: &[S],
    handshake_timeout: Duration,
) -> RpcResult<(Child, BoxedStream)> {
    use std::os::windows::io::AsRawHandle;
    use tokio::net::windows::named_pipe::ServerOptions;
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::System::Pipes::GetNamedPipeClientProcessId;

    struct ChildDropGuard(Option<Child>);
    impl Drop for ChildDropGuard {
        fn drop(&mut self) {
            if let Some(mut child) = self.0.take() {
                let _ = child.kill();
                let _ = child.wait();
            }
        }
    }

    let pipe_name = format!(r"\\.\pipe\synurang-ipc-{}", random_pipe_hex()?);

    let mut opts = ServerOptions::new();
    opts.first_pipe_instance(true)
        .reject_remote_clients(true)
        .max_instances(1);
    let server = create_owner_only_pipe(&opts, &pipe_name)
        .map_err(|e| RpcError::new(14, format!("CreateNamedPipe failed: {e}")))?;

    let child = Command::new(executable)
        .args(args)
        .env(ENV_VAR_IPC, format!("pipe:{pipe_name}"))
        .stdin(Stdio::null())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit())
        .spawn()
        .map_err(|e| RpcError::new(14, format!("Spawn child failed: {e}")))?;
    let mut child_guard = ChildDropGuard(Some(child));

    {
        let connect_fut = server.connect();
        tokio::pin!(connect_fut);
        let timeout_fut = tokio::time::sleep(handshake_timeout);
        tokio::pin!(timeout_fut);
        let mut poll_interval = tokio::time::interval(Duration::from_millis(25));
        loop {
            tokio::select! {
                res = &mut connect_fut => {
                    if let Err(e) = res {
                        return Err(RpcError::new(14, format!("ConnectNamedPipe failed: {e}")));
                    }
                    break;
                }
                _ = &mut timeout_fut => {
                    return Err(RpcError::new(
                        4,
                        "Timed out waiting for child process to connect to IPC pipe",
                    ));
                }
                _ = poll_interval.tick() => {
                    if let Some(child) = child_guard.0.as_mut() {
                        if let Ok(Some(status)) = child.try_wait() {
                            return Err(RpcError::new(
                                14,
                                format!("Child process exited before connecting to IPC pipe ({status})"),
                            ));
                        }
                    }
                }
            }
        }
    }

    let expected_pid = child_guard.0.as_ref().unwrap().id();
    let mut client_pid: u32 = 0;
    unsafe { GetNamedPipeClientProcessId(HANDLE(server.as_raw_handle()), &mut client_pid) }
        .map_err(|e| RpcError::new(14, format!("GetNamedPipeClientProcessId failed: {e}")))?;
    if client_pid != expected_pid {
        return Err(RpcError::new(
            7,
            format!(
                "Unexpected IPC pipe client PID {client_pid} (expected child PID {expected_pid})"
            ),
        ));
    }

    let child = child_guard.0.take().unwrap();
    Ok((child, boxed_windows_pipe_server(server)))
}

/// Child-side helper: opens the stream specified by `SYNURANG_IPC` (`fd:<N>`, `<N>`, `pipe:...`, `unix://...`, `tcp://...`).
pub async fn open_child_stream() -> RpcResult<BoxedStream> {
    let raw = std::env::var(ENV_VAR_IPC)
        .map_err(|_| RpcError::new(9, format!("{ENV_VAR_IPC} environment variable not set")))?;
    let trimmed = raw.trim();

    #[cfg(unix)]
    if let Some(fd_str) = trimmed.strip_prefix("fd:").or_else(|| {
        (!trimmed.is_empty() && trimmed.bytes().all(|b| b.is_ascii_digit())).then_some(trimmed)
    }) {
        use std::os::unix::io::FromRawFd;
        let fd: i32 = fd_str
            .parse()
            .map_err(|_| RpcError::new(3, format!("Invalid {ENV_VAR_IPC} fd: {trimmed}")))?;
        if fd < 0 {
            return Err(RpcError::new(
                3,
                format!("Invalid negative {ENV_VAR_IPC} fd: {fd}"),
            ));
        }
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { libc::fstat(fd, &mut st) } != 0 {
            return Err(RpcError::new(
                3,
                format!("fstat fd {fd} failed: {}", std::io::Error::last_os_error()),
            ));
        }
        if (st.st_mode & libc::S_IFMT) != libc::S_IFSOCK {
            return Err(RpcError::new(
                3,
                format!("{ENV_VAR_IPC} fd {fd} is not a socket"),
            ));
        }
        set_cloexec(fd)
            .map_err(|e| RpcError::new(14, format!("set FD_CLOEXEC on fd {fd}: {e}")))?;
        set_nosigpipe(fd);

        let std_stream = unsafe { std::os::unix::net::UnixStream::from_raw_fd(fd) };
        std_stream
            .set_nonblocking(true)
            .map_err(|e| RpcError::new(14, format!("set_nonblocking fd {fd}: {e}")))?;
        let tokio_stream = tokio::net::UnixStream::from_std(std_stream)
            .map_err(|e| RpcError::new(14, format!("UnixStream::from_std fd {fd}: {e}")))?;
        return Ok(BoxedStream::new(tokio_stream));
    }

    let endpoint = IpcEndpoint::parse(trimmed)?;
    connect_endpoint(&endpoint).await
}

#[cfg(all(test, windows))]
mod windows_pipe_tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn owner_sddl_uses_explicit_user_sid_not_owner_rights() {
        let wide = current_process_owner_sddl().expect("current_process_owner_sddl");
        let text = String::from_utf16_lossy(&wide[..wide.len().saturating_sub(1)]);
        assert!(
            text.starts_with("O:S-"),
            "expected explicit owner SID prefix, got: {text}"
        );
        assert!(
            text.contains("D:P(D;;GA;;;NU)(A;;GA;;;S-"),
            "expected protected DACL with explicit NU deny and user SID allow, got: {text}"
        );
        assert!(
            text.ends_with(")(A;;GA;;;SY)"),
            "expected SYSTEM allow ACE, got: {text}"
        );
        assert!(
            !text.contains(";;;OW)"),
            "SDDL must not rely on OWNER RIGHTS (OW): {text}"
        );
    }

    #[tokio::test]
    async fn pipe_listener_keeps_listening_instance_on_transient_connect_error() {
        use tokio::net::windows::named_pipe::ClientOptions;

        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let name = format!(r"\\.\pipe\synurang-gap-test-{}-{nanos}", std::process::id());
        let mut listener = IpcListener::bind(&IpcEndpoint::Pipe(name.clone()))
            .await
            .unwrap();

        // Client opens and immediately closes before server accepts (can trigger ERROR_NO_DATA
        // or immediate disconnect), then a second client connects immediately after.
        let name_c1 = name.clone();
        let c1 = tokio::spawn(async move {
            let mut opts = ClientOptions::new();
            opts.security_qos_flags(0x0010_0000);
            if let Ok(cli) = opts.open(&name_c1) {
                drop(cli);
            }
        });
        let _ = listener.accept_io().await;
        c1.await.unwrap();

        // Listener MUST still hold a live listening instance (`next.is_some()`), so a
        // fresh client can open immediately without ERROR_FILE_NOT_FOUND and without
        // waiting for the next `accept_io()` call.
        match &listener.inner {
            ListenerInner::Pipe { next, .. } => {
                assert!(
                    next.is_some(),
                    "pipe listener dropped to 0 listening instances after accept_io()"
                );
            }
            _ => panic!("expected pipe listener"),
        }

        let mut opts = ClientOptions::new();
        opts.security_qos_flags(0x0010_0000);
        let cli2 = opts
            .open(&name)
            .expect("second client should connect immediately without ERROR_FILE_NOT_FOUND");
        let srv2 = listener.accept_io().await.unwrap();
        drop(srv2);
        drop(cli2);
    }
}
