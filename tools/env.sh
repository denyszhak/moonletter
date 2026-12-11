# shellcheck shell=bash
# Sourced by the scripts: where setup.sh puts the pinned toolchain and inputs.
# The scripts that source this file read these variables.
# shellcheck disable=SC2034
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
toolchain="$root/.toolchain"
zig="$toolchain/zig/zig"
wabt="$toolchain/wabt"
node="$toolchain/node/bin/node"
distro="$toolchain/alpine.erofs"
upstream="$toolchain/unkernel-3ef745b"
export ZIG_GLOBAL_CACHE_DIR="$toolchain/zig-cache" ZIG_LOCAL_CACHE_DIR="$toolchain/zig-cache"
# The payload disk's size is fixed when a snapshot is made.
payload_bytes=$((64 * 1024 * 1024))
