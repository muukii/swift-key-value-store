#!/bin/bash

set -euo pipefail

readonly EXPECTED_LEVELDB_COMMIT="7ee830d02b623e8ffe0b95d59a74db1e58da04c5"

usage() {
  cat <<'USAGE'
Build the common LevelDB/SQLite native benchmark executable.

Usage:
  Benchmarks/build-native-baseline.sh <libleveldb.a> <output-executable> [leveldb-source]

Arguments:
  libleveldb.a      macOS arm64 archive produced by build-leveldb.sh
  output-executable Explicit path of the executable to create
  leveldb-source    Optional pinned LevelDB checkout path
                    (default: <workspace>/work/leveldb)

Example:
  Benchmarks/build-native-baseline.sh \
    .build/baselines/macos/libleveldb.a \
    .build/baselines/native-baseline
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ $# -lt 2 || $# -gt 3 ]]; then
  usage >&2
  exit 64
fi

readonly LEVELDB_LIBRARY="$1"
readonly OUTPUT_EXECUTABLE="$2"
readonly SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
readonly WORKSPACE_DIRECTORY="$(cd "$SCRIPT_DIRECTORY/.." && pwd -P)"
readonly LEVELDB_SOURCE="${3:-$WORKSPACE_DIRECTORY/work/leveldb}"
readonly BENCHMARK_SOURCE="$SCRIPT_DIRECTORY/native-baseline/benchmark.cc"

if [[ ! -f "$LEVELDB_LIBRARY" ]]; then
  echo "LevelDB archive not found: $LEVELDB_LIBRARY" >&2
  exit 66
fi

if ! git -C "$LEVELDB_SOURCE" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "LevelDB checkout not found: $LEVELDB_SOURCE" >&2
  exit 66
fi

readonly ACTUAL_LEVELDB_COMMIT="$(git -C "$LEVELDB_SOURCE" rev-parse HEAD)"
if [[ "$ACTUAL_LEVELDB_COMMIT" != "$EXPECTED_LEVELDB_COMMIT" ]]; then
  echo "Unexpected LevelDB commit." >&2
  echo "  expected: $EXPECTED_LEVELDB_COMMIT" >&2
  echo "  actual:   $ACTUAL_LEVELDB_COMMIT" >&2
  exit 65
fi

readonly OUTPUT_DIRECTORY="$(dirname "$OUTPUT_EXECUTABLE")"
mkdir -p "$OUTPUT_DIRECTORY"

readonly TEMPORARY_BUILD_DIRECTORY="$(mktemp -d "$OUTPUT_DIRECTORY/.native-baseline-build.XXXXXX")"

cleanup() {
  rm -rf -- "$TEMPORARY_BUILD_DIRECTORY"
}
trap cleanup EXIT

readonly SDK_NAME="macosx"
readonly TARGET_TRIPLE="arm64-apple-macos14.0"
readonly SDK_PATH="$(xcrun --sdk "$SDK_NAME" --show-sdk-path)"
readonly CXX_COMPILER="$(xcrun --sdk "$SDK_NAME" --find clang++)"
readonly TEMPORARY_EXECUTABLE="$TEMPORARY_BUILD_DIRECTORY/native-baseline"

"$CXX_COMPILER" \
  -target "$TARGET_TRIPLE" \
  -isysroot "$SDK_PATH" \
  -std=c++17 \
  -O3 \
  -DNDEBUG \
  -I"$LEVELDB_SOURCE/include" \
  "$BENCHMARK_SOURCE" \
  "$LEVELDB_LIBRARY" \
  -lsqlite3 \
  -o "$TEMPORARY_EXECUTABLE"

mv -f "$TEMPORARY_EXECUTABLE" "$OUTPUT_EXECUTABLE"
chmod +x "$OUTPUT_EXECUTABLE"

echo "Built native LevelDB/SQLite baseline"
echo "Output: $OUTPUT_EXECUTABLE"
