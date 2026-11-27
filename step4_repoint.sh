#!/usr/bin/env bash
# STEP 4 (Test 3): re-point replica2 from replica1 to the source with GTID auto-position.
set -eu; cd "$(dirname "$0")"
./demo.sh test3
