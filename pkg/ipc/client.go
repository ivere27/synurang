package ipc

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ivere27/synurang/pkg/call"
	"github.com/ivere27/synurang/pkg/ffierror"
)

const (
	defaultHandshakeTimeout = 5 * time.Second
)

// ClientOption configures Connect, NewClient, and Spawn.
type ClientOption func(*clientConfig)

type clientConfig struct {
	helloMeta        call.Metadata
	handshakeTimeout time.Duration
	maxFramePayload  int
}

func WithHelloMetadata(md call.Metadata) ClientOption {
	return func(c *clientConfig) { c.helloMeta = md }
}

func WithHandshakeTimeout(d time.Duration) ClientOption {
	return func(c *clientConfig) { c.handshakeTimeout = d }
}

func WithMaxFramePayload(n int) ClientOption {
	return func(c *clientConfig) { c.maxFramePayload = n }
}

type callEvent struct {
	isTerminal bool
	data       []byte
	err        error
	trailers   call.Metadata
}

// Client is a full-duplex multiplexed SIPC v1 client implementing call.Transport.
type Client struct {
	conn       net.Conn
	bw         *bufio.Writer
	writeMu    sync.Mutex
	maxPayload int
	helloAck   helloAckPayload

	nextID   atomic.Uint32
	alive    atomic.Bool
	draining atomic.Bool

	mu       sync.Mutex
	calls    map[uint32]*Call
	closed   chan struct{}
	closeErr error
}

var _ call.Transport = (*Client)(nil)
var _ call.MetadataTransport = (*Client)(nil)

func (c *Client) SupportsMetadata() bool { return true }

func handshakeErr(hsCtx context.Context, err error) error {
	if ctxErr := hsCtx.Err(); ctxErr != nil {
		return ctxCallError(ctxErr)
	}
	if dl, ok := hsCtx.Deadline(); ok && !time.Now().Before(dl) {
		return &call.Error{Code: 4, Message: context.DeadlineExceeded.Error()}
	}
	return err
}

// Connect dials unix://, tcp://, or pipe:// and performs the SIPC v1 handshake.
func Connect(ctx context.Context, endpoint string, opts ...ClientOption) (*Client, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	conn, err := dialEndpoint(ctx, endpoint)
	if err != nil {
		return nil, err
	}
	client, err := NewClient(ctx, conn, opts...)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	return client, nil
}

