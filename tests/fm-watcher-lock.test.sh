#!/usr/bin/env bash
# tests/fm-watcher-lock.test.sh - watcher singleton + lock-primitive races +
# PID identity stability + watch-arm liveness + guard warnings. These are
# safety-critical process invariants (a race bug may not reproduce through an
# e2e), so they stay as focused real-process units.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
WATCH_ARM="$ROOT/bin/fm-watch-arm.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
LIB="$ROOT/bin/fm-wake-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watcher-lock-tests)

# Reap every background process this file starts, including when an assertion
# aborts the run. fail() exits the whole file, so the kill/wait pair at the end
# of a test body runs ONLY when that test passes: any failing assertion left its
# real watcher running, and the EXIT cleanup then deleted the fixture directory
# out from under a process that kept going. Measured on the captain's box
# 2026-08-09: 18 orphaned bin/fm-watch.sh processes, aged 2h19m to 4h45m, every
# one adopted by init and every one still pointing FM_STATE_OVERRIDE at a
# long-deleted temp root from this file's fixtures.
#
# The pid set is read from the shell's OWN job table rather than from a registry
# each spawn site would have to remember to update, so a background process added
# to this file later is covered the day it is added, with nothing to keep in sync.
# A job already waited on is gone from that table, so this only ever sees the
# genuinely un-reaped ones. The ppid guard is what makes killing safe on a loaded
# box: a pid that exited and was recycled onto an unrelated process no longer
# reports this shell as its parent, so it is skipped rather than signalled.
#
# The job table is no longer sufficient on its own. A watcher is now started
# DETACHED from its arm's process group and session, and a confirmed one
# deliberately survives its arm's death, so killing the arm job leaves a real
# watcher running - which is the whole point of bin/fm-watch-arm.sh's detach and
# would otherwise reintroduce the orphan class this function exists to stop. Every
# fixture's own recorded watcher pid is therefore reaped as well, guarded by the
# process actually being one of this run's watchers rather than a recycled pid.
reap_fixture_watchers() {
  local pidfile pid args i
  for pidfile in "$TMP_ROOT"/*/state/.watch.lock/pid; do
    [ -f "$pidfile" ] || continue
    pid=$(cat "$pidfile" 2>/dev/null || true)
    case "$pid" in
      ''|*[!0-9]*) continue ;;
    esac
    args=$(ps -o args= -p "$pid" 2>/dev/null || true)
    case "$args" in
      *"$WATCH"*) ;;
      *) continue ;;
    esac
    kill -TERM "$pid" 2>/dev/null || true
    # Bounded like the job-table pass below, and for the same reason: a watcher
    # answers TERM only after its current poll sleep returns, but a cleanup that
    # can hang is a second way to leave the box worse than it found it.
    i=0
    while [ "$i" -lt 50 ] && kill -0 "$pid" 2>/dev/null; do
      sleep 0.1
      i=$((i + 1))
    done
    kill -KILL "$pid" 2>/dev/null || true
  done
}

reap_background_jobs() {
  local pid ppid i alive
  reap_fixture_watchers
  for pid in $(jobs -p 2>/dev/null); do
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
    [ "$ppid" = "$$" ] || continue
    kill -TERM "$pid" 2>/dev/null || true
  done
  # A watcher handles TERM only after its current poll sleep returns, so give the
  # graceful path a bounded window before forcing it. Bounded, not unbounded: a
  # cleanup that can hang is a second way to leave the box worse than it found it.
  i=0
  while [ "$i" -lt 50 ]; do
    alive=0
    for pid in $(jobs -p 2>/dev/null); do
      is_live_non_zombie "$pid" && alive=1
    done
    [ "$alive" -eq 0 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  for pid in $(jobs -p 2>/dev/null); do
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
    [ "$ppid" = "$$" ] || continue
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
}

# tests/lib.sh installs fm_test_cleanup as the EXIT trap on its first temp root,
# and documents that a file needing extra teardown replaces that trap and calls
# it from inside. Reap first, so no surviving process is still writing into a
# fixture directory while it is being removed.
watcher_lock_cleanup() {
  trap - EXIT
  reap_background_jobs
  fm_test_cleanup
}
trap watcher_lock_cleanup EXIT

mark_pr_check_migration_complete() {
  local state=$1
  printf '%s\n' fm-pr-check-migration-scan-v1 > "$state/.pr-check-migration-scan-v1"
  printf '%s\n' fm-pr-check-migration-v1 > "$state/.pr-check-migration-v1"
  chmod 0600 "$state/.pr-check-migration-scan-v1" "$state/.pr-check-migration-v1"
}

# --- timing discipline ------------------------------------------------------
#
# Every case here drives REAL forked processes, so every wait must be gated on an
# OBSERVABLE condition the code publishes - a line in the arm's output, the lock
# naming a pid, the beacon existing, a process being gone, a contender recording
# its attempt - never on "sleep a while and then assert". A fixed wall-clock
# budget racing a real process on a loaded box made this file the repo's biggest
# source of false red, and widening the budget only lengthens the fuse: it is the
# same bug with more rope. The rule is therefore structural, not numeric.
#
# Two consequences that must be preserved by anything added here:
#
#   * An exhausted ceiling means the condition GENUINELY never happened, so it is
#     always safe to report as a real failure. The ceiling is deliberately far
#     larger than any plausible startup so it cannot be reached by slowness alone.
#   * Where a case needs a PRECONDITION before the real assertion can mean
#     anything (a peer that is definitely healthy, a lock that is definitely still
#     held), the precondition is established and VERIFIED here, and failing to
#     establish it is reported as its own named test-setup failure. It never
#     silently falls through into the assertion, where it would read as the
#     production code misbehaving.
WAIT_TICKS=${FM_WATCHER_LOCK_WAIT_TICKS:-600}

# The arm's own confirmation budget (FM_ARM_CONFIRM_TIMEOUT). This is the one
# number a test cannot poll away, because it is an INPUT to the code under test
# rather than an observation this file makes: the arm is being told how long it
# may spend. So it is always passed explicitly rather than left to the default,
# in two deliberately different sizes, because the two things it bounds are not
# the same thing:
#
#   ARM_CONFIRM_ATTACH - used wherever this file has ALREADY verified that a
#     healthy peer holds the lock before the arm starts. The arm's very first
#     confirmation poll then succeeds no matter how loaded the box is, so this
#     value never bounds the attach at all; it bounds only the later "the
#     attached cycle ended with no successor" close, which those cases genuinely
#     assert. Small on purpose, so that assertion stays cheap. Verifying the peer
#     first is what removed the timing dependence here - not the number.
#   ARM_CONFIRM_START - the two cases where the arm must FORK a real watcher and
#     confirm it (process start, lock acquire, first beacon) have no peer to
#     verify, so this budget does bound real work and has to exceed it. Measured
#     fork-to-confirmed latency for that path on this codebase: ~0.75s idle,
#     ~1.4s at 3x CPU oversubscription, ~2.85s at 8x. The old value of 1 second
#     sat BELOW the median at even mild load, which is exactly why a correct
#     "started" kept being reported as "arm did not start before ...". 15s is
#     roughly five times the worst measured value.
#
# If either case ever fails again, widening these is the wrong move and will not
# work twice: check first that the case still verifies its precondition, because
# a budget that has to be raised is a sign the wait stopped being an observation.
ARM_CONFIRM_START=${FM_WATCHER_LOCK_ARM_CONFIRM_START:-15}
ARM_CONFIRM_ATTACH=${FM_WATCHER_LOCK_ARM_CONFIRM_ATTACH:-2}

# wait_for <predicate> [args...]: poll the predicate until it holds. Returns
# non-zero only when the ceiling is genuinely exhausted.
wait_for() {
  local i=0
  while [ "$i" -lt "$WAIT_TICKS" ]; do
    "$@" && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

have_line() {  # <file> <fixed substring>
  grep -qF "$2" "$1" 2>/dev/null
}

have_line_any() {  # <fixed substring> <file>...
  local needle=$1
  shift
  grep -qhF "$needle" "$@" 2>/dev/null
}

arm_child_said() {  # <state> <fixed substring> - the owned child's temp output
  grep -qF "$2" "$1"/.watch-arm-output.* 2>/dev/null
}

lock_pid_is() {  # <lockdir> <pid>
  [ "$(cat "$1/pid" 2>/dev/null || true)" = "$2" ]
}

lock_pid_replaced() {  # <lockdir> <old pid> - a live successor took the lock
  local now
  now=$(cat "$1/pid" 2>/dev/null || true)
  [ -n "$now" ] && [ "$now" != "$2" ] && kill -0 "$now" 2>/dev/null
}

seed_watcher_ready() {  # <state> <pid> - holds the singleton AND has beaten once
  lock_pid_is "$1/.watch.lock" "$2" && [ -e "$1/.last-watcher-beat" ]
}

exactly_one_live() {  # <pid> <pid>
  local live=0
  is_live_non_zombie "$1" && live=$((live + 1))
  is_live_non_zombie "$2" && live=$((live + 1))
  [ "$live" -eq 1 ]
}

path_nonempty() {
  [ -s "$1" ]
}

pid_gone() {
  ! is_live_non_zombie "$1"
}

# Inner contender shared by the two lock-concurrency cases. The winner holds the
# lock until EVERY contender has recorded that it finished its attempt, then
# records that it held for the whole window. The previous "hold for one fixed
# second" let a contender scheduled more than a second late meet a lock whose
# winner had already exited - a dead-pid lock it may then legitimately reclaim,
# scoring a second "win" that is correct behavior wrongly reported as a race bug.
# Args: $1 lib, $2 lockdir, $3 wins file, $4 attempts file, $5 held-proof file,
#       $6 contender count, $7 poll ceiling.
# The single quotes are required: this body is handed to `bash -c` and its $N are
# that inner shell's positional arguments, so expanding them here would be wrong.
# shellcheck disable=SC2016
CONTENDER_BODY='
  . "$1"
  if fm_lock_try_acquire "$2"; then
    printf "%s\n" "${BASHPID:-$$}" >> "$3"
    printf "%s\n" attempt >> "$4"
    i=0
    while [ "$i" -lt "$7" ]; do
      if [ "$(grep -c . "$4" 2>/dev/null || printf 0)" -ge "$6" ]; then
        printf "%s\n" complete >> "$5"
        break
      fi
      sleep 0.1
      i=$((i + 1))
    done
  else
    printf "%s\n" attempt >> "$4"
  fi
'

# Shared post-conditions for those two cases: the contention window the assertion
# depends on must have actually existed before the win count means anything.
assert_contention_window() {  # <attempts file> <held-proof file> <count>
  local attempted
  attempted=$(awk 'NF { c++ } END { print c + 0 }' "$1")
  [ "$attempted" -eq "$3" ] \
    || fail "test setup: only $attempted of $3 contenders recorded a lock attempt"
  [ -s "$2" ] \
    || fail "test setup: the lock winner stopped holding the lock before every contender had attempted"
}


test_singleton_start() {
  local dir state fakebin out1 out2 pid1 pid2 live
  dir=$(make_case singleton)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out1="$dir/watch-one.out"
  out2="$dir/watch-two.out"
  mark_pr_check_migration_complete "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out1" &
  pid1=$!
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out2" &
  pid2=$!
  # Wait for the singleton to actually resolve, then read the live count for the
  # assertion. The old 5s budget could expire while both were still starting.
  wait_for exactly_one_live "$pid1" "$pid2" || true
  live=0
  is_live_non_zombie "$pid1" && live=$((live + 1))
  is_live_non_zombie "$pid2" && live=$((live + 1))
  [ "$live" -eq 1 ] || fail "expected exactly one live watcher, got $live"
  wait_for have_line_any 'watcher: already running pid ' "$out1" "$out2" || true
  grep -h 'watcher: already running pid ' "$out1" "$out2" >/dev/null || fail "second watcher did not report existing singleton"
  kill "$pid1" "$pid2" 2>/dev/null || true
  wait "$pid1" 2>/dev/null || true
  wait "$pid2" 2>/dev/null || true
  pass "simultaneous watcher starts leave exactly one live process"
}

test_stale_watch_lock_reclaimed() {
  local dir state fakebin out dead_pid pid live lock_pid
  dir=$(make_case stale-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  dead_pid=999999
  while kill -0 "$dead_pid" 2>/dev/null; do
    dead_pid=$((dead_pid + 1))
  done
  mkdir "$state/.watch.lock"
  printf '%s\n' "$dead_pid" > "$state/.watch.lock/pid"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  # Gate on the reclaim actually being published, not on a 5s budget elapsing.
  wait_for lock_pid_replaced "$state/.watch.lock" "$dead_pid" || true
  live=0
  is_live_non_zombie "$pid" && live=1
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  [ "$live" -eq 1 ] || fail "watcher did not reclaim stale lock and stay alive"
  [ "$lock_pid" != "$dead_pid" ] || fail "stale watch lock pid was not replaced"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "killed watcher stale lock is reclaimed"
}

test_live_stale_watch_lock_is_actionable() {
  local dir state fakebin out err status
  dir=$(make_case live-stale-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  err="$dir/watch.err"
  mark_pr_check_migration_complete "$state"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  touch -t 200001010000 "$state/.last-watcher-beat"
  status=0
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2> "$err" || status=$?
  [ "$status" -ne 0 ] || fail "watcher silently no-opped behind a live stale holder"
  grep -F 'heartbeat is stale' "$err" >/dev/null || fail "watcher did not explain the stale live lock"
  pass "live watcher lock with stale heartbeat is actionable"
}

test_guard_warnings() {
  # The guard's two operator-visible states, with resilient substrings instead of
  # four copy-coupled tests:
  #   (1) watcher DOWN + queued wakes: a prominent no-watcher banner leads (alarm
  #       title, in-flight count, beacon age, fix command), the queued-wakes
  #       warning follows it, and the guidance is repair-after-drain (never the
  #       old conflicting "restart NOW first").
  #   (2) a fresh watcher and an empty queue: total silence.
  local dir state err first banner_line queue_line
  dir=$(make_case guard)
  state="$dir/state"
  err="$dir/guard.err"

  # (1) watcher down (no beacon) + two in-flight tasks + a queued wake.
  # FM_ROOT_OVERRIDE points the worktree-tangle check at a non-git dir so it stays
  # inert here; this case is about the watcher-down banner, not the tangle guard.
  printf 'project=x\n' > "$state/task.meta"
  printf 'project=y\n' > "$state/task2.meta"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "guard heartbeat append failed"
  FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  first=$(grep -v '^[[:space:]]*$' "$err" | head -1)
  case "$first" in
    '●'*) ;;
    *) fail "no-watcher banner is not the first thing the guard prints (got '$first')" ;;
  esac
  grep -F 'WATCHER DOWN - SUPERVISION IS OFF' "$err" >/dev/null || fail "guard banner missing the alarm title"
  grep -F '2 task(s) in flight' "$err" >/dev/null || fail "guard banner missing the in-flight count"
  grep -F 'last beat: never' "$err" >/dev/null || fail "guard banner missing the beacon age"
  grep -F 'guarded operation WILL still run' "$err" >/dev/null || fail "guard banner missing generic continuation wording"
  ! grep -F 'requested message WILL still be sent' "$err" >/dev/null || fail "shared guard used send-specific continuation wording"
  grep -F 'repair missing watcher supervision' "$err" >/dev/null || fail "guard banner missing the harness-aware fix command"
  grep -F 'queued wakes pending - drain them' "$err" >/dev/null || fail "guard did not warn about pending queue"
  grep -F 'After draining queued wakes, repair missing watcher supervision' "$err" >/dev/null || fail "guard did not order supervision repair after drain"
  ! grep -F 'Restart it NOW, before anything else' "$err" >/dev/null || fail "guard still gave conflicting restart-first instruction"
  ! grep -F 'as the harness-tracked background task' "$err" >/dev/null || fail "guard still printed the old universal background-task repair text"
  banner_line=$(grep -n 'WATCHER DOWN' "$err" | head -1 | cut -d: -f1)
  queue_line=$(grep -n 'queued wakes pending - drain them' "$err" | head -1 | cut -d: -f1)
  [ "$banner_line" -lt "$queue_line" ] || fail "queued-wakes warning printed before the no-watcher banner"

  dir=$(make_case guard-xmode)
  state="$dir/state"
  err="$dir/guard.err"
  mkdir -p "$dir/config"
  printf 'project=x\n' > "$state/task.meta"
  : > "$dir/config/x-mode.env"
  FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  grep -F "source '$dir/config/x-mode.env' first" "$err" >/dev/null || fail "guard repair line did not source the X-mode cadence config"

  # (2) fresh watcher, empty queue -> silence.
  dir=$(make_case guard-fresh)
  state="$dir/state"
  err="$dir/guard.err"
  printf 'project=x\n' > "$state/task.meta"
  touch "$state/.last-watcher-beat"
  # Non-git FM_ROOT keeps the worktree-tangle check inert so "fresh watcher ->
  # total silence" stays a pure assertion about watcher state.
  FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=300 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  [ ! -s "$err" ] || fail "guard warned with a fresh watcher and no queued wakes: $(cat "$err")"
  pass "guard banner leads when down with pending wakes (repair-after-drain) and stays silent when fresh"
}

test_lock_single_winner_under_concurrency() {
  local dir state lockdir marker attempts held i pids pid wins contenders
  dir=$(make_case lock-concurrency)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  marker="$dir/wins"
  attempts="$dir/attempts"
  held="$dir/held"
  contenders=40
  : > "$marker"
  : > "$attempts"
  : > "$held"
  pids=
  i=1
  while [ "$i" -le "$contenders" ]; do
    FM_STATE_OVERRIDE="$state" bash -c "$CONTENDER_BODY" \
      _ "$LIB" "$lockdir" "$marker" "$attempts" "$held" "$contenders" "$WAIT_TICKS" &
    pids="$pids $!"
    i=$((i + 1))
  done
  for pid in $pids; do
    wait "$pid" 2>/dev/null || true
  done
  assert_contention_window "$attempts" "$held" "$contenders"
  wins=$(awk 'NF { c++ } END { print c + 0 }' "$marker")
  [ "$wins" -eq 1 ] || fail "expected exactly one lock winner under concurrency, got $wins"
  pass "concurrent fm_lock_try_acquire yields exactly one winner"
}

test_lock_steals_dead_pid_lock() {
  local dir state lockdir dead rc newpid
  dir=$(make_case lock-dead-steal)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  rc=0
  newpid=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then cat "$2/pid"; else exit 7; fi
  ' _ "$LIB" "$lockdir") || rc=$?
  [ "$rc" -eq 0 ] || fail "acquirer failed to steal a dead-pid stale lock (rc=$rc)"
  [ "$newpid" != "$dead" ] || fail "stale dead-pid lock was not replaced (still $dead)"
  [ -n "$newpid" ] || fail "reclaimed lock has no pid recorded"
  pass "dead-pid stale lock is reclaimed by a single acquirer"
}

test_lock_stale_steal_single_winner_under_concurrency() {
  local dir state lockdir dead marker attempts held i pids pid wins contenders
  dir=$(make_case lock-stale-concurrency)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  marker="$dir/wins"
  attempts="$dir/attempts"
  held="$dir/held"
  contenders=40
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  : > "$marker"
  : > "$attempts"
  : > "$held"
  pids=
  i=1
  while [ "$i" -le "$contenders" ]; do
    FM_STATE_OVERRIDE="$state" bash -c "$CONTENDER_BODY" \
      _ "$LIB" "$lockdir" "$marker" "$attempts" "$held" "$contenders" "$WAIT_TICKS" &
    pids="$pids $!"
    i=$((i + 1))
  done
  for pid in $pids; do
    wait "$pid" 2>/dev/null || true
  done
  assert_contention_window "$attempts" "$held" "$contenders"
  wins=$(awk 'NF { c++ } END { print c + 0 }' "$marker")
  [ "$wins" -eq 1 ] || fail "expected exactly one stale-lock stealer, got $wins"
  pass "concurrent stale-lock steal yields exactly one winner"
}

test_lock_live_steal_mutex_is_not_reclaimed() {
  local dir state lockdir dead holder_file release holder out lockpid stealpid
  dir=$(make_case lock-live-stealer)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  holder_file="$dir/holder"
  release="$dir/release"
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  # The holder keeps the steal mutex until this test says the acquire attempt has
  # run, instead of holding it for a fixed two seconds. Under load the attempt
  # could start after that window closed, and the stale lock was then reclaimed
  # legitimately - reported as "stolen while a live stealer held the mutex".
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2.steal" || exit 7
    printf "%s\n" "${BASHPID:-$$}" > "$3"
    i=0
    while [ ! -e "$4" ] && [ "$i" -lt "$5" ]; do
      sleep 0.1
      i=$((i + 1))
    done
    fm_lock_release "$2.steal"
  ' _ "$LIB" "$lockdir" "$holder_file" "$release" "$WAIT_TICKS" &
  holder=$!
  wait_for path_nonempty "$holder_file" || fail "live steal mutex holder did not start"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s lockpid=%s stealpid=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}" "$(cat "$2/pid" 2>/dev/null || true)" "$(cat "$2.steal/pid" 2>/dev/null || true)"
  ' _ "$LIB" "$lockdir")
  is_live_non_zombie "$holder" \
    || fail "test setup: the live steal mutex holder exited before the acquire attempt was observed"
  : > "$release"
  wait "$holder" || fail "live steal mutex holder failed"
  case "$out" in
    *"rc=1"*) ;;
    *) fail "stale lock was stolen while a live stealer held the mutex: $out" ;;
  esac
  lockpid=${out#*lockpid=}; lockpid=${lockpid%% *}
  stealpid=${out#*stealpid=}; stealpid=${stealpid%% *}
  [ "$lockpid" = "$dead" ] || fail "primary lock changed while live steal mutex was held: $out"
  [ "$stealpid" = "$(cat "$holder_file")" ] || fail "live steal mutex owner changed: $out"
  pass "live steal mutex is not reclaimed"
}

test_lock_does_not_steal_live_lock() {
  local dir state lockdir live out lockpid
  dir=$(make_case lock-live-noop)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  sleep 300 &
  live=$!
  mkdir "$lockdir"
  printf '%s\n' "$live" > "$lockdir/pid"
  out=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}"
  ' _ "$LIB" "$lockdir")
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  case "$out" in
    *"rc=1"*) ;;
    *) fail "live-held lock was acquired instead of refused: $out" ;;
  esac
  case "$out" in
    *"held=$live"*) ;;
    *) fail "live holder pid not reported via FM_LOCK_HELD_PID: $out" ;;
  esac
  lockpid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$lockpid" = "$live" ] || fail "live holder's lock pid was clobbered (got '$lockpid')"
  pass "live-held lock is not stolen"
}

test_lock_empty_pid_uses_minimum_grace() {
  local dir state lockdir out attempt age
  dir=$(make_case lock-empty-grace)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  # The grace floor is two seconds of REAL time measured from the lock dir's
  # mtime, so the window can close before a slow fork even reaches the acquire.
  # That is a fixture that aged out, not a production defect, and it must never
  # be reported as one. Each attempt therefore reports the age the acquire
  # actually saw: an aged-out fixture is rebuilt and retried, a fresh fixture
  # that WAS stolen is the real failure, and only a genuinely exhausted retry
  # budget fails - as a named setup failure.
  attempt=0
  out=
  while [ "$attempt" -lt 20 ]; do
    rm -rf "$lockdir" "$lockdir.steal"
    mkdir "$lockdir"
    out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
      printf "rc=%s held=%s age=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}" "$(fm_path_age "$2")"
    ' _ "$LIB" "$lockdir")
    age=${out#*age=}
    age=${age%% *}
    case "$out" in
      *"rc=1"*) break ;;
    esac
    case "$age" in
      ''|*[!0-9]*) age=999999 ;;
    esac
    [ "$age" -ge 2 ] || break
    attempt=$((attempt + 1))
  done
  case "$out" in
    *"rc=1"*) ;;
    *)
      [ "$attempt" -lt 20 ] \
        || fail "test setup: the mid-acquire fixture aged past the 2s floor on every attempt (last: $out)"
      fail "empty mid-acquire lock was stolen with zero stale threshold: $out"
      ;;
  esac
  [ -d "$lockdir" ] || fail "empty mid-acquire lock dir was removed during grace"
  [ ! -e "$lockdir/pid" ] || fail "empty mid-acquire lock gained a pid during grace"
  pass "empty mid-acquire lock keeps a minimum grace"
}

test_lock_late_claim_loses_after_recreate() {
  local dir state lockdir out
  dir=$(make_case lock-late-claim)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    owner1=$(fm_lock_owner_dir "$2") || exit 20
    ln -s "$owner1" "$2" || exit 21
    # Age the lock link past the mid-acquire floor. Where lutimes is available
    # this is instant; where it is not, wait for the age to be OBSERVABLY past
    # the floor rather than sleeping a fixed budget and hoping.
    if ! touch -h -t 200001010000 "$2" 2>/dev/null; then
      i=0
      while [ "$(fm_path_age "$2")" -lt 3 ] && [ "$i" -lt "$3" ]; do
        sleep 0.1
        i=$((i + 1))
      done
    fi
    if ! fm_lock_try_acquire "$2"; then exit 22; fi
    before=$(cat "$2/pid" 2>/dev/null || true)
    if fm_lock_claim "$2" "$owner1"; then late=won; else late=lost; fi
    after=$(cat "$2/pid" 2>/dev/null || true)
    current_owner=$(readlink "$2" 2>/dev/null || true)
    printf "late=%s before=%s after=%s owner_changed=%s\n" "$late" "$before" "$after" "$([ "$current_owner" != "$owner1" ] && echo yes || echo no)"
  ' _ "$LIB" "$lockdir" "$WAIT_TICKS")
  case "$out" in
    *"late=lost"*) ;;
    *) fail "late original claimant succeeded after lock recreation: $out" ;;
  esac
  case "$out" in
    *"owner_changed=yes"*) ;;
    *) fail "stale owner was not replaced before late claim: $out" ;;
  esac
  before=${out#*before=}; before=${before%% *}
  after=${out#*after=}; after=${after%% *}
  [ -n "$before" ] || fail "recreated lock did not record a pid: $out"
  [ "$before" = "$after" ] || fail "late claim changed the recreated lock pid: $out"
  pass "late original claimant cannot claim a recreated lock"
}

test_lock_paused_mid_acquire_claim_fails_during_steal() {
  local dir state lockdir out pid
  dir=$(make_case lock-paused-claim-steal)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    owner=$(fm_lock_owner_dir "$2") || exit 20
    ln -s "$owner" "$2" || exit 21
    fm_lock_try_acquire "$2.steal" || exit 22
    steal_owner=${FM_LOCK_OWNER_DIR:-}
    if fm_lock_claim "$2" "$owner"; then late=won; else late=lost; fi
    if fm_lock_try_create "$2" "$steal_owner"; then stealer=won; else stealer=lost; fi
    pid=$(cat "$2/pid" 2>/dev/null || true)
    printf "late=%s stealer=%s pid=%s\n" "$late" "$stealer" "$pid"
  ' _ "$LIB" "$lockdir")
  case "$out" in
    *"late=lost"*) ;;
    *) fail "paused claimant succeeded while steal mutex was held: $out" ;;
  esac
  case "$out" in
    *"stealer=won"*) ;;
    *) fail "stealer could not claim after paused claimant backed off: $out" ;;
  esac
  pid=${out#*pid=}; pid=${pid%% *}
  [ -n "$pid" ] || fail "stealer claim did not record a pid: $out"
  pass "paused mid-acquire claimant backs off to active stealer"
}

test_watch_restart_rejects_reused_pid() {
  local dir state fakebin out live pid lock_pid
  dir=$(make_case restart-reused-pid)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/restart.out"
  mark_pr_check_migration_complete "$state"
  sleep 300 &
  live=$!
  mkdir "$state/.watch.lock"
  printf '%s\n' "$live" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "stale watcher identity" > "$state/.watch.lock/pid-identity"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" "$WATCH_ARM" --restart > "$out" &
  pid=$!
  # The honest arm forks the fresh watcher as a tracked child and waits on it, so
  # the lock now names that child, not the arm invocation. The property is the
  # same: the stale reused-pid lock is replaced by a genuinely live watcher, which
  # the arm confirms before reporting it. Wait for that confirmation, not just for
  # the lock pid to appear (identity and beacon land a beat later).
  wait_for have_line "$out" 'watcher: started pid=' || true
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  { [ -n "$lock_pid" ] && [ "$lock_pid" != "$live" ] && kill -0 "$lock_pid" 2>/dev/null; } \
    || fail "restart did not replace stale reused-pid lock with a live watcher (got '$lock_pid')"
  grep -F "watcher: started pid=$lock_pid" "$out" >/dev/null || fail "restart did not report the fresh watcher it confirmed"
  is_live_non_zombie "$live" || fail "restart killed a reused unrelated pid"
  kill "$pid" "$lock_pid" "$live" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "watch restart refuses to signal a reused pid"
}

test_watch_restart_attaches_to_healthy_peer() {
  local dir state fakebin out peer identity armpid status ready
  dir=$(make_case restart-healthy-peer)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/restart.out"
  ready="$dir/peer-ready"
  mark_pr_check_migration_complete "$state"
  # The peer must ALREADY be TERM-resistant when --restart sends it a TERM,
  # otherwise the peer dies, the fresh child correctly reclaims a now-dead lock,
  # and the arm correctly reports "started" - a production behavior that this
  # case then reports as "restart did not attach to the verified healthy peer".
  # node installs the handler during startup, which on a loaded box can lose to
  # the arm. So the peer publishes readiness AFTER installing the handler and
  # this test waits for that observable state, making the precondition something
  # the test controls rather than a fork it hopes has finished.
  node -e 'process.on("SIGTERM", () => {}); require("fs").writeFileSync(process.argv[1], "ready"); setTimeout(() => {}, 300000)' "$ready" &
  peer=$!
  wait_for path_nonempty "$ready" \
    || fail "test setup: the TERM-resistant peer never confirmed its SIGTERM handler was installed"
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$peer") || fail "could not identify peer pid"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$peer" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  touch "$state/.last-watcher-beat"
  # With the peer verified healthy before the arm starts, the arm's very first
  # confirmation poll attaches regardless of load, so ARM_CONFIRM_ATTACH bounds
  # only the successor-gap close asserted at the end of this case.
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_ATTACH" "$WATCH_ARM" --restart > "$out" &
  armpid=$!
  wait_for have_line "$out" "watcher: attached pid=$peer" || true
  grep -qF "watcher: attached pid=$peer" "$out" || fail "restart did not attach to the verified healthy peer: $(cat "$out")"
  is_live_non_zombie "$armpid" || fail "restart arm exited instead of following the healthy peer"
  is_live_non_zombie "$peer" || fail "restart killed a TERM-resistant peer unexpectedly"
  kill -KILL "$peer" 2>/dev/null || true
  wait "$peer" 2>/dev/null || true
  wait_for_exit "$armpid" "$WAIT_TICKS"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "restart arm did not fail after its attached peer ended without a successor (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$out" || fail "restart arm did not surface the attached cycle end"
  pass "watch restart attaches to a verified healthy peer and later surfaces a successor gap"
}

test_watcher_self_evicts_on_lock_takeover() {
  local dir state fakebin out pid lock_pid
  dir=$(make_case self-evict)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  # The lock naming this watcher is NOT enough to take it over. fm_lock_try_acquire
  # writes the holder pid twice - once in fm_lock_prepare_owner before the symlink
  # goes up, again in fm_lock_claim after - and a claim that loses its validation
  # discards that owner dir and re-links the lock to a fresh one. So between the
  # first observable "lock names the watcher" and the acquire actually settling,
  # a takeover written here is silently erased: either overwritten by the second
  # claim write, or stranded in an owner dir the lock no longer points at. The
  # watcher then keeps seeing its own pid, never self-evicts, and the ceiling
  # expires - a fixture that was undone, reported as the watcher ignoring a
  # takeover. Observed directly under load: the lock moved from
  # .owner.T0HGae (holding this test's write) to .owner.NcNVIN (holding the
  # watcher's own pid) one poll after the takeover.
  #
  # The beacon is the settled-acquire signal: only the main loop touches it, and
  # the loop is reached after the acquire completes, so its presence proves no
  # further claim write is coming. Both halves are then verified before and after
  # the takeover, so a lost write is its own named setup failure instead of a
  # 60-second wait for a self-eviction that was never actually requested.
  wait_for seed_watcher_ready "$state" "$pid" || true
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$pid" ] || fail "watcher did not record its own pid in the lock"
  [ -e "$state/.last-watcher-beat" ] \
    || fail "test setup: the watcher took the lock but never reached the poll loop that would observe a takeover"
  # Simulate a second watcher taking over the singleton lock. $$ (the test
  # runner) is a live pid that is not the watcher.
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  wait_for lock_pid_is "$state/.watch.lock" "$$" \
    || fail "test setup: the simulated takeover did not stick in the lock, so no takeover was ever presented to the watcher"
  wait_for_exit "$pid" "$WAIT_TICKS" || fail "watcher did not self-evict after lock takeover"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  [ "$lock_pid" = "$$" ] || fail "self-evicting watcher clobbered the new holder's lock (got '$lock_pid')"
  pass "watcher self-evicts when the lock pid no longer names it"
}

test_arm_self_eviction_is_loud_without_successor() {
  local dir state fakebin armout armpid watcher_pid status
  dir=$(make_case arm-self-evict)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mark_pr_check_migration_complete "$state"
  # The arm forks and confirms a REAL watcher here, so it needs the start budget.
  # With the old one-second budget a loaded box made the arm give up before its
  # own healthy child was confirmed, and the case reported the arm as never
  # having started.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" "$WATCH_ARM" > "$armout" &
  armpid=$!
  wait_for have_line "$armout" 'watcher: started pid=' || true
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$watcher_pid" "$armout" || fail "arm did not start before self-eviction check"

  # A live but identity-mismatched replacement lock makes the owned watcher
  # self-evict normally. With no verified successor, the arm must turn that
  # otherwise clean empty close into the typed nonzero failure.
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  wait_for_exit "$armpid" "$WAIT_TICKS"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "self-evicted arm did not fail nonzero (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "self-evicted arm omitted the typed cycle-end failure"
  grep -q "reason=unexpected-clean-exit" "$state/.watch-cycle-exits.log" || fail "self-evicted cycle was not classified in the lifecycle ledger"
  pass "arm turns clean self-eviction without a successor into a typed failure"
}

test_arm_attaches_and_waits_for_live_fresh_watcher() {
  local dir state fakebin out armout wpid armpid status
  dir=$(make_case arm-attach)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  # A genuinely live watcher with a fresh beacon already holds the singleton.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wpid=$!
  # Both halves of "seeded and healthy" - lock ownership AND a published beacon -
  # must hold before arming, or the arm would be asked to attach to something
  # this case has not yet made attachable.
  wait_for seed_watcher_ready "$state" "$wpid" || true
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "seed watcher did not take the lock"
  [ -e "$state/.last-watcher-beat" ] \
    || fail "test setup: the seed watcher took the lock but never published a beacon to attach to"
  # Arming must attach to the existing watcher, NOT start a second one, and NOT
  # exit while the seed still holds the healthy lock. The seed is verified
  # healthy above, so the arm attaches on its first poll and ARM_CONFIRM_ATTACH
  # bounds only the successor-gap close asserted below.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_ATTACH" "$WATCH_ARM" > "$armout" &
  armpid=$!
  wait_for have_line "$armout" "watcher: attached pid=$wpid" || true
  grep -qF "watcher: attached pid=$wpid" "$armout" || fail "arm did not report attach to the live watcher"
  ! grep -qF 'watcher: started' "$armout" || fail "arm started a second watcher behind a healthy one"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm reported FAILED for a healthy watcher"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "arm disturbed the healthy watcher's lock"
  is_live_non_zombie "$armpid" || fail "arm exited while the seed watcher was still healthy"
  # After the seed dies without a successor, the attached arm must fail loudly.
  kill "$wpid" 2>/dev/null || true
  wait "$wpid" 2>/dev/null || true
  wait_for_exit "$armpid" "$WAIT_TICKS"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "attached arm did not fail after seed died (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "attached arm did not emit the typed cycle-end failure"
  pass "arm attaches to a live fresh watcher and fails loudly when that cycle has no successor"
}

# The benign direction, which is the ordinary case in a live fleet: on the
# captain's box on 2026-08-09 the cycle ledger held 735 wake-producing cycles
# against 78 attached closes, and every one of those closes was reported with the
# same wording as a genuine lapse. The wake here is produced by the real watcher
# through the real registered-check path and is asserted to arrive in the durable
# queue, so what this pins is an actual fm_wake_append, not a counter the test
# poked. The check fires only once the trigger file appears, so the arm is
# attached and following the cycle before the wake lands rather than racing it.
test_arm_reports_a_delivered_wake_as_a_completed_cycle() {
  local dir state fakebin out armout drain_out check_file wpid armpid status i
  dir=$(make_case arm-cycle-complete)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  drain_out="$dir/drain.out"
  check_file="$state/task.check.sh"
  mark_pr_check_migration_complete "$state"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
[ -e "${FM_STATE_OVERRIDE:-/nonexistent}/wake-now" ] || exit 0
printf 'merged: https://example.test/pr/9\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register the delivered-wake check"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wpid=$!
  i=0
  while [ "$i" -lt 100 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] && [ -e "$state/.last-watcher-beat" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "seed watcher did not take the lock"
  [ -e "$state/.last-watcher-beat" ] || fail "test setup: seed watcher took the lock but published no beacon to attach to"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  i=0
  while [ "$i" -lt 100 ]; do
    grep -qF "watcher: attached pid=$wpid" "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$wpid" "$armout" || fail "arm did not attach to the seed watcher: $(cat "$armout")"
  # Release the wake. The seed watcher queues it, prints the reason to its OWN
  # stdout - the arm that owns it is the one that gets that line - and exits. This
  # attached arm sees only that the cycle ended, which is precisely the input it
  # used to call a failure.
  touch "$state/wake-now"
  wait_for_exit "$wpid" 100
  grep -qF 'check: ' "$out" || fail "seed watcher did not produce the check wake: $(cat "$out")"
  wait_for_exit "$armpid" 100
  status=$?
  [ "$status" -eq 0 ] || fail "arm exited $status for a cycle that delivered a wake: $(cat "$armout")"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm reported FAILED for a cycle that delivered a wake: $(cat "$armout")"
  grep -qF 'watcher: cycle-complete' "$armout" || fail "arm did not name the completed cycle: $(cat "$armout")"
  grep -q 'outcome=wake-delivered' "$state/.watch-cycle-exits.log" \
    || fail "completed cycle was not classified in the lifecycle ledger"
  # The reported line claims a wake was delivered, so prove the claim: it has to
  # be in the durable queue for whoever drains it, or "complete" is a lie that
  # loses a wake instead of a failure that annoys.
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after the completed cycle failed"
  grep -F 'merged: https://example.test/pr/9' "$drain_out" >/dev/null \
    || fail "arm called the cycle complete but its wake never reached the durable queue"
  pass "arm reports a cycle that delivered a wake as complete rather than as a failure"
}

# The direction that actually matters. A fix verified only on the benign path
# above would have verified nothing: this is the state that went unnoticed three
# times on 2026-08-05, when the beacon was 1662s, 356s and 362s stale against the
# 300s grace and each one needed a manual restart. The beacon is backdated rather
# than waited out so the PRODUCTION grace is what is under test, not a threshold
# lowered for the test's convenience.
test_arm_reports_a_stale_beacon_as_a_supervision_lapse() {
  local dir state fakebin out armout wpid armpid status i
  dir=$(make_case arm-lapse)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  mark_pr_check_migration_complete "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wpid=$!
  i=0
  while [ "$i" -lt 100 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] && [ -e "$state/.last-watcher-beat" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "seed watcher did not take the lock"
  [ -e "$state/.last-watcher-beat" ] || fail "test setup: seed watcher took the lock but published no beacon to attach to"
  # A five-second successor window, so backdating the beacon after the watcher is
  # confirmed dead lands well inside it. If that ordering ever lost anyway, the
  # arm would emit the benign-close wording and the assertions below would fail:
  # the race can cost a run, it can never green a lapse that went unreported.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=5 "$WATCH_ARM" > "$armout" &
  armpid=$!
  i=0
  while [ "$i" -lt 100 ]; do
    grep -qF "watcher: attached pid=$wpid" "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$wpid" "$armout" || fail "arm did not attach to the seed watcher: $(cat "$armout")"
  # Supervision dies and nothing replaces it. Kill first, confirm the exit, and
  # only then backdate: a watcher still alive would touch the beacon again.
  kill "$wpid" 2>/dev/null || true
  wait_for_exit "$wpid" 100
  is_live_non_zombie "$wpid" && fail "seed watcher survived the kill, so the beacon could still move"
  touch -t 200001010000 "$state/.last-watcher-beat"
  wait_for_exit "$armpid" 200
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "arm did not fail for a lapsed supervision chain (status $status): $(cat "$armout")"
  grep -qF 'watcher: FAILED - supervision LAPSED' "$armout" || fail "arm did not name the lapse: $(cat "$armout")"
  grep -qF 'the fleet is unsupervised' "$armout" || fail "lapse line did not state the consequence: $(cat "$armout")"
  ! grep -qF 'watcher: cycle-complete' "$armout" || fail "arm called a lapsed chain a completed cycle: $(cat "$armout")"
  ! grep -qF 'cycle ended without an actionable reason' "$armout" \
    || fail "a lapse was still reported with the wording a benign close uses: $(cat "$armout")"
  grep -q 'outcome=lapsed' "$state/.watch-cycle-exits.log" \
    || fail "the lapse was not classified in the lifecycle ledger"
  pass "arm reports a stale beacon with no live watcher as a supervision lapse"
}

# The other half of a lapse: no live watcher and no beacon at all. fm_path_age
# answers a missing path with a 999999 sentinel, which is a correct answer to "is
# this past the grace" and a nonsense one to "how old is it", so the report must
# not pass that number off as an age. An 11-day-old beacon in a home minutes old
# reads as a broken clock, and a supervision report nobody believes is as useless
# as one that never fires.
test_arm_reports_a_missing_beacon_without_a_sentinel_age() {
  local dir state fakebin out armout wpid armpid status i
  dir=$(make_case arm-lapse-no-beacon)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  mark_pr_check_migration_complete "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wpid=$!
  i=0
  while [ "$i" -lt 100 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] && [ -e "$state/.last-watcher-beat" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "seed watcher did not take the lock"
  [ -e "$state/.last-watcher-beat" ] || fail "test setup: seed watcher took the lock but published no beacon to attach to"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=5 "$WATCH_ARM" > "$armout" &
  armpid=$!
  i=0
  while [ "$i" -lt 100 ]; do
    grep -qF "watcher: attached pid=$wpid" "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$wpid" "$armout" || fail "arm did not attach to the seed watcher: $(cat "$armout")"
  kill "$wpid" 2>/dev/null || true
  wait_for_exit "$wpid" 100
  is_live_non_zombie "$wpid" && fail "seed watcher survived the kill, so it could republish a beacon"
  rm -f "$state/.last-watcher-beat"
  wait_for_exit "$armpid" 200
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "arm did not fail with no watcher and no beacon (status $status): $(cat "$armout")"
  grep -qF 'watcher: FAILED - supervision LAPSED' "$armout" || fail "arm did not name the lapse: $(cat "$armout")"
  grep -qF 'no liveness beacon at all' "$armout" || fail "arm did not say the beacon is missing: $(cat "$armout")"
  ! grep -q '999999' "$armout" || fail "arm printed fm_path_age's missing-path sentinel as though it were an age: $(cat "$armout")"
  pass "arm reports a missing beacon as a lapse without printing the missing-path sentinel as an age"
}

test_attached_arm_signal_is_recorded_in_cycle_ledger() {
  local dir state fakebin out armout wpid armpid status
  dir=$(make_case attached-arm-signal-ledger)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wpid=$!
  wait_for seed_watcher_ready "$state" "$wpid" || true
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "seed watcher did not take the lock"
  [ -e "$state/.last-watcher-beat" ] \
    || fail "test setup: the seed watcher took the lock but never published a beacon to attach to"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_ATTACH" "$WATCH_ARM" > "$armout" &
  armpid=$!
  wait_for have_line "$armout" "watcher: attached pid=$wpid" || true
  grep -qF "watcher: attached pid=$wpid" "$armout" || fail "arm did not report attach before signal"
  kill -TERM "$armpid" 2>/dev/null || fail "could not signal the attached arm"
  wait_for_exit "$armpid" "$WAIT_TICKS"
  status=$?
  [ "$status" -eq 143 ] || fail "attached arm did not exit with TERM status (got $status)"
  grep -q "arm_pid=$armpid.*watcher_pid=$wpid.*origin=attached.*exit_code=143.*signal=TERM.*reason=arm-interrupted" "$state/.watch-cycle-exits.log" \
    || fail "attached arm signal was not recorded in the lifecycle ledger"
  is_live_non_zombie "$wpid" || fail "signaling an attached arm terminated the peer watcher"
  kill "$wpid" 2>/dev/null || true
  wait "$wpid" 2>/dev/null || true
  pass "attached arm signals record a classified lifecycle entry"
}

test_arm_starts_and_self_heals() {
  # Arming with no confirmable watcher must FORK one and confirm it live + fresh
  # before reporting 'started' - whether the lock is empty (clean start) or held
  # by a dead pid with a fresh-looking leftover beacon (self-heal). It must never
  # report 'healthy' off a dead pid. One row per pre-state, one assertion block.
  local row dir state fakebin armout armpid lock_pid dead_pid
  for row in clean dead-pid; do
    dir=$(make_case "arm-$row")
    state="$dir/state"
    fakebin="$dir/fakebin"
    armout="$dir/arm.out"
    dead_pid=
    if [ "$row" = dead-pid ]; then
      dead_pid=999999
      while kill -0 "$dead_pid" 2>/dev/null; do dead_pid=$((dead_pid + 1)); done
      mkdir "$state/.watch.lock"
      printf '%s\n' "$dead_pid" > "$state/.watch.lock/pid"
      printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
      printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
      printf '%s\n' "dead watcher identity" > "$state/.watch.lock/pid-identity"
      touch "$state/.last-watcher-beat"
    fi
    PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" "$WATCH_ARM" > "$armout" &
    armpid=$!
    wait_for have_line "$armout" 'watcher: started pid=' || true
    grep -qF 'watcher: started pid=' "$armout" || fail "arm ($row) did not report a started watcher"
    ! grep -qE 'watcher: (healthy|attached)' "$armout" || fail "arm ($row) wrongly reported attached/healthy instead of starting a fresh watcher"
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    # The 'started' line prints only after the fresh watcher passed (live pid +
    # fresh beacon), so it doubles as proof the beacon was confirmed fresh.
    grep -F "watcher: started pid=$lock_pid (beacon fresh)" "$armout" >/dev/null \
      || fail "arm ($row) started line did not name the confirmed live watcher (lock '$lock_pid')"
    kill -0 "$lock_pid" 2>/dev/null || fail "arm ($row) confirmed-started watcher is not actually alive"
    [ -z "$dead_pid" ] || [ "$lock_pid" != "$dead_pid" ] || fail "arm ($row) did not replace the dead-pid lock with a live watcher"
    kill "$armpid" "$lock_pid" 2>/dev/null || true
    wait "$armpid" 2>/dev/null || true
  done
  pass "arm starts+confirms a fresh watcher on a clean lock and self-heals a dead-pid lock (never healthy off a dead pid)"
}

# HUP is the one interrupt that still reaps this arm's OWN child after
# confirmation, so this base assertion is preserved verbatim. TERM and INT are
# the harness stopping the task and now leave the watcher running; HUP means the
# session that owned this arm is gone, and a detached watcher in its own session
# would never receive that hangup itself, so nothing would follow it. The ledger
# evidence for that split is in bin/fm-watch-arm.sh's handle_arm_signal.
test_arm_hup_cleans_child_and_temp_output() {
  local dir state fakebin armout armpid lock_pid status
  dir=$(make_case arm-hup-cleanup)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" "$WATCH_ARM" > "$armout" &
  armpid=$!
  wait_for have_line "$armout" 'watcher: started pid=' || true
  grep -qF 'watcher: started pid=' "$armout" || fail "arm did not start before HUP cleanup check"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  kill -HUP "$armpid" 2>/dev/null || fail "could not send HUP to arm"
  wait_for_exit "$armpid" "$WAIT_TICKS"
  status=$?
  [ "$status" -eq 129 ] || fail "arm did not exit with HUP status (got $status)"
  wait_for pid_gone "$lock_pid" || true
  ! is_live_non_zombie "$lock_pid" || fail "HUP cleanup left watcher child running"
  ! ls "$state"/.watch-arm-output.* >/dev/null 2>&1 || fail "HUP cleanup left temp output behind"
  pass "arm cleans child watcher and temp output on HUP"
}

# --- the harness kills the arm task ------------------------------------------
#
# Claude Code's low-memory protection stopped this exact background task at least
# NINE times in the night of 2026-09-07/08, and each kill took the watcher with it
# because the watcher was an ordinary child in the arm's process group. These
# three cases pin the fix end to end: the watcher survives a group kill, the next
# arm attaches to it instead of starting a rival, and a genuinely dead watcher
# still gets a fresh start.
#
# The arm is launched through setsid HERE so it is its own process-group leader
# and the group kill below reproduces the harness's kill without signalling this
# test's own group. That is also what makes the assertion mean something: without
# the arm's detach, a group kill reaches the watcher, so surviving one is proof of
# the detach rather than merely proof that a trap was removed.
# Sets ARM_IN_OWN_GROUP_PID rather than echoing it: a command substitution would
# run the launch in a SUBSHELL, leaving the arm parented to a shell that exits
# immediately, out of this file's job table and beyond `wait`.
ARM_IN_OWN_GROUP_PID=
arm_in_own_group() {  # <dir> <state> <fakebin> <armout>
  local dir=$1 state=$2 fakebin=$3 armout=$4
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" setsid "$WATCH_ARM" > "$armout" &
  ARM_IN_OWN_GROUP_PID=$!
}

beacon_newer_than() {  # <state> <mtime>
  local now
  now=$(stat -c %Y "$1/.last-watcher-beat" 2>/dev/null || stat -f %m "$1/.last-watcher-beat" 2>/dev/null || true)
  [ -n "$now" ] && [ "$now" -gt "$2" ]
}

test_group_killed_arm_leaves_the_watcher_alive() {
  local row dir state fakebin armout armpid lock_pid pgid beat_before
  for row in TERM KILL; do
    dir=$(make_case "arm-group-kill-$row")
    state="$dir/state"
    fakebin="$dir/fakebin"
    armout="$dir/arm.out"
    arm_in_own_group "$dir" "$state" "$fakebin" "$armout"
    armpid=$ARM_IN_OWN_GROUP_PID
    wait_for have_line "$armout" 'watcher: started pid=' || true
    grep -qF 'watcher: started pid=' "$armout" || fail "arm ($row) did not start a watcher to kill it out from under"
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    kill -0 "$lock_pid" 2>/dev/null || fail "test setup ($row): the started watcher is not alive"
    # The group kill is only a faithful reproduction if the arm really is its own
    # group leader; if setsid forked, signalling this pgid would hit the wrong
    # processes, so that is a named setup failure rather than a silent pass.
    pgid=$(ps -o pgid= -p "$armpid" 2>/dev/null | tr -d '[:space:]')
    [ "$pgid" = "$armpid" ] \
      || fail "test setup ($row): arm $armpid is not its own process-group leader (pgid '$pgid')"
    [ "$(ps -o pgid= -p "$lock_pid" 2>/dev/null | tr -d '[:space:]')" != "$pgid" ] \
      || fail "arm ($row) left the watcher in its own process group; a group kill will still reach it"
    beat_before=$(stat -c %Y "$state/.last-watcher-beat" 2>/dev/null || stat -f %m "$state/.last-watcher-beat" 2>/dev/null || true)
    [ -n "$beat_before" ] || fail "test setup ($row): the started watcher published no beacon to compare against"
    kill -"$row" -"$pgid" 2>/dev/null || fail "could not signal the arm's process group ($row)"
    wait_for_exit "$armpid" "$WAIT_TICKS"
    is_live_non_zombie "$lock_pid" || fail "a $row group kill of the arm task also killed the watcher"
    # Alive is not enough: the watcher has to still be CYCLING, so wait for the
    # beacon it publishes every poll to move past the one taken before the kill.
    wait_for beacon_newer_than "$state" "$beat_before" \
      || fail "the watcher survived the $row group kill but stopped beating"
    kill "$lock_pid" 2>/dev/null || true
    wait_for pid_gone "$lock_pid" || true
  done
  pass "a group kill of the arm task leaves the detached watcher alive and still beating"
}

test_arm_attaches_to_a_watcher_that_outlived_its_arm() {
  local dir state fakebin armout armout2 armpid armpid2 lock_pid pgid
  dir=$(make_case arm-reattach-after-kill)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  armout2="$dir/arm2.out"
  arm_in_own_group "$dir" "$state" "$fakebin" "$armout"
  armpid=$ARM_IN_OWN_GROUP_PID
  wait_for have_line "$armout" 'watcher: started pid=' || true
  grep -qF 'watcher: started pid=' "$armout" || fail "first arm did not start a watcher"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  pgid=$(ps -o pgid= -p "$armpid" 2>/dev/null | tr -d '[:space:]')
  [ "$pgid" = "$armpid" ] || fail "test setup: arm $armpid is not its own process-group leader (pgid '$pgid')"
  kill -KILL -"$pgid" 2>/dev/null || fail "could not kill the first arm's process group"
  wait_for_exit "$armpid" "$WAIT_TICKS"
  is_live_non_zombie "$lock_pid" || fail "test setup: the watcher did not survive its arm, so there is nothing to re-attach to"
  # The re-arm must recognise the survivor through the ordinary singleton path -
  # live pid, identity match, fresh beacon - and follow it rather than start a
  # rival. ARM_CONFIRM_ATTACH is safe here because the peer is verified healthy
  # above, so the attach lands on the arm's first confirmation poll.
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_ATTACH" "$WATCH_ARM" > "$armout2" &
  armpid2=$!
  wait_for have_line "$armout2" "watcher: attached pid=$lock_pid" || true
  grep -qF "watcher: attached pid=$lock_pid" "$armout2" \
    || fail "re-arm did not attach to the watcher that outlived its arm: $(cat "$armout2")"
  ! grep -qF 'watcher: started' "$armout2" || fail "re-arm started a second watcher behind the survivor"
  ! grep -qF 'watcher: FAILED' "$armout2" || fail "re-arm reported FAILED for a healthy surviving watcher"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$lock_pid" ] || fail "re-arm disturbed the survivor's lock"
  kill "$armpid2" 2>/dev/null || true
  wait_for_exit "$armpid2" "$WAIT_TICKS"
  kill "$lock_pid" 2>/dev/null || true
  wait_for pid_gone "$lock_pid" || true
  pass "a re-arm attaches to the watcher that outlived its killed arm instead of starting a second one"
}

test_arm_starts_fresh_when_the_surviving_watcher_is_genuinely_dead() {
  local dir state fakebin armout armout2 armpid lock_pid pgid new_pid
  dir=$(make_case arm-restart-after-dead-survivor)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  armout2="$dir/arm2.out"
  arm_in_own_group "$dir" "$state" "$fakebin" "$armout"
  armpid=$ARM_IN_OWN_GROUP_PID
  wait_for have_line "$armout" 'watcher: started pid=' || true
  grep -qF 'watcher: started pid=' "$armout" || fail "first arm did not start a watcher"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  pgid=$(ps -o pgid= -p "$armpid" 2>/dev/null | tr -d '[:space:]')
  [ "$pgid" = "$armpid" ] || fail "test setup: arm $armpid is not its own process-group leader (pgid '$pgid')"
  kill -KILL -"$pgid" 2>/dev/null || fail "could not kill the first arm's process group"
  wait_for_exit "$armpid" "$WAIT_TICKS"
  # Now kill the survivor the same hard way, so its EXIT trap never releases the
  # lock: the lock still names it and the beacon it left behind is backdated past
  # the grace. That is the state a truly dead watcher leaves, and it must not be
  # mistaken for something to attach to.
  kill -KILL "$lock_pid" 2>/dev/null || true
  wait_for pid_gone "$lock_pid" || fail "test setup: the survivor did not die"
  touch -t 200001010000 "$state/.last-watcher-beat"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" "$WATCH_ARM" > "$armout2" &
  armpid=$!
  wait_for have_line "$armout2" 'watcher: started pid=' || true
  grep -qF 'watcher: started pid=' "$armout2" || fail "arm did not start a fresh watcher over a dead one: $(cat "$armout2")"
  ! grep -qF 'watcher: attached' "$armout2" || fail "arm attached to a dead watcher with a lapsed beacon"
  new_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  [ "$new_pid" != "$lock_pid" ] || fail "arm did not replace the dead watcher's lock"
  is_live_non_zombie "$new_pid" || fail "arm reported started for a watcher that is not alive"
  kill "$armpid" "$new_pid" 2>/dev/null || true
  wait_for_exit "$armpid" "$WAIT_TICKS"
  wait_for pid_gone "$new_pid" || true
  pass "a dead watcher with a lapsed beacon still gets a fresh start, never an attach"
}

test_arm_propagates_immediate_wake_before_confirmation() {
  local dir state fakebin armout drain_out check_file rc
  dir=$(make_case arm-immediate-wake)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  drain_out="$dir/drain.out"
  check_file="$state/task.check.sh"
  printf '%s\n' fm-pr-check-migration-scan-v1 > "$state/.pr-check-migration-scan-v1"
  printf '%s\n' fm-pr-check-migration-v1 > "$state/.pr-check-migration-v1"
  chmod 0600 "$state/.pr-check-migration-scan-v1" "$state/.pr-check-migration-v1"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'merged: https://example.test/pr/7\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register immediate-wake custom check"
  rc=0
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=0 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" || rc=$?
  [ "$rc" -eq 0 ] || fail "arm returned non-zero for an immediate wake (status $rc): $(cat "$armout")"
  grep -F "check: $check_file: merged: https://example.test/pr/7" "$armout" >/dev/null || fail "arm did not propagate the immediate check wake"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm printed FAILED after a valid immediate wake"
  # The arm drains on its way out, so the queue record is handed over in ITS OWN
  # output. That is the whole of what removing the drain from the model's hands
  # means: the wake arrives with the record already in it.
  grep "$(printf '\tcheck\t')" "$armout" | grep -F "$check_file" | grep -F 'merged: https://example.test/pr/7' >/dev/null \
    || fail "the arm did not hand over the drained wake record in its own output"
  # And the durable copy, which is what a session that never reads this output
  # still gets. Written before the print, so it cannot be the thing that is lost.
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-pending.sh" --peek \
    | grep -F 'merged: https://example.test/pr/7' >/dev/null \
    || fail "the arm did not record the drained wake for a session that never read its output"
  # Nothing left behind: a model that drained again would get nothing, which is
  # why the protocol stops telling it to.
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after immediate arm wake failed"
  ! grep -q "$(printf '\tcheck\t')" "$drain_out" \
    || fail "a wake the arm had already drained was still sitting in the queue"
  pass "arm propagates an immediate watcher wake before confirmation"
}

test_arm_waits_for_peer_beacon_after_child_stands_down() {
  local dir state fakebin armout peer identity armpid status
  dir=$(make_case arm-peer-startup-race)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mark_pr_check_migration_complete "$state"
  sleep 300 &
  peer=$!
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$peer") || fail "could not identify peer pid"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$peer" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  # This case deliberately makes the peer healthy LATE, so the arm has to still
  # be waiting when the beacon lands. The window it waits in is its own confirm
  # budget, counted from the fork - which means the budget has to cover the
  # child's real startup plus this handshake. At one second it did not, and the
  # arm gave up before the fixture could complete. It is driven explicitly here
  # and sized for a loaded box; the handshake itself is gated on observed output,
  # not on a sleep.
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" FM_ARM_ATTACH_POLL=0.1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  # Synchronize on the owned child declining the live peer lock before making
  # the peer healthy, so the successor handshake is what is being exercised.
  wait_for arm_child_said "$state" "watcher: already running pid $peer" || true
  grep -qF "watcher: already running pid $peer" "$state"/.watch-arm-output.* 2>/dev/null \
    || fail "arm child did not stand down behind the peer watcher"
  is_live_non_zombie "$armpid" \
    || fail "test setup: the arm gave up before the peer could be made healthy, so the handshake was never exercised"
  touch "$state/.last-watcher-beat"
  wait_for have_line "$armout" "watcher: attached pid=$peer" || true
  grep -qF "watcher: attached pid=$peer" "$armout" || fail "arm did not wait for and attach to the peer watcher: $(cat "$armout")"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm falsely reported FAILED during peer startup race"
  is_live_non_zombie "$armpid" || fail "arm exited while the peer was still healthy"
  # After the peer dies without a successor, the attached arm must fail loudly.
  kill "$peer" 2>/dev/null || true
  wait "$peer" 2>/dev/null || true
  wait_for_exit "$armpid" "$WAIT_TICKS"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "attached arm did not fail after peer died (status $status): $(cat "$armout")"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "peer-attached arm did not emit the typed cycle-end failure"
  pass "arm attaches to a peer watcher after child stands down and surfaces a missing successor"
}

test_arm_fails_loud_when_no_fresh_watcher_confirmable() {
  local dir state fakebin armout live armpid status
  dir=$(make_case arm-failed-stale)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mark_pr_check_migration_complete "$state"
  sleep 300 &
  live=$!
  # A live process holds the lock but is NOT a confirmable watcher (no identity),
  # and the beacon is stale. The fresh child cannot steal a LIVE lock, so no
  # watcher can ever be confirmed - the honest answer is FAILED, not healthy.
  mkdir "$state/.watch.lock"
  printf '%s\n' "$live" > "$state/.watch.lock/pid"
  touch -t 200001010000 "$state/.last-watcher-beat"
  # Here the confirmation budget IS the thing under test: no watcher can ever be
  # confirmed, so the arm must spend the budget and then report FAILED. It is
  # driven explicitly and kept short, while the wait for the arm to return is the
  # usual generous observed-exit poll rather than a matching fixed budget.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=3 "$WATCH_ARM" > "$armout" &
  armpid=$!
  wait_for_exit "$armpid" "$WAIT_TICKS"
  status=$?
  [ "$status" -ne 124 ] || fail "arm never returned for an unconfirmable watcher"
  [ "$status" -ne 0 ] || fail "arm exited zero when no fresh watcher could be confirmed"
  grep -F 'watcher: FAILED' "$armout" >/dev/null || fail "arm did not print a typed FAILED line"
  ! grep -qE 'watcher: (healthy|attached)' "$armout" || fail "arm reported attached/healthy off a stale beacon"
  ! grep -qF 'watcher: started' "$armout" || fail "arm falsely reported started"
  is_live_non_zombie "$live" || fail "arm killed the unrelated live lock holder"
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "arm reports FAILED and exits non-zero when no fresh watcher can be confirmed"
}

test_cycle_exit_ledger_links_successor_and_stays_bounded() {
  local dir state fakebin armout check_file first_arm successor_arm successor_pid i size iteration
  local first_bytes steady_bytes cap keep_lines bounded_cycles records
  dir=$(make_case cycle-ledger)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/first-arm.out"
  check_file="$state/task.check.sh"
  mark_pr_check_migration_complete "$state"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'done: synthetic cycle\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register cycle-ledger check"

  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=0 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  first_arm=$!
  wait "$first_arm" || fail "first ledger cycle did not surface its actionable wake"
  grep -q "arm_pid=$first_arm.*reason=actionable-check.*successor=none" "$state/.watch-cycle-exits.log" \
    || fail "first ledger record omitted its actionable classification"

  rm -f "$check_file" "$state/task.check-trust"
  armout="$dir/successor-arm.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WATCH_PREDECESSOR_ARM_PID="$first_arm" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" "$WATCH_ARM" > "$armout" &
  successor_arm=$!
  wait_for have_line "$armout" 'watcher: started pid=' || true
  successor_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$successor_pid" "$armout" || fail "successor ledger cycle did not start"
  grep -q "arm_pid=$first_arm.*successor=started:$successor_pid" "$state/.watch-cycle-exits.log" \
    || fail "predecessor ledger record was not linked to its verified successor"
  kill -HUP "$successor_arm" 2>/dev/null || true
  wait "$successor_arm" 2>/dev/null || true

  # Cross a deliberately small cap. The cap is applied by the arm layer itself:
  # it keeps the last FM_WATCH_CYCLE_LOG_KEEP_LINES records, cuts that to
  # FM_WATCH_CYCLE_LOG_MAX_BYTES, and then drops the record the byte cut
  # truncated. Both properties have to stay observable, so the cap is DERIVED
  # from this run's own record sizes rather than hardcoded: record width carries
  # the absolute worktree path and live pid widths, so a fixed literal drifts
  # between checkouts and silently stops forcing a cut.
  #
  # Two records exist now: the linked actionable record and the successor's.
  # One more cycle makes three, and the cap is placed midway between "two
  # records fit" and "three records fit", so the trim keeps three lines, the
  # byte cut lands inside the oldest, and exactly two complete records survive.
  # That is the minimum work that leaves the assertion non-vacuous: fewer
  # surviving records and "only complete records survive" would prove nothing.
  first_bytes=$(sed -n '1p' "$state/.watch-cycle-exits.log" | wc -c | tr -d '[:space:]')
  steady_bytes=$(sed -n '2p' "$state/.watch-cycle-exits.log" | wc -c | tr -d '[:space:]')
  [ "${first_bytes:-0}" -gt 1 ] && [ "${steady_bytes:-0}" -gt 1 ] \
    || fail "could not measure ledger record widths to derive a cap ($first_bytes/$steady_bytes)"
  cap=$((first_bytes / 2 + steady_bytes * 2))
  keep_lines=3
  bounded_cycles=1
  iteration=0
  while [ "$iteration" -lt "$bounded_cycles" ]; do
    armout="$dir/bounded-$iteration.out"
    PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WATCH_CYCLE_LOG_MAX_BYTES="$cap" FM_WATCH_CYCLE_LOG_KEEP_LINES="$keep_lines" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" "$WATCH_ARM" > "$armout" &
    successor_arm=$!
    wait_for have_line "$armout" 'watcher: started pid=' || true
    grep -qF 'watcher: started pid=' "$armout" || fail "bounded ledger cycle $iteration did not start"
    kill -HUP "$successor_arm" 2>/dev/null || true
    wait "$successor_arm" 2>/dev/null || true
    iteration=$((iteration + 1))
  done
  size=$(wc -c < "$state/.watch-cycle-exits.log" | tr -d '[:space:]')
  [ "$size" -le "$cap" ] || fail "cycle ledger exceeded its configured cap ($size bytes > $cap)"
  ! grep -v '^arm_pid=.*watcher_pid=.*started_at=.*ended_at=.*exit_code=.*signal=.*reason=.*beacon_age=.*lock_before=.*lock_after=.*successor=' "$state/.watch-cycle-exits.log" | grep . >/dev/null \
    || fail "bounded lifecycle ledger contains a partial or malformed record"
  # Anti-vacuity pins. The trim kept $keep_lines records and the byte cut
  # truncated the oldest of them, so exactly $keep_lines-1 COMPLETE records must
  # remain: any fewer and "only complete records survive" is asserted over a set
  # too small to mean anything, any more and the byte cut never truncated a
  # record so the exclusion path was never exercised at all.
  records=$(grep -c '^arm_pid=' "$state/.watch-cycle-exits.log" 2>/dev/null || true)
  [ "${records:-0}" -eq $((keep_lines - 1)) ] \
    || fail "expected exactly $((keep_lines - 1)) complete ledger records after trimming, got $records"
  ! grep -qE "^arm_pid=${first_arm}[[:space:]]" "$state/.watch-cycle-exits.log" \
    || fail "cap did not evict the oldest ledger record, so nothing was actually trimmed"
  pass "cycle-exit ledger links a verified successor and remains size-capped"
}

test_stopped_watcher_is_live_but_stale_then_exit_is_classified() {
  local dir state fakebin armout armpid watcher_pid status
  dir=$(make_case stopped-watcher)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mark_pr_check_migration_complete "$state"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" "$WATCH_ARM" > "$armout" &
  armpid=$!
  wait_for have_line "$armout" 'watcher: started pid=' || true
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$watcher_pid" "$armout" || fail "load counterfactual watcher did not start"

  kill -STOP "$watcher_pid" 2>/dev/null || fail "could not SIGSTOP watcher"
  touch -t 200001010000 "$state/.last-watcher-beat"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_alive "$2"' _ "$LIB" "$watcher_pid" \
    || fail "SIGSTOP watcher was not classified as a live pid"
  if FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_watcher_healthy "$2" "$3" 300 "$4"' _ "$LIB" "$state" "$WATCH" "$dir"; then
    fail "SIGSTOP watcher with a stale beacon was classified healthy"
  fi

  kill -CONT "$watcher_pid" 2>/dev/null || true
  kill -TERM "$watcher_pid" 2>/dev/null || true
  wait_for_exit "$armpid" "$WAIT_TICKS"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "terminated stopped-watcher cycle did not surface nonzero (status $status)"
  grep -Eq 'reason=(nonzero-exit|signal-exit)' "$state/.watch-cycle-exits.log" \
    || fail "terminated watcher exit was not classified in the lifecycle ledger"
  pass "SIGSTOP distinguishes live PID from stale beacon and termination records the exit class"
}

test_pid_identity_is_locale_invariant() {
  # The watcher records its process identity under one locale; arm/guard/turn-end
  # re-read it under the machine's ambient locale. ps's lstart date format follows
  # LC_TIME, so an unpinned read on a non-C locale (e.g. ko_KR) would differ only
  # in the date portion and reject a genuinely live watcher. The pin lives in
  # fm_pid_identity_lstart, which on Linux is only reached when /proc/<pid>/stat is
  # unreadable - so the /proc reader is stubbed to fail here, exactly as in
  # test_pid_identity_falls_back_without_proc_stat, or fm_pid_identity would never
  # call ps and every sample would be the locale-independent proc form, making the
  # assertions vacuous. With the fallback forced, the output must be byte-identical
  # regardless of the caller's exported LC_ALL/LC_TIME. That invariant holds on any
  # host because the pin is internal, so this stays deterministic on CI even where
  # an alternate locale like ko_KR.UTF-8 is not installed (the equality then holds
  # trivially).
  local live baseline via_lc_all via_lc_time force_lstart
  # shellcheck disable=SC2016 # Inner-shell script body for 'bash -c'; $1/$2 must stay unexpanded here.
  force_lstart='
    . "$1"
    fm_pid_start_ticks() { return 1; }
    fm_pid_identity "$2"
  '
  sleep 300 &
  live=$!
  baseline=$(LC_ALL=C bash -c "$force_lstart" _ "$LIB" "$live" 2>/dev/null)
  via_lc_all=$(LC_ALL=ko_KR.UTF-8 bash -c "$force_lstart" _ "$LIB" "$live" 2>/dev/null)
  via_lc_time=$(LC_TIME=ko_KR.UTF-8 bash -c "unset LC_ALL; $force_lstart" _ "$LIB" "$live" 2>/dev/null)
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  [ -n "$baseline" ] || fail "fm_pid_identity produced no baseline identity under LC_ALL=C"
  case "$baseline" in
    proc-starttime:*) fail "fm_pid_identity took the /proc path despite the stubbed reader, so the LC_ALL=C pin was never exercised" ;;
  esac
  [ "$via_lc_all" = "$baseline" ] || fail "fm_pid_identity varied with exported LC_ALL (got '$via_lc_all', want '$baseline')"
  [ "$via_lc_time" = "$baseline" ] || fail "fm_pid_identity varied with exported LC_TIME (got '$via_lc_time', want '$baseline')"
  pass "fm_pid_identity is locale-invariant across LC_ALL/LC_TIME"
}

test_pid_identity_is_stable_across_repeated_reads() {
  # The WSL2 regression. ps computes lstart as boot time plus the process's start
  # ticks; WSL2 continually re-syncs its boot-time estimate against the Windows
  # host clock, so the SAME live pid yielded a DIFFERENT lstart string seconds
  # apart and every identity check rejected a healthy watcher as dead. The kernel
  # start-tick counter cannot move for a live process, so repeated reads of one
  # live pid must be byte-identical on every host.
  #
  # The sleep below is deliberately NOT a wait for anything and must not be
  # converted into one: elapsed wall-clock time between samples is the very thing
  # the drift regression needs, because the host's boot-time estimate is what
  # moves. Nothing here is gated on a budget - every sample is taken and then
  # compared - so load cannot turn this into a false failure.
  local live i seen count
  sleep 300 &
  live=$!
  seen="$TMP_ROOT/identity-samples"
  : > "$seen"
  for i in 1 2 3 4 5 6; do
    bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" >> "$seen" 2>/dev/null
    sleep 1
  done
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  count=$(sort -u "$seen" | wc -l | tr -d ' ')
  [ "$(wc -l < "$seen" | tr -d ' ')" -eq 6 ] || fail "fm_pid_identity did not produce an identity on every read"
  [ "$count" -eq 1 ] || fail "fm_pid_identity drifted for one live pid across 6 reads ($count distinct values: $(sort -u "$seen" | tr '\n' '|'))"
  pass "fm_pid_identity is stable across repeated reads of one live pid"
}

test_pid_identity_parses_odd_proc_stat_comm() {
  # /proc/<pid>/stat field 2 (comm) is parenthesized and may itself contain
  # spaces or parentheses, which shifts every positional field, so a naive
  # awk '{print $22}' reads the wrong number. These synthetic lines pin the
  # split-on-last-')' parse against exactly that. Each line carries fields 3..52
  # after the comm, with field 22 (the 20th of those) set to 4242.
  local tail_fields got comm
  tail_fields="S 1 1 1 0 -1 4194560 100 0 0 0 5 6 0 0 20 0 1 0 4242"
  tail_fields="$tail_fields 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0"
  for comm in 'sleep' 'we ird' 'pa)ren' 'od) d (one'; do
    got=$(bash -c '. "$1"; fm_pid_parse_start_ticks "$2"' _ "$LIB" "77 ($comm) $tail_fields") \
      || fail "fm_pid_parse_start_ticks failed on comm '$comm'"
    [ "$got" = 4242 ] || fail "fm_pid_parse_start_ticks read '$got' for comm '$comm', want 4242"
  done
  bash -c '. "$1"; fm_pid_parse_start_ticks "$2"' _ "$LIB" "77 (sleep) S 1 1" >/dev/null 2>&1 \
    && fail "fm_pid_parse_start_ticks accepted a truncated stat line"
  bash -c '. "$1"; fm_pid_parse_start_ticks "$2"' _ "$LIB" "77 sleep $tail_fields" >/dev/null 2>&1 \
    && fail "fm_pid_parse_start_ticks accepted a stat line with no comm parenthesis"
  bash -c '. "$1"; fm_pid_parse_start_ticks "$2"' _ "$LIB" "" >/dev/null 2>&1 \
    && fail "fm_pid_parse_start_ticks accepted an empty stat line"
  pass "fm_pid_parse_start_ticks handles comm containing spaces and parentheses"
}

test_pid_identity_parses_real_process_with_odd_comm() {
  # The synthetic parse above, against a genuine kernel-written stat line: comm is
  # the executable's basename, so a copy named 'a b)c' reproduces both hazards at
  # once. Skipped off Linux, where there is no /proc for the parse to run against.
  # The copy is bash, not sleep: on a multi-call coreutils (uutils, the default
  # from Ubuntu 26.04, GitHub's ubuntu-latest since 2026-11) sleep dispatches on
  # its own name and a copy named 'a b)c' exits at once with "unknown program".
  # The builtin read blocks on a FIFO held open read-write, so the shell never
  # forks or execs and its comm stays 'a b)c' for the whole read.
  local dir odd live identity ticks
  if [ ! -r /proc/self/stat ]; then
    pass "real-process odd-comm parse skipped: host has no /proc/<pid>/stat"
    return
  fi
  dir=$(make_case odd-comm)
  odd="$dir/a b)c"
  cp "$(command -v bash)" "$odd" || fail "could not stage an odd-comm executable"
  mkfifo "$dir/hold" || fail "could not stage the odd-comm FIFO"
  "$odd" -c 'read -rt 300' <> "$dir/hold" &
  live=$!
  # The kernel names the process only once the exec completes.
  for _ in $(seq 1 50); do
    [ "$(cat "/proc/$live/comm" 2>/dev/null)" = 'a b)c' ] && break
    sleep 0.1
  done
  identity=$(bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  ticks=$(bash -c '. "$1"; fm_pid_start_ticks "$2"' _ "$LIB" "$live" 2>/dev/null)
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  [ -n "$ticks" ] || fail "fm_pid_start_ticks read nothing for a process whose comm holds a space and a paren"
  case "$ticks" in ''|*[!0-9]*) fail "fm_pid_start_ticks returned a non-numeric value '$ticks'" ;; esac
  [ "$identity" = "proc-starttime:$ticks $odd -c read -rt 300" ] || fail "fm_pid_identity built '$identity', want 'proc-starttime:$ticks $odd -c read -rt 300'"
  pass "fm_pid_identity parses a real process whose comm holds a space and a paren"
}

test_pid_identity_falls_back_without_proc_stat() {
  # macOS has no /proc, so the lstart form stays the fallback there. Simulate an
  # unreadable /proc/<pid>/stat by making the reader fail, and require the result
  # to be the legacy form rather than an error.
  local live identity legacy
  sleep 300 &
  live=$!
  identity=$(bash -c '
    . "$1"
    fm_pid_start_ticks() { return 1; }
    fm_pid_identity "$2"
  ' _ "$LIB" "$live" 2>/dev/null)
  legacy=$(bash -c '. "$1"; fm_pid_identity_lstart "$2"' _ "$LIB" "$live" 2>/dev/null)
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  [ -n "$identity" ] || fail "fm_pid_identity produced nothing when /proc/<pid>/stat is unreadable"
  case "$identity" in
    proc-starttime:*) fail "fm_pid_identity used the /proc format when /proc/<pid>/stat is unreadable" ;;
  esac
  [ "$identity" = "$legacy" ] || fail "fallback identity '$identity' is not the lstart form '$legacy'"
  pass "fm_pid_identity falls back to the lstart form when /proc/<pid>/stat is unreadable"
}

test_pid_identity_matches_legacy_record() {
  # A lock written before the format change holds an lstart-format identity, so a
  # bare string equality would declare a genuinely live watcher dead exactly once.
  # fm_pid_identity_matches re-derives the legacy form and compares it exactly.
  # fm_pid_identity_lstart is stubbed so the assertion cannot itself be defeated by
  # the WSL2 clock drift this whole change exists to survive.
  local live legacy verdict
  legacy='Thu Jul 30 10:00:00 2026 sleep 300'
  sleep 300 &
  live=$!
  verdict=$(bash -c '
    . "$1"
    fm_test_stub_lstart=$3
    fm_pid_identity_lstart() { printf "%s\n" "$fm_test_stub_lstart"; }
    if fm_pid_identity_matches "$2" "$3"; then echo MATCH; else echo NOMATCH; fi
  ' _ "$LIB" "$live" "$legacy")
  [ "$verdict" = MATCH ] || fail "fm_pid_identity_matches rejected a live pid on a legacy-format record"
  verdict=$(bash -c '
    . "$1"
    fm_pid_identity_lstart() { printf "%s\n" "Thu Jul 30 09:00:00 2026 some other process"; }
    if fm_pid_identity_matches "$2" "$3"; then echo MATCH; else echo NOMATCH; fi
  ' _ "$LIB" "$live" "$legacy")
  [ "$verdict" = NOMATCH ] || fail "fm_pid_identity_matches accepted a legacy record that does not describe this pid"
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "fm_pid_identity_matches accepts a live pid's legacy record and rejects a foreign one"
}

test_pid_identity_matches_rejects_dead_and_other_processes() {
  # The safety property: the drift fix must not make the check more permissive. A
  # dead pid, a pid now running a different process, and a same-command record
  # carrying a different start time must all still be rejected.
  local live other identity forged dead_pid
  sleep 300 &
  live=$!
  sleep 301 &
  other=$!
  identity=$(bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  [ -n "$identity" ] || fail "could not identify the live pid"
  bash -c '. "$1"; fm_pid_identity_matches "$2" "$3"' _ "$LIB" "$live" "$identity" \
    || fail "fm_pid_identity_matches rejected a pid against its own identity"
  bash -c '. "$1"; fm_pid_identity_matches "$2" "$3"' _ "$LIB" "$other" "$identity" \
    && fail "fm_pid_identity_matches accepted a different process at a recycled pid"
  # Same command, different start marker: the start time alone must reject it.
  case "$identity" in
    proc-starttime:*) forged="proc-starttime:1 ${identity#proc-starttime:* }" ;;
    *) forged="Thu Jan 1 00:00:00 2001 ${identity#* 20[0-9][0-9] }" ;;
  esac
  bash -c '. "$1"; fm_pid_identity_matches "$2" "$3"' _ "$LIB" "$live" "$forged" \
    && fail "fm_pid_identity_matches accepted a record whose start marker differs"
  bash -c '. "$1"; fm_pid_identity_matches "$2" ""' _ "$LIB" "$live" \
    && fail "fm_pid_identity_matches accepted an empty recorded identity"
  kill "$live" "$other" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  wait "$other" 2>/dev/null || true
  dead_pid=$live
  bash -c '. "$1"; fm_pid_identity_matches "$2" "$3"' _ "$LIB" "$dead_pid" "$identity" \
    && fail "fm_pid_identity_matches accepted a dead pid"
  bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$dead_pid" >/dev/null 2>&1 \
    && fail "fm_pid_identity produced an identity for a dead pid"
  pass "fm_pid_identity_matches still rejects dead, recycled, and start-marker-mismatched pids"
}

# --- per-poll session-lock ownership (bin/fm-watch.sh) ------------------------
# The watcher re-checks every cycle that its own session still owns this home.
# Before this, ownership was read once by the arm at launch and never again, so a
# watcher kept supervising a home its session had lost - the 2026-09-15 lock-loss
# incident's second half. Every case below drives the REAL watcher and asserts on
# its durable queue record, not just on its exit, because the stand-down's whole
# job is to leave the reason where the next session start will read it.

# Seed a lock naming the test runner, which IS an ancestor of any watcher this
# file starts, so the watcher reads `owned` at startup and arms the check.
seed_owned_lock() {  # <state>
  printf '%s\n' "$$" > "$1/.lock"
}

# A registered check that fires only once <state>/wake-now exists, the same seam
# test_arm_reports_a_delivered_wake_as_a_completed_cycle uses to prove a watcher
# is still doing its job rather than merely still running.
arm_sentinel_check() {  # <state>
  local state=$1
  mark_pr_check_migration_complete "$state"
  cat > "$state/task.check.sh" <<'SH'
#!/usr/bin/env bash
[ -e "${FM_STATE_OVERRIDE:-/nonexistent}/wake-now" ] || exit 0
printf 'merged: https://example.test/pr/5\n'
SH
  chmod 0700 "$state/task.check.sh"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register the sentinel check"
}

queue_has() {  # <state> <fixed substring>
  grep -qF "$2" "$1/.wake-queue" 2>/dev/null
}

test_watcher_keeps_supervising_while_its_session_still_owns_the_home() {
  local dir state fakebin out wpid
  dir=$(make_case lock-owned-continues)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  seed_owned_lock "$state"
  arm_sentinel_check "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wpid=$!
  wait_for seed_watcher_ready "$state" "$wpid" || true
  [ -e "$state/.last-watcher-beat" ] \
    || fail "test setup: the owning watcher never reached the poll loop where the ownership check runs"
  # Several polls under an unchanged, owned lock must change nothing.
  sleep 1
  kill -0 "$wpid" 2>/dev/null \
    || fail "watcher stood down while its own session still held the lock: $(cat "$out")"
  ! queue_has "$state" 'fm-lock' \
    || fail "watcher queued a lock stand-down while it still owned the home"
  # Still supervising, not merely still alive: release the check and require the
  # ordinary wake out of it.
  touch "$state/wake-now"
  wait_for_exit "$wpid" "$WAIT_TICKS" || fail "owning watcher never delivered its wake: $(cat "$out")"
  grep -qF 'check: ' "$out" \
    || fail "owning watcher exited without the ordinary check wake: $(cat "$out")"
  pass "a watcher whose session still owns the home keeps supervising it"
}

test_watcher_stands_down_when_another_live_session_takes_the_home() {
  local dir state fakebin out wpid rival
  dir=$(make_case lock-other-stands-down)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  seed_owned_lock "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wpid=$!
  wait_for seed_watcher_ready "$state" "$wpid" || true
  [ -e "$state/.last-watcher-beat" ] \
    || fail "test setup: the owning watcher never reached the poll loop where the ownership check runs"
  # A live process outside this watcher's ancestry is a rival owner. setsid puts
  # it in its own session so it cannot be reached by walking up from the watcher.
  setsid sleep 60 >/dev/null 2>&1 &
  rival=$!
  printf '%s\n' "$rival" > "$state/.lock"
  wait_for_exit "$wpid" "$WAIT_TICKS" \
    || fail "watcher kept supervising a home another live session had taken: $(cat "$out")"
  grep -qF 'signal: fm-lock' "$out" \
    || fail "standing-down watcher printed no lock reason: $(cat "$out")"
  grep -qF 'bin/fm-lock.sh status' "$out" \
    || fail "stand-down reason did not name the command that resolves it: $(cat "$out")"
  queue_has "$state" 'signal: fm-lock' \
    || fail "stand-down reason never reached the durable queue, so the next session start would never see it"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" != "$wpid" ] \
    || fail "standing-down watcher kept the singleton lock, so no successor could arm"
  wait "$rival" 2>/dev/null || true
  pass "a watcher stands down when another live session takes the home"
}

test_watcher_re_acquires_a_lock_that_went_missing_under_its_own_session() {
  local dir state fakebin out runner wpid holder i
  dir=$(make_case lock-missing-recovers)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  # A real process whose comm is `claude`, so the re-acquire's ancestry walk finds
  # a harness above the watcher on ANY machine. Without it this case would pass on
  # the captain's box, where a real session sits above the suite, and fail in CI,
  # where nothing does.
  mkdir -p "$dir/bin"
  cp /bin/bash "$dir/bin/claude"
  runner="$dir/run.sh"
  cat > "$runner" <<'SH'
#!/usr/bin/env bash
set -u
"$FM_TEST_WATCH" > "$FM_TEST_OUT" 2>&1 &
printf '%s\n' "$!" > "$FM_TEST_PIDFILE"
wait
SH
  chmod +x "$runner"
  seed_owned_lock "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_TEST_WATCH="$WATCH" FM_TEST_OUT="$out" FM_TEST_PIDFILE="$dir/watch.pid" \
    "$dir/bin/claude" "$runner" &
  i=0
  while [ "$i" -lt 100 ]; do
    [ -s "$dir/watch.pid" ] && [ -e "$state/.last-watcher-beat" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  wpid=$(cat "$dir/watch.pid" 2>/dev/null || true)
  [ -n "$wpid" ] || fail "test setup: the watcher under the fake harness never recorded its pid"
  [ -e "$state/.last-watcher-beat" ] \
    || fail "test setup: that watcher never reached the poll loop where the ownership check runs"
  # The lock disappears under a session that is still very much alive. The
  # watcher's job is to put it back, not to stand down.
  rm -f "$state/.lock"
  i=0
  while [ "$i" -lt "$WAIT_TICKS" ]; do
    [ -s "$state/.lock" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ -s "$state/.lock" ] \
    || fail "watcher never re-acquired a lock that went missing under its own live session: $(cat "$out")"
  holder=$(sed -n '1p' "$state/.lock")
  kill -0 "$holder" 2>/dev/null \
    || fail "watcher re-acquired the lock for a dead pid"
  kill -0 "$wpid" 2>/dev/null \
    || fail "watcher stood down instead of re-acquiring a recoverable lock: $(cat "$out")"
  ! queue_has "$state" 'fm-lock' \
    || fail "watcher queued a stand-down for a lock it successfully re-acquired"
  pass "a watcher re-acquires a lock that went missing under its own live session"
}

test_watcher_stands_down_when_a_missing_lock_cannot_be_re_acquired() {
  local dir state fakebin out wpid
  dir=$(make_case lock-missing-unrecoverable)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  seed_owned_lock "$state"
  # Sized from the limit the walk actually reads, not from a number that happened
  # to work: at depth 1 the re-acquire sees only the watcher's own shell, which is
  # no harness, so the recovery fails for the same reason a dead session makes it
  # fail - and it fails that way on every machine, with or without a real session
  # above the suite.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SESSION_LOCK_ANCESTRY_DEPTH=1 "$WATCH" > "$out" &
  wpid=$!
  wait_for seed_watcher_ready "$state" "$wpid" || true
  [ -e "$state/.last-watcher-beat" ] \
    || fail "test setup: the owning watcher never reached the poll loop where the ownership check runs"
  rm -f "$state/.lock"
  wait_for_exit "$wpid" "$WAIT_TICKS" \
    || fail "watcher kept supervising after losing a lock it could not re-acquire: $(cat "$out")"
  grep -qF 'signal: fm-lock' "$out" \
    || fail "standing-down watcher printed no lock reason: $(cat "$out")"
  grep -qF 'bin/fm-session-start.sh' "$out" \
    || fail "stand-down reason did not name the command that resolves it: $(cat "$out")"
  queue_has "$state" 'signal: fm-lock' \
    || fail "stand-down reason never reached the durable queue, so the next session start would never see it"
  pass "a watcher stands down when a lost lock cannot be re-acquired"
}

test_watcher_armed_without_a_session_lock_never_stands_down() {
  local dir state fakebin out wpid
  dir=$(make_case lock-absent-at-start)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  # No lock at all, which is how bin/fm-watch-arm.sh arms a home whose session
  # never took one: it says so itself and the blind-turn alarm covers it. Such a
  # watcher never owned anything to lose, so the per-poll check must not fire -
  # otherwise arming a home with an announced notice would stand supervision down
  # on the very first poll.
  arm_sentinel_check "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wpid=$!
  wait_for seed_watcher_ready "$state" "$wpid" || true
  sleep 1
  kill -0 "$wpid" 2>/dev/null \
    || fail "watcher armed without a session lock stood down instead of supervising: $(cat "$out")"
  ! queue_has "$state" 'fm-lock' \
    || fail "watcher armed without a session lock queued a stand-down"
  touch "$state/wake-now"
  wait_for_exit "$wpid" "$WAIT_TICKS" || fail "that watcher never delivered its wake: $(cat "$out")"
  grep -qF 'check: ' "$out" \
    || fail "that watcher exited without the ordinary check wake: $(cat "$out")"
  pass "a watcher armed without a session lock keeps supervising"
}

# --- dormant-arm pool -------------------------------------------------------

POOL_LIB="$ROOT/bin/fm-arm-pool-lib.sh"

# Run a snippet with the wake library and the pool library sourced against one
# fixture's state, which is how the pool's own predicates are exercised without
# standing up a watcher for them.
#
# The `bash -c` with a multi-line script is load-bearing, not incidental: it gives
# the member a process whose COMMAND LINE contains newlines, which is what caught
# an identity being stored that carried the command line into a one-line record
# and truncated it. Do not flatten this into a one-liner.
pool_eval() {  # <state> <snippet>
  FM_STATE_OVERRIDE="$1" bash -c '
    . "$1"
    . "$2"
    eval "$3"
  ' _ "$LIB" "$POOL_LIB" "$2" 2>/dev/null
}

pool_count_is() {  # <state> <n>
  [ "$(pool_eval "$1" 'fm_arm_pool_count')" = "$2" ]
}

# How many of a fixture's arms have announced a watcher they started. Gated on
# rather than assumed from the lock: the lock names the watcher a beat before the
# arm has confirmed it and said so, and reading the announcement early would
# report zero for a pool that is working perfectly.
# Read from state/.watch-arm.log rather than from the arms' stdout: a POOL member
# announces a handover only to that log, because every line it prints to stdout
# is a notification the model has to read.
arms_started_count() {  # <state>
  grep -cF 'watcher: started pid=' "$1/.watch-arm.log" 2>/dev/null | tr -d '[:space:]'
}

arms_started_count_is() {  # <state> <n>
  [ "$(arms_started_count "$1")" = "$2" ]
}

# The one arm output carrying a wake, and how many lines it has. A pool member's
# whole contract is that these are "the wake line" and "1".
#
# A file counts only once its wake line is COMPLETE - present AND terminated.
# `grep` matches inside an unterminated last line while `wc -l`, which counts
# newlines, still reads 0, so a reader that stopped at "the text is there" could
# observe a file holding exactly the right line and count it as none. Seen on
# 2026-09-24 (CI job 107653302999): `a pool wake printed 0 lines ... : dormant
# arm 1: watcher exited, firstmate woken, watcher replenished from the pool, 1
# dormant watchers lurking - signal: fm-task | done: the work is finished` -
# the content asserted against, reported as zero lines.
#
# It is a race in the READER, not in the arm: the arm prints one whole line, and
# a loaded box is simply capable of being read between its bytes. A faster box
# never loses it, which is why it surfaced only when this file's shard changed
# neighbours and not on any local run.
#
# `$(tail -c1 "$f")` strips a trailing newline, so it is empty exactly when the
# last byte is one. That is the whole test for "terminated".
wake_arm_out() {  # <dir>
  local f
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ -z "$(tail -c1 "$f")" ] || continue
    printf '%s\n' "$f"
    return 0
  done < <(grep -lF 'dormant watchers lurking' "$1"/arm-*.out 2>/dev/null)
  return 0
}

some_arm_woke() {  # <dir>
  [ -n "$(wake_arm_out "$1")" ]
}

test_arm_pool_counts_only_live_members_of_this_session() {
  # The count is what the turn-end floor and every refill decision read, so the
  # three ways a record can lie about an ear - a member that died, a pid that was
  # recycled onto something else, a member belonging to a session that has ended -
  # all have to resolve to "not an ear this session has". A pool that reads full
  # when it is empty is a fleet nobody is watching.
  local dir state pool live dead now count
  dir=$(make_case arm-pool-count)
  state="$dir/state"
  pool="$state/.arm-pool"
  mkdir -p "$pool"
  sleep 300 &
  live=$!
  sleep 0 &
  dead=$!
  wait "$dead" 2>/dev/null || true
  now=$(date +%s)
  # An empty identity field is the documented "this host offered none" case and
  # must still count; an empty session field is what fm_arm_pool_session yields
  # for a home whose session lock was never claimed, which these fixtures are.
  printf '\t\t%s\tdormant\n' "$now" > "$pool/$live"
  printf '\t\t%s\tdormant\n' "$now" > "$pool/$dead"
  printf '\t\t%s\tdormant\n' "$now" > "$pool/notapid"
  printf '\t999999:1\t%s\tdormant\n' "$now" > "$pool/$$"
  count=$(pool_eval "$state" 'fm_arm_pool_count')
  [ "$count" = "1" ] || fail "the pool counted $count members where only one live member of this session exists"
  [ ! -e "$pool/$dead" ] || fail "the pool kept a record naming a dead pid"
  [ ! -e "$pool/notapid" ] || fail "the pool kept a record whose name is not a pid"
  # A foreign session's member is not ours to reap: it is uncounted but left for
  # its own process to withdraw.
  [ -e "$pool/$$" ] || fail "the pool deleted another session's member record"
  [ -e "$pool/$live" ] || fail "the pool deleted a live member's record"
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "the arm pool counts only live members of this session and prunes the rest"
}

test_a_joined_arm_pool_member_counts_itself() {
  # The case the hand-written records above cannot reach, and the one that was
  # actually broken: a member has to name the process that is really running it.
  # Reading BASHPID through a command substitution names the substitution's own
  # subshell instead, so the member recorded a pid that was dead before the
  # assignment finished, pruned itself on the next count, and the pool read empty
  # however many arms were genuinely waiting.
  local dir state count
  dir=$(make_case arm-pool-self-count)
  state="$dir/state"
  count=$(pool_eval "$state" 'fm_arm_pool_join dormant; fm_arm_pool_count')
  [ "$count" = "1" ] || fail "an arm that joined the pool counted $count members instead of itself"
  pass "an arm that joins the pool is counted as a member while it is running"
}

test_a_command_with_room_in_the_pool_becomes_an_arm() {
  # The refill that costs no model call. A stub stands in for the arm so the
  # decision is asserted without standing up a real watcher: what matters here is
  # that the process is REPLACED rather than allowed to exit.
  local dir state stub out
  dir=$(make_case pool-refill-room)
  state="$dir/state"
  stub="$dir/stub-arm"
  # shellcheck disable=SC2016 # $1 is the STUB's own argument, written out literally.
  printf '#!/usr/bin/env bash\nprintf "became-dormant %%s\\n" "$1"\n' > "$stub"
  chmod +x "$stub"
  out=$(pool_eval "$state" "fm_arm_pool_refill_or_exit '$stub'; echo NOT-REACHED")
  case "$out" in
    *"became-dormant --dormant"*) ;;
    *) fail "a command with room in the pool did not become a dormant arm (got '$out')" ;;
  esac
  case "$out" in
    *NOT-REACHED*) fail "the refill returned to its caller instead of replacing the process" ;;
  esac
  pass "a command with room in the pool becomes a dormant arm instead of exiting"
}

test_a_command_exits_at_once_when_the_pool_is_full() {
  # The other direction: a full pool must not grow, or every send would leave
  # another idle shell behind for as long as the session lives.
  local dir state stub pool out now i pid pids=
  dir=$(make_case pool-refill-full)
  state="$dir/state"
  pool="$state/.arm-pool"
  stub="$dir/stub-arm"
  printf '#!/usr/bin/env bash\nprintf "became-dormant\\n"\n' > "$stub"
  chmod +x "$stub"
  mkdir -p "$pool"
  now=$(date +%s)
  i=0
  while [ "$i" -lt 6 ]; do
    sleep 60 &
    pid=$!
    pids="$pids $pid"
    printf '\t\t%s\tdormant\n' "$now" > "$pool/$pid"
    i=$((i + 1))
  done
  out=$(pool_eval "$state" "fm_arm_pool_refill_or_exit '$stub'; echo NOT-REACHED")
  for pid in $pids; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  case "$out" in
    *became-dormant*) fail "a full pool still grew another dormant arm" ;;
    *NOT-REACHED*) fail "the refill returned to its caller instead of exiting on a full pool" ;;
  esac
  [ -z "$out" ] || fail "a refill on a full pool printed something instead of exiting quietly"
  pass "a command exits at once when the pool is already full"
}

test_dormant_arm_pool_hands_the_watch_over_without_a_new_arm() {
  # The whole claim of the pool, end to end: six arms issued once, exactly one
  # watching and five asleep, and when the watching one fires and exits - which
  # is the event that wakes the model - the next member has the lock without
  # anybody issuing another arm. No arm is started anywhere in this case after
  # the initial six, so a lock that moves to a live pid can only have come from
  # the pool itself.
  local dir state fakebin i first_lock second_lock started started_after arm_pid
  dir=$(make_case dormant-pool)
  state="$dir/state"
  fakebin="$dir/fakebin"
  mark_pr_check_migration_complete "$state"
  for i in 1 2 3 4 5 6; do
    PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.5 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_GUARD_GRACE=300 \
      FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" FM_ARM_DORMANT_POLL=0.1 \
      "$WATCH_ARM" --dormant > "$dir/arm-$i.out" 2>&1 &
  done

  # Preconditions, established and verified here so the real assertion below
  # cannot quietly read a pool that never formed as a pool that failed to hand
  # over.
  wait_for arms_started_count_is "$state" 1 \
    || fail "test setup: no dormant arm ever confirmed a watcher it started"
  wait_for pool_count_is "$state" 6 \
    || fail "test setup: the six dormant arms did not all register as pool members"
  first_lock=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  [ -n "$first_lock" ] || fail "test setup: the watcher lock names nobody after an arm confirmed a start"
  # Re-read rather than trusting the wait above: the assertion is that the other
  # five are STILL waiting, which a settled second look is what proves.
  started=$(arms_started_count "$state")
  [ "$started" = "1" ] \
    || fail "$started dormant arms started a watcher where exactly one should have; the rest must wait"

  # Fire the holder with an ordinary crewmate status line carrying a verb the
  # watcher treats as actionable.
  printf 'done: the work is finished\n' > "$state/fm-task.status"
  wait_for lock_pid_replaced "$state/.watch.lock" "$first_lock" \
    || fail "the pool did not hand the watch over after its holder fired"
  second_lock=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  kill -0 "$second_lock" 2>/dev/null \
    || fail "the successor named in the watcher lock is not a live process"

  # The successor came from the pool, not from a fresh arm: a second arm now
  # reports a started watcher, and the pool is one member lighter because the
  # member that fired exited to wake the model.
  wait_for arms_started_count_is "$state" 2 \
    || fail "the arm that took over never confirmed the watcher it started"
  started_after=$(arms_started_count "$state")
  [ "$started_after" = "2" ] \
    || fail "$started_after arms reported starting a watcher after one handover; the successor did not come from the pool"
  wait_for pool_count_is "$state" 5 \
    || fail "the pool did not shed the member that fired and exited"
  grep -qhF 'signal:' "$dir"/arm-*.out \
    || fail "no arm surfaced the signal wake its watcher exited on"
  grep -q 'pool=' "$state/.watch-cycle-exits.log" \
    || fail "the cycle ledger recorded no pool depth at the handover"

  # Reap what this case started, here rather than leaving it to the file's EXIT
  # sweep. Five waiting arms poll, and their watcher runs, for as long as they are
  # alive; every later case in this shard would otherwise share a box with them,
  # and the ones that assert a real process reacts within a few seconds are
  # exactly the ones that lose that race first.
  for arm_pid in $(jobs -p 2>/dev/null); do
    kill -TERM "$arm_pid" 2>/dev/null || true
  done
  kill -TERM "$second_lock" 2>/dev/null || true
  for arm_pid in $(jobs -p 2>/dev/null); do
    wait "$arm_pid" 2>/dev/null || true
  done
  pass "six dormant arms keep one watcher and hand the watch over with no new arm"
}

test_a_pool_wake_is_one_line_in_the_captains_words() {
  # The captain measured five notifications for one crewmate status append on
  # 2026-09-17 and asked for one. This is that one, byte for byte: the line he
  # dictated, the arm's own pool number in front of it, the crewmate's words
  # after it, and nothing else in the file at all. The count is checked as well
  # as the wording, because a line that always said the same number would be
  # decoration rather than a report.
  local dir state fakebin i first_lock out lines
  dir=$(make_case pool-wake-line)
  state="$dir/state"
  fakebin="$dir/fakebin"
  mark_pr_check_migration_complete "$state"
  # Three members, numbered as the protocol says the model numbers them: one
  # watches, one takes over when it fires, and exactly one is left lurking.
  for i in 1 2 3; do
    PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.5 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_GUARD_GRACE=300 \
      FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" FM_ARM_DORMANT_POLL=0.1 \
      "$WATCH_ARM" --dormant "$i" > "$dir/arm-$i.out" 2>&1 &
  done
  wait_for arms_started_count_is "$state" 1 \
    || fail "test setup: no dormant arm ever confirmed a watcher it started"
  wait_for pool_count_is "$state" 3 \
    || fail "test setup: the three dormant arms did not all register as pool members"
  first_lock=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  [ -n "$first_lock" ] || fail "test setup: the watcher lock names nobody after an arm confirmed a start"

  printf 'done: the work is finished\n' > "$state/fm-task.status"
  wait_for some_arm_woke "$dir" || fail "no arm ever printed a wake line"
  out=$(wake_arm_out "$dir")
  lines=$(wc -l < "$out" | tr -d '[:space:]')
  [ "$lines" = "1" ] \
    || fail "a pool wake printed $lines lines where exactly one is the whole contract: $(cat "$out")"
  case "$(cat "$out")" in
    "dormant arm "[123]": watcher exited, firstmate woken, watcher replenished from the pool, 1 dormant watchers lurking - signal: fm-task | done: the work is finished") ;;
    *) fail "the wake line is not the captain's line with this arm's number and the crewmate's words: $(cat "$out")" ;;
  esac
  # The drained record is not echoed separately: the queue really was emptied,
  # and no raw queue row reached any arm's output.
  [ ! -s "$state/.wake-queue" ] || fail "the arm printed its wake without draining the queue"
  grep -qhE '^[0-9]+	[0-9]+	' "$dir"/arm-*.out 2>/dev/null \
    && fail "the drained wake record was echoed a second time as a raw queue row"
  reap_background_jobs
  pass "a pool wake is exactly one line, in the captain's words, numbered and counted"
}

test_a_pool_member_announces_its_start_to_the_log_not_stdout() {
  # Notification (3) of the five: the successor's own `watcher: started ...`.
  # It still has to exist - a start nobody can find afterwards is worse than a
  # noisy one - so it moves to the log rather than disappearing.
  local dir state fakebin out
  dir=$(make_case pool-silent-start)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/arm-1.out"
  mark_pr_check_migration_complete "$state"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.5 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_GUARD_GRACE=300 \
    FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" FM_ARM_DORMANT_POLL=0.1 \
    "$WATCH_ARM" --dormant 4 > "$out" 2>&1 &
  wait_for arms_started_count_is "$state" 1 \
    || fail "the dormant arm never confirmed the watcher it started"
  [ ! -s "$out" ] \
    || fail "a dormant arm printed something before its own wake: $(cat "$out")"
  have_line "$state/.watch-arm.log" 'slot=4 watcher: started pid=' \
    || fail "the silenced start was not recorded against its slot in the arm log: $(cat "$state/.watch-arm.log" 2>/dev/null)"
  reap_background_jobs
  pass "a dormant arm announces its start to the arm log and prints nothing"
}

test_pool_slots_are_numbered_and_reused() {
  # The captain's chat showed `dormant arm 2` beside `dormant arm A`. Numbers
  # come from the pool, and a freed number is the next one handed out, so a
  # refill lands back on 1..target rather than counting upward forever.
  local dir state free
  dir=$(make_case pool-slots)
  state="$dir/state"
  # Read back through the pool's own record rather than the join's variable, so
  # the assertion is what a LATER reader sees rather than what the joiner set.
  [ "$(pool_eval "$state" 'fm_arm_pool_join dormant 3 && fm_arm_pool_taken_slots')" = "3" ] \
    || fail "a member that asked for a free slot did not get it"
  # That member has exited, so its number is free again and is the lowest free
  # one; the allocator must hand it back rather than move on.
  free=$(pool_eval "$state" 'fm_arm_pool_free_slots | tr "\n" " "')
  [ "$free" = "1 2 3 4 5 6 " ] || fail "an empty pool did not report every number free (got '$free')"
  [ "$(pool_eval "$state" 'fm_arm_pool_resolve_slot 999999')" = "1" ] \
    || fail "the allocator did not hand out the lowest free number"
  pass "pool members are numbered from one, and a freed number is reused"
}

# --- the arm's own two measurements -----------------------------------------
#
# state/.watch-cycle-exits.log already gives the whole reaction time indirectly,
# as one record's ended_at against the next record's started_at. What it cannot
# say is whose time that was. bin/fm-watch-arm.sh therefore times itself into the
# latency ledger twice - arming up, and carrying the wake out - so a slow arm and
# a slow firstmate can be told apart. bin/fm-latency-lib.sh owns that ledger and
# tests/fm-latency.test.sh owns its format; these cases own only the claim that
# the arm produces those two rows from a REAL run, and that failing to produce
# them can never change what the arm does.
#
# tests/lib.sh exports FM_LATENCY_OFF=1 for the whole suite, so every invocation
# below clears it and points FM_HOME at its own fixture.

ledger_cmd_field() {  # <ledger> <action> <column-name> - the last matching row
  [ -f "$1" ] || return 0
  LC_ALL=C awk -F'\t' -v want="$2" -v name="$3" '
    NR == 1 { for (i = 1; i <= NF; i++) col[$i] = i; next }
    $(col["kind"]) == "cmd" && $(col["action"]) == want { v = $(col[name]) }
    END { printf "%s", v }' "$1"
}

ledger_has_cmd() {  # <ledger> <action>
  [ -n "$(ledger_cmd_field "$1" "$2" epoch_ms)" ]
}

# A duration column must hold one bare number, per the ledger's own contract.
assert_bare_number() {  # <value> <what>
  case "$1" in
    ''|*[!0-9]*) fail "$2 is not a bare number: '$1'" ;;
  esac
}

test_arm_records_its_own_arm_up_and_its_wake_handover() {
  local dir state fakebin armout ledger armpid status note dur lock_pid
  dir=$(make_case arm-self-timing)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  ledger="$dir/data/latency.tsv"
  mkdir -p "$dir/data"
  mark_pr_check_migration_complete "$state"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_LATENCY_OFF='' FM_POLL=0.2 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_GUARD_GRACE=300 \
    FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" "$WATCH_ARM" > "$armout" 2>&1 &
  armpid=$!
  wait_for have_line "$armout" 'watcher: started pid=' \
    || fail "test setup: the arm never confirmed a watcher it started: $(cat "$armout")"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)

  # Half one: arming up. Closed at the moment supervision is live under this arm,
  # which is the same moment it prints the started line.
  wait_for ledger_has_cmd "$ledger" fm-watch-arm.sh:up \
    || fail "the arm recorded no arm-up row: $(cat "$ledger" 2>/dev/null || printf 'no ledger')"
  note=$(ledger_cmd_field "$ledger" fm-watch-arm.sh:up note)
  [ "$note" = started ] || fail "arm-up note was '$note', expected 'started'"
  dur=$(ledger_cmd_field "$ledger" fm-watch-arm.sh:up duration_ms)
  assert_bare_number "$dur" "the arm-up duration"
  ledger_has_cmd "$ledger" fm-watch-arm.sh:wake \
    && fail "a wake handover was recorded before any wake was produced"

  # Half two: carrying the wake out. An ordinary crewmate status line with an
  # actionable verb fires the watcher, which exits; the arm then records its
  # lifecycle row, prints the reason, drains the queue, and exits - and all of
  # that is the arm's own cost rather than firstmate thinking.
  printf 'done: the work is finished\n' > "$state/fm-task.status"
  status=0
  wait_for_exit "$armpid" 300 || status=$?
  [ "$status" -eq 0 ] || fail "arm exited $status carrying a wake: $(cat "$armout")"
  grep -qF 'signal:' "$armout" || fail "the arm surfaced no signal wake: $(cat "$armout")"
  ledger_has_cmd "$ledger" fm-watch-arm.sh:wake \
    || fail "the arm recorded no wake handover: $(cat "$ledger")"
  note=$(ledger_cmd_field "$ledger" fm-watch-arm.sh:wake note)
  [ "$note" = actionable-signal ] || fail "wake handover note was '$note', expected 'actionable-signal'"
  dur=$(ledger_cmd_field "$ledger" fm-watch-arm.sh:wake duration_ms)
  assert_bare_number "$dur" "the wake handover duration"
  kill -TERM "$lock_pid" 2>/dev/null || true
  pass "the arm records how long it took to arm up and how long it took to carry a wake out"
}

test_a_dormant_arms_handover_is_recorded_apart_from_a_cold_arm() {
  # A pool handover and a cold arm are different costs, so one median over both
  # answers neither. Its own action name is what separates them in the report,
  # and the arm-up clock must start only when the member stops waiting: a member
  # that idles for hours and then takes the lock in milliseconds has to report
  # the milliseconds.
  local dir state fakebin armout ledger armpid note dur lock_pid
  dir=$(make_case dormant-self-timing)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  ledger="$dir/data/latency.tsv"
  mkdir -p "$dir/data"
  mark_pr_check_migration_complete "$state"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_LATENCY_OFF='' FM_POLL=0.5 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_GUARD_GRACE=300 \
    FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" FM_ARM_DORMANT_POLL=0.1 \
    "$WATCH_ARM" --dormant > "$armout" 2>&1 &
  armpid=$!
  # A pool member announces its start to state/.watch-arm.log rather than to
  # stdout, where the line would cost a notification for a handover nobody acts
  # on; the start itself is unchanged and so is what this case is waiting for.
  wait_for have_line "$state/.watch-arm.log" 'watcher: started pid=' \
    || fail "test setup: the dormant arm never took the free lock: $(cat "$armout")"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  wait_for ledger_has_cmd "$ledger" fm-watch-arm.sh:up-dormant \
    || fail "the dormant arm recorded no arm-up row: $(cat "$ledger" 2>/dev/null || printf 'no ledger')"
  ledger_has_cmd "$ledger" fm-watch-arm.sh:up \
    && fail "a pool handover was recorded under the cold-arm action, where one median would average the two"
  note=$(ledger_cmd_field "$ledger" fm-watch-arm.sh:up-dormant note)
  [ "$note" = started ] || fail "dormant arm-up note was '$note', expected 'started'"
  dur=$(ledger_cmd_field "$ledger" fm-watch-arm.sh:up-dormant duration_ms)
  assert_bare_number "$dur" "the dormant arm-up duration"
  kill -TERM "$armpid" 2>/dev/null || true
  kill -TERM "$lock_pid" 2>/dev/null || true
  wait "$armpid" 2>/dev/null || true
  pass "a dormant member's handover is recorded under its own action, timed from when it stopped waiting"
}

test_an_unwritable_ledger_changes_nothing_the_arm_does() {
  # The instrumentation contract, proved on the arm rather than assumed from the
  # library: a ledger that cannot be written is a silent no-op. Not "usually
  # harmless" - the arm must still start its watcher, still surface the wake,
  # still exit 0, and must not leak a write error into the output the harness
  # hands the model as a wake reason.
  local dir state fakebin armout armpid status
  dir=$(make_case arm-unwritable-ledger)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  mkdir -p "$dir/data"
  chmod 0555 "$dir/data"
  mark_pr_check_migration_complete "$state"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_LATENCY_OFF='' FM_POLL=0.2 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_GUARD_GRACE=300 \
    FM_ARM_CONFIRM_TIMEOUT="$ARM_CONFIRM_START" "$WATCH_ARM" > "$armout" 2>&1 &
  armpid=$!
  wait_for have_line "$armout" 'watcher: started pid=' \
    || { chmod 0755 "$dir/data"; fail "an unwritable ledger stopped the arm starting a watcher: $(cat "$armout")"; }
  printf 'done: the work is finished\n' > "$state/fm-task.status"
  status=0
  wait_for_exit "$armpid" 300 || status=$?
  chmod 0755 "$dir/data"
  [ "$status" -eq 0 ] || fail "an unwritable ledger changed the arm's exit status to $status: $(cat "$armout")"
  grep -qF 'signal:' "$armout" || fail "an unwritable ledger cost the arm its wake: $(cat "$armout")"
  ! grep -qF 'Permission denied' "$armout" \
    || fail "the arm leaked a ledger write error into the wake output: $(cat "$armout")"
  [ ! -e "$dir/data/latency.tsv" ] || fail "a ledger appeared in a directory that refused writes"
  pass "a ledger the arm cannot write leaves its watcher, its wake, its output and its exit status untouched"
}

test_singleton_start
test_pid_identity_is_locale_invariant
test_pid_identity_is_stable_across_repeated_reads
test_pid_identity_parses_odd_proc_stat_comm
test_pid_identity_parses_real_process_with_odd_comm
test_pid_identity_falls_back_without_proc_stat
test_pid_identity_matches_legacy_record
test_pid_identity_matches_rejects_dead_and_other_processes
test_stale_watch_lock_reclaimed
test_live_stale_watch_lock_is_actionable
test_guard_warnings
test_lock_single_winner_under_concurrency
test_lock_steals_dead_pid_lock
test_lock_stale_steal_single_winner_under_concurrency
test_lock_live_steal_mutex_is_not_reclaimed
test_lock_does_not_steal_live_lock
test_lock_empty_pid_uses_minimum_grace
test_lock_late_claim_loses_after_recreate
test_lock_paused_mid_acquire_claim_fails_during_steal
test_watch_restart_rejects_reused_pid
test_watch_restart_attaches_to_healthy_peer
test_watcher_self_evicts_on_lock_takeover
test_watcher_keeps_supervising_while_its_session_still_owns_the_home
test_watcher_stands_down_when_another_live_session_takes_the_home
test_watcher_re_acquires_a_lock_that_went_missing_under_its_own_session
test_watcher_stands_down_when_a_missing_lock_cannot_be_re_acquired
test_watcher_armed_without_a_session_lock_never_stands_down
test_arm_self_eviction_is_loud_without_successor
test_arm_attaches_and_waits_for_live_fresh_watcher
test_arm_reports_a_delivered_wake_as_a_completed_cycle
test_arm_reports_a_stale_beacon_as_a_supervision_lapse
test_arm_reports_a_missing_beacon_without_a_sentinel_age
test_attached_arm_signal_is_recorded_in_cycle_ledger
test_arm_starts_and_self_heals
test_arm_hup_cleans_child_and_temp_output
test_group_killed_arm_leaves_the_watcher_alive
test_arm_attaches_to_a_watcher_that_outlived_its_arm
test_arm_starts_fresh_when_the_surviving_watcher_is_genuinely_dead
test_arm_propagates_immediate_wake_before_confirmation
test_arm_waits_for_peer_beacon_after_child_stands_down
test_arm_fails_loud_when_no_fresh_watcher_confirmable
test_cycle_exit_ledger_links_successor_and_stays_bounded
test_stopped_watcher_is_live_but_stale_then_exit_is_classified
test_arm_pool_counts_only_live_members_of_this_session
test_a_joined_arm_pool_member_counts_itself
test_a_command_with_room_in_the_pool_becomes_an_arm
test_a_command_exits_at_once_when_the_pool_is_full
test_dormant_arm_pool_hands_the_watch_over_without_a_new_arm
test_a_pool_wake_is_one_line_in_the_captains_words
test_a_pool_member_announces_its_start_to_the_log_not_stdout
test_pool_slots_are_numbered_and_reused
test_arm_records_its_own_arm_up_and_its_wake_handover
test_a_dormant_arms_handover_is_recorded_apart_from_a_cold_arm
test_an_unwritable_ledger_changes_nothing_the_arm_does

# --- bin/fm-detach-lib.sh ----------------------------------------------------
#
# These live here rather than in a tests/fm-detach.test.sh of their own because
# bin/fm-test.sh partitions the suite round-robin over the byte-ordered file
# list, so ADDING a file moves most of the others to a different shard. Measured
# 2026-09-17: one new file changed the shard of about 40 files per shard and put
# this suite into shard 2, which then hit its 10-minute cap and was cancelled
# (run 35243514223). The subject is the same either way - a process deliberately
# outside the caller's process group, which is what the arm/watcher tests above
# already assert from the other end.
#
# The suite baseline in tests/lib.sh exports FM_INLINE=1 so every other suite
# runs these scripts in place; the fixture calls below drop it per invocation
# with `env -u`, because the detaching itself is what they are about.

detach_home() {
  local tmproot home entry
  tmproot=$(fm_test_tmproot fm-detach)
  home="$tmproot/home"
  mkdir -p "$home/state" "$home/bin"
  # Every entry of the real bin/, symlinked at run time rather than named: a
  # hand-maintained dependency list is a second copy that rots the moment a
  # script gains a sibling, and it fails as an abort before the first command.
  for entry in "$ROOT"/bin/*; do
    ln -sf "$entry" "$home/bin/$(basename "$entry")"
  done
  cat > "$home/bin/fixture.sh" <<'FIXTURE'
#!/usr/bin/env bash
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:?}"
STATE="$FM_HOME/state"
[ -z "${FIXTURE_READS_STDIN:-}" ] || FM_DETACH_STDIN=1
. "$SCRIPT_DIR/fm-detach-lib.sh"
fm_detach "$@"
case "${1:-}" in
  slow)   sleep 3; echo "merged: slow finished" ;;
  crash)  echo "error: deliberate failure"; exit 7 ;;
  signal) kill -TERM $$; sleep 5 ;;
  stdin)  printf 'merged: read [%s]\n' "$(cat)" ;;
  *)      echo "merged: https://example/pr/1" ;;
esac
FIXTURE
  chmod +x "$home/bin/fixture.sh"
  printf '%s\n' "$home"
}

detach_results() { cat "$1/state/.wake-results" 2>/dev/null || true; }

await_detach_result() {
  local home=$1 waited=0
  while [ ! -s "$home/state/.wake-results" ]; do
    [ "$waited" -lt 150 ] || return 1
    sleep 0.1
    waited=$((waited + 1))
  done
  return 0
}

# The three commands PR 120 did not cover detach CONDITIONALLY or print verdict
# lines of their own, and both of those are silent when they break: a command
# that detaches the one caller who needed the answer, or one whose verdict the
# selector drops, still exits 0 and still looks fine.

test_a_watcher_side_pr_check_stays_in_the_callers_own_process() {
  local home out
  home=$(detach_home)
  # bin/fm-watch.sh is not the model, so there is no turn to hand back and its
  # own record-keeping must not disappear behind a fork it cannot observe.
  printf 'window=x\n' > "$home/state/w1.meta"
  out=$(env -u FM_INLINE FM_HOME="$home" "$home/bin/fm-pr-check.sh" \
    --from-watcher w1 https://github.com/o/r/pull/1 2>&1)
  assert_contains "$out" "armed:" \
    "the watcher's own call detached, so its result never reached the caller that asked for it"
  pass "a watcher-side PR check stays in the caller's own process"
}

test_a_firstmate_side_pr_check_detaches_and_reports_its_arm() {
  local home out
  home=$(detach_home)
  printf 'window=x\n' > "$home/state/w2.meta"
  out=$(env -u FM_INLINE FM_HOME="$home" "$home/bin/fm-pr-check.sh" \
    w2 https://github.com/o/r/pull/2 2>&1)
  [ -z "$out" ] || fail "the detaching parent printed '$out' when it should print nothing"
  await_detach_result "$home" || fail "no verdict ever reached the results channel"
  assert_contains "$(detach_results "$home")" "armed:" \
    "the arm verdict did not reach the results channel, so firstmate cannot tell it happened"
  pass "a firstmate-side PR check detaches and reports its arm"
}

test_a_detached_teardown_refusal_reaches_firstmate_as_a_failure_line() {
  local home out
  home=$(detach_home)
  # A scout with no report is the cheapest of teardown's refusals and takes the
  # same route as the unlanded-work ones: silence here would be a teardown that
  # refused into a log nobody reads.
  printf 'window=x\nworktree=/nonexistent/wt\nproject=nope\nkind=scout\n' \
    > "$home/state/d1.meta"
  out=$(env -u FM_INLINE FM_HOME="$home" "$home/bin/fm-teardown.sh" d1 2>&1)
  [ -z "$out" ] || fail "the detaching parent printed '$out' when it should print nothing"
  await_detach_result "$home" || fail "a refused teardown recorded nothing, which reads as success"
  out=$(detach_results "$home")
  assert_contains "$out" "fm-teardown: exit " \
    "the refusal did not arrive as a failure line"
  assert_contains "$out" "REFUSED:" \
    "the failure line did not inline what teardown refused"
  pass "a detached teardown refusal reaches firstmate as a failure line"
}

test_the_default_result_selector_matches_every_detached_verdict_shape() {
  local select shape
  # Extracted from the runner rather than restated, so narrowing the default
  # there fails here instead of quietly dropping a command's only verdict.
  select=$(sed -n "s/^SELECT=\${FM_DETACH_SELECT:-'\(.*\)'}$/\1/p" "$ROOT/bin/fm-detach-run.sh")
  [ -n "$select" ] || fail "could not read the default selector out of bin/fm-detach-run.sh"
  # One line per detaching command, in the exact shape that command prints.
  while IFS= read -r shape; do
    [ -n "$shape" ] || continue
    printf 'checking shape: %s\n' "$shape"
    printf '%s\n' "$shape" | grep -qE "$select" \
      || fail "the default selector drops a verdict line a detaching command actually prints"
  done <<'SHAPES'
merged: https://github.com/o/r/pull/1
teardown t1 complete (window w, worktree /tmp/wt)
Backlog: t1 just finished. Run tasks-axi done t1
REFUSED: worktree /tmp/wt has uncommitted changes.
REFUSED REMEDY: commit them (or get the captain's explicit OK to discard, then --force).
waived t1 at deadbeef on o/r and sent the line to the worker
armed: state/t1.check.sh
STALE BASE: t1 (proj) is on fm/t1, behind origin/main
PARKED BASE: t2 (proj) is on fm/t2, parked behind t1
SHAPES
  pass "the default result selector matches every detached verdict shape"
}

test_every_script_sourcing_the_detach_library_also_calls_it() {
  local script sourced=0
  # Derived from the real tree, never a list. Sourcing the library and forgetting
  # to call it is silent: the script keeps working, in the foreground, exactly as
  # if none of this existed. bin/fm-merge-green.sh shipped that way in the branch
  # that introduced the library, before this assertion existed.
  for script in "$ROOT"/bin/*.sh; do
    grep -qE '^[.] "[$]SCRIPT_DIR/fm-detach-lib[.]sh"' "$script" || continue
    sourced=$((sourced + 1))
    grep -q 'fm_detach "' "$script" \
      || fail "$(basename "$script") sources the detach library but never calls fm_detach"
  done
  [ "$sourced" -gt 0 ] || fail "no script sources the detach library, so this guard asserts nothing"
  pass "every script that sources the detach library also calls it"
}

test_a_detaching_dry_run_still_prints_its_report() {
  local out
  # A dry run merges nothing and steers nobody, so its report IS what firstmate
  # reads; detaching it would put the one useful thing into a log.
  out=$(env -u FM_INLINE FM_HOME="$ROOT" "$ROOT/bin/fm-merge-green.sh" --dry-run 2>&1 || true)
  [ -n "$out" ] || fail "a dry run printed nothing, so it detached the report it exists to produce"
  pass "a detaching command exempts its dry run and still prints the report"
}

test_a_plain_call_returns_before_detached_work_finishes() {
  local home started ended elapsed
  home=$(detach_home)
  # The fixture's work sleeps three seconds. A caller back inside one did not wait.
  started=$(date +%s%N)
  env -u FM_INLINE FM_HOME="$home" "$home/bin/fixture.sh" slow
  ended=$(date +%s%N)
  elapsed=$(( (ended - started) / 1000000 ))
  printf 'detach parent returned in %sms\n' "$elapsed"
  [ "$elapsed" -lt 1000 ] || fail "the parent waited ${elapsed}ms for work it was supposed to hand off"
  pass "a plain call returns before the detached work can finish"
}

test_a_detaching_parent_prints_nothing() {
  local home out
  home=$(detach_home)
  out=$(env -u FM_INLINE FM_HOME="$home" "$home/bin/fixture.sh" ok 2>&1)
  [ -z "$out" ] || fail "the detaching parent printed '$out' when it should print nothing"
  pass "a detaching parent prints nothing for firstmate to read"
}

test_the_detached_child_finishes_and_records_its_verdict() {
  local home
  home=$(detach_home)
  env -u FM_INLINE FM_HOME="$home" "$home/bin/fixture.sh" ok
  await_detach_result "$home" || fail "no verdict ever reached the results channel"
  assert_contains "$(detach_results "$home")" "merged: https://example/pr/1" \
    "the child's own verdict line did not reach the results channel"
  assert_not_contains "$(detach_results "$home")" "log:" \
    "a successful verdict carried a log path, which is noise on the common outcome"
  pass "the detached child finishes and records a verdict with no log path"
}

test_a_failing_detached_child_records_code_log_and_reason() {
  local home out
  home=$(detach_home)
  env -u FM_INLINE FM_HOME="$home" "$home/bin/fixture.sh" crash
  await_detach_result "$home" || fail "a failing child recorded nothing, which reads as success"
  out=$(detach_results "$home")
  assert_contains "$out" "exit 7" "the failure line did not carry the exit code"
  assert_contains "$out" "log:" "the failure line did not carry its log path"
  assert_contains "$out" "error: deliberate failure" \
    "the failure line did not inline the reason, so firstmate would need a read call"
  pass "a failing detached child records its code, its log and its reason"
}

test_a_signalled_detached_child_still_records_a_line() {
  local home
  home=$(detach_home)
  env -u FM_INLINE FM_HOME="$home" "$home/bin/fixture.sh" signal
  await_detach_result "$home" || fail "a signalled child recorded nothing, which reads as success"
  assert_contains "$(detach_results "$home")" "exit " \
    "a child that died on a signal left no exit code behind"
  pass "a detached child killed by a signal still records a line"
}

test_the_detached_child_survives_a_kill_of_its_parents_group() {
  local home leader
  home=$(detach_home)
  # The parent leads its own process group so the group can be signalled without
  # touching the runner. If the child were still in that group - the pre-setsid
  # shape that cost the watcher 107 kills - this would take it too.
  setsid env -u FM_INLINE FM_HOME="$home" "$home/bin/fixture.sh" slow &
  leader=$!
  sleep 0.5
  kill -TERM -"$leader" 2>/dev/null || true
  await_detach_result "$home" || fail "killing the parent's process group killed the detached work"
  assert_contains "$(detach_results "$home")" "merged: slow finished" \
    "the detached work did not run to completion after its parent's group was killed"
  pass "the detached child survives a kill of its parent's process group"
}

test_the_inline_marker_runs_the_detachable_body_in_place() {
  local home out
  home=$(detach_home)
  out=$(FM_INLINE=1 FM_HOME="$home" "$home/bin/fixture.sh" ok 2>&1)
  assert_contains "$out" "merged: https://example/pr/1" \
    "the inline marker did not run the body in the caller's own process"
  [ ! -s "$home/state/.wake-results" ] \
    || fail "an inline run recorded a results line, which belongs to the detached child alone"
  pass "the inline marker runs the body in place and records nothing"
}

test_stdin_reaches_the_detached_child_when_the_script_asks() {
  local home
  home=$(detach_home)
  printf 'piped instruction\n' \
    | env -u FM_INLINE FIXTURE_READS_STDIN=1 FM_HOME="$home" "$home/bin/fixture.sh" stdin
  await_detach_result "$home" || fail "the stdin-reading child recorded nothing"
  assert_contains "$(detach_results "$home")" "merged: read [piped instruction]" \
    "the piped input did not survive the handover to the detached child"
  pass "stdin reaches the detached child when the script asks for it"
}

test_detach_logs_are_pruned_to_the_configured_limit() {
  local home keep count i
  home=$(detach_home)
  keep=3
  mkdir -p "$home/state/.detach"
  for i in $(seq 1 $((keep * 3))); do
    : > "$home/state/.detach/stale-$i.log"
  done
  env -u FM_INLINE FM_DETACH_LOG_KEEP="$keep" FM_HOME="$home" "$home/bin/fixture.sh" ok
  await_detach_result "$home" || fail "the pruning run recorded no verdict"
  count=$(find "$home/state/.detach" -maxdepth 1 -type f -name '*.log' | wc -l | tr -d '[:space:]')
  # The ceiling is whatever was configured for this run plus the run's own log,
  # which is written after pruning - never a number that happened to work.
  [ "$count" -le "$((keep + 1))" ] \
    || fail "pruning left $count logs with the limit set to $keep"
  pass "detach logs are pruned to the configured limit"
}

test_every_script_sourcing_the_detach_library_also_calls_it
test_a_detaching_dry_run_still_prints_its_report
test_a_plain_call_returns_before_detached_work_finishes
test_a_detaching_parent_prints_nothing
test_the_detached_child_finishes_and_records_its_verdict
test_a_failing_detached_child_records_code_log_and_reason
test_a_signalled_detached_child_still_records_a_line
test_the_detached_child_survives_a_kill_of_its_parents_group
test_the_inline_marker_runs_the_detachable_body_in_place
test_stdin_reaches_the_detached_child_when_the_script_asks
test_detach_logs_are_pruned_to_the_configured_limit
test_a_watcher_side_pr_check_stays_in_the_callers_own_process
test_a_firstmate_side_pr_check_detaches_and_reports_its_arm
test_a_detached_teardown_refusal_reaches_firstmate_as_a_failure_line
test_the_default_result_selector_matches_every_detached_verdict_shape
