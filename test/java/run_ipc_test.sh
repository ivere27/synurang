#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="$(mktemp -d /tmp/synurang-java-ipc.XXXXXX)"
cleanup() {
  rm -rf "$OUT_DIR"
}
trap cleanup EXIT

cd "$ROOT_DIR"

if ! compgen -G "$ROOT_DIR/java/libs/grpc-api-*.jar" >/dev/null; then
  echo "==> Downloading grpc-java jars..."
  make download_grpc_jars
fi

if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* || "$(uname -s)" == CYGWIN* ]]; then
  CP_SEP=";"
  JNI_ARGS=()
  if command -v cygpath >/dev/null 2>&1; then
    JAVA_ROOT_DIR="$(cygpath -m "$ROOT_DIR")"
    JAVA_OUT_DIR="$(cygpath -m "$OUT_DIR")"
  else
    JAVA_ROOT_DIR="$ROOT_DIR"
    JAVA_OUT_DIR="$OUT_DIR"
  fi
else
  CP_SEP=":"
  JAVA_ROOT_DIR="$ROOT_DIR"
  JAVA_OUT_DIR="$OUT_DIR"
  JNI_BUILD_DIR="$ROOT_DIR/java/core/src/main/c/build"
  if [[ -n "${SYNURANG_JNI_LIB:-}" ]]; then
    JNI_LIB="$SYNURANG_JNI_LIB"
  else
    if [[ "$(uname -s)" == "Darwin" ]]; then
      JNI_LIB="$JNI_BUILD_DIR/libsynurang_jni.dylib"
    else
      JNI_LIB="$JNI_BUILD_DIR/libsynurang_jni.so"
    fi
    if [[ ! -f "$JNI_LIB" \
       || "$ROOT_DIR/java/core/src/main/c/synurang_jni.c" -nt "$JNI_LIB" \
       || "$ROOT_DIR/java/core/src/main/c/synurang_module_jni.c" -nt "$JNI_LIB" ]]; then
      echo "==> Building JNI native library..."
      mkdir -p "$JNI_BUILD_DIR"
      cmake -S "$ROOT_DIR/java/core/src/main/c" -B "$JNI_BUILD_DIR" -DCMAKE_BUILD_TYPE=Release
      cmake --build "$JNI_BUILD_DIR" -j4
    fi
  fi
  JNI_ARGS=("-Dsynurang.library.path=$JNI_LIB")
fi

mkdir -p "$OUT_DIR/classes"
echo "==> Compiling Java core + grpc + IpcTest (--release 8 -Xlint:all)..."
javac --release 8 -Xlint:all -cp "$JAVA_ROOT_DIR/java/libs/*" -d "$JAVA_OUT_DIR/classes" \
  "$JAVA_ROOT_DIR"/java/core/src/main/java/io/github/ivere27/synurang/*.java \
  "$JAVA_ROOT_DIR"/java/grpc/src/main/java/io/github/ivere27/synurang/*.java \
  "$JAVA_ROOT_DIR/test/java/IpcTest.java"

echo "==> Running Java IPC unit tests..."
java "${JNI_ARGS[@]}" \
  -cp "$JAVA_OUT_DIR/classes${CP_SEP}$JAVA_ROOT_DIR/java/libs/*" \
  IpcTest
