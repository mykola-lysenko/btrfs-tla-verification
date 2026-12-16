#!/usr/bin/env bash
# gate.sh <subsys> — the single pass/fail verdict for a subsystem.
# See scripts/gate.py for the checks and options.
exec python3 "$(dirname "${BASH_SOURCE[0]}")/gate.py" "$@"
