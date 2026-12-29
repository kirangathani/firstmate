#!/usr/bin/env bash
# Behavior tests for bin/fm-pr-facts.sh, the one shared GitHub reader.
#
# GitHub is tests/fake-github.mjs on a local port, so every request this suite
# causes is counted rather than sent: the reader's whole point is how few
# requests it makes, and a count is the only honest test of that.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

FACTS="$ROOT/bin/fm-pr-facts.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-facts)
mkdir -p "$TMP_ROOT"
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

PORT_FILE="$TMP_ROOT/gh.port"
LOG="$TMP_ROOT/gh.log"
: >"$LOG"
node "$ROOT/tests/fake-github.mjs" "$PORT_FILE" "$LOG" &
GH_PID=$!
trap 'kill "$GH_PID" 2>/dev/null; fm_test_cleanup; rm -rf "$TMP_ROOT"' EXIT
for _ in $(seq 50); do [ -s "$PORT_FILE" ] && break; sleep 0.1; done
[ -s "$PORT_FILE" ] || fail "the fake GitHub did not start"
FM_PR_FACTS_URL="http://127.0.0.1:$(cat "$PORT_FILE")/graphql"
export FM_PR_FACTS_URL
export FM_PR_FACTS_TOKEN=test-token
export FM_PR_FACTS_TIMEOUT_MS=2000

requests() { wc -l <"$LOG" | tr -d ' '; }
new_home() {  # <name> -> prints a state dir with no records
  local d="$TMP_ROOT/$1/state"
  mkdir -p "$d"
  printf '%s' "$d"
}
record_pr() {  # <state-dir> <id> <url>
  printf 'window=fm:%s\nproject=/p\npr=%s\n' "$2" "$3" >"$1/$2.meta"
}
facts() {  # <state-dir> <args...>
  local d=$1
  shift
  FM_STATE_OVERRIDE="$d" "$FACTS" "$@"
}

test_one_request_covers_every_recorded_pr() {
  local st out rc
  st=$(new_home many)
  for n in $(seq 1 30); do record_pr "$st" "t$n" "https://github.com/Owner/Repo/pull/$n"; done
  : >"$LOG"
  out=$(facts "$st" read --max-age 0)
  rc=$?
  [ "$rc" = 0 ] || fail "a complete read exited $rc"
  [ "$(requests)" = 1 ] || fail "thirty recorded PRs took $(requests) requests, not one"
  [ "$(jq -r '.aliases | length' "$LOG")" = 30 ] || fail "the one request did not ask once per PR"
  [ "$(printf '%s' "$out" | jq '.prs | length')" = 30 ] || fail "the answer does not hold all thirty PRs"
  printf '%s' "$out" | jq -e '.prs["owner/repo#7"].data
    | .number == 7 and .state == "OPEN" and .merged == false and .isDraft == false
      and .headRefOid != "" and .baseRefName == "main" and .baseRefTip != ""
      and (.statusCheckRollup[0] | .name == "test" and .conclusion == "SUCCESS" and .detailsUrl != "")' >/dev/null \
    || fail "a PR's facts are missing a field the contract names"
  printf '%s' "$out" | jq -e '.rate.remaining == 4900 and .read_epoch > 0 and .age_s == 0' >/dev/null \
    || fail "the answer does not carry its read time and remaining allowance"
  [ -f "$st/.pr-facts.json" ] || fail "the answer was not saved under state/"
  pass "one request covers every recorded PR, with the facts the contract names"
}

test_a_fresh_answer_is_not_asked_again() {
  local st
  st=$(new_home fresh)
  record_pr "$st" a "https://github.com/o/r/pull/1"
  facts "$st" read --max-age 0 >/dev/null
  : >"$LOG"
  facts "$st" read --max-age 60 >/dev/null || fail "a read inside its max age did not exit 0"
  [ "$(requests)" = 0 ] || fail "a read inside its max age asked GitHub"
  pass "a read inside its max age is answered from the saved answer"
}

