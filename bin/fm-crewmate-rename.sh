#!/usr/bin/env bash
# fm-crewmate-rename.sh - rename a worker as the captain sees it, from its own
# window: `! crewmate-rename example-name`.
#
# Usage: fm-crewmate-rename.sh <task-id> <new-name>
#   What the per-task `crewmate-rename` shim bin/fm-spawn.sh installs runs, with
#   the task id baked in and the captain's one argument as <new-name>.
#
# WHAT CHANGES, AND WHAT DOES NOT. A worker has two names. Its task id names
# its record, branch, worktree marker, PR tracking and its tmux window
# `fm-<id>`, which every liveness read, steer, attach and teardown matches
# EXACTLY (bin/backends/tmux.sh fm_backend_tmux_target_exists). Its display name
# is what the captain reads. A rename changes only the display name:
#   - `display_name=<name>` is appended to the task's record; the last one wins
#     (bin/fm-crewmate-lib.sh fm_crewmate_display_name). Appending, never
#     rewriting, so a concurrent writer appending pr= or anything else to the
#     same record can never be lost.
#   - the crowsnest draws it in place of the id (bin/fm-crowsnest-snapshot.sh
#     `name`, bin/fm-crowsnest-tui.mjs);
#   - the worker window's tab shows it: the window's own window-status formats
#     are the global ones with the window-name token replaced by the new name,
#     while the window's real name stays `fm-<id>`.
# The id, branch, PR record, running session and every target are untouched.
#
# THE NAME. Validated by the same rule as a task id
# (bin/fm-pr-lib.sh fm_task_id_creation_valid). It must not be this worker's
# current name, any other recorded task's id in this home, or any other
# worker's display name in this home. Renaming back to the worker's own id is
# allowed: an id is reserved for its own task. Uniqueness is scoped to this
# firstmate home's state directory - the fleet the caller belongs to.
#
# ATOMIC CLAIM. A display name is held by a directory
# state/.crew-names/<name>/ holding `owner` = the task id. mkdir is atomic, so of
# any number of concurrent claims of one name exactly one succeeds and every
# other fails with the holder's name. A directory with no `owner` yet is a claim
# in progress and counts as held. A claim whose owner no longer has a record, or
# no longer bears that name, is stale: it is moved aside with one rename(2),
# which only one contender can win, and the claim is retried once. On any
# failure the old name stays exactly as it was; the old claim is released only
# after the new name is recorded. bin/fm-teardown.sh releases the current claim.
#
# Local and deterministic: no GitHub, no network, no model, no viewer polling.
# Exit codes: 0 renamed, 1 refused (name taken, not this worker, ...), 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-crewmate-lib.sh
. "$SCRIPT_DIR/fm-crewmate-lib.sh"

case "${1:-}" in -h|--help) sed -n '2,45p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;; esac
[ $# -eq 2 ] || { echo "usage: crewmate-rename <new-name>" >&2; exit 2; }
ID=$1 NEW=$2
fm_task_id_path_safe "$ID" || { echo "error: invalid task id" >&2; exit 2; }
fm_task_id_creation_valid "$NEW" \
  || { echo "crewmate-rename: '$NEW' is not a valid name: use 1-64 of A-Z a-z 0-9 . _ - and do not start with a dot" >&2; exit 2; }

fm_crewmate_verify_caller "$STATE" "$ID" crewmate-rename || exit 1
META=$FM_CREWMATE_META

OLD=$(fm_crewmate_display_name "$STATE" "$ID")
[ "$NEW" != "$OLD" ] || { echo "crewmate-rename: this worker is already named $NEW" >&2; exit 1; }
if [ "$NEW" != "$ID" ] && [ -e "$STATE/$NEW.meta" ]; then
  echo "crewmate-rename: $NEW is already a worker's name (task $NEW); choose another" >&2
  exit 1
fi

NAMES="$STATE/.crew-names"
mkdir -p "$NAMES" || { echo "crewmate-rename: cannot create $NAMES" >&2; exit 1; }

claim_stale() {  # <claim-dir>: holder gone, or no longer bears this name
  local owner
  [ -f "$1/owner" ] || return 1
  owner=$(cat "$1/owner" 2>/dev/null)
  fm_task_id_path_safe "$owner" || return 1
  [ -f "$STATE/$owner.meta" ] || return 0
  [ "$(fm_crewmate_display_name "$STATE" "$owner")" != "${1##*/}" ]
}

CLAIM=
if [ "$NEW" != "$ID" ]; then
  CLAIM="$NAMES/$NEW"
  if ! mkdir "$CLAIM" 2>/dev/null; then
    if claim_stale "$CLAIM" && mv "$CLAIM" "$NAMES/.stale.$NEW.$$" 2>/dev/null; then
      rm -rf "$NAMES/.stale.$NEW.$$"
    fi
    if ! mkdir "$CLAIM" 2>/dev/null; then
      holder=$(cat "$CLAIM/owner" 2>/dev/null)
      echo "crewmate-rename: $NEW is already a worker's name (task ${holder:-being claimed right now}); choose another" >&2
      exit 1
    fi
  fi
  if ! { printf '%s\n' "$ID" > "$CLAIM/owner.tmp" && mv "$CLAIM/owner.tmp" "$CLAIM/owner"; }; then
    rm -rf "$CLAIM"
    echo "crewmate-rename: could not record the claim on $NEW; name unchanged" >&2
    exit 1
  fi
  # The id rule above is re-checked now the name is held, so a task spawned with
  # this id between the first check and the claim cannot end up sharing it.
  if [ -e "$STATE/$NEW.meta" ]; then
    rm -rf "$CLAIM"
    echo "crewmate-rename: $NEW is already a worker's name (task $NEW); choose another" >&2
    exit 1
  fi
fi

if ! printf 'display_name=%s\n' "$NEW" >> "$META"; then
  [ -z "$CLAIM" ] || rm -rf "$CLAIM"
  echo "crewmate-rename: could not record the new name; still $OLD" >&2
  exit 1
fi

# Release the old name, only if this task still holds it.
if [ "$OLD" != "$ID" ] && [ "$(cat "$NAMES/$OLD/owner" 2>/dev/null)" = "$ID" ]; then
  rm -rf "${NAMES:?}/$OLD"
fi

# The window tab: the global formats with the name token swapped for the new
# name. Best-effort; the record above is the rename.
for opt in window-status-format window-status-current-format; do
  fmt=$(tmux show-options -gwv "$opt" 2>/dev/null) || continue
  fmt=${fmt//'#{window_name}'/$NEW}
  fmt=${fmt//'#W'/$NEW}
  tmux set-option -w -t "$TMUX_PANE" "$opt" "$fmt" 2>/dev/null || true
done

echo "crewmate-rename: renamed $OLD to $NEW (task $ID; window, branch and PR tracking unchanged)"
