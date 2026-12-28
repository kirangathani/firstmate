# shellcheck shell=bash
# Shared owner of "the command typed in this window IS that worker's":
# the caller-identity proof for the captain's in-window commands
# (`! crewmate-teardown`, bin/fm-crewmate-teardown.sh, `! crewmate-rename`,
# bin/fm-crewmate-rename.sh, `! authorise-crewmate-push`, bin/fm-authority.sh,
# and `! captain-driven` / `! firstmate-driven`, bin/fm-monitor.sh), and of a
# worker's display name.
# Usage: . bin/fm-crewmate-lib.sh   (after STATE is resolved)
#
# The per-task shim bin/fm-spawn.sh installs bakes in an id, which is only a
# claim. fm_crewmate_verify_caller holds it to every one of these, from any
# subdirectory of the worktree and after any rename:
#   - the task's record exists, is not a secondmate, and is a tmux task;
#   - $TMUX_PANE is a live pane whose window is exactly the recorded window and
#     is named fm-<id>, so a shim inherited by some other pane cannot act;
#   - the git top level of the current directory is the recorded worktree, and a
#     .fm-task marker there, if any, names this task, so a re-leased pool slot
#     cannot be mistaken for this task's.
# A rename never changes the tmux window name, which is why the second check
# still holds afterwards (see bin/fm-crewmate-rename.sh).

fm_crewmate_meta_get() {  # <meta> <key>  -> last value, since records are appended
  grep "^$2=" "$1" 2>/dev/null | tail -n1 | cut -d= -f2-
}

# The name the captain sees: the last display_name= recorded, else the id.
fm_crewmate_display_name() {  # <state-dir> <id>
  local name
  name=$(fm_crewmate_meta_get "$1/$2.meta" display_name)
  printf '%s' "${name:-$2}"
}

# Prints the refusal and returns 1, or sets FM_CREWMATE_META and
# FM_CREWMATE_WINDOW and returns 0. <verb> names the command in refusals.
# shellcheck disable=SC2034 # read by the sourcing command
FM_CREWMATE_META=
FM_CREWMATE_WINDOW=
fm_crewmate_verify_caller() {  # <state-dir> <id> <verb>
  local state=$1 id=$2 verb=$3 meta backend window here
  FM_CREWMATE_META=''
  FM_CREWMATE_WINDOW=''
  meta="$state/$id.meta"
  [ -f "$meta" ] || { echo "$verb: no local record for task $id; it may already be torn down" >&2; return 1; }
  [ "$(fm_crewmate_meta_get "$meta" kind)" != secondmate ] \
    || { echo "$verb: $id is a second mate, not a worker" >&2; return 1; }
  backend=$(fm_crewmate_meta_get "$meta" backend)
  [ "${backend:-tmux}" = tmux ] || { echo "$verb: supports tmux workers only; $id runs on $backend" >&2; return 1; }
  window=$(fm_crewmate_meta_get "$meta" window)
  [ -n "$window" ] || { echo "$verb: no window recorded for $id" >&2; return 1; }

  [ -n "${TMUX_PANE:-}" ] || { echo "$verb: not running inside a tmux pane, so this is not $id's window" >&2; return 1; }
  here=$(tmux list-panes -t "$TMUX_PANE" -F '#{session_name}:#{window_name}' 2>/dev/null | head -1)
  { [ "$here" = "$window" ] && [ "${here#*:}" = "fm-$id" ]; } \
    || { echo "$verb: this pane is in ${here:-an unknown window}, not $id's window $window; refusing" >&2; return 1; }

  fm_crewmate_verify_worktree "$meta" "$id" "$verb" || return 1
  # shellcheck disable=SC2034 # read by the sourcing command
  FM_CREWMATE_META=$meta
  # shellcheck disable=SC2034 # read by the sourcing command
  FM_CREWMATE_WINDOW=$window
}

# The worktree half of the proof, on its own for callers that run before any
# pane exists to check (bin/fm-task-env.sh): the git top level of the current
# directory is the recorded worktree, and a .fm-task marker there, if any,
# names this task. Prints the refusal and returns 1, or returns 0.
fm_crewmate_verify_worktree() {  # <meta> <id> <verb>
  local meta=$1 id=$2 verb=$3 wt top top_real wt_real marker
  wt=$(fm_crewmate_meta_get "$meta" worktree)
  top=$(git rev-parse --show-toplevel 2>/dev/null) \
    || { echo "$verb: the current directory is not inside a git worktree" >&2; return 1; }
  top_real=$(cd "$top" && pwd -P) || { echo "$verb: cannot resolve $top" >&2; return 1; }
  wt_real=$(cd "$wt" 2>/dev/null && pwd -P) || { echo "$verb: recorded worktree $wt is missing" >&2; return 1; }
  [ "$top_real" = "$wt_real" ] \
    || { echo "$verb: this directory belongs to $top_real, not $id's worktree $wt_real; refusing" >&2; return 1; }
  if [ -f "$top_real/.fm-task" ]; then
    marker=$(head -n1 "$top_real/.fm-task" 2>/dev/null)
    marker=${marker#id=}
    [ "$marker" = "$id" ] \
      || { echo "$verb: worktree $top_real is marked for task ${marker:-unknown}, not $id; refusing" >&2; return 1; }
  fi
}
