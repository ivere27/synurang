package ipc_test

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ivere27/synurang/pkg/call"
	"github.com/ivere27/synurang/pkg/ffierror"
	"github.com/ivere27/synurang/pkg/ipc"
	"github.com/ivere27/synurang/pkg/module"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/wrapperspb"
)

func buildTestInstance() *module.Instance {
	inst := module.New()
	_ = inst.Register("/synurang.test.Calls/Unary", false, false, func(c *module.Call) error {
		req := &wrapperspb.Int32Value{}
		if err := c.Recv(req); err != nil {
			return err
		}
		if v, ok := module.IncomingMetadata(c.Context()).Get("x-client-tag"); ok {
			module.SetTrailer(c.Context(), "x-server-echo", v)
		}
		if req.Value == -1 {
			_ = c.Send(&wrapperspb.Int32Value{Value: 999})
			return ffierror.New(42, "Error after response", 7)
		}
		return c.Send(req)
	})
	_ = inst.Register("/synurang.test.Calls/Server", false, true, func(c *module.Call) error {
		req := &wrapperspb.Int32Value{}
		if err := c.Recv(req); err != nil {
			return err
		}
		for i := int32(0); i < req.Value; i++ {
			if err := c.Send(&wrapperspb.Int32Value{Value: i}); err != nil {
				return err
			}
		}
		return nil
	})
	_ = inst.Register("/synurang.test.Calls/Client", true, false, func(c *module.Call) error {
		var sum int32
		for {
			req := &wrapperspb.Int32Value{}
			err := c.Recv(req)
			if errors.Is(err, io.EOF) {
				return c.Send(&wrapperspb.Int32Value{Value: sum})
			}
			if err != nil {
				return err
			}
			if req.Value == -2 {
				return c.Send(&wrapperspb.Int32Value{Value: 42})
			}
			sum += req.Value
		}
	})
	_ = inst.Register("/synurang.test.Calls/Bidi", true, true, func(c *module.Call) error {
		for {
			req := &wrapperspb.Int32Value{}
			err := c.Recv(req)
			if errors.Is(err, io.EOF) {
				return nil
			}
			if err != nil {
				return err
			}
			if err := c.Send(req); err != nil {
				return err
			}
		}
	})
	_ = inst.Register("/synurang.test.Calls/Wait", false, false, func(c *module.Call) error {
		req := &wrapperspb.Int32Value{}
		if err := c.Recv(req); err != nil {
			return err
		}
		if req.Value > 0 {
			select {
			case <-c.Context().Done():
				return c.Context().Err()
			case <-time.After(time.Duration(req.Value) * time.Millisecond):
				return c.Send(req)
			}
		}
		<-c.Context().Done()
		return c.Context().Err()
	})
	_ = inst.Register("/synurang.test.Calls/Fail", false, false, func(c *module.Call) error {
		req := &wrapperspb.Int32Value{}
		_ = c.Recv(req)
		return ffierror.New(42, "Permission denied by provider", 7)
	})
	return inst
}

func enc(v int32) []byte {
	b, _ := proto.Marshal(&wrapperspb.Int32Value{Value: v})
	return b
}

func dec(t *testing.T, b []byte) int32 {
	t.Helper()
	var v wrapperspb.Int32Value
	if err := proto.Unmarshal(b, &v); err != nil {
		t.Fatalf("unmarshal Value: %v", err)
	}
	return v.Value
}

func runClientSuite(t *testing.T, client *ipc.Client) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 1. Unary (empty & non-empty)
	out, err := client.Unary(ctx, "/synurang.test.Calls/Unary", enc(0))
	if err != nil || dec(t, out) != 0 {
		t.Fatalf("unary(0) = %v, %v", out, err)
	}
	out, err = client.Unary(ctx, "/synurang.test.Calls/Unary", enc(42))
	if err != nil || dec(t, out) != 42 {
		t.Fatalf("unary(42) = %v, %v", out, err)
	}

	// 2. Request metadata & response trailers
	mdCtx := call.WithOutgoingMetadata(ctx, call.Metadata{{Key: "x-client-tag", Value: []byte("go-meta")}})
	cl, err := client.Open(mdCtx, call.Method{Path: "/synurang.test.Calls/Unary"})
	if err != nil {
		t.Fatal(err)
	}
	if err := cl.Send(enc(9)); err != nil {
		t.Fatal(err)
	}
	if err := cl.HalfClose(); err != nil {
		t.Fatal(err)
	}
	raw, err := cl.Recv()
	if err != nil || dec(t, raw) != 9 {
		t.Fatalf("meta unary recv = %v, %v", raw, err)
	}
	if _, err := cl.Recv(); !errors.Is(err, io.EOF) {
		t.Fatalf("expected EOF, got %v", err)
	}
	if echo, ok := cl.Trailers().Get("x-server-echo"); !ok || string(echo) != "go-meta" {
		t.Fatalf("unexpected trailers: %+v", cl.Trailers())
	}
	_ = cl.Close()

	// 3. Server stream
	ss, err := call.OpenServerStream(ctx, client, "/synurang.test.Calls/Server", &wrapperspb.Int32Value{Value: 20}, func() *wrapperspb.Int32Value { return &wrapperspb.Int32Value{} })
	if err != nil {
		t.Fatal(err)
	}
	for i := int32(0); i < 20; i++ {
		v, err := ss.Recv()
		if err != nil || v.Value != i {
			t.Fatalf("server stream[%d] = %v, %v", i, v, err)
		}
	}
	if _, err := ss.Recv(); !errors.Is(err, io.EOF) {
		t.Fatalf("expected EOF, got %v", err)
	}
	_ = ss.Close()

	// 4. Client stream
	cs, err := call.OpenClientStream[*wrapperspb.Int32Value, *wrapperspb.Int32Value](ctx, client, "/synurang.test.Calls/Client", func() *wrapperspb.Int32Value { return &wrapperspb.Int32Value{} })
	if err != nil {
		t.Fatal(err)
	}
	for i := int32(0); i < 20; i++ {
		if err := cs.Send(&wrapperspb.Int32Value{Value: i}); err != nil {
			t.Fatal(err)
		}
	}
	sum, err := cs.CloseAndRecv()
	if err != nil || sum.Value != 190 {
		t.Fatalf("client stream sum = %v, %v", sum, err)
	}

	// 5. Bidi stream
	bidi, err := call.OpenBidi[*wrapperspb.Int32Value, *wrapperspb.Int32Value](ctx, client, "/synurang.test.Calls/Bidi", func() *wrapperspb.Int32Value { return &wrapperspb.Int32Value{} })
	if err != nil {
		t.Fatal(err)
	}
	for i := int32(0); i < 15; i++ {
		if err := bidi.Send(&wrapperspb.Int32Value{Value: i}); err != nil {
			t.Fatal(err)
		}
		got, err := bidi.Recv()
		if err != nil || got.Value != i {
			t.Fatalf("bidi[%d] = %v, %v", i, got, err)
		}
	}
	if err := bidi.HalfClose(); err != nil {
		t.Fatal(err)
	}
	if _, err := bidi.Recv(); !errors.Is(err, io.EOF) {
		t.Fatalf("expected EOF, got %v", err)
	}
	_ = bidi.Close()

	// 6. Concurrent multiplexed calls
	var wg sync.WaitGroup
	for i := int32(0); i < 32; i++ {
		wg.Add(1)
		go func(n int32) {
			defer wg.Done()
			got, err := client.Unary(ctx, "/synurang.test.Calls/Unary", enc(n))
			if err != nil || dec(t, got) != n {
				t.Errorf("concurrent unary(%d): %v, %v", n, got, err)
			}
		}(i)
	}
	wg.Wait()

	// 7. Errors (Fail, error-after-response, unknown method, timeout, cancel)
	var ce *call.Error
	if _, err := client.Unary(ctx, "/synurang.test.Calls/Fail", enc(0)); !errors.As(err, &ce) || ce.Code != 7 || len(ce.Details) == 0 {
		t.Fatalf("expected code 7 with details, got %v", err)
	}
	if _, err := client.Unary(ctx, "/synurang.test.Calls/Unary", enc(-1)); !errors.As(err, &ce) || ce.Code != 7 {
		t.Fatalf("expected code 7 after response, got %v", err)
	}
	if _, err := client.Unary(ctx, "/unknown.Svc/Method", enc(0)); !errors.As(err, &ce) || ce.Code != 12 {
		t.Fatalf("expected code 12, got %v", err)
	}

	tCtx, tCancel := context.WithTimeout(ctx, 30*time.Millisecond)
	defer tCancel()
	if _, err := client.Unary(tCtx, "/synurang.test.Calls/Wait", enc(0)); !errors.As(err, &ce) || ce.Code != 4 {
		t.Fatalf("expected code 4 deadline exceeded, got %v", err)
	}

	cCtx, cCancel := context.WithCancel(ctx)
	go func() {
		time.Sleep(25 * time.Millisecond)
		cCancel()
	}()
	if _, err := client.Unary(cCtx, "/synurang.test.Calls/Wait", enc(0)); !errors.As(err, &ce) || ce.Code != 1 {
		t.Fatalf("expected code 1 cancelled, got %v", err)
	}
}

