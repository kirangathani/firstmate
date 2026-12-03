#!/usr/bin/env bash
# Tests for bin/fm-codex-relay.sh, the Codex wake relay.
#
# The reproduced failure (2026-12-02): an idle Codex primary with a healthy
# watcher at turn end, the watcher then expiring, and a worker event arriving
# afterwards that no session ever received. Each test drives the real watcher
# against a disposable home and a fake `codex` that records every queued message,
# so "the session received it" means "a message for that exact thread reached
# codex queue".
# Every start_holder script is single-quoted on purpose: it expands inside the
# stand-in session, not here.
# shellcheck disable=SC2016
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RELAY="$ROOT/bin/fm-codex-relay.sh"
TMP_ROOT=$(fm_test_tmproot fm-codex-relay)
HOLDERS=()

cleanup_holders() {
  local pid
  for pid in "${HOLDERS[@]}"; do
    kill "$pid" 2>/dev/null || true
  done
}
trap cleanup_holders EXIT

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/bin"
  : > "$home/state/worker.meta"
  # A fake codex: `queue --help` succeeds, `queue --thread T --message M`
  # appends one line "T<TAB>M" with M's newlines flattened.
  cat > "$home/bin/codex" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = queue ] || exit 2
[ "${2:-}" = --help ] && exit 0
thread= msg=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --thread) thread=$2; shift 2 ;;
    --message) msg=$2; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s\t%s\n' "$thread" "$(printf '%s' "$msg" | tr '\n' ' ')" >> "$FAKE_CODEX_LOG"
SH
  chmod +x "$home/bin/codex"
  printf '%s\n' "$home"
}

# Always called in a subshell - `$(...)` or `&` - because it execs, which keeps
# $! naming the process itself rather than a wrapper subshell.
relay_env() {
  local home=$1
  shift
  exec env -u CODEX_THREAD_ID -u CLAUDE_PID -u FM_STATE_OVERRIDE -u FM_ROOT_OVERRIDE \
    FM_HOME="$home" FM_CODEX_BIN="$home/bin/codex" FAKE_CODEX_LOG="$home/queued.log" \
    FM_CODEX_RELAY_POLL=1 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 "$@"
}

# A stand-in harness process: bash invoked through a link named `codex`, so the
# kernel names it codex and bin/fm-session-lock-lib.sh recognises it as a session
# exactly as it does a real Codex process.
mkdir -p "$TMP_ROOT/harness"
ln -s "$(command -v bash)" "$TMP_ROOT/harness/codex"

# Start a long-lived "session" that takes the home's session lock and runs
# <script> as its own descendant, so ownership resolves exactly as it does for a
# Codex hook or command. Its pid lands in $HOLDER.
start_holder() {
  local home=$1 script=$2
  relay_env "$home" "$TMP_ROOT/harness/codex" -c '
    . "$1/bin/fm-session-lock-lib.sh"
    fm_session_lock_write "$FM_HOME/state" "$$"
    eval "$2"
    while :; do sleep 1; done
  ' _ "$ROOT" "$script" >/dev/null 2>&1 &
  HOLDER=$!
  HOLDERS+=("$HOLDER")
}

wait_for() {
  local tries=$1 i
  shift
  for i in $(seq 1 "$tries"); do
    "$@" && return 0
    sleep 0.25
  done
  return 1
}

relay_pid() { cat "$1/state/.codex-relay.lock/pid" 2>/dev/null; }
relay_alive() { local p; p=$(relay_pid "$1") && kill -0 "$p" 2>/dev/null; }
relay_gone() { ! relay_alive "$1"; }
queued_has() { grep -F -- "$2" "$1/queued.log" >/dev/null 2>&1; }
# Distinct live watcher pids recorded anywhere in the singleton: the lock is a
# symlink to its owner directory, so the same pid appears under both names.
watcher_count() {
  local d p
  for d in "$1"/state/.watch.lock "$1"/state/.watch.lock.owner.*; do
    p=$(cat "$d/pid" 2>/dev/null) || continue
    kill -0 "$p" 2>/dev/null && printf '%s\n' "$p"
  done | sort -u | wc -l | tr -d ' '
}

