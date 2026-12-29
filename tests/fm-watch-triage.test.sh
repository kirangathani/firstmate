#!/usr/bin/env bash
# tests/fm-watch-triage.test.sh - the always-on wake triage built into
# bin/fm-watch.sh and the shared classifier (bin/fm-classify-lib.sh). The watcher
# now absorbs the benign majority of wakes in bash and exits ONLY on an actionable
# wake, so firstmate's LLM re-arms once per actionable event instead of once per
# wake. These tests cover the classifier predicates as pure functions, then drive
# a real fm-watch.sh subprocess to assert the behavioral contract:
# provably-working no-verb wakes absorbed (no exit, no queue entry, suppressor
# advanced, beacon fresh), stopped-crew no-verb wakes surfaced (queue + exit),
# provably-working stale panes absorbed-then-escalated past the threshold,
# terminal-looking stale status lines overridden by an active run, the heartbeat
# backstop fail-safe, and afk coherence (no double-triage while the away-mode
# daemon owns supervision).
#
# Daemon-side classification/injection lives in fm-daemon.test.sh; watcher/lock
# liveness in fm-watcher-lock.test.sh; the durable-queue safety matrix in
# fm-wake-queue.test.sh.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"

WATCH="$ROOT/bin/fm-watch.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-triage-tests)
# Resolved once: the platform helpers below run on every beacon poll, so a
# per-call `uname` fork would cost more than the stat it selects.
UNAME_S=$(uname)

# Common watcher knobs: tight poll/grace, no check or heartbeat cadence unless a
# test overrides them, so a test only exercises the path it targets. FM_CREW_STATE_BIN
# The extras go through env(1), not straight into the prefix: a quoted expansion
# is a command word by the time bash looks for assignments, so "$@" alone made
# the first extra the command and the watcher never ran.
# points at the case's hermetic fake fm-crew-state.sh (installed by make_case) so the
# absorb-only-when-provably-working triage reads a canned verdict; a test fixes that
# verdict via FM_FAKE_CREW_STATE in its environment before calling watch_bg.
watch_bg() {  # <state> <fakebin> <out> [extra env assignments...]
  local state=$1 fakebin=$2 out=$3
  shift 3
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 env "$@" "$WATCH" > "$out" &
}

# Wait up to <limit> 0.1s ticks while <pid> stays alive; 0 if still alive, 1 if it
# died. Only test_beacon_stays_fresh_while_absorbing still uses this: it is the
# test that ESTABLISHES the beacon-per-cycle premise wait_cycle depends on, so it
# must not synchronize on the beacon itself. Everywhere else, prefer wait_cycle.
wait_live() {
  local pid=$1 limit=${2:-30} i=0
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.1
    i=$((i + 1))
  done
  return 0
}

# Wait for the watcher to prove it completed a whole poll cycle without exiting,
# bounded by the same <limit> 0.1s ticks the flat wait used. Returns 1 as soon as
# <pid> dies, 0 otherwise - a drop-in replacement for wait_live's contract.
#
# bin/fm-watch.sh touches $STATE/.last-watcher-beat once at the TOP of every poll
# cycle, unconditionally and before any triage (AGENTS.md's state/ inventory; the
# touch is the first statement of the main loop), and wake() exits from the middle
# of a cycle. So the beacon is the positive signal these absorbed-wake assertions
# want - but ONE advance is not enough, because it only marks a cycle starting and
# that very cycle may still be about to surface and exit. TWO advances after the
# trigger was armed do prove it: the first opens a cycle whose scan necessarily
# sees the armed trigger, and the second cannot happen unless that cycle ran all
# the way to the bottom of the loop without exiting. That pair is one <cycles>.
#
# If the beacon never gets there within <limit>, fall back to the old verdict
# ("still alive at the ceiling") rather than failing, so a watcher that is merely
# slow under load is judged exactly as it was before. The ceiling keeps both its
# value and its meaning; the beacon only lets a healthy watcher finish early on
# evidence instead of on a timer.
wait_cycle() {  # <pid> <state> [limit-ticks] [complete-cycles]
  local pid=$1 state=$2 limit=${3:-30} cycles=${4:-1} i=0 seen=0 last cur
  last=$(beacon_stamp "$state")
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    cur=$(beacon_stamp "$state")
    if [ -n "$cur" ] && [ "$cur" != "$last" ]; then
      last=$cur
      seen=$((seen + 1))
      if [ "$seen" -gt "$cycles" ]; then
        kill -0 "$pid" 2>/dev/null || return 1
        return 0
      fi
    fi
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || return 1
  return 0
}

wait_numeric_file() {
  local file=$1 limit=${2:-30} i=0 value
  while [ "$i" -lt "$limit" ]; do
    value=$(cat "$file" 2>/dev/null || true)
    case "$value" in
      ''|*[!0-9]*) ;;
      *) return 0 ;;
    esac
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# Portable mtime in epoch seconds. Platform-detected, never the `stat -f || stat -c`
# fallback (which writes a partial filesystem dump on Linux; see fm-watch.sh).
file_mtime() {
  if [ "$UNAME_S" = Darwin ]; then stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}

# Signature a primed .seen-* marker must hold so the per-poll signal scan does not
# fire on a pre-existing status (mirrors fm-watch.sh's stat_sig exactly).
seen_sig() {
  if [ "$UNAME_S" = Darwin ]; then stat -f '%z:%Fm' "$1" 2>/dev/null; else stat -c '%s:%Y' "$1" 2>/dev/null; fi
}

# Sub-second mtime of the watcher liveness beacon, empty when it does not exist
# yet. Whole seconds are too coarse to count advances against a 1s test poll, so
# this uses the fractional forms (GNU `%.9Y`, BSD `%Fm`) rather than file_mtime's.
beacon_stamp() {  # <state>
  if [ "$UNAME_S" = Darwin ]; then stat -f %Fm "$1/.last-watcher-beat" 2>/dev/null
  else stat -c %.9Y "$1/.last-watcher-beat" 2>/dev/null; fi
}

# TERM, then a bounded window, then force - never an unbounded `wait`.
#
# A watcher can genuinely survive SIGTERM, and this harness kills one after every
# case, so an unbounded wait here is a suite that hangs forever rather than a
# test that fails. `trap 'exit 1' HUP INT TERM` is not a guarantee: a trap body
# is RE-PARSED when the signal arrives (docs/crowsnest.md records the same bash
# behaviour biting a trap body directly), so a signal landing while the shell is
# mid-parse of a command substitution can make that body fail to parse -
# "trap: line 2: unexpected EOF while looking for matching )" - and the exit
# never runs. The watcher's poll loop expands several substitutions per cycle
# and the tests below run it at FM_POLL=1, so that window is hit in practice:
# observed 2026-08-12, one case left a watcher alive and the whole suite sat in
# `wait` behind it until the process was killed by hand.
#
# tests/fm-watcher-lock.test.sh's reap_background_jobs already resolved this the
# same way, with the same reasoning - "a cleanup that can hang is a second way to
# leave the box worse than it found it" - so this is that pattern, not a new one.
reap() {
  local pid=$1 i=0
  kill -TERM "$pid" 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# --- pure classifier predicates (fm-classify-lib.sh) ------------------------

test_signal_reason_is_actionable_classifier() {
  local dir state
  dir=$(make_case classify-signal); state="$dir/state"
  printf 'working: step 1\nworking: step 2\n' > "$state/a.status"
  signal_reason_is_actionable "$state/a.status" && fail "benign working: signal classified actionable"
  printf 'working: x\nneeds-decision: pick A or B\n' > "$state/b.status"
  signal_reason_is_actionable "$state/b.status" || fail "captain-relevant signal classified benign"
  : > "$state/c.turn-ended"
  signal_reason_is_actionable "$state/c.turn-ended" && fail "a bare turn-ended marker classified actionable"
  # Coalesced batch: one benign + one captain-relevant -> actionable.
  signal_reason_is_actionable "$state/a.status" "$state/b.status" || fail "coalesced benign+actionable not actionable"
  pass "signal_reason_is_actionable: benign absorbed, captain verbs and coalesced batches surfaced"
}

test_stale_is_terminal_classifier() {
  local dir state
  dir=$(make_case classify-stale); state="$dir/state"
  printf 'done: ready in branch fm/x\n' > "$state/term.status"
  stale_is_terminal "sess:fm-term" "$state" || fail "terminal stale status not classified terminal"
  fm_write_meta "$state/herdr-term.meta" "window=default:w1:p2" "backend=herdr"
  printf 'done: ready in branch fm/herdr\n' > "$state/herdr-term.status"
  stale_is_terminal "default:w1:p2" "$state" || fail "terminal herdr stale status not resolved through metadata"
  printf 'working: compiling\n' > "$state/nonterm.status"
  stale_is_terminal "sess:fm-nonterm" "$state" && fail "non-terminal stale classified terminal"
  stale_is_terminal "sess:fm-missing" "$state" && fail "stale with no status classified terminal"
  pass "stale_is_terminal: terminal status surfaces, non-terminal and no-status are benign"
}

test_scan_captain_relevant_statuses_classifier() {
  local dir state out
  dir=$(make_case classify-scan); state="$dir/state"
  printf 'working: a\n' > "$state/one.status"
  printf 'blocked: no perms\n' > "$state/two.status"
  printf 'done: PR https://x/y/pull/1\n' > "$state/three.status"
  out=$(scan_captain_relevant_statuses "$state")
  printf '%s' "$out" | grep -F "two.status" >/dev/null || fail "scan missed a blocked: status"
  printf '%s' "$out" | grep -F "three.status" >/dev/null || fail "scan missed a done: status"
  printf '%s' "$out" | grep -F "one.status" >/dev/null && fail "scan surfaced a benign working: status"
  pass "scan_captain_relevant_statuses lists only captain-relevant statuses"
}

test_classifier_primitives() {
  local dir state open activity
  dir=$(make_case classify-primitives); state="$dir/state"
  printf 'working: a\n\ndone: b\n\n' > "$state/x.status"
  [ "$(last_status_line "$state/x.status")" = "done: b" ] || fail "last_status_line did not return the last non-blank line"
  status_is_captain_relevant "done: b" || fail "done: not recognized as captain-relevant"
  status_is_captain_relevant "needs-decision [key=q1]: b" || fail "keyed needs-decision not recognized as captain-relevant"
  status_is_captain_relevant "working: b" && fail "working: wrongly recognized as captain-relevant"
  [ "$(window_to_task "sess:fm-fix-login-k3")" = "fix-login-k3" ] || fail "window_to_task did not strip session+fm- prefix"
  fm_write_meta "$state/herdr-task.meta" "window=default:w1:p2" "backend=herdr"
  [ "$(window_to_task "default:w1:p2" "$state")" = "herdr-task" ] || fail "window_to_task did not resolve opaque backend target through metadata"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "custom-verb: x" || fail "FM_CAPTAIN_RE override not honored"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "done: x" && fail "FM_CAPTAIN_RE override did not replace the default verb set"
  printf 'needs-decision: should docs mention [key=prose]?\nneeds-decision [key=q1]: real choice\nresolved: docs still mention [key=q1]\nneeds-decision [key=bad key]: malformed\n' > "$state/keys.status"
  open=$(status_open_decisions "$state/keys.status")
  printf '%s' "$open" | grep -F $'q1\t' >/dev/null \
    || fail "a key token in resolved note prose closed the keyed decision"
  printf '%s' "$open" | grep -F $'prose\t' >/dev/null \
    && fail "a key token in note prose changed the decision key"
  printf '%s' "$open" | grep -F $'bad key\t' >/dev/null \
    && fail "an invalid key slug entered the open-decision set"
  cat > "$state/activity.status" <<'EOF'
working [key=phase7]: Phase 7 started
working [key=phase6]: Phase 6 started
working [key=legal]: reviewing legal dependency
done [key=phase6]: Phase 6 completed
resolved [key=phase7]: Phase 7 completed and moved to Done
paused [key=legal]: awaiting external counsel
resolved [key=legal]: legal item returned to the queue
working [key=phase8]: Phase 8 started
EOF
  activity=$(status_open_activities "$state/activity.status")
  printf '%s' "$activity" | grep -F $'phase8\tworking\tPhase 8 started' >/dev/null \
    || fail "the current keyed working phase was not retained"
  printf '%s' "$activity" | grep -F $'phase7\t' >/dev/null \
    && fail "a keyed resolved event did not close the older working phase"
  printf '%s' "$activity" | grep -F $'phase6\t' >/dev/null \
    && fail "a same-key terminal event did not supersede the older working phase"
  printf '%s' "$activity" | grep -F $'legal\t' >/dev/null \
    && fail "a keyed resolved event did not close the declared pause"
  printf 'working: legacy start\ndone: legacy completion\n' > "$state/legacy-activity.status"
  [ -z "$(status_open_activities "$state/legacy-activity.status")" ] \
    || fail "a legacy terminal event did not supersede the default working phase"
  pass "classifier primitives: keyed decisions and activity phases, captain relevance, window-to-task, and overrides"
}

# crew_is_provably_working: the absorb-only-when-provably-working predicate. It is
# benign (absorb) ONLY when fm-crew-state.sh reports the crew as working from an
# actively-running pipeline step (source run-step) or a busy pane (source pane);
# everything else - a stale working: status-log line, a finished/parked/failed run,
# an unknown/torn-down crew, or an empty id - is NOT provable, so it surfaces. The
# fake fm-crew-state.sh (FM_CREW_STATE_BIN) returns a canned verdict per case.
test_crew_is_provably_working_classifier() {
  local dir fakebin
  dir=$(make_case provably-working); fakebin="$dir/fakebin"
  # Point the predicate at this case's hermetic fake and drive its verdict per case.
  # export marks the var for the fake subprocess; it is unset again at the end so it
  # cannot leak into a later test (every behavioral test sets its own verdict anyway).
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  crew_is_provably_working a || fail "active run-step not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  crew_is_provably_working a || fail "busy pane not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  ! crew_is_provably_working a || fail "stale status-log working: treated as provably working"
  FM_FAKE_CREW_STATE='state: done · source: run-step · checks green'
  ! crew_is_provably_working a || fail "finished run treated as provably working"
  FM_FAKE_CREW_STATE='state: parked · source: run-step · parked at review'
  ! crew_is_provably_working a || fail "parked run treated as provably working"
  FM_FAKE_CREW_STATE='state: failed · source: run-step · run failed'
  ! crew_is_provably_working a || fail "failed run treated as provably working"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  ! crew_is_provably_working a || fail "unknown crew treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: run-step · x'
  ! crew_is_provably_working "" || fail "empty id treated as provably working"
  unset FM_FAKE_CREW_STATE
  pass "crew_is_provably_working: only working+run-step/pane is provable; idle/finished/parked/failed/unknown surface"
}

# status_is_paused: the shared pause verb test both consumers read (so neither
# hardcodes the literal). Matches only the verb before the first colon, so a reason
# that merely mentions "paused" does not false-match, and a genuine blocker stays a
# blocker.
test_status_is_paused_classifier() {
  status_is_paused 'paused: holding for the upstream release' || fail "paused verb not recognized"
  status_is_paused '  paused:   waiting on a rate-limit reset' || fail "leading-space paused verb not recognized"
  status_is_paused 'blocked: the build is paused upstream' && fail "a blocked line mentioning paused false-matched"
  status_is_paused 'working: paused the animation loop' && fail "a working line mentioning paused false-matched"
  status_is_paused 'done: shipped' && fail "done classified as paused"
  status_is_paused '' && fail "empty line classified as paused"
  # A pause is deliberately NOT captain-relevant: it is a stop-nagging signal, not
  # work to keep surfacing.
  status_is_captain_relevant 'paused: holding for the upstream release' && fail "paused is captain-relevant (should not be)"
  status_is_paused_or_captain_held 'paused: holding for the upstream release' \
    || fail "declared pause not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'captain-held [key=route]: tracked by task-decision-route' \
    || fail "captain-held transfer not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'resolved [key=route]: captain answered' \
    && fail "resolved decision remained classed as captain-held"
  pass "status_is_paused: only the leading paused verb matches, and paused is not captain-relevant"
}

# crew_absorb_class: the single fm-crew-state.sh read that returns BOTH absorb
# reasons - working (active run/busy pane), paused (declared external wait), or none
# (surface it) - so the watcher's stale path gets both for one bounded call.
# crew_is_paused delegates to it exactly as crew_is_provably_working does.
test_crew_absorb_class_classifier() {
  local dir fakebin
  dir=$(make_case absorb-class); fakebin="$dir/fakebin"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  [ "$(crew_absorb_class a)" = working ] || fail "active run-step not classed working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  [ "$(crew_absorb_class a)" = working ] || fail "busy pane not classed working"
  FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting upstream'
  [ "$(crew_absorb_class a)" = paused ] || fail "declared pause not classed paused"
  crew_is_paused a || fail "crew_is_paused did not recognize a paused verdict"
  ! crew_is_provably_working a || fail "a paused crew was treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  [ "$(crew_absorb_class a)" = none ] || fail "stale working: status-log classed absorbable"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  [ "$(crew_absorb_class a)" = none ] || fail "unknown crew classed absorbable"
  ! crew_is_paused a || fail "unknown crew classed paused"
  [ "$(crew_absorb_class "")" = none ] || fail "empty id not classed none"
  unset FM_FAKE_CREW_STATE
  pass "crew_absorb_class: working/paused/none from one read; crew_is_paused and crew_is_provably_working agree"
}

# signal_crew_provably_working: a no-verb "signal:" wake is benign ONLY when EVERY
# task it references is provably working; if any crew has stopped, or no task can be
# resolved, it surfaces. Files map to ids by stripping .status / .turn-ended.
test_signal_crew_provably_working_classifier() {
  local dir fakebin state
  dir=$(make_case signal-provably-working); fakebin="$dir/fakebin"; state="$dir/state"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE_a='state: working · source: run-step · running'
  export FM_FAKE_CREW_STATE_b='state: done · source: run-step · run passed'
  signal_crew_provably_working "$state/a.status" "$state/a.turn-ended" \
    || fail "a single provably-working crew (status+turn-end) was not benign"
  ! signal_crew_provably_working "$state/a.status" "$state/b.turn-ended" \
    || fail "a coalesced batch including a stopped crew was treated as benign"
  ! signal_crew_provably_working "$state/b.turn-ended" \
    || fail "a stopped crew's bare turn-end was treated as benign"
  ! signal_crew_provably_working "$state/a.meta" \
    || fail "a non-signal file resolved to a benign verdict"
  ! signal_crew_provably_working \
    || fail "an empty signal file list was treated as benign"
  unset FM_FAKE_CREW_STATE_a FM_FAKE_CREW_STATE_b
  pass "signal_crew_provably_working: benign only when every referenced crew is provably working"
}

# --- benign wakes are absorbed ONLY when the crew is provably working ---------

test_provably_working_signal_absorbed() {
  local dir state fakebin out status_file pid
  dir=$(make_case provably-working-signal); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # The crew's pipeline is in an actively-running step: positive evidence it is
  # still working, so a no-verb working: signal is absorbed (the original low-churn
  # case during a long validation).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher exited for a working: signal whose crew is provably working (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "provably-working signal printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "provably-working signal enqueued a durable wake record"
  [ -s "$state/.seen-task_status" ] || fail "provably-working signal did not advance its .seen-* suppressor"
  [ -e "$state/.last-watcher-beat" ] || fail "watcher beacon was not touched while absorbing"
  reap "$pid"
  pass "a no-verb signal whose crew is provably working is absorbed (no exit, no queue, suppressor advanced, beacon present)"
}

test_turn_ended_provably_working_absorbed() {
  local dir state fakebin out pid
  dir=$(make_case turn-ended-working); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  : > "$state/task.turn-ended"
  # A busy pane is the second form of positive evidence (covers a queued
  # continuation right after the turn-end).
  export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  # Pinned wide so this case exercises the absorb and not the quiet window: the
  # window's default is derived from the poll and grace, which this harness sets
  # to a second each, so a marker would age past it while the watcher was still
  # lingering and surface for a reason this case is not about.
  watch_bg "$state" "$fakebin" "$out" FM_TURN_END_QUIET_SECS=3600
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher exited for a turn-end whose crew is provably working (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "provably-working turn-end printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "provably-working turn-end enqueued a durable wake record"
  reap "$pid"
  pass "a bare turn-end whose crew is provably working (busy pane) is absorbed"
}

# --- a BARE turn-end is absorbed until it has gone quiet ----------------------
# A turn-end marker with no status line beside it carries nothing to act on: the
# wake it makes says only that a turn ended, which is what the captain measured on
# 2026-09-17 and asked to stop paying a notification for. It is absorbed inside
# TURN_END_QUIET_SECS however the crew reads, and the pane-stale layer owns the
# crew it describes from there - including the swallowed finish, which reaches
# firstmate as a `stale:` wake carrying the pane instead of as a bare turn-end
# carrying nothing.

test_bare_turn_ended_absorbed_inside_the_quiet_window() {
  local dir state fakebin out pid
  dir=$(make_case turn-ended-bare); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  : > "$state/task.turn-ended"
  # The crew is NOT provably working - the reading that used to surface this on
  # its own - so this case is exactly the one the new rule changes.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  watch_bg "$state" "$fakebin" "$out" FM_TURN_END_QUIET_SECS=3600
  pid=$!
  if ! wait_cycle "$pid" "$state" 40; then
    reap "$pid"; fail "watcher exited for a bare turn-end inside the quiet window (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a bare turn-end inside the quiet window printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "a bare turn-end inside the quiet window enqueued a durable wake record"
  [ -s "$state/.seen-task_turn-ended" ] || fail "the absorbed bare turn-end did not advance its .seen-* suppressor"
  grep -F 'absorbed bare turn-end' "$state/.watch-triage.log" >/dev/null \
    || fail "the absorbed bare turn-end was not logged as one: $(cat "$state/.watch-triage.log" 2>/dev/null)"
  reap "$pid"
  pass "a bare turn-end inside the quiet window is absorbed (no exit, no queue, suppressor advanced)"
}

test_turn_ended_beside_a_status_write_is_not_bare() {
  local dir state fakebin out drain_out pid
  dir=$(make_case turn-ended-with-status); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  # A no-verb status line beside the marker. The batch is not bare, so it falls
  # through to the provably-working read exactly as it always did: the crew has
  # stopped, so it surfaces. This is the "unless a status line accompanies it"
  # half of the rule, and it is what keeps a crew's own words reaching firstmate.
  printf 'working: compiling step 2\n' > "$state/task.status"
  : > "$state/task.turn-ended"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  watch_bg "$state" "$fakebin" "$out" FM_TURN_END_QUIET_SECS=3600
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher absorbed a turn-end that arrived beside a status write"
  grep -F "signal: " "$out" >/dev/null || fail "watcher did not print the surfaced signal"
  grep -F "$state/task.status" "$out" >/dev/null || fail "the surfaced reason did not name the status file"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced batch failed"
  grep "$(printf '\tsignal\ttask.status\t')" "$drain_out" >/dev/null || fail "the accompanying status write was not queued"
  pass "a turn-end that arrives beside a status write is not bare and still surfaces"
}

# --- a no-verb signal whose crew is NOT provably working SURFACES -------------
# This is the swallowed-finish fix: a crew that finished (or stopped and waits)
# reports its final turn-end with no captain-relevant status and no running
# pipeline, so the wake must surface instead of being absorbed.
# Since 2026-09-17 a BARE turn-end must also have gone quiet past
# TURN_END_QUIET_SECS, which this case forces with a zero window; the case above
# covers the same crew inside the window.

test_turn_ended_not_working_surfaced() {
  local dir state fakebin out drain_out pid
  dir=$(make_case turn-ended-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  : > "$state/task.turn-ended"
  # No running pipeline, no busy pane: the crew has stopped (e.g. it finished via
  # an interactive menu and wrote no done: status). Default unknown verdict.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  watch_bg "$state" "$fakebin" "$out" FM_TURN_END_QUIET_SECS=0
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface a turn-end whose crew is not provably working"
  grep -F "signal: $state/task.turn-ended" "$out" >/dev/null || fail "watcher did not print the surfaced turn-end signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced turn-end failed"
  # The record is keyed by the file's name and its payload carries the task id,
  # not the path: a wake exists to say WHO said what (the watcher's own reason
  # line above still names the paths, and that is what classifies a cycle).
  grep "$(printf '\tsignal\ttask.turn-ended\t')" "$drain_out" >/dev/null || fail "surfaced turn-end was not queued"
  pass "a bare turn-end whose crew is not provably working is surfaced (the swallowed-finish fix)"
}

test_working_note_not_working_surfaced() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case working-note-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # A non-no-mistakes crew (no run) whose pane went idle: fm-crew-state falls back
  # to the stale working: status-log line. That is NOT positive evidence, so the
  # wake must surface - these users must never be left hanging.
  export FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling step 2'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface a working: note whose crew has no running pipeline and an idle pane"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the surfaced working: signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced working: note failed"
  grep "$(printf '\tsignal\t%s\t' "$(basename "$status_file")")" "$drain_out" >/dev/null || fail "surfaced working: note was not queued"
  [ -s "$state/.seen-task_status" ] || fail "surfaced working: note did not advance its .seen-* suppressor"
  pass "a no-verb working: note whose crew is idle with no running pipeline is surfaced"
}

# --- actionable wakes are surfaced (queue + exit) ---------------------------

test_actionable_signal_surfaced() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case actionable-signal); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: setup\nneeds-decision: pick A or B\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not exit for an actionable needs-decision signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the actionable signal reason"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the actionable signal failed"
  grep "$(printf '\tsignal\t%s\t' "$(basename "$status_file")")" "$drain_out" >/dev/null || fail "actionable signal was not queued"
  [ -s "$state/.hb-surfaced-task" ] || fail "actionable signal did not record the surfaced marker"
  pass "captain-relevant signal is surfaced (queue + exit) and marked surfaced"
}

