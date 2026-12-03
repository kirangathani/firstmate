#!/usr/bin/env bash
# Behavior tests for the primary turn-end supervision guard (docs/turnend-guard.md).
#
# Two layers:
#   PREDICATE  - bin/fm-supervision-lib.sh, the shared beacon/status computation
#                used by fm-guard.sh and by the hook's banner details.
#   HOOK       - bin/fm-turnend-guard.sh, the shared primary hook predicate that
#                scopes in-flight work to the PRIMARY checkout only and requires
#                a live, identity-matched watcher lock plus a fresh beacon.
# All hermetic over temp dirs; no real agent session is invoked.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=bin/fm-supervision-lib.sh
. "$ROOT/bin/fm-supervision-lib.sh"
# Sourced for FM_ACK_GRACE_DEFAULT: the unactioned-report cases below must be
# sized from the window the guard actually enforces, read at run time. A hardcoded
# offset would keep passing after that window was widened past it, which is the
# one change those cases exist to catch.
# shellcheck source=bin/fm-ack-lib.sh
. "$ROOT/bin/fm-ack-lib.sh"
# Sourced for FM_WATCH_POLL_SECS_INT: the handover cases below must be sized
# from the window reason 1 actually allows, read at run time. A hardcoded
# offset would keep passing after that window changed, which is the one change
# those cases exist to catch.
# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"
# Sourced for fm_watcher_takeover_pending, whose window edge is asserted
# directly below rather than through the hook.
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"

# Comfortably outside the handover window while still inside the beacon GRACE
# reason 1 uses, so the "beacon too old" case fails for the handover reason under
# test and not because the guard stopped looking. There is deliberately no
# matching "one second inside" constant: the hook forks a subshell, jq, and a
# pool scan before it reads the beacon, so a fixture aged to the last second
# inside the window crosses it under load and the case fails for the clock
# rather than the code (observed at load average 73 on this box, 2026-09-17).
# The hook cases therefore use a beacon aged zero, which is also exactly what a
# watcher that has just exited leaves behind, and the window's own edge is
# pinned directly against the predicate in test_takeover_predicate_window_edges
# below, where no fork sits between the fixture and the comparison.
BEACON_PAST_POLL=$((FM_WATCH_POLL_SECS_INT + 5))

TMP_ROOT=$(fm_test_tmproot fm-turnend-guard)
fm_git_identity fmtest fmtest@example.invalid

REQUIRED_REASON='repair missing watcher supervision by issuing six waiting arms in one reply'

# --- PREDICATE: bin/fm-supervision-lib.sh -----------------------------------

test_predicate_healthy_no_inflight() {
  local state="$TMP_ROOT/pred-empty/state"
  mkdir -p "$state"
  if fm_supervision_unhealthy "$state" 300; then
    fail "predicate reported unhealthy with zero in-flight tasks"
  fi
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "expected zero in-flight, got $FM_SUP_IN_FLIGHT"
  pass "fm_supervision_unhealthy: false with no state/*.meta at all"
}

test_predicate_unhealthy_no_beacon() {
  local state="$TMP_ROOT/pred-nobeat/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  fm_supervision_unhealthy "$state" 300 || fail "predicate did not fire: in-flight task, beacon never seen"
  [ "$FM_SUP_IN_FLIGHT" -eq 1 ] || fail "expected 1 in-flight, got $FM_SUP_IN_FLIGHT"
  [ "$FM_SUP_WATCHER_FRESH" = false ] || fail "beacon absent must not read as fresh"
  [ "$FM_SUP_BEACON_DESC" = never ] || fail "beacon description should be 'never', got $FM_SUP_BEACON_DESC"
  pass "fm_supervision_unhealthy: true with in-flight task and no beacon ever"
}

test_predicate_unhealthy_stale_beacon() {
  local state="$TMP_ROOT/pred-stale/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  touch -t 202001010000 "$state/.last-watcher-beat"
  fm_supervision_unhealthy "$state" 300 || fail "predicate did not fire: in-flight task, beacon far outside grace"
  [ "$FM_SUP_WATCHER_FRESH" = false ] || fail "an ancient beacon must not read as fresh"
  pass "fm_supervision_unhealthy: true with in-flight task and a beacon far outside the grace window"
}

test_predicate_healthy_fresh_beacon() {
  local state="$TMP_ROOT/pred-fresh/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  touch "$state/.last-watcher-beat"
  if fm_supervision_unhealthy "$state" 300; then
    fail "predicate fired despite a fresh beacon"
  fi
  [ "$FM_SUP_WATCHER_FRESH" = true ] || fail "a beacon touched just now must read as fresh"
  pass "fm_supervision_unhealthy: false with in-flight task and a fresh beacon"
}

test_predicate_queue_pending_flag() {
  local state="$TMP_ROOT/pred-queue/state"
  mkdir -p "$state"
  fm_supervision_status "$state" 300
  [ "$FM_SUP_QUEUE_PENDING" = false ] || fail "empty/absent wake queue must not read as pending"
  printf 'record\n' > "$state/.wake-queue"
  fm_supervision_status "$state" 300
  [ "$FM_SUP_QUEUE_PENDING" = true ] || fail "a non-empty wake queue must read as pending"
  pass "fm_supervision_status: FM_SUP_QUEUE_PENDING tracks state/.wake-queue"
}

# --- HOOK: bin/fm-turnend-guard.sh ------------------------------------------
#
# Each scenario gets its own directory carrying a copy of the two guard scripts
# under bin/, so the hook (invoked by absolute path) resolves its own FM_ROOT to
# that scenario dir regardless of the test's cwd.

# The scenario's bin/ is DERIVED from the real bin/ at run time, never a
# hand-maintained list of the guard's dependencies. Such a list is a second copy
# of that dependency set and rots the moment the guard gains a sibling: the same
# shape took main red once already (tests/fm-backend.test.sh's old-bin shim, #44)
# because the defect is invisible on the PR that introduces it.
# Copies, not symlinks: several scenarios below overwrite an entry in the
# scenario's own bin/ with a stub, and a symlink would write that stub straight
# back into the real repo file.
install_guard_scripts() {
  local dir=$1
  mkdir -p "$dir/bin"
  cp -R "$ROOT"/bin/. "$dir/bin/"
  mkdir -p "$dir/docs"
  cp -R "$ROOT/docs/supervision-protocols" "$dir/docs/supervision-protocols"
}

mark_codex_hook_root() {
  local dir=$1
  mkdir -p "$dir/.codex"
  printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"fm-turnend-guard.sh"}]}]}}\n' > "$dir/.codex/hooks.json"
}

# A primary-shaped checkout: plain (non-worktree) git repo, AGENTS.md, bin/,
# state/ - everything the hook's scoping check requires to treat it as primary.
make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# Same shape as primary, plus the .fm-secondmate-home marker bin/fm-home-seed.sh
# writes at seed time (regardless of treehouse-lease or git-clone acquisition).
make_secondmate_dir() {
  local dir=$1
  make_primary_dir "$dir" >/dev/null
  printf 'sm-test-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

# A genuine linked `git worktree` of a base repo - the shape bin/fm-spawn.sh
# always hands crewmate/scout tasks working on firstmate itself. git-dir and
# git-common-dir differ here, unlike a plain checkout.
make_crewmate_worktree_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/turnend-guard-test-branch
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# A secondmate home's OWN child crew/scout worktree: a genuine linked git
# worktree of the secondmate home, so git-dir != git-common-dir exactly as for a
# main-home child worktree. A child worktree never carries the gitignored
# .fm-secondmate-home marker, so the marker force-include never fires for it and
# it stays exempt through the linked-worktree git-dir test.
make_secondmate_child_worktree_dir() {
  local home=$1 dir=$2
  git -C "$home" worktree add --quiet -b fm/turnend-secondmate-child "$dir"
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# A treehouse-leased secondmate HOME: a genuine linked `git worktree` (git-dir !=
# git-common-dir, exactly like a default treehouse-leased home) that DOES carry a
# valid .fm-secondmate-home marker. This is the production topology the plain
# git-init secondmate fixture cannot represent; the guard must force-INCLUDE it
# as a guarded primary via the marker, not exempt it as a linked worktree.
make_secondmate_linked_home_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/turnend-secondmate-linked-home
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf 'sm-linked-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

# The pool-below-floor reason is pinned OFF here, and only here. Every case that
# uses this helper was written to assert one specific reason, and a fixture has
# no dormant arms at all, so leaving the floor at its production value would make
# each of them block for the pool instead - passing for the wrong reason, or
# failing a silent-healthy-turn assertion that is still perfectly correct. The
# reason's own two directions are asserted in the dedicated cases below, which
# call the hook with the real floor.
run_hook() {
  local dir=$1 stop_active=$2 home
  home=$(cd "$dir" && pwd)
  printf '{"stop_hook_active":%s}' "$stop_active" \
    | CLAUDECODE=1 FM_HOME="$home" FM_ARM_POOL_FLOOR=0 bash "$dir/bin/fm-turnend-guard.sh" 2>&1
}

# Same, with the pool reason live and the floor stated by the caller.
run_hook_with_pool_floor() {
  local dir=$1 stop_active=$2 floor=$3 home
  home=$(cd "$dir" && pwd)
  printf '{"stop_hook_active":%s}' "$stop_active" \
    | CLAUDECODE=1 FM_HOME="$home" FM_ARM_POOL_FLOOR="$floor" bash "$dir/bin/fm-turnend-guard.sh" 2>&1
}

# Register <n> live processes as this home's waiting arms. Real pids, because the
# count deliberately believes nothing it cannot see running.
ARM_POOL_SEEDED_PIDS=
seed_arm_pool() {
  local dir=$1 count=$2 i pid
  mkdir -p "$dir/state/.arm-pool"
  i=0
  while [ "$i" -lt "$count" ]; do
    sleep 60 >/dev/null 2>&1 &
    pid=$!
    ARM_POOL_SEEDED_PIDS="$ARM_POOL_SEEDED_PIDS $pid"
    # Empty identity and empty session are what a fixture home yields: no /proc
    # identity is recorded for it and no session lock was ever claimed.
    printf '\t\t%s\tdormant\n' "$(date +%s)" > "$dir/state/.arm-pool/$pid"
    i=$((i + 1))
  done
}

clear_arm_pool_seed() {
  local pid
  for pid in $ARM_POOL_SEEDED_PIDS; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  ARM_POOL_SEEDED_PIDS=
}

nonexistent_pid() {
  local pid=999999
  while kill -0 "$pid" 2>/dev/null; do
    pid=$((pid + 1))
  done
  printf '%s\n' "$pid"
}

watcher_identity() {
  local dir=$1 pid=$2
  FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$pid"
}

record_watcher_lock() {
  local dir=$1 pid=$2 identity=$3 root bin_dir
  root=$(cd "$dir" && pwd)
  bin_dir=$(cd "$dir/bin" && pwd)
  mkdir -p "$dir/state/.watch.lock"
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$root" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$bin_dir/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
}

test_hook_silent_when_no_work_in_flight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-idle")
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must exit 0 with no in-flight work"
  [ -z "$out" ] || fail "hook produced output with no in-flight work: $out"
  pass "fm-turnend-guard: silent no-op with nothing in flight"
}

# --- reason 1: a watcher handover in progress is supervision, not a blackout --
#
# When the watcher that just fired exits, the lock names a dead pid until the
# next dormant arm takes the singleton over, a gap of a few seconds. Reason 1
# used to read that gap as a blind turn and demand a full refill while the arms
# were already waiting (measured on this home 2026-09-17: six wasted model
# calls, five arms waiting). The fixtures below pin the pool floor at 0 so only
# reason 1 can speak; reason 5's own two directions are asserted separately.

# Age the beacon by <seconds> without sleeping.
age_beacon() {  # <dir> <seconds>
  touch -d "@$(( $(date +%s) - $2 ))" "$1/state/.last-watcher-beat"
}

# The window's own edge, asserted against the predicate rather than the hook so
# no fork sits between aging the beacon and reading it. Both bounds are stated
# as the poll argument rather than as a beacon age, so neither can be crossed by
# the clock: a beacon aged AGE is never younger than a window of AGE (it only
# grows), and a window of AGE plus a minute would need a minute of drift to fail.
test_takeover_predicate_window_edges() {
  local dir age
  dir="$TMP_ROOT/pred-takeover/state"
  mkdir -p "$dir"
  age=30
  touch -d "@$(( $(date +%s) - age ))" "$dir/.last-watcher-beat"
  fm_watcher_takeover_pending "$dir" 1 $((age + 60)) \
    || fail "a beacon inside the window with an arm waiting must read as a handover"
  if fm_watcher_takeover_pending "$dir" 1 "$age"; then
    fail "a beacon exactly at the window edge must not read as a handover"
  fi
  if fm_watcher_takeover_pending "$dir" 0 $((age + 60)); then
    fail "an empty pool must never read as a handover, however fresh the beacon"
  fi
  if fm_watcher_takeover_pending "$dir" "" $((age + 60)); then
    fail "an unreadable pool depth is not a member count and must not read as a handover"
  fi
  find "$dir" -name .last-watcher-beat -delete
  if fm_watcher_takeover_pending "$dir" 1 $((age + 60)); then
    fail "a home that has never had a beacon must not read as a handover"
  fi
  pass "fm_watcher_takeover_pending: needs both a beacon inside the window and a waiting arm"
}

test_hook_silent_during_a_handover_with_arms_waiting() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-handover-waiting")
  : > "$dir/state/task1.meta"
  # No live watcher lock at all: exactly what the gap between one watcher
  # exiting and the next taking over looks like on disk.
  age_beacon "$dir" 0
  seed_arm_pool "$dir" 2
  out=$(run_hook_with_pool_floor "$dir" false 1); status=$?
  clear_arm_pool_seed
  expect_code 0 "$status" "a fresh beacon plus a waiting arm is a handover, not a blind turn"
  [ -z "$out" ] || fail "hook produced output during an ordinary watcher handover: $out"
  pass "fm-turnend-guard: silent while a waiting arm is taking the watch over"
}

