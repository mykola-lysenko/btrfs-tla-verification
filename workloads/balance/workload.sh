#!/bin/bash
# workloads/balance/workload.sh <mount> [duration_secs]
#
# Drives the balance lifecycle for models/trace-validated/balance:
#   bash qemu/run-vm-trace.sh balance 60 kprobe
#
# Phase 1 writes FILL_MB (default 48) of data, so that a data balance takes
# about a second: long enough to pause or cancel while it runs, short enough
# for many rounds. A pause takes effect only between chunks, so its latency
# is the time to relocate one. Phase 2 goes once through every ordinary sequence with
# btrfs-progs. Phase 3 (race.py) repeats the two sequences whose outcome
# depends on timing, with raw ioctls from threads, until the duration is
# used up. A duration of 0 skips phase 3.
set -u
MNT="${1:?usage: workload.sh <mount> [duration_secs]}"
DURATION="${2:-60}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
END=$(( $(date +%s) + DURATION ))
say() { echo "[balance] $*"; }
bal() { btrfs balance "$@" "$MNT" >/dev/null 2>&1; echo "[balance]   balance $* rc=$?"; }
# wait until a balance is running (state visible to "balance status")
running() { for _ in $(seq 1 100); do btrfs balance status "$MNT" 2>/dev/null | grep -q 'is running' && return 0; sleep 0.05; done; return 1; }

say "phase 1: fill"
mkdir -p "$MNT/fill"
dd if=/dev/urandom of="$MNT/fill/data" bs=1M count="${FILL_MB:-48}" status=none
sync

say "phase 2: ordinary sequences"
say "pause and cancel with no balance"
bal pause
bal cancel
say "resume with no balance"
bal resume

say "a short balance that runs to the end"
bal start -dlimit=1

say "start, pause, resume, cancel"
bal start -d & running
bal pause
say "start while paused (refused)"
bal start -dlimit=1
say "pause while paused"
bal pause
bal resume & running
say "start while running (refused)"
bal start -dlimit=1
bal cancel
wait

say "start, pause, cancel the paused balance"
bal start -d & running
bal pause
wait
bal cancel

say "start, cancel while running"
bal start -d & running
bal cancel
wait

if [ "$DURATION" -gt 0 ]; then
    say "phase 3: timing-dependent sequences"
    python3 "$HERE/race.py" "$MNT" "$END"
fi
say "done"
