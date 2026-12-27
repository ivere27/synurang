//go:build synurang_call_conformance

package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"sync"
	"syscall"
	"time"

	"github.com/ivere27/synurang/pkg/call"
	"github.com/ivere27/synurang/pkg/callgrpc"
	"github.com/ivere27/synurang/pkg/ffierror"
	"github.com/ivere27/synurang/pkg/ipc"
	"github.com/ivere27/synurang/pkg/module"
	pb "github.com/ivere27/synurang/test/call/pb"
	"google.golang.org/protobuf/proto"
)

type serviceImpl struct{}

func (serviceImpl) Unary(ctx context.Context, req *pb.Value) (*pb.Value, error) {
	if v, ok := module.IncomingMetadata(ctx).Get("x-client-tag"); ok {
		module.SetTrailer(ctx, "x-server-echo", v)
	}
	if bin, ok := module.IncomingMetadata(ctx).Get("x-bin-tag-bin"); ok {
		module.SetTrailer(ctx, "x-bin-echo-bin", bin)
	}
	if req.Value == -1 {
		return nil, ffierror.New(42, "Error after response", 7)
	}
	return req, nil
}

func (serviceImpl) Server(req *pb.Value, stream *module.Stream[*pb.Value, *pb.Value]) error {
	for i := int32(0); i < req.Value; i++ {
		if err := stream.Send(&pb.Value{Value: i}); err != nil {
			return err
		}
	}
	return nil
}

func (serviceImpl) Client(stream *module.Stream[*pb.Value, *pb.Value]) (*pb.Value, error) {
	var sum int32
	for {
		v, err := stream.Recv()
		if errors.Is(err, io.EOF) {
			return &pb.Value{Value: sum}, nil
		}
		if err != nil {
			return nil, err
		}
		if v.Value == -2 {
			return &pb.Value{Value: 42}, nil
		}
		sum += v.Value
	}
}

func (serviceImpl) Bidi(stream *module.Stream[*pb.Value, *pb.Value]) error {
	for {
		v, err := stream.Recv()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		if err := stream.Send(v); err != nil {
			return err
		}
	}
}

func (serviceImpl) Wait(ctx context.Context, req *pb.Value) (*pb.Value, error) {
	if req.Value > 0 {
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(time.Duration(req.Value) * time.Millisecond):
			return req, nil
		}
	}
	<-ctx.Done()
	return nil, ctx.Err()
}

func (serviceImpl) Fail(context.Context, *pb.Value) (*pb.Value, error) {
	return nil, ffierror.New(42, "Permission denied by provider", 7)
}

func buildInstance() *module.Instance {
	inst := module.New()
	if err := pb.RegisterCallsModule(inst, serviceImpl{}); err != nil {
		panic(err)
	}
	if err := inst.Register("/synurang.test.Calls/ErrorAfterResponse", false, false, func(c *module.Call) error {
		req, err := c.RecvBytes()
		if err != nil {
			return err
		}
		if err := c.SendBytes(req); err != nil {
			return err
		}
		return ffierror.New(42, "Error after response", 7)
	}); err != nil {
		panic(err)
	}
	return inst
}

func must(err error) {
	if err != nil {
		fmt.Fprintf(os.Stderr, "go_peer error: %v\n", err)
		os.Exit(1)
	}
}

