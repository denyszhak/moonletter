#!/bin/bash
# setup.sh: fetch the pinned toolchain and inputs into .toolchain/ (each
# checked against its SHA-256), then build bin/ndrun. Downloads already in
# .toolchain/downloads are reused when they still match. The translated
# kernel is rebuilt only when build/obj is missing.
set -euo pipefail
# shellcheck source=tools/env.sh
. "$(dirname "$0")/tools/env.sh"
cd "$root"

unkernel_commit=3ef745b6d1bbe3c0af1f96cb0ed5591bf7ea2d56
unkernel_release=v0.3.0-261130-3ef745b
unkernel_wasm_sha256=a0a4efd7c0d321fab7fb1d287659550586fc7aad0cd41c645fe0e3f090ba12ab

step() {
  printf '\n== %s\n' "$*"
}

sha256() {
  shasum -a 256 "$1" | cut -d ' ' -f 1
}

# fetch NAME URL SHA256: download URL to .toolchain/downloads/NAME unless
# that file already has the checksum.
fetch() {
  local url=$2 expected=$3 file="$toolchain/downloads/$1"
  if [[ -f $file && $(sha256 "$file") == "$expected" ]]; then
    echo "have $(basename "$file")"
    return
  fi
  echo "fetch $url"
  curl --fail --location --silent --show-error --retry 3 --output "$file.part" "$url"
  local actual
  actual=$(sha256 "$file.part")
  if [[ $actual != "$expected" ]]; then
    echo "checksum mismatch for $url: expected $expected, got $actual" >&2
    exit 1
  fi
  mv "$file.part" "$file"
}

# unpack ARCHIVE DIRECTORY: extract ARCHIVE's single top folder as DIRECTORY,
# unless DIRECTORY was already unpacked from the same archive.
unpack() {
  local archive=$1 directory=$2 checksum
  checksum=$(sha256 "$archive")
  if [[ -f $directory/.unpacked && $(cat "$directory/.unpacked") == "$checksum" ]]; then
    return
  fi
  rm -rf "$directory"
  mkdir -p "$directory"
  tar -xf "$archive" -C "$directory" --strip-components 1
  echo "$checksum" >"$directory/.unpacked"
}

check_host() {
  if [[ $(uname -sm) != "Darwin arm64" ]]; then
    echo "setup.sh supports macOS on Apple silicon only (this is $(uname -sm))" >&2
    exit 1
  fi
  local tool
  for tool in curl tar shasum patch python3; do
    command -v "$tool" >/dev/null || {
      echo "setup.sh needs $tool on PATH" >&2
      exit 1
    }
  done
}

fetch_all() {
  step "Fetching the pinned toolchain and inputs"
  mkdir -p "$toolchain/downloads"
  fetch zig \
    https://ziglang.org/download/0.16.0/zig-aarch64-macos-0.16.0.tar.xz \
    b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489
  fetch wabt \
    https://github.com/WebAssembly/wabt/releases/download/1.0.42/wabt-1.0.42-macos-arm64.tar.gz \
    3f654779b436c628db3ca4323c51538815f5fbc887a6d5f3bb1c18d36281e240
  fetch node \
    https://nodejs.org/dist/v24.23.0/node-v24.23.0-darwin-arm64.tar.xz \
    4826b81554389e505b393282725544a0dbf3604701d6a1f3701810632200c017
  fetch unkernel-3ef745b \
    "https://github.com/pithings/unkernel/archive/$unkernel_commit.tar.gz" \
    64487a107564a8cd9c9ce4756fade0818bb9fe23595d18c56bd365401ff26e7c
  fetch alpine.erofs \
    "https://github.com/pithings/unkernel/releases/download/$unkernel_release/alpine.erofs" \
    b7f5c84d35dbcb999a8b59e57928fc3411e5f153d7cbf8422dd8efee60da15af
  unpack "$toolchain/downloads/zig" "$toolchain/zig"
  unpack "$toolchain/downloads/wabt" "$toolchain/wabt"
  unpack "$toolchain/downloads/node" "$toolchain/node"
  unpack "$toolchain/downloads/unkernel-3ef745b" "$upstream"
  cp "$toolchain/downloads/alpine.erofs" "$distro"
}

# kwemu/: kwemu's source from unkernel at the pinned commit, with the native
# JIT patch applied, and its C header translated for Zig.
prepare_kwemu() {
  step "Patching kwemu"
  rm -rf kwemu
  mkdir kwemu
  cp -R "$upstream/src" "$upstream/include" "$upstream/build.zig" "$upstream/build.zig.zon" kwemu/
  (cd kwemu && patch --silent -p1 <"$root/patches/kwemu-native-jit.patch")
  "$zig" translate-c kwemu/include/kw_emu.h -target aarch64-macos >kwemu/kw_h.zig
}

# The unkernel npm package carries the unkernel.wasm built from the same
# commit, and the SDK that snapshot/make-snapshot.mjs uses.
install_sdk() {
  step "Installing the unkernel SDK"
  PATH="$toolchain/node/bin:$PATH" npm_config_cache="$toolchain/npm-cache" \
    npm_config_update_notifier=false npm ci --ignore-scripts --no-audit --no-fund
  local wasm=node_modules/unkernel/dist/unkernel.wasm
  if [[ $(sha256 "$wasm") != "$unkernel_wasm_sha256" ]]; then
    echo "$wasm does not match the pinned unkernel.wasm" >&2
    exit 1
  fi
  mkdir -p build
  cp "$wasm" build/unkernel.wasm
}

# The host's kwcpu.zig and stubs.zig come from the translated kernel; they
# are checked in, and must match what this kernel gives.
check_generated() {
  local file
  for file in kwcpu.zig stubs.zig; do
    cmp -s "build/w2c/$file" "host/$file" || {
      echo "host/$file differs from build/w2c/$file: copy it over if the kernel changed" >&2
      exit 1
    }
  done
}

translate_kernel() {
  if [[ -f build/obj/.complete ]]; then
    echo "have build/obj (remove build/ to rebuild the kernel)"
    return
  fi
  step "Translating unkernel.wasm to C (wasm2c)"
  rm -rf build/w2c build/obj
  mkdir -p build/w2c
  "$wabt/bin/wasm2c" build/unkernel.wasm -o build/w2c/unkernel.c --num-outputs 16 -n unkernel
  python3 -I tools/splice.py build/w2c
  python3 -I tools/gen_stubs.py build/w2c/unkernel.h build/w2c/stubs.zig
  check_generated
  step "Compiling the translated kernel (a few minutes)"
  ./build-kernel.sh
  touch build/obj/.complete
}

main() {
  check_host
  fetch_all
  prepare_kwemu
  install_sdk
  translate_kernel
  step "Building kwemu and ndrun"
  ./build-kwemu.sh
  ./build-host.sh
  step "Done: bin/ndrun"
  echo "Next: ./snapshot.sh examples/hello snapshots/hello && ./run.sh snapshots/hello"
}

main
