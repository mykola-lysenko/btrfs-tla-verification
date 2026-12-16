#!/usr/bin/env bash
# add-golden.sh — promote a capture to a golden trace.
#
# Usage: bash scripts/add-golden.sh <subsys> <results-dir> <name>
#
# Copies <results-dir>/trace.jsonl (compressed) and bpftrace.log to
# traces/golden/<subsys>/<name>/, replays the copy, and prints the entry to
# add to golden_traces in the manifest. It does not edit the manifest.
# The kernel version is read from <results-dir>/dmesg.txt, or KERNEL=X.Y.
set -euo pipefail

SUBSYS="${1:?usage: add-golden.sh <subsys> <results-dir> <name>}"
SRC="$(cd "${2:?}" && pwd -P)"
NAME="${3:?}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DST="$REPO/traces/golden/$SUBSYS/$NAME"

[[ -e "$DST" ]] && { echo "ERROR: $DST exists; golden traces are add-only" >&2; exit 1; }
[[ -f "$SRC/trace.jsonl" && -f "$SRC/bpftrace.log" ]] || {
    echo "ERROR: need trace.jsonl and bpftrace.log in $SRC" >&2; exit 1; }
if grep -qiw lost "$SRC/bpftrace.log"; then
    echo "ERROR: $SRC/bpftrace.log reports lost events" >&2; exit 1
fi
if [[ -z "${KERNEL:-}" ]]; then
    KERNEL="$(grep -oPm1 'Linux version \K[0-9]+\.[0-9]+' "$SRC/dmesg.txt" 2>/dev/null || true)"
    [[ -n "$KERNEL" ]] || { echo "ERROR: no dmesg.txt with a kernel version; set KERNEL=X.Y" >&2; exit 1; }
fi

mkdir -p "$DST"
gzip -9nc "$SRC/trace.jsonl" > "$DST/trace.jsonl.gz"
cp "$SRC/bpftrace.log" "$DST/"
basename "$SRC" > "$DST/SOURCE"

OUT="$(KERNEL="$KERNEL" DIAG=0 bash "$REPO/models/trace-validated/validate-trace.sh" \
       "$SUBSYS" "$DST/trace.jsonl.gz" 2>&1)" || {
    echo "$OUT" | tail -5; rm -rf "$DST"
    echo "ERROR: the trace is not accepted; nothing added" >&2; exit 1; }
EVENTS="$(grep -oP 'all \K[0-9]+(?= events)' <<<"$OUT")"
SHA="$(sha256sum "$DST/trace.jsonl.gz" | cut -d' ' -f1)"

echo "added traces/golden/$SUBSYS/$NAME — add this to golden_traces:"
cat <<JSON
  {"name": "$NAME", "path": "traces/golden/$SUBSYS/$NAME/trace.jsonl.gz",
   "kernel": "$KERNEL", "events": $EVENTS,
   "sha256": "$SHA"}
JSON
