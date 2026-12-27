// Process mode child entry point — zero-gRPC SIPC v1 server over pkg/ipc.
package main

import (
	"context"
	"errors"
	"io"
	"log"

	"github.com/ivere27/synurang/example/go/logic"
	pb "github.com/ivere27/synurang/example/pkg/api"
	"github.com/ivere27/synurang/pkg/ipc"
	"github.com/ivere27/synurang/pkg/module"
)

func main() {
	greeter := logic.NewGreeterLogic("go-process")
	inst := module.New()

	_ = inst.Register("/example.v1.GoGreeterService/Bar", false, false, func(c *module.Call) error {
		req := &pb.HelloRequest{}
		if err := c.Recv(req); err != nil {
			return err
		}
		msg, from := greeter.Bar(req.Name)
		return c.Send(&pb.HelloResponse{Message: msg, From: from})
	})
	_ = inst.Register("/example.v1.GoGreeterService/BarServerStream", false, true, func(c *module.Call) error {
		req := &pb.HelloRequest{}
		if err := c.Recv(req); err != nil {
			return err
		}
		var sendErr error
		greeter.BarServerStream(req.Name, func(msg, from string, _, _ int) bool {
			sendErr = c.Send(&pb.HelloResponse{Message: msg, From: from})
			return sendErr == nil
		})
		return sendErr
	})
	_ = inst.Register("/example.v1.GoGreeterService/BarClientStream", true, false, func(c *module.Call) error {
		var names []string
		for {
			req := &pb.HelloRequest{}
			err := c.Recv(req)
			if errors.Is(err, io.EOF) {
				msg, from := greeter.BarClientStream(names)
				return c.Send(&pb.HelloResponse{Message: msg, From: from})
			}
			if err != nil {
				return err
			}
			names = append(names, req.Name)
		}
	})
	_ = inst.Register("/example.v1.GoGreeterService/BarBidiStream", true, true, func(c *module.Call) error {
		for {
			req := &pb.HelloRequest{}
			err := c.Recv(req)
			if errors.Is(err, io.EOF) {
				return nil
			}
			if err != nil {
				return err
			}
			msg, from := greeter.BarBidiStream(req.Name, req.Language)
			if err := c.Send(&pb.HelloResponse{Message: msg, From: from}); err != nil {
				return err
			}
		}
	})

	log.Println("Go process child: serving SIPC v1 over SYNURANG_IPC...")
	if err := ipc.NewServer(inst).ServeChild(context.Background()); err != nil {
		log.Fatalf("ServeChild failed: %v", err)
	}
}
