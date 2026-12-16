---
name: model-subsystem
description: Take one btrfs subsystem from kernel source to a passing scripts/gate.sh - choose it, model it in TLA+ with an emergent known bug, trace it with kprobes in QEMU, replay, mutate, cover, get an independent review and open the PR. Use when asked to model, trace-validate or "do the next subsystem" from BACKLOG.md.
---

# Model one subsystem through the gate

Written after the second subsystem (balance, December 2026). It records
what that pass and the qgroup one needed. Where the two differed, both ways
are given with the reason to pick one.

Read first: `models/trace-validated/README.md` (method, manifest, gate),
then the README, `subsystem.json` and `JOURNAL.md` of the finished
subsystem closest in shape to yours, then `qemu/README.md`.

## Rules that do not bend

- Done means `bash scripts/gate.sh <subsys>` passes. Report nothing else as
  success, and report a pass with what it did not test.
- Work on `auto/<subsys>`. That branch must not touch `scripts/`, the
  shared tools (`models/trace-validated/*.sh|*.py`, `tracing/tracelib.py`,
  `trace_to_tla.py`, `mutate_trace.py`), `qemu/box.sh`, another subsystem
  or an existing golden trace. The gate's `protected` check enforces it. A
  shared tool that needs changing goes on `infra/<topic>` with
  `scripts/gate-selftest.sh` and every subsystem's gate run there, as its
  own PR. Do not work around a tool inside the subsystem.
- Push branches and open PRs. Never merge, never push to `master`, send
  nothing to a list or a person.
- Builds, VMs and TLC run niced, at most 8 build jobs and 4 vCPUs
  (`CPUS=4`), when the machine is shared.
- The exit code of `qemu/run-vm-trace.sh` is not a verdict, and neither is
  the harness's "CONFORMS" line.

## 0. Before starting

`git fetch`, branch from `origin/master` (a local `master` may be stale),
and run `bash scripts/gate.sh qgroup`. If an existing gate does not pass,
stop: nothing built on top can be trusted.

## 1. Choose the subsystem

The replay method fits a subsystem that has:

- an ioctl-driven lifecycle with a worker or kthread and a few flags,
  counters and locks, one instance per filesystem;
- a known, fixed, lifecycle-level bug whose fix is one predicate or one
  lock, so one boolean constant can mirror it;
- entry points that are real symbols in the built kernel;
- a trace of hundreds to low thousands of events. Per-object locks with
  hundreds of instances, or functions that fire per bio or per extent, do
  not fit.

For each candidate collect, with file:line at the pinned commit: the state
and locks; the lifecycle functions as lists of critical sections; which
functions can be probed; candidate bugs with commit hashes; how many tasks
are inside the state machine at once. Reading three candidates in parallel
with one read-only agent each works; verify afterwards, yourself, that
every commit hash exists (`git log -1`, `git merge-base --is-ancestor`),
that the fix's diff is what was claimed, and that the probe targets are in
`System.map`.

Probe-ability, in this order:

1. The function is a `t` or `T` symbol in
   `~/qemu-btrfs/build-debug/System.map`. A static function is usually
   inlined and absent. A static function whose address is taken (a work
   function, a kthread entry) is present.
2. A non-static function can still be inlined into a caller in the same
   file, and then its probe does not fire for that caller. Check with
   `objdump -dr <file>.o` that the caller contains a call to the symbol.
   Functions called across files are safe.
3. An inlined ioctl handler can be traced at `btrfs_ioctl` with a filter on
   the command number.

Choosing is the user's decision. Present the comparison and a
recommendation and wait.

## 2. Write the model

- One action per critical section or per stretch between two traced
  events, named after the traced function. Every action has a comment
  with "observable: <EventName>" or "internal: ...", and file:line.
- Lock ownership is a variable. A section that takes and releases a lock
  with no event inside is one action; a lock held across events is an
  owner variable that the actions in between require.
- A `wait_event` is a guard on its condition, unless a lost wakeup is the
  bug you are after; then model check, sleep and wake separately.
- Lockless reads are their own action, so the model checker can put other
  tasks' writes before and after them.
- The fix constant selects between the pre-fix and post-fix code of one
  upstream commit. Quote both versions in a comment next to it. If the old
  code has a case the model cannot produce, say so there.
- The bug must emerge. Prefer invariants that restate the kernel's own
  `ASSERT`s and `BUG_ON`s on the state in which that line is about to run
  (`pc[t] = "about_to_assert" => condition`). Never set a "bug happened"
  variable from an action whose only purpose is to set it.
- State what is not modelled, and why, in the module header.
- Every action must end in an `UNCHANGED` conjunct: `coverage_report.py`
  finds actions by it. With more than a handful of variables, generate the
  action text from a table so the frames cannot be wrong, and commit only
  the generated module.
- Define `Observable(t, a)`, `Internal(t)` (or `Internal`),
  `ObservableNames`, `Next`, `Spec`, as the existing models do.

Run the buggy and fixed configurations directly while writing:

```bash
bash models/trace-validated/tlc.sh models/trace-validated/<subsys> \
     -config <Model>_buggy.cfg <Model>.tla
```

Compare the counterexample with the fix's commit message. If the trail is
not the scenario the commit describes, the model found something else:
understand it before going on. Then check the fixed configuration with one
task more than the buggy one needs.

Anything the fixed model reaches that looks wrong is a candidate finding.
Give it a witness configuration (an invariant expected to fail) and wait
for a trace before believing it.

## 3. Tracer and workload

- `tracing/bpftrace/btrfs_<subsys>.bt`: one JSON line per event with `ts`,
  `tid`, `comm`, `fs` (the `fs_info` pointer) and `action`. Entry probes
  read `fs` from the arguments; return probes read a per-tid stash.
