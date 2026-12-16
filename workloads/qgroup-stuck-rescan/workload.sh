#!/bin/bash
# The stuck-RESCAN-flag reproducer (repro.sh) as a traced workload: the same
# quota sequence on the filesystem the harness mounted, without repro.sh's
# own mkfs, mount and remount. The remount is left out because the qgroup
# model does not cover a mount that reads existing quota state.
#
#   bash qemu/run-vm-trace.sh qgroup-stuck-rescan 60 kprobe
#
# The point of tracing it: a disable that finds the rescan worker mid-scan
# (D_WaitBlocked in the model, "qgroup scan paused" in dmesg).
# See findings/2026-12-qgroup-stuck-rescan-flag.md.
set -u
MNT="${1:?usage: workload.sh <mount> [duration_secs]}"

# enough metadata that a rescan takes a while
for d in $(seq 1 20); do
    mkdir "$MNT/d$d"
    for f in $(seq 1 1500); do echo x > "$MNT/d$d/f$f"; done
done
sync

paused=0
for i in $(seq 1 40); do
    btrfs quota enable "$MNT"
    btrfs quota disable "$MNT"
    if dmesg | grep -q 'qgroup scan paused'; then
        paused=1; echo "[stuck-rescan] iteration $i: worker was paused by disable"; break
    fi
done
[ $paused = 1 ] || { echo "[stuck-rescan] never paused a scan; inconclusive"; exit 3; }

echo "[stuck-rescan] re-enable"
btrfs quota enable "$MNT"; echo "[stuck-rescan] enable rc=$?"
sleep 5
for n in 1 2 3; do
    btrfs quota rescan "$MNT"; echo "[stuck-rescan] rescan attempt $n rc=$?"
    btrfs quota rescan -s "$MNT"
    sleep 3
done
btrfs quota rescan -w "$MNT"; echo "[stuck-rescan] rescan -w rc=$?"
btrfs qgroup show "$MNT" 2>&1 | head -5

echo "[stuck-rescan] control: disable + enable again (no scan running this time)"
btrfs quota disable "$MNT"; btrfs quota enable "$MNT"; sleep 5
btrfs quota rescan -w "$MNT"; echo "[stuck-rescan] rescan -w after second cycle rc=$?"
dmesg | grep -E 'qgroup scan' | tail -4
btrfs quota disable "$MNT"
