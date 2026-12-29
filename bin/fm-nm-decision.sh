#!/usr/bin/env bash
# Durable record of the decisions a worker submits at no-mistakes gates, and the
# path by which each one becomes part of the goal the pipeline scores against.
#
# THIS SCRIPT IS THE ONE OWNER of that record. It lives at
# data/<task-id>/decisions.md, alongside the task's brief and report, so it
# survives worktree teardown exactly as they do and is readable by firstmate.
#
# WHY IT EXISTS. Upstream no-mistakes issue #591 (kunchenguid/no-mistakes, open,
# filed 2026-07-26 by a third party against v1.40.0) documents this sequence: an
# operator answered three ask-user findings through the supported
# `--action fix` path WITH guidance in --instructions and no --yes; the gate
# recorded them resolved and applied them; a LATER step's auto-fix in the same
# run reverted all three and added a contract test pinning one reversal in place;
# the pipeline's final review step then passed with 0 findings and reported the
# PR ready. The reporter's diagnosis, which firstmate takes as the design fact:
# decisions recorded at a gate are treated as input to the step that raised them,
# not as constraints on later steps, and the final review evaluates against
# --intent, which was written before any decision existed and therefore always
# describes the pre-decision state.
#
# THE DECISIONS ARE THEIR OWN INPUT, NOT PART OF THE INTENT (captain's design,
# 2026-12-26). The original fix wrote each decision into the brief's `# Task`
# section, so `--intent` described the decided goal. It also changed `--intent`
# on every decision, and the pipeline starts over on the whole branch whenever
# the intent changes: 16 of 17 refused resumes measured on 2026-12-15 differed
# only in those decision lines. So the task text and the decisions now travel
# separately. `--intent` is the task text alone (bin/fm-nm-intent.sh), and this
# record is the only place decisions live. bin/fm-nm-attach.sh hands the whole
# record to every run as `axi run --decisions`, through `export` below, so the
# reviewer is told each decision and that decisions override the task text, and
# a run whose only change is a new decision can resume instead of starting over.
# The crewmate sees the same record through the hooks bin/fm-decisions-inject.sh
# serves. A fresh run after every `change` decision is still what proves the
# branch and the decided goal agree (`rerun-check`); it is now a cheap resumed
# run, not a full re-review.
#
# ONE WRITER COMMAND, WHOEVER RECEIVES THE DECISION. Firstmate records the
# decisions and redirections it relays; a captain-driven crewmate records what
# the captain tells it in its window; bin/fm-nm-questions.sh records each answer
# to a reviewer question; and bin/fm-nm-attach.sh, on every return of a run,
# imports what the pipeline's Intent step found in the conversation (`import`).
# Every write takes a lock where flock(1) exists, so two of them at once cannot
# lose either decision.
#
# Usage:
#   fm-nm-decision.sh record <task-id> --key <key> --requires <text> [--finding <id>] [--source <source>] [--step <step>] [--outcome change|no-change] [--fixed "<finding ids>"]
#   fm-nm-decision.sh export <task-id>
#   fm-nm-decision.sh import <task-id>
#   fm-nm-decision.sh sync <task-id>
#   fm-nm-decision.sh withdraw <task-id> --key <key> --requires <why>
#   fm-nm-decision.sh rerun-check <task-id>
#   fm-nm-decision.sh list <task-id>
#   fm-nm-decision.sh path <task-id>
#   fm-nm-decision.sh verify <task-id> --finding <id> --evidence <text>      (optional diagnostic)
#   fm-nm-decision.sh reverted <task-id> --finding <id> --evidence <text>    (optional diagnostic)
#   fm-nm-decision.sh check <task-id>                                        (optional diagnostic)
#
#   record       records one decision, as one block of data/<task-id>/decisions.md.
#                Run it at the moment the decision is made or relayed, not later
#                from memory. Re-recording the same key (or the same finding)
#                replaces that decision's block rather than duplicating it, so a
#                revised decision leaves one current statement of itself.
#                `--requires` is what the decision requires, in concrete checkable
#                terms; use the captain's own words wherever he gave them.
#                `--finding` defaults to the key, for a decision no finding raised.
#                `--source` says where it came from: gate (the default, a decision
#                on a review finding), reviewer-question, firstmate-conversation,
#                or captain-in-window. Also stores the no-mistakes run id current
#                at the moment of recording, which is what rerun-check compares.
#                `--outcome no-change` declares that the answer leaves the branch
#                exactly as it is - "no change", "already decided at <key>", a
#                documentation wording accepted as written - so no fresh run is
#                owed for it. `--outcome change` is the default and keeps the
#                original behavior. `--fixed "<ids>"` names the finding ids this
#                round submitted a fix for; `--outcome no-change` is REFUSED when
#                the recorded finding is among them, because a round that changed
#                code for a finding cannot also claim the branch is untouched.
#   withdraw     removes one decision from the record, for a decision a later one
#                or a rewritten task has made obsolete, and appends the removed
#                block with the reason (`--requires`) and time to
#                data/<task-id>/decisions-withdrawn.md, so nothing is lost. The
#                next run sees the key as withdrawn. Refuses an unknown key.
#   export       prints the record as JSON Lines, one object per decision:
#                {"key","text","source","outcome","finding","recorded_at"}, plus
#                "quote", "role" and "supersedes" when the block carries them, the
#                shape `no-mistakes axi run --decisions` takes. No record, or one
#                with no decisions, prints nothing and exits 0. A block missing
#                its key or requires line, or a key that repeats, exits 1 naming
#                it and prints nothing, because a run handed half the decisions
#                is worse than a run refused.
#   rerun-check  the done gate. Exit 0 only when every recorded CHANGE decision
#                was recorded during a run OLDER than the most recent one, which
#                is what proves a fresh run scored the branch against the amended
#                intent. No-change decisions are listed but never demand a
#                re-run: a 25-35 minute run that re-scores a branch nothing
#                touched proves nothing, and paying it per answer is what made
#                gate rounds expensive enough to discourage answering at all.
#                Exit 1 naming every change decision still waiting for that
#                re-run, and exit 1 when the current run id cannot be read at
#                all, since an unreadable run confirms nothing either way. A task
#                with no recorded decisions passes: an unamended intent needs no
#                re-run. Exit 2 for a usage error.
#   import       saves what the Intent step found. Runs `no-mistakes axi
#                decisions` in the task's worktree, which prints the captain's
#                decisions the Intent step found in the conversation that the
#                run's own record lacks, and appends each one to this record,
#                under the same lock, with its key, its words (`- quote:`), who
#                said it (`- role:`, captain or dispatcher), any `- supersedes:`,
#                and `- source: intent-conversation`, which is what marks it as
#                found in the conversation rather than relayed. A key this record
#                already holds, or one withdrawn from it, is never appended
#                again, so repeated run returns add each decision once and a
#                withdrawn one never comes back. A line that is not a conversation
#                decision with a quote and a captain or dispatcher role is
#                skipped and named, never recorded: a decision nobody made must
#                not enter the record. So is the key `review-skip`, which
#                bin/fm-review-attest.sh reads as leave to attest a skipped
#                review: only an explicit `record` may carry that. Its `- run:` is `found-by-intent`, because
#                the run that found it already scored the branch against it, so
#                rerun-check owes no fresh run for it. It sends nothing to the
#                reviewer, who already holds what its own Intent step found.
#                bin/fm-nm-attach.sh runs it on every return of a run, so nobody
#                has to remember it. Exit 1 when the query fails; nothing is
#                recorded then, and the next return asks again.
#   sync         sends the whole current record to the run's reviewer, the same
#                hand-off record and withdraw make on their own (see SENDING
#                CHANGES TO THE REVIEWER below). For a retry by hand.
#   list         prints the record.
#   path         prints the record path (it may not exist yet).
#
# The three optional diagnostics below are NOT a gate and nothing blocks on them.
# They predate the intent amendment, when the guard was a hand audit of the final
# diff; that audit is now the fresh run's review. They remain because reading
# what a decision demanded, and marking by hand what a specific inspection found,
# is still useful when investigating a suspect run:
#
#   verify    marks a decision `satisfied` with evidence that it holds.
#   reverted  marks a decision `contradicted` with the reverting commit.
#   check     exit 0 only when every recorded decision is `satisfied`, exit 1
#             naming every pending or contradicted one.
#
# `verify` and `reverted` rewrite only the state and evidence lines of the named
# decision, never its `requires` text, so what the decision demanded cannot be
# edited after the fact to match what shipped.
#
# SENDING CHANGES TO THE REVIEWER. A decision taken after a run started reaches
# that run only through `no-mistakes axi change-decisions --decisions <file>`,
# which takes the WHOLE current list and stores what differs as a new version of
# each key for the run's own reviewer to judge (no-mistakes reference/cli.md). So
# whenever `record` or `withdraw` changes this record, it hands the whole export
# to that command from the task's worktree, still holding the record's lock, so
# two writers cannot send their lists in the opposite order to the one they
# wrote them in. It does this only for a task whose state/<id>.meta says
# mode=no-mistakes and names a worktree that exists; every other task behaves
# exactly as before. The command carries decisions only, never a verdict, and
# this script sends nothing else. It prints one line saying what happened:
#   sent to the reviewer ... stored     an active run stored the change and its
#                                       reviewer judges it before going on
#   sent to the reviewer ... reopened   a finished run was reopened at Review;
#                                       this then attaches through
#                                       bin/fm-nm-attach.sh, so the reopened
#                                       run's result wakes whoever drives the
#                                       task, as any returned run does
#   sent to the reviewer ... nothing changed   the run already held this list
#   not sent ...                        refused or unreachable, and why
# A refusal or an unreachable daemon never loses the record and never fails the
# recording command: the record is written first and the exit status is the
# write's. A `data/<id>/decisions.unsent` marker is created before the record is
# written and removed once no-mistakes answers for good, so a crash between the
# write and the hand-off, or a daemon that could not be reached, leaves it in
# place. The next record, withdraw or sync retries it, and bin/fm-nm-attach.sh
# retries it on every return of a run. A refusal no-mistakes means (no run, a
# failed run, new commits, a merged or closed PR) clears the marker, because the
# next run takes the whole record anyway; an unreadable PR state keeps it.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help|"") usage; exit 0 ;;
esac