- The converter keeps only task and action. A return value that selects a
  branch of the model goes into the event name (`X_Done`,
  `X_DoneNotConn`). Keep the `_Enter` and `_Done` suffixes where you can:
  the mutation operators look for them.
- A kthread or worker with a changing tid that is one model process goes
  under `trace.fixed_tasks`. If each incarnation can simply be a new task,
  leave it as `t<tid>`.
- Do not trace per-extent or per-bio functions.
- The workload goes in `workloads/<subsys>/workload.sh <mount>
  <duration>`. First the ordinary sequences, once each, with btrfs-progs;
  then the timing-dependent ones in a loop. For races between two ioctls,
  a small Python helper with raw ioctls from threads hits windows that
  separate processes rarely do.
- Size the data so one operation takes about a second. An operation that
  takes tens of seconds leaves no time for the timing-dependent phase.
- Never retry a traced call in a tight loop. Poll with something that is
  not traced. One such loop produced 770,000 events and TLC ran out of
  memory loading them.
- Register the subsystem in `workloads/run_trace_check.sh` (`BT_SCRIPT`,
  `WORKLOAD_CMD`) and, if it needs its own mkfs, in `qemu/guest-run.sh`.
  Neither file is protected.

Capture:

```bash
CPUS=4 NDISKS=1 nice -n 10 bash qemu/run-vm-trace.sh <subsys> 60 kprobe > log 2>&1
```

Then look at `bpftrace.log` (attach errors, "Lost"), the event counts per
action, the workload's own output, and `dmesg.txt` for BUG, WARNING and
assertion lines. The "Attempted to kill init" panic at the very end of the
guest console is the VM shutting down.

## 4. Replay and the divergence loop

The replay spec extends the model and the generated `<TraceSpec>Data`
module and defines `TraceNotDone`. Choose how unobserved steps are
scheduled:

- **All tasks' internal steps allowed at any time** (balance). Correct by
  construction. Affordable when every operation begins with an observable
  event, so idle tasks have nothing to do and only the tasks inside an
  operation interleave.
- **Pinned to the task that owns the next event, plus named cross-task
  handoffs** (qgroup). Needed when idle tasks have unobserved steps or
  hundreds of tasks interleave. Every effect of one task on another that
  happens between the first task's events needs a named handoff. A missing
  one shows as a divergence several events after its cause: when bisecting
  lands on an event that looks fine, look back for the last point where
  another task's state mattered.

```bash
bash models/trace-validated/validate-trace.sh <subsys> <trace.jsonl> [max_events]
COVERAGE=1 PROBES=1 bash models/trace-validated/validate-trace.sh <subsys> <trace.jsonl>
```

On a divergence, bisect with `max_events` to the first rejected prefix,
print the events around it with relative timestamps, and decide which it
is: the model is wrong about the kernel; the tracer or the replay setup is
wrong; or the kernel does something no reading of the code explains. Fix
the first two. Write up the third under `findings/` in the style of the
existing ones, check for-next and the list for an existing fix or report,
and tell the user. Do not report it anywhere.

One entry in `<subsys>/JOURNAL.md` per divergence or surprise: what
happened, the cause, what changed. Include the ones that were your own
mistake. If the model never diverged, say so plainly; it means the replay
taught the model nothing, and the README has to carry that.

"TLC ERROR OR INCONCLUSIVE" is not a divergence: read
`.work/<subsys>/validate/validate.log`.

When a result surprises you (an outcome the model should not allow, yet
the trace is accepted), print that part of the trace before theorising.
Twice in the balance pass the answer was in the `ret` field.

## 5. Manifest, golden traces, mutation, coverage

- `bash scripts/add-golden.sh <subsys> <results-dir> <name>` copies and
  replays the capture and prints the manifest entry. Golden traces are
  add-only.
- The gate's `parse` check needs one golden trace; until then use
  `--only configs` and `--only tracer`.
- `configs`: the buggy configuration violating the named invariant, the
  same file with the fix constant overridden running clean, the fixed
  configuration with its state count, and each witness.
- `mutation.causal_pairs`: only pairs where the k-th effect cannot precede
  the k-th cause. If two effects can share one cause, the pair is wrong
  and will produce a legal mutant.
- `coverage.unexercised` needs a reason per action and is a debt. Prefer
  extending the workload. `coverage.derived` subtracts evaluation counts
  and is meaningful only under pinned replay; leave it empty otherwise.
- Witness probes (`<TraceSpec>_probe_*.cfg`) answer "is the trace
  consistent with entering this window". Say in the README when a probe
  cannot distinguish the window from its neighbour.

Then the full gate. Write the subsystem README: the bug and its trail, the
invariants, how the replay differs from the other subsystems, a table of
what is observable and why the rest is not, findings, and what the pass
did not test. Add the subsystem to the tables in the top-level README and
in `models/trace-validated/README.md`.

## 6. Independent review, then the PR

Start a fresh agent that may read only the model and its configurations,
the manifest, the kernel tree (with its history) and `System.map`. Tell it
not to read the README, the journal, the findings or the tracer. Ask:

1. Is the bug emergent or asserted?
2. Does each action match the code it cites?
3. Is the fix constant the real fix?
4. Is anything observable modelled as internal without a stated reason?

Ask for a verdict per question, findings with file:line, and a list of
defects that should block. While it runs, do not switch branches in the
tree it is reading; use a worktree for other work.

Put its answer in the PR body unedited. If it names blocking defects, fix
them, rerun the gate, and say in the PR what changed after the review; do
not edit the review. The PR body also states the gate result, what the
pass did not test, and anything found about the shared tools.

## 7. Afterwards

Update `BACKLOG.md`. If the pass needed something this file does not say,
or this file was wrong, fix it on an `infra/` branch.
