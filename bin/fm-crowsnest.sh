#!/usr/bin/env bash
# fm-crowsnest.sh - the captain-facing entry point for the crowsnest.
#
# The view is deliberately two programs (docs/crowsnest.md): fm-crowsnest-snapshot.sh
# owns every outside read, fm-crowsnest-tui.mjs owns pixels and keys and reads a
# snapshot on stdin. That seam is what makes byte-exact frame tests possible,
# and nothing here weakens it.
#
# What the seam does NOT give you on its own is a SECOND snapshot. stdin ends
# as soon as the first document has been read, so a hand-rolled
# `fm-crowsnest-snapshot.sh --json | fm-crowsnest-tui.mjs --watch` can only ever redraw
# the frame it started with. This script is the piece that closes that: it
# builds the collector command ONCE, feeds its output in as the first frame,
# and hands the very same command to the viewer as --refresh-cmd, so the live
# view can never end up reading a different home, a different task, or a
# different --no-ci posture than the frame it started from.
#
# Usage:
#   fm-crowsnest.sh [--no-ci] [--task <id>] [--refresh-ms <n>]
#   fm-crowsnest.sh --open <task-id>
#
#   --no-ci           pass through to fm-crowsnest-snapshot.sh: skip every GitHub
#                     read, so the whole view is local and cheap
#   --task <id>       pass through to fm-crowsnest-snapshot.sh: one task only
#   --refresh-ms <n>  collector cadence in the live view, milliseconds
#                     (default 10000). Refreshes never overlap, so a
#                     collector slower than this sets the real cadence.
#   --open <task-id>  put THIS terminal on that worker's window. This is what
#                     the viewer runs when the captain presses enter; it is a
#                     normal command and can be run on its own.
#
# Enter has a second meaning, on the two cells that are about the PR rather
# than about the worker - push+PR and GITHUB CI. There it opens that task's PR
# in the captain's browser, through bin/fm-open-url.sh, which is the single
# owner of "open a url on this machine" and the only piece that knows the WSL
# route to the Windows browser. This script wires that command and the sentence
# the row says about it; docs/crowsnest.md owns why enter is cell-scoped at all.
#
# Environment knobs:
#   FM_CROWSNEST_OPEN_DRY_RUN   --open only. Print the action it would take and the
#                          argv it would run, change nothing, exit 0. The three
#                          actions are `switch` (this terminal is already a tmux
#                          client), `attach` (it is not, and it is a terminal),
#                          and `refuse` (it is not a terminal at all).
#
# Read-only with respect to fleet state: it collects, it draws, --open moves the
# captain's own terminal view. It takes no session lock, drains no wakes,
# and writes nothing under state/.
#
# Exit codes: 0 clean exit, 1 the snapshot or the open failed, 2 usage error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Settings named before the crowsnest rename still count.
# shellcheck source=bin/fm-crowsnest-legacy-lib.sh
. "$SCRIPT_DIR/fm-crowsnest-legacy-lib.sh"
fm_crowsnest_legacy_env
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE_DIR="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# Exported so the --open command the viewer runs on enter resolves the SAME
# home this view was collected from, rather than re-deriving one.
export FM_HOME

