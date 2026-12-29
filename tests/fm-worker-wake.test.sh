#!/usr/bin/env bash
# tests/fm-worker-wake.test.sh - end-to-end tests for bin/fm-worker-wake.sh, the
# owner of waking a captain-driven worker's own window for its run's updates.
#
# THE INCIDENT THESE REPLAY (2026-12-01, eln-email-visibility, signed record):
# the detached hold appended `needs-decision [key=nm-run]: run ... parked at
# review (awaiting_approval)`, the watcher absorbed it because the captain was
# driving the task, and the worker sat idle at an empty prompt. Nobody was told.
# test_a_parked_review_wakes_the_idle_worker_and_not_firstmate replays that
# shape through the REAL attach owner, the REAL watcher and a real tmux pane.
#
# Isolation: every tmux call goes to a private server (`tmux -L`) through a shim
# first on PATH, exactly as tests/fm-afk-inject-e2e.test.sh does, so the live
# fleet's windows and the captain's own clients are never read or touched. The
# worker is a small composer loop run by a copy of bash named `claude`, so the
# pane's current command reads as a live agent the way a real claude pane does
# (tmux reports argv[0] of the pane's foreground process). It draws claude's
# prompt glyph, shows a busy footer while it "works", logs every submitted line
# verbatim, and runs the one owner command a wake line names, which is what
# proves the delivered line is actionable rather than merely typed.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }

REAL_TMUX=$(command -v tmux)
SOCKET="fm-worker-wake-$$"
TMP_ROOT=$(fm_test_tmproot fm-worker-wake)
WAKE="$ROOT/bin/fm-worker-wake.sh"
ATTACH="$ROOT/bin/fm-nm-attach.sh"
WATCH="$ROOT/bin/fm-watch.sh"
FIXTURES="$ROOT/tests/fixtures/nm-attach"
NM_STALL_FIXTURES="$ROOT/tests/fixtures/nm-stall"
# The branch the parked fixture was captured on; the follower refuses another.
TASK=eln-drop-variables-w7
RUN=01KZRQJJ2JX66ECFBTNPKPSKGH
WATCH_PIDS=()

cleanup_all() {
  local p
  for p in "${WATCH_PIDS[@]:-}"; do
    [ -n "$p" ] && kill -KILL "$p" 2>/dev/null
  done
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  fm_test_cleanup
}
trap cleanup_all EXIT

# --- the private tmux server and the fake worker ------------------------------

SHIM="$TMP_ROOT/shim"
mkdir -p "$SHIM"
# FM_TEST_CLIENTS replaces the attached-client list with a file's rows, for the
# cases that need a keystroke at a chosen time; FM_TEST_SWALLOW drops every
# Enter, for the unconfirmed-submit case. Everything else is the real server.
cat > "$SHIM/tmux" <<SH
#!/usr/bin/env bash
[ -z "\${FM_TEST_WATCHER_LOG:-}" ] || printf 'tmux %s\n' "\$*" >> "\$FM_TEST_WATCHER_LOG"
if [ "\${1:-}" = list-clients ] && [ -n "\${FM_TEST_CLIENTS:-}" ]; then
  cat "\$FM_TEST_CLIENTS" 2>/dev/null
  exit 0
fi
if [ "\${1:-}" = send-keys ] && [ -n "\${FM_TEST_SWALLOW:-}" ] && [ -f "\$FM_TEST_SWALLOW" ]; then
  for _a in "\$@"; do [ "\$_a" = Enter ] && exit 0; done
fi
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$SHIM/tmux"
# The same instrument on the database: a watcher that polls a run's review reads
# it through sqlite3, so every query it makes is logged too.
if command -v sqlite3 >/dev/null 2>&1; then
  REAL_SQLITE=$(command -v sqlite3)
  cat > "$SHIM/sqlite3" <<SH
#!/usr/bin/env bash
[ -z "\${FM_TEST_WATCHER_LOG:-}" ] || printf 'sqlite3 %s\n' "\$*" >> "\$FM_TEST_WATCHER_LOG"
exec "$REAL_SQLITE" "\$@"
SH
  chmod +x "$SHIM/sqlite3"
fi
PATH="$SHIM:$PATH"
export PATH

AGENTBIN="$TMP_ROOT/agentbin"
mkdir -p "$AGENTBIN"
cp "$(command -v bash)" "$AGENTBIN/claude"

LOOP="$TMP_ROOT/agent-loop.sh"
cat > "$LOOP" <<'LOOP'
#!/usr/bin/env bash
# A worker's composer: `❯ <typed>` on the cursor row, a busy footer while a
# submitted line is being worked on (and while $DIR/busy exists), then the prompt
# again. Every submitted line is appended to $DIR/submitted.log, and the unsent
# input is mirrored to $DIR/buffer, because a long line wraps and the pane rows
# alone cannot show how many copies of it sit in the composer.
# With $DIR/queues present it behaves as a real claude composer does mid-turn
# (verified live on Claude Code 2.1.333, docs/captain-driven.md): the busy footer
# sits on the row ABOVE an empty `❯ ` composer that keeps taking input, and a
# line submitted mid-turn is accepted at once and worked on after the current
# one. Without it, the footer takes the cursor row and input waits in the tty.
DIR=$1
stty -echo -icanon min 1 time 0 2>/dev/null
buf= working= ticks=0 queue=()
QUEUES=0; [ -f "$DIR/queues" ] && QUEUES=1
BUSY=$'\342\234\273 Working\342\200\246 (esc to interrupt)'
draw() { printf '\r\033[K\342\235\257 %s' "$buf"; printf '%s' "$buf" > "$DIR/buffer"; }
act() {
  local line=$1 cmd
  case "$line" in
    '[crewmate watcher-wake]'*)
      cmd=$(printf '%s' "$line" | grep -o "FM_HOME='[^']*' '[^']*fm-nm-attach.sh' [A-Za-z0-9._-]* --await" | head -1)
      [ -n "$cmd" ] || cmd=$(printf '%s' "$line" | grep -o "FM_HOME='[^']*' '[^']*fm-nm-questions.sh' list [A-Za-z0-9._-]*" | head -1)
      if [ -n "$cmd" ]; then
        { printf '$ %s\n' "$cmd"; eval "$cmd"; printf 'exit %s\n' "$?"; } >> "$DIR/acted.out" 2>&1
      fi
      ;;
  esac
}
start_turn() {
  working=$1 ticks=0
  if [ "$QUEUES" = 1 ]; then printf '\r\033[K%s\n' "$BUSY"; draw; else printf '\r\033[K%s' "$BUSY"; fi
}
end_turn() {
  act "$working"
  printf '%s\n' "$working" >> "$DIR/finished.log"
  working=
  if [ "$QUEUES" = 1 ]; then printf '\033[1A\r\033[K\342\227\217 turn done\n'; draw; else printf '\r\033[K\342\227\217 turn done\n'; draw; fi
  if [ "${#queue[@]}" -gt 0 ]; then start_turn "${queue[0]}"; queue=("${queue[@]:1}"); fi
}
submit() {
  local line=$buf
  printf '%s\n' "$line" >> "$DIR/submitted.log"
  buf=
  if [ -n "$working" ]; then queue+=("$line"); draw; return; fi
  printf '\r\033[K\n'
  start_turn "$line"
}
draw
while :; do
  if [ -n "$working" ]; then
    ticks=$((ticks + 1))
    [ "$ticks" -ge 3 ] && [ ! -f "$DIR/busy" ] && { end_turn; continue; }
    [ "$QUEUES" = 1 ] || { sleep 0.1; continue; }
  fi
  IFS= read -r -n 1 -t 0.1 ch; rc=$?
  [ "$rc" -gt 128 ] && continue
  [ "$rc" = 0 ] || [ -n "$ch" ] || break
  case "$ch" in
    ''|$'\r'|$'\n') submit ;;
    $'\177'|$'\b') buf=${buf%?}; draw ;;
    $'\033') ;;
    *) buf="$buf$ch"; draw ;;
  esac
