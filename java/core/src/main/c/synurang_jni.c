// Synurang JNI Native Layer
//
// Thin C wrapper (~250 lines) providing JNI bindings for dlopen/dlsym
// and the Synurang plugin C ABI.
//
// Function pointer signatures match the C ABI from src/plugin_host_unix.cpp:
//   Invoke:  char* fn(char* method, char* data, int data_len, int* resp_len)
//   Free:    void  fn(char* ptr)
//   Stream:  uint64_t open(char* method)
//            int send(uint64_t handle, char* data, int data_len)
//            char* recv(uint64_t handle, int* resp_len, int* status)
//            void close_send(uint64_t handle)
//            void close(uint64_t handle)
//
// Unary invoke:
//   resp_len >= 0 -> raw protobuf payload
//   resp_len < 0  -> serialized core.v1.Error payload
//
// Stream recv:
//   status == 0 -> raw protobuf payload
//   status == 1 -> EOF
//   status < 0  -> serialized core.v1.Error payload

#include <jni.h>
#include <stdio.h>
#include <stdlib.h>
#include <stddef.h>
#include <string.h>
#include <stdint.h>
#include <limits.h>
#include <errno.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#include <unistd.h>
#include <dirent.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <signal.h>
#include <sys/time.h>
#include <sys/stat.h>
#include <fcntl.h>

#ifdef __APPLE__
#include <crt_externs.h>
#endif

#ifdef __linux__
#include <sys/syscall.h>
#if !defined(__ANDROID__) || __ANDROID_API__ >= 31
// close_range() syscall (Linux 5.9+, glibc 2.34+, Android API 31+)
#ifndef __NR_close_range
#define __NR_close_range 436
#endif
#endif
#endif
#endif

// FFI function pointer types matching Synurang exports
typedef char* (*synurang_invoke_func)(char* method, char* data, int data_len, int* resp_len);
typedef void (*synurang_free_func)(char* ptr);
typedef uint64_t (*synurang_stream_open_func)(char* method);
typedef int (*synurang_stream_send_func)(uint64_t handle, char* data, int data_len);
typedef char* (*synurang_stream_recv_func)(uint64_t handle, int* resp_len, int* status);
typedef void (*synurang_stream_close_send_func)(uint64_t handle);
typedef void (*synurang_stream_close_func)(uint64_t handle);

// Helper: throw a Java FfiError exception
static void throw_ffi_error(JNIEnv *env, const char *msg) {
    jclass cls = (*env)->FindClass(env, "io/github/ivere27/synurang/FfiError");
    if (cls != NULL) {
        (*env)->ThrowNew(env, cls, msg);
    }
}

static void throw_ffi_error_payload(JNIEnv *env, const char *payload, jint payload_len) {
    if (payload_len < 0) {
        throw_ffi_error(env, "invalid ffi error payload length");
        return;
    }
    jclass cls = (*env)->FindClass(env, "io/github/ivere27/synurang/FfiError");
    if (cls == NULL) return;

    jmethodID from_payload = (*env)->GetStaticMethodID(
        env,
        cls,
        "fromPayload",
        "([B)Lio/github/ivere27/synurang/FfiError;"
    );
    if (from_payload == NULL) {
        (*env)->ExceptionClear(env);
        throw_ffi_error(env, "failed to decode ffi error payload");
        return;
    }

    jbyteArray array = (*env)->NewByteArray(env, payload_len);
    if (array == NULL) {
        return;
    }
    if (payload_len > 0 && payload != NULL) {
        (*env)->SetByteArrayRegion(env, array, 0, payload_len, (const jbyte *)payload);
        if ((*env)->ExceptionCheck(env)) {
            return;
        }
    }

    jobject error = (*env)->CallStaticObjectMethod(env, cls, from_payload, array);
    if ((*env)->ExceptionCheck(env)) {
        return;
    }
    if (error != NULL) {
        (*env)->Throw(env, error);
    }
}

#ifndef _WIN32
static const char *safe_strerror(int errnum, char *buf, size_t buflen) {
    if (buflen == 0) {
        return "unknown error";
    }
    buf[0] = '\0';
#if (defined(__GLIBC__) || (defined(__ANDROID__) && __ANDROID_API__ >= 23)) && defined(_GNU_SOURCE)
    const char *res = strerror_r(errnum, buf, buflen);
    if (res != NULL && res[0] != '\0') {
        return res;
    }
#else
    if (strerror_r(errnum, buf, buflen) == 0 && buf[0] != '\0') {
        return buf;
    }
#endif
    snprintf(buf, buflen, "errno %d", errnum);
    return buf;
}
#endif

// =============================================================================
// Plugin Loading
// =============================================================================

