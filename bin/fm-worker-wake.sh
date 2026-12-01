#!/usr/bin/env bash
# fm-worker-wake.sh - the ONE owner of waking a captain-driven worker's own
# session when its validation run has something for the captain.
#
# WHY THIS EXISTS. While the captain drives a worker (docs/captain-driven.md),
# the watcher keeps that task's status lines with the captain, so the one line a
# detached no-mistakes hold appends when the run parks (bin/fm-nm-attach.sh)
# reaches nobody: the worker's turn ended when it attached, and firstmate is
# deliberately not told. Measured 2026-12-01 on eln-email-visibility, under a
# signed record: the hold returned `needs-decision [key=nm-run]: run
# 01M8RV7SJC9R8FJCB806G1XFN7 parked at review (awaiting_approval)` at 13:16:40,
# the watcher absorbed it, the worker sat idle at an empty prompt, and the
# captain learned of the review only by asking. A reviewer's live question had
# the opposite fault: bin/fm-nm-questions.sh woke FIRSTMATE for it, away from
# the window the captain was actually sitting in.
#
# WHAT IT DOES. The hold itself calls `now` the moment it appends its line
# (bin/fm-nm-attach.sh), so a parked gate is queued and, when the window can take
# it, typed within seconds rather than on the watcher's next scan. The watcher's
# captain-driven partition, the same place that suppresses firstmate's wake for
# the event, is the backstop and hands each pipeline event here too (`hold` for a
# hold's return, `question` for a reviewer question); the key makes the second
# observation a no-op. Each event becomes one durable entry in
# state/<id>.worker-wake, and `deliver`, run by the watcher every cycle, types ONE line into the worker's own recorded window and
# presses Enter, so an idle worker starts a turn, surfaces the update to the
# captain there, and waits for him. Firstmate is not woken for a delivered
# event. Nothing here decides anything about the run: the line only tells the
# worker which owner command prints the update.
#
# THE EVENTS, AND WHICH ARE NOT HERE.
#   gate      `needs-decision [key=nm-run]: run R parked at STEP (STATUS)`
#   elapsed   `paused [key=nm-run]: run R still ... ; reattach` - nothing is
#             attached any more, and only the worker can re-attach
#   outcome   `resolved [key=nm-run]: run R passed|checks-passed`
#   question  a new open question in the run's review conversation
# A hold's `blocked [key=nm-*]` (failed run, dead daemon, unreported hold) is
# NOT here: it keeps reaching firstmate through the watcher's blocker route
# (PR 143), and the daemon is firstmate's to manage. The worker's own
# `resolved [key=nm-run]: responded ...` line is its own act and wakes nobody.
#
# ONE ENTRY PER EVENT, NOT PER OBSERVATION. The key is what makes a duplicate
# observation (a re-scan after a restart, a re-printed question, a redundant
# re-attach that returns the same parked gate) a no-op while a changed one still
# wakes the worker:
#   gate      run, step, gate status, a checksum of the whole `gate:` block the
#             hold read (step, summary, every finding and its text), and how many
#             times the worker had responded before it. A re-park after a
#             respond is new even with identical findings; a re-attach is not.
#   elapsed   the exact line, because each one owes its own re-attach
#   outcome   run and outcome
#   question  run and question id
# `queue` refuses a key the ledger already holds in any state. An entry that is
# moot by the time it could be typed - a later nm-run line shows the run moved
# on, the worker already put that gate to the captain in its window, the
# pipeline replaced the run, or the reviewer no longer holds the question open -
# is dropped instead, so
# a backlog that built up while nothing was delivering never puts an answered
# decision to the captain again (entry_stale).
#
# WHO GETS IT IS DECIDED AT DELIVERY, NOT AT QUEUE TIME. `deliver` re-reads the
# same predicates the watcher does (bin/fm-ack-lib.sh):
#   captain paused, or a verified upstream wait   hold it, as the watcher does
#   captain still driving                          deliver to the window
#   captain no longer driving                      reroute to firstmate
# A reroute appends to the durable wake queue exactly the wake firstmate would
# have had (the status line as a `signal:`, the question as a `check:`), and
# prints it so the watcher wakes, so a change of control never loses the event.
#
# WHEN IT TYPES, and every check is about not landing on top of a person.
#   - the window is the one state/<id>.meta records, matched by its pinned
#     fm-<id> label, with an agent process alive in it;
#   - the pane is not in tmux copy mode (the captain scrolling back to read
#     findings), where typed text would run copy-mode commands;
#   - no attached client viewing that window pressed a key in the last
#     FM_WORKER_WAKE_QUIET_SECS (a person about to type);
#   - its input row reads empty through the shared composer classifier
#     (bin/fm-composer-lib.sh), so a half-typed message of the captain's is never
#     merged or submitted;
#   - the worker is not mid-turn (busy footer), UNLESS its recorded harness is
#     one whose composer queues a message submitted mid-turn and hands it to the
#     model at its next break without interrupting the turn. Only `claude` is,
#     verified live on Claude Code 2.1.333 (docs/captain-driven.md): the line is
#     accepted at once as `Queued`, and read between the turn's tool calls. Every
#     other harness keeps the mid-turn deferral until the same is proven for it;
#   - text is typed ONCE and only Enter is retried, through the same submit
#     primitive the away-mode injector uses (bin/fm-backend.sh).
# It never selects a window, switches a client, or touches a clipboard:
# `tmux send-keys -t` writes to the addressed pane and nothing else.
# Anything else defers to the next cycle; a window that is gone or holds no
# agent reroutes at once; and an entry that has waited FM_WORKER_WAKE_DEFER_MAX
# seconds reroutes with the reason, so a forgotten draft cannot hide it forever.
#
# NO DOUBLE DELIVERY. A `sending` line is written before the text is typed and
# `delivered` once the submit is confirmed. An entry found still `sending` was
# interrupted mid-delivery and may or may not have landed, so it is never typed
# again: it is rerouted to firstmate saying exactly that. An unconfirmed submit
# is treated the same way. A hold's own capture directory also gets a `woken`
# marker before the text is typed, and the line tells the worker to run
# `fm-nm-attach.sh <id> --await`, whose `received` claim already makes a hold
# put to the captain once; a hold an await has already received is recorded as
# delivered without typing anything.
#
# Usage:
#   fm-worker-wake.sh hold <task-id> <status-line>
#   fm-worker-wake.sh question <task-id> <run-id> <question-id> <firstmate-wake-payload>
#   fm-worker-wake.sh now <task-id> <status-line>
#   fm-worker-wake.sh deliver
#   fm-worker-wake.sh list <task-id>
#   fm-worker-wake.sh --help
# `hold` and `question` print `queued <key>`, `already <key>`, or nothing when
# the line is not a hold event. `deliver` prints one line per rerouted event,
# each already appended to the wake queue, and nothing otherwise. `list` prints
# the pending entries. `now` is the hold's own call: for a captain-driven task it
# queues the line as `hold` does and then tries to type that task's oldest
# pending entry once; anything it cannot type, including an event that would be
# handed to firstmate, is left pending for the watcher's `deliver`, because only
# the watcher's output wakes firstmate. It does nothing for any other task.
#
# Ledger: state/<id>.worker-wake, append-only, TAB separated, removed by
# teardown:
#   <epoch> queued <key> <wake-kind> <wake-key> <wake-payload> <capture|-> <line>
#   <epoch> deferred <key> <why>         not typed this pass, and why; written when the why changes
#   <epoch> sending <key>
#   <epoch> unsent <key> <why>          the send itself failed; nothing was typed
#   <epoch> delivered <key> <how>
#   <epoch> rerouted <key> <why>
#   <epoch> dropped <key> <why>          moot before it was typed (see entry_stale)
#
# Environment:
#   FM_WORKER_WAKE_QUIET_SECS   keystroke quiet window before typing (default 10)
#   FM_WORKER_WAKE_DEFER_MAX    seconds an entry may wait before it reroutes (default 900)
#   FM_WORKER_WAKE_RETRIES / FM_WORKER_WAKE_SLEEP / FM_WORKER_WAKE_SETTLE
#                               submit verification (default 3 / 0.5 / 0.3)
#   FM_TASK_TMP_OVERRIDE        the task temp root holding hold captures (tests)
#   FM_WORKER_WAKE_DB           no-mistakes state database read for a replaced run
#                               (default ~/.no-mistakes/state.sqlite, read-only)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

