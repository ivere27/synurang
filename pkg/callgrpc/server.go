package callgrpc

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sync"

	"github.com/ivere27/synurang/pkg/ffierror"
	"github.com/ivere27/synurang/pkg/module"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/encoding"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/protoadapt"
)

func asProtoV2(v any) (proto.Message, bool) {
	if msg, ok := v.(proto.Message); ok {
		return msg, true
	}
	if v1, ok := v.(protoadapt.MessageV1); ok {
		return protoadapt.MessageV2Of(v1), true
	}
	return nil, false
}

func grpcErrCancelCode(ctx context.Context, err error) int {
	if errors.Is(err, context.DeadlineExceeded) || status.Code(err) == codes.DeadlineExceeded {
		return 4
	}
	if ctx != nil && errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return 4
	}
	return 1
}

type rawBytes struct {
	data []byte
}

// hybridCodec passes *rawBytes through without copying/decoding while still
// encoding/decoding normal proto.Message values so standard gRPC services
// (such as grpc_health_v1) can coexist on the same *grpc.Server.
type hybridCodec struct{}

func (hybridCodec) Name() string { return "proto" }

func (hybridCodec) Marshal(v any) ([]byte, error) {
	if raw, ok := v.(*rawBytes); ok {
		return raw.data, nil
	}
	msg, ok := asProtoV2(v)
	if !ok {
		return nil, fmt.Errorf("callgrpc: cannot marshal %T", v)
	}
	return proto.Marshal(msg)
}

func (hybridCodec) Unmarshal(data []byte, v any) error {
	if raw, ok := v.(*rawBytes); ok {
		raw.data = append(raw.data[:0], data...)
		return nil
	}
	msg, ok := asProtoV2(v)
	if !ok {
		return fmt.Errorf("callgrpc: cannot unmarshal into %T", v)
	}
	return proto.Unmarshal(data, msg)
}

// RawCodec returns the hybrid protobuf/raw-bytes codec required by ServerHandler.
func RawCodec() encoding.Codec { return hybridCodec{} }

// NewServer constructs a standard HTTP/2 *grpc.Server that exposes every method
// registered on a *module.Instance directly over gRPC (compatible with grpcurl,
// Envoy, and standard gRPC clients in any language).
func NewServer(instance *module.Instance, opts ...grpc.ServerOption) *grpc.Server {
	combined := make([]grpc.ServerOption, 0, len(opts)+2)
	combined = append(combined,
		grpc.ForceServerCodec(RawCodec()),
		grpc.UnknownServiceHandler(ServerHandler(instance)),
	)
	combined = append(combined, opts...)
	return grpc.NewServer(combined...)
}

// ServerHandler returns a grpc.StreamHandler bridging standard HTTP/2 gRPC RPCs
// into a registered *module.Instance. Pair with grpc.ForceServerCodec(RawCodec()).
func ServerHandler(instance *module.Instance) grpc.StreamHandler {
	return func(_ any, stream grpc.ServerStream) error {
		method, ok := grpc.MethodFromServerStream(stream)
		if !ok {
			return status.Error(codes.Internal, "missing gRPC method name")
		}
		reqStream, _, exists := instance.MethodShape(method)
		if !exists {
			return status.Error(codes.Unimplemented, "Unknown RPC method")
		}
		ctx := stream.Context()
		var inMeta module.Metadata
		if md, ok := metadata.FromIncomingContext(ctx); ok {
			for k, vals := range md {
				for _, v := range vals {
					inMeta = append(inMeta, module.MetadataEntry{Key: k, Value: []byte(v)})
				}
			}
		}

		var (
			pullMu     sync.Mutex
			recvMu     sync.Mutex
			pullClosed bool
			pullWg     sync.WaitGroup
			dc         *module.DirectCall
		)
		if reqStream {
			dcReady := make(chan struct{})
			pull := func() ([]byte, error) {
				pullMu.Lock()
				if pullClosed {
					pullMu.Unlock()
					return nil, io.EOF
				}
				pullWg.Add(1)
				pullMu.Unlock()
				defer pullWg.Done()

				recvMu.Lock()
				defer recvMu.Unlock()

				pullMu.Lock()
				if pullClosed {
					pullMu.Unlock()
					return nil, io.EOF
				}
				pullMu.Unlock()

				var frame rawBytes
				err := stream.RecvMsg(&frame)
				if errors.Is(err, io.EOF) {
					return nil, io.EOF
				}
				if err != nil {
					code := grpcErrCancelCode(ctx, err)
					<-dcReady
					dc.Cancel(code)
					if code == 4 {
						return nil, context.DeadlineExceeded
					}
					if errors.Is(err, context.Canceled) || status.Code(err) == codes.Canceled {
						return nil, context.Canceled
					}
					return nil, err
				}
				return frame.data, nil
			}
			dc = instance.OpenDirectPull(ctx, method, false, false, false, inMeta, pull)
			close(dcReady)
		} else {
			dc = instance.OpenDirect(ctx, method, false, false, false, inMeta)
		}
		defer func() {
			pullMu.Lock()
			pullClosed = true
			pullMu.Unlock()
			dc.Close()
			pullWg.Wait()
		}()

		if !dc.RequestStream() {
			var frame rawBytes
			err := stream.RecvMsg(&frame)
			if err != nil && !errors.Is(err, io.EOF) {
				dc.Cancel(grpcErrCancelCode(ctx, err))
				return err
			}
			if err == nil {
				_ = dc.Send(frame.data)
			}
			dc.HalfClose()
		}

		for {
			data, hasMsg, code, details := dc.Recv()
			if hasMsg {
				if err := stream.SendMsg(&rawBytes{data: data}); err != nil {
					dc.Cancel(grpcErrCancelCode(ctx, err))
					return err
				}
				continue
			}
			if trailers := dc.Trailers(); len(trailers) > 0 {
				outMD := metadata.MD{}
				for _, t := range trailers {
					outMD.Append(t.Key, string(t.Value))
				}
				stream.SetTrailer(outMD)
			}
			if code == 0 {
				return nil
			}
			grpcCode := codes.Code(code)
			if grpcCode < codes.Canceled || grpcCode > codes.Unauthenticated {
				grpcCode = codes.Unknown
			}
			msg := fmt.Sprintf("RPC failed (%d)", code)
			if pbErr, err := ffierror.Unmarshal(details); err == nil && len(details) > 0 {
				if pbErr.Message != "" {
					msg = pbErr.Message
				}
				if st, err := status.New(grpcCode, msg).WithDetails(pbErr); err == nil {
					return st.Err()
				}
			}
			return status.Error(grpcCode, msg)
		}
	}
}
