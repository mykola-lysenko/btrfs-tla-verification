#!/usr/bin/env bash
# qemu/build-rootfs.sh — build the Ubuntu 26.04 userspace the pipeline runs
# in, as a plain directory, without root and without docker.
#
# The directory serves the same purposes the btrfs-trace docker image did
# (qemu/Dockerfile is the older recipe for the same package set):
#   - guest userspace: virtme-ng shares it as the QEMU guest's root, so its
#     bpftrace, btrfs-progs, python3 and xfstests are what the guest runs
#   - kernel build toolchain
#   - Java for TLC
# qemu/box.sh enters it with bubblewrap.
#
# Ubuntu 26.04 matters: it ships bpftrace 0.25. The host's 24.04 has 0.20,
# which cannot attach the tracing scripts.
#
# How it works without root: bubblewrap maps the calling user to uid 0 in a
# single-uid user namespace. dpkg's chown/chgrp to any other id would fail
# there (EINVAL), so package installs run under fakeroot, which fakes them.
# FAKEROOTDONTTRYCHOWN keeps fakeroot from attempting the real chown first
# (it only forgives EPERM, not the EINVAL an unmapped id gives).
# All files therefore belong to the calling user on the host.
#
# Usage: bash qemu/build-rootfs.sh        (idempotent; re-run to add packages)
# Env:   ROOTFS  target dir (default ~/qemu-btrfs/rootfs)
set -euo pipefail

ROOTFS="${ROOTFS:-$HOME/qemu-btrfs/rootfs}"
DL="${DL:-$HOME/qemu-btrfs/dl}"
BASE_URL="https://cdimage.ubuntu.com/ubuntu-base/releases/26.04/release"
BASE_TAR="ubuntu-base-26.04.1-base-amd64.tar.gz"
BASE_SHA="a496a960472ce474a59590b8987d3a1135d3cbef1991f3b1abe8cacfea8bf85a"
QEMU_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

in_root() { ROOTFS="$ROOTFS" bash "$QEMU_DIR/box.sh" --net -- "$@"; }
apt_install() {
    in_root env FAKEROOTDONTTRYCHOWN=1 fakeroot apt-get -o APT::Sandbox::User=root install -y \
        --no-install-recommends "$@"
}

if [[ ! -x "$ROOTFS/usr/bin/apt-get" ]]; then
    mkdir -p "$DL" "$ROOTFS"
    [[ -f "$DL/$BASE_TAR" ]] || curl -fsS -o "$DL/$BASE_TAR" "$BASE_URL/$BASE_TAR"
    echo "$BASE_SHA  $DL/$BASE_TAR" | sha256sum -c
    tar -xzf "$DL/$BASE_TAR" -C "$ROOTFS" --exclude='dev/*'
fi

in_root apt-get -o APT::Sandbox::User=root update
# fakeroot itself has only root-owned files, so it installs without help
[[ -x "$ROOTFS/usr/bin/fakeroot" ]] || in_root apt-get -o APT::Sandbox::User=root \
    install -y --no-install-recommends fakeroot

# Kernel toolchain + QEMU + guest tracing userspace
apt_install \
    build-essential flex bison bc kmod cpio xz-utils zstd \
    libelf-dev libssl-dev libncurses-dev dwarves \
    git ca-certificates rsync file curl \
    python3 python3-pip python3-argcomplete python3-requests \
    qemu-system-x86 qemu-utils virtiofsd \
    udev kbd procps util-linux mount \
    bpftrace btrfs-progs attr acl \
    virtme-ng \
    default-jre-headless

# xfstests build and runtime dependencies
apt_install \
    autoconf automake libtool libtool-bin gettext pkg-config make \
    libacl1-dev libattr1-dev libaio-dev libcap-dev uuid-dev zlib1g-dev \
    liburing-dev libgdbm-dev \
    xfsprogs xfslibs-dev e2fsprogs \
    gawk psmisc quota bc uuid-runtime fio dbench duperemove

# Test users many xfstests cases run as
for u in fsgqa fsgqa2; do
    grep -q "^$u:" "$ROOTFS/etc/passwd" || in_root env FAKEROOTDONTTRYCHOWN=1 fakeroot useradd -m "$u"
done
grep -q '^123456-fsgqa:' "$ROOTFS/etc/passwd" \
    || in_root env FAKEROOTDONTTRYCHOWN=1 fakeroot useradd -m --badname 123456-fsgqa || true

if [[ ! -x "$ROOTFS/opt/xfstests/check" || ! -e "$ROOTFS/opt/xfstests/ltp/fsstress" ]]; then
    in_root sh -c '
        set -e
        rm -rf /opt/xfstests
        git clone --depth 1 https://git.kernel.org/pub/scm/fs/xfs/xfstests-dev.git /opt/xfstests
        cd /opt/xfstests
        git rev-parse HEAD > GITCOMMIT
        make -j"$(nproc)"
        rm -rf .git'
fi

in_root sh -c 'bpftrace --version; vng --version; java -version 2>&1 | head -1; mkfs.btrfs --version; cat /opt/xfstests/GITCOMMIT'
echo "rootfs ready: $ROOTFS"
