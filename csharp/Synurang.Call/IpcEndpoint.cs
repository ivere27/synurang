using System.IO.Pipes;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace Synurang;

internal interface IIpcListener : IDisposable
{
    string LocalEndpoint { get; }
    Task<Stream> AcceptAsync(CancellationToken cancellationToken);
}

internal enum IpcEndpointKind
{
    Unix,
    Tcp,
    Pipe,
}

internal readonly record struct IpcParsedEndpoint(IpcEndpointKind Kind, string Address);

internal static class IpcEndpoint
{
    private const string PipePrefix = @"\\.\pipe\";

    internal static IpcParsedEndpoint Parse(string raw)
    {
        var trimmed = (raw ?? string.Empty).Trim();
        if (trimmed.Length == 0)
            throw new ModuleRpcException(3, "IPC endpoint must not be empty");

        if (trimmed.StartsWith("unix://", StringComparison.Ordinal))
        {
            var rest = trimmed["unix://".Length..];
            if (rest.Length == 0)
                throw new ModuleRpcException(3, "unix:// endpoint path is empty");
            return new IpcParsedEndpoint(IpcEndpointKind.Unix, rest);
        }
        if (trimmed.StartsWith("tcp://", StringComparison.Ordinal))
        {
            var rest = trimmed["tcp://".Length..];
            if (rest.Length == 0)
                throw new ModuleRpcException(3, "tcp:// endpoint address is empty");
            return new IpcParsedEndpoint(IpcEndpointKind.Tcp, rest);
        }
        if (trimmed.StartsWith("pipe://", StringComparison.Ordinal))
        {
            var rest = trimmed["pipe://".Length..];
            if (rest.Length == 0)
                throw new ModuleRpcException(3, "pipe:// endpoint name is empty");
            return new IpcParsedEndpoint(IpcEndpointKind.Pipe, rest);
        }
        if (trimmed.StartsWith("pipe:", StringComparison.Ordinal))
        {
            var rest = trimmed["pipe:".Length..];
            if (rest.Length == 0)
                throw new ModuleRpcException(3, "pipe: endpoint name is empty");
            return new IpcParsedEndpoint(IpcEndpointKind.Pipe, rest);
        }
        if (trimmed.StartsWith(PipePrefix, StringComparison.OrdinalIgnoreCase))
            return new IpcParsedEndpoint(IpcEndpointKind.Pipe, trimmed);
        if (trimmed.StartsWith(@"\\", StringComparison.Ordinal))
            throw new ModuleRpcException(3, $"Remote UNC paths are not supported: '{trimmed}'");
        if (trimmed.Contains("://", StringComparison.Ordinal))
            throw new ModuleRpcException(3, $"Unsupported IPC endpoint scheme in '{trimmed}'");

        return new IpcParsedEndpoint(IpcEndpointKind.Unix, trimmed);
    }

    internal static string NormalizePipeShortName(string addr)
    {
        var shortName = addr.StartsWith(PipePrefix, StringComparison.OrdinalIgnoreCase)
            ? addr[PipePrefix.Length..]
            : addr;
        if (string.IsNullOrEmpty(shortName))
            throw new ModuleRpcException(3, "Named pipe name must not be empty");
        if (shortName.Contains('\\') || shortName.Contains('/') || shortName.Contains('\0'))
            throw new ModuleRpcException(3, $"Invalid named pipe name '{addr}'");
        return shortName;
    }

    internal static (string Host, int Port) ParseHostPort(string addr)
    {
        if (addr.StartsWith('['))
        {
            int close = addr.IndexOf(']');
            if (close < 0 || close + 2 > addr.Length || addr[close + 1] != ':')
                throw new ModuleRpcException(3, $"Invalid TCP endpoint '{addr}'");
            string host = addr[1..close];
            if (!int.TryParse(addr[(close + 2)..], out int port) || port is < 0 or > 65535)
                throw new ModuleRpcException(3, $"Invalid TCP port in '{addr}'");
            return (host, port);
        }
        int colon = addr.LastIndexOf(':');
        if (colon <= 0 || colon + 1 >= addr.Length)
            throw new ModuleRpcException(3, $"Invalid TCP endpoint '{addr}'");
        string h = addr[..colon];
        if (!int.TryParse(addr[(colon + 1)..], out int p) || p is < 0 or > 65535)
            throw new ModuleRpcException(3, $"Invalid TCP port in '{addr}'");
        return (h, p);
    }

