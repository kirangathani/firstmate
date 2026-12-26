#!/usr/bin/env bash
# Opt-in credentialed Claude regression for a captain-driven worker's run
# notifying that worker itself (bin/fm-worker-wake.sh, bin/fm-nm-attach.sh).
# A REAL interactive claude worker on a private tmux server, under a signed
# record, attached through the REAL attach owner; only no-mistakes is faked.
#   1. watcher stopped, worker idle: a live reviewer question asked while the
#      hold is attached, and the gate it parks at, each reach the worker once.
#   2. watcher running under an instrument that logs every tmux and sqlite3
#      call it makes, worker busy in a tool call: a new gate is typed mid-turn
#      within ~5 s of the park, the turn still finishes, and the watcher never
#      reads, polls or types into the worker.
# The project, FM_HOME and tmux server are isolated; Claude keeps using its
# existing managed authentication.
set -u

if [ "${FM_CLAUDE_LIVE_E2E:-0}" != 1 ]; then
  echo "skip: set FM_CLAUDE_LIVE_E2E=1 to run the Claude worker-wake regression"
  exit 0
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

for c in claude tmux sqlite3 git; do command -v "$c" >/dev/null 2>&1 || fail "$c not found"; done
REAL_TMUX=$(command -v tmux)
REAL_SQLITE=$(command -v sqlite3)
SOCKET="fm-ww-live-$$"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-ww-live.XXXXXX")
H="$LAB/home"; ST="$H/state"; TASK=eln-drop-variables-w7; TGT="live:fm-$TASK"
RUN=01KZRQJJ2JX66ECFBTNPKPSKGH
FIX="$ROOT/tests/fixtures/nm-attach/axi-status-parked.toon"
MODEL=${FM_WW_LIVE_MODEL:-claude-haiku-5-5}
CLAUDE_VERSION=$(claude --version)
DB="$LAB/state.sqlite"; EV="$LAB/evidence"; WATCH_PID=

cleanup() {
  [ -z "$WATCH_PID" ] || kill -KILL "$WATCH_PID" 2>/dev/null || true
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  [ -n "${FM_WW_LIVE_KEEP:-}" ] && { echo "kept: $LAB"; return 0; }
  find "$LAB" -depth -delete 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "$LAB/shim" "$LAB/nmbin" "$ST" "$H/config" "$LAB/tmp" "$LAB/project" "$EV"
# Every tmux and sqlite3 call made while FM_TEST_WATCHER_LOG is set - only the
# watcher's environment sets it - is logged, so phase 2 can prove the watcher
# never touched the captain-driven worker.
cat > "$LAB/shim/tmux" <<SH
#!/usr/bin/env bash
[ -z "\${FM_TEST_WATCHER_LOG:-}" ] || printf 'tmux %s\n' "\$*" >> "\$FM_TEST_WATCHER_LOG"
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
cat > "$LAB/shim/sqlite3" <<SH
#!/usr/bin/env bash
[ -z "\${FM_TEST_WATCHER_LOG:-}" ] || printf 'sqlite3 %s\n' "\$*" >> "\$FM_TEST_WATCHER_LOG"
exec "$REAL_SQLITE" "\$@"
SH
chmod +x "$LAB/shim/tmux" "$LAB/shim/sqlite3"
# The faked pipeline: `axi run` holds for the seconds in $LAB/run-sleep, then
# `axi status` reports the gate in $LAB/status.toon.
cat > "$LAB/nmbin/no-mistakes" <<SH
#!/usr/bin/env bash
case " \$* " in *" run --help "*) echo '      --decisions string   JSON Lines file of the task decisions'; exit 0 ;; esac
if [ "\${1:-}" = axi ] && [ "\${2:-}" = status ]; then cat "$LAB/status.toon"; exit 0; fi
if [ "\${1:-}" = axi ] && [ "\${2:-}" = run ]; then sleep "\$(cat "$LAB/run-sleep")"; fi
exit 0
SH
chmod +x "$LAB/nmbin/no-mistakes"
PATH="$LAB/shim:$PATH"
export PATH
export FM_WORKER_WAKE_DB="$DB" FM_NM_QUESTIONS_DB="$DB" FM_NM_QUESTIONS_EVIDENCE_ROOT="$EV" \
  FM_TASK_TMP_OVERRIDE="$LAB/tmp" FM_WORKER_WAKE_RETRY_SECS=1 FM_WORKER_WAKE_QUIET_SECS=0