# THE RECORDED PR FACT FOLLOWS THE TASK. A task shipping several PRs under one
# id reports each one on the same status log, and until the watcher recorded it
# the `pr=` in state/<id>.meta only moved when somebody ran bin/fm-pr-check.sh by
# hand. Measured 2026-09-16 on fm-lock-lineage-fix-l8 (seven PRs): the record
# still named the merged PR 95 hours after the worker reported PR 96, so the
# fleet view drew a merged PR beside a task that had moved on, and the merge poll
# armed for PR 95 kept reporting it merged at every sweep.
#
# The wake itself is unchanged and still surfaces; this asserts the fact and the
# poll moved WITH it, and that the automatic record did not ack the report - the
# captain-facing relay is what the unactioned alarm exists to force.
test_reported_pr_moves_the_recorded_fact_and_the_poll() {
  local dir state fakebin out status_file pid
  dir=$(make_case reported-pr); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  # No worktree= recorded, so nothing here reaches gh at all: the PR head is
  # simply unknown, which is already the state bin/fm-pr-check.sh records under.
  fm_write_meta "$state/task.meta" "window=sess:fm-task" "kind=ship" "mode=direct-PR"
  printf 'pr=https://github.com/o/r/pull/95\n' >> "$state/task.meta"
  printf 'working: shipping step 3\n' > "$status_file"
  printf '%s' "$(seen_sig "$status_file")" > "$state/.seen-task_status"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  printf 'done: PR https://github.com/o/r/pull/96 (step 4 of 7)\n' >> "$status_file"
  wait_for_exit "$pid" 150 || fail "watcher did not surface the reported PR signal"
  grep -F "pr=https://github.com/o/r/pull/96" "$state/task.meta" >/dev/null \
    || fail "the recorded PR did not follow the worker's done: PR line"
  grep -F "pr=https://github.com/o/r/pull/95" "$state/task.meta" >/dev/null \
    && fail "the previous PR stayed on the record beside the one the task moved on to"
  [ -e "$state/task.check.sh" ] || fail "the merge poll was not armed for the reported PR"
  grep -F "pull/96" "$state/task.pr-poll" >/dev/null \
    || fail "the merge poll does not watch the PR the task moved on to"
  grep -F "pull/95" "$state/task.pr-poll" >/dev/null \
    && fail "the previous PR's merge poll was left firing beside the new one"
  [ ! -e "$state/task.acted" ] \
    || fail "the automatic record acked the report and silenced the captain-facing relay"
  pass "a reported PR moves the recorded fact and the merge poll with it"
}

# THE PR IS RECORDED WHEN IT OPENS, from a line the watcher ABSORBS. A busy
# direct-PR worker reports its PR with a `working:` line long before CI or any
# `done:`, and that is exactly the no-verb signal triage absorbs. The line below
# is the real one from state/nm-behavior-review-replay.status (2026-12-01,
# kirangathani/no-mistakes#10), whose task went unrecorded through its merge
# because only `done: PR` was read and absorbed lines recorded nothing.
test_open_time_pr_report_is_recorded_while_absorbed() {
  local dir state fakebin out status_file pid
  dir=$(make_case open-time-pr); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  fm_write_meta "$state/task.meta" "window=sess:fm-task" "kind=ship" "mode=direct-PR"
  printf '[t=1796144577] working: deep first review implemented with focused tests; answer key frozen; starting blind replay\n' > "$status_file"
  printf '%s' "$(seen_sig "$status_file")" > "$state/.seen-task_status"
  export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  printf '[t=1796146467] working: PR https://github.com/kirangathani/no-mistakes/pull/10 open; replay single arm done, deep arm running\n' >> "$status_file"
  if ! wait_cycle "$pid" "$state" 150 3; then
    reap "$pid"; fail "watcher exited for an open-time PR report from a busy worker (should absorb): $(cat "$out")"
  fi
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  [ ! -s "$out" ] || fail "the open-time PR report woke firstmate instead of being absorbed: $(cat "$out")"
  grep -qxF "pr=https://github.com/kirangathani/no-mistakes/pull/10" "$state/task.meta" \
    || fail "the PR the worker reported at open time was not recorded"
  grep -F "kirangathani" "$state/task.pr-poll" >/dev/null \
    || fail "the merge poll was not armed for the PR reported at open time"
  [ ! -e "$state/task.acted" ] || fail "recording the open-time PR acked the task"
  pass "an absorbed working: PR line records the PR and arms its merge poll at open time"
}

test_terminal_stale_surfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-done"
  printf 'finished, awaiting review' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/done.meta"
  printf 'done: PR https://example.test/pr/3\n' > "$state/done.status"
  sig=$(seen_sig "$state/done.status"); printf '%s' "$sig" > "$state/.seen-done_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "finished, awaiting review")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not exit for a stale pane on a terminal status"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the terminal stale wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the terminal stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "terminal stale was not queued"
  pass "a stale pane sitting on a terminal status is surfaced (queue + exit)"
}

# --- stale pane, STALE terminal status overridden by an active run: absorbed ---
# Regression for the 2026-07 herdr false-surface incidents: a crew's own status
# log gets no new entry once firstmate hands it to a no-mistakes validation
# (AGENTS.md's sparse status-reporting contract), so the log keeps showing its
# pre-validation "done:" line as the LAST line for the run's entire (possibly
# many-minutes) duration. stale_is_terminal alone has no run-step awareness and
# would treat that leftover as still-current every time the pane goes quiet,
# immediately surfacing a crew that is actively validating. crew_is_provably_working
# must get a chance to override a captain-relevant-but-stale status line, exactly
# as it already does for a plain non-terminal one.
test_stale_terminal_status_overridden_by_active_run() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale-overridden); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-validating"
  printf 'no-mistakes axi run: validating...' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/validating.meta"
  # The crew reported done BEFORE firstmate triggered no-mistakes validation;
  # this line never gets superseded by a newer status-log entry while the
  # pipeline itself runs.
  printf 'done: implementation complete, ready to validate\n' > "$state/validating.status"
  sig=$(seen_sig "$state/validating.status"); printf '%s' "$sig" > "$state/.seen-validating_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "no-mistakes axi run: validating...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Phase A: a high escalation threshold means the first sighting is absorbed,
  # not surfaced, despite the captain-relevant "done:" status-log line.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher exited for a stale terminal-looking status the run-step overrides (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "the overridden stale terminal status printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "the overridden stale terminal status enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ -s "$state/.stale-since-$key" ] || fail "stale-since escalation timer was not recorded on absorb"
  [ ! -e "$state/.hb-surfaced-validating" ] || fail "an absorbed wake must not mark the status line as surfaced"
  reap "$pid"

  # Phase B: backdate the idle timer past the threshold; the run genuinely
  # wedges and the next poll escalates exactly like the non-terminal case.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not escalate an overridden stale terminal status past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "escalation did not flag a possible wedge"
  unset FM_FAKE_CREW_STATE
  pass "a stale terminal-looking status is overridden and absorbed while a run is actively working, then wedge-escalated"
}