test_hook_blocks_during_a_handover_with_no_arms_waiting() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-handover-empty")
  : > "$dir/state/task1.meta"
  age_beacon "$dir" 0
  # Pool floor 0, so reason 5 cannot fire and the block below is reason 1's.
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "a fresh beacon with an EMPTY pool has nobody taking over and must still block"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks when the beacon is fresh but no arm is waiting to take over"
}

test_hook_blocks_when_the_beacon_predates_a_handover_window() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-handover-stale-beacon")
  : > "$dir/state/task1.meta"
  age_beacon "$dir" "$BEACON_PAST_POLL"
  seed_arm_pool "$dir" 2
  out=$(run_hook_with_pool_floor "$dir" false 1); status=$?
  clear_arm_pool_seed
  expect_code 2 "$status" "a beacon older than one poll cycle is a real blackout, whatever the pool holds"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: waiting arms never excuse a beacon older than one poll cycle"
}

# The handover exemption is reason 1's alone. A pool at its floor still ends the
# turn with a refill, which is the whole point of reason 5 - and a handover is
# exactly when the pool has just spent a member, so the two must not cancel out.
test_hook_still_blocks_for_the_pool_floor_during_a_handover() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-handover-pool-floor")
  : > "$dir/state/task1.meta"
  age_beacon "$dir" 0
  seed_arm_pool "$dir" 1
  out=$(run_hook_with_pool_floor "$dir" false 2); status=$?
  clear_arm_pool_seed
  expect_code 2 "$status" "a handover must not suppress the pool-below-floor refill"
  assert_contains "$out" "TOO FEW EARS LEFT TO HEAR THE NEXT WAKES" \
    "the block during a handover must be the pool reason, not the blind-turn reason"
  case "$out" in
    *"TURN WOULD END BLIND"*)
      fail "a handover must not also report a supervision blackout"$'\n'"$out" ;;
  esac
  pass "fm-turnend-guard: a handover still blocks for the pool floor, and only for it"
}

test_hook_blocks_when_fresh_beacon_has_no_live_lock() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fresh-no-lock")
  : > "$dir/state/task1.meta"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when a fresh beacon has no live watcher lock"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks when a fresh beacon has no live watcher lock"
}

test_hook_blocks_when_dead_lock_has_fresh_beacon() {
  local dir dead out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-dead-lock-fresh")
  dead=$(nonexistent_pid)
  : > "$dir/state/task1.meta"
  record_watcher_lock "$dir" "$dead" "dead watcher identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when the watcher lock pid is dead despite a fresh beacon"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks on a dead watcher lock even when the beacon is fresh"
}

test_hook_silent_with_live_lock_and_fresh_beacon() {
  local dir pid identity out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-live-lock-fresh")
  : > "$dir/state/task1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "hook must exit 0 with a live identity-matched watcher lock and fresh beacon"
  [ -z "$out" ] || fail "hook produced output despite a live fresh watcher lock: $out"
  pass "fm-turnend-guard: silent no-op with a live watcher lock and fresh beacon"
}

# --- reason 3: a reported state left unanswered -------------------------------
#
# bin/fm-guard.sh has raised this exact finding since #35 and exits 0, so acting
# on it was the agent's to choose. These cases pin the consequence: with
# supervision perfectly healthy, a turn still cannot END while a worker's
# reported state sits unanswered.
#
# Every offset is derived from FM_ACK_GRACE_DEFAULT rather than written down, so
# widening that window cannot leave these cases passing against a guard that no
# longer fires when they say it does.
UNACTIONED_PAST_GRACE=$(( FM_ACK_GRACE_DEFAULT * 2 ))
UNACTIONED_INSIDE_GRACE=$(( FM_ACK_GRACE_DEFAULT / 2 ))
# Reason 3's other half ages against a different window, so it is sized from that
# window's own constant read at runtime rather than from a second literal.
PAUSE_PAST_WINDOW=$(( FM_ACK_PAUSE_RECHECK_DEFAULT + 60 ))

# A primary whose supervision is entirely healthy: live identity-matched watcher
# lock, fresh beacon. Anything these cases block on is therefore reason 3 alone.
# Echoes "<dir> <pid>"; the caller must reap the pid.
make_supervised_primary() {  # <dir>
  local dir pid identity
  dir=$(make_primary_dir "$1")
  : > "$dir/state/task1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  # A deterministic current-state reader, so these cases test the guard rather
  # than whatever a real reader makes of a scenario dir with no worker in it.
  cat > "$dir/crew-state-stub" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FM_TEST_CREW_STATE:-state: done · source: status-log · finished}"
SH
  chmod +x "$dir/crew-state-stub"
  printf '%s %s\n' "$dir" "$pid"
}

# run_hook with the clock advanced, so a status line ages without sleeping.
run_hook_aged() {  # <dir> <age-seconds>
  local dir=$1 age=$2 home
  home=$(cd "$dir" && pwd)
  printf '{"stop_hook_active":false}' | CLAUDECODE=1 FM_HOME="$home" \
    FM_ACK_NOW="$(( $(date +%s) + age ))" \
    FM_CREW_STATE_BIN="$dir/crew-state-stub" \
    FM_ARM_POOL_FLOOR=0 \
    bash "$dir/bin/fm-turnend-guard.sh" 2>&1
}

test_hook_blocks_on_a_reported_state_left_unanswered() {
  local dir pid out status
  read -r dir pid < <(make_supervised_primary "$TMP_ROOT/hook-unactioned")
  printf 'done: implementation committed on fm/task1\n' > "$dir/state/task1.status"

  out=$(run_hook_aged "$dir" "$UNACTIONED_PAST_GRACE"); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true

  expect_code 2 "$status" \
    "supervision was healthy and a finished task sat unanswered past the grace window; the turn ended anyway"
  assert_contains "$out" "TURN WOULD END WITH A REPORTED STATE UNANSWERED" \
    "the block did not name its reason"
  assert_contains "$out" "task1" "the block did not name the task"
  assert_contains "$out" "implementation committed" \
    "the block did not quote the worker's own line as evidence"
  assert_contains "$out" "bin/fm-ack.sh" "the block did not say how to record the action"
  assert_not_contains "$out" "SUPERVISION IS OFF" \
    "a healthy watcher was reported as down - reason 3 must not borrow reason 1's banner"
  pass "fm-turnend-guard: a turn cannot end with a worker's reported state unanswered"
}

# The noise bound. A guard that fired on every fresh report would block turns
# constantly and be turned off, which is worse than no guard.
test_hook_silent_on_a_report_inside_the_grace_window() {
  local dir pid out status
  read -r dir pid < <(make_supervised_primary "$TMP_ROOT/hook-unactioned-fresh")
  printf 'done: implementation committed on fm/task1\n' > "$dir/state/task1.status"

  out=$(run_hook_aged "$dir" "$UNACTIONED_INSIDE_GRACE"); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true

  expect_code 0 "$status" "the guard blocked a turn on a report firstmate had only just been handed"
  [ -z "$out" ] || fail "the guard printed on a healthy turn: $out"
  pass "fm-turnend-guard: a report still inside the grace window neither blocks nor prints"
}

# Every silencer bin/fm-ack-lib.sh owns has to hold at this surface too, or the
# block would fire on states that are legitimately someone else's turn.
test_hook_silent_once_the_state_has_been_acted_on() {
  local dir pid out status
  read -r dir pid < <(make_supervised_primary "$TMP_ROOT/hook-unactioned-acked")
  printf 'needs-decision: sync or async client\n' > "$dir/state/task1.status"

  out=$(run_hook_aged "$dir" "$UNACTIONED_PAST_GRACE"); status=$?
  expect_code 2 "$status" "precondition: an unrelayed decision past grace must block"

  FM_ROOT_OVERRIDE="$dir" FM_HOME="$dir" "$dir/bin/fm-ack.sh" task1 "relayed to captain" >/dev/null 2>&1

  # Now the captain owns it. Blocking every turn until they answer would make the
  # guard fire constantly, which is exactly how a guard gets disabled.
  local age
  for age in "$UNACTIONED_PAST_GRACE" 86400; do
    out=$(run_hook_aged "$dir" "$age"); status=$?
    expect_code 0 "$status" "the guard blocked a turn on a decision already relayed to the captain (${age}s)"
    [ -z "$out" ] || fail "the guard printed on a relayed decision after ${age}s: $out"
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "fm-turnend-guard: a state firstmate has already acted on never blocks a turn again"
}

# Reason 3 also covers a declared external wait nobody has re-verified. It has to
# reach this surface, because the whole failure it was written for (2026-09-17,
# six idle hours on a wrong premise) is a turn ending with the wait unexamined.
test_hook_blocks_on_a_declared_wait_that_was_never_rechecked() {
  local dir pid out status
  read -r dir pid < <(make_supervised_primary "$TMP_ROOT/hook-pause-recheck")
  printf 'paused: only the maintainer can re-run the required check\n' > "$dir/state/task1.status"

  out=$(FM_TEST_CREW_STATE='state: paused · source: status-log · waiting on upstream' \
    run_hook_aged "$dir" "$PAUSE_PAST_WINDOW"); status=$?
  expect_code 2 "$status" "a turn ended with a declared wait that had stood past the recheck window unexamined"
  assert_contains "$out" "without a recheck" "the block did not say a recheck is what is owed"
  assert_contains "$out" "re-verify what it is waiting on" "the block did not name the remedy"

  # Recording the recheck buys one window, exactly as acting on a state does.
  FM_ROOT_OVERRIDE="$dir" FM_HOME="$dir" FM_ACK_NOW="$(( $(date +%s) + PAUSE_PAST_WINDOW ))" \
    "$dir/bin/fm-ack.sh" task1 "read the pane; the workflow re-fires on any PR edit" >/dev/null 2>&1

  out=$(FM_TEST_CREW_STATE='state: paused · source: status-log · waiting on upstream' \
    run_hook_aged "$dir" "$(( PAUSE_PAST_WINDOW + 60 ))"); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a wait firstmate had just re-verified still blocked the turn"
  [ -z "$out" ] || fail "the guard printed on a wait that had just been rechecked: $out"
  pass "fm-turnend-guard: a declared wait nobody rechecked blocks a turn, and a recorded recheck releases it"
}

