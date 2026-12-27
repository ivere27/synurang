package synurang_test

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/ivere27/synurang/pkg/synurang"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type resourceSnapshot struct {
	goroutines int
	rssBytes   uint64
	fdCount    int
	hasRSS     bool
	hasFD      bool
}

func isExpectedBruteError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) || errors.Is(err, io.EOF) {
		return true
	}
	if errors.Is(err, synurang.ErrStreamClosed) || errors.Is(err, synurang.ErrPluginClosed) {
		return true
	}

	switch status.Code(err) {
	case codes.Canceled, codes.DeadlineExceeded, codes.Unavailable, codes.Internal, codes.Unknown, codes.Aborted:
		return true
	}

	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "context deadline exceeded") ||
		strings.Contains(msg, "context canceled") ||
		strings.Contains(msg, "deadline exceeded") ||
		strings.Contains(msg, "canceled") ||
		strings.Contains(msg, "stream is closed") ||
		strings.Contains(msg, "plugin is closed") ||
		strings.Contains(msg, "transport is closing") ||
		strings.Contains(msg, "connection closing") ||
		strings.Contains(msg, "stream send failed") ||
		strings.Contains(msg, "empty stream response") ||
		strings.Contains(msg, "malformed header") ||
		strings.Contains(msg, "sendmsg called after closesend") ||
		strings.Contains(msg, "broken pipe") ||
		strings.Contains(msg, "connection refused") ||
		strings.Contains(msg, "protocol error") ||
		strings.Contains(msg, "http2 error") ||
		strings.Contains(msg, "connection reset")
}

func parseBruteDuration(t *testing.T, key string, fallback time.Duration) time.Duration {
	t.Helper()
	raw := os.Getenv(key)
	if raw == "" {
		return fallback
	}
	d, err := time.ParseDuration(raw)
	if err != nil {
		t.Fatalf("invalid %s=%q: %v", key, raw, err)
	}
	if d <= 0 {
		t.Fatalf("%s must be > 0 (got %s)", key, d)
	}
	return d
}

func parseBruteInt(t *testing.T, key string, fallback int) int {
	t.Helper()
	raw := os.Getenv(key)
	if raw == "" {
		return fallback
	}
	v, err := strconv.Atoi(raw)
	if err != nil {
		t.Fatalf("invalid %s=%q: %v", key, raw, err)
	}
	if v <= 0 {
		t.Fatalf("%s must be > 0 (got %d)", key, v)
	}
	return v
}

func stabilizeRuntime() {
	runtime.GC()
	debug.FreeOSMemory()
	time.Sleep(80 * time.Millisecond)
}

func captureResourceSnapshot() resourceSnapshot {
	s := resourceSnapshot{
		goroutines: runtime.NumGoroutine(),
	}

	if fdCount, err := readFDCount(); err == nil {
		s.fdCount = fdCount
		s.hasFD = true
	}
	if rssBytes, err := readRSSBytes(); err == nil {
		s.rssBytes = rssBytes
		s.hasRSS = true
	}
	return s
}

func readFDCount() (int, error) {
	if runtime.GOOS != "linux" {
		return 0, fmt.Errorf("FD count not implemented for %s", runtime.GOOS)
	}
	entries, err := os.ReadDir("/proc/self/fd")
	if err != nil {
		return 0, err
	}
	return len(entries), nil
}

func readRSSBytes() (uint64, error) {
	if runtime.GOOS != "linux" {
		var ms runtime.MemStats
		runtime.ReadMemStats(&ms)
		return ms.Sys, nil
	}
	data, err := os.ReadFile("/proc/self/statm")
	if err != nil {
		return 0, err
	}
	fields := strings.Fields(string(data))
	if len(fields) < 2 {
		return 0, fmt.Errorf("unexpected /proc/self/statm format")
	}
	pages, err := strconv.ParseUint(fields[1], 10, 64)
	if err != nil {
		return 0, err
	}
	return pages * uint64(os.Getpagesize()), nil
}

func assertNoResourceLeaks(t *testing.T, baseline, final resourceSnapshot, maxGDelta, maxFDDelta, maxRSSMBDelta int) {
	t.Helper()

	gDelta := final.goroutines - baseline.goroutines
	if gDelta > maxGDelta {
		t.Fatalf("goroutine leak suspected: baseline=%d final=%d delta=%d allowed=%d", baseline.goroutines, final.goroutines, gDelta, maxGDelta)
	}

	if baseline.hasFD && final.hasFD {
		fdDelta := final.fdCount - baseline.fdCount
		if fdDelta > maxFDDelta {
			t.Fatalf("file-descriptor leak suspected: baseline=%d final=%d delta=%d allowed=%d", baseline.fdCount, final.fdCount, fdDelta, maxFDDelta)
		}
	}

	if baseline.hasRSS && final.hasRSS {
		rssDeltaMB := int((int64(final.rssBytes) - int64(baseline.rssBytes)) / (1024 * 1024))
		if rssDeltaMB > maxRSSMBDelta {
			t.Fatalf("RSS leak suspected: baseline_mb=%d final_mb=%d delta_mb=%d allowed_mb=%d",
				int(baseline.rssBytes/(1024*1024)),
				int(final.rssBytes/(1024*1024)),
				rssDeltaMB,
				maxRSSMBDelta,
			)
		}
	}
}