# --- non-terminal stale, crew provably working: absorbed, then wedge-escalated ---
# A provably-working crew (an actively-running pipeline) legitimately sits on a
# static pane (e.g. waiting on CI), so a non-terminal stale is absorbed and only
# the wedge timer eventually escalates it - the low-churn behavior preserved.

test_nonterminal_stale_provably_working_absorbed_then_escalated() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-working); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-quiet"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet.meta"
  # Non-terminal status, and prime .seen-* so the signal scan does not pre-empt
  # the stale path.
  printf 'working: still compiling\n' > "$state/quiet.status"
  sig=$(seen_sig "$state/quiet.status"); printf '%s' "$sig" > "$state/.seen-quiet_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · ci running'

  # Phase A: a high escalation threshold means the first sighting is absorbed.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher exited for a fresh provably-working non-terminal stale (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "fresh provably-working stale printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "fresh provably-working stale enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ -s "$state/.stale-since-$key" ] || fail "stale-since escalation timer was not recorded on absorb"
  reap "$pid"

  # Phase B: backdate the idle timer past the threshold; the next run escalates.
  # (The subsequent-sight timer path does not re-read the crew state.)
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not escalate a provably-working non-terminal stale past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "escalation did not flag a possible wedge"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer was not cleared after escalation"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the wedge escalation failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "wedge escalation was not queued"
  pass "provably-working non-terminal stale is absorbed on first sight, then wedge-escalated past the threshold"
}

# --- stale pane frozen at a provider usage-limit dialog: surfaced with the
#     dialog evidence, outranking the provably-working absorb path -------------
# 2026-08-02: two live crewmates froze at claude's usage-limit dialog and sat
# undetected, because a frozen dialog pane and a pane legitimately waiting on a
# long test run produce the same generic stale signal. The dialog phrases
# matched here are the signatures recorded from live claude panes (the
# 2026-07-14 poller's DIALOG set, re-observed in the 2026-08-02 incident); the
# surrounding fixture lines are neutral filler, since the detector's contract
# is phrase presence anywhere in the bounded capture, not pane layout.

test_stale_limit_dialog_surfaced_despite_provably_working() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case limit-dialog-stale); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-limited"
  printf 'You have reached your usage limit.\nWhat do you want to do?\n> 1. Stop and wait for limit reset\n  2. Upgrade your plan\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/limited.meta"
  # Non-terminal status, .seen-* primed so the signal scan does not pre-empt
  # the stale path.
  printf 'working: implementing\n' > "$state/limited.status"
  sig=$(seen_sig "$state/limited.status"); printf '%s' "$sig" > "$state/.seen-limited_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "$(cat "$capture_file")")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's run-step reads as actively working: exactly the state that let
  # the real freeze hide. The visible dialog must outrank it.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · ci running'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface a limit-dialog stale despite a provably-working run-step"
  grep -F "usage-limit dialog visible" "$out" >/dev/null || fail "limit-dialog stale did not carry the dialog evidence in its wake reason"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor was not advanced on the dialog surface"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the dialog surface failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "usage-limit dialog" >/dev/null || fail "the dialog wake was not queued with its evidence"
  unset FM_FAKE_CREW_STATE
  pass "a stale pane showing the usage-limit dialog surfaces with the dialog evidence, outranking the provably-working absorb"
}

# A crew that DECLARED its limit wait (paused:) already told firstmate about
# the dialog, so the dialog path must not re-escalate it; whatever the pause
# machinery decides, the wake must not carry the dialog reason.
test_stale_limit_dialog_respects_declared_pause() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case limit-dialog-paused); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-limitwait"
  printf 'You have reached your usage limit.\nWhat do you want to do?\n> 1. Stop and wait for limit reset\n  2. Upgrade your plan\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/limitwait.meta"
  printf 'paused: waiting for the 19:20 usage-limit reset\n' > "$state/limitwait.status"
  sig=$(seen_sig "$state/limitwait.status"); printf '%s' "$sig" > "$state/.seen-limitwait_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "$(cat "$capture_file")")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  # The pause machinery may absorb (watcher stays live) or surface a plain
  # stale for a live gate; either way the dialog reason must not appear.
  if ! wait_live "$pid" 20; then
    wait "$pid" 2>/dev/null || true
  fi
  reap "$pid"
  grep -F "usage-limit dialog" "$out" >/dev/null && fail "a declared limit pause was re-escalated with the dialog reason"
  unset FM_FAKE_CREW_STATE
  pass "a declared limit pause is never re-escalated through the dialog path"
}

# --- a captain-exempt task's stale is absorbed on the bounded cadence --------
#
# A task the captain has signed out of monitoring was still surfacing a stale
# wake every poll, spending an arm on a pane nobody was going to act on - which
# is what the exemption already said. It absorbs on the same bounded cadence a
# declared pause uses, so a forgotten exemption still re-surfaces once a window.
# The signature is the authority: an unsigned record is not an exemption, which
# tests/fm-unactioned-guard.test.sh owns and is not re-asserted here.

# Sign a real exemption for <id> in <home>, through the owner that mints them.
# A hand-written record would be rejected by design, so this must go through
# bin/fm-monitor.sh exactly as the captain's own command does.
grant_exemption() {  # <home-dir> <id> <reason>
  local home=$1 id=$2 reason=$3
  mkdir -p "$home/config"
  head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$home/config/ci-waiver-secret"
  chmod 600 "$home/config/ci-waiver-secret"
  FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-monitor.sh" --exempt "$id" --reason "$reason" >/dev/null 2>&1 \
    || fail "could not mint a signed exemption for $id"
  [ -f "$home/state/$id.monitor-exempt" ] || fail "no exemption record was written for $id"
}

# The fixture both cases share: an exempt task on a stale pane whose crew reads
# as stopped, which is precisely the shape that used to surface every cycle.
setup_exempt_stale_case() {  # <case-name> -> sets EX_DIR EX_STATE EX_FAKEBIN EX_WINDOW EX_KEY EX_HASH EX_CAPTURE
  local name=$1 sig
  EX_DIR=$(make_case "$name"); EX_STATE="$EX_DIR/state"; EX_FAKEBIN="$EX_DIR/fakebin"
  EX_CAPTURE="$EX_DIR/pane.txt"
  EX_WINDOW="test:fm-exempted"
  printf 'idle composer, captain is driving this one' > "$EX_CAPTURE"
  printf 'window=%s\nkind=ship\n' "$EX_WINDOW" > "$EX_STATE/exempted.meta"
  printf 'working: captain took this over by hand\n' > "$EX_STATE/exempted.status"
  sig=$(seen_sig "$EX_STATE/exempted.status")
  printf '%s' "$sig" > "$EX_STATE/.seen-exempted_status"
  EX_KEY=$(printf '%s' "$EX_WINDOW" | tr ':/.' '___')
  EX_HASH=$(hash_text "$(cat "$EX_CAPTURE")")
  printf '%s' "$EX_HASH" > "$EX_STATE/.hash-$EX_KEY"
  printf '1\n' > "$EX_STATE/.count-$EX_KEY"
  grant_exemption "$EX_DIR" exempted "the captain is driving this window himself"
}

test_exempt_stale_absorbed() {
  local out drain_out pid
  setup_exempt_stale_case exempt-stale-absorbed
  out="$EX_DIR/watch.out"; drain_out="$EX_DIR/drain.out"
  # Stopped crew: without the exemption this surfaces immediately, which is what
  # test_nonterminal_stale_not_working_surfaced above pins.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  # A re-surface window far longer than this test runs, so the only thing that
  # can end the watcher here is a surface the exemption should have absorbed.
  PATH="$EX_FAKEBIN:$PATH" FM_FAKE_TMUX_WINDOW="$EX_WINDOW" FM_FAKE_TMUX_CAPTURE="$EX_CAPTURE" \
    FM_STATE_OVERRIDE="$EX_STATE" FM_CONFIG_OVERRIDE="$EX_DIR/config" \
    FM_CREW_STATE_BIN="$EX_FAKEBIN/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS=999999 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_cycle "$pid" "$EX_STATE" 40 2 \
    || fail "watcher exited on an exempt task's stale instead of absorbing it"
  reap "$pid"
  [ ! -s "$EX_STATE/.wake-queue" ] || {
    FM_STATE_OVERRIDE="$EX_STATE" "$DRAIN" > "$drain_out" 2>/dev/null || true
    fail "an exempt task's stale was queued: $(cat "$drain_out")"
  }
  unset FM_FAKE_CREW_STATE
  pass "a captain-exempt task's stale pane is absorbed instead of surfaced"
}

# The captain's ruling, 2026-12-01, superseding the bounded recheck this case
# used to pin: "Captain-driven agents notify themselves ... Watcher doesn't do
# it." So even past the re-surface window its pane is never captured at all.
test_exempt_stale_resurfaces_after_the_cadence() {
  local out pid
  setup_exempt_stale_case exempt-stale-resurface
  out="$EX_DIR/watch.out"
  : > "$EX_DIR/captures.log"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$EX_FAKEBIN:$PATH" FM_FAKE_TMUX_WINDOW="$EX_WINDOW" FM_FAKE_TMUX_CAPTURE="$EX_CAPTURE" \
    FM_FAKE_TMUX_CAPTURE_LOG="$EX_DIR/captures.log" \
    FM_STATE_OVERRIDE="$EX_STATE" FM_CONFIG_OVERRIDE="$EX_DIR/config" \
    FM_CREW_STATE_BIN="$EX_FAKEBIN/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS=0 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_cycle "$pid" "$EX_STATE" 40 2 \
    || fail "an exempt task past the re-surface window woke firstmate: $(cat "$out")"
  reap "$pid"
  [ ! -s "$EX_STATE/.wake-queue" ] || fail "an exempt task was queued for firstmate: $(cat "$EX_STATE/.wake-queue")"
  [ ! -s "$EX_DIR/captures.log" ] || fail "the watcher captured a captain-driven pane: $(cat "$EX_DIR/captures.log")"
  unset FM_FAKE_CREW_STATE
  pass "a captain-exempt task is never re-surfaced and its pane is never captured, even past the re-surface window"
}

# --- non-terminal stale, crew NOT provably working: surfaced immediately ------
# The key requirement: a crew with no running pipeline that has gone quiet (and is
# not busy) has stopped - it may be done via interactive menus, waiting, or wedged.
# It must surface at once, never wait out the wedge timer, so these users (a
# non-no-mistakes crew, or any crew with no running pipeline) are never left hanging.

test_nonterminal_stale_not_working_surfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-stopped"
  printf 'idle prompt, finished' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/stopped.meta"
  # Non-terminal status (the crew never wrote a captain-relevant verb), .seen-*
  # primed so the signal scan does not pre-empt the stale path.
  printf 'working: implementing\n' > "$state/stopped.status"
  sig=$(seen_sig "$state/stopped.status"); printf '%s' "$sig" > "$state/.seen-stopped_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle prompt, finished")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # No running pipeline; the pane is idle. NOT provably working.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'

  # Even with a high wedge threshold, a not-provably-working stale surfaces at once.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface a not-provably-working non-terminal stale at once"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the immediate stale wake"
  grep -F "possible wedge" "$out" >/dev/null && fail "an immediate stopped-crew stale was mislabeled a wedge"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor was not advanced on surface"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer should not be set when surfacing immediately"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the immediate stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "immediate stale wake was not queued"
  pass "a not-provably-working non-terminal stale is surfaced immediately (never left to wait out the timer)"
}

# --- non-terminal stale, crew DECLARED a pause: absorbed, re-surfaced on a long
#     cadence, never wedge-escalated ------------------------------------------
# The live 2026-07-09/10 case: a crew intentionally held awaiting an upstream tool
# release (paused: ...) whose idle pane tripped repeated possible-wedge escalations
# all day. With the paused verb, its stale is absorbed like a working crew but never
# uses the wedge timer; it re-surfaces once past PAUSE_RESURFACE_SECS (anchored on
# the pause's own status-file age, so a churny idle pane cannot reset the cadence)
# for a recheck, so a forgotten pause cannot rot invisibly.
test_nonterminal_stale_paused_absorbed_then_resurfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid back statusf
  dir=$(make_case nonterminal-stale-paused); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-held"
  printf 'idle, holding for upstream' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/held.meta"
  statusf="$state/held.status"
  # A DECLARED pause (not captain-relevant), .seen-* primed so the signal scan does
  # not pre-empt the stale path.
  printf 'paused: holding for the upstream tool release\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle, holding for upstream")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # crew_absorb_class reads the declared pause from fm-crew-state.sh.
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · holding for the upstream tool release'

  # Phase A: a fresh pause (status file just written) under a high re-surface
  # threshold is absorbed - no wake, no wedge timer.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher exited for a fresh declared pause (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "fresh paused stale printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "fresh paused stale enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on paused absorb"
  [ -e "$state/.paused-$key" ] || fail "paused flag not recorded on absorb"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused absorb must not start the wedge timer"
  reap "$pid"

  # Phase B: age the pause past the (now normal) threshold by backdating its
  # status file, re-prime .seen-* to the new signature so the signal scan stays
  # quiet, and confirm it re-surfaces as a paused recheck - never a wedge.
  back=$(( $(date +%s) - 500 ))
  if [ "$UNAME_S" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  : > "$out"
  printf 'idle, holding for upstream (token 2)' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not re-surface a declared pause past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "re-surface did not print a stale wake"
  grep -F "awaiting external" "$out" >/dev/null || fail "re-surface was not labeled a paused/awaiting-external recheck"
  grep -F "possible wedge" "$out" >/dev/null && fail "a declared pause was mislabeled a possible wedge"
  [ -e "$state/.paused-resurfaced-$key" ] || fail "the paused re-surface throttle marker was not recorded"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused re-surface must not use the wedge timer"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the paused re-surface failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "paused re-surface was not queued"
  pass "a declared pause is absorbed on first sight, then re-surfaced as a recheck past the threshold, never wedge-escalated"
}

# --- a LIVE crew's declared pause survives pane-hash churn --------------------
# The 2026-09-07 case (plated-readme-play-store-live-r2): firstmate appended a
# `paused:` line for a worker whose PR was open, green, and awaiting a merge
# decision, and the watcher still delivered a BARE `stale: <window>` wake. The
# live-agent probe in pause_state_class made every FIRST SIGHTING of a stale hash
# classify a declared pause as `none`, and an idle pane's hash churns (a clock, a
# token counter, a redrawn composer), so the "surface a live pause once" rule
# fired once per hash instead of once per pause, so the pause never suppressed
# anything.
# Contract: a live declared pause surfaces AT MOST ONCE, and every later hash
# rides the bounded pause cadence instead of re-probing agent liveness.
test_live_declared_pause_survives_pane_hash_churn() {
  local dir state fakebin out capture_file statusf window key sig pid round wakes bare
  dir=$(make_case live-pause-hash-churn); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/churn.status"
  window="test:fm-churn"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/churn.meta"
  # The exact shape of the live line: a firstmate-recorded pause whose reason
  # mentions a PR, a merge decision, and the word "wedged".
  printf 'paused: firstmate-recorded, not a worker report - PR https://github.com/o/r/pull/161 open and green awaiting the captain'"'"'s merge decision; merge poll armed, pane quiet by design, do not escalate as wedged\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-churn_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')

  # Six rounds, each with a DIFFERENT idle pane (the hash churn), each already
  # stably stale. A live grok agent sits at its composer the whole time.
  round=1
  while [ "$round" -le 6 ]; do
    printf 'idle at composer (token %s)\n' "$round" > "$capture_file"
    printf '%s' "$(hash_text "idle at composer (token $round)")" > "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"
    : > "$out"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=grok \
      FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the captain merge decision' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    if wait_cycle "$pid" "$state" 20; then reap "$pid"; else wait "$pid" || true; fi
    round=$((round + 1))
  done

  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null)
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null)
  [ "$wakes" -le 1 ] || fail "a live declared pause flooded $wakes stale wakes across six churning pane hashes"
  [ "$bare" -le 1 ] || fail "a live declared pause surfaced $bare bare stale wakes (its one check must not repeat per hash)"
  grep -F "possible wedge" "$state/.wake-queue" >/dev/null && fail "a declared pause was wedge-escalated"
  [ -e "$state/.paused-$key" ] || fail "a live declared pause never entered the bounded pause cadence"
  pass "a live crew's declared pause survives pane-hash churn: one labeled surface, then the bounded cadence"
}

