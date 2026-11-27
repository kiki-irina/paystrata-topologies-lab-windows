#!/usr/bin/env bash
# STEP 5 (Test 4): Group Replication + ProxySQL; a DDL without binlog makes members leave (error 1677).
# GUIDED: the script builds the cluster, shows it, opens the terminals (T1 mysql1, T2 mysql2, T3 mysql3 and
# T4 = status monitor); YOU run sql/ddl_without_binlog.sql on the secondaries and watch the cluster break.
# AUTO=1 (used by run_all.sh) runs the same scenario by itself.
set -eu; cd "$(dirname "$0")"
if [ "${AUTO:-0}" = "1" ]; then
  ./demo.sh up-group
  ./demo.sh test4
  exit 0
fi
. ./lib_stage.sh
./demo.sh up-group
./demo.sh terminals group
stage ddl
next "REJOIN the failed nodes with MySQL Shell, as in production (no rebuild)"
stage rejoin
