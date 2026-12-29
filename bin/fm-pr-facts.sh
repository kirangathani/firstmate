#!/usr/bin/env bash
# fm-pr-facts.sh - the one GitHub reader for this home's pull requests.
#
# Every caller that wants to know what GitHub says about a task's PR between
# decisions - the fleet view's 3 s read, the crowsnest, the stuck-worker alert,
# the "is this PR green or merged yet" polls - reads it here, so however many
# of them are running, GitHub is asked at most once per round and the
# account's shared 5,000 points an hour are spent once. Anything that DECIDES a
# merge (bin/fm-pr-merge.sh) still asks GitHub directly at that moment.
#
# Usage:
#   fm-pr-facts.sh read [--max-age <seconds>] [--force]
#
#   Prints the saved answer as one JSON object, asking GitHub first only when
#   that answer is older than --max-age (default 30) or the read is --force.
#   --force also re-asks PRs the answer already shows merged or closed. While
#   another caller is asking, this one waits for that round, within about 12 s,
#   rather than starting a second request.
#
# What it asks, the answer's format (schema fm-pr-facts.v1, saved atomically
# to state/.pr-facts.json), the lock, the rate rule and the knobs are owned by
# bin/fm-pr-facts.mjs's header. In short: one GraphQL request covers every PR
# recorded in a state/<id>.meta of this home plus anything a live caller has
# registered; each PR carries number, state, merged, draft, head commit, base
# branch and its tip, and every check's name, state, conclusion and link;
# `read_epoch`, `age_s` and `rate.remaining` say how old and how affordable it
# is. A failed or partial round never replaces a good answer: the old data is
# kept, with its age, and `round.error` or each entry's `error` says why.
#
# Exit codes:
#   0  the answer printed is at most --max-age old, from a complete round
#   3  an answer was printed, but it is older than asked or partial; read
#      `round` and `age_s` before relying on it
#   4  nothing has ever been read; the printed object is empty
#   1  node is missing; 2 usage error
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE_DIR="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

usage() { sed -n '2,35p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
  read) ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
command -v node >/dev/null 2>&1 || { echo "fm-pr-facts: node not found" >&2; exit 1; }
exec node "$SCRIPT_DIR/fm-pr-facts.mjs" "$@" --state-dir "$STATE_DIR"
