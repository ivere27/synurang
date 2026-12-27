//go:build !windows

package ipc

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"syscall"

	"github.com/ivere27/synurang/pkg/call"
)

func dialPipe(_ context.Context, _ string) (net.Conn, error) {
	return nil, &call.Error{Code: 12, Message: "Windows named pipes are only supported on Windows"}
}

func listenPipe(_ string) (net.Listener, string, error) {
	return nil, "", &call.Error{Code: 12, Message: "Windows named pipes are only supported on Windows"}
}

func spawnChildConn(ctx context.Context, cmd *exec.Cmd) (net.Conn, func() error, error) {
	if ctx != nil {
		if err := ctx.Err(); err != nil {
			return nil, nil, ctxCallError(err)
		}
	}
	syscall.ForkLock.RLock()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err == nil {
		syscall.CloseOnExec(fds[0])
		syscall.CloseOnExec(fds[1])
	}
	syscall.ForkLock.RUnlock()
	if err != nil {
		return nil, nil, &call.Error{Code: 14, Message: fmt.Sprintf("socketpair failed: %v", err)}
	}
	parentFile := os.NewFile(uintptr(fds[0]), "synurang_ipc_parent")
	childFile := os.NewFile(uintptr(fds[1]), "synurang_ipc_child")
	defer childFile.Close()

	fdNum := 3 + len(cmd.ExtraFiles)
	cmd.ExtraFiles = append(cmd.ExtraFiles, childFile)
	cmd.Env = append(cmd.Environ(), EnvVarIPC+"=fd:"+strconv.Itoa(fdNum))

	if err := cmd.Start(); err != nil {
		parentFile.Close()
		return nil, nil, &call.Error{Code: 14, Message: fmt.Sprintf("spawn child failed: %v", err)}
	}
	exitCh := make(chan error, 1)
	go func() {
		exitCh <- cmd.Wait()
	}()
	var waitOnce sync.Once
	var waitErr error
	waitFn := func() error {
		waitOnce.Do(func() {
			waitErr = <-exitCh
		})
		return waitErr
	}

	conn, err := net.FileConn(parentFile)
	parentFile.Close()
	if err != nil {
		_ = cmd.Process.Kill()
		_ = waitFn()
		return nil, nil, &call.Error{Code: 14, Message: fmt.Sprintf("FileConn failed: %v", err)}
	}
	return conn, waitFn, nil
}

func openChildConn(ctx context.Context) (net.Conn, error) {
	raw := strings.TrimSpace(os.Getenv(EnvVarIPC))
	if raw == "" {
		return nil, &call.Error{Code: 9, Message: EnvVarIPC + " environment variable not set"}
	}
	fdStr, isFD := strings.CutPrefix(raw, "fd:")
	if !isFD {
		if _, err := strconv.Atoi(raw); err == nil {
			fdStr = raw
			isFD = true
		}
	}
	if isFD {
		fd, err := strconv.Atoi(fdStr)
		if err != nil || fd < 0 {
			return nil, &call.Error{Code: 3, Message: fmt.Sprintf("invalid %s fd %q", EnvVarIPC, raw)}
		}
		file := os.NewFile(uintptr(fd), "synurang_ipc_child")
		if file == nil {
			return nil, &call.Error{Code: 14, Message: fmt.Sprintf("invalid fd %d", fd)}
		}
		defer file.Close()
		conn, err := net.FileConn(file)
		if err != nil {
			return nil, &call.Error{Code: 14, Message: fmt.Sprintf("FileConn fd %d: %v", fd, err)}
		}
		return conn, nil
	}
	return dialEndpoint(ctx, raw)
}

func isTransientAcceptError(err error) bool {
	if err == nil {
		return false
	}
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		return true
	}
	var errno syscall.Errno
	if errors.As(err, &errno) {
		switch errno {
		case syscall.EINTR,
			syscall.EAGAIN,
			syscall.ECONNABORTED,
			syscall.ECONNRESET,
			syscall.EMFILE,
			syscall.ENFILE,
			syscall.ENOBUFS,
			syscall.ENOMEM:
			return true
		}
	}
	return false
}
