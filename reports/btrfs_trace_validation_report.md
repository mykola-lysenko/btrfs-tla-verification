# Trace validation of the btrfs qgroup lifecycle

December 2026. Kernels: btrfs-devel for-next at 7.1-rc7 and at 7.4-rc6
(d175eb4783a2).

## Summary

One btrfs subsystem, the qgroup enable / disable / rescan / unmount
lifecycle, has a TLA+ model that is tied to the kernel in both directions:

- A known bug, CVE-2025-39759, appears as a counterexample when the model
  is run without the fix and disappears with it. The bug is not written
  into the model.
- Traces of the real kernel replay against the model, and corrupted
  versions of those traces do not.

Replaying a trace from a newer kernel then exposed a regression that was
not known to us beforehand. It reproduces on a 7.4-rc6 kernel. It has not
been reported upstream.

This replaces the earlier work in `legacy/`, whose models asserted their
bugs and were never compared with a kernel.

## Method

The model (`models/trace-validated/qgroup/BtrfsQgroupLifecycle.tla`, 57
actions) was written from `fs/btrfs/qgroup.c`, `ioctl.c` and `disk-io.c`.
Each action is one critical section or one step between two lock
operations, and actions that correspond to a function entry or exit carry
the name the tracer emits for it. Two constants select the kernel:

| Constant | Meaning |
|---|---|
| `FixFreeHoldsQgroupLock` | TRUE: `btrfs_free_qgroup_config` takes `qgroup_lock` around its free loop (the CVE-2025-39759 fix) |
| `RejectRescanBit` | TRUE: v7.4-rc1 and later, after 27a895d6ec8d ("btrfs: reject new qgroup rescan during subvolume dropping") |

A bpftrace script puts kprobes on eight functions
(`tracing/bpftrace/btrfs_qgroup.bt`). `trace_to_tla.py` turns a capture
into a TLA+ sequence, and TLC replays it: each step either matches the
next event or is an unobserved model step of the task that owns the next
event. A trace is accepted if some branch consumes all of it.

`scripts/gate.sh qgroup` runs every check below from the manifest
`models/trace-validated/qgroup/subsystem.json` and passes. The numbers in
this report are from that run unless a date says otherwise.

## Results

### The CVE emerges

| Configuration | 7.4 semantics | 7.1 semantics |
|---|---|---|
| buggy (fix constant FALSE) | `NoUAF` violated, 22 steps | `NoUAF` violated, 22 steps |
| fixed | no error, 12,586 states | no error, 117,452 states |

The counterexample is the published race: a rescan ioctl has set the
RESCAN flag but is still committing its transaction, so `rescan_running`
is false; a concurrent disable's `wait_for_completion` therefore returns
at once, and its free loop runs while the rescan's
`qgroup_rescan_zero_tracking` iterates the same tree.

A second configuration (`_workerrace.cfg`) shows that the rescan worker's
own tree walk is a second victim of the same free, reached by a 26-step
trail before the fix and unreachable after it. The upstream fix covers it
because it locks the tree, not one caller.

### Real traces replay

| Golden trace | Kernel | Events | Actions exercised (of 57) |
|---|---|---|---|
| `7.1-workload` | 7.1-rc7 | 1,422 | 42 |
| `7.4-workload` | 7.4-rc6 | 2,422 | 44 |
| `7.1-xfstests-btrfs-022` | 7.1-rc7 | 42 | 40 |

All three are accepted. Together they exercise 56 of 57 actions. The one
they miss, `D_WaitBlocked`, is a disable that finds the worker in the
middle of a scan; the manifest records it as a stated gap.

Outside the golden set: in July 2026 a full xfstests `-g qgroup` run (36
tests) was replayed, one filesystem instance at a time, and all 51
quota-active instances were accepted by the model as it was then. Against
the current model only the largest instance (820 events) has been replayed
again; it is accepted.

Getting there took eleven corrections to the model or the tracer, each
caused by a divergence. They are listed in the subsystem README. Examples:
the worker starts before the ioctl that queued it returns; a function that
is inlined into its same-file caller fires no kprobe there; unmount calls
the same free function unconditionally, so the CVE applies at a second
call site.

### Illegal traces are rejected

