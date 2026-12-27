# Keep JNI native methods and classes referenced by native code
-keep class io.github.ivere27.synurang.ModuleJni { *; }
-keep class io.github.ivere27.synurang.ModuleJni$Read { *; }
-keep class io.github.ivere27.synurang.SynurangJni {
    native <methods>;
}
-keep class io.github.ivere27.synurang.FfiError {
    public <init>(java.lang.String);
    public static io.github.ivere27.synurang.FfiError fromPayload(byte[]);
}
-keepclassmembers class io.github.ivere27.synurang.ModuleHost {
    private void wakeup();
}

# Reflective Java 16+ UDS and optional java.nio.file usage (Android API < 26)
-dontwarn java.net.UnixDomainSocketAddress
-dontwarn java.nio.file.**
