#!/bin/bash
# Stops a run before any money is spent if PLUR recall would be keyword-only.
# Since 0.25 the embedding library and model are separate installs; without them recall
# silently degrades and the scores are not comparable to runs with embeddings.
# Usage (from the GateMem checkout, PLUR_CLI set): scripts/preflight_plur.sh
set -euo pipefail
: "${PLUR_CLI:?}"
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
printf "version: 1\nfolders:\n  - path: %s\n    plur: 'on'\n" "$(pwd -P)" > "$D/folders.yaml"
"$PLUR_CLI" --path "$D" learn "The side door code for guests is 6714." >/dev/null
OUT=$("$PLUR_CLI" --path "$D" recall "visitor entrance number" --json || true)
MODE=$(python3 -c "import json,sys; d=json.loads(sys.argv[1]); print(d.get('mode'), len(d.get('results',[])))" "$OUT" 2>/dev/null || echo unreadable)
echo "[preflight] plur $("$PLUR_CLI" --version) · sdk $(.venv/bin/python -c 'import importlib.metadata as m, plur_ai, os; print(m.packages_distributions().get("plur_ai", ["?"])[0] + " " + m.version(m.packages_distributions().get("plur_ai", ["plur-ai"])[0]))') · recall: $MODE"
[ "$MODE" = "hybrid 1" ] || { echo "[preflight] ABORT: recall is not semantic ($MODE)"; exit 3; }
