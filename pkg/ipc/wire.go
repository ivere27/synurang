// Package ipc implements the zero-gRPC SIPC v1 multiplexed stream & IPC runtime
// over Unix domain sockets, Windows named pipes, 1:1 child socketpair/pipes, TCP,
// or any net.Conn (including TLS).
package ipc

import (
	"bufio"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"sync"
	"unicode/utf8"

	"github.com/ivere27/synurang/pkg/call"
)

const (
	EnvVarIPC = "SYNURANG_IPC"

	ProtocolVersion     uint16 = 1
	MaxFramePayload            = 16 * 1024 * 1024
	MaxHandshakePayload        = 64 * 1024
	HeaderLen                  = 9
	readChunkSize              = 64 * 1024
	ioBufferSize               = 64 * 1024

	KindHello     byte = 0x01
	KindHelloAck  byte = 0x02
	KindOpen      byte = 0x03
	KindMessage   byte = 0x04
	KindHalfClose byte = 0x05
	KindCancel    byte = 0x06
	KindTerminal  byte = 0x07
	KindGoAway    byte = 0x08

	OpenFlagRequestStream  byte = 1 << 0
	OpenFlagResponseStream byte = 1 << 1
	OpenFlagHasShape       byte = 1 << 2

	GoAwayDrain byte = 0
	GoAwayForce byte = 1
)

var magicBytes = [4]byte{'S', 'I', 'P', 'C'}

var (
	bufioReaderPool = sync.Pool{
		New: func() any { return bufio.NewReaderSize(nil, ioBufferSize) },
	}
	bufioWriterPool = sync.Pool{
		New: func() any { return bufio.NewWriterSize(nil, ioBufferSize) },
	}
)

func acquireBufioReader(r io.Reader) *bufio.Reader {
	br := bufioReaderPool.Get().(*bufio.Reader)
	br.Reset(r)
	return br
}

func releaseBufioReader(br *bufio.Reader) {
	if br == nil {
		return
	}
	br.Reset(nil)
	bufioReaderPool.Put(br)
}

func acquireBufioWriter(w io.Writer) *bufio.Writer {
	bw := bufioWriterPool.Get().(*bufio.Writer)
	bw.Reset(w)
	return bw
}

func releaseBufioWriter(bw *bufio.Writer) {
	if bw == nil {
		return
	}
	bw.Reset(nil)
	bufioWriterPool.Put(bw)
}

type frame struct {
	CallID  uint32
	Kind    byte
	Payload []byte
}

type helloPayload struct {
	Version  uint16
	Flags    uint16
	Metadata call.Metadata
}

type helloAckPayload struct {
	Version  uint16
	Status   byte
	Message  string
	Metadata call.Metadata
}

type openPayload struct {
	RequestStream  bool
	ResponseStream bool
	HasShape       bool
	HasTimeout     bool
	TimeoutMs      uint64
	Path           string
	Metadata       call.Metadata
}

type terminalPayload struct {
	Code     byte
	Details  []byte
	Trailers call.Metadata
}

type goAwayPayload struct {
	Reason  byte
	Message string
}

func clampMaxPayload(n int) int {
	if n < 1024 {
		return 1024
	}
	if n > MaxFramePayload {
		return MaxFramePayload
	}
	return n
}

func appendMetadata(dst []byte, md call.Metadata) ([]byte, error) {
	if len(md) == 0 {
		return dst, nil
	}
	if len(md) > math.MaxUint16 {
		return nil, &call.Error{Code: 3, Message: "metadata entry count exceeds u16"}
	}
	dst = binary.BigEndian.AppendUint16(dst, uint16(len(md)))
	for _, entry := range md {
		if len(entry.Key) > math.MaxUint16 {
			return nil, &call.Error{Code: 3, Message: "metadata key exceeds u16"}
		}
		if uint64(len(entry.Value)) > math.MaxUint32 {
			return nil, &call.Error{Code: 3, Message: "metadata value exceeds u32"}
		}
		dst = binary.BigEndian.AppendUint16(dst, uint16(len(entry.Key)))
		dst = append(dst, entry.Key...)
		dst = binary.BigEndian.AppendUint32(dst, uint32(len(entry.Value)))
		dst = append(dst, entry.Value...)
	}
	return dst, nil
}

