# btrfs TLA+ trace validation

TLA+ models of btrfs subsystems that are checked against the running Linux
kernel. A model here is accepted only if a known bug emerges from it without
being written in, real kernel traces replay against it, and traces the
kernel cannot produce are rejected.

## State

| Subsystem | Result | Gate |
|---|---|---|
| [qgroup lifecycle](models/trace-validated/qgroup/README.md) | CVE-2025-39759 emerges as a 22-step counterexample and is absent with the fix. Four reference traces replay (kernels 7.1-rc7 and 7.4-rc6). All 67 illegal mutants are rejected. Replaying a 7.4-rc6 trace exposed a regression, reproduced on that kernel: [findings](findings/2026-12-qgroup-stuck-rescan-flag.md). | passes |
| [balance lifecycle](models/trace-validated/balance/README.md) | The race fixed by b19c98f237cd emerges as a 22-state counterexample and is absent with the fix. One reference trace replays (7.4-rc6, 1,516 events, all 46 actions). All 24 illegal mutants are rejected. The model and the trace show a resume deleting a paused balance on the current kernel: [findings](findings/2026-12-balance-resume-during-pause.md). | passes |

The write-up of the method and of what it has and has not shown is
[`reports/btrfs_trace_validation_report.md`](reports/btrfs_trace_validation_report.md).

## The method

1. Read one subsystem's code and write a model of its locks and control
   flow, one action per critical section, named after the kernel function
   it stands for. The buggy and the fixed configuration differ by one
   constant that mirrors the real fix.
2. Trace those functions in a running kernel with kprobes, under a workload
   and under xfstests.
3. Replay the trace against the model with TLC. Every divergence is either
   a mistake in the model or a change in the kernel, and both are worth
   knowing.
4. Mutate the trace into orderings the kernel cannot produce and check that
   the model rejects each one.
5. Measure which model actions the traces exercise.

`scripts/gate.sh <subsys>` runs all of that from a manifest and gives one
verdict. Details, the manifest format and the checks are in
[`models/trace-validated/README.md`](models/trace-validated/README.md).

## Layout

```
models/trace-validated/   the models, one directory per subsystem, and the replay tools
traces/golden/            reference traces the gate replays
scripts/                  gate.sh, its self-test, add-golden.sh
status/                   record of the last gate run per subsystem
tracing/                  bpftrace scripts, trace conversion and mutation, window scanner
workloads/                workloads that drive the traced code paths; reproducers
qemu/                     the runtime: rootfs, kernel build, VM runners (no docker, no root)
findings/                 candidate kernel bugs, with evidence and upstream state
reports/                  write-ups
legacy/                   the first, circular attempt; see legacy/README.md
```

## Running it

Everything runs unprivileged on a Linux host with KVM and bubblewrap.
[`qemu/README.md`](qemu/README.md) describes the one-time setup: a rootfs
with the toolchain, bpftrace, btrfs-progs, Java and xfstests, and a btrfs
kernel built from git.

```bash
bash scripts/gate.sh qgroup                   # the verdict, about 2 minutes

bash qemu/run-vm-trace.sh qgroup 60 kprobe    # capture a fresh trace in a VM
bash models/trace-validated/validate-trace.sh qgroup workloads/results/qgroup_<TS>/trace.jsonl
```

## Legacy

The repository started as 26 TLA+ models and eight reports that claimed to
verify btrfs. Those models assert their bugs instead of deriving them and
were never compared with a kernel. They are kept under `legacy/` with an
explanation, and nothing current depends on them. The tracing kit from that
period was repaired and is still in use; the per-subsystem bpftrace scripts,
checkers and workloads other than qgroup's are starting points, not
validated tools.

## License

The TLA+ models and tracing scripts in this repository are released under the MIT License.
The Linux kernel source referenced in comments is GPL-2.0.
