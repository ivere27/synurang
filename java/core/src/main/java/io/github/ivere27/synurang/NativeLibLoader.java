package io.github.ivere27.synurang;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.security.SecureRandom;
import java.util.Locale;

/**
 * Loads the synurang_jni native library with automatic extraction from JAR resources.
 * <p>
 * Load order:
 * <ol>
 *   <li>System property {@code synurang.library.path} — direct path to the native lib</li>
 *   <li>JAR resource {@code /native/{os}-{arch}/{libname}} — extract to temp dir</li>
 *   <li>Fallback: {@code System.loadLibrary("synurang_jni")} (Android / manual {@code -Djava.library.path})</li>
 * </ol>
 */
class NativeLibLoader {
    private static volatile boolean loaded;

    static synchronized boolean tryLoad() {
        if (loaded) return true;
        try {
            load();
            return true;
        } catch (UnsatisfiedLinkError e) {
            return false;
        }
    }

    static synchronized void load() {
        if (loaded) return;

        // 1. Explicit path via system property
        String explicitPath = System.getProperty("synurang.library.path");
        if (explicitPath != null && !explicitPath.isEmpty()) {
            System.load(explicitPath);
            loaded = true;
            return;
        }

        // 2. Try extracting from JAR resource
        String resource = nativeResourcePath();
        if (resource != null) {
            try (InputStream in = NativeLibLoader.class.getResourceAsStream(resource)) {
                if (in != null) {
                    File tempDir = createTempDir("synurang-jni-");
                    // deleteOnExit runs in LIFO order: register dir first, file second.
                    tempDir.deleteOnExit();
                    File tempFile = new File(tempDir, resourceFileName(resource));
                    tempFile.deleteOnExit();
                    try (FileOutputStream out = new FileOutputStream(tempFile)) {
                        byte[] buf = new byte[8192];
                        int n;
                        while ((n = in.read(buf)) != -1) {
                            out.write(buf, 0, n);
                        }
                    }
                    System.load(tempFile.getAbsolutePath());
                    loaded = true;
                    return;
                }
            } catch (IOException | UnsatisfiedLinkError ignored) {
                // Fall through to System.loadLibrary
            }
        }

        // 3. Fallback: standard library path (Android, manual -Djava.library.path)
        System.loadLibrary("synurang_jni");
        loaded = true;
    }

    private static File createTempDir(String prefix) throws IOException {
        String tmpDirProp = System.getProperty("java.io.tmpdir");
        File baseDir = (tmpDirProp != null && !tmpDirProp.isEmpty()) ? new File(tmpDirProp) : null;
        SecureRandom rng = new SecureRandom();
        for (int attempt = 0; attempt < 32; attempt++) {
            long token = rng.nextLong();
            if (token == Long.MIN_VALUE) {
                token = 0L;
            }
            String name = prefix + Long.toHexString(Math.abs(token));
            File candidate = baseDir != null ? new File(baseDir, name) : new File(name);
            if (candidate.mkdir()) {
                candidate.setReadable(false, false);
                candidate.setWritable(false, false);
                candidate.setExecutable(false, false);
                candidate.setReadable(true, true);
                candidate.setWritable(true, true);
                candidate.setExecutable(true, true);
                return candidate;
            }
        }
        throw new IOException("Failed to create temporary directory for native library");
    }

    private static String nativeResourcePath() {
        String os = detectOS();
        String arch = detectArch();
        if (os == null || arch == null) return null;

        String libName;
        if ("windows".equals(os)) {
            libName = "synurang_jni.dll";
        } else if ("macos".equals(os)) {
            libName = "libsynurang_jni.dylib";
        } else {
            libName = "libsynurang_jni.so";
        }
        return "/native/" + os + "-" + arch + "/" + libName;
    }

    private static String resourceFileName(String resourcePath) {
        int idx = resourcePath.lastIndexOf('/');
        return idx >= 0 ? resourcePath.substring(idx + 1) : resourcePath;
    }

    private static String detectOS() {
        String name = System.getProperty("os.name", "").toLowerCase(Locale.ROOT);
        if (name.contains("linux")) return "linux";
        if (name.contains("mac") || name.contains("darwin")) return "macos";
        if (name.contains("win")) return "windows";
        return null;
    }

    private static String detectArch() {
        String arch = System.getProperty("os.arch", "").toLowerCase(Locale.ROOT);
        if (arch.equals("amd64") || arch.equals("x86_64")) return "x86_64";
        if (arch.equals("x86") || arch.equals("i386") || arch.equals("i686")) return "x86";
        if (arch.equals("arm") || arch.equals("armv7l") || arch.equals("armhf")) return "armv7";
        if (arch.equals("aarch64") || arch.equals("arm64")) return "aarch64";
        return null;
    }
}
