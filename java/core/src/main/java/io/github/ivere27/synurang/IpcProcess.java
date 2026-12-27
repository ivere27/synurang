package io.github.ivere27.synurang;

import java.io.Closeable;
import java.io.IOException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Owns a spawned child process and its attached {@link IpcClient}.
 */
public final class IpcProcess implements AutoCloseable {
    private final IpcClient client;
    private final Process process;
    private final int jniPid;
    private final Closeable cleanup;
    private final AtomicBoolean closed = new AtomicBoolean();
    private final Object waitLock = new Object();
    private boolean reaped;
    private int exitCode = -1;

    IpcProcess(IpcClient client, Process process, int jniPid, Closeable cleanup) {
        this.client = client;
        this.process = process;
        this.jniPid = jniPid;
        this.cleanup = cleanup;
    }

    public IpcClient getClient() {
        return client;
    }

    private boolean tryReapJni() {
        synchronized (waitLock) {
            if (reaped) {
                return true;
            }
            if (jniPid <= 0) {
                reaped = true;
                exitCode = -1;
                return true;
            }
            int rc = SynurangJni.nativeTryWaitPid(jniPid);
            if (rc == -2) {
                return false;
            }
            reaped = true;
            exitCode = rc;
            return true;
        }
    }

    private boolean signalJniIfAlive(int signal) {
        synchronized (waitLock) {
            if (reaped || jniPid <= 0) {
                return false;
            }
            int rc = SynurangJni.nativeTryWaitPid(jniPid);
            if (rc != -2) {
                reaped = true;
                exitCode = rc;
                return false;
            }
            SynurangJni.nativeKill(jniPid, signal);
            return true;
        }
    }

    private void reapBlockingJni() {
        synchronized (waitLock) {
            if (reaped || jniPid <= 0) {
                return;
            }
            exitCode = SynurangJni.nativeWaitPid(jniPid);
            reaped = true;
        }
    }

    public boolean isAlive() {
        if (process != null) {
            return process.isAlive();
        }
        return !tryReapJni();
    }

    public int waitFor() throws InterruptedException {
        if (process != null) {
            return process.waitFor();
        }
        synchronized (waitLock) {
            if (reaped) {
                return exitCode;
            }
            if (jniPid <= 0) {
                reaped = true;
                exitCode = -1;
                return -1;
            }
            if (Thread.interrupted()) {
                throw new InterruptedException();
            }
            int rc = SynurangJni.nativeWaitPid(jniPid);
            reaped = true;
            exitCode = rc;
            return rc;
        }
    }

    @Override
    public void close() {
        if (!closed.compareAndSet(false, true)) {
            return;
        }
        try {
            client.close();
        } catch (Throwable ignored) {}
        if (process != null) {
            try {
                if (!process.waitFor(2, TimeUnit.SECONDS)) {
                    process.destroyForcibly();
                    process.waitFor(2, TimeUnit.SECONDS);
                }
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                process.destroyForcibly();
            }
        } else if (jniPid > 0) {
            try {
                if (signalJniIfAlive(15)) {
                    long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(2);
                    while (!tryReapJni() && (deadline - System.nanoTime()) > 0) {
                        Thread.sleep(10);
                    }
                    signalJniIfAlive(9);
                }
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                try {
                    signalJniIfAlive(9);
                } catch (Throwable ignored) {}
            } catch (Throwable ignored) {}
            try {
                reapBlockingJni();
            } catch (Throwable ignored) {}
        }
        if (cleanup != null) {
            try {
                cleanup.close();
            } catch (IOException ignored) {}
        }
    }
}