case "${1:-}" in
  -h|--help|'') usage; exit 0 ;;
esac

[ -d "$STATE" ] || { echo "error: no state directory at $STATE" >&2; exit 2; }

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-ack-lib.sh
. "$SCRIPT_DIR/fm-ack-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-tmux-lib.sh
. "$SCRIPT_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-nm-db-lib.sh
. "$SCRIPT_DIR/fm-nm-db-lib.sh"
NM_DB=${FM_WORKER_WAKE_DB:-$HOME/.no-mistakes/state.sqlite}

QUIET=${FM_WORKER_WAKE_QUIET_SECS:-10}
DEFER_MAX=${FM_WORKER_WAKE_DEFER_MAX:-900}
case "$QUIET" in ''|*[!0-9]*) QUIET=10 ;; esac
case "$DEFER_MAX" in ''|*[!0-9]*) DEFER_MAX=900 ;; esac
RETRIES=${FM_WORKER_WAKE_RETRIES:-3}
SEND_SLEEP=${FM_WORKER_WAKE_SLEEP:-0.5}
SETTLE=${FM_WORKER_WAKE_SETTLE:-0.3}
TAB=$'\t'
PREFIX='[firstmate worker-wake]'
ATTACH_CMD="FM_HOME='$FM_HOME' '$SCRIPT_DIR/fm-nm-attach.sh'"
QUESTIONS_CMD="FM_HOME='$FM_HOME' '$SCRIPT_DIR/fm-nm-questions.sh'"

