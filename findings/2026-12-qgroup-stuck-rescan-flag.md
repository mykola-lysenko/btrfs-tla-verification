# qgroup: RESCAN flag stuck after a disable-paused rescan (v7.4-rc1 regression)

Status (2026-12-15): reproduced on a real kernel. Root cause already known
upstream through an unmerged RFC (below); this symptom and the regression
attribution are not on the list. Nothing sent yet.

## Summary

Since commit 27a895d6ec8d ("btrfs: reject new qgroup rescan during subvolume
dropping", first in v7.4-rc1), disabling quotas while a rescan worker is
running leaves `BTRFS_QGROUP_STATUS_BIT_RESCAN` set for the rest of the
mount. After the next `quota enable`:

- the rescan that enable normally starts is skipped;
- every `btrfs quota rescan` fails with `-EINPROGRESS` ("Operation now in
  progress"), and `rescan -s` reports a rescan running at a fixed key;
- `btrfs quota rescan -w` returns at once;
- qgroup numbers are never computed (toplevel shows 0.00B) and
  `qgroup show` warns that a rescan is running.

Further disable/enable cycles do not clear it. Unmount + mount recovers:
the mount resumes the scan, the flag clears and usage is computed (tested).

## Mechanism (for-next 7.4-rc6, d175eb4783a2)

1. `btrfs_quota_disable()` clears `BTRFS_FS_QUOTA_ENABLED` and waits for the
   worker. The worker sees `rescan_should_stop()`, exits with `stopped`
   and, not being cancelled, leaves the RESCAN bit set (`qgroup.c` ~3974,
   "qgroup scan paused").
2. Disable clears ON, SIMPLE_MODE, INCONSISTENT and NO_ACCOUNTING but, by
   the commit's design, not RESCAN (`qgroup.c` ~1418).
3. `btrfs_quota_enable()` used to assign `qgroup_flags = BIT(ON)`, which
   wiped the stale bit. The commit changed it to `set_bit(ON)` so as not to
   wipe REJECT_RESCAN (`qgroup.c` ~1107).
4. Enable's `qgroup_rescan_init()` therefore sees RESCAN set and returns
   `-EINPROGRESS`, which enable treats as "someone else started a rescan"
   and ignores (`qgroup.c` ~1269). Nobody is left to clear the bit.

## Evidence

- Real kernel: `workloads/qgroup-stuck-rescan/repro.sh` (run in the guest
  with one scratch disk). 7.4-rc6 for-next: one "qgroup scan paused", then
  no further scan messages, 3/3 rescans fail with EINPROGRESS, toplevel
  0.00B. Control on 7.1-rc7 with the same script: scan completes after the
  re-enable, rescans start, toplevel 14.42MiB.
- Model: `models/trace-validated/qgroup/BtrfsQgroupLifecycle_stuckflag.cfg`.
  `NoStuckRescanFlag` is violated with `RejectRescanBit = TRUE` (36-step
  trail: enable, disable pausing the worker, enable) and holds with
  `FALSE`.

## Upstream state

Checked 2026-12-15.

- Trees: the affected code is unchanged in mainline v7.4-rc7
  (0c2bc7e77f8a), kdave misc-7.4 (e5e5a4c1981e), misc-7.5 (c14c62ee82a2),
  misc-next and for-next-20261208. No fix is queued anywhere. Only
  for-next was run; the others were compared by source.
- List (lore, linux-btrfs): no report of rescans failing with
  -EINPROGRESS after disable/enable, and nothing naming 27a895d6ec8d as a
  regression.
- Prior art: "[RFC PATCH 0/5] btrfs: tighten qgroup rescan lifecycle
  handling", Dongjiang Zhu, 2026-09-16,
  https://lore.kernel.org/linux-btrfs/cover.1789524388.git.zhudongjiang@fygo.io/
  It identifies the same stale RESCAN bit left by a disable-stopped
  worker, with a different consequence: a later simple-quota enable writes
  ON|SIMPLE_MODE|RESCAN to disk and the next mount hangs. Patch 4/5 clears
  the bit in the worker when quotas are disabled; patch 3/5 takes
  subvol_sem for read around rescan setup. The series has no maintainer
  reply (one outside Tested-by on 1/5, 2026-11-04) and is in no tree.

## Does the RFC fix it

- Real kernel: patch 4/5 alone, hand-ported to for-next-20261208
  (`findings/rfc-4of5-port-to-for-next-20261208.diff`; the worker hunk's
  context differs from the RFC's base), fixes the reproducer: after the
  paused scan and re-enable, rescans start, scans complete, toplevel shows
  14.36MiB.
- Model (scratch copy, not committed): with 4/5's semantics
  `NoStuckRescanFlag` holds for one user task. With two it still fails:
  the worker decides `stopped` at loop exit but re-reads
  `btrfs_qgroup_enabled()` later, after a new enable has set it again.
  That needs a rescan setup straddling disable and enable, which 3/5
  forbids; with 3/5 (approximated as exclusive subvol_sem) plus 4/5 the
  invariant holds for two tasks. This matches the RFC cover's own
  statement that clearing the flag alone is not sufficient.

## How it was found

The 7.1-era model failed to replay a 7.4-rc6 trace (a rescan returned
-EINPROGRESS with none running: the new REJECT_RESCAN bit). Reading the
commit to update the model showed the enable-side change, which contradicts
the model's 7.1 note that enable's flag overwrite is what clears a stale
RESCAN bit.

## Draft reply to the RFC thread (not sent)

To: Dongjiang Zhu, Qu Wenruo, linux-btrfs; in reply to RFC PATCH 4/5.

> The stale RESCAN bit this patch clears has a second, simpler symptom
> since 27a895d6ec8d ("btrfs: reject new qgroup rescan during subvolume
> dropping", v7.4-rc1), with full qgroups only and no remount:
>
>   btrfs quota enable $MNT     # rescan worker starts
>   btrfs quota disable $MNT    # "qgroup scan paused"
>   btrfs quota enable $MNT     # no rescan is started
>   btrfs quota rescan $MNT     # ERROR: ... Operation now in progress
>   btrfs qgroup show $MNT      # WARNING: rescan is running; 0.00B
>
> Before that commit btrfs_quota_enable() assigned qgroup_flags, which
> dropped the stale bit; it now only sets BIT_ON, so qgroup_rescan_init()
> in enable returns -EINPROGRESS and nothing ever clears RESCAN until
> unmount. Every later rescan fails and the qgroup numbers are never
> computed. 7.1-rc7 does not show this; for-next-20261208 (7.4-rc6) does,
> and the code is the same in v7.4-rc7.
>
> With this patch ported to for-next-20261208 the sequence above works
> again (rescans start and complete, usage is reported).
>
> Since this is a regression in 7.4, could this patch (or just its worker
> hunk) go in as a fix with
>   Fixes: 27a895d6ec8d ("btrfs: reject new qgroup rescan during subvolume dropping")
> independently of the rest of the series?
>
> Tested-by: <name> <email>

Before sending: decide whether to offer the Tested-by (it covers a
hand-port of one patch, tested with one script on one VM), and whether to
mention that the issue was found with a TLA+ model replayed against
kernel traces.

## Related, model-only candidate (not reproduced)

With two tasks the same invariant also fails under 7.1 semantics: a rescan
ioctl passes the unlocked `btrfs_qgroup_enabled()` check, a disable and the
start of the next enable intervene, and the rescan's `qgroup_rescan_init()`
succeeds inside enable's window where FLAG_ON is set but QUOTA_ENABLED is
not. Its worker pauses immediately, and enable's own rescan_init gets
-EINPROGRESS. Needs code-level confirmation and a targeted workload. The
same window is what RFC patch 3/5 above closes, so it is known upstream in
general form.
