#!/usr/bin/env bash
# Behavior tests for bin/fm-pr-polls.sh, the one poll that tells firstmate a
# task's PR merged or went green, and for the watcher and re-arming around it.
#
# GitHub is tests/fake-github.mjs, which counts requests. `gh` is a fake that
# logs any call, because the poll must make none.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

fm_git_identity fmtest fmtest@example.invalid
# shellcheck source=bin/fm-pr-lib.sh
. "$ROOT/bin/fm-pr-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pr-polls)
mkdir -p "$TMP_ROOT"
POLLS="$ROOT/bin/fm-pr-polls.sh"
TEMPLATE="$ROOT/bin/fm-pr-poll.sh"
PORT_FILE="$TMP_ROOT/gh.port"
LOG="$TMP_ROOT/gh.log"
: > "$LOG"
node "$ROOT/tests/fake-github.mjs" "$PORT_FILE" "$LOG" &
GH_PID=$!
WATCHER_PID=
cleanup() {
  [ -z "$WATCHER_PID" ] || kill "$WATCHER_PID" 2>/dev/null
  kill "$GH_PID" 2>/dev/null
  fm_test_cleanup
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT
for _ in $(seq 50); do [ -s "$PORT_FILE" ] && break; sleep 0.1; done
[ -s "$PORT_FILE" ] || fail "the fake GitHub did not start"
FM_PR_FACTS_URL="http://127.0.0.1:$(cat "$PORT_FILE")/graphql"
export FM_PR_FACTS_URL FM_PR_FACTS_TOKEN=test-token FM_PR_FACTS_TIMEOUT_MS=2000

H1=$(printf '1%.0s' $(seq 40))
H2=$(printf '2%.0s' $(seq 40))
PENDING='"checks":[{"__typename":"CheckRun","name":"test","status":"IN_PROGRESS","conclusion":null}]'

github() { printf '%s' "$1" > "$PORT_FILE.prs"; }  # <overrides-json>
mode() { printf '%s' "$1" > "$PORT_FILE.mode"; }
pr_url() { printf 'https://github.com/o/r/pull/%s' "$1"; }

# new_home <name> [no-rule]: a home with the standing merge rule, a project whose
# branches can be queued, no held task, and a gh that must never be called.
new_home() {
  local h="$TMP_ROOT/$1"
  mkdir -p "$h/state" "$h/config" "$h/data" "$h/fakebin"
  [ "${2:-}" = no-rule ] || : > "$h/config/merge-green"
  git init -q "$h/work"
  git -C "$h/work" symbolic-ref HEAD refs/heads/main
  git -C "$h/work" commit -q --allow-empty -m base
  git clone -q --bare "$h/work" "$h/origin.git"
  git clone -q "$h/origin.git" "$h/project" 2>/dev/null
  : > "$h/held-ids"
  : > "$h/gh-calls"
  cat > "$h/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if grep -qxF "\$2" '$h/held-ids'; then printf 'task:\n  held: yes\n'; else printf 'task:\n  held: no\n'; fi
SH
  cat > "$h/fakebin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$h/gh-calls'
exit 1
SH
  printf '#!/usr/bin/env bash\nexit 1\n' > "$h/fakebin/tmux"
  chmod +x "$h/fakebin/"*
  printf '%s' "$h"
}

# add_task <home> <id> <pr-number> <dispatch-epoch>: a finished ship task with a
# pushed branch and a recorded PR.
add_task() {
  local h=$1 id=$2 n=$3 at=$4
  git -C "$h/project" worktree add -q -b "fm/$id" "$h/wt-$id" origin/main
  git -C "$h/wt-$id" commit -q --allow-empty -m "$id"
  git -C "$h/wt-$id" push -q origin "fm/$id"
  fm_write_meta "$h/state/$id.meta" "window=firstmate:fm-$id" "worktree=$h/wt-$id" \
    "project=$h/project" "kind=ship" "mode=direct-PR" "spawned_at=$at"
  printf 'pr=%s\n' "$(pr_url "$n")" >> "$h/state/$id.meta"
  printf 'done: PR %s checks green\n' "$(pr_url "$n")" > "$h/state/$id.status"
}

set_pr() {  # <home> <id> <pr-number>: the task moves to another PR
  sed "s#/pull/[0-9]*\$#/pull/$3#" "$1/state/$2.meta" > "$1/meta.new"
  cat "$1/meta.new" > "$1/state/$2.meta"
}

# age <home>: make the saved answer too old, so the next poll asks again.
age() {
  local f="$1/state/.pr-facts.json"
  jq '.read_epoch -= 1000 | .prs |= map_values(.read_epoch -= 1000)' "$f" > "$1/facts.new" \
    && mv "$1/facts.new" "$f"
}

poll() {  # <home>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_ROOT_OVERRIDE='' PATH="$1/fakebin:$PATH" "$POLLS"
}
repoll() { age "$1"; poll "$1"; }
queued() { cat "$1/state/.wake-queue" 2>/dev/null; }

test_ten_prs_cost_one_request_and_no_gh_call() {
  local h n out
  h=$(new_home ten)
  for n in $(seq 1 10); do add_task "$h" "t$n" "$n" "$((1000 + n))"; done
  github '{"o/r#3":{"state":"MERGED"},"o/r#7":{"state":"MERGED"}}'
  : > "$LOG"
  out=$(poll "$h")
  [ "$(wc -l < "$LOG" | tr -d ' ')" = 1 ] || fail "ten PRs took $(wc -l < "$LOG") requests"
  [ ! -s "$h/gh-calls" ] || fail "the poll called gh itself: $(cat "$h/gh-calls")"
  assert_contains "$out" "t3.check.sh: merged" "the first merged PR was not reported"
  assert_contains "$out" "t7.check.sh: merged" "a second merge in the same poll was not reported"
  [ "$(queued "$h" | wc -l | tr -d ' ')" = 10 ] || fail "not every fact was queued: $(queued "$h")"
  pass "ten PRs cost one shared request, no gh call, and every fact arrives in one poll"
}

test_a_held_green_pr_wakes_once_until_its_head_moves() {
  local h out
  h=$(new_home green)
  add_task "$h" a 1 1000
  github "{\"o/r#1\":{\"headRefOid\":\"$H1\"}}"
  out=$(poll "$h")
  assert_contains "$out" "green: land it with the merge switch (a)" "a green PR was not reported"
  [ -z "$(repoll "$h")" ] || fail "an unchanged green PR woke firstmate again"
  [ -z "$(repoll "$h")" ] || fail "an unchanged green PR woke firstmate a third time"
  github "{\"o/r#1\":{\"headRefOid\":\"$H2\"}}"
  out=$(repoll "$h")
  assert_contains "$out" "green:" "a head that moved after a green report was not reported"
  [ -z "$(repoll "$h")" ] || fail "the moved head was reported twice"
  pass "a green PR wakes firstmate once per head"
}

test_a_refused_merge_is_silent_until_the_pr_changes_state() {
  local h out
  h=$(new_home refused)
  add_task "$h" a 1 1000
  github "{\"o/r#1\":{\"headRefOid\":\"$H1\"}}"
  poll "$h" > /dev/null
  # The merge gate refused: nothing about the PR moved.
  [ -z "$(repoll "$h")" ] || fail "a refused green PR woke firstmate again"
  github "{\"o/r#1\":{\"headRefOid\":\"$H1\",$PENDING}}"
  [ -z "$(repoll "$h")" ] || fail "checks starting again woke firstmate"
  github "{\"o/r#1\":{\"headRefOid\":\"$H1\"}}"
  out=$(repoll "$h")
  assert_contains "$out" "green:" "a PR that turned green again on the same head was not reported"
  pass "a green PR whose merge was refused is silent until its state changes"
}

test_a_parked_green_pr_is_told_once_and_again_when_next() {
  local h out
  h=$(new_home parked)
  add_task "$h" first 1 1000
  add_task "$h" second 2 2000
  github "{\"o/r#1\":{$PENDING}}"
  out=$(poll "$h")
  assert_contains "$out" "second.check.sh: green: waiting behind first" "a parked green PR does not name what it waits behind"
  assert_not_contains "$out" "first.check.sh" "a PR still running its checks was reported"
  [ -z "$(repoll "$h")" ] || fail "a parked green PR woke firstmate again"
  rm "$h/state/first.meta"
  out=$(repoll "$h")
  assert_contains "$out" "second.check.sh: green: land it" "a PR that became next was not reported"
  [ -z "$(repoll "$h")" ] || fail "the next PR was reported twice"
  pass "a parked green PR is reported once, and once more when it becomes next"
}

test_a_held_task_at_the_front_does_not_hide_the_one_behind_it() {
  local h out
  h=$(new_home held)
  add_task "$h" first 1 1000
  add_task "$h" second 2 2000
  printf 'first\n' > "$h/held-ids"
  github '{}'
  out=$(poll "$h")
  assert_contains "$out" "first.check.sh: green: not next to land, because it is held in the backlog" "the held PR was not explained"
  assert_contains "$out" "second.check.sh: green: land it" "a held level task still holds the head of the queue"
  : > "$h/held-ids"
  out=$(repoll "$h")
  assert_contains "$out" "first.check.sh: green: land it" "a released hold was not reported"
  pass "a held green PR is told once, does not block the next, and is told again when released"
}

test_a_merged_pr_wakes_once_while_its_task_goes_on() {
  local h out n
  h=$(new_home merged)
  add_task "$h" a 178 1000
  github '{"o/r#178":{"state":"MERGED"}}'
  printf 'working: next job under this id\n' > "$h/state/a.status"
  out=$(poll "$h")
  [ "$out" = "$h/state/a.check.sh: merged" ] || fail "a merge was not reported exactly once: $out"
  for n in 1 2 3; do [ -z "$(repoll "$h")" ] || fail "the merged PR woke firstmate again, poll $n"; done
  # The task moves to its next PR and back: neither fact is confused or repeated.
  set_pr "$h" a 179
  github '{"o/r#178":{"state":"MERGED"},"o/r#179":{"state":"MERGED"}}'
  out=$(repoll "$h")
  assert_contains "$out" "merged" "the task's next PR landing was not reported"
  set_pr "$h" a 178
  [ -z "$(repoll "$h")" ] || fail "going back to the first PR reported its merge again"
  [ "$(queued "$h" | cut -f4 | sort -u | wc -l | tr -d ' ')" = 2 ] \
    || fail "two PRs of one task share a queue key, so one merge would hide the other"
  pass "a merged PR wakes firstmate once, however long its task goes on"
}

test_an_answer_that_cannot_be_relied_on_is_silent_and_forgets_nothing() {
  local h out
  h=$(new_home unknown)
  add_task "$h" a 1 1000
  github "{\"o/r#1\":{\"headRefOid\":\"$H1\"}}"
  mode fail
  [ -z "$(poll "$h")" ] || fail "a missing answer was reported"
  mode ok
  out=$(poll "$h")
  assert_contains "$out" "green:" "the first good answer was not reported"
  # A merge GitHub cannot tell us about: the old open answer is all there is.
  github '{"o/r#1":{"state":"MERGED"}}'
  mode fail
  [ -z "$(repoll "$h")" ] || fail "a stale answer was reported"
  mode alias-error
  [ -z "$(repoll "$h")" ] || fail "an answer partial for this PR was reported"
  grep -q "green:$H1:next" "$h/state/a.pr-reported" || fail "an unknown answer changed what was reported"
  mode ok
  printf 'not json' > "$h/state/.pr-facts.json"
  out=$(poll "$h")
  assert_contains "$out" "a.check.sh: merged" "the merge was lost after the unreadable answers"
  pass "a missing, stale, partial or unreadable answer is silent and loses nothing"
}

test_a_stale_green_is_not_green() {
  local h
  h=$(new_home stalegreen)
  add_task "$h" a 1 1000
  github '{}'
  FM_STATE_OVERRIDE="$h/state" "$ROOT/bin/fm-pr-facts.sh" read --max-age 0 > /dev/null
  age "$h"
  mode fail
  [ -z "$(poll "$h")" ] || fail "an old green answer was reported as green"
  mode ok
  pass "a green answer that is too old is never reported"
}

test_a_merge_while_nobody_reads_waits_in_the_queue() {
  local h out
  h=$(new_home away)
  add_task "$h" a 1 1000
  github '{}'
  poll "$h" > /dev/null
  github '{"o/r#1":{"state":"MERGED"}}'
  repoll "$h" > /dev/null
  repoll "$h" > /dev/null
  out=$(FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_ROOT_OVERRIDE='' "$ROOT/bin/fm-wake-drain.sh" 2>/dev/null)
  [ "$(printf '%s\n' "$out" | grep -c 'a.check.sh: merged')" = 1 ] || fail "the unread merge did not arrive once: $out"
  pass "a merge nobody was there to read arrives through the durable queue"
}

test_a_wake_that_could_not_be_queued_is_not_recorded() {
  local h out
  h=$(new_home unqueued)
  add_task "$h" a 1 1000
  github '{"o/r#1":{"state":"MERGED"}}'
  mkdir "$h/state/.wake-queue"
  out=$(poll "$h" 2>/dev/null)
  [ -z "$out" ] || fail "a fact that could not be queued was announced: $out"
  [ ! -e "$h/state/a.pr-reported" ] || fail "a fact that could not be queued was recorded as reported"
  rmdir "$h/state/.wake-queue"
  assert_contains "$(poll "$h")" "merged" "the fact did not arrive once the queue could be written"
  pass "a fact is recorded only after the durable queue holds it"
}

test_green_needs_the_rule_and_a_finished_worker() {
  local h out
  h=$(new_home rule no-rule)
  add_task "$h" a 1 1000
  github '{}'
  [ -z "$(poll "$h")" ] || fail "green was reported without the standing merge rule"
  : > "$h/config/merge-green"
  printf '[t=1796144577] working: more to do\n' > "$h/state/a.status"
  [ -z "$(poll "$h")" ] || fail "green was reported while the worker is still working"
  printf '[t=1796144577] done: PR ready\n' > "$h/state/a.status"
  out=$(poll "$h")
  assert_contains "$out" "green:" "green was lost to the polls that stayed silent"
  pass "green is reported only under the rule and once the worker has finished"
}

test_a_closed_pr_that_reopens_is_still_followed() {
  local h out
  h=$(new_home reopened)
  add_task "$h" a 1 1000
  github '{"o/r#1":{"state":"CLOSED"}}'
  [ -z "$(poll "$h")" ] || fail "a closed PR was reported"
  github '{"o/r#1":{"state":"MERGED"}}'
  out=$(repoll "$h")
  assert_contains "$out" "merged" "a PR closed, reopened and merged was never asked about again"
  pass "a closed PR that reopens and lands is reported"
}

# --- the watcher, and an update that changes the poll script ----------------

outdated_template() {  # <home> -> an older version of the poll script
  { head -1 "$TEMPLATE"; echo '# an older version'; tail -n +2 "$TEMPLATE"; } > "$1/old-poll.sh"
  printf '%s' "$1/old-poll.sh"
}
arm() {  # <home> <id> <n> <template>
  fm_pr_poll_prepare "$1/state" "$2" "$(pr_url "$3")" o r "$3" "$4" && fm_pr_poll_publish_prepared
}
start_watcher() {  # <home>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_ROOT_OVERRIDE='' FM_CHECK_INTERVAL=1 FM_POLL=0.2 \
    FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 PATH="$1/fakebin:$PATH" \
    "$ROOT/bin/fm-watch.sh" > "$1/watch.out" 2> "$1/watch.err" &
  WATCHER_PID=$!
}
wait_for() {  # <command...>
  local _
  for _ in $(seq 100); do "$@" && return 0; sleep 0.1; done
  return 1
}
watcher_gone() { ! kill -0 "$WATCHER_PID" 2>/dev/null; }

test_the_watcher_wakes_once_and_survives_a_changed_script() {
  local h
  h=$(new_home watcher)
  add_task "$h" a 1 1000
  # Only the PR poll is under test, so the task has reported nothing yet.
  rm "$h/state/a.status" "$h/config/merge-green"
  github '{}'
  arm "$h" a 1 "$TEMPLATE" || fail "could not arm the poll"
  start_watcher "$h"
  wait_for test -e "$h/state/.pr-facts.json" || fail "the watcher never ran the shared poll: $(cat "$h/watch.err")"
  # The update lands while the watcher runs: the armed copy is now an old one.
  arm "$h" a 1 "$(outdated_template "$h")" || fail "could not arm the older poll"
  wait_for cmp -s "$TEMPLATE" "$h/state/a.check.sh" || fail "a poll armed before the update was not re-armed"
  ! watcher_gone || fail "the update woke firstmate: $(cat "$h/watch.out")"
  github '{"o/r#1":{"state":"MERGED"}}'
  age "$h"
  wait_for watcher_gone || fail "the merge did not wake firstmate"
  WATCHER_PID=
  [ "$(cat "$h/watch.out")" = "check: $h/state/a.check.sh: merged" ] || fail "unexpected wake: $(cat "$h/watch.out")"
  [ "$(queued "$h" | grep -c merged)" = 1 ] || fail "the merge was not queued exactly once"
  pass "the watcher re-arms an outdated poll silently and wakes once for the merge"
}

test_re_arming_accepts_nothing_but_an_armed_poll() {
  local h st
  h=$(new_home rearm)
  st="$h/state"
  add_task "$h" a 1 1000
  arm "$h" a 1 "$(outdated_template "$h")" || fail "could not arm the older poll"
  ! fm_pr_poll_artifacts_valid "$st" a "$TEMPLATE" || fail "an outdated poll authenticated without being re-armed"
  cp "$st/a.check.sh" "$h/saved"
  printf 'echo planted\n' >> "$st/a.check.sh"
  ! fm_pr_poll_rearm_outdated "$st" a "$TEMPLATE" || fail "a check edited after arming was re-armed"
  grep -q planted "$st/a.check.sh" || fail "a refused check was rewritten"
  cat "$h/saved" > "$st/a.check.sh"
  set_pr "$h" a 2
  ! fm_pr_poll_rearm_outdated "$st" a "$TEMPLATE" || fail "a poll for a PR the task no longer records was re-armed"
  set_pr "$h" a 1
  fm_pr_poll_rearm_outdated "$st" a "$TEMPLATE" || fail "a genuine outdated poll was not re-armed"
  fm_pr_poll_artifacts_valid "$st" a "$TEMPLATE" || fail "the re-armed poll does not authenticate"
  pass "re-arming keeps every trust check and only ever publishes today's script"
}

test_ten_prs_cost_one_request_and_no_gh_call
test_a_held_green_pr_wakes_once_until_its_head_moves
test_a_refused_merge_is_silent_until_the_pr_changes_state
test_a_parked_green_pr_is_told_once_and_again_when_next
test_a_held_task_at_the_front_does_not_hide_the_one_behind_it
test_a_merged_pr_wakes_once_while_its_task_goes_on
test_an_answer_that_cannot_be_relied_on_is_silent_and_forgets_nothing
test_a_stale_green_is_not_green
test_a_merge_while_nobody_reads_waits_in_the_queue
test_a_wake_that_could_not_be_queued_is_not_recorded
test_green_needs_the_rule_and_a_finished_worker
test_a_closed_pr_that_reopens_is_still_followed
test_the_watcher_wakes_once_and_survives_a_changed_script
test_re_arming_accepts_nothing_but_an_armed_poll