# A captain-held crew can leave a stable backend endpoint after its agent exits.
# fm-crew-state then authoritatively reports stopped rather than paused, but the
# confirmed-dead agent plus the declared wait or captain-held transfer must retain
# bounded pause handling.
# A still-live agent at an external-decision gate is the disconfirming case: it
# must surface once, while later polls must not append the same wake on every
# watcher re-arm or on every fresh pane hash.
test_exited_declared_pause_is_bounded_but_live_gate_surfaces() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back round wakes bare
  dir=$(make_case exited-declared-pause); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after agent exit\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'paused: held per captain while an external decision is pending\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$UNAME_S" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle bare shell after agent exit")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  round=1
  while [ "$round" -le 6 ]; do
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    if wait_cycle "$pid" "$state" 15; then reap "$pid"; else wait "$pid" || fail "dead-agent watcher round $round failed"; fi
    round=$((round + 1))
  done
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue")
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue")
  [ "$wakes" -le 1 ] || fail "dead-agent declared pause flooded $wakes stale wakes across six unchanged polls"
  [ "$bare" -eq 0 ] || fail "dead-agent declared pause surfaced as $bare bare stopped-crew wakes"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "dead-agent declared pause did not use the bounded paused recheck"

  dir=$(make_case exited-captain-held); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after captain-held transfer\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'captain-held [key=route]: tracked by held-decision-route\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$UNAME_S" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle bare shell after captain-held transfer")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "captain-held dead-agent pane did not re-surface on the bounded cadence"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "captain-held dead-agent pane surfaced as a stopped crew"

  dir=$(make_case alive-decision-gate); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/gate.status"
  window="test:fm-gate"
  printf 'idle external-decision gate\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/gate.meta"
  printf 'paused: waiting at an active external-decision gate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-gate_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle external-decision gate")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  # First sight must surface promptly so a live external-decision gate is not
  # hidden behind the pause cadence.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "live external-decision gate did not surface immediately"

  # Re-arm with the stale timer already beyond the wedge threshold. This is the
  # exact unchanged-hash fallback after the immediate surface: it must retain
  # the pause cadence and discard any residual wedge timer instead of emitting
  # a second possible-wedge wake.
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"
    fail "live external-decision gate escalated on the wedge timer after its immediate surface: $(cat "$out")"
  fi
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "live external-decision gate lost its pause cadence marker"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "live external-decision gate retained the wedge timer"; }
  reap "$pid"
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue")
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue")
  [ "$wakes" -eq 1 ] || fail "live external-decision gate should surface once, got $wakes wakes"
  [ "$bare" -eq 1 ] || fail "live external-decision gate lost its immediate bare stale surface"
  pass "exited declared-pause and captain-held panes use bounded pause cadence while a live decision gate still surfaces once"
}

test_secondmate_paused_resurfaces_in_normal_mode() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back
  dir=$(make_case secondmate-paused-resurface); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-held.status"
  window="test:fm-secondmate-held"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-held.meta"
  printf 'paused: awaiting the upstream release\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$UNAME_S" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-held_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not re-surface a paused secondmate"
  grep -F "stale: $window" "$out" >/dev/null || fail "paused secondmate did not emit a stale recheck"
  grep -F "awaiting external" "$out" >/dev/null || fail "paused secondmate recheck omitted its external-wait reason"
  grep -F "possible wedge" "$out" >/dev/null && fail "paused secondmate was mislabeled a wedge"
  unset FM_FAKE_CREW_STATE
  pass "a declared paused secondmate re-surfaces on the bounded normal-mode cadence"
}

test_secondmate_nonpaused_stale_remains_suppressed() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid
  dir=$(make_case secondmate-stale-suppressed); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-working.status"
  window="test:fm-secondmate-working"
  printf 'idle while the parent supervises\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-working.meta"
  printf 'working: the parent supervises this secondmate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-working_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  pane_hash=$(hash_text "idle while the parent supervises")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher surfaced an ordinary secondmate stale pane: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "ordinary secondmate stale pane printed a wake reason: $(cat "$out")"; }
  reap "$pid"
  pass "a non-paused secondmate retains normal stale suppression"
}

test_secondmate_unpause_clears_pause_tracking() {
  local dir state fakebin out statusf window key pid
  dir=$(make_case secondmate-unpause-clears); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; statusf="$state/secondmate-resumed.status"; window="test:fm-secondmate-resumed"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-resumed.meta"
  printf 'working: upstream landed\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-secondmate-resumed_status"
  key=${window//:/_}
  key=${key//\//_}
  key=${key//./_}
  : > "$state/.paused-$key"
  : > "$state/.paused-rechecked-$key"
  : > "$state/.paused-resurfaced-$key"
  : > "$state/.stale-$key"
  : > "$state/.stale-since-$key"
  : > "$state/.wedge-escalations-$key"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_cycle "$pid" "$state" 20 || fail "watcher exited while reconciling a resumed secondmate: $(cat "$out")"
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "resumed secondmate retained the pause marker"; }
  [ ! -e "$state/.stale-$key" ] || { reap "$pid"; fail "resumed secondmate retained stale tracking"; }
  [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "resumed secondmate retained wedge tracking"; }
  reap "$pid"
  pass "a resumed secondmate clears pause and stale tracking before stale exemption"
}

test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-pause-transition); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-transition"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/transition.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-transition_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "a stale hash that entered pause was wedge-escalated: $(cat "$out")"
  fi
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash did not enter paused mode"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "pause transition retained its wedge timer"; }
  reap "$pid"

  printf 'working: upstream landed, resuming\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-transition_status"
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "a stale hash that left pause did not resume wedge tracking: $(cat "$out")"
  fi
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash retained paused mode after resume"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "unchanged stale hash did not restart wedge tracking after resume"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "unchanged stale hashes reclassify when a crew enters or leaves pause"
}

test_nonterminal_paused_rechecks_authoritative_state() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-paused-recheck); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-pause-recheck"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/pause-recheck.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/pause-recheck.status"
  sig=$(seen_sig "$state/pause-recheck.status"); printf '%s' "$sig" > "$state/.seen-pause-recheck_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "an active run behind a declared pause surfaced instead of resuming wedge tracking: $(cat "$out")"
  fi
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "authoritative active run retained paused mode"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "authoritative active run did not resume wedge tracking"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a declared pause is periodically rechecked against authoritative active-run state"
}

test_paused_authoritative_working_preserves_wedge_timer() {
  local dir state fakebin out capture_file window key pane_hash sig pid since
  dir=$(make_case paused-working-preserves-wedge-timer); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-paused-working"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/paused-working.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/paused-working.status"
  sig=$(seen_sig "$state/paused-working.status"); printf '%s' "$sig" > "$state/.seen-paused-working_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "authoritative working state did not start wedge tracking"; }
  since=$(cat "$state/.stale-since-$key")
  sleep 2
  [ "$(cat "$state/.stale-since-$key" 2>/dev/null || true)" = "$since" ] \
    || { reap "$pid"; fail "repeat authoritative working recheck reset the wedge timer"; }
  reap "$pid"

  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "authoritative working state did not wedge-escalate past the threshold"
  grep -F "possible wedge" "$out" >/dev/null || fail "authoritative working wedge escalation omitted its reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "wedge timer remained after authoritative working escalation"
  unset FM_FAKE_CREW_STATE
  pass "a paused status overridden by authoritative working preserves its wedge timer and escalates"
}

# --- consecutive wedge escalations on the same pane demand deep inspection ----
# Root cause of the PR #252 incident's ~20 minutes of unnoticed green: each
# wedge escalation fires, gets classified as "still validating" one poll later
# (the timer restarts, see wedge_timer_check), and repeats forever on a pane
# that never changes. A single escalation reason looks identical every round,
# so nothing in the payload itself signals "this has now happened N times in a
# row" - that judgment call was left entirely to the supervisor noticing the
# repetition on its own. This is the safety-net fix: past
# FM_WEDGE_DEMAND_INSPECT_COUNT consecutive escalations on the SAME pane, the
# wake reason itself carries a "demand-deep-inspection" marker.

test_wedge_escalation_marks_demand_deep_inspection_after_threshold() {
  local dir state fakebin out capture_file window key pane_hash sig pid n
  dir=$(make_case wedge-escalation); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged.status"
  sig=$(seen_sig "$state/wedged.status"); printf '%s' "$sig" > "$state/.seen-wedged_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Priming round: first sighting of this stale hash classifies and absorbs it
  # (establishing .stale-$key and starting the wedge timer) without going
  # through wedge_timer_check at all - mirrors the existing wedge tests' Phase A.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher exited on the priming round (should absorb): $(cat "$out")"
  fi
  reap "$pid"

  n=1
  while [ "$n" -le 3 ]; do
    # Backdate the wedge timer past the threshold before each round, mirroring
    # the existing wedge-escalation tests' Phase B (the subsequent-sight timer
    # path does not re-read the crew state).
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    : > "$out"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!
    wait_for_exit "$pid" 40 || fail "watcher did not escalate on consecutive wedge round $n: $(cat "$out")"
    grep -F "escalation $n" "$out" >/dev/null || fail "round $n did not report escalation count $n: $(cat "$out")"
    if [ "$n" -lt 3 ]; then
      grep -F "demand-deep-inspection" "$out" >/dev/null && fail "round $n escalated to demand-deep-inspection before the threshold: $(cat "$out")"
    else
      grep -F "demand-deep-inspection" "$out" >/dev/null || fail "round $n (threshold) did not demand deep inspection: $(cat "$out")"
    fi
    n=$((n + 1))
  done
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || echo 0)" = 3 ] || fail "escalation counter did not persist across consecutive rounds"
  unset FM_FAKE_CREW_STATE
  pass "consecutive wedge escalations on the same pane accumulate and demand deep inspection at the threshold"
}

test_wedge_escalation_resets_when_pane_becomes_active() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case wedge-escalation-reset); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged-reset"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged-reset.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged-reset.status"
  sig=$(seen_sig "$state/wedged-reset.status"); printf '%s' "$sig" > "$state/.seen-wedged-reset_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # Pre-seed one escalation as if a prior wedge round already fired.
  printf '1\n' > "$state/.wedge-escalations-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # The pane content changes (the crew is active again): the hash no longer
  # matches, so the watcher resets escalation bookkeeping instead of escalating.
  printf 'new output, crew active again' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher exited on a fresh (changed) pane hash: $(cat "$out")"
  fi
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a changed pane hash did not reset the wedge-escalation counter"
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a pane becoming active again resets the consecutive wedge-escalation counter"
}

# --- a quiet pane over a run that is still producing output -----------------
# 2026-12-28: the wedge timer escalated every FM_STALE_ESCALATE_SECS for a
# worker whose own review was healthy and still writing output, because a
# worker waiting on its run has a pane that never changes. crew_run_is_active
# (bin/fm-classify-lib.sh) is now asked once, at the moment of escalation.

test_crew_run_is_active_classifier() {
  local dir fakebin rc
  dir=$(make_case run-active-classifier); fakebin="$dir/fakebin"
  run_active() {  # <crew-state line> [env assignments...]
    local line=$1; shift
    # shellcheck disable=SC2016 # expanded by the inner shell, from its own arguments
    env FM_FAKE_CREW_STATE="$line" "$@" bash -c '
      . "$1/bin/fm-bounded-lib.sh"; . "$1/bin/fm-classify-lib.sh"
      FM_CREW_STATE_BIN=$2 crew_run_is_active quiet' _ "$ROOT" "$fakebin/fm-crew-state.sh"
  }
  local working='state: working · source: run-step · validating (running)'
  run_active "$working" FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t9')" \
    || fail "a running step that produced output 9s ago was not read as active"
  run_active "$working" FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t600')" \
    || fail "a running step exactly at the quiet limit was not read as active"
  rc=0; run_active "$working" FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t601')" || rc=$?
  [ "$rc" -ne 0 ] || fail "a running step quiet past the limit was read as active"
  rc=0; run_active "$working" FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t300')" FM_RUN_QUIET_SECS=120 || rc=$?
  [ "$rc" -ne 0 ] || fail "FM_RUN_QUIET_SECS did not set the quiet limit"
  rc=0; run_active "$working" FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t-')" || rc=$?
  [ "$rc" -ne 0 ] || fail "an unparseable activity age was read as active"
  rc=0; run_active "$working" || rc=$?
  [ "$rc" -ne 0 ] || fail "a working run with no activity line was read as active"
  run_active 'state: working · source: run-step · ci running' FM_FAKE_CREW_ACTIVITY="$(printf 'ci\trunning\t3600')" \
    || fail "a CI step waiting on checks was not read as active"
  rc=0; run_active "$working" FM_FAKE_CREW_ACTIVITY="$(printf 'ci\tfixing\t3600')" || rc=$?
  [ "$rc" -ne 0 ] || fail "a CI step being fixed and quiet past the limit was read as active"
  rc=0; run_active 'state: parked · source: run-step · parked at review: 2 finding(s)' \
    FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t5')" || rc=$?
  [ "$rc" -ne 0 ] || fail "a parked run was read as active"
  rc=0; run_active 'state: done · source: run-step · checks green: PR ready for review' \
    FM_FAKE_CREW_ACTIVITY="$(printf 'ci\trunning\t5')" || rc=$?
  [ "$rc" -ne 0 ] || fail "a finished run was read as active"
  rc=0; run_active 'state: working · source: pane · busy' FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t5')" || rc=$?
  [ "$rc" -ne 0 ] || fail "a worker with no run (pane verdict) was read as active"
  rc=0; run_active "$working" FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t5')" FM_FAKE_CREW_ACTIVITY_FAIL=1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a failed run read was read as active"
  rc=0; run_active "$working" FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t5')" \
    FM_FAKE_CREW_ACTIVITY_SLEEP=5 FM_RUN_ACTIVITY_READ_TIMEOUT=1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a run read that timed out was read as active"
  unset -f run_active
  pass "crew_run_is_active holds only for a working run step with recent output or a CI wait"
}

# Prime a non-terminal stale pane whose wedge timer is already past the limit,
# with two escalations behind it, so every poll reaches wedge_timer_check.
setup_quiet_run_case() {  # <case-name> -> sets QR_DIR QR_STATE QR_FAKEBIN QR_WINDOW QR_KEY QR_CAPTURE
  local sig pane_hash
  QR_DIR=$(make_case "$1"); QR_STATE="$QR_DIR/state"; QR_FAKEBIN="$QR_DIR/fakebin"
  QR_CAPTURE="$QR_DIR/pane.txt"; QR_WINDOW="test:fm-reviewing"
  printf 'waiting on the review' > "$QR_CAPTURE"
  printf 'window=%s\nkind=ship\n' "$QR_WINDOW" > "$QR_STATE/reviewing.meta"
  printf 'working: validation started\n' > "$QR_STATE/reviewing.status"
  sig=$(seen_sig "$QR_STATE/reviewing.status"); printf '%s' "$sig" > "$QR_STATE/.seen-reviewing_status"
  QR_KEY=$(printf '%s' "$QR_WINDOW" | tr ':/.' '___')
  pane_hash=$(hash_text "waiting on the review")
  printf '%s' "$pane_hash" > "$QR_STATE/.hash-$QR_KEY"
  printf '1\n' > "$QR_STATE/.count-$QR_KEY"
  printf '%s' "$pane_hash" > "$QR_STATE/.stale-$QR_KEY"
  echo $(( $(date +%s) - 500 )) > "$QR_STATE/.stale-since-$QR_KEY"
  printf '2\n' > "$QR_STATE/.wedge-escalations-$QR_KEY"
}