func runClientSuite(transport *ipc.Client) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	// Generated zero-gRPC CallsCallClient (lang=go,mode=client)
	client := pb.NewCallsCallClient(transport)

	r0, err := client.Unary(ctx, &pb.Value{Value: 0})
	must(err)
	if r0.Value != 0 {
		must(fmt.Errorf("unary(0) got %d", r0.Value))
	}
	r42, err := client.Unary(ctx, &pb.Value{Value: 42})
	must(err)
	if r42.Value != 42 {
		must(fmt.Errorf("unary(42) got %d", r42.Value))
	}

	// Metadata + binary -bin metadata -> trailer echo
	binTag := []byte{0x00, 0xFF, 0xFE, 0x01}
	mdCtx := call.WithOutgoingMetadata(ctx, call.Metadata{
		{Key: "x-client-tag", Value: []byte("go-e2e")},
		{Key: "x-bin-tag-bin", Value: binTag},
	})
	mdCall, err := transport.Open(mdCtx, call.Method{Path: "/synurang.test.Calls/Unary"})
	must(err)
	must(mdCall.Send([]byte{0x08, 0x07}))
	must(mdCall.HalfClose())
	mdResp, err := mdCall.Recv()
	must(err)
	if len(mdResp) != 2 || mdResp[0] != 0x08 || mdResp[1] != 0x07 {
		must(fmt.Errorf("metadata unary mismatch: %x", mdResp))
	}
	if _, err := mdCall.Recv(); !errors.Is(err, io.EOF) {
		must(fmt.Errorf("metadata unary expected EOF, got %v", err))
	}
	if gotEcho, ok := mdCall.Trailers().Get("x-server-echo"); !ok || string(gotEcho) != "go-e2e" {
		must(fmt.Errorf("x-server-echo mismatch: %q %v", gotEcho, ok))
	}
	if gotBin, ok := mdCall.Trailers().Get("x-bin-echo-bin"); !ok || string(gotBin) != string(binTag) {
		must(fmt.Errorf("x-bin-echo-bin mismatch: %x %v", gotBin, ok))
	}
	_ = mdCall.Close()

	// Also prove callgrpc.New(transport) works against ANY language server!
	var grpcResp pb.Value
	must(callgrpc.New(transport).Invoke(ctx, "/synurang.test.Calls/Unary", &pb.Value{Value: 77}, &grpcResp))
	if grpcResp.Value != 77 {
		must(fmt.Errorf("callgrpc unary(77) got %d", grpcResp.Value))
	}

	// Server stream
	ss, err := client.Server(ctx, &pb.Value{Value: 12})
	must(err)
	for i := int32(0); i < 12; i++ {
		v, err := ss.Recv()
		must(err)
		if v.Value != i {
			must(fmt.Errorf("server[%d] got %d", i, v.Value))
		}
	}
	if _, err := ss.Recv(); !errors.Is(err, io.EOF) {
		must(fmt.Errorf("server expected EOF, got %v", err))
	}
	_ = ss.Close()

	// Client stream + early finish
	cs, err := client.Client(ctx)
	must(err)
	for i := int32(0); i < 10; i++ {
		must(cs.Send(&pb.Value{Value: i}))
	}
	sum, err := cs.CloseAndRecv()
	must(err)
	if sum.Value != 45 {
		must(fmt.Errorf("client sum got %d", sum.Value))
	}
	earlyCall, err := transport.Open(ctx, call.Method{Path: "/synurang.test.Calls/Client", RequestStream: true})
	must(err)
	negTwoRaw, err := proto.Marshal(&pb.Value{Value: -2})
	must(err)
	stalledDone := make(chan error, 1)
	go func() {
		if err := earlyCall.Send(negTwoRaw); err != nil {
			stalledDone <- err
			return
		}
		for i := int32(0); i < 80; i++ {
			time.Sleep(20 * time.Millisecond)
			raw, _ := proto.Marshal(&pb.Value{Value: i})
			if err := earlyCall.Send(raw); err != nil {
				stalledDone <- err
				return
			}
		}
		stalledDone <- fmt.Errorf("stalled sender never observed request closure")
	}()
	earlyRaw, err := earlyCall.Recv()
	must(err)
	if _, err := earlyCall.Recv(); !errors.Is(err, io.EOF) {
		must(fmt.Errorf("early expected EOF, got %v", err))
	}
	var early pb.Value
	must(proto.Unmarshal(earlyRaw, &early))
	if early.Value != 42 {
		must(fmt.Errorf("early got %d", early.Value))
	}
	_ = earlyCall.Close()
	if err := <-stalledDone; err != nil && !errors.Is(err, io.EOF) {
		var ce *call.Error
		if !errors.As(err, &ce) {
			must(fmt.Errorf("unexpected stalled sender error: %v", err))
		}
	}

	// Bidi
	bidi, err := client.Bidi(ctx)
	must(err)
	for i := int32(0); i < 8; i++ {
		must(bidi.Send(&pb.Value{Value: i}))
		got, err := bidi.Recv()
		must(err)
		if got.Value != i {
			must(fmt.Errorf("bidi[%d] got %d", i, got.Value))
		}
	}
	must(bidi.HalfClose())
	if _, err := bidi.Recv(); !errors.Is(err, io.EOF) {
		must(fmt.Errorf("bidi expected EOF, got %v", err))
	}
	_ = bidi.Close()

	// Concurrent unary
	var wg sync.WaitGroup
	for i := int32(0); i < 16; i++ {
		wg.Add(1)
		go func(n int32) {
			defer wg.Done()
			v, err := client.Unary(ctx, &pb.Value{Value: n})
			if err != nil || v.Value != n {
				must(fmt.Errorf("concurrent(%d): %v %v", n, v, err))
			}
		}(i)
	}
	wg.Wait()

	// Errors, unknown method, timeout, cancel
	var ce *call.Error
	if _, err := client.Fail(ctx, &pb.Value{}); !errors.As(err, &ce) || ce.Code != 7 || len(ce.Details) == 0 {
		must(fmt.Errorf("expected code 7 with details, got %v", err))
	}
	if _, err := client.Unary(ctx, &pb.Value{Value: -1}); !errors.As(err, &ce) || ce.Code != 7 {
		must(fmt.Errorf("expected code 7, got %v", err))
	}
	if _, err := transport.Unary(ctx, "/synurang.test.Calls/ErrorAfterResponse", []byte{0x08, 0x05}); !errors.As(err, &ce) || ce.Code != 7 {
		must(fmt.Errorf("ErrorAfterResponse expected code 7, got %v", err))
	}
	if _, err := transport.Unary(ctx, "/unknown.Svc/X", nil); !errors.As(err, &ce) || ce.Code != 12 {
		must(fmt.Errorf("expected code 12, got %v", err))
	}
	tCtx, tCancel := context.WithTimeout(ctx, 40*time.Millisecond)
	defer tCancel()
	if _, err := client.Wait(tCtx, &pb.Value{}); !errors.As(err, &ce) || ce.Code != 4 {
		must(fmt.Errorf("expected code 4, got %v", err))
	}
	cCtx, cCancel := context.WithCancel(ctx)
	go func() {
		time.Sleep(25 * time.Millisecond)
		cCancel()
	}()
	if _, err := client.Wait(cCtx, &pb.Value{}); !errors.As(err, &ce) || ce.Code != 1 {
		must(fmt.Errorf("expected code 1, got %v", err))
	}
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "Usage: go_peer --listen <ep> | --child | --connect <ep> | --spawn <exe> [args...]")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "--listen":
		ln, ep, err := ipc.Listen(os.Args[2])
		must(err)
		srv := ipc.NewServer(buildInstance())
		fmt.Printf("READY:%s\n", ep)
		sigCh := make(chan os.Signal, 1)
		signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
		go func() {
			<-sigCh
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			_ = srv.GracefulStop(ctx)
		}()
		must(srv.Serve(ln))
	case "--child":
		must(ipc.NewServer(buildInstance()).ServeChild(context.Background()))
	case "--connect":
		c, err := ipc.Connect(context.Background(), os.Args[2])
		must(err)
		defer c.Close()
		runClientSuite(c)
	case "--spawn":
		cmd := exec.Command(os.Args[2], os.Args[3:]...)
		cmd.Stderr = os.Stderr
		proc, err := ipc.Spawn(context.Background(), cmd)
		must(err)
		defer proc.Close()
		runClientSuite(proc.Client())
	default:
		os.Exit(2)
	}
}
