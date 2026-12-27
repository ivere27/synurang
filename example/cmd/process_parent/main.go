// Process mode parent example — spawns a child over zero-gRPC SIPC v1 (pkg/ipc)
// and consumes it using standard generated gRPC stubs via pkg/callgrpc.
package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"time"

	pb "github.com/ivere27/synurang/example/pkg/api"
	"github.com/ivere27/synurang/pkg/callgrpc"
	"github.com/ivere27/synurang/pkg/ipc"
)

func main() {
	childPath := flag.String("child", "", "Path to child process binary")
	flag.Parse()

	if *childPath == "" {
		log.Fatal("Usage: process_parent --child=./path/to/child")
	}

	log.Printf("Starting child process: %s", *childPath)
	cmd := exec.Command(*childPath)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr

	ctx := context.Background()
	proc, err := ipc.Spawn(ctx, cmd)
	if err != nil {
		log.Fatalf("ipc.Spawn failed: %v", err)
	}
	defer proc.Close()

	log.Println("Connected to child process via SIPC v1!")

	// Standard generated gRPC client works unchanged over pkg/ipc via callgrpc.New.
	client := pb.NewGoGreeterServiceClient(callgrpc.New(proc.Client()))

	// 1. Unary RPC
	log.Println("\n=== 1. Unary RPC ===")
	uResp, err := client.Bar(ctx, &pb.HelloRequest{Name: "Parent"})
	if err != nil {
		log.Fatalf("Unary failed: %v", err)
	}
	log.Printf("Unary Response: %s (from=%s)", uResp.Message, uResp.From)

	// 2. Server Streaming
	log.Println("\n=== 2. Server Streaming ===")
	sStream, err := client.BarServerStream(ctx, &pb.HelloRequest{Name: "Streamer"})
	if err != nil {
		log.Fatalf("ServerStream failed: %v", err)
	}
	for {
		msg, err := sStream.Recv()
		if err == io.EOF {
			break
		}
		if err != nil {
			log.Fatalf("Recv failed: %v", err)
		}
		log.Printf("Received: %s", msg.Message)
	}

	// 3. Client Streaming
	log.Println("\n=== 3. Client Streaming ===")
	cStream, err := client.BarClientStream(ctx)
	if err != nil {
		log.Fatalf("ClientStream failed: %v", err)
	}
	for i := 0; i < 3; i++ {
		log.Printf("Sending: Msg %d", i)
		if err := cStream.Send(&pb.HelloRequest{Name: fmt.Sprintf("Msg %d", i)}); err != nil {
			log.Fatalf("Send failed: %v", err)
		}
	}
	cResp, err := cStream.CloseAndRecv()
	if err != nil {
		log.Fatalf("CloseAndRecv failed: %v", err)
	}
	log.Printf("ClientStream Response: %s", cResp.Message)

	// 4. Bidi Streaming
	log.Println("\n=== 4. Bidi Streaming ===")
	bStream, err := client.BarBidiStream(ctx)
	if err != nil {
		log.Fatalf("BidiStream failed: %v", err)
	}

	waitc := make(chan struct{})
	go func() {
		for {
			msg, err := bStream.Recv()
			if err == io.EOF {
				close(waitc)
				return
			}
			if err != nil {
				log.Fatalf("Bidi Recv failed: %v", err)
			}
			log.Printf("Bidi Recv: %s", msg.Message)
		}
	}()

	for i := 0; i < 3; i++ {
		log.Printf("Bidi Send: Ping %d", i)
		if err := bStream.Send(&pb.HelloRequest{Name: fmt.Sprintf("Ping %d", i)}); err != nil {
			log.Fatalf("Bidi Send failed: %v", err)
		}
		time.Sleep(100 * time.Millisecond)
	}
	_ = bStream.CloseSend()
	<-waitc

	log.Println("\nAll RPC examples completed successfully!")
}
