#!/usr/bin/env bash
# Turn-end guard for any firstmate PRIMARY session: the main home OR a
# secondmate's own home. A secondmate runs its own primary firstmate session and
# is guarded exactly like the main primary; only child crew/scout worktrees are
# exempt (see the scoping block below and docs/turnend-guard.md).
#
# fm-guard.sh (bin/fm-guard.sh) is pull-based: it only warns when some other
# supervision script happens to run. A primary session that ends a turn without
# resuming its harness supervision protocol, and then never runs another
# fleet-touching command itself, can sit blind for hours.
# This script is push-based: verified harness turn-end hooks invoke it every time
# the primary is about to end a turn.
# Claude and codex can block directly by preserving exit status 2 and stderr.
# OpenCode, pi, and grok adapters use the same predicate and force one bounded
# follow-up because their turn-end events are passive.
# See docs/turnend-guard.md for the per-harness mechanics, validation evidence,
# and fail-open tradeoffs.
#
# It blocks for FIVE independent reasons, reported together in one banner so a
# permanently broken watcher cannot hide the others:
#   1. in-flight work with no live watcher (the original blind-turn reason),
#      excluding the seconds in which one watcher has exited and the next
#      dormant arm is taking the watch over - a handover is supervision working,
#      not supervision missing (fm_watcher_takeover_pending, bin/fm-wake-lib.sh);
#      under Codex, in-flight work with no confirmed wake relay instead, because
#      a live watcher cannot wake an idle Codex session (bin/fm-codex-relay.sh),
#   2. the branch NEXT to land in a project whose CI was measured against a base
#      that has since moved (bin/fm-stale-base.sh, which owns that predicate, the
#      landing queue, and the remedy; a branch it reports as parked behind
#      another owes nothing yet and never blocks),
#   3. a direct report sitting in a state that owes firstmate an action, past the
#      grace window, unacted on, or sitting in a declared external wait that has
#      stood past the recheck window with no recheck recorded (bin/fm-ack-lib.sh,
#      which owns both predicates), and
#   4. a validation whose no-mistakes step has stopped advancing past the
#      threshold (bin/fm-nm-stall.sh, which owns that predicate and its remedy), and
#   5. a dormant-arm pool below its floor (bin/fm-arm-pool-lib.sh, which owns the
#      count, the target, and the floor), only in a supervision mode whose
#      protocol runs that pool (bin/fm-supervision-instructions.sh --pool-mode
#      owns which; reason 1's handover exception follows the same answer).
#
# Why reason 5 is a turn-end block and not a mid-turn one. The pool is what lets a
# wake reach firstmate without firstmate spending a call on re-arming, so refilling
# it is the one piece of watcher maintenance still owed - and the whole point is
# that it is never owed on the captain's critical path. Turn end is the only moment
# that is true of: the work of the turn is done, and issuing the refill costs the
# captain nothing. Reason 1 still covers the case that actually matters for safety,
# a fleet with no watcher at all; this one fires earlier, while supervision is
# still healthy but down to its last ears.
#
# Why reason 3 is here and not only in bin/fm-guard.sh. That guard has raised
# this exact finding since #35, and it exits 0 - it warns, then the turn ends
# anyway, so acting on it was a matter of the agent choosing to. The finding was
# never the weak part; its consequence was. Reason 1 is the precedent: it is also
# a condition bin/fm-guard.sh warns about, and making it block at turn end is
# what has caught two real supervision blackouts on this box. Reason 3 is the
# same predicate given the same consequence, so a turn cannot end with a worker's
# reported state unanswered.
#
# Reason 3 stays quiet on a healthy fleet for the reasons bin/fm-ack-lib.sh owns:
# a ten-minute grace, an ack that silences a state firstmate has already handled
# for as long as the captain takes to answer, and a current-state confirm that
# clears a worker which has provably moved on. Its declared-wait half is quiet for
# three hours at a time, and a recorded recheck buys another three, so it asks for
# a look rather than nagging. A task the captain has signed an
# exemption for never reaches this check at all. A guard that fired constantly
# would be turned off, which is worse than no guard.
#
# Ships with TRACKED harness hook files at the repo root, so this file is
# checked out into every worktree of this repo: the primary checkout, every
# secondmate home (treehouse-leased or git-cloned), and any crewmate/scout task
# worktree spawned to work on firstmate itself (the recursive "firstmate
# improving itself" case). A secondmate home runs its OWN primary firstmate
# session, so it must be guarded like the main primary; only child crew/scout
# worktrees are exempt. It must therefore scope itself at runtime to a real
# primary checkout - the main home or a genuinely marked secondmate home - and
# stay a silent, fast no-op inside child task worktrees.
#
# Loop-guard: never block twice in the same turn. Claude Code and codex Stop
# payloads carry stop_hook_active=true when the CURRENT stop attempt was itself
# already forced by an earlier block this turn; on that signal we always allow
# the stop, whether or not watcher supervision actually got resumed. Passive
# harness adapters provide their own one-follow-up guard before calling this
# script.
# That bounds this to at most one forced continuation per turn - never a wedged,
# un-endable session - while still nagging again on a later turn if the problem
# persists. Under Codex the wake relay is ensured BEFORE this check, so a stop it
# lets through still leaves the session wakeable.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
GRACE=${FM_GUARD_GRACE:-300}
WATCH="$SCRIPT_DIR/fm-watch.sh"
# Wall-clock bound on the stale-base sweep. It is purely local git reads and
# measures ~0.2s across a ten-task fleet, but this hook is the one place a hang
# wedges the whole session, so it is bounded anyway. Expiry is REPORTED, never
# treated as an all-clear.
STALE_BASE_TIMEOUT=${FM_STALE_BASE_TIMEOUT:-10}
# Same bound, same reason, for the stalled-validation records read below.
NM_STALL_TIMEOUT=${FM_NM_STALL_TIMEOUT:-10}

# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-ack-lib.sh
. "$SCRIPT_DIR/fm-ack-lib.sh"

# Read the whole turn-end hook payload once; never block on unreadable/absent
# stdin.
PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] || exit 0

# jq is the repo's established JSON dependency (bin/fm-x-poll.sh uses the same
# "missing jq -> silent no-op" degrade). Without it we cannot safely read the
# loop-guard field, so we must never block - fail open, not noisy.
command -v jq >/dev/null 2>&1 || exit 0

STOP_HOOK_ACTIVE=$(printf '%s' "$PAYLOAD" | jq -r '.stop_hook_active // false' 2>/dev/null) || exit 0

# --- scope precisely to a PRIMARY checkout ----------------------------------
# A genuinely-marked secondmate home runs its OWN primary firstmate session, so
# force-INCLUDE it as a guarded primary whether treehouse leased it as a linked
# worktree (git-dir != git-common-dir) or it is a git-cloned plain checkout. This
# mirrors the cd-guard's intent that a secondmate's own session is a guarded
# primary. Only an UNMARKED checkout (or one with an invalid marker) falls
# through to the linked-worktree exemption: firstmate hands out crewmate/scout
# task worktrees as genuine linked `git worktree`s (bin/fm-spawn.sh aborts
# otherwise), whose git-dir lives under the parent repo's .git/worktrees/<name>
# and differs from the common (shared) git-dir, while a main, non-worktree
# checkout has the two equal. Child worktrees never carry the gitignored marker,
# so this exempts them while guarding every real secondmate home.
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0