    internal static async Task<Stream> DialAsync(string raw, CancellationToken cancellationToken)
    {
        var ep = Parse(raw);
        switch (ep.Kind)
        {
            case IpcEndpointKind.Tcp:
            {
                var (host, port) = ParseHostPort(ep.Address);
                if (port == 0)
                    throw new ModuleRpcException(3, $"TCP dial port must be non-zero in '{ep.Address}'");
                bool isIp = IPAddress.TryParse(host, out var ip);
                var socket = isIp
                    ? new Socket(ip!.AddressFamily, SocketType.Stream, ProtocolType.Tcp)
                    : new Socket(SocketType.Stream, ProtocolType.Tcp);
                try
                {
                    socket.NoDelay = true;
                    if (isIp)
                        await socket.ConnectAsync(new IPEndPoint(ip!, port), cancellationToken).ConfigureAwait(false);
                    else
                        await socket.ConnectAsync(host, port, cancellationToken).ConfigureAwait(false);
                    socket.NoDelay = true;
                    return new NetworkStream(socket, ownsSocket: true);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    socket.Dispose();
                    throw new ModuleRpcException(1, "Call cancelled");
                }
                catch (Exception ex)
                {
                    socket.Dispose();
                    throw new ModuleRpcException(14, $"TCP connect {ep.Address}: {ex.Message}");
                }
            }
            case IpcEndpointKind.Unix:
            {
                var socket = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
                try
                {
                    await socket.ConnectAsync(new UnixDomainSocketEndPoint(ep.Address), cancellationToken).ConfigureAwait(false);
                    return new NetworkStream(socket, ownsSocket: true);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    socket.Dispose();
                    throw new ModuleRpcException(1, "Call cancelled");
                }
                catch (Exception ex)
                {
                    socket.Dispose();
                    throw new ModuleRpcException(14, $"Unix connect {ep.Address}: {ex.Message}");
                }
            }
            case IpcEndpointKind.Pipe:
            {
                if (!OperatingSystem.IsWindows())
                    throw new ModuleRpcException(12, "Windows named pipes are only supported on Windows");
                var shortName = NormalizePipeShortName(ep.Address);
                var pipe = new NamedPipeClientStream(".", shortName, PipeDirection.InOut, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
                try
                {
                    await pipe.ConnectAsync(cancellationToken).ConfigureAwait(false);
                    return pipe;
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    pipe.Dispose();
                    throw new ModuleRpcException(1, "Call cancelled");
                }
                catch (Exception ex)
                {
                    pipe.Dispose();
                    throw new ModuleRpcException(14, $"Pipe connect {shortName}: {ex.Message}");
                }
            }
            default:
                throw new ModuleRpcException(3, "Unsupported IPC endpoint");
        }
    }

    internal static IIpcListener BindListener(string raw)
    {
        var ep = Parse(raw);
        switch (ep.Kind)
        {
            case IpcEndpointKind.Tcp:
            {
                var (host, port) = ParseHostPort(ep.Address);
                IPAddress ip;
                if (host == "localhost")
                {
                    ip = IPAddress.Loopback;
                }
                else if (!IPAddress.TryParse(host, out ip!))
                {
                    IPAddress[] addrs;
                    try
                    {
                        addrs = Dns.GetHostAddresses(host);
                    }
                    catch (SocketException ex)
                    {
                        throw new ModuleRpcException(14, $"TCP bind {ep.Address}: {ex.Message}");
                    }
                    if (addrs.Length == 0)
                        throw new ModuleRpcException(14, $"TCP bind {ep.Address}: host not found");
                    ip = addrs[0];
                }
                var socket = new Socket(ip.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
                try
                {
                    if (!OperatingSystem.IsWindows())
                        socket.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                    socket.Bind(new IPEndPoint(ip, port));
                    socket.Listen(128);
                    var bound = (IPEndPoint)socket.LocalEndPoint!;
                    string formatted = bound.AddressFamily == AddressFamily.InterNetworkV6
                        ? $"tcp://[{bound.Address}]:{bound.Port}"
                        : $"tcp://{bound.Address}:{bound.Port}";
                    return new SocketListener(socket, formatted, isTcp: true, unixPath: null);
                }
                catch (Exception ex)
                {
                    socket.Dispose();
                    throw new ModuleRpcException(14, $"TCP bind {ep.Address}: {ex.Message}");
                }
            }
            case IpcEndpointKind.Unix:
            {
                PrepareUnixSocketPath(ep.Address);
                var socket = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
                bool bound = false;
                try
                {
                    socket.Bind(new UnixDomainSocketEndPoint(ep.Address));
                    bound = true;
                    if (!OperatingSystem.IsWindows())
                        SetUnixMode0600(ep.Address);
                    socket.Listen(128);
                    return new SocketListener(socket, "unix://" + ep.Address, isTcp: false, unixPath: ep.Address);
                }
                catch (ModuleRpcException)
                {
                    socket.Dispose();
                    if (bound)
                    {
                        try { File.Delete(ep.Address); } catch { }
                    }
                    throw;
                }
                catch (Exception ex)
                {
                    socket.Dispose();
                    if (bound)
                    {
                        try { File.Delete(ep.Address); } catch { }
                    }
                    throw new ModuleRpcException(14, $"Unix bind {ep.Address}: {ex.Message}");
                }
            }
            case IpcEndpointKind.Pipe:
            {
                if (!OperatingSystem.IsWindows())
                    throw new ModuleRpcException(12, "Windows named pipes are only supported on Windows");
                var shortName = NormalizePipeShortName(ep.Address);
                try
                {
                    return new PipeListener(shortName);
                }
                catch (ModuleRpcException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new ModuleRpcException(14, $"Pipe bind {shortName}: {ex.Message}");
                }
            }
            default:
                throw new ModuleRpcException(3, "Unsupported IPC endpoint");
        }
    }

    internal static void EnsurePrivateDirectory(string dir)
    {
        if (string.IsNullOrEmpty(dir) || dir == ".") return;
        if (OperatingSystem.IsWindows())
        {
            Directory.CreateDirectory(dir);
        }
        else
        {
            Directory.CreateDirectory(dir, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        }
    }

    [UnsupportedOSPlatform("windows")]
    internal static void SetUnixMode0700(string path) =>
        File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);

    [UnsupportedOSPlatform("windows")]
    internal static void SetUnixMode0600(string path) =>
        File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite);

    [DllImport("libc", EntryPoint = "open", SetLastError = true)]
    private static extern int UnixOpen([MarshalAs(UnmanagedType.LPUTF8Str)] string path, int flags);

    [DllImport("libc", EntryPoint = "close")]
    private static extern int UnixClose(int fd);

    [UnsupportedOSPlatform("windows")]
    private static bool IsUnixSocketPath(string path)
    {
        int flags = OperatingSystem.IsMacOS() || OperatingSystem.IsFreeBSD()
            ? 0x0004 // O_RDONLY | O_NONBLOCK on BSD/macOS
            : OperatingSystem.IsLinux()
                ? 0x0800 // O_RDONLY | O_NONBLOCK on Linux
                : -1;
        if (flags < 0)
            return false;

        int fd = UnixOpen(path, flags);
        if (fd >= 0)
        {
            _ = UnixClose(fd);
            return false;
        }

        int errno = Marshal.GetLastPInvokeError();
        if (OperatingSystem.IsLinux())
            return errno == 6 || errno == 95; // ENXIO or EOPNOTSUPP
        return errno == 45 || errno == 6; // EOPNOTSUPP or ENXIO on macOS/FreeBSD
    }

    private static void PrepareUnixSocketPath(string path)
    {
        var dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir))
            EnsurePrivateDirectory(dir);