ACTION=$1
shift

case "${1:-}" in
  ""|-*) echo "error: usage: fm-nm-decision.sh $ACTION <task-id> ..." >&2; exit 2 ;;
esac
ID=$1
shift

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
RECORD="$DATA/$ID/decisions.md"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
UNSENT="$DATA/$ID/decisions.unsent"
WITHDRAWN="$DATA/$ID/decisions-withdrawn.md"

# Where a decision came from. Order matters only for the usage text.
SOURCES='gate reviewer-question firstmate-conversation captain-in-window'

FINDING=
KEY=
REQUIRES=
EVIDENCE=
STEP=
OUTCOME=change
FIXED=
SOURCE=gate

need_value() {
  [ "$2" -gt 1 ] || { echo "error: $1 requires a value" >&2; exit 2; }
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --finding) need_value "$1" "$#"; FINDING=$2; shift 2 ;;
    --key) need_value "$1" "$#"; KEY=$2; shift 2 ;;
    --requires) need_value "$1" "$#"; REQUIRES=$2; shift 2 ;;
    --evidence) need_value "$1" "$#"; EVIDENCE=$2; shift 2 ;;
    --step) need_value "$1" "$#"; STEP=$2; shift 2 ;;
    --outcome) need_value "$1" "$#"; OUTCOME=$2; shift 2 ;;
    --fixed) need_value "$1" "$#"; FIXED=$2; shift 2 ;;
    --source) need_value "$1" "$#"; SOURCE=$2; shift 2 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done