usage() {
  sed -n '2,50p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

SNAP_ARGS=()
REFRESH_MS=10000
OPEN_ID=

while [ $# -gt 0 ]; do
  case "$1" in
    --no-ci) SNAP_ARGS+=(--no-ci) ;;
    --task) shift; [ $# -gt 0 ] || { echo "error: --task needs an id" >&2; exit 2; }; SNAP_ARGS+=(--task "$1") ;;
    --refresh-ms) shift; [ $# -gt 0 ] || { echo "error: --refresh-ms needs a number" >&2; exit 2; }; REFRESH_MS=$1 ;;
    --open) shift; [ $# -gt 0 ] || { echo "error: --open needs a task id" >&2; exit 2; }; OPEN_ID=$1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# --- --open: put this terminal on one worker's window ------------------------
#
# Deliberately narrow. Focusing a window is a per-backend verb that firstmate's
# backend interface does not carry yet, and inventing one here for five
# runtimes off the back of a view change would be guessing. tmux is the
# verified reference backend and its commands are known good, so tmux works and
# every other backend is told plainly that it does not, rather than being sent a
# command nobody has run.
#
# WHOSE terminal moves is the whole of it, and the shipped version got it
# wrong. `select-window` changes the target SESSION's current window; it does
# nothing to the terminal the command was typed in. Run from a terminal that is
# not a client of that session - which is how the captain ran it - it exits 0
# having moved a view nobody was looking at, and the viewer duly reported
# `opened <id>`. Reproduced 2026-08-09: `--open` from a non-tmux shell returned
# 0 and the invoking terminal was unchanged.
#
# So the action depends on what this terminal already is:
#
#   switch  $TMUX is set, so this terminal IS a tmux client. select-window then
#           switch-client moves this client onto the worker's window; the view
#           keeps running in its own window, which is where the captain comes
#           back to. Verified by asking the client where it ended up.
#   attach  $TMUX is unset and stdin/stdout are a terminal. The only way to put
#           THIS terminal on a tmux window is to attach it, so that is what
#           happens; detaching returns the captain to whatever was here before,
#           which is the viewer when the viewer launched it. attach blocks for
#           as long as the captain stays, so this command does too.
#   refuse  not a terminal at all - a script, a pipe, a cron job. There is
#           nothing to put anywhere, and the one thing this must never do is
#           move a window somewhere invisible and call it success.
#
# The outcome line goes to STDERR because in the attach case stdout belongs to
# tmux, and because the viewer flashes exactly what this command says it did.
if [ -n "$OPEN_ID" ]; then
  meta="$STATE_DIR/$OPEN_ID.meta"
  [ -f "$meta" ] || { echo "error: no local record for $OPEN_ID" >&2; exit 1; }
  # shellcheck source=bin/fm-backend.sh
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/fm-backend.sh"
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || { echo "error: no window recorded for $OPEN_ID" >&2; exit 1; }

  # A terminal is required for BOTH actions, not just the attach. `switch-client`
  # with no client of its own to name moves whatever client happens to be
  # attached to the invoking pane's session - so a script or an agent running
  # inside a tmux pane, with no terminal at all, would yank the captain's own
  # terminal onto some other window. Observed 2026-08-09 while reproducing this
  # very defect. No terminal, nothing to move, no action.
  if [ ! -t 1 ]; then
    open_action=refuse
  elif [ -n "${TMUX:-}" ]; then
    open_action=switch
  elif [ -t 0 ]; then
    open_action=attach
  else
    open_action=refuse
  fi

  case "$backend" in
    tmux)
      command -v tmux >/dev/null 2>&1 || { echo "error: tmux is not installed" >&2; exit 1; }

      if [ -n "${FM_CROWSNEST_OPEN_DRY_RUN:-}" ]; then
        printf 'action=%s target=%s\n' "$open_action" "$target"
        exit 0
      fi

      # The window has to exist before anything is claimed about it, and the
      # backend's own probe is what decides that for the rest of the fleet.
      expected_label=$(fm_backend_expected_label_of_meta "$meta" "$OPEN_ID")
      fm_backend_target_exists tmux "$target" "$expected_label" >/dev/null 2>&1 \
        || { echo "error: no window $target; that worker is gone" >&2; exit 1; }

      case "$open_action" in
        switch)
          client=$(tmux display-message -p '#{client_tty}' 2>/dev/null)
          [ -n "$client" ] || {
            echo "error: this tmux session has no attached terminal to switch" >&2
            exit 1
          }
          tmux select-window -t "$target" >/dev/null 2>&1 \
            || { echo "error: could not select $target" >&2; exit 1; }
          # Where `! crewmate-teardown` sends this client back to; that
          # script owns the record. Best-effort: the open works without it.
          "$SCRIPT_DIR/fm-crewmate-teardown.sh" --remember-viewer switch "$client" "$target" "${TMUX_PANE:--}" 2>/dev/null || true
          tmux switch-client -c "$client" -t "${target%%:*}" >/dev/null 2>&1 \
            || { echo "error: could not switch this terminal to ${target%%:*}" >&2; exit 1; }
          # Proof, not assumption: ask the client itself where it now is. This
          # is the difference between reporting an open and performing one.
          now=$(tmux display-message -p -c "$client" '#{session_name}:#{window_name}' 2>/dev/null)
          [ "$now" = "$target" ] || {
            echo "error: asked for $target but this terminal is showing ${now:-nothing}" >&2
            exit 1
          }
          echo "switched to $target" >&2
          exit 0
          ;;
        attach)
          tmux select-window -t "$target" >/dev/null 2>&1 \
            || { echo "error: could not select $target" >&2; exit 1; }
          # The attached client's tty is this terminal's, so
          # `! crewmate-teardown` detaches exactly this client back to here.
          own_tty=$(tty 2>/dev/null) || own_tty=
          [ -z "$own_tty" ] || "$SCRIPT_DIR/fm-crewmate-teardown.sh" --remember-viewer attach "$own_tty" "$target" 2>/dev/null || true
          if tmux attach-session -t "${target%%:*}"; then
            [ -z "$own_tty" ] || "$SCRIPT_DIR/fm-crewmate-teardown.sh" --forget-viewer "$own_tty" 2>/dev/null || true
            echo "back from $target" >&2
            exit 0
          fi
          echo "error: could not attach this terminal to ${target%%:*}" >&2
          exit 1
          ;;
        *)
          echo "error: $target is live, but this is not a terminal to show it in" >&2
          exit 1
          ;;
      esac
      ;;
    *)
      echo "error: focusing a $backend window is not implemented; that worker is at $target" >&2
      exit 1
      ;;
  esac
