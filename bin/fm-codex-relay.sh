#!/usr/bin/env bash
# Codex wake relay: the one background watcher for a Codex-primary home, which
# turns every actionable wake into a queued message that starts a turn in the
# Codex session holding this home's session lock.
#
# WHY IT EXISTS. Claude's background watcher wakes the session when it exits.
# Codex has no such notification: a process still running when a Codex turn ends
# finishes into nothing, and an idle Codex session starts a turn only on a user
# message. On 2026-12-02 the primary yielded from its 180-second foreground
# checkpoint, ended its turn, and stayed idle for 51 minutes while a worker's
# refused validation restart sat unanswered (20:53:47 turn end, 20:56:30
# checkpoint expiry, 20:57:35 refusal, 21:46:46 the captain's next message); the
# same shape left a parked review unread from 17:41 to 19:47. The turn-end guard
# allowed each of those turns to end because a watcher process was alive, which
# is supervision under Claude and not under Codex. `codex queue --thread <id>
# --message <text>` is the one native way to start a turn in an idle Codex
# session (verified on codex-cli 0.172.0: an idle session started the queued
# turn 4.6 s after the call, with turn_trigger "queue"), so this relay is the
# Codex counterpart of Claude's background notification.
# docs/supervision-protocols/codex.md is the operating protocol that uses it.
#
# Usage:
#   fm-codex-relay.sh ensure [--thread <id>] [--quiet]
#       Idempotently make sure exactly one relay watches this home for the
#       Codex thread <id> (default: $CODEX_THREAD_ID, which Codex sets in every
#       command it runs). Returns at once; the relay runs detached.
#       bin/fm-turnend-guard.sh calls this at every Codex turn end with the Stop
#       payload's session_id, which is the authoritative thread id: a relay
#       watching a different thread or a superseded lock holder is replaced.
#       Exit codes:
#         0  a relay is live for this thread, or nothing needs supervising
#         1  the relay should run here but could not be confirmed (the line
#            printed says why): nothing will wake an idle session
#         3  read-only: another live session holds this home's session lock
#         4  away mode is active; the away-mode daemon owns supervision
#         5  no session to wake: no live session holds this home's session
#            lock, so there is nobody to relay to; a caller judges supervision
#            by the ordinary live-watcher test, as it did before the relay
#            existed. A missing `codex queue` or thread id is 1, not 5: a
#            session holds the lock and nothing would wake it, which is the
#            2026-12-02 failure itself
#       --quiet prints nothing on exit 0 and on exit 4.
#   fm-codex-relay.sh status
#       Print "relay: watching for <thread> (pid <n>)" and exit 0 while a relay
#       is live for this home, else exit 1. Read-only: it never starts one.
#   fm-codex-relay.sh run <thread> <holder-pid> <holder-ticks>
#       Internal: the relay loop itself, started by ensure.
#
# THE MESSAGE. Every relayed wake starts with FM_CODEX_RELAY_MARK below, so the
# session can tell an automated wake from the captain. It carries the watcher's
# reason lines and tells the session to drain the durable queue and handle it.
# The queue is the record; the message is only the doorbell, so a lost or
# duplicated message costs at most one wasted or delayed turn, never a wake.
#
# SINGLE SUPERVISOR. A relay only ever exists for the session that holds this
# home's session lock (state/.lock, bin/fm-session-lock-lib.sh): ensure refuses
# from any other session, and the running relay re-checks the recorded holder's
# pid and start ticks every poll and before every message, standing down the
# moment the lock names anyone else or its holder dies. It never messages a
# thread it was not started for. The thread id is taken from Codex's own hook
# payload or from the command Codex itself ran, never trusted from an inherited
# environment alone: a tmux server started under Codex hands $CODEX_THREAD_ID to
# every pane, including workers' (observed 2026-12-02), and those panes fail
# the ownership gate.
#
# NO COMPETING WATCHERS. The relay is a singleton (state/.codex-relay.lock, the
# same identity-checked lock bin/fm-wake-lib.sh gives the watcher), and it only
# ever runs bin/fm-watch.sh, which is itself a singleton (state/.watch.lock). A
# watcher already running - such as a checkpoint the session started itself -
# is waited out rather than duplicated. Repeated ensure calls, from every turn
# end and every relayed wake, find the live relay and change nothing.
#
# WAKES NOBODY READ. When the relay starts, and whenever another watcher that
# held the singleton exits, a non-empty durable wake queue means a wake reached
# the queue but possibly no session: the relay queues one message saying so.
#
# It never responds to a worker, a gate, or the captain; it only rings the
# session's doorbell, so worker ownership is unchanged.
#
# Files (all in state/, all private runtime state):
#   .codex-relay.lock    the singleton (pid, pid-identity)
#   .codex-relay.target  "<thread>\t<holder-pid>\t<holder-ticks>" of the live relay
#   .codex-relay.log     the relay's own log, size-capped, diagnostic only
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
RELAY_LOCK="$STATE/.codex-relay.lock"
TARGET="$STATE/.codex-relay.target"
LOG="$STATE/.codex-relay.log"
LOG_MAX_BYTES=${FM_CODEX_RELAY_LOG_MAX:-262144}
POLL=${FM_CODEX_RELAY_POLL:-5}
CODEX_BIN=${FM_CODEX_BIN:-codex}
QUEUE_TIMEOUT=${FM_CODEX_RELAY_QUEUE_TIMEOUT:-30}
FM_CODEX_RELAY_MARK='[firstmate wake relay]'