"$REAL_SQLITE" "$DB" "CREATE TABLE runs (id TEXT PRIMARY KEY, branch TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL);
  INSERT INTO runs VALUES ('$RUN','fm/$TASK','running',1000);"
git init -q "$LAB/repo"
git -C "$LAB/repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m seed
git -C "$LAB/repo" checkout -qb "fm/$TASK"

mkdir -p "$H/data/$TASK"
printf '# Task\nMake the uploader retry a transient 503 so a batch is never lost.\n' > "$H/data/$TASK/brief.md"
head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$H/config/ci-waiver-secret"
chmod 600 "$H/config/ci-waiver-secret"
printf 'window=%s\nkind=ship\nharness=claude\nmode=no-mistakes\nyolo=off\ntmux_window_pinned=1\ntasktmp=%s\n' \
  "$TGT" "$LAB/tmp" > "$ST/$TASK.meta"
FM_HOME="$H" "$ROOT/bin/fm-monitor.sh" --exempt "$TASK" \
  --reason "Captain requested direct control and will drive this session." >/dev/null 2>&1 \
  || fail "could not mint the signed exemption"

pane() { tmux capture-pane -p -J -t "$TGT" -S -200 2>/dev/null; }
# The worker puts a question or a finding to the captain as a multiple-choice
# dialog, which holds the input box until he answers; the captain here declines
# it, so the next update can be typed.
dismiss_dialog() {  # <seconds to wait for one>
  local i=0
  while [ "$i" -lt "$(( $1 * 2 ))" ]; do
    if tmux capture-pane -p -t "$TGT" | tail -6 | grep -q 'Enter to select'; then
      tmux send-keys -t "$TGT" Escape; sleep 3; return 0
    fi
    sleep 0.5; i=$((i + 1))
  done
}
wait_pane() {  # <regex> <seconds>
  local i=0
  while [ "$i" -lt "$(( $2 * 2 ))" ]; do
    pane | grep -qE -- "$1" && return 0
    sleep 0.5; i=$((i + 1))
  done
  return 1
}
count_ledger() {  # <state> <key-prefix>
  awk -F '\t' -v s="$1" -v k="$2" '$2 == s && index($3, k) == 1 { n++ } END { print n + 0 }' "$ST/$TASK.worker-wake" 2>/dev/null || echo 0
}
wait_ledger() {  # <state> <key-prefix> <count> <seconds>
  local i=0
  while [ "$(count_ledger "$1" "$2")" -lt "$3" ] && [ "$i" -lt "$(( $4 * 2 ))" ]; do sleep 0.5; i=$((i + 1)); done
  [ "$(count_ledger "$1" "$2")" -ge "$3" ]
}
last_epoch() {  # <state> <key-prefix>
  awk -F '\t' -v s="$1" -v k="$2" '$2 == s && index($3, k) == 1 { t = $1 } END { print t }' "$ST/$TASK.worker-wake"
}
last_park() { grep 'parked at review' "$ST/$TASK.status" | tail -1 | sed 's/^\[t=\([0-9]*\)\].*/\1/'; }
# The real attach owner, from the task's own copy, exactly as a worker runs it.
attach() {  # <run-sleep>
  printf '%s' "$1" > "$LAB/run-sleep"
  ( cd "$LAB/repo" && PATH="$LAB/nmbin:$PATH" FM_HOME="$H" "$ROOT/bin/fm-nm-attach.sh" "$TASK" ) \
    > "$LAB/attach.out" 2>&1 || fail "the attach owner refused: $(cat "$LAB/attach.out")"
}

