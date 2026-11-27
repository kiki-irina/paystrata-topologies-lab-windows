#!/usr/bin/env bash
# Destroy all containers, networks and data of the lab.
set -eu; cd "$(dirname "$0")"
./demo.sh down
