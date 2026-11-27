#!/usr/bin/env bash
# STEP 2 (Test 1): lock replica1, write on the source, watch the lag travel down the chain.
# LOCK_SECONDS=60 ./step2_lag.sh   shorter lock.   AUTO=1 releases the lock without asking.
set -eu; cd "$(dirname "$0")"
./demo.sh test1
if [ "${AUTO:-0}" = "1" ]; then sleep 5; else
  printf '\nPress Enter to UNLOCK replica1 and watch the catch-up... '; read -r _ </dev/tty || true
fi
./demo.sh unlock
./demo.sh load stop
