#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="$(mktemp -d /tmp/synurang-ipc-e2e.XXXXXX)"
PIDS=()
cleanup() {
  for p in "${PIDS[@]:-}"; do
    [[ -n "$p" ]] || continue
    kill "$p" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 "$p" 2>/dev/null || break
      sleep 0.05
    done
    kill -9 "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
  rm -rf "$OUT_DIR"
}
trap cleanup EXIT

cd "$ROOT_DIR"

EXTRA_LANGS=(csharp dart java cpp)
ENABLE_SWIFT=0
if command -v swift >/dev/null 2>&1; then
  ENABLE_SWIFT=1
  EXTRA_LANGS+=(swift)
elif [[ "${SYNURANG_IPC_REQUIRE_SWIFT:-0}" == "1" ]]; then
  echo "ERROR: SYNURANG_IPC_REQUIRE_SWIFT=1 but 'swift' is not installed" >&2
  exit 1
else
  echo "==> Skipping Swift E2E peer ('swift' not found in PATH)"
fi

echo "==> Building protoc-gen-synurang-ffi..."
cargo build --quiet --manifest-path cmd/protoc-gen-synurang-ffi/Cargo.toml
GEN_TARGET_DIR="$(cargo metadata --manifest-path cmd/protoc-gen-synurang-ffi/Cargo.toml --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
export SYNURANG_GENERATOR="$GEN_TARGET_DIR/debug/protoc-gen-synurang-ffi"

echo "==> Generating conformance client code..."
mkdir -p "$OUT_DIR/gen" "$OUT_DIR/gen_csharp" "$OUT_DIR/dart_peer" "$OUT_DIR/gen_java" test/call/pb
protoc -Itest/call --go_out="paths=source_relative:test/call/pb" \
  --plugin="protoc-gen-synurang-ffi=$SYNURANG_GENERATOR" \
  --synurang-ffi_out="lang=go,mode=module:test/call/pb" \
  conformance.proto
protoc -Itest/call --plugin="protoc-gen-synurang-ffi=$SYNURANG_GENERATOR" \
  --synurang-ffi_out="lang=go,mode=client:test/call/pb" \
  conformance.proto
protoc -Itest/call --plugin="protoc-gen-synurang-ffi=$SYNURANG_GENERATOR" \
  --synurang-ffi_out="lang=typescript,mode=client:$OUT_DIR/gen" \
  conformance.proto
protoc -Itest/call --plugin="protoc-gen-synurang-ffi=$SYNURANG_GENERATOR" \
  --synurang-ffi_out="lang=python,mode=client:$OUT_DIR/gen" \
  conformance.proto
protoc -Itest/call --plugin="protoc-gen-synurang-ffi=$SYNURANG_GENERATOR" \
  --synurang-ffi_out="lang=csharp,mode=client:$OUT_DIR/gen_csharp" \
  --csharp_out="$OUT_DIR/gen_csharp" \
  conformance.proto
protoc -Itest/call --plugin="protoc-gen-synurang-ffi=$SYNURANG_GENERATOR" \
  --synurang-ffi_out="lang=dart,mode=client:$OUT_DIR/dart_peer" \
  --dart_out="$OUT_DIR/dart_peer" \
  conformance.proto
protoc -Itest/call --plugin="protoc-gen-synurang-ffi=$SYNURANG_GENERATOR" \
  --synurang-ffi_out="lang=java,mode=client:$OUT_DIR/gen_java" \
  --java_out="$OUT_DIR/gen_java" \
  conformance.proto

npm run --silent --prefix typescript build
"$ROOT_DIR/typescript/node_modules/.bin/tsc" --strict --skipLibCheck --target ES2022 \
  --module NodeNext --moduleResolution NodeNext --outDir "$OUT_DIR/gen" \
  "$OUT_DIR/gen/conformance_lite.ts" "$OUT_DIR/gen/conformance_ffi.ts" "$OUT_DIR/gen/synurang_runtime.ts"
export SYNURANG_IPC_GEN_DIR="$OUT_DIR/gen"