// NewClient performs the SIPC v1 handshake over any established net.Conn (UDS, pipe, TCP, TLS, net.Pipe).
func NewClient(ctx context.Context, conn net.Conn, opts ...ClientOption) (*Client, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return nil, ctxCallError(err)
	}
	cfg := clientConfig{
		handshakeTimeout: defaultHandshakeTimeout,
		maxFramePayload:  MaxFramePayload,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(&cfg)
		}
	}
	cfg.maxFramePayload = clampMaxPayload(cfg.maxFramePayload)
	hsMaxPayload := min(MaxHandshakePayload, cfg.maxFramePayload)

	hsCtx := ctx
	var cancel context.CancelFunc
	if cfg.handshakeTimeout > 0 {
		hsCtx, cancel = context.WithTimeout(ctx, cfg.handshakeTimeout)
		defer cancel()
	}
	if dl, ok := hsCtx.Deadline(); ok {
		_ = conn.SetDeadline(dl)
		defer func() { _ = conn.SetDeadline(time.Time{}) }()
	}

	var hsDone, hsWatchDone chan struct{}
	if hsCtx.Done() != nil {
		hsDone = make(chan struct{})
		hsWatchDone = make(chan struct{})
		go func() {
			defer close(hsWatchDone)
			select {
			case <-hsCtx.Done():
				_ = conn.SetDeadline(time.Now())
			case <-hsDone:
			}
		}()
	}
	stopHsWatch := func() {
		if hsDone != nil {
			close(hsDone)
			<-hsWatchDone
			hsDone = nil
		}
	}
	defer stopHsWatch()

	br := acquireBufioReader(conn)
	bw := acquireBufioWriter(conn)
	poolOwned := true
	defer func() {
		if poolOwned {
			releaseBufioReader(br)
			releaseBufioWriter(bw)
		}
	}()

	hello, err := encodeHello(0, cfg.helloMeta)
	if err != nil {
		return nil, err
	}
	if err := writeFrameBuffered(bw, conn, hello, hsMaxPayload); err != nil {
		return nil, handshakeErr(hsCtx, err)
	}
	if err := bw.Flush(); err != nil {
		return nil, handshakeErr(hsCtx, &call.Error{Code: 14, Message: "flush HELLO: " + err.Error()})
	}
	ackFrame, err := readFrame(br, hsMaxPayload)
	if err != nil {
		if errors.Is(err, io.EOF) {
			return nil, handshakeErr(hsCtx, &call.Error{Code: 14, Message: "IPC server closed before HELLO_ACK"})
		}
		return nil, handshakeErr(hsCtx, err)
	}
	if ackFrame.CallID != 0 || ackFrame.Kind != KindHelloAck {
		return nil, &call.Error{Code: 13, Message: fmt.Sprintf("unexpected handshake frame kind %d", ackFrame.Kind)}
	}
	ack, err := decodeHelloAck(ackFrame.Payload)
	if err != nil {
		return nil, err
	}
	if ack.Version != ProtocolVersion {
		return nil, &call.Error{Code: 13, Message: fmt.Sprintf("unsupported SIPC version %d", ack.Version)}
	}
	if ack.Status != 0 {
		msg := ack.Message
		if msg == "" {
			msg = fmt.Sprintf("IPC handshake rejected (status=%d)", ack.Status)
		}
		return nil, &call.Error{Code: 7, Message: msg}
	}

	stopHsWatch()
	if err := hsCtx.Err(); err != nil {
		return nil, ctxCallError(err)
	}
	_ = conn.SetDeadline(time.Time{})

	c := &Client{
		conn:       conn,
		bw:         bw,
		maxPayload: cfg.maxFramePayload,
		helloAck:   ack,
		calls:      make(map[uint32]*Call),
		closed:     make(chan struct{}),
	}
	poolOwned = false
	c.alive.Store(true)
	go c.readLoop(br)
	return c, nil
}

func (c *Client) IsAlive() bool                { return c.alive.Load() }
func (c *Client) IsDraining() bool             { return c.draining.Load() }
func (c *Client) HelloMetadata() call.Metadata { return c.helloAck.Metadata }

func (c *Client) Close() error {
	c.failAll(&call.Error{Code: 14, Message: "IPC client closed"})
	<-c.closed
	return c.closeErr
}

func (c *Client) writeFrame(f frame) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if !c.alive.Load() || c.bw == nil {
		return &call.Error{Code: 14, Message: "IPC connection closed"}
	}
	if err := writeFrameBuffered(c.bw, c.conn, f, c.maxPayload); err != nil {
		return err
	}
	if err := c.bw.Flush(); err != nil {
		return &call.Error{Code: 14, Message: "IPC flush: " + err.Error()}
	}
	return nil
}