id_valid() {
  case "$1" in ''|-*|*..*|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

ledger() { printf '%s/%s.worker-wake' "$STATE" "$1"; }
clean() { printf '%s' "$1" | LC_ALL=C tr '\t\r\n' '   '; }
checksum() { printf '%s' "$1" | cksum | cut -d' ' -f1; }

lock_path() { printf '%s/.worker-wake-%s.lock' "$STATE" "$1"; }

# --- queueing ----------------------------------------------------------------

# Append one entry unless the ledger already holds its key, under the task's
# lock so a concurrent `deliver` never reads half a line.
queue() {  # <id> <key> <wake-kind> <wake-key> <wake-payload> <capture> <text>
  local id=$1 key=$2 f lock rc=0
  f=$(ledger "$id")
  lock=$(lock_path "$id")
  fm_lock_acquire_wait "$lock"
  if [ -f "$f" ] && awk -F '\t' -v k="$key" '$3 == k { found = 1; exit } END { exit !found }' "$f"; then
    fm_lock_release "$lock"
    printf 'already %s\n' "$key"
    return 0
  fi
  printf '%s\tqueued\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$(clean "$key")" "$3" \
    "$(clean "$4")" "$(clean "$5")" "$(clean "${6:--}")" "$(clean "$7")" >> "$f" || rc=$?
  fm_lock_release "$lock"
  [ "$rc" = 0 ] || return "$rc"
  printf 'queued %s\n' "$key"
}

# The task temp root bin/fm-nm-attach.sh writes hold captures under, resolved
# the same way that owner resolves it and refused when it is a link or another
# user's, exactly as that owner refuses it.
task_tmp() {  # <id>
  local t=${FM_TASK_TMP_OVERRIDE:-/tmp/fm-$1}
  [ ! -L "$t" ] && [ -d "$t" ] && [ -O "$t" ] || return 1
  printf '%s' "$t"
}

# The capture directory of the hold that recorded exactly <line>. Each hold
# writes its classified line to its own result.line, so the match is exact.
capture_for_line() {  # <id> <line>
  local tmp r got
  tmp=$(task_tmp "$1") || return 1
  for r in "$tmp"/nm-attach-*/result.line; do
    [ -f "$r" ] || continue
    got=
    IFS= read -r got < "$r" 2>/dev/null || true
    [ "$got" = "$2" ] || continue
    printf '%s' "${r%/result.line}"
    return 0
  done
  return 1
}

# How many times the worker had answered a gate before <line> was written.
responds_before() {  # <status-file> <line>
  [ -f "$1" ] || { printf '0'; return 0; }
  STOP=$2 awk '
    $0 == ENVIRON["STOP"] { exit }
    { sub(/^\[t=[0-9]+\] /, "") }
    index($0, "resolved [key=nm-run]: responded") == 1 { n++ }
    END { printf "%d", n }
  ' "$1"
}

cmd_hold() {  # <id> <status-line>
  local id=$1 line=$2 body run step gstat value key text capture fp gate
  body=$(status_line_body "$line")
  capture=$(capture_for_line "$id" "$line" || true)
  if [[ $body =~ ^needs-decision\ \[key=nm-run\]:\ run\ ([^ ]+)\ parked\ at\ ([^ ]+)\ \(([^\)]*)\) ]]; then
    run=${BASH_REMATCH[1]}; step=${BASH_REMATCH[2]}; gstat=${BASH_REMATCH[3]}
    gate=
    [ -z "$capture" ] || gate=$(awk '/^gate:/ { on = 1; print; next } on && /^[^ ]/ { exit } on { print }' \
      "$capture/status.stdout" 2>/dev/null)
    fp=$(checksum "${gate:-$body}")
    key="gate:$run:$step:$gstat:$fp:$(responds_before "$STATE/$id.status" "$line")"
    text="$PREFIX Your no-mistakes run $run is parked at $step ($gstat) and will not move until it is answered. Run $ATTACH_CMD $id --await now: it prints the findings and where each one goes. Put the captain's decisions to him in this window and wait for his answer."
  elif [[ $body =~ ^paused\ \[key=nm-run\]:\ run\ ([^ ]+)\ still\ ([^ ]+)\ at\ ([^ ]+) ]]; then
    run=${BASH_REMATCH[1]}; value=${BASH_REMATCH[2]}; step=${BASH_REMATCH[3]}
    key="elapsed:$run:$(checksum "$line")"
    text="$PREFIX Your no-mistakes hold for run $run returned with the run still $value at $step, so nothing is attached to it now. Re-attach at once with $ATTACH_CMD $id from your worktree."
  elif [[ $body =~ ^resolved\ \[key=nm-run\]:\ run\ ([^ ]+)\ (passed|checks-passed)$ ]]; then
    run=${BASH_REMATCH[1]}; value=${BASH_REMATCH[2]}
    key="outcome:$run:$value"
    text="$PREFIX Your no-mistakes run $run reached $value. Run $ATTACH_CMD $id --await to read the result, tell the captain in this window, and carry on with your brief's steps for that outcome."
  else
    return 0
  fi
  queue "$id" "$key" signal "$id.status:worker-wake-$(checksum "$key")" "signal: $id | $line" "$capture" "$text"
}

