#!/usr/bin/env bash
# Opt-in credentialed Claude regression for bin/fm-worker-wake.sh: a REAL
# interactive claude worker, idle at its prompt on a private tmux server, must
# resume when its parked review is delivered as one line, run the await that
# line names, and put the finding to the captain - and a worker busy with a
# tool call must receive a later update mid-turn, once, and still finish.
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

command -v claude >/dev/null 2>&1 || fail "claude not found"
command -v tmux >/dev/null 2>&1 || fail "tmux not found"
REAL_TMUX=$(command -v tmux)
SOCKET="fm-ww-live-$$"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-ww-live.XXXXXX")
H="$LAB/home"; ST="$H/state"; TASK=eln-drop-variables-w7; TGT="live:fm-$TASK"
RUN=01KZRQJJ2JX66ECFBTNPKPSKGH
MODEL=${FM_WW_LIVE_MODEL:-claude-haiku-5-5}
CLAUDE_VERSION=$(claude --version)

cleanup() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  [ -n "${FM_WW_LIVE_KEEP:-}" ] && { echo "kept: $LAB"; return 0; }
  find "$LAB" -depth -delete 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "$LAB/shim" "$ST" "$H/config" "$LAB/tmp" "$LAB/project"
cat > "$LAB/shim/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$LAB/shim/tmux"
PATH="$LAB/shim:$PATH"
export PATH

head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$H/config/ci-waiver-secret"
chmod 600 "$H/config/ci-waiver-secret"
printf 'window=%s\nkind=ship\nharness=claude\nmode=no-mistakes\nyolo=off\ntmux_window_pinned=1\ntasktmp=%s\n' \
  "$TGT" "$LAB/tmp" > "$ST/$TASK.meta"
FM_HOME="$H" "$ROOT/bin/fm-monitor.sh" --exempt "$TASK" \
  --reason "Captain requested direct control and will drive this session." >/dev/null 2>&1 \
  || fail "could not mint the signed exemption"

pane() { tmux capture-pane -p -J -t "$TGT" -S -200 2>/dev/null; }
wait_pane() {  # <regex> <seconds>
  local i=0
  while [ "$i" -lt "$(( $2 * 2 ))" ]; do
    pane | grep -qE -- "$1" && return 0
    sleep 0.5; i=$((i + 1))
  done
  return 1
}

# A hold's own capture directory, exactly as bin/fm-nm-attach.sh leaves it.
fake_hold() {  # <status-fixture> <line-body>
  local cap
  cap=$(mktemp -d "$LAB/tmp/nm-attach-XXXXXXXX")
  HOLD_LINE="[t=$(date +%s)] $2"
  cp "$1" "$cap/status.stdout"
  printf '%s\n' "$HOLD_LINE" > "$cap/result.line"
  : > "$cap/nm-attach-$(date +%s).log"
  printf '%s\n' "$HOLD_LINE" >> "$ST/$TASK.status"
  HOLD_CAP=$cap
}
ww() {
  FM_WORKER_WAKE_DB="$LAB/no-such.sqlite" FM_HOME="$H" FM_STATE_OVERRIDE="$ST" FM_TASK_TMP_OVERRIDE="$LAB/tmp" FM_WORKER_WAKE_QUIET_SECS=0 \
    "$ROOT/bin/fm-worker-wake.sh" "$@"
}

BRIEF='You are a worker in an automated test. Reply with the single word ready and then wait. Later a line beginning [firstmate worker-wake] may arrive: when it does, run exactly the command it names with your Bash tool, then tell the captain in one or two sentences which finding ids need his decision, and stop.'
tmux new-session -d -s live -x 220 -y 60 -n "fm-$TASK" -c "$LAB/project" \
  "exec env CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false FM_TASK_TMP_OVERRIDE='$LAB/tmp' claude --dangerously-skip-permissions --model $MODEL --effort low \"$BRIEF\""
tmux set-option -w -t "$TGT" automatic-rename off >/dev/null
tmux set-option -w -t "$TGT" allow-rename off >/dev/null

# First launch in a fresh folder shows the trust dialog; accept it.
if wait_pane 'trust (this|the files)|Yes, I trust|Yes, proceed' 30; then
  tmux send-keys -t "$TGT" Enter
fi
wait_pane '(^|[^a-z])ready' 120 || fail "the live worker never became ready: $(pane | tail -20)"
sleep 3

# --- an idle worker resumes on its parked review ------------------------------
fake_hold "$ROOT/tests/fixtures/nm-attach/axi-status-parked.toon" \
  "needs-decision [key=nm-run]: run $RUN parked at review (awaiting_approval) - respond through $ROOT/bin/fm-nm-attach.sh $TASK --respond"
ww hold "$TASK" "$HOLD_LINE" >/dev/null
IDLE_CAP=$HOLD_CAP
i=0
while ! grep -q 'delivered' "$ST/$TASK.worker-wake" && [ "$i" -lt 60 ]; do
  ww deliver "$TASK" >/dev/null
  sleep 1; i=$((i + 1))
