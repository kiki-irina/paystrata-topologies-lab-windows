# Sourced by the step scripts: show what to type, wait for Enter, check, repeat until the check passes.
stage() {
  ./demo.sh guide "$1"
  while :; do
    printf '\nRun it, then press Enter in this window (T0) and I will check... '
    read -r _ </dev/tty || return 0
    if ./demo.sh check "$1"; then return 0; fi
    printf '\nNot as expected yet. Do what the message says, then press Enter again.\n'
  done
}
next() { printf '\nPress Enter for the next part: %s ... ' "$1"; read -r _ </dev/tty || true; }
