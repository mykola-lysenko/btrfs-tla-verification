# Legacy: the circular models

This directory holds the project's first attempt, kept for reference. Do
not build on it and do not cite its results.

- `models/track-*`: 26 TLA+ models across the btrfs subsystems.
- `reports/`: the eight reports written about them.

## Why it was retired

Each model states its bug as an assignment. A typical line is

    crash_uaf' = IF node_state = "Freed" THEN TRUE ELSE crash_uaf

so the "buggy" configuration reaches the bad state because the model says
so, and the "fixed" configuration avoids it because a guard was added to the
same line. TLC finding the counterexample confirms that the model was
written the way it was written. Nothing connects the models to the kernel:
no action was derived from the code's locking, and no kernel execution was
ever compared against them. They cannot find a bug nobody put in.

The reports present those runs as verification of btrfs. They are not.

## What replaced it

`models/trace-validated/`: models in which the bug emerges from the
kernel's own lock discipline, which are replayed against kprobe traces of
the running kernel, and which have to pass `scripts/gate.sh`. See
`models/trace-validated/README.md`.

## What is still useful here

The models are a list of invariants worth watching per subsystem, and of
the CVEs that motivated them. The tracing kit that was written alongside
(`tracing/bpftrace/`, `tracing/checkers/`, `workloads/`) is not legacy: it
was repaired and is what the trace-validated work is built on.