cmd_question() {  # <id> <run> <qid> <payload>
  local id=$1 run=$2 qid=$3 payload=$4
  queue "$id" "question:$run:$qid" check "nm-questions:$id:$qid" "$payload" - \
    "$PREFIX The reviewer on your no-mistakes run $run asked question $qid and is waiting on the captain. Run $QUESTIONS_CMD list $id to read it with its options, put it to the captain in this window as that multiple choice, and once he chooses, answer it with $QUESTIONS_CMD answer $id --question $qid --answer \"<his choice>\" --by captain."
}

# --- delivery ----------------------------------------------------------------

# The pending entries, oldest first: key, state, queued epoch, wake kind, wake
# key, wake payload, capture, line.
pending_of() {  # <ledger>
  awk -F '\t' -v OFS='\t' '
    $2 == "queued" {
      if (!($3 in st)) { order[++n] = $3; st[$3] = "queued"; at[$3] = $1
        wk[$3] = $4; wkey[$3] = $5; wp[$3] = $6; cap[$3] = $7; tx[$3] = $8 }
      next
    }
    $2 == "sending" { if (st[$3] == "queued") st[$3] = "sending"; next }
    $2 == "unsent" { if (st[$3] == "sending") st[$3] = "queued"; next }
    $2 == "delivered" || $2 == "rerouted" || $2 == "dropped" { st[$3] = "done"; next }
    END {
      for (i = 1; i <= n; i++) {
        k = order[i]
        if (st[k] == "queued" || st[k] == "sending") print k, st[k], at[k], wk[k], wkey[k], wp[k], cap[k], tx[k]
      }
    }' "$1"
}

