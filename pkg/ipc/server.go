package ipc

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"math"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ivere27/synurang/pkg/call"
	"github.com/ivere27/synurang/pkg/ffierror"
	"github.com/ivere27/synurang/pkg/module"
)

// HandshakeInfo holds the client's HELLO fields passed to a HandshakeHandler.
type HandshakeInfo struct {
	Version  uint16
	Flags    uint16
	Metadata call.Metadata
}

// HandshakeDecision accepts (Status == 0) or rejects (Status != 0) a connection.
type HandshakeDecision struct {
	Status   byte
	Message  string
	Metadata call.Metadata
}

// HandshakeHandler optionally validates/customizes the HELLO/HELLO_ACK exchange.
type HandshakeHandler func(HandshakeInfo) HandshakeDecision

const (
	defaultMaxConnections     = 1024
	defaultMaxConcurrentCalls = 1024
	defaultMaxCallQueueBytes  = 64 * 1024 * 1024
	goAwayWriteTimeout        = 200 * time.Millisecond
)

// ServerOption configures an IPC Server.
type ServerOption func(*Server)

func WithServerHandshakeTimeout(d time.Duration) ServerOption {
	return func(s *Server) { s.handshakeTimeout = d }
}

func WithServerMaxFramePayload(n int) ServerOption {
	return func(s *Server) { s.maxPayload = n }
}

func WithServerMaxConnections(n int) ServerOption {
	return func(s *Server) { s.maxConns = n }
}

func WithServerMaxConcurrentCalls(n int) ServerOption {
	return func(s *Server) { s.maxConcurrentCalls = n }
}

func WithServerMaxCallQueueBytes(n int) ServerOption {
	return func(s *Server) { s.maxCallQueueBytes = n }
}

func WithHandshakeHandler(h HandshakeHandler) ServerOption {
	return func(s *Server) { s.handshake = h }
}

// Server serves a *module.Instance over any SIPC v1 transport (UDS, Named Pipe, socketpair, TCP, TLS).
type Server struct {
	instance           *module.Instance
	handshakeTimeout   time.Duration
	maxPayload         int
	maxConns           int
	maxConcurrentCalls int
	maxCallQueueBytes  int
	handshake          HandshakeHandler

	draining atomic.Bool
	forced   atomic.Bool

	mu          sync.Mutex
	listeners   map[net.Listener]struct{}
	preConns    map[net.Conn]struct{}
	conns       map[*serverConn]struct{}
	activeConns int
	idleCond    *sync.Cond
}

// NewServer constructs an IPC server backed by a registered module.Instance.
func NewServer(instance *module.Instance, opts ...ServerOption) *Server {
	s := &Server{
		instance:           instance,
		handshakeTimeout:   defaultHandshakeTimeout,
		maxPayload:         MaxFramePayload,
		maxConns:           defaultMaxConnections,
		maxConcurrentCalls: defaultMaxConcurrentCalls,
		maxCallQueueBytes:  defaultMaxCallQueueBytes,
		listeners:          make(map[net.Listener]struct{}),
		preConns:           make(map[net.Conn]struct{}),
		conns:              make(map[*serverConn]struct{}),
	}
	s.idleCond = sync.NewCond(&s.mu)
	for _, opt := range opts {
		if opt != nil {
			opt(s)
		}
	}
	s.maxPayload = clampMaxPayload(s.maxPayload)
	if s.maxConns <= 0 {
		s.maxConns = defaultMaxConnections
	}
	if s.maxConcurrentCalls <= 0 {
		s.maxConcurrentCalls = defaultMaxConcurrentCalls
	}
	if s.maxCallQueueBytes <= 0 {
		s.maxCallQueueBytes = defaultMaxCallQueueBytes
	}
	return s
}

func (s *Server) waitIdle() {
	s.mu.Lock()
	for s.activeConns > 0 {
		s.idleCond.Wait()
	}
	s.mu.Unlock()
}

// ListenAndServe binds endpoint (unix://, tcp://, pipe://) and serves until stopped.
func (s *Server) ListenAndServe(endpoint string) error {
	ln, _, err := Listen(endpoint)
	if err != nil {
		return err
	}
	return s.Serve(ln)
}

