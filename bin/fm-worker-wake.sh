#!/usr/bin/env bash
# fm-worker-wake.sh - the ONE owner of a captain-driven worker's run notifying
# that worker's own session when the run has something for the captain.
#
# WHY THIS EXISTS. While the captain drives a worker (docs/captain-driven.md),
# the status line a detached no-mistakes hold appends when the run parks
# (bin/fm-nm-attach.sh) reaches nobody: the worker's turn ended when it attached,
# and firstmate is deliberately not told. Measured 2026-12-01 on
# eln-email-visibility, under a signed record: the hold returned `needs-decision
# [key=nm-run]: run 01M8RV7SJC9R8FJCB806G1XFN7 parked at review
# (awaiting_approval)` at 13:16:40, the worker sat idle at an empty prompt, and
# the captain learned of the review only by asking.
#
# THE WORKER'S OWN RUN SENDS IT; NOTHING ELSE DOES. The captain's ruling,
# 2026-12-01: "Captain-driven agents notify themselves ... Watcher doesn't do it.
# You don't do it because they're captain-driven." So the only caller is the
# worker's own detached hold (bin/fm-nm-attach.sh), scoped to its own task:
#   - while attached, it runs `own <id> --once` every FM_WORKER_WAKE_RETRY_SECS,
#     which reads that task's own run for new reviewer questions
#     (bin/fm-nm-questions.sh surface --task) and types any pending entry;
#   - when the hold returns, it runs `own <id> --line <its status line>`, which
#     queues that return and keeps trying until every pending entry is typed,
#     moot, or no longer the worker's to receive.
# The fleet watcher never queues, types, retries or hands back any of it, and
# firstmate is not woken for a delivered event. Nothing here decides anything
# about the run: the line only tells the worker which owner command prints the
# update. An earlier design (PR 146) had the watcher hand events over and type
# them; that was 2 min 6 s late on 2026-12-01 (tem-integration) and is gone. A
# ledger entry that old design left pending is delivered or dropped by the
# worker's next own pass, never by the watcher.
#
# THE EVENTS, AND WHICH ARE NOT HERE.
#   gate      `needs-decision [key=nm-run]: run R parked at STEP (STATUS)`
#   elapsed   `paused [key=nm-run]: run R still ... ; reattach` - nothing is
#             attached any more, and only the worker can re-attach
#   outcome   `resolved [key=nm-run]: run R passed|checks-passed`
#   stopped   `needs-decision [key=nm-run]: run R stopped ... (OUTCOME)` for
#             BASE_MERGE_CONFLICT and OLD_MAIN_TESTS_ONLY, the worker's own
#   pr-text   `needs-decision [key=nm-pr-text]: run R asks for the PR text ...`,
#             written while the hold stays attached (bin/fm-nm-attach.sh)
#   question  a new open question in the run's review conversation
# A hold's `blocked [key=nm-*]` (failed run, dead daemon, unreported hold) is
# NOT here: it reaches firstmate through the watcher's blocker route (PR 143),
# which is the worker asking for help rather than routine monitoring, and the
# daemon is firstmate's to manage. The worker's own `resolved [key=nm-run]:
# responded ...` line is its own act and wakes nobody.
#
# ONE ENTRY PER EVENT, NOT PER OBSERVATION. The key is what makes a duplicate
# observation (a re-printed question, a redundant re-attach that returns the
# same parked gate) a no-op while a changed one still wakes the worker:
#   gate      run, step, gate status, a checksum of the whole `gate:` block the
#             hold read (step, summary, every finding and its text), and how many
#             times the worker had responded before it. A re-park after a
#             respond is new even with identical findings; a re-attach is not.
#   elapsed   the exact line, because each one owes its own re-attach
#   outcome   run and outcome
#   stopped   run and outcome
#   pr-text   run and the exact line
#   question  run and question id
# `queue` refuses a key the ledger already holds in any state. An entry that is
# moot by the time it could be typed - a later nm-run line shows the run moved
# on, the worker already put that gate to the captain in its window, the
# pipeline replaced the run, or the reviewer no longer holds the question open -
# is dropped instead, so a wake that waited never puts an answered decision to
# the captain again (entry_stale).
#
# WHO GETS IT IS DECIDED AT EVERY PASS, NOT AT QUEUE TIME (bin/fm-ack-lib.sh):
#   captain paused, or a verified upstream wait   hold it and keep trying
#   captain still driving                          deliver to the window
#   captain no longer driving                      hand it to firstmate, once
# A hand-back appends to the durable wake queue exactly the wake firstmate would
# have had (the status line as a `signal:`, the question as a `check:`): the
# task is firstmate's again, so a queued message never lands in a window whose
# control changed. Nothing is handed back while the captain is driving.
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
# Anything else defers to the next pass, with the reason recorded. A window that
# is gone or holds no agent has nothing to type into, so its entries are dropped
# with that reason rather than handed to anyone.
#
# NO DOUBLE DELIVERY. A `sending` line is written before the text is typed and
# `delivered` once the submit is confirmed. An entry found still `sending` was
# interrupted mid-delivery and may or may not have landed, so it is never typed
# again; an unconfirmed submit is treated the same way. A hold's own capture
# directory also gets a `woken` marker before the text is typed, and the line
# tells the worker to run `fm-nm-attach.sh <id> --await`, whose `received` claim
# already makes a hold put to the captain once; a hold an await has already
# received is recorded as delivered without typing anything.
#
# Usage:
#   fm-worker-wake.sh own <task-id> [--line <status-line>] [--once]
#   fm-worker-wake.sh hold <task-id> <status-line>
#   fm-worker-wake.sh question <task-id> <run-id> <question-id> <firstmate-wake-payload>
#   fm-worker-wake.sh deliver <task-id>
#   fm-worker-wake.sh list <task-id>
#   fm-worker-wake.sh --help
# `own` does nothing unless the captain drives the task. It queues --line as
# `hold` does, surfaces the task's new reviewer questions, and runs `deliver`;
# without --once it repeats every FM_WORKER_WAKE_RETRY_SECS until nothing is
# pending, the task is firstmate's again, or FM_WORKER_WAKE_OWN_MAX seconds pass,
# when each remaining entry is recorded `expired`. `hold` and `question` print
# `queued <key>`, `already <key>`, or nothing when the line is not a hold event.
# `deliver` runs one pass for one task and prints each event it handed back to
# firstmate, already in the wake queue. `list` prints the pending entries.
#
# Ledger: state/<id>.worker-wake, append-only, TAB separated, removed by
# teardown:
#   <epoch> queued <key> <wake-kind> <wake-key> <wake-payload> <capture|-> <line>
#   <epoch> deferred <key> <why>         not typed this pass, and why; written when the why changes
#   <epoch> sending <key>
#   <epoch> unsent <key> <why>          the send itself failed; nothing was typed
#   <epoch> delivered <key> <how>
#   <epoch> rerouted <key> <why>         handed to firstmate: the captain stopped driving
#   <epoch> dropped <key> <why>          moot, undeliverable, or possibly already on screen
#   <epoch> expired <key> <why>          the own loop's bound ran out with it still deferred
#
# Environment:
#   FM_WORKER_WAKE_QUIET_SECS   keystroke quiet window before typing (default 10)
#   FM_WORKER_WAKE_RETRY_SECS   seconds between own passes (default 3)
#   FM_WORKER_WAKE_OWN_MAX      seconds one own loop keeps trying (default 86400)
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
RETRY_SECS=${FM_WORKER_WAKE_RETRY_SECS:-3}
OWN_MAX=${FM_WORKER_WAKE_OWN_MAX:-86400}
case "$QUIET" in ''|*[!0-9]*) QUIET=10 ;; esac
case "$RETRY_SECS" in ''|*[!0-9.]*) RETRY_SECS=3 ;; esac
case "$OWN_MAX" in ''|*[!0-9]*) OWN_MAX=86400 ;; esac
RETRIES=${FM_WORKER_WAKE_RETRIES:-3}
SEND_SLEEP=${FM_WORKER_WAKE_SLEEP:-0.5}
SETTLE=${FM_WORKER_WAKE_SETTLE:-0.3}
TAB=$'\t'
PREFIX='[crewmate watcher-wake]'
ATTACH_CMD="FM_HOME='$FM_HOME' '$SCRIPT_DIR/fm-nm-attach.sh'"
QUESTIONS_CMD="FM_HOME='$FM_HOME' '$SCRIPT_DIR/fm-nm-questions.sh'"
PR_TEXT_CMD="FM_HOME='$FM_HOME' '$SCRIPT_DIR/fm-nm-pr-text.sh'"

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
  elif [[ $body =~ ^needs-decision\ \[key=nm-run\]:\ run\ ([^ ]+)\ stopped\ .*\((BASE_MERGE_CONFLICT|OLD_MAIN_TESTS_ONLY)\) ]]; then
    run=${BASH_REMATCH[1]}; value=${BASH_REMATCH[2]}
    key="stopped:$run:$value"
    text="$PREFIX Your no-mistakes run $run stopped with $value, which is yours to settle. Run $ATTACH_CMD $id --await now: it prints the run's own protocol and what to do."
  elif [[ $body =~ ^needs-decision\ \[key=nm-pr-text\]:\ run\ ([^ ]+)\ asks\ for\ the\ PR\ text ]]; then
    run=${BASH_REMATCH[1]}
    key="prtext:$run:$(checksum "$line")"
    text="$PREFIX Your no-mistakes run $run asks you for the PR title and description while Document runs, and your hold is still attached. Run $PR_TEXT_CMD $id --show to read the request, then send them from your worktree with $PR_TEXT_CMD $id --title \"<title>\" --body-file <file>. Do not re-attach."
  elif [[ $body =~ ^resolved\ \[key=nm-run\]:\ run\ ([^ ]+)\ (passed|checks-passed)(\;.*)?$ ]]; then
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
    gate:*|elapsed:*|outcome:*|stopped:*)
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
      # A stopped run is failed in the pipeline's own record by design: its
      # last step is the worker's, so that record does not make it moot.
      case "$kind" in outcome|stopped) return 1 ;; esac
      st=$(sqlite3 "file:$NM_DB?mode=ro" "SELECT status FROM runs WHERE id = '$(fm_nm_db_lit "$run")';" 2>/dev/null) || return 1
      case "$st" in
        cancelled|failed|completed) printf 'the pipeline records run %s as %s' "$run" "$st"; return 0 ;;
      esac
      return 1
      ;;
    prtext:*)
      # Moot once the text was accepted or the hold returned: either line
      # follows the request in the status log.
      line=${wp#"signal: $id | "}
      [ -f "$STATE/$id.status" ] || return 1
      STOP=$line awk '
        found { b = $0; sub(/^\[t=[0-9]+\] /, "", b)
          if (b ~ /^resolved \[key=nm-pr-text\]:/ || b ~ /^(needs-decision|paused|resolved|blocked) \[key=nm-run\]:/) { ok = 1; exit } next }
        $0 == ENVIRON["STOP"] { found = 1 }
        END { exit !ok }' "$STATE/$id.status" || return 1
      printf 'the PR text was sent or the hold has returned since'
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

# The endpoint's input row as it reads now, for a record that has to say what
# the classifier saw. tmux only: the other backends' readers are their own.
input_row() {
  local y
  [ "$EP_BACKEND" = tmux ] || { printf 'not read on %s' "$EP_BACKEND"; return 0; }
  y=$(tmux display-message -p -t "$EP_TARGET" '#{cursor_y}' 2>/dev/null) || { printf 'unreadable'; return 0; }
  tmux capture-pane -p -t "$EP_TARGET" -S "$y" -E "$y" 2>/dev/null | cut -c1-160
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

# One delivery pass for one task: type its oldest deliverable entry, drop the
# moot ones, defer behind a person, and hand everything to firstmate only once
# the captain has stopped driving. At most one line is typed per pass: the
# worker is busy with it afterwards, and holding later entries behind an
# earlier one keeps them in order.
deliver_task() {  # <id>
  local id=$1 f lock key st _at wk wkey wp cap text route verdict stale_why rc=0
  f=$(ledger "$id")
  [ -f "$f" ] || return 0
  lock=$(lock_path "$id")
  fm_lock_try_acquire "$lock" || return 0
  while IFS=$TAB read -r key st _at wk wkey wp cap text; do
    [ -n "$key" ] || continue
    if [ "$st" = sending ]; then
      mark "$id" dropped "$key" "an earlier attempt to type it was interrupted before its submit was confirmed, so it may already be on screen; it is not typed again"
      continue
    fi
    if stale_why=$(entry_stale "$id" "$key" "$wp"); then
      mark "$id" dropped "$key" "$stale_why"
      continue
    fi
    route=$(route_now "$id")
    [ "$route" != hold ] || break
    if [ "$route" = reroute ]; then
      reroute "$id" "$key" "$wk" "$wkey" "$wp" "the captain is no longer driving this worker" || rc=1
      continue
    fi
    if [ "$cap" != - ] && [ -f "$cap/received" ]; then
      mark "$id" delivered "$key" "the worker's own await already received this hold"
      continue
    fi
    endpoint_ready "$id"
    case $? in
      2) mark "$id" dropped "$key" "$EP_WHY, so there is nothing to type it into"
         continue ;;
      1) note_defer "$id" "$key" "$EP_WHY"
         break ;;
    esac
    [ "$cap" = - ] || printf '%s\n' "$key" > "$cap/woken" 2>/dev/null || true
    mark "$id" sending "$key"
    verdict=$(fm_backend_send_text_submit "$EP_BACKEND" "$EP_TARGET" "$text" "$RETRIES" "$SEND_SLEEP" "$SETTLE" "$EP_LABEL" 2>/dev/null)
    case "$verdict" in
      empty) mark "$id" delivered "$key" "typed into $EP_TARGET" ;;
      send-failed) mark "$id" unsent "$key" "the window refused the text" ;;
      *) mark "$id" dropped "$key" "it was typed into the window but the submit was not confirmed (${verdict:-no verdict}; its input row read: $(input_row)); it is not typed again" ;;
    esac
    break
  done < <(pending_of "$f")
  fm_lock_release "$lock"
  return "$rc"
}