# One line per field, so a rewrite of a state line can never disturb the
# `requires` text and a reader needs no markdown parser.
one_line() {
  printf '%s' "$1" | tr '\n\t' '  ' | tr -s ' ' | sed -e 's/^ *//' -e 's/ *$//'
}

# The no-mistakes run id current in this directory, or empty when it cannot be
# read. Best-effort by design: `record` must never refuse a real decision just
# because the pipeline is momentarily unreadable, and `rerun-check` reports the
# unknown case rather than guessing past it.
current_run_id() {
  command -v no-mistakes >/dev/null 2>&1 || return 0
  no-mistakes axi status 2>/dev/null \
    | sed -n 's/^[[:space:]]*id:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
    | head -1
}

# One writer at a time: firstmate, a crewmate and an attach's return can all
# write for the same task, and every write is read-modify-write. The lock is
# held until the process exits, so the hand-off to the reviewer that follows a
# write happens under it too.
take_lock() {
  command -v flock >/dev/null 2>&1 || return 0
  exec 9>"$RECORD.lock"
  flock 9
}

write_header() {
  [ ! -e "$RECORD" ] || return 0
  cat > "$RECORD" <<EOF
# Decisions - $ID

Written by bin/fm-nm-decision.sh, the only writer. One block per decision, with
what it requires, where it came from, and the run it was recorded during. This
record, not the brief, is where decisions live: the crewmate and every
no-mistakes run read it. See that script's header and upstream no-mistakes
issue #591 for why.
EOF
}