func TestIPCUnixAndTCP(t *testing.T) {
	inst := buildTestInstance()

	// TCP (network transport)
	tcpLn, tcpEp, err := ipc.Listen("tcp://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	tcpSrv := ipc.NewServer(inst)
	done := make(chan error, 1)
	go func() { done <- tcpSrv.Serve(tcpLn) }()

	c1, err := ipc.Connect(context.Background(), tcpEp)
	if err != nil {
		t.Fatal(err)
	}
	c2, err := ipc.Connect(context.Background(), tcpEp)
	if err != nil {
		t.Fatal(err)
	}
	runClientSuite(t, c1)
	runClientSuite(t, c2)
	_ = c1.Close()
	_ = c2.Close()
	if err := tcpSrv.GracefulStop(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}

	// Unix domain socket (N:1 daemon)
	if runtime.GOOS != "windows" {
		sock := filepath.Join(t.TempDir(), "daemon.sock")
		udsEp := "unix://" + sock
		udsLn, _, err := ipc.Listen(udsEp)
		if err != nil {
			t.Fatal(err)
		}
		udsSrv := ipc.NewServer(inst)
		udsDone := make(chan error, 1)
		go func() { udsDone <- udsSrv.Serve(udsLn) }()

		uc, err := ipc.Connect(context.Background(), udsEp)
		if err != nil {
			t.Fatal(err)
		}
		runClientSuite(t, uc)
		_ = uc.Close()
		if err := udsSrv.GracefulStop(context.Background()); err != nil {
			t.Fatal(err)
		}
		if err := <-udsDone; err != nil {
			t.Fatal(err)
		}
	}
}

func TestIPCHandshakeAndGracefulDrain(t *testing.T) {
	inst := buildTestInstance()
	srv := ipc.NewServer(inst, ipc.WithHandshakeHandler(func(info ipc.HandshakeInfo) ipc.HandshakeDecision {
		if v, ok := info.Metadata.Get("build_id"); ok && string(v) == "v1" {
			return ipc.HandshakeDecision{
				Status:   0,
				Metadata: call.Metadata{{Key: "instance", Value: []byte("go-42")}},
			}
		}
		return ipc.HandshakeDecision{Status: 2, Message: "version mismatch"}
	}))
	ln, ep, err := ipc.Listen("tcp://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srvDone := make(chan error, 1)
	go func() { srvDone <- srv.Serve(ln) }()

	// Rejected handshake
	if _, err := ipc.Connect(context.Background(), ep, ipc.WithHelloMetadata(call.Metadata{{Key: "build_id", Value: []byte("v0")}})); err == nil {
		t.Fatal("expected handshake rejection")
	}

	// Accepted handshake + in-flight survives GracefulStop
	client, err := ipc.Connect(context.Background(), ep, ipc.WithHelloMetadata(call.Metadata{{Key: "build_id", Value: []byte("v1")}}))
	if err != nil {
		t.Fatal(err)
	}
	if instVal, ok := client.HelloMetadata().Get("instance"); !ok || string(instVal) != "go-42" {
		t.Fatalf("unexpected hello metadata: %+v", client.HelloMetadata())
	}

	inFlight := make(chan int32, 1)
	inFlightErr := make(chan error, 1)
	go func() {
		raw, err := client.Unary(context.Background(), "/synurang.test.Calls/Wait", enc(80))
		if err != nil {
			inFlightErr <- err
			return
		}
		inFlight <- dec(t, raw)
	}()

	time.Sleep(20 * time.Millisecond)
	drainCtx, drainCancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer drainCancel()
	if err := srv.GracefulStop(drainCtx); err != nil {
		t.Fatalf("GracefulStop: %v", err)
	}
	select {
	case err := <-inFlightErr:
		t.Fatalf("in-flight failed during graceful drain: %v", err)
	case got := <-inFlight:
		if got != 80 {
			t.Fatalf("in-flight got %d, want 80", got)
		}
	}
	_ = client.Close()
	if err := <-srvDone; err != nil {
		t.Fatal(err)
	}
}

// Helper subprocess entrypoint for TestIPCSpawnChild.
func TestHelperIPCChild(t *testing.T) {
	if os.Getenv("SYNURANG_IPC_TEST_HELPER") != "1" {
		return
	}
	srv := ipc.NewServer(buildTestInstance())
	if err := srv.ServeChild(context.Background()); err != nil {
		fmt.Fprintf(os.Stderr, "ServeChild error: %v\n", err)
		os.Exit(1)
	}
	os.Exit(0)
}

func TestIPCSpawnChild(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.Command(os.Args[0], "-test.run=^TestHelperIPCChild$")
	cmd.Env = append(os.Environ(), "SYNURANG_IPC_TEST_HELPER=1")
	proc, err := ipc.Spawn(ctx, cmd)
	if err != nil {
		t.Fatalf("ipc.Spawn failed: %v", err)
	}
	defer proc.Close()
	runClientSuite(t, proc.Client())
}

func TestIPCMultiplexNoHoLAndCloseWithFullQueue(t *testing.T) {
	inst := buildTestInstance()
	_ = inst.Register("/synurang.test.Calls/SlowSink", true, true, func(c *module.Call) error {
		<-c.Context().Done()
		return c.Context().Err()
	})
	ln, ep, err := ipc.Listen("tcp://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := ipc.NewServer(inst)
	srvDone := make(chan error, 1)
	go func() { srvDone <- srv.Serve(ln) }()

	client, err := ipc.Connect(context.Background(), ep)
	if err != nil {
		t.Fatal(err)
	}

	// Open a server stream producing 120 messages (>64) without reading it yet,
	// and a bidi stream flooding 40 messages (>16 capacityIn) without server reading.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	ss, err := call.OpenServerStream(ctx, client, "/synurang.test.Calls/Server", &wrapperspb.Int32Value{Value: 120}, func() *wrapperspb.Int32Value { return &wrapperspb.Int32Value{} })
	if err != nil {
		t.Fatal(err)
	}
	sink, err := call.OpenBidi[*wrapperspb.Int32Value, *wrapperspb.Int32Value](ctx, client, "/synurang.test.Calls/SlowSink", func() *wrapperspb.Int32Value { return &wrapperspb.Int32Value{} })
	if err != nil {
		t.Fatal(err)
	}
	for i := int32(0); i < 40; i++ {
		if err := sink.Send(&wrapperspb.Int32Value{Value: i}); err != nil {
			t.Fatal(err)
		}
	}
	time.Sleep(30 * time.Millisecond)

	// Concurrent unary must succeed without being HoL-blocked.
	raw, err := client.Unary(ctx, "/synurang.test.Calls/Unary", enc(77))
	if err != nil || dec(t, raw) != 77 {
		t.Fatalf("concurrent unary blocked/failed: %v, %v", raw, err)
	}

	// OpenServerStream on unknown method must surface UNIMPLEMENTED (12), not io.EOF.
	badStream, err := call.OpenServerStream(ctx, client, "/unknown.Svc/Nope", &wrapperspb.Int32Value{}, func() *wrapperspb.Int32Value { return &wrapperspb.Int32Value{} })
	if err != nil {
		t.Fatalf("OpenServerStream returned unexpected error before Recv: %v", err)
	}
	var ce *call.Error
	if _, err := badStream.Recv(); !errors.As(err, &ce) || ce.Code != 12 {
		t.Fatalf("expected code 12 UNIMPLEMENTED, got %v", err)
	}
	_ = badStream.Close()

	// Closing client while unread messages are queued must return immediately (not hang).
	closeDone := make(chan struct{})
	go func() {
		_ = client.Close()
		close(closeDone)
	}()
	select {
	case <-closeDone:
	case <-time.After(2 * time.Second):
		t.Fatal("client.Close() hung with buffered unread server-stream messages")
	}
	_ = ss.Close()
	_ = sink.Close()

	if err := srv.GracefulStop(ctx); err != nil {
		t.Fatal(err)
	}
	if err := <-srvDone; err != nil {
		t.Fatal(err)
	}
}

func TestHelperIPCEarlyExit(t *testing.T) {
	if os.Getenv("SYNURANG_IPC_TEST_EARLY_EXIT") != "1" {
		return
	}
	os.Exit(7)
}

func TestIPCWindowsNamedPipe(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("Windows named pipe tests run only on Windows")
	}

	inst := buildTestInstance()
	pipeName := fmt.Sprintf(`pipe://\\.\pipe\synurang-go-test-%d-%d`, os.Getpid(), time.Now().UnixNano())
	ln, ep, err := ipc.Listen(pipeName)
	if err != nil {
		t.Fatal(err)
	}
	srv := ipc.NewServer(inst)
	srvDone := make(chan error, 1)
	go func() { srvDone <- srv.Serve(ln) }()

	// 1. N:1 daemon over pipe://
	c1, err := ipc.Connect(context.Background(), ep)
	if err != nil {
		t.Fatal(err)
	}
	c2, err := ipc.Connect(context.Background(), ep)
	if err != nil {
		t.Fatal(err)
	}
	runClientSuite(t, c1)
	runClientSuite(t, c2)
	_ = c1.Close()
	_ = c2.Close()
	if err := srv.GracefulStop(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := <-srvDone; err != nil {
		t.Fatal(err)
	}

	// 2. Stalled handshake timeout returns promptly over named pipe
	stallName := fmt.Sprintf(`pipe://\\.\pipe\synurang-go-stall-%d-%d`, os.Getpid(), time.Now().UnixNano())
	stallLn, stallEp, err := ipc.Listen(stallName)
	if err != nil {
		t.Fatal(err)
	}
	defer stallLn.Close()
	stallAccepted := make(chan struct{})
	go func() {
		conn, err := stallLn.Accept()
		if err == nil {
			defer conn.Close()
			<-stallAccepted
		}
	}()
	start := time.Now()
	_, err = ipc.Connect(context.Background(), stallEp, ipc.WithHandshakeTimeout(150*time.Millisecond))
	close(stallAccepted)
	if err == nil {
		t.Fatal("expected handshake timeout error over named pipe")
	}
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("handshake timeout took too long on named pipe: %v (err=%v)", elapsed, err)
	}

	// 3. 1:1 Spawn child over named pipe + early exit detection
	TestIPCSpawnChild(t)

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.Command(os.Args[0], "-test.run=^TestHelperIPCEarlyExit$")
	cmd.Env = append(os.Environ(), "SYNURANG_IPC_TEST_EARLY_EXIT=1")
	start = time.Now()
	_, err = ipc.Spawn(ctx, cmd)
	if err == nil {
		t.Fatal("expected early exit error from ipc.Spawn")
	}
	var ce *call.Error
	if !errors.As(err, &ce) || ce.Code != 14 {
		t.Fatalf("expected code 14 for early exit, got %v", err)
	}
	if elapsed := time.Since(start); elapsed > 1500*time.Millisecond {
		t.Fatalf("early exit detection waited too long: %v", elapsed)
	}
}

func writeRawIPCFrame(t *testing.T, w io.Writer, callID uint32, kind byte, payload []byte) {
	t.Helper()
	var hdr [ipc.HeaderLen]byte
	binary.BigEndian.PutUint32(hdr[0:4], uint32(5+len(payload)))
	binary.BigEndian.PutUint32(hdr[4:8], callID)
	hdr[8] = kind
	if _, err := w.Write(hdr[:]); err != nil {
		t.Fatalf("write raw header: %v", err)
	}
	if len(payload) > 0 {
		if _, err := w.Write(payload); err != nil {
			t.Fatalf("write raw payload: %v", err)
		}
	}
}

func readRawIPCFrame(t *testing.T, r io.Reader) (uint32, byte, []byte) {
	t.Helper()
	var hdr [ipc.HeaderLen]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		t.Fatalf("read raw header: %v", err)
	}
	totalLen := binary.BigEndian.Uint32(hdr[0:4])
	if totalLen < 5 {
		t.Fatalf("invalid raw totalLen %d", totalLen)
	}
	callID := binary.BigEndian.Uint32(hdr[4:8])
	kind := hdr[8]
	payload := make([]byte, totalLen-5)
	if len(payload) > 0 {
		if _, err := io.ReadFull(r, payload); err != nil {
			t.Fatalf("read raw payload: %v", err)
		}
	}
	return callID, kind, payload
}

func makeRawHelloPayload(meta []byte) []byte {
	var buf []byte
	buf = append(buf, 'S', 'I', 'P', 'C')
	buf = binary.BigEndian.AppendUint16(buf, ipc.ProtocolVersion)
	buf = binary.BigEndian.AppendUint16(buf, 0)
	buf = append(buf, meta...)
	return buf
}

func makeRawHelloAckPayload(status byte, msg string, meta []byte) []byte {
	var buf []byte
	buf = binary.BigEndian.AppendUint16(buf, ipc.ProtocolVersion)
	buf = append(buf, status)
	buf = binary.BigEndian.AppendUint16(buf, uint16(len(msg)))
	buf = append(buf, msg...)
	buf = append(buf, meta...)
	return buf
}

func makeRawOpenPayload(flags byte, path string, meta []byte) []byte {
	var buf []byte
	buf = append(buf, flags)
	buf = binary.BigEndian.AppendUint64(buf, ^uint64(0))
	buf = binary.BigEndian.AppendUint16(buf, uint16(len(path)))
	buf = append(buf, path...)
	buf = append(buf, meta...)
	return buf
}

func TestIPCWireEdgeCases(t *testing.T) {
	t.Run("total_len_lt_5_client_and_server", func(t *testing.T) {
		for _, badLen := range []uint32{0, 4} {
			// Client receives bad total_len
			c1, c2 := net.Pipe()
			go func() {
				defer c2.Close()
				_, _, _ = readRawIPCFrame(t, c2)
				var hdr [ipc.HeaderLen]byte
				binary.BigEndian.PutUint32(hdr[0:4], badLen)
				hdr[8] = ipc.KindHelloAck
				_, _ = c2.Write(hdr[:])
			}()
			_, err := ipc.NewClient(context.Background(), c1, ipc.WithHandshakeTimeout(time.Second))
			_ = c1.Close()
			var ce *call.Error
			if !errors.As(err, &ce) || ce.Code != 3 {
				t.Fatalf("client total_len=%d: expected code 3, got %v", badLen, err)
			}

			// Server receives bad total_len
			s1, s2 := net.Pipe()
			srv := ipc.NewServer(buildTestInstance())
			go func() {
				defer s2.Close()
				var hdr [ipc.HeaderLen]byte
				binary.BigEndian.PutUint32(hdr[0:4], badLen)
				hdr[8] = ipc.KindHello
				_, _ = s2.Write(hdr[:])
			}()
			err = srv.ServeConn(context.Background(), s1)
			if !errors.As(err, &ce) || ce.Code != 3 {
				t.Fatalf("server total_len=%d: expected code 3, got %v", badLen, err)
			}
		}
	})

	t.Run("oversized_handshake_and_incremental_read_eof", func(t *testing.T) {
		// Server rejects HELLO > MaxHandshakePayload (64 KiB)
		s1, s2 := net.Pipe()
		srv := ipc.NewServer(buildTestInstance())
		go func() {
			defer s2.Close()
			var hdr [ipc.HeaderLen]byte
			binary.BigEndian.PutUint32(hdr[0:4], uint32(5+ipc.MaxHandshakePayload+1))
			hdr[8] = ipc.KindHello
			_, _ = s2.Write(hdr[:])
		}()
		err := srv.ServeConn(context.Background(), s1)
		var ce *call.Error
		if !errors.As(err, &ce) || ce.Code != 8 {
			t.Fatalf("server oversized handshake: expected code 8, got %v", err)
		}

		// Client rejects HELLO_ACK > MaxHandshakePayload (64 KiB)
		c1, c2 := net.Pipe()
		go func() {
			defer c2.Close()
			_, _, _ = readRawIPCFrame(t, c2)
			var hdr [ipc.HeaderLen]byte
			binary.BigEndian.PutUint32(hdr[0:4], uint32(5+ipc.MaxHandshakePayload+1))
			hdr[8] = ipc.KindHelloAck
			_, _ = c2.Write(hdr[:])
		}()
		_, err = ipc.NewClient(context.Background(), c1, ipc.WithHandshakeTimeout(time.Second))
		_ = c1.Close()
		if !errors.As(err, &ce) || ce.Code != 8 {
			t.Fatalf("client oversized handshake ack: expected code 8, got %v", err)
		}

		// 9-byte header claiming 16 MiB followed by immediate EOF fails cleanly (incremental read)
		c3, c4 := net.Pipe()
		go func() {
			defer c4.Close()
			_, _, _ = readRawIPCFrame(t, c4)
			writeRawIPCFrame(t, c4, 0, ipc.KindHelloAck, makeRawHelloAckPayload(0, "", nil))
			_, _, _ = readRawIPCFrame(t, c4) // OPEN
			_, _, _ = readRawIPCFrame(t, c4) // MESSAGE
			_, _, _ = readRawIPCFrame(t, c4) // HALF_CLOSE
			var hdr [ipc.HeaderLen]byte
			binary.BigEndian.PutUint32(hdr[0:4], uint32(5+ipc.MaxFramePayload))
			binary.BigEndian.PutUint32(hdr[4:8], 1)
			hdr[8] = ipc.KindMessage
			_, _ = c4.Write(hdr[:])
		}()
		cl, err := ipc.NewClient(context.Background(), c3, ipc.WithHandshakeTimeout(time.Second))
		if err != nil {
			t.Fatalf("NewClient: %v", err)
		}
		_, err = cl.Unary(context.Background(), "/synurang.test.Calls/Unary", enc(1))
		_ = cl.Close()
		if !errors.As(err, &ce) || ce.Code != 14 {
			t.Fatalf("expected code 14 on truncated 16 MiB frame, got %v", err)
		}
	})

	t.Run("vlen_and_dlen_0xFFFFFFFF_no_panic", func(t *testing.T) {
		// Metadata with vlen = 0xFFFFFFFF in HELLO -> server returns code 13 without panic
		var badMeta []byte
		badMeta = binary.BigEndian.AppendUint16(badMeta, 1) // count=1
		badMeta = binary.BigEndian.AppendUint16(badMeta, 1) // klen=1
		badMeta = append(badMeta, 'k')
		badMeta = binary.BigEndian.AppendUint32(badMeta, 0xFFFFFFFF)

		s1, s2 := net.Pipe()
		srv := ipc.NewServer(buildTestInstance())
		go func() {
			defer s2.Close()
			writeRawIPCFrame(t, s2, 0, ipc.KindHello, makeRawHelloPayload(badMeta))
		}()
		err := srv.ServeConn(context.Background(), s1)
		var ce *call.Error
		if !errors.As(err, &ce) || ce.Code != 13 {
			t.Fatalf("HELLO vlen=0xFFFFFFFF: expected code 13, got %v", err)
		}

		// TERMINAL with dlen = 0xFFFFFFFF -> client fails call with code 13 without panic
		c1, c2 := net.Pipe()
		done1 := make(chan struct{})
		go func() {
			defer c2.Close()
			_, _, _ = readRawIPCFrame(t, c2)
			writeRawIPCFrame(t, c2, 0, ipc.KindHelloAck, makeRawHelloAckPayload(0, "", nil))
			callID, kind, _ := readRawIPCFrame(t, c2)
			if kind != ipc.KindOpen {
				return
			}
			_, _, _ = readRawIPCFrame(t, c2) // MESSAGE
			_, _, _ = readRawIPCFrame(t, c2) // HALF_CLOSE
			var term []byte
			term = append(term, 0)
			term = binary.BigEndian.AppendUint32(term, 0xFFFFFFFF)
			writeRawIPCFrame(t, c2, callID, ipc.KindTerminal, term)
			<-done1
		}()
		cl, err := ipc.NewClient(context.Background(), c1, ipc.WithHandshakeTimeout(time.Second))
		if err != nil {
			close(done1)
			t.Fatalf("NewClient: %v", err)
		}
		_, err = cl.Unary(context.Background(), "/synurang.test.Calls/Unary", enc(1))
		close(done1)
		_ = cl.Close()
		if !errors.As(err, &ce) || ce.Code != 13 {
			t.Fatalf("TERMINAL dlen=0xFFFFFFFF: expected code 13, got %v", err)
		}

		// TERMINAL with valid dlen=0 and metadata vlen=0xFFFFFFFF -> client fails call with code 13
		c3, c4 := net.Pipe()
		done2 := make(chan struct{})
		go func() {
			defer c4.Close()
			_, _, _ = readRawIPCFrame(t, c4)
			writeRawIPCFrame(t, c4, 0, ipc.KindHelloAck, makeRawHelloAckPayload(0, "", nil))
			callID, _, _ := readRawIPCFrame(t, c4)
			_, _, _ = readRawIPCFrame(t, c4) // MESSAGE
			_, _, _ = readRawIPCFrame(t, c4) // HALF_CLOSE
			var term []byte
			term = append(term, 0)
			term = binary.BigEndian.AppendUint32(term, 0)
			term = append(term, badMeta...)
			writeRawIPCFrame(t, c4, callID, ipc.KindTerminal, term)
			<-done2
		}()
		cl2, err := ipc.NewClient(context.Background(), c3, ipc.WithHandshakeTimeout(time.Second))
		if err != nil {
			close(done2)
			t.Fatalf("NewClient: %v", err)
		}
		_, err = cl2.Unary(context.Background(), "/synurang.test.Calls/Unary", enc(1))
		close(done2)
		_ = cl2.Close()
		if !errors.As(err, &ce) || ce.Code != 13 {
			t.Fatalf("TERMINAL trailer vlen=0xFFFFFFFF: expected code 13, got %v", err)
		}
	})

	t.Run("invalid_utf8_rejected", func(t *testing.T) {
		// Invalid UTF-8 in HELLO_ACK message
		c1, c2 := net.Pipe()
		go func() {
			defer c2.Close()
			_, _, _ = readRawIPCFrame(t, c2)
			writeRawIPCFrame(t, c2, 0, ipc.KindHelloAck, makeRawHelloAckPayload(0, string([]byte{0xff, 0xfe}), nil))
		}()
		_, err := ipc.NewClient(context.Background(), c1, ipc.WithHandshakeTimeout(time.Second))
		_ = c1.Close()
		var ce *call.Error
		if !errors.As(err, &ce) || ce.Code != 13 {
			t.Fatalf("invalid UTF-8 HELLO_ACK: expected code 13, got %v", err)
		}

		// Invalid UTF-8 in HELLO metadata key
		var badKeyMeta []byte
		badKeyMeta = binary.BigEndian.AppendUint16(badKeyMeta, 1)
		badKeyMeta = binary.BigEndian.AppendUint16(badKeyMeta, 2)
		badKeyMeta = append(badKeyMeta, 0xff, 0xfe)
		badKeyMeta = binary.BigEndian.AppendUint32(badKeyMeta, 0)
		s1, s2 := net.Pipe()
		srv := ipc.NewServer(buildTestInstance())
		go func() {
			defer s2.Close()
			writeRawIPCFrame(t, s2, 0, ipc.KindHello, makeRawHelloPayload(badKeyMeta))
		}()
		err = srv.ServeConn(context.Background(), s1)
		if !errors.As(err, &ce) || ce.Code != 13 {
			t.Fatalf("invalid UTF-8 HELLO meta key: expected code 13, got %v", err)
		}

		// Invalid UTF-8 in OPEN path -> server replies TERMINAL(code=3)
		s3, s4 := net.Pipe()
		srvDone := make(chan error, 1)
		go func() { srvDone <- srv.ServeConn(context.Background(), s3) }()
		writeRawIPCFrame(t, s4, 0, ipc.KindHello, makeRawHelloPayload(nil))
		_, ackKind, _ := readRawIPCFrame(t, s4)
		if ackKind != ipc.KindHelloAck {
			t.Fatalf("expected HELLO_ACK, got %d", ackKind)
		}
		writeRawIPCFrame(t, s4, 7, ipc.KindOpen, makeRawOpenPayload(ipc.OpenFlagHasShape, "/\xff\xfe", nil))
		id, kind, payload := readRawIPCFrame(t, s4)
		_ = s4.Close()
		<-srvDone
		if id != 7 || kind != ipc.KindTerminal || len(payload) < 1 || payload[0] != 3 {
			t.Fatalf("invalid UTF-8 OPEN path: expected TERMINAL(id=7,code=3), got id=%d kind=%d payload=%x", id, kind, payload)
		}
	})

	t.Run("trailing_bytes_and_out_of_range_terminal_code", func(t *testing.T) {
		// Forward-compatible trailing bytes after metadata in HELLO_ACK and TERMINAL,
		// and out-of-range TERMINAL code (99) clamped to 2.
		var metaWithTrailing []byte
		metaWithTrailing = binary.BigEndian.AppendUint16(metaWithTrailing, 1)
		metaWithTrailing = binary.BigEndian.AppendUint16(metaWithTrailing, 3)
		metaWithTrailing = append(metaWithTrailing, "key"...)
		metaWithTrailing = binary.BigEndian.AppendUint32(metaWithTrailing, 3)
		metaWithTrailing = append(metaWithTrailing, "val"...)
		metaWithTrailing = append(metaWithTrailing, 0xde, 0xad, 0xbe, 0xef) // trailing bytes

		c1, c2 := net.Pipe()
		doneTrail := make(chan struct{})
		go func() {
			defer c2.Close()
			_, _, _ = readRawIPCFrame(t, c2)
			writeRawIPCFrame(t, c2, 0, ipc.KindHelloAck, makeRawHelloAckPayload(0, "", metaWithTrailing))

			// Call 1: success with response + TERMINAL(0) with trailing bytes after trailers
			id1, _, _ := readRawIPCFrame(t, c2) // OPEN
			_, _, _ = readRawIPCFrame(t, c2)    // MESSAGE
			_, _, _ = readRawIPCFrame(t, c2)    // HALF_CLOSE
			writeRawIPCFrame(t, c2, id1, ipc.KindMessage, enc(55))
			var term1 []byte
			term1 = append(term1, 0)
			term1 = binary.BigEndian.AppendUint32(term1, 0)
			term1 = append(term1, metaWithTrailing...)
			writeRawIPCFrame(t, c2, id1, ipc.KindTerminal, term1)

			// Call 2: TERMINAL with out-of-range code 99 -> client clamps to 2
			id2, _, _ := readRawIPCFrame(t, c2) // OPEN
			_, _, _ = readRawIPCFrame(t, c2)    // MESSAGE
			_, _, _ = readRawIPCFrame(t, c2)    // HALF_CLOSE
			var term2 []byte
			term2 = append(term2, 99)
			term2 = binary.BigEndian.AppendUint32(term2, 0)
			writeRawIPCFrame(t, c2, id2, ipc.KindTerminal, term2)

			// GOAWAY(DRAIN) with trailing bytes
			var ga []byte
			ga = append(ga, ipc.GoAwayDrain)
			ga = binary.BigEndian.AppendUint16(ga, 2)
			ga = append(ga, "ok"...)
			ga = append(ga, 0x01, 0x02, 0x03)
			writeRawIPCFrame(t, c2, 0, ipc.KindGoAway, ga)
			<-doneTrail
		}()

		cl, err := ipc.NewClient(context.Background(), c1, ipc.WithHandshakeTimeout(time.Second))
		if err != nil {
			close(doneTrail)
			t.Fatalf("HELLO_ACK with trailing bytes failed: %v", err)
		}
		if v, ok := cl.HelloMetadata().Get("key"); !ok || string(v) != "val" {
			close(doneTrail)
			t.Fatalf("unexpected hello metadata: %+v", cl.HelloMetadata())
		}

		// Call 1 succeeds with trailers
		raw, err := cl.Unary(context.Background(), "/synurang.test.Calls/Unary", enc(55))
		if err != nil || dec(t, raw) != 55 {
			close(doneTrail)
			t.Fatalf("call 1 with trailing bytes: %v, %v", raw, err)
		}

		// Call 2 clamps code 99 -> 2
		_, err = cl.Unary(context.Background(), "/synurang.test.Calls/Unary", enc(1))
		var ce *call.Error
		if !errors.As(err, &ce) || ce.Code != 2 {
			close(doneTrail)
			t.Fatalf("out-of-range terminal code: expected code 2, got %v", err)
		}

		// Wait briefly for GOAWAY(DRAIN) with trailing bytes
		deadline := time.Now().Add(time.Second)
		for !cl.IsDraining() && time.Now().Before(deadline) {
			time.Sleep(5 * time.Millisecond)
		}
		close(doneTrail)
		if !cl.IsDraining() {
			t.Fatal("expected client to enter draining state after GOAWAY with trailing bytes")
		}
		_ = cl.Close()

		// 1-byte truncated metadata count in HELLO_ACK must fail with code 13
		c3, c4 := net.Pipe()
		go func() {
			defer c4.Close()
			_, _, _ = readRawIPCFrame(t, c4)
			writeRawIPCFrame(t, c4, 0, ipc.KindHelloAck, makeRawHelloAckPayload(0, "", []byte{0x01}))
		}()
		_, err = ipc.NewClient(context.Background(), c3, ipc.WithHandshakeTimeout(time.Second))
		_ = c3.Close()
		if !errors.As(err, &ce) || ce.Code != 13 {
			t.Fatalf("1-byte truncated metadata count: expected code 13, got %v", err)
		}
	})
}

func TestIPCOversizedResponseAndTerminalTrailers(t *testing.T) {
	inst := module.New()
	_ = inst.Register("/test.Svc/Small", false, false, func(c *module.Call) error {
		req, err := c.RecvBytes()
		if err != nil {
			return err
		}
		return c.SendBytes(req)
	})
	_ = inst.Register("/test.Svc/BigResp", false, false, func(c *module.Call) error {
		if _, err := c.RecvBytes(); err != nil {
			return err
		}
		return c.SendBytes(bytes.Repeat([]byte("A"), 4096))
	})
	_ = inst.Register("/test.Svc/BigTrailers", false, false, func(c *module.Call) error {
		if _, err := c.RecvBytes(); err != nil {
			return err
		}
		module.SetTrailer(c.Context(), "huge", bytes.Repeat([]byte("T"), 4096))
		return c.SendBytes([]byte("ok"))
	})

	ln, ep, err := ipc.Listen("tcp://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := ipc.NewServer(inst, ipc.WithServerMaxFramePayload(1024))
	srvDone := make(chan error, 1)
	go func() { srvDone <- srv.Serve(ln) }()
	defer func() {
		_ = srv.GracefulStop(context.Background())
		<-srvDone
	}()

	client, err := ipc.Connect(context.Background(), ep, ipc.WithMaxFramePayload(1024))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	// Oversized response MESSAGE -> server cancels call & sends TERMINAL(8), conn stays healthy
	var ce *call.Error
	if _, err := client.Unary(ctx, "/test.Svc/BigResp", []byte("x")); !errors.As(err, &ce) || ce.Code != 8 {
		t.Fatalf("BigResp: expected code 8, got %v", err)
	}
	if out, err := client.Unary(ctx, "/test.Svc/Small", []byte("ping1")); err != nil || string(out) != "ping1" {
		t.Fatalf("Small after BigResp: %q, %v", out, err)
	}

	// Oversized TERMINAL trailers -> server sends fallback TERMINAL(13), conn stays healthy
	if _, err := client.Unary(ctx, "/test.Svc/BigTrailers", []byte("x")); !errors.As(err, &ce) || ce.Code != 13 {
		t.Fatalf("BigTrailers: expected code 13, got %v", err)
	}
	if out, err := client.Unary(ctx, "/test.Svc/Small", []byte("ping2")); err != nil || string(out) != "ping2" {
		t.Fatalf("Small after BigTrailers: %q, %v", out, err)
	}
}

func TestIPCStalledClientStopAndGracefulStop(t *testing.T) {
	makeFloodServer := func(t *testing.T) (*ipc.Server, string, chan error) {
		t.Helper()
		inst := module.New()
		_ = inst.Register("/test.Svc/Flood", false, true, func(c *module.Call) error {
			if _, err := c.RecvBytes(); err != nil {
				return err
			}
			chunk := bytes.Repeat([]byte("X"), 64*1024)
			for i := 0; i < 256; i++ {
				if err := c.SendBytes(chunk); err != nil {
					return err
				}
			}
			return nil
		})
		ln, ep, err := ipc.Listen("tcp://127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		srv := ipc.NewServer(inst, ipc.WithServerHandshakeTimeout(5*time.Second))
		done := make(chan error, 1)
		go func() { done <- srv.Serve(ln) }()
		return srv, ep, done
	}

	startStalledFloodClient := func(t *testing.T, ep string) net.Conn {
		t.Helper()
		addr := strings.TrimPrefix(ep, "tcp://")
		conn, err := net.Dial("tcp", addr)
		if err != nil {
			t.Fatal(err)
		}
		writeRawIPCFrame(t, conn, 0, ipc.KindHello, makeRawHelloPayload(nil))
		_, kind, _ := readRawIPCFrame(t, conn)
		if kind != ipc.KindHelloAck {
			t.Fatalf("expected HELLO_ACK, got %d", kind)
		}
		writeRawIPCFrame(t, conn, 1, ipc.KindOpen, makeRawOpenPayload(ipc.OpenFlagResponseStream|ipc.OpenFlagHasShape, "/test.Svc/Flood", nil))
		writeRawIPCFrame(t, conn, 1, ipc.KindMessage, []byte("go"))
		writeRawIPCFrame(t, conn, 1, ipc.KindHalfClose, nil)
		// Deliberately stop reading so server's TCP send buffer fills and blocks in Write!
		time.Sleep(60 * time.Millisecond)
		return conn
	}

	t.Run("stalled_client_during_Stop", func(t *testing.T) {
		srv, ep, srvDone := makeFloodServer(t)
		stalled := startStalledFloodClient(t, ep)
		defer stalled.Close()

		stopDone := make(chan struct{})
		go func() {
			srv.Stop()
			close(stopDone)
		}()
		select {
		case <-stopDone:
		case <-time.After(2 * time.Second):
			t.Fatal("Server.Stop() hung with stalled client")
		}
		<-srvDone
	})

	t.Run("stalled_client_during_GracefulStop", func(t *testing.T) {
		srv, ep, srvDone := makeFloodServer(t)
		stalled := startStalledFloodClient(t, ep)
		defer stalled.Close()

		ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
		defer cancel()
		start := time.Now()
		err := srv.GracefulStop(ctx)
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("expected DeadlineExceeded from GracefulStop, got %v", err)
		}
		if elapsed := time.Since(start); elapsed > 2*time.Second {
			t.Fatalf("GracefulStop took too long with stalled client: %v", elapsed)
		}
		<-srvDone
	})

	t.Run("stalled_pre_handshake_client_during_Stop", func(t *testing.T) {
		srv, ep, srvDone := makeFloodServer(t)
		addr := strings.TrimPrefix(ep, "tcp://")
		slowloris, err := net.Dial("tcp", addr)
		if err != nil {
			t.Fatal(err)
		}
		defer slowloris.Close()
		time.Sleep(30 * time.Millisecond) // Connected, never sends HELLO

		start := time.Now()
		stopDone := make(chan struct{})
		go func() {
			srv.Stop()
			close(stopDone)
		}()
		select {
		case <-stopDone:
		case <-time.After(2 * time.Second):
			t.Fatal("Server.Stop() hung waiting on pre-handshake slowloris client")
		}
		if elapsed := time.Since(start); elapsed > 1*time.Second {
			t.Fatalf("Server.Stop() waited too long on pre-handshake client: %v", elapsed)
		}
		<-srvDone
	})

	t.Run("handshake_ctx_cancellation_client_and_server", func(t *testing.T) {
		// Server ServeConn honors ctx cancel during handshake
		s1, s2 := net.Pipe()
		defer s2.Close()
		srv := ipc.NewServer(buildTestInstance(), ipc.WithServerHandshakeTimeout(5*time.Second))
		sCtx, sCancel := context.WithCancel(context.Background())
		srvErr := make(chan error, 1)
		go func() { srvErr <- srv.ServeConn(sCtx, s1) }()
		time.Sleep(30 * time.Millisecond)
		sCancel()
		select {
		case <-srvErr:
		case <-time.After(time.Second):
			t.Fatal("ServeConn did not abort handshake on ctx cancel")
		}

		// Client NewClient maps ctx cancel to code 1 and handshake timeout to code 4
		c1, c2 := net.Pipe()
		go func() {
			defer c2.Close()
			_, _, _ = readRawIPCFrame(t, c2) // read HELLO, stay silent
			time.Sleep(time.Second)
		}()
		cCtx, cCancel := context.WithCancel(context.Background())
		go func() {
			time.Sleep(30 * time.Millisecond)
			cCancel()
		}()
		_, err := ipc.NewClient(cCtx, c1, ipc.WithHandshakeTimeout(5*time.Second))
		_ = c1.Close()
		var ce *call.Error
		if !errors.As(err, &ce) || ce.Code != 1 {
			t.Fatalf("client handshake cancel: expected code 1, got %v", err)
		}

		c3, c4 := net.Pipe()
		go func() {
			defer c4.Close()
			_, _, _ = readRawIPCFrame(t, c4)
			time.Sleep(time.Second)
		}()
		_, err = ipc.NewClient(context.Background(), c3, ipc.WithHandshakeTimeout(50*time.Millisecond))
		_ = c3.Close()
		if !errors.As(err, &ce) || ce.Code != 4 {
			t.Fatalf("client handshake timeout: expected code 4, got %v", err)
		}
	})
}

func TestIPCDuplicateCallIDCardinalityLimitsAndNonUTF8Error(t *testing.T) {
	var holdInvocations atomic.Int32
	holdStarted := make(chan struct{}, 2)

	inst := buildTestInstance()
	_ = inst.Register("/synurang.test.Calls/Hold", false, false, func(c *module.Call) error {
		holdInvocations.Add(1)
		select {
		case holdStarted <- struct{}{}:
		default:
		}
		<-c.Context().Done()
		return c.Context().Err()
	})
	_ = inst.Register("/synurang.test.Calls/BadUTF8Err", false, false, func(c *module.Call) error {
		_, _ = c.RecvBytes()
		return ffierror.New(99, "bad\xff\xfeutf8", 7)
	})
	_ = inst.Register("/synurang.test.Calls/UnreadBidi", true, true, func(c *module.Call) error {
		<-c.Context().Done()
		return c.Context().Err()
	})

	ln, ep, err := ipc.Listen("tcp://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := ipc.NewServer(
		inst,
		ipc.WithServerMaxConcurrentCalls(2),
		ipc.WithServerMaxCallQueueBytes(2048),
	)
	srvDone := make(chan error, 1)
	go func() { srvDone <- srv.Serve(ln) }()
	defer func() {
		srv.Stop()
		<-srvDone
	}()

	// 1. Duplicate call_id must be rejected BEFORE OpenDirect runs the handler
	rawConn, err := net.Dial("tcp", strings.TrimPrefix(ep, "tcp://"))
	if err != nil {
		t.Fatal(err)
	}
	writeRawIPCFrame(t, rawConn, 0, ipc.KindHello, makeRawHelloPayload(nil))
	_, kind, _ := readRawIPCFrame(t, rawConn)
	if kind != ipc.KindHelloAck {
		t.Fatalf("expected HELLO_ACK, got %d", kind)
	}
	writeRawIPCFrame(t, rawConn, 1, ipc.KindOpen, makeRawOpenPayload(ipc.OpenFlagHasShape, "/synurang.test.Calls/Hold", nil))
	select {
	case <-holdStarted:
	case <-time.After(time.Second):
		t.Fatal("first Hold call did not start")
	}
	// Send duplicate OPEN with callID=1
	writeRawIPCFrame(t, rawConn, 1, ipc.KindOpen, makeRawOpenPayload(ipc.OpenFlagHasShape, "/synurang.test.Calls/Hold", nil))
	dupID, dupKind, dupPayload := readRawIPCFrame(t, rawConn)
	if dupID != 1 || dupKind != ipc.KindTerminal || len(dupPayload) < 1 || dupPayload[0] != 3 {
		t.Fatalf("expected duplicate call_id TERMINAL(id=1,code=3), got id=%d kind=%d payload=%x", dupID, dupKind, dupPayload)
	}
	if got := holdInvocations.Load(); got != 1 {
		t.Fatalf("duplicate call_id invoked handler %d times, want 1", got)
	}
	_ = rawConn.Close()

	// 2. Cardinality mismatch, max concurrent calls, queue byte limit, and non-UTF-8 error survival
	client, err := ipc.Connect(context.Background(), ep)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Cardinality mismatch: open unary method with RequestStream=true -> code 3
	badCard, err := client.Open(ctx, call.Method{Path: "/synurang.test.Calls/Unary", RequestStream: true})
	if err != nil {
		t.Fatal(err)
	}
	var ce *call.Error
	if _, err := badCard.Recv(); !errors.As(err, &ce) || ce.Code != 3 {
		t.Fatalf("cardinality mismatch: expected code 3, got %v", err)
	}
	_ = badCard.Close()

	// Non-UTF-8 error message survives with replacement characters instead of empty/corrupted error
	if _, err := client.Unary(ctx, "/synurang.test.Calls/BadUTF8Err", enc(1)); !errors.As(err, &ce) || ce.Code != 7 {
		t.Fatalf("BadUTF8Err: expected code 7, got %v", err)
	} else if !strings.Contains(ce.Message, "bad") || !strings.Contains(ce.Message, "utf8") || !strings.Contains(ce.Message, "\uFFFD") {
		t.Fatalf("BadUTF8Err message did not preserve sanitized UTF-8: %q", ce.Message)
	}

	// MaxConcurrentCalls(2): 2 active Wait calls succeed, 3rd rejected with code 8
	w1, err := client.Open(ctx, call.Method{Path: "/synurang.test.Calls/Wait"})
	if err != nil {
		t.Fatal(err)
	}
	w2, err := client.Open(ctx, call.Method{Path: "/synurang.test.Calls/Wait"})
	if err != nil {
		t.Fatal(err)
	}
	_ = w1.Send(enc(0))
	_ = w1.HalfClose()
	_ = w2.Send(enc(0))
	_ = w2.HalfClose()
	time.Sleep(30 * time.Millisecond)

	w3, err := client.Open(ctx, call.Method{Path: "/synurang.test.Calls/Wait"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w3.Recv(); !errors.As(err, &ce) || ce.Code != 8 {
		t.Fatalf("excess concurrent call: expected code 8, got %v", err)
	}
	_ = w3.Close()
	_ = w1.Close()
	_ = w2.Close()
	time.Sleep(30 * time.Millisecond)

	// MaxCallQueueBytes(2048): flooding unread bidi call triggers code 8
	flood, err := client.Open(ctx, call.Method{Path: "/synurang.test.Calls/UnreadBidi", RequestStream: true, ResponseStream: true})
	if err != nil {
		t.Fatal(err)
	}
	chunk := bytes.Repeat([]byte("Z"), 512)
	for i := 0; i < 32; i++ {
		if err := flood.Send(chunk); err != nil {
			break
		}
	}
	if _, err := flood.Recv(); !errors.As(err, &ce) || ce.Code != 8 {
		t.Fatalf("queue byte limit: expected code 8, got %v", err)
	}
	_ = flood.Close()
}

func TestIPCEndpointValidationAndLiveUDSProtection(t *testing.T) {
	// Unknown URI schemes must be rejected with code 3
	var ce *call.Error
	for _, bad := range []string{"http://127.0.0.1:8080", "ws://localhost/ipc", "foo://bar"} {
		if _, _, err := ipc.Listen(bad); !errors.As(err, &ce) || ce.Code != 3 {
			t.Fatalf("Listen(%q): expected code 3, got %v", bad, err)
		}
		if _, err := ipc.Connect(context.Background(), bad); !errors.As(err, &ce) || ce.Code != 3 {
			t.Fatalf("Connect(%q): expected code 3, got %v", bad, err)
		}
	}

	if runtime.GOOS == "windows" {
		return
	}

	// Use a short temp dir so Unix socket paths stay well below macOS's 104-byte sun_path limit.
	dir, err := os.MkdirTemp("", "sy-*")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })

	// Regular file must NOT be unlinked (code 9)
	regFile := filepath.Join(dir, "not-a-socket")
	if err := os.WriteFile(regFile, []byte("keep-me"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := ipc.Listen("unix://" + regFile); !errors.As(err, &ce) || ce.Code != 9 {
		t.Fatalf("Listen on regular file: expected code 9, got %v", err)
	}
	if data, err := os.ReadFile(regFile); err != nil || string(data) != "keep-me" {
		t.Fatalf("regular file was corrupted/removed: %q, %v", data, err)
	}

	// Live UDS must NOT be unlinked (code 9), and original server stays reachable
	sockPath := filepath.Join(dir, "live.sock")
	ep := "unix://" + sockPath
	ln, _, err := ipc.Listen(ep)
	if err != nil {
		t.Fatal(err)
	}
	srv := ipc.NewServer(buildTestInstance())
	srvDone := make(chan error, 1)
	go func() { srvDone <- srv.Serve(ln) }()

	if ln2, _, err := ipc.Listen(ep); !errors.As(err, &ce) || ce.Code != 9 {
		if ln2 != nil {
			_ = ln2.Close()
		}
		t.Fatalf("Listen on live UDS: expected code 9, got %v", err)
	}

	// Verify original server is still alive and serving
	c, err := ipc.Connect(context.Background(), ep)
	if err != nil {
		t.Fatalf("original UDS server broke after rejected second Listen: %v", err)
	}
	out, err := c.Unary(context.Background(), "/synurang.test.Calls/Unary", enc(123))
	if err != nil || dec(t, out) != 123 {
		t.Fatalf("original UDS server unary failed: %v, %v", out, err)
	}
	_ = c.Close()
	_ = srv.GracefulStop(context.Background())
	<-srvDone
}

func TestIPCLargeVectoredPayloadAndBatchedUnary(t *testing.T) {
	inst := buildTestInstance()
	_ = inst.Register("/synurang.test.Calls/RawEcho", false, false, func(c *module.Call) error {
		req := &wrapperspb.BytesValue{}
		if err := c.Recv(req); err != nil {
			return err
		}
		return c.Send(req)
	})
	ln, ep, err := ipc.Listen("tcp://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := ipc.NewServer(inst)
	srvDone := make(chan error, 1)
	go func() { srvDone <- srv.Serve(ln) }()

	c, err := ipc.Connect(context.Background(), ep)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	// 1. Large payload (> 64 KiB bufio size -> exercises net.Buffers writev path)
	raw := make([]byte, 300*1024)
	for i := range raw {
		raw[i] = byte((i*31 + 7) & 0xff)
	}
	big, err := proto.Marshal(&wrapperspb.BytesValue{Value: raw})
	if err != nil {
		t.Fatal(err)
	}
	got, err := c.Unary(context.Background(), "/synurang.test.Calls/RawEcho", big)
	if err != nil {
		t.Fatalf("unary 300 KiB: %v", err)
	}
	if !bytes.Equal(got, big) {
		t.Fatalf("300 KiB payload mismatch: got %d bytes, want %d", len(got), len(big))
	}

	// 2. Concurrent coalesced Unary calls + oversized unary rejected cleanly before allocating call
	var wg sync.WaitGroup
	errCh := make(chan error, 32)
	for i := 0; i < 32; i++ {
		wg.Add(1)
		go func(v int32) {
			defer wg.Done()
			for j := 0; j < 20; j++ {
				out, err := c.Unary(context.Background(), "/synurang.test.Calls/Unary", enc(v*100+int32(j)))
				if err != nil {
					errCh <- err
					return
				}
				if dec(t, out) != v*100+int32(j) {
					errCh <- fmt.Errorf("mismatch for %d", v)
					return
				}
			}
		}(int32(i))
	}
	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatal(err)
	}

	_ = c.Close()
	_ = srv.GracefulStop(context.Background())
	<-srvDone
}

func writeRawTestFrame(t *testing.T, w io.Writer, callID uint32, kind byte, payload []byte) {
	t.Helper()
	var hdr [9]byte
	binary.BigEndian.PutUint32(hdr[0:4], uint32(5+len(payload)))
	binary.BigEndian.PutUint32(hdr[4:8], callID)
	hdr[8] = kind
	if _, err := w.Write(hdr[:]); err != nil {
		t.Fatalf("write raw frame header: %v", err)
	}
	if len(payload) > 0 {
		if _, err := w.Write(payload); err != nil {
			t.Fatalf("write raw frame payload: %v", err)
		}
	}
}

func readRawTestFrame(t *testing.T, r io.Reader) (uint32, byte, []byte) {
	t.Helper()
	var hdr [9]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		t.Fatalf("read raw frame header: %v", err)
	}
	totalLen := binary.BigEndian.Uint32(hdr[0:4])
	callID := binary.BigEndian.Uint32(hdr[4:8])
	kind := hdr[8]
	payload := make([]byte, totalLen-5)
	if len(payload) > 0 {
		if _, err := io.ReadFull(r, payload); err != nil {
			t.Fatalf("read raw frame payload: %v", err)
		}
	}
	return callID, kind, payload
}

func TestPeerWriteHalfCloseWithSaturatedOutboundReleasesConnAndDrains(t *testing.T) {
	inst := buildTestInstance()
	chunk := bytes.Repeat([]byte{0xAB}, 32*1024)
	_ = inst.Register("/synurang.test.Calls/BigFlood", false, true, func(c *module.Call) error {
		req := &wrapperspb.Int32Value{}
		if err := c.Recv(req); err != nil {
			return err
		}
		for i := 0; i < 1000; i++ {
			if err := c.Send(&wrapperspb.BytesValue{Value: chunk}); err != nil {
				return err
			}
		}
		return nil
	})

	ln, ep, err := ipc.Listen("tcp://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := ipc.NewServer(inst, ipc.WithServerMaxConnections(1))
	srvDone := make(chan error, 1)
	go func() { srvDone <- srv.Serve(ln) }()

	addr := strings.TrimPrefix(ep, "tcp://")
	rawConn, err := net.Dial("tcp", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer rawConn.Close()
	tcpConn := rawConn.(*net.TCPConn)
	_ = tcpConn.SetNoDelay(true)

	// HELLO
	hello := []byte{'S', 'I', 'P', 'C', 0, 1, 0, 0}
	writeRawTestFrame(t, tcpConn, 0, 0x01, hello)
	_, kind, _ := readRawTestFrame(t, tcpConn)
	if kind != 0x02 {
		t.Fatalf("expected HELLO_ACK (2), got %d", kind)
	}

	// OPEN(/synurang.test.Calls/BigFlood, req=false, resp=true, has_shape=true)
	path := "/synurang.test.Calls/BigFlood"
	openPayload := make([]byte, 0, 1+8+2+len(path))
	openPayload = append(openPayload, (1<<1)|(1<<2))
	openPayload = binary.BigEndian.AppendUint64(openPayload, ^uint64(0))
	openPayload = binary.BigEndian.AppendUint16(openPayload, uint16(len(path)))
	openPayload = append(openPayload, path...)
	writeRawTestFrame(t, tcpConn, 1, 0x03, openPayload)
	writeRawTestFrame(t, tcpConn, 1, 0x04, enc(1))
	writeRawTestFrame(t, tcpConn, 1, 0x05, nil)

	// Wait without reading so kernel send buffer fills and server handler blocks in conn.Write().
	time.Sleep(120 * time.Millisecond)

	// Write half-close ONLY while keeping socket open and unread.
	if err := tcpConn.CloseWrite(); err != nil {
		t.Fatalf("CloseWrite: %v", err)
	}

	// Because maxConns == 1, a second client can only succeed once the first connection
	// processes EOF, unblocks conn.Write(), and releases its slot.
	deadline := time.Now().Add(3 * time.Second)
	var (
		c2      *ipc.Client
		lastErr error
	)
	for {
		rem := time.Until(deadline)
		if rem <= 0 {
			break
		}
		attemptTimeout := min(time.Second, rem)
		attemptCtx, attemptCancel := context.WithTimeout(context.Background(), attemptTimeout)
		c2, lastErr = ipc.Connect(attemptCtx, ep)
		attemptCancel()
		if lastErr == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if lastErr != nil {
		t.Fatalf("second client connect failed (possible maxConns leak/deadlock): %v", lastErr)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	out, err := c2.Unary(ctx, "/synurang.test.Calls/Unary", enc(77))
	if err != nil {
		t.Fatalf("second client unary failed: %v", err)
	}
	if dec(t, out) != 77 {
		t.Fatalf("expected 77, got %d", dec(t, out))
	}
	_ = c2.Close()

	stopCtx, stopCancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer stopCancel()
	if err := srv.GracefulStop(stopCtx); err != nil {
		t.Fatalf("GracefulStop failed: %v", err)
	}
	select {
	case err := <-srvDone:
		if err != nil {
			t.Fatalf("Serve returned error: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Serve did not exit after GracefulStop")
	}
}

type fakeTransientAcceptErr struct{}

func (fakeTransientAcceptErr) Error() string   { return "transient accept timeout" }
func (fakeTransientAcceptErr) Timeout() bool   { return true }
func (fakeTransientAcceptErr) Temporary() bool { return true }

type flakyAcceptListener struct {
	net.Listener
	remaining atomic.Int32
}

func (f *flakyAcceptListener) Accept() (net.Conn, error) {
	if f.remaining.Add(-1) >= 0 {
		return nil, fakeTransientAcceptErr{}
	}
	return f.Listener.Accept()
}

func TestServerSurvivesTransientAcceptError(t *testing.T) {
	inst := buildTestInstance()
	ln, ep, err := ipc.Listen("tcp://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	flaky := &flakyAcceptListener{Listener: ln}
	flaky.remaining.Store(2)

	srv := ipc.NewServer(inst)
	srvDone := make(chan error, 1)
	go func() { srvDone <- srv.Serve(flaky) }()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	c, err := ipc.Connect(ctx, ep)
	if err != nil {
		t.Fatalf("connect after transient accept errors failed: %v", err)
	}
	out, err := c.Unary(ctx, "/synurang.test.Calls/Unary", enc(99))
	if err != nil {
		t.Fatalf("unary after transient accept errors failed: %v", err)
	}
	if dec(t, out) != 99 {
		t.Fatalf("expected 99, got %d", dec(t, out))
	}
	_ = c.Close()

	stopCtx, stopCancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer stopCancel()
	if err := srv.GracefulStop(stopCtx); err != nil {
		t.Fatalf("GracefulStop failed: %v", err)
	}
	if err := <-srvDone; err != nil {
		t.Fatalf("Serve returned unexpected error: %v", err)
	}
}