test_hook_silent_on_a_task_the_captain_exempted() {
  local dir pid out status
  read -r dir pid < <(make_supervised_primary "$TMP_ROOT/hook-unactioned-exempt")
  printf 'blocked: vendor outage\n' > "$dir/state/task1.status"
  mkdir -p "$dir/config"
  head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$dir/config/ci-waiver-secret"
  chmod 600 "$dir/config/ci-waiver-secret"

  out=$(run_hook_aged "$dir" "$UNACTIONED_PAST_GRACE"); status=$?
  expect_code 2 "$status" "precondition: an unactioned blocker past grace must block"

  FM_ROOT_OVERRIDE="$dir" FM_HOME="$dir" \
    "$dir/bin/fm-monitor.sh" --exempt task1 --reason "captain is chasing the vendor" >/dev/null 2>&1

  out=$(run_hook_aged "$dir" "$UNACTIONED_PAST_GRACE"); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the captain's per-task exemption did not stop the turn-end block"
  [ -z "$out" ] || fail "the guard printed on an exempted task: $out"
  pass "fm-turnend-guard: a captain-signed exemption is the one thing that stops this block"
}

# The reasons are independent and must be reported together, so a permanently
# unactioned report cannot hide a supervision blackout, or the reverse. This is
# also the case that proves reason 3 did not weaken reason 1, the assertion that
# has caught two real blackouts on this box.
test_hook_reports_blind_turn_and_unanswered_state_together() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-blind-and-unactioned")
  : > "$dir/state/task1.meta"
  printf 'done: implementation committed on fm/task1\n' > "$dir/state/task1.status"
  cat > "$dir/crew-state-stub" <<'SH'
#!/usr/bin/env bash
printf 'state: done · source: status-log · finished\n'
SH
  chmod +x "$dir/crew-state-stub"
  # No watcher lock and no beacon at all: supervision is off AND a report is
  # unanswered.
  out=$(run_hook_aged "$dir" "$UNACTIONED_PAST_GRACE"); status=$?
  expect_code 2 "$status" "hook must block when both reasons hold"
  assert_contains "$out" "SUPERVISION IS OFF" \
    "the supervision-alive assertion stopped being reported once a second reason was present"
  assert_contains "$out" "$REQUIRED_REASON" \
    "the supervision repair instruction was dropped from a combined banner"
  assert_contains "$out" "TURN WOULD END WITH A REPORTED STATE UNANSWERED" \
    "the unanswered-report reason was dropped from a combined banner"
  pass "fm-turnend-guard: a blind turn and an unanswered report are reported together, neither hiding the other"
}

test_hook_blocks_with_live_lock_and_stale_beacon() {
  local dir pid identity out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-live-lock-stale")
  : > "$dir/state/task1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "hook must block when a live watcher lock has an ancient beacon"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks on a live watcher lock with an ancient beacon"
}

test_hook_blocks_when_unhealthy_in_primary() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-block")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block (exit 2) when in-flight work has no live watcher"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks with the exact required reason in the primary when unhealthy"
}

# Fleet supervision belongs to the session holding this home's SESSION lock
# (state/.lock, not the state/.watch.lock watcher singleton). A session that does
# not hold it cannot arm a watcher at all, so the blind-turn alarm would be a
# hard stop-hook error on nearly every turn telling a read-only session to repair
# supervision it must not touch.
test_hook_silent_when_another_session_owns_the_fleet() {
  local dir other out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-not-lock-owner")
  : > "$dir/state/task1.meta"
  sleep 60 &
  other=$!
  printf '%s\n' "$other" > "$dir/state/.lock"
  out=$(run_hook "$dir" false); status=$?
  kill "$other" 2>/dev/null || true
  wait "$other" 2>/dev/null || true
  expect_code 0 "$status" "hook must not block a session that does not hold the session lock"
  [ -z "$out" ] || fail "hook nagged a session that does not own the fleet: $out"
  pass "fm-turnend-guard: silent when another live session holds the session lock"
}

# The same fixture with the session lock held by THIS session must still alarm:
# silencing the non-owner may not silence the owner.
test_hook_blocks_when_this_session_owns_the_fleet() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-lock-owner")
  : > "$dir/state/task1.meta"
  printf '%s\n' "$$" > "$dir/state/.lock"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must still block the session that holds the session lock"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: still blocks the session that owns the fleet and has no watcher"
}

# A dead holder means nobody is supervising the in-flight work and this session
# is the one that should take the lock, so the alarm must survive there too.
test_hook_blocks_when_no_session_holds_the_lock() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-dead-lock-owner")
  : > "$dir/state/task1.meta"
  printf '%s\n' "$(nonexistent_pid)" > "$dir/state/.lock"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when the session lock names a dead holder"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks when no live session holds the session lock"
}

test_hook_blocks_from_fm_home_state() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fm-home")
  home="$TMP_ROOT/hook-fm-home-op"
  mkdir -p "$home/state"
  : > "$home/state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 2 "$status" "hook must inspect the active FM_HOME state dir"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks from active FM_HOME state, not only repo-root state"
}

test_hook_x_mode_reason_sources_cadence() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-x-mode")
  home=$(cd "$dir" && pwd)
  mkdir -p "$dir/config"
  : > "$dir/config/x-mode.env"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when in-flight X-mode work has no live watcher"
  assert_contains "$out" "source '$home/config/x-mode.env' first" "block reason must source the effective X-mode cadence"
  pass "fm-turnend-guard: X-mode repair reason sources the cadence config"
}

test_hook_ignores_repo_state_when_fm_home_set() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fm-home-ignore-root")
  home="$TMP_ROOT/hook-fm-home-quiet"
  mkdir -p "$home/state"
  : > "$dir/state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 0 "$status" "hook must ignore repo-root state when FM_HOME selects another state dir"
  [ -z "$out" ] || fail "hook produced output from stale repo-root state despite FM_HOME: $out"
  pass "fm-turnend-guard: ignores stale repo-root state when FM_HOME is set"
}

test_hook_uses_state_override() {
  local dir home state out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-state-override")
  home="$TMP_ROOT/hook-state-override-home"
  state="$TMP_ROOT/hook-state-override-active"
  mkdir -p "$home/state" "$state"
  : > "$state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | CLAUDECODE=1 FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 2 "$status" "hook must let FM_STATE_OVERRIDE win over FM_HOME/state"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: uses FM_STATE_OVERRIDE ahead of FM_HOME/state"
}

test_hook_loop_guard_allows_retry() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-loopguard")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" true); status=$?
  expect_code 0 "$status" "hook must allow the stop when stop_hook_active is already true"
  [ -z "$out" ] || fail "hook produced output on the loop-guarded retry: $out"
  pass "fm-turnend-guard: stop_hook_active=true always allows the stop (never blocks twice in one turn)"
}

# A secondmate's OWN home runs a primary firstmate session and must be guarded
# exactly like the main primary. This was the guard's proven blind spot: the
# .fm-secondmate-home marker used to early-exit here, so an overnight secondmate
# could end a turn with an unsupervised child and sit blind. Removing that marker
# check makes the guard fire, mirroring the cd-guard.
test_hook_blocks_in_secondmate_own_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must guard a secondmate's own home like the main primary when unhealthy"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks a blind turn end in a secondmate's own home (.fm-secondmate-home no longer excludes it)"
}

# Idle-by-default: an empty-queue secondmate has no in-flight meta, so the guard
# exits at the in-flight gate - never forcing a busy continuation loop.
test_hook_silent_in_idle_secondmate_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-idle")
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must stay silent in an idle, empty-queue secondmate home"
  [ -z "$out" ] || fail "idle secondmate home produced guard output: $out"
  pass "fm-turnend-guard: idle-by-default - silent in a secondmate home with nothing in flight"
}

# The stop_hook_active loop guard bounds the secondmate to one forced
# continuation per turn, exactly as it does for the main primary - no wedged,
# un-endable session.
test_hook_secondmate_loop_guard_allows_retry() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-loopguard")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" true); status=$?
  expect_code 0 "$status" "hook must allow the stop in a secondmate home when stop_hook_active is already true"
  [ -z "$out" ] || fail "secondmate loop-guarded retry produced output: $out"
  pass "fm-turnend-guard: stop_hook_active=true allows the stop in a secondmate home (never blocks twice in one turn)"
}

# The guard's half of the deferred-death recovery loop in a secondmate home,
# proven deterministically without a live model or any daemon: silent while the
# watcher is live (the secondmate ends its turn and relies on the background
# re-invoke), then blocks to force the re-arm once the watcher has exited and a
# second child event lands. The live half - that Claude Code autonomously
# re-invokes the model when the background watcher exits (Mechanism A) - is a
# harness property recorded empirically in docs/turnend-guard.md; it needs a live
# session and cannot be a hermetic CI assertion.
test_hook_secondmate_reinvoke_recovery_loop() {
  local dir pid identity out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-reinvoke")
  : > "$dir/state/child1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "secondmate turn must end silently while its watcher is live (Stop #1)"
  [ -z "$out" ] || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "guard nagged a healthy secondmate at Stop #1: $out"
  }
  # The watcher exits on the wake (its normal lifecycle) and a SECOND child event
  # lands. On the re-invoked recovery turn the secondmate must re-arm; if it did
  # not, the guard blocks that turn's end and forces the re-arm (Stop #2).
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  : > "$dir/state/child2.meta"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "secondmate recovery turn must not end blind after the watcher exits (Stop #2)"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: secondmate deferred-death recovery - silent while watched, forces re-arm once the watcher exits"
}

# The marker force-include must guard only the secondmate's OWN home, never its
# children: a secondmate's linked crew/scout worktree carries no marker, so it
# stays exempt by the same git-dir/git-common-dir test that exempts the main
# home's children.
test_hook_silent_in_secondmate_child_worktree() {
  local home dir out status
  home=$(make_secondmate_dir "$TMP_ROOT/hook-sm-child-home")
  dir="$TMP_ROOT/hook-sm-child-wt"
  make_secondmate_child_worktree_dir "$home" "$dir" >/dev/null
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must stay exempt in a secondmate's own child crew/scout worktree"
  [ -z "$out" ] || fail "hook produced output inside a secondmate's child worktree: $out"
  pass "fm-turnend-guard: inert in a secondmate's own child worktree (linked git worktree) even when unhealthy"
}

# THE regression the plain git-init fixtures masked: a treehouse-leased secondmate
# home is a genuine LINKED worktree (git-dir != git-common-dir), which the
# remove-only form wrongly exempted. With the marker force-include, its own
# primary session is GUARDED. The test asserts the fixture really is a linked
# worktree so it can never silently regress back into a plain-checkout shape.
test_hook_blocks_in_treehouse_leased_secondmate_home() {
  local base dir gd gcd out status
  base="$TMP_ROOT/hook-sm-leased-base"
  dir="$TMP_ROOT/hook-sm-leased-home"
  make_secondmate_linked_home_dir "$base" "$dir" >/dev/null
  gd=$(git -C "$dir" rev-parse --git-dir)
  gcd=$(git -C "$dir" rev-parse --git-common-dir)
  [ "$gd" != "$gcd" ] || fail "leased-home fixture must be a linked worktree (git-dir != git-common-dir), got equal: $gd"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must GUARD a treehouse-leased (linked) secondmate home via its marker when unhealthy"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks a blind turn end in a treehouse-leased LINKED secondmate home (marker force-include)"
}