# The record as JSON Lines; see `export` in the header.
export_record() {
  [ -f "$RECORD" ] || return 0
  command -v jq >/dev/null 2>&1 || { echo "error: export needs jq, which is not installed" >&2; return 1; }
  # One tab-separated row per block. Every field was written through
  # one_line, so no value holds a tab or a newline. A block written before
  # --outcome or --source existed reads as change and gate, the meaning it had.
  local rows bad dup
  rows=$(awk '
    function emit() {
      if (!inblock) return
      printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", key, requires, source, outcome, finding, recorded, heading, quote, role, supersedes
    }
    /^## / { emit(); inblock = 1; heading = substr($0, 4); key = ""; requires = ""; source = "gate"; outcome = "change"; finding = ""; recorded = ""; quote = ""; role = ""; supersedes = ""; next }
    !inblock { next }
    /^- key: / { key = substr($0, 8) }
    /^- requires: / { requires = substr($0, 13) }
    /^- source: / { source = substr($0, 11) }
    /^- outcome: / { outcome = substr($0, 12) }
    /^- finding: / { finding = substr($0, 12) }
    /^- recorded: / { recorded = substr($0, 13) }
    /^- quote: / { quote = substr($0, 10) }
    /^- role: / { role = substr($0, 9) }
    /^- supersedes: / { supersedes = substr($0, 15) }
    END { emit() }
  ' "$RECORD")
  bad=$(printf '%s\n' "$rows" | awk -F '\t' 'NF && ($1 == "" || $2 == "") { print $7 }')
  if [ -n "$bad" ]; then
    echo "error: $RECORD has a decision block with no key or no requires line: $(printf '%s' "$bad" | tr '\n' ' ')" >&2
    return 1
  fi
  dup=$(printf '%s\n' "$rows" | awk -F '\t' 'NF { if (seen[$1]++) print $1 }')
  if [ -n "$dup" ]; then
    echo "error: $RECORD records these keys more than once: $(printf '%s' "$dup" | tr '\n' ' ')" >&2
    return 1
  fi
  [ -n "$rows" ] || return 0
  printf '%s\n' "$rows" | jq -cR 'split("\t") | {key: .[0], text: .[1], source: .[2], outcome: .[3], finding: .[4], recorded_at: .[5]}
    + (if (.[7] // "") != "" then {quote: .[7]} else {} end)
    + (if (.[8] // "") != "" then {role: .[8]} else {} end)
    + (if (.[9] // "") != "" then {supersedes: .[9]} else {} end)'
}

# The worktree of a task that runs through no-mistakes, or nothing. Only such a
# task is ever handed to the reviewer, so every other task behaves as before.
nm_worktree() {
  local meta="$STATE/$ID.meta" line mode='' wt=''
  [ -f "$meta" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      mode=*) mode=${line#mode=} ;;
      worktree=*) wt=${line#worktree=} ;;
    esac
  done < "$meta"
  [ "$mode" = no-mistakes ] && [ -n "$wt" ] && [ -d "$wt" ] || return 0
  printf '%s' "$wt"
}

# A top-level `field: value` of a TOON document, unquoted.
toon_field() {  # <field> <document>
  printf '%s\n' "$2" | sed -n "s/^$1: *//p" | head -1 | sed -e 's/^"\(.*\)"$/\1/'
}

# Hands the whole current record to the run's reviewer; see SENDING CHANGES TO
# THE REVIEWER in the header. Called with the lock held. Never fails: what it
# could not do it says, and the unsent marker carries the retry.
REATTACH_WT=
sync_reviewer() {  # <worktree>
  local wt=$1 list out err rc outcome run refusal detail n why
  if ! command -v no-mistakes >/dev/null 2>&1; then
    echo "not sent to the reviewer: no-mistakes is not installed here; kept as unsent and retried by the next record, withdraw or sync"
    return 0
  fi
  list="$DATA/$ID/decisions.sync.$$.jsonl"
  if ! ( umask 077; export_record > "$list" ); then
    unlink "$list" 2>/dev/null || true
    echo "not sent to the reviewer: the record could not be exported (see above); kept as unsent"
    return 0
  fi
  err="$list.err"
  rc=0
  # fd 9 is the record lock: closed for the child, so nothing it starts can
  # hold the lock after this process is gone.
  if command -v timeout >/dev/null 2>&1; then
    out=$(cd "$wt" && timeout 120 no-mistakes axi change-decisions --decisions "$list" 2>"$err" 9>&-) || rc=$?
  else
    out=$(cd "$wt" && no-mistakes axi change-decisions --decisions "$list" 2>"$err" 9>&-) || rc=$?
  fi
  unlink "$list" 2>/dev/null || true
  outcome=$(toon_field outcome "$out")
  run=$(toon_field run "$out")
  refusal=$(toon_field refusal "$out")
  detail=$(toon_field detail "$out")
  n=$(printf '%s\n' "$out" | sed -n 's/^stored\[\([0-9]*\)\].*/\1/p' | head -1)
  case "$rc:$outcome" in
    0:stored)
      unlink "$UNSENT" 2>/dev/null || true
      echo "sent to the reviewer: run $run stored ${n:-the} change(s), and its own reviewer judges them against the code before the run goes on" ;;
    0:reopened)
      unlink "$UNSENT" 2>/dev/null || true
      echo "sent to the reviewer: run $run had finished and is reopened at Review to judge ${n:-the} change(s)"
      REATTACH_WT=$wt ;;
    0:unchanged)
      unlink "$UNSENT" 2>/dev/null || true
      echo "sent to the reviewer: run $run already holds this list, so nothing changed" ;;
    3:refused)
      case "$refusal" in
        no-run) why="the task has no run yet; the next run takes the whole record" ;;
        run-not-completed) why="run $run failed or was cancelled; the next run takes the whole record" ;;
        review-not-completed) why="run $run ended without completing Review; the next run takes the whole record" ;;
        new-commits) why="the branch has commits run $run did not validate; push them, and the new run takes the whole record" ;;
        pr-merged) why="run $run's PR is already merged, so no review is left to judge the change" ;;
        pr-closed) why="run $run's PR is closed, so no review is left to judge the change" ;;
        *) why="refused ($refusal)" ;;
      esac
      if [ "$refusal" = pr-state-unreadable ]; then
        echo "not sent to the reviewer: the state of run $run's PR could not be read; kept as unsent and retried by the next record, withdraw, sync or run return${detail:+ ($detail)}"
      else
        unlink "$UNSENT" 2>/dev/null || true
        echo "not sent to the reviewer: $why${detail:+ ($detail)}"
      fi ;;
    *)
      why=$(toon_field error "$out")
      [ -n "$why" ] || why=$(head -1 "$err" 2>/dev/null || true)
      echo "not sent to the reviewer: no-mistakes could not take it (exit $rc): ${why:-no message}. The record keeps the decision; kept as unsent and retried by the next record, withdraw, sync or run return" ;;
  esac
  unlink "$err" 2>/dev/null || true
  return 0
}