For each of the two workload traces, 24 mutants were generated: same-task
events swapped, an entry dropped, an exit duplicated, a worker start moved
before the event that queues it. All 48 are rejected. The two unmutated
prefixes of each trace, run as controls, are accepted.

### The race window was entered in a real kernel

The ordinary workloads never put a disable's wait inside a rescan's commit
window; the model's witness probes say so. A separate workload
(`workloads/qgroup-race/`) runs enable, rescan and disable in independent
loops on a slow-to-commit filesystem. On the fixed 7.1-rc7 kernel, 240
seconds of it produced, by wall-clock overlap of the kprobe intervals
(`tracing/qgroup_window_scan.py`, July 2026):

| Overlap | Count |
|---|---|
| free loop during another task's zero-tracking (the use-after-free itself) | 4 |
| free loop during the worker's scan (the second victim) | 154 |
| disable's wait during a rescan's commit (the precondition) | 29 |

The fixed kernel took no fault, as expected. These traces are not replayed
against the model: thousands of overlapping operations defeat the replay's
reduction.

### No memory-safety report on the pre-fix kernel

A kernel with the fix reverted and KASAN enabled ran the same workload for
240 seconds (July 2026). The coarse in-tracer detector fired 661 times;
KASAN reported nothing. The revert delayed only the freeing side, and
KASAN shifts the timing. A delay on the iterating side has since been
added to `qemu/patches/prefix-revert-cve-2025-39759.patch`, and that
kernel has not been built or run. The CVE is therefore reproduced in the
model and its window is witnessed in the kernel, but the fault itself has
not been observed.

### A regression in 7.4

The first trace from 7.4-rc6 did not replay. Bisecting the trace put the
divergence at event 1,176: a rescan returned `-EINPROGRESS` with no rescan
running. The cause is 27a895d6ec8d, which the model then learned
(`RejectRescanBit`, a `cleaner` task, two new traced events).

With the new semantics in the model, a new invariant fails:
`NoStuckRescanFlag`, "the RESCAN flag is not left set while quota is on
and nothing is running". The 35-step trail is enable, a disable that
pauses the running worker, enable again. Under 7.1 semantics the invariant
holds, because enable used to overwrite the flags word.

On a 7.4-rc6 kernel, `workloads/qgroup-stuck-rescan/repro.sh` shows the
same thing: after one "qgroup scan paused", every rescan fails with
"Operation now in progress", usage stays at 0.00B, and only a remount
recovers. On 7.1-rc7 the same script completes normally. An unmerged RFC
series from September 2026 contains a change that fixes it; a port of
that patch to for-next was built and the reproducer passes on it.

Evidence, upstream state and an unsent draft reply are in
`findings/2026-12-qgroup-stuck-rescan-flag.md`.

## What this does not show

- **One subsystem.** Nothing here says anything about the rest of btrfs.
- **Replay is not proof of equivalence.** Acceptance says the model can
  explain the traces that were captured. The mutation and coverage results
  bound how loose it can be, for the orderings and paths that were tried.
- **Actions are atomic critical sections.** A bug inside one is invisible.
- **The replay reduction is hand-written.** Unobserved steps are pinned to
  the task of the next event, plus two named cross-task handoffs. A hidden
  dependency outside those shows up as a divergence, not as a wrong
  acceptance, but heavily concurrent traces cannot be replayed at all.
- **`D_WaitBlocked` is in no golden trace**, although it is the path the
  7.4 regression takes. A traced run of the reproducer would close this.
- **The gate checks consistency, not correspondence.** Whether an action
  matches the kernel code it cites needs a reader.

## Open items

- The regression is unreported. Sending anything is the maintainer of this
  repository's decision.
- With two user tasks, `NoStuckRescanFlag` also fails under 7.1 semantics,
  through an older and narrower race. It is a model-only candidate and has
  not been reproduced.
- The 7.4-rc6 capture's dmesg has 81 lines mentioning the
  `qgroup_rsv_release` underflow warning. The same warning appeared in the
  July race runs on 7.1. It has not been investigated.
- The pre-fix KASAN kernel with the victim-side delay has not been run.

## Reproducing

```bash
bash scripts/gate.sh qgroup            # every number in "Results" not marked July 2026
bash scripts/gate-selftest.sh          # the gate rejects seeded defects
```

Setup is in `qemu/README.md`.