        if (Directory.Exists(path))
            throw new ModuleRpcException(9, $"Refusing to replace existing directory at '{path}'");

        var info = new FileInfo(path);
        if (info.LinkTarget != null)
            throw new ModuleRpcException(9, $"Refusing to replace existing symlink at '{path}'");

        if (info.Exists)
        {
            if (OperatingSystem.IsWindows())
                throw new ModuleRpcException(9, $"Refusing to replace existing file at '{path}'");

            if (!IsUnixSocketPath(path))
                throw new ModuleRpcException(9, $"Refusing to replace non-socket file at '{path}'");

            using (var probe = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified))
            {
                probe.Blocking = false;
                try
                {
                    probe.Connect(new UnixDomainSocketEndPoint(path));
                    throw new ModuleRpcException(9, "Unix socket is already in use");
                }
                catch (SocketException ex) when (ex.SocketErrorCode == SocketError.ConnectionRefused)
                {
                    // Stale socket: safe to remove below.
                }
                catch (SocketException ex) when (ex.SocketErrorCode is SocketError.WouldBlock or SocketError.InProgress or SocketError.AlreadyInProgress or SocketError.IsConnected)
                {
                    throw new ModuleRpcException(9, "Unix socket is already in use");
                }
                catch (SocketException ex)
                {
                    throw new ModuleRpcException(9, $"Refusing to replace existing socket '{path}': {ex.Message}");
                }
            }

