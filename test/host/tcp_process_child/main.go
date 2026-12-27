// Standalone TCP gRPC reference server used by TypeScript grpc_plugin_e2e
// (test/test_typescript_grpc_plugin.sh / test/typescript/grpc_plugin_e2e.ts).
//
// It reads SYNURANG_IPC (defaulting to 127.0.0.1:0) and binds a TCP listener,
// then prints:
//   SYNURANG_PORT:<port>
// so the test harness can connect a standard @grpc/grpc-js client.
package main

import (
	"fmt"
	"net"
	"net/url"
	"os"
	"strings"

	"github.com/ivere27/synurang/example/go/service"
	pb "github.com/ivere27/synurang/example/pkg/api"
	"google.golang.org/grpc"
	"google.golang.org/grpc/health"
	"google.golang.org/grpc/health/grpc_health_v1"
)

func bindAddrFromEnv() string {
	raw := strings.TrimSpace(os.Getenv("SYNURANG_IPC"))
	if raw == "" || strings.EqualFold(raw, "tcp") {
		return "127.0.0.1:0"
	}
	if strings.HasPrefix(strings.ToLower(raw), "tcp://") {
		u, err := url.Parse(raw)
		if err == nil && u.Host != "" {
			return u.Host
		}
	}
	return "127.0.0.1:0"
}

func main() {
	ln, err := net.Listen("tcp", bindAddrFromEnv())
	if err != nil {
		fmt.Fprintf(os.Stderr, "listen failed: %v\n", err)
		os.Exit(1)
	}

	port := ln.Addr().(*net.TCPAddr).Port
	fmt.Printf("SYNURANG_PORT:%d\n", port)

	server := grpc.NewServer()

	hs := health.NewServer()
	hs.SetServingStatus("", grpc_health_v1.HealthCheckResponse_SERVING)
	grpc_health_v1.RegisterHealthServer(server, hs)

	pb.RegisterGoGreeterServiceServer(server, service.NewGreeterServiceServerWithSource("go-process-tcp"))

	if err := server.Serve(ln); err != nil {
		fmt.Fprintf(os.Stderr, "serve failed: %v\n", err)
		os.Exit(1)
	}
}
