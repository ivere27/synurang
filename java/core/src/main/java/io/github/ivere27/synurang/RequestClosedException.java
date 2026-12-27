package io.github.ivere27.synurang;

/** The provider stopped accepting requests; queued responses remain readable. */
public final class RequestClosedException extends FfiError {
    private static final long serialVersionUID = 1L;

    public RequestClosedException() { super("Provider stopped accepting requests", 0, 9); }
}
