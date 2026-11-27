#!/usr/bin/env bash
# Steps 1-6 without stops, then a clean destroy. LOCK_SECONDS is short here. Step 3 runs its automatic version.
set -eu; cd "$(dirname "$0")"
export AUTO=1 LOCK_SECONDS="${LOCK_SECONDS:-30}"
./step1_chain.sh
./step2_lag.sh
./step3_broken.sh
./step4_repoint.sh
./step5_group.sh
./step6_galera.sh
./clean.sh
