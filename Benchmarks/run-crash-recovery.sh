#!/usr/bin/env bash

# Repeatedly verifies that every acknowledged batch survives an ungraceful
# process exit while automatic flush and compaction are enabled.

set -euo pipefail

iterations="${1:-10}"
record_count="${2:-20000}"
scratch_path="${MOBILEKV_CRASH_SCRATCH_PATH:-}"
scratch_path_is_temporary=false
run_directory=""

if [[ -z "$scratch_path" ]]; then
  scratch_path="$(mktemp -d "${TMPDIR:-/tmp}/mobilekv-crash-build.XXXXXX")"
  scratch_path_is_temporary=true
fi

# Both default directories are exact paths returned by mktemp. A caller-owned
# scratch path supplied through MOBILEKV_CRASH_SCRATCH_PATH is never removed.
cleanup() {
  if [[ -n "${run_directory:-}" && -d "$run_directory" ]]; then
    rm -rf -- "$run_directory"
  fi
  if [[ "$scratch_path_is_temporary" == true && -d "$scratch_path" ]]; then
    rm -rf -- "$scratch_path"
  fi
}
trap cleanup EXIT

if [[ ! "$iterations" =~ ^[1-9][0-9]*$ ]]; then
  echo "iterations must be a positive integer" >&2
  exit 2
fi

if [[ ! "$record_count" =~ ^[1-9][0-9]*$ ]]; then
  echo "record count must be a positive integer" >&2
  exit 2
fi

benchmark_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_directory="$(cd "$benchmark_directory/.." && pwd)"

swift build \
  --package-path "$project_directory" \
  --configuration release \
  --scratch-path "$scratch_path" \
  --product mobilekv-crash-probe >/dev/null

binary_directory="$(
  swift build \
    --package-path "$project_directory" \
    --configuration release \
    --scratch-path "$scratch_path" \
    --show-bin-path
)"
probe="$binary_directory/mobilekv-crash-probe"

if [[ ! -x "$probe" ]]; then
  echo "crash probe is not executable: $probe" >&2
  exit 1
fi

run_directory="$(mktemp -d "${TMPDIR:-/tmp}/mobilekv-crash-recovery.XXXXXX")"

for ((iteration = 1; iteration <= iterations; iteration += 1)); do
  database_directory="$run_directory/iteration-$iteration"

  set +e
  write_output="$("$probe" write-crash "$database_directory" "$record_count" 2>&1)"
  write_status=$?
  set -e

  if [[ $write_status -ne 86 ]]; then
    echo "iteration $iteration: expected write-crash exit 86, got $write_status" >&2
    echo "$write_output" >&2
    exit 1
  fi

  if [[ "$write_output" != *"acknowledged=$record_count"* ]]; then
    echo "iteration $iteration: write-crash did not acknowledge all records" >&2
    echo "$write_output" >&2
    exit 1
  fi

  verify_output="$("$probe" verify "$database_directory" "$record_count" 2>&1)"
  if [[ "$verify_output" != *"\"verified\":$record_count"* ]]; then
    echo "iteration $iteration: unexpected verification output" >&2
    echo "$verify_output" >&2
    exit 1
  fi

  echo "iteration $iteration/$iterations: recovered $record_count records"
done

echo "crash recovery passed: $iterations iterations x $record_count records"
