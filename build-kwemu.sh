#!/bin/bash
# build-kwemu.sh: kwemu (kwemu/src/libkwemu.zig, with njit) as a native
# object. OPTIMIZE picks the build mode (default: ReleaseFast). KWEMU_OBJECT
# is the output path (default: build/kwemu.o).
set -euo pipefail
# shellcheck source=tools/env.sh
. "$(dirname "$0")/tools/env.sh"
cd "$root"
object="$root/${KWEMU_OBJECT:-build/kwemu.o}"
mkdir -p "$(dirname "$object")"
cd kwemu
"$zig" build-obj -O "${OPTIMIZE:-ReleaseFast}" -target aarch64-macos -mcpu apple_m1 \
  -fsingle-threaded -fno-stack-protector \
  --dep kw_h --dep kwemu_options -Mroot=src/libkwemu.zig -Mkw_h=kw_h.zig \
  -Mkwemu_options=kwemu_options.zig --name kwemu -femit-bin="$object"