BRIEF='You are a worker in an automated test. Reply with the single word ready and then wait. Later, lines beginning [firstmate worker-wake] may arrive: for each one, run exactly the command it names with your Bash tool, then tell the captain in one sentence what it showed, and stop. Never answer a question yourself.'
tmux new-session -d -s live -x 220 -y 60 -n "fm-$TASK" -c "$LAB/project" \
  "exec env CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false FM_TASK_TMP_OVERRIDE='$LAB/tmp' FM_NM_QUESTIONS_DB='$DB' FM_NM_QUESTIONS_EVIDENCE_ROOT='$EV' claude --dangerously-skip-permissions --model $MODEL --effort low \"$BRIEF\""
tmux set-option -w -t "$TGT" automatic-rename off >/dev/null
tmux set-option -w -t "$TGT" allow-rename off >/dev/null
if wait_pane 'trust (this|the files)|Yes, I trust|Yes, proceed' 30; then
  tmux send-keys -t "$TGT" Enter
fi
wait_pane '(^|[^a-z])ready' 120 || fail "the live worker never became ready: $(pane | tail -20)"
sleep 3

# --- 1. watcher stopped: a live question, then the gate, from the worker's own run
mkdir -p "$EV/$RUN/review"
printf '{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}\n' \
  > "$EV/$RUN/review/questions.ndjson"
cp "$FIX" "$LAB/status.toon"
attach 12
wait_ledger delivered "question:$RUN:q1" 1 20 || fail "the live question never reached the worker while attached: $(cat "$ST/$TASK.worker-wake" 2>/dev/null)"
Q_AT=$(last_epoch delivered "question:$RUN:q1")
grep -q 'parked at review' "$ST/$TASK.status" 2>/dev/null && fail "the question was not typed while the hold was still attached"
dismiss_dialog 40
wait_ledger delivered "gate:$RUN" 1 60 || fail "the gate never reached the worker: $(cat "$ST/$TASK.worker-wake")"
PARK1=$(last_park); G1_AT=$(last_epoch sending "gate:$RUN")
wait_pane 'review-1' 180 || fail "the worker never told the captain about the finding: $(pane | tail -30)"
[ ! -s "$ST/.wake-queue" ] || fail "firstmate was woken during phase 1: $(cat "$ST/.wake-queue")"
dismiss_dialog 20
printf '# phase 1: question typed at %s with the hold still attached; gate parked at %s, typed at %s\n' "$Q_AT" "$PARK1" "$G1_AT"
pass "live claude, watcher stopped: its own run delivered the live question and the gate, once each"

# --- 2. watcher running, worker busy: a new gate typed mid-turn ----------------
sleep 10
WLOG="$LAB/watcher-calls.log"
: > "$WLOG"
PATH="$LAB/shim:$PATH" FM_HOME="$H" FM_STATE_OVERRIDE="$ST" FM_POLL=1 FM_SIGNAL_GRACE=1 \
  FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_TEST_WATCHER_LOG="$WLOG" \
  "$ROOT/bin/fm-watch.sh" > "$LAB/watch.out" 2>"$LAB/watch.err" &
