#!/bin/bash
# snapshot.sh PAYLOAD_DIR OUT: pack PAYLOAD_DIR into OUT.tar (the guest's
# second disk, padded to 64 MiB) and boot Alpine with it to make OUT.snap.
# PAYLOAD_DIR must hold a run.sh; ./run.sh OUT then runs it under ndrun.
set -euo pipefail
# shellcheck source=tools/env.sh
. "$(dirname "$0")/tools/env.sh"
if [[ $# -ne 2 ]]; then
  echo "usage: snapshot.sh PAYLOAD_DIR OUT" >&2
  exit 2
fi
payload_dir=$1
out=$2
if [[ ! -f $payload_dir/run.sh ]]; then
  echo "snapshot.sh: $payload_dir/run.sh is missing" >&2
  exit 1
fi
if [[ ! -x $node || ! -f $distro ]]; then
  echo "snapshot.sh: run ./setup.sh first" >&2
  exit 1
fi
mkdir -p "$(dirname "$out")"
COPYFILE_DISABLE=1 tar --create --file "$out.tar" --directory "$payload_dir" .
if [[ $(stat -f %z "$out.tar") -gt $payload_bytes ]]; then
  echo "snapshot.sh: $payload_dir packs to more than $payload_bytes bytes" >&2
  exit 1
fi
truncate -s "$payload_bytes" "$out.tar"
"$node" "$root/snapshot/make-snapshot.mjs" "$distro" "$out.tar" "$out.snap"