func decodeMetadata(buf []byte, pos *int) (call.Metadata, error) {
	if *pos == len(buf) {
		return nil, nil
	}
	if len(buf)-*pos < 2 {
		return nil, &call.Error{Code: 13, Message: "truncated metadata count"}
	}
	count := int(binary.BigEndian.Uint16(buf[*pos : *pos+2]))
	*pos += 2
	out := make(call.Metadata, 0, min(count, 64))
	for i := 0; i < count; i++ {
		if len(buf)-*pos < 2 {
			return nil, &call.Error{Code: 13, Message: "truncated metadata key length"}
		}
		klen := int(binary.BigEndian.Uint16(buf[*pos : *pos+2]))
		*pos += 2
		if len(buf)-*pos < klen+4 {
			return nil, &call.Error{Code: 13, Message: "truncated metadata entry"}
		}
		keyBytes := buf[*pos : *pos+klen]
		if !utf8.Valid(keyBytes) {
			return nil, &call.Error{Code: 13, Message: "invalid UTF-8 in metadata key"}
		}
		key := string(keyBytes)
		*pos += klen
		vlenU64 := uint64(binary.BigEndian.Uint32(buf[*pos : *pos+4]))
		*pos += 4
		if vlenU64 > uint64(len(buf)-*pos) {
			return nil, &call.Error{Code: 13, Message: "truncated metadata value"}
		}
		vlen := int(vlenU64)
		val := append([]byte(nil), buf[*pos:*pos+vlen]...)
		*pos += vlen
		out = append(out, call.MetadataEntry{Key: key, Value: val})
	}
	return out, nil
}

func encodeHello(flags uint16, md call.Metadata) (frame, error) {
	buf := make([]byte, 0, 8)
	buf = append(buf, magicBytes[:]...)
	buf = binary.BigEndian.AppendUint16(buf, ProtocolVersion)
	buf = binary.BigEndian.AppendUint16(buf, flags)
	buf, err := appendMetadata(buf, md)
	if err != nil {
		return frame{}, err
	}
	return frame{CallID: 0, Kind: KindHello, Payload: buf}, nil
}

func decodeHello(buf []byte) (helloPayload, error) {
	if len(buf) < 8 {
		return helloPayload{}, &call.Error{Code: 13, Message: "truncated HELLO frame"}
	}
	if buf[0] != magicBytes[0] || buf[1] != magicBytes[1] || buf[2] != magicBytes[2] || buf[3] != magicBytes[3] {
		return helloPayload{}, &call.Error{Code: 13, Message: "invalid SIPC magic"}
	}
	version := binary.BigEndian.Uint16(buf[4:6])
	flags := binary.BigEndian.Uint16(buf[6:8])
	pos := 8
	md, err := decodeMetadata(buf, &pos)
	if err != nil {
		return helloPayload{}, err
	}
	return helloPayload{Version: version, Flags: flags, Metadata: md}, nil
}

func encodeHelloAck(status byte, message string, md call.Metadata) (frame, error) {
	if len(message) > math.MaxUint16 {
		return frame{}, &call.Error{Code: 3, Message: "HELLO_ACK message exceeds u16"}
	}
	buf := make([]byte, 0, 5+len(message))
	buf = binary.BigEndian.AppendUint16(buf, ProtocolVersion)
	buf = append(buf, status)
	buf = binary.BigEndian.AppendUint16(buf, uint16(len(message)))
	buf = append(buf, message...)
	buf, err := appendMetadata(buf, md)
	if err != nil {
		return frame{}, err
	}
	return frame{CallID: 0, Kind: KindHelloAck, Payload: buf}, nil
}

