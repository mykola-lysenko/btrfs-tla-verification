#!/bin/bash
# Does a rescan paused by quota disable leave FLAG_RESCAN stuck?
# Run inside the guest with one scratch disk at /dev/vda, e.g.
#   bash qemu/box.sh -v ~/qemu-btrfs/build-debug:/work/kernel:ro \
#       -v "$PWD":/repo -v ~/qemu-btrfs/scratch:/scratch --pty -- \
#       vng --run /work/kernel/arch/x86/boot/bzImage --cpus 4 --memory 4G \
#       --force-9p --rw --user root --verbose --disk /scratch/repro.img \
#       -- bash /repo/workloads/qgroup-stuck-rescan/repro.sh
# See findings/2026-12-qgroup-stuck-rescan-flag.md.
set -u
uname -r
mkfs.btrfs -f -n 4096 /dev/vda >/dev/null
mkdir -p /mnt/b && mount /dev/vda /mnt/b
# enough metadata that a rescan takes a while
for d in $(seq 1 20); do mkdir /mnt/b/d$d; for f in $(seq 1 1500); do echo x > /mnt/b/d$d/f$f; done; done
sync
paused=0
for i in $(seq 1 40); do
    btrfs quota enable /mnt/b
    btrfs quota disable /mnt/b
    if dmesg | grep -q 'qgroup scan paused'; then paused=1; echo "iteration $i: worker was paused by disable"; break; fi
done
[ $paused = 1 ] || { echo "never paused a scan; inconclusive"; exit 3; }
dmesg | grep -E 'qgroup scan' | tail -3
echo "--- re-enable"
btrfs quota enable /mnt/b; echo "enable rc=$?"
sleep 5
dmesg | grep -E 'qgroup scan' | tail -2
for n in 1 2 3; do
    btrfs quota rescan /mnt/b; echo "rescan attempt $n rc=$?"
    btrfs quota rescan -s /mnt/b
    sleep 3
done
btrfs quota rescan -w /mnt/b; echo "rescan -w rc=$?"
btrfs qgroup show /mnt/b 2>&1 | head -5
echo "--- control: disable + enable again (no scan running this time)"
btrfs quota disable /mnt/b; btrfs quota enable /mnt/b; sleep 5
btrfs quota rescan -w /mnt/b; echo "rescan -w after second cycle rc=$?"
dmesg | grep -E 'qgroup scan' | tail -4
echo "--- remount"
umount /mnt/b && mount /dev/vda /mnt/b; echo "remount rc=$?"
sleep 5
btrfs quota rescan -s /mnt/b
btrfs quota rescan -w /mnt/b; echo "rescan -w after remount rc=$?"
btrfs qgroup show /mnt/b 2>&1 | head -5
dmesg | grep -E 'qgroup scan|qgroup rescan' | tail -4
umount /mnt/b
