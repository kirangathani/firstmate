#!/usr/bin/env bash
# Print the canonical no-mistakes `--intent` string for a task.
#
# THIS SCRIPT IS THE ONE OWNER of that string. `no-mistakes axi run --intent` is
# required to start a run and is described by its own help as "what the user set
# out to accomplish (the goal behind the change, not a description of the diff)".
# Left to the worker it becomes a paraphrase written at run time, days of context
# after the goal was actually stated, and the pipeline's final review step then
# evaluates the diff against that paraphrase. Pinning it here means the run is
# always evaluated against the goal as written, never against a restatement.
#
# The source of truth is the `# Task` section of the task's own brief at
# data/<task-id>/brief.md - the exact text firstmate wrote when it dispatched the
# work, or rewrote with --set-from below. Decisions are NOT part of it: they live
# in data/<task-id>/decisions.md and reach the pipeline as their own input
# (bin/fm-nm-decision.sh owns why), so this string stays the same across
# decision rounds and a run whose only change is a new decision can resume. A
# brief written before that split may still carry a `## Gate decisions`
# subsection inside `# Task`; it is left out, up to the next `## ` heading, since
# every line in it is also in the decisions record.
#
# The WHOLE Task section is emitted, acceptance criteria and constraints
# included, not just its first paragraph. That is deliberate: no-mistakes' final
# review step scores the diff against the intent, so handing it the full stated
# criteria makes that review stricter, and any truncation rule would silently
# decide which of the captain's requirements stop being checked. Output is
# whitespace-normalized to a single line so it is safe to hand to a CLI flag.
#
# Usage:
#   fm-nm-intent.sh <task-id>
#   fm-nm-intent.sh <task-id> --set-from <file>
#
# --set-from REWRITES the task, for a real change of what the task is (an audit
# turned into a fix, say), as opposed to a decision within it, which is recorded
# with bin/fm-nm-decision.sh. It archives the current `# Task` body to
# data/<task-id>/task-history/<UTC timestamp>.md, replaces it with the file's
# contents, and prints the new intent. A changed intent rightly makes the next
# pipeline run review the whole branch again. It refuses, changing nothing, when
# the brief or its `# Task` section is missing, or the file is empty or still
# holds the {TASK} placeholder.
#
# NOBODY CALLS THIS BY HAND ANYMORE. bin/fm-nm-attach.sh - the one owner of
# attaching to a run - composes the intent through this script and passes it to
# `no-mistakes axi run --intent`, and a PreToolUse gate denies a worker's raw
# `axi run`/`axi respond` outright, so the wrapper is the only route:
#   <firstmate-root>/bin/fm-nm-attach.sh <task-id>              # start or reattach
#   <firstmate-root>/bin/fm-nm-attach.sh <task-id> --respond ... # answer a gate
# That wrapper detaches the attach with a multi-hour wait and returns at once,
# then appends one line to state/<task-id>.status when the run reaches a gate or
# an outcome; that status line is what wakes firstmate. Run this script directly
# only to INSPECT what the intent currently says. It also owns the size cap on
# that intent - see bin/fm-nm-attach.sh's header.
#
# Refuses loudly (exit 1, nothing on stdout) when the brief is missing, has no
# `# Task` section, or still carries the unreplaced {TASK} placeholder. A silent
# empty intent would be worse than a stop: no-mistakes would either reject the
# run or evaluate against nothing.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  ""|-*) echo "error: usage: fm-nm-intent.sh <task-id> [--set-from <file>]" >&2; exit 1 ;;
esac

ID=$1
shift
SET_FROM=
case "${1:-}" in
  "") ;;
  --set-from)
    [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "error: --set-from requires a file" >&2; exit 1; }
    SET_FROM=$2
    ;;
  *) echo "error: unknown argument: $1" >&2; exit 1 ;;
esac
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
BRIEF="$DATA/$ID/brief.md"

[ -f "$BRIEF" ] || { echo "error: no brief at $BRIEF; cannot derive the run intent" >&2; exit 1; }

if [ -n "$SET_FROM" ]; then
  [ -f "$SET_FROM" ] && [ -s "$SET_FROM" ] || { echo "error: $SET_FROM is missing or empty; the task was not changed" >&2; exit 1; }
  ! grep -qF '{TASK}' "$SET_FROM" || { echo "error: $SET_FROM still holds the {TASK} placeholder; the task was not changed" >&2; exit 1; }
  grep -qx '# Task' "$BRIEF" || { echo "error: $BRIEF has no '# Task' section to rewrite" >&2; exit 1; }
  HISTORY="$DATA/$ID/task-history"
  mkdir -p "$HISTORY"
  ARCHIVE="$HISTORY/$(date -u '+%Y%m%dT%H%M%SZ').md"
  awk '/^# Task$/ { inside = 1; next } inside && /^# / { exit } inside { print }' "$BRIEF" > "$ARCHIVE"
  BRIEF_TMP="$BRIEF.tmp.$$"
  # The path goes through the environment: awk -v would interpret backslashes in it.
  NEWBODY="$SET_FROM" awk '
    !done && /^# Task$/ {
      print
      while ((getline line < ENVIRON["NEWBODY"]) > 0) print line
      print ""
      skipping = 1; done = 1; next
    }
    skipping && /^# / { skipping = 0 }
    skipping { next }
    { print }
  ' "$BRIEF" > "$BRIEF_TMP"
  mv "$BRIEF_TMP" "$BRIEF"
  echo "task rewritten; the previous text is in $ARCHIVE" >&2
  # Recorded decisions override the task text, so any the new task supersedes
  # must be withdrawn rather than left to contradict it.
  STANDING=$(grep -c '^- key: ' "$DATA/$ID/decisions.md" 2>/dev/null || true)
  if [ "${STANDING:-0}" -gt 0 ]; then
    echo "note: $STANDING recorded decision(s) still stand for $ID and override this new task text wherever they conflict; withdraw any it supersedes with $SCRIPT_DIR/fm-nm-decision.sh withdraw $ID --key <key> --requires <why>" >&2
  fi
fi

# The brief scaffold (bin/fm-brief.sh) writes `# Task` as its own heading line and
# every later section as another `# ` heading, so the section is everything
# between them, less any legacy `## Gate decisions` subsection.
SECTION=$(awk '
  /^# Task$/ { inside = 1; next }
  inside && /^# / { exit }
  inside && legacy && /^## / { legacy = 0 }
  inside && $0 == "## Gate decisions" { legacy = 1; next }
  inside && !legacy { print }
' "$BRIEF")

# Collapse all whitespace runs to single spaces and trim. A brief Task section is
# multi-line markdown; an intent is one CLI argument.
INTENT=$(printf '%s' "$SECTION" | tr '\n\t' '  ' | tr -s ' ' | sed -e 's/^ *//' -e 's/ *$//')

[ -n "$INTENT" ] || { echo "error: $BRIEF has no '# Task' section content; cannot derive the run intent" >&2; exit 1; }
case "$INTENT" in
  *'{TASK}'*)
    echo "error: $BRIEF still carries the unreplaced {TASK} placeholder; the task was dispatched without a real task description" >&2
    exit 1
    ;;
esac

printf '%s\n' "$INTENT"