# Anti-spoof: a linked worktree with an INVALID (empty) marker must NOT be
# force-included. Marker validation rejects it, so it falls through to the
# linked-worktree exemption and stays exempt - a stray/empty marker file can
# never spoof a child worktree into being guarded.
test_hook_exempts_linked_worktree_with_stray_marker() {
  local base dir out status
  base="$TMP_ROOT/hook-stray-marker-base"
  dir="$TMP_ROOT/hook-stray-marker-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/.fm-secondmate-home"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "an empty/invalid marker must not spoof force-inclusion in a linked worktree"
  [ -z "$out" ] || fail "stray empty marker wrongly force-included a linked worktree: $out"
  pass "fm-turnend-guard: an invalid (empty) marker cannot spoof inclusion; linked worktree stays exempt"
}

# Anti-spoof under any locale: a NON-ASCII marker id must be REJECTED by the
# ASCII-only (C-collation) allowlist, so it can never force-include a linked
# worktree even where the ambient locale's collation would treat it as a letter.
# Rejection -> git-dir exemption -> the linked worktree stays exempt.
test_hook_exempts_linked_worktree_with_non_ascii_marker() {
  local base dir out status
  base="$TMP_ROOT/hook-nonascii-marker-base"
  dir="$TMP_ROOT/hook-nonascii-marker-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  printf 'caf\xc3\xa9\n' > "$dir/.fm-secondmate-home"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "a non-ASCII marker id must not spoof force-inclusion in a linked worktree"
  [ -z "$out" ] || fail "non-ASCII marker wrongly force-included a linked worktree: $out"
  pass "fm-turnend-guard: a non-ASCII marker cannot spoof inclusion; linked worktree stays exempt"
}

test_hook_silent_in_crewmate_worktree() {
  local base dir out status
  base="$TMP_ROOT/hook-crew-base"
  dir="$TMP_ROOT/hook-crew-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must never block inside a crewmate task worktree"
  [ -z "$out" ] || fail "hook produced output inside a crewmate task worktree: $out"
  pass "fm-turnend-guard: inert in a crewmate/scout task worktree (linked git worktree) even when unhealthy"
}

test_hook_silent_without_jq() {
  local dir out status fakebin tool tool_path
  dir=$(make_primary_dir "$TMP_ROOT/hook-nojq")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/hook-nojq-fake")
  for tool in bash sh git cat printf date uname stat mkdir dirname; do
    tool_path=$(command -v "$tool") || fail "test host must provide $tool"
    ln -s "$tool_path" "$fakebin/$tool"
  done
  out=$(printf '{"stop_hook_active":false}' | PATH="$fakebin" bash "$dir/bin/fm-turnend-guard.sh" 2>&1)
  status=$?
  expect_code 0 "$status" "hook must fail open (exit 0) when jq is unavailable"
  [ -z "$out" ] || fail "hook produced output without jq: $out"
  pass "fm-turnend-guard: fails open (never blocks) when jq is missing"
}

test_hook_silent_without_stdin() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-nostdin")
  : > "$dir/state/task1.meta"
  out=$(bash "$dir/bin/fm-turnend-guard.sh" < /dev/null 2>&1); status=$?
  expect_code 0 "$status" "hook must exit 0 on empty/absent stdin"
  [ -z "$out" ] || fail "hook produced output on empty stdin: $out"
  pass "fm-turnend-guard: silent no-op on empty stdin"
}

test_hook_runs_fast() {
  local dir start elapsed_s
  dir=$(make_primary_dir "$TMP_ROOT/hook-timing")
  : > "$dir/state/task1.meta"
  start=$SECONDS
  run_hook "$dir" false >/dev/null
  elapsed_s=$((SECONDS - start))
  [ "$elapsed_s" -lt 3 ] || fail "hook took ${elapsed_s}s, expected well under a second (generous 3s CI margin)"
  # The measured value stays OUT of the pass name and in the fail message: an
  # assertion's identifier must be a constant string, or bin/fm-assert-tests-kept.sh
  # reads the same passing assertion under two names across its two runs. $SECONDS
  # is a whole-second wall clock, so this 25-280ms hook records 1 whenever it
  # straddles a second boundary (~11% of merge attempts on a quiet box, ~35%
  # under load; measured 2026-08-07, data/turnend-timing-block-h7/report.md).
  pass "fm-turnend-guard: runs well under the generous timing margin"
}

# --- HOOK: the stale-base backstop ------------------------------------------
#
# The guard's second, independent block reason (bin/fm-stale-base.sh): a turn
# must not end with an in-flight branch whose CI was measured against a base
# that has since moved. Fixtures live outside the scenario dir because a
# scenario is itself a plain git repo and a task's project must be a separate
# clone with its own origin.

# make_stale_base_project <name>: echo a clone with a bare origin and one commit
# on main, alongside the side work repo used to advance that origin later.
make_stale_base_project() {
  local name=$1 root remote_abs
  root="$TMP_ROOT/sb-$name"
  mkdir -p "$root"
  git init -q "$root/work"
  git -C "$root/work" symbolic-ref HEAD refs/heads/main
  printf 'v0\n' > "$root/work/file.txt"
  git -C "$root/work" add file.txt
  git -C "$root/work" commit -qm C0
  git clone --quiet --bare "$root/work" "$root/origin.git"
  remote_abs=$(cd "$root/origin.git" && pwd)
  git -C "$root/work" remote add origin "file://$remote_abs"
  git -C "$root/work" push -q -u origin main
  git clone --quiet "file://$remote_abs" "$root/clone"
  printf '%s\n' "$root/clone"
}

# add_stale_base_task <scenario-dir> <clone> <id> behind|level [<dispatch-epoch>]
# [<pr-url>]: publish a task branch and record the task meta fm-spawn would
# write. `behind` then lands one more commit on that origin's main and refreshes
# the clone, which is exactly what a merged sibling PR does to every other open
# branch. The dispatch time and PR are what place the task in its project's
# landing queue, and are written explicitly because file mtimes tie within one
# second; omitted, they leave the single-task shape every case below uses.
add_stale_base_task() {
  local dir=$1 clone=$2 id=$3 want=$4 at=${5:-} pr=${6:-} root wt
  root=$(dirname "$clone")
  wt="$root/wt-$id"
  git -C "$clone" worktree add -q -b "fm/$id" "$wt" origin/main
  printf 'work\n' > "$wt/$id.txt"
  git -C "$wt" add "$id.txt"
  git -C "$wt" commit -qm "work on $id"
  git -C "$wt" push -q -u origin "fm/$id"
  if [ "$want" = behind ]; then
    printf 'v1\n' > "$root/work/file.txt"
    git -C "$root/work" add file.txt
    git -C "$root/work" commit -qm C1
    git -C "$root/work" push -q origin main
    git -C "$clone" fetch -q origin
  fi
  fm_write_meta "$dir/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "worktree=$wt" \
    "project=$clone" \
    "harness=echo" \
    "kind=ship" \
    "mode=direct-PR" \
    "yolo=off"
  [ -z "$at" ] || printf 'spawned_at=%s\n' "$at" >> "$dir/state/$id.meta"
  [ -z "$pr" ] || printf 'pr=%s\n' "$pr" >> "$dir/state/$id.meta"
}

# start_live_watcher <dir>: give the scenario a live identity-matched watcher
# lock and a fresh beacon, so the blind-turn reason is satisfied and only the
# stale-base reason can block. The holder pid lands in LIVE_WATCHER_PID rather
# than on stdout: `pid=$(start_live_watcher ...)` would wait on the background
# holder's inherited stdout for its full lifetime, and the test would then run
# against a dead watcher and see the blind-turn block instead.
LIVE_WATCHER_PID=
start_live_watcher() {
  local dir=$1 identity
  sleep 60 >/dev/null 2>&1 &
  LIVE_WATCHER_PID=$!
  identity=$(watcher_identity "$dir" "$LIVE_WATCHER_PID") || {
    stop_live_watcher
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$LIVE_WATCHER_PID" "$identity"
  touch "$dir/state/.last-watcher-beat"
}

stop_live_watcher() {
  [ -n "$LIVE_WATCHER_PID" ] || return 0
  kill "$LIVE_WATCHER_PID" 2>/dev/null || true
  wait "$LIVE_WATCHER_PID" 2>/dev/null || true
  LIVE_WATCHER_PID=
}

test_hook_blocks_when_a_sibling_branch_is_behind() {
  local dir clone out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-stale-behind")
  clone=$(make_stale_base_project behind)
  add_stale_base_task "$dir" "$clone" sib1 behind
  start_live_watcher "$dir"
  out=$(run_hook "$dir" false); status=$?
  stop_live_watcher

  expect_code 2 "$status" "hook must block a turn that would end with a branch behind a moved base"
  assert_contains "$out" "TURN WOULD END WITH CI MEASURED AGAINST A BASE THAT MOVED" \
    "the stale-base block must read as its own alarm"
  assert_contains "$out" "sib1" "the block must name the task that is behind"
  assert_contains "$out" "merge origin/main into fm/sib1 and re-verify" \
    "the block must name the remedy, not just the problem"
  pass "fm-turnend-guard: blocks when an in-flight branch is behind a moved base"
}

test_hook_silent_when_every_sibling_contains_the_base() {
  local dir clone out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-stale-level")
  clone=$(make_stale_base_project level)
  add_stale_base_task "$dir" "$clone" sib2 level
  start_live_watcher "$dir"
  out=$(run_hook "$dir" false); status=$?
  stop_live_watcher

  expect_code 0 "$status" "hook must not block when every in-flight branch contains the base"
  [ -z "$out" ] || fail "hook produced output with no stale base: $out"
  pass "fm-turnend-guard: silent when every in-flight branch already contains the base"
}

test_hook_reports_both_reasons_together() {
  local dir clone out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-stale-and-blind")
  clone=$(make_stale_base_project both)
  add_stale_base_task "$dir" "$clone" sib3 behind
  # No watcher at all, so the blind-turn reason fires too. Neither reason may
  # mask the other: a permanently broken watcher would otherwise hide every
  # stale base behind it.
  out=$(run_hook "$dir" false); status=$?

  expect_code 2 "$status" "hook must block when both reasons hold"
  assert_contains "$out" "TURN WOULD END BLIND" "the supervision reason must still be reported"
  assert_contains "$out" "$REQUIRED_REASON" "the supervision repair instruction must survive"
  assert_contains "$out" "TURN WOULD END WITH CI MEASURED AGAINST A BASE THAT MOVED" \
    "the stale-base reason must not be masked by the supervision reason"
  assert_contains "$out" "sib3" "the stale-base reason must still name its task"
  pass "fm-turnend-guard: reports the blind-turn and stale-base reasons together"
}

test_hook_stale_base_honours_the_acknowledgement() {
  local dir clone out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-stale-acked")
  clone=$(make_stale_base_project acked)
  add_stale_base_task "$dir" "$clone" sib4 behind
  FM_HOME="$dir" bash "$dir/bin/fm-stale-base.sh" --ack sib4 >/dev/null \
    || fail "could not acknowledge the stale-base finding"
  start_live_watcher "$dir"
  out=$(run_hook "$dir" false); status=$?
  stop_live_watcher

  expect_code 0 "$status" "an acknowledged stale base must not block the next turn end"
  [ -z "$out" ] || fail "hook produced output for an acknowledged finding: $out"
  pass "fm-turnend-guard: an acknowledged stale base stops blocking turn ends"
}

test_hook_does_not_block_on_a_branch_parked_behind_another() {
  local dir clone out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-stale-parked")
  clone=$(make_stale_base_project parked)
  # Two branches of one project, both behind the base the second one's landing
  # would move. sib5 was dispatched first, so it is next to land; sib6 is parked
  # behind it and owes nothing until sib5 lands. With the steer to sib5 already
  # recorded, a turn that ends with sib6 outstanding is not a blind turn.
  add_stale_base_task "$dir" "$clone" sib5 level 1000 https://example.invalid/pull/5
  add_stale_base_task "$dir" "$clone" sib6 behind 2000 https://example.invalid/pull/6
  FM_HOME="$dir" bash "$dir/bin/fm-stale-base.sh" --ack sib5 >/dev/null \
    || fail "could not acknowledge the branch next to land"
  start_live_watcher "$dir"
  out=$(run_hook "$dir" false); status=$?
  stop_live_watcher

  expect_code 0 "$status" "a branch parked behind another must not block a turn end"
  [ -z "$out" ] || fail "hook produced output for a parked branch alone: $out"
  pass "fm-turnend-guard: a branch parked behind another does not block a turn end"
}

test_hook_reports_a_stale_base_sweep_that_times_out() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-stale-timeout")
  : > "$dir/state/task1.meta"
  # A sweep that cannot finish must never read as an all-clear. The scenario's
  # bin/ holds copies, so stubbing here cannot reach the real script.
  printf '#!/usr/bin/env bash\nsleep 30\n' > "$dir/bin/fm-stale-base.sh"
  chmod +x "$dir/bin/fm-stale-base.sh"
  start_live_watcher "$dir"
  # Exported inside the substitution subshell: a bare assignment prefixing a
  # shell FUNCTION is not exported to the commands that function runs.
  out=$(export FM_STALE_BASE_TIMEOUT=1; run_hook "$dir" false); status=$?
  stop_live_watcher

  expect_code 2 "$status" "a sweep that times out must block rather than pass silently"
  assert_contains "$out" "STALE BASE UNDETERMINABLE" "an expired sweep must report as undeterminable"
  assert_contains "$out" "NO branch in flight has been checked" \
    "the expiry must say what was left unchecked"
  pass "fm-turnend-guard: a stale-base sweep that times out reports instead of passing"
}