test_quiet_pane_over_an_active_run_stays_silent() {
  local out pid restarts
  setup_quiet_run_case quiet-run-active
  out="$QR_DIR/watch.out"
  PATH="$QR_FAKEBIN:$PATH" FM_FAKE_TMUX_WINDOW="$QR_WINDOW" FM_FAKE_TMUX_CAPTURE="$QR_CAPTURE" \
    FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t9')" \
    FM_STATE_OVERRIDE="$QR_STATE" FM_CREW_STATE_BIN="$QR_FAKEBIN/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$QR_STATE" 80 4; then
    reap "$pid"; fail "a quiet pane over a run still producing output was escalated: $(cat "$out")"
  fi
  reap "$pid"
  [ ! -s "$out" ] || fail "a quiet pane over an active run printed a wake reason: $(cat "$out")"
  [ ! -s "$QR_STATE/.wake-queue" ] || fail "a quiet pane over an active run enqueued a wake"
  [ ! -e "$QR_STATE/.wedge-escalations-$QR_KEY" ] || fail "an active run did not reset the escalation count"
  restarts=$(grep -c 'timer restart (run still active)' "$QR_STATE/.watch-triage.log" 2>/dev/null || echo 0)
  printf 'timer restarts recorded: %s\n' "$restarts"
  [ "$restarts" -ge 2 ] || fail "the wedge timer did not restart silently across several windows"
  pass "a quiet pane over a run still producing output stays silent across several wedge windows"
}

# Each of these must escalate exactly as before: the run has gone quiet too, is
# parked waiting on an answer, has finished, is absent, or cannot be read.
assert_quiet_run_escalates() {  # <case-name> <crew-state line> [env assignments...]
  local name=$1 line=$2 out pid
  shift 2
  setup_quiet_run_case "$name"
  out="$QR_DIR/watch.out"
  env PATH="$QR_FAKEBIN:$PATH" FM_FAKE_TMUX_WINDOW="$QR_WINDOW" FM_FAKE_TMUX_CAPTURE="$QR_CAPTURE" \
    FM_FAKE_CREW_STATE="$line" \
    FM_STATE_OVERRIDE="$QR_STATE" FM_CREW_STATE_BIN="$QR_FAKEBIN/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$@" "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 60 || { reap "$pid"; fail "$name: the watcher did not escalate"; }
  grep -F "possible wedge, escalation 3" "$out" >/dev/null || fail "$name: escalation was not the unchanged wedge wake: $(cat "$out")"
  grep "$(printf '\tstale\t')" "$QR_STATE/.wake-queue" >/dev/null || fail "$name: escalation was not queued"
}

test_quiet_run_escalates_as_before() {
  local working='state: working · source: run-step · validating (running)'
  assert_quiet_run_escalates quiet-run-silent "$working" FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t601')"
  assert_quiet_run_escalates quiet-run-none 'state: working · source: subprocess · detached tool shell' FM_WAIT_SUBPROCESS_SECS=0
  assert_quiet_run_escalates quiet-run-parked 'state: parked · source: run-step · parked at review: 1 finding(s) (waiting on answers: 1 review question(s) for the captain)' \
    FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t5')"
  assert_quiet_run_escalates quiet-run-finished 'state: done · source: run-step · checks green: PR ready for review'
  assert_quiet_run_escalates quiet-run-unreadable "$working" FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t5')" FM_FAKE_CREW_ACTIVITY_FAIL=1
  pass "a quiet run, a parked, finished or absent run, and a failed read all wedge-escalate exactly as before"
}

# --- a quiet worker waiting on its PR's checks or its own command -----------
# 2026-12-29: direct-PR workers that had pushed and were waiting on GitHub
# (nm-record-step-agents, fm-merge-uses-test-record, eln-lint-changed-files,
# eln-bureaucrat-integration) were wedge-escalated every FM_STALE_ESCALATE_SECS,
# because they read as working off a background shell or a busy harness and
# have no no-mistakes run for crew_run_is_active to see. crew_quiet_wait
# (bin/fm-classify-lib.sh) asks the shared PR reader, bin/fm-pr-facts.sh,
# through the fake below.

QW_PR='https://github.com/Example/Proj/pull/7'
QW_HEAD=''
QW_REPO=''

# One git repo standing in for every case's task copy; its HEAD is the pushed head.
qw_repo() {
  [ -n "$QW_REPO" ] && return 0
  QW_REPO="$TMP_ROOT/quiet-wait-repo"
  mkdir -p "$QW_REPO"
  git -C "$QW_REPO" init -q
  git -C "$QW_REPO" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m one
  QW_HEAD=$(git -C "$QW_REPO" rev-parse HEAD)
}

# A fake bin/fm-pr-facts.sh: prints FM_FAKE_PR_FACTS (a file), exits with
# FM_FAKE_PR_FACTS_EXIT when set (3 is the reader's "old or partial answer"), sleeps FM_FAKE_PR_FACTS_SLEEP first, and logs its
# arguments to FM_FAKE_PR_FACTS_LOG.
make_fake_pr_facts() {  # <fakebin>
  cat > "$1/fm-pr-facts.sh" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_PR_FACTS_LOG:-}" ] || printf '%s\n' "$*" >> "$FM_FAKE_PR_FACTS_LOG"
[ -z "${FM_FAKE_PR_FACTS_SLEEP:-}" ] || sleep "$FM_FAKE_PR_FACTS_SLEEP"
[ -z "${FM_FAKE_PR_FACTS_EXIT:-}" ] || { cat "${FM_FAKE_PR_FACTS:?}"; exit "$FM_FAKE_PR_FACTS_EXIT"; }
cat "${FM_FAKE_PR_FACTS:?}"
SH
  chmod +x "$1/fm-pr-facts.sh"
}

# Write a reader answer for QW_PR: <file> <head> <pr-state> <merged> <check-json...>
# The shape is bin/fm-pr-facts.mjs's schema fm-pr-facts.v1, with a second PR
# beside it so the lookup has to pick the right key (owner and repo folded).
qw_facts() {
  local f=$1 head=$2 st=$3 merged=$4 checks now
  shift 4
  checks=$(IFS=,; printf '%s' "$*")
  now=$(date +%s)
  # QW_ENTRY_EPOCH, when set, is this PR's own read_epoch: an older answer kept.
  printf '{"schema":"fm-pr-facts.v1","read_epoch":%s,"age_s":0,"round":{"ok":true,"error":""},"rate":{"remaining":4000},"prs":{"example/proj#9":{"read_epoch":%s,"error":"","data":{"number":9,"state":"OPEN","merged":false,"headRefOid":"x","statusCheckRollup":[%s]}},"example/proj#7":{"read_epoch":%s,"error":"","data":{"number":7,"state":"%s","merged":%s,"isDraft":false,"headRefOid":"%s","baseRefName":"main","baseRefTip":"b","statusCheckRollup":[%s]}}},"heads":{}}\n' \
    "$now" "$now" "$QW_RUNNING" "${QW_ENTRY_EPOCH:-$now}" "$st" "$merged" "$head" "$checks" > "$f"
}
QW_RUNNING='{"__typename":"CheckRun","name":"tests","status":"IN_PROGRESS","conclusion":"","detailsUrl":"l"}'
QW_QUEUED='{"__typename":"CheckRun","name":"lint","status":"QUEUED","conclusion":"","detailsUrl":"l"}'
QW_GREEN='{"__typename":"CheckRun","name":"tests","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"l"}'
QW_SKIPPED='{"__typename":"CheckRun","name":"macos","status":"COMPLETED","conclusion":"SKIPPED","detailsUrl":"l"}'
QW_RED='{"__typename":"CheckRun","name":"tests","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"l"}'
QW_ATTEST_RED='{"__typename":"CheckRun","name":"PR must be raised via no-mistakes","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"l"}'
QW_LINT_RED='{"__typename":"CheckRun","name":"Lint shell scripts","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"l"}'
QW_STATUS_PENDING='{"__typename":"StatusContext","context":"ext","state":"PENDING","targetUrl":"l"}'

# Run crew_quiet_wait once for task "waiter" in <dir>; prints its verdict line.
qw_run() {  # <dir> <crew-state line> [env assignments...]
  local dir=$1 line=$2
  shift 2
  # shellcheck disable=SC2016 # expanded by the inner shell, from its own arguments
  env FM_FAKE_CREW_STATE="$line" FM_PR_FACTS_BIN="$dir/fakebin/fm-pr-facts.sh" \
    FM_FAKE_PR_FACTS="$dir/facts.json" FM_FAKE_PR_FACTS_LOG="$dir/facts.log" "$@" bash -c '
    . "$1/bin/fm-bounded-lib.sh"; . "$1/bin/fm-classify-lib.sh"
    FM_CREW_STATE_BIN=$2 crew_quiet_wait waiter "$3" "$3/.wedge-wait-k"' _ "$ROOT" "$dir/fakebin/fm-crew-state.sh" "$dir/state"
}

qw_case() {  # <name> [status line] [pr url] -> echoes dir
  local dir
  qw_repo
  dir=$(make_case "$1")
  make_fake_pr_facts "$dir/fakebin"
  printf 'window=test:fm-waiter\nkind=ship\nworktree=%s\n' "$QW_REPO" > "$dir/state/waiter.meta"
  [ -z "${3-$QW_PR}" ] || printf 'pr=%s\n' "${3-$QW_PR}" >> "$dir/state/waiter.meta"
  printf '%s\n' "${2:-working: PR $QW_PR opened}" > "$dir/state/waiter.status"
  printf '%s' "$dir"
}

QW_SUB='state: working · source: subprocess · harness waiting on a subprocess of its own'
QW_PANE='state: working · source: pane · harness busy'

test_quiet_wait_replays_the_2026_12_29_check_waits() {
  local dir v
  qw_repo
  # nm-record-step-agents and eln-lint-changed-files: a background shell while CI ran.
  dir=$(qw_case qw-replay-subprocess)
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_GREEN" "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_SUB")
  printf 'subprocess verdict: %s\n' "$v"
  case "$v" in 'wait PR checks still running on '*) ;; *) fail "a worker with a shell open while its checks ran was not waiting: $v" ;; esac
  grep -qx 'read --max-age 30' "$dir/facts.log" || fail "the checks were not read through the shared reader at max-age 30: $(cat "$dir/facts.log")"
  # fm-merge-uses-test-record and eln-bureaucrat-integration: a busy-reading harness, nothing else.
  dir=$(qw_case qw-replay-pane)
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_QUEUED"
  v=$(qw_run "$dir" "$QW_PANE")
  case "$v" in 'wait PR checks still running on '*) ;; *) fail "a quiet worker with queued checks was not waiting: $v" ;; esac
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_STATUS_PENDING"
  v=$(qw_run "$dir" "$QW_PANE")
  case "$v" in 'wait PR checks still running on '*) ;; *) fail "a pending commit status was not read as running: $v" ;; esac
  pass "a quiet worker whose PR checks are still running on its pushed head is waiting"
}

qw_assert_finish() {  # <name> <check-json> <verdict-word>
  local dir v
  qw_repo
  dir=$(qw_case "$1")
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_SUB")
  case "$v" in 'wait PR checks still running'*) ;; *) fail "$1: running checks were not a wait: $v" ;; esac
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$2" "$QW_SKIPPED"
  v=$(qw_run "$dir" "$QW_SUB")
  case "$v" in "wait PR checks $3 on "*' just now') ;; *) fail "$1: the window the checks finished in did not give the worker its quiet window: $v" ;; esac
  v=$(qw_run "$dir" "$QW_SUB")
  case "$v" in "alert quiet since its PR checks $3 on "*) ;; *) fail "$1: a worker quiet past the window after its checks finished was not alerted: $v" ;; esac
  v=$(qw_run "$dir" "$QW_SUB")
  case "$v" in "wait PR checks $3 on "*', already reported') ;; *) fail "$1: the finished-checks alert repeated: $v" ;; esac
}

test_quiet_wait_alerts_once_after_checks_finish_green() {
  qw_assert_finish qw-finish-green "$QW_GREEN" passed
  pass "checks finishing green give one more quiet window, then one alert saying they passed"
}

test_quiet_wait_alerts_once_after_checks_fail() {
  qw_assert_finish qw-finish-red "$QW_RED" failed
  pass "checks failing give one more quiet window, then one alert saying they failed"
}

test_quiet_wait_finished_checks_unseen_running_alert_at_once() {
  local dir v
  qw_repo
  dir=$(qw_case qw-finished-unseen)
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_GREEN"
  v=$(qw_run "$dir" "$QW_PANE")
  case "$v" in 'alert quiet since its PR checks passed on '*) ;; *) fail "checks already finished at the first look did not alert: $v" ;; esac
  pass "checks already finished when first looked at alert at once, saying how they finished"
}

test_quiet_wait_uses_this_prs_entry_from_a_partial_round() {
  local dir v
  qw_repo
  # Exit 3 because some other PR went unanswered: this PR's own entry is fresh.
  dir=$(qw_case qw-partial-round)
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_PANE" FM_FAKE_PR_FACTS_EXIT=3)
  case "$v" in 'wait PR checks still running on '*) ;; *) fail "a fresh entry in a partial round was not used: $v" ;; esac
  QW_ENTRY_EPOCH=$(( $(date +%s) - 31 )) qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_PANE" FM_FAKE_PR_FACTS_EXIT=3)
  [ -z "$v" ] || fail "an entry older than the max age in a partial round was used: $v"
  v=$(qw_run "$dir" "$QW_PANE")
  [ -z "$v" ] || fail "an entry older than the max age was used even from a complete round: $v"
  QW_ENTRY_EPOCH=$(( $(date +%s) - 20 )) qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_PANE" FM_FAKE_PR_FACTS_EXIT=3)
  case "$v" in 'wait PR checks still running on '*) ;; *) fail "an entry inside the max age in a partial round was not used: $v" ;; esac
  pass "a partial round still answers for this PR when its own entry is fresh and has no error"
}

test_quiet_wait_names_failing_checks_and_excuses_the_attestation() {
  local dir v home
  qw_repo
  # Nothing excuses the attestation check here: it is named with the real red.
  dir=$(qw_case qw-name-failing)
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_GREEN" "$QW_LINT_RED" "$QW_ATTEST_RED"
  v=$(qw_run "$dir" "$QW_PANE" FM_HOME="$dir/nohome")
  printf 'unexcused verdict: %s\n' "$v"
  case "$v" in 'alert quiet since its PR checks failed on '*'(Lint shell scripts, PR must be raised via no-mistakes)') ;;
    *) fail "the alert did not name every failing check: $v" ;; esac
  # A direct-PR registration excuses it, exactly as bin/fm-pr-green.sh reads it.
  dir=$(qw_case qw-excused)
  home="$dir/fmhome"; mkdir -p "$home/data" "$dir/project"
  printf -- '- project [direct-PR] - fixture (added 2026-12-29)\n' > "$home/data/projects.md"
  printf 'project=%s\n' "$dir/project" >> "$dir/state/waiter.meta"
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_GREEN" "$QW_ATTEST_RED"
  v=$(qw_run "$dir" "$QW_PANE" FM_HOME="$home")
  case "$v" in 'alert quiet since its PR checks passed on '*) ;; *) fail "an excused attestation check still counted as failing: $v" ;; esac
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_GREEN" "$QW_LINT_RED" "$QW_ATTEST_RED"
  printf '' > "$dir/state/.wedge-wait-k"
  v=$(qw_run "$dir" "$QW_PANE" FM_HOME="$home")
  case "$v" in 'alert quiet since its PR checks failed on '*'(Lint shell scripts)') ;; *) fail "an excused attestation check was named, or a real red was not: $v" ;; esac
  # Without that registration the same task counts it again.
  printf '' > "$dir/state/.wedge-wait-k"
  v=$(qw_run "$dir" "$QW_PANE" FM_HOME="$dir/nohome")
  case "$v" in *'PR must be raised via no-mistakes'*) ;; *) fail "an attestation check nothing excuses was not named: $v" ;; esac
  pass "the alert names the failing checks and leaves out the attestation check when this task's authority excuses it"
}

