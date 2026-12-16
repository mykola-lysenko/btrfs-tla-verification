#!/usr/bin/env bash
# qemu/build-kernel.sh — build an x86_64 btrfs kernel for QEMU tracing runs.
#
# Out-of-tree build (make O=...) inside the rootfs from build-rootfs.sh
# (kernel toolchain + pahole for BTF), so the git source tree stays clean
# and several configs can be built from one checkout.
#
# Usage:
#   bash build-kernel.sh [kernel-src-dir] [make-target...]
#
# Env:
#   ODIR          — build output dir (default ~/qemu-btrfs/build-debug)
#   JOBS          — make parallelism (default: all cores)
#   EXTRA_CONFIG  — extra config fragments in qemu/, space separated
#                   (e.g. "kernel-kasan.config")
set -euo pipefail

KSRC="${1:-$HOME/qemu-btrfs/btrfs-devel}"
shift || true
TARGETS=("${@:-bzImage}")
ODIR="${ODIR:-$HOME/qemu-btrfs/build-debug}"
QEMU_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ -f "$KSRC/Makefile" ]] || { echo "ERROR: no kernel source at $KSRC"; exit 1; }
[[ ! -f "$KSRC/.config" ]] || { echo "ERROR: $KSRC has an in-tree build; run 'make mrproper' there first"; exit 1; }

FRAGS="/work/qemu/kernel.config"
for f in ${EXTRA_CONFIG:-}; do FRAGS+=" /work/qemu/$f"; done

mkdir -p "$ODIR"
bash "$QEMU_DIR/box.sh" \
    -v "$KSRC":/work/kernel \
    -v "$ODIR":/work/out \
    -v "$QEMU_DIR":/work/qemu:ro \
    -w /work/kernel -- bash -c "
set -euxo pipefail
O=/work/out
make O=\$O defconfig
make O=\$O kvm_guest.config
scripts/kconfig/merge_config.sh -O \$O -m \$O/.config $FRAGS
make O=\$O olddefconfig
make O=\$O -j${JOBS:-\$(nproc)} ${TARGETS[*]}
"
echo "Kernel image: $ODIR/arch/x86/boot/bzImage"
