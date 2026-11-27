#!/usr/bin/env bash
# STEP 3 (Test 2): broken replica. GUIDED: you type every SQL statement in your sessions
# (T1 source, T2 replica1, T3 replica2); the script tells you what and where, then checks the result.
# AUTO=1 (used by run_all.sh) runs the same scenario without you.
set -eu; cd "$(dirname "$0")"
. ./lib_stage.sh
if [ "${AUTO:-0}" = "1" ]; then
  ./demo.sh test2 break-auto
  ./demo.sh test2 fix-auto
  ./demo.sh test2 prevent
  ./demo.sh test2 skip
  exit 0
fi
stage break
stage fix
next "the PREVENTION (super_read_only)"
stage prevent1
stage prevent2
next "the SKIP case (another error, safe to skip)"
stage skip1
stage skip2
stage skip3