test_quiet_wait_bounds_a_background_command() {
  local dir v
  qw_repo
  dir=$(qw_case qw-hung-command '' '')
  v=$(qw_run "$dir" "$QW_SUB")
  [ "$v" = 'wait background command still running' ] || fail "a fresh background command was not a wait: $v"
  [ ! -s "$dir/facts.log" ] || fail "a task with no recorded PR asked the PR reader"
  printf 'subprocess %s\n' $(( $(date +%s) - 1801 )) > "$dir/state/.wedge-wait-k"
  v=$(qw_run "$dir" "$QW_SUB")
  case "$v" in 'alert its own background command has run '*'possibly hung') ;; *) fail "a background command past its limit was not alerted: $v" ;; esac
  printf 'subprocess %s\n' $(( $(date +%s) - 100 )) > "$dir/state/.wedge-wait-k"
  v=$(qw_run "$dir" "$QW_SUB" FM_WAIT_SUBPROCESS_SECS=60)
  case "$v" in 'alert '*) ;; *) fail "FM_WAIT_SUBPROCESS_SECS did not set the command limit: $v" ;; esac
  pass "a quiet worker's own background command is a wait only up to its limit"
}

test_quiet_wait_unreadable_alerts_as_today() {
  local dir v
  qw_repo
  # GitHub unreachable: the reader keeps its older answer and says so by exit 3.
  dir=$(qw_case qw-unreachable)
  QW_ENTRY_EPOCH=$(( $(date +%s) - 600 )) qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_PANE" FM_FAKE_PR_FACTS_EXIT=3)
  [ -z "$v" ] || fail "an unreachable GitHub was read as a wait: $v"
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_PANE" FM_FAKE_PR_FACTS_EXIT=1)
  [ -z "$v" ] || fail "a reader that could not run was read as a wait: $v"
  sed 's/"example\/proj#7":{"read_epoch":\([0-9]*\),"error":""/"example\/proj#7":{"read_epoch":\1,"error":"timeout"/' "$dir/facts.json" > "$dir/facts.err"
  grep -q '"error":"timeout"' "$dir/facts.err" || fail "the per-PR error fixture was not built"
  v=$(qw_run "$dir" "$QW_PANE" FM_FAKE_PR_FACTS="$dir/facts.err")
  [ -z "$v" ] || fail "a PR GitHub could not answer this round was read as a wait: $v"
  v=$(qw_run "$dir" "$QW_PANE" FM_FAKE_PR_FACTS_SLEEP=5 FM_PR_FACTS_READ_TIMEOUT=1)
  [ -z "$v" ] || fail "a reader that timed out was read as a wait: $v"
  v=$(qw_run "$dir" "$QW_PANE" FM_PR_FACTS_BIN="$dir/no-such-reader")
  [ -z "$v" ] || fail "a missing reader was read as a wait: $v"
  printf 'not json\n' > "$dir/facts.json"
  v=$(qw_run "$dir" "$QW_PANE")
  [ -z "$v" ] || fail "an unparseable answer was read as a wait: $v"
  # No recorded PR, a PR the answer does not list, a closed or merged PR, no checks.
  dir=$(qw_case qw-no-pr '' '')
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_PANE")
  [ -z "$v" ] || fail "a task with no recorded PR was read as a wait: $v"
  dir=$(qw_case qw-unlisted '' 'https://github.com/example/proj/pull/99')
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_PANE")
  [ -z "$v" ] || fail "a PR the reader does not list was read as a wait: $v"
  dir=$(qw_case qw-merged)
  qw_facts "$dir/facts.json" "$QW_HEAD" MERGED true "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_PANE")
  [ -z "$v" ] || fail "a merged PR was read as a wait: $v"
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false
  v=$(qw_run "$dir" "$QW_PANE")
  [ -z "$v" ] || fail "a PR with no checks was read as a wait: $v"
  pass "an unreadable, missing, unlisted, merged or checkless PR alerts as a possible wedge as before"
}

test_quiet_wait_never_silences_a_worker_owed_an_answer() {
  local dir v
  qw_repo
  dir=$(qw_case qw-open-question 'needs-decision [key=shape]: which shape')
  printf 'working: PR %s opened\n' "$QW_PR" >> "$dir/state/waiter.status"
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_SUB")
  [ -z "$v" ] || fail "a worker with a decision open was read as waiting: $v"
  dir=$(qw_case qw-reported-done "done: PR $QW_PR checks green at $QW_HEAD")
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_SUB")
  [ -z "$v" ] || fail "a worker whose last report is captain-relevant was read as waiting: $v"
  v=$(qw_run "$dir" 'state: unknown · source: none · backend target gone: test:fm-waiter')
  [ -z "$v" ] || fail "a worker whose agent is gone was read as waiting: $v"
  pass "a worker with a decision open, a captain-relevant report, or no live agent is never waiting"
}

test_quiet_wait_push_replacing_the_head() {
  local dir v
  qw_repo
  dir=$(qw_case qw-push)
  # The reader still has the head from before the push, with its checks done.
  qw_facts "$dir/facts.json" 0000000000000000000000000000000000000000 OPEN false "$QW_GREEN"
  v=$(qw_run "$dir" "$QW_SUB")
  case "$v" in 'wait pushed '*', not yet on the PR') ;; *) fail "a fresh push the reader had not seen yet was not a wait: $v" ;; esac
  # Next window the reader shows the new head with its checks running.
  qw_facts "$dir/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  v=$(qw_run "$dir" "$QW_SUB")
  case "$v" in 'wait PR checks still running on '*) ;; *) fail "checks running on the replacing head were not a wait: $v" ;; esac
  # A head the PR never catches up to is unpushed work, which is not waiting.
  dir=$(qw_case qw-unpushed)
  qw_facts "$dir/facts.json" 0000000000000000000000000000000000000000 OPEN false "$QW_RUNNING"
  qw_run "$dir" "$QW_PANE" >/dev/null
  v=$(qw_run "$dir" "$QW_PANE")
  [ -z "$v" ] || fail "a task copy head the PR never reached was read as a wait: $v"
  pass "a push that replaces the head waits for the new head's checks, and unpushed work is not a wait"
}

test_quiet_pane_waiting_on_checks_stays_silent_then_alerts_once() {
  local out pid restarts
  setup_quiet_run_case quiet-wait-checks
  make_fake_pr_facts "$QR_FAKEBIN"; qw_repo
  printf 'worktree=%s\npr=%s\n' "$QW_REPO" "$QW_PR" >> "$QR_STATE/reviewing.meta"
  printf 'working: PR %s opened\n' "$QW_PR" >> "$QR_STATE/reviewing.status"
  printf '%s' "$(seen_sig "$QR_STATE/reviewing.status")" > "$QR_STATE/.seen-reviewing_status"
  qw_facts "$QR_DIR/facts.json" "$QW_HEAD" OPEN false "$QW_RUNNING"
  out="$QR_DIR/watch.out"
  PATH="$QR_FAKEBIN:$PATH" FM_FAKE_TMUX_WINDOW="$QR_WINDOW" FM_FAKE_TMUX_CAPTURE="$QR_CAPTURE" \
    FM_FAKE_CREW_STATE="$QW_SUB" FM_PR_FACTS_BIN="$QR_FAKEBIN/fm-pr-facts.sh" FM_FAKE_PR_FACTS="$QR_DIR/facts.json" \
    FM_STATE_OVERRIDE="$QR_STATE" FM_CREW_STATE_BIN="$QR_FAKEBIN/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$QR_STATE" 80 4; then
    reap "$pid"; fail "a quiet pane over running PR checks was escalated: $(cat "$out")"
  fi
  [ ! -s "$QR_STATE/.wake-queue" ] || { reap "$pid"; fail "a quiet pane over running PR checks enqueued a wake"; }
  restarts=$(grep -c 'timer restart (PR checks still running' "$QR_STATE/.watch-triage.log" 2>/dev/null || echo 0)
  printf 'timer restarts recorded: %s\n' "$restarts"
  [ "$restarts" -ge 2 ] || { reap "$pid"; fail "the wedge timer did not restart silently while the checks ran"; }
  # The checks go green and the worker stays quiet: one alert, saying so.
  qw_facts "$QR_DIR/facts.json" "$QW_HEAD" OPEN false "$QW_GREEN"
  wait_for_exit "$pid" 80 || { reap "$pid"; fail "a worker quiet after its checks passed was never alerted"; }
  grep -F 'quiet since its PR checks passed on' "$out" >/dev/null || fail "the alert did not say the checks passed: $(cat "$out")"
  grep -F 'possible wedge, escalation 1' "$out" >/dev/null || fail "the alert was not the first escalation after the silent restarts: $(cat "$out")"
  pass "a quiet pane over running PR checks stays silent, then alerts once saying the checks passed"
}

test_captain_driven_quiet_pane_makes_no_run_read() {
  local dir state fakebin out clients capture_file window key pane_hash sig pid
  dir=$(make_case captain-driven-no-run-read); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; clients="$dir/clients.txt"; capture_file="$dir/pane.txt"
  window="sess:fm-held"
  printf 'idle, captain at the keys' > "$capture_file"
  fm_write_meta "$state/held.meta" "window=$window" "kind=ship"
  printf 'working: captain driving\n' > "$state/held.status"
  sig=$(seen_sig "$state/held.status"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle, captain at the keys")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  write_client_row "$clients" "$window" "$(date +%s)"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CLIENTS="$clients" FM_FAKE_CREW_STATE_LOG="$dir/crew-state.log" \
    FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    FM_FAKE_CREW_ACTIVITY="$(printf 'review\trunning\t5')" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=1 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_cycle "$pid" "$state" 40 2 \
    || { reap "$pid"; fail "a captain-driven task's quiet pane woke firstmate: $(cat "$out")"; }
  reap "$pid"
  [ ! -s "$state/.wake-queue" ] || fail "a captain-driven task's quiet pane was queued: $(cat "$state/.wake-queue")"
  if grep -F -- '--activity' "$dir/crew-state.log" >/dev/null 2>&1; then
    fail "the watcher read the run of a task the captain is driving"
  fi
  pass "a captain-driven task's quiet pane is untouched by the run-activity read"
}

test_nonterminal_stale_repairs_missing_or_corrupt_timer() {
  local dir state fakebin out capture_file window key pane_hash sig pid since
  dir=$(make_case nonterminal-stale-timer-repair); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-quiet-timer"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet-timer.meta"
  printf 'working: still compiling\n' > "$state/quiet-timer.status"
  sig=$(seen_sig "$state/quiet-timer.status"); printf '%s' "$sig" > "$state/.seen-quiet-timer_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "matching stale suppressor with missing timer did not initialize stale-since"; }
  if ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid" 2>/dev/null || true
    fail "watcher exited while repairing a missing stale-since timer: $(cat "$out")"
  fi
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "missing stale-since repair enqueued a wake"; }
  reap "$pid"

  printf 'corrupt\n' > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "matching stale suppressor with corrupt timer did not repair stale-since"; }
  since=$(cat "$state/.stale-since-$key" 2>/dev/null || true)
  [ "$since" != "corrupt" ] || { reap "$pid"; fail "corrupt stale-since value was left in place"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "corrupt stale-since repair enqueued a wake"; }
  reap "$pid"
  pass "matching non-terminal stale suppressors repair missing or corrupt stale-since timers"
}

# --- triage debug log stays size capped -------------------------------------

test_triage_log_size_cap_accepts_spaced_wc_counts() {
  local dir state fakebin out status_file pid lines i
  dir=$(make_case triage-log-spaced-wc); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  i=1
  while [ "$i" -le 3000 ]; do
    printf 'old line %04d\n' "$i" >> "$state/.watch-triage.log"
    i=$((i + 1))
  done
  cat > "$fakebin/wc" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "-c" ]; then
  printf '   999999\n'
  exit 0
fi
exit 127
SH
  chmod +x "$fakebin/wc"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # Provably working so the no-verb signal is absorbed (which is what writes the
  # triage log line under test).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_WATCH_TRIAGE_LOG_MAX_BYTES=1 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher exited for a benign signal while testing log capping: $(cat "$out")"
  fi
  i=0
  while [ "$i" -lt 30 ]; do
    lines=$(awk 'END { print NR + 0 }' "$state/.watch-triage.log")
    [ "$lines" -le 2000 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$lines" -le 2000 ] || { reap "$pid"; fail "triage log was not capped when wc emitted a spaced byte count (lines=$lines)"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "benign signal enqueued a wake while testing log capping"; }
  reap "$pid"
  pass "triage log capping handles wc byte counts with leading spaces"
}

# --- heartbeat: no-change absorbed, backstop surfaces a missed status --------

test_heartbeat_no_change_absorbed() {
  local dir state fakebin out pid
  dir=$(make_case heartbeat-absorb); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  # A truly quiet fleet (no windows, no statuses) with a fast heartbeat cadence.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
  pid=$!
  # Deliberately the flat wait, not wait_cycle. Every other absorb here is decided
  # by the cycle that first sees the armed trigger, so "one completed cycle" is the
  # right gate. The heartbeat is not: it fires on whichever cycle first sees
  # .last-heartbeat age >= FM_HEARTBEAT, and age_of truncates to whole seconds, so
  # with FM_POLL=1 it lands on cycle 2 or cycle 3 depending purely on sub-second
  # alignment. Gating on a cycle count made this case flake; the backoff streak
  # below needs a wall-clock wait long enough to cover either landing.
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a no-change heartbeat (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "no-change heartbeat printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "no-change heartbeat enqueued a durable wake record"
  [ "$(cat "$state/.heartbeat-streak" 2>/dev/null || echo 0)" -ge 1 ] || fail "heartbeat backoff streak did not advance while absorbing"
  reap "$pid"
  pass "a heartbeat with no captain-relevant change is absorbed and backs off the cadence"
}

test_heartbeat_backstop_surfaces_unsurfaced_status() {
  local dir state fakebin out drain_out sig pid
  dir=$(make_case heartbeat-backstop); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  # A captain-relevant status whose .seen-* signature ALREADY matches (so the
  # per-poll signal scan stays quiet) but which was never surfaced (no
  # .hb-surfaced-* marker). This stands in for a per-wake-path miss; the heartbeat
  # fleet-scan backstop must catch it and wake firstmate.
  printf 'done: PR https://example.test/pr/5\n' > "$state/miss.status"
  sig=$(seen_sig "$state/miss.status"); printf '%s' "$sig" > "$state/.seen-miss_status"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "heartbeat backstop did not surface an unsurfaced captain-relevant status"
  grep -Fx "heartbeat" "$out" >/dev/null || fail "backstop did not exit with a heartbeat wake"
  [ "$(cat "$state/.hb-surfaced-miss" 2>/dev/null || true)" = "done: PR https://example.test/pr/5" ] \
    || fail "backstop did not record the status as surfaced (would re-fire next heartbeat)"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the backstop heartbeat failed"
  grep "$(printf '\theartbeat\t')" "$drain_out" >/dev/null || fail "backstop heartbeat was not queued"
  pass "heartbeat backstop fail-safe surfaces a captain-relevant status the per-wake path missed"
}

# --- beacon stays fresh while absorbing -------------------------------------

test_beacon_stays_fresh_while_absorbing() {
  local dir state fakebin out status_file pid m1 m2 now
  dir=$(make_case beacon-fresh); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: a\n' > "$status_file"
  # Provably working so the working: notes are absorbed (the path that must keep the
  # beacon fresh).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_live "$pid" 15 || { reap "$pid"; fail "watcher exited while absorbing the first benign signal"; }
  m1=$(file_mtime "$state/.last-watcher-beat")
  # A second benign signal keeps it absorbing; the beacon must keep advancing.
  printf 'working: b\n' >> "$status_file"
  wait_live "$pid" 20 || { reap "$pid"; fail "watcher exited while absorbing a second benign signal"; }
  m2=$(file_mtime "$state/.last-watcher-beat")
  now=$(date +%s)
  if [ -z "$m1" ] || [ -z "$m2" ]; then
    reap "$pid"
    fail "watcher beacon missing while absorbing"
  fi
  [ "$m2" -ge "$m1" ] || { reap "$pid"; fail "beacon mtime regressed while absorbing"; }
  [ "$(( now - m2 ))" -lt 10 ] || { reap "$pid"; fail "beacon went stale while absorbing (age $(( now - m2 ))s)"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "absorbing benign signals enqueued a wake"; }
  reap "$pid"
  pass "the liveness beacon stays fresh while the watcher absorbs benign wakes (fm-guard never false-alarms)"
}

# --- afk coherence: the daemon owns triage; the watcher does not double-triage ---

test_afk_present_reverts_watcher_to_one_shot() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case afk-coherence); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: routine note\n' > "$status_file"
  date '+%s' > "$state/.afk"   # away mode: the supervise-daemon owns triage
  # Set a PROVABLY-WORKING verdict: if afk failed to bypass the provably-working
  # check, this no-verb signal would be absorbed (not surfaced). The test asserting
  # a surface therefore also proves afk reverts to one-shot and skips the costly read.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "with .afk present the watcher did not exit one-shot for a benign signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "afk-mode watcher did not surface the signal for the daemon"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the afk-mode signal failed"
  grep "$(printf '\tsignal\t%s\t' "$(basename "$status_file")")" "$drain_out" >/dev/null \
    || fail "afk-mode benign signal was not queued for the daemon to classify"
  pass "with .afk present the watcher reverts to one-shot so the daemon owns triage (no double-triage)"
}