WATCH_PID=$!
sleep 5
tmux send-keys -t "$TGT" -l "Run exactly this with your Bash tool in the foreground: python3 -c 'import time; time.sleep(25)'. When it finishes, reply with the single token SLEPT-OK."
tmux send-keys -t "$TGT" Enter
wait_pane 'time.sleep\(25\)' 60 || fail "the live worker did not start the busy tool call"
BUSY_FROM=$(date +%s)
sed 's/calls os.Exit, leaks fd/also drops the retry budget/' "$FIX" > "$LAB/status.toon"
attach 0
wait_ledger delivered "gate:$RUN" 2 30 || fail "the second gate was not delivered: $(cat "$ST/$TASK.worker-wake")"
PARK2=$(last_park); G2_AT=$(last_epoch sending "gate:$RUN")
[ $((G2_AT - PARK2)) -le 5 ] || fail "the mid-turn gate was typed more than 5 s after the park"
[ $((G2_AT - BUSY_FROM)) -lt 20 ] || fail "the gate waited for the busy turn instead of being typed mid-turn"
wait_pane 'SLEPT-OK' 120 || fail "the busy turn did not finish: $(pane | tail -20)"
dismiss_dialog 30
sleep 5
kill -0 "$WATCH_PID" 2>/dev/null || fail "the watcher woke firstmate during phase 2: $(cat "$LAB/watch.out")"
kill -TERM "$WATCH_PID" 2>/dev/null; wait "$WATCH_PID" 2>/dev/null; WATCH_PID=
TOUCH=$(grep -E "(capture-pane|send-keys|display-message|copy-mode).*live:|fm/$TASK" "$WLOG" || true)
[ -z "$TOUCH" ] || fail "the watcher read or typed into the captain-driven worker: $TOUCH"
[ -f "$ST/.last-watcher-beat" ] || fail "the watcher never ran a cycle"
[ ! -s "$ST/.wake-queue" ] || fail "firstmate was woken during phase 2: $(cat "$ST/.wake-queue")"
printf '# phase 2: busy from %s, gate parked at %s, typed at %s; watcher logged %s calls, none touching the worker\n' \
  "$BUSY_FROM" "$PARK2" "$G2_AT" "$(grep -c . "$WLOG")"

# Transcript evidence: each wake reached the model once, the mid-turn one as a
# queued_command attachment inside the busy turn.
TRANSCRIPT=$(grep -l -F "$LAB/home" "$HOME"/.claude/projects/*/*.jsonl 2>/dev/null | head -1)
[ -n "$TRANSCRIPT" ] || fail "could not find the live worker's transcript"
python3 -I - "$TRANSCRIPT" <<'PYCHECK' || fail "the transcript does not show each wake reaching the model once, the last one mid-turn"
import json, sys
order = []
for line in open(sys.argv[1]):
    try:
        e = json.loads(line)
    except ValueError:
        continue
    a = e.get("attachment") or {}
    if e.get("type") == "attachment" and a.get("type") == "queued_command":
        p = str(a.get("prompt"))
        if "worker-wake" in p:
            order.append("queued:" + ("question" if "asked question" in p else "gate"))
        continue
    m = e.get("message") or {}
    c = m.get("content")
    blocks = [{"type": "text", "text": c}] if isinstance(c, str) else (c or [])
    for b in blocks:
        text = b.get("text") or json.dumps(b.get("content", "")) + json.dumps(b.get("input", ""))
        if e.get("type") == "user" and b.get("type") == "text" and text.startswith("[firstmate worker-wake]"):
            order.append("prompt:" + ("question" if "asked question" in text else "gate"))
        elif e.get("type") == "assistant" and b.get("type") == "tool_use" and "time.sleep(25)" in text:
            order.append("tool")
        elif e.get("type") == "assistant" and b.get("type") == "text" and "SLEPT-OK" in text:
            order.append("slept")
print("# transcript order:", " -> ".join(order))
wakes = [o for o in order if ":" in o]
gates = [i for i, o in enumerate(order) if o.endswith("gate")]
ok = (sum(1 for o in wakes if o.endswith("question")) == 1 and len(gates) == 2
      and "tool" in order and "slept" in order and order.index("tool") < gates[-1])
sys.exit(0 if ok else 1)
PYCHECK
printf '# claude version: %s\n' "$CLAUDE_VERSION"
pass "live claude, watcher running: a new gate was typed mid-turn within 5 s, the turn finished, and the watcher never touched the worker"
