#!/usr/bin/env bash
# validate-trace.sh — check that a real kernel trace is an accepted behavior
# of a subsystem's model.
#
# Usage:
#   bash validate-trace.sh <subsys> <trace.jsonl[.gz]> [max_events]
#
# max_events replays only a prefix; use it to bisect a divergence (the
# diagnostic's own event number is only a lower bound).
#
# Env:
#   COVERAGE=1     print which model actions the trace exercised
#   COVERAGE_JSON  also write that report as JSON to this file
#   PROBES=1       run the subsystem's witness probes (<TraceSpec>_probe_*.cfg)
#   DIAG=0         skip the diagnostic rerun after a divergence
#   KERNEL=X.Y     kernel the trace came from (default: dmesg.txt beside it)
#   TRACE_GROUP    replay this group (see trace_to_tla.py --group)
#   TRACE_CFG      replay config (default: the manifest's trace_cfg)
#   WORK_DIR       scratch dir, wiped first (default <repo>/.work/<subsys>/validate)
#
# Exit: 0 ACCEPTED, 1 DIVERGENCE, 2 error.
#
# Requires: the rootfs from qemu/build-rootfs.sh, ~/qemu-btrfs/tlc/tla2tools.jar
set -euo pipefail

USAGE="usage: validate-trace.sh <subsys> <trace.jsonl[.gz]> [max_events]"
SUBSYS="${1:?$USAGE}"
TRACE="${2:?$USAGE}"
MAX="${3:-0}"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$(dirname "$DIR")")"
SDIR="$DIR/$SUBSYS"
get() { python3 "$REPO/tracing/tracelib.py" get "$SUBSYS" "$1"; }
MODEL="$(get model)"
TSPEC="$(get trace_spec)"
CFG="${TRACE_CFG:-$(get trace_cfg)}"

# The specs are copied to a scratch dir and replayed there, so nothing is
# generated into the source tree.
WORK="${WORK_DIR:-$REPO/.work/$SUBSYS/validate}"
rm -rf "$WORK"; mkdir -p "$WORK"
cp "$SDIR"/*.tla "$SDIR"/*.cfg "$WORK"/

python3 "$REPO/tracing/trace_to_tla.py" "$SUBSYS" "$TRACE" -o "$WORK" --max-events "$MAX" \
        ${TRACE_GROUP:+--group "$TRACE_GROUP"} ${KERNEL:+--kernel "$KERNEL"} || exit 2

# -deadlock DISABLES TLC's deadlock check. Necessary: observable events can
# be ambiguous (in qgroup, WaitRescanCompletion_Enter is both the rescan-wait
# ioctl and close_ctree), so replay forks branches and the wrong branch dies
# in a sink state. The verdict rests solely on TraceNotDone: violated => some
# branch consumed the whole trace (ACCEPTED); TLC finishing with no error
# => every branch got stuck (DIVERGENCE).
run_tlc() {  # $1 = log file, $2 = config, rest = extra TLC args
    local log="$1" cfg="$2"; shift 2
    bash "$DIR/tlc.sh" "$WORK" "$@" -config "$cfg" "$TSPEC.tla" > "$log" 2>&1 || true
}
LOG="$WORK/validate.log"
run_tlc "$LOG" "$CFG" -deadlock -coverage 1

grep -E 'states generated|distinct states' "$LOG" | head -2 || true
NEVENTS=$(grep -c 'action |->' "$WORK/${TSPEC}Data.tla" || true)

if grep -q "Invariant TraceNotDone is violated" "$LOG"; then
    # The whole trace was replayed (idx advanced past the last event).
    echo "RESULT: TRACE ACCEPTED — all $NEVENTS events are a behavior of $MODEL"
    if [ "${COVERAGE:-0}" = "1" ] || [ -n "${COVERAGE_JSON:-}" ]; then
        echo
        python3 "$DIR/coverage_report.py" "$SUBSYS" "$LOG" \
                --tracedata "$WORK/${TSPEC}Data.tla" ${COVERAGE_JSON:+--json "$COVERAGE_JSON"}
    fi
    if [ "${PROBES:-0}" = "1" ]; then
        echo
        echo "== Witness probes (did the trace enter these windows?) =="
        for cfg in "$WORK/${TSPEC}"_probe_*.cfg; do
            [ -e "$cfg" ] || continue
            name="$(basename "$cfg" .cfg)"; name="${name#"${TSPEC}"_probe_}"
            PLOG="$WORK/probe-$name.log"
            run_tlc "$PLOG" "$(basename "$cfg")" -deadlock
            if grep -qE "Invariant No\w+ is violated" "$PLOG"; then
                echo "  $name: ENTERED — the trace is consistent with reaching this window"
            elif grep -q "Invariant TraceNotDone is violated" "$PLOG"; then
                echo "  $name: never entered (full replay without reaching the window)"
            else
                echo "  $name: INCONCLUSIVE — see $PLOG"
            fi
        done
    fi
    exit 0
elif grep -q "No error has been found" "$LOG"; then
    # Every replay branch got stuck before consuming the trace.
    echo "RESULT: DIVERGENCE — the model cannot explain the full trace ($NEVENTS events)"
    if [ "${DIAG:-1}" = "1" ]; then
        # Diagnostic rerun WITH deadlock checking: dumps one stuck branch.
        # Its idx is a lower bound — an ambiguity branch may die earlier
        # than the deepest (true) divergence point. Bisect with max_events.
        run_tlc "$WORK/diverge.log" "$CFG"
        REACHED=$(grep -oE '/\\ idx = [0-9]+' "$WORK/diverge.log" | tail -1 | grep -oE '[0-9]+' || true)
        echo "  one stuck branch at event ${REACHED:-?} (see $WORK/diverge.log; idx is a lower bound)"
    fi
    exit 1
else
    echo "RESULT: TLC ERROR OR INCONCLUSIVE — see $LOG"
    tail -20 "$LOG"
    exit 2
fi
