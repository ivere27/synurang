//go:build windows

package ipc

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"github.com/ivere27/synurang/pkg/call"
)

var (
	modkernel32                = syscall.NewLazyDLL("kernel32.dll")
	modadvapi32                = syscall.NewLazyDLL("advapi32.dll")
	procCreateNamedPipeW       = modkernel32.NewProc("CreateNamedPipeW")
	procCreateFileW            = modkernel32.NewProc("CreateFileW")
	procConnectNamedPipe       = modkernel32.NewProc("ConnectNamedPipe")
	procDisconnectNamedPipe    = modkernel32.NewProc("DisconnectNamedPipe")
	procReadFile               = modkernel32.NewProc("ReadFile")
	procWriteFile              = modkernel32.NewProc("WriteFile")
	procCreateEventW           = modkernel32.NewProc("CreateEventW")
	procSetEvent               = modkernel32.NewProc("SetEvent")
	procResetEvent             = modkernel32.NewProc("ResetEvent")
	procWaitForSingleObject    = modkernel32.NewProc("WaitForSingleObject")
	procWaitForMultipleObjects = modkernel32.NewProc("WaitForMultipleObjects")
	procGetOverlappedResult    = modkernel32.NewProc("GetOverlappedResult")
	procCancelIoEx             = modkernel32.NewProc("CancelIoEx")
	procLocalFree              = modkernel32.NewProc("LocalFree")

	procConvertStringSecurityDescriptorToSecurityDescW = modadvapi32.NewProc("ConvertStringSecurityDescriptorToSecurityDescriptorW")
)

const (
	pipeAccessDuplex          = 0x00000003
	fileFlagFirstPipeInstance = 0x00080000
	fileFlagOverlapped        = 0x40000000
	securitySQOSPresent       = 0x00100000
	securityAnonymous         = 0x00000000
	pipeTypeByte              = 0x00000000
	pipeReadmodeByte          = 0x00000000
	pipeWait                  = 0x00000000
	pipeRejectRemoteClients   = 0x00000008
	pipeUnlimitedInstances    = 255
	genericRead               = 0x80000000
	genericWrite              = 0x40000000
	openExisting              = 3

	sddlRevision1 = 1

	waitObject0  = 0x00000000
	waitTimeout  = 0x00000102
	waitInfinite = 0xFFFFFFFF

	errorFileNotFound     = syscall.Errno(2)
	errorBrokenPipe       = syscall.Errno(109)
	errorPipeBusy         = syscall.Errno(231)
	errorNoData           = syscall.Errno(232)
	errorPipeNotConnected = syscall.Errno(233)
	errorPipeConnected    = syscall.Errno(535)
	errorOperationAborted = syscall.Errno(995)
	errorIOPending        = syscall.Errno(997)

	wsaEMFILE     = syscall.Errno(10024)
	wsaEConnReset = syscall.Errno(10054)
	wsaENoBufs    = syscall.Errno(10055)
)

type securityAttributes struct {
	length             uint32
	securityDescriptor uintptr
	inheritHandle      uint32
}