test_concurrent_callers_cause_one_request() {
  local st
  st=$(new_home concurrent)
  record_pr "$st" a "https://github.com/o/r/pull/1"
  printf '700' >"$PORT_FILE.delay_ms"
  : >"$LOG"
  local p1 p2 p3
  facts "$st" read --max-age 0 >"$TMP_ROOT/c1" &
  p1=$!
  facts "$st" read --max-age 0 >"$TMP_ROOT/c2" &
  p2=$!
  facts "$st" read --max-age 0 >"$TMP_ROOT/c3" &
  p3=$!
  wait "$p1" "$p2" "$p3"
  printf '0' >"$PORT_FILE.delay_ms"
  [ "$(requests)" = 1 ] || fail "three callers at once caused $(requests) requests"
  for f in c1 c2 c3; do
    [ "$(jq '.prs | length' "$TMP_ROOT/$f")" = 1 ] || fail "a waiting caller printed no answer"
  done
  pass "callers that arrive while a round is under way wait for it instead of asking"
}

test_a_failed_round_keeps_the_good_answer() {
  local st before out rc
  st=$(new_home failed)
  record_pr "$st" a "https://github.com/o/r/pull/1"
  facts "$st" read --max-age 0 >/dev/null
  before=$(jq -c '.prs' "$st/.pr-facts.json")
  sleep 1.1
  printf 'fail' >"$PORT_FILE.mode"
  out=$(facts "$st" read --max-age 0)
  rc=$?
  printf 'ok' >"$PORT_FILE.mode"
  [ "$rc" = 3 ] || fail "a failed round exited $rc, not 3"
  [ "$(printf '%s' "$out" | jq -c '.prs')" = "$before" ] || fail "a failed round changed the saved data"
  printf '%s' "$out" | jq -e '.round.ok == false and (.round.error | test("502")) and .age_s >= 1' >/dev/null \
    || fail "a failed round's answer does not say it failed and how old the data is"
  pass "a failed round never replaces a good answer, and says so"
}

test_a_partial_round_keeps_that_prs_last_answer() {
  local st out rc
  st=$(new_home partial)
  record_pr "$st" a "https://github.com/o/r/pull/1"
  facts "$st" read --max-age 0 >/dev/null
  printf 'alias-error' >"$PORT_FILE.mode"
  sleep 1.1
  out=$(facts "$st" read --max-age 0)
  rc=$?
  printf 'ok' >"$PORT_FILE.mode"
  [ "$rc" = 3 ] || fail "a partial round exited $rc, not 3"
  printf '%s' "$out" | jq -e '.prs["o/r#1"] | .data.number == 1 and (.error | test("went wrong"))
    and .read_epoch < now - 0.5' >/dev/null \
    || fail "a PR GitHub could not answer lost its last answer or its age"
  pass "a PR GitHub could not answer keeps its last answer, its age and the reason"
}

test_settled_prs_are_not_asked_again_unless_forced() {
  local st
  st=$(new_home settled)
  record_pr "$st" a "https://github.com/o/r/pull/1"
  record_pr "$st" b "https://github.com/o/r/pull/2"
  printf '{"o/r#2":{"state":"MERGED"}}' >"$PORT_FILE.prs"
  facts "$st" read --max-age 0 >/dev/null
  : >"$LOG"
  sleep 1.1
  facts "$st" read --max-age 0 >/dev/null
  [ "$(jq -c '.aliases' "$LOG")" = '["p0"]' ] || fail "a merged PR was asked again: $(cat "$LOG")"
  : >"$LOG"
  facts "$st" read --max-age 0 --force >/dev/null
  [ "$(jq -r '.aliases | length' "$LOG")" = 2 ] || fail "a forced read did not re-ask the merged PR"
  printf '{}' >"$PORT_FILE.prs"
  pass "a merged PR is asked again only by a forced read"
}

