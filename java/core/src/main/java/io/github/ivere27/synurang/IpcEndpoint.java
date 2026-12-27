package io.github.ivere27.synurang;

import java.io.Closeable;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.net.ConnectException;
import java.net.InetSocketAddress;
import java.net.ProtocolFamily;
import java.net.SocketAddress;
import java.net.SocketTimeoutException;
import java.net.StandardProtocolFamily;
import java.net.StandardSocketOptions;
import java.nio.ByteBuffer;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.attribute.PosixFilePermission;
import java.nio.file.attribute.PosixFilePermissions;
import java.time.Duration;
import java.util.Set;

/**
 * SIPC v1 endpoint parsing, TCP (TCP_NODELAY), and reflective Java 16+ UDS
 * transport helpers. Compiles cleanly with {@code --release 8} and never loads JNI
 * unless {@code fd:<N>} is explicitly used via {@link SocketPairSocket}.
 */
final class IpcEndpoint {
    private static final int POSIX_S_IFMT = 0170000;
    private static final int POSIX_S_IFSOCK = 0140000;

    private IpcEndpoint() {}

    static ParsedEndpoint parse(String raw) throws FfiError {
        if (raw == null || raw.isEmpty()) {
            throw new FfiError("IPC endpoint must not be empty", 0, 3);
        }
        if (raw.startsWith("pipe://") || raw.startsWith("pipe:") || raw.startsWith("\\\\.\\pipe\\")) {
            throw new FfiError("Named pipe endpoints are not supported by pure Java IPC", 0, 12);
        }
        if (raw.startsWith("unix://")) {
            String path = raw.substring("unix://".length());
            if (path.isEmpty()) {
                throw new FfiError("Empty unix:// endpoint path", 0, 3);
            }
            return ParsedEndpoint.unix(path);
        }
        if (raw.startsWith("tcp://")) {
            String hostPort = raw.substring("tcp://".length());
            return parseTcp(hostPort);
        }
        if (raw.startsWith("/")) {
            return ParsedEndpoint.unix(raw);
        }
        throw new FfiError("Unsupported IPC endpoint scheme: " + raw, 0, 3);
    }

    static ParsedEndpoint parseChildEndpoint(String env) throws FfiError {
        if (env == null || env.isEmpty()) {
            throw new FfiError(IpcWire.ENV_VAR_IPC + " environment variable is not set", 0, 9);
        }
        if (env.startsWith("fd:")) {
            return ParsedEndpoint.fd(parseFdNumber(env.substring(3), env));
        }
        if (isAllDigits(env)) {
            return ParsedEndpoint.fd(parseFdNumber(env, env));
        }
        return parse(env);
    }

    private static int parseFdNumber(String text, String raw) throws FfiError {
        if (text.isEmpty() || !isAllDigits(text)) {
            throw new FfiError("Invalid fd endpoint: " + raw, 0, 3);
        }
        try {
            int fd = Integer.parseInt(text);
            if (fd < 0) {
                throw new FfiError("Negative fd endpoint: " + raw, 0, 3);
            }
            return fd;
        } catch (NumberFormatException e) {
            throw new FfiError("Invalid fd endpoint: " + raw, 0, 3);
        }
    }

