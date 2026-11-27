#!/usr/bin/env bash
# STEP 1: build the chain source -> replica1 -> replica2 (GTID based); up-chain ends with the full report.
set -eu; cd "$(dirname "$0")"
./demo.sh up-chain
