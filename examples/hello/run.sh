#!/bin/sh
# Runs in the guest. Everything it prints depends only on the snapshot and
# the seeds: the clock is virtual and the random bytes come from --seed.
echo "kernel $(uname -r), $(nproc) CPU"
echo "date $(date -u '+%Y-%m-%d %H:%M:%S')"
echo "random $(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
for worker in 1 2 3 4; do
  (
    count=0
    while [ "$count" -lt $((worker * 20000)) ]; do count=$((count + 1)); done
    echo "worker $worker counted to $count"
  ) &
done
wait
echo "sum $(seq 1 100000 | awk '{ total += $1 } END { print total }')"
