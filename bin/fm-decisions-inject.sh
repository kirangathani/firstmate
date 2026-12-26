#!/usr/bin/env bash
# Show a crewmate the decisions recorded for its task, from a harness hook, so it
# never depends on remembering to re-read the record.
#
# WHY. Decisions live in data/<task-id>/decisions.md, not in the brief
# (bin/fm-nm-decision.sh owns why). The brief is the worker's first prompt and
# is read once, so without this a relaunched or compacted worker would never see
# a decision made after its launch, and a running one would see a new decision
# only if it chose to open the file. bin/fm-spawn.sh wires this to the worker's
# own hooks, so the record reaches the worker's context by code:
#
#   session  every session start, whatever its source (startup, resume, compact,
#            clear): prints every current decision.
#   prompt   every prompt the worker receives: prints only the decisions added,
#            changed or withdrawn since this script last showed the record, and
#            nothing at all when nothing changed.
#
# Both modes remember what they showed in state/<task-id>.decisions-seen, which
# teardown removes with the rest of the task's state.
#
# It never blocks the worker: every path exits 0. When the record cannot be read
# it says so in one line on stdout, naming the file, so the worker reads it
# itself rather than proceeding as if there were no decisions.
#
# Usage: fm-decisions-inject.sh <task-id> session|prompt
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ID=${1:-}
MODE=${2:-}
case "$MODE" in
  session|prompt) ;;
  *) exit 0 ;;
esac
[ -n "$ID" ] || exit 0

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
RECORD="$DATA/$ID/decisions.md"
SEEN="$STATE/$ID.decisions-seen"

# The hook's stdin carries the harness payload; nothing here needs it.
cat >/dev/null 2>&1 || true

[ -f "$RECORD" ] || exit 0

if ! command -v jq >/dev/null 2>&1; then
  echo "[firstmate decisions] Decisions are recorded for this task in $RECORD and override # Task wherever they conflict; jq is missing here, so read that file yourself now."
  exit 0
fi
if ! CURRENT=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-nm-decision.sh" export "$ID" 2>&1); then
  echo "[firstmate decisions] Could not read the decisions record $RECORD ($(printf '%s' "$CURRENT" | head -1)); read that file yourself now: its decisions override # Task wherever they conflict."
  exit 0
fi
[ -n "$CURRENT" ] || exit 0

render='"- \(.key) (\(.outcome), \(.source)): \(.text)"'

if [ "$MODE" = session ]; then
  echo "[firstmate decisions] The decisions recorded for this task ($RECORD). They override # Task wherever they conflict:"
  printf '%s\n' "$CURRENT" | jq -r "$render"
else
  PREVIOUS=$(cat "$SEEN" 2>/dev/null || true)
  [ "$CURRENT" != "$PREVIOUS" ] || exit 0
  CHANGED=$(jq -rn --slurpfile now <(printf '%s\n' "$CURRENT") --slurpfile was <(printf '%s\n' "$PREVIOUS") '
    ($was | map({key: .key, value: .}) | from_entries) as $old
    | ($now | map(.key)) as $keys
    | ($now[] | select($old[.key] == null or $old[.key].text != .text or $old[.key].outcome != .outcome)
        | "- \(if $old[.key] == null then "new" else "changed" end): \(.key) (\(.outcome), \(.source)): \(.text)"),
      ($was[] | select(.key as $k | $keys | index($k) | not) | "- withdrawn: \(.key)")
  ' 2>/dev/null)
  if [ -n "$CHANGED" ]; then
    echo "[firstmate decisions] Decisions changed since you last saw them ($RECORD). They override # Task wherever they conflict:"
    printf '%s\n' "$CHANGED"
  fi
fi

mkdir -p "$STATE" 2>/dev/null || true
printf '%s\n' "$CURRENT" > "$SEEN" 2>/dev/null || true
exit 0
