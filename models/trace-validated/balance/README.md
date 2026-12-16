# balance lifecycle

A TLA+ model of btrfs balance start, pause, resume and cancel, read from
`fs/btrfs/volumes.c`, `ioctl.c` and `fs.c` at for-next 7.4-rc6
(d175eb4783a2) and checked against that kernel. The method, the gate and
the manifest format are described in [`../README.md`](../README.md);
`subsystem.json` here is what the gate checks, and
[`JOURNAL.md`](JOURNAL.md) records what happened on the way.

| File | Role |
|---|---|
| `BtrfsBalanceLifecycle.tla` | The model: 46 actions over `balance_mutex`, `balance_ctl`, `BALANCE_RUNNING`, the two request counters and the exclusive operation. |
| `BtrfsBalanceLifecycle_{buggy,fixed}.cfg` | `FixCleanupUnlessPaused` FALSE / TRUE: the predicate b19c98f237cd replaced. The buggy one is the current kernel with that test put back, not the 2023 kernel as a whole. |
| `BtrfsBalanceLifecycle_resumereset.cfg` | Witness on the fixed kernel: a resume can delete the balance it was asked to continue. |
| `BtrfsBalanceTrace.tla`, `.cfg`, `_probe_*.cfg` | Trace replay and two window probes. |

## The bug that emerges

b19c98f237cd ("btrfs: fix race between balance and cancel/pause", v6.5-rc3,
reported by syzbot). Before it, `btrfs_balance` decided whether to clean up
from the request counters:

```c
if ((ret && ret != -ECANCELED && ret != -ENOSPC) || balance_need_close(fs_info))
```

and after it from what the function had just done:

```c
if (!paused)
```

`Cleanup(t)` in the model is that one test, selected by
`FixCleanupUnlessPaused`. With FALSE, TLC finds a 22-state trail:

```
u1: balance ioctl, btrfs_balance sets RUNNING, drops the mutex
u1: __btrfs_balance returns 0 (past its last request check)
u2: pause: raises balance_pause_req, waits
u1: takes the mutex; ret is not -ECANCELED, so not paused;
    clears RUNNING; old test: no cancel request, pause request pending
    => no cleanup. balance_ctl stays, exclusive op stays BALANCE.
u1: resume ioctl: finds a balance that is not running, takes the
    "paused" branch, reaches btrfs_exclop_balance(BALANCE)
=> ASSERT(exclusive_operation == BTRFS_EXCLOP_BALANCE_PAUSED) fails
```

which is the assertion in the syzbot report quoted by the commit. With
TRUE the model has 130,441 states (three tasks) and none violates it.

The invariants are the kernel's own checks, stated on the state in which
the checking line is about to run: the assertion above (`fs.c:244`), the
`BUG_ON`s and the `ASSERT` where a balance starts (`volumes.c:5101`, `5106`,
`5112`), `ASSERT(balance_ctl)` in `reset_balance_state` (`4130`),
`BUG_ON(RUNNING)` in pause (`5306`) and `ASSERT(!RUNNING)` in cancel
(`5359`). No action sets a flag that says a bug happened. The fixed
configuration also checks `IdleStateConsistent`: with nobody inside a mutex
section, a balance that exists and is not running has the exclusive
operation `BALANCE_PAUSED`.

## Trace validation

```bash
bash qemu/run-vm-trace.sh balance 60 kprobe
bash models/trace-validated/validate-trace.sh balance workloads/results/balance_<TS>/trace.jsonl
```

`tracing/bpftrace/btrfs_balance.bt` probes seven functions and emits 17
event names. `workloads/balance/workload.sh` goes once through the ordinary
sequences with btrfs-progs, then `race.py` repeats two timing-dependent
ones with raw ioctls from threads.

The golden trace `7.4-workload` (1,516 events) is accepted and exercises
all 46 actions. All 24 mutants are rejected and both controls accepted.

Three things differ from the qgroup replay:

- **Return values are in the event names.** The converter keeps only the
  task and the action name, so the tracer emits `Balance_DoneCanceled`,
  `Balance_DoneEinval`, `PauseBalance_DoneNotConn` and so on. Replay then
  has to agree with the kernel on which branch was taken, not only on which
  function returned.
- **Unobserved steps are not pinned to the next event's task.** Every
  operation here begins with an observable event, so an idle task has no
  unobserved step, and only the tasks inside an operation interleave. The
  pinning would also be wrong here: a task's steps after its last event
  (dropping its request and the mutex before its return probe fires) are
  what the other tasks wait for.
- **The balance ioctl is traced at `btrfs_ioctl`**, filtered on the command
  number, because its handler is inlined. Whether a call is a start or a
  resume is not in the trace; the replay tries both and the wrong one dies
  at the next event.

## What is observable and what is not

| Kernel step | In the trace | Why not, if not |
|---|---|---|
| balance ioctl entry and return | `BalanceIoctl_*` | |
| `btrfs_exclop_start`, `btrfs_exclop_finish` | no | Shared with every other exclusive operation and with the background reclaim worker; the events would need filtering by caller. |
| `mutex_lock` / `mutex_unlock` of `balance_mutex` | no | Not probed; their order follows from the events inside the sections. |
| `btrfs_balance` entry and return, with the return class | `Balance_*` | |
| the entry check of `btrfs_balance` | no | A branch inside the function; its outcome shows in what follows. |
| `BALANCE_RUNNING` set | `BalanceRunning` | |
| `__btrfs_balance` seeing a request, or finishing | no | Inlined into `btrfs_balance`; lockless reads of two counters. |
| exclusive op to `BALANCE_PAUSED` / back to `BALANCE` | `ExclopBalance_Paused`, `_Resume` | |
| `clear_bit(BALANCE_RUNNING)` and the cleanup decision | no | Two lines inside `btrfs_balance`; the decision shows as `ResetBalanceState_Enter` or its absence. |
| `reset_balance_state` | `ResetBalanceState_*` | |
| pause and cancel entry and return, with the return class | `PauseBalance_*`, `CancelBalance_*` | |
| the request counters changing, the waits | no | Inside `btrfs_pause_balance` and `btrfs_cancel_balance`. |

## A finding

On the fixed kernel, a resume that arrives while the pausing task has not
yet dropped its request fails with `-EINVAL`, and the error path deletes
the paused balance. The model reaches it (`_resumereset.cfg`, 25 states),
and the golden trace contains it twice. Write-up:
[`findings/2026-12-balance-resume-during-pause.md`](../../../findings/2026-12-balance-resume-during-pause.md).

## What this pass did not test

- **The model never diverged from a trace.** The first capture replayed.
  The mutants show the model rejects illegal orderings, and the return
  classes in the event names make acceptance mean more than it would
  otherwise, but no divergence means the replay taught the model nothing,
  unlike qgroup's twelve corrections.
- **The bug's window is not distinguishable in a trace.** A pause request
  that arrives just before `__btrfs_balance` finishes and one just after
  produce the same events, so the probe `finish_with_pause_pending` says
  only that the trace is consistent with it. The pre-fix kernel was not
  built or run.
- **Mount, remount and the `btrfs-balance` kthread are not modelled**
  (`btrfs_recover_balance`, `btrfs_resume_balance_async`,
  `balance_kthread`), nor are device add over a paused balance, other
  exclusive operations, a fatal signal, or errors of `__btrfs_balance`
  other than `-ECANCELED`. A trace with a remount will diverge at the
  kthread's `Balance_Enter`.
- **One kernel, one workload.** No xfstests trace was replayed.
- **The balance ioctl's return value is not in the trace.**
  `BalanceIoctl_Done` has no return class, so a call that fails without
  reaching `btrfs_balance` replays as any of the modelled exits that emit
  no event, and the model's choice among them is not checked.
- **`cancel` on a read-only filesystem** (`-EROFS`, `volumes.c:5329`) is
  not modelled; the tracer would report it as `CancelBalance_Done`.
