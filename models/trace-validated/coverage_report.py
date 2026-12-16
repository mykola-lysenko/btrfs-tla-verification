#!/usr/bin/env python3
"""Transition-coverage report for a trace-validation run.

Answers: which actions of the subsystem's model did the replayed trace
actually exercise?  "TRACE ACCEPTED" alone only says the model can explain
the trace; this report says how much of the model the trace vouches for.

Reads the TLC log of a validate-trace.sh run made with `-coverage 1`.
TLC attributes evaluation counts to line/col ranges of the spec; this script
maps each range back to the enclosing action definition.  An action counts
as FIRED only if its final UNCHANGED conjunct was evaluated (a count on the
guard line alone means the action was considered but never taken).

From the manifest (section "coverage"):
  non_actions  operators that contain UNCHANGED but are not actions
  derived      branch splits: {"label", "a", "b"} prints fired[a] - fired[b]
               (b omitted: fired[a])

Usage:
  coverage_report.py <subsys> <tlc.log> [--tracedata Data.tla] [--json OUT]

Exit code: 0 always (this is a report; scripts/gate.sh applies thresholds).
"""
import argparse
import json
import re
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent / "tracing"))
import tracelib  # noqa: E402

DEF_RE = re.compile(r"^([A-Za-z][A-Za-z0-9_]*)\s*(?:\([^)]*\))?\s*==")
# Top-level coverage entries (sub-expression lines are prefixed with '|').
ENTRY_RE = re.compile(
    r"^\s*(?:<(?P<name>\w+) )?line (?P<line>\d+), col \d+ to line \d+, col \d+"
    r" of module (?P<module>\w+)(?: \([\d ]+\))?>?: (?P<count>\d+)(?::\d+)?\s*$")


def scan_defs(model_path, non_actions):
    """[(name, start_line, end_line, fire_line)] for every action operator.

    fire_line = line of the last UNCHANGED in the body: evaluated iff the
    action was actually taken (every action's final conjunct is UNCHANGED).
    """
    lines = Path(model_path).read_text().splitlines()
    starts = [(i + 1, m.group(1)) for i, ln in enumerate(lines)
              if (m := DEF_RE.match(ln))]
    defs = []
    for (start, name), (nxt, _) in zip(starts, starts[1:] + [(len(lines) + 1, "")]):
        if name in non_actions:
            continue
        body = range(start, nxt)
        unchanged = [n for n in body if n <= len(lines) and "UNCHANGED" in lines[n - 1]]
        if not unchanged:
            continue   # not an action (no frame conjunct)
        defs.append((name, start, nxt - 1, unchanged[-1]))
    return defs


def parse_coverage(log_path, module):
    """{line -> count} from the LAST coverage block, `module` entries only."""
    text = Path(log_path).read_text(errors="replace")
    blocks = text.split("The coverage statistics")
    if len(blocks) < 2:
        sys.exit(f"no coverage block in {log_path} (was TLC run with -coverage 1?)")
    counts = {}
    for ln in blocks[-1].splitlines():
        if ln.lstrip().startswith("|"):
            continue
        m = ENTRY_RE.match(ln)
        if m and m.group("module") == module:
            line, n = int(m.group("line")), int(m.group("count"))
            counts[line] = max(counts.get(line, 0), n)
    return counts


def trace_action_counts(tracedata_path):
    if not tracedata_path or not Path(tracedata_path).exists():
        return None
    return Counter(re.findall(r'action \|-> "(\w+)"', Path(tracedata_path).read_text()))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("subsys")
    ap.add_argument("log")
    ap.add_argument("--tracedata", default=None)
    ap.add_argument("--json", default=None)
    args = ap.parse_args()

    man = tracelib.load_manifest(args.subsys)
    cfg = man.get("coverage", {})
    model = tracelib.subsys_dir(args.subsys) / f"{man['model']}.tla"
    defs = scan_defs(model, set(cfg.get("non_actions", [])))
    cov = parse_coverage(args.log, man["model"])

    fired = {}
    for name, start, end, fire_line in defs:
        fired[name] = cov.get(fire_line, 0)

    order = [name for name, *_ in defs]
    exercised = [n for n in order if fired[n] > 0]
    missed = [n for n in order if fired[n] == 0]

    print("== Transition coverage (evaluation counts; 0 = never taken) ==")
    width = max(len(n) for n in order)
    for name in order:
        mark = "" if fired[name] else "   << NEVER EXERCISED"
        print(f"  {name:<{width}}  {fired[name]:>6}{mark}")
    print(f"\n== {len(exercised)}/{len(order)} model actions exercised by this trace ==")
    if missed:
        print("  never exercised: " + ", ".join(missed))

    # Branch splits derivable from action-flow arithmetic (an action's count
    # minus its sole successor's count = times the other branch was taken).
    derived = cfg.get("derived", [])
    if derived:
        print("\n== Derived branch coverage ==")
        w = max(len(d["label"]) for d in derived)
        for d in derived:
            n = fired.get(d["a"], 0) - (fired.get(d["b"], 0) if d.get("b") else 0)
            print(f"  {d['label']:<{w}} : {n}" + (f"   <- {d['note']}" if d.get("note") else ""))

    trace = trace_action_counts(args.tracedata)
    if trace:
        print("\n== Observable events in trace ==")
        for a, n in sorted(trace.items()):
            print(f"  {a:<28} {n:>6}")

    if args.json:
        Path(args.json).write_text(json.dumps(
            {"actions": order, "fired": fired, "events": dict(trace or {})}, indent=1))


if __name__ == "__main__":
    main()
