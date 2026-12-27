package io.github.ivere27.synurang;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.Socket;
import java.net.SocketAddress;
import java.net.SocketException;
import java.nio.channels.SocketChannel;

/**
 * A {@link Socket} backed by a pre-connected socketpair file descriptor.
 * <p>
 * Follows the same pattern as grpc-java's UdsSocket: extends Socket, delegates
 * I/O to the underlying fd via JNI, and lies to OkHttp about TCP-specific
 * properties (e.g., {@link #getTcpNoDelay()} returns true).
 * <p>
 * The socket is already connected at construction time (socketpair creates
 * a pair of connected sockets), so {@link #connect} is a no-op.
 */
@SuppressWarnings("UnsynchronizedOverridesSynchronized")
class SocketPairSocket extends Socket {

    private final int fd;
    private final Object ioLock = new Object();
    private int activeIo = 0;
    private boolean closeRequested = false;
    private boolean fdClosed = false;
    private boolean inputShutdown = false;
    private boolean outputShutdown = false;

    SocketPairSocket(int fd) {
        this.fd = fd;
    }

    private void enterIo() throws SocketException {
        synchronized (ioLock) {
            if (closeRequested || fdClosed) {
                throw new SocketException("Socket closed");
            }
            activeIo++;
        }
    }

    private void exitIo() {
        boolean shouldClose = false;
        synchronized (ioLock) {
            activeIo--;
            if (activeIo == 0 && closeRequested && !fdClosed) {
                fdClosed = true;
                shouldClose = true;
            }
        }
        if (shouldClose) {
            SynurangJni.nativeCloseFd(fd);
        }
    }

    @Override
    public void connect(SocketAddress endpoint) throws IOException {
        // Already connected via socketpair — no-op.
    }

    @Override
    public void connect(SocketAddress endpoint, int timeout) throws IOException {
        // Already connected via socketpair — no-op.
    }

    @Override
    public void bind(SocketAddress bindpoint) {
        // no-op
    }

    @Override
    public InputStream getInputStream() throws IOException {
        synchronized (ioLock) {
            if (closeRequested || fdClosed) throw new SocketException("Socket closed");
        }
        return new SocketPairInputStream();
    }

    @Override
    public OutputStream getOutputStream() throws IOException {
        synchronized (ioLock) {
            if (closeRequested || fdClosed) throw new SocketException("Socket closed");
        }
        return new SocketPairOutputStream();
    }

    @Override
    public void close() throws IOException {
        synchronized (ioLock) {
            if (closeRequested) return;
            closeRequested = true;
            inputShutdown = true;
            outputShutdown = true;
            if (fdClosed) return;
            // Pin fd during shutdown(SHUT_RDWR) so exitIo() cannot close fd concurrently.
            activeIo++;
        }
        try {
            SynurangJni.nativeShutdownFd(fd, 2);
        } catch (Throwable ignored) {
        } finally {
            exitIo();
        }
    }

    // =========================================================================
    // Socket state
    // =========================================================================

    @Override public boolean isConnected() {
        synchronized (ioLock) { return !closeRequested && !fdClosed; }
    }
    @Override public boolean isBound() { return true; }
    @Override public boolean isClosed() {
        synchronized (ioLock) { return closeRequested || fdClosed; }
    }
    @Override public boolean isInputShutdown() {
        synchronized (ioLock) { return inputShutdown; }
    }
    @Override public boolean isOutputShutdown() {
        synchronized (ioLock) { return outputShutdown; }
    }

    @Override
    public void shutdownInput() throws IOException {
        enterIo();
        try {
            SynurangJni.nativeShutdownFd(fd, 0);
            synchronized (ioLock) {
                inputShutdown = true;
            }
        } finally {
            exitIo();
        }
    }

    @Override
    public void shutdownOutput() throws IOException {
        enterIo();
        try {
            SynurangJni.nativeShutdownFd(fd, 1);
            synchronized (ioLock) {
                outputShutdown = true;
            }
        } finally {
            exitIo();
        }
    }

    // =========================================================================
    // Socket options — delegate to setsockopt/getsockopt via JNI
    // =========================================================================

    @Override
    public void setSoTimeout(int timeout) throws SocketException {
        enterIo();
        try {
            SynurangJni.nativeSetSoTimeout(fd, timeout);
        } finally {
            exitIo();
        }
    }

    @Override
    public int getSoTimeout() throws SocketException {
        enterIo();
        try {
            return SynurangJni.nativeGetSoTimeout(fd);
        } finally {
            exitIo();
        }
    }

    @Override
    public void setReceiveBufferSize(int size) throws SocketException {
        enterIo();
        try {
            SynurangJni.nativeSetRecvBufSize(fd, size);
        } finally {
            exitIo();
        }
    }