            try
            {
                File.Delete(path);
            }
            catch (Exception ex)
            {
                throw new ModuleRpcException(14, $"Failed to remove stale socket '{path}': {ex.Message}");
            }
        }
    }

    internal static Stream OpenInheritedFdStream(int fd)
    {
        var handle = new SafeSocketHandle((IntPtr)fd, ownsHandle: true);
        Socket? socket = null;
        try
        {
            socket = new Socket(handle);
            return new NetworkStream(socket, ownsSocket: true);
        }
        catch
        {
            if (socket != null)
                socket.Dispose();
            else
                handle.Dispose();
            throw;
        }
    }

    private sealed class SocketListener : IIpcListener
    {
        private readonly Socket _socket;
        private readonly bool _isTcp;
        private readonly string? _unixPath;
        private int _disposed;

        public string LocalEndpoint { get; }

        public SocketListener(Socket socket, string localEndpoint, bool isTcp, string? unixPath)
        {
            _socket = socket;
            LocalEndpoint = localEndpoint;
            _isTcp = isTcp;
            _unixPath = unixPath;
        }

        public async Task<Stream> AcceptAsync(CancellationToken cancellationToken)
        {
            var client = await _socket.AcceptAsync(cancellationToken).ConfigureAwait(false);
            if (_isTcp)
                client.NoDelay = true;
            return new NetworkStream(client, ownsSocket: true);
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
            _socket.Dispose();
            if (_unixPath != null)
            {
                try { File.Delete(_unixPath); } catch { }
            }
        }
    }

    [SupportedOSPlatform("windows")]
    private sealed class PipeListener : IIpcListener
    {
        private readonly string _shortName;
        private readonly object _sync = new();
        private readonly CancellationTokenSource _disposeCts = new();
        private NamedPipeServerStream? _pending;
        private NamedPipeServerStream? _accepting;
        private bool _disposed;

        public string LocalEndpoint { get; }

        public PipeListener(string shortName)
        {
            _shortName = shortName;
            LocalEndpoint = $"pipe://{PipePrefix}{shortName}";
            _pending = CreateServerStream(shortName, firstInstance: true);
        }

        private static NamedPipeServerStream CreateServerStream(string shortName, bool firstInstance)
        {
            var options = PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly;
            if (firstInstance)
                options |= PipeOptions.FirstPipeInstance;
            return new NamedPipeServerStream(
                shortName,
                PipeDirection.InOut,
                NamedPipeServerStream.MaxAllowedServerInstances,
                PipeTransmissionMode.Byte,
                options);
        }

        private void TryReplenishPending()
        {
            bool shouldCreate;
            lock (_sync)
            {
                shouldCreate = !_disposed && _pending == null;
            }
            if (!shouldCreate)
                return;

            NamedPipeServerStream fresh;
            try
            {
                fresh = CreateServerStream(_shortName, firstInstance: false);
            }
            catch
            {
                return;
            }

            bool keep = false;
            lock (_sync)
            {
                if (!_disposed && _pending == null)
                {
                    _pending = fresh;
                    keep = true;
                }
            }
            if (!keep)
            {
                try { fresh.Dispose(); } catch { }
            }
        }

        public async Task<Stream> AcceptAsync(CancellationToken cancellationToken)
        {
            NamedPipeServerStream stream;
            CancellationTokenSource linkedCts;
            lock (_sync)
            {
                if (_disposed) throw new ObjectDisposedException(nameof(PipeListener));
                stream = _pending ?? CreateServerStream(_shortName, firstInstance: false);
                _pending = null;
                _accepting = stream;
                linkedCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, _disposeCts.Token);
            }

            using (linkedCts)
            {
                try
                {
                    await stream.WaitForConnectionAsync(linkedCts.Token).ConfigureAwait(false);
                }
                catch
                {
                    bool disposedNow;
                    lock (_sync)
                    {
                        if (ReferenceEquals(_accepting, stream))
                            _accepting = null;
                        disposedNow = _disposed;
                    }
                    // Replenish the next listening instance BEFORE disposing `stream` so the
                    // kernel pipe instance count stays 1 -> 2 -> 1 on transient accept errors.
                    if (!disposedNow)
                        TryReplenishPending();
                    try { stream.Dispose(); } catch { }
                    if (disposedNow)
                        throw new ObjectDisposedException(nameof(PipeListener));
                    throw;
                }
            }

            bool disposedDuringAccept;
            lock (_sync)
            {
                if (ReferenceEquals(_accepting, stream))
                    _accepting = null;
                disposedDuringAccept = _disposed;
            }
            if (disposedDuringAccept)
            {
                try { stream.Dispose(); } catch { }
                throw new ObjectDisposedException(nameof(PipeListener));
            }
            TryReplenishPending();
            return stream;
        }

        public void Dispose()
        {
            NamedPipeServerStream? pending;
            NamedPipeServerStream? accepting;
            lock (_sync)
            {
                if (_disposed) return;
                _disposed = true;
                pending = _pending;
                _pending = null;
                accepting = _accepting;
                _accepting = null;
            }
            try { _disposeCts.Cancel(); } catch { }
            try { pending?.Dispose(); } catch { }
            try { accepting?.Dispose(); } catch { }
            _disposeCts.Dispose();
        }
    }
}
