#!/usr/bin/env bash
# The one poll that tells firstmate a task's PR has merged or gone green, for
# every task of this home at once. bin/fm-watch.sh runs it on its check cadence.
#
# IT ASKS GITHUB NOTHING. Every answer comes from bin/fm-pr-facts.sh, so ten
# open PRs cost one request that the fleet view may already have paid for.
# UNKNOWN IS SILENT. An answer older than MAX_AGE seconds, one GitHub could not
# give for this PR (that entry's `error`, which includes a PR with more than 100
# checks), or none at all reports nothing and forgets nothing: the next poll
# asks again. The one exception is MERGED, which is believed at any age because
# it cannot stop being true and the reader never asks about it again.
# Nothing here decides a merge; bin/fm-pr-merge.sh asks GitHub itself.
#
# WHAT IS REPORTED.
#   merged   the PR landed, whatever the worker last said
#   green    only under the captain's standing merge rule (config/merge-green),
#            only when the task's last status event is done: or there is none, and
#            only as bin/fm-pr-green.sh defines green. bin/fm-pr-poll.sh's header
#            says why each of those holds. The line also says where the PR stands
#            in its project's landing queue, as bin/fm-stale-base.sh --queue
#            answers it: next, waiting behind a named task, or not next and why.
#
# ONCE EACH. state/<id>.pr-reported holds one `<url><TAB><fact>` line per PR the
# task has had, the fact last reported about it:
#   merged | green:<head>:<next|parked|sidelined> | not-green
# A fact equal to the recorded one is silent, so a green PR wakes firstmate again
# only when its head moves, it stops being green and turns green again, or its
# place in the queue changes. Which task it is parked behind, and why it is
# sidelined, are not part of the fact. not-green is recorded without a report,
# and only over an earlier record. Teardown removes the file.
#
# NEVER LOST. Each fact is appended to the durable wake queue, then printed, then
# recorded, in that order. Stopping at any point repeats the wake and cannot drop
# it, and a failed append records nothing. The queue holds it until a session
# drains it. Its key names the PR as well as the task, because the queue keeps
# only the newest row of a key and one task can have several PRs.
#
# TRUST. There is no per-task program here, so nothing in state/ is executed and
# an update to this file needs no re-arming. The only input is the task's own
# record, accepted by the same rule an armed poll holds it to
# (fm_pr_metadata_identity_parse: an ordinary single-link file with exactly one
# canonical pr= line), and the link is used only to look an answer up.
#
# The armed state/<id>.check.sh files remain for a home without node or jq, where
# the watcher runs bin/fm-pr-poll.sh per task as it always did.
#
# Usage: fm-pr-polls.sh
#   Prints one `<state>/<id>.check.sh: <fact>` line per new fact, already queued.
#   Exit 0; 1 when node or jq is missing.
set -u
LC_ALL=C
export LC_ALL

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
MAX_AGE=60
TAB=$'\t'

command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || exit 1

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# Also brings last_status_line and status_line_body, from bin/fm-classify-lib.sh.
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-pr-polls.XXXXXX") || exit 0
trap 'rm -rf -- "$WORK"' EXIT
trap 'exit 1' HUP INT TERM

record_path() { printf '%s/%s.pr-reported' "$STATE" "$1"; }

reported() {  # <id> <url> -> the fact last reported, or nothing
  local file
  file=$(record_path "$1")
  [ -f "$file" ] && [ ! -L "$file" ] || return 0
  awk -F'\t' -v u="$2" '$1 == u { print $2; exit }' "$file"
}

record() {  # <id> <url> <fact>
  local file tmp
  file=$(record_path "$1")
  tmp=$(mktemp "$STATE/.fm-pr-reported.XXXXXX") || return 1
  { [ ! -f "$file" ] || [ -L "$file" ] || awk -F'\t' -v u="$2" '$1 != u' "$file"
    printf '%s\t%s\n' "$2" "$3"
  } > "$tmp" && mv -f -- "$tmp" "$file" && return 0
  rm -f -- "$tmp"
  return 1
}