# --- reason 4: a validation that has stopped advancing ------------------------
#
# bin/fm-nm-stall.sh owns the predicate, the threshold, the durable record and
# the acknowledgement; these cases pin only the consequence at this surface, and
# the pairing that keeps it from becoming noise. The record is written directly
# here because the observation itself belongs to the watcher's cadence, not to a
# turn end - what the hook must do is read the durable record and refuse to end
# the turn on it.

# <dir> <id> <frozen-seconds> <step>: the record bin/fm-nm-stall.sh keeps, in its
# own format, at a span the caller chooses.
record_frozen_step() {
  local dir=$1 id=$2 frozen=$3 step=$4 first
  : > "$dir/state/$id.meta"
  first=$(date +%s)
  printf '%s\t%s\t0\t%s\trun=A;status=running;steps=%s:running:0\n' \
    "$first" "$((first + frozen))" "$step" "$step" > "$dir/state/$id.nm-progress"
}

test_hook_blocks_on_a_validation_that_stopped_advancing() {
  local dir out status threshold
  dir=$(make_primary_dir "$TMP_ROOT/hook-nm-stall")
  threshold=$(env -u FM_NM_STALL_SECS "$dir/bin/fm-nm-stall.sh" --threshold)
  record_frozen_step "$dir" task1 "$((threshold * 2))" ci
  start_live_watcher "$dir"
  out=$(run_hook "$dir" false); status=$?
  stop_live_watcher

  expect_code 2 "$status" \
    "supervision was healthy and a validation step had stopped advancing; the turn ended anyway"
  assert_contains "$out" "TURN WOULD END WITH A VALIDATION THAT HAS STOPPED ADVANCING" \
    "the block did not name its reason"
  assert_contains "$out" "task1" "the block did not name the task"
  assert_contains "$out" '"ci" step' "the block did not name the frozen step"
  assert_not_contains "$out" "SUPERVISION IS OFF" \
    "a healthy watcher was reported as down - reason 4 must not borrow reason 1's banner"
  pass "fm-turnend-guard: a turn cannot end with a validation that has stopped advancing"
}

# The noise bound, and the acknowledgement that keeps this from blocking every
# turn once firstmate has done what it can.
test_hook_nm_stall_pairs_silence_with_the_block() {
  local dir out status threshold
  dir=$(make_primary_dir "$TMP_ROOT/hook-nm-stall-silent")
  threshold=$(env -u FM_NM_STALL_SECS "$dir/bin/fm-nm-stall.sh" --threshold)

  record_frozen_step "$dir" task1 "$((threshold / 2))" ci
  start_live_watcher "$dir"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "a step still inside the threshold blocked the turn"
  [ -z "$out" ] || fail "a step inside the threshold printed: $out"

  record_frozen_step "$dir" task1 "$((threshold * 2))" ci
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "precondition: a step past the threshold must block"

  FM_HOME="$dir" bash "$dir/bin/fm-nm-stall.sh" --ack task1 >/dev/null \
    || fail "could not acknowledge the stalled-validation finding"
  out=$(run_hook "$dir" false); status=$?
  stop_live_watcher

  expect_code 0 "$status" "an acknowledged stalled validation must not block the next turn end"
  [ -z "$out" ] || fail "hook produced output for an acknowledged finding: $out"
  pass "fm-turnend-guard: a stalled validation blocks past the threshold and goes quiet once acknowledged"
}

# The scenario bin/ above is a full copy of the real bin/, which is right for
# every other case here but MASKS one: an optional sibling that is simply not
# there. A healthy turn must stay byte-silent, and an unconditional `.` of a
# missing file, or a call to a function that file was meant to define, prints to
# stderr - which every caller of this hook captures, making a healthy turn
# indistinguishable from an alarm. That is exactly how this branch first broke
# main's own assertions, so the degradation is pinned here directly.
test_hook_stays_silent_when_its_optional_siblings_are_absent() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-no-optional-siblings")
  : > "$dir/state/task1.meta"
  rm -f "$dir/bin/fm-bounded-lib.sh" "$dir/bin/fm-stale-base.sh" "$dir/bin/fm-nm-stall.sh"
  start_live_watcher "$dir"
  out=$(run_hook "$dir" false); status=$?
  stop_live_watcher

  expect_code 0 "$status" "a healthy turn must still exit 0 with the optional siblings absent"
  [ -z "$out" ] || fail "hook spoke on a healthy turn with its optional siblings absent: $out"
  pass "fm-turnend-guard: stays silent on a healthy turn when its optional siblings are absent"
}

test_hook_blocks_when_the_arm_pool_is_below_its_floor() {
  # Supervision is healthy and nothing else is wrong: the ONLY thing missing is
  # anybody waiting to take the watch when this one fires. That is the moment to
  # ask for a refill, because the turn's work is done and it costs the captain
  # nothing.
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-pool-short")
  : > "$dir/state/task1.meta"
  start_live_watcher "$dir"
  out=$(run_hook_with_pool_floor "$dir" false 2); status=$?
  stop_live_watcher

  expect_code 2 "$status" "hook must block when no arms are waiting to take the next watch"
  assert_contains "$out" "TOO FEW EARS LEFT TO HEAR THE NEXT WAKES" \
    "the pool-below-floor reason was not reported"
  assert_contains "$out" "bin/fm-watch-arm.sh --dormant" \
    "the pool remedy did not name the exact command to issue"
  assert_not_contains "$out" "SUPERVISION IS OFF" \
    "a healthy watcher was reported as missing supervision by the pool reason"
  pass "fm-turnend-guard: blocks when too few arms are waiting to take the next watch"
}

test_hook_silent_when_the_arm_pool_meets_its_floor() {
  # The other direction, without which the case above would pass on a reason that
  # simply never goes quiet.
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-pool-ok")
  : > "$dir/state/task1.meta"
  start_live_watcher "$dir"
  seed_arm_pool "$dir" 2
  out=$(run_hook_with_pool_floor "$dir" false 2); status=$?
  clear_arm_pool_seed
  stop_live_watcher

  expect_code 0 "$status" "a pool at its floor must not block a healthy turn"
  [ -z "$out" ] || fail "hook spoke on a healthy turn with the pool at its floor: $out"
  pass "fm-turnend-guard: stays silent when enough arms are waiting"
}

test_hook_reports_the_pool_alongside_the_other_reasons() {
  # The banner's whole design is that one permanently broken thing cannot hide
  # the others, so a new reason has to be shown to compose rather than replace.
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-pool-and-blind")
  : > "$dir/state/task1.meta"
  out=$(run_hook_with_pool_floor "$dir" false 2); status=$?

  expect_code 2 "$status" "hook must block when supervision is off and no arms are waiting"
  assert_contains "$out" "SUPERVISION IS OFF" \
    "the supervision reason was dropped once the pool reason was present"
  assert_contains "$out" "$REQUIRED_REASON" \
    "the supervision repair instruction was dropped from a combined banner"
  assert_contains "$out" "TOO FEW EARS LEFT TO HEAR THE NEXT WAKES" \
    "the pool reason was dropped from a combined banner"
  pass "fm-turnend-guard: the pool reason is reported alongside the others, neither hiding the other"
}

# Run the hook as a Codex primary would: under a process whose command name is
# `codex`, which is how bin/fm-harness.sh recognises Codex (it has no env
# marker), with every other harness's env marker scrubbed so the operator's own
# harness cannot outrank the fixture. The pool floor is left at its production
# value, so any pool block here is the real one.
# Any further arguments are extra NAME=value assignments for that invocation.
run_hook_as_codex() {
  local dir=$1 home launcher
  shift
  home=$(cd "$dir" && pwd)
  launcher="$TMP_ROOT/codex-launcher/codex"
  mkdir -p "${launcher%/*}"
  [ -e "$launcher" ] || ln -s "$(command -v bash)" "$launcher"
  printf '{"stop_hook_active":false}' \
    | env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_ARM_POOL_FLOOR -u CODEX_THREAD_ID \
      FM_HOME="$home" FM_CODEX_BIN="$home/no-such-codex" "$@" \
      "$launcher" "$dir/bin/fm-turnend-guard.sh" 2>&1
}

# Run the hook as a Codex SESSION would at turn end: the codex-named launcher
# first takes this home's session lock as itself, then pipes <payload> to the
# guard as its own descendant, so the guard and the wake relay it starts resolve
# ownership exactly as they do under a real Codex primary. `codex queue` is a
# fake that records each message to <dir>/queued.log. The launcher exits when the
# guard returns, so any relay it started stands down on its next poll; callers
# wait for that with wait_codex_relay_gone. Further arguments are extra
# NAME=value assignments for that invocation.
run_hook_as_codex_session() {
  local dir=$1 payload=$2 home launcher
  shift 2
  home=$(cd "$dir" && pwd)
  launcher="$TMP_ROOT/codex-launcher/codex"
  mkdir -p "${launcher%/*}"
  [ -e "$launcher" ] || ln -s "$(command -v bash)" "$launcher"
  if [ ! -x "$dir/fakecodex/codex" ]; then
    mkdir -p "$dir/fakecodex"
    cat > "$dir/fakecodex/codex" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = queue ] || exit 2
[ "${2:-}" = --help ] && exit 0
printf '%s\n' "$*" >> "${0%/*}/../queued.log"
SH
    chmod +x "$dir/fakecodex/codex"
  fi
  # shellcheck disable=SC2016 # The script expands inside the codex-named session.
  env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_ARM_POOL_FLOOR -u CLAUDE_PID -u CODEX_THREAD_ID \
    FM_HOME="$home" FM_CODEX_BIN="$home/fakecodex/codex" FM_CODEX_RELAY_POLL=1 FM_POLL=1 "$@" \
    "$launcher" -c '. "$1/bin/fm-session-lock-lib.sh"; fm_session_lock_write "$FM_HOME/state" "$$"; printf "%s" "$2" | "$1/bin/fm-turnend-guard.sh"' \
    _ "$home" "$payload" 2>&1
}