func decodeHelloAck(buf []byte) (helloAckPayload, error) {
	if len(buf) < 5 {
		return helloAckPayload{}, &call.Error{Code: 13, Message: "truncated HELLO_ACK frame"}
	}
	version := binary.BigEndian.Uint16(buf[0:2])
	status := buf[2]
	mlen := int(binary.BigEndian.Uint16(buf[3:5]))
	if len(buf) < 5+mlen {
		return helloAckPayload{}, &call.Error{Code: 13, Message: "truncated HELLO_ACK message"}
	}
	msgBytes := buf[5 : 5+mlen]
	if !utf8.Valid(msgBytes) {
		return helloAckPayload{}, &call.Error{Code: 13, Message: "invalid UTF-8 in HELLO_ACK message"}
	}
	pos := 5 + mlen
	md, err := decodeMetadata(buf, &pos)
	if err != nil {
		return helloAckPayload{}, err
	}
	return helloAckPayload{Version: version, Status: status, Message: string(msgBytes), Metadata: md}, nil
}

func encodeOpen(callID uint32, p openPayload) (frame, error) {
	if len(p.Path) > math.MaxUint16 {
		return frame{}, &call.Error{Code: 3, Message: "method path exceeds u16"}
	}
	var flags byte
	if p.RequestStream {
		flags |= OpenFlagRequestStream
	}
	if p.ResponseStream {
		flags |= OpenFlagResponseStream
	}
	if p.HasShape {
		flags |= OpenFlagHasShape
	}
	timeoutRaw := uint64(math.MaxUint64)
	if p.HasTimeout {
		timeoutRaw = p.TimeoutMs
	}
	buf := make([]byte, 0, 11+len(p.Path))
	buf = append(buf, flags)
	buf = binary.BigEndian.AppendUint64(buf, timeoutRaw)
	buf = binary.BigEndian.AppendUint16(buf, uint16(len(p.Path)))
	buf = append(buf, p.Path...)
	buf, err := appendMetadata(buf, p.Metadata)
	if err != nil {
		return frame{}, err
	}
	return frame{CallID: callID, Kind: KindOpen, Payload: buf}, nil
}

func decodeOpen(buf []byte) (openPayload, error) {
	if len(buf) < 11 {
		return openPayload{}, &call.Error{Code: 13, Message: "truncated OPEN frame"}
	}
	flags := buf[0]
	timeoutRaw := binary.BigEndian.Uint64(buf[1:9])
	plen := int(binary.BigEndian.Uint16(buf[9:11]))
	if len(buf) < 11+plen {
		return openPayload{}, &call.Error{Code: 13, Message: "truncated OPEN path"}
	}
	pathBytes := buf[11 : 11+plen]
	if !utf8.Valid(pathBytes) {
		return openPayload{}, &call.Error{Code: 13, Message: "invalid UTF-8 in OPEN path"}
	}
	pos := 11 + plen
	md, err := decodeMetadata(buf, &pos)
	if err != nil {
		return openPayload{}, err
	}
	return openPayload{
		RequestStream:  (flags & OpenFlagRequestStream) != 0,
		ResponseStream: (flags & OpenFlagResponseStream) != 0,
		HasShape:       (flags & OpenFlagHasShape) != 0,
		HasTimeout:     timeoutRaw != math.MaxUint64,
		TimeoutMs:      timeoutRaw,
		Path:           string(pathBytes),
		Metadata:       md,
	}, nil
}

func encodeCancel(callID uint32, code int) frame {
	if code < 1 || code > 16 {
		code = 1
	}
	return frame{CallID: callID, Kind: KindCancel, Payload: []byte{byte(code)}}
}

func decodeCancel(buf []byte) int {
	if len(buf) > 0 && buf[0] >= 1 && buf[0] <= 16 {
		return int(buf[0])
	}
	return 1
}

