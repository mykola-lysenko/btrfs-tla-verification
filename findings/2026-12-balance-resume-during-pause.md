# balance: a resume that races the end of a pause deletes the paused balance

Status (2026-12-16): observed on a real kernel (7.4-rc6 for-next,
d175eb4783a2) and reachable in the model of the fixed kernel. Low severity.
Not reported; nothing sent.

## Summary

`btrfs balance pause` and `btrfs balance resume` issued at about the same
time can leave the filesystem with no balance at all: the pause returns 0,
the resume returns `-EINVAL`, and the paused balance (its in-memory state
and its on-disk item) is gone, as if it had been cancelled. A balance that
was converting profiles is left half-converted with nothing recorded to
continue it.

The same path exists for a resume that races a cancel of a paused balance;
there the balance was going away anyway.

## Mechanism (for-next 7.4-rc6, d175eb4783a2)

1. `btrfs_pause_balance()` raises `balance_pause_req`, drops
   `balance_mutex` and waits for `BALANCE_RUNNING` to clear
   (`volumes.c:5298-5302`). It drops the request only after it has taken
   the mutex again (`5304-5307`).
2. The running balance sees the request, sets the exclusive operation to
   `BALANCE_PAUSED`, clears `RUNNING`, wakes the waiter and returns; its
   ioctl releases the mutex (`volumes.c:5120-5158`, `ioctl.c:3592`).
3. A resume ioctl takes the mutex before the pausing task does. It finds a
   paused balance, sets `BTRFS_BALANCE_RESUME`, moves the exclusive
   operation back to `BALANCE` and calls `btrfs_balance()`
   (`ioctl.c:3484-3547`, `3582`).
4. The entry check of `btrfs_balance()` still sees `balance_pause_req` and
   fails with `-EINVAL` (`volumes.c:4995-4999`). The error path, for a
   resume, calls `reset_balance_state()`, which clears `balance_ctl` and
   deletes the balance item, and then `btrfs_exclop_finish()`
   (`volumes.c:5161-5166`).

The entry check is what keeps a new run from starting under a pending
request; `BUG_ON(RUNNING)` in pause (`5306`) depends on it. The loss comes
from the error path treating every failure of a resume as a reason to
destroy the balance. Both the check and the error path are from the
original restriper (2012: a7e99c691af5, 596410151ed7); `git blame` shows
only renames since.

## Evidence

- Real kernel: `traces/golden/balance/7.4-workload` contains it twice. One
  instance, times relative to the balance starting to run:

  ```
     0.000ms t426 BalanceRunning
   268.304ms t427 PauseBalance_Enter
   327.465ms t426 ExclopBalance_Paused
   327.532ms t426 Balance_DoneCanceled      -125
   327.547ms t426 BalanceIoctl_Done         -125
   327.552ms t428 BalanceIoctl_Enter              (resume)
   327.557ms t428 ExclopBalance_Resume
   327.559ms t428 Balance_Enter
   327.561ms t428 ResetBalanceState_Enter
   335.924ms t428 ResetBalanceState_Done
   335.969ms t428 Balance_DoneEinval        -22
   336.088ms t428 BalanceIoctl_Done         -22
   336.112ms t427 PauseBalance_Done         0
   536.466ms t274 CancelBalance_Enter
   536.532ms t274 CancelBalance_DoneNotConn -107   (no balance left)
  ```

- Reproducer: the `pause_vs_resume` round of `workloads/balance/race.py`
  (`bash qemu/run-vm-trace.sh balance 60 kprobe`). With the resume fired
  when a progress poll first sees the balance stopped, 2 of 40 rounds hit
  it in that capture and 4 of 34 in the one before. An earlier version
  that retried the resume in a tight loop hit it in 29 of 32 rounds.
- Model: `BtrfsBalanceLifecycle_resumereset.cfg`. On the fixed kernel
  `NoResumeResetsPausedBalance` is violated by a 25-state trail: start,
  pause request, the balance pauses, resume enters before the pausing task
  has dropped its request. The model had this path before any trace did.

## Upstream state

Checked 2026-12-16.

- Tree: for-next-20261208 (the commit above) has the behaviour. Other trees
  were not compared.
- List: a web search of linux-btrfs and LKML mirrors found no report of a
  resume deleting a paused balance. The nearest threads are from July and
  August 2023, around b19c98f237cd ("btrfs: fix race between balance and
  cancel/pause") and two patches from another author about `balance_ctl`
  not being freed and about pause or cancel returning 0 when the balance
  had already finished. Those concern a balance that finishes with a
  request pending, not a resume that arrives with one pending. The search
  was by keyword through a search engine, not through lore itself, so an
  existing report could have been missed.

## Not established

- Whether upstream considers this a bug. The command sequence needs two
  administrators, or a script, acting on one balance within microseconds.
- A fix. Two shapes are possible: make the resume wait for or retry past
  the pending request, or make the error path reset the balance only for
  errors that mean the stored balance is unusable. Neither was written or
  tested.