func (c *Client) writeFrames(frames ...frame) error {
	for _, f := range frames {
		if len(f.Payload) > c.maxPayload {
			return &call.Error{Code: 8, Message: fmt.Sprintf("IPC frame size %d exceeds limit %d", len(f.Payload), c.maxPayload)}
		}
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if !c.alive.Load() || c.bw == nil {
		return &call.Error{Code: 14, Message: "IPC connection closed"}
	}
	for _, f := range frames {
		if err := writeFrameBuffered(c.bw, c.conn, f, c.maxPayload); err != nil {
			return err
		}
	}
	if err := c.bw.Flush(); err != nil {
		return &call.Error{Code: 14, Message: "IPC flush: " + err.Error()}
	}
	return nil
}

func (c *Client) failAll(err error) {
	if !c.alive.Swap(false) {
		return
	}
	if closeErr := c.conn.Close(); closeErr != nil && !errors.Is(closeErr, net.ErrClosed) {
		c.closeErr = closeErr
	}
	c.writeMu.Lock()
	bw := c.bw
	c.bw = nil
	c.writeMu.Unlock()
	releaseBufioWriter(bw)

	c.mu.Lock()
	active := make([]*Call, 0, len(c.calls))
	for id, cl := range c.calls {
		active = append(active, cl)
		delete(c.calls, id)
	}
	close(c.closed)
	c.mu.Unlock()
	for _, cl := range active {
		cl.deliverTerminal(err, nil)
	}
}

func (c *Client) readLoop(br *bufio.Reader) {
	defer releaseBufioReader(br)
	for {
		f, err := readFrame(br, c.maxPayload)
		if err != nil {
			if errors.Is(err, io.EOF) {
				c.failAll(&call.Error{Code: 14, Message: "IPC connection closed"})
			} else {
				c.failAll(err)
			}
			return
		}
		switch f.Kind {
		case KindMessage:
			c.mu.Lock()
			cl := c.calls[f.CallID]
			c.mu.Unlock()
			if cl != nil {
				cl.deliverMessage(f.Payload)
			}
		case KindTerminal:
			c.mu.Lock()
			cl := c.calls[f.CallID]
			delete(c.calls, f.CallID)
			c.mu.Unlock()
			if cl != nil {
				term, decErr := decodeTerminal(f.Payload)
				if decErr != nil {
					cl.deliverTerminal(decErr, nil)
				} else if term.Code != 0 {
					cl.deliverTerminal(ipcRPCError(int(term.Code), term.Details), term.Trailers)
				} else {
					cl.deliverTerminal(nil, term.Trailers)
				}
			}
		case KindGoAway:
			if f.CallID == 0 {
				c.draining.Store(true)
				if ga, err := decodeGoAway(f.Payload); err == nil && ga.Reason == GoAwayForce {
					msg := ga.Message
					if msg == "" {
						msg = "server forced shutdown"
					}
					c.failAll(&call.Error{Code: 14, Message: msg})
					return
				}
			}
		}
	}
}

func ipcRPCError(code int, details []byte) *call.Error {
	if code < 1 || code > 16 {
		code = 2
	}
	msg := fmt.Sprintf("RPC failed (%d)", code)
	if payload, err := ffierror.Unmarshal(details); err == nil && payload.Message != "" {
		msg = payload.Message
	} else if code == 1 {
		msg = "Call cancelled"
	} else if code == 4 {
		msg = "Deadline exceeded"
	}
	return &call.Error{Code: code, Message: msg, Details: details}
}

func (c *Client) allocateIDLocked() (uint32, error) {
	for i := 0; i < 1<<16; i++ {
		id := c.nextID.Add(1)
		if id == 0 {
			continue
		}
		if _, exists := c.calls[id]; !exists {
			return id, nil
		}
	}
	return 0, &call.Error{Code: 8, Message: "exhausted active IPC call IDs"}
}

// Open starts a multiplexed RPC call over the IPC connection.
func (c *Client) Open(ctx context.Context, method call.Method) (*Call, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return nil, ctxCallError(err)
	}
	if !c.alive.Load() {
		return nil, &call.Error{Code: 14, Message: "IPC connection closed"}
	}
	if c.draining.Load() {
		return nil, &call.Error{Code: 14, Message: "IPC server is draining"}
	}
	if !strings.HasPrefix(method.Path, "/") || strings.IndexByte(method.Path, 0) >= 0 {
		return nil, &call.Error{Code: 3, Message: "method path must start with '/'"}
	}

	var hasTimeout bool
	var timeoutMs uint64
	if dl, ok := ctx.Deadline(); ok {
		remaining := time.Until(dl)
		if remaining <= 0 {
			return nil, &call.Error{Code: 4, Message: context.DeadlineExceeded.Error()}
		}
		hasTimeout = true
		ms := uint64(remaining / time.Millisecond)
		if remaining%time.Millisecond != 0 {
			ms++
		}
		timeoutMs = ms
	}

	cl := &Call{
		client: c,
		notify: make(chan struct{}, 1),
		termCh: make(chan struct{}),
		done:   make(chan struct{}),
	}

	c.mu.Lock()
	if !c.alive.Load() {
		c.mu.Unlock()
		return nil, &call.Error{Code: 14, Message: "IPC connection closed"}
	}
	id, err := c.allocateIDLocked()
	if err != nil {
		c.mu.Unlock()
		return nil, err
	}
	cl.id = id
	c.calls[id] = cl
	c.mu.Unlock()

	openFrame, err := encodeOpen(id, openPayload{
		RequestStream:  method.RequestStream,
		ResponseStream: method.ResponseStream,
		HasShape:       true,
		HasTimeout:     hasTimeout,
		TimeoutMs:      timeoutMs,
		Path:           method.Path,
		Metadata:       call.OutgoingMetadata(ctx),
	})
	if err != nil {
		c.removeCall(id)
		return nil, err
	}
	if err := c.writeFrame(openFrame); err != nil {
		c.removeCall(id)
		return nil, err
	}

	if ctx.Done() != nil {
		go func() {
			select {
			case <-ctx.Done():
				cl.Cancel(ctxCallError(ctx.Err()).Code)
			case <-cl.termCh:
			case <-cl.done:
			}
		}()
	}
	return cl, nil
}

