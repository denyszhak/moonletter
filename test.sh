#!/bin/bash
# test.sh [FUZZ_PROGRAMS [FUZZ_SEED]]: the host's unit tests, then kwemu's
# native unit tests with njit built in, both in ReleaseSafe so assertions are
# checked. kwemu's lockstep fuzz runs random instruction soups on njit and on
# the reference interpreter and compares registers, memory and instruction
# counts after every slice. FUZZ_PROGRAMS 0 (default) means kwemu's 300;
# up to 64 programs, each seed is printed. Needs ./setup.sh first.
set -euo pipefail
# shellcheck source=tools/env.sh
. "$(dirname "$0")/tools/env.sh"
cd "$root"
programs=${1:-0}
seed=${2:-0}
if [[ ! $programs =~ ^[0-9]+$ || ! $seed =~ ^[0-9]+$ ]]; then
  echo "usage: test.sh [FUZZ_PROGRAMS [FUZZ_SEED]]" >&2
  exit 2
fi
scratch=$(mktemp -d "${TMPDIR:-/tmp}/moonletter-test.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
options="$scratch/kwemu_options.zig"
sed -e "s/a64_fuzz: u32 = 0;/a64_fuzz: u32 = $programs;/" \
  -e "s/a64_fuzz_seed: u64 = 0;/a64_fuzz_seed: u64 = $seed;/" kwemu/test_options.zig >"$options"
"$zig" test -O ReleaseSafe host/tests.zig
cd kwemu
"$zig" test -O ReleaseSafe -mcpu apple_m1 --dep kw_h --dep kwemu_options -Mroot=src/tests_a64.zig \
  -Mkw_h=kw_h.zig -Mkwemu_options="$options"
