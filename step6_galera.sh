#!/usr/bin/env bash
# STEP 6 (Test 5): Percona XtraDB Cluster (Galera). Two writers change the same row: one is aborted (error 1213).
# GUIDED: the script builds the cluster and opens the terminals (T1 pxc1, T2 pxc2, T3 pxc3, T4 monitor);
# YOU type the transactions in T1 and T2, the script checks the result.
# AUTO=1 (used by run_all.sh) runs the same scenario by itself.
set -eu; cd "$(dirname "$0")"
if [ "${AUTO:-0}" = "1" ]; then
  ./demo.sh up-galera
  ./demo.sh test5
  exit 0
fi
. ./lib_stage.sh
./demo.sh up-galera
./demo.sh terminals galera
stage wconflict
