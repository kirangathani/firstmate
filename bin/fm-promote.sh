#!/usr/bin/env bash
# Promote a scout task to a ship task in place: the worker keeps its window,
# worktree, loaded context and captain-driven ownership; only the contract
# changes. Two durable records carry the kind, and both are converged here:
#   1. state/<task-id>.meta kind= - read by bin/fm-teardown.sh (ship teardown
#      protection), bin/fm-fleet-snapshot.sh and so the Flow view (ship rows,
#      Building), and bin/fm-scout-guard.sh (which stops a scout's writes outside
#      its lab until this flip).
#   2. the backlog item's (kind: ...) tag, through tasks-axi.
# The meta flips FIRST: if anything after it fails, the task already carries the
# stricter ship teardown protection, never the scout carve-out over real work.
# Re-running is the retry: a task whose meta is already ship skips the flip and
# converges the backlog again, so a half-finished promotion is completed by
# running the same command, and a promotion that already finished is a no-op.
#
# Two callers, one mechanism:
#   - firstmate, from its own session, before steering the worker to implement;
#   - the captain, from inside the scout's own window, by typing
#     `! promote-to-crewmate` - the per-task shim bin/fm-spawn.sh puts on a
#     scout pane's PATH, which execs this script with the task id baked in. A
#     `!` command is typed by the human and runs outside the agent's tool path,
#     so it never reaches bin/fm-scout-guard.sh, while the same command attempted
#     by the agent's own tool call is refused there (docs/scout-guard.md).
#
# Usage: fm-promote.sh <task-id>
# Exit 0 once both records say ship (or the backlog has no item for the task);
# exit 1 on a missing or non-scout/non-ship meta, or when the backlog write
# failed - re-run the same command to finish it.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# The supervision alarm is firstmate's, not the worker's: run in a worker's own
# window (the shim sets FM_PROMOTE_IN_WINDOW=1) its watcher-repair instructions
# would be read by that worker's agent, so it is skipped there.
[ "${FM_PROMOTE_IN_WINDOW:-}" = 1 ] || "$FM_ROOT/bin/fm-guard.sh" || true
[ "$#" -eq 1 ] || { echo "usage: fm-promote.sh <task-id>" >&2; exit 1; }
ID=$1
META="$STATE/$ID.meta"
[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }

KIND=$(sed -n 's/^kind=//p' "$META" | tail -1)
case "$KIND" in
  scout)
    TMP="$META.tmp.$$"
    grep -v '^kind=' "$META" > "$TMP" || true
    echo "kind=ship" >> "$TMP"
    mv "$TMP" "$META"
    FLIPPED=1
    ;;
  ship) FLIPPED=0 ;;
  *) echo "error: task $ID is not a scout task (kind=${KIND:-unset} in meta)" >&2; exit 1 ;;
esac

BACKLOG_NOTE=
BACKLOG="$DATA/backlog.md"
if [ ! -f "$BACKLOG" ]; then
  BACKLOG_NOTE="no backlog file"
elif fm_tasks_axi_backend_available "$CONFIG"; then
  if out=$(tasks-axi update "$ID" --kind ship --file "$BACKLOG" 2>&1); then
    BACKLOG_NOTE="backlog kind ship"
  else
    case "$out" in
      *NOT_FOUND*) BACKLOG_NOTE="no backlog item for $ID" ;;
      *)
        echo "error: task $ID is promoted in its runtime record, but the backlog write failed; re-run this command to finish: $out" >&2
        exit 1
        ;;
    esac
  fi
else
  BACKLOG_NOTE="backlog is hand-edited here: change $ID's (kind: scout) tag to (kind: ship)"
fi

if [ "$FLIPPED" = 1 ]; then
  echo "promoted $ID to crewmate (ship): $BACKLOG_NOTE; teardown protection restored"
else
  echo "$ID is already a crewmate (ship): $BACKLOG_NOTE"
fi
echo "next: create branch fm/$ID from a clean default-branch base, carry over only intended changes, and deliver by the project's delivery mode"
