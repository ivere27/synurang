// Package call defines the transport-neutral Synurang RPC contract shared by
// native FFI modules (call.Module) and lightweight stream/IPC clients (ipc.Client).
package call

import (
	"context"
	"errors"
	"io"

	"google.golang.org/protobuf/proto"
)

// Method identifies an RPC path and streaming cardinality.
type Method struct {
	Path                          string
	RequestStream, ResponseStream bool
}

// Error is a structured RPC error matching core.v1.Error.
type Error struct {
	Code    int
	Message string
	Details []byte
}

func (e *Error) Error() string { return e.Message }

// MetadataEntry is one key-value pair carried in OPEN/TERMINAL or HELLO frames.
type MetadataEntry struct {
	Key   string
	Value []byte
}

// Metadata is an ordered list of RPC metadata entries.
type Metadata []MetadataEntry

// Get returns the first value for key, if present.
func (m Metadata) Get(key string) ([]byte, bool) {
	for _, entry := range m {
		if entry.Key == key {
			return entry.Value, true
		}
	}
	return nil, false
}

type outgoingMetadataKey struct{}

// WithOutgoingMetadata attaches request metadata to ctx for transports that support it (such as pkg/ipc).
func WithOutgoingMetadata(ctx context.Context, md Metadata) context.Context {
	if len(md) == 0 {
		return ctx
	}
	existing := OutgoingMetadata(ctx)
	merged := make(Metadata, 0, len(existing)+len(md))
	merged = append(merged, existing...)
	merged = append(merged, md...)
	return context.WithValue(ctx, outgoingMetadataKey{}, merged)
}

// OutgoingMetadata extracts request metadata attached via WithOutgoingMetadata.
func OutgoingMetadata(ctx context.Context) Metadata {
	if ctx == nil {
		return nil
	}
	md, _ := ctx.Value(outgoingMetadataKey{}).(Metadata)
	return md
}

// Stream is one open raw-byte RPC call on any Synurang Transport.
type Stream interface {
	Send(data []byte) error
	HalfClose() error
	Recv() ([]byte, error)
	Cancel(code int)
	Close() error
}

// TrailerProvider is optionally implemented by Stream instances that expose trailing metadata.
type TrailerProvider interface {
	Trailers() Metadata
}

// MetadataTransport is optionally implemented by Transport implementations
// that support outgoing request metadata and response trailers (such as pkg/ipc.Client).
type MetadataTransport interface {
	SupportsMetadata() bool
}

// Transport is the unified raw-byte RPC interface implemented by call.Module (FFI)
// and ipc.Client (UDS / Named Pipe / socketpair / TCP / TLS).
type Transport interface {
	OpenStream(ctx context.Context, method Method) (Stream, error)
	Unary(ctx context.Context, method string, request []byte) ([]byte, error)
}

// InvokeUnary performs one typed protobuf unary RPC over any Transport.
func InvokeUnary[Req, Resp proto.Message](
	ctx context.Context,
	transport Transport,
	method string,
	request Req,
	newResp func() Resp,
) (Resp, error) {
	var zero Resp
	raw, err := proto.Marshal(request)
	if err != nil {
		return zero, &Error{Code: 13, Message: "encode request: " + err.Error()}
	}
	replyBytes, err := transport.Unary(ctx, method, raw)
	if err != nil {
		return zero, err
	}
	resp := newResp()
	if err := proto.Unmarshal(replyBytes, resp); err != nil {
		return zero, &Error{Code: 13, Message: "decode response: " + err.Error()}
	}
	return resp, nil
}

// TypedRecv reads typed protobuf responses from a server-streaming RPC.
type TypedRecv[Resp proto.Message] struct {
	stream  Stream
	newResp func() Resp
}

func OpenServerStream[Req, Resp proto.Message](
	ctx context.Context,
	transport Transport,
	method string,
	request Req,
	newResp func() Resp,
) (*TypedRecv[Resp], error) {
	raw, err := proto.Marshal(request)
	if err != nil {
		return nil, &Error{Code: 13, Message: "encode request: " + err.Error()}
	}
	s, err := transport.OpenStream(ctx, Method{Path: method, ResponseStream: true})
	if err != nil {
		return nil, err
	}
	if err := s.Send(raw); err != nil && !errors.Is(err, io.EOF) {
		_ = s.Close()
		return nil, err
	}
	if err := s.HalfClose(); err != nil && !errors.Is(err, io.EOF) {
		_ = s.Close()
		return nil, err
	}
	return &TypedRecv[Resp]{stream: s, newResp: newResp}, nil
}

