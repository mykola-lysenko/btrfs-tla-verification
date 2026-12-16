# Trace-validated models

Each subdirectory is one btrfs subsystem modelled in TLA+ and checked against
the running kernel. A subsystem is **done when `scripts/gate.sh <subsys>`
passes**, and not before; nothing else in this repository decides that.

| Subsystem | What it covers | Status |
|---|---|---|
| [`qgroup/`](qgroup/README.md) | Quota enable / disable / rescan / unmount. CVE-2025-39759 emerges from the pre-fix config; so does a v7.4 regression. | gate passes |
| [`balance/`](balance/README.md) | Balance start / pause / resume / cancel. The race fixed by b19c98f237cd emerges from the pre-fix config. | gate passes |

## What makes a model trace-validated

The models under `legacy/` state their bug as an assignment
(`crash_uaf' = TRUE` when a node is freed), so the model checker "finding"
it proves nothing. A model here has to meet four conditions instead:

1. **The bug emerges.** The model encodes the kernel's locks and control
   flow. The buggy and the fixed configuration differ by one constant that
   mirrors the real fix, and the violation appears only without it.
2. **Real traces replay.** A kprobe trace of the running kernel is an
   accepted behaviour of the model: every observed event is matched, in
   order, with unobserved model steps in between.
3. **Illegal traces do not.** Mutants of a real trace that the kernel cannot
   produce (same-task events swapped, an entry dropped, an exit duplicated,
   an effect moved before its cause) are all rejected. Without this, a model
   that allows everything would pass condition 2.
4. **The traces reach the model.** Every action of the model is exercised by
   some reference trace, or its absence is stated with a reason.

## Layout

```
models/trace-validated/
  <subsys>/
    subsystem.json            the manifest: everything the gate checks
    <Model>.tla               the model
    <Model>_*.cfg             its configurations (buggy, fixed, witnesses)
    <TraceSpec>.tla, .cfg     the replay spec
    <TraceSpec>_probe_*.cfg   optional witness probes
    README.md                 mechanism, findings, what replay taught
  validate-trace.sh           replay one trace
  mutation-test.sh            mutate one trace, replay every mutant
  coverage_report.py          which actions a replay exercised
  tlc.sh                      run TLC or SANY inside the rootfs
tracing/
  bpftrace/btrfs_<subsys>.bt  the kprobe script that produces the trace
  trace_to_tla.py             trace -> TLA+ data module
  mutate_trace.py             trace -> illegal mutants
  tracelib.py                 manifest and trace loading shared by the above
traces/golden/<subsys>/<name>/
  trace.jsonl.gz              a reference trace
  bpftrace.log                the tracer's stderr from that capture
  SOURCE                      the capture it was copied from
scripts/
  gate.sh                     the verdict
  gate-selftest.sh            checks that the gate rejects seeded defects
  add-golden.sh               copy a capture into traces/golden/
status/<subsys>.json          record of the last full gate run
```

## The gate

```bash
bash scripts/gate.sh qgroup                    # full run, about 2 minutes
bash scripts/gate.sh qgroup --only configs     # one check while developing
```

| Check | Holds when |
|---|---|
| `parse` | the model and the trace spec parse |
| `configs` | each configuration in the manifest gives its declared outcome: a named invariant violated, or a clean run (with the declared state count, if one is given) |
| `golden` | each golden trace matches its checksum and event count and is accepted |
| `mutation` | for each golden trace marked `"mutation": true`, every mutant is rejected and both unmutated controls are accepted |
| `coverage` | every model action is exercised by some golden trace or is listed under `coverage.unexercised` with a reason; a waiver for an action that is exercised fails too |
| `tracer` | every probe target of the kprobe script is a function symbol in the built kernel's `System.map`, every observable action is emitted by the script, and no golden capture's `bpftrace.log` reports lost events |
| `protected` | the branch does not change the gate, the shared tools, another subsystem, or an existing golden trace. Branches named `infra/*` are exempt: that is where such changes belong. |