done
LOOP
chmod +x "$LOOP"

"$REAL_TMUX" -L "$SOCKET" new-session -d -s base -x 400 -y 50

# --- case builder -----------------------------------------------------------
#
# One firstmate home per case, with its task window in its own tmux session so
# the cases cannot see each other's panes. Sets C (case dir), H (home), ST
# (state), TGT (the recorded window target). <agent> is `agent` for the composer
# loop or `shell` for a pane whose agent has exited to a plain shell. [harness]
# is the recorded harness, default claude, whose fake composer queues mid-turn.
new_case() {  # <slug> [agent|shell] [harness]
  local slug=$1 kind=${2:-agent} harness=${3:-claude}
  C="$TMP_ROOT/$slug"; H="$C/home"; ST="$H/state"
  mkdir -p "$ST" "$H/data/$TASK" "$H/config" "$C/tmp" "$C/bin"
  [ "$harness" != claude ] || touch "$C/queues"
  TGT="$slug:fm-$TASK"
  if [ "$kind" = agent ]; then
    "$REAL_TMUX" -L "$SOCKET" new-session -d -s "$slug" -x 400 -y 50 -n "fm-$TASK" \
      "exec env FM_TASK_TMP_OVERRIDE='$C/tmp' PATH='$PATH' '$AGENTBIN/claude' --norc --noprofile '$LOOP' '$C'"
  else
    "$REAL_TMUX" -L "$SOCKET" new-session -d -s "$slug" -x 400 -y 50 -n "fm-$TASK"
  fi
  "$REAL_TMUX" -L "$SOCKET" set-option -w -t "$TGT" automatic-rename off >/dev/null
  "$REAL_TMUX" -L "$SOCKET" set-option -w -t "$TGT" allow-rename off >/dev/null
  fm_write_meta "$ST/$TASK.meta" "window=$TGT" 'kind=ship' "harness=$harness" 'mode=no-mistakes' \
    'yolo=off' 'tmux_window_pinned=1' "tasktmp=$C/tmp"
  cat > "$H/data/$TASK/brief.md" <<'EOF'
You are a crewmate.

# Task
Make the uploader retry a transient 503 so a batch is never lost.
EOF
  : > "$C/submitted.log"
  wait_prompt
}

# The composer is drawn and empty.
wait_prompt() {
  local i=0
  while [ "$i" -lt 50 ]; do
    case "$(cursor_row)" in "❯"*) return 0 ;; esac
    sleep 0.1; i=$((i + 1))
  done
  return 0
}

# Each case's session goes when the case ends, so the watcher's pane sweep in a
# later case never sees an earlier case's window.
end_case() {
  tmux kill-session -t "${TGT%%:*}" >/dev/null 2>&1 || true
}

cursor_row() {
  local y
  y=$(tmux display-message -p -t "$TGT" '#{cursor_y}' 2>/dev/null) || return 0
  tmux capture-pane -p -t "$TGT" -S "$y" -E "$y" 2>/dev/null
}

# Sign the captain's monitoring exemption through the owner that mints it.
grant() {
  head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$H/config/ci-waiver-secret"
  chmod 600 "$H/config/ci-waiver-secret"
  FM_HOME="$H" "$ROOT/bin/fm-monitor.sh" --exempt "$TASK" \
    --reason "Captain requested direct control and will drive this session." >/dev/null 2>&1 \
    || fail "could not mint a signed exemption"
}

# Every case reads its own no-mistakes database, never the operator's real one,
# which may hold runs on this task's branch: WW_DB names a fixture, and the
# default names none, so the replaced-run check stays out of the way.
ww() {  # <args...>
  FM_WORKER_WAKE_DB="${WW_DB:-$C/no-such.sqlite}" FM_NM_QUESTIONS_DB="${WW_DB:-$C/no-such.sqlite}" \
  FM_NM_QUESTIONS_EVIDENCE_ROOT="$C/evidence" \
  FM_HOME="$H" FM_STATE_OVERRIDE="$ST" FM_TASK_TMP_OVERRIDE="$C/tmp" FM_WORKER_WAKE_QUIET_SECS=0 \
    FM_WORKER_WAKE_SLEEP=0.4 "$WAKE" "$@"
}

# A hold's own capture directory, exactly as bin/fm-nm-attach.sh's follower
# leaves it, with the status line also appended to the task's status log.
fake_hold() {  # <status-fixture> <line-body>
  local cap line
  cap=$(mktemp -d "$C/tmp/nm-attach-XXXXXXXX")
  line="[t=$(date +%s)] $2"
  cp "$1" "$cap/status.stdout"
  printf '%s\n' "$line" > "$cap/result.line"
  : > "$cap/nm-attach-$(date +%s).log"
  printf '%s\n' "$line" >> "$ST/$TASK.status"
  HOLD_LINE=$line
}

PARKED="needs-decision [key=nm-run]: run $RUN parked at review (awaiting_approval) - respond through $ATTACH $TASK --respond"

wake_lines() { grep -c '^\[crewmate watcher-wake\]' "$C/submitted.log" 2>/dev/null || true; }

# Bounds are generous on purpose: the watcher-driven case waits on a real poll,
# a grace period and the fake worker's own turn, and a loaded machine stretches
# all three. A passing case returns as soon as the line lands.
wait_wake_lines() {  # <n>
  local i=0
  while [ "$i" -lt 300 ]; do
    [ "$(wake_lines)" -ge "$1" ] && return 0
    sleep 0.1; i=$((i + 1))
  done
  return 1
}

wait_file_has() {  # <file> <text>
  local i=0
  while [ "$i" -lt 300 ]; do
    grep -F -- "$2" "$1" >/dev/null 2>&1 && return 0
    sleep 0.1; i=$((i + 1))
  done
  return 1
}