// OpenStream satisfies call.Transport.
func (c *Client) OpenStream(ctx context.Context, method call.Method) (call.Stream, error) {
	return c.Open(ctx, method)
}

// Unary executes a unary RPC and waits for terminal confirmation before returning.
// Coalesces OPEN + MESSAGE + HALF_CLOSE into a single lock acquisition and single flush.
func (c *Client) Unary(ctx context.Context, method string, request []byte) ([]byte, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return nil, ctxCallError(err)
	}
	if !c.alive.Load() {
		return nil, &call.Error{Code: 14, Message: "IPC connection closed"}
	}
	if c.draining.Load() {
		return nil, &call.Error{Code: 14, Message: "IPC server is draining"}
	}
	if !strings.HasPrefix(method, "/") || strings.IndexByte(method, 0) >= 0 {
		return nil, &call.Error{Code: 3, Message: "method path must start with '/'"}
	}
	if len(request) > c.maxPayload {
		return nil, &call.Error{Code: 8, Message: fmt.Sprintf("IPC frame size %d exceeds limit %d", len(request), c.maxPayload)}
	}

	var hasTimeout bool
	var timeoutMs uint64
	if dl, ok := ctx.Deadline(); ok {
		remaining := time.Until(dl)
		if remaining <= 0 {
			return nil, &call.Error{Code: 4, Message: context.DeadlineExceeded.Error()}
		}
		hasTimeout = true
		ms := uint64(remaining / time.Millisecond)
		if remaining%time.Millisecond != 0 {
			ms++
		}
		timeoutMs = ms
	}

	openFrame, err := encodeOpen(0, openPayload{
		RequestStream:  false,
		ResponseStream: false,
		HasShape:       true,
		HasTimeout:     hasTimeout,
		TimeoutMs:      timeoutMs,
		Path:           method,
		Metadata:       call.OutgoingMetadata(ctx),
	})
	if err != nil {
		return nil, err
	}
	if len(openFrame.Payload) > c.maxPayload {
		return nil, &call.Error{Code: 8, Message: fmt.Sprintf("IPC frame size %d exceeds limit %d", len(openFrame.Payload), c.maxPayload)}
	}

	cl := &Call{
		client:     c,
		notify:     make(chan struct{}, 1),
		termCh:     make(chan struct{}),
		done:       make(chan struct{}),
		halfClosed: true,
	}

	c.mu.Lock()
	if !c.alive.Load() {
		c.mu.Unlock()
		return nil, &call.Error{Code: 14, Message: "IPC connection closed"}
	}
	if c.draining.Load() {
		c.mu.Unlock()
		return nil, &call.Error{Code: 14, Message: "IPC server is draining"}
	}
	id, err := c.allocateIDLocked()
	if err != nil {
		c.mu.Unlock()
		return nil, err
	}
	cl.id = id
	c.calls[id] = cl
	c.mu.Unlock()

	openFrame.CallID = id
	msgFrame := frame{CallID: id, Kind: KindMessage, Payload: request}
	hcFrame := frame{CallID: id, Kind: KindHalfClose}
	if err := c.writeFrames(openFrame, msgFrame, hcFrame); err != nil {
		c.removeCall(id)
		return nil, err
	}

	if ctx.Done() != nil {
		go func() {
			select {
			case <-ctx.Done():
				cl.Cancel(ctxCallError(ctx.Err()).Code)
			case <-cl.termCh:
			case <-cl.done:
			}
		}()
	}
	defer cl.Close()

	resp, err := cl.Recv()
	if err != nil {
		return nil, err
	}
	if _, err := cl.Recv(); !errors.Is(err, io.EOF) {
		if err == nil {
			err = &call.Error{Code: 13, Message: "multiple unary responses"}
		}
		return nil, err
	}
	return resp, nil
}

