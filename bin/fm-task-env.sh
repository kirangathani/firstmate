#!/usr/bin/env bash
# fm-task-env.sh - start a worker's harness again with the environment a fresh
# spawn gave it: the task's temp root, its in-window commands, and its PATH.
#
# Usage:
#   FM_HOME=<home> fm-task-env.sh <task-id> -- <harness launch...>
#       Typed into the pane that will host the worker, from the task's own
#       worktree, as the command that starts the harness. It restores the task's
#       temp root and every in-window command shim the task's record makes it
#       eligible for, applies the same exports bin/fm-spawn.sh sends a fresh
#       pane, and execs the launch. The harness, and every `!` command typed in
#       it, then resolves crewmate-teardown, crewmate-rename,
#       authorise-crewmate-push, captain-driven, firstmate-driven and, for a
#       scout, promote-to-crewmate. bin/fm-task-env-lib.sh owns which shims a
#       task gets, what they run, and the 2026-12-26 evidence for why a
#       relaunch needs this.
#   fm-task-env.sh -h|--help
#
# Every start of a harness for an existing ship or scout task goes through here:
# a relaunch after an exit or a wedge, a resume (`claude --resume`, `codex
# resume`, `opencode --continue`, `grok --resume`), and recovery after a reboot
# or a lost tmux server. Example, recreating a lost tmux window:
#   tmux new-window -d -t <session>: -n fm-<id> -c <worktree> \
#     "FM_HOME=<home> <root>/bin/fm-task-env.sh <id> -- claude --resume <sid>; exec bash"
# A fresh spawn does not: bin/fm-spawn.sh calls the library itself. A secondmate
# respawns through bin/fm-spawn.sh --secondmate.
#
# Guards, each refusing before anything is written:
#   - FM_HOME must be explicit, as in bin/fm-send.sh, so a relaunch typed into a
#     pane cannot resolve against another home.
#   - the task's record must exist in that home and not be a secondmate.
#   - a recorded tasktmp= must be /tmp/fm-<id>, the only root this setup writes
#     and the one bin/fm-teardown.sh removes.
#   - the current directory must be the recorded worktree, marked for this task
#     if marked at all (fm_crewmate_verify_worktree, bin/fm-crewmate-lib.sh), so
#     a relaunch in the wrong place cannot wire one task's commands into another.
#   - the temp root and its shim directories must not be a symlink or another
#     user's (bin/fm-task-env-lib.sh).
# Idempotent: a complete, partial or missing temp root converges on the same
# files, files it does not own are left alone, and a shim directory already on
# PATH is moved to its place rather than repeated.
#
# Exit codes: the launch's own once exec'd; 1 refused; 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERB=fm-task-env

case "${1:-}" in
  -h|--help) sed -n '2,45p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac
[ $# -ge 3 ] && [ "$2" = -- ] || { echo "usage: FM_HOME=<home> $0 <task-id> -- <harness launch...>" >&2; exit 2; }
ID=$1
shift 2

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
fm_task_id_path_safe "$ID" || { echo "$VERB: invalid task id" >&2; exit 2; }
[ -n "${FM_HOME:-}" ] || { echo "$VERB: FM_HOME must name the home that dispatched $ID" >&2; exit 1; }
[ -d "$FM_HOME" ] || { echo "$VERB: firstmate home $FM_HOME does not exist" >&2; exit 1; }
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-crewmate-lib.sh
. "$SCRIPT_DIR/fm-crewmate-lib.sh"
# shellcheck source=bin/fm-task-env-lib.sh
. "$SCRIPT_DIR/fm-task-env-lib.sh"

META="$STATE/$ID.meta"
[ -f "$META" ] || { echo "$VERB: no record for $ID in $STATE; it may belong to another home or already be torn down" >&2; exit 1; }
STATE_REAL=$(cd "$STATE" && pwd -P)
KIND=$(fm_crewmate_meta_get "$META" kind)
KIND=${KIND:-ship}
case "$KIND" in
  ship|scout) ;;
  secondmate) echo "$VERB: $ID is a second mate; respawn it with bin/fm-spawn.sh $ID --secondmate" >&2; exit 1 ;;
  *) echo "$VERB: $ID's record has an unknown kind: $KIND" >&2; exit 1 ;;
esac
recorded_tmp=$(fm_crewmate_meta_get "$META" tasktmp)
[ -z "$recorded_tmp" ] || [ "$recorded_tmp" = "/tmp/fm-$ID" ] \
  || { echo "$VERB: $ID records its temp root as $recorded_tmp, not /tmp/fm-$ID; refusing" >&2; exit 1; }
fm_crewmate_verify_worktree "$META" "$ID" "$VERB" || exit 1
LOCAL_SKIP=off
[ "$(fm_crewmate_meta_get "$META" local_skip)" != on ] || LOCAL_SKIP=on

fm_task_env_install "$ID" "$KIND" "$LOCAL_SKIP" || exit 1

# drop_from_path <dir>: remove every PATH entry equal to <dir>.
drop_from_path() {
  local rest="$PATH:" entry out=
  while [ -n "$rest" ]; do
    entry=${rest%%:*}
    rest=${rest#*:}
    [ "$entry" = "$1" ] || out=${out:+$out:}$entry
  done
  PATH=$out
}
for dir in "$CREW_BIN" "$SKIP_BIN" "$SCOUT_BIN"; do
  [ -z "$dir" ] || drop_from_path "$dir"
done
# The lines are this script's own library output with every value quoted, the
# exact text bin/fm-spawn.sh sends a fresh pane.
while IFS= read -r line; do
  eval "$line"
done <<EOF
$(fm_task_env_lines "$ID" "$KIND")
EOF

echo "$VERB: restored $ID's in-window commands and PATH from $FM_HOME" >&2
exec "$@"
