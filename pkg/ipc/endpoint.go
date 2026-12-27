package ipc

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ivere27/synurang/pkg/call"
)

type endpointKind int

const (
	endpointUnix endpointKind = iota
	endpointTCP
	endpointPipe
)

type parsedEndpoint struct {
	kind endpointKind
	addr string
}

func parseEndpoint(raw string) (parsedEndpoint, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return parsedEndpoint{}, &call.Error{Code: 3, Message: "IPC endpoint must not be empty"}
	}
	if rest, ok := strings.CutPrefix(trimmed, "unix://"); ok {
		if rest == "" {
			return parsedEndpoint{}, &call.Error{Code: 3, Message: "unix:// endpoint path is empty"}
		}
		return parsedEndpoint{kind: endpointUnix, addr: rest}, nil
	}
	if rest, ok := strings.CutPrefix(trimmed, "tcp://"); ok {
		if rest == "" {
			return parsedEndpoint{}, &call.Error{Code: 3, Message: "tcp:// endpoint address is empty"}
		}
		return parsedEndpoint{kind: endpointTCP, addr: rest}, nil
	}
	if rest, ok := strings.CutPrefix(trimmed, "pipe://"); ok {
		if rest == "" {
			return parsedEndpoint{}, &call.Error{Code: 3, Message: "pipe:// endpoint name is empty"}
		}
		return parsedEndpoint{kind: endpointPipe, addr: rest}, nil
	}
	if strings.Contains(trimmed, "://") {
		return parsedEndpoint{}, &call.Error{Code: 3, Message: fmt.Sprintf("unsupported IPC endpoint scheme in %q", trimmed)}
	}
	if rest, ok := strings.CutPrefix(trimmed, "pipe:"); ok {
		if rest == "" {
			return parsedEndpoint{}, &call.Error{Code: 3, Message: "pipe: endpoint name is empty"}
		}
		return parsedEndpoint{kind: endpointPipe, addr: rest}, nil
	}
	if strings.HasPrefix(trimmed, `\\.\pipe\`) {
		return parsedEndpoint{kind: endpointPipe, addr: trimmed}, nil
	}
	return parsedEndpoint{kind: endpointUnix, addr: trimmed}, nil
}

func dialEndpoint(ctx context.Context, raw string) (net.Conn, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	ep, err := parseEndpoint(raw)
	if err != nil {
		return nil, err
	}
	var d net.Dialer
	switch ep.kind {
	case endpointTCP:
		conn, err := d.DialContext(ctx, "tcp", ep.addr)
		if err != nil {
			if ctxErr := ctx.Err(); ctxErr != nil {
				return nil, ctxCallError(ctxErr)
			}
			return nil, &call.Error{Code: 14, Message: fmt.Sprintf("TCP connect %s: %v", ep.addr, err)}
		}
		if tc, ok := conn.(*net.TCPConn); ok {
			_ = tc.SetNoDelay(true)
		}
		return conn, nil
	case endpointUnix:
		conn, err := d.DialContext(ctx, "unix", ep.addr)
		if err != nil {
			if ctxErr := ctx.Err(); ctxErr != nil {
				return nil, ctxCallError(ctxErr)
			}
			return nil, &call.Error{Code: 14, Message: fmt.Sprintf("Unix connect %s: %v", ep.addr, err)}
		}
		return conn, nil
	case endpointPipe:
		return dialPipe(ctx, ep.addr)
	default:
		return nil, &call.Error{Code: 3, Message: "unsupported endpoint"}
	}
}

// Listen binds a net.Listener on unix://, tcp://, or pipe://.
func Listen(raw string) (net.Listener, string, error) {
	ep, err := parseEndpoint(raw)
	if err != nil {
		return nil, "", err
	}
	switch ep.kind {
	case endpointTCP:
		ln, err := net.Listen("tcp", ep.addr)
		if err != nil {
			return nil, "", &call.Error{Code: 14, Message: fmt.Sprintf("TCP bind %s: %v", ep.addr, err)}
		}
		return ln, "tcp://" + ln.Addr().String(), nil
	case endpointUnix:
		if dir := filepath.Dir(ep.addr); dir != "" && dir != "." {
			if err := os.MkdirAll(dir, 0o700); err != nil {
				return nil, "", &call.Error{Code: 14, Message: fmt.Sprintf("mkdir %s: %v", dir, err)}
			}
		}
		if fi, err := os.Lstat(ep.addr); err == nil {
			if (fi.Mode() & os.ModeSocket) == 0 {
				return nil, "", &call.Error{Code: 9, Message: fmt.Sprintf("path %s exists and is not a unix socket", ep.addr)}
			}
			if probe, dialErr := net.DialTimeout("unix", ep.addr, 200*time.Millisecond); dialErr == nil {
				_ = probe.Close()
				return nil, "", &call.Error{Code: 9, Message: "unix socket already in use"}
			}
			if rmErr := os.Remove(ep.addr); rmErr != nil && !os.IsNotExist(rmErr) {
				return nil, "", &call.Error{Code: 14, Message: fmt.Sprintf("remove stale socket %s: %v", ep.addr, rmErr)}
			}
		} else if !os.IsNotExist(err) {
			return nil, "", &call.Error{Code: 14, Message: fmt.Sprintf("stat %s: %v", ep.addr, err)}
		}
		ln, err := net.Listen("unix", ep.addr)
		if err != nil {
			return nil, "", &call.Error{Code: 14, Message: fmt.Sprintf("Unix bind %s: %v", ep.addr, err)}
		}
		if err := os.Chmod(ep.addr, 0o600); err != nil {
			_ = ln.Close()
			_ = os.Remove(ep.addr)
			return nil, "", &call.Error{Code: 14, Message: fmt.Sprintf("chmod %s: %v", ep.addr, err)}
		}
		return ln, "unix://" + ep.addr, nil
	case endpointPipe:
		return listenPipe(ep.addr)
	default:
		return nil, "", &call.Error{Code: 3, Message: "unsupported endpoint"}
	}
}
