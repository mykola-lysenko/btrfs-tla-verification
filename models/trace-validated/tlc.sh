#!/usr/bin/env bash
# tlc.sh — run a TLA+ tool on the specs in one directory, inside the rootfs
# (qemu/box.sh; the host has no java).
#
# Usage: tlc.sh <specdir> <TLC args...>          model check
#        tlc.sh --sany <specdir> <Module.tla>    parse only
#
# TLC's own exit code is passed through; callers read the verdict from its
# output. State files go to the box's /tmp, never into <specdir>.
#
# Env: TLC_JAR      default ~/qemu-btrfs/tlc/tla2tools.jar
#      TLC_WORKERS  default 4
#      TLC_NICE     niceness, default 10
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TLC_JAR="${TLC_JAR:-$HOME/qemu-btrfs/tlc/tla2tools.jar}"
[[ -f "$TLC_JAR" ]] || { echo "tlc.sh: no $TLC_JAR" >&2; exit 2; }

MAIN=(tlc2.TLC -metadir /tmp/tlc-states -workers "${TLC_WORKERS:-4}")
if [[ "${1:-}" == --sany ]]; then MAIN=(tla2sany.SANY); shift; fi
SPECDIR="$(cd "${1:?usage: tlc.sh [--sany] <specdir> <args...>}" && pwd)"; shift

exec nice -n "${TLC_NICE:-10}" bash "$REPO/qemu/box.sh" \
    -v "$(dirname "$TLC_JAR")":/tlc:ro -v "$SPECDIR":/spec -w /spec -- \
    java -XX:+UseParallelGC -Xss512m -cp /tlc/tla2tools.jar "${MAIN[@]}" "$@"
