package module

import (
	"context"
	"errors"
	"io"
	"strings"
	"sync"

	"github.com/ivere27/synurang/pkg/ffierror"
	"google.golang.org/protobuf/proto"
)

// MetadataEntry is one key-value pair passed in or out of a direct call.
type MetadataEntry struct {
	Key   string
	Value []byte
}

// Metadata is an ordered list of key-value metadata entries.
type Metadata []MetadataEntry

func (m Metadata) Get(key string) ([]byte, bool) {
	for _, entry := range m {
		if entry.Key == key {
			return entry.Value, true
		}
	}
	return nil, false
}

type incomingMetaKey struct{}
type trailerCollectorKey struct{}

type trailerCollector struct {
	mu      sync.Mutex
	entries Metadata
}

// IncomingMetadata returns request metadata attached to a call's context (IPC / gRPC).
func IncomingMetadata(ctx context.Context) Metadata {
	if ctx == nil {
		return nil
	}
	md, _ := ctx.Value(incomingMetaKey{}).(Metadata)
	return md
}

// SetTrailer appends a trailing metadata entry to be returned with TERMINAL / gRPC trailers.
func SetTrailer(ctx context.Context, key string, value []byte) {
	if ctx == nil {
		return
	}
	tc, _ := ctx.Value(trailerCollectorKey{}).(*trailerCollector)
	if tc == nil {
		return
	}
	tc.mu.Lock()
	tc.entries = append(tc.entries, MetadataEntry{Key: key, Value: append([]byte{}, value...)})
	tc.mu.Unlock()
}

// MethodShape reports whether path is registered on instance and its streaming cardinality.
func (instance *Instance) MethodShape(path string) (requestStream, responseStream, ok bool) {
	instance.mu.Lock()
	defer instance.mu.Unlock()
	m, exists := instance.methods[path]
	return m.requestStream, m.responseStream, exists
}

type directSignal struct {
	mu sync.Mutex
	ch chan struct{}
}

func newDirectSignal() *directSignal {
	return &directSignal{ch: make(chan struct{})}
}

func (s *directSignal) waitCh() <-chan struct{} {
	s.mu.Lock()
	ch := s.ch
	s.mu.Unlock()
	return ch
}

func (s *directSignal) notify() {
	s.mu.Lock()
	close(s.ch)
	s.ch = make(chan struct{})
	s.mu.Unlock()
}

// DirectCall is a Go-native handle to one running call on an Instance without C/WASM polling.
// Used by pkg/ipc.Server and pkg/callgrpc.ServerHandler.
type DirectCall struct {
	call     *Call
	trailers *trailerCollector
	sig      *directSignal
}

// OpenDirect invokes a registered handler on instance directly in Go with native context,
// metadata, backpressure, and cancellation.
func (instance *Instance) OpenDirect(
	ctx context.Context,
	path string,
	requestStream, responseStream, checkShape bool,
	metadata Metadata,
) *DirectCall {
	return instance.OpenDirectPull(ctx, path, requestStream, responseStream, checkShape, metadata, nil)
}

// OpenDirectPull invokes a registered handler on instance directly in Go.
// When pullInput is non-nil on a request-streaming method, Call.RecvBytes pulls
// messages lazily via pullInput instead of reading from an internal input queue.
func (instance *Instance) OpenDirectPull(
	ctx context.Context,
	path string,
	requestStream, responseStream, checkShape bool,
	metadata Metadata,
	pullInput func() ([]byte, error),
) *DirectCall {
	instance.mu.Lock()
	closing := instance.closing
	if !closing && instance.next == 1 {
		instance.next = 2
	}
	method, ok := instance.methods[path]
	capIn, capOut := instance.capacityIn, instance.capacityOut
	instance.mu.Unlock()

	if ctx == nil {
		ctx = context.Background()
	}
	tc := &trailerCollector{}
	callCtx := context.WithValue(ctx, trailerCollectorKey{}, tc)
	if len(metadata) > 0 {
		copied := make(Metadata, len(metadata))
		for i, e := range metadata {
			copied[i] = MetadataEntry{Key: e.Key, Value: append([]byte{}, e.Value...)}
		}
		callCtx = context.WithValue(callCtx, incomingMetaKey{}, copied)
	}
	callCtx, cancel := context.WithCancel(callCtx)
	sig := newDirectSignal()
	c := &Call{
		ctx:            callCtx,
		cancel:         cancel,
		capacityIn:     max(1, capIn),
		capacityOut:    max(1, capOut),
		requestStream:  method.requestStream,
		responseStream: method.responseStream,
		wakeup:         sig.notify,
	}
	if method.requestStream && pullInput != nil {
		c.pullInput = pullInput
	}
	dc := &DirectCall{call: c, trailers: tc, sig: sig}

	if closing {
		c.stop(14)
		c.terminal = ffierror.New(0, "Server is closed", 14)
		return dc
	}
	if !ok {
		c.stop(12)
		c.terminal = ffierror.New(0, "Unknown RPC method", 12)
		return dc
	}
	if checkShape && (method.requestStream != requestStream || method.responseStream != responseStream) {
		c.stop(3)
		c.terminal = ffierror.New(0, "RPC cardinality does not match the service", 3)
		return dc
	}
	if err := ctx.Err(); err != nil {
		code := 1
		if errors.Is(err, context.DeadlineExceeded) {
			code = 4
		}
		c.stop(code)
		return dc
	}

	c.running = true
	go func() {
		var err error
		defer func() {
			if recovered := recover(); recovered != nil {
				err = ffierror.New(0, "Service panicked", 13)
			}
			c.finish(err)
		}()
		err = method.handler(c)
	}()
	return dc
}