JNIEXPORT jlong JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeOpen(JNIEnv *env, jclass clazz, jstring path) {
    (void)clazz;
#ifdef _WIN32
    const char *c_path = (*env)->GetStringUTFChars(env, path, NULL);
    if (c_path == NULL) return 0;

    HMODULE handle = LoadLibraryA(c_path);
    (*env)->ReleaseStringUTFChars(env, path, c_path);

    if (handle == NULL) {
        char buf[256];
        DWORD err = GetLastError();
        snprintf(buf, sizeof(buf), "LoadLibrary failed (error %lu)", (unsigned long)err);
        throw_ffi_error(env, buf);
        return 0;
    }
    return (jlong)(uintptr_t)handle;
#else
    const char *c_path = (*env)->GetStringUTFChars(env, path, NULL);
    if (c_path == NULL) return 0;

    void *handle = dlopen(c_path, RTLD_LAZY);
    (*env)->ReleaseStringUTFChars(env, path, c_path);

    if (handle == NULL) {
        const char *dl_err = dlerror();
        throw_ffi_error(env, dl_err != NULL ? dl_err : "dlopen failed");
        return 0;
    }
    return (jlong)(uintptr_t)handle;
#endif
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeClose(JNIEnv *env, jclass clazz, jlong handle) {
    (void)env;
    (void)clazz;
#ifdef _WIN32
    if (handle != 0) {
        FreeLibrary((HMODULE)(uintptr_t)handle);
    }
#else
    if (handle != 0) {
        dlclose((void *)(uintptr_t)handle);
    }
#endif
}

JNIEXPORT jlong JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeLookupSymbol(JNIEnv *env, jclass clazz, jlong handle, jstring name) {
    (void)clazz;
#ifdef _WIN32
    const char *c_name = (*env)->GetStringUTFChars(env, name, NULL);
    if (c_name == NULL) return 0;

    FARPROC sym = GetProcAddress((HMODULE)(uintptr_t)handle, c_name);
    (*env)->ReleaseStringUTFChars(env, name, c_name);

    return (jlong)(uintptr_t)sym;
#else
    const char *c_name = (*env)->GetStringUTFChars(env, name, NULL);
    if (c_name == NULL) return 0;

    void *sym = dlsym((void *)(uintptr_t)handle, c_name);
    (*env)->ReleaseStringUTFChars(env, name, c_name);

    return (jlong)(uintptr_t)sym;
#endif
}

// =============================================================================
// Unary RPC
// =============================================================================

JNIEXPORT jbyteArray JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeInvoke(
    JNIEnv *env, jclass clazz,
    jlong invokePtr, jlong freePtr,
    jstring method, jbyteArray data
) {
    (void)clazz;
    synurang_invoke_func invoke_fn = (synurang_invoke_func)(uintptr_t)invokePtr;
    synurang_free_func free_fn = (synurang_free_func)(uintptr_t)freePtr;

    // Convert method string
    const char *c_method = (*env)->GetStringUTFChars(env, method, NULL);
    if (c_method == NULL) return NULL;

    // Convert data bytes
    char *c_data = NULL;
    int data_len = 0;
    if (data != NULL) {
        data_len = (*env)->GetArrayLength(env, data);
        if (data_len > 0) {
            c_data = (char *)malloc((size_t)data_len);
            if (c_data == NULL) {
                (*env)->ReleaseStringUTFChars(env, method, c_method);
                throw_ffi_error(env, "malloc failed");
                return NULL;
            }
            (*env)->GetByteArrayRegion(env, data, 0, data_len, (jbyte *)c_data);
            if ((*env)->ExceptionCheck(env)) {
                free(c_data);
                (*env)->ReleaseStringUTFChars(env, method, c_method);
                return NULL;
            }
        }
    }

    // Call the plugin
    int resp_len = 0;
    char *resp = invoke_fn((char *)c_method, c_data, data_len, &resp_len);

    (*env)->ReleaseStringUTFChars(env, method, c_method);
    free(c_data);

    if (resp == NULL) {
        if (resp_len == 0) {
            return (*env)->NewByteArray(env, 0);
        }
        throw_ffi_error(env, "plugin returned null");
        return NULL;
    }

    if (resp_len == INT_MIN) {
        free_fn(resp);
        throw_ffi_error(env, "plugin returned invalid response length");
        return NULL;
    }

    int copy_len = resp_len < 0 ? -resp_len : resp_len;
    if (resp_len < 0) {
        throw_ffi_error_payload(env, resp, copy_len);
        free_fn(resp);
        return NULL;
    }

    // Copy response to Java byte array
    jbyteArray result = (*env)->NewByteArray(env, copy_len);
    if (result == NULL) {
        free_fn(resp);
        return NULL;
    }
    if (copy_len > 0) {
        (*env)->SetByteArrayRegion(env, result, 0, copy_len, (jbyte *)resp);
    }

    free_fn(resp);
    return result;
}

// =============================================================================
// Streaming
// =============================================================================

JNIEXPORT jlong JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeStreamOpen(
    JNIEnv *env, jclass clazz,
    jlong openPtr, jstring method
) {
    (void)clazz;
    synurang_stream_open_func open_fn = (synurang_stream_open_func)(uintptr_t)openPtr;

    const char *c_method = (*env)->GetStringUTFChars(env, method, NULL);
    if (c_method == NULL) return 0;

    uint64_t handle = open_fn((char *)c_method);
    (*env)->ReleaseStringUTFChars(env, method, c_method);

    return (jlong)handle;
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeStreamSend(
    JNIEnv *env, jclass clazz,
    jlong sendPtr, jlong handle, jbyteArray data
) {
    (void)clazz;
    synurang_stream_send_func send_fn = (synurang_stream_send_func)(uintptr_t)sendPtr;

    char *c_data = NULL;
    int data_len = 0;
    if (data != NULL) {
        data_len = (*env)->GetArrayLength(env, data);
        if (data_len > 0) {
            c_data = (char *)malloc((size_t)data_len);
            if (c_data == NULL) {
                throw_ffi_error(env, "malloc failed");
                return -1;
            }
            (*env)->GetByteArrayRegion(env, data, 0, data_len, (jbyte *)c_data);
            if ((*env)->ExceptionCheck(env)) {
                free(c_data);
                return -1;
            }
        }
    }

    int result = send_fn((uint64_t)handle, c_data, data_len);
    free(c_data);

    return (jint)result;
}

JNIEXPORT jbyteArray JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeStreamRecv(
    JNIEnv *env, jclass clazz,
    jlong recvPtr, jlong freePtr, jlong handle
) {
    (void)clazz;
    synurang_stream_recv_func recv_fn = (synurang_stream_recv_func)(uintptr_t)recvPtr;
    synurang_free_func free_fn = (synurang_free_func)(uintptr_t)freePtr;

    int resp_len = 0;
    int status = 0;
    char *resp = recv_fn((uint64_t)handle, &resp_len, &status);

    if (status == 1) {
        if (resp != NULL) free_fn(resp);
        return NULL;
    }

    if (status < 0) {
        if (resp != NULL && resp_len > 0) {
            throw_ffi_error_payload(env, resp, resp_len);
            free_fn(resp);
        } else {
            if (resp != NULL) free_fn(resp);
            throw_ffi_error(env, "stream error");
        }
        return NULL;
    }

    if (status != 0) {
        if (resp != NULL) free_fn(resp);
        throw_ffi_error(env, "stream error");
        return NULL;
    }

    if (resp_len < 0) {
        if (resp != NULL) free_fn(resp);
        throw_ffi_error(env, "plugin returned invalid response length");
        return NULL;
    }

    if (resp == NULL) {
        if (resp_len == 0) {
            return (*env)->NewByteArray(env, 0);
        }
        throw_ffi_error(env, "plugin returned null");
        return NULL;
    }

    jbyteArray result = (*env)->NewByteArray(env, resp_len);
    if (result == NULL) {
        free_fn(resp);
        return NULL;
    }
    if (resp_len > 0) {
        (*env)->SetByteArrayRegion(env, result, 0, resp_len, (jbyte *)resp);
    }

    free_fn(resp);
    return result;
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeStreamCloseSend(
    JNIEnv *env, jclass clazz,
    jlong closeSendPtr, jlong handle
) {
    (void)env;
    (void)clazz;
    synurang_stream_close_send_func fn = (synurang_stream_close_send_func)(uintptr_t)closeSendPtr;
    fn((uint64_t)handle);
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeStreamClose(
    JNIEnv *env, jclass clazz,
    jlong closePtr, jlong handle
) {
    (void)env;
    (void)clazz;
    synurang_stream_close_func fn = (synurang_stream_close_func)(uintptr_t)closePtr;
    fn((uint64_t)handle);
}

// =============================================================================
// Process Host — socketpair + fork/exec (Unix only)
// =============================================================================

#ifdef _WIN32

JNIEXPORT jintArray JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeSocketpair(JNIEnv *env, jclass clazz) {
    (void)clazz;
    throw_ffi_error(env, "Process host not supported on Windows");
    return NULL;
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeForkExec(
    JNIEnv *env, jclass clazz,
    jstring executable, jobjectArray args, jint childFd
) {
    (void)clazz;
    (void)executable;
    (void)args;
    (void)childFd;
    throw_ffi_error(env, "Process host not supported on Windows");
    return -1;
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeKill(
    JNIEnv *env, jclass clazz, jint pid, jint sig
) {
    (void)clazz;
    (void)pid;
    (void)sig;
    throw_ffi_error(env, "Process host not supported on Windows");
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeWaitPid(
    JNIEnv *env, jclass clazz, jint pid
) {
    (void)clazz;
    (void)pid;
    throw_ffi_error(env, "Process host not supported on Windows");
    return -1;
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeTryWaitPid(
    JNIEnv *env, jclass clazz, jint pid
) {
    (void)clazz;
    (void)pid;
    throw_ffi_error(env, "Process host not supported on Windows");
    return -1;
}

JNIEXPORT jboolean JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeIsAlive(
    JNIEnv *env, jclass clazz, jint pid
) {
    (void)clazz;
    (void)pid;
    throw_ffi_error(env, "Process host not supported on Windows");
    return JNI_FALSE;
}

// =============================================================================
// Raw fd I/O stubs (Windows)
// =============================================================================

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeReadFd(
    JNIEnv *env, jclass clazz,
    jint fd, jbyteArray buf, jint offset, jint len
) {
    (void)clazz;
    (void)fd;
    (void)buf;
    (void)offset;
    (void)len;
    throw_ffi_error(env, "fd I/O not supported on Windows");
    return -1;
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeWriteFd(
    JNIEnv *env, jclass clazz,
    jint fd, jbyteArray buf, jint offset, jint len
) {
    (void)clazz;
    (void)fd;
    (void)buf;
    (void)offset;
    (void)len;
    throw_ffi_error(env, "fd I/O not supported on Windows");
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeCloseFd(
    JNIEnv *env, jclass clazz, jint fd
) {
    (void)clazz;
    (void)fd;
    throw_ffi_error(env, "fd I/O not supported on Windows");
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeShutdownFd(
    JNIEnv *env, jclass clazz, jint fd, jint how
) {
    (void)clazz;
    (void)fd;
    (void)how;
    throw_ffi_error(env, "fd I/O not supported on Windows");
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeSetSoTimeout(
    JNIEnv *env, jclass clazz, jint fd, jint timeoutMs
) {
    (void)clazz;
    (void)fd;
    (void)timeoutMs;
    throw_ffi_error(env, "fd I/O not supported on Windows");
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeGetSoTimeout(
    JNIEnv *env, jclass clazz, jint fd
) {
    (void)clazz;
    (void)fd;
    throw_ffi_error(env, "fd I/O not supported on Windows");
    return 0;
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeGetRecvBufSize(
    JNIEnv *env, jclass clazz, jint fd
) {
    (void)clazz;
    (void)fd;
    throw_ffi_error(env, "fd I/O not supported on Windows");
    return 0;
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeGetSendBufSize(
    JNIEnv *env, jclass clazz, jint fd
) {
    (void)clazz;
    (void)fd;
    throw_ffi_error(env, "fd I/O not supported on Windows");
    return 0;
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeSetRecvBufSize(
    JNIEnv *env, jclass clazz, jint fd, jint size
) {
    (void)clazz;
    (void)fd;
    (void)size;
    throw_ffi_error(env, "fd I/O not supported on Windows");
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeSetSendBufSize(
    JNIEnv *env, jclass clazz, jint fd, jint size
) {
    (void)clazz;
    (void)fd;
    (void)size;
    throw_ffi_error(env, "fd I/O not supported on Windows");
}

#else // !_WIN32

static int set_fd_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);
    if (flags < 0) {
        return -1;
    }
    if ((flags & FD_CLOEXEC) == 0) {
        if (fcntl(fd, F_SETFD, flags | FD_CLOEXEC) < 0) {
            return -1;
        }
    }
    return 0;
}

JNIEXPORT jintArray JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeSocketpair(JNIEnv *env, jclass clazz) {
    (void)clazz;
    int fds[2];
    int rc;
#ifdef SOCK_CLOEXEC
    rc = socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, fds);
    if (rc < 0 && (errno == EINVAL || errno == EPROTONOSUPPORT)) {
        rc = socketpair(AF_UNIX, SOCK_STREAM, 0, fds);
    }
#else
    rc = socketpair(AF_UNIX, SOCK_STREAM, 0, fds);
#endif
    if (rc < 0) {
        int err = errno;
        char errbuf[128];
        throw_ffi_error(env, safe_strerror(err, errbuf, sizeof(errbuf)));
        return NULL;
    }

    if (set_fd_cloexec(fds[0]) < 0 || set_fd_cloexec(fds[1]) < 0) {
        int err = errno;
        close(fds[0]);
        close(fds[1]);
        char errbuf[128];
        throw_ffi_error(env, safe_strerror(err, errbuf, sizeof(errbuf)));
        return NULL;
    }

#ifdef SO_NOSIGPIPE
    {
        int one = 1;
        (void)setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        (void)setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    }
#endif

    jint jfds[2] = { fds[0], fds[1] };
    jintArray result = (*env)->NewIntArray(env, 2);
    if (result == NULL) {
        close(fds[0]);
        close(fds[1]);
        return NULL;
    }
    (*env)->SetIntArrayRegion(env, result, 0, 2, jfds);
    return result;
}

static char *resolve_executable_path(const char *exec) {
    if (exec == NULL || exec[0] == '\0') {
        return NULL;
    }
    if (strchr(exec, '/') != NULL) {
        size_t n = strlen(exec) + 1;
        char *copy = (char *)malloc(n);
        if (copy != NULL) {
            memcpy(copy, exec, n);
        }
        return copy;
    }
    const char *path_env = getenv("PATH");
    if (path_env == NULL || path_env[0] == '\0') {
        return NULL;
    }
    size_t exec_len = strlen(exec);
    const char *p = path_env;
    while (1) {
        const char *colon = strchr(p, ':');
        size_t dir_len = colon != NULL ? (size_t)(colon - p) : strlen(p);
        size_t total = (dir_len == 0 ? 1 : dir_len) + 1 + exec_len + 1;
        char *candidate = (char *)malloc(total);
        if (candidate == NULL) {
            return NULL;
        }
        if (dir_len == 0) {
            candidate[0] = '.';
            candidate[1] = '/';
            memcpy(candidate + 2, exec, exec_len + 1);
        } else {
            memcpy(candidate, p, dir_len);
            candidate[dir_len] = '/';
            memcpy(candidate + dir_len + 1, exec, exec_len + 1);
        }
        struct stat st;
        if (stat(candidate, &st) == 0 && !S_ISDIR(st.st_mode) && access(candidate, X_OK) == 0) {
            return candidate;
        }
        free(candidate);
        if (colon == NULL) {
            break;
        }
        p = colon + 1;
    }
    return NULL;
}

static void release_argv_strings(JNIEnv *env, jobjectArray args, const char **argv, int count) {
    if (args == NULL || argv == NULL || count <= 0) {
        return;
    }
    jthrowable pending = (*env)->ExceptionOccurred(env);
    if (pending != NULL) {
        (*env)->ExceptionClear(env);
    }
    for (int i = 0; i < count; i++) {
        if (argv[i + 1] != NULL) {
            jstring arg = (jstring)(*env)->GetObjectArrayElement(env, args, i);
            if (arg != NULL) {
                (*env)->ReleaseStringUTFChars(env, arg, argv[i + 1]);
                (*env)->DeleteLocalRef(env, arg);
            }
        }
    }
    if (pending != NULL) {
        (*env)->Throw(env, pending);
        (*env)->DeleteLocalRef(env, pending);
    }
}

static int parse_nonneg_fd(const char *s, size_t max_len) {
    if (s == NULL || max_len == 0 || s[0] == '\0') {
        return -1;
    }
    long val = 0;
    for (size_t i = 0; i < max_len && s[i] != '\0'; i++) {
        char ch = s[i];
        if (ch < '0' || ch > '9') {
            return -1;
        }
        val = val * 10 + (ch - '0');
        if (val > INT_MAX) {
            return -1;
        }
    }
    return (int)val;
}

#if defined(__linux__) && defined(SYS_getdents64)
struct synurang_linux_dirent64 {
    uint64_t d_ino;
    int64_t d_off;
    unsigned short d_reclen;
    unsigned char d_type;
    char d_name[];
};
#endif

static void close_fds_from_4(void) {
#if defined(__linux__) && (!defined(__ANDROID__) || __ANDROID_API__ >= 31)
    if (syscall(__NR_close_range, 4U, ~0U, 0U) == 0) {
        return;
    }
#endif
#if defined(__linux__) && defined(SYS_getdents64)
    {
        int dir_fd = open("/proc/self/fd", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (dir_fd >= 0) {
            char buf[4096];
            const size_t reclen_off = offsetof(struct synurang_linux_dirent64, d_reclen);
            const size_t name_off = offsetof(struct synurang_linux_dirent64, d_name);
            for (;;) {
                long nread = syscall(SYS_getdents64, dir_fd, buf, sizeof(buf));
                if (nread < 0) {
                    if (errno == EINTR) {
                        continue;
                    }
                    break;
                }
                if (nread == 0) {
                    break;
                }
                long bpos = 0;
                while (bpos + (long)name_off < nread) {
                    unsigned short reclen = 0;
                    memcpy(&reclen, buf + bpos + reclen_off, sizeof(reclen));
                    if (reclen < name_off || bpos + (long)reclen > nread) {
                        break;
                    }
                    int fd = parse_nonneg_fd(buf + bpos + name_off, (size_t)reclen - name_off);
                    if (fd >= 4 && fd != dir_fd) {
                        close(fd);
                    }
                    bpos += (long)reclen;
                }
            }
            close(dir_fd);
            return;
        }
    }
#elif defined(__linux__) || defined(__APPLE__)
    {
#ifdef __APPLE__
        const char *fd_dir_path = "/dev/fd";
#else
        const char *fd_dir_path = "/proc/self/fd";
#endif
        DIR *dir = opendir(fd_dir_path);
        if (dir != NULL) {
            int dir_fd = dirfd(dir);
            struct dirent *ent;
            while ((ent = readdir(dir)) != NULL) {
                int fd = parse_nonneg_fd(ent->d_name, strlen(ent->d_name));
                if (fd >= 4 && fd != dir_fd) {
                    close(fd);
                }
            }
            closedir(dir);
            return;
        }
    }
#endif
    long maxfd = sysconf(_SC_OPEN_MAX);
    if (maxfd < 0 || maxfd > 65536) {
        maxfd = 65536;
    }
    for (int fd = 4; fd < (int)maxfd; fd++) {
        close(fd);
    }
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeForkExec(
    JNIEnv *env, jclass clazz,
    jstring executable, jobjectArray args, jint childFd
) {
    (void)clazz;
    if (executable == NULL || childFd < 0) {
        throw_ffi_error(env, "invalid executable or child fd");
        return -1;
    }

    const char *c_exec = (*env)->GetStringUTFChars(env, executable, NULL);
    if (c_exec == NULL) return -1;

    char *resolved_exec = resolve_executable_path(c_exec);
    if (resolved_exec == NULL) {
        (*env)->ReleaseStringUTFChars(env, executable, c_exec);
        throw_ffi_error(env, "executable not found in PATH");
        return -1;
    }

    int argc = args != NULL ? (*env)->GetArrayLength(env, args) : 0;

    // Build argv: [executable, args..., NULL]
    const char **argv = (const char **)calloc((size_t)argc + 2, sizeof(char *));
    if (argv == NULL) {
        free(resolved_exec);
        (*env)->ReleaseStringUTFChars(env, executable, c_exec);
        throw_ffi_error(env, "malloc failed");
        return -1;
    }
    argv[0] = c_exec;
    int built_argc = 0;
    for (int i = 0; i < argc; i++) {
        jstring arg = (jstring)(*env)->GetObjectArrayElement(env, args, i);
        if ((*env)->ExceptionCheck(env)) {
            if (arg != NULL) {
                (*env)->DeleteLocalRef(env, arg);
            }
            release_argv_strings(env, args, argv, built_argc);
            free(resolved_exec);
            (*env)->ReleaseStringUTFChars(env, executable, c_exec);
            free(argv);
            return -1;
        }
        if (arg == NULL) {
            release_argv_strings(env, args, argv, built_argc);
            free(resolved_exec);
            (*env)->ReleaseStringUTFChars(env, executable, c_exec);
            free(argv);
            throw_ffi_error(env, "null argument in process args");
            return -1;
        }
        argv[i + 1] = (*env)->GetStringUTFChars(env, arg, NULL);
        (*env)->DeleteLocalRef(env, arg);
        if (argv[i + 1] == NULL) {
            release_argv_strings(env, args, argv, built_argc);
            free(resolved_exec);
            (*env)->ReleaseStringUTFChars(env, executable, c_exec);
            free(argv);
            return -1;
        }
        built_argc = i + 1;
    }
    argv[argc + 1] = NULL;

    // Build envp: copy current environ, replace/add SYNURANG_IPC=fd:3
#ifdef __APPLE__
    char ***environ_ptr = _NSGetEnviron();
    char **cur_env = environ_ptr != NULL ? *environ_ptr : NULL;
#else
    extern char **environ;
    char **cur_env = environ;
#endif
    int env_count = 0;
    if (cur_env != NULL) {
        while (cur_env[env_count] != NULL) {
            env_count++;
        }
    }

    const char **envp = (const char **)malloc(sizeof(char *) * ((size_t)env_count + 2));
    if (envp == NULL) {
        release_argv_strings(env, args, argv, built_argc);
        free(resolved_exec);
        (*env)->ReleaseStringUTFChars(env, executable, c_exec);
        free(argv);
        throw_ffi_error(env, "malloc failed");
        return -1;
    }
    int j = 0;
    if (cur_env != NULL) {
        for (int i = 0; i < env_count && cur_env[i] != NULL; i++) {
            if (strncmp(cur_env[i], "SYNURANG_IPC=", 13) != 0 && j < env_count) {
                envp[j++] = cur_env[i];
            }
        }
    }
    envp[j++] = "SYNURANG_IPC=fd:3";
    envp[j] = NULL;

    pid_t pid = fork();
    if (pid < 0) {
        int err = errno;
        release_argv_strings(env, args, argv, built_argc);
        free(resolved_exec);
        (*env)->ReleaseStringUTFChars(env, executable, c_exec);
        free(argv);
        free(envp);
        char errbuf[128];
        throw_ffi_error(env, safe_strerror(err, errbuf, sizeof(errbuf)));
        return -1;
    }

    if (pid == 0) {
        // Child process — only async-signal-safe functions from here

        // Dup child fd to 3 and ensure FD_CLOEXEC is cleared on fd 3
        if (childFd != 3) {
            int dup_rc;
            do {
                dup_rc = dup2(childFd, 3);
            } while (dup_rc < 0 && errno == EINTR);
            if (dup_rc < 0) {
                _exit(126);
            }
            close(childFd);
        } else {
            int flags = fcntl(3, F_GETFD);
            if (flags < 0) {
                _exit(126);
            }
            if ((flags & FD_CLOEXEC) != 0 && fcntl(3, F_SETFD, flags & ~FD_CLOEXEC) < 0) {
                _exit(126);
            }
        }

        // Close all fds > 3 to prevent leaking parent's fds.
        close_fds_from_4();

        // execve with pre-resolved PATH and explicit envp (setenv/execvp are not async-signal-safe)
        execve(resolved_exec, (char *const *)argv, (char *const *)envp);
        _exit(127);  // exec failed
    }

    // Parent — release JNI strings
    release_argv_strings(env, args, argv, built_argc);
    free(resolved_exec);
    (*env)->ReleaseStringUTFChars(env, executable, c_exec);
    free(argv);
    free(envp);

    // Close child's end in parent
    close(childFd);

    return (jint)pid;
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeKill(
    JNIEnv *env, jclass clazz, jint pid, jint sig
) {
    (void)env;
    (void)clazz;
    if (pid <= 0) {
        return;
    }
    kill((pid_t)pid, sig);
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeWaitPid(
    JNIEnv *env, jclass clazz, jint pid
) {
    (void)env;
    (void)clazz;
    if (pid <= 0) {
        return -1;
    }
    int status = 0;
    pid_t rc;
    do {
        rc = waitpid((pid_t)pid, &status, 0);
    } while (rc < 0 && errno == EINTR);
    if (rc < 0) {
        return -1;
    }
    if (WIFEXITED(status)) {
        return (jint)WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return (jint)(128 + WTERMSIG(status));
    }
    return -1;
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeTryWaitPid(
    JNIEnv *env, jclass clazz, jint pid
) {
    (void)env;
    (void)clazz;
    if (pid <= 0) {
        return -1;
    }
    int status = 0;
    pid_t rc;
    do {
        rc = waitpid((pid_t)pid, &status, WNOHANG);
    } while (rc < 0 && errno == EINTR);
    if (rc == 0) {
        return -2;
    }
    if (rc < 0) {
        return -1;
    }
    if (WIFEXITED(status)) {
        return (jint)WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return (jint)(128 + WTERMSIG(status));
    }
    return -1;
}

JNIEXPORT jboolean JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeIsAlive(
    JNIEnv *env, jclass clazz, jint pid
) {
    (void)env;
    (void)clazz;
    if (pid <= 0) {
        return JNI_FALSE;
    }
    return kill((pid_t)pid, 0) == 0 ? JNI_TRUE : JNI_FALSE;
}

// =============================================================================
// Raw fd I/O — for SocketPairSocket
// =============================================================================

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeReadFd(
    JNIEnv *env, jclass clazz,
    jint fd, jbyteArray buf, jint offset, jint len
) {
    (void)clazz;
    if (fd < 0) {
        throw_ffi_error(env, "invalid file descriptor");
        return -1;
    }
    if (buf == NULL) {
        jclass cls = (*env)->FindClass(env, "java/lang/NullPointerException");
        if (cls != NULL) (*env)->ThrowNew(env, cls, "buffer is null");
        return -1;
    }
    jsize arr_len = (*env)->GetArrayLength(env, buf);
    if (offset < 0 || len < 0 || offset > arr_len - len) {
        jclass cls = (*env)->FindClass(env, "java/lang/IndexOutOfBoundsException");
        if (cls != NULL) (*env)->ThrowNew(env, cls, "invalid buffer offset/length");
        return -1;
    }
    if (len == 0) {
        return 0;
    }

    char stack_buf[8192];
    char *heap_buf = NULL;
    char *c_buf = stack_buf;
    if (len > (jint)sizeof(stack_buf)) {
        heap_buf = (char *)malloc((size_t)len);
        if (heap_buf == NULL) {
            throw_ffi_error(env, "malloc failed");
            return -1;
        }
        c_buf = heap_buf;
    }

    ssize_t n;
    int err = 0;
    do {
        n = read(fd, c_buf, (size_t)len);
        err = (n < 0) ? errno : 0;
    } while (n < 0 && err == EINTR);

    if (n > 0) {
        (*env)->SetByteArrayRegion(env, buf, offset, (jint)n, (const jbyte *)c_buf);
        if ((*env)->ExceptionCheck(env)) {
            free(heap_buf);
            return -1;
        }
    }
    free(heap_buf);

    if (n < 0) {
        if (err == EAGAIN || err == EWOULDBLOCK) {
            // Timeout (SO_RCVTIMEO expired)
            jclass cls = (*env)->FindClass(env, "java/net/SocketTimeoutException");
            if (cls != NULL) (*env)->ThrowNew(env, cls, "Read timed out");
            return -1;
        }
        char errbuf[128];
        throw_ffi_error(env, safe_strerror(err, errbuf, sizeof(errbuf)));
        return -1;
    }
    return (jint)n;  // 0 = EOF
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeWriteFd(
    JNIEnv *env, jclass clazz,
    jint fd, jbyteArray buf, jint offset, jint len
) {
    (void)clazz;
    if (fd < 0) {
        throw_ffi_error(env, "invalid file descriptor");
        return;
    }
    if (buf == NULL) {
        jclass cls = (*env)->FindClass(env, "java/lang/NullPointerException");
        if (cls != NULL) (*env)->ThrowNew(env, cls, "buffer is null");
        return;
    }
    jsize arr_len = (*env)->GetArrayLength(env, buf);
    if (offset < 0 || len < 0 || offset > arr_len - len) {
        jclass cls = (*env)->FindClass(env, "java/lang/IndexOutOfBoundsException");
        if (cls != NULL) (*env)->ThrowNew(env, cls, "invalid buffer offset/length");
        return;
    }
    if (len == 0) {
        return;
    }

    char stack_buf[8192];
    char *heap_buf = NULL;
    char *c_buf = stack_buf;
    if (len > (jint)sizeof(stack_buf)) {
        heap_buf = (char *)malloc((size_t)len);
        if (heap_buf == NULL) {
            throw_ffi_error(env, "malloc failed");
            return;
        }
        c_buf = heap_buf;
    }

    (*env)->GetByteArrayRegion(env, buf, offset, len, (jbyte *)c_buf);
    if ((*env)->ExceptionCheck(env)) {
        free(heap_buf);
        return;
    }

    ssize_t written = 0;
    while (written < len) {
        ssize_t n;
#ifdef MSG_NOSIGNAL
        n = send(fd, c_buf + written, (size_t)(len - written), MSG_NOSIGNAL);
        if (n < 0 && errno == ENOTSOCK) {
            n = write(fd, c_buf + written, (size_t)(len - written));
        }
#else
        n = write(fd, c_buf + written, (size_t)(len - written));
#endif
        if (n < 0) {
            int err = errno;
            if (err == EINTR) {
                continue;
            }
            free(heap_buf);
            char errbuf[128];
            throw_ffi_error(env, safe_strerror(err, errbuf, sizeof(errbuf)));
            return;
        }
        if (n == 0) {
            free(heap_buf);
            throw_ffi_error(env, "EOF writing to file descriptor");
            return;
        }
        written += n;
    }
    free(heap_buf);
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeCloseFd(
    JNIEnv *env, jclass clazz, jint fd
) {
    (void)env;
    (void)clazz;
    if (fd >= 0) {
        close(fd);
    }
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeShutdownFd(
    JNIEnv *env, jclass clazz, jint fd, jint how
) {
    (void)env;
    (void)clazz;
    if (fd >= 0) {
        shutdown(fd, how);
    }
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeSetSoTimeout(
    JNIEnv *env, jclass clazz, jint fd, jint timeoutMs
) {
    (void)env;
    (void)clazz;
    if (fd < 0 || timeoutMs < 0) {
        return;
    }
    struct timeval tv;
    tv.tv_sec = timeoutMs / 1000;
    tv.tv_usec = (timeoutMs % 1000) * 1000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeGetSoTimeout(
    JNIEnv *env, jclass clazz, jint fd
) {
    (void)env;
    (void)clazz;
    if (fd < 0) return 0;
    struct timeval tv;
    socklen_t len = sizeof(tv);
    if (getsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, &len) < 0) return 0;
    return (jint)(tv.tv_sec * 1000 + tv.tv_usec / 1000);
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeGetRecvBufSize(
    JNIEnv *env, jclass clazz, jint fd
) {
    (void)env;
    (void)clazz;
    if (fd < 0) return 8192;
    int size;
    socklen_t len = sizeof(size);
    if (getsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, &len) < 0) return 8192;
    return (jint)size;
}

JNIEXPORT jint JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeGetSendBufSize(
    JNIEnv *env, jclass clazz, jint fd
) {
    (void)env;
    (void)clazz;
    if (fd < 0) return 8192;
    int size;
    socklen_t len = sizeof(size);
    if (getsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, &len) < 0) return 8192;
    return (jint)size;
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeSetRecvBufSize(
    JNIEnv *env, jclass clazz, jint fd, jint size
) {
    (void)env;
    (void)clazz;
    if (fd >= 0) {
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof(size));
    }
}

JNIEXPORT void JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeSetSendBufSize(
    JNIEnv *env, jclass clazz, jint fd, jint size
) {
    (void)env;
    (void)clazz;
    if (fd >= 0) {
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof(size));
    }
}

#endif // !_WIN32

// =============================================================================
// Direct buffer address — for zero-copy native pointer access
// =============================================================================

JNIEXPORT jlong JNICALL
Java_io_github_ivere27_synurang_SynurangJni_nativeGetDirectBufferAddress(
    JNIEnv *env, jclass clazz, jobject buffer
) {
    (void)clazz;
    void *addr = (*env)->GetDirectBufferAddress(env, buffer);
    if (addr == NULL) {
        throw_ffi_error(env, "Not a direct buffer or buffer is invalid");
        return 0;
    }
    return (jlong)(uintptr_t)addr;
}