mark() {  # <id> <state> <key> [note]
  printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$2" "$3" "$(clean "${4:-}")" >> "$(ledger "$1")"
}

# Why an entry no longer needs telling to anyone, printed with exit 0, or exit 1
# when it still does. Checked before every typing, reroute and escalation, so a
# wake that waited is re-judged when it could finally go. A hold return is moot:
#   - once a later nm-run line in the status log shows the run moved on (another
#     return, or the worker's own respond), because that later line is its own
#     entry and the worker needs only the newest;
#   - for a gate, once the worker itself recorded after it that it put a decision
#     to the captain in this window (`needs-decision [key=...]: asked the captain
#     in this window`), because the review is already in front of him;
#   - once the pipeline's own database shows a newer run on the task's branch, or,
#     for a gate or an elapsed wait, shows the run itself ended, since a replaced
#     or ended run writes no status line of its own here.
# Measured 2026-12-01 on eln-attachments-as-file-objects-store-ea-72: run
# 01M8SGM5A5PYGYNFR9734GCK12 parked at 19:32:46, the worker asked the captain at
# 19:33:05, he answered at 19:38:32, run 01M8SJ8487WSRZ2WN89TBNZ4FY replaced it
# at 19:45:31, and the wake was still typed at 19:46:48.
# A question is moot once the reviewer's own conversation for that same run no
# longer holds it open. When a fact cannot be read (no database, no sqlite3),
# the entry is still delivered, because asking twice beats not asking.
entry_stale() {  # <id> <key> <wake-payload>
  local id=$1 key=$2 wp=$3 line run qid out kind newest st
  case "$key" in
    gate:*|elapsed:*|outcome:*)
      line=${wp#"signal: $id | "}
      kind=${key%%:*}
      run=${key#*:}; run=${run%%:*}
      if [ -f "$STATE/$id.status" ]; then
        out=$(STOP=$line GATE=$kind awk '
          found { b = $0; sub(/^\[t=[0-9]+\] /, "", b)
            if (b ~ /^(needs-decision|paused|resolved|blocked) \[key=nm-run\]:/) { print "moved"; exit }
            if (ENVIRON["GATE"] == "gate" && b ~ /^needs-decision \[key=[^]]+\]: asked the captain in this window/) { print "asked"; exit }
            next }
          $0 == ENVIRON["STOP"] { found = 1 }' "$STATE/$id.status")
        case "$out" in
          moved) printf 'a later line in the status log moved the run on'; return 0 ;;
          asked) printf 'the worker already put this review to the captain in its window'; return 0 ;;
        esac
      fi
      newest=$(fm_nm_db_run_for_branch "$NM_DB" "fm/$id" 2>/dev/null) || return 1
      if [ "$newest" != "$run" ]; then
        printf 'the pipeline replaced run %s with run %s' "$run" "$newest"
        return 0
      fi
      [ "$kind" != outcome ] || return 1
      st=$(sqlite3 "file:$NM_DB?mode=ro" "SELECT status FROM runs WHERE id = '$(fm_nm_db_lit "$run")';" 2>/dev/null) || return 1
      case "$st" in
        cancelled|failed|completed) printf 'the pipeline records run %s as %s' "$run" "$st"; return 0 ;;
      esac
      return 1
      ;;
    question:*)
      run=${key#question:}; qid=${run#*:}; run=${run%%:*}
      out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-nm-questions.sh" list "$id" 2>/dev/null) || return 1
      case $'\n'"$out"$'\n' in
        *$'\n'"run: $run"$'\n'*) ;;
        *) return 1 ;;
      esac
      case $'\n'"$out"$'\n' in
        *$'\n'"question: $qid"$'\n'*) return 1 ;;
      esac
      printf 'the reviewer no longer holds that question open'
      ;;
    *) return 1 ;;
  esac
}