fi

# --- the view ---------------------------------------------------------------

TUI="$SCRIPT_DIR/fm-crowsnest-tui.mjs"
SNAP="$SCRIPT_DIR/fm-crowsnest-snapshot.sh"
[ -x "$SNAP" ] || { echo "error: $SNAP is missing" >&2; exit 1; }
[ -f "$TUI" ] || { echo "error: $TUI is missing" >&2; exit 1; }
command -v node >/dev/null 2>&1 || { echo "error: node is required for the crowsnest" >&2; exit 1; }

# GitHub is read beside the view, not inside it (docs/crowsnest.md "GitHub is
# read beside the view, not inside a refresh"): the collector draws GitHub from
# bin/fm-pr-facts.sh's saved answer and never waits on the network, and the
# viewer keeps that answer current every 3 s through the same shared reader.
# --no-ci keeps both off. The env rides the argv itself, so the refresh
# command below is still exactly the first frame's.
PR_FACTS_ARGS=()
COLLECT=("$SNAP" --json "${SNAP_ARGS[@]+"${SNAP_ARGS[@]}"}")
case " ${SNAP_ARGS[*]+"${SNAP_ARGS[*]}"} " in
  *" --no-ci "*) ;;
  *)
    COLLECT=(env "FM_CROWSNEST_SNAPSHOT_PR_FACTS=$STATE_DIR/.pr-facts.json" "${COLLECT[@]}")
    PR_FACTS_ARGS=(--pr-facts "$STATE_DIR")
    ;;
esac

# One quoted rendering of the same argv the first frame came from. printf %q is
# what keeps a home path with a space from silently re-collecting the wrong
# thing when the viewer hands the string to /bin/sh.
refresh_cmd=$(printf '%q ' "${COLLECT[@]}")

first=$(mktemp "${TMPDIR:-/tmp}/fm-crowsnest.XXXXXX") || exit 1
trap 'rm -f "$first"' EXIT

if ! "${COLLECT[@]}" >"$first"; then
  echo "error: the fleet snapshot failed; nothing to draw" >&2
  exit 1
fi

# What enter does, and how the captain gets back, depends on whether this
# terminal is already a tmux client - the same fork --open takes above. The
# viewer cannot work that out, and must not guess: it is handed the sentence
# that is true for THIS terminal, and prints it against the selected agent.
if [ -n "${TMUX:-}" ]; then
  here=$(tmux display-message -p '#{session_name}:#{window_name}' 2>/dev/null)
  OPEN_HINT="enter: switch to this worker's window (this view stays in ${here:-its own window})"
else
  OPEN_HINT="enter: attach to this worker's window (detach, prefix then d, to come back here)"
fi

# The bar colours saved under the view's old name come across once.
fm_crowsnest_migrate_colours "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# Not exec: the temp file holding the first frame is removed by the EXIT trap,
# and exec would replace this shell before the trap could ever run.
"$TUI" --watch \
  --refresh-cmd "$refresh_cmd" \
  --refresh-ms "$REFRESH_MS" \
  --open-cmd "$(printf '%q' "$SCRIPT_DIR/fm-crowsnest.sh") --open \"\$FM_CROWSNEST_ID\"" \
  --open-hint "$OPEN_HINT" \
  --open-pr-cmd "$(printf '%q' "$SCRIPT_DIR/fm-open-url.sh") \"\$FM_CROWSNEST_PR\"" \
  --open-pr-hint "enter: open this PR in your browser" \
  --colours-file "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/crowsnest-bar-colours.json" \
  --crowsnest-file "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/crowsnest-colours.json" \
  "${PR_FACTS_ARGS[@]+"${PR_FACTS_ARGS[@]}"}" \
  <"$first"
exit $?