test_idle_session_receives_worker_events_after_turn_end() {
  local home
  home=$(make_home idle)
  start_holder "$home" '"$1/bin/fm-codex-relay.sh" ensure --thread thread-A > "$FM_HOME/ensure.out" 2>&1'
  wait_for 40 grep -q '^relay:' "$home/ensure.out" || fail "ensure never reported"
  relay_alive "$home" || fail "relay did not start: $(cat "$home/ensure.out" 2>/dev/null)"
  assert_contains "$(cat "$home/ensure.out")" "relay: started pid=" "ensure did not report the start: $(cat "$home/ensure.out")"
  # The parked review, then the refused restart, arriving after the turn ended.
  printf '[t=1] needs-decision [key=nm-run]: run parked at review (awaiting_approval)\n' >> "$home/state/worker.status"
  wait_for 60 queued_has "$home" "signal:" || fail "parked review never reached the session: $(cat "$home/state/.codex-relay.log")"
  assert_contains "$(cat "$home/queued.log")" $'thread-A\t[firstmate wake relay] signal:' "relayed wake lacks the thread or the marker"
  FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2>&1
  : > "$home/queued.log"
  printf '[t=2] blocked [key=nm-run]: the pipeline refused this attach (rc=1); next action recover_custody\n' >> "$home/state/worker.status"
  wait_for 60 queued_has "$home" "signal:" || fail "refused restart never reached the session"
  assert_contains "$(cat "$home/queued.log")" "bin/fm-wake-drain.sh" "relayed wake does not tell the session to drain"
  relay_alive "$home" || fail "relay did not keep watching after delivering"
  pass "an idle session receives a parked review and a refused restart through codex queue"
}

test_repeated_ensures_leave_one_relay_and_one_watcher() {
  local home first
  home=$(make_home repeat)
  start_holder "$home" '
    for i in 1 2 3 4 5 6; do "$1/bin/fm-codex-relay.sh" ensure --quiet --thread thread-repeat & done; wait
    "$1/bin/fm-codex-relay.sh" ensure --thread thread-repeat > "$FM_HOME/ensure.out" 2>&1'
  wait_for 40 relay_alive "$home" || fail "relay did not start"
  wait_for 40 test -s "$home/ensure.out" || fail "final ensure did not finish"
  first=$(relay_pid "$home")
  assert_contains "$(cat "$home/ensure.out")" "relay: watching for thread-repeat (pid $first)" "a repeated ensure did not find the live relay"
  sleep 2
  [ "$(relay_pid "$home")" = "$first" ] || fail "the relay changed under repeated ensures"
  [ "$(pgrep -f "fm-codex-relay.sh run thread-repeat" | wc -l)" -eq 1 ] || fail "more than one relay process is running"
  [ "$(watcher_count "$home")" -le 1 ] || fail "more than one watcher is running"
  pass "concurrent and repeated ensures leave exactly one relay and at most one watcher"
}

test_non_owner_session_is_refused() {
  local home out status=0 rival
  home=$(make_home rival)
  sleep 600 &
  rival=$!
  HOLDERS+=("$rival")
  (. "$ROOT/bin/fm-session-lock-lib.sh"; fm_session_lock_write "$home/state" "$rival")
  out=$(relay_env "$home" "$RELAY" ensure --thread thread-A 2>&1) || status=$?
  expect_code 3 "$status" "non-owner ensure exit"
  assert_contains "$out" "read-only" "non-owner refusal line missing"
  relay_gone "$home" || fail "a non-owner started a relay"
  pass "a session that does not hold the session lock cannot start a relay"
}

test_inherited_thread_variable_alone_is_not_trusted_from_a_worker_pane() {
  local home out status=0 rival
  home=$(make_home leaked)
  sleep 600 &
  rival=$!
  HOLDERS+=("$rival")
  (. "$ROOT/bin/fm-session-lock-lib.sh"; fm_session_lock_write "$home/state" "$rival")
  out=$(relay_env "$home" env CODEX_THREAD_ID=leaked-thread "$RELAY" ensure 2>&1) || status=$?
  expect_code 3 "$status" "leaked-variable ensure exit"
  [ ! -s "$home/queued.log" ] || fail "a worker pane with a leaked thread id queued a message"
  pass "a worker pane carrying the primary's leaked thread id cannot start a relay"
}