    @Override
    public int getReceiveBufferSize() throws SocketException {
        enterIo();
        try {
            return SynurangJni.nativeGetRecvBufSize(fd);
        } finally {
            exitIo();
        }
    }

    @Override
    public void setSendBufferSize(int size) throws SocketException {
        enterIo();
        try {
            SynurangJni.nativeSetSendBufSize(fd, size);
        } finally {
            exitIo();
        }
    }

    @Override
    public int getSendBufferSize() throws SocketException {
        enterIo();
        try {
            return SynurangJni.nativeGetSendBufSize(fd);
        } finally {
            exitIo();
        }
    }

    // TCP no-delay: lie to OkHttp — UDS has no Nagle algorithm
    @Override public void setTcpNoDelay(boolean on) { /* no-op */ }
    @Override public boolean getTcpNoDelay() { return true; }

    @Override public int getSoLinger() { return -1; }
    @Override public void setSoLinger(boolean on, int linger) { /* no-op */ }

    // =========================================================================
    // Unsupported IP-specific operations
    // =========================================================================

    @Override public SocketChannel getChannel() { throw new UnsupportedOperationException(); }
    @Override public InetAddress getInetAddress() { throw new UnsupportedOperationException(); }
    @Override public InetAddress getLocalAddress() { throw new UnsupportedOperationException(); }
    @Override public int getPort() { throw new UnsupportedOperationException(); }
    @Override public int getLocalPort() { throw new UnsupportedOperationException(); }
    @Override public boolean getKeepAlive() { throw new UnsupportedOperationException(); }
    @Override public void setKeepAlive(boolean on) { throw new UnsupportedOperationException(); }
    @Override public boolean getOOBInline() { throw new UnsupportedOperationException(); }
    @Override public void setOOBInline(boolean on) { throw new UnsupportedOperationException(); }
    @Override public boolean getReuseAddress() { throw new UnsupportedOperationException(); }
    @Override public void setReuseAddress(boolean on) { throw new UnsupportedOperationException(); }
    @Override public int getTrafficClass() { throw new UnsupportedOperationException(); }
    @Override public void setTrafficClass(int tc) { throw new UnsupportedOperationException(); }
    @Override public void sendUrgentData(int data) { throw new UnsupportedOperationException(); }
    @Override public void setPerformancePreferences(int connectionTime, int latency, int bandwidth) { throw new UnsupportedOperationException(); }

    private static final SocketAddress DUMMY_ADDR = new SocketAddress() {
        private static final long serialVersionUID = 1L;
    };

    @Override
    public SocketAddress getLocalSocketAddress() { return DUMMY_ADDR; }

    @Override
    public SocketAddress getRemoteSocketAddress() { return DUMMY_ADDR; }

    // =========================================================================
    // Inner streams — delegate to JNI read/write
    // =========================================================================

    private class SocketPairInputStream extends InputStream {
        @Override
        public int read() throws IOException {
            byte[] buf = new byte[1];
            int n = read(buf, 0, 1);
            return n <= 0 ? -1 : (buf[0] & 0xFF);
        }

        @Override
        public int read(byte[] b, int off, int len) throws IOException {
            if (b == null) throw new NullPointerException("buffer is null");
            if (off < 0 || len < 0 || off > b.length - len) {
                throw new IndexOutOfBoundsException("invalid buffer offset/length");
            }
            if (len == 0) {
                if (isClosed()) throw new SocketException("Socket closed");
                return 0;
            }
            enterIo();
            try {
                int n = SynurangJni.nativeReadFd(fd, b, off, len);
                return n == 0 ? -1 : n;  // 0 from read() = EOF = -1 in Java
            } catch (FfiError e) {
                throw new IOException(e.getMessage(), e);
            } finally {
                exitIo();
            }
        }

        @Override
        public int available() { return 0; }

        @Override
        public void close() throws IOException {
            SocketPairSocket.this.close();
        }
    }

    private class SocketPairOutputStream extends OutputStream {
        @Override
        public void write(int b) throws IOException {
            write(new byte[]{(byte) b}, 0, 1);
        }

        @Override
        public void write(byte[] b, int off, int len) throws IOException {
            if (b == null) throw new NullPointerException("buffer is null");
            if (off < 0 || len < 0 || off > b.length - len) {
                throw new IndexOutOfBoundsException("invalid buffer offset/length");
            }
            if (len == 0) {
                if (isClosed()) throw new SocketException("Socket closed");
                return;
            }
            enterIo();
            try {
                SynurangJni.nativeWriteFd(fd, b, off, len);
            } catch (FfiError e) {
                throw new IOException(e.getMessage(), e);
            } finally {
                exitIo();
            }
        }

        @Override
        public void flush() { /* no-op for sockets */ }

        @Override
        public void close() throws IOException {
            SocketPairSocket.this.close();
        }
    }
}
