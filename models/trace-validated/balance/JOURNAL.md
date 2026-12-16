# balance: journal

One entry per divergence or surprise while bringing the model through the
gate: what happened, the cause, what changed. Kernel: for-next 7.4-rc6
(d175eb4783a2). All entries 2026-12-16.

The model itself has not diverged from a trace so far. Every entry below
is about the workload, the tracer or the replay setup. That is recorded
here as a fact about this pass, not as evidence that the model is right:
see "What this pass did not test" in README.md.

## 1. The gate's parse check needs a golden trace

- What: `gate.sh balance --only parse` failed with "no golden_traces in
  the manifest" before any trace existed.
- Cause: the replay spec extends a module generated from a trace, and the
  check generates it from the first golden trace.
- Change: none. `--only configs` and `--only tracer` work without a trace;
  parse the model alone with `tlc.sh --sany` until the first capture.

## 2. First capture: phase 3 of the workload never ran

- What: 61 events, all from the btrfs-progs sequences; the race helper
  printed no outcomes.
- Cause: the workload filled 1.2 GB. A pause takes effect only between
  chunks, so each pause waited for about 400 MB of relocation and the
  ordinary sequences used up the whole duration.
- Change: fill 48 MB (`FILL_MB`), which makes one balance about a second.
- Replay of those 61 events: accepted, 42 of 46 actions. The four missing
  were the `-EINVAL` path of `btrfs_balance`.

## 3. Second capture: 773,782 events, TLC out of memory

- What: `validate-trace.sh` reported "TLC ERROR OR INCONCLUSIVE"; the log
  says "Java ran out of memory".
- Cause: the race helper retried the resume ioctl in a tight loop while
  the balance was running. Each refused attempt is a
  `BalanceIoctl_Enter`/`_Done` pair.
- Change: the helper polls the progress ioctl, which is not traced, and
  resumes once when the balance is seen to have stopped. Later captures
  have 1,300 to 1,500 events.
- Kept from that run: a resume racing a pause got `-EINVAL` in 29 of 32
  rounds. See entry 5.

## 4. "cancel=0 resume=0" in the helper's output

- What: in most `cancel_vs_resume` rounds both ioctls appeared to succeed,
  which no path of the model allows for a resume.
- Cause: the helper's reporting, not the kernel or the model. The resume
  ioctl returned 8, `BTRFS_ERROR_DEV_EXCL_RUN_IN_PROGRESS`: it found the
  exclusive operation taken and no `balance_ctl`, because the cancel had
  reset the balance and not yet released the exclusive operation
  (`ioctl.c:3493-3496`). Python reports a positive ioctl value as success.
  The trace had the 8, and the replay had accepted it through `BI_Check`.
- Change: the helper prints the ioctl's value.

## 5. A resume can delete the balance it was asked to continue

- What: `pause=0 resume=EINVAL`, followed by "no balance" for the cleanup
  cancel. In the trace the resuming task emits
  `ResetBalanceState_Enter` between `Balance_Enter` and
  `Balance_DoneEinval`.
- Cause: kernel behaviour, present in the model from the first version
  (`B_EntryCheck`, `B_OutResetEnter`): the entry check of `btrfs_balance`
  fails while the pausing task's request is still pending, and the error
  path resets a resumed balance.
- Change: no change to the model. Added the witness configuration
  `_resumereset.cfg` and the write-up
  `findings/2026-12-balance-resume-during-pause.md`.

## 6. Coverage counts are per branch, not per event

- What: a derived branch count in the coverage report came out as -2.
- Cause: `coverage_report.py` subtracts TLC evaluation counts of two
  actions. With this replay spec TLC explores several interleavings of
  unobserved steps, so the counts are not the number of times the kernel
  took a step and their differences mean nothing. For qgroup the pinned
  replay keeps them close to event counts.
- Change: the manifest declares no derived counts. Whether an action was
  exercised (count above zero) is unaffected.