// Serve accepts connections from ln until GracefulStop or Stop is called.
func (s *Server) Serve(ln net.Listener) error {
	s.mu.Lock()
	if s.draining.Load() {
		s.mu.Unlock()
		_ = ln.Close()
		return nil
	}
	s.listeners[ln] = struct{}{}
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.listeners, ln)
		s.mu.Unlock()
		_ = ln.Close()
	}()

	var lnWg sync.WaitGroup
	for {
		conn, err := ln.Accept()
		if err != nil {
			if s.draining.Load() || errors.Is(err, net.ErrClosed) {
				lnWg.Wait()
				return nil
			}
			if isTransientAcceptError(err) {
				time.Sleep(20 * time.Millisecond)
				if s.draining.Load() {
					lnWg.Wait()
					return nil
				}
				continue
			}
			lnWg.Wait()
			return err
		}
		if tc, ok := conn.(*net.TCPConn); ok {
			_ = tc.SetNoDelay(true)
		}
		if s.draining.Load() {
			_ = conn.Close()
			lnWg.Wait()
			return nil
		}
		lnWg.Add(1)
		go func(c net.Conn) {
			defer lnWg.Done()
			_ = s.ServeConn(context.Background(), c)
		}(conn)
	}
}

// ServeChild reads SYNURANG_IPC and serves the 1:1 parent connection until EOF or ctx cancellation.
func (s *Server) ServeChild(ctx context.Context) error {
	conn, err := openChildConn(ctx)
	if err != nil {
		return err
	}
	return s.ServeConn(ctx, conn)
}

type inboundItem struct {
	isHalfClose bool
	data        []byte
}

type activeServerCall struct {
	dc            *module.DirectCall
	maxQueueBytes int
	inMu          sync.Mutex
	inQueue       []inboundItem
	inQueuedBytes int
	inClosed      bool
	inNotify      chan struct{}
	inStop        chan struct{}
}

func newActiveServerCall(dc *module.DirectCall, maxQueueBytes int) *activeServerCall {
	ac := &activeServerCall{
		dc:            dc,
		maxQueueBytes: maxQueueBytes,
		inNotify:      make(chan struct{}, 1),
		inStop:        make(chan struct{}),
	}
	go ac.feedLoop()
	return ac
}

func (ac *activeServerCall) enqueue(item inboundItem) bool {
	ac.inMu.Lock()
	if ac.inClosed {
		ac.inMu.Unlock()
		return true
	}
	if !item.isHalfClose {
		if ac.maxQueueBytes > 0 && ac.inQueuedBytes+len(item.data) > ac.maxQueueBytes {
			ac.inClosed = true
			ac.inQueue = nil
			ac.inQueuedBytes = 0
			select {
			case <-ac.inStop:
			default:
				close(ac.inStop)
			}
			ac.inMu.Unlock()
			return false
		}
		ac.inQueuedBytes += len(item.data)
	}
	ac.inQueue = append(ac.inQueue, item)
	if item.isHalfClose {
		ac.inClosed = true
	}
	select {
	case ac.inNotify <- struct{}{}:
	default:
	}
	ac.inMu.Unlock()
	return true
}

func (ac *activeServerCall) stopFeeder() {
	ac.inMu.Lock()
	ac.inClosed = true
	ac.inQueue = nil
	ac.inQueuedBytes = 0
	select {
	case <-ac.inStop:
	default:
		close(ac.inStop)
	}
	ac.inMu.Unlock()
}

func (ac *activeServerCall) feedLoop() {
	defer ac.stopFeeder()
	for {
		ac.inMu.Lock()
		if len(ac.inQueue) > 0 {
			item := ac.inQueue[0]
			ac.inQueue[0] = inboundItem{}
			ac.inQueue = ac.inQueue[1:]
			if len(ac.inQueue) == 0 {
				ac.inQueue = nil
			}
			if !item.isHalfClose {
				ac.inQueuedBytes -= len(item.data)
			}
			ac.inMu.Unlock()
			if item.isHalfClose {
				ac.dc.HalfClose()
				return
			}
			if err := ac.dc.Send(item.data); err != nil {
				return
			}
			continue
		}
		if ac.inClosed {
			ac.inMu.Unlock()
			return
		}
		ac.inMu.Unlock()
		select {
		case <-ac.inNotify:
		case <-ac.inStop:
			return
		}
	}
}

type serverConn struct {
	server  *Server
	conn    net.Conn
	bw      *bufio.Writer
	writeMu sync.Mutex

	mu           sync.Mutex
	calls        map[uint32]*activeServerCall
	pendingCalls int
	draining     bool
	forced       bool
	callWg       sync.WaitGroup
}