test_nothing_recorded_asks_nothing() {
  local st
  st=$(new_home empty)
  : >"$LOG"
  facts "$st" read --max-age 0 >/dev/null
  [ "$(requests)" = 0 ] || fail "a home with no PRs asked GitHub"
  pass "when nothing needs it, nobody asks GitHub"
}

test_the_token_never_goes_to_a_test_endpoint_by_default() {
  local st
  st=$(new_home token)
  record_pr "$st" a "https://github.com/o/r/pull/1"
  : >"$LOG"
  FM_PR_FACTS_TOKEN='' GH_TOKEN=real-token facts "$st" read --max-age 0 >/dev/null
  [ "$(requests)" = 0 ] || fail "a token was sent to a non-GitHub endpoint: $(cat "$LOG")"
  pass "an overridden endpoint is never sent the captain's own token"
}

test_the_rate_rule_slows_and_pauses() {
  local out
  # The module path rides the environment, not argv: a module run by path is
  # its own command, and argv[1] naming it would start one.
  out=$(FACTS_MJS="$ROOT/bin/fm-pr-facts.mjs" node --input-type=module -e '
    const m = await import(process.env.FACTS_MJS);
    const now = 1000000;
    const r = (remaining) => m.nextInterval({ remaining, cost: 1, reset_epoch: now + 1800 }, now);
    process.stdout.write(JSON.stringify([r(4000), r(500), r(40)]));' </dev/null)
  printf '%s' "$out" | jq -e '.[0].s == 0 and .[0].slowed == ""' >/dev/null || fail "plenty left was slowed: $out"
  printf '%s' "$out" | jq -e '.[1].s == 8 and (.[1].slowed | test("500 points left"))' >/dev/null \
    || fail "500 points left half an hour from the reset should space reads 8 s apart: $out"
  printf '%s' "$out" | jq -e '.[2].s == 1800 and (.[2].slowed | test("paused"))' >/dev/null \
    || fail "40 points left should pause until the reset: $out"
  pass "the rate rule slows below 1000 points and pauses at 50"
}

test_a_refused_token_is_resolved_again_next_round() {
  local st out
  st=$(new_home refused)
  record_pr "$st" a "https://github.com/o/r/pull/1"
  printf 'new-token' >"$PORT_FILE.token"
  # One long-lived caller, as an open view is: its first round is sent the old
  # token and refused, then `gh auth` is switched, and its next round must
  # pick the new token up without the caller restarting.
  out=$(FACTS_MJS="$ROOT/bin/fm-pr-facts.mjs" STATE="$st" FM_PR_FACTS_TOKEN=old-token node --input-type=module -e '
    const m = await import(process.env.FACTS_MJS);
    const first = await m.readFacts(process.env.STATE, { maxAge: 0 });
    process.env.FM_PR_FACTS_TOKEN = "new-token";
    const second = await m.readFacts(process.env.STATE, { maxAge: 0, force: true });
    m.closeTransport();
    process.stdout.write(JSON.stringify([first.facts.round, second.status, second.facts.round]));' </dev/null)
  find "$TMP_ROOT" -maxdepth 1 -name 'gh.port.token' -delete
  printf '%s' "$out" | jq -e '.[0].error == "GitHub refused the token"' >/dev/null \
    || fail "the old token was not refused, so this test proves nothing: $out"
  printf '%s' "$out" | jq -e '.[1] == 0 and .[2].ok == true' >/dev/null \
    || fail "after the token was refused, the same caller kept sending it: $out"
  pass "a refused token is resolved again on the next round, so an open view recovers without a restart"
}

test_one_request_covers_every_recorded_pr
test_a_refused_token_is_resolved_again_next_round
test_a_fresh_answer_is_not_asked_again
test_concurrent_callers_cause_one_request
test_a_failed_round_keeps_the_good_answer
test_a_partial_round_keeps_that_prs_last_answer
test_settled_prs_are_not_asked_again_unless_forced
test_nothing_recorded_asks_nothing
test_the_token_never_goes_to_a_test_endpoint_by_default
test_the_rate_rule_slows_and_pauses