# The real attach owner against a fake no-mistakes serving the parked fixture.
real_hold() {
  git init -q "$C/repo"
  fm_git_identity "$C/repo"
  ( cd "$C/repo" && echo seed > seed.txt && git add seed.txt && git commit -qm seed && git checkout -qb "fm/$TASK" )
  cat > "$C/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = axi ] && [ "\${2:-}" = status ]; then cat "$FIXTURES/axi-status-parked.toon"; exit 0; fi
if [ "\${1:-}" = axi ] && [ "\${2:-}" = run ]; then sleep "${RH_RUN_SLEEP:-0}"; fi
exit 0
EOF
  chmod +x "$C/bin/no-mistakes"
  ( cd "$C/repo" && PATH="$C/bin:$PATH" FM_HOME="$H" FM_TASK_TMP_OVERRIDE="$C/tmp" \
      FM_WORKER_WAKE_DB="${RH_DB:-$C/no-such.sqlite}" FM_NM_QUESTIONS_DB="${RH_DB:-$C/no-such.sqlite}" \
      FM_NM_QUESTIONS_EVIDENCE_ROOT="$C/evidence" FM_WORKER_WAKE_RETRY_SECS=1 "$ATTACH" "$TASK" ) \
    > "$C/attach.out" 2>&1 || fail "the attach owner refused the hold: $(cat "$C/attach.out")"
  wait_file_has "$ST/$TASK.status" 'parked at review' || fail "the hold never recorded its return"
}

start_watch() {
  : > "$C/watch.out"
  PATH="$SHIM:$PATH" FM_HOME="$H" FM_STATE_OVERRIDE="$ST" FM_TASK_TMP_OVERRIDE="$C/tmp" \
    FM_POLL=0.5 FM_SIGNAL_GRACE=0.5 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_NM_QUESTIONS_DB="$C/no-such.sqlite" FM_NM_QUESTIONS_EVIDENCE_ROOT="$C/evidence" \
    FM_WORKER_WAKE_DB="$C/no-such.sqlite" \
    FM_WORKER_WAKE_QUIET_SECS=0 FM_WORKER_WAKE_SLEEP=0.4 FM_TEST_WATCHER_LOG="${WATCH_LOG:-}" \
    "$WATCH" > "$C/watch.out" 2>"$C/watch.err" &
  WATCH_PID=$!
  WATCH_PIDS+=("$WATCH_PID")
}

