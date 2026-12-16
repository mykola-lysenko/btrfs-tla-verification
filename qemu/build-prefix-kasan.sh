#!/usr/bin/env bash
# qemu/build-prefix-kasan.sh — build a UAF-hunting kernel for the
# CVE-2025-39759 reproduction: the pre-fix btrfs_free_qgroup_config (freeing
# the qgroup tree WITHOUT qgroup_lock) plus KASAN, so a concurrent rescan
# touching a freed qgroup produces a use-after-free report.
#
# The revert lives in qemu/patches/prefix-revert-cve-2025-39759.patch and is
# applied to a scratch git worktree, so the main checkout is never modified.
#
# Usage:  bash build-prefix-kasan.sh [kernel-git-dir] [ref]
# Output: $ODIR/arch/x86/boot/bzImage
# Env:    ODIR   build output (default ~/qemu-btrfs/build-prefix-kasan)
#         WTREE  scratch worktree (default ~/qemu-btrfs/btrfs-devel-prefix)
set -euo pipefail

KGIT="${1:-$HOME/qemu-btrfs/btrfs-devel}"
REF="${2:-HEAD}"
ODIR="${ODIR:-$HOME/qemu-btrfs/build-prefix-kasan}"
WTREE="${WTREE:-$HOME/qemu-btrfs/btrfs-devel-prefix}"
QEMU_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH="$QEMU_DIR/patches/prefix-revert-cve-2025-39759.patch"

if [[ -d "$WTREE" ]]; then
    git -C "$WTREE" checkout -q --detach "$REF"
    git -C "$WTREE" checkout -q -- .
else
    git -C "$KGIT" worktree add -q --detach "$WTREE" "$REF"
fi
git -C "$WTREE" apply --3way "$PATCH" \
    || { echo "ERROR: $PATCH does not apply to $REF; refresh the patch"; exit 1; }
grep -q 'PRE-FIX REVERT of CVE-2025-39759' "$WTREE/fs/btrfs/qgroup.c"

ODIR="$ODIR" EXTRA_CONFIG="kernel-kasan.config" bash "$QEMU_DIR/build-kernel.sh" "$WTREE"
echo "Pre-fix KASAN kernel: $ODIR/arch/x86/boot/bzImage"