func (sc *serverConn) sendFrame(f frame) error {
	sc.writeMu.Lock()
	defer sc.writeMu.Unlock()
	if sc.bw == nil {
		return &call.Error{Code: 14, Message: "IPC connection closed"}
	}
	if err := writeFrameBuffered(sc.bw, sc.conn, f, sc.server.maxPayload); err != nil {
		return err
	}
	if err := sc.bw.Flush(); err != nil {
		return &call.Error{Code: 14, Message: "IPC flush: " + err.Error()}
	}
	return nil
}

func (sc *serverConn) sendTerminalWithFallback(id uint32, code int, details []byte, trailers call.Metadata) {
	if code != 0 && (code < 1 || code > 16) {
		code = 2
	}
	tf, err := encodeTerminal(id, byte(code), details, trailers)
	if err == nil {
		err = sc.sendFrame(tf)
		if err == nil {
			return
		}
		var ce *call.Error
		if !errors.As(err, &ce) || ce.Code != 8 {
			_ = sc.conn.Close()
			return
		}
	}
	shortDetails := ffierror.Marshal(ffierror.New(0, "response terminal exceeded IPC frame limit", 13))
	if fb, fbErr := encodeTerminal(id, 13, shortDetails, nil); fbErr == nil {
		if sendErr := sc.sendFrame(fb); sendErr != nil {
			_ = sc.conn.Close()
		}
	}
}

func (sc *serverConn) beginDrain(force bool, writeTimeout time.Duration) {
	if writeTimeout <= 0 {
		writeTimeout = goAwayWriteTimeout
	}

	sc.mu.Lock()
	already := sc.draining
	sc.draining = true
	if force {
		sc.forced = true
	}
	empty := sc.pendingCalls == 0
	var active []*activeServerCall
	if force {
		for id, ac := range sc.calls {
			active = append(active, ac)
			delete(sc.calls, id)
		}
	}
	sc.mu.Unlock()

	if force {
		for _, ac := range active {
			ac.stopFeeder()
			ac.dc.Cancel(14)
		}
	}

	if !already || force {
		reason := GoAwayDrain
		if force {
			reason = GoAwayForce
		}
		if f, err := encodeGoAway(reason, "server shutting down"); err == nil {
			if force {
				if sc.writeMu.TryLock() {
					if sc.bw != nil {
						_ = sc.conn.SetWriteDeadline(time.Now().Add(writeTimeout))
						if writeFrameBuffered(sc.bw, sc.conn, f, sc.server.maxPayload) == nil {
							_ = sc.bw.Flush()
						}
					}
					sc.writeMu.Unlock()
				} else {
					_ = sc.conn.SetWriteDeadline(time.Now())
				}
			} else {
				sc.writeMu.Lock()
				sc.mu.Lock()
				wasForced := sc.forced
				sc.mu.Unlock()
				if !wasForced && sc.bw != nil {
					_ = sc.conn.SetWriteDeadline(time.Now().Add(writeTimeout))
					if writeFrameBuffered(sc.bw, sc.conn, f, sc.server.maxPayload) == nil {
						_ = sc.bw.Flush()
					}
					sc.mu.Lock()
					stillNotForced := !sc.forced
					sc.mu.Unlock()
					if stillNotForced {
						_ = sc.conn.SetWriteDeadline(time.Time{})
					}
				}
				sc.writeMu.Unlock()
			}
		}
	}

	if force {
		_ = sc.conn.SetWriteDeadline(time.Now())
		_ = sc.conn.Close()
	} else if empty {
		_ = sc.conn.Close()
	}
}