# Hand the event to firstmate as the wake it would have had, then close the
# entry. Queue first, ledger second: a crash between them repeats the same
# (kind, key) record, which the drain collapses, and never loses it.
reroute() {  # <id> <key> <wake-kind> <wake-key> <wake-payload> <why>
  local payload="$5 (not delivered to the worker's own window: $6)"
  fm_wake_append "$3" "$4" "$payload" || return 1
  mark "$1" rerouted "$2" "$6"
  printf '%s\n' "$payload"
}

# Where an event for <id> goes now: deliver, hold, or reroute. The precedence
# is the watcher's (triage_suspended_signals): an explicit pause or upstream wait
# outranks captain control.
route_now() {  # <id>
  if fm_captain_paused "$STATE" "$1" || fm_upstream_waiting "$STATE" "$1"; then
    printf 'hold'
  elif fm_captain_driven "$STATE" "$1"; then
    printf 'deliver'
  else
    printf 'reroute'
  fi
}

# Whether the worker's own window can take a line right now. 0 ready, 1 defer,
# 2 unreachable; EP_WHY says why in plain words, and EP_BACKEND, EP_TARGET and
# EP_LABEL name the endpoint.
EP_WHY=; EP_BACKEND=; EP_TARGET=; EP_LABEL=
endpoint_ready() {  # <id>
  local meta="$STATE/$1.meta" alive mode tail harness
  EP_WHY=; EP_BACKEND=; EP_TARGET=; EP_LABEL=
  [ -f "$meta" ] || { EP_WHY="the task has no record"; return 2; }
  EP_BACKEND=$(fm_backend_of_meta "$meta")
  EP_TARGET=$(fm_backend_target_of_meta "$meta")
  EP_LABEL=$(fm_backend_expected_label_of_meta "$meta" "$1")
  [ -n "$EP_TARGET" ] || { EP_WHY="the task records no window"; return 2; }
  # zellij reads no input box at all (fm_backend_composer_state), so an empty
  # prompt can never be confirmed there and waiting out the bound would only
  # delay the update.
  [ "$EP_BACKEND" != zellij ] || { EP_WHY="its runtime cannot show whether the input box is empty"; return 2; }
  # Without the pinned fm-<id> label a tmux name can prefix-resolve to another
  # task's window once this one is gone, and typing there would wake the wrong
  # session (fm_backend_expected_label_of_meta).
  [ -n "$EP_LABEL" ] || { EP_WHY="its window name is not pinned to the task, so it cannot be told apart from another"; return 2; }
  fm_backend_target_exists "$EP_BACKEND" "$EP_TARGET" "$EP_LABEL" \
    || { EP_WHY="its window is gone"; return 2; }
  alive=$(fm_backend_agent_alive "$EP_BACKEND" "$EP_TARGET" "$EP_LABEL")
  [ "$alive" != dead ] || { EP_WHY="no agent is running in its window"; return 2; }
  if [ "$EP_BACKEND" = tmux ]; then
    mode=$(tmux display-message -p -t "$EP_TARGET" '#{pane_in_mode}' 2>/dev/null) || mode=
    [ "$mode" = 0 ] || { EP_WHY="its window is scrolled back in copy mode"; return 1; }
  fi
  if fm_captain_window_idle "$STATE" "$1" && [ "$FM_CAPTAIN_WINDOW_IDLE" -lt "$QUIET" ]; then
    EP_WHY="the captain pressed a key in its window ${FM_CAPTAIN_WINDOW_IDLE}s ago"
    return 1
  fi
  # A claude composer queues a mid-turn message for the model's next break (the
  # header), so being mid-turn is no reason to wait there; the empty-composer
  # check below still guards the captain's draft. Every other harness waits.
  harness=$(fm_meta_get "$meta" harness)
  if [ "$harness" != claude ]; then
    if [ "$(fm_backend_busy_state "$EP_BACKEND" "$EP_TARGET" 2>/dev/null)" = busy ]; then
      EP_WHY="the worker is mid-turn"
      return 1
    fi
    tail=$(fm_backend_capture "$EP_BACKEND" "$EP_TARGET" 40 "$EP_LABEL" 2>/dev/null) \
      || { EP_WHY="its window could not be read"; return 1; }
    if printf '%s' "$tail" | grep -v '^[[:space:]]*$' | tail -6 \
        | grep -qiE "${FM_BUSY_REGEX:-$FM_TMUX_BUSY_REGEX_DEFAULT}"; then
      EP_WHY="the worker is mid-turn"
      return 1
    fi
  fi
  case "$(fm_backend_composer_state "$EP_BACKEND" "$EP_TARGET" 2>/dev/null)" in
    empty) return 0 ;;
    pending) EP_WHY="its input box holds text nobody has sent"; return 1 ;;
    *) EP_WHY="its input box could not be read as an empty agent prompt"; return 1 ;;
  esac
}