wait_codex_relay_gone() {
  local dir=$1 i
  for i in $(seq 1 40); do
    [ -e "$dir/state/.codex-relay.lock" ] || [ -L "$dir/state/.codex-relay.lock" ] || return 0
    sleep 0.25
  done
  fail "the wake relay did not stand down after its session ended"
}

test_hook_codex_foreground_checkpoint_needs_no_dormant_pool() {
  # Codex never issues a dormant arm, so an empty pool is its normal shape, and
  # asking it to refill one is a warning that never clears. A healthy Codex turn
  # end is one whose wake relay is confirmed (bin/fm-codex-relay.sh); the name is
  # kept from when Codex supervised with a foreground checkpoint.
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-codex-healthy")
  : > "$dir/state/task1.meta"
  out=$(run_hook_as_codex_session "$dir" '{"stop_hook_active":false,"session_id":"thread-healthy"}'); status=$?

  expect_code 0 "$status" "a healthy codex turn with no dormant arms must not block"
  [ -z "$out" ] || fail "hook spoke on a healthy codex turn with an empty pool: $out"
  assert_grep "started for thread=thread-healthy" "$dir/state/.codex-relay.log" "the turn end did not start the wake relay for its session"
  wait_codex_relay_gone "$dir"
  pass "fm-turnend-guard: a healthy codex foreground checkpoint passes with no dormant arms"
}

test_hook_codex_live_watcher_alone_does_not_pass_a_turn_end() {
  # The 2026-12-02 incident: a checkpoint still running at turn end looked like
  # supervision, so the turn ended, the checkpoint expired, and the next worker
  # event reached nobody. A live watcher with no relay to wake the session must
  # now block.
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-codex-live-watcher-no-relay")
  : > "$dir/state/task1.meta"
  start_live_watcher "$dir"
  out=$(run_hook_as_codex_session "$dir" '{"stop_hook_active":false,"session_id":"thread-x"}' \
    FM_CODEX_BIN="$dir/no-such-codex"); status=$?
  stop_live_watcher

  expect_code 2 "$status" "a codex turn with only a live watcher must block"
  assert_contains "$out" "no wake relay could be confirmed" "the missing relay was not named"
  assert_contains "$out" "fm-codex-relay.sh ensure" "the block did not give the relay repair"
  pass "fm-turnend-guard: a live watcher alone does not let a codex turn end without a wake relay"
}

test_hook_codex_home_with_no_lock_holder_keeps_the_live_watcher_check() {
  # The pre-relay fixture shape: no session holds this home's lock, so there is
  # no session to relay to, and the live-watcher test decides as it always did.
  # Its two base assertions failed at the #159 merge; this keeps that shape green.
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-codex-no-lock-holder")
  : > "$dir/state/task1.meta"
  start_live_watcher "$dir"
  out=$(run_hook_as_codex "$dir"); status=$?
  stop_live_watcher

  expect_code 0 "$status" "a codex home with no lock holder and a live watcher must not block"
  [ -z "$out" ] || fail "hook spoke on a codex home with no lock holder and a live watcher: $out"
  [ ! -e "$dir/state/.codex-relay.lock" ] || fail "a relay started with no session to relay to"
  pass "fm-turnend-guard: a codex home with no session holding its lock keeps the live-watcher check"
}

test_hook_codex_second_stop_of_a_turn_still_starts_the_relay() {
  # The incident turn ended on the loop-guard path: the second stop of a turn
  # already blocked once, which is let through unchecked. The relay must be
  # started there too, or that path stays blind.
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-codex-second-stop")
  : > "$dir/state/task1.meta"
  out=$(run_hook_as_codex_session "$dir" '{"stop_hook_active":true,"session_id":"thread-second"}'); status=$?

  expect_code 0 "$status" "the loop guard must still let the second stop through"
  [ -z "$out" ] || fail "the second stop spoke: $out"
  assert_grep "started for thread=thread-second" "$dir/state/.codex-relay.log" "the second stop did not start the wake relay"
  wait_codex_relay_gone "$dir"
  pass "fm-turnend-guard: the second stop of a codex turn still starts the wake relay"
}

test_hook_codex_missing_watcher_still_blocks_with_the_checkpoint_repair() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-codex-blind")
  : > "$dir/state/task1.meta"
  out=$(run_hook_as_codex "$dir"); status=$?

  expect_code 2 "$status" "a codex turn with no live watcher must still block"
  assert_contains "$out" "SUPERVISION IS OFF" "the codex blind turn was not reported"
  assert_contains "$out" "repair missing watcher supervision with a foreground checkpoint" \
    "the codex block did not give the foreground checkpoint repair"
  assert_not_contains "$out" "TOO FEW EARS LEFT TO HEAR THE NEXT WAKES" \
    "a codex blind turn was also told to refill a pool it never runs"
  pass "fm-turnend-guard: a codex turn with no watcher still blocks with the checkpoint repair"
}

test_hook_codex_pool_policy_ignores_a_config_path_naming_dormant() {
  # The rendered protocol carries operator paths, so a policy read from its text
  # would be steered by a directory name. The policy is chosen by harness alone.
  local dir cfg out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-codex-dormant-path")
  : > "$dir/state/task1.meta"
  cfg="$TMP_ROOT/hook-codex-dormant-path-cfg/x--dormant"
  mkdir -p "$cfg"
  : > "$cfg/x-mode.env"
  # Healthy under Codex means a confirmed wake relay, not merely a live watcher.
  out=$(run_hook_as_codex_session "$dir" '{"stop_hook_active":false,"session_id":"thread-cfg"}' \
    FM_CONFIG_OVERRIDE="$cfg"); status=$?
  wait_codex_relay_gone "$dir"

  expect_code 0 "$status" "a codex config path naming dormant must not revive the pool floor"
  [ -z "$out" ] || fail "hook spoke on a healthy codex turn whose config path names dormant: $out"
  pass "fm-turnend-guard: a codex config path naming dormant does not revive the pool floor"
}

test_hook_claude_pool_floor_survives_a_missing_protocol_document() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-no-protocol-doc")
  : > "$dir/state/task1.meta"
  rm -f "$dir/docs/supervision-protocols/claude.md"
  start_live_watcher "$dir"
  out=$(run_hook_with_pool_floor "$dir" false 2); status=$?
  stop_live_watcher

  expect_code 2 "$status" "a missing claude protocol document must not suppress the pool floor"
  assert_contains "$out" "TOO FEW EARS LEFT TO HEAR THE NEXT WAKES" \
    "the claude pool alarm was lost with its protocol document"
  pass "fm-turnend-guard: the claude pool floor survives a missing protocol document"
}

test_hook_codex_handover_exception_does_not_excuse_a_missing_watcher() {
  # A fresh beacon plus a dormant record is a handover only where a pool runs.
  # Codex has no successor arm, so a missing watcher lock there is a blind turn.
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-codex-false-handover")
  : > "$dir/state/task1.meta"
  age_beacon "$dir" 0
  seed_arm_pool "$dir" 1
  out=$(run_hook_as_codex "$dir"); status=$?
  clear_arm_pool_seed

  expect_code 2 "$status" "a codex turn with no watcher lock must block despite a dormant record"
  assert_contains "$out" "SUPERVISION IS OFF" \
    "a dormant record excused a missing codex watcher as a handover"
  assert_contains "$out" "repair missing watcher supervision with a foreground checkpoint" \
    "the codex blind block did not give the foreground checkpoint repair"
  pass "fm-turnend-guard: a dormant record does not excuse a missing codex watcher"
}

test_hook_unknown_harness_keeps_the_pool_floor() {
  # A mode the protocol owner cannot name is not known to be safe without a pool,
  # so the floor still applies there and when the protocol cannot be rendered.
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-unknown-harness")
  : > "$dir/state/task1.meta"
  printf '#!/usr/bin/env bash\necho unknown\n' > "$dir/bin/fm-harness.sh"
  start_live_watcher "$dir"
  out=$(run_hook_with_pool_floor "$dir" false 2); status=$?
  expect_code 2 "$status" "an unknown harness with no dormant arms must still block for the pool"
  assert_contains "$out" "TOO FEW EARS LEFT TO HEAR THE NEXT WAKES" \
    "an unknown harness dropped the pool floor"

  rm -f "$dir/bin/fm-supervision-instructions.sh"
  out=$(run_hook_with_pool_floor "$dir" false 2); status=$?
  stop_live_watcher
  expect_code 2 "$status" "an unrenderable protocol with no dormant arms must still block for the pool"
  assert_contains "$out" "TOO FEW EARS LEFT TO HEAR THE NEXT WAKES" \
    "an unrenderable protocol dropped the pool floor"
  pass "fm-turnend-guard: an unknown or unrenderable supervision mode keeps the pool floor"
}

test_hook_blocks_cleanly_when_its_optional_siblings_are_absent() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-no-siblings-unhealthy")
  : > "$dir/state/task1.meta"
  rm -f "$dir/bin/fm-bounded-lib.sh" "$dir/bin/fm-stale-base.sh" "$dir/bin/fm-nm-stall.sh"
  out=$(run_hook "$dir" false); status=$?

  expect_code 2 "$status" "the supervision reason must still block with the optional siblings absent"
  assert_contains "$out" "$REQUIRED_REASON" "the supervision repair instruction must survive"
  assert_not_contains "$out" "No such file or directory" "a missing optional sibling must not leak a shell error"
  assert_not_contains "$out" "command not found" "an undefined optional helper must not leak a shell error"
  pass "fm-turnend-guard: blocks cleanly when its optional siblings are absent"
}

test_grok_adapter_forces_one_resume_when_unhealthy() {
  local dir fakebin log out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-adapter-block")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-adapter-fakebin")
  log="$TMP_ROOT/grok-adapter-call.log"
  cat > "$fakebin/grok" <<EOF
#!/usr/bin/env bash
{
  printf 'active=%s\n' "\${GROK_TURNEND_GUARD_ACTIVE:-}"
  printf 'home=%s\n' "\${GROK_HOME:-}"
  printf 'args:'
  for arg in "\$@"; do
    printf ' <%s>' "\$arg"
  done
  printf '\n'
} >> "$log"
EOF
  chmod +x "$fakebin/grok"
  out=$(printf '{"sessionId":"session-test","hookEventName":"stop"}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "grok adapter must fail open after queuing a forced resume"
  [ -z "$out" ] || fail "grok adapter printed output: $out"
  assert_contains "$(cat "$log")" 'active=1' "grok adapter must mark its forced resume as loop-guarded"
  assert_contains "$(cat "$log")" '<--resume>' "grok adapter must resume the current session"
  assert_contains "$(cat "$log")" '<session-test>' "grok adapter must pass the hook session id"
  assert_not_contains "$(cat "$log")" '<--permission-mode>' "grok adapter must not add a stronger permission mode"
  assert_not_contains "$(cat "$log")" '<bypassPermissions>' "grok adapter must not bypass permissions on forced resume"
  assert_contains "$(cat "$log")" 'TURN WOULD END BLIND' "grok adapter must carry the guard reason into the forced resume"
  pass "fm-turnend-guard-grok: forces one same-session resume when the shared predicate blocks"
}

test_grok_adapter_loop_guard_skips_resume() {
  local dir fakebin log out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-adapter-loop")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-adapter-loop-fakebin")
  log="$TMP_ROOT/grok-adapter-loop-call.log"
  cat > "$fakebin/grok" <<EOF
#!/usr/bin/env bash
printf 'called\n' >> "$log"
EOF
  chmod +x "$fakebin/grok"
  out=$(printf '{"sessionId":"session-test","hookEventName":"stop"}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" GROK_TURNEND_GUARD_ACTIVE=1 bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "grok adapter must allow its own forced resume turn to end"
  [ -z "$out" ] || fail "grok adapter printed output while loop-guarded: $out"
  [ ! -e "$log" ] || fail "grok adapter spawned another resume while loop-guarded: $(cat "$log")"
  pass "fm-turnend-guard-grok: loop guard prevents a nested resume loop"
}