# After the lock is released: a reopened run has no attach, so without one its
# result would wake nobody. The attach owner refuses a second live hold (exit 3).
reattach_reopened() {
  local wt=$REATTACH_WT out rc=0
  [ -n "$wt" ] || return 0
  exec 9>&-
  out=$(cd "$wt" && FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-nm-attach.sh" "$ID" 2>&1) || rc=$?
  case "$rc" in
    0) echo "attached to the reopened run, so its result wakes whoever drives $ID" ;;
    3) echo "an attach is already live for $ID, so the reopened run's result wakes whoever drives it" ;;
    *) printf 'error: the reopened run was NOT attached (exit %s), so its result will wake nobody: %s\n' "$rc" "$out" >&2
       printf 'error: attach it from %s with %s %s\n' "$wt" "$SCRIPT_DIR/fm-nm-attach.sh" "$ID" >&2 ;;
  esac
  return 0
}

case "$ACTION" in
  path)
    printf '%s\n' "$RECORD"
    ;;

  record)
    [ -n "$KEY" ] || { echo "error: record requires --key <decision-key>" >&2; exit 2; }
    [ -n "$REQUIRES" ] || { echo "error: record requires --requires <what the decision required, in concrete checkable terms>" >&2; exit 2; }
    case "$OUTCOME" in
      change|no-change) ;;
      *) echo "error: --outcome must be change or no-change, got: $OUTCOME" >&2; exit 2 ;;
    esac
    case " $SOURCES " in
      *" $SOURCE "*) ;;
      *) echo "error: --source must be one of: $SOURCES; got: $SOURCE" >&2; exit 2 ;;
    esac
    KEY=$(one_line "$KEY")
    FINDING=$(one_line "${FINDING:-$KEY}")
    REQUIRES=$(one_line "$REQUIRES")

    # A round that submitted a fix for this finding changed the branch, so it
    # cannot also be recorded as leaving the branch alone. Refusing here is what
    # stops --outcome no-change from laundering a code change past the re-run.
    if [ "$OUTCOME" = no-change ] && [ -n "$FIXED" ]; then
      for fixed_id in $(printf '%s' "$FIXED" | tr ',' ' '); do
        [ "$fixed_id" = "$FINDING" ] || continue
        echo "error: $FINDING is in this round's fixed set, so it cannot be recorded --outcome no-change; a round that changed code for a finding owes the fresh run that re-scores it" >&2
        exit 2
      done
    fi

    mkdir -p "$DATA/$ID"
    take_lock
    NM_WT=$(nm_worktree)
    # Marked unsent BEFORE the write, so a crash between the write and the
    # hand-off leaves the marker that retries it.
    [ -z "$NM_WT" ] || : > "$UNSENT"
    write_header
    RUN_ID=$(current_run_id)
    # Drop any earlier block for this key or this finding, then append the fresh
    # one, so a re-recorded decision leaves exactly one current block.
    RECORD_TMP="$RECORD.tmp.$$"
    awk -v keyline="- key: $KEY" -v findline="- finding: $FINDING" '
      function out(s) { print s; blank = (s == "") }
      function flush(   i) {
        while (n > 0 && blk[n] == "") n--
        if (n > 0 && !drop) {
          if (!blank) out("")
          for (i = 1; i <= n; i++) out(blk[i])
        }
        n = 0; drop = 0
      }
      /^## / { flush(); blk[++n] = $0; inblock = 1; next }
      inblock { blk[++n] = $0; if ($0 == keyline || $0 == findline) drop = 1; next }
      { out($0) }
      END { flush() }
    ' "$RECORD" > "$RECORD_TMP"
    mv "$RECORD_TMP" "$RECORD"
    {
      printf '\n## %s\n' "$FINDING"
      printf -- '- finding: %s\n' "$FINDING"
      printf -- '- key: %s\n' "$KEY"
      printf -- '- outcome: %s\n' "$OUTCOME"
      printf -- '- source: %s\n' "$SOURCE"
      printf -- '- step: %s\n' "$(one_line "${STEP:-unrecorded}")"
      printf -- '- recorded: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
      printf -- '- run: %s\n' "${RUN_ID:-unknown}"
      printf -- '- requires: %s\n' "$REQUIRES"
      printf -- '- state: pending\n'
      printf -- '- evidence: (none yet)\n'
    } >> "$RECORD"
    printf 'recorded: %s (%s, %s, %s) in %s\n' "$FINDING" "$KEY" "$SOURCE" "$OUTCOME" "$RECORD"
    [ -z "$NM_WT" ] || sync_reviewer "$NM_WT"
    reattach_reopened
    ;;

  withdraw)
    [ -n "$KEY" ] || { echo "error: withdraw requires --key <decision-key>" >&2; exit 2; }
    [ -n "$REQUIRES" ] || { echo "error: withdraw requires --requires <why the decision no longer holds>" >&2; exit 2; }
    if [ ! -f "$RECORD" ] || ! grep -qxF -- "- key: $KEY" "$RECORD"; then
      echo "error: no decision with key $KEY is recorded in $RECORD" >&2
      exit 2
    fi
    take_lock
    NM_WT=$(nm_worktree)
    [ -z "$NM_WT" ] || : > "$UNSENT"
    [ -e "$WITHDRAWN" ] || printf '# Withdrawn decisions - %s\n\nWritten by bin/fm-nm-decision.sh withdraw. Each block is a decision removed from decisions.md, with why.\n' "$ID" > "$WITHDRAWN"
    RECORD_TMP="$RECORD.tmp.$$"
    awk -v keyline="- key: $KEY" -v out="$WITHDRAWN.block.$$" '
      function flush(   i) {
        if (n == 0) return
        if (drop) { for (i = 1; i <= n; i++) print blk[i] > out }
        else { for (i = 1; i <= n; i++) print blk[i] }
        n = 0; drop = 0
      }
      /^## / { flush(); blk[++n] = $0; inblock = 1; next }
      inblock { blk[++n] = $0; if ($0 == keyline) drop = 1; next }
      { print }
      END { flush() }
    ' "$RECORD" > "$RECORD_TMP"
    {
      printf '\n'
      sed -e '/^$/d' "$WITHDRAWN.block.$$"
      printf -- '- withdrawn: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
      printf -- '- withdrawn-because: %s\n' "$(one_line "$REQUIRES")"
    } >> "$WITHDRAWN"
    unlink "$WITHDRAWN.block.$$"
    mv "$RECORD_TMP" "$RECORD"
    printf 'withdrawn: %s from %s (kept in %s)\n' "$KEY" "$RECORD" "$WITHDRAWN"
    [ -z "$NM_WT" ] || sync_reviewer "$NM_WT"
    reattach_reopened
    ;;

  export)
    export_record || exit 1
    ;;

  import)
    command -v jq >/dev/null 2>&1 || { echo "error: import needs jq, which is not installed" >&2; exit 1; }
    command -v no-mistakes >/dev/null 2>&1 || { echo "import: no-mistakes is not installed here; nothing imported"; exit 0; }
    WT=$(nm_worktree)
    [ -n "$WT" ] || WT=$PWD
    rc=0
    FOUND=$(cd "$WT" && no-mistakes axi decisions 2>/dev/null 9>&-) || rc=$?
    if [ "$rc" != 0 ]; then
      printf 'import: nothing imported; no-mistakes axi decisions failed (exit %s): %s\n' "$rc" "$(toon_field error "$FOUND")" >&2
      exit 1
    fi
    # One row per line, fields split on the unit separator so an empty field
    # stays a field. A line that is not a conversation decision with a quote and
    # a captain or dispatcher role becomes a SKIP row naming why.
    US=$(printf '\037')
    ROWS=$(printf '%s\n' "$FOUND" | jq -rR --arg us "$US" '
      select(test("\\S")) | (try fromjson catch null) as $d
      | def s: if type == "string" then gsub("[\t\n\r]"; " ") else "" end;
      if ($d | type) != "object" then ["SKIP", "a line that is not a JSON object"]
      elif ($d.key | s) == "" or ($d.text | s) == "" then ["SKIP", "a decision with no key or no text"]
      elif $d.key == "review-skip" then ["SKIP", "review-skip: it grants a skipped review attestation, so only an explicit record may carry it"]
      elif $d.source != "intent-conversation" then ["SKIP", ($d.key | s) + ": its source is not intent-conversation"]
      elif ($d.quote | s) == "" then ["SKIP", ($d.key | s) + ": it carries no quote"]
      elif ($d.role != "captain" and $d.role != "dispatcher") then ["SKIP", ($d.key | s) + ": its role is not captain or dispatcher"]
      elif ($d.outcome != "change" and $d.outcome != "no-change") then ["SKIP", ($d.key | s) + ": its outcome is not change or no-change"]
      else ["OK", ($d.key | s), ($d.text | s), $d.outcome, ($d.finding | s), ($d.recorded_at | s), ($d.quote | s), $d.role, ($d.supersedes | s)]
      end | join($us)')
    mkdir -p "$DATA/$ID"
    take_lock
    ADDED=0
    while IFS=$US read -r tag key text outcome finding at quote role supersedes; do
      [ -n "$tag" ] || continue
      if [ "$tag" = SKIP ]; then
        printf 'import: skipped %s; nothing recorded for it\n' "$key" >&2
        continue
      fi
      key=$(one_line "$key")
      if [ -f "$RECORD" ] && grep -qxF -- "- key: $key" "$RECORD"; then continue; fi
      if [ -f "$WITHDRAWN" ] && grep -qxF -- "- key: $key" "$WITHDRAWN"; then continue; fi
      finding=$(one_line "${finding:-$key}")
      case "$at" in
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T*Z|[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T*+00:00) ;;
        *) at=$(date -u '+%Y-%m-%dT%H:%M:%SZ') ;;
      esac
      write_header
      {
        printf '\n## %s\n' "$finding"
        printf -- '- finding: %s\n' "$finding"
        printf -- '- key: %s\n' "$key"
        printf -- '- outcome: %s\n' "$outcome"
        printf -- '- source: intent-conversation\n'
        printf -- '- step: intent\n'
        printf -- '- recorded: %s\n' "$at"
        printf -- '- run: found-by-intent\n'
        printf -- '- requires: %s\n' "$(one_line "$text")"
        printf -- '- quote: %s\n' "$(one_line "$quote")"
        printf -- '- role: %s\n' "$role"
        [ -z "$supersedes" ] || printf -- '- supersedes: %s\n' "$(one_line "$supersedes")"
        printf -- '- state: pending\n'
        printf -- '- evidence: (none yet)\n'
      } >> "$RECORD"
      ADDED=$((ADDED + 1))
      printf 'imported: %s, found in the conversation, said by the %s\n' "$key" "$role"
    done <<EOF
