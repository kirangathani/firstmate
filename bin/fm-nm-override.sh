#!/usr/bin/env bash
# The task's record of main-test overrides: the old tests of main that the task
# or a recorded decision made outdated, which no-mistakes takes as
# `axi run --main-test-overrides <file>`.
#
# THIS SCRIPT IS THE ONE WRITER of data/<task-id>/main-test-overrides.jsonl.
# The file is exactly the JSON Lines format no-mistakes documents (its
# docs/src/content/docs/concepts/main-tests.md, "Overrides", owns the rules),
# one object per test, so bin/fm-nm-attach.sh hands it to every run as it is,
# the way it hands every run the decisions record. It lives beside the brief and
# decisions record so it survives worktree teardown.
#
# WHEN IT IS USED. A run whose branch tests all pass but which stops on main's
# version of a test the branch changed ends with `outcome: OLD_MAIN_TESTS_ONLY`
# and prints its own protocol. Where that protocol says to write an override
# line, the worker records it here instead, and re-attaches with
# bin/fm-nm-attach.sh, which passes this file as --main-test-overrides. The
# pipeline checks every override and its reviewer approves or rejects each one;
# recording one here proposes it and decides nothing.
#
# Usage:
#   fm-nm-override.sh record <task-id> --file <path> --name <test name> \
#       --status failing|missing --main-blob <sha> --reason <text> \
#       (--decision <key> | --task <words quoted from the task text>)
#   fm-nm-override.sh export <task-id>
#   fm-nm-override.sh path <task-id>
#
#   record   writes one override. --file, --name, --status and --main-blob are
#            copied exactly from the run's old_main_tests. A second record for
#            the same --file and --name replaces the first, because no-mistakes
#            refuses a file listing one test twice. It refuses, writing nothing,
#            whatever no-mistakes would refuse for the same line: a missing or
#            blank field, a status other than failing or missing, a main blob
#            that is not a full git object id, or not exactly one of --decision
#            and --task.
#   export   prints the record, or nothing when there is none.
#   path     prints where the record lives.
#
#   FM_DATA_OVERRIDE  the data directory (default $FM_HOME/data).
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  record|export|path) ;;
  *) echo "error: usage: fm-nm-override.sh record|export|path <task-id> ..." >&2; exit 2 ;;
esac
ACTION=$1
shift

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
ID=${1:-}
fm_pr_task_id_valid "$ID" || { echo "error: usage: fm-nm-override.sh $ACTION <task-id> ..." >&2; exit 2; }
shift

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
RECORD="$DATA/$ID/main-test-overrides.jsonl"

case "$ACTION" in
  path) printf '%s\n' "$RECORD"; exit 0 ;;
  export) [ ! -f "$RECORD" ] || cat "$RECORD"; exit 0 ;;
esac

FILE='' NAME='' STATUS='' BLOB='' REASON='' DECISION='' TASK=''
DECISION_SET=0 TASK_SET=0
while [ "$#" -gt 0 ]; do
  [ "$#" -gt 1 ] || { echo "error: $1 requires a value" >&2; exit 2; }
  case "$1" in
    --file) FILE=$2 ;;
    --name) NAME=$2 ;;
    --status) STATUS=$2 ;;
    --main-blob) BLOB=$2 ;;
    --reason) REASON=$2 ;;
    --decision) DECISION=$2; DECISION_SET=1 ;;
    --task) TASK=$2; TASK_SET=1 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
  shift 2
done

blank() { [ -z "${1//[[:space:]]/}" ]; }
for pair in "file:$FILE" "name:$NAME" "status:$STATUS" "main-blob:$BLOB" "reason:$REASON"; do
  blank "${pair#*:}" && { echo "error: --${pair%%:*} is required" >&2; exit 2; }
done
case "$STATUS" in
  failing|missing) ;;
  *) echo "error: --status must be failing or missing, got: $STATUS" >&2; exit 2 ;;
esac
[[ "$BLOB" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] \
  || { echo "error: --main-blob must be the full git blob id of main's version of the file, copied from old_main_tests" >&2; exit 2; }
if [ "$DECISION_SET" = "$TASK_SET" ] || { [ "$DECISION_SET" = 1 ] && blank "$DECISION"; } || { [ "$TASK_SET" = 1 ] && blank "$TASK"; }; then
  echo "error: exactly one of --decision (a decision key) and --task (words quoted from the task text) is required" >&2
  exit 2
fi
command -v jq >/dev/null 2>&1 || { echo "error: record needs jq, which is not installed" >&2; exit 1; }

mkdir -p "$DATA/$ID"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$RECORD.lock"
  flock 9
fi
TMP="$RECORD.tmp.$$"
(
  umask 077
  if [ -f "$RECORD" ]; then
    jq -c --arg f "$FILE" --arg n "$NAME" 'select(.file != $f or .name != $n)' "$RECORD"
  fi
  if [ "$DECISION_SET" = 1 ]; then
    jq -nc --arg f "$FILE" --arg n "$NAME" --arg s "$STATUS" --arg b "$BLOB" --arg r "$REASON" --arg d "$DECISION" \
      '{file: $f, name: $n, status: $s, main_blob: $b, reason: $r, decision: $d}'
  else
    jq -nc --arg f "$FILE" --arg n "$NAME" --arg s "$STATUS" --arg b "$BLOB" --arg r "$REASON" --arg t "$TASK" \
      '{file: $f, name: $n, status: $s, main_blob: $b, reason: $r, task: $t}'
  fi
) > "$TMP" || { rm -f "$TMP"; echo "error: could not write $RECORD" >&2; exit 1; }
mv "$TMP" "$RECORD"
echo "recorded override for $FILE :: $NAME in $RECORD; re-attach with bin/fm-nm-attach.sh $ID to pass it to the run"
