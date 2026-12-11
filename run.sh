#!/bin/bash
# run.sh OUT [NDRUN_OPTION...]: restore OUT.snap with OUT.tar as its payload
# disk, unpack the payload in the guest and run its run.sh, with kwemu native
# and the JIT on. The run report (JSON, with the console and memory digests)
# goes to stderr. Options after OUT go to ndrun: --seed N changes the guest's
# random bytes, --sched-seed N the disk timings; bin/ndrun alone lists them.
set -euo pipefail
# shellcheck source=tools/env.sh
. "$(dirname "$0")/tools/env.sh"
if [[ $# -lt 1 ]]; then
  echo "usage: run.sh OUT [NDRUN_OPTION...]" >&2
  exit 2
fi
out=$1
shift
command="mkdir -p /tmp/payload && sudo tar xf /dev/wdb -C /tmp/payload 2>/dev/null"
command+="; sh /tmp/payload/run.sh"
exec "$root/bin/ndrun" --snap "$out.snap" --distro "$distro" --disk "$out.tar" \
  --kwemu native --jit --cmd "$command" "$@"