echo "==> Building Rust and Go E2E peers..."
cargo build --quiet --manifest-path test/ipc/rust_peer/Cargo.toml
RUST_TARGET_DIR="$(cargo metadata --manifest-path test/ipc/rust_peer/Cargo.toml --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
RUST_PEER="$RUST_TARGET_DIR/debug/synurang-ipc-e2e"
GO_PEER="$OUT_DIR/go_peer"
go build -tags synurang_call_conformance -o "$GO_PEER" ./test/ipc/go_peer

echo "==> Building C# E2E peer..."
dotnet build --nologo -v quiet -c Release \
  -p:GeneratedDir="$OUT_DIR/gen_csharp" \
  -o "$OUT_DIR/csharp_peer" \
  test/ipc/csharp_peer/CSharpPeer.csproj
CSHARP_PEER="$OUT_DIR/csharp_peer/CSharpPeer"
if [[ ! -x "$CSHARP_PEER" ]]; then
  CSHARP_PEER="dotnet $OUT_DIR/csharp_peer/CSharpPeer.dll"
fi

echo "==> Building Dart E2E peer..."
cp test/ipc/dart_peer.dart "$OUT_DIR/dart_peer/dart_peer.dart"
if [[ ! -f "$ROOT_DIR/.dart_tool/package_config.json" ]]; then
  flutter pub get
fi
DART_PEER="$OUT_DIR/dart_peer_bin"
dart compile exe --packages="$ROOT_DIR/.dart_tool/package_config.json" \
  "$OUT_DIR/dart_peer/dart_peer.dart" -o "$DART_PEER"

echo "==> Building Java E2E peer..."
if ! compgen -G "$ROOT_DIR/java/libs/grpc-api-*.jar" >/dev/null; then
  make download_grpc_jars
fi
PROTOBUF_JAR="$ROOT_DIR/java/libs/protobuf-java-3.25.1.jar"
PROTOBUF_JAR_SHA256="48a8e58a1a8f82eff141a7a388d38dfe77d7a48d5e57c9066ee37f19147e20df"
if [[ ! -s "$PROTOBUF_JAR" ]]; then
  curl -fsSL "https://repo.maven.apache.org/maven2/com/google/protobuf/protobuf-java/3.25.1/protobuf-java-3.25.1.jar" \
    -o "$PROTOBUF_JAR.tmp"
  if command -v sha256sum >/dev/null 2>&1; then
    echo "${PROTOBUF_JAR_SHA256}  ${PROTOBUF_JAR}.tmp" | sha256sum --check --strict >/dev/null
  elif command -v shasum >/dev/null 2>&1; then
    echo "${PROTOBUF_JAR_SHA256}  ${PROTOBUF_JAR}.tmp" | shasum -a 256 --check >/dev/null
  fi
  mv "$PROTOBUF_JAR.tmp" "$PROTOBUF_JAR"
fi
JNI_BUILD_DIR="$ROOT_DIR/java/core/src/main/c/build"
JNI_LIB="${SYNURANG_JNI_LIB:-$JNI_BUILD_DIR/libsynurang_jni.so}"
if [[ ! -f "$JNI_LIB" ]]; then
  if [[ -f "$JNI_BUILD_DIR/libsynurang_jni.dylib" ]]; then
    JNI_LIB="$JNI_BUILD_DIR/libsynurang_jni.dylib"
  else
    mkdir -p "$JNI_BUILD_DIR"
    cmake -S "$ROOT_DIR/java/core/src/main/c" -B "$JNI_BUILD_DIR" -DCMAKE_BUILD_TYPE=Release
    cmake --build "$JNI_BUILD_DIR" -j4
    if [[ -f "$JNI_BUILD_DIR/libsynurang_jni.so" ]]; then
      JNI_LIB="$JNI_BUILD_DIR/libsynurang_jni.so"
    else
      JNI_LIB="$JNI_BUILD_DIR/libsynurang_jni.dylib"
    fi
  fi