# --- Codex: make sure the wake relay is running, on EVERY turn end ------------
# A Codex session that has ended its turn is woken by nothing but a user
# message, so a watcher that is merely alive at turn end is not supervision
# there: when it fires or expires, its output reaches nobody. On 2026-12-02 that
# left a worker's refused validation restart unanswered for 51 minutes.
# bin/fm-codex-relay.sh owns the remedy - one background watcher per home that
# queues each wake into the lock holder's session - and this is the
# deterministic point that keeps it running, with the Stop payload's session_id
# as the only thread it will accept: never $CODEX_THREAD_ID, which a tmux server
# started under Codex hands to every pane. It runs BEFORE the loop guard below because the
# incident's turn ended on exactly that path: the second stop of a turn that had
# already been blocked once, which is let through without any check. Starting
# the relay is a side effect, not a block, so it does not weaken the
# one-block-per-turn bound. It prints nothing on success, keeping a healthy turn
# end silent, and its exit status is the Codex half of reason 1 below.
CODEX_RELAY_RC=
CODEX_RELAY_OUT=
# True when the relay's verdict, not a live watcher, decides reason 1.
codex_relay_governs() {
  case "$CODEX_RELAY_RC" in
    ''|4|5) return 1 ;;
  esac
  return 0
}
if [ -x "$SCRIPT_DIR/fm-codex-relay.sh" ] && [ "$("$SCRIPT_DIR/fm-harness.sh" 2>/dev/null)" = codex ]; then
  codex_thread=$(printf '%s' "$PAYLOAD" | jq -r '.session_id // empty' 2>/dev/null || true)
  CODEX_RELAY_RC=0
  CODEX_RELAY_OUT=$(env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-codex-relay.sh" ensure --quiet --thread "$codex_thread" 2>&1) || CODEX_RELAY_RC=$?
fi

[ "$STOP_HOOK_ACTIVE" = "true" ] && exit 0

# --- latency telemetry (never affects the block decision below) --------------
#
# The turn boundary. Paired with the pre-tool hook's tool events, it is what
# makes model thinking time observable without parsing a harness transcript:
# the gap between two hook events contains no command execution.
# bin/fm-latency-lib.sh owns the ledger and docs/configuration.md's
# "Self-latency ledger" section the reading.
#
# Placed here deliberately. After the loop guard, so a forced continuation's
# second Stop is not counted as a second turn; after the primary scope test, so
# a crewmate worktree - this file is tracked into every one of them - records
# nothing; and before the predicate, so an idle primary's turns are still timed.
# It writes one line to a private ledger, swallows every failure, and never
# exits, so it cannot change whether this guard blocks.
if [ -r "$SCRIPT_DIR/fm-latency-lib.sh" ]; then
  # shellcheck source=bin/fm-latency-lib.sh
  . "$SCRIPT_DIR/fm-latency-lib.sh" 2>/dev/null || true
  command -v fm_latency_turn_event >/dev/null 2>&1 && { fm_latency_turn_event || true; }
fi

# --- the actual predicate ----------------------------------------------------
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-arm-pool-lib.sh
. "$SCRIPT_DIR/fm-arm-pool-lib.sh"

fm_supervision_status "$STATE" "$GRACE"
[ "$FM_SUP_IN_FLIGHT" -gt 0 ] || exit 0

# Supervision belongs to the session holding this home's SESSION lock
# (state/.lock - not the watcher singleton state/.watch.lock checked below).
# A session that does not hold it cannot arm a watcher (bin/fm-watch-arm.sh
# declines from there), so telling it to repair supervision would block nearly
# every turn on work it must not touch. The same reasoning covers the stale-base
# alarm: a read-only session must not be steering another session's workers.
# This mirrors the read-only advisory mode bin/fm-guard.sh already uses. A dead
# or absent holder still alarms: nobody is supervising the in-flight work, and
# this session is the one that should take the lock and arm.
[ "$(fm_session_lock_ownership "$STATE")" = other ] && exit 0

# The dormant-arm pool's depth, read ONCE and used by two reasons below. It is
# file reads over one small directory, so it costs a turn end nothing.
# bin/fm-arm-pool-lib.sh owns the count and both numbers; this only gives its
# verdict a consequence.
POOL_DEPTH=$(fm_arm_pool_count 2>/dev/null || printf '')

# Only a supervision mode whose protocol runs a dormant-arm pool owes one, and
# only such a mode can be mid-handover between pool members.
# bin/fm-supervision-instructions.sh --pool-mode owns which modes those are, from
# the same harness selection that picks the protocol; Codex's foreground
# checkpoint, for one, never has a dormant arm, so a refill it cannot issue is a
# warning that never clears, and a leftover dormant record there is not a
# successor. Anything but an explicit "none" - an unknown harness, a failed or
# missing query - keeps the pool policy, because that is not known to be safe.
POOL_REQUIRED=1
[ "$("$SCRIPT_DIR/fm-supervision-instructions.sh" --pool-mode 2>/dev/null)" = none ] && POOL_REQUIRED=0

blind=0
if codex_relay_governs; then
  # Codex outside away mode: supervision is the relay, not a live watcher, so
  # only a relay that could not be confirmed is blind (see the relay block
  # above). Away mode (4) keeps the ordinary watcher check, because the daemon's
  # watcher is what supervises then, and so does a home with no session to
  # wake (5): no live session holds the lock, where the pre-relay live-watcher
  # test is the best evidence there is. A missing `codex queue` is not that
  # case: a session holds the lock and nothing can wake it, so it blocks.
  [ "$CODEX_RELAY_RC" = 0 ] || blind=1
else
  fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME" || blind=1
fi
# ...unless supervision is mid-handover rather than off. When the watcher that
# just fired has exited and the next dormant arm has not yet taken the singleton
# over, the lock names a dead pid for a few seconds and the check above reads
# that as a blackout. fm_watcher_takeover_pending (bin/fm-wake-lib.sh) owns the
# distinction and the evidence; it requires BOTH a beacon younger than one poll
# cycle and a pool member waiting, so a genuinely stale beacon or an empty pool
# still blocks exactly as before. Reason 5 below is untouched: a pool at or
# below its floor still ends the turn with a refill, whether or not a handover
# is under way.
if [ "$blind" = 1 ] && [ "$POOL_REQUIRED" = 1 ] && fm_watcher_takeover_pending "$STATE" "$POOL_DEPTH"; then
  blind=0
fi

# Second, independent block reason: an in-flight branch that no longer contains
# its project's current default-branch head. Every CI result on such a branch was
# measured against a base that no longer exists, so it reads as a verdict on the
# branch and is not. bin/fm-stale-base.sh owns the predicate, the silent cases,
# and the remedy wording; it is local-ref only, so it adds no network call to the
# turn-end path. bin/fm-fleet-sync.sh raises the same finding the moment a base
# moves; this is the backstop that makes it unforgettable rather than merely
# automatic, because an absorbed wake can be missed and a turn end cannot.
#
# The bounder and the sweep are BOTH optional siblings, and each is probed
# before use. This hook must stay byte-silent whenever it has nothing to say -
# every caller captures its output, and a healthy turn that prints anything is
# indistinguishable from an alarm. An unconditional `.` of a missing sibling
# prints "No such file or directory" to stderr, and calling an undefined
# function prints "command not found", so either one would turn a silent
# healthy turn into a noisy one. That is the same fail-open-and-quiet rule the
# missing-jq and empty-stdin paths above already follow.
if [ -r "$SCRIPT_DIR/fm-bounded-lib.sh" ]; then
  # shellcheck source=bin/fm-bounded-lib.sh
  . "$SCRIPT_DIR/fm-bounded-lib.sh"
fi
STALE_BASE=
if [ -x "$SCRIPT_DIR/fm-stale-base.sh" ]; then
  stale_base_rc=0
  if command -v fm_bounded_available >/dev/null 2>&1 && fm_bounded_available; then
    STALE_BASE=$(fm_bounded_run "$STALE_BASE_TIMEOUT" \
      env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-stale-base.sh" 2>/dev/null) || stale_base_rc=$?
  else
    STALE_BASE=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-stale-base.sh" 2>/dev/null) || stale_base_rc=$?
  fi
  if [ "$stale_base_rc" -eq 124 ]; then
    STALE_BASE="STALE BASE UNDETERMINABLE: the stale-base sweep did not finish within ${STALE_BASE_TIMEOUT}s, so NO branch in flight has been checked against the current base"
  fi
  # A `PARKED BASE` line is a branch that is NOT next to land in its project
  # (the landing queue, owned by that script's header). It owes nothing until
  # the branch ahead of it lands, so it must not block a turn end, and on a turn
  # where nothing else blocks, printing it would turn a silent healthy turn into
  # an alarm. It rides along only when something in the same report does block,
  # where it is the context for the one branch that was steered.
  if [ -n "$STALE_BASE" ] && ! printf '%s\n' "$STALE_BASE" | grep -qv '^PARKED BASE'; then
    STALE_BASE=
  fi
fi

# Third, independent block reason: a direct report whose reported state still
# owes firstmate an action. bin/fm-ack-lib.sh owns the predicate, the grace, both
# silencers, and the captain-signed exemption; this only gives its verdict a
# consequence. The cheap filter there means a healthy fleet forks nothing, so
# this adds no measurable cost to a turn end.
#
# It is deliberately NOT bounded by a timeout the way the stale-base sweep is:
# every read it makes is a local file stat except the current-state confirm,
# which is capped per invocation and cached, and swallowing its verdict on
# expiry would mean silently ending a turn on exactly the finding this reason
# exists to force. A confirm that cannot be read already reports as unreadable
# and still alarms.
UNACTIONED=$(fm_ack_unactioned "$STATE" 2>/dev/null || true)

# Fourth, independent block reason: a task whose no-mistakes pipeline step has
# stopped advancing. bin/fm-nm-stall.sh owns the predicate, the threshold, the
# durable record, the acknowledgement, and the wording; this only gives its
# verdict a consequence.
#
# Reported here from the durable records ALONE - no no-mistakes call, no
# subprocess per task, one small file read each - so the observation cost stays
# on the watcher's own cadence and never on a turn end. It is bounded anyway,
# for the reason the stale-base sweep is, and an expiry is reported rather than
# read as an all-clear.
NM_STALL=
if [ -x "$SCRIPT_DIR/fm-nm-stall.sh" ]; then
  nm_stall_rc=0
  if command -v fm_bounded_available >/dev/null 2>&1 && fm_bounded_available; then
    NM_STALL=$(fm_bounded_run "$NM_STALL_TIMEOUT" \
      env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-nm-stall.sh" 2>/dev/null) || nm_stall_rc=$?
  else
    NM_STALL=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-nm-stall.sh" 2>/dev/null) || nm_stall_rc=$?
  fi
  if [ "$nm_stall_rc" -eq 124 ]; then
    NM_STALL="NM STALL UNDETERMINABLE: the stalled-validation check did not finish within ${NM_STALL_TIMEOUT}s, so NO validation in flight has been checked for a step that stopped advancing"
  fi
fi

# Fifth, independent block reason: the dormant-arm pool has fallen to its floor.
#
# Measured even when reason 1 is already blocking, because the two say different
# things: reason 1 is "nothing is watching now", this is "the next few wakes have
# nobody waiting to take over". The refill answers both.
POOL_SHORT=
# The numbers a refill should reuse, so the model does not have to invent labels
# and end up with `dormant arm 2` beside `dormant arm A` in the captain's chat.
# bin/fm-arm-pool-lib.sh owns which numbers are free and why they get reused.
POOL_FREE_SLOTS=$(fm_arm_pool_free_slots 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
[ -n "$POOL_FREE_SLOTS" ] || POOL_FREE_SLOTS='(could not be read - use 1 upward and skip any number a waiting arm already reports)'
[ "$POOL_REQUIRED" = 1 ] && case "$POOL_DEPTH" in
  ''|*[!0-9]*)
    # The count could not be read at all. Reported rather than read as an
    # all-clear, exactly as the two bounded sweeps above report an expiry.
    POOL_SHORT=unknown
    ;;
  *)
    [ "$POOL_DEPTH" -lt "$FM_ARM_POOL_FLOOR" ] && POOL_SHORT=short
    ;;
esac

[ "$blind" = 1 ] || [ -n "$STALE_BASE" ] || [ -n "$UNACTIONED" ] || [ -n "$NM_STALL" ] || [ -n "$POOL_SHORT" ] || exit 0

rule='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
{
  printf '●%s\n' "$rule"
  if [ "$blind" = 1 ]; then
    afk=0
    [ -e "$STATE/.afk" ] && afk=1
    x_mode=0
    [ -f "$CONFIG/x-mode.env" ] && x_mode=1
    REASON=$("$SCRIPT_DIR/fm-supervision-instructions.sh" --afk "$afk" --x-mode "$x_mode" --repair-line 2>/dev/null \
      || printf '%s\n' 'tasks in flight, no live watcher - repair missing watcher supervision according to the session-start operating block before ending the turn')
    printf '●  TURN WOULD END BLIND - SUPERVISION IS OFF\n'
    if codex_relay_governs; then
      printf '●  %s task(s) in flight, but no wake relay could be confirmed for this Codex session, so nothing would wake it.\n' "$FM_SUP_IN_FLIGHT"
    else
      printf '●  %s task(s) in flight, but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_IN_FLIGHT" "$FM_SUP_BEACON_DESC"
    fi
    # Why the relay could not supervise, whether it failed (1) or was unavailable (5).
    case "$CODEX_RELAY_RC" in
      1|5) [ -z "$CODEX_RELAY_OUT" ] || printf '●  %s\n' "$CODEX_RELAY_OUT" ;;
    esac
    printf '●  %s\n' "$REASON"
  fi
  if [ -n "$STALE_BASE" ]; then
    [ "$blind" = 1 ] && printf '●%s\n' "$rule"
    printf '●  TURN WOULD END WITH CI MEASURED AGAINST A BASE THAT MOVED\n'
    printf '%s\n' "$STALE_BASE" | while IFS= read -r stale_line; do
      printf '●  %s\n' "$stale_line"
    done
  fi
  if [ -n "$UNACTIONED" ]; then
    { [ "$blind" = 1 ] || [ -n "$STALE_BASE" ]; } && printf '●%s\n' "$rule"
    printf '●  TURN WOULD END WITH A REPORTED STATE UNANSWERED OR A DECLARED WAIT UNCHECKED\n'
    while IFS=$'\t' read -r u_id u_verb u_age u_verdict u_open u_last; do
      [ -n "$u_id" ] || continue
      # "-" is this row format's empty; see bin/fm-ack-lib.sh's fm_ack_unactioned.
      [ "$u_open" != - ] || u_open=
      [ "$u_verb" != - ] || u_verb=
      [ "$u_verdict" != - ] || u_verdict=
      if fm_ack_row_is_recheck "$u_verb" "$u_open"; then
        # Rule 3's row: nothing is owed an ACTION here, so the wording must not
        # say firstmate failed to act. What it owes is a look at the pane and a
        # re-verification of the premise the worker stated, because that premise
        # is the thing nobody has checked (bin/fm-ack-lib.sh).
        printf '●  %s has been paused %s without a recheck.\n' \
          "$u_id" "$(fm_ack_duration "$u_age")"
        printf '●      %s\n' "$u_last"
        printf '●      read the pane and re-verify what it is waiting on, then bin/fm-ack.sh %s "<what you verified>"\n' \
          "$u_id"
      elif [ -n "$u_open" ] && ! fm_ack_verb_is_owed "$u_verb"; then
        # Owed only under the open-decision rule, so the LAST verb is not what is
        # unanswered - naming it here would point at the wrong line entirely.
        printf '●  %s is waiting on a decision (%s) that firstmate has not answered (state: %s).\n' \
          "$u_id" "$u_open" "$u_verdict"
        printf '●      a later status line does NOT close it; latest line was: %s\n' "$u_last"
      else
        printf '●  %s reported "%s" %ss ago and firstmate has not acted (state: %s).\n' \
          "$u_id" "$u_verb" "$u_age" "$u_verdict"
        printf '●      %s\n' "$u_last"
        # Acking this row covers the whole task, so the decision it would also
        # silence has to be named before anyone records having acted.
        [ -z "$u_open" ] || printf '●      ALSO still unanswered here: decision(s) %s\n' "$u_open"
      fi
    done <<EOF
$UNACTIONED
EOF
    printf '●  Do what each state owes, then record it: bin/fm-ack.sh <id> "<what you did>"\n'
    printf '●  A state waiting on the CAPTAIN is recorded once you have relayed it to them.\n'
    printf '●  Run bin/fm-monitor.sh for the full per-task sweep.\n'
  fi
  if [ -n "$NM_STALL" ]; then
    { [ "$blind" = 1 ] || [ -n "$STALE_BASE" ] || [ -n "$UNACTIONED" ]; } && printf '●%s\n' "$rule"
    printf '●  TURN WOULD END WITH A VALIDATION THAT HAS STOPPED ADVANCING\n'
    printf '%s\n' "$NM_STALL" | while IFS= read -r stall_line; do
      printf '●  %s\n' "$stall_line"
    done
  fi
  if [ -n "$POOL_SHORT" ]; then
    { [ "$blind" = 1 ] || [ -n "$STALE_BASE" ] || [ -n "$UNACTIONED" ] || [ -n "$NM_STALL" ]; } && printf '●%s\n' "$rule"
    printf '●  TURN WOULD END WITH TOO FEW EARS LEFT TO HEAR THE NEXT WAKES\n'
    if [ "$POOL_SHORT" = unknown ]; then
      printf '●  The number of waiting background arms could not be read, so it is NOT known to be safe.\n'
    else
      printf '●  %s waiting background arm(s) left, below the floor of %s. Each wake spends one.\n' \
        "$POOL_DEPTH" "$FM_ARM_POOL_FLOOR"
    fi
    printf '●  Issue one waiting arm per free number below, in ONE reply, each as its own long-running watch running exactly this and nothing else:\n'
    printf '●      bin/fm-watch-arm.sh --dormant <N> 2>&1\n'
    printf '●  Free numbers to reuse: %s\n' "$POOL_FREE_SLOTS"
    printf '●  Label each watch exactly "dormant arm <N>" with the same number. The arms still waiting keep theirs.\n'
    printf '●  They wait their turn; one takes over the moment the current watcher fires.\n'
    printf '●  The session-start operating block for this harness names the exact mechanism to launch them with.\n'
  fi
  printf '●%s\n' "$rule"
} >&2
exit 2
