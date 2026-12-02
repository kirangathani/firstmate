#!/usr/bin/env bash
# fm-crewmate-teardown.sh - tear a worker down from its own window, and put the
# captain's terminal back on the fleet pipeline view it came from.
#
# The captain types `! crewmate-teardown` in a worker's prompt. bin/fm-spawn.sh
# puts a per-task shim of that name on the worker pane's PATH with this task's
# id and home baked in, so the command takes no arguments. A `!` command runs as
# a plain shell child of the harness and never reaches its tool hooks.
#
# Usage:
#   fm-crewmate-teardown.sh <task-id>
#       In-window entry, what the shim runs. Proves the calling pane and working
#       directory ARE that task (below), then runs the ordinary guarded
#       bin/fm-teardown.sh and waits for its verdict.
#   fm-crewmate-teardown.sh --return-viewers <task-id> <worker-pane>
#       Called by bin/fm-teardown.sh only, after every refusal gate has passed
#       and before anything is removed, when FM_TEARDOWN_RETURN_VIEWERS_FROM
#       names the worker pane. Returns each client the pipeline view sent to
#       that pane back to the view.
#   fm-crewmate-teardown.sh --remember-viewer <switch|attach> <client-tty> <worker-target> [<viewer-pane>]
#   fm-crewmate-teardown.sh --forget-viewer <client-tty>
#       Called by bin/fm-flow.sh --open, which is the only writer of the record.
#
# THE VIEWER RECORD. bin/fm-flow.sh --open moves a terminal onto a worker by one
# of two routes, and each needs the opposite move to come back:
#   switch  the terminal was already a tmux client; --open switched it to the
#           worker. Return = switch-client that same client to the viewer pane.
#   attach  the terminal was not a tmux client; --open attached it, and the
#           viewer is blocked behind that attach. Return = detach that client,
#           which hands the terminal back to the viewer.
# The record is one tmux server user option per client terminal,
# `@fm_flow_return_<tty with non-alphanumerics as _>`, valued
# `<route> <worker-target> <viewer-pane or ->`. It lives on the tmux server, not
# in a firstmate home, because both its subject (a client) and its lifetime (the
# server) are tmux's. A record is honoured only when the client is CURRENTLY on
# the torn-down worker's pane and the record names that worker's window; any
# other client, and any client with no record or a record for another worker, is
# left exactly where it is. A switch record whose viewer pane is gone is skipped.
#
# IDENTITY GUARDS (in-window entry). The baked id is only a claim. Before
# anything runs, all of these must hold, or the command refuses and changes
# nothing:
#   - the task's record exists, is not a secondmate, and is a tmux task;
#   - $TMUX_PANE is a live pane whose window is exactly the recorded window and
#     is named fm-<id>, so a shim inherited by some other pane cannot act;
#   - the git top level of the CURRENT directory (any subdirectory works) is the
#     recorded worktree, and a .fm-task marker there, if any, names this task, so
#     a re-leased pool slot cannot be mistaken for this task's.
# bin/fm-teardown.sh then re-proves slot ownership and every landed-work gate
# itself; nothing here weakens or bypasses them.
#
# WHO FINISHES THE TEARDOWN. Closing the window kills this process and the whole
# pane tree, and treehouse's return kills what is left in the worktree. So the
# teardown runs in its own session (setsid), reparented away from the pane tree,
# from `/`, with this task's GOTMPDIR marker scrubbed, so no step of teardown
# can identify it as one of the task's processes. It runs under
# bin/fm-detach-run.sh exactly as a firstmate-issued teardown does, so its
# verdict still reaches firstmate. This process waits for the exit code: on a
# refusal it prints the reason in the window and exits 1 with the worker left
# running; on success it is normally killed along with the window.
#
# Not every way of calling this is the captain: the agent can run the shim too.
# That is no wider than today, where it can run bin/fm-teardown.sh itself, and
# teardown's own landed-work gates are what hold either way.
#
# Only the tmux backend is supported; other backends are refused by name.
#
# Environment knobs:
#   FM_CREWMATE_TEARDOWN_WAIT_SECS  how long the in-window entry waits for the
#                                   verdict before leaving it to firstmate
#                                   (default 110).
#
# Exit codes: 0 done (or still finishing in the background), 1 refused or
# failed, 2 usage error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

die() { echo "crewmate-teardown: $*" >&2; exit 1; }

record_key() {  # <client-tty>
  printf '@fm_flow_return_%s' "$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_')"
}

meta_get() {  # <meta> <key>
  grep -m1 "^$2=" "$1" 2>/dev/null | cut -d= -f2-
}

