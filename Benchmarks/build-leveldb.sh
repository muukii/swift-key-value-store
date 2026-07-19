#!/bin/bash

set -euo pipefail

readonly EXPECTED_LEVELDB_COMMIT="7ee830d02b623e8ffe0b95d59a74db1e58da04c5"

usage() {
  cat <<'USAGE'
Build the pinned LevelDB baseline without CMake.

Usage:
  Benchmarks/build-leveldb.sh <platform> <output-library> [leveldb-source]

Arguments:
  platform        macos, iphonesimulator, or iphoneos
  output-library Explicit path of the libleveldb.a file to create
  leveldb-source  Optional LevelDB checkout path
                  (default: <workspace>/work/leveldb)

Examples:
  Benchmarks/build-leveldb.sh macos .build/baselines/macos/libleveldb.a
  Benchmarks/build-leveldb.sh iphonesimulator .build/baselines/iphonesimulator/libleveldb.a
  Benchmarks/build-leveldb.sh iphoneos .build/baselines/iphoneos/libleveldb.a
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

readonly REQUESTED_PLATFORM="$1"
readonly OUTPUT_LIBRARY="$2"
readonly SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
readonly WORKSPACE_DIRECTORY="$(cd "$SCRIPT_DIRECTORY/.." && pwd -P)"
readonly LEVELDB_SOURCE="${3:-$WORKSPACE_DIRECTORY/work/leveldb}"

case "$REQUESTED_PLATFORM" in
  macos | macOS)
    readonly SDK_NAME="macosx"
    readonly TARGET_TRIPLE="arm64-apple-macos14.0"
    ;;
  iphonesimulator)
    readonly SDK_NAME="iphonesimulator"
    readonly TARGET_TRIPLE="arm64-apple-ios17.0-simulator"
    ;;
  iphoneos)
    readonly SDK_NAME="iphoneos"
    readonly TARGET_TRIPLE="arm64-apple-ios17.0"
    ;;
  *)
    echo "Unsupported platform: $REQUESTED_PLATFORM" >&2
    usage >&2
    exit 64
    ;;
esac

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

readonly OUTPUT_DIRECTORY="$(dirname "$OUTPUT_LIBRARY")"
mkdir -p "$OUTPUT_DIRECTORY"

readonly TEMPORARY_BUILD_DIRECTORY="$(mktemp -d "$OUTPUT_DIRECTORY/.leveldb-build.XXXXXX")"

cleanup() {
  rm -rf -- "$TEMPORARY_BUILD_DIRECTORY"
}
trap cleanup EXIT

readonly SDK_PATH="$(xcrun --sdk "$SDK_NAME" --show-sdk-path)"
readonly CXX_COMPILER="$(xcrun --sdk "$SDK_NAME" --find clang++)"
readonly STATIC_LIBTOOL="$(xcrun --find libtool)"

readonly -a LEVELDB_SOURCES=(
  db/builder.cc
  db/c.cc
  db/db_impl.cc
  db/db_iter.cc
  db/dbformat.cc
  db/dumpfile.cc
  db/filename.cc
  db/log_reader.cc
  db/log_writer.cc
  db/memtable.cc
  db/repair.cc
  db/table_cache.cc
  db/version_edit.cc
  db/version_set.cc
  db/write_batch.cc
  table/block_builder.cc
  table/block.cc
  table/filter_block.cc
  table/format.cc
  table/iterator.cc
  table/merger.cc
  table/table_builder.cc
  table/table.cc
  table/two_level_iterator.cc
  util/arena.cc
  util/bloom.cc
  util/cache.cc
  util/coding.cc
  util/comparator.cc
  util/crc32c.cc
  util/env.cc
  util/env_posix.cc
  util/filter_policy.cc
  util/hash.cc
  util/logging.cc
  util/options.cc
  util/status.cc
  helpers/memenv/memenv.cc
)

readonly -a COMPILER_FLAGS=(
  -target "$TARGET_TRIPLE"
  -isysroot "$SDK_PATH"
  -std=c++17
  -O3
  -DNDEBUG
  -fno-exceptions
  -fno-rtti
  -fPIC
  -DLEVELDB_PLATFORM_POSIX=1
  -DHAVE_FDATASYNC=0
  -DHAVE_FULLFSYNC=1
  -DHAVE_O_CLOEXEC=1
  -DHAVE_CRC32C=0
  -DHAVE_SNAPPY=0
  -DHAVE_ZSTD=0
  -I"$LEVELDB_SOURCE"
  -I"$LEVELDB_SOURCE/include"
)

OBJECT_FILES=()

for source in "${LEVELDB_SOURCES[@]}"; do
  object_name="${source//\//_}"
  object_path="$TEMPORARY_BUILD_DIRECTORY/${object_name%.cc}.o"

  "$CXX_COMPILER" \
    "${COMPILER_FLAGS[@]}" \
    -c "$LEVELDB_SOURCE/$source" \
    -o "$object_path"

  OBJECT_FILES+=("$object_path")
done

temporary_library="$TEMPORARY_BUILD_DIRECTORY/libleveldb.a"
"$STATIC_LIBTOOL" -static -o "$temporary_library" "${OBJECT_FILES[@]}"
mv -f "$temporary_library" "$OUTPUT_LIBRARY"

echo "Built LevelDB $ACTUAL_LEVELDB_COMMIT for $TARGET_TRIPLE"
echo "Output: $OUTPUT_LIBRARY"