func encodeTerminal(callID uint32, code byte, details []byte, trailers call.Metadata) (frame, error) {
	if uint64(len(details)) > math.MaxUint32 {
		return frame{}, &call.Error{Code: 13, Message: "terminal details exceed u32"}
	}
	buf := make([]byte, 0, 5+len(details))
	buf = append(buf, code)
	buf = binary.BigEndian.AppendUint32(buf, uint32(len(details)))
	buf = append(buf, details...)
	buf, err := appendMetadata(buf, trailers)
	if err != nil {
		return frame{}, err
	}
	return frame{CallID: callID, Kind: KindTerminal, Payload: buf}, nil
}

func decodeTerminal(buf []byte) (terminalPayload, error) {
	if len(buf) < 5 {
		return terminalPayload{}, &call.Error{Code: 13, Message: "truncated TERMINAL frame"}
	}
	code := buf[0]
	dlenU64 := uint64(binary.BigEndian.Uint32(buf[1:5]))
	if dlenU64 > uint64(len(buf)-5) {
		return terminalPayload{}, &call.Error{Code: 13, Message: "truncated TERMINAL details"}
	}
	dlen := int(dlenU64)
	details := append([]byte(nil), buf[5:5+dlen]...)
	pos := 5 + dlen
	trailers, err := decodeMetadata(buf, &pos)
	if err != nil {
		return terminalPayload{}, err
	}
	return terminalPayload{Code: code, Details: details, Trailers: trailers}, nil
}

func encodeGoAway(reason byte, message string) (frame, error) {
	if len(message) > math.MaxUint16 {
		return frame{}, &call.Error{Code: 3, Message: "GOAWAY message exceeds u16"}
	}
	buf := make([]byte, 0, 3+len(message))
	buf = append(buf, reason)
	buf = binary.BigEndian.AppendUint16(buf, uint16(len(message)))
	buf = append(buf, message...)
	return frame{CallID: 0, Kind: KindGoAway, Payload: buf}, nil
}

func decodeGoAway(buf []byte) (goAwayPayload, error) {
	if len(buf) < 3 {
		return goAwayPayload{}, &call.Error{Code: 13, Message: "truncated GOAWAY frame"}
	}
	reason := buf[0]
	mlen := int(binary.BigEndian.Uint16(buf[1:3]))
	if len(buf) < 3+mlen {
		return goAwayPayload{}, &call.Error{Code: 13, Message: "truncated GOAWAY message"}
	}
	msgBytes := buf[3 : 3+mlen]
	if !utf8.Valid(msgBytes) {
		return goAwayPayload{}, &call.Error{Code: 13, Message: "invalid UTF-8 in GOAWAY message"}
	}
	return goAwayPayload{Reason: reason, Message: string(msgBytes)}, nil
}

func writeFrame(w io.Writer, f frame, maxPayload int) error {
	if maxPayload < 0 {
		maxPayload = 0
	} else if maxPayload > MaxFramePayload {
		maxPayload = MaxFramePayload
	}
	if len(f.Payload) > maxPayload {
		return &call.Error{Code: 8, Message: fmt.Sprintf("IPC frame size %d exceeds limit %d", len(f.Payload), maxPayload)}
	}
	var hdr [HeaderLen]byte
	binary.BigEndian.PutUint32(hdr[0:4], uint32(5+len(f.Payload)))
	binary.BigEndian.PutUint32(hdr[4:8], f.CallID)
	hdr[8] = f.Kind
	if _, err := w.Write(hdr[:]); err != nil {
		return &call.Error{Code: 14, Message: "IPC write header: " + err.Error()}
	}
	if len(f.Payload) > 0 {
		if _, err := w.Write(f.Payload); err != nil {
			return &call.Error{Code: 14, Message: "IPC write payload: " + err.Error()}
		}
	}
	return nil
}

