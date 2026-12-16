#!/usr/bin/env bash
# mutation-test.sh — negative validation of a subsystem's model.
#
# Generates guaranteed-illegal mutants of a real trace (tracing/mutate_trace.py)
# and checks that TLC REJECTS every one of them. A surviving mutant means the
# model is too permissive (it accepts an ordering the kernel cannot produce),
# which would make "TRACE ACCEPTED" on the real trace close to vacuous.
# Unmutated truncated prefixes run as controls and must be ACCEPTED.
#
# Usage:
#   bash mutation-test.sh <subsys> <trace.jsonl[.gz]> [per_op]
#
# Env: KERNEL, TRACE_GROUP as for validate-trace.sh;
#      RESULT_TSV  also write one line per mutant (name, expect, verdict) here
# Exit: 0 all passed, 1 otherwise.
set -uo pipefail

USAGE="usage: mutation-test.sh <subsys> <trace.jsonl[.gz]> [per_op]"
SUBSYS="${1:?$USAGE}"
TRACE="${2:?$USAGE}"
PER_OP="${3:-}"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$(dirname "$DIR")")"
MUTDIR="$(mktemp -d)"

# Mutants must replay under the same kernel semantics as the original:
# unless KERNEL is set, trace_to_tla.py reads the dmesg.txt beside the trace.
[ -f "$(dirname "$TRACE")/dmesg.txt" ] && cp "$(dirname "$TRACE")/dmesg.txt" "$MUTDIR/"

python3 "$REPO/tracing/mutate_trace.py" "$SUBSYS" "$TRACE" -o "$MUTDIR" \
        ${PER_OP:+--per-op "$PER_OP"} ${TRACE_GROUP:+--group "$TRACE_GROUP"} || exit 1
echo
unset TRACE_GROUP   # mutants hold the chosen group only
[ -n "${RESULT_TSV:-}" ] && : > "$RESULT_TSV"

pass=0; fail=0
printf '%-22s %-8s %-44s %s\n' "mutant" "expect" "result" "verdict"
while IFS=$'\t' read -r name op expect diverge_by n_events detail; do
    [ "$name" = "name" ] && continue
    out="$(DIAG=0 COVERAGE=0 COVERAGE_JSON= PROBES=0 WORK_DIR="$MUTDIR/work" \
           bash "$DIR/validate-trace.sh" "$SUBSYS" "$MUTDIR/$name.jsonl" 2>&1)"
    rc=$?
    result="$(printf '%s\n' "$out" | grep '^RESULT:' | sed 's/^RESULT: //' | cut -c1-44)"
    if [ "$expect" = "ACCEPT" ]; then
        verdict=$([ "$rc" -eq 0 ] && echo PASS || echo "FAIL (control not accepted!)")
    else
        case "$rc" in
            1) verdict="PASS (killed)";;
            0) verdict="FAIL — SURVIVED: $detail";;
            *) verdict="ERROR (rc=$rc): $detail";;
        esac
    fi
    case "$verdict" in PASS*) pass=$((pass+1));; *) fail=$((fail+1));; esac
    printf '%-22s %-8s %-44s %s\n' "$name" "$expect" "$result" "$verdict"
    [ -n "${RESULT_TSV:-}" ] && printf '%s\t%s\t%s\n' "$name" "$expect" "$verdict" >> "$RESULT_TSV"
done < "$MUTDIR/manifest.tsv"

echo
if [ "$fail" -eq 0 ]; then
    echo "MUTATION RESULT: $pass/$pass passed — model rejects all illegal orderings"
    rm -rf "$MUTDIR"
    exit 0
else
    echo "MUTATION RESULT: $fail FAILURES of $((pass+fail)) — see $MUTDIR/manifest.tsv"
    echo "  (mutants kept in $MUTDIR for inspection)"
    exit 1
fi
