#!/bin/bash
# make-patch.sh: rewrite patches/kwemu-native-jit.patch from the edited
# kwemu/ against the pinned unkernel source, then check that applying it to
# a fresh copy of that source gives kwemu/'s files exactly.
set -euo pipefail
# shellcheck source=tools/env.sh
. "$(dirname "$0")/tools/env.sh"
cd "$root"
files=(
  src/a64/njit/asm.zig src/a64/njit/njit.zig src/a64/njit/state.zig
  src/a64/tier.zig src/a64/tier_tests.zig src/emu/kwemu.zig src/libkwemu.zig
  kwemu_options.zig test_options.zig
)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/moonletter-patch.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
new="$scratch/kwemu-native-jit.patch"
: >"$new"
for file in "${files[@]}"; do
  old="$upstream/$file"
  label="a/$file"
  if [[ ! -f $old ]]; then
    old=/dev/null
    label=/dev/null
  fi
  # diff exits 1 when the files differ, which is the point here.
  diff -u --label "$label" --label "b/$file" "$old" "kwemu/$file" >>"$new" || [[ $? -eq 1 ]]
done
mkdir "$scratch/check"
cp -R "$upstream/." "$scratch/check/"
(cd "$scratch/check" && patch --silent -p1 <"$new")
for file in "${files[@]}"; do
  cmp -s "$scratch/check/$file" "kwemu/$file" || {
    echo "make-patch.sh: the patch does not reproduce kwemu/$file" >&2
    exit 1
  }
done
cp "$new" patches/kwemu-native-jit.patch
echo "patches/kwemu-native-jit.patch: $(wc -l <"$new" | tr -d ' ') lines, ${#files[@]} files"
