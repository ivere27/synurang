package io.github.ivere27.synurang;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Objects;

/**
 * One ordered metadata or trailer entry exchanged over SIPC v1.
 * Duplicate keys are preserved in order.
 */
public final class IpcMetadataEntry {
    private final String key;
    private final byte[] value;

    public IpcMetadataEntry(String key, byte[] value) {
        this.key = Objects.requireNonNull(key, "key");
        Objects.requireNonNull(value, "value");
        this.value = Arrays.copyOf(value, value.length);
    }

    public static IpcMetadataEntry of(String key, String value) {
        Objects.requireNonNull(value, "value");
        return new IpcMetadataEntry(key, value.getBytes(StandardCharsets.UTF_8));
    }

    public String getKey() {
        return key;
    }

    public byte[] getValue() {
        return Arrays.copyOf(value, value.length);
    }

    public String getTextValue() {
        return new String(value, StandardCharsets.UTF_8);
    }

    @Override
    public boolean equals(Object o) {
        if (this == o) return true;
        if (!(o instanceof IpcMetadataEntry)) return false;
        IpcMetadataEntry other = (IpcMetadataEntry) o;
        return key.equals(other.key) && Arrays.equals(value, other.value);
    }

    @Override
    public int hashCode() {
        return 31 * key.hashCode() + Arrays.hashCode(value);
    }

    @Override
    public String toString() {
        return "IpcMetadataEntry{key='" + key + "', len=" + value.length + "}";
    }
}
