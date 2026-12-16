#!/usr/bin/env bash
# qemu/box.sh — run a command inside the Ubuntu 26.04 rootfs built by
# build-rootfs.sh, using bubblewrap. No root, no docker, no daemon.
#
# Usage: box.sh [-v SRC:DST[:ro]]... [-w DIR] [--net] [--pty] -- command [args...]
#   -v     bind a host path into the box (read-write unless :ro)
#   -w     working directory inside the box
#   --net  give the box a resolv.conf (network itself is always shared)
#   --pty  run the command on a fresh pseudo-terminal (via script(1)).
#          virtme-ng refuses to start without one, and unattended runs
#          (systemd timers, pipes) have none.
#
# The caller is uid 0 inside the box (single-uid user namespace), which is
# what virtme-ng, the kernel build and apt expect; on the host every file
# it writes belongs to the calling user. /dev/kvm is passed through when
# present — access rides on the caller's kvm group membership.
#
# Env: ROOTFS  rootfs dir (default ~/qemu-btrfs/rootfs)
set -euo pipefail

ROOTFS="${ROOTFS:-$HOME/qemu-btrfs/rootfs}"
[[ -d "$ROOTFS/usr" ]] || { echo "ERROR: no rootfs at $ROOTFS (run qemu/build-rootfs.sh)" >&2; exit 1; }

ARGS=(--unshare-user --uid 0 --gid 0
      --bind "$ROOTFS" /
      --dev /dev --proc /proc --ro-bind /sys /sys
      --tmpfs /tmp --tmpfs /run
      --setenv PATH /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
      --setenv HOME /root --setenv DEBIAN_FRONTEND noninteractive
      --setenv LANG C.UTF-8
      --die-with-parent)
[[ -e /dev/kvm ]] && ARGS+=(--dev-bind /dev/kvm /dev/kvm)

PTY=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -v) IFS=: read -r src dst mode <<<"$2"
            if [[ "${mode:-}" == ro ]]; then ARGS+=(--ro-bind "$src" "$dst")
            else ARGS+=(--bind "$src" "$dst"); fi
            shift 2 ;;
        -w) ARGS+=(--chdir "$2"); shift 2 ;;
        --net) ARGS+=(--ro-bind "$(readlink -f /etc/resolv.conf)" /etc/resolv.conf); shift ;;
        --pty) PTY=1; shift ;;
        --) shift; break ;;
        *) echo "box.sh: unknown option $1" >&2; exit 2 ;;
    esac
done
[[ $# -gt 0 ]] || { echo "usage: box.sh [-v SRC:DST[:ro]]... [-w DIR] [--net] [--pty] -- command" >&2; exit 2; }

if [[ $PTY == 1 ]]; then
    exec bwrap "${ARGS[@]}" script -qefc "$(printf '%q ' "$@")" /dev/null </dev/null
fi
exec bwrap "${ARGS[@]}" "$@"
