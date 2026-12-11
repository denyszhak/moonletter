#!/bin/bash
# build-kernel.sh: compile the wasm2c translation of unkernel.wasm
# (build/w2c/) to native objects (build/obj/), one compiler per file in
# parallel. OPT overrides the optimization flag (default: -O2).
set -euo pipefail
# shellcheck source=tools/env.sh
. "$(dirname "$0")/tools/env.sh"
cd "$root"
# Guard pages bound memory accesses; the generated code never recovers from
# a signal and relies on the host for stack depth, as wasm2c's docs allow.
cflags=(
  "${OPT:--O2}" -fno-strict-aliasing -I"$wabt/include"
  -DWASM_RT_MEMCHECK_GUARD_PAGES=1
  -DWASM_RT_SKIP_SIGNAL_RECOVERY=1
  -DWASM_RT_NONCONFORMING_UNCHECKED_STACK_EXHAUSTION=1
  -w
)
mkdir -p build/obj
pids=()
for source in build/w2c/unkernel_*.c; do
  "$zig" cc "${cflags[@]}" -c "$source" -o "build/obj/$(basename "$source" .c).o" &
  pids+=($!)
done
failed=0
for pid in "${pids[@]}"; do
  wait "$pid" || failed=1
done
if [[ $failed -ne 0 ]]; then
  echo "build-kernel.sh: a kernel object failed to compile" >&2
  exit 1
fi
du -ck build/obj/*.o | awk 'END { printf "%.0f MiB of kernel objects\n", $1 / 1024 }'
