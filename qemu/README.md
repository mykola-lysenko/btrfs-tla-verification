# QEMU Runtime-Verification Harness

Runs the bpftrace tracing kit against an **upstream btrfs kernel** booted under
QEMU/KVM, turning the TLA+ models' invariants into a runtime oracle for real
kernel executions.

Everything runs rootless on the host, with no docker and no daemon:
`build-rootfs.sh` unpacks an Ubuntu 26.04 userspace into a plain directory,
`box.sh` enters it with bubblewrap (the caller needs `/dev/kvm` access, i.e.
membership in the `kvm` group),
[virtme-ng](https://github.com/arighi/virtme-ng) boots the freshly built kernel
with that rootfs shared over 9p (so its `bpftrace`, `btrfs-progs`, and
`python3` are the guest userspace), and the repo is bind-mounted at `/repo`
so traces land in `workloads/results/` on the host, owned by the caller.

```
host (no root) ── box.sh (bwrap, /dev/kvm) ──── qemu/KVM guest
                    │                              │
                    │  ~/qemu-btrfs/rootfs ─ 9p ── /  (bpftrace, btrfs-progs)
                    │  this repo        ── 9p ──── /repo
                    │  sparse raw files ─ virtio ─ /dev/vd[a-d]  (scratch btrfs)
                    └────────────────────────────  guest runs:
                                                   workloads/run_trace_check.sh
```

## Quick Start

```bash
# 1. Build the rootfs (kernel toolchain + qemu + virtme-ng + bpftrace +
#    Java + xfstests) into ~/qemu-btrfs/rootfs. Needs bubblewrap on the host.
bash qemu/build-rootfs.sh

# 2. Get a kernel tree (any upstream git tree; btrfs-devel for-next recommended)
git clone --single-branch --branch for-next \
    https://github.com/kdave/btrfs-devel ~/qemu-btrfs/btrfs-devel

# 3. Build the kernel out of tree (defconfig + kvm_guest.config +
#    qemu/kernel.config) into ~/qemu-btrfs/build-debug
bash qemu/build-kernel.sh

# 4. Run a subsystem check: boots the VM, mkfs+mounts scratch btrfs, runs
#    workload + bpftrace + checker, writes results to workloads/results/
bash qemu/run-vm-trace.sh qgroup 60
bash qemu/run-vm-trace.sh fsync-log-tree 120
bash qemu/run-vm-trace.sh raid56 120        # uses 3 scratch disks, -d raid5

# Third arg picks the script edition:
#   tp     (default) — tracepoint scripts (tracing/bpftrace-tp/)
#   kprobe           — function-entry scripts (tracing/bpftrace/); these
#                      emit the action names the Python checkers expect,
#                      so use kprobe for checker-verified runs
bash qemu/run-vm-trace.sh extent-buffer-lock 60 kprobe
```

## xfstests as a traced workload

xfstests is built into the rootfs (`/opt/xfstests`, commit recorded in
`GITCOMMIT`); its qgroup/quota groups are pre-built adversarial workloads —
historical race reproducers — far nastier than the hand-rolled loops:

```bash
bash qemu/run-vm-xfstests.sh btrfs/022      # one test
bash qemu/run-vm-xfstests.sh -g qgroup      # the whole qgroup group
```

The guest formats `TEST_DEV` on the first virtio disk and gives the rest to
`SCRATCH_DEV_POOL`, then runs `./check` under the same tracer + trace-fidelity
harness as the other workloads (`SUBSYSTEM`/`EDITION` env pick the tracer;
default qgroup/kprobe, which is what the trace-validated TLA+ models consume).
Results land in `workloads/results/xfstests_<TS>/`: `trace.jsonl` (the merged
trace across all tests in the run — note each test remounts, so expect
mount-path transitions like rescan-resume), `xfstests/` (per-test results,
`check.log`, dmesg), and `check-exit.txt`. Feed the trace to
`models/trace-validated/validate-trace.sh qgroup` (with `COVERAGE=1 PROBES=1`) — a
divergence on an xfstests trace is refinement input, not necessarily a bug.
`XFSTESTS_TIMEOUT` (default 3600s) hard-caps a hung `./check`.

## Known-good state (2026-07-02, kernel 7.1.0-rc7, bpftrace 0.25)

- All 17 tracepoint scripts parse, attach, and emit events (after joining
  adjacent string literals and renaming tracepoints/fields to the 7.1 ABI —
  see `tracing/join_bt_strings.py` and `tracing/audit_tp_fields.py`).
- kprobe editions verified attaching: qgroup (14 probes), fsync-log-tree
  (12), transaction-chain (9), extent-buffer-lock (after renaming
  `btrfs_tree_lock` → `btrfs_tree_lock_nested`, same for read lock; the
  free-space-cache script still probes a function that became static).
- bpftrace takes ~10 s to attach on this debug kernel (lockdep + BTF); the
  harness waits for the BEGIN banner before starting the workload.
- Verified end-to-end runs: `qgroup` (tp edition, 72k events, checker
  processed all) and `extent-buffer-lock` (kprobe edition, 9.9M events,
  ZERO lost, CONFORMS after calibrating the checker — see below).

## Trace-fidelity lessons (hard-won, do not regress)

1. **Never put a slow consumer in bpftrace's output path.** Python parses
   ~50k JSON lines/s; lock probes emit >100k events/s. Inline FIFO checking
   or writing to 9p (~12 MB/s) backpressures bpftrace and silently drops
   millions of events. The harness writes to /dev/shm and checks post-hoc.
2. **Sort by `ts` before checking.** bpftrace merges per-CPU perf buffers
   in poll order; cross-CPU events arrive out of order.
3. **Watch `bpftrace.log` for "Lost N events".** Any loss invalidates
   stateful checking (unbalanced acquire/release corrupts the lock state).
4. **Reading the btrfs_header at lock-entry races with buffer init** —
   freshly allocated buffers are locked before their header is written
   (observed impossible "level 122"). The checker discards level >= 8.
5. **Lock ordering is per-tree** (`owner`), and the fsync log tree
   (owner -6/-7) is exempt: serialized by log_mutex, legitimately built
   bottom-up. Without these scopings the checker reported tens of
   thousands of false inversions; with them, a complete 9.9M-event trace
   CONFORMS while the buggy simulator scenario still VIOLATES.

## Files

| File | Purpose |
|---|---|
| `build-rootfs.sh` | Builds the Ubuntu 26.04 userspace dir (toolchain, QEMU, virtme-ng, bpftrace, Java, xfstests) |
| `box.sh` | Runs a command inside that rootfs (bubblewrap) |
| `Dockerfile` | Older docker recipe for the same package set; no longer used by the scripts |
| `kernel.config` | Config fragment: btrfs debug, BPF/BTF, lockdep, virtio/9p |
| `build-kernel.sh` | Builds bzImage out of tree, inside the rootfs |
| `build-prefix-kasan.sh` | Builds the pre-fix KASAN kernel from `patches/` in a scratch worktree |
| `run-vm-trace.sh` | Boots the VM and runs one subsystem end-to-end |
| `guest-run.sh` | Runs inside the guest: scratch mkfs/mount + harness |
| `run-vm-xfstests.sh` | Boots the VM and runs xfstests as the traced workload |
| `guest-xfstests.sh` | Runs inside the guest: TEST/SCRATCH setup + ./check |

## Kernel config highlights

Beyond what the tracing kit needs (`KPROBES`, `BPF_SYSCALL`, `DEBUG_INFO_BTF`,
tracepoints), the fragment enables the in-kernel concurrency detectors that
give independent signal on the same bug classes the TLA+ models target:

- `CONFIG_PROVE_LOCKING` (lockdep) — catches the ABBA/lock-inversion classes
  (extent buffer lock models) at first occurrence, not just on actual deadlock
- `CONFIG_BTRFS_DEBUG`, `BTRFS_ASSERT`, `BTRFS_FS_REF_VERIFY` — btrfs's own
  runtime self-checks (ref-verify directly covers the delayed-refs models)
- `CONFIG_DETECT_HUNG_TASK` — the transaction-chain deadlock model's invariant,
  enforced by the kernel with a 60s timeout
- `CONFIG_DM_FLAKEY`, `DM_LOG_WRITES` — for future crash-consistency runs

KASAN is intentionally off by default (it distorts timing and slows the race
windows); add `CONFIG_KASAN=y` to `kernel.config` for a UAF-hunting build.

### CVE-2025-39759 KASAN reproduction (pre-fix revert)

To turn the qgroup race from a wall-clock window into a loud use-after-free
report:

```bash
# 1+2. Build the KASAN kernel. The script applies the pre-fix revert of
#    btrfs_free_qgroup_config (patches/prefix-revert-cve-2025-39759.patch)
#    to a scratch git worktree, so the main checkout is never modified:
bash qemu/build-prefix-kasan.sh
#    -> ~/qemu-btrfs/build-prefix-kasan/arch/x86/boot/bzImage
# 3. Run the hammer against it. Point KSRC at the out-of-tree build dir (the
#    run script boots $KSRC/arch/x86/boot/bzImage), and set CHURN=0 so the
#    freed qgroup stays KASAN-poisoned instead of being reallocated with
#    garbage (which would surface as a qgroup_rsv_release underflow WARN
#    rather than a clean UAF report):
KSRC=~/qemu-btrfs/build-prefix-kasan CHURN=0 NSUBVOL=200 \
    bash qemu/run-vm-trace.sh qgroup-race 240 kprobe
```

The KASAN report (and any lockdep/BTRFS splats) lands in
`workloads/results/qgroup-race_<TS>/dmesg.txt`; `guest-run.sh` prints the KASAN
line count when it saves it. A non-KASAN in-tree build of the same reverted
source witnesses the window as a `qgroup_rsv_release` WARN instead (the realloc
path) — see the Jul 12 runs.

## Env knobs for run-vm-trace.sh

| Var | Default | Meaning |
|---|---|---|
| `KSRC` | `~/qemu-btrfs/build-debug` | kernel build dir (holds `arch/x86/boot/bzImage`) |
| `ROOTFS` | `~/qemu-btrfs/rootfs` | userspace dir from `build-rootfs.sh` |
| `CPUS` | 8 | guest vCPUs (races need real SMP) |
| `MEM` | 4G | guest RAM |
| `NDISKS` | 4 | scratch virtio disks (4G sparse each) |
| `BPFTRACE_DIR` | `tracing/bpftrace-tp` | tracing script edition (guest-run.sh) |

## Interpreting results

Same as `workloads/README.md`: `CONFORMS` means no invariant violation was
observed (kernel correct *or* race window not hit); `VIOLATES` means the checker
found an event sequence breaking the invariant — plus, in this setup, watch the
guest console for lockdep splats, btrfs ASSERT failures, ref-verify errors, and
hung-task reports, which are independent kernel-side confirmation.