# Record why an entry was not typed this pass, once per distinct reason: a pass
# runs every watcher cycle, so an unchanged reason is not repeated, and digits
# are ignored so a keystroke age ticking up is the same reason.
note_defer() {  # <id> <key> <why>
  local f last
  f=$(ledger "$1")
  last=$(awk -F '\t' -v k="$2" '$2 == "deferred" && $3 == k { w = $4 } END { print w }' "$f" 2>/dev/null)
  [ "$(printf '%s' "$last" | tr -d 0-9)" != "$(clean "$3" | tr -d 0-9)" ] || return 0
  mark "$1" deferred "$2" "$3"
}

# Give an entry back to firstmate, unless this is the hold's own `now` pass,
# which only types: it returns 10 there so the caller stops and leaves the entry
# for the watcher, whose printed output is what wakes firstmate.
handback() {  # <reroute args...>
  [ "${ONLY_TYPE:-0}" != 1 ] || return 10
  reroute "$@"
}

# Deliver, defer, hold or reroute this task's oldest pending entries. At most
# one line is typed per task per call: the worker is busy with it afterwards,
# and holding later entries behind an earlier one keeps them in order.
deliver_task() {  # <id>
  local id=$1 f lock key st at wk wkey wp cap text route now verdict stale_why rc=0
  f=$(ledger "$id")
  lock=$(lock_path "$id")
  fm_lock_try_acquire "$lock" || return 0
  now=$(date +%s)
  while IFS=$TAB read -r key st at wk wkey wp cap text; do
    [ -n "$key" ] || continue
    if [ "$st" = sending ]; then
      handback "$id" "$key" "$wk" "$wkey" "$wp" "an earlier attempt to type it was interrupted before its submit was confirmed, so it may or may not be on screen; it is not typed again" || { [ $? = 10 ] && break; rc=1; }
      continue
    fi
    if stale_why=$(entry_stale "$id" "$key" "$wp"); then
      mark "$id" dropped "$key" "$stale_why"
      continue
    fi
    route=$(route_now "$id")
    [ "$route" != hold ] || break
    if [ "$route" = reroute ]; then
      handback "$id" "$key" "$wk" "$wkey" "$wp" "the captain is no longer driving this worker" || { [ $? = 10 ] && break; rc=1; }
      continue
    fi
    if [ "$cap" != - ] && [ -f "$cap/received" ]; then
      mark "$id" delivered "$key" "the worker's own await already received this hold"
      continue
    fi
    endpoint_ready "$id"
    case $? in
      2) handback "$id" "$key" "$wk" "$wkey" "$wp" "$EP_WHY; the captain is driving it, so tell him in chat" || { [ $? = 10 ] && break; rc=1; }
         continue ;;
      1) note_defer "$id" "$key" "$EP_WHY"
         if [ $((now - at)) -ge "$DEFER_MAX" ]; then
           handback "$id" "$key" "$wk" "$wkey" "$wp" "it waited $(( (now - at) / 60 ))m because $EP_WHY; the captain is driving it, so tell him in chat" || { [ $? = 10 ] && break; rc=1; }
           continue
         fi
         break ;;
    esac
    [ "$cap" = - ] || printf '%s\n' "$key" > "$cap/woken" 2>/dev/null || true
    mark "$id" sending "$key"
    verdict=$(fm_backend_send_text_submit "$EP_BACKEND" "$EP_TARGET" "$text" "$RETRIES" "$SEND_SLEEP" "$SETTLE" "$EP_LABEL" 2>/dev/null)
    case "$verdict" in
      empty) mark "$id" delivered "$key" "typed into $EP_TARGET" ;;
      send-failed) mark "$id" unsent "$key" "the window refused the text" ;;
      *) handback "$id" "$key" "$wk" "$wkey" "$wp" "it was typed into the window but the submit was not confirmed (${verdict:-no verdict}); it is not typed again" || { [ $? = 10 ] && break; rc=1; } ;;
    esac
    break
  done < <(pending_of "$f")
  fm_lock_release "$lock"
  return "$rc"
}