# A paused pane can first appear as a changed hash. In AFK mode that initial path
# must still hand off the plain window identity to the daemon, rather than running
# the normal-mode pause re-surface and decorating the stale identity.
test_afk_paused_changed_pane_hands_off_plain_stale() {
  local dir state fakebin out drain_out capture_file statusf window key sig pid back
  dir=$(make_case afk-paused-changed-pane); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-afk-held"
  printf 'idle, awaiting upstream\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/afk-held.meta"
  statusf="$state/afk-held.status"
  printf 'paused: awaiting the upstream tool release\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$UNAME_S" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-afk-held_status"
  date '+%s' > "$state/.afk"
  key=$(printf '%s' "$window" | tr '.:/' '___')

  # Deliberately do not seed .hash-*: this is the changed-pane path that used to
  # call handle_paused_stale before AFK's one-shot daemon handoff.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream tool release' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "AFK paused changed pane did not hand off a stale wake"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "AFK paused stale did not preserve its plain window identity: $(cat "$out")"
  grep -F "awaiting external" "$out" >/dev/null && fail "AFK watcher decorated a stale identity instead of handing it to the daemon"
  [ ! -e "$state/.paused-$key" ] || fail "AFK watcher recorded normal-mode pause tracking instead of handing off"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after AFK paused stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "stale: $window" >/dev/null \
    || fail "AFK paused stale was not queued with the plain window identity"
  pass "AFK changed paused panes hand off plain stale identities for daemon-owned pause triage"
}

# --- signals and stale panes for a task under captain control ----------------
# 2026-09-17: the captain sat in a worker's window, the watcher fired a stale
# wake on the quiet pane anyway, and firstmate put that worker's own question
# back to the captain who was already answering it. docs/captain-driven.md owns
# the contract; these cases hold the watcher to it from both wake paths, and
# hold it to giving the task back when he leaves.

# One attached-client row in the exact shape tmux 3.4 printed on the live fleet
# for the -F bin/fm-captain-driven-lib.sh asks for (captured 2026-09-17):
#   1789646192<TAB>firstmate:fm-nm-upstream-port-test-gate-g2<TAB>firstmate:2<TAB>@2
write_client_row() {  # <file> <window-name-target> <last-keystroke-epoch>
  printf '%s\t%s\t%s\t%s\n' "$3" "$2" "sess:9" "@9" > "$1"
}

test_captain_driven_signal_absorbed() {
  local dir state fakebin out clients pid
  dir=$(make_case captain-driven-signal); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; clients="$dir/clients.txt"
  fm_write_meta "$state/task.meta" "window=sess:fm-task" "kind=ship"
  # A verb that would ordinarily surface at once, so the absorb can only be the
  # captain-driven skip and never the no-verb path.
  printf 'needs-decision: which shape?\n' > "$state/task.status"
  write_client_row "$clients" "sess:fm-task" "$(date +%s)"
  watch_bg "$state" "$fakebin" "$out" env FM_FAKE_TMUX_CLIENTS="$clients"
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher exited for a captain-driven task's status append: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a captain-driven task's status append printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "a captain-driven task's status append enqueued a durable wake record"
  [ -s "$state/.seen-task_status" ] || fail "the skipped signal did not advance its suppressor, so it would replay as a flood on resumption"
  reap "$pid"
  pass "a captain-driven task's status append wakes nobody and leaves nothing to replay"
}

# Incident from 2026-11-24, with the worker's original timestamp, decision key
# and request. Use separate watcher processes and delay the drain until both
# keys have fired: rearming must not replace the older request in the queue.
test_captain_driven_blocker_delivery() {
  local mode dir state id=walkthrough clients status incident unkeyed pid marker
  local -a watcher_env
  incident='[t=1795556895] blocked [key=nm-review-release]: Firstmate intervention needed to release this run.'
  unkeyed='blocked: Please free the review slot.'
  for mode in signed attached; do
    dir=$(make_case "blocker-$mode"); state="$dir/state"; clients="$dir/clients"
    status="$state/$id.status"; marker="$state/$id.turn-ended"
    fm_write_meta "$state/$id.meta" "window=sess:fm-$id" 'kind=ship'
    : > "$clients"
    if [ "$mode" = signed ]; then
      grant_exemption "$dir" "$id" "Captain requested direct control of this session."
    else
      write_client_row "$clients" "sess:fm-$id" "$(date +%s)"
    fi
    watcher_env=(FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_FAKE_TMUX_CLIENTS="$clients"
      FM_CAPTAIN_DRIVEN_GRACE=600 FM_POLL=0.2 FM_SIGNAL_GRACE=0.3)
    touch "$state/.last-check"
    watch_bg "$state" "$dir/fakebin" "$dir/first" "${watcher_env[@]}"
    pid=$!
    printf '%s\n' "$incident" 'blocked [key=old]: obsolete request' \
      'resolved [key=old]: owner released it' 'needs-decision [key=choice]: private question' \
      'working: private progress' >> "$status"
    touch "$marker"
    wait_for_exit "$pid" 60 || { reap "$pid"; fail "$mode watcher absorbed the open review blocker"; }
    grep -Fx "  signal: $id | $incident" "$dir/first" >/dev/null || fail "$mode wake lost the worker report"

    # This append lands with no watcher running. It opens an independent key
    # while the first request is still open and its wake is still undrained.
    printf '%s\n' "$unkeyed" 'blocked [key=access]: Grant access to the report.' >> "$status"
    printf 'done: ordinary worker finished\n' > "$state/ordinary.status"
    watch_bg "$state" "$dir/fakebin" "$dir/second" "${watcher_env[@]}"
    pid=$!
    wait_for_exit "$pid" 60 || { reap "$pid"; fail "$mode watcher missed an unkeyed blocker across restart"; }
    grep -Fx "  signal: $id | $unkeyed" "$dir/second" >/dev/null || fail "$mode wake lost the unkeyed reason"
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drained" || fail "could not drain $mode"
    [ "$(grep -Fc "$id | $incident" "$dir/drained")" = 1 ] || fail "$mode drain lost or repeated the incident"
    [ "$(grep -Fc "$id | $unkeyed" "$dir/drained")" = 1 ] || fail "$mode drain lost or repeated the second key"
    [ "$(grep -Fc "$id | blocked [key=access]: Grant access to the report." "$dir/drained")" = 1 ] || fail "$mode merged independent keys"
    grep -F 'signal: ordinary | done: ordinary worker finished' "$dir/second" >/dev/null || fail "$mode wake lost an ordinary signal"
    grep -F 'signal: ordinary | done: ordinary worker finished' "$dir/drained" >/dev/null || fail "$mode drain lost an ordinary signal"
    if grep -E 'obsolete request|private question|private progress|ended its turn' \
        "$dir/first" "$dir/second" "$dir/drained" >/dev/null || grep -F "$incident" "$dir/second" >/dev/null; then
      fail "$mode watcher relayed a resolved, private, or already delivered event"
    fi

    printf '%s\n' 'resolved: review slot available' 'working: private progress' >> "$status"
    touch "$marker"
    watch_bg "$state" "$dir/fakebin" "$dir/rearm" "${watcher_env[@]}"
    pid=$!
    wait_cycle "$pid" "$state" 50 || { reap "$pid"; fail "$mode rearm replayed a handled wake"; }
    reap "$pid"
    [ "$(cat "$state/.seen-${id}_status")" = "$(seen_sig "$status")" ] || fail "$mode rearm missed progress"
    [ ! -s "$dir/rearm" ] && [ ! -s "$state/.wake-queue" ] || fail "$mode rearm queued a duplicate"
  done
  pass "signed and attached workers deliver only open blockers once across a turn-end, restart and rearm"
}

# The away daemon classifies the latest note. Keep the private question out of
# that path and deliver the open request on return, including after a detach.
test_captain_driven_blockers_after_away_mode() {
  local dir state id=worker clients pid mode status
  local -a watcher_env
  for mode in signed detached; do
    dir=$(make_case "blocker-away-$mode"); state="$dir/state"
    clients="$dir/clients"; status="$state/$id.status"
    fm_write_meta "$state/$id.meta" "window=sess:fm-$id" 'kind=ship'
    : > "$clients"
    if [ "$mode" = signed ]; then
      grant_exemption "$dir" "$id" 'captain controls this worker'
    else
      write_client_row "$clients" "sess:fm-$id" "$(date +%s)"
    fi
    watcher_env=(FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_FAKE_TMUX_CLIENTS="$clients"
      FM_CAPTAIN_DRIVEN_GRACE=600 FM_POLL=0.2 FM_SIGNAL_GRACE=0.1)
    # Hold the pane busy so the independent away-mode stale wake cannot fire.
    printf 'Working...\n' > "$dir/pane"
    watcher_env+=(FM_FAKE_TMUX_CAPTURE="$dir/pane" FM_BUSY_REGEX='Working')
    # In away mode a due heartbeat itself fires. Keep it out of this fixture.
    touch "$state/.afk" "$state/.last-check" "$state/.last-heartbeat"
    printf '%s\n' 'blocked [key=open]: release run' 'blocked [key=old]: cancelled run' \
      'needs-decision [key=private]: captain question' > "$status"
    watch_bg "$state" "$dir/fakebin" "$dir/away" "${watcher_env[@]}"
    pid=$!
    wait_cycle "$pid" "$state" 45 || { reap "$pid"; fail "$mode fired in away mode"; }
    printf '%s\n' 'resolved [key=old]: cancelled' 'working: private progress' >> "$status"
    wait_cycle "$pid" "$state" 45 || { reap "$pid"; fail "$mode fired on a resolution in away mode"; }
    reap "$pid"
    [ "$(cat "$state/.seen-${id}_status")" = "$(seen_sig "$status")" ] || fail "away watcher missed the resolution"
    [ ! -s "$dir/away" ] && [ ! -s "$state/.wake-queue" ] || fail "away watcher exposed captain activity"
    rm "$state/.afk"
    : > "$clients"
    watch_bg "$state" "$dir/fakebin" "$dir/normal" "${watcher_env[@]}"
    pid=$!
    wait_for_exit "$pid" 60 || { reap "$pid"; fail "$mode lost an open blocker across return"; }
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain" || fail "$mode return drain failed"
    [ "$(grep -Fc 'worker | blocked [key=open]: release run' "$dir/drain")" = 1 ] || fail "$mode lost deferred blocker"
    grep -F 'worker | blocked [key=open]: release run' "$dir/normal" >/dev/null || fail "normal watcher lost worker words"
    if grep -E 'cancelled|private|captain question' "$dir/drain" "$dir/normal" >/dev/null; then
      fail "$mode relayed private or resolved activity"
    fi
    [ ! -e "$state/$id.captain-blockers" ] || fail "$mode kept an already delivered request"
  done
  pass "return from away mode delivers open captain-driven blockers and suppresses resolutions and private questions"
}

test_captain_driven_blocker_under_hold() (
  local dir state id=held hold sig pid action='awaiting maintainer approval'
  dir=$(make_case blocker-under-hold); state="$dir/state"
  fm_write_meta "$state/$id.meta" "window=sess:fm-$id" 'kind=ship'
  grant_exemption "$dir" "$id" "Captain requested direct control of this session."
  # Exercise the production verifier using only this fixture's own secret.
  # shellcheck source=bin/fm-ci-waiver-lib.sh
  . "$ROOT/bin/fm-ci-waiver-lib.sh"
  sig=$(fm_ci_waiver_upstream_wait_token "$id" "$action" < "$dir/config/ci-waiver-secret") || fail "fixture signing failed"
  touch "$state/.last-check"
  for hold in captain-pause upstream-wait; do
    if [ "$hold" = captain-pause ]; then
      touch "$state/$id.captain-pause"
    else
      printf '%s\t%s\t%s\n' "$(date +%s)" "$sig" "$action" > "$state/$id.upstream-wait"
    fi
    printf 'blocked: help during %s\n' "$hold" >> "$state/$id.status"
    watch_bg "$state" "$dir/fakebin" "$dir/out" FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_POLL=0.2 FM_SIGNAL_GRACE=0.1
    pid=$!
    wait_cycle "$pid" "$state" 50 || { reap "$pid"; fail "captain control outranked $hold"; }
    reap "$pid"
    [ "$(cat "$state/.seen-${id}_status")" = "$(seen_sig "$state/$id.status")" ] || fail "$hold was not processed"
    [ ! -s "$state/.wake-queue" ] && [ ! -s "$dir/out" ] || fail "$hold leaked a blocker"
    rm -f "$state/$id.$hold"
  done
  pass "explicit pauses and verified upstream waits suppress blockers even for a captain-driven worker"
)

test_captain_driven_stale_pane_absorbed() {
  local dir state fakebin out clients capture_file window key pane_hash sig pid
  dir=$(make_case captain-driven-stale); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; clients="$dir/clients.txt"; capture_file="$dir/pane.txt"
  window="sess:fm-done"
  printf 'finished, awaiting review' > "$capture_file"
  fm_write_meta "$state/done.meta" "window=$window" "kind=ship"
  printf 'done: PR https://example.test/pr/3\n' > "$state/done.status"
  sig=$(seen_sig "$state/done.status"); printf '%s' "$sig" > "$state/.seen-done_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "finished, awaiting review")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  write_client_row "$clients" "$window" "$(date +%s)"
  # A re-surface window far longer than this test runs, so the only thing that
  # can end the watcher here is a surface the absorb should have held. The same
  # knob test_exempt_stale_absorbed uses for the signed record, because the
  # captain ruled the two routes behave identically.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CLIENTS="$clients" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=999999 FM_STALE_ESCALATE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 40 2; then
    reap "$pid"; fail "watcher exited on a captain-driven task's quiet pane instead of absorbing it: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a captain-driven task's quiet pane printed a wake reason inside the window: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "a captain-driven task's quiet pane enqueued a durable wake record inside the window"
  reap "$pid"
  pass "a captain-driven task's quiet pane is absorbed inside the recheck window, not surfaced every poll"
}