test_settings_hook_uses_claude_project_dir() {
  local settings command
  settings="$ROOT/.claude/settings.json"
  [ -f "$settings" ] || fail "tracked .claude/settings.json is missing"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command // empty' "$settings")
  [ -n "$command" ] || fail "Stop hook command is missing from .claude/settings.json"
  assert_contains "$command" 'CLAUDE_PROJECT_DIR' "Stop hook must resolve via CLAUDE_PROJECT_DIR, not a cwd-relative path"
  assert_contains "$command" 'fm-turnend-guard.sh' "Stop hook must still invoke fm-turnend-guard.sh"
  case "$command" in
    bin/fm-turnend-guard.sh|./bin/fm-turnend-guard.sh)
      fail "Stop hook must not use a bare relative path (cwd-dependent): $command"
      ;;
  esac
  pass ".claude/settings.json: Stop hook uses CLAUDE_PROJECT_DIR-anchored command"
}

test_codex_hook_invokes_shared_guard() {
  local settings command
  settings="$ROOT/.codex/hooks.json"
  [ -f "$settings" ] || fail "tracked .codex/hooks.json is missing"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command // empty' "$settings")
  [ -n "$command" ] || fail "Stop hook command is missing from .codex/hooks.json"
  assert_contains "$command" 'pwd -P' "codex hook must anchor from the hook process working directory"
  assert_contains "$command" '.codex/hooks.json' "codex hook must verify the hook-loaded firstmate root"
  assert_contains "$command" 'fm-turnend-guard.sh' "codex hook must invoke the shared guard"
  assert_not_contains "$command" '.cwd' "codex hook must not use payload cwd to select the guard executable"
  pass ".codex/hooks.json: Stop hook invokes the shared primary guard"
}

test_codex_hook_uses_process_pwd_when_payload_cwd_is_outside_root() {
  local settings command dir expected_root outside payload out status
  settings="$ROOT/.codex/hooks.json"
  [ -f "$settings" ] || fail "tracked .codex/hooks.json is missing"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command // empty' "$settings")
  [ -n "$command" ] || fail "Stop hook command is missing from .codex/hooks.json"
  dir=$(make_primary_dir "$TMP_ROOT/codex-hook-root")
  mark_codex_hook_root "$dir"
  expected_root=$(cd "$dir" && pwd -P)
  outside="$TMP_ROOT/codex-hook-outside"
  mkdir -p "$outside"
  cat > "$dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
printf 'guard=%s\n' "$0"
cat
EOF
  chmod +x "$dir/bin/fm-turnend-guard.sh"
  payload=$(jq -cn --arg cwd "$outside" '{cwd:$cwd,stop_hook_active:false}')
  out=$(printf '%s' "$payload" | (cd "$dir" && bash -c "$command") 2>&1); status=$?
  expect_code 0 "$status" "codex hook must execute successfully when payload cwd is outside the firstmate root"
  assert_contains "$out" "guard=$expected_root/bin/fm-turnend-guard.sh" "codex hook must use the hook process root"
  assert_contains "$out" "$payload" "codex hook must pass the original payload to the guard"
  pass ".codex/hooks.json: Stop hook uses hook process root when payload cwd is outside"
}

test_codex_hook_ignores_nested_git_root_guard() {
  local settings command dir nested subdir expected_root payload out status
  settings="$ROOT/.codex/hooks.json"
  [ -f "$settings" ] || fail "tracked .codex/hooks.json is missing"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command // empty' "$settings")
  [ -n "$command" ] || fail "Stop hook command is missing from .codex/hooks.json"
  dir=$(make_primary_dir "$TMP_ROOT/codex-hook-outer")
  mark_codex_hook_root "$dir"
  expected_root=$(cd "$dir" && pwd -P)
  nested="$dir/projects/other"
  mkdir -p "$nested"
  git init -q "$nested"
  git -C "$nested" commit -q --allow-empty -m init
  mkdir -p "$nested/bin" "$nested/.codex"
  : > "$nested/AGENTS.md"
  printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"fm-turnend-guard.sh"}]}]}}\n' > "$nested/.codex/hooks.json"
  cat > "$nested/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
printf 'nested guard executed\n'
exit 99
EOF
  chmod +x "$nested/bin/fm-turnend-guard.sh"
  cat > "$dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
printf 'guard=%s\n' "$0"
cat
EOF
  chmod +x "$dir/bin/fm-turnend-guard.sh"
  subdir="$nested/deep/path"
  mkdir -p "$subdir"
  payload=$(jq -cn --arg cwd "$subdir" '{cwd:$cwd,stop_hook_active:false}')
  out=$(printf '%s' "$payload" | (cd "$dir" && bash -c "$command") 2>&1); status=$?
  expect_code 0 "$status" "codex hook must not execute a nested project guard"
  assert_contains "$out" "guard=$expected_root/bin/fm-turnend-guard.sh" "codex hook must keep using the outer firstmate guard"
  assert_not_contains "$out" "nested guard executed" "codex hook must not execute nested project code"
  pass ".codex/hooks.json: Stop hook ignores nested git root guard scripts"
}

test_opencode_plugin_forces_followup() {
  local plugin content
  plugin="$ROOT/.opencode/plugins/fm-primary-turnend-guard.js"
  [ -f "$plugin" ] || fail "tracked OpenCode primary plugin is missing"
  content=$(cat "$plugin")
  assert_contains "$content" 'session.idle' "OpenCode plugin must run on session.idle"
  assert_contains "$content" 'fm-turnend-guard.sh' "OpenCode plugin must invoke the shared guard"
  assert_contains "$content" 'promptAsync' "OpenCode plugin must force a follow-up turn"
  assert_contains "$content" 'skipNextIdle' "OpenCode plugin must carry a loop guard"
  assert_contains "$content" 'worktree' "OpenCode plugin must anchor the guard from the git worktree path"
  assert_contains "$content" 'watcher cycle is missing, failed, or unhealthy' "OpenCode plugin must identify a blind turn as watcher recovery"
  assert_contains "$content" 'harness recovery instruction below' "OpenCode plugin must delegate recovery action to the shared guard line"
  assert_not_contains "$content" 'Resume supervision according to the session-start operating block' "OpenCode plugin must not route a blind turn through ordinary continuity"
  pass ".opencode primary plugin: session.idle forces one follow-up through the shared guard"
}

test_opencode_plugin_anchors_guard_to_worktree() {
  local plugin parent worktree_dir wrong_dir out status
  plugin="$ROOT/.opencode/plugins/fm-primary-turnend-guard.js"
  [ -f "$plugin" ] || fail "tracked OpenCode primary plugin is missing"
  parent="$TMP_ROOT/opencode-plugin-parent"
  git init -q "$parent"
  worktree_dir="$parent/nested/opencode-plugin-worktree"
  wrong_dir="$TMP_ROOT/opencode-plugin-cwd/subdir"
  mkdir -p "$worktree_dir/bin" "$wrong_dir"
  cat > "$worktree_dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
printf 'guard-fired\n' >&2
exit 2
EOF
  chmod +x "$worktree_dir/bin/fm-turnend-guard.sh"
  # Runtime module-format warnings are host noise; this assertion owns plugin output only.
  out=$(NODE_NO_WARNINGS=1 PLUGIN="$plugin" DIRECTORY="$wrong_dir" WORKTREE="$worktree_dir" node 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";

const mod = await import(pathToFileURL(process.env.PLUGIN).href);
let promptBody = "";
const client = {
  session: {
    promptAsync: async (request) => {
      promptBody = request.body.parts[0].text;
    },
  },
};
const hooks = await mod.FmPrimaryTurnendGuard({
  client,
  directory: process.env.DIRECTORY,
  worktree: process.env.WORKTREE,
});
await hooks.event({ event: { type: "session.idle", properties: { sessionID: "session-test" } } });
if (!promptBody.includes("guard-fired")) {
  console.error(`missing prompt body: ${promptBody}`);
  process.exit(1);
}
if (!promptBody.includes("watcher cycle is missing, failed, or unhealthy")) {
  console.error(`missing recovery-only preamble: ${promptBody}`);
  process.exit(1);
}
if (promptBody.includes("Resume supervision according to the session-start operating block")) {
  console.error(`ordinary continuity leaked into guard follow-up: ${promptBody}`);
  process.exit(1);
}
EOF
)
  status=$?
  expect_code 0 "$status" "OpenCode plugin must run the guard from worktree even when directory is elsewhere"
  [ -z "$out" ] || fail "OpenCode plugin worktree-root test printed output: $out"
  pass ".opencode primary plugin: guard path is anchored to worktree, not directory"
}

test_pi_extension_forces_followup() {
  local ext content
  ext="$ROOT/.pi/extensions/fm-primary-turnend-guard.ts"
  [ -f "$ext" ] || fail "tracked pi primary extension is missing"
  content=$(cat "$ext")
  assert_contains "$content" 'agent_settled' "pi extension must run after one logical agent run settles"
  assert_contains "$content" 'fm-turnend-guard.sh' "pi extension must invoke the shared guard"
  assert_contains "$content" 'sendUserMessage' "pi extension must force a follow-up turn"
  assert_contains "$content" 'deliverAs: "followUp"' "pi extension must queue the follow-up safely"
  assert_contains "$content" 'guardFollowupActive' "pi extension must carry a logical-run loop guard"
  assert_not_contains "$content" 'skipNextTurnEnd' "pi extension kept the internal-turn loop guard"
  assert_contains "$content" 'watcher cycle is missing, failed, or unhealthy' "pi extension must identify a blind turn as watcher recovery"
  assert_contains "$content" 'harness recovery instruction below' "pi extension must delegate recovery action to the shared guard line"
  assert_not_contains "$content" 'Resume supervision according to the session-start operating block' "pi extension must not route a blind turn through ordinary continuity"
  assert_contains "$content" '.pi-turnend-extension-loaded' "pi extension must write its loaded marker for session-start diagnostics"
  assert_contains "$content" 'lockOwnership' "pi extension loaded marker must respect the session lock"
  assert_contains "$content" 'const command = String((event.input as { command?: unknown })?.command ?? "")' "pi extension changed bash command extraction for the PreToolUse contract"
  assert_contains "$content" 'runPretoolCheck(command)' "pi extension changed the PreToolUse checker invocation"
  assert_contains "$content" 'return { block: true, reason:' "pi extension changed the checker exit-2 block result"
  assert_not_contains "$content" 'Run bin/fm-watch-arm.sh as a background task' "pi extension must not hardcode the old watcher-arm instruction"
  pass ".pi primary extension: agent_settled forces one follow-up through the shared guard"
}

