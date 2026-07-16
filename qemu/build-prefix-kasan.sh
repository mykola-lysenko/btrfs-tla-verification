#!/usr/bin/env bash
# qemu/build-prefix-kasan.sh — build a UAF-hunting kernel for the
# CVE-2025-39759 reproduction: the pre-fix btrfs_free_qgroup_config (freeing
# the qgroup tree WITHOUT qgroup_lock) plus KASAN, so a concurrent rescan
# touching a freed qgroup produces a use-after-free report.
#
# Out-of-tree build (make O=...) so the fixed in-tree bzImage is left intact.
# The qgroup.c pre-fix revert must already be applied in the shared source
# tree (see the PRE-FIX REVERT marker in fs/btrfs/qgroup.c).
#
# Usage:  bash build-prefix-kasan.sh [kernel-src-dir]
# Output: $ODIR/arch/x86/boot/bzImage  (ODIR defaults below)
set -euo pipefail

KSRC="${1:-$HOME/qemu-btrfs/btrfs-devel-for-next}"
ODIR="${ODIR:-$HOME/qemu-btrfs/build-prefix-kasan}"
QEMU_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${IMAGE:-btrfs-trace:latest}"

grep -q 'PRE-FIX REVERT of CVE-2025-39759' "$KSRC/fs/btrfs/qgroup.c" \
    || { echo "ERROR: pre-fix revert not applied in $KSRC/fs/btrfs/qgroup.c"; exit 1; }

mkdir -p "$ODIR"
docker run --rm \
    -u "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$KSRC":/work/kernel \
    -v "$ODIR":/work/out \
    -v "$QEMU_DIR":/work/qemu:ro \
    -w /work/kernel \
    "$IMAGE" bash -c '
set -euxo pipefail
O=/work/out
make O=$O defconfig
make O=$O kvm_guest.config
scripts/kconfig/merge_config.sh -O $O -m $O/.config \
    /work/qemu/kernel.config /work/qemu/kernel-kasan.config
make O=$O olddefconfig
make O=$O -j$(nproc) bzImage
'
echo "Pre-fix KASAN kernel: $ODIR/arch/x86/boot/bzImage"