stop_watch() {
  local i=0
  kill -TERM "$WATCH_PID" 2>/dev/null || true
  while kill -0 "$WATCH_PID" 2>/dev/null && [ "$i" -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
  kill -KILL "$WATCH_PID" 2>/dev/null || true
  wait "$WATCH_PID" 2>/dev/null || true
}

# --- the incident, end to end -----------------------------------------------

test_a_parked_review_wakes_the_idle_worker_and_not_firstmate() {
  new_case incident
  grant
  real_hold
  start_watch
  wait_wake_lines 1 || { stop_watch; fail "the idle captain-driven worker was never woken: $(cat "$C/watch.out" "$C/watch.err")"; }
  wait_file_has "$C/acted.out" 'exit ' || { stop_watch; fail "the woken worker did not run the command its wake named"; }
  sleep 2
  kill -0 "$WATCH_PID" 2>/dev/null || fail "the watcher woke firstmate for an event the worker received: $(cat "$C/watch.out")"
  stop_watch
  [ ! -s "$ST/.wake-queue" ] || fail "firstmate's durable queue holds the event the worker received: $(cat "$ST/.wake-queue")"
  [ "$(wake_lines)" = 1 ] || fail "the worker was woken other than exactly once"
  assert_contains "$(cat "$C/submitted.log")" "Your no-mistakes run $RUN is parked at review (awaiting_approval)" \
    "the wake did not name the parked gate"
  assert_contains "$(cat "$C/acted.out")" 'review-1,warning,main.go,ask-user' \
    "the worker's await did not show it the finding"
  assert_contains "$(cat "$C/acted.out")" 'to the captain in this window now' \
    "the worker's await did not route the warning to the captain's window"
  assert_not_contains "$(cat "$C/acted.out")" 'evidence only' "the woken await read its own hold as old evidence"
  ls "$C"/tmp/nm-attach-*/received >/dev/null 2>&1 || fail "the woken await did not claim the hold"

  # A second watcher pass over the same history is a duplicate observation.
  rm -f "$ST"/.seen-*
  start_watch
  sleep 3
  stop_watch
  [ "$(wake_lines)" = 1 ] || fail "a restarted watcher woke the worker again for the same hold"
  [ ! -s "$ST/.wake-queue" ] || fail "a restarted watcher handed the delivered hold to firstmate"
  end_case
  pass "a parked review wakes the idle captain-driven worker once, it reads and routes it, and firstmate is not woken"
}

# The ordinary route is untouched: the same hold with nobody driving wakes
# firstmate, and nothing is typed into the worker's window.
test_an_ordinary_worker_still_wakes_firstmate() {
  new_case ordinary
  real_hold
  start_watch
  local i=0
  while kill -0 "$WATCH_PID" 2>/dev/null && [ "$i" -lt 80 ]; do sleep 0.1; i=$((i + 1)); done
  stop_watch
  assert_contains "$(cat "$C/watch.out")" 'parked at review (awaiting_approval)' \
    "an ordinary worker's parked review no longer wakes firstmate"
  assert_grep 'parked at review' "$ST/.wake-queue" "an ordinary worker's parked review is not in firstmate's queue"
  [ "$(wake_lines)" = 0 ] || fail "an ordinary worker's window was typed into"
  assert_absent "$ST/$TASK.worker-wake" "an ordinary worker's event was queued for its window"
  end_case
  pass "an ordinary worker's parked review still wakes firstmate and its window is left alone"
}

# --- a busy worker, a draft, a keystroke, copy mode -----------------------------

# The ledger's last deferral reason for the one pending entry.
deferred_why() { awk -F '\t' '$2 == "deferred" { w = $4 } END { print w }' "$ST/$TASK.worker-wake" 2>/dev/null; }

# claude queues a line submitted mid-turn and reads it at its next break, so a
# busy claude worker is typed into at once and its turn runs on undisturbed.
test_a_busy_claude_worker_receives_the_update_mid_turn() {
  new_case busy
  grant
  touch "$C/busy"
  tmux send-keys -t "$TGT" -l 'captain asks something'
  tmux send-keys -t "$TGT" Enter
  sleep 0.5
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  ww deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "a busy claude worker was not typed into mid-turn: $(cat "$ST/$TASK.worker-wake")"
  assert_grep $'\tdelivered\t' "$ST/$TASK.worker-wake" "the mid-turn delivery was not confirmed"
  [ ! -s "$C/finished.log" ] || fail "the mid-turn line interrupted or ended the captain's turn: $(cat "$C/finished.log")"
  rm -f "$C/busy"
  wait_file_has "$C/finished.log" '[crewmate watcher-wake]' || fail "the queued update was never worked on"
  [ "$(head -1 "$C/finished.log")" = 'captain asks something' ] || fail "the captain's turn did not finish first"
  [ "$(wake_lines)" = 1 ] || fail "the update was typed other than once"
  end_case
  pass "a busy claude worker takes the update mid-turn, and the captain's turn finishes first and undisturbed"
}

test_a_busy_claude_worker_with_a_draft_is_deferred() {
  new_case busydraft
  grant
  touch "$C/busy"
  tmux send-keys -t "$TGT" -l 'x'
  tmux send-keys -t "$TGT" Enter
  sleep 0.5
  tmux send-keys -t "$TGT" -l 'half a thought'
  sleep 0.3
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  ww deliver "$TASK" >/dev/null
  [ "$(wake_lines)" = 0 ] || fail "a wake was typed over a draft in a busy claude window"
  [ "$(cat "$C/buffer")" = 'half a thought' ] || fail "the captain's draft was changed: $(cat "$C/buffer")"
  assert_contains "$(deferred_why)" 'input box holds text' "the deferral reason was not recorded"
  ww deliver "$TASK" >/dev/null
  [ "$(grep -c $'\tdeferred\t' "$ST/$TASK.worker-wake")" = 1 ] || fail "an unchanged deferral reason was recorded again"
  rm -f "$C/busy"
  end_case
  pass "a busy claude worker with a draft in its input box is deferred, and the reason is recorded once"
}

# A harness not proven to queue mid-turn input keeps waiting for the turn to end.
test_a_busy_worker_receives_the_update_when_its_turn_ends() {
  new_case busycodex agent codex
  grant
  touch "$C/busy"
  tmux send-keys -t "$TGT" -l 'captain asks something'
  tmux send-keys -t "$TGT" Enter
  sleep 0.5
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  ww deliver "$TASK" >/dev/null
  [ "$(wake_lines)" = 0 ] || fail "a wake was typed into a non-claude worker that was mid-turn"
  assert_contains "$(ww list "$TASK")" 'queued' "the deferred wake was not kept pending"
  assert_contains "$(deferred_why)" 'mid-turn' "the mid-turn deferral reason was not recorded"
  rm -f "$C/busy"
  sleep 1
  ww deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "the update never reached the worker after its turn ended: $(deferred_why)"
  [ "$(grep -c . "$C/submitted.log")" = 2 ] || fail "the captain's line and the wake did not arrive as two separate submissions"
  end_case
  pass "a busy worker gets the update as its own prompt once its turn ends"
}

# The hold itself types the update, with no watcher running at all.
test_the_hold_wakes_the_worker_within_seconds_of_the_park() {
  new_case prompt
  grant
  real_hold
  wait_wake_lines 1 || fail "the hold did not wake the worker on its own: $(cat "$ST/$TASK.worker-wake" 2>/dev/null)"
  local parked typed
  parked=$(grep 'parked at review' "$ST/$TASK.status" | head -1 | sed 's/^\[t=\([0-9]*\)\].*/\1/')
  typed=$(awk -F '\t' '$2 == "sending" { print $1; exit }' "$ST/$TASK.worker-wake")
  printf '# park at %s, typed at %s\n' "$parked" "$typed"
  [ $((typed - parked)) -le 5 ] || fail "the wake was typed more than 5s after the park"
  [ ! -s "$ST/.wake-queue" ] || fail "the hold's own delivery woke firstmate"
  end_case
  pass "a captain-driven worker's hold types the update into its window within seconds, with no watcher"
}

# The hold's own pass never hands anything to firstmate while the captain
# drives: what it cannot type stays pending for its own retry.
test_the_holds_own_pass_leaves_what_it_cannot_type_to_the_watcher() {
  new_case promptdraft
  grant
  tmux send-keys -t "$TGT" -l 'half a thought'
  sleep 0.3
  real_hold
  wait_file_has "$ST/$TASK.worker-wake" $'\tdeferred\t' || fail "the hold never tried to deliver its update"
  [ "$(wake_lines)" = 0 ] || fail "the hold typed over the captain's draft"
  [ "$(cursor_row)" = "❯ half a thought" ] || fail "the hold changed the captain's draft: $(cursor_row)"
  assert_contains "$(ww list "$TASK")" 'queued' "the hold's undeliverable update was not left pending"
  assert_contains "$(deferred_why)" 'input box holds text' "the hold's deferral reason was not recorded"
  [ ! -s "$ST/.wake-queue" ] || fail "the hold's own pass handed the update to firstmate"
  assert_not_contains "$(cat "$ST/$TASK.worker-wake")" 'rerouted' "the hold's own pass rerouted the update"
  end_case
  pass "the hold's own pass defers behind a draft and keeps the update pending for its own retry"
}

test_a_captain_draft_is_never_merged_or_submitted() {
  new_case draft
  grant
  tmux send-keys -t "$TGT" -l 'half a thought'
  sleep 0.3
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  ww deliver "$TASK" >/dev/null
  ww deliver "$TASK" >/dev/null
  [ ! -s "$C/submitted.log" ] || fail "the captain's draft was submitted or merged: $(cat "$C/submitted.log")"
  [ "$(cursor_row)" = "❯ half a thought" ] || fail "the captain's draft was changed: $(cursor_row)"
  tmux send-keys -t "$TGT" Enter
  sleep 1
  ww deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "the update never arrived after the captain sent his draft"
  [ "$(head -1 "$C/submitted.log")" = 'half a thought' ] || fail "the captain's own message was altered"
  end_case
  pass "a captain's unsent draft is left exactly as typed, and the update follows it as its own prompt"
}

test_a_recent_keystroke_or_copy_mode_defers_the_update() {
  new_case keys
  grant
  printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$TGT" 'keys:0' '@1' > "$C/clients"
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  FM_TEST_CLIENTS="$C/clients" FM_WORKER_WAKE_QUIET_SECS=10 FM_WORKER_WAKE_DB="$C/no-such.sqlite" \
    FM_HOME="$H" FM_STATE_OVERRIDE="$ST" FM_TASK_TMP_OVERRIDE="$C/tmp" "$WAKE" deliver "$TASK" >/dev/null
  [ "$(wake_lines)" = 0 ] || fail "a wake was typed while the captain was pressing keys in the window"
  assert_contains "$(deferred_why)" 'pressed a key' "the keystroke deferral reason was not recorded"
  tmux copy-mode -t "$TGT"
  FM_TEST_CLIENTS="$C/clients" FM_WORKER_WAKE_QUIET_SECS=0 FM_WORKER_WAKE_DB="$C/no-such.sqlite" \
    FM_HOME="$H" FM_STATE_OVERRIDE="$ST" FM_TASK_TMP_OVERRIDE="$C/tmp" "$WAKE" deliver "$TASK" >/dev/null
  [ "$(wake_lines)" = 0 ] || fail "a wake was typed into a window scrolled back in copy mode"
  assert_contains "$(deferred_why)" 'copy mode' "the copy-mode deferral reason was not recorded"
  [ "$(tmux display-message -p -t "$TGT" '#{pane_in_mode}')" = 1 ] || fail "the delivery disturbed copy mode"
  tmux send-keys -t "$TGT" -X cancel
  printf '%s\t%s\t%s\t%s\n' "$(( $(date +%s) - 60 ))" "$TGT" 'keys:0' '@1' > "$C/clients"
  FM_TEST_CLIENTS="$C/clients" FM_WORKER_WAKE_QUIET_SECS=10 FM_WORKER_WAKE_DB="$C/no-such.sqlite" \
    FM_HOME="$H" FM_STATE_OVERRIDE="$ST" FM_TASK_TMP_OVERRIDE="$C/tmp" FM_WORKER_WAKE_SLEEP=0.4 "$WAKE" deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "the update never arrived once the window was quiet and out of copy mode: $(deferred_why)"
  end_case
  pass "a keystroke inside the quiet window or copy mode defers the update, and it arrives once both clear"
}

# A real attached client: the delivery never moves the captain's view.
test_delivery_never_moves_the_captains_view() {
  command -v script >/dev/null 2>&1 || { echo "skip: script(1) not found for the attached-client case"; return 0; }
  new_case focus
  grant
  tmux new-window -d -t focus -n elsewhere
  # The stand-in captain terminal names its own type: tmux refuses to open a client
  # on an unset or dumb TERM ("terminal does not support clear"), which is what a
  # GitHub runner and any non-interactive shell hand it.
  ( script -qfc "TERM=xterm-256color $REAL_TMUX -L $SOCKET attach -t focus:elsewhere" /dev/null </dev/null >/dev/null 2>&1 & )
  local i=0
  while [ -z "$(tmux list-clients -F '#{window_name}' 2>/dev/null)" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  [ "$(tmux list-clients -F '#{window_name}')" = elsewhere ] || fail "could not attach a client to the other window"
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  ww deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "the update was not delivered while the captain looked at another window"
  [ "$(tmux list-clients -F '#{window_name}')" = elsewhere ] || fail "the delivery switched the captain's client to the worker's window"
  tmux detach-client -a >/dev/null 2>&1 || true
  end_case
  pass "delivering to the worker's window leaves the captain's attached view where it was"
}

# --- control changes, dead windows, restarts, failures -------------------------

test_ending_captain_control_hands_the_update_to_firstmate() {
  new_case control agent codex
  grant
  touch "$C/busy"
  tmux send-keys -t "$TGT" -l x
  tmux send-keys -t "$TGT" Enter
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  ww deliver "$TASK" >/dev/null
  FM_HOME="$H" "$ROOT/bin/fm-monitor.sh" --unexempt "$TASK" >/dev/null 2>&1 || fail "could not lift the exemption"
  rm -f "$C/busy"
  sleep 1
  local out
  out=$(ww deliver "$TASK")
  assert_contains "$out" "signal: $TASK | $HOLD_LINE" "the rerouted wake is not the status line firstmate would have had"
  assert_contains "$out" 'the captain is no longer driving this worker' "the reroute did not say why"
  assert_grep "$HOLD_LINE" "$ST/.wake-queue" "the rerouted wake is not in firstmate's durable queue"
  [ "$(wake_lines)" = 0 ] || fail "the worker was woken after the captain stopped driving it"
  [ -z "$(ww deliver "$TASK")" ] || fail "the rerouted wake was handed over twice"
  end_case
  pass "a pending update goes to firstmate when the captain stops driving before it is delivered"
}

test_a_paused_worker_holds_the_update() {
  new_case paused
  grant
  printf '%s\tworking\n' "$(date +%s)" > "$ST/$TASK.captain-pause"
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  [ -z "$(ww deliver "$TASK")" ] || fail "a paused worker's update was rerouted"
  [ "$(wake_lines)" = 0 ] || fail "a worker paused on the captain's order was woken"
  rm -f "$ST/$TASK.captain-pause"
  ww deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "the held update was not delivered after the pause was lifted"
  end_case
  pass "a captain pause holds the update without losing it, and it arrives on resume"
}

# Nothing is handed to firstmate while the captain drives: what cannot be typed
# is dropped with its reason, and only his control ending hands anything back.
test_a_window_with_no_agent_drops_the_update_without_a_fallback() {
  new_case dead shell
  grant
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  local out
  out=$(ww deliver "$TASK")
  [ -z "$out" ] || fail "a window with no agent was handed to firstmate: $out"
  assert_grep 'no agent is running in its window' "$ST/$TASK.worker-wake" "the drop did not say why"
  [ ! -s "$ST/.wake-queue" ] || fail "a captain-driven worker's update reached firstmate's queue"
  end_case
  pass "a window whose agent has exited drops the update with its reason, and firstmate is not told"
}

test_an_interrupted_delivery_is_never_typed_twice() {
  new_case restart
  grant
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  local key out
  key=$(ww list "$TASK" | cut -f1)
  printf '%s\tsending\t%s\t\n' "$(date +%s)" "$key" >> "$ST/$TASK.worker-wake"
  out=$(ww deliver "$TASK")
  [ -z "$out" ] || fail "an interrupted delivery was handed to firstmate: $out"
  assert_grep 'may already be on screen' "$ST/$TASK.worker-wake" "an interrupted delivery was not recorded as in doubt"
  [ "$(wake_lines)" = 0 ] || fail "an interrupted delivery was typed again"
  end_case
  pass "a delivery interrupted mid-send is recorded as in doubt and never retyped"
}

test_an_unconfirmed_submit_is_not_retyped() {
  new_case swallow
  grant
  touch "$C/swallow"
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  local out
  out=$(FM_TEST_SWALLOW="$C/swallow" ww deliver "$TASK")
  [ -z "$out" ] || fail "a swallowed submit was handed to firstmate: $out"
  assert_grep 'submit was not confirmed' "$ST/$TASK.worker-wake" "a swallowed submit was not recorded"
  FM_TEST_SWALLOW="$C/swallow" ww deliver "$TASK" >/dev/null
  [ "$(grep -o 'crewmate watcher-wake' "$C/buffer" | wc -l | tr -d ' ')" = 1 ] \
    || fail "the unconfirmed text was typed into the composer again"
  end_case
  pass "an unconfirmed submit is recorded and the text is never typed a second time"
}

# The worker's own loop keeps trying behind a draft and gives up only at its
# bound, recording that, never handing the update to firstmate.
test_the_own_loop_retries_behind_a_draft_and_expires_without_a_fallback() {
  new_case late
  grant
  tmux send-keys -t "$TGT" -l 'a draft left behind'
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  local out
  out=$(FM_WORKER_WAKE_RETRY_SECS=1 FM_WORKER_WAKE_OWN_MAX=2 ww own "$TASK" --line "$HOLD_LINE")
  [ -z "$out" ] || fail "the own loop printed a hand-back: $out"
  assert_grep $'\texpired\t' "$ST/$TASK.worker-wake" "the own loop did not record that its bound ran out"
  [ "$(grep -c $'\tdeferred\t' "$ST/$TASK.worker-wake")" = 1 ] || fail "the unchanged deferral reason was recorded more than once"
  [ "$(cursor_row)" = "❯ a draft left behind" ] || fail "the own loop touched the captain's draft"
  [ ! -s "$ST/.wake-queue" ] || fail "an update the window could not take reached firstmate"
  end_case
  pass "the worker's own loop retries behind a draft, expires at its bound, and never hands the update to firstmate"
}

# --- the worker's own run is the only sender ----------------------------------
#
# The captain's ruling, 2026-12-01: "Captain-driven agents notify themselves ...
# Watcher doesn't do it. You don't do it because they're captain-driven." These
# drive the REAL attach owner with the watcher stopped, then running under an
# instrument that logs every tmux and sqlite3 call it makes, and fail on any
# read of or send to the captain-driven window or its run's review.

# One open reviewer question in the run's conversation, in the reviewer's format.
ask_question() {  # <run> <qid>
  mkdir -p "$C/evidence/$1/review"
  printf '{"id":"%s","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}\n' \
    "$2" >> "$C/evidence/$1/review/questions.ndjson"
}

question_lines() { grep -c 'asked question' "$C/submitted.log" 2>/dev/null || true; }
gate_lines() { grep -c 'is parked at review' "$C/submitted.log" 2>/dev/null || true; }

# Every watcher call that touched the case's own window or its task's branch.
watcher_touches() {  # <log>
  grep -E "(capture-pane|send-keys|display-message|copy-mode).*${TGT%%:*}:|fm/$TASK" "$1" 2>/dev/null || true
}

own_run_case() {  # <slug> <with-watcher:0|1>
  command -v sqlite3 >/dev/null 2>&1 || { echo "skip: sqlite3 not found"; return 0; }
  new_case "$1"
  grant
  WW_DB="$C/state.sqlite"
  make_runs_db "$WW_DB" "R0OLD0000000000000000000000:cancelled:900" "$RUN:running:1000"
  # An event the old watcher-driven design left pending for this window, for a
  # gate the run has since moved past.
  fake_hold "$FIXTURES/axi-status-parked.toon" "needs-decision [key=nm-run]: run R0OLD0000000000000000000000 parked at review (awaiting_approval) - respond through $ATTACH $TASK --respond"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  ask_question "$RUN" q1
  if [ "$2" = 1 ]; then
    WATCH_LOG="$C/watcher-calls.log"
    : > "$WATCH_LOG"
    start_watch
    sleep 3
    [ "$(wake_lines)" = 0 ] || { stop_watch; fail "the watcher typed the pending wake into the captain-driven window"; }
  fi
  RH_DB="$WW_DB" RH_RUN_SLEEP=5 real_hold
  local i=0
  while { [ "$(question_lines)" -lt 1 ] || [ "$(gate_lines)" -lt 1 ]; } && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  sleep 4
  [ "$2" = 0 ] || stop_watch
  [ "$(question_lines)" = 1 ] || fail "the live question did not reach the window exactly once: $(cat "$ST/$TASK.worker-wake")"
  [ "$(gate_lines)" = 1 ] || fail "the new gate did not reach the window exactly once: $(cat "$ST/$TASK.worker-wake")"
  [ "$(head -1 "$C/submitted.log" | grep -c 'asked question')" = 1 ] || fail "the question was not typed while the hold was still attached"
  assert_not_contains "$(cat "$C/submitted.log")" R0OLD "the pending wake for a gate the run moved past was typed"
  assert_grep $'\tdropped\tgate:R0OLD' "$ST/$TASK.worker-wake" "the pending wake was not dropped as moot"
  [ ! -s "$ST/.wake-queue" ] || fail "firstmate's queue holds a captain-driven worker's event: $(cat "$ST/.wake-queue")"
  if [ "$2" = 1 ]; then
    kill -0 "$WATCH_PID" 2>/dev/null && fail "the watcher could not be stopped"
    [ -z "$(watcher_touches "$WATCH_LOG")" ] || fail "the watcher read or typed into the captain-driven worker: $(watcher_touches "$WATCH_LOG")"
    [ -f "$ST/.last-watcher-beat" ] || fail "the watcher never ran a cycle, so its clean record proves nothing"
    assert_not_contains "$(cat "$C/watch.out")" 'parked at review' "the watcher woke firstmate for the captain-driven gate"
  fi
  unset WW_DB WATCH_LOG
  end_case
}

test_the_workers_own_run_delivers_with_the_watcher_stopped() {
  own_run_case ownoff 0
  pass "with no watcher running, the worker's own run types its live question and its new gate into its window once each"
}

test_the_workers_own_run_delivers_and_the_watcher_stays_out() {
  own_run_case ownon 1
  pass "with the watcher running, the worker's own run delivers both and the watcher never reads, polls or types into that worker"
}

# The control: the same instrument sees the watcher read a firstmate-managed
# worker's pane and wake firstmate about it, so a clean log above is real.
# (test_an_ordinary_worker_still_wakes_firstmate covers its gate.)
test_the_instrumented_watcher_still_supervises_a_firstmate_managed_worker() {
  new_case ctl
  WATCH_LOG="$C/watcher-calls.log"
  : > "$WATCH_LOG"
  start_watch
  local i=0
  while kill -0 "$WATCH_PID" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  stop_watch
  assert_contains "$(cat "$C/watch.out")" "stale: $TGT" "the watcher did not surface a firstmate-managed worker's quiet pane"
  [ -n "$(watcher_touches "$WATCH_LOG")" ] || fail "the instrument did not see the watcher read a firstmate-managed worker's pane"
  [ "$(wake_lines)" = 0 ] || fail "a firstmate-managed worker's window was typed into"
  unset WATCH_LOG
  end_case
  pass "the instrumented watcher still reads a firstmate-managed worker's pane and wakes firstmate about it"
}

# --- the Attachments incident (2026-12-01) -----------------------------------
#
# eln-attachments-as-file-objects-store-ea-72: run 01M8SGM5A5PYGYNFR9734GCK12
# parked at review at 19:32:46, the worker put it to the captain in its own window
# at 19:33:05, he answered under review4 at 19:38:32, the pipeline replaced the run
# on commit 782a013d at 19:45:31, and the wake was still typed at 19:46:48. Neither
# the worker's own ask nor the replacement writes an nm-run status line.

# A runs table in the live schema's column order, trimmed to what is read.
make_runs_db() {  # <path> <id:status:created_at>...
  local db=$1 r rows=
  shift
  for r in "$@"; do
    rows="$rows('${r%%:*}','fm/$TASK','$(printf '%s' "$r" | cut -d: -f2)',$(printf '%s' "$r" | cut -d: -f3)),"
  done
  sqlite3 "$db" "CREATE TABLE runs (id TEXT PRIMARY KEY, branch TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL);
    INSERT INTO runs VALUES ${rows%,};"
}

test_a_review_the_worker_already_put_to_the_captain_is_dropped() {
  new_case asked
  grant
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  printf '[t=%s] needs-decision [key=review4]: asked the captain in this window - f1 list inline-image holders\n' "$(date +%s)" >> "$ST/$TASK.status"
  printf '[t=%s] resolved [key=review4]: captain chose f1 list inline holders\n' "$(date +%s)" >> "$ST/$TASK.status"
  local out
  out=$(ww deliver "$TASK")
  [ -z "$out" ] || fail "a review already put to the captain was handed to firstmate: $out"
  [ "$(wake_lines)" = 0 ] || fail "a review already put to the captain was typed again"
  assert_grep 'already put this review to the captain' "$ST/$TASK.worker-wake" "the drop did not say why"
  [ ! -s "$ST/.wake-queue" ] || fail "firstmate was woken for a review already in front of the captain"
  end_case
  pass "a delayed wake for a review the worker already put to the captain is dropped, not typed or escalated"
}

test_a_replaced_run_is_dropped_and_its_replacement_still_wakes() {
  command -v sqlite3 >/dev/null 2>&1 || { echo "skip: sqlite3 not found"; return 0; }
  new_case replaced
  grant
  local next=01M8SJ8487WSRZ2WN89TBNZ4FY out
  WW_DB="$C/state.sqlite"
  make_runs_db "$WW_DB" "$RUN:cancelled:1000" "$next:running:2000"
  tmux send-keys -t "$TGT" -l 'half a thought'
  sleep 0.3
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  out=$(ww deliver "$TASK")
  [ -z "$out" ] || fail "a replaced run's wake was escalated to firstmate: $out"
  assert_grep "replaced run $RUN with run $next" "$ST/$TASK.worker-wake" "the replaced run's wake was not dropped with its reason"
  tmux send-keys -t "$TGT" Enter
  sleep 1
  sleep 1
  fake_hold "$FIXTURES/axi-status-parked.toon" "needs-decision [key=nm-run]: run $next parked at review (awaiting_approval) - respond through $ATTACH $TASK --respond"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  ww deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "the replacement run's new review never reached the window: $(cat "$ST/$TASK.worker-wake")"
  assert_contains "$(cat "$C/submitted.log")" "run $next is parked at review" "the window was woken for the wrong run"
  [ "$(wake_lines)" = 1 ] || fail "the window was woken other than once"
  [ ! -s "$ST/.wake-queue" ] || fail "firstmate was woken during the replaced-run case"
  unset WW_DB
  end_case
  pass "a wake for a run the pipeline replaced is dropped, and the replacement's new review still reaches the window"
}

test_an_ended_run_gate_is_dropped_but_its_outcome_is_not() {
  command -v sqlite3 >/dev/null 2>&1 || { echo "skip: sqlite3 not found"; return 0; }
  new_case ended
  grant
  WW_DB="$C/state.sqlite"
  make_runs_db "$WW_DB" "$RUN:cancelled:1000"
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  ww deliver "$TASK" >/dev/null
  assert_grep "records run $RUN as cancelled" "$ST/$TASK.worker-wake" "a gate on an ended run was not dropped"
  sqlite3 "$WW_DB" "UPDATE runs SET status = 'completed';"
  sleep 1
  fake_hold "$FIXTURES/axi-status-parked.toon" "resolved [key=nm-run]: run $RUN passed"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  ww deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "a completed run's outcome was dropped instead of delivered"
  unset WW_DB
  end_case
  pass "a gate on a run the pipeline ended is dropped, while that run's own outcome is still delivered"
}

# --- what counts as a new event ---------------------------------------------

test_changed_findings_wake_and_duplicates_do_not() {
  new_case events
  grant
  local alt="$C/alt.toon"
  sed 's/review-1,warning,main.go,ask-user,/review-1,warning,main.go,ask-user,CHANGED /' \
    "$FIXTURES/axi-status-parked.toon" > "$alt"
  cmp -s "$alt" "$FIXTURES/axi-status-parked.toon" && fail "the changed-findings fixture did not change"
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  assert_contains "$(ww hold "$TASK" "$HOLD_LINE")" 'queued' "the first parked gate was not queued"
  assert_contains "$(ww hold "$TASK" "$HOLD_LINE")" 'already' "the same observation was queued twice"
  sleep 1
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  assert_contains "$(ww hold "$TASK" "$HOLD_LINE")" 'already' "a re-attach returning the same gate was queued as new"
  sleep 1
  fake_hold "$alt" "$PARKED"
  assert_contains "$(ww hold "$TASK" "$HOLD_LINE")" 'queued' "changed findings at the same gate were not queued"
  printf '[t=%s] resolved [key=nm-run]: responded to the gate for %s; attaching again\n' "$(date +%s)" "$TASK" >> "$ST/$TASK.status"
  sleep 1
  fake_hold "$alt" "$PARKED"
  assert_contains "$(ww hold "$TASK" "$HOLD_LINE")" 'queued' "a re-park after the worker responded was not queued"
  [ -z "$(ww hold "$TASK" "[t=1] blocked [key=nm-run]: run $RUN failed: boom")" ] \
    || fail "a failed run was taken from firstmate's blocker route"
  [ -z "$(ww hold "$TASK" "[t=1] resolved [key=nm-run]: responded to the gate for $TASK; attaching again")" ] \
    || fail "the worker's own respond line was queued as an event"
  end_case
  pass "changed findings or a re-park after a respond wake the worker, a repeated observation does not"
}

# A backlog built up while nothing was delivering: an older gate the run has
# moved past, or one the worker already answered, is dropped rather than put to
# the captain again; only the newest state of the run is typed.
test_a_superseded_update_is_dropped_not_typed() {
  new_case superseded
  grant
  local alt="$C/alt.toon"
  sed 's/review-1,warning,main.go,ask-user,/review-1,warning,main.go,ask-user,NEWER /' \
    "$FIXTURES/axi-status-parked.toon" > "$alt"
  fake_hold "$FIXTURES/axi-status-parked.toon" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  sleep 1
  fake_hold "$alt" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  ww deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "the newest parked gate was not delivered"
  sleep 2
  ww deliver "$TASK" >/dev/null
  [ "$(wake_lines)" = 1 ] || fail "a gate the run had already moved past was put to the worker"
  assert_grep $'\tdropped\t' "$ST/$TASK.worker-wake" "the superseded gate was not recorded as dropped"
  printf '[t=%s] resolved [key=nm-run]: responded to the gate for %s; attaching again\n' "$(date +%s)" "$TASK" >> "$ST/$TASK.status"
  sleep 1
  fake_hold "$alt" "$PARKED"
  ww hold "$TASK" "$HOLD_LINE" >/dev/null
  printf '[t=%s] resolved [key=nm-run]: responded to the gate for %s; attaching again\n' "$(date +%s)" "$TASK" >> "$ST/$TASK.status"
  [ -z "$(ww deliver "$TASK")" ] || fail "a gate the worker had already answered was handed to firstmate"
  [ "$(wake_lines)" = 1 ] || fail "a gate the worker had already answered was typed"
  end_case
  pass "an update the run has moved past, or the worker already answered, is dropped rather than asked again"
}

# A run that hands the worker its own step - a merge conflict with main - wakes
# a captain-driven worker the same way a gate does, and a passed return that
# carries a not-taken merge commit still wakes it.
test_a_merge_conflict_stop_wakes_the_captain_driven_worker() {
  new_case base-merge
  grant
  # The pipeline records a stopped run as failed; that must not make it moot.
  if command -v sqlite3 >/dev/null 2>&1; then
    WW_DB="$C/state.sqlite"
    make_runs_db "$WW_DB" "01MAZZGR9BYGQ5QHF5M1BSFAHV:failed:1000"
  fi
  fake_hold "$FIXTURES/axi-status-base-merge-conflict.toon" \
    "needs-decision [key=nm-run]: run 01MAZZGR9BYGQ5QHF5M1BSFAHV stopped on a merge conflict with main (BASE_MERGE_CONFLICT), yours to resolve under the run's own protocol in $C/tmp/x/base-merge-conflict.txt"
  assert_contains "$(ww hold "$TASK" "$HOLD_LINE")" 'queued' "a merge conflict stop was not queued for the worker"
  ww deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "a merge conflict stop never reached the worker"
  assert_contains "$(cat "$C/submitted.log")" 'stopped with BASE_MERGE_CONFLICT, which is yours to settle' \
    "the wake did not name the outcome"
  assert_contains "$(cat "$C/submitted.log")" "$TASK --await" "the wake did not name the await"
  sleep 1
  fake_hold "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" \
    "resolved [key=nm-run]: run $RUN passed; the Merge step's merge of main is not in your copy (merge_commit not_taken): read $C/tmp/x/merge-commit.txt before your next commit"
  assert_contains "$(ww hold "$TASK" "$HOLD_LINE")" 'queued' "a passed return with a not-taken merge commit was not queued"
  unset WW_DB
  end_case
  pass "a merge conflict stop, and a passed return carrying a not-taken merge commit, wake the captain-driven worker"
}

# The PR text request is written while the hold stays attached, so it wakes a
# captain-driven worker with the commands that read and answer it, and is
# dropped once the text was accepted before it could be typed.
test_a_pr_text_request_wakes_the_captain_driven_worker() {
  new_case pr-text
  grant
  local line
  line="[t=$(date +%s)] needs-decision [key=nm-pr-text]: run $RUN asks for the PR text (PR_TEXT_REQUESTED) while Document runs, yours to write under the run's own protocol in $C/tmp/x/pr-text.txt and send with $ROOT/bin/fm-nm-pr-text.sh $TASK; this hold stays attached"
  printf '%s\n' "$line" >> "$ST/$TASK.status"
  assert_contains "$(ww hold "$TASK" "$line")" 'queued' "the PR text request was not queued for the worker"
  ww deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "the PR text request never reached the worker"
  assert_contains "$(cat "$C/submitted.log")" "fm-nm-pr-text.sh' $TASK --show" "the wake did not name the command that reads the request"
  assert_contains "$(cat "$C/submitted.log")" 'Do not re-attach' "the wake did not keep the worker off a second attach"
  sleep 1
  line="[t=$(date +%s)] needs-decision [key=nm-pr-text]: run $RUN asks for the PR text (PR_TEXT_REQUESTED) while Document runs, yours to write under the run's own protocol in $C/tmp/y/pr-text.txt and send with $ROOT/bin/fm-nm-pr-text.sh $TASK; this hold stays attached"
  printf '%s\n' "$line" >> "$ST/$TASK.status"
  ww hold "$TASK" "$line" >/dev/null
  printf '[t=%s] resolved [key=nm-pr-text]: PR text accepted for run %s\n' "$(date +%s)" "$RUN" >> "$ST/$TASK.status"
  ww deliver "$TASK" >/dev/null
  sleep 1
  [ "$(wake_lines)" = 1 ] || fail "a PR text request already answered was typed into the window"
  assert_grep 'the PR text was sent or the hold has returned since' "$ST/$TASK.worker-wake" "the answered request was not dropped as moot"
  end_case
  pass "a PR text request wakes the captain-driven worker with its commands, and an answered one is dropped"
}

test_a_reviewer_question_reaches_the_captain_driven_window() {
  new_case question
  grant
  local out
  out=$(ww question "$TASK" "$RUN" q1 "check: NM QUESTION: $TASK is waiting on an answer to review question q1: keep it?")
  assert_contains "$out" 'queued' "the reviewer's question was not queued"
  assert_contains "$(ww question "$TASK" "$RUN" q1 x)" 'already' "the same question was queued twice"
  ww deliver "$TASK" >/dev/null
  wait_wake_lines 1 || fail "the reviewer's question never reached the worker"
  assert_contains "$(cat "$C/submitted.log")" "fm-nm-questions.sh' answer $TASK --question q1" \
    "the question wake did not name the answer owner"
  assert_contains "$(cat "$C/submitted.log")" '--by captain' "the question wake did not record the captain as the one answering"
  end_case
  pass "a reviewer question reaches the captain-driven worker's window with the command that answers it"
}

test_a_parked_review_wakes_the_idle_worker_and_not_firstmate
test_a_merge_conflict_stop_wakes_the_captain_driven_worker
test_a_pr_text_request_wakes_the_captain_driven_worker
test_an_ordinary_worker_still_wakes_firstmate
test_a_busy_claude_worker_receives_the_update_mid_turn
test_a_busy_claude_worker_with_a_draft_is_deferred
test_a_busy_worker_receives_the_update_when_its_turn_ends
test_the_holds_own_pass_leaves_what_it_cannot_type_to_the_watcher
test_the_hold_wakes_the_worker_within_seconds_of_the_park
test_a_captain_draft_is_never_merged_or_submitted
test_a_recent_keystroke_or_copy_mode_defers_the_update
test_delivery_never_moves_the_captains_view
test_ending_captain_control_hands_the_update_to_firstmate
test_a_paused_worker_holds_the_update
test_a_window_with_no_agent_drops_the_update_without_a_fallback
test_the_workers_own_run_delivers_with_the_watcher_stopped
test_the_workers_own_run_delivers_and_the_watcher_stays_out
test_the_instrumented_watcher_still_supervises_a_firstmate_managed_worker
test_an_interrupted_delivery_is_never_typed_twice
test_an_unconfirmed_submit_is_not_retyped
test_the_own_loop_retries_behind_a_draft_and_expires_without_a_fallback
test_a_review_the_worker_already_put_to_the_captain_is_dropped
test_a_replaced_run_is_dropped_and_its_replacement_still_wakes
test_an_ended_run_gate_is_dropped_but_its_outcome_is_not
test_changed_findings_wake_and_duplicates_do_not
test_a_reviewer_question_reaches_the_captain_driven_window
test_a_superseded_update_is_dropped_not_typed