# The guard payload is written to the guard's stdin. A guard that exits before
# reading it closes the pipe, and the write then fails with EPIPE; that error
# was unhandled in both adapters and crashed the whole host process, which is how
# the OpenCode external-healthy case failed on main at d5af1452 and reproduced
# 11 times in 30 under load. Here the real spawn is wrapped so every payload
# write fails exactly that way, deterministically, and the adapter must still
# deliver the guard's verdict.
test_guard_adapters_survive_a_payload_write_epipe() {
  local repo home out status
  repo="$TMP_ROOT/guard-epipe-root"
  home="$TMP_ROOT/guard-epipe-home"
  mkdir -p "$repo/.pi/extensions" "$repo/.opencode/plugins" "$repo/bin" "$home/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$repo/.pi/extensions/"
  cp "$ROOT/.opencode/plugins/fm-primary-turnend-guard.js" "$repo/.opencode/plugins/"
  [ ! -f "$ROOT/.opencode/plugins/package.json" ] || cp "$ROOT/.opencode/plugins/package.json" "$repo/.opencode/plugins/"
  cat > "$repo/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
printf 'payload-epipe guard fired\n' >&2
exit 2
SH
  cat > "$repo/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$repo/bin/fm-turnend-guard.sh" "$repo/bin/fm-arm-pretool-check.sh"
  out=$(REPO="$repo" FM_HOME="$home" node --input-type=module 2>&1 <<'EOF'
import { createRequire, syncBuiltinESMExports } from "node:module";
import { pathToFileURL } from "node:url";

const require = createRequire(import.meta.url);
const childProcess = require("node:child_process");
const realSpawn = childProcess.spawn;
let injected = 0;
childProcess.spawn = (...args) => {
  const child = realSpawn(...args);
  if (child.stdin && String(args[0]).endsWith("/bin/fm-turnend-guard.sh")) {
    const end = child.stdin.end.bind(child.stdin);
    child.stdin.end = (...endArgs) => {
      injected += 1;
      const result = end(...endArgs);
      const epipe = Object.assign(new Error("write EPIPE"), { code: "EPIPE", errno: -32, syscall: "write" });
      child.stdin.destroy(epipe);
      return result;
    };
  }
  return child;
};
syncBuiltinESMExports();

const repo = process.env.REPO;
let openPrompt = "";
const opencode = await import(pathToFileURL(`${repo}/.opencode/plugins/fm-primary-turnend-guard.js`).href);
const hooks = await opencode.FmPrimaryTurnendGuard({
  client: { session: { promptAsync: async (request) => { openPrompt = request.body.parts[0].text; } } },
  directory: repo,
  worktree: repo,
});
await hooks.event({ event: { type: "session.idle", properties: { sessionID: "session-epipe" } } });
await new Promise((resolve) => setTimeout(resolve, 50));
if (!openPrompt.includes("TURN WOULD END BLIND")) throw new Error(`OpenCode lost the guard verdict: ${openPrompt}`);

const handlers = new Map();
let piPrompt = "";
const pi = {
  on(event, handler) { handlers.set(event, handler); },
  async sendUserMessage(message) { piPrompt = message; },
};
const piExt = await import(pathToFileURL(`${repo}/.pi/extensions/fm-primary-turnend-guard.ts`).href);
piExt.default(pi);
await handlers.get("agent_settled")?.({ type: "agent_settled" }, {});
await new Promise((resolve) => setTimeout(resolve, 50));
if (!piPrompt.includes("TURN WOULD END BLIND")) throw new Error(`Pi lost the guard verdict: ${piPrompt}`);
if (injected < 2) throw new Error(`the payload-write failure was injected ${injected} times, not into both adapters`);
EOF
)
  status=$?
  [ "$status" -eq 0 ] || printf 'adapter output: %s\n' "$out" >&2
  expect_code 0 "$status" "a guard adapter must survive a payload write that fails with EPIPE"
  pass "guard adapters survive a payload write EPIPE and still deliver the verdict"
}

test_pi_extension_injects_once_per_logical_agent_run() {
  local repo home ext log out status
  repo="$TMP_ROOT/pi-logical-run-root"
  home="$TMP_ROOT/pi-logical-run-home"
  ext="$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  log="$TMP_ROOT/pi-logical-run-guard.log"
  mkdir -p "$repo/.pi/extensions" "$repo/bin" "$home/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$ext"
  cat > "$repo/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf 'guard\n' >> "${FM_GUARD_LOG:?}"
printf 'logical-run guard fired\n' >&2
exit 2
SH
  cat > "$repo/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$repo/bin/fm-turnend-guard.sh" "$repo/bin/fm-arm-pretool-check.sh"
  out=$(PLUGIN="$ext" FM_HOME="$home" FM_GUARD_LOG="$log" node --input-type=module 2>&1 <<'EOF'
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const handlers = new Map();
let prompts = 0;
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  async sendUserMessage(message, options) {
    prompts += 1;
    if (!message.includes("TURN WOULD END BLIND")) throw new Error(`unexpected prompt: ${message}`);
    if (!message.includes("watcher cycle is missing, failed, or unhealthy")) throw new Error(`guard prompt omitted recovery-only state: ${message}`);
    if (message.includes("Resume supervision according to the session-start operating block")) throw new Error(`guard prompt used ordinary continuity: ${message}`);
    if (options?.deliverAs !== "followUp") throw new Error("guard prompt was not a follow-up");
    await handlers.get("agent_settled")?.({ type: "agent_settled" }, {});
  },
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (handlers.has("turn_end")) throw new Error("guard still treats internal Pi turns as logical runs");
const settled = handlers.get("agent_settled");
if (!settled) throw new Error("agent_settled handler was not registered");

await settled({ type: "agent_settled" }, {});
if (prompts !== 1) throw new Error(`no-tool run injected ${prompts} follow-ups`);

for (let i = 0; i < 3; i += 1) {
  await handlers.get("turn_end")?.({ type: "turn_end", turnIndex: i }, {});
}
await settled({ type: "agent_settled" }, {});
if (prompts !== 2) throw new Error(`multi-tool run produced ${prompts - 1} follow-ups`);

const guardRuns = readFileSync(process.env.FM_GUARD_LOG, "utf8").trim().split("\n").length;
if (guardRuns !== 2) throw new Error(`guard predicate ran ${guardRuns} times for two logical runs`);
EOF
)
  status=$?
  expect_code 0 "$status" "Pi guard must inject once for no-tool and multi-tool logical runs"
  [ -z "$out" ] || fail "Pi logical-run guard test printed output: $out"
  pass ".pi primary extension: no-tool and multi-tool runs each inject exactly one guard follow-up"
}

test_pi_extension_retries_after_followup_delivery_failure() {
  local repo home ext out status
  repo="$TMP_ROOT/pi-delivery-failure-root"
  home="$TMP_ROOT/pi-delivery-failure-home"
  ext="$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  mkdir -p "$repo/.pi/extensions" "$repo/bin" "$home/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$ext"
  cat > "$repo/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf 'delivery failure guard\n' >&2
exit 2
SH
  cat > "$repo/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$repo/bin/fm-turnend-guard.sh" "$repo/bin/fm-arm-pretool-check.sh"
  out=$(PLUGIN="$ext" FM_HOME="$home" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";

const handlers = new Map();
let attempts = 0;
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  async sendUserMessage() {
    attempts += 1;
    if (attempts === 1) throw new Error("synthetic delivery failure");
    await handlers.get("agent_settled")?.({ type: "agent_settled" }, {});
  },
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
const settled = handlers.get("agent_settled");
await settled({ type: "agent_settled" }, {});
await settled({ type: "agent_settled" }, {});
if (attempts !== 2) throw new Error(`expected delivery retry, saw ${attempts} attempts`);
EOF
)
  status=$?
  expect_code 0 "$status" "Pi guard latch must reset after follow-up delivery failure"
  [ -z "$out" ] || fail "Pi delivery-failure guard test printed output: $out"
  pass ".pi primary extension: delivery failure resets the logical-run latch"
}

test_grok_hook_invokes_adapter() {
  local settings command
  settings="$ROOT/.grok/hooks/fm-primary-turnend-guard.json"
  [ -f "$settings" ] || fail "tracked grok primary hook config is missing"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command // empty' "$settings")
  [ -n "$command" ] || fail "Stop hook command is missing from grok primary hook config"
  assert_contains "$command" 'GROK_WORKSPACE_ROOT' "grok hook must anchor from GROK_WORKSPACE_ROOT"
  assert_contains "$command" 'fm-turnend-guard-grok.sh' "grok hook must invoke the adapter"
  pass ".grok primary hook: Stop hook invokes the grok adapter"
}

test_predicate_healthy_no_inflight
test_predicate_unhealthy_no_beacon
test_predicate_unhealthy_stale_beacon
test_predicate_healthy_fresh_beacon
test_predicate_queue_pending_flag
test_hook_silent_when_no_work_in_flight
test_hook_blocks_when_fresh_beacon_has_no_live_lock
test_takeover_predicate_window_edges
test_hook_silent_during_a_handover_with_arms_waiting
test_hook_blocks_during_a_handover_with_no_arms_waiting
test_hook_blocks_when_the_beacon_predates_a_handover_window
test_hook_still_blocks_for_the_pool_floor_during_a_handover
test_hook_blocks_when_dead_lock_has_fresh_beacon
test_hook_silent_with_live_lock_and_fresh_beacon
test_hook_blocks_on_a_reported_state_left_unanswered
test_hook_silent_on_a_report_inside_the_grace_window
test_hook_silent_once_the_state_has_been_acted_on
test_hook_silent_on_a_task_the_captain_exempted
test_hook_blocks_on_a_declared_wait_that_was_never_rechecked
test_hook_reports_blind_turn_and_unanswered_state_together
test_hook_blocks_with_live_lock_and_stale_beacon
test_hook_blocks_when_unhealthy_in_primary
test_hook_silent_when_another_session_owns_the_fleet
test_hook_blocks_when_this_session_owns_the_fleet
test_hook_blocks_when_no_session_holds_the_lock
test_hook_blocks_from_fm_home_state
test_hook_x_mode_reason_sources_cadence
test_hook_ignores_repo_state_when_fm_home_set
test_hook_uses_state_override
test_hook_loop_guard_allows_retry
test_hook_blocks_in_secondmate_own_home
test_hook_silent_in_idle_secondmate_home
test_hook_secondmate_loop_guard_allows_retry
test_hook_secondmate_reinvoke_recovery_loop
test_hook_silent_in_secondmate_child_worktree
test_hook_blocks_in_treehouse_leased_secondmate_home
test_hook_exempts_linked_worktree_with_stray_marker
test_hook_exempts_linked_worktree_with_non_ascii_marker
test_hook_silent_in_crewmate_worktree
test_hook_silent_without_jq
test_hook_silent_without_stdin
test_hook_runs_fast
test_hook_blocks_when_a_sibling_branch_is_behind
test_hook_silent_when_every_sibling_contains_the_base
test_hook_reports_both_reasons_together
test_hook_stale_base_honours_the_acknowledgement
test_hook_does_not_block_on_a_branch_parked_behind_another
test_hook_reports_a_stale_base_sweep_that_times_out
test_hook_blocks_on_a_validation_that_stopped_advancing
test_hook_nm_stall_pairs_silence_with_the_block
test_hook_stays_silent_when_its_optional_siblings_are_absent
test_hook_blocks_cleanly_when_its_optional_siblings_are_absent
test_hook_blocks_when_the_arm_pool_is_below_its_floor
test_hook_silent_when_the_arm_pool_meets_its_floor
test_hook_reports_the_pool_alongside_the_other_reasons
test_hook_codex_foreground_checkpoint_needs_no_dormant_pool
test_hook_codex_live_watcher_alone_does_not_pass_a_turn_end
test_hook_codex_home_with_no_lock_holder_keeps_the_live_watcher_check
test_hook_codex_second_stop_of_a_turn_still_starts_the_relay
test_hook_codex_missing_watcher_still_blocks_with_the_checkpoint_repair
test_hook_unknown_harness_keeps_the_pool_floor
test_hook_codex_pool_policy_ignores_a_config_path_naming_dormant
test_hook_claude_pool_floor_survives_a_missing_protocol_document
test_hook_codex_handover_exception_does_not_excuse_a_missing_watcher
test_grok_adapter_forces_one_resume_when_unhealthy
test_grok_adapter_loop_guard_skips_resume
test_settings_hook_uses_claude_project_dir
test_codex_hook_invokes_shared_guard
test_codex_hook_uses_process_pwd_when_payload_cwd_is_outside_root
test_codex_hook_ignores_nested_git_root_guard
test_opencode_plugin_forces_followup
test_opencode_plugin_anchors_guard_to_worktree
test_pi_extension_forces_followup
test_guard_adapters_survive_a_payload_write_epipe
test_pi_extension_injects_once_per_logical_agent_run
test_pi_extension_retries_after_followup_delivery_failure
test_grok_hook_invokes_adapter