func (d *DirectCall) RequestStream() bool  { return d.call.requestStream }
func (d *DirectCall) ResponseStream() bool { return d.call.responseStream }

// Send delivers one serialized request message, blocking if the inbound queue is full.
func (d *DirectCall) Send(data []byte) error {
	c := d.call
	for {
		waitCh := d.sig.waitCh()
		c.mu.Lock()
		if c.finished || c.halfClosed {
			c.mu.Unlock()
			return io.EOF
		}
		if !c.requestStream && c.sent != 0 {
			c.finished = true
			c.terminal = ffierror.New(0, "RPC accepts exactly one request", 3)
			c.input, c.output = nil, nil
			c.cancel()
			c.signalLocked()
			c.notifyHost()
			c.mu.Unlock()
			return io.EOF
		}
		if len(c.input) < c.capacityIn {
			c.input = append(c.input, append([]byte{}, data...))
			c.sent++
			c.signalLocked()
			c.mu.Unlock()
			return nil
		}
		c.mu.Unlock()
		select {
		case <-waitCh:
		case <-c.ctx.Done():
			return io.EOF
		}
	}
}

// HalfClose marks the end of the request stream.
func (d *DirectCall) HalfClose() {
	c := d.call
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.finished || c.halfClosed {
		return
	}
	if !c.requestStream && c.sent != 1 {
		c.finished = true
		c.terminal = ffierror.New(0, "RPC requires one request", 3)
		c.input, c.output = nil, nil
		c.cancel()
		c.signalLocked()
		c.notifyHost()
		return
	}
	c.halfClosed = true
	c.signalLocked()
}

// Recv waits for the next response message or terminal status.
// Returns (data, true, 0, nil) for a message, or (nil, false, grpcCode, coreErrorBytes) at terminal.
func (d *DirectCall) Recv() (data []byte, ok bool, code int, details []byte) {
	c := d.call
	for {
		waitCh := d.sig.waitCh()
		c.mu.Lock()
		if len(c.output) > 0 {
			msg := c.output[0]
			c.output[0] = nil
			c.output = c.output[1:]
			c.received++
			c.signalLocked()
			if c.responseStream || c.received == 1 {
				c.mu.Unlock()
				return msg, true, 0, nil
			}
			c.finished = true
			c.terminal = ffierror.New(0, "RPC produced more than one response", 13)
			c.output = nil
			c.cancel()
			c.notifyHost()
		}
		if c.finished {
			if c.terminal == nil && !c.responseStream && c.received != 1 {
				c.terminal = ffierror.New(0, "RPC completed without a response", 13)
			}
			if c.terminal != nil {
				payload := ffierror.FromError(c.terminal)
				if payload.GrpcCode < 1 || payload.GrpcCode > 16 {
					payload.GrpcCode = 2
				}
				payload.Message = strings.ToValidUTF8(payload.Message, "\uFFFD")
				raw, _ := proto.Marshal(payload)
				code := int(payload.GrpcCode)
				c.mu.Unlock()
				return nil, false, code, raw
			}
			c.mu.Unlock()
			return nil, false, 0, nil
		}
		c.mu.Unlock()
		<-waitCh
	}
}

// Trailers returns a snapshot of trailing metadata set by the handler.
func (d *DirectCall) Trailers() Metadata {
	d.trailers.mu.Lock()
	defer d.trailers.mu.Unlock()
	if len(d.trailers.entries) == 0 {
		return nil
	}
	out := make(Metadata, len(d.trailers.entries))
	copy(out, d.trailers.entries)
	return out
}

// Cancel cancels the call with a gRPC status code (1..16).
func (d *DirectCall) Cancel(code int) {
	if code < 1 || code > 16 {
		code = 1
	}
	d.call.stop(code)
}

// Close cancels any unfinished call and releases its context.
func (d *DirectCall) Close() {
	d.call.stop(1)
	d.call.cancel()
}
