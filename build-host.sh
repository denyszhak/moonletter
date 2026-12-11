#!/bin/bash
# build-host.sh [NAME] [EXTRA_OBJECT...]: link the Zig host with the kernel
# and kwemu objects into bin/NAME (default: ndrun). OPTIMIZE picks the build
# mode (default: ReleaseFast; ReleaseSafe checks assertions). KWEMU_OBJECT
# picks the kwemu object to link (default: build/kwemu.o).
set -euo pipefail
# shellcheck source=tools/env.sh
. "$(dirname "$0")/tools/env.sh"
cd "$root"
name="${1:-ndrun}"
if [[ $# -gt 0 ]]; then
  shift
fi
mkdir -p bin
"$zig" build-exe host/main.zig build/obj/unkernel_*.o "${KWEMU_OBJECT:-build/kwemu.o}" "$@" \
  -lc -O "${OPTIMIZE:-ReleaseFast}" -fno-error-tracing --name "$name" -femit-bin="bin/$name"
