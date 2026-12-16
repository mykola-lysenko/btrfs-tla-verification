"""Shared helpers for the trace-validation tools.

Everything subsystem-specific comes from the subsystem's manifest,
models/trace-validated/<subsys>/subsystem.json; see
models/trace-validated/README.md for the schema.
"""
import gzip
import json
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SUBSYS_ROOT = REPO / "models" / "trace-validated"


def subsys_dir(subsys, root=None):
    return Path(root or SUBSYS_ROOT) / subsys


def load_manifest(subsys, root=None):
    path = subsys_dir(subsys, root) / "subsystem.json"
    if not path.exists():
        sys.exit(f"no manifest at {path}")
    m = json.loads(path.read_text())
    if m.get("name") != subsys:
        sys.exit(f"{path}: name is {m.get('name')!r}, expected {subsys!r}")
    return m


def open_trace(path):
    path = str(path)
    if path.endswith(".gz"):
        return gzip.open(path, "rt", errors="replace")
    return open(path, errors="replace")


def load_events(path, manifest):
    """(events, n_unparseable): the manifest's observable events, file order."""
    observable = set(manifest["trace"]["observable"])
    events, skipped = [], 0
    with open_trace(path) as f:
        for line in f:
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                e = json.loads(line)
            except json.JSONDecodeError:
                skipped += 1
                continue
            if e.get("action") in observable:
                events.append(e)
    return events, skipped


def select_group(events, manifest, want=None, log=print):
    """Pick one independent state machine out of a trace.

    trace.group_by names an event field (qgroup: "fs", the fs_info pointer)
    whose values each identify a separate instance of the modelled state
    machine. Default choice: the group containing any of
    trace.group_active_actions, largest first. Traces without the field form
    one group.
    """
    field = manifest["trace"].get("group_by")
    if not field:
        return events
    active_set = set(manifest["trace"].get("group_active_actions", []))
    groups = {}
    for e in events:
        groups.setdefault(str(e.get(field, "?")), []).append(e)
    if len(groups) <= 1 and not (want and want in groups):
        if want:
            sys.exit(f"group {want} not in trace")
        return events

    def is_active(evs):
        return any(e["action"] in active_set for e in evs)

    for key, evs in sorted(groups.items(), key=lambda kv: -len(kv[1])):
        log(f"{field} {key}: {len(evs)} events" + (" (active)" if is_active(evs) else ""))
    if want:
        if want not in groups:
            sys.exit(f"group {want} not in trace")
        chosen = groups[want]
    else:
        active = [g for g in groups.values() if is_active(g)]
        chosen = max(active or groups.values(), key=len)
    log(f"validating {field} {chosen[0].get(field, '?')} "
        f"({len(chosen)} of {len(events)} events)")
    return chosen


def task_mapper(manifest):
    """event -> model task name.

    trace.fixed_tasks maps a model process to the actions it alone performs
    (a kworker or kthread whose tid varies or does not matter); every other
    event belongs to user task "t<tid>".
    """
    fixed = {a: task for task, actions in manifest["trace"].get("fixed_tasks", {}).items()
             for a in actions}

    def task(e):
        return fixed.get(e["action"]) or f"t{e['tid']}"
    return task


def fixed_task_names(manifest):
    return set(manifest["trace"].get("fixed_tasks", {}))


def parse_kernel(s):
    m = re.match(r"(\d+)\.(\d+)", str(s))
    if not m:
        sys.exit(f"cannot parse kernel version {s!r} (want X.Y)")
    return int(m.group(1)), int(m.group(2))


def kernel_from_dmesg(trace_path):
    """(major, minor) from the dmesg.txt beside the trace, or None."""
    dmesg = Path(trace_path).resolve().parent / "dmesg.txt"
    if dmesg.exists():
        m = re.search(r"Linux version (\d+)\.(\d+)", dmesg.read_text(errors="replace"))
        if m:
            return int(m.group(1)), int(m.group(2))
    return None


if __name__ == "__main__":
    # tracelib.py get <subsys> <key>: print one top-level manifest value
    # (for the shell tools).
    if len(sys.argv) != 4 or sys.argv[1] != "get":
        sys.exit("usage: tracelib.py get <subsys> <key>")
    print(load_manifest(sys.argv[2])[sys.argv[3]])
