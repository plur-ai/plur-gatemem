#!/bin/bash
# Hourly: has the GateMem maintainer approved our PLUR submissions?
# Reads rzhub/GateMem leaderboard.json (approved rows), compares with the submission IDs we uploaded,
# and tells the owner through Winston's Telegram bot (winston_send.py on the always-on host) when the
# approved count changes. Stops its own timer once every r6 submission is listed, or after the deadline.
# Read-only on GitHub; its only write is the message and its own state file.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
STATE=${STATE:-$HOME/.local/state/gatemem-approval-watch.count}
DEADLINE=${DEADLINE:-2026-12-29}
UNIT=gatemem-approval-watch.timer
RELAY=$(python3 "$HOME/Data/.datacore/lib/jobs/manifest.py" role-ssh always_on 2>/dev/null | head -1)

send() {  # $1 = text; to the owner's 1:1 chat with Winston
  printf '%s\n' "$1" | ssh -o ConnectTimeout=15 -o BatchMode=yes "$RELAY" \
    'python3 ~/Data/.datacore/modules/chief-of-staff/server/lib/winston_send.py'
}

read -r approved r6_listed r6_total < <(
  gh api repos/rzhub/GateMem/contents/docs/assets/leaderboard.json -H "Accept: application/vnd.github.raw" |
  python3 -c '
import json, re, sys
board = json.load(sys.stdin)
ids = {r.get("submission_id") for r in board if "PLUR" in r.get("method", "")}
def sub_ids(path):
    out = []
    for line in open(path):
        m = re.search(r"Submission ID: (\S+)", json.loads(line)["status"])
        if m: out.append(m.group(1))
    return out
r6 = sub_ids(sys.argv[1])
print(len(ids - {None}), sum(i in ids for i in r6), len(r6))
' "$HERE/submission/r6_submitted.jsonl")
[ -n "${approved:-}" ] || { echo "board read failed"; exit 1; }

prev=$(cat "$STATE" 2>/dev/null || echo 1)
if [ "$approved" != "$prev" ]; then
  if [ "$r6_listed" -ge "$r6_total" ]; then
    msg="GateMem: the maintainers approved our results. $approved PLUR rows are now on https://rzhub.github.io/GateMem/ (all $r6_total of the latest round). Next: check the four headline numbers on the live page, then post (task 2409c24e)."
  else
    msg="GateMem: $approved PLUR rows are now approved on https://rzhub.github.io/GateMem/ ($r6_listed of $r6_total from the latest round). I'll tell you again when the rest are in."
  fi
  send "$msg" && echo "$approved" > "$STATE"
fi

if [ "$r6_listed" -ge "$r6_total" ]; then
  systemctl --user disable --now "$UNIT"
elif [[ "$(date -u +%F)" > "$DEADLINE" ]]; then
  send "GateMem: still waiting — $approved PLUR rows approved, $r6_listed of $r6_total from the latest round. I've stopped checking hourly; worth a nudge to the maintainers." && systemctl --user disable --now "$UNIT"
fi
echo "approved=$approved r6=$r6_listed/$r6_total"