pending_count() {  # <id>
  local f
  f=$(ledger "$1")
  [ -f "$f" ] || { printf '0'; return 0; }
  pending_of "$f" | grep -c . || true
}

# The worker's own run, notifying its own session (the header). Questions are
# read from this task's own run only, through their one owner.
cmd_own() {  # <id> <line|""> <once:0|1>
  local id=$1 line=$2 once=$3 started
  [ "$(route_now "$id")" != reroute ] || { [ ! -f "$(ledger "$id")" ] || deliver_task "$id"; return 0; }
  if [ -n "$line" ] && fm_captain_driven "$STATE" "$id"; then
    cmd_hold "$id" "$line" >/dev/null || return 1
  fi
  started=$(date +%s)
  while :; do
    # A queued return is typed first, then the run is read for new questions,
    # which the same pass then types if the return left the window free.
    [ -z "$line" ] || deliver_task "$id" || true
    [ "$(route_now "$id")" != deliver ] || FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
      "$SCRIPT_DIR/fm-nm-questions.sh" surface --task "$id" >/dev/null 2>&1 || true
    deliver_task "$id" || true
    [ "$once" = 0 ] || return 0
    [ "$(pending_count "$id")" != 0 ] || return 0
    [ "$(route_now "$id")" != reroute ] || { deliver_task "$id" || true; return 0; }
    if [ $(( $(date +%s) - started )) -ge "$OWN_MAX" ]; then
      pending_of "$(ledger "$id")" | while IFS=$TAB read -r key _; do
        [ -z "$key" ] || mark "$id" expired "$key" "still deferred after ${OWN_MAX}s"
      done
      return 0
    fi
    sleep "$RETRY_SECS"
  done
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
  own)
    if [ "$#" -lt 1 ] || ! id_valid "$1"; then echo "usage: fm-worker-wake.sh own <task-id> [--line <status-line>] [--once]" >&2; exit 2; fi
    own_id=$1; own_line=; own_once=0
    shift
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --line) [ "$#" -ge 2 ] || { echo "usage: --line needs a status line" >&2; exit 2; }; own_line=$2; shift 2 ;;
        --once) own_once=1; shift ;;
        *) echo "usage: fm-worker-wake.sh own <task-id> [--line <status-line>] [--once]" >&2; exit 2 ;;
      esac
    done
    if fm_captain_driven "$STATE" "$own_id" || [ -f "$(ledger "$own_id")" ]; then
      cmd_own "$own_id" "$own_line" "$own_once"
    fi ;;
  deliver)
    if [ "$#" != 1 ] || ! id_valid "$1"; then echo "usage: fm-worker-wake.sh deliver <task-id>" >&2; exit 2; fi
    deliver_task "$1" ;;
  list)
    if [ "$#" != 1 ] || ! id_valid "$1"; then echo "usage: fm-worker-wake.sh list <task-id>" >&2; exit 2; fi
    [ ! -f "$(ledger "$1")" ] || pending_of "$(ledger "$1")" ;;
  *) usage >&2; exit 2 ;;
esac