FM_WAKE_LIB_DIR=$SCRIPT_DIR
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

usage() {
  sed -n '/^# Usage:/,/^# THE MESSAGE/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

say() {
  [ "${QUIET:-0}" = 1 ] || printf 'relay: %s\n' "$*"
}

log() {
  local size
  size=$(wc -c < "$LOG" 2>/dev/null || echo 0)
  if [ "${size:-0}" -gt "$LOG_MAX_BYTES" ]; then
    tail -c $((LOG_MAX_BYTES / 2)) "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG"
  fi
  printf '%s pid=%s %s\n' "$(date -u +%FT%TZ)" "${BASHPID:-$$}" "$*" >> "$LOG" 2>/dev/null || true
}

valid_thread() {
  case "$1" in
    ''|*[!0-9A-Za-z-]*) return 1 ;;
  esac
}

supervisable() {
  local m
  for m in "$STATE"/*.meta; do
    [ -e "$m" ] && return 0
  done
  [ -f "$CONFIG/x-mode.env" ]
}

# The live relay's pid when its lock names a running process whose identity
# still matches, else nothing.
live_relay_pid() {
  local pid recorded
  pid=$(cat "$RELAY_LOCK/pid" 2>/dev/null || true)
  fm_pid_alive "$pid" || return 1
  recorded=$(cat "$RELAY_LOCK/pid-identity" 2>/dev/null || true)
  if [ -n "$recorded" ]; then
    fm_pid_identity_matches "$pid" "$recorded" || return 1
  fi
  printf '%s\n' "$pid"
}

# True while the session lock still names exactly the holder this relay serves.
holder_current() {
  local holder=$1 ticks=$2
  fm_session_lock_read "$STATE" || return 1
  [ "$FM_SESSION_LOCK_PID" = "$holder" ] || return 1
  [ "$FM_SESSION_LOCK_TICKS" = "$ticks" ] || return 1
  fm_pid_alive "$holder" || return 1
  fm_session_lock_identity_matches "$holder" "$ticks"
}

child_running() {
  local st
  st=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
  case "$st" in
    Z*|'') return 1 ;;
  esac
  return 0
}

nap() {
  sleep "$1" &
  wait $! 2>/dev/null || true
}

ensure() {
  local thread=${CODEX_THREAD_ID:-} pid target want own i
  QUIET=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --thread) [ "$#" -gt 1 ] || { echo "error: --thread requires a value" >&2; exit 2; }; thread=$2; shift 2 ;;
      --quiet) QUIET=1; shift ;;
      *) echo "error: unknown argument: $1" >&2; exit 2 ;;
    esac
  done
  [ -d "$STATE" ] || { say "FAILED - no state directory at $STATE"; return 1; }
  if [ -e "$STATE/.afk" ]; then
    say "away mode is active; the away-mode daemon owns supervision"
    return 4
  fi
  own=$(fm_session_lock_ownership "$STATE")
  case "$own" in
    other)
      QUIET=0 say "read-only - another firstmate session holds this home's session lock; not relaying"
      return 3
      ;;
    missing)
      QUIET=0 say "unavailable - no live session holds this home's session lock; run bin/fm-session-start.sh to claim it"
      return 5
      ;;
  esac
  # Converge the lock onto this session's own harness process before recording
  # it as the holder, for the reason bin/fm-watch-checkpoint.sh's owned branch
  # gives: a transient shell recorded as the holder would make the relay stand
  # down the moment that shell exits.
  FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-lock.sh" >/dev/null 2>&1 || true
  fm_session_lock_read "$STATE" || { QUIET=0 say "FAILED - the session lock could not be read"; return 1; }
  want=$(printf '%s\t%s\t%s' "$thread" "$FM_SESSION_LOCK_PID" "$FM_SESSION_LOCK_TICKS")

  if pid=$(live_relay_pid); then
    target=$(cat "$TARGET" 2>/dev/null || true)
    if [ -z "$thread" ] || [ "$target" = "$want" ]; then
      say "watching for $(printf '%s' "$target" | cut -f1) (pid $pid)"
      return 0
    fi
    # A relay for another thread or a superseded holder: replace it.
    log "ensure: replacing relay pid=$pid target=[$target] with [$want]"
    kill -TERM "$pid" 2>/dev/null || true
    for i in 1 2 3 4 5 6 7 8 9 10; do
      live_relay_pid >/dev/null || break
      nap 0.3
    done
    if live_relay_pid >/dev/null; then
      QUIET=0 say "FAILED - the relay for another thread (pid $pid) did not stop"
      return 1
    fi
  fi

  if ! valid_thread "$thread"; then
    QUIET=0 say "FAILED - no valid Codex thread id (pass --thread or run from a Codex command)"
    return 1
  fi
  if ! supervisable; then
    say "nothing in flight; no relay needed"
    return 0
  fi
  if ! command -v "$CODEX_BIN" >/dev/null 2>&1 || ! "$CODEX_BIN" queue --help >/dev/null 2>&1; then
    QUIET=0 say "FAILED - '$CODEX_BIN queue' is not available, so nothing can wake this session between turns; supervise with the foreground checkpoint fallback, bin/fm-watch-checkpoint.sh"
    return 1
  fi

  # setsid keeps the relay out of the caller's process group and session, so a
  # harness that reaps its hook's group on exit or timeout does not take
  # supervision with it - the same reason bin/fm-watch-arm.sh detaches its
  # watcher.
  if command -v setsid >/dev/null 2>&1; then
    setsid "$0" run "$thread" "$FM_SESSION_LOCK_PID" "$FM_SESSION_LOCK_TICKS" </dev/null >>"$LOG" 2>&1 &
  else
    nohup "$0" run "$thread" "$FM_SESSION_LOCK_PID" "$FM_SESSION_LOCK_TICKS" </dev/null >>"$LOG" 2>&1 &
  fi
  for i in $(seq 1 30); do
    if pid=$(live_relay_pid) && [ "$(cat "$TARGET" 2>/dev/null || true)" = "$want" ]; then
      say "started pid=$pid for $thread"
      return 0
    fi
    nap 0.1
  done
  QUIET=0 say "FAILED - the relay did not confirm within 3s; see $LOG"
  return 1
}

queue_message() {
  local thread=$1 body=$2 msg attempt
  msg="$FM_CODEX_RELAY_MARK $body
This is an automated supervision wake for this session's fleet, not the captain. Drain with bin/fm-wake-drain.sh, handle what it shows under the Codex supervision protocol, then end your turn; the relay keeps watching."
  for attempt in 1 2 3; do
    holder_current "$HOLDER" "$HOLDER_TICKS" || return 1
    [ ! -e "$STATE/.afk" ] || return 1
    if command -v timeout >/dev/null 2>&1; then
      timeout "$QUEUE_TIMEOUT" "$CODEX_BIN" queue --thread "$thread" --message "$msg" >>"$LOG" 2>&1 && { log "queued: $body"; return 0; }
    else
      "$CODEX_BIN" queue --thread "$thread" --message "$msg" >>"$LOG" 2>&1 && { log "queued: $body"; return 0; }
    fi
    log "codex queue failed (attempt $attempt); the wake stays in the durable queue"
    nap $((attempt * 2))
  done
  return 1
}

relay_pending_queue() {
  [ -s "$STATE/.wake-queue" ] || return 0
  queue_message "$THREAD" "queued wakes are pending that no session may have read"
}

# The watcher traps TERM, but bash runs that trap only once its foreground
# child returns, which is usually its poll sleep - up to a full poll interval.
# Signalling that child too lets the watcher clean up and release the singleton
# at once, so a replacement relay is never kept waiting on a stopped one.
stop_watcher() {
  [ -n "${WATCH_PID:-}" ] || return 0
  if child_running "$WATCH_PID"; then
    kill -TERM "$WATCH_PID" 2>/dev/null || true
    pkill -TERM -P "$WATCH_PID" 2>/dev/null || true
    wait "$WATCH_PID" 2>/dev/null || true
  fi
  WATCH_PID=
}

relay_cleanup() {
  stop_watcher
  [ -z "${WATCH_OUT:-}" ] || rm -f "$WATCH_OUT"
  if [ "$(cat "$RELAY_LOCK/pid" 2>/dev/null || true)" = "${BASHPID:-$$}" ]; then
    rm -f "$TARGET"
    fm_lock_release "$RELAY_LOCK"
  fi
}

run() {
  local rc wake failures=0 foreign
  [ "$#" -eq 3 ] || { echo "error: run takes <thread> <holder-pid> <holder-ticks>" >&2; exit 2; }
  THREAD=$1 HOLDER=$2 HOLDER_TICKS=$3
  valid_thread "$THREAD" || exit 2
  if ! fm_lock_try_acquire "$RELAY_LOCK"; then
    log "another relay holds the lock (pid ${FM_LOCK_HELD_PID:-?}); exiting"
    exit 0
  fi
  WATCH_PID='' WATCH_OUT=''
  trap relay_cleanup EXIT
  trap 'exit 0' HUP INT TERM
  fm_pid_identity "${BASHPID:-$$}" > "$RELAY_LOCK/pid-identity" 2>/dev/null || true
  printf '%s\t%s\t%s' "$THREAD" "$HOLDER" "$HOLDER_TICKS" > "$TARGET.tmp.$$" && mv -f "$TARGET.tmp.$$" "$TARGET"
  log "started for thread=$THREAD holder=$HOLDER"
  WATCH_OUT=$(mktemp "${TMPDIR:-/tmp}/fm-codex-relay.XXXXXX") || exit 1
  # X mode's watcher cadence lives in config/x-mode.env and every watcher must
  # inherit it; this relay starts from a hook, not from a shell that sourced it.
  if [ -f "$CONFIG/x-mode.env" ]; then
    set -a
    # shellcheck source=/dev/null
    . "$CONFIG/x-mode.env" || log "could not source $CONFIG/x-mode.env"
    set +a
  fi
  relay_pending_queue || true

  while :; do
    holder_current "$HOLDER" "$HOLDER_TICKS" || { log "session lock no longer names holder $HOLDER; standing down"; exit 0; }
    [ ! -e "$STATE/.afk" ] || { log "away mode is active; standing down"; exit 0; }
    supervisable || { log "nothing in flight; exiting"; exit 0; }

    : > "$WATCH_OUT"
    "$SCRIPT_DIR/fm-watch.sh" >"$WATCH_OUT" 2>>"$LOG" &
    WATCH_PID=$!
    while child_running "$WATCH_PID"; do
      nap "$POLL"
      if ! holder_current "$HOLDER" "$HOLDER_TICKS" || [ -e "$STATE/.afk" ]; then
        log "session lock moved or away mode began while watching; standing down"
        exit 0
      fi
    done
    rc=0
    wait "$WATCH_PID" 2>/dev/null || rc=$?
    WATCH_PID=

    if grep -q '^watcher: already running' "$WATCH_OUT"; then
      # Another watcher holds the singleton; wait it out, never duplicate it.
      # Whatever it catches goes to whoever started it, and if that session's
      # turn has already ended, to nobody, so once it exits a non-empty queue
      # is relayed before this relay takes the watch over.
      foreign=$(sed -n 's/^watcher: already running pid \([0-9][0-9]*\).*/\1/p' "$WATCH_OUT" | head -1)
      while fm_pid_alive "$foreign"; do
        nap "$POLL"
        holder_current "$HOLDER" "$HOLDER_TICKS" || { log "session lock moved while waiting out pid $foreign; standing down"; exit 0; }
      done
      # A holder with no readable pid is mid-acquire: retry without relaying, so
      # a transient state cannot repeat the pending-queue message every poll.
      [ -n "$foreign" ] || { nap "$POLL"; continue; }
      relay_pending_queue || true
      continue
    fi
    wake=$(grep -E '^(signal:|stale:|check:|heartbeat($|:))' "$WATCH_OUT" | head -5 | cut -c1-300)
    if [ -n "$wake" ]; then
      failures=0
      queue_message "$THREAD" "$wake" || log "could not deliver: $wake"
      continue
    fi
    failures=$((failures + 1))
    log "watcher exited rc=$rc with no wake: $(tr '\n' ' ' < "$WATCH_OUT" | cut -c1-300)"
    [ "$failures" -le 12 ] || failures=12
    nap $((POLL * failures))
  done
}

status() {
  local pid
  pid=$(live_relay_pid) || return 1
  printf 'relay: watching for %s (pid %s)\n' "$(cut -f1 "$TARGET" 2>/dev/null)" "$pid"
}

case "${1:-}" in
  ensure) shift; ensure "$@"; exit $? ;;
  status) status; exit $? ;;
  run) shift; run "$@" ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
