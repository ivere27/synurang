//go:build windows

package ipc

import (
	"fmt"
	"os"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestWindowsOwnerPipeSDDLUsesExplicitUserSID(t *testing.T) {
	sddl, err := currentProcessOwnerSDDL()
	if err != nil {
		t.Fatalf("currentProcessOwnerSDDL: %v", err)
	}
	if !strings.HasPrefix(sddl, "O:S-") {
		t.Fatalf("expected explicit owner SID prefix, got %q", sddl)
	}
	if !strings.Contains(sddl, "D:P(D;;GA;;;NU)(A;;GA;;;S-") {
		t.Fatalf("expected protected DACL denying NU and allowing user SID, got %q", sddl)
	}
	if !strings.HasSuffix(sddl, ")(A;;GA;;;SY)") {
		t.Fatalf("expected SYSTEM allow ACE, got %q", sddl)
	}
	if strings.Contains(sddl, ";;;OW)") {
		t.Fatalf("SDDL must not use OWNER RIGHTS (OW): %q", sddl)
	}
}

func TestWindowsPipeListenerKeepsInstanceOnTransientAcceptError(t *testing.T) {
	name := fmt.Sprintf(`\\.\pipe\synurang-go-gap-%d-%d`, os.Getpid(), time.Now().UnixNano())
	ln, _, err := listenPipe(name)
	if err != nil {
		t.Fatalf("listenPipe: %v", err)
	}
	defer ln.Close()

	pl := ln.(*pipeListener)
	// Connect and immediately drop client 1 while server accepts.
	done := make(chan struct{})
	go func() {
		defer close(done)
		if c, err := dialPipe(nil, name); err == nil {
			_ = c.Close()
		}
	}()
	if conn, err := pl.Accept(); err == nil {
		_ = conn.Close()
	}
	<-done

	pl.mu.Lock()
	cur := pl.cur
	pl.mu.Unlock()
	if cur == 0 {
		t.Fatal("pipeListener dropped to 0 listening instances after Accept")
	}

	// Second client must connect immediately without ERROR_FILE_NOT_FOUND.
	c2Ch := make(chan error, 1)
	go func() {
		c2, err := dialPipe(nil, name)
		if err == nil {
			_ = c2.Close()
		}
		c2Ch <- err
	}()
	s2, err := pl.Accept()
	if err != nil {
		t.Fatalf("second Accept failed: %v", err)
	}
	_ = s2.Close()
	if err := <-c2Ch; err != nil {
		t.Fatalf("second client dial failed: %v", err)
	}
}

func TestWindowsTransientAcceptErrorClassification(t *testing.T) {
	for _, err := range []error{
		errorBrokenPipe,
		errorNoData,
		errorPipeNotConnected,
		errorPipeConnected,
		errorOperationAborted,
		wsaEMFILE,
		wsaEConnReset,
		wsaENoBufs,
	} {
		if !isTransientAcceptError(err) {
			t.Fatalf("expected transient accept error for %v", err)
		}
	}
	if isTransientAcceptError(syscall.ERROR_ACCESS_DENIED) {
		t.Fatal("ERROR_ACCESS_DENIED must not be classified as transient")
	}
}