func normalizePipeName(name string) (string, error) {
	short := name
	if strings.HasPrefix(short, `\\`) {
		lower := strings.ToLower(short)
		if !strings.HasPrefix(lower, `\\.\pipe\`) {
			return "", &call.Error{Code: 3, Message: fmt.Sprintf("remote or invalid Windows pipe name %q", name)}
		}
		short = short[len(`\\.\pipe\`):]
	}
	if short == "" || strings.Contains(short, `\`) || strings.Contains(short, `/`) || strings.Contains(short, "..") || strings.IndexByte(short, 0) >= 0 {
		return "", &call.Error{Code: 3, Message: fmt.Sprintf("invalid Windows pipe name %q", name)}
	}
	return `\\.\pipe\` + short, nil
}

var (
	ownerPipeSDDLMu sync.Mutex
	ownerPipeSDDL   string
)

func currentProcessOwnerSDDL() (string, error) {
	ownerPipeSDDLMu.Lock()
	if ownerPipeSDDL != "" {
		s := ownerPipeSDDL
		ownerPipeSDDLMu.Unlock()
		return s, nil
	}
	ownerPipeSDDLMu.Unlock()

	tok, err := syscall.OpenCurrentProcessToken()
	if err != nil {
		return "", fmt.Errorf("OpenCurrentProcessToken: %w", err)
	}
	defer tok.Close()

	tu, err := tok.GetTokenUser()
	if err != nil {
		return "", fmt.Errorf("GetTokenUser: %w", err)
	}
	if tu == nil || tu.User.Sid == nil {
		return "", fmt.Errorf("GetTokenUser returned empty SID")
	}
	userSID, err := tu.User.Sid.String()
	if err != nil {
		return "", fmt.Errorf("Sid.String: %w", err)
	}
	if !strings.HasPrefix(userSID, "S-") {
		return "", fmt.Errorf("unexpected user SID format: %q", userSID)
	}
	// Explicit owner + protected DACL: deny Network (NU), allow current token user SID & SYSTEM.
	// Avoids SDDL `OW` (OWNER RIGHTS) which maps to BUILTIN\Administrators under UAC elevation.
	sddl := fmt.Sprintf("O:%sD:P(D;;GA;;;NU)(A;;GA;;;%s)(A;;GA;;;SY)", userSID, userSID)

	ownerPipeSDDLMu.Lock()
	if ownerPipeSDDL == "" {
		ownerPipeSDDL = sddl
	}
	s := ownerPipeSDDL
	ownerPipeSDDLMu.Unlock()
	return s, nil
}

func newOwnerSecurityDescriptor() (uintptr, error) {
	sddl, err := currentProcessOwnerSDDL()
	if err != nil {
		return 0, err
	}
	sddlPtr, err := syscall.UTF16PtrFromString(sddl)
	if err != nil {
		return 0, err
	}
	var sd uintptr
	r, _, callErr := procConvertStringSecurityDescriptorToSecurityDescW.Call(
		uintptr(unsafe.Pointer(sddlPtr)),
		uintptr(sddlRevision1),
		uintptr(unsafe.Pointer(&sd)),
		0,
	)
	runtime.KeepAlive(sddlPtr)
	if r == 0 {
		return 0, callErr
	}
	return sd, nil
}

func cancelPipeIO(h syscall.Handle) {
	if h != 0 && h != syscall.InvalidHandle {
		_, _, _ = procCancelIoEx.Call(uintptr(h), 0)
	}
}

func cancelOverlappedIO(h syscall.Handle, ov *syscall.Overlapped) {
	if h != 0 && h != syscall.InvalidHandle {
		_, _, _ = procCancelIoEx.Call(uintptr(h), uintptr(unsafe.Pointer(ov)))
	}
}

func createEvent() (syscall.Handle, error) {
	h, _, err := procCreateEventW.Call(0, 1, 0, 0)
	if h == 0 {
		return 0, err
	}
	return syscall.Handle(h), nil
}

func createNamedPipe(name string, maxInstances uint32, first bool) (syscall.Handle, error) {
	pName, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return 0, err
	}
	sd, err := newOwnerSecurityDescriptor()
	if err != nil {
		return 0, err
	}
	defer procLocalFree.Call(sd)

	sa := securityAttributes{
		length:             uint32(unsafe.Sizeof(securityAttributes{})),
		securityDescriptor: sd,
	}
	openMode := uint32(pipeAccessDuplex | fileFlagOverlapped)
	if first {
		openMode |= fileFlagFirstPipeInstance
	}
	h, _, err := procCreateNamedPipeW.Call(
		uintptr(unsafe.Pointer(pName)),
		uintptr(openMode),
		uintptr(pipeTypeByte|pipeReadmodeByte|pipeWait|pipeRejectRemoteClients),
		uintptr(maxInstances),
		65536, 65536, 0,
		uintptr(unsafe.Pointer(&sa)),
	)
	runtime.KeepAlive(pName)
	runtime.KeepAlive(&sa)
	if h == uintptr(syscall.InvalidHandle) {
		return 0, err
	}
	return syscall.Handle(h), nil
}

func connectNamedPipeOverlapped(h, ev syscall.Handle, isClosed func() bool) error {
	_, _, _ = procResetEvent.Call(uintptr(ev))
	ov := new(syscall.Overlapped)
	ov.HEvent = ev
	defer runtime.KeepAlive(ov)
	r, _, err := procConnectNamedPipe.Call(uintptr(h), uintptr(unsafe.Pointer(ov)))
	if r != 0 || err == errorPipeConnected {
		return nil
	}
	if err != errorIOPending {
		return err
	}
	if isClosed != nil && isClosed() {
		cancelOverlappedIO(h, ov)
	}
	var n uint32
	gr, _, gerr := procGetOverlappedResult.Call(
		uintptr(h),
		uintptr(unsafe.Pointer(ov)),
		uintptr(unsafe.Pointer(&n)),
		1,
	)
	if gr != 0 || gerr == errorPipeConnected {
		return nil
	}
	return gerr
}

type pipeAddr string

func (a pipeAddr) Network() string { return "pipe" }
func (a pipeAddr) String() string  { return string(a) }

type pipeConn struct {
	handle   syscall.Handle
	name     string
	isServer bool

	readMu  sync.Mutex
	writeMu sync.Mutex

	readEvent  syscall.Handle
	readWake   syscall.Handle
	writeEvent syscall.Handle
	writeWake  syscall.Handle

	mu            sync.Mutex
	closed        bool
	activeIO      int
	closeCond     *sync.Cond
	readDeadline  time.Time
	writeDeadline time.Time
}

func newPipeConn(h syscall.Handle, name string, isServer bool) (*pipeConn, error) {
	readEv, err := createEvent()
	if err != nil {
		_ = syscall.CloseHandle(h)
		return nil, err
	}
	readWake, err := createEvent()
	if err != nil {
		_ = syscall.CloseHandle(readEv)
		_ = syscall.CloseHandle(h)
		return nil, err
	}
	writeEv, err := createEvent()
	if err != nil {
		_ = syscall.CloseHandle(readWake)
		_ = syscall.CloseHandle(readEv)
		_ = syscall.CloseHandle(h)
		return nil, err
	}
	writeWake, err := createEvent()
	if err != nil {
		_ = syscall.CloseHandle(writeEv)
		_ = syscall.CloseHandle(readWake)
		_ = syscall.CloseHandle(readEv)
		_ = syscall.CloseHandle(h)
		return nil, err
	}
	pc := &pipeConn{
		handle:     h,
		name:       name,
		isServer:   isServer,
		readEvent:  readEv,
		readWake:   readWake,
		writeEvent: writeEv,
		writeWake:  writeWake,
	}
	pc.closeCond = sync.NewCond(&pc.mu)
	return pc, nil
}

func (p *pipeConn) beginIO() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return false
	}
	p.activeIO++
	return true
}

func (p *pipeConn) endIO() {
	p.mu.Lock()
	p.activeIO--
	if p.activeIO == 0 {
		p.closeCond.Broadcast()
	}
	p.mu.Unlock()
}

func (p *pipeConn) waitOverlapped(ov *syscall.Overlapped, isRead bool) (uint32, error) {
	wake := p.writeWake
	if isRead {
		wake = p.readWake
	}
	events := [2]syscall.Handle{ov.HEvent, wake}

	cancelAndDrain := func(retErr error) (uint32, error) {
		cancelOverlappedIO(p.handle, ov)
		var n uint32
		gr, _, _ := procGetOverlappedResult.Call(
			uintptr(p.handle),
			uintptr(unsafe.Pointer(ov)),
			uintptr(unsafe.Pointer(&n)),
			1,
		)
		if gr != 0 {
			return n, nil
		}
		return n, retErr
	}

	for {
		p.mu.Lock()
		_, _, _ = procResetEvent.Call(uintptr(wake))
		if p.closed {
			p.mu.Unlock()
			return cancelAndDrain(net.ErrClosed)
		}
		dl := p.writeDeadline
		if isRead {
			dl = p.readDeadline
		}
		waitMs := uint32(waitInfinite)
		if !dl.IsZero() {
			remaining := time.Until(dl)
			if remaining <= 0 {
				p.mu.Unlock()
				return cancelAndDrain(os.ErrDeadlineExceeded)
			}
			ms := (remaining + time.Millisecond - 1) / time.Millisecond
			if ms > 0xFFFFFFFE {
				ms = 0xFFFFFFFE
			}
			waitMs = uint32(ms)
		}
		p.mu.Unlock()

		rc, _, werr := procWaitForMultipleObjects.Call(
			2,
			uintptr(unsafe.Pointer(&events[0])),
			0,
			uintptr(waitMs),
		)
		switch rc {
		case waitObject0:
			var n uint32
			gr, _, gerr := procGetOverlappedResult.Call(
				uintptr(p.handle),
				uintptr(unsafe.Pointer(ov)),
				uintptr(unsafe.Pointer(&n)),
				1,
			)
			if gr != 0 {
				return n, nil
			}
			p.mu.Lock()
			closed := p.closed
			p.mu.Unlock()
			if closed && gerr == errorOperationAborted {
				return n, net.ErrClosed
			}
			return n, gerr
		case waitObject0 + 1, waitTimeout:
			continue
		default:
			return cancelAndDrain(werr)
		}
	}
}

func (p *pipeConn) Read(b []byte) (int, error) {
	p.readMu.Lock()
	defer p.readMu.Unlock()

	if !p.beginIO() {
		return 0, net.ErrClosed
	}
	defer p.endIO()

	p.mu.Lock()
	if !p.readDeadline.IsZero() && !time.Now().Before(p.readDeadline) {
		p.mu.Unlock()
		return 0, os.ErrDeadlineExceeded
	}
	p.mu.Unlock()

	if len(b) == 0 {
		return 0, nil
	}
	readBuf := b
	if len(readBuf) > (1 << 20) {
		readBuf = readBuf[:1<<20]
	}
	_, _, _ = procResetEvent.Call(uintptr(p.readEvent))
	ov := new(syscall.Overlapped)
	ov.HEvent = p.readEvent
	r, _, err := procReadFile.Call(
		uintptr(p.handle),
		uintptr(unsafe.Pointer(&readBuf[0])),
		uintptr(uint32(len(readBuf))),
		0,
		uintptr(unsafe.Pointer(ov)),
	)
	var n uint32
	if r != 0 {
		gr, _, gerr := procGetOverlappedResult.Call(
			uintptr(p.handle),
			uintptr(unsafe.Pointer(ov)),
			uintptr(unsafe.Pointer(&n)),
			1,
		)
		runtime.KeepAlive(b)
		runtime.KeepAlive(ov)
		if gr == 0 {
			if gerr == errorBrokenPipe || gerr == errorNoData || gerr == errorPipeNotConnected {
				return int(n), io.EOF
			}
			return int(n), gerr
		}
		if n == 0 {
			return 0, io.EOF
		}
		return int(n), nil
	}
	if err == errorBrokenPipe || err == errorNoData || err == errorPipeNotConnected {
		runtime.KeepAlive(b)
		runtime.KeepAlive(ov)
		return 0, io.EOF
	}
	if err != errorIOPending {
		runtime.KeepAlive(b)
		runtime.KeepAlive(ov)
		return 0, err
	}
	n, err = p.waitOverlapped(ov, true)
	runtime.KeepAlive(b)
	runtime.KeepAlive(ov)
	if err != nil {
		if err == errorBrokenPipe || err == errorNoData || err == errorPipeNotConnected {
			return int(n), io.EOF
		}
		return int(n), err
	}
	if n == 0 {
		return 0, io.EOF
	}
	return int(n), nil
}

func (p *pipeConn) Write(b []byte) (int, error) {
	p.writeMu.Lock()
	defer p.writeMu.Unlock()

	if !p.beginIO() {
		return 0, net.ErrClosed
	}
	defer p.endIO()

	total := 0
	for total < len(b) {
		p.mu.Lock()
		if p.closed {
			p.mu.Unlock()
			return total, net.ErrClosed
		}
		if !p.writeDeadline.IsZero() && !time.Now().Before(p.writeDeadline) {
			p.mu.Unlock()
			return total, os.ErrDeadlineExceeded
		}
		p.mu.Unlock()

		end := total + (1 << 20)
		if end > len(b) {
			end = len(b)
		}
		chunk := b[total:end]
		_, _, _ = procResetEvent.Call(uintptr(p.writeEvent))
		ov := new(syscall.Overlapped)
		ov.HEvent = p.writeEvent
		r, _, err := procWriteFile.Call(
			uintptr(p.handle),
			uintptr(unsafe.Pointer(&chunk[0])),
			uintptr(uint32(len(chunk))),
			0,
			uintptr(unsafe.Pointer(ov)),
		)
		var n uint32
		if r != 0 {
			gr, _, gerr := procGetOverlappedResult.Call(
				uintptr(p.handle),
				uintptr(unsafe.Pointer(ov)),
				uintptr(unsafe.Pointer(&n)),
				1,
			)
			runtime.KeepAlive(chunk)
			runtime.KeepAlive(b)
			runtime.KeepAlive(ov)
			if gr == 0 {
				return total + int(n), gerr
			}
		} else {
			if err != errorIOPending {
				runtime.KeepAlive(chunk)
				runtime.KeepAlive(b)
				runtime.KeepAlive(ov)
				return total, err
			}
			n, err = p.waitOverlapped(ov, false)
			runtime.KeepAlive(chunk)
			runtime.KeepAlive(b)
			runtime.KeepAlive(ov)
			if err != nil {
				return total + int(n), err
			}
		}
		if n == 0 {
			return total, io.ErrShortWrite
		}
		total += int(n)
	}
	return total, nil
}

func (p *pipeConn) Close() error {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil
	}
	p.closed = true
	cancelPipeIO(p.handle)
	_, _, _ = procSetEvent.Call(uintptr(p.readWake))
	_, _, _ = procSetEvent.Call(uintptr(p.writeWake))
	for p.activeIO > 0 {
		p.closeCond.Wait()
	}
	h := p.handle
	p.handle = 0
	readEv, readWake := p.readEvent, p.readWake
	writeEv, writeWake := p.writeEvent, p.writeWake
	p.readEvent, p.readWake, p.writeEvent, p.writeWake = 0, 0, 0, 0
	p.mu.Unlock()

	if p.isServer && h != 0 && h != syscall.InvalidHandle {
		_, _, _ = procDisconnectNamedPipe.Call(uintptr(h))
	}
	if readEv != 0 {
		_ = syscall.CloseHandle(readEv)
	}
	if readWake != 0 {
		_ = syscall.CloseHandle(readWake)
	}
	if writeEv != 0 {
		_ = syscall.CloseHandle(writeEv)
	}
	if writeWake != 0 {
		_ = syscall.CloseHandle(writeWake)
	}
	if h != 0 && h != syscall.InvalidHandle {
		return syscall.CloseHandle(h)
	}
	return nil
}

func (p *pipeConn) LocalAddr() net.Addr  { return pipeAddr(p.name) }
func (p *pipeConn) RemoteAddr() net.Addr { return pipeAddr(p.name) }

func (p *pipeConn) SetDeadline(t time.Time) error {
	p.mu.Lock()
	p.readDeadline = t
	p.writeDeadline = t
	if !p.closed {
		_, _, _ = procSetEvent.Call(uintptr(p.readWake))
		_, _, _ = procSetEvent.Call(uintptr(p.writeWake))
	}
	p.mu.Unlock()
	return nil
}

func (p *pipeConn) SetReadDeadline(t time.Time) error {
	p.mu.Lock()
	p.readDeadline = t
	if !p.closed {
		_, _, _ = procSetEvent.Call(uintptr(p.readWake))
	}
	p.mu.Unlock()
	return nil
}

func (p *pipeConn) SetWriteDeadline(t time.Time) error {
	p.mu.Lock()
	p.writeDeadline = t
	if !p.closed {
		_, _, _ = procSetEvent.Call(uintptr(p.writeWake))
	}
	p.mu.Unlock()
	return nil
}

func dialPipe(ctx context.Context, name string) (net.Conn, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return nil, ctxCallError(err)
	}
	norm, err := normalizePipeName(name)
	if err != nil {
		return nil, err
	}
	pName, err := syscall.UTF16PtrFromString(norm)
	if err != nil {
		return nil, &call.Error{Code: 3, Message: fmt.Sprintf("invalid pipe name %s: %v", norm, err)}
	}
	deadline := time.Now().Add(500 * time.Millisecond)
	if ctxDL, ok := ctx.Deadline(); ok {
		deadline = ctxDL
	}
	for {
		h, _, err := procCreateFileW.Call(
			uintptr(unsafe.Pointer(pName)),
			uintptr(genericRead|genericWrite),
			0,
			0,
			uintptr(openExisting),
			uintptr(fileFlagOverlapped|securitySQOSPresent|securityAnonymous),
			0,
		)
		runtime.KeepAlive(pName)
		if h != uintptr(syscall.InvalidHandle) {
			pc, perr := newPipeConn(syscall.Handle(h), norm, false)
			if perr != nil {
				return nil, &call.Error{Code: 14, Message: fmt.Sprintf("init pipe %s: %v", norm, perr)}
			}
			return pc, nil
		}
		if err != errorFileNotFound && err != errorPipeBusy {
			return nil, &call.Error{Code: 14, Message: fmt.Sprintf("open pipe %s: %v", norm, err)}
		}
		if ctxErr := ctx.Err(); ctxErr != nil {
			return nil, ctxCallError(ctxErr)
		}
		if !time.Now().Before(deadline) {
			return nil, &call.Error{Code: 14, Message: fmt.Sprintf("open pipe %s: %v", norm, err)}
		}
		sleep := 10 * time.Millisecond
		if rem := time.Until(deadline); rem < sleep {
			if rem <= 0 {
				if ctxErr := ctx.Err(); ctxErr != nil {
					return nil, ctxCallError(ctxErr)
				}
				return nil, &call.Error{Code: 14, Message: fmt.Sprintf("open pipe %s: %v", norm, err)}
			}
			sleep = rem
		}
		timer := time.NewTimer(sleep)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, ctxCallError(ctx.Err())
		case <-timer.C:
		}
	}
}

type pipeListener struct {
	name      string
	mu        sync.Mutex
	closed    bool
	cur       syscall.Handle
	accepting map[syscall.Handle]struct{}
}

func listenPipe(name string) (net.Listener, string, error) {
	norm, err := normalizePipeName(name)
	if err != nil {
		return nil, "", err
	}
	h, err := createNamedPipe(norm, pipeUnlimitedInstances, true)
	if err != nil {
		return nil, "", &call.Error{Code: 14, Message: fmt.Sprintf("CreateNamedPipe %s: %v", norm, err)}
	}
	return &pipeListener{
		name:      norm,
		cur:       h,
		accepting: make(map[syscall.Handle]struct{}),
	}, "pipe://" + norm, nil
}

func (l *pipeListener) isClosed() bool {
	l.mu.Lock()
	closed := l.closed
	l.mu.Unlock()
	return closed
}

func (l *pipeListener) Accept() (net.Conn, error) {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return nil, net.ErrClosed
	}
	h := l.cur
	l.cur = 0
	if h == 0 {
		l.mu.Unlock()
		var err error
		h, err = createNamedPipe(l.name, pipeUnlimitedInstances, false)
		if err != nil {
			return nil, err
		}
		l.mu.Lock()
		if l.closed {
			l.mu.Unlock()
			_ = syscall.CloseHandle(h)
			return nil, net.ErrClosed
		}
	}
	l.accepting[h] = struct{}{}
	l.mu.Unlock()

	ev, err := createEvent()
	if err != nil {
		l.mu.Lock()
		delete(l.accepting, h)
		l.mu.Unlock()
		_ = syscall.CloseHandle(h)
		return nil, err
	}
	err = connectNamedPipeOverlapped(h, ev, l.isClosed)
	_ = syscall.CloseHandle(ev)

	l.mu.Lock()
	delete(l.accepting, h)
	closed := l.closed
	l.mu.Unlock()

	// Replenish the next listening pipe instance BEFORE closing `h` (even on transient
	// ConnectNamedPipe errors) so kernel pipe instance count stays 1 -> 2 -> 1.
	if !closed {
		if next, nerr := createNamedPipe(l.name, pipeUnlimitedInstances, false); nerr == nil {
			l.mu.Lock()
			if !l.closed && l.cur == 0 {
				l.cur = next
			} else {
				_ = syscall.CloseHandle(next)
			}
			l.mu.Unlock()
		}
	}

	if err != nil || closed {
		_ = syscall.CloseHandle(h)
		if closed || err == errorOperationAborted {
			return nil, net.ErrClosed
		}
		return nil, err
	}
	return newPipeConn(h, l.name, true)
}

func (l *pipeListener) Close() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return nil
	}
	l.closed = true
	for h := range l.accepting {
		cancelPipeIO(h)
	}
	if l.cur != 0 {
		_ = syscall.CloseHandle(l.cur)
		l.cur = 0
	}
	return nil
}

func (l *pipeListener) Addr() net.Addr { return pipeAddr(l.name) }

func spawnChildConn(ctx context.Context, cmd *exec.Cmd) (net.Conn, func() error, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return nil, nil, ctxCallError(err)
	}
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		return nil, nil, &call.Error{Code: 13, Message: fmt.Sprintf("crypto/rand failed: %v", err)}
	}
	pipeName := fmt.Sprintf(`\\.\pipe\synurang-ipc-%s`, hex.EncodeToString(b))
	h, err := createNamedPipe(pipeName, 1, true)
	if err != nil {
		return nil, nil, &call.Error{Code: 14, Message: fmt.Sprintf("CreateNamedPipe failed: %v", err)}
	}
	cmd.Env = append(cmd.Environ(), EnvVarIPC+"=pipe:"+pipeName)
	if err := cmd.Start(); err != nil {
		_ = syscall.CloseHandle(h)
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

	ev, err := createEvent()
	if err != nil {
		_ = syscall.CloseHandle(h)
		_ = cmd.Process.Kill()
		_ = waitFn()
		return nil, nil, &call.Error{Code: 14, Message: fmt.Sprintf("CreateEventW failed: %v", err)}
	}

	var cancelled atomic.Bool
	connCh := make(chan error, 1)
	go func() {
		connCh <- connectNamedPipeOverlapped(h, ev, cancelled.Load)
	}()

	select {
	case connErr := <-connCh:
		_ = syscall.CloseHandle(ev)
		if connErr != nil {
			_ = syscall.CloseHandle(h)
			_ = cmd.Process.Kill()
			_ = waitFn()
			return nil, nil, &call.Error{Code: 14, Message: fmt.Sprintf("ConnectNamedPipe: %v", connErr)}
		}
		pc, perr := newPipeConn(h, pipeName, true)
		if perr != nil {
			_ = cmd.Process.Kill()
			_ = waitFn()
			return nil, nil, &call.Error{Code: 14, Message: fmt.Sprintf("init pipe conn: %v", perr)}
		}
		return pc, waitFn, nil
	case earlyErr := <-exitCh:
		// Cache earlyErr inside waitOnce so waitFn() never blocks if ever called.
		waitOnce.Do(func() {
			waitErr = earlyErr
		})
		cancelled.Store(true)
		cancelPipeIO(h)
		<-connCh
		_ = syscall.CloseHandle(ev)
		_ = syscall.CloseHandle(h)
		return nil, nil, &call.Error{Code: 14, Message: fmt.Sprintf("child exited before connecting: %v", earlyErr)}
	case <-ctx.Done():
		cancelled.Store(true)
		cancelPipeIO(h)
		<-connCh
		_ = syscall.CloseHandle(ev)
		_ = syscall.CloseHandle(h)
		_ = cmd.Process.Kill()
		_ = waitFn()
		return nil, nil, ctxCallError(ctx.Err())
	}
}

func openChildConn(ctx context.Context) (net.Conn, error) {
	raw := strings.TrimSpace(os.Getenv(EnvVarIPC))
	if raw == "" {
		return nil, &call.Error{Code: 9, Message: EnvVarIPC + " environment variable not set"}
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
		case errorBrokenPipe,
			errorNoData,
			errorPipeNotConnected,
			errorPipeConnected,
			errorOperationAborted,
			wsaEMFILE,
			wsaEConnReset,
			wsaENoBufs:
			return true
		}
	}
	return false
}
