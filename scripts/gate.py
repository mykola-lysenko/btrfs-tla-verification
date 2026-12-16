#!/usr/bin/env python3
"""The gate: one pass/fail verdict for a trace-validated subsystem.

Usage: scripts/gate.sh <subsys> [--only CHECK[,CHECK...]] [--base REF]

Everything it checks is declared in
models/trace-validated/<subsys>/subsystem.json. All seven checks must hold:

  parse      the model and the trace spec parse (SANY)
  configs    each model config gives its declared outcome
  golden     every golden trace is intact and ACCEPTED
  mutation   every illegal mutant is rejected, every control accepted
  coverage   every model action is exercised by some golden trace, or is
             listed in coverage.unexercised with a reason
  tracer     every probe target is a function symbol in the built kernel,
             every observable action is emitted by the probe script, and no
             golden capture lost events
  protected  the branch leaves the gate, the shared tools, other subsystems
             and existing golden traces alone (unless it is infra/*)

A full run writes status/<subsys>.json and exits 0 only if all pass. The
status file is a record of that run, not evidence: whoever needs the verdict
runs the gate.
--only runs a subset for development; it writes no status file and its
exit code covers only the checks run.

Env: KSRC         kernel build dir holding System.map
                  (default ~/qemu-btrfs/build-debug)
     GATE_BASE    ref the branch is compared to (default origin/master)
     TLC_TIMEOUT  seconds allowed per TLC run (default 3600)
     TLC_WORKERS, TLC_NICE, TLC_JAR: see models/trace-validated/tlc.sh
"""
import argparse
import datetime
import fnmatch
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "tracing"))
import tracelib  # noqa: E402

TV = REPO / "models" / "trace-validated"
CHECKS = ["parse", "configs", "golden", "mutation", "coverage", "tracer", "protected"]
TLC_TIMEOUT = int(os.environ.get("TLC_TIMEOUT", "3600"))

# Paths only an infra/* branch may change: the gate and the tools whose
# output it trusts.
SHARED_TOOLS = [
    "scripts/*",
    "models/trace-validated/*.sh", "models/trace-validated/*.py",
    "tracing/tracelib.py", "tracing/trace_to_tla.py", "tracing/mutate_trace.py",
    "qemu/box.sh",
]


def run(cmd, env=None, timeout=TLC_TIMEOUT):
    """(rc, combined output). A timeout is rc 124."""
    try:
        p = subprocess.run(cmd, cwd=REPO, env={**os.environ, **(env or {})},
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           text=True, errors="replace", timeout=timeout)
        return p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        out = e.stdout.decode(errors="replace") if isinstance(e.stdout, bytes) else (e.stdout or "")
        return 124, out + f"\n[gate] timed out after {timeout}s"


def git(*args):
    p = subprocess.run(["git", *args], cwd=REPO, stdout=subprocess.PIPE,
                       stderr=subprocess.DEVNULL, text=True)
    return p.returncode, p.stdout.strip()


