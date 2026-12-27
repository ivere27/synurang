package callgrpc_test

import (
	"context"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ivere27/synurang/pkg/callgrpc"
	"github.com/ivere27/synurang/pkg/ffierror"
	"github.com/ivere27/synurang/pkg/ipc"
	"github.com/ivere27/synurang/pkg/module"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/wrapperspb"
)

func buildBridgeInstance() *module.Instance {
	inst := module.New()
	_ = inst.Register("/synurang.test.Calls/Unary", false, false, func(c *module.Call) error {
		req := &wrapperspb.Int32Value{}
		if err := c.Recv(req); err != nil {
			return err
		}
		if v, ok := module.IncomingMetadata(c.Context()).Get("x-req"); ok {
			module.SetTrailer(c.Context(), "x-resp", v)
		}
		return c.Send(&wrapperspb.Int32Value{Value: req.Value + 1})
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
			if err := c.Send(&wrapperspb.Int32Value{Value: req.Value * 2}); err != nil {
				return err
			}
		}
	})
	_ = inst.Register("/synurang.test.Calls/Fail", false, false, func(c *module.Call) error {
		_ = c.Recv(&wrapperspb.Int32Value{})
		return ffierror.New(42, "denied via bridge", 7)
	})
	return inst
}

func TestModuleInstanceServedOverStandardGRPCAndIPC(t *testing.T) {
	inst := buildBridgeInstance()

	// 1. Expose the EXACT SAME module.Instance as a standard HTTP/2 gRPC server over TCP.
	grpcLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	grpcSrv := callgrpc.NewServer(inst)
	go func() { _ = grpcSrv.Serve(grpcLn) }()
	defer grpcSrv.Stop()

	grpcConn, err := grpc.NewClient(grpcLn.Addr().String(), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	defer grpcConn.Close()

	// 2. Simultaneously expose the EXACT SAME module.Instance over zero-gRPC pkg/ipc,
	//    and consume it through callgrpc.New(ipcClient) (standard grpc.ClientConnInterface).
	ipcLn, ipcEp, err := ipc.Listen("tcp://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ipcSrv := ipc.NewServer(inst)
	go func() { _ = ipcSrv.Serve(ipcLn) }()
	defer ipcSrv.Stop()

	ipcClient, err := ipc.Connect(context.Background(), ipcEp)
	if err != nil {
		t.Fatal(err)
	}
	defer ipcClient.Close()
	ipcGrpcConn := callgrpc.New(ipcClient)

	for _, tc := range []struct {
		name string
		cc   grpc.ClientConnInterface
		meta bool
	}{
		{"http2-grpc-server-bridge", grpcConn, true},
		{"ipc-client-callgrpc-adapter", ipcGrpcConn, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()

			// Unary
			var resp wrapperspb.Int32Value
			if tc.meta {
				var trailers metadata.MD
				mCtx := metadata.NewOutgoingContext(ctx, metadata.Pairs("x-req", "bridge-ok"))
				if err := tc.cc.Invoke(mCtx, "/synurang.test.Calls/Unary", &wrapperspb.Int32Value{Value: 41}, &resp, grpc.Trailer(&trailers)); err != nil {
					t.Fatalf("unary: %v", err)
				}
				if got := trailers.Get("x-resp"); len(got) != 1 || got[0] != "bridge-ok" {
					t.Fatalf("expected trailer x-resp=bridge-ok, got %v", trailers)
				}
			} else {
				if err := tc.cc.Invoke(ctx, "/synurang.test.Calls/Unary", &wrapperspb.Int32Value{Value: 41}, &resp); err != nil {
					t.Fatalf("unary: %v", err)
				}
			}
			if resp.Value != 42 {
				t.Fatalf("unary got %d, want 42", resp.Value)
			}

			// Server stream
			ss, err := tc.cc.NewStream(ctx, &grpc.StreamDesc{ServerStreams: true}, "/synurang.test.Calls/Server")
			if err != nil {
				t.Fatal(err)
			}
			if err := ss.SendMsg(&wrapperspb.Int32Value{Value: 5}); err != nil {
				t.Fatal(err)
			}
			if err := ss.CloseSend(); err != nil {
				t.Fatal(err)
			}
			for i := int32(0); i < 5; i++ {
				var v wrapperspb.Int32Value
				if err := ss.RecvMsg(&v); err != nil || v.Value != i {
					t.Fatalf("server stream[%d]: %v, %v", i, v.Value, err)
				}
			}
			if err := ss.RecvMsg(&wrapperspb.Int32Value{}); !errors.Is(err, io.EOF) {
				t.Fatalf("expected EOF, got %v", err)
			}

			// Client stream
			cs, err := tc.cc.NewStream(ctx, &grpc.StreamDesc{ClientStreams: true}, "/synurang.test.Calls/Client")
			if err != nil {
				t.Fatal(err)
			}
			for i := int32(1); i <= 4; i++ {
				if err := cs.SendMsg(&wrapperspb.Int32Value{Value: i}); err != nil {
					t.Fatal(err)
				}
			}
			if err := cs.CloseSend(); err != nil {
				t.Fatal(err)
			}
			var sum wrapperspb.Int32Value
			if err := cs.RecvMsg(&sum); err != nil || sum.Value != 10 {
				t.Fatalf("client stream got %d, err=%v", sum.Value, err)
			}

			// Bidi
			bs, err := tc.cc.NewStream(ctx, &grpc.StreamDesc{ClientStreams: true, ServerStreams: true}, "/synurang.test.Calls/Bidi")
			if err != nil {
				t.Fatal(err)
			}
			for i := int32(1); i <= 3; i++ {
				if err := bs.SendMsg(&wrapperspb.Int32Value{Value: i}); err != nil {
					t.Fatal(err)
				}
				var got wrapperspb.Int32Value
				if err := bs.RecvMsg(&got); err != nil || got.Value != i*2 {
					t.Fatalf("bidi[%d]: got %d, err=%v", i, got.Value, err)
				}
			}
			if err := bs.CloseSend(); err != nil {
				t.Fatal(err)
			}
			if err := bs.RecvMsg(&wrapperspb.Int32Value{}); !errors.Is(err, io.EOF) {
				t.Fatalf("bidi expected EOF, got %v", err)
			}

			// Error propagation
			err = tc.cc.Invoke(ctx, "/synurang.test.Calls/Fail", &wrapperspb.Int32Value{}, &wrapperspb.Int32Value{})
			if status.Code(err) != codes.PermissionDenied {
				t.Fatalf("expected PermissionDenied, got %v", err)
			}

			// Unknown method returns Unimplemented promptly
			err = tc.cc.Invoke(ctx, "/unknown.Svc/Nope", &wrapperspb.Int32Value{}, &wrapperspb.Int32Value{})
			if status.Code(err) != codes.Unimplemented {
				t.Fatalf("expected Unimplemented, got %v", err)
			}
		})
	}
}

func TestServerHandlerEarlyReturnClientAndBidiStream(t *testing.T) {
	inst := module.New()
	_ = inst.Register("/synurang.test.Calls/EarlyClient", true, false, func(c *module.Call) error {
		req := &wrapperspb.Int32Value{}
		if err := c.Recv(req); err != nil {
			return err
		}
		return c.Send(&wrapperspb.Int32Value{Value: req.Value + 40})
	})
	_ = inst.Register("/synurang.test.Calls/EarlyBidi", true, true, func(c *module.Call) error {
		req := &wrapperspb.Int32Value{}
		if err := c.Recv(req); err != nil {
			return err
		}
		return c.Send(&wrapperspb.Int32Value{Value: req.Value * 3})
	})
	_ = inst.Register("/synurang.test.Calls/ZeroRecvError", true, false, func(c *module.Call) error {
		return ffierror.New(11, "rejected before recv", 7)
	})

	grpcLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	grpcSrv := callgrpc.NewServer(inst)
	go func() { _ = grpcSrv.Serve(grpcLn) }()
	defer grpcSrv.Stop()

	cc, err := grpc.NewClient(grpcLn.Addr().String(), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	defer cc.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	for round := 0; round < 15; round++ {
		// Early-returning client stream while client sends additional messages without waiting
		cs, err := cc.NewStream(ctx, &grpc.StreamDesc{ClientStreams: true}, "/synurang.test.Calls/EarlyClient")
		if err != nil {
			t.Fatalf("round %d EarlyClient NewStream: %v", round, err)
		}
		if err := cs.SendMsg(&wrapperspb.Int32Value{Value: 2}); err != nil {
			t.Fatalf("round %d EarlyClient first SendMsg: %v", round, err)
		}
		// Keep sending extra frames to exercise handler early-exit while client is still streaming
		for j := 0; j < 5; j++ {
			if err := cs.SendMsg(&wrapperspb.Int32Value{Value: int32(j)}); err != nil {
				break
			}
		}
		_ = cs.CloseSend()
		var resp wrapperspb.Int32Value
		if err := cs.RecvMsg(&resp); err != nil || resp.Value != 42 {
			t.Fatalf("round %d EarlyClient RecvMsg: got %d, err=%v", round, resp.Value, err)
		}

		// Early-returning bidi stream
		bs, err := cc.NewStream(ctx, &grpc.StreamDesc{ClientStreams: true, ServerStreams: true}, "/synurang.test.Calls/EarlyBidi")
		if err != nil {
			t.Fatalf("round %d EarlyBidi NewStream: %v", round, err)
		}
		if err := bs.SendMsg(&wrapperspb.Int32Value{Value: 7}); err != nil {
			t.Fatalf("round %d EarlyBidi SendMsg: %v", round, err)
		}
		var bResp wrapperspb.Int32Value
		if err := bs.RecvMsg(&bResp); err != nil || bResp.Value != 21 {
			t.Fatalf("round %d EarlyBidi RecvMsg: got %d, err=%v", round, bResp.Value, err)
		}
		if err := bs.RecvMsg(&wrapperspb.Int32Value{}); !errors.Is(err, io.EOF) {
			t.Fatalf("round %d EarlyBidi expected EOF, got %v", round, err)
		}

		// Zero-Recv immediate error on client stream
		zs, err := cc.NewStream(ctx, &grpc.StreamDesc{ClientStreams: true}, "/synurang.test.Calls/ZeroRecvError")
		if err != nil {
			t.Fatalf("round %d ZeroRecvError NewStream: %v", round, err)
		}
		_ = zs.SendMsg(&wrapperspb.Int32Value{Value: 1})
		err = zs.RecvMsg(&wrapperspb.Int32Value{})
		if status.Code(err) != codes.PermissionDenied {
			t.Fatalf("round %d ZeroRecvError expected PermissionDenied, got %v", round, err)
		}
	}
}

func TestContextCanceledMapsToCodesCanceledAndNonUTF8Error(t *testing.T) {
	inst := module.New()
	_ = inst.Register("/synurang.test.Calls/ReturnCanceled", false, false, func(c *module.Call) error {
		_ = c.Recv(&wrapperspb.Int32Value{})
		return context.Canceled
	})
	_ = inst.Register("/synurang.test.Calls/BadUTF8", false, false, func(c *module.Call) error {
		_ = c.Recv(&wrapperspb.Int32Value{})
		return ffierror.New(5, "err\xff\xfeval", 7)
	})

	grpcLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	grpcSrv := callgrpc.NewServer(inst)
	go func() { _ = grpcSrv.Serve(grpcLn) }()
	defer grpcSrv.Stop()

	grpcConn, err := grpc.NewClient(grpcLn.Addr().String(), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	defer grpcConn.Close()

	ipcLn, ipcEp, err := ipc.Listen("tcp://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ipcSrv := ipc.NewServer(inst)
	go func() { _ = ipcSrv.Serve(ipcLn) }()
	defer ipcSrv.Stop()

	ipcClient, err := ipc.Connect(context.Background(), ipcEp)
	if err != nil {
		t.Fatal(err)
	}
	defer ipcClient.Close()

	for _, tc := range []struct {
		name string
		cc   grpc.ClientConnInterface
	}{
		{"http2-server", grpcConn},
		{"ipc-callgrpc", callgrpc.New(ipcClient)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()

			err := tc.cc.Invoke(ctx, "/synurang.test.Calls/ReturnCanceled", &wrapperspb.Int32Value{}, &wrapperspb.Int32Value{})
			if status.Code(err) != codes.Canceled {
				t.Fatalf("expected codes.Canceled, got %v (code=%v)", err, status.Code(err))
			}

			err = tc.cc.Invoke(ctx, "/synurang.test.Calls/BadUTF8", &wrapperspb.Int32Value{}, &wrapperspb.Int32Value{})
			if status.Code(err) != codes.PermissionDenied {
				t.Fatalf("expected codes.PermissionDenied, got %v", err)
			}
			if msg := status.Convert(err).Message(); !strings.Contains(msg, "err") || !strings.Contains(msg, "val") {
				t.Fatalf("unexpected sanitized error message: %q", msg)
			}
		})
	}
}

func TestClientStreamTrailerAndOnFinishConcurrentCancelRace(t *testing.T) {
	inst := module.New()
	_ = inst.Register("/synurang.test.Calls/SlowStream", true, true, func(c *module.Call) error {
		module.SetTrailer(c.Context(), "x-stream", []byte("done"))
		for i := int32(0); i < 5; i++ {
			if err := c.Send(&wrapperspb.Int32Value{Value: i}); err != nil {
				return err
			}
			select {
			case <-c.Context().Done():
				return c.Context().Err()
			case <-time.After(5 * time.Millisecond):
			}
		}
		return nil
	})

	ipcLn, ipcEp, err := ipc.Listen("tcp://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ipcSrv := ipc.NewServer(inst)
	go func() { _ = ipcSrv.Serve(ipcLn) }()
	defer ipcSrv.Stop()

	ipcClient, err := ipc.Connect(context.Background(), ipcEp)
	if err != nil {
		t.Fatal(err)
	}
	defer ipcClient.Close()

	cc := callgrpc.New(ipcClient)

	var wg sync.WaitGroup
	for i := 0; i < 40; i++ {
		wg.Add(1)
		go func(iter int) {
			defer wg.Done()
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()

			var trailers metadata.MD
			var finished atomic.Bool
			stream, err := cc.NewStream(
				ctx,
				&grpc.StreamDesc{ClientStreams: true, ServerStreams: true},
				"/synurang.test.Calls/SlowStream",
				grpc.Trailer(&trailers),
				grpc.OnFinish(func(error) {
					finished.Store(true)
				}),
			)
			if err != nil {
				t.Errorf("iter %d NewStream: %v", iter, err)
				return
			}

			// Cancel concurrently while RecvMsg/SendMsg are running
			go func() {
				time.Sleep(time.Duration(iter%10) * time.Millisecond)
				cancel()
			}()

			for {
				var v wrapperspb.Int32Value
				if err := stream.RecvMsg(&v); err != nil {
					// Immediately reading trailers and checking OnFinish after RecvMsg
					// returns must be 100% race-free under -race.
					_ = trailers.Len()
					_ = trailers.Get("x-stream")
					if !finished.Load() {
						t.Errorf("iter %d: RecvMsg returned %v before OnFinish completed", iter, err)
					}
					return
				}
			}
		}(i)
	}
	wg.Wait()
}