    private static boolean isAllDigits(String s) {
        if (s.isEmpty()) return false;
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c < '0' || c > '9') return false;
        }
        return true;
    }

    private static ParsedEndpoint parseTcp(String hostPort) throws FfiError {
        if (hostPort.isEmpty()) {
            throw new FfiError("Empty tcp:// endpoint", 0, 3);
        }
        String host;
        String portStr;
        if (hostPort.startsWith("[")) {
            int close = hostPort.indexOf(']');
            if (close <= 1 || close + 2 >= hostPort.length() || hostPort.charAt(close + 1) != ':') {
                throw new FfiError("Invalid IPv6 tcp:// endpoint: tcp://" + hostPort, 0, 3);
            }
            host = hostPort.substring(1, close);
            portStr = hostPort.substring(close + 2);
        } else {
            int colon = hostPort.lastIndexOf(':');
            if (colon <= 0 || colon + 1 >= hostPort.length() || hostPort.indexOf(':') != colon) {
                throw new FfiError("Invalid tcp:// endpoint: tcp://" + hostPort, 0, 3);
            }
            host = hostPort.substring(0, colon);
            portStr = hostPort.substring(colon + 1);
        }
        if (!isAllDigits(portStr)) {
            throw new FfiError("Invalid TCP port: " + portStr, 0, 3);
        }
        int port;
        try {
            port = Integer.parseInt(portStr);
        } catch (NumberFormatException e) {
            throw new FfiError("Invalid TCP port: " + portStr, 0, 3);
        }
        if (port < 0 || port > 65535) {
            throw new FfiError("TCP port out of range: " + port, 0, 3);
        }
        return ParsedEndpoint.tcp(host, port);
    }

    static StreamConnection dial(String endpoint) throws FfiError {
        return dial(parse(endpoint), null);
    }

    static StreamConnection dial(String endpoint, Duration timeout) throws FfiError {
        return dial(parse(endpoint), timeout);
    }

    static StreamConnection dial(ParsedEndpoint ep) throws FfiError {
        return dial(ep, null);
    }

    static StreamConnection dial(ParsedEndpoint ep, Duration timeout) throws FfiError {
        switch (ep.kind) {
            case TCP:
                return dialTcp(ep.host, ep.port, timeout);
            case UNIX:
                return dialUnix(ep.path);
            default:
                throw new FfiError("Cannot dial endpoint kind: " + ep.kind, 0, 3);
        }
    }

    static StreamConnection dialTcp(String host, int port) throws FfiError {
        return dialTcp(host, port, null);
    }

    static StreamConnection dialTcp(String host, int port, Duration timeout) throws FfiError {
        SocketChannel ch = null;
        try {
            if (timeout != null) {
                long ms = IpcWire.durationToPositiveMillis(timeout);
                if (ms <= 0L) {
                    throw new FfiError("Timed out connecting TCP " + formatTcp(host, port), 0, 4);
                }
                int timeoutMs = ms > Integer.MAX_VALUE ? Integer.MAX_VALUE : (int) ms;
                ch = SocketChannel.open();
                ch.configureBlocking(true);
                ch.setOption(StandardSocketOptions.TCP_NODELAY, Boolean.TRUE);
                ch.socket().connect(new InetSocketAddress(host, port), timeoutMs);
            } else {
                ch = SocketChannel.open();
                ch.configureBlocking(true);
                ch.setOption(StandardSocketOptions.TCP_NODELAY, Boolean.TRUE);
                ch.connect(new InetSocketAddress(host, port));
            }
            return StreamConnection.fromChannel(ch);
        } catch (SocketTimeoutException e) {
            closeQuietly(ch);
            throw new FfiError("Timed out connecting TCP " + formatTcp(host, port), 0, 4);
        } catch (IOException e) {
            closeQuietly(ch);
            throw new FfiError("Failed to connect TCP " + formatTcp(host, port) + ": " + e.getMessage(), 0, 14);
        }
    }

    static StreamConnection dialUnix(String path) throws FfiError {
        UnixReflection.ensureSupported();
        SocketChannel ch = null;
        try {
            SocketAddress addr = UnixReflection.addressOf(Paths.get(path));
            ch = UnixReflection.openSocketChannel();
            ch.configureBlocking(true);
            ch.connect(addr);
            return StreamConnection.fromChannel(ch);
        } catch (FfiError e) {
            closeQuietly(ch);
            throw e;
        } catch (IOException e) {
            closeQuietly(ch);
            throw new FfiError("Failed to connect UDS unix://" + path + ": " + e.getMessage(), 0, 14);
        }
    }

    static Listener bindListener(String endpoint) throws FfiError {
        return bindListener(parse(endpoint));
    }

    static Listener bindListener(ParsedEndpoint ep) throws FfiError {
        switch (ep.kind) {
            case TCP:
                return bindTcp(ep.host, ep.port);
            case UNIX:
                return bindUnix(ep.path);
            default:
                throw new FfiError("Cannot listen on endpoint kind: " + ep.kind, 0, 3);
        }
    }

    static Listener bindTcp(String host, int port) throws FfiError {
        ServerSocketChannel server = null;
        try {
            server = ServerSocketChannel.open();
            server.configureBlocking(true);
            server.setOption(StandardSocketOptions.SO_REUSEADDR, Boolean.TRUE);
            server.bind(new InetSocketAddress(host, port));
            InetSocketAddress bound = (InetSocketAddress) server.getLocalAddress();
            String canonical = "tcp://" + formatTcp(bound.getHostString(), bound.getPort());
            return new TcpListener(server, canonical);
        } catch (IOException e) {
            closeQuietly(server);
            throw new FfiError("Failed to bind TCP " + formatTcp(host, port) + ": " + e.getMessage(), 0, 14);
        }
    }

    static Listener bindTempUnix() throws FfiError {
        UnixReflection.ensureSupported();
        Path tempDir = null;
        try {
            // Short prefix ("sy-") and filename ("s.sock") keep macOS sun_path under 104 bytes.
            tempDir = Files.createTempDirectory("sy-");
            setDirMode0700(tempDir);
            Path sockPath = tempDir.resolve("s.sock");
            Listener inner = bindUnix(sockPath.toString());
            return new TempUnixListener(inner, tempDir);
        } catch (FfiError e) {
            deleteQuietly(tempDir);
            throw e;
        } catch (IOException e) {
            deleteQuietly(tempDir);
            throw new FfiError("Failed to create temp UDS directory: " + e.getMessage(), 0, 14);
        }
    }

    static Listener bindUnix(String path) throws FfiError {
        UnixReflection.ensureSupported();
        Path sockPath = Paths.get(path).toAbsolutePath();
        Path parent = sockPath.getParent();
        if (parent != null && !Files.exists(parent)) {
            try {
                Files.createDirectories(parent);
                setDirMode0700(parent);
            } catch (IOException e) {
                throw new FfiError("Failed to create socket parent dir: " + e.getMessage(), 0, 14);
            }
        }
        if (Files.exists(sockPath, LinkOption.NOFOLLOW_LINKS)) {
            if (Files.isSymbolicLink(sockPath)
                    || Files.isDirectory(sockPath, LinkOption.NOFOLLOW_LINKS)
                    || Files.isRegularFile(sockPath, LinkOption.NOFOLLOW_LINKS)) {
                throw new FfiError("Refusing to overwrite non-socket path: " + sockPath, 0, 9);
            }
            // Reject FIFOs and device nodes using POSIX st_mode where supported.
            try {
                Object modeObj = Files.getAttribute(sockPath, "unix:mode", LinkOption.NOFOLLOW_LINKS);
                if (modeObj instanceof Integer) {
                    int mode = (Integer) modeObj;
                    if ((mode & POSIX_S_IFMT) != POSIX_S_IFSOCK) {
                        throw new FfiError("Refusing to overwrite non-socket path: " + sockPath, 0, 9);
                    }
                }
            } catch (FfiError e) {
                throw e;
            } catch (UnsupportedOperationException | IllegalArgumentException | IOException ignored) {
                // Non-POSIX filesystem; rely on connect probe below.
            }
            // Probe existing socket with connect() first: refuse active sockets, unlink stale ones only on ECONNREFUSED.
            SocketChannel probe = null;
            try {
                SocketAddress probeAddr = UnixReflection.addressOf(sockPath);
                probe = UnixReflection.openSocketChannel();
                probe.configureBlocking(true);
                probe.connect(probeAddr);
                throw new FfiError("Unix socket already in use: " + sockPath, 0, 9);
            } catch (ConnectException stale) {
                // Connection refused -> stale socket, safe to unlink.
            } catch (FfiError e) {
                throw e;
            } catch (IOException e) {
                throw new FfiError("Existing Unix socket cannot be replaced: " + sockPath + ": " + e.getMessage(), 0, 9);
            } finally {
                closeQuietly(probe);
            }
            try {
                Files.delete(sockPath);
            } catch (IOException e) {
                throw new FfiError("Failed to remove stale socket: " + e.getMessage(), 0, 14);
            }
        }
        ServerSocketChannel server = null;
        boolean bound = false;
        try {
            SocketAddress addr = UnixReflection.addressOf(sockPath);
            server = UnixReflection.openServerSocketChannel();
            server.configureBlocking(true);
            server.bind(addr);
            bound = true;
            setSocketMode0600(sockPath);
            return new UnixListener(server, sockPath, "unix://" + sockPath);
        } catch (FfiError e) {
            closeQuietly(server);
            if (bound) {
                deleteQuietly(sockPath);
            }
            throw e;
        } catch (IOException e) {
            closeQuietly(server);
            if (bound) {
                deleteQuietly(sockPath);
            }
            throw new FfiError("Failed to bind UDS unix://" + sockPath + ": " + e.getMessage(), 0, 14);
        }
    }

    static boolean isUnixDomainSupported() {
        return UnixReflection.SUPPORTED;
    }

    static void setDirMode0700(Path dir) {
        try {
            PosixPermissions.setDirMode0700(dir);
        } catch (LinkageError | UnsupportedOperationException ignored) {}
    }

    private static void setSocketMode0600(Path sock) {
        try {
            PosixPermissions.setSocketMode0600(sock);
        } catch (LinkageError | UnsupportedOperationException ignored) {}
    }

    private static final class PosixPermissions {
        private static final Set<PosixFilePermission> DIR_MODE_0700 =
                PosixFilePermissions.fromString("rwx------");
        private static final Set<PosixFilePermission> SOCK_MODE_0600 =
                PosixFilePermissions.fromString("rw-------");

        static void setDirMode0700(Path dir) {
            try {
                Files.setPosixFilePermissions(dir, DIR_MODE_0700);
            } catch (LinkageError | UnsupportedOperationException | IOException ignored) {}
        }

        static void setSocketMode0600(Path sock) {
            try {
                Files.setPosixFilePermissions(sock, SOCK_MODE_0600);
            } catch (LinkageError | UnsupportedOperationException | IOException ignored) {}
        }
    }

    static String formatTcp(String host, int port) {
        if (host.indexOf(':') >= 0 && !(host.startsWith("[") && host.endsWith("]"))) {
            return "[" + host + "]:" + port;
        }
        return host + ":" + port;
    }

    static void closeQuietly(Closeable closeable) {
        if (closeable == null) return;
        try {
            closeable.close();
        } catch (IOException ignored) {}
    }

    static void deleteQuietly(Path path) {
        if (path == null) return;
        try {
            Files.deleteIfExists(path);
        } catch (IOException ignored) {}
    }

    enum EndpointKind {
        UNIX,
        TCP,
        FD
    }

    static final class ParsedEndpoint {
        final EndpointKind kind;
        final String path;
        final String host;
        final int port;
        final int fd;

        private ParsedEndpoint(EndpointKind kind, String path, String host, int port, int fd) {
            this.kind = kind;
            this.path = path;
            this.host = host;
            this.port = port;
            this.fd = fd;
        }

        static ParsedEndpoint unix(String path) {
            return new ParsedEndpoint(EndpointKind.UNIX, path, null, 0, -1);
        }

        static ParsedEndpoint tcp(String host, int port) {
            return new ParsedEndpoint(EndpointKind.TCP, null, host, port, -1);
        }

        static ParsedEndpoint fd(int fd) {
            return new ParsedEndpoint(EndpointKind.FD, null, null, 0, fd);
        }
    }

    static final class StreamConnection implements Closeable {
        final InputStream in;
        final OutputStream out;
        final Closeable closer;

        StreamConnection(InputStream in, OutputStream out, Closeable closer) {
            this.in = in;
            this.out = out;
            this.closer = closer;
        }

        static StreamConnection fromChannel(SocketChannel channel) {
            return new StreamConnection(
                    new SocketChannelInputStream(channel),
                    new SocketChannelOutputStream(channel),
                    channel);
        }

        @Override
        public void close() {
            closeQuietly(closer);
        }
    }

    interface Listener extends Closeable {
        String getLocalEndpoint();

        StreamConnection accept() throws IOException;

        @Override
        void close();
    }

    private static final class TcpListener implements Listener {
        private final ServerSocketChannel server;
        private final String canonical;

        TcpListener(ServerSocketChannel server, String canonical) {
            this.server = server;
            this.canonical = canonical;
        }

        @Override
        public String getLocalEndpoint() {
            return canonical;
        }

        @Override
        public StreamConnection accept() throws IOException {
            SocketChannel ch = server.accept();
            ch.configureBlocking(true);
            try {
                ch.setOption(StandardSocketOptions.TCP_NODELAY, Boolean.TRUE);
            } catch (IOException | UnsupportedOperationException ignored) {}
            return StreamConnection.fromChannel(ch);
        }

        @Override
        public void close() {
            closeQuietly(server);
        }
    }

    private static final class UnixListener implements Listener {
        private final ServerSocketChannel server;
        private final Path sockPath;
        private final String canonical;

        UnixListener(ServerSocketChannel server, Path sockPath, String canonical) {
            this.server = server;
            this.sockPath = sockPath;
            this.canonical = canonical;
        }

        @Override
        public String getLocalEndpoint() {
            return canonical;
        }

        @Override
        public StreamConnection accept() throws IOException {
            SocketChannel ch = server.accept();
            ch.configureBlocking(true);
            return StreamConnection.fromChannel(ch);
        }

        @Override
        public void close() {
            closeQuietly(server);
            deleteQuietly(sockPath);
        }
    }

    private static final class TempUnixListener implements Listener {
        private final Listener delegate;
        private final Path tempDir;

        TempUnixListener(Listener delegate, Path tempDir) {
            this.delegate = delegate;
            this.tempDir = tempDir;
        }

        @Override
        public String getLocalEndpoint() {
            return delegate.getLocalEndpoint();
        }

        @Override
        public StreamConnection accept() throws IOException {
            return delegate.accept();
        }

        @Override
        public void close() {
            delegate.close();
            deleteQuietly(tempDir);
        }
    }

    /**
     * Avoids Channels.newInputStream/newOutputStream blockingLock() deadlocks
     * between concurrent reader and writer threads on a blocking SocketChannel.
     */
    private static final class SocketChannelInputStream extends InputStream {
        private final SocketChannel channel;
        private final byte[] one = new byte[1];

        SocketChannelInputStream(SocketChannel channel) {
            this.channel = channel;
        }

        @Override
        public int read() throws IOException {
            int n = read(one, 0, 1);
            return n <= 0 ? -1 : (one[0] & 0xff);
        }

        @Override
        public int read(byte[] b, int off, int len) throws IOException {
            if (len == 0) return 0;
            ByteBuffer buf = ByteBuffer.wrap(b, off, len);
            while (true) {
                int n = channel.read(buf);
                if (n != 0) return n;
            }
        }

        @Override
        public void close() throws IOException {
            channel.close();
        }
    }

    private static final class SocketChannelOutputStream extends OutputStream {
        private final SocketChannel channel;
        private final byte[] one = new byte[1];

        SocketChannelOutputStream(SocketChannel channel) {
            this.channel = channel;
        }

        @Override
        public void write(int b) throws IOException {
            one[0] = (byte) b;
            write(one, 0, 1);
        }

        @Override
        public void write(byte[] b, int off, int len) throws IOException {
            if (len == 0) return;
            ByteBuffer buf = ByteBuffer.wrap(b, off, len);
            while (buf.hasRemaining()) {
                channel.write(buf);
            }
        }

        @Override
        public void close() throws IOException {
            channel.close();
        }
    }

    /**
     * Cached reflection holder for Java 16+ UnixDomainSocketAddress so bytecode
     * stays 100% compatible with Java 8 / Android.
     */
    private static final class UnixReflection {
        static final boolean SUPPORTED;
        private static final ProtocolFamily UNIX_FAMILY;
        private static final Method OF_PATH;
        private static final Method OPEN_SOCKET;
        private static final Method OPEN_SERVER;

        static {
            boolean ok = false;
            ProtocolFamily family = null;
            Method ofPath = null;
            Method openSocket = null;
            Method openServer = null;
            try {
                Class<?> udsClass = Class.forName("java.net.UnixDomainSocketAddress");
                family = Enum.valueOf(StandardProtocolFamily.class, "UNIX");
                ofPath = udsClass.getMethod("of", Path.class);
                openSocket = SocketChannel.class.getMethod("open", ProtocolFamily.class);
                openServer = ServerSocketChannel.class.getMethod("open", ProtocolFamily.class);
                ok = true;
            } catch (Throwable ignored) {
                ok = false;
            }
            SUPPORTED = ok;
            UNIX_FAMILY = family;
            OF_PATH = ofPath;
            OPEN_SOCKET = openSocket;
            OPEN_SERVER = openServer;
        }

        static void ensureSupported() throws FfiError {
            if (!SUPPORTED) {
                throw new FfiError("Unix domain sockets require Java 16+", 0, 12);
            }
        }

        static SocketAddress addressOf(Path path) throws FfiError {
            ensureSupported();
            try {
                return (SocketAddress) OF_PATH.invoke(null, path);
            } catch (InvocationTargetException e) {
                Throwable cause = e.getCause() != null ? e.getCause() : e;
                throw new FfiError("Invalid UDS path: " + cause.getMessage(), 0, 3);
            } catch (ReflectiveOperationException e) {
                throw new FfiError("Unix domain socket reflection failed: " + e.getMessage(), 0, 12);
            }
        }

        static SocketChannel openSocketChannel() throws FfiError {
            ensureSupported();
            try {
                return (SocketChannel) OPEN_SOCKET.invoke(null, UNIX_FAMILY);
            } catch (InvocationTargetException e) {
                Throwable cause = e.getCause() != null ? e.getCause() : e;
                throw new FfiError("Failed to open UDS channel: " + cause.getMessage(), 0, 14);
            } catch (ReflectiveOperationException e) {
                throw new FfiError("Unix domain socket reflection failed: " + e.getMessage(), 0, 12);
            }
        }

        static ServerSocketChannel openServerSocketChannel() throws FfiError {
            ensureSupported();
            try {
                return (ServerSocketChannel) OPEN_SERVER.invoke(null, UNIX_FAMILY);
            } catch (InvocationTargetException e) {
                Throwable cause = e.getCause() != null ? e.getCause() : e;
                throw new FfiError("Failed to open UDS server channel: " + cause.getMessage(), 0, 14);
            } catch (ReflectiveOperationException e) {
                throw new FfiError("Unix domain socket reflection failed: " + e.getMessage(), 0, 12);
            }
        }
    }
}