case "${1:-}" in
  --remember-viewer)
    [ $# -ge 4 ] || { echo "usage: $0 --remember-viewer <switch|attach> <client-tty> <worker-target> [<viewer-pane>]" >&2; exit 2; }
    case "$2" in switch|attach) ;; *) echo "error: unknown route $2" >&2; exit 2 ;; esac
    tmux set-option -sq "$(record_key "$3")" "$2 $4 ${5:--}"
    exit $?
    ;;
  --forget-viewer)
    [ $# -eq 2 ] || { echo "usage: $0 --forget-viewer <client-tty>" >&2; exit 2; }
    tmux set-option -squ "$(record_key "$2")" 2>/dev/null
    exit 0
    ;;
  --return-viewers)
    [ $# -eq 3 ] || { echo "usage: $0 --return-viewers <task-id> <worker-pane>" >&2; exit 2; }
    id=$2 pane=$3
    window=$(meta_get "$STATE/$id.meta" window)
    [ -n "$window" ] || { echo "crewmate-teardown: no window recorded for $id; no view to return" >&2; exit 0; }
    tmux list-clients -F '#{client_tty}	#{pane_id}' 2>/dev/null | while IFS='	' read -r tty on; do
      [ -n "$tty" ] && [ "$on" = "$pane" ] || continue
      key=$(record_key "$tty")
      rec=$(tmux show-option -sqv "$key" 2>/dev/null)
      [ -n "$rec" ] || continue
      read -r route target viewer <<EOF
$rec
EOF
      [ "$target" = "$window" ] || continue
      case "$route" in
        switch)
          if [ "$viewer" != - ] && tmux list-panes -t "$viewer" >/dev/null 2>&1 \
            && tmux switch-client -c "$tty" -t "$viewer" >/dev/null 2>&1; then
            echo "crewmate-teardown: returned $tty to the pipeline view"
          else
            echo "crewmate-teardown: the pipeline view $tty came from is gone; left it in place" >&2
          fi
          ;;
        attach)
          tmux detach-client -t "$tty" >/dev/null 2>&1 \
            && echo "crewmate-teardown: returned $tty to the pipeline view"
          ;;
      esac
      tmux set-option -squ "$key" 2>/dev/null || true
    done
    exit 0
    ;;
  -h|--help)
    sed -n '2,80p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
esac

[ $# -eq 1 ] || { echo "usage: crewmate-teardown (no arguments; see $0 --help)" >&2; exit 2; }
ID=$1
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
fm_task_id_path_safe "$ID" || { echo "error: invalid task id" >&2; exit 2; }

META="$STATE/$ID.meta"
[ -f "$META" ] || die "no local record for task $ID; it may already be torn down"
[ "$(meta_get "$META" kind)" != secondmate ] || die "$ID is a second mate; retire it from the main firstmate instead"
backend=$(meta_get "$META" backend)
[ "${backend:-tmux}" = tmux ] || die "in-window teardown supports tmux workers only; $ID runs on $backend"
window=$(meta_get "$META" window)
[ -n "$window" ] || die "no window recorded for $ID"

# The calling pane must be this task's own window, by its recorded identity.
[ -n "${TMUX_PANE:-}" ] || die "not running inside a tmux pane, so this is not $ID's window"
here=$(tmux list-panes -t "$TMUX_PANE" -F '#{session_name}:#{window_name}' 2>/dev/null | head -1) \
  || die "cannot read this pane from tmux"
[ "$here" = "$window" ] && [ "${here#*:}" = "fm-$ID" ] \
  || die "this pane is in ${here:-an unknown window}, not $ID's window $window; refusing"

# The current directory, from any depth, must be inside the recorded worktree.
wt=$(meta_get "$META" worktree)
top=$(git rev-parse --show-toplevel 2>/dev/null) || die "the current directory is not inside a git worktree"
top_real=$(cd "$top" && pwd -P) || die "cannot resolve $top"
wt_real=$(cd "$wt" 2>/dev/null && pwd -P) || die "recorded worktree $wt is missing"
[ "$top_real" = "$wt_real" ] || die "this directory belongs to $top_real, not $ID's worktree $wt_real; refusing"
if [ -f "$top_real/.fm-task" ]; then
  marker=$(head -n1 "$top_real/.fm-task" 2>/dev/null)
  marker=${marker#id=}
  [ "$marker" = "$ID" ] || die "worktree $top_real is marked for task ${marker:-unknown}, not $ID; refusing"
fi

dir="$STATE/.detach"
mkdir -p "$dir" || die "cannot create $dir"
stamp="$dir/crewmate-teardown-$ID-$(date +%s)-$$"
log="$stamp.log" rc="$stamp.rc"
setsid_bin=$(command -v setsid 2>/dev/null) || die "setsid is required so teardown outlives this window"

# The outer subshell exits at once, so the setsid'd child is reparented off the
# pane tree; see WHO FINISHES THE TEARDOWN above.
(
  cd / || exit 1
  # shellcheck disable=SC2016 # expanded by the inner bash, from its own argv
  env -u GOTMPDIR FM_HOME="$FM_HOME" FM_DETACH_LOG="$log" FM_TEARDOWN_RETURN_VIEWERS_FROM="$TMUX_PANE" \
    "$setsid_bin" bash -c '"$1" "$2" "$3"; echo $? > "$4.tmp" && mv "$4.tmp" "$4"' _ \
    "$FM_ROOT/bin/fm-detach-run.sh" "$FM_ROOT/bin/fm-teardown.sh" "$ID" "$rc" \
    </dev/null >/dev/null 2>&1 &
)

echo "crewmate-teardown: tearing down $ID through the guarded teardown; this window closes if it succeeds."
wait_secs=${FM_CREWMATE_TEARDOWN_WAIT_SECS:-110}
deadline=$(( $(date +%s) + wait_secs ))
while [ ! -f "$rc" ]; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "crewmate-teardown: still finishing after ${wait_secs}s; it continues on its own and firstmate gets the outcome (log: $log)"
    exit 0
  fi
  sleep 0.2
done
code=$(cat "$rc" 2>/dev/null)
rm -f "$rc"
if [ "$code" = 0 ]; then
  grep -aE '^(teardown |Backlog: )' "$log" 2>/dev/null
  exit 0
fi
echo "crewmate-teardown: teardown of $ID did not complete (exit ${code:-unknown}); this worker keeps running:" >&2
grep -aE '^(REFUSED|error:)' "$log" >&2 2>/dev/null || true
echo "crewmate-teardown: full log $log" >&2
exit 1