$ROWS
EOF
    [ "$ADDED" -gt 0 ] || echo "import: nothing new found in the conversation"
    ;;

  sync)
    take_lock
    NM_WT=$(nm_worktree)
    [ -n "$NM_WT" ] || { echo "sync: $ID does not run through no-mistakes with a live worktree, so there is no reviewer to send to"; exit 0; }
    : > "$UNSENT"
    sync_reviewer "$NM_WT"
    reattach_reopened
    ;;

  rerun-check)
    if [ ! -f "$RECORD" ]; then
      echo "rerun-check: no gate decisions recorded for $ID; the intent was never amended, so no re-run is owed"
      exit 0
    fi
    CURRENT=$(current_run_id)
    if [ -z "$CURRENT" ]; then
      echo "rerun-check: REFUSED - could not read the current no-mistakes run id from $PWD, so a re-run cannot be confirmed either way." >&2
      echo "Run this from the task worktree. If the run really is unreadable, say so when you report, rather than reporting done on an unchecked re-run." >&2
      exit 1
    fi
    # A block written before --outcome existed has no outcome line, so the
    # per-block default is `change` and an old record keeps its old meaning.
    STALE=$(awk -v cur="$CURRENT" '
      /^## / { outcome = "change" }
      /^- finding: / { finding = substr($0, 12) }
      /^- outcome: / { outcome = substr($0, 12) }
      /^- run: / { if (substr($0, 8) == cur && outcome != "no-change") print finding }
    ' "$RECORD")
    UNKNOWN=$(awk '
      /^## / { outcome = "change" }
      /^- finding: / { finding = substr($0, 12) }
      /^- outcome: / { outcome = substr($0, 12) }
      /^- run: unknown$/ { if (outcome != "no-change") print finding }
    ' "$RECORD")
    NO_CHANGE=$(awk '
      /^## / { outcome = "change" }
      /^- finding: / { finding = substr($0, 12) }
      /^- outcome: no-change$/ { print finding }
    ' "$RECORD")
    if [ -n "$NO_CHANGE" ]; then
      printf 'rerun-check: these decisions changed nothing on the branch, so no fresh run is owed for them: %s\n' \
        "$(printf '%s' "$NO_CHANGE" | tr '\n' ' ')"
    fi
    if [ -n "$STALE" ]; then
      echo "rerun-check: REFUSED - these decisions were recorded during run $CURRENT, which is still the most recent run:" >&2
      printf '%s\n' "$STALE" >&2
      echo "Nothing has yet scored the branch against the amended intent, and nothing has re-reviewed what the later auto-fix steps changed." >&2
      echo "Start a fresh run with the pinned-intent command, then run this check again." >&2
      exit 1
    fi
    if [ -n "$UNKNOWN" ]; then
      echo "rerun-check: WARNING - these decisions were recorded with no readable run id, so their re-run could not be confirmed:" >&2
      printf '%s\n' "$UNKNOWN" >&2
    fi
    COUNT=$(grep -c '^- finding: ' "$RECORD" || true)
    printf 'rerun-check: all %s recorded gate decisions predate run %s, the most recent run, or changed nothing\n' "$COUNT" "$CURRENT"
    ;;

  verify|reverted)
    [ -n "$FINDING" ] || { echo "error: $ACTION requires --finding <id>" >&2; exit 2; }
    [ -n "$EVIDENCE" ] || { echo "error: $ACTION requires --evidence <what proves it in the final diff>" >&2; exit 2; }
    [ -f "$RECORD" ] || { echo "error: no decision record at $RECORD" >&2; exit 2; }
    grep -qxF -- "- finding: $FINDING" "$RECORD" || { echo "error: finding $FINDING is not recorded in $RECORD" >&2; exit 2; }
    if [ "$ACTION" = verify ]; then NEW_STATE=satisfied; else NEW_STATE=contradicted; fi
    TMP="$RECORD.tmp.$$"
    # Rewrites only the state and evidence lines of the named decision's block.
    # `active` opens on that block's `- finding:` line and closes at its evidence
    # line or the next block heading, so no other decision is touched and the
    # `requires` text is never rewritten.
    awk -v want="- finding: $FINDING" -v state="$NEW_STATE" -v evidence="- evidence: $(one_line "$EVIDENCE")" '
      /^## / { active = 0 }
      $0 == want { active = 1; print; next }
      active && /^- state: / { print "- state: " state; next }
      active && /^- evidence: / { print evidence; active = 0; next }
      { print }
    ' "$RECORD" > "$TMP"
    mv "$TMP" "$RECORD"
    printf '%s: %s in %s\n' "$NEW_STATE" "$FINDING" "$RECORD"
    ;;

  list)
    [ -f "$RECORD" ] || { echo "no decision record at $RECORD"; exit 0; }
    cat "$RECORD"
    ;;

  check)
    if [ ! -f "$RECORD" ]; then
      echo "check: no gate decisions recorded for $ID; nothing to verify"
      exit 0
    fi
    UNRESOLVED=$(awk '
      /^- finding: / { finding = substr($0, 12) }
      /^- state: pending$/ { print "pending     " finding }
      /^- state: contradicted$/ { print "contradicted " finding }
    ' "$RECORD")
    if [ -n "$UNRESOLVED" ]; then
      echo "check: these gate decisions carry no by-hand verification (this is a diagnostic, not a gate; rerun-check is the gate):" >&2
      printf '%s\n' "$UNRESOLVED" >&2
      exit 1
    fi
    COUNT=$(grep -c '^- state: satisfied$' "$RECORD" || true)
    printf 'check: all %s recorded gate decisions carry a by-hand verification\n' "$COUNT"
    ;;

  *)
    echo "error: unknown action: $ACTION" >&2
    usage >&2
    exit 2
    ;;
esac