class Gate:
    def __init__(self, subsys, base):
        self.subsys = subsys
        self.base = base
        self.man = tracelib.load_manifest(subsys)
        self.sdir = TV / subsys
        self.work = REPO / ".work" / subsys / "gate"
        shutil.rmtree(self.work, ignore_errors=True)
        self.work.mkdir(parents=True)
        self.fired = None      # union of per-trace action counts, set by golden
        self.actions = None

    # -- helpers ---------------------------------------------------------
    def spec_copy(self, name):
        d = self.work / name
        d.mkdir()
        for f in list(self.sdir.glob("*.tla")) + list(self.sdir.glob("*.cfg")):
            shutil.copy(f, d)
        return d

    def golden(self):
        out = []
        for g in self.man.get("golden_traces", []):
            p = Path(os.path.expanduser(g["path"]))
            out.append((g, p if p.is_absolute() else REPO / p))
        return out

    # -- checks ----------------------------------------------------------
    def check_parse(self):
        d = self.spec_copy("parse")
        errors = []
        gold = self.golden()
        if not gold:
            return False, {"errors": ["no golden_traces in the manifest"]}
        g, gpath = gold[0]
        rc, out = run([sys.executable, str(REPO / "tracing/trace_to_tla.py"), self.subsys,
                       str(gpath), "-o", str(d), "--max-events", "1",
                       "--kernel", str(g["kernel"])])
        if rc != 0:
            errors.append(f"trace_to_tla.py failed: {out.strip()[-300:]}")
        for mod in (self.man["model"], self.man["trace_spec"]):
            rc, out = run(["bash", str(TV / "tlc.sh"), "--sany", str(d), f"{mod}.tla"])
            # SANY exits 0 on errors; read its output, and require the
            # line it prints only once the module got through parsing
            bad = re.search(r"\*\*\* (Errors|Abort)|Semantic errors|Fatal error|"
                            r"Could not (parse|find)|Exception", out)
            if rc != 0 or bad or f"Semantic processing of module {mod}" not in out:
                errors.append(f"{mod}.tla does not parse: {out.strip()[-600:]}")
        return not errors, {"errors": errors}

    def check_configs(self):
        d = self.spec_copy("configs")
        results, ok = [], True
        if not self.man.get("configs"):
            return False, {"errors": ["no configs in the manifest"]}
        for i, c in enumerate(self.man["configs"]):
            cfg = d / c["cfg"]
            label = c["cfg"]
            if not cfg.exists():
                results.append({"config": label, "pass": False, "got": "missing file"})
                ok = False
                continue
            text = cfg.read_text()
            for name, val in c.get("constants", {}).items():
                text, n = re.subn(rf"(?m)^(CONSTANT\s+{re.escape(name)}\s*=\s*).*$",
                                  lambda m: m.group(1) + str(val), text)
                if n != 1:
                    results.append({"config": label, "pass": False,
                                    "got": f"cannot set constant {name} ({n} matches)"})
                    ok = False
                label += f" [{name}={val}]"
            run_cfg = d / f"gate_{i}.cfg"
            run_cfg.write_text(text)
            rc, out = run(["bash", str(TV / "tlc.sh"), str(d), *c.get("tlc_args", []),
                           "-config", run_cfg.name, f"{self.man['model']}.tla"])
            (d / f"gate_{i}.log").write_text(out)
            m = re.search(r"Invariant (\w+) is violated", out)
            distinct = re.findall(r"(\d+) distinct states found", out)
            got = {}
            if m:
                got["violates"] = m.group(1)
                got["trace_states"] = len(re.findall(r"(?m)^State \d+:", out))
            elif "Model checking completed. No error has been found" in out:
                # (the state count of a violating run depends on thread
                # timing, so it is recorded for clean runs only)
                got["clean"] = True
                got["distinct_states"] = int(distinct[-1]) if distinct else None
            else:
                tail = [ln for ln in out.strip().splitlines() if ln.strip()][-3:]
                got["error"] = " | ".join(tail) or f"rc={rc}"
            exp = c["expect"]
            good = "error" not in got
            if "violates" in exp:
                good = good and got.get("violates") == exp["violates"]
            if exp.get("clean"):
                good = good and got.get("clean") is True
                if "distinct_states" in exp:
                    good = good and got["distinct_states"] == exp["distinct_states"]
            if "violates" not in exp and not exp.get("clean"):
                good = False
                got["error"] = "manifest expect must be {violates: X} or {clean: true}"
            results.append({"config": label, "expect": exp, "got": got, "pass": good})
            ok = ok and good
            print(f"    {'ok  ' if good else 'FAIL'} {label}: {json.dumps(got)}")
        return ok, {"results": results}

    def check_golden(self):
        results, ok = [], True
        fired, actions = {}, None
        for g, path in self.golden():
            r = {"name": g["name"], "pass": False}
            results.append(r)
            if not path.exists():
                r["got"] = f"missing: {path}"
                ok = False
                continue
            sha = hashlib.sha256(path.read_bytes()).hexdigest()
            if sha != g.get("sha256"):
                r["got"] = f"sha256 is {sha}, manifest says {g.get('sha256')}"
                ok = False
                continue
            covjson = self.work / f"coverage-{g['name']}.json"
            rc, out = run(["bash", str(TV / "validate-trace.sh"), self.subsys, str(path)],
                          env={"KERNEL": str(g["kernel"]), "COVERAGE_JSON": str(covjson),
                               "WORK_DIR": str(self.work / f"golden-{g['name']}"),
                               "PROBES": "0", "TRACE_CFG": "", "TRACE_GROUP": g.get("group", "")})
            (self.work / f"golden-{g['name']}.out").write_text(out)
            verdict = next((ln for ln in out.splitlines() if ln.startswith("RESULT:")), f"rc={rc}")
            m = re.search(r"all (\d+) events", verdict)
            r["got"] = verdict
            r["events"] = int(m.group(1)) if m else None
            good = rc == 0 and r["events"] == g.get("events")
            if rc == 0 and not good:
                r["got"] += f" — manifest says {g.get('events')} events"
            if good and covjson.exists():
                cov = json.loads(covjson.read_text())
                actions = cov["actions"]
                r["actions_exercised"] = sum(1 for a in actions if cov["fired"][a] > 0)
                for a in actions:
                    fired[a] = fired.get(a, 0) + cov["fired"][a]
            elif good:
                good = False
                r["got"] += " — no coverage report produced"
            r["pass"] = good
            ok = ok and good
            print(f"    {'ok  ' if good else 'FAIL'} {g['name']}: {r['got']}")
        if not results:
            return False, {"errors": ["no golden_traces in the manifest"]}
        if ok:
            self.fired, self.actions = fired, actions
        return ok, {"results": results}

    def check_mutation(self):
        results, ok = [], True
        targets = [(g, p) for g, p in self.golden() if g.get("mutation")]
        if not targets:
            return False, {"errors": ["no golden trace has \"mutation\": true"]}
        for g, path in targets:
            tsv = self.work / f"mutation-{g['name']}.tsv"
            rc, out = run(["bash", str(TV / "mutation-test.sh"), self.subsys, str(path)],
                          env={"KERNEL": str(g["kernel"]), "RESULT_TSV": str(tsv),
                               "TRACE_GROUP": g.get("group", "")},
                          timeout=TLC_TIMEOUT * 4)
            (self.work / f"mutation-{g['name']}.out").write_text(out)
            rows = [ln.split("\t") for ln in tsv.read_text().splitlines()] if tsv.exists() else []
            killed = sum(1 for _, e, v in rows if e == "REJECT" and v.startswith("PASS"))
            mutants = sum(1 for _, e, _ in rows if e == "REJECT")
            controls = sum(1 for _, e, v in rows if e == "ACCEPT" and v.startswith("PASS"))
            n_controls = sum(1 for _, e, _ in rows if e == "ACCEPT")
            good = (rc == 0 and mutants > 0 and killed == mutants
                    and n_controls > 0 and controls == n_controls)
            bad = [f"{n}: {v}" for n, _, v in rows if not v.startswith("PASS")]
            results.append({"name": g["name"], "pass": good, "mutants": mutants,
                            "killed": killed, "controls": n_controls,
                            "controls_accepted": controls, "failures": bad})
            ok = ok and good
            print(f"    {'ok  ' if good else 'FAIL'} {g['name']}: {killed}/{mutants} mutants "
                  f"killed, {controls}/{n_controls} controls accepted")
            for b in bad:
                print(f"         {b}")
        return ok, {"results": results}

    def check_coverage(self):
        if self.fired is None:
            return False, {"errors": ["needs a passing golden check in the same run"]}
        waived = self.man.get("coverage", {}).get("unexercised", {})
        never = [a for a in self.actions if self.fired[a] == 0]
        unexplained = [a for a in never if not str(waived.get(a, "")).strip()]
        stale = [a for a in waived if a not in never]
        unknown = [a for a in waived if a not in self.actions]
        detail = {"actions": len(self.actions),
                  "exercised": len(self.actions) - len(never),
                  "waived": sorted(set(never) - set(unexplained)),
                  "unexplained": unexplained,
                  "stale_waivers": stale}
        print(f"    {detail['exercised']}/{detail['actions']} actions exercised, "
              f"{len(detail['waived'])} waived")
        if unexplained:
            print("    not exercised and not in coverage.unexercised: " + ", ".join(unexplained))
        if stale:
            print("    waived but exercised (or not an action), remove: " + ", ".join(stale))
        return not unexplained and not stale and not unknown, detail

    def check_tracer(self):
        errors = []
        script = REPO / self.man["kprobe_script"]
        if not script.exists():
            return False, {"errors": [f"missing {script}"]}
        text = script.read_text()
        targets = set()
        for m in re.finditer(r"(?m)^\s*((?:(?:kprobe|kretprobe|fentry|fexit):[\w.]+\s*,?\s*)+)", text):
            targets.update(re.findall(r"(?:kprobe|kretprobe|fentry|fexit):([\w.]+)", m.group(1)))
        if not targets:
            errors.append(f"no kprobe/fentry targets found in {script.name}")
        ksrc = Path(os.environ.get("KSRC", Path.home() / "qemu-btrfs/build-debug"))
        smap = ksrc / "System.map"
        if not smap.exists():
            errors.append(f"no {smap}: build the kernel (qemu/build-kernel.sh) or set KSRC")
            missing = []
        else:
            syms = {ln.split()[2] for ln in smap.read_text().splitlines()
                    if len(ln.split()) == 3 and ln.split()[1] in "tT"}
            missing = sorted(targets - syms)
            if missing:
                errors.append("not a function symbol in the built kernel (renamed, removed "
                              "or inlined): " + ", ".join(missing))
        unemitted = [a for a in self.man["trace"]["observable"] if f'"{a}"' not in text
                     and f"\\\"{a}\\\"" not in text]
        if unemitted:
            errors.append(f"observable actions {script.name} never emits: " + ", ".join(unemitted))
        for g, path in self.golden():
            log = path.parent / "bpftrace.log"
            if not log.exists():
                errors.append(f"{g['name']}: no bpftrace.log beside the trace")
            elif re.search(r"(?i)\blost\b", log.read_text(errors="replace")):
                errors.append(f"{g['name']}: bpftrace.log reports lost events")
        return not errors, {"probe_targets": sorted(targets), "kernel_build": str(ksrc),
                            "errors": errors}

    def check_protected(self):
        rc, branch = git("rev-parse", "--abbrev-ref", "HEAD")
        rc, mb = git("merge-base", self.base, "HEAD")
        if rc != 0:
            return False, {"errors": [f"cannot find merge base with {self.base}"]}
        _, diff = git("diff", "--name-status", "--no-renames", mb)
        _, untracked = git("ls-files", "-o", "--exclude-standard")
        changed = [tuple(ln.split("\t", 1)) for ln in diff.splitlines() if "\t" in ln]
        changed += [("A", p) for p in untracked.splitlines()]
        me = self.subsys
        violations = []
        for st, p in changed:
            parts = p.split("/")
            why = None
            if any(os.path.dirname(p) == os.path.dirname(pat)
                   and fnmatch.fnmatch(os.path.basename(p), os.path.basename(pat))
                   for pat in SHARED_TOOLS):
                why = "gate or shared tool"
            elif p.startswith("models/trace-validated/") and len(parts) > 3 and parts[2] != me:
                why = f"subsystem {parts[2]}"
            elif p.startswith("traces/golden/") and len(parts) > 2 and parts[2] != me:
                why = f"golden traces of {parts[2]}"
            elif p.startswith("traces/golden/") and st != "A":
                why = "existing golden trace changed or removed"
            elif p.startswith("status/") and p != f"status/{me}.json":
                why = "another subsystem's status"
            if why:
                violations.append(f"{st} {p} ({why})")
        infra = branch.startswith("infra/")
        detail = {"branch": branch, "base": self.base, "merge_base": mb,
                  "files_changed": len(changed), "protected_touched": violations,
                  "infra_branch": infra}
        if violations and not infra:
            for v in violations:
                print(f"    {v}")
        elif violations:
            print(f"    {len(violations)} protected paths touched; allowed on {branch}")
        return infra or not violations, detail


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("subsys")
    ap.add_argument("--only", default="", help="comma-separated subset of: " + ", ".join(CHECKS))
    ap.add_argument("--base", default=os.environ.get("GATE_BASE", "origin/master"))
    args = ap.parse_args()

    only = [c for c in args.only.split(",") if c]
    for c in only:
        if c not in CHECKS:
            sys.exit(f"unknown check {c!r}; choose from {', '.join(CHECKS)}")
    todo = [c for c in CHECKS if not only or c in only]

    gate = Gate(args.subsys, args.base)
    results = {}
    for c in todo:
        print(f"[gate] {c}")
        try:
            ok, detail = getattr(gate, f"check_{c}")()
        except Exception as e:  # a crashed check is a failed check
            ok, detail = False, {"errors": [f"{type(e).__name__}: {e}"]}
        for e in detail.get("errors", []):
            print(f"    {e}")
        results[c] = {"pass": bool(ok), **detail}
        print(f"[gate] {c}: {'PASS' if ok else 'FAIL'}")

    passed = all(r["pass"] for r in results.values())
    failed = [c for c, r in results.items() if not r["pass"]]
    if only:
        print(f"\nGATE {args.subsys}: PARTIAL ({', '.join(todo)}) — "
              + ("all passed" if passed else "FAILED: " + ", ".join(failed))
              + "; no status written")
        return 0 if passed else 1

    _, commit = git("rev-parse", "HEAD")
    _, dirty = git("status", "--porcelain", "--", ".", ":!status")
    status = {
        "subsystem": args.subsys,
        "pass": passed,
        "date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "commit": commit,
        "worktree_dirty": bool(dirty),
        "checks": results,
    }
    out = REPO / "status" / f"{args.subsys}.json"
    out.parent.mkdir(exist_ok=True)
    out.write_text(json.dumps(status, indent=1) + "\n")
    print(f"\nGATE {args.subsys}: " + ("PASS" if passed else "FAIL: " + ", ".join(failed))
          + f" — wrote {out.relative_to(REPO)}")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