// ServeConn serves one established connection until EOF or shutdown.
func (s *Server) ServeConn(ctx context.Context, conn net.Conn) error {
	defer conn.Close()

	s.mu.Lock()
	if s.draining.Load() || len(s.preConns)+len(s.conns) >= s.maxConns {
		s.mu.Unlock()
		return nil
	}
	s.preConns[conn] = struct{}{}
	s.activeConns++
	s.mu.Unlock()

	inPreConns := true
	defer func() {
		_ = conn.Close()
		s.mu.Lock()
		if inPreConns {
			delete(s.preConns, conn)
		}
		s.activeConns--
		if s.activeConns == 0 {
			s.idleCond.Broadcast()
		}
		s.mu.Unlock()
	}()

	hsMaxPayload := min(MaxHandshakePayload, s.maxPayload)

	var hsDeadline time.Time
	if s.handshakeTimeout > 0 {
		hsDeadline = time.Now().Add(s.handshakeTimeout)
	}
	if ctx != nil {
		if ctxDL, ok := ctx.Deadline(); ok && (hsDeadline.IsZero() || ctxDL.Before(hsDeadline)) {
			hsDeadline = ctxDL
		}
	}
	if !hsDeadline.IsZero() {
		_ = conn.SetDeadline(hsDeadline)
	}

	var hsDone, hsWatchDone chan struct{}
	if ctx != nil && ctx.Done() != nil {
		hsDone = make(chan struct{})
		hsWatchDone = make(chan struct{})
		go func() {
			defer close(hsWatchDone)
			select {
			case <-ctx.Done():
				_ = conn.SetDeadline(time.Now())
				_ = conn.Close()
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
	defer releaseBufioReader(br)
	bw := acquireBufioWriter(conn)
	bwPooledOnReturn := true
	defer func() {
		if bwPooledOnReturn {
			releaseBufioWriter(bw)
		}
	}()

	helloFrame, err := readFrame(br, hsMaxPayload)
	if err != nil {
		return err
	}
	if helloFrame.CallID != 0 || helloFrame.Kind != KindHello {
		return &call.Error{Code: 13, Message: fmt.Sprintf("expected HELLO, got kind %d", helloFrame.Kind)}
	}
	hello, err := decodeHello(helloFrame.Payload)
	if err != nil {
		return err
	}

	var decision HandshakeDecision
	if hello.Version != ProtocolVersion {
		decision = HandshakeDecision{Status: 1, Message: fmt.Sprintf("unsupported SIPC version %d", hello.Version)}
	} else if s.handshake != nil {
		decision = s.handshake(HandshakeInfo{
			Version:  hello.Version,
			Flags:    hello.Flags,
			Metadata: hello.Metadata,
		})
	}

	ack, err := encodeHelloAck(decision.Status, decision.Message, decision.Metadata)
	if err != nil {
		return err
	}
	if err := writeFrameBuffered(bw, conn, ack, hsMaxPayload); err != nil {
		return err
	}
	if err := bw.Flush(); err != nil {
		return err
	}
	if decision.Status != 0 {
		return nil
	}

	stopHsWatch()
	if ctx != nil && ctx.Err() != nil {
		return ctxCallError(ctx.Err())
	}
	_ = conn.SetDeadline(time.Time{})

	sc := &serverConn{
		server: s,
		conn:   conn,
		bw:     bw,
		calls:  make(map[uint32]*activeServerCall),
	}
	bwPooledOnReturn = false
	defer func() {
		sc.writeMu.Lock()
		pooled := sc.bw
		sc.bw = nil
		sc.writeMu.Unlock()
		releaseBufioWriter(pooled)
	}()

	s.mu.Lock()
	delete(s.preConns, conn)
	inPreConns = false
	if s.forced.Load() {
		s.mu.Unlock()
		sc.beginDrain(true, goAwayWriteTimeout)
		return nil
	}
	alreadyDraining := s.draining.Load()
	s.conns[sc] = struct{}{}
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.conns, sc)
		s.mu.Unlock()
	}()

	if alreadyDraining {
		sc.beginDrain(false, goAwayWriteTimeout)
		return nil
	}

	if ctx != nil && ctx.Done() != nil {
		watchStop := make(chan struct{})
		watchDone := make(chan struct{})
		go func() {
			defer close(watchDone)
			select {
			case <-ctx.Done():
				sc.beginDrain(true, goAwayWriteTimeout)
			case <-watchStop:
			}
		}()
		defer func() {
			close(watchStop)
			<-watchDone
		}()
	}

	for {
		f, err := readFrame(br, s.maxPayload)
		if err != nil {
			break
		}
		switch f.Kind {
		case KindOpen:
			callID := f.CallID
			if callID == 0 {
				continue
			}
			open, err := decodeOpen(f.Payload)
			if err != nil {
				details := ffierror.Marshal(ffierror.New(0, err.Error(), 3))
				if tf, err := encodeTerminal(callID, 3, details, nil); err == nil {
					_ = sc.sendFrame(tf)
				}
				continue
			}
			sc.mu.Lock()
			draining := sc.draining || s.draining.Load()
			_, dup := sc.calls[callID]
			tooMany := len(sc.calls) >= s.maxConcurrentCalls
			sc.mu.Unlock()
			if draining {
				details := ffierror.Marshal(ffierror.New(0, "Server is draining", 14))
				if tf, err := encodeTerminal(callID, 14, details, nil); err == nil {
					_ = sc.sendFrame(tf)
				}
				continue
			}
			if dup {
				details := ffierror.Marshal(ffierror.New(0, "Duplicate call_id", 3))
				if tf, err := encodeTerminal(callID, 3, details, nil); err == nil {
					_ = sc.sendFrame(tf)
				}
				continue
			}
			if tooMany {
				details := ffierror.Marshal(ffierror.New(0, "Too many concurrent calls", 8))
				if tf, err := encodeTerminal(callID, 8, details, nil); err == nil {
					_ = sc.sendFrame(tf)
				}
				continue
			}
			callCtx := context.Background()
			var cancel context.CancelFunc
			if open.HasTimeout {
				const maxTimeoutMs = uint64(math.MaxInt64 / int64(time.Millisecond))
				if open.TimeoutMs == 0 {
					callCtx, cancel = context.WithDeadline(callCtx, time.Now().Add(-time.Nanosecond))
				} else if open.TimeoutMs <= maxTimeoutMs {
					callCtx, cancel = context.WithTimeout(callCtx, time.Duration(open.TimeoutMs)*time.Millisecond)
				}
			}
			var modMeta module.Metadata
			if len(open.Metadata) > 0 {
				modMeta = make(module.Metadata, len(open.Metadata))
				for i, m := range open.Metadata {
					modMeta[i] = module.MetadataEntry{Key: m.Key, Value: m.Value}
				}
			}
			dc := s.instance.OpenDirect(callCtx, open.Path, open.RequestStream, open.ResponseStream, open.HasShape, modMeta)
			sc.mu.Lock()
			if sc.draining || s.draining.Load() {
				sc.mu.Unlock()
				dc.Close()
				if cancel != nil {
					cancel()
				}
				details := ffierror.Marshal(ffierror.New(0, "Server is draining", 14))
				if tf, err := encodeTerminal(callID, 14, details, nil); err == nil {
					_ = sc.sendFrame(tf)
				}
				continue
			}
			if _, dup := sc.calls[callID]; dup {
				sc.mu.Unlock()
				dc.Close()
				if cancel != nil {
					cancel()
				}
				details := ffierror.Marshal(ffierror.New(0, "Duplicate call_id", 3))
				if tf, err := encodeTerminal(callID, 3, details, nil); err == nil {
					_ = sc.sendFrame(tf)
				}
				continue
			}
			ac := newActiveServerCall(dc, s.maxCallQueueBytes)
			sc.calls[callID] = ac
			sc.pendingCalls++
			sc.callWg.Add(1)
			sc.mu.Unlock()

			if cancel != nil {
				go func(c context.Context, d *module.DirectCall) {
					<-c.Done()
					if errors.Is(c.Err(), context.DeadlineExceeded) {
						d.Cancel(4)
					}
				}(callCtx, dc)
			}

			go func(id uint32, a *activeServerCall, cancelFn context.CancelFunc) {
				defer sc.callWg.Done()
				defer a.stopFeeder()
				defer func() {
					if cancelFn != nil {
						cancelFn()
					}
				}()
				d := a.dc
				var sendTerm bool
				var termCode int
				var termDetails []byte
				var termTrailers call.Metadata
				for {
					data, ok, code, details := d.Recv()
					if ok {
						if err := sc.sendFrame(frame{CallID: id, Kind: KindMessage, Payload: data}); err != nil {
							var ce *call.Error
							if errors.As(err, &ce) && ce.Code == 8 {
								d.Cancel(8)
								sendTerm = true
								termCode = 8
								termDetails = ffierror.Marshal(ffierror.New(0, ce.Message, 8))
								break
							}
							d.Cancel(1)
							_ = sc.conn.Close()
							break
						}
						continue
					}
					if code != 0 && (code < 1 || code > 16) {
						code = 2
					}
					modTrailers := d.Trailers()
					if len(modTrailers) > 0 {
						termTrailers = make(call.Metadata, len(modTrailers))
						for i, t := range modTrailers {
							termTrailers[i] = call.MetadataEntry{Key: t.Key, Value: t.Value}
						}
					}
					sendTerm = true
					termCode = code
					termDetails = details
					break
				}
				// Remove callID from sc.calls BEFORE sending TERMINAL so immediate
				// client reuse of the same call_id never races with cleanup.
				sc.mu.Lock()
				delete(sc.calls, id)
				sc.mu.Unlock()

				if sendTerm {
					sc.sendTerminalWithFallback(id, termCode, termDetails, termTrailers)
				}

				sc.mu.Lock()
				sc.pendingCalls--
				shouldClose := sc.draining && sc.pendingCalls == 0
				sc.mu.Unlock()
				if shouldClose {
					_ = sc.conn.Close()
				}
			}(callID, ac, cancel)

		case KindMessage:
			sc.mu.Lock()
			ac := sc.calls[f.CallID]
			sc.mu.Unlock()
			if ac != nil {
				if !ac.enqueue(inboundItem{data: f.Payload}) {
					ac.dc.Cancel(8)
				}
			}
		case KindHalfClose:
			sc.mu.Lock()
			ac := sc.calls[f.CallID]
			sc.mu.Unlock()
			if ac != nil {
				ac.enqueue(inboundItem{isHalfClose: true})
			}
		case KindCancel:
			sc.mu.Lock()
			ac := sc.calls[f.CallID]
			sc.mu.Unlock()
			if ac != nil {
				ac.stopFeeder()
				ac.dc.Cancel(decodeCancel(f.Payload))
			}
		}
	}

	// Cancel remaining active calls if disconnected before draining cleanly.
	sc.mu.Lock()
	var remaining []*activeServerCall
	for id, ac := range sc.calls {
		remaining = append(remaining, ac)
		delete(sc.calls, id)
	}
	sc.mu.Unlock()
	for _, ac := range remaining {
		ac.stopFeeder()
		ac.dc.Close()
	}
	// Close the transport BEFORE waiting for call goroutines so any handler
	// blocked inside sc.sendFrame()/conn.Write() on a saturated send buffer
	// (e.g. peer write half-close without reading) unblocks immediately.
	_ = sc.conn.SetWriteDeadline(time.Now())
	_ = sc.conn.Close()
	sc.callWg.Wait()
	return nil
}

// GracefulStop stops accepting new connections, sends GOAWAY(DRAIN) to active clients,
// and waits until in-flight calls complete or ctx expires (in which case it forces Stop).
func (s *Server) GracefulStop(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	s.mu.Lock()
	s.draining.Store(true)
	for ln := range s.listeners {
		_ = ln.Close()
	}
	preConns := make([]net.Conn, 0, len(s.preConns))
	for c := range s.preConns {
		preConns = append(preConns, c)
	}
	conns := make([]*serverConn, 0, len(s.conns))
	for sc := range s.conns {
		conns = append(conns, sc)
	}
	s.mu.Unlock()

	for _, c := range preConns {
		_ = c.SetDeadline(time.Now())
		_ = c.Close()
	}

	writeTimeout := goAwayWriteTimeout
	if dl, ok := ctx.Deadline(); ok {
		if rem := time.Until(dl); rem < writeTimeout {
			if rem <= 0 {
				writeTimeout = time.Millisecond
			} else {
				writeTimeout = rem
			}
		}
	}

	var drainWg sync.WaitGroup
	for _, sc := range conns {
		drainWg.Add(1)
		go func(c *serverConn) {
			defer drainWg.Done()
			c.beginDrain(false, writeTimeout)
		}(sc)
	}

	done := make(chan struct{})
	go func() {
		s.waitIdle()
		drainWg.Wait()
		close(done)
	}()
	select {
	case <-done:
		return nil
	case <-ctx.Done():
		s.Stop()
		<-done
		return ctx.Err()
	}
}

// Stop immediately cancels all in-flight calls with GOAWAY(FORCE) and closes listeners.
func (s *Server) Stop() {
	s.mu.Lock()
	s.draining.Store(true)
	s.forced.Store(true)
	for ln := range s.listeners {
		_ = ln.Close()
	}
	preConns := make([]net.Conn, 0, len(s.preConns))
	for c := range s.preConns {
		preConns = append(preConns, c)
	}
	conns := make([]*serverConn, 0, len(s.conns))
	for sc := range s.conns {
		conns = append(conns, sc)
	}
	s.mu.Unlock()

	for _, c := range preConns {
		_ = c.SetDeadline(time.Now())
		_ = c.Close()
	}

	var drainWg sync.WaitGroup
	for _, sc := range conns {
		drainWg.Add(1)
		go func(c *serverConn) {
			defer drainWg.Done()
			c.beginDrain(true, goAwayWriteTimeout)
		}(sc)
	}
	drainWg.Wait()
	s.waitIdle()
}