test_lock_moving_stops_the_relay_and_its_messages() {
  local home rival watcher
  home=$(make_home moved)
  start_holder "$home" '"$1/bin/fm-codex-relay.sh" ensure --quiet --thread thread-A'
  wait_for 40 relay_alive "$home" || fail "relay did not start"
  wait_for 40 test -e "$home/state/.watch.lock/pid" || fail "relay never started its watcher"
  watcher=$(cat "$home/state/.watch.lock/pid")
  sleep 600 &
  rival=$!
  HOLDERS+=("$rival")
  (. "$ROOT/bin/fm-session-lock-lib.sh"; fm_session_lock_write "$home/state" "$rival")
  wait_for 40 relay_gone "$home" || fail "relay kept running after the lock moved"
  wait_for 20 eval "! kill -0 $watcher 2>/dev/null" || fail "relay left its watcher running after standing down"
  printf 'blocked: event after the lock moved\n' >> "$home/state/worker.status"
  sleep 3
  [ ! -s "$home/queued.log" ] || fail "a stood-down relay still queued a message: $(cat "$home/queued.log")"
  pass "the relay stands down with its watcher when the session lock moves, and sends nothing more"
}

test_new_thread_replaces_the_relay() {
  local home first
  home=$(make_home rethread)
  start_holder "$home" '
    "$1/bin/fm-codex-relay.sh" ensure --quiet --thread thread-old
    "$1/bin/fm-codex-relay.sh" ensure --quiet --thread thread-B
    touch "$FM_HOME/done"'
  wait_for 60 test -e "$home/done" || fail "ensures did not finish"
  first=$(relay_pid "$home")
  assert_contains "$(cat "$home/state/.codex-relay.target")" "thread-B" "relay did not move to the new thread"
  [ "$(pgrep -f "fm-codex-relay.sh run thread-old" | wc -l)" -eq 0 ] || fail "the old thread's relay is still running"
  printf 'blocked: event for the new thread\n' >> "$home/state/worker.status"
  wait_for 60 queued_has "$home" $'thread-B\t' || fail "the new thread never received the wake"
  queued_has "$home" $'thread-old\t' && fail "the old thread received a wake after being replaced"
  [ -n "$first" ] || fail "no relay pid recorded"
  pass "a new thread id replaces the relay so wakes reach the active conversation only"
}

test_replacement_is_not_kept_waiting_by_the_watcher_poll_sleep() {
  # At the production poll interval the stopped relay's watcher is asleep for up
  # to 15s, longer than ensure waits for a replaced relay to stop.
  local home
  home=$(make_home slow-poll)
  start_holder "$home" '
    export FM_POLL=15
    "$1/bin/fm-codex-relay.sh" ensure --quiet --thread thread-slow-old
    sleep 2
    "$1/bin/fm-codex-relay.sh" ensure --thread thread-slow-new > "$FM_HOME/replace.out" 2>&1; echo "rc=$?" >> "$FM_HOME/replace.out"'
  wait_for 60 grep -q '^rc=' "$home/replace.out" || fail "replacing ensure did not finish"
  assert_contains "$(cat "$home/replace.out")" "rc=0" "replacing a relay at the production poll interval failed: $(cat "$home/replace.out")"
  assert_contains "$(cat "$home/state/.codex-relay.target")" "thread-slow-new" "the replacement relay is not the live one"
  pass "a replaced relay stops its watcher at once instead of waiting out the poll sleep"
}

test_foreign_watcher_is_waited_out_and_its_unread_wake_relayed() {
  local home foreign
  home=$(make_home foreign)
  # A checkpoint the session yielded from: it holds the watcher singleton and
  # will catch the next wake, which then goes nowhere because the turn ended.
  relay_env "$home" "$ROOT/bin/fm-watch.sh" > "$home/foreign.out" 2>&1 &
  foreign=$!
  HOLDERS+=("$foreign")
  wait_for 40 test -e "$home/state/.watch.lock/pid" || fail "foreign watcher did not start"
  start_holder "$home" '"$1/bin/fm-codex-relay.sh" ensure --quiet --thread thread-A'
  wait_for 40 relay_alive "$home" || fail "relay did not start beside a foreign watcher"
  sleep 2
  [ "$(watcher_count "$home")" -eq 1 ] || fail "the relay started a second watcher beside the foreign one"
  printf 'blocked: caught by the orphaned checkpoint\n' >> "$home/state/worker.status"
  wait_for 40 eval "! kill -0 $foreign 2>/dev/null" || fail "foreign watcher never fired"
  wait_for 60 queued_has "$home" "queued wakes are pending" || fail "the orphaned checkpoint's wake was never relayed: $(cat "$home/state/.codex-relay.log")"
  pass "a watcher already holding the singleton is waited out, and the wake it caught is relayed"
}

