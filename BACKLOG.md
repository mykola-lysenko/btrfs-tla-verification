# Backlog

Subsystems for trace validation, in the order they are meant to be taken.
The order is the maintainer's; proposals are appended at the end. Status is
one of: done, PR open, in progress, queued, blocked (with the reason),
rejected (with the reason). A subsystem is done when
`bash scripts/gate.sh <subsys>` passes on `master`.

The procedure is `.claude/skills/model-subsystem/SKILL.md`.

| # | Subsystem | Status | Emergence bug | Notes |
|---|---|---|---|---|
| 1 | qgroup lifecycle | done | CVE-2025-39759 | Coverage gap (`D_WaitBlocked`) closed by PR #4, open. |
| 2 | balance pause / resume / cancel | PR open (`auto/balance`) | b19c98f237cd | Mount, remount and the `btrfs-balance` kthread are not modelled yet; see item 5. |
| 3 | scrub start / pause / cancel | queued | e6dc2b2e2255 (use-after-free in the progress ioctl; the fix takes `scrub_lock`), with bda65e5115fe (lost wakeup in cancel) as a second constant | Both fixes are from October 2026. The six `btrfs_scrub_*` entry points are symbols. Risk: the worker's pause accounting (`scrub_pause_on`, most of `scrub_pause_off`, the final free) is inlined and partly lockless, and `btrfs_scrub_pause`/`continue` fire on every transaction commit by any task. Scrub one device at a time to keep one worker. The lost-wakeup bug needs `wait_event` modelled as check, sleep and wake. |
| 4 | device replace start / cancel / suspend / resume | queued, after scrub | d189dd70e255 (use-after-free between start and cancel) | Reuses scrub's lifecycle (`btrfs_scrub_dev`, `btrfs_scrub_cancel`), so it should build on item 3. The fix is a 63-line restructure; whether "the STARTED case falls into the SUSPENDED body" counts as one constant is for the reviewer. `btrfs_dev_replace_start` is inlined: observe `btrfs_dev_replace_by_ioctl`. Suspend and resume need remount cycles in the workload. |
| 5 | balance: mount, remount, kthread | queued | 02ee654d3a04 (resume without the resume flag; sequential, not a race) | Extension of item 2: `btrfs_recover_balance`, `btrfs_resume_balance_async`, `balance_kthread`, the read-only test in cancel, device add over a paused balance (xfstests btrfs/049). |
| 6 | extent-buffer-lock | rejected for replay | — | Per-buffer locks with hundreds of instances; the reference trace has 9.9 million events. The replay cannot take it. A checker over the trace, as in `tracing/checkers/`, is the instrument for it. |
| 7 | transaction commit / abort | queued, not assessed | — | From the original plan. |
| 8 | delayed refs | queued, not assessed | — | From the original plan. |
| 9 | space reservation | queued, not assessed | — | From the original plan. |

## Open items that are not subsystems

- Finding, unreported: qgroup RESCAN flag stuck after a disable-paused
  rescan (`findings/2026-12-qgroup-stuck-rescan-flag.md`).
- Finding, unreported: a resume that races the end of a pause deletes the
  paused balance (`findings/2026-12-balance-resume-during-pause.md`, on
  `auto/balance`).
- Shared tools, noticed during the balance pass and not changed:
  - `trace_to_tla.py` drops every event field except the task and the
    action. Balance puts return classes into event names instead. A
    manifest key that maps a field to part of the action would make that
    uniform.
  - `workloads/run_trace_check.sh` and `qemu/guest-run.sh` hold
    per-subsystem tables, so every subsystem branch edits the same lines
    and two open branches conflict. They could read the tracer and the
    workload from the manifest.
  - The gate's `parse` check needs a golden trace, so it cannot run before
    the first capture.
  - `coverage.derived` is meaningful only when replay is pinned to the
    next event's task.
  - `validate-trace.sh` reports a TLC out-of-memory as "ERROR OR
    INCONCLUSIVE" without saying that the trace is too large.
- The pre-fix balance kernel (b19c98f237cd reverted, `CONFIG_BTRFS_ASSERT`
  is already on) was not built; running `workloads/balance` on it would
  show the assertion itself.

## Proposals

(none yet)
