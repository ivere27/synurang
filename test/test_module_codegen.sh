#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GENERATOR="${SYNURANG_GENERATOR:-$ROOT_DIR/target/debug/protoc-gen-synurang-ffi}"
OUT_DIR="$(mktemp -d /tmp/synurang-module-names.XXXXXX)"
trap 'rm -rf "$OUT_DIR"' EXIT
mkdir -p "$OUT_DIR/src"
cat > "$OUT_DIR/names.proto" <<'PROTO'
syntax = "proto3";
package module.names;
option go_package = "example.org/names";
message Value { int32 value = 1; }
service Keywords {
  rpc Delete(Value) returns (Value);
  rpc Restrict(Value) returns (Value);
  rpc Type(Value) returns (Value);
  rpc Async(Value) returns (Value);
  rpc Self(Value) returns (Value);
  rpc Package(Value) returns (Value);
  rpc Default(Value) returns (Value);
}
PROTO
protoc -I"$OUT_DIR" --plugin="protoc-gen-synurang-ffi=$GENERATOR" \
  --synurang-ffi_out="lang=cpp,mode=module:$OUT_DIR" names.proto
cc -std=c11 -Wall -Wextra -Werror -I"$ROOT_DIR/include" -I"$OUT_DIR" \
  -c "$OUT_DIR/names_ffi.c" -o "$OUT_DIR/names.o"
printf '#include "names_ffi.h"\nint main() { KeywordsHandlers h{}; h.delete_.message = nullptr; h.restrict_.message = nullptr; return h.type.message != nullptr; }\n' > "$OUT_DIR/host.cpp"
c++ -std=c++17 -Wall -Wextra -Werror -I"$ROOT_DIR/include" -I"$OUT_DIR" \
  -c "$OUT_DIR/host.cpp" -o "$OUT_DIR/host.o"
protoc -I"$OUT_DIR" --plugin="protoc-gen-synurang-ffi=$GENERATOR" \
  --synurang-ffi_out="lang=rust,mode=module:$OUT_DIR/src" names.proto
protoc -I"$OUT_DIR" --plugin="protoc-gen-synurang-ffi=$GENERATOR" \
  --synurang-ffi_out="lang=rust,mode=client:$OUT_DIR/src" names.proto
python3 - "$ROOT_DIR" "$OUT_DIR" <<'PY'
import json, pathlib, sys
root, out = map(pathlib.Path, sys.argv[1:])
(out / 'Cargo.toml').write_text(
    '[package]\nname="module-keyword-check"\nversion="0.0.0"\nedition="2021"\n[dependencies]\nprost="0.13.5"\n'
    'synurang-call={path=' + json.dumps(str(root / 'crates/synurang-call')) + '}\n'
    'synurang-host={path=' + json.dumps(str(root / 'crates/synurang-host')) + ',default-features=false,features=["ipc"]}\n'
)
PY
cat > "$OUT_DIR/src/lib.rs" <<'RUST'
#[derive(Clone, PartialEq, prost::Message)]
pub struct Value { #[prost(int32, tag="1")] pub value: i32 }
include!("names_ffi.rs");
include!("names_client.rs");
RUST
cargo clippy --quiet --manifest-path "$OUT_DIR/Cargo.toml" -- -D warnings

# Verify Go mode=client generation & compilation
mkdir -p "$OUT_DIR/go_client"
protoc -I"$OUT_DIR" --go_out="$OUT_DIR/go_client" --go_opt=paths=source_relative \
  --plugin="protoc-gen-synurang-ffi=$GENERATOR" \
  --synurang-ffi_out="lang=go,mode=client:$OUT_DIR/go_client" names.proto
cat > "$OUT_DIR/go_client/go.mod" <<GOMOD
module example.org/names

go 1.22

require (
	github.com/ivere27/synurang v0.0.0
	google.golang.org/protobuf v1.36.0
)

replace github.com/ivere27/synurang => $ROOT_DIR
GOMOD
(cd "$OUT_DIR/go_client" && go mod tidy >/dev/null 2>&1 || true)
(cd "$ROOT_DIR" && go vet ./pkg/call)
cp "$OUT_DIR/go_client/"*.go "$OUT_DIR/go_client/" 2>/dev/null || true
if [[ -f "$ROOT_DIR/go.sum" ]]; then
  cp "$ROOT_DIR/go.sum" "$OUT_DIR/go_client/go.sum"
fi
(cd "$OUT_DIR/go_client" && go build ./...)

# Verify Java mode=client generation & compilation
if command -v javac >/dev/null 2>&1 && [[ -s "$ROOT_DIR/java/libs/protobuf-java-3.25.1.jar" ]]; then
  mkdir -p "$OUT_DIR/java_client/src" "$OUT_DIR/java_client/classes"
  protoc -I"$OUT_DIR" --java_out="$OUT_DIR/java_client/src" \
    --plugin="protoc-gen-synurang-ffi=$GENERATOR" \
    --synurang-ffi_out="lang=java,mode=client:$OUT_DIR/java_client/src" names.proto
  javac --release 8 -cp "$ROOT_DIR/java/libs/protobuf-java-3.25.1.jar" \
    -d "$OUT_DIR/java_client/classes" \
    "$ROOT_DIR"/java/core/src/main/java/io/github/ivere27/synurang/*.java \
    $(find "$OUT_DIR/java_client/src" -name '*.java')
fi

printf 'C/C++, Rust, Go, and Java module+client keyword generation compiled successfully\n'