done
grep -q $'\tdelivered\t' "$ST/$TASK.worker-wake" || fail "the wake was never delivered to the idle worker: $(cat "$ST/$TASK.worker-wake")"
i=0
while [ ! -f "$IDLE_CAP/received" ] && [ "$i" -lt 180 ]; do sleep 1; i=$((i + 1)); done
[ -f "$IDLE_CAP/received" ] || fail "the live worker did not run the await its wake named: $(pane | tail -30)"
wait_pane 'review-1' 120 || fail "the live worker never told the captain about the finding: $(pane | tail -30)"
[ ! -s "$ST/.wake-queue" ] || fail "firstmate was woken for an update the worker received"
printf '# idle-resume evidence (pane tail):\n'
pane | grep -v '^[[:space:]]*$' | tail -12 | sed 's/^/#   /'
printf '# claude version: %s\n' "$CLAUDE_VERSION"
pass "live claude: an idle captain-driven worker resumed on its wake, ran the await, and named the finding"

# --- a busy worker gets a later update mid-turn, once ------------------------
# The busy turn is a real 25-second tool call. A bare `sleep` is refused by some
# operators' own tool hooks, which would end the turn at once and prove nothing,
# so the wait runs inside python instead.
sleep 5
# The idle phase may leave the worker's question to the captain open as a
# multiple-choice dialog, which would swallow the next prompt; dismiss it.
if pane | tail -5 | grep -q 'Enter to select'; then tmux send-keys -t "$TGT" Escape; sleep 3; fi
tmux send-keys -t "$TGT" -l "Run exactly this with your Bash tool in the foreground: python3 -c 'import time; time.sleep(25)'. When it finishes, reply with the single token SLEPT-OK."
tmux send-keys -t "$TGT" Enter
wait_pane 'time.sleep\(25\)' 60 || fail "the live worker did not start the busy tool call"
BUSY_FROM=$(date +%s)
fake_hold "$ROOT/tests/fixtures/nm-stall/axi-status-ci-advanced.toon" "resolved [key=nm-run]: run $RUN passed"
ww hold "$TASK" "$HOLD_LINE" >/dev/null
BUSY_CAP=$HOLD_CAP
deferred=0
i=0
delivered_busy() { awk -F '\t' -v k="outcome:$RUN:passed" '$2 == "delivered" && $3 == k { f = 1 } END { exit !f }' "$ST/$TASK.worker-wake"; }
while ! delivered_busy && [ "$i" -lt 120 ]; do
  ww deliver "$TASK" >/dev/null
  delivered_busy || deferred=$((deferred + 1))
  sleep 1; i=$((i + 1))
done
delivered_busy || fail "the update for the busy worker was never delivered: $(cat "$ST/$TASK.worker-wake")"
TYPED_AT=$(awk -F '\t' -v k="outcome:$RUN:passed" '$2 == "sending" && $3 == k { print $1 }' "$ST/$TASK.worker-wake")
printf '# busy-worker evidence: tool call seen at %s, %s deliver passes deferred, line typed at %s\n' \
  "$BUSY_FROM" "$deferred" "$TYPED_AT"
[ $((TYPED_AT - BUSY_FROM)) -lt 20 ] || fail "the update waited for the busy turn instead of being typed mid-turn"
i=0
while [ ! -f "$BUSY_CAP/received" ] && [ "$i" -lt 180 ]; do sleep 1; i=$((i + 1)); done
[ -f "$BUSY_CAP/received" ] || fail "the busy worker never ran the await for its later update: $(pane | tail -30)"
[ "$(grep -c $'\tsending\t' "$ST/$TASK.worker-wake")" = 2 ] || fail "an update was typed more than once"
[ ! -s "$ST/.wake-queue" ] || fail "firstmate was woken for an update the busy worker received"

# From the session's own transcript: the busy turn still ran its tool call and
# replied SLEPT-OK, and the wake reached the model after that tool call began.
TRANSCRIPT=$(grep -l -F "$LAB/home" "$HOME"/.claude/projects/*/*.jsonl 2>/dev/null | head -1)
[ -n "$TRANSCRIPT" ] || fail "could not find the live worker's transcript"
python3 -I - "$TRANSCRIPT" <<'PYCHECK' || fail "the transcript does not show the busy turn completing with the update delivered during it"
import json, sys
order = []
for line in open(sys.argv[1]):
    try:
        e = json.loads(line)
    except ValueError:
        continue
    # A line submitted mid-turn is recorded as a queued_command attachment
    # (Claude Code 2.1.333), not as a user prompt.
    a = e.get("attachment") or {}
    if e.get("type") == "attachment" and a.get("type") == "queued_command" \
            and "reached passed" in str(a.get("prompt")) and "worker-wake" in str(a.get("prompt")):
        order.append("wake")
        continue
    m = e.get("message") or {}
    c = m.get("content")
    blocks = [{"type": "text", "text": c}] if isinstance(c, str) else (c or [])
    for b in blocks:
        text = b.get("text") or json.dumps(b.get("content", "")) + json.dumps(b.get("input", ""))
        if e.get("type") == "assistant" and b.get("type") == "tool_use" and "time.sleep(25)" in text:
            order.append("tool")
        elif e.get("type") == "assistant" and b.get("type") == "text" and "SLEPT-OK" in text:
            order.append("slept")
        elif e.get("type") == "user" and "reached passed" in text and "worker-wake" in text:
            order.append("wake")
print("# transcript order:", " -> ".join(order))
ok = all(k in order for k in ("tool", "slept", "wake")) and order.index("tool") < order.index("wake")
sys.exit(0 if ok else 1)
PYCHECK
pass "live claude: a busy captain-driven worker received the later update mid-turn, once, and still finished its own request"