fi
JAVA_JARS=("$ROOT_DIR"/java/libs/*.jar)
JAVA_JARS_CP="$(IFS=:; echo "${JAVA_JARS[*]}")"
mkdir -p "$OUT_DIR/java_classes"
javac --release 8 -cp "$JAVA_JARS_CP" -d "$OUT_DIR/java_classes" \
  "$ROOT_DIR"/java/core/src/main/java/io/github/ivere27/synurang/*.java \
  "$ROOT_DIR"/java/grpc/src/main/java/io/github/ivere27/synurang/*.java \
  "$OUT_DIR/gen_java/CallsClient.java" \
  "$OUT_DIR/gen_java/synurang/test/Conformance.java" \
  "$ROOT_DIR/test/ipc/java_peer/JavaPeer.java"
JAVA_CP="$OUT_DIR/java_classes:$JAVA_JARS_CP"

echo "==> Building C++ E2E peer..."
CPP_PEER="$OUT_DIR/cpp_peer"
CXX="${CXX:-g++}"
"$CXX" -std=c++17 -O2 -Wall -Wextra -Werror -pedantic \
  -I"$ROOT_DIR/include" "$ROOT_DIR/test/ipc/cpp_peer.cpp" -pthread -o "$CPP_PEER"

run_peer() {
  local lang="$1"
  shift
  case "$lang" in
    rust)   "$RUST_PEER" "$@" ;;
    go)     "$GO_PEER" "$@" ;;
    ts)     node "$ROOT_DIR/test/ipc/ts_peer.mjs" "$@" ;;
    py)     python3 "$ROOT_DIR/test/ipc/py_peer.py" "$@" ;;
    csharp)
      if [[ -x "$CSHARP_PEER" ]]; then
        "$CSHARP_PEER" "$@"
      else
        dotnet "$OUT_DIR/csharp_peer/CSharpPeer.dll" "$@"
      fi
      ;;
    dart)   "$DART_PEER" "$@" ;;
    java)   java "-Dsynurang.library.path=$JNI_LIB" -cp "$JAVA_CP" JavaPeer "$@" ;;
    cpp)    "$CPP_PEER" "$@" ;;
    swift)  "$SWIFT_PEER" "$@" ;;
    *)      echo "Unknown peer: $lang" >&2; return 2 ;;
  esac
}

peer_argv() {
  local lang="$1"
  PEER_ARGV=()
  case "$lang" in
    rust)   PEER_ARGV=("$RUST_PEER") ;;
    go)     PEER_ARGV=("$GO_PEER") ;;
    ts)     PEER_ARGV=(node "$ROOT_DIR/test/ipc/ts_peer.mjs") ;;
    py)     PEER_ARGV=(python3 "$ROOT_DIR/test/ipc/py_peer.py") ;;
    csharp)
      if [[ -x "$CSHARP_PEER" ]]; then
        PEER_ARGV=("$CSHARP_PEER")
      else
        PEER_ARGV=(dotnet "$OUT_DIR/csharp_peer/CSharpPeer.dll")
      fi
      ;;
    dart)   PEER_ARGV=("$DART_PEER") ;;
    java)   PEER_ARGV=(java "-Dsynurang.library.path=$JNI_LIB" -cp "$JAVA_CP" JavaPeer) ;;
    cpp)    PEER_ARGV=("$CPP_PEER") ;;
    swift)  PEER_ARGV=("$SWIFT_PEER") ;;
    *)      echo "Unknown peer: $lang" >&2; return 2 ;;
  esac
}

if [[ "$ENABLE_SWIFT" == "1" ]]; then
  echo "==> Building Swift E2E peer..."
  mkdir -p "$OUT_DIR/swift_peer/Sources"
  cp test/ipc/swift_peer/Package.swift "$OUT_DIR/swift_peer/Package.swift"
  cp test/ipc/swift_peer/Sources/SwiftPeer.swift "$OUT_DIR/swift_peer/Sources/SwiftPeer.swift"
  protoc -Itest/call --plugin="protoc-gen-synurang-ffi=$SYNURANG_GENERATOR" \
    --synurang-ffi_out="lang=swift,mode=client:$OUT_DIR/swift_peer/Sources" \
    conformance.proto
  SYNURANG_SWIFT_PACKAGE="$ROOT_DIR/swift" \
    swift build --package-path "$OUT_DIR/swift_peer" -c debug
  SWIFT_BIN_DIR="$(SYNURANG_SWIFT_PACKAGE="$ROOT_DIR/swift" swift build --package-path "$OUT_DIR/swift_peer" -c debug --show-bin-path)"
  SWIFT_PEER="$SWIFT_BIN_DIR/SwiftPeer"
fi

CORE_LANGS=(rust go ts py)
REFS=(rust go)
ALL_SERVERS=(rust go ts py "${EXTRA_LANGS[@]}")

clients_for_server() {
  local srv="$1"
  if [[ "${E2E_FULL_MATRIX:-0}" == "1" ]]; then
    echo "${ALL_SERVERS[*]}"
  elif [[ "$srv" == "rust" || "$srv" == "go" ]]; then
    echo "${CORE_LANGS[*]} ${EXTRA_LANGS[*]}"
  elif [[ "$srv" == "ts" || "$srv" == "py" ]]; then
    echo "${CORE_LANGS[*]}"
  else
    echo "${REFS[*]} $srv"
  fi
}

wait_ready() {
  local logfile="$1"
  local pid="$2"
  for _ in $(seq 1 200); do
    if grep -q '^READY:' "$logfile" 2>/dev/null; then
      grep -m1 '^READY:' "$logfile" | sed 's/^READY://'
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "Server exited before becoming ready; log:" >&2
      cat "$logfile" >&2
      return 1
    fi
    sleep 0.05
  done
  echo "Server failed to become ready; log:" >&2
  cat "$logfile" >&2
  return 1
}

stop_server() {
  local pid="$1"
  kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 100); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.05
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -9 "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  local next_pids=()
  local p
  for p in "${PIDS[@]:-}"; do
    [[ "$p" != "$pid" && -n "$p" ]] && next_pids+=("$p")
  done
  PIDS=("${next_pids[@]}")
}

PAIRS=0

echo "==> Running N:1 Unix Domain Socket matrix (core 4x4 + star topology)..."
for srv in "${ALL_SERVERS[@]}"; do
  sock="$OUT_DIR/${srv}.sock"
  log="$OUT_DIR/${srv}_uds.log"
  run_peer "$srv" --listen "unix://$sock" >"$log" 2>&1 &
  pid=$!
  PIDS+=("$pid")
  ep="$(wait_ready "$log" "$pid")"
  for cli in $(clients_for_server "$srv"); do
    run_peer "$cli" --connect "$ep"
    printf '  [UDS] %-6s client -> %-6s server : OK\n' "$cli" "$srv"
    PAIRS=$((PAIRS + 1))
  done
  stop_server "$pid"
done

echo "==> Running N:1 TCP Network matrix (core 4x4 + star topology)..."
for srv in "${ALL_SERVERS[@]}"; do
  log="$OUT_DIR/${srv}_tcp.log"
  run_peer "$srv" --listen "tcp://127.0.0.1:0" >"$log" 2>&1 &
  pid=$!
  PIDS+=("$pid")
  ep="$(wait_ready "$log" "$pid")"
  for cli in $(clients_for_server "$srv"); do
    run_peer "$cli" --connect "$ep"
    printf '  [TCP] %-6s client -> %-6s server : OK\n' "$cli" "$srv"
    PAIRS=$((PAIRS + 1))
  done
  stop_server "$pid"
done

echo "==> Running 1:1 Spawn (socketpair) matrix (core 4x4 + star topology)..."
for child in "${ALL_SERVERS[@]}"; do
  peer_argv "$child"
  child_argv=("${PEER_ARGV[@]}")
  for parent in $(clients_for_server "$child"); do
    run_peer "$parent" --spawn "${child_argv[@]}" --child
    printf '  [SPAWN] %-6s parent -> %-6s child : OK\n' "$parent" "$child"
    PAIRS=$((PAIRS + 1))
  done
done

echo "==> All $PAIRS cross-language IPC E2E combinations passed!"