func (r *TypedRecv[Resp]) Recv() (Resp, error) {
	var zero Resp
	raw, err := r.stream.Recv()
	if err != nil {
		return zero, err
	}
	resp := r.newResp()
	if err := proto.Unmarshal(raw, resp); err != nil {
		return zero, &Error{Code: 13, Message: "decode response: " + err.Error()}
	}
	return resp, nil
}

func (r *TypedRecv[Resp]) Trailers() Metadata {
	if tp, ok := r.stream.(TrailerProvider); ok {
		return tp.Trailers()
	}
	return nil
}

func (r *TypedRecv[Resp]) Cancel(code int) { r.stream.Cancel(code) }
func (r *TypedRecv[Resp]) Close() error    { return r.stream.Close() }

// TypedClientStream sends typed protobuf requests and receives one typed response.
type TypedClientStream[Req, Resp proto.Message] struct {
	stream  Stream
	newResp func() Resp
}

func OpenClientStream[Req, Resp proto.Message](
	ctx context.Context,
	transport Transport,
	method string,
	newResp func() Resp,
) (*TypedClientStream[Req, Resp], error) {
	s, err := transport.OpenStream(ctx, Method{Path: method, RequestStream: true})
	if err != nil {
		return nil, err
	}
	return &TypedClientStream[Req, Resp]{stream: s, newResp: newResp}, nil
}

func (c *TypedClientStream[Req, Resp]) Send(req Req) error {
	raw, err := proto.Marshal(req)
	if err != nil {
		return &Error{Code: 13, Message: "encode request: " + err.Error()}
	}
	return c.stream.Send(raw)
}

func (c *TypedClientStream[Req, Resp]) CloseAndRecv() (Resp, error) {
	var zero Resp
	defer c.stream.Close()
	if err := c.stream.HalfClose(); err != nil && !errors.Is(err, io.EOF) {
		return zero, err
	}
	raw, err := c.stream.Recv()
	if err != nil {
		return zero, err
	}
	if _, err := c.stream.Recv(); !errors.Is(err, io.EOF) {
		if err == nil {
			err = &Error{Code: 13, Message: "multiple responses for client-streaming RPC"}
		}
		return zero, err
	}
	resp := c.newResp()
	if err := proto.Unmarshal(raw, resp); err != nil {
		return zero, &Error{Code: 13, Message: "decode response: " + err.Error()}
	}
	return resp, nil
}

func (c *TypedClientStream[Req, Resp]) Cancel(code int) { c.stream.Cancel(code) }
func (c *TypedClientStream[Req, Resp]) Close() error    { return c.stream.Close() }

// TypedBidi is a typed bidirectional stream over any Transport.
type TypedBidi[Req, Resp proto.Message] struct {
	stream  Stream
	newResp func() Resp
}

func OpenBidi[Req, Resp proto.Message](
	ctx context.Context,
	transport Transport,
	method string,
	newResp func() Resp,
) (*TypedBidi[Req, Resp], error) {
	s, err := transport.OpenStream(ctx, Method{Path: method, RequestStream: true, ResponseStream: true})
	if err != nil {
		return nil, err
	}
	return &TypedBidi[Req, Resp]{stream: s, newResp: newResp}, nil
}

func (b *TypedBidi[Req, Resp]) Send(req Req) error {
	raw, err := proto.Marshal(req)
	if err != nil {
		return &Error{Code: 13, Message: "encode request: " + err.Error()}
	}
	return b.stream.Send(raw)
}

func (b *TypedBidi[Req, Resp]) HalfClose() error { return b.stream.HalfClose() }

func (b *TypedBidi[Req, Resp]) Recv() (Resp, error) {
	var zero Resp
	raw, err := b.stream.Recv()
	if err != nil {
		return zero, err
	}
	resp := b.newResp()
	if err := proto.Unmarshal(raw, resp); err != nil {
		return zero, &Error{Code: 13, Message: "decode response: " + err.Error()}
	}
	return resp, nil
}

func (b *TypedBidi[Req, Resp]) Trailers() Metadata {
	if tp, ok := b.stream.(TrailerProvider); ok {
		return tp.Trailers()
	}
	return nil
}

func (b *TypedBidi[Req, Resp]) Cancel(code int) { b.stream.Cancel(code) }
func (b *TypedBidi[Req, Resp]) Close() error    { return b.stream.Close() }
