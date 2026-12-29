#!/usr/bin/env bash
# The ONE way a firstmate worker sends a no-mistakes run the PR text it asked for.
#
# A run started by bin/fm-nm-attach.sh passes `--pr-text-author coding-agent`,
# so when its Document step starts it asks the coding agent for the PR title
# and description (`pr_text_request`, flag PR_TEXT_REQUESTED) and goes on
# without them; only its PR step waits. no-mistakes' reference/pipeline-steps.md
# owns that contract, and bin/fm-nm-attach.sh's header owns how the request
# reaches the worker while its hold stays attached.
#
# The text leaves the machine in the PR, so it must first pass firstmate's rule
# against AI credit lines (docs/attribution-gate.md; bin/fm-attribution-lib.sh
# owns the patterns). This script scans the title and the body, refuses with the
# offending lines and sends nothing when either carries one, and otherwise runs
# `no-mistakes axi pr-text`. bin/fm-fix-instructions-policy.mjs denies that raw
# command, so this is the only route.
#
# Usage:
#   fm-nm-pr-text.sh <task-id> --show
#       print the newest request this task's holds recorded: firstmate's
#       substitutions, then the run's own pr_text_request and help word for word
#   fm-nm-pr-text.sh <task-id> --title <title> --body-file <file>
#       check, then send; run it from inside the task worktree, on fm/<task-id>,
#       because `axi pr-text` answers the active run of the branch it is run on
#   fm-nm-pr-text.sh --help
#
# On an accepted text it appends `resolved [key=nm-pr-text]: ...` to the task's
# status log, closing the request the hold opened. A refused text (exit 1, the
# rule named) and a usage error (exit 2) are the CLI's own verdicts, passed on.
#   exit 0  accepted
#   exit 1  refused: AI credit lines, the CLI's own rule, no run asking, or a wrong cwd
#   exit 2  usage, or --show with no request recorded
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-attribution-lib.sh
. "$SCRIPT_DIR/fm-attribution-lib.sh"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}
die() { echo "error: $*" >&2; exit "${2:-1}"; }

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  ""|-*) die "usage: fm-nm-pr-text.sh <task-id> (--show | --title <title> --body-file <file>)" 2 ;;
esac
ID=$1
shift

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
TASK_TMP="${FM_TASK_TMP_OVERRIDE:-/tmp/fm-$ID}"

if [ "${1:-}" = --show ]; then
  [ "$#" = 1 ] || die "--show takes no other argument" 2
  { [ -L "$TASK_TMP" ] || { [ -e "$TASK_TMP" ] && [ ! -O "$TASK_TMP" ]; }; } \
    && die "refusing to read under $TASK_TMP: it is a symlink or is owned by another user"
  # shellcheck disable=SC2012 # mktemp names are [A-Za-z0-9], so ls -t is safe here.
  req=$(ls -t "$TASK_TMP"/nm-attach-*/pr-text.txt 2>/dev/null | head -1)
  [ -n "$req" ] || die "no PR text request is recorded for $ID" 2
  cat "$req"
  exit 0
fi

TITLE='' BODY='' have_title=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --title) [ "$#" -ge 2 ] || die "--title needs a value" 2; TITLE=$2; have_title=1; shift 2 ;;
    --body-file) [ "$#" -ge 2 ] || die "--body-file needs a value" 2; BODY=$2; shift 2 ;;
    *) die "unknown argument: $1" 2 ;;
  esac
done
[ "$have_title" = 1 ] && [ -n "$BODY" ] || die "both --title and --body-file are required" 2
[ -r "$BODY" ] && [ -f "$BODY" ] || die "cannot read the body file $BODY" 2

TOP=$(git rev-parse --show-toplevel 2>/dev/null) \
  || die "$(pwd -P) is not a git worktree; run this from inside the task worktree for $ID"
BRANCH=$(git -C "$TOP" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
[ "$BRANCH" = "fm/$ID" ] \
  || die "$TOP is on '${BRANCH:-a detached HEAD}', not fm/$ID; run this from inside task $ID's own worktree"

rc=0
findings=$(printf '%s\n' "$TITLE" | fm_attribution_scan_stdin title) || rc=$?
body_findings=$(fm_attribution_scan_file "$BODY" body) || rc=$?
if [ "$rc" != 0 ]; then
  {
    echo "PR text refused, nothing sent: it carries AI attribution."
    [ -z "$findings" ] || printf '%s\n' "$findings"
    [ -z "$body_findings" ] || printf '%s\n' "$body_findings"
    fm_attribution_explain
    echo "Remove those lines and send it again with this same command."
  } >&2
  exit 1
fi

rc=0
out=$(no-mistakes axi pr-text --title "$TITLE" --body-file "$BODY") || rc=$?
printf '%s\n' "$out"
if [ "$rc" = 0 ] && printf '%s\n' "$out" | grep -qx 'accepted: true'; then
  run=$(printf '%s\n' "$out" | sed -n 's/^run: "\{0,1\}\([A-Za-z0-9]*\)"\{0,1\}$/\1/p' | head -1)
  printf '[t=%s] resolved [key=nm-pr-text]: PR text accepted for run %s\n' "$(date +%s)" "${run:-unknown}" \
    >> "$STATE/$ID.status"
fi
exit "$rc"