cmd_deliver() {
  local f id rc=0
  for f in "$STATE"/*.worker-wake; do
    [ -f "$f" ] || continue
    id=${f##*/}; id=${id%.worker-wake}
    id_valid "$id" || continue
    deliver_task "$id" || rc=1
  done
  return "$rc"
}

ACTION=$1
shift
case "$ACTION" in
  hold)
    if [ "$#" != 2 ] || ! id_valid "$1"; then echo "usage: fm-worker-wake.sh hold <task-id> <status-line>" >&2; exit 2; fi
    cmd_hold "$1" "$2" ;;
  question)
    if [ "$#" != 4 ] || ! id_valid "$1"; then echo "usage: fm-worker-wake.sh question <task-id> <run-id> <question-id> <payload>" >&2; exit 2; fi
    cmd_question "$@" ;;
  now)
    if [ "$#" != 2 ] || ! id_valid "$1"; then echo "usage: fm-worker-wake.sh now <task-id> <status-line>" >&2; exit 2; fi
    fm_captain_driven "$STATE" "$1" || exit 0
    cmd_hold "$1" "$2" || exit 1
    [ ! -f "$(ledger "$1")" ] || ONLY_TYPE=1 deliver_task "$1" ;;
  deliver)
    [ "$#" = 0 ] || { echo "usage: fm-worker-wake.sh deliver" >&2; exit 2; }
    cmd_deliver ;;
  list)
    if [ "$#" != 1 ] || ! id_valid "$1"; then echo "usage: fm-worker-wake.sh list <task-id>" >&2; exit 2; fi
    [ ! -f "$(ledger "$1")" ] || pending_of "$(ledger "$1")" ;;
  *) usage >&2; exit 2 ;;
esac