func (c *Client) removeCall(id uint32) {
	c.mu.Lock()
	delete(c.calls, id)
	c.mu.Unlock()
}

func ctxCallError(err error) *call.Error {
	code := 1
	if errors.Is(err, context.DeadlineExceeded) {
		code = 4
	}
	return &call.Error{Code: code, Message: err.Error()}
}

// Call is one active multiplexed RPC on a Client.
type Call struct {
	client *Client
	id     uint32
	notify chan struct{}
	termCh chan struct{}
	done   chan struct{}

	sendMu sync.Mutex
	recvMu sync.Mutex

	mu         sync.Mutex
	queue      []callEvent
	halfClosed bool
	reqClosed  bool
	ended      bool
	closed     bool
	termErr    error
	trailers   call.Metadata
}

var _ call.Stream = (*Call)(nil)
var _ call.TrailerProvider = (*Call)(nil)

func (cl *Call) signalLocked() {
	select {
	case cl.notify <- struct{}{}:
	default:
	}
}

func (cl *Call) closeTermLocked() {
	select {
	case <-cl.termCh:
	default:
		close(cl.termCh)
	}
}

func (cl *Call) deliverMessage(data []byte) {
	cl.mu.Lock()
	if cl.ended || cl.reqClosed {
		cl.mu.Unlock()
		return
	}
	cl.queue = append(cl.queue, callEvent{data: data})
	cl.signalLocked()
	cl.mu.Unlock()
}

func (cl *Call) deliverTerminal(err error, trailers call.Metadata) {
	cl.mu.Lock()
	if cl.reqClosed {
		cl.mu.Unlock()
		return
	}
	cl.reqClosed = true
	cl.queue = append(cl.queue, callEvent{isTerminal: true, err: err, trailers: trailers})
	cl.closeTermLocked()
	cl.signalLocked()
	cl.mu.Unlock()
}

func (cl *Call) Send(data []byte) error {
	cl.sendMu.Lock()
	defer cl.sendMu.Unlock()
	cl.mu.Lock()
	if cl.termErr != nil {
		err := cl.termErr
		cl.mu.Unlock()
		return err
	}
	if cl.ended || cl.halfClosed || cl.reqClosed {
		cl.mu.Unlock()
		return io.EOF
	}
	if cl.closed {
		cl.mu.Unlock()
		return &call.Error{Code: 1, Message: "call is closed"}
	}
	cl.mu.Unlock()
	return cl.client.writeFrame(frame{CallID: cl.id, Kind: KindMessage, Payload: data})
}

func (cl *Call) HalfClose() error {
	cl.sendMu.Lock()
	defer cl.sendMu.Unlock()
	cl.mu.Lock()
	if cl.halfClosed || cl.ended || cl.reqClosed {
		cl.mu.Unlock()
		return nil
	}
	if cl.termErr != nil {
		err := cl.termErr
		cl.mu.Unlock()
		return err
	}
	if cl.closed {
		cl.mu.Unlock()
		return &call.Error{Code: 1, Message: "call is closed"}
	}
	cl.halfClosed = true
	cl.mu.Unlock()
	return cl.client.writeFrame(frame{CallID: cl.id, Kind: KindHalfClose})
}

