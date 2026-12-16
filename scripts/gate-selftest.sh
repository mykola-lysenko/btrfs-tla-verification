#!/usr/bin/env bash
# gate-selftest.sh — does the gate reject what it must reject?
#
# Copies the qgroup subsystem and the tools to a scratch tree, seeds one
# defect at a time and runs the one check that has to catch it. A gate
# that passes a seeded defect is broken; so is one that fails the clean
# copy. Run this after any change to scripts/gate.py or the shared tools.
#
# Usage: bash scripts/gate-selftest.sh          (about 5 minutes)
#        ONLY='^parse' bash scripts/gate-selftest.sh    cases matching a regex
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
Q=models/trace-validated/qgroup
fails=0

fresh() {  # a clean copy of everything the gate reads, at $T/r
    cd "$T"; rm -rf "$T/r"; mkdir -p "$T/r/qemu"
    ( cd "$REPO" && cp -r --parents scripts models/trace-validated tracing traces "$T/r/" \
                 && cp qemu/box.sh "$T/r/qemu/" )
    rm -rf "$T/r/models/trace-validated/states" "$T/r/tracing/__pycache__"
    cd "$T/r"
}
expect() {  # $1 = PASS|FAIL, $2 = what was seeded, rest = gate arguments
    local want="$1" what="$2"; shift 2
    [[ "$what" =~ ${ONLY:-.} ]] || return 0
    local got=PASS
    python3 scripts/gate.py qgroup "$@" > "$T/out.txt" 2>&1 || got=FAIL
    if [ "$got" = "$want" ]; then
        printf 'ok    %-58s gate says %s\n' "$what" "$got"
    else
        printf 'WRONG %-58s gate says %s, want %s\n' "$what" "$got" "$want"
        sed 's/^/        /' "$T/out.txt"
        fails=$((fails+1))
    fi
}
setjson() {  # edit the copied manifest with a python statement over `m`
    python3 - "$Q/subsystem.json" "$1" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
exec(sys.argv[2])
json.dump(m, open(sys.argv[1], "w"), indent=1)
PY
}

fresh
expect PASS "clean copy" --only parse,configs,tracer

fresh
sed -i 's/^CONSTANT FixFreeHoldsQgroupLock = TRUE/CONSTANT FixFreeHoldsQgroupLock = FALSE/' \
    "$Q/BtrfsQgroupLifecycle_fixed.cfg"
expect FAIL "configs: fix constant flipped in the fixed config" --only configs

fresh
sed -i 's/^Spec == Init.*/Spec == Init \/\\ )/' "$Q/BtrfsQgroupLifecycle.tla"
expect FAIL "parse: syntax error in the model" --only parse

fresh
sed -i 's/^NoUAF == ~uafOccurred/NoUAF == ~noSuchVariable/' "$Q/BtrfsQgroupLifecycle.tla"
expect FAIL "parse: undefined name in the model" --only parse

fresh
sed -i 's/^TraceNotDone == idx/TraceNotDone == nosuch/' "$Q/BtrfsQgroupTrace.tla"
expect FAIL "parse: undefined name in the trace spec" --only parse

# A trace with two same-task events swapped, its checksum and event count
# made to match, so it is the replay that has to reject it.
fresh
python3 - "$Q/subsystem.json" <<'PY'
import gzip, hashlib, json, sys
m = json.load(open(sys.argv[1]))
g = m["golden_traces"][0]
lines = gzip.open(g["path"], "rt").read().splitlines()
ev = [i for i, l in enumerate(lines) if l.startswith("{") and '"QuotaEnable_' in l]
a, b = ev[10], ev[11]            # an Enter and its Done, same task
ja, jb = json.loads(lines[a]), json.loads(lines[b])
assert ja["tid"] == jb["tid"] and ja["action"] != jb["action"]
ja["ts"], jb["ts"] = jb["ts"], ja["ts"]
lines[a], lines[b] = json.dumps(ja), json.dumps(jb)
gzip.open(g["path"], "wt").write("\n".join(lines) + "\n")
g["sha256"] = hashlib.sha256(open(g["path"], "rb").read()).hexdigest()
json.dump(m, open(sys.argv[1], "w"), indent=1)
PY
expect FAIL "golden: one same-task event pair swapped in a trace" --only golden

fresh
gunzip -c traces/golden/qgroup/7.1-workload/trace.jsonl.gz | head -n -1 | gzip -9n > "$T/t.gz"
cp "$T/t.gz" traces/golden/qgroup/7.1-workload/trace.jsonl.gz
expect FAIL "golden: trace altered without the manifest" --only golden

# A removed guard: QgroupRescan_Done accepted from an idle task too. The
# real traces still replay; only a duplicated Done exposes it.
fresh
python3 - "$Q/BtrfsQgroupLifecycle.tla" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = 'QgroupRescanDone(t) ==      \\* observable: QgroupRescan_Done\n    /\\ pc[t] = "r_done"'
assert old in s
open(p, "w").write(s.replace(old, old.replace('pc[t] = "r_done"', 'pc[t] \\in {"r_done", "idle"}')))
PY
setjson 'm["mutation"]["per_op"] = 40; m["golden_traces"][1]["mutation"] = False'
expect PASS "golden: (the weakened model still accepts the real traces)" --only golden
expect FAIL "mutation: guard removed from QgroupRescanDone" --only mutation

fresh
setjson 'm["coverage"]["unexercised"] = {}'
expect FAIL "coverage: waiver for an unexercised action removed" --only golden,coverage

fresh
sed -i 's/kprobe:btrfs_quota_enable /kprobe:btrfs_quota_enable_renamed /' tracing/bpftrace/btrfs_qgroup.bt
expect FAIL "tracer: probe on a function the kernel does not have" --only tracer

fresh
echo "Lost 12 events" >> traces/golden/qgroup/7.4-workload/bpftrace.log
expect FAIL "tracer: capture log reports lost events" --only tracer

# Protected paths, on a throwaway git history.
G=(git -c user.name=selftest -c user.email=selftest@invalid)
protected_case() {  # $1 = PASS|FAIL, $2 = description, $3 = branch, $4 = command making the change
    fresh
    "${G[@]}" init -q -b master . && "${G[@]}" add -A && "${G[@]}" commit -qm base
    "${G[@]}" checkout -qb "$3"
    eval "$4"
    expect "$1" "$2" --only protected --base master
}
protected_case PASS "protected: subsystem branch edits its own model" auto/qgroup \
    "echo >> $Q/BtrfsQgroupLifecycle.tla"
protected_case PASS "protected: subsystem branch adds a golden trace" auto/qgroup \
    "mkdir traces/golden/qgroup/new && echo x > traces/golden/qgroup/new/trace.jsonl.gz"
protected_case FAIL "protected: subsystem branch edits the gate" auto/qgroup \
    "echo >> scripts/gate.py"
protected_case FAIL "protected: subsystem branch edits a shared tool" auto/qgroup \
    "echo >> tracing/trace_to_tla.py"
protected_case FAIL "protected: subsystem branch replaces a golden trace" auto/qgroup \
    "echo x > traces/golden/qgroup/7.1-workload/trace.jsonl.gz"
protected_case FAIL "protected: subsystem branch edits another subsystem" auto/qgroup \
    "mkdir models/trace-validated/other && echo x > models/trace-validated/other/Other.tla"
protected_case PASS "protected: infra branch edits the gate" infra/x \
    "echo >> scripts/gate.py"

echo
if [ "$fails" -eq 0 ]; then echo "GATE SELFTEST: all cases behaved"; else echo "GATE SELFTEST: $fails WRONG"; fi
exit $((fails > 0))