# The same for a window he is merely SITTING in: the captain's ruling of
# 2026-12-01 ("Captain-driven agents notify themselves ... Watcher doesn't do
# it") superseded the bounded recheck both routes used to share, so even past
# the re-surface window its pane is never captured at all. The signed record's
# own version of this is test_exempt_stale_resurfaces_after_the_cadence.
test_captain_driven_stale_resurfaces_after_the_cadence() {
  local dir state fakebin out clients capture_file window key pane_hash sig pid
  dir=$(make_case captain-driven-resurface); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; clients="$dir/clients.txt"; capture_file="$dir/pane.txt"
  window="sess:fm-quiet"
  printf 'idle prompt, finished' > "$capture_file"
  fm_write_meta "$state/quiet.meta" "window=$window" "kind=ship"
  printf 'working: captain took this over by hand\n' > "$state/quiet.status"
  sig=$(seen_sig "$state/quiet.status"); printf '%s' "$sig" > "$state/.seen-quiet_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle prompt, finished")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  write_client_row "$clients" "$window" "$(date +%s)"
  : > "$dir/captures.log"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CLIENTS="$clients" FM_FAKE_TMUX_CAPTURE_LOG="$dir/captures.log" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=0 FM_STALE_ESCALATE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_cycle "$pid" "$state" 40 2 \
    || { reap "$pid"; fail "a task the captain is sitting in woke firstmate past the re-surface window: $(cat "$out")"; }
  reap "$pid"
  [ ! -s "$state/.wake-queue" ] || fail "a task the captain is sitting in was queued for firstmate: $(cat "$state/.wake-queue")"
  [ ! -s "$dir/captures.log" ] || fail "the watcher captured the pane of a window the captain is sitting in: $(cat "$dir/captures.log")"
  pass "a task the captain is sitting in is never re-surfaced and its pane is never captured, exactly as a signed one"
}

test_supervision_resumes_when_the_captain_leaves() {
  local dir state fakebin out drain_out clients pid
  dir=$(make_case captain-leaves); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; clients="$dir/clients.txt"
  fm_write_meta "$state/task.meta" "window=sess:fm-task" "kind=ship"
  printf 'working: driving this by hand\n' > "$state/task.status"
  write_client_row "$clients" "sess:fm-task" "$(date +%s)"
  watch_bg "$state" "$fakebin" "$out" env FM_FAKE_TMUX_CLIENTS="$clients"
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher exited while the captain was driving: $(cat "$out")"
  fi
  # He leaves the window, and the worker then says something worth a wake.
  : > "$clients"
  printf 'done: PR https://example.test/pr/9\n' >> "$state/task.status"
  wait_for_exit "$pid" 60 || { reap "$pid"; fail "supervision did not resume after the captain left the window"; }
  grep -F "signal: $state/task.status" "$out" >/dev/null \
    || fail "the first append after the captain left did not surface: $(cat "$out")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the resumed signal failed"
  grep "$(printf '\tsignal\ttask.status\t')" "$drain_out" >/dev/null || fail "the resumed signal was not queued"
  pass "supervision resumes by itself once the captain leaves the window, with no command"
}

# --- a worker paused on the captain's order raises no wake at all ------------
# The captain, 2026-10-01: "when a worker you told to PAUSE pauses then it
# should not notify you". bin/fm-fleet-pause.sh owns the record; these hold the
# watcher to it on every wake path, and to waking again once it is resumed.

test_captain_paused_signal_and_turn_end_absorbed() {
  local dir state fakebin out pid
  dir=$(make_case captain-paused-signal); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  fm_write_meta "$state/task.meta" "window=sess:fm-task" "kind=ship"
  printf '%s\t%s\n' "$(date +%s)" "working: implementing" > "$state/task.captain-pause"
  # A verb that would surface at once, plus a bare turn-end past its quiet window.
  printf 'needs-decision: which shape?\n' > "$state/task.status"
  : > "$state/task.turn-ended"
  watch_bg "$state" "$fakebin" "$out" FM_TURN_END_QUIET_SECS=0
  pid=$!
  if ! wait_cycle "$pid" "$state" 30 2; then
    reap "$pid"; fail "watcher exited for a paused worker's status append or turn-end: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a paused worker's signal printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "a paused worker's signal enqueued a durable wake record"
  [ -s "$state/.seen-task_status" ] || fail "the skipped signal did not advance its suppressor, so it would replay on resume"
  reap "$pid"
  pass "a worker paused on the captain's order wakes nobody on a status append or a turn-end"
}

test_captain_paused_stale_never_resurfaces() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case captain-paused-stale); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="sess:fm-held"
  printf 'idle prompt, paused' > "$capture_file"
  fm_write_meta "$state/held.meta" "window=$window" "kind=ship"
  printf 'working: implementing\n' > "$state/held.status"
  sig=$(seen_sig "$state/held.status"); printf '%s' "$sig" > "$state/.seen-held_status"
  printf '%s\t%s\n' "$(date +%s)" "working: implementing" > "$state/held.captain-pause"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle prompt, paused")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # A zero recheck window: the exact setting that makes a captain-driven pane
  # re-surface at once (test_captain_driven_stale_resurfaces_after_the_cadence),
  # so only the pause skip can keep this one silent.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=0 FM_STALE_ESCALATE_SECS=0 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_cycle "$pid" "$state" 40 3; then
    reap "$pid"; fail "watcher surfaced a paused worker's quiet pane: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a paused worker's quiet pane printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "a paused worker's quiet pane enqueued a durable wake record"
  reap "$pid"
  pass "a paused worker's quiet pane raises no stale wake, not even the bounded recheck"
}

test_supervision_resumes_when_the_pause_is_lifted() {
  local dir state fakebin out pid
  dir=$(make_case captain-paused-resume); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  fm_write_meta "$state/task.meta" "window=sess:fm-task" "kind=ship"
  printf 'working: implementing\n' > "$state/task.status"
  printf '%s\t%s\n' "$(date +%s)" "working: implementing" > "$state/task.captain-pause"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_cycle "$pid" "$state" 30; then
    reap "$pid"; fail "watcher exited while the worker was paused: $(cat "$out")"
  fi
  rm -f "$state/task.captain-pause"
  printf 'done: PR https://example.test/pr/9\n' >> "$state/task.status"
  wait_for_exit "$pid" 60 || { reap "$pid"; fail "supervision did not resume after the pause was lifted"; }
  grep -F "signal: $state/task.status" "$out" >/dev/null \
    || fail "the first append after the resume did not surface: $(cat "$out")"
  pass "supervision resumes as soon as the pause record is gone"
}

# --- an idle pane whose footer animates still goes stale (real tmux) ----------
# Regression for 2026-12-03: an ELN worker sat idle at its composer from
# 10:46:36 to 10:49:00 UTC with work it still owed, and no stale wake ever came.
# The captain's status line advances a rune glyph about once a second
# (refreshInterval), so every idle Claude pane's capture differed between polls
# and the stale layer, which needs three identical captures, almost never fired:
# sampled every 10s over 18 idle minutes, 0 of 104 captures 20s apart matched,
# and all nine distinct captures were identical once the rune was masked.
# tests/fixtures/pane-footer/ holds the exact bytes of that footer, captured from
# a live idle Claude pane and a live busy one on 2026-12-03 with
# `tmux capture-pane -p -S -40`; the pane program below redraws it five times a
# second through the real rune frames, the way the status line does.
# It runs on a private tmux server (TMUX_TMPDIR, with TMUX unset by tests/lib.sh),
# never the operator's.
animated_footer_pane() {  # <dir> -> prints the pane program path
  local prog="$1/pane.sh"
  cat > "$prog" <<'SH'
#!/usr/bin/env bash
# Byte semantics, so the rune swap below is the same on any locale.
export LC_ALL=C
fix=$1 busy=$2
mapfile -t foot < "$fix/claude-idle.txt"
[ "$busy" = 0 ] || foot[6]=$(cat "$fix/claude-busy-mode-line.txt")
runes=(ᚬ ᚭ ᚮ ᚯ ᚰ ᚩ ᚫ ᚥ ᚲ)
i=0
while :; do
  frame=$'\033[H'
  for n in 1 2 3 4 5 6 7 8 9 10; do frame+="worker output line $n"$'\033[K\n'; done
  for l in "${foot[@]}"; do
    # Two spaces and a three-byte rune open the status line.
    case "$l" in *BotOverflow*) l="  ${runes[i % 9]}${l:5}" ;; esac
    frame+="$l"$'\033[K\n'
  done
  printf '%s' "$frame"
  i=$((i + 1))
  sleep 0.2
done
SH
  chmod +x "$prog"
  printf '%s\n' "$prog"
}

# Starts the private server with one animated pane; 1 when tmux is unusable here.
animated_footer_server() {  # <dir> <busy:0|1>
  local dir=$1 busy=$2 prog a b i=0
  command -v tmux >/dev/null 2>&1 || return 1
  # tests/lib.sh unsets TMUX; refuse rather than start a pane on whatever
  # server an inherited TMUX names.
  [ -z "${TMUX:-}" ] || return 1
  export TMUX_TMPDIR="$dir/tmux"
  mkdir -p "$TMUX_TMPDIR"
  prog=$(animated_footer_pane "$dir")
  tmux -f /dev/null new-session -d -s fmtest -n fm-anim -x 220 -y 40 \
    "$prog '$ROOT/tests/fixtures/pane-footer' $busy" 2>/dev/null || return 1
  tmux set-option -g automatic-rename off 2>/dev/null
  # The fixture is only evidence if the pane really animates: two captures a
  # few frames apart must differ, and only in the footer.
  while [ "$i" -lt 30 ]; do
    a=$(tmux capture-pane -p -t fmtest:fm-anim -S -40 2>/dev/null)
    sleep 0.3
    b=$(tmux capture-pane -p -t fmtest:fm-anim -S -40 2>/dev/null)
    case "$a" in *BotOverflow*) [ "$a" = "$b" ] || return 0 ;; esac
    i=$((i + 1))
  done
  fail "the animated test pane never changed between captures"
}

# Only ever the case's own private server: an explicit socket under <dir>.
animated_footer_stop() {  # <dir>
  tmux -S "$1/tmux/tmux-$(id -u)/default" kill-server 2>/dev/null || true
}

test_idle_pane_with_animated_footer_surfaced() {
  local dir state fakebin out drain_out window sig pid
  dir=$(make_case animated-footer-idle); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; window="fmtest:fm-anim"
  (
    # shellcheck disable=SC2064 # $dir is fixed for this case; expand it now.
    trap "animated_footer_stop '$dir'" EXIT
    animated_footer_server "$dir" 0 || { echo "skip: no private tmux server for the animated-footer case"; exit 0; }
    printf 'window=%s\nkind=ship\n' "$window" > "$state/anim.meta"
    printf 'working: implementing\n' > "$state/anim.status"
    sig=$(seen_sig "$state/anim.status"); printf '%s' "$sig" > "$state/.seen-anim_status"
    # Not provably working: the worker stopped with work it still owes.
    # Pinned here: earlier cases leave their own verdict exported.
    FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 \
      FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!
    wait_for_exit "$pid" 150 || fail "an idle pane whose status line animates never went stale"
    grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the stale wake for the animated idle pane"
    FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the animated idle stale failed"
    grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "the animated idle stale was not queued"
    pass "an idle pane whose status line animates is still surfaced as stale"
  ) || exit 1
}

test_busy_pane_with_animated_footer_absorbed() {
  local dir state fakebin out window sig pid
  dir=$(make_case animated-footer-busy); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; window="fmtest:fm-anim"
  (
    # shellcheck disable=SC2064 # $dir is fixed for this case; expand it now.
    trap "animated_footer_stop '$dir'" EXIT
    animated_footer_server "$dir" 1 || { echo "skip: no private tmux server for the animated-footer case"; exit 0; }
    printf 'window=%s\nkind=ship\n' "$window" > "$state/anim.meta"
    printf 'working: implementing\n' > "$state/anim.status"
    sig=$(seen_sig "$state/anim.status"); printf '%s' "$sig" > "$state/.seen-anim_status"
    # Pinned here: earlier cases leave their own verdict exported.
    FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 \
      FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!
    # Six complete cycles is twice what an idle pane needs to go stale.
    wait_cycle "$pid" "$state" 150 6 || fail "watcher surfaced a busy pane whose status line animates: $(cat "$out")"
    reap "$pid"
    grep -F "stale:" "$out" >/dev/null && fail "a busy animated pane was reported stale"
    pass "a busy pane whose status line animates is never reported stale, because the busy footer is still read"
  ) || exit 1
}

test_signal_reason_is_actionable_classifier
test_stale_is_terminal_classifier
test_scan_captain_relevant_statuses_classifier
test_classifier_primitives
test_crew_is_provably_working_classifier
test_status_is_paused_classifier
test_crew_absorb_class_classifier
test_signal_crew_provably_working_classifier
test_provably_working_signal_absorbed
test_turn_ended_provably_working_absorbed
test_bare_turn_ended_absorbed_inside_the_quiet_window
test_turn_ended_beside_a_status_write_is_not_bare
test_turn_ended_not_working_surfaced
test_working_note_not_working_surfaced
test_actionable_signal_surfaced
test_reported_pr_moves_the_recorded_fact_and_the_poll
test_open_time_pr_report_is_recorded_while_absorbed
test_terminal_stale_surfaced
test_stale_terminal_status_overridden_by_active_run
test_stale_limit_dialog_surfaced_despite_provably_working
test_stale_limit_dialog_respects_declared_pause
test_exempt_stale_absorbed
test_exempt_stale_resurfaces_after_the_cadence
test_nonterminal_stale_provably_working_absorbed_then_escalated
test_wedge_escalation_marks_demand_deep_inspection_after_threshold
test_wedge_escalation_resets_when_pane_becomes_active
test_crew_run_is_active_classifier
test_quiet_pane_over_an_active_run_stays_silent
test_quiet_run_escalates_as_before
test_captain_driven_quiet_pane_makes_no_run_read
test_quiet_wait_replays_the_2026_12_29_check_waits
test_quiet_wait_alerts_once_after_checks_finish_green
test_quiet_wait_alerts_once_after_checks_fail
test_quiet_wait_finished_checks_unseen_running_alert_at_once
test_quiet_wait_uses_this_prs_entry_from_a_partial_round
test_quiet_wait_names_failing_checks_and_excuses_the_attestation
test_quiet_wait_bounds_a_background_command
test_quiet_wait_unreadable_alerts_as_today
test_quiet_wait_never_silences_a_worker_owed_an_answer
test_quiet_wait_push_replacing_the_head
test_quiet_pane_waiting_on_checks_stays_silent_then_alerts_once
test_nonterminal_stale_not_working_surfaced
test_nonterminal_stale_paused_absorbed_then_resurfaced
test_exited_declared_pause_is_bounded_but_live_gate_surfaces
test_live_declared_pause_survives_pane_hash_churn
test_secondmate_paused_resurfaces_in_normal_mode
test_secondmate_nonpaused_stale_remains_suppressed
test_secondmate_unpause_clears_pause_tracking
test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash
test_nonterminal_paused_rechecks_authoritative_state
test_paused_authoritative_working_preserves_wedge_timer
test_nonterminal_stale_repairs_missing_or_corrupt_timer
test_triage_log_size_cap_accepts_spaced_wc_counts
test_captain_driven_signal_absorbed
test_captain_driven_blocker_delivery
test_captain_driven_blockers_after_away_mode
test_captain_driven_blocker_under_hold
test_captain_driven_stale_pane_absorbed
test_captain_driven_stale_resurfaces_after_the_cadence
test_supervision_resumes_when_the_captain_leaves
test_captain_paused_signal_and_turn_end_absorbed
test_captain_paused_stale_never_resurfaces
test_supervision_resumes_when_the_pause_is_lifted
test_heartbeat_no_change_absorbed
test_heartbeat_backstop_surfaces_unsurfaced_status
test_beacon_stays_fresh_while_absorbing
test_afk_present_reverts_watcher_to_one_shot
test_afk_paused_changed_pane_hands_off_plain_stale
test_idle_pane_with_animated_footer_surfaced
test_busy_pane_with_animated_footer_absorbed
