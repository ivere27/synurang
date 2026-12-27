#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="$(mktemp -d /tmp/synurang-cpp-ipc.XXXXXX)"
cleanup() {
  rm -rf "$OUT_DIR"
}
trap cleanup EXIT

cd "$ROOT_DIR"

CXX="${CXX:-g++}"
CC="${CC:-cc}"

SAN_FLAGS=()
if printf 'int main(){return 0;}\n' | "$CXX" -x c++ -std=c++17 -fsanitize=address,undefined - -o "$OUT_DIR/san_probe" >/dev/null 2>&1; then
  SAN_FLAGS=(-fsanitize=address,undefined -fno-omit-frame-pointer)
  echo "==> Using sanitizers: ${SAN_FLAGS[*]}"
else
  echo "==> Sanitizers unavailable; running C++ IPC tests without ASAN/UBSAN"
fi

echo "==> Compiling standalone C++ IPC unit tests..."
"$CXX" -std=c++17 -O1 -g -Wall -Wextra -Werror -pedantic "${SAN_FLAGS[@]}" \
  -I"$ROOT_DIR/include" "$ROOT_DIR/test/cpp/ipc_test.cpp" -pthread -o "$OUT_DIR/ipc_test"

echo "==> Running standalone C++ IPC unit tests..."
if [[ "$(uname -s)" == "Darwin" ]]; then
  ASAN_OPTIONS="${ASAN_OPTIONS:-detect_leaks=0}" \
  UBSAN_OPTIONS="${UBSAN_OPTIONS:-print_stacktrace=1:halt_on_error=1}" \
    "$OUT_DIR/ipc_test"
else
  ASAN_OPTIONS="${ASAN_OPTIONS:-detect_leaks=1}" \
  UBSAN_OPTIONS="${UBSAN_OPTIONS:-print_stacktrace=1:halt_on_error=1}" \
    "$OUT_DIR/ipc_test"
fi

GENERATOR="${SYNURANG_GENERATOR:-$ROOT_DIR/bin/protoc-gen-synurang-ffi}"
if command -v protoc >/dev/null 2>&1 && { [[ -x "$GENERATOR" ]] || command -v cargo >/dev/null 2>&1; }; then
  if [[ ! -x "$GENERATOR" ]]; then
    cargo build --quiet --manifest-path "$ROOT_DIR/cmd/protoc-gen-synurang-ffi/Cargo.toml"
    GEN_TARGET_DIR="$(cargo metadata --manifest-path "$ROOT_DIR/cmd/protoc-gen-synurang-ffi/Cargo.toml" --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
    GENERATOR="$GEN_TARGET_DIR/debug/protoc-gen-synurang-ffi"
  fi
  echo "==> Compiling C++ IPC module-bridge test (c_provider.c)..."
  mkdir -p "$OUT_DIR/c_gen"
  protoc -I"$ROOT_DIR/test/call" --plugin="protoc-gen-synurang-ffi=$GENERATOR" \
    --synurang-ffi_out="lang=c,mode=module:$OUT_DIR/c_gen" conformance.proto
  for src in "$ROOT_DIR/src/c_runtime.c" "$ROOT_DIR/src/call.c" "$ROOT_DIR/src/module_host.c" \
    "$OUT_DIR/c_gen/conformance_lite.c" "$OUT_DIR/c_gen/conformance_ffi.c" \
    "$ROOT_DIR/test/call/c_provider.c"; do
    base="$(basename "$src" .c)"
    "$CC" -std=c11 -O1 -g -fPIC -pthread "${SAN_FLAGS[@]}" \
      -I"$ROOT_DIR/include" -I"$OUT_DIR/c_gen" -c "$src" -o "$OUT_DIR/${base}.o"
  done
  "$CXX" -std=c++17 -O1 -g -Wall -Wextra -Werror -pedantic "${SAN_FLAGS[@]}" \
    -DSYNURANG_TEST_MODULE_BRIDGE \
    -I"$ROOT_DIR/include" "$ROOT_DIR/test/cpp/ipc_test.cpp" \
    "$OUT_DIR/c_runtime.o" "$OUT_DIR/call.o" "$OUT_DIR/module_host.o" \
    "$OUT_DIR/conformance_lite.o" "$OUT_DIR/conformance_ffi.o" "$OUT_DIR/c_provider.o" \
    -pthread -ldl -o "$OUT_DIR/ipc_test_bridge"
  echo "==> Running C++ IPC module-bridge test..."
  if [[ "$(uname -s)" == "Darwin" ]]; then
    ASAN_OPTIONS="${ASAN_OPTIONS:-detect_leaks=0}" \
    UBSAN_OPTIONS="${UBSAN_OPTIONS:-print_stacktrace=1:halt_on_error=1}" \
      "$OUT_DIR/ipc_test_bridge"
  else
    ASAN_OPTIONS="${ASAN_OPTIONS:-detect_leaks=1}" \
    UBSAN_OPTIONS="${UBSAN_OPTIONS:-print_stacktrace=1:halt_on_error=1}" \
      "$OUT_DIR/ipc_test_bridge"
  fi
fi