func (cl *Call) Recv() ([]byte, error) {
	cl.recvMu.Lock()
	defer cl.recvMu.Unlock()
	for {
		cl.mu.Lock()
		if cl.ended {
			err := cl.termErr
			cl.mu.Unlock()
			if err != nil {
				return nil, err
			}
			return nil, io.EOF
		}
		if len(cl.queue) > 0 {
			ev := cl.queue[0]
			cl.queue[0] = callEvent{}
			cl.queue = cl.queue[1:]
			if len(cl.queue) == 0 {
				cl.queue = nil
			}
			if !ev.isTerminal {
				cl.mu.Unlock()
				return ev.data, nil
			}
			cl.ended = true
			cl.trailers = ev.trailers
			if cl.termErr == nil {
				cl.termErr = ev.err
			}
			err := cl.termErr
			cl.closeDoneLocked()
			cl.mu.Unlock()
			if err != nil {
				return nil, err
			}
			return nil, io.EOF
		}
		cl.mu.Unlock()

		select {
		case <-cl.notify:
		case <-cl.done:
		}
	}
}

func (cl *Call) Trailers() call.Metadata {
	cl.mu.Lock()
	defer cl.mu.Unlock()
	return cl.trailers
}

func (cl *Call) Cancel(code int) {
	if code < 1 || code > 16 {
		code = 1
	}
	cl.mu.Lock()
	if cl.ended {
		cl.mu.Unlock()
		return
	}
	cl.ended = true
	cl.reqClosed = true
	cl.queue = nil
	if cl.termErr == nil {
		msg := "Call cancelled"
		if code == 4 {
			msg = "Deadline exceeded"
		}
		cl.termErr = &call.Error{Code: code, Message: msg}
	}
	cl.closeTermLocked()
	cl.closeDoneLocked()
	cl.mu.Unlock()
	cl.client.removeCall(cl.id)
	_ = cl.client.writeFrame(encodeCancel(cl.id, code))
}

func (cl *Call) Close() error {
	cl.mu.Lock()
	needCancel := !cl.ended && !cl.closed
	cl.closed = true
	cl.mu.Unlock()
	if needCancel {
		cl.Cancel(1)
	}
	return nil
}

func (cl *Call) closeDoneLocked() {
	select {
	case <-cl.done:
	default:
		close(cl.done)
	}
}

// Process owns a 1:1 spawned child process and its IPC Client.
// Replaces 1st-gen synurang.StartProcess.
type Process struct {
	cmd       *exec.Cmd
	client    *Client
	wait      func() error
	closeOnce sync.Once
}

// Spawn starts cmd with an attached Unix socketpair / Windows named pipe and
// completes the SIPC v1 handshake.
func Spawn(ctx context.Context, cmd *exec.Cmd, opts ...ClientOption) (*Process, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	conn, waitFn, err := spawnChildConn(ctx, cmd)
	if err != nil {
		return nil, err
	}
	client, err := NewClient(ctx, conn, opts...)
	if err != nil {
		_ = conn.Close()
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		if waitFn != nil {
			_ = waitFn()
		}
		return nil, err
	}
	return &Process{cmd: cmd, client: client, wait: waitFn}, nil
}

func (p *Process) Client() *Client { return p.client }
func (p *Process) Cmd() *exec.Cmd  { return p.cmd }

// Close closes the IPC client, waits briefly for graceful child exit, and
// terminates/waits for the child process if needed. Idempotent.
func (p *Process) Close() error {
	p.closeOnce.Do(func() {
		if p.client != nil {
			_ = p.client.Close()
		}
		if p.wait != nil {
			done := make(chan struct{})
			go func() {
				_ = p.wait()
				close(done)
			}()
			timer := time.NewTimer(500 * time.Millisecond)
			select {
			case <-done:
				timer.Stop()
			case <-timer.C:
				if p.cmd != nil && p.cmd.Process != nil {
					_ = p.cmd.Process.Kill()
				}
				<-done
			}
		} else if p.cmd != nil && p.cmd.Process != nil {
			_ = p.cmd.Process.Kill()
		}
	})
	return nil
}