report() {  # <id> <url> <fact> <words>
  local line="$STATE/$1.check.sh: $4"
  fm_wake_append check "pr:$1:$2" "check: $line" || return 1
  printf '%s\n' "$line"
  record "$1" "$2" "$3"
}

: > "$WORK/tasks"
for meta in "$STATE"/*.meta; do
  [ -f "$meta" ] || continue
  grep -q '^pr=' "$meta" 2>/dev/null || continue
  id=${meta##*/}
  id=${id%.meta}
  fm_pr_task_id_valid "$id" || continue
  fm_pr_metadata_identity_parse "$meta" || continue
  printf '%s\t%s\t%s#%s\n' "$id" "$FM_PR_META_URL" \
    "$(fm_pr_github_slug_fold "$FM_PR_META_OWNER" "$FM_PR_META_REPO")" "$FM_PR_META_NUMBER" >> "$WORK/tasks"
done
[ -s "$WORK/tasks" ] || exit 0

FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-pr-facts.sh" read --max-age "$MAX_AGE" > "$WORK/facts" 2>/dev/null

# One `<key><TAB><state><TAB><head>` line per PR whose answer can be relied on.
# An entry's age is measured against the reader's own clock, read with it.
# No `and (...) as $x | ...` here: jq 1.8 binds it differently from 1.7, and
# every open PR then reads as unknown.
jq -r --argjson max "$MAX_AGE" '
  (.read_epoch + (.age_s // 0)) as $now
  | .prs | to_entries[]
  | select(.value.data.state == "MERGED"
      or ((.value.error // "") == "" and $now >= .value.read_epoch and $now - .value.read_epoch <= $max))
  | [.key, .value.data.state, .value.data.headRefOid] | @tsv' "$WORK/facts" > "$WORK/known" 2>/dev/null

standing_rule=
[ ! -e "$FM_HOME/config/merge-green" ] || standing_rule=1
: > "$WORK/green"

while IFS=$TAB read -r id url key; do
  IFS=$TAB read -r pr_state head <<< "$(awk -F'\t' -v k="$key" '$1 == k { print $2 "\t" $3; exit }' "$WORK/known")"
  [ -n "$pr_state" ] || continue
  last=$(reported "$id" "$url")
  if [ "$pr_state" = MERGED ]; then
    [ "$last" = merged ] || report "$id" "$url" merged merged
    continue
  fi
  [ -n "$standing_rule" ] || continue
  if [ "$pr_state" = OPEN ] && jq --arg k "$key" '.prs[$k].data' "$WORK/facts" > "$WORK/answer" \
    && "$SCRIPT_DIR/fm-pr-green.sh" --answer "$WORK/answer" "$id" "$url" >/dev/null 2>&1; then
    case "$(status_line_body "$(last_status_line "$STATE/$id.status")")" in
      ''|done:*) printf '%s\t%s\t%s\t%s\n' "$id" "$url" "$head" "$last" >> "$WORK/green" ;;
    esac
  elif [ -n "$last" ] && [ "$last" != not-green ]; then
    record "$id" "$url" not-green
  fi
done < "$WORK/tasks"

[ -s "$WORK/green" ] || exit 0
ids=()
while IFS=$TAB read -r id _; do ids+=("$id"); done < "$WORK/green"
"$SCRIPT_DIR/fm-stale-base.sh" --queue "${ids[@]}" > "$WORK/queue" 2>/dev/null

while IFS=$TAB read -r id url head last; do
  IFS=$TAB read -r place detail <<< "$(awk -F'\t' -v i="$id" '$1 == i { print $2 "\t" $3; exit }' "$WORK/queue")"
  case "$place" in
    parked) words="green: waiting behind $detail in the landing queue ($id)" ;;
    sidelined) words="green: not next to land, because $detail ($id)" ;;
    *) place=next; words="green: land it with the merge switch ($id)" ;;
  esac
  [ "$last" = "green:$head:$place" ] || report "$id" "$url" "green:$head:$place" "$words"
done < "$WORK/green"
exit 0