// writeFrameBuffered writes a frame into bw for frames <= bw.Size(), or flushes bw and
// issues a vectored net.Buffers (writev) write directly to raw for large payloads.
func writeFrameBuffered(bw *bufio.Writer, raw io.Writer, f frame, maxPayload int) error {
	if maxPayload < 0 {
		maxPayload = 0
	} else if maxPayload > MaxFramePayload {
		maxPayload = MaxFramePayload
	}
	if len(f.Payload) > maxPayload {
		return &call.Error{Code: 8, Message: fmt.Sprintf("IPC frame size %d exceeds limit %d", len(f.Payload), maxPayload)}
	}
	var hdr [HeaderLen]byte
	binary.BigEndian.PutUint32(hdr[0:4], uint32(5+len(f.Payload)))
	binary.BigEndian.PutUint32(hdr[4:8], f.CallID)
	hdr[8] = f.Kind

	frameLen := HeaderLen + len(f.Payload)
	if len(f.Payload) == 0 {
		if _, err := bw.Write(hdr[:]); err != nil {
			return &call.Error{Code: 14, Message: "IPC write header: " + err.Error()}
		}
		return nil
	}
	if frameLen <= bw.Size() {
		if bw.Available() < frameLen {
			if err := bw.Flush(); err != nil {
				return &call.Error{Code: 14, Message: "IPC flush: " + err.Error()}
			}
		}
		if _, err := bw.Write(hdr[:]); err != nil {
			return &call.Error{Code: 14, Message: "IPC write header: " + err.Error()}
		}
		if _, err := bw.Write(f.Payload); err != nil {
			return &call.Error{Code: 14, Message: "IPC write payload: " + err.Error()}
		}
		return nil
	}
	if bw.Buffered() > 0 {
		if err := bw.Flush(); err != nil {
			return &call.Error{Code: 14, Message: "IPC flush: " + err.Error()}
		}
	}
	bufs := net.Buffers{hdr[:], f.Payload}
	if _, err := bufs.WriteTo(raw); err != nil {
		return &call.Error{Code: 14, Message: "IPC write frame: " + err.Error()}
	}
	return nil
}

func readFrame(r io.Reader, maxPayload int) (frame, error) {
	if maxPayload < 0 {
		maxPayload = 0
	} else if maxPayload > MaxFramePayload {
		maxPayload = MaxFramePayload
	}
	var hdr [HeaderLen]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		if errors.Is(err, io.EOF) {
			return frame{}, io.EOF
		}
		return frame{}, &call.Error{Code: 14, Message: "IPC read header: " + err.Error()}
	}
	totalLen := binary.BigEndian.Uint32(hdr[0:4])
	if totalLen < 5 {
		return frame{}, &call.Error{Code: 3, Message: fmt.Sprintf("invalid IPC frame length %d", totalLen)}
	}
	payloadLenU64 := uint64(totalLen - 5)
	if payloadLenU64 > uint64(maxPayload) {
		return frame{}, &call.Error{Code: 8, Message: fmt.Sprintf("IPC frame payload %d exceeds limit %d", payloadLenU64, maxPayload)}
	}
	payloadLen := int(payloadLenU64)
	callID := binary.BigEndian.Uint32(hdr[4:8])
	kind := hdr[8]
	var payload []byte
	if payloadLen > 0 {
		if payloadLen <= readChunkSize {
			payload = make([]byte, payloadLen)
			if _, err := io.ReadFull(r, payload); err != nil {
				return frame{}, &call.Error{Code: 14, Message: "IPC read payload: " + err.Error()}
			}
		} else {
			payload = make([]byte, 0, readChunkSize)
			remaining := payloadLen
			for remaining > 0 {
				step := readChunkSize
				if remaining < step {
					step = remaining
				}
				need := len(payload) + step
				if cap(payload) < need {
					newCap := cap(payload) * 2
					if newCap < need {
						newCap = need
					}
					if newCap > payloadLen {
						newCap = payloadLen
					}
					grown := make([]byte, len(payload), newCap)
					copy(grown, payload)
					payload = grown
				}
				off := len(payload)
				if _, err := io.ReadFull(r, payload[off:off+step]); err != nil {
					return frame{}, &call.Error{Code: 14, Message: "IPC read payload: " + err.Error()}
				}
				payload = payload[:off+step]
				remaining -= step
			}
		}
	}
	return frame{CallID: callID, Kind: kind, Payload: payload}, nil
}