test_checkpoint_defers_to_a_live_relay_and_never_starts_one() {
  local home
  home=$(make_home checkpoint)
  start_holder "$home" '
    "$1/bin/fm-watch-checkpoint.sh" --seconds 1 > "$FM_HOME/before.out" 2>&1
    "$1/bin/fm-codex-relay.sh" ensure --quiet --thread thread-cp
    "$1/bin/fm-watch-checkpoint.sh" --seconds 1 > "$FM_HOME/after.out" 2>&1; echo "rc=$?" >> "$FM_HOME/after.out"'
  wait_for 60 grep -q '^rc=' "$home/after.out" || fail "checkpoint beside the relay did not finish"
  assert_contains "$(cat "$home/before.out")" "checkpoint: no actionable wake within 1s" "a checkpoint with no relay changed behaviour"
  [ ! -s "$home/queued.log" ] || fail "a checkpoint queued a message"
  assert_contains "$(cat "$home/after.out")" "checkpoint: not needed - relay: watching for thread-cp" "checkpoint did not defer to the live relay"
  assert_contains "$(cat "$home/after.out")" "rc=0" "deferring to the relay was reported as a failure"
  pass "a checkpoint defers to a live relay and never starts one itself"
}

test_away_mode_and_missing_thread_and_empty_fleet() {
  local home out status
  home=$(make_home afk)
  : > "$home/state/.afk"
  start_holder "$home" '"$1/bin/fm-codex-relay.sh" ensure --thread thread-A > "$FM_HOME/afk.out" 2>&1; echo "rc=$?" >> "$FM_HOME/afk.out"'
  wait_for 40 grep -q '^rc=' "$home/afk.out" || fail "afk ensure did not finish"
  assert_contains "$(cat "$home/afk.out")" "rc=4" "away mode did not return 4"
  relay_gone "$home" || fail "a relay started in away mode"
  rm -f "$home/state/.afk"
  start_holder "$home" '"$1/bin/fm-codex-relay.sh" ensure > "$FM_HOME/nothread.out" 2>&1; echo "rc=$?" >> "$FM_HOME/nothread.out"'
  wait_for 40 grep -q '^rc=' "$home/nothread.out" || fail "thread-less ensure did not finish"
  assert_contains "$(cat "$home/nothread.out")" "rc=1" "a missing thread id did not fail"
  rm -f "$home/state/worker.meta"
  start_holder "$home" '"$1/bin/fm-codex-relay.sh" ensure --thread thread-A > "$FM_HOME/empty.out" 2>&1; echo "rc=$?" >> "$FM_HOME/empty.out"'
  wait_for 40 grep -q '^rc=' "$home/empty.out" || fail "empty-fleet ensure did not finish"
  assert_contains "$(cat "$home/empty.out")" "rc=0" "an empty fleet was treated as a failure"
  relay_gone "$home" || fail "a relay started with nothing to supervise"
  status=0
  out=$(relay_env "$home" "$RELAY" bogus 2>&1) || status=$?
  expect_code 2 "$status" "unknown subcommand exit"
  pass "away mode, a missing thread id, and an empty fleet each start no relay"
}

if [ "$#" -gt 0 ]; then
  "$@"
  exit
fi
test_idle_session_receives_worker_events_after_turn_end
test_repeated_ensures_leave_one_relay_and_one_watcher
test_non_owner_session_is_refused
test_inherited_thread_variable_alone_is_not_trusted_from_a_worker_pane
test_lock_moving_stops_the_relay_and_its_messages
test_new_thread_replaces_the_relay
test_replacement_is_not_kept_waiting_by_the_watcher_poll_sleep
test_foreign_watcher_is_waited_out_and_its_unread_wake_relayed
test_checkpoint_defers_to_a_live_relay_and_never_starts_one
test_away_mode_and_missing_thread_and_empty_fleet