A full run writes `status/<subsys>.json`. That file is a record, not
evidence. Anyone who needs the verdict runs the gate.

What the gate does not show: that the model's actions match the kernel code
they cite, or that the fix constant is the real fix. Those need a reader.
The `protected` check is also only as trustworthy as the copy of the gate
being run, so review a subsystem branch with the gate from `master`.

`scripts/gate-selftest.sh` seeds one defect at a time into a copy of the
tree (a flipped fix constant, a removed guard, a swapped event pair, an
altered trace, a renamed probe target, an edit to the gate from a subsystem
branch, and others) and checks that the gate fails each one. Run it after
changing the gate or a shared tool.

## The manifest

`<subsys>/subsystem.json`:

| Key | Meaning |
|---|---|
| `name` | the directory name |
| `model`, `trace_spec`, `trace_cfg` | module names (no `.tla`) and the replay configuration |
| `kernel_files` | kernel sources the model was read from |
| `kprobe_script`, `workload` | repo paths of the tracer and the workload that drives it |
| `trace.observable` | actions kept from a trace; everything else is dropped |
| `trace.fixed_tasks` | model process -> the actions only it performs (a kworker or kthread). Other events belong to user task `t<tid>`. |
| `trace.group_by`, `trace.group_active_actions` | event field that separates independent instances of the state machine, and the actions that mark an instance worth replaying |
| `trace.kernel_constants` | `{name, true_since, why}`: a boolean written into the data module, TRUE when the trace's kernel is at least `true_since` |
| `mutation.per_op` | mutants per operator |
| `mutation.causal_pairs` | `{cause, effect}`: the k-th `effect` cannot precede the k-th `cause` |
| `configs[]` | `{cfg, constants?, tlc_args?, expect}`. `constants` overrides `CONSTANT X = ...` lines of the file for this run. `expect` is `{"violates": "Inv"}` or `{"clean": true, "distinct_states"?: N}`. |
| `golden_traces[]` | `{name, path, kernel, events, sha256, mutation?, group?}` |
| `coverage.unexercised` | action -> why no golden trace reaches it |
| `coverage.non_actions`, `coverage.derived` | report details; see `coverage_report.py` |

The trace spec must define `TraceNotDone` and extend the generated module
`<TraceSpec>Data`, which defines `Trace` (a sequence of
`[task, action]` records), `TraceUserTasks` and the kernel constants.

## Working on one trace

```bash
# capture (boots the kernel in QEMU; see qemu/README.md)
bash qemu/run-vm-trace.sh qgroup 60 kprobe

# replay; add a number to replay only that many events and bisect a divergence
bash models/trace-validated/validate-trace.sh qgroup workloads/results/qgroup_<TS>/trace.jsonl
COVERAGE=1 PROBES=1 bash models/trace-validated/validate-trace.sh qgroup <trace>

# negative validation
bash models/trace-validated/mutation-test.sh qgroup <trace>

# promote a capture to a golden trace (prints the manifest entry to add)
bash scripts/add-golden.sh qgroup workloads/results/qgroup_<TS> <name>
```

The replay verdict comes from the pseudo-invariant `TraceNotDone`: TLC
reporting it violated means some branch consumed the whole trace
(ACCEPTED); TLC finishing with no error means every branch got stuck
(DIVERGENCE). TLC runs with `-deadlock` because ambiguous events fork the
replay and the wrong branch is expected to die.

The exit code of `run-vm-trace.sh` is not a verdict. It comes from the old
inline detector in the bpftrace script, which for qgroup fires on fixed
kernels too.

## Requirements

- the rootfs from `qemu/build-rootfs.sh` (has Java; see `qemu/README.md`)
- `~/qemu-btrfs/tlc/tla2tools.jar` (TLC 2.19+):
  `curl -L -o ~/qemu-btrfs/tlc/tla2tools.jar https://github.com/tlaplus/tlaplus/releases/latest/download/tla2tools.jar`
- for the `tracer` check, a built kernel at `~/qemu-btrfs/build-debug`
  (`qemu/build-kernel.sh`) or `KSRC`
