#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016
# Behavior tests for bin/fm-nm-attach.sh, the one owner of attaching to a
# no-mistakes run, and for the PreToolUse denial of the raw attach command that
# makes it the only route (bin/fm-fix-instructions-policy.mjs, transported by
# bin/fm-fix-instructions-check.sh).
# See docs/fix-instructions-gate.md for the contract.
#
# WHAT THESE TESTS ARE GUARDING. The wrapper exists because a foreground
# `no-mistakes axi run --wait 8m` returns `error: wait of 8m0s elapsed` several
# times per 25-35 minute run, each return costing a turn and carrying no news,
# and because a run that parks at a gate waits indefinitely with nobody told.
# So the two properties that matter are exactly the two asserted hardest here:
# the caller gets control back immediately even though the hold is still
# blocking, and the hold's eventual return lands as a status line the fleet
# classifier can triage.
#
# THE FIXTURES ARE THE REAL TOOL. tests/fixtures/nm-attach/PROVENANCE.md records,
# per fixture, which bytes were captured from the installed no-mistakes and which
# two shapes could not be captured on this machine (a gate state is not durable -
# no `awaiting_approval` row exists in the daemon database across all 73 recorded
# runs), along with the exact source assertions each composed line is taken from.
# Read that file before editing any .toon here.
#
# Hermetic: real throwaway git repos, a fake `no-mistakes` on PATH serving those
# fixture bytes, and a temp firstmate home. No daemon is contacted and no harness
# binary is spawned.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-nm-attach)
ATTACH="$ROOT/bin/fm-nm-attach.sh"
CHECK="$ROOT/bin/fm-fix-instructions-check.sh"
POLICY="$ROOT/bin/fm-fix-instructions-policy.mjs"
FIXTURES="$ROOT/tests/fixtures/nm-attach"
NM_STALL_FIXTURES="$ROOT/tests/fixtures/nm-stall"

# The branch the four on-branch fixtures were captured on, so a case that serves
# them has to be that task for the wrapper's own branch guard to accept them.
FIXTURE_TASK=eln-drop-variables-w7
MONITOR_TASK=add-davids-ideas-to-eln-2
MONITOR_RUN=01M87EGJ1NM8Y488TV02342E9T

# --- case builder -----------------------------------------------------------
#
# Builds a case directory holding a firstmate home (data/<id>/brief.md +
# state/), a real git worktree checked out on fm/<id>, and a fakebin with a
# `no-mistakes` stub. Echoes the case dir.
#
# <slug> <task-id> <status-fixture-or-empty> [attach-sleep-secs] [attach-rc]
make_case() {
  local slug=$1 id=$2 fixture=${3:-} sleep_secs=${4:-0} attach_rc=${5:-0} dir
  dir="$TMP_ROOT/$slug"
  mkdir -p "$dir/home/data/$id" "$dir/home/state" "$dir/bin" "$dir/tmp"

  cat > "$dir/home/data/$id/brief.md" <<EOF
You are a crewmate.

# Task
Make the uploader retry a transient 503 so a batch is never lost.

# Setup
Not part of the intent.
EOF

  git init -q "$dir/repo"
  fm_git_identity "$dir/repo"
  ( cd "$dir/repo" \
    && echo seed > seed.txt \
    && git add seed.txt \
    && git commit -qm seed \
    && git checkout -qb "fm/$id" )

  # The fake no-mistakes. It records every invocation, sleeps for the attach so
  # the caller's immediate return is measurable against a hold that is provably
  # still blocking, and serves the fixture bytes for `axi status`.
  cat > "$dir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/invocations"
if [ "\${1:-}" = axi ] && [ "\${2:-}" = status ]; then
  [ -n "$fixture" ] && cat "$fixture"
  exit "\$(cat "$dir/status.rc")"
fi
case " \$* " in
  *" --help "*) [ ! -f "$dir/help.stdout" ] || cat "$dir/help.stdout"; exit 0 ;;
esac
case "\${2:-}" in
  run|respond) [ ! -f "$dir/\$2.stdout" ] || cat "$dir/\$2.stdout" ;;
  *) exit 2 ;;
esac
[ ! -f "$dir/drive.stderr" ] || cat "$dir/drive.stderr" >&2
sleep $sleep_secs
exit $attach_rc
EOF
  echo 0 > "$dir/status.rc"
  chmod +x "$dir/bin/no-mistakes"
  printf '%s\n' "$dir"
}

# Run the wrapper from inside a case's worktree with its fake tool on PATH.
run_attach() {  # <case-dir> <task-id> [args...]
  local dir=$1 id=$2
  shift 2
  ( cd "$dir/repo" \
    && PATH="$dir/bin:$PATH" \
       FM_HOME="$dir/home" \
       FM_TASK_TMP_OVERRIDE="$dir/tmp" \
       FM_NM_ATTACH_WAIT="${FM_NM_ATTACH_WAIT:-3h}" \
       "$ATTACH" "$id" "$@" )
}

# The status log with each line's "[t=<epoch>] " report-time prefix stripped,
# so the shape assertions below stay anchored on the verb they are about.
# bin/fm-classify-lib.sh owns that grammar, and status_of uses its parser rather
# than a second copy of the strip. test_every_appended_line_is_stamped asserts
# the prefix is actually there on the raw file.
status_of() {  # <case-dir> <task-id>
  local line
  while IFS= read -r line; do
    printf '%s\n' "$(status_line_body "$line")"
  done < "$1/home/state/$2.status" 2>/dev/null || true
}

status_raw_of() {  # <case-dir> <task-id>
  cat "$1/home/state/$2.status" 2>/dev/null || true
}

# Block until the detached follower has written its status line, or give up.
# <want-lines> defaults to 1. A --respond attach writes its own gate-closing line
# at send time, so a case that drives one must wait for TWO lines or it races the
# follower it is asserting about.
await_status() {  # <case-dir> <task-id> <deadline-secs> [want-lines]
  local dir=$1 id=$2 deadline=$3 want=${4:-1} waited=0 have
  while [ "$waited" -lt "$deadline" ]; do
    have=$(grep -c . "$dir/home/state/$id.status" 2>/dev/null || echo 0)
    [ "$have" -ge "$want" ] && return 0
    sleep 1
    waited=$((waited + 1))
  done
  return 1
}

# --- it detaches, and it comes back now -------------------------------------

test_returns_immediately_while_the_hold_still_blocks() {
  local dir out started elapsed
  # The hold sleeps well past any plausible tool-call budget. A wrapper that
  # waited for it - the exact shape this whole change exists to remove - could
  # not finish inside the 2s assertion below.
  dir=$(make_case detaches "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 30)
  started=$(date +%s)
  out=$(run_attach "$dir" "$FIXTURE_TASK") || fail "the wrapper refused a valid attach: $out"
  elapsed=$(( $(date +%s) - started ))
  [ "$elapsed" -le 2 ] || fail "the wrapper took ${elapsed}s to return; it must detach and return immediately"

  assert_contains "$out" 'attached in the background' "the caller was not told the hold is in the background"
  assert_contains "$out" "$dir/tmp/nm-attach-" "the caller was not given the log path"
  assert_contains "$out" 'Returning now on purpose' "the caller was not told the immediate return is deliberate"

  # The hold is genuinely still running: its marker names a live pid.
  local pid
  pid=$(sed -n '1p' "$dir/home/state/$FIXTURE_TASK.nm-attach")
  kill -0 "$pid" 2>/dev/null || fail "no live detached hold after the wrapper returned"
  kill "$pid" 2>/dev/null || true
  pass "attach: detaches the hold and returns within 2s while it is still blocking"
}

test_the_hold_uses_a_long_wait_and_the_pinned_intent() {
  local dir invocations
  dir=$(make_case long-wait "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  invocations=$(cat "$dir/invocations")

  assert_contains "$invocations" '--wait 3h' "the hold did not carry the multi-hour default wait"
  assert_not_contains "$invocations" '--wait 8m' "the hold must never fall back to the 8m default"
  # The pinned intent, verbatim from bin/fm-nm-intent.sh's one owner, never a
  # paraphrase: the pipeline's final review scores the diff against it.
  assert_contains "$invocations" 'Make the uploader retry a transient 503 so a batch is never lost.' \
    "the run did not carry the brief's own Task section as its intent"
  assert_not_contains "$invocations" 'Not part of the intent' "the intent ran past the Task section"
  assert_not_contains "$invocations" '--yes' "the hold must never pass --yes"
  pass "attach: the hold runs with a multi-hour wait, the pinned intent, and no --yes"
}

# A conversation case: meta for a claude task in the case worktree, and one
# synthetic session transcript holding a captain turn, under <dir>/claude.
make_conversation_case() {  # <slug> -> echoes the case dir
  local dir mangled
  dir=$(make_case "$1" "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  fm_write_meta "$dir/home/state/$FIXTURE_TASK.meta" "worktree=$dir/repo" "harness=claude" "spawned_at=0"
  mangled=$(printf '%s' "$dir/repo" | sed 's/[^A-Za-z0-9]/-/g')
  mkdir -p "$dir/claude/projects/$mangled"
  printf '%s\n' '{"type":"user","timestamp":"2026-12-01T10:00:00.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"We still need the CLI marking door."}}' \
    > "$dir/claude/projects/$mangled/s1.jsonl"
  printf '%s\n' "$dir"
}

test_the_conversation_reaches_a_no_mistakes_that_knows_the_flag() {
  local dir invocations file
  dir=$(make_conversation_case conversation-on)
  printf '      --conversation string   JSON Lines file of captain/dispatcher turns\n' > "$dir/help.stdout"
  CLAUDE_CONFIG_DIR="$dir/claude" run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  invocations=$(cat "$dir/invocations")
  assert_contains "$invocations" '--conversation '"$dir/tmp/nm-attach-" "the run was not handed the built conversation"
  file=$(printf '%s\n' "$invocations" | sed -n 's/.*--conversation \([^ ]*conversation.jsonl\).*/\1/p' | head -1)
  assert_grep 'We still need the CLI marking door.' "$file" "the conversation file lacks the captain's turn"
  [ "$(stat -c %a "$file" 2>/dev/null || stat -f %Lp "$file")" = 600 ] || fail "the conversation file must be private (0600)"
  pass "attach: the built conversation reaches a no-mistakes that knows --conversation"
}

test_an_older_no_mistakes_runs_without_the_conversation() {
  local dir invocations
  dir=$(make_conversation_case conversation-off)
  : > "$dir/help.stdout"
  CLAUDE_CONFIG_DIR="$dir/claude" run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  invocations=$(cat "$dir/invocations")
  assert_contains "$invocations" 'axi run --intent' "the run did not start"
  assert_not_contains "$invocations" 'run --intent Make the uploader retry a transient 503 so a batch is never lost. --conversation' \
    "an older no-mistakes was handed a flag it would refuse"
  assert_grep 'conversation not passed' "$dir"/tmp/nm-attach-*/nm-attach-*.log "the attach log must say why the conversation was not passed"
  pass "attach: an older no-mistakes runs on the intent alone"
}

test_every_run_carries_the_decisions_record() {
  local dir invocations file
  dir=$(make_case decisions-on "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  FM_HOME="$dir/home" "$ROOT/bin/fm-nm-decision.sh" record "$FIXTURE_TASK" --key keep-marker \
    --requires 'Every unchecked row keeps the marker.' >/dev/null
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  invocations=$(cat "$dir/invocations")
  assert_contains "$invocations" '--decisions '"$dir/tmp/nm-attach-" "the run was not handed the decisions record"
  file=$(printf '%s\n' "$invocations" | sed -n 's/.*--decisions \([^ ]*decisions.jsonl\).*/\1/p' | head -1)
  [ "$(jq -r '.text' "$file")" = 'Every unchecked row keeps the marker.' ] || fail "the decisions file does not hold the recorded decision: $(cat "$file")"
  [ "$(stat -c %a "$file" 2>/dev/null || stat -f %Lp "$file")" = 600 ] || fail "the decisions file must be private (0600)"
  assert_not_contains "$invocations" 'Every unchecked row keeps the marker.' "a decision leaked into the intent instead of travelling as its own input"
  pass "attach: every run carries the decisions record as its own input, never inside the intent"
}

test_a_task_with_no_decisions_sends_an_empty_record() {
  local dir file
  dir=$(make_case decisions-empty "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused a task with no decisions"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  file=$(sed -n 's/.*--decisions \([^ ]*decisions.jsonl\).*/\1/p' "$dir/invocations" | head -1)
  [ -n "$file" ] && [ -f "$file" ] && [ ! -s "$file" ] || fail "a task with no decisions must send an empty decisions file"
  pass "attach: a task with no decisions sends an empty record, meaning none yet"
}

test_refuses_a_damaged_decisions_record() {
  local dir out rc=0
  dir=$(make_case decisions-damaged "$FIXTURE_TASK" "" 0)
  FM_HOME="$dir/home" "$ROOT/bin/fm-nm-decision.sh" record "$FIXTURE_TASK" --key ok --requires 'Fine.' >/dev/null
  printf '\n## orphan\n- finding: orphan\n' >> "$dir/home/data/$FIXTURE_TASK/decisions.md"
  out=$(run_attach "$dir" "$FIXTURE_TASK" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a damaged decisions record was exported anyway"
  assert_contains "$out" 'could not export the recorded decisions' "the refusal must say the decisions could not be exported"
  assert_not_contains "$(cat "$dir/invocations" 2>/dev/null)" 'axi run --intent' "a run was started with half the decisions"
  pass "attach: refuses to start a run when the decisions record is damaged"
}

test_every_run_carries_the_main_test_overrides_record() {
  local dir file blob
  blob=1111111111111111111111111111111111111111
  dir=$(make_case overrides-on "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  FM_HOME="$dir/home" "$ROOT/bin/fm-nm-override.sh" record "$FIXTURE_TASK" --file src/a.test.ts --name 'a > b' \
    --status failing --main-blob "$blob" --reason 'the task made it outdated' --decision one-strain >/dev/null \
    || fail "the override was not recorded"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  file=$(sed -n 's/.*--main-test-overrides \([^ ]*main-test-overrides.jsonl\).*/\1/p' "$dir/invocations" | head -1)
  [ -n "$file" ] && [ -f "$file" ] || fail "the run was not handed the overrides record"
  [ "$(jq -r '.decision' "$file")" = one-strain ] || fail "the overrides file does not hold the recorded override: $(cat "$file")"
  [ "$(stat -c %a "$file" 2>/dev/null || stat -f %Lp "$file")" = 600 ] || fail "the overrides file must be private (0600)"
  pass "attach: every run carries the task's main-test overrides record"
}

test_a_task_with_no_overrides_sends_an_empty_record() {
  local dir file
  dir=$(make_case overrides-empty "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused a task with no overrides"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  file=$(sed -n 's/.*--main-test-overrides \([^ ]*main-test-overrides.jsonl\).*/\1/p' "$dir/invocations" | head -1)
  [ -n "$file" ] && [ -f "$file" ] && [ ! -s "$file" ] || fail "a task with no overrides must send an empty overrides file"
  pass "attach: a task with no overrides sends an empty record, so no run inherits an earlier file"
}

test_an_old_main_tests_stop_hands_the_worker_the_runs_own_protocol() {
  local dir line protocol out
  dir=$(make_case old-main-tests "$FIXTURE_TASK" "$FIXTURES/axi-status-old-main-tests-only.toon" 2 1)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  out=$(run_await "$dir" "$FIXTURE_TASK") || fail "the await failed on an old-main-tests stop"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  case "$line" in
    "needs-decision [key=nm-run]: "*"(OLD_MAIN_TESTS_ONLY)"*) ;;
    *) fail "an old-main-tests stop must open the keyed decision naming the outcome, got: $line" ;;
  esac
  protocol=$(printf '%s\n' "$line" | sed -n 's/.* in \([^ ]*old-main-tests.txt\)$/\1/p')
  [ -n "$protocol" ] && [ -f "$protocol" ] || fail "the line does not name the protocol file: $line"
  assert_grep 'Then run: no-mistakes axi run --intent' "$protocol" "the protocol file lacks the run's own help, word for word"
  assert_grep 'strain > holds one construct,failing,' "$protocol" "the protocol file lacks the run's old_main_tests"
  assert_grep 'fm-nm-override.sh record' "$protocol" "the protocol file does not name the override recorder"
  assert_grep "passes the task's overrides record as --main-test-overrides" "$protocol" "the protocol file does not say the attach passes the flag"
  assert_contains "$out" 'fm-nm-override.sh record' "the await did not hand the worker the override recorder"
  assert_contains "$out" 'outcome: OLD_MAIN_TESTS_ONLY' "the await did not print the run's own output"
  pass "attach: a run stopped on main's old tests hands the worker the flag and the run's own protocol"
}

# A merge conflict with main, served as the real conflict capture
# (tests/fixtures/nm-attach/PROVENANCE.md "A merge conflict with main").
# The status the fake serves is a file this case swaps, so one task can live
# through the conflict, its resolution and a second conflict in order.
test_a_merge_conflict_hands_the_worker_the_runs_own_protocol() {
  local dir line protocol out serve="$TMP_ROOT/base-merge/serve.toon"
  mkdir -p "$TMP_ROOT/base-merge"
  cp "$FIXTURES/axi-status-base-merge-conflict.toon" "$serve"
  dir=$(make_case base-merge "$FIXTURE_TASK" "$serve" 2 1)
  cp "$FIXTURES/axi-drive-base-merge-conflict.toon" "$dir/run.stdout"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  out=$(run_await "$dir" "$FIXTURE_TASK") || fail "the await failed on a merge conflict"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  case "$line" in
    "needs-decision [key=nm-run]: run 01MB0685WW1HWSDA5QR672HMSV stopped on a merge conflict with main (BASE_MERGE_CONFLICT)"*) ;;
    *) fail "a merge conflict must open the keyed decision naming the outcome, got: $line" ;;
  esac
  protocol=$(printf '%s\n' "$line" | sed -n 's/.* in \([^ ]*base-merge-conflict.txt\)$/\1/p')
  [ -n "$protocol" ] && [ -f "$protocol" ] || fail "the line does not name the protocol file: $line"
  assert_grep 'base_merge_conflicts[1]: shared.txt' "$protocol" "the protocol file lacks the run's own conflict list"
  assert_grep 'Merge, never rebase' "$protocol" "the protocol file lacks the run's own help, word for word"
  assert_grep 'docs/merge-resolution-gate.md' "$protocol" "the protocol file does not escalate a deleting resolution"
  assert_grep "re-attach with $ATTACH $FIXTURE_TASK" "$protocol" "the protocol file does not substitute the attach owner"
  assert_contains "$out" 'outcome: BASE_MERGE_CONFLICT' "the await did not print the run's own output"
  assert_contains "$out" 'naming both candidate resolutions' "the await did not hand the worker firstmate's substitutions"

  # Resolved and re-attached: the conflict's hold is gone, so the next attach
  # starts and its return closes the key.
  cp "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" "$serve"
  : > "$dir/run.stdout"
  sed -i 's/^exit 1$/exit 0/' "$dir/bin/no-mistakes"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "the re-attach after a resolved conflict was refused"
  await_status "$dir" "$FIXTURE_TASK" 15 2 || fail "the re-attach never classified its return"
  line=$(status_of "$dir" "$FIXTURE_TASK" | tail -1)
  case "$line" in "resolved [key=nm-run]: run "*) ;; *) fail "the resolved re-attach did not close the key, got: $line" ;; esac

  # A second conflict is a new decision for a new run.
  cp "$FIXTURES/axi-status-base-merge-conflict-again.toon" "$serve"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "the attach after the resolution was refused"
  await_status "$dir" "$FIXTURE_TASK" 15 3 || fail "the second conflict was never classified"
  line=$(status_of "$dir" "$FIXTURE_TASK" | tail -1)
  case "$line" in
    "needs-decision [key=nm-run]: run 01MB068A4AATSMWBN7Z7YG987X stopped on a merge conflict with main (BASE_MERGE_CONFLICT)"*) ;;
    *) fail "a second conflict must open the decision again for its own run, got: $line" ;;
  esac
  pass "attach: a merge conflict with main hands the worker the run's own protocol, every time it happens"
}

# A clean merge the CLI could not take into the worker's copy: the real drive
# output names it, and axi status never does.
test_a_merge_commit_not_taken_reaches_the_worker() {
  local dir line file out
  dir=$(make_case merge-not-taken "$FIXTURE_TASK" "$FIXTURES/axi-status-merge-commit-gate.toon" 2)
  cp "$FIXTURES/axi-drive-merge-commit-not-taken.toon" "$dir/run.stdout"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  out=$(run_await "$dir" "$FIXTURE_TASK") || fail "the await failed"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  case "$line" in
    "needs-decision [key=nm-run]: run "*" parked at review "*"merge_commit not_taken): read "*"merge-commit.txt before your next commit") ;;
    *) fail "the gate line does not carry the not-taken merge commit, got: $line" ;;
  esac
  assert_not_contains "$line" 'unpublished commits' "a head moved only by the merge commit was reported as pipeline custody"
  file=$(printf '%s\n' "$line" | sed -n 's/.*read \([^ ]*merge-commit.txt\) before.*/\1/p')
  [ -f "$file" ] || fail "the line names no merge-commit file: $line"
  assert_grep 'reason: "the worktree is not clean (dirty)' "$file" "the file lacks the run's own reason"
  assert_grep 'run `no-mistakes axi sync` before your next commit' "$file" "the file lacks the run's own next step"
  assert_contains "$out" 'status: not_taken' "the await did not print the not-taken merge commit"
  assert_not_contains "$out" 'unpublished commits' "the await reported a merge-commit head as pipeline custody"
  pass "attach: a merge commit the CLI could not take reaches the worker with its own reason and next step"
}

test_a_taken_merge_commit_is_not_custody() {
  local dir line
  dir=$(make_case merge-taken "$FIXTURE_TASK" "$FIXTURES/axi-status-merge-commit-taken-gate.toon" 0)
  cp "$FIXTURES/axi-drive-merge-commit-taken.toon" "$dir/run.stdout"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  case "$line" in "needs-decision [key=nm-run]: run "*" parked at review "*) ;; *) fail "not a gate line: $line" ;; esac
  assert_not_contains "$line" 'unpublished commits' "a head that is only the taken merge commit was reported as pipeline custody"
  assert_not_contains "$line" 'merge_commit' "a taken merge commit was reported as something to do"
  pass "attach: a head the Merge step moved only by its own merge commit is not pipeline custody"
}

# --- the PR text the run asks the worker for --------------------------------
#
# A fake that serves each verb's captures in order, repeating the last, so one
# hold can live through a request, its wait, and the run going on. Every
# capture is real (tests/fixtures/nm-attach/PROVENANCE.md "The PR text").
pr_text_case() {  # <slug> <drive-seq> <status-seq>  (each a space-separated fixture list)
  local dir f
  dir=$(make_case "$1" "$FIXTURE_TASK" "" 0)
  for f in $2; do printf '%s\n' "$FIXTURES/$f" >> "$dir/drive.seq"; done
  for f in $3; do printf '%s\n' "$FIXTURES/$f" >> "$dir/status.seq"; done
  printf '%s\n' '      --pr-text-author string   who writes the PR title and description' > "$dir/help.stdout"
  cat > "$dir/bin/no-mistakes" <<FAKE
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/invocations"
serve() {
  local n f
  n=\$(cat "$dir/\$1.n" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$dir/\$1.n"
  f=\$(sed -n "\${n}p" "$dir/\$1.seq"); [ -n "\$f" ] || f=\$(tail -1 "$dir/\$1.seq")
  cat "\$f"
  rc=\$(sed -n "\${n}p" "$dir/\$1.rc" 2>/dev/null); return "\${rc:-0}"
}
case " \$* " in *" --help "*) cat "$dir/help.stdout"; exit 0 ;; esac
case "\${2:-}" in
  status) serve status; exit ;;
  run|respond) serve drive; exit ;;
  pr-text) cat "$FIXTURES/axi-pr-text-accepted.toon" ;;
esac
exit 0
FAKE
  chmod +x "$dir/bin/no-mistakes"
  printf '%s\n' "$dir"
}

wait_for_line() {  # <case-dir> <text> <deadline-secs>
  local i=0
  while [ "$i" -lt "$(($3 * 10))" ]; do
    grep -qF -- "$2" "$1/home/state/$FIXTURE_TASK.status" 2>/dev/null && return 0
    sleep 0.1; i=$((i + 1))
  done
  return 1
}

run_pr_text() {  # <case-dir> [args...]
  local dir=$1
  shift
  ( cd "$dir/repo" && PATH="$dir/bin:$PATH" FM_HOME="$dir/home" FM_TASK_TMP_OVERRIDE="$dir/tmp" \
      "$ROOT/bin/fm-nm-pr-text.sh" "$FIXTURE_TASK" "$@" )
}

test_a_pr_text_request_during_docs_reaches_the_worker_and_the_hold_carries_on() {
  local dir file rc=0 pid body
  dir=$(pr_text_case pr-text-docs "axi-drive-pr-text-request.toon axi-status-pr-text-passed.toon" \
    "axi-status-pr-text-request.toon axi-status-pr-text-request.toon axi-status-pr-text-wait.toon axi-status-pr-text-passed.toon")
  FM_NM_PR_TEXT_POLL=1 run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  wait_for_line "$dir" 'needs-decision [key=nm-pr-text]: run 01MB0692D35S0EHBBS5GFDFPGS asks for the PR text (PR_TEXT_REQUESTED)' 15 \
    || fail "the request never reached the status log: $(status_of "$dir" "$FIXTURE_TASK")"
  assert_contains "$(grep 'axi run --intent' "$dir/invocations" | head -1)" '--pr-text-author coding-agent' \
    "the run was not started with the worker as the PR text author"
  pid=$(sed -n 1p "$dir/home/state/$FIXTURE_TASK.nm-attach")
  kill -0 "$pid" 2>/dev/null || fail "the hold ended at the request instead of staying attached"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 3 ] || fail "a second attach while the hold waits for the text was not refused as a duplicate"
  file=$(status_of "$dir" "$FIXTURE_TASK" | sed -n 's/.* protocol in \([^ ]*pr-text.txt\) and send.*/\1/p' | head -1)
  [ -f "$file" ] || fail "the request line names no protocol file"
  assert_grep 'pr_text_request:' "$file" "the protocol file lacks the run's own request"
  assert_grep 'Then run `no-mistakes axi pr-text' "$file" "the protocol file lacks the run's own help, word for word"
  assert_grep 'fm-nm-pr-text.sh' "$file" "the protocol file does not substitute the sender"
  assert_contains "$(run_pr_text "$dir" --show)" 'PR_TEXT_REQUESTED' "the show mode did not print the recorded request"
  body="$dir/body.md"
  printf '## What Changed\n\n- retries a transient 503\n' > "$body"
  run_pr_text "$dir" --title 'fix(upload): retry a transient 503' --body-file "$body" >/dev/null \
    || fail "an ordinary PR text was refused"
  assert_contains "$(cat "$dir/invocations")" 'axi pr-text --title fix(upload): retry a transient 503' "the text was not sent"
  assert_contains "$(status_of "$dir" "$FIXTURE_TASK")" 'resolved [key=nm-pr-text]: PR text accepted for run 01MB0692D35S0EHBBS5GFDFPGS' \
    "the accepted text did not close the request"
  wait_for_line "$dir" 'resolved [key=nm-run]: run 01MB0692D35S0EHBBS5GFDFPGS passed' 20 \
    || fail "the hold did not carry on to the run's outcome: $(status_of "$dir" "$FIXTURE_TASK")"
  [ "$(grep -c 'key=nm-pr-text\]: run' "$dir/home/state/$FIXTURE_TASK.status")" = 1 ] \
    || fail "the request was announced more than once across its wait"
  [ "$(grep -c 'axi run --intent' "$dir/invocations")" = 1 ] \
    || fail "the hold attached again to a run that had already finished"
  pass "attach: a PR text request during Docs reaches the worker once, and the same hold carries on to the outcome"
}

# When the request clears on a run that is still live, the hold attaches again
# and reports that attach's return as usual.
test_a_cleared_pr_text_request_on_a_live_run_attaches_again() {
  local dir line
  dir=$(pr_text_case pr-text-live "axi-drive-pr-text-request.toon axi-drive-merge-commit-taken.toon" \
    "axi-status-pr-text-request.toon axi-status-merge-commit-taken-gate.toon")
  FM_NM_PR_TEXT_POLL=1 run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  wait_for_line "$dir" 'key=nm-run]: run ' 20 || fail "the hold never reported the run's next return"
  line=$(status_of "$dir" "$FIXTURE_TASK" | tail -1)
  case "$line" in "needs-decision [key=nm-run]: run "*" parked at review "*) ;; *) fail "the next return was not reported as its gate, got: $line" ;; esac
  [ "$(grep -c 'axi run --intent' "$dir/invocations")" = 2 ] \
    || fail "the hold did not attach exactly once more after the request cleared"
  assert_contains "$(grep 'axi run --intent' "$dir/invocations" | tail -1)" '--pr-text-author coding-agent' \
    "the second attach dropped the PR text author"
  pass "attach: a PR text request that clears on a live run is followed by one more attach from the same hold"
}

test_a_pr_text_request_nobody_answers_keeps_one_hold_waiting() {
  local dir pid
  dir=$(pr_text_case pr-text-silent "axi-drive-pr-text-request.toon" \
    "axi-status-pr-text-request.toon axi-status-pr-text-wait.toon")
  FM_NM_PR_TEXT_POLL=1 run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  wait_for_line "$dir" 'key=nm-pr-text]: run ' 15 || fail "the request never reached the status log"
  sleep 4
  pid=$(sed -n 1p "$dir/home/state/$FIXTURE_TASK.nm-attach")
  kill -0 "$pid" 2>/dev/null || fail "the hold gave up while the PR step waits for the text"
  [ "$(grep -c . "$dir/home/state/$FIXTURE_TASK.status")" = 1 ] \
    || fail "an unanswered request wrote more than its one line: $(status_of "$dir" "$FIXTURE_TASK")"
  [ "$(grep -c 'axi run --intent' "$dir/invocations")" = 1 ] || fail "the hold re-attached while the text was still awaited"
  kill "$pid" 2>/dev/null || true
  pass "attach: a PR text request nobody answers keeps one hold waiting, writing nothing more"
}

# A run started before this setting keeps its own author, and the CLI refuses
# an attach naming another (the real refusal, captured): the hold repeats that
# attach once without the flag instead of stranding the run.
test_a_run_started_without_the_setting_is_still_reattached() {
  local dir line
  dir=$(pr_text_case pr-text-conflict "axi-drive-pr-text-author-conflict.toon axi-drive-merge-commit-taken.toon" \
    "axi-status-merge-commit-taken-gate.toon")
  printf '2\n0\n' > "$dir/drive.rc"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  case "$line" in "needs-decision [key=nm-run]: run "*" parked at review "*) ;; *) fail "the reattach was not reported as the run's gate, got: $line" ;; esac
  [ "$(grep -c 'axi run --intent' "$dir/invocations")" = 2 ] || fail "the refused attach was not repeated exactly once"
  assert_not_contains "$(grep 'axi run --intent' "$dir/invocations" | tail -1)" '--pr-text-author' \
    "the repeated attach still named an author the run refuses"
  pass "attach: a run started without the PR text setting is reattached without it, never stranded"
}

test_pr_text_with_ai_credit_lines_is_never_sent() {
  local dir body out rc=0
  dir=$(pr_text_case pr-text-credit "axi-drive-pr-text-request.toon" "axi-status-pr-text-request.toon")
  body="$dir/body.md"
  printf '## What Changed\n\n- retries a transient 503\n\nCo-Authored-By: Claude <noreply@anthropic.com>\n' > "$body"
  out=$(run_pr_text "$dir" --title 'fix(upload): retry a transient 503' --body-file "$body" 2>&1) || rc=$?
  [ "$rc" = 1 ] || fail "PR text carrying an AI credit line was not refused"
  assert_contains "$out" 'nothing sent' "the refusal did not say nothing was sent"
  assert_not_contains "$(cat "$dir/invocations" 2>/dev/null)" 'pr-text' "PR text carrying an AI credit line reached the pipeline"
  pass "pr-text: text carrying an AI credit line is refused before it is sent"
}

test_an_older_no_mistakes_is_not_handed_the_pr_text_flag() {
  local dir
  dir=$(make_case pr-text-old "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  assert_not_contains "$(cat "$dir/invocations")" '--pr-text-author' "a no-mistakes without the flag was handed it"
  pass "attach: a no-mistakes without the PR text flag is not handed it, so its run still starts"
}

test_await_hands_decision_record_findings_to_the_worker() {
  local dir out records
  dir=$(make_case await-records "$FIXTURE_TASK" "$FIXTURES/axi-status-parked-intent-records.toon" 2)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  out=$(run_await "$dir" "$FIXTURE_TASK") || fail "the await failed on an intent gate"
  records=$(printf '%s\n' "$out" | grep 'conversation outran' || true)
  assert_contains "$records" 'outran: decision-record-1.' "the repository record gap was not routed"
  assert_not_contains "$records" 'decision-record-2' "the brief's gap, which no repository commit reaches, was routed to the worker"
  assert_contains "$records" 'do not ask him' "the worker was not told the captain already decided"
  assert_contains "$records" "commit that on fm/$FIXTURE_TASK, and re-attach with" "the worker was not told to commit the record update itself and re-attach"
  assert_not_contains "$out" '--action fix' "a decision-record gap was handed to a fix response, which no-mistakes no longer has"
  assert_not_contains "$out" '--instructions' "a decision-record gap was routed to a removed fix-round flag"
  assert_not_contains "$out" 'to the captain in this window now' "an already-made decision was routed back to the captain"
  pass "await: decision-record findings go to the worker's own commit, never a fixer or the captain"
}

test_the_recorded_pid_is_the_hold_even_with_job_control_on() {
  local dir pid cmdline
  # With bash's `monitor` option on, a background job becomes its own
  # process-group leader, which makes setsid(1) fork instead of exec - and then
  # `$!` is the short-lived setsid process, not the hold. The marker would record
  # a pid that dies at once, and because the idempotency guard reads that pid's
  # liveness, a second attach would be allowed to race a hold still running.
  # Non-interactive bash defaults `monitor` off, so this is only reachable
  # through an inherited SHELLOPTS - which is exactly why the script sets it off
  # itself, and why this case drives it through that inheritance.
  dir=$(make_case job-control "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 30)
  # Through `env`, not a command-prefix assignment: SHELLOPTS is readonly in an
  # already-running bash, so a prefix would print "readonly variable" and leave
  # monitor OFF - which would make this case pass without ever exercising the
  # hazard. bash reads SHELLOPTS from its environment at startup, so `env` is the
  # seam. Confirmed: `env SHELLOPTS=monitor bash -c 'case "$-" in *m*)'` reports
  # monitor on, a bare run reports it off.
  ( cd "$dir/repo" \
    && env SHELLOPTS=monitor \
       PATH="$dir/bin:$PATH" \
       FM_HOME="$dir/home" \
       FM_TASK_TMP_OVERRIDE="$dir/tmp" \
       "$ATTACH" "$FIXTURE_TASK" >/dev/null ) || fail "attach refused under job control"
  pid=$(sed -n '1p' "$dir/home/state/$FIXTURE_TASK.nm-attach")
  kill -0 "$pid" 2>/dev/null || fail "the recorded pid is already dead; setsid forked and \$! named the wrong process"
  cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || ps -o args= -p "$pid" 2>/dev/null)
  assert_contains "$cmdline" '--follow-internal' \
    "the recorded pid is not the hold itself: $cmdline"
  kill -TERM -"$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
  pass "attach: the recorded pid is the hold itself, even with job control inherited on"
}

test_the_wait_is_overridable() {
  local dir
  dir=$(make_case wait-override "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  FM_NM_ATTACH_WAIT=90m run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  assert_contains "$(cat "$dir/invocations")" '--wait 90m' "FM_NM_ATTACH_WAIT did not reach the hold"
  pass "attach: FM_NM_ATTACH_WAIT sets the hold's bound"
}

# --- the four return shapes -------------------------------------------------
#
# Each asserts the VERB, because that is what bin/fm-classify-lib.sh triages on,
# and the key, because the keyed fold is what keeps a parked gate from being
# masked by a later append.

classify_case() {  # <slug> <fixture> [attach-rc] -> echoes the status line
  local dir
  dir=$(make_case "$1" "$FIXTURE_TASK" "$2" 0 "${3:-0}")
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused in case $1"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "case $1 never classified its return"
  status_of "$dir" "$FIXTURE_TASK"
}

# Every line this hold appends is a report firstmate has to answer, so every one
# of them has to carry the time it was written or the answer cannot be timed.
test_every_appended_line_is_stamped() {
  local dir raw line
  dir=$(make_case stamped "$FIXTURE_TASK" "$FIXTURES/axi-status-parked.toon")
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  raw=$(status_raw_of "$dir" "$FIXTURE_TASK")
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    [ -n "$(status_line_epoch "$line")" ] \
      || fail "an appended status line carries no report-time stamp: $line"
  done <<EOF
$raw
EOF
  pass "attach: every status line the hold appends carries its report time"
}

test_a_parked_gate_opens_a_keyed_decision() {
  local line
  line=$(classify_case parked "$FIXTURES/axi-status-parked.toon")
  [ "$(printf '%s\n' "$line" | wc -l)" = 1 ] || fail "the hold appended more than one line: $line"
  case "$line" in
    "needs-decision [key=nm-run]: "*) ;;
    *) fail "a parked gate must open a keyed needs-decision, got: $line" ;;
  esac
  assert_contains "$line" 'parked at review (awaiting_approval)' "the line did not name the gate step and its state"
  assert_contains "$line" '01KZRQJJ2JX66ECFBTNPKPSKGH' "the line did not name the run"
  assert_contains "$line" '--respond' "the line did not say how to answer the gate"
  pass "attach: a parked gate becomes one keyed needs-decision naming the step"
}

test_a_passed_run_closes_the_key() {
  local line
  line=$(classify_case passed "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon")
  [ "$(printf '%s\n' "$line" | wc -l)" = 1 ] || fail "more than one line: $line"
  case "$line" in
    "resolved [key=nm-run]: "*) ;;
    *) fail "a passed run must close the keyed decision with resolved, got: $line" ;;
  esac
  assert_contains "$line" 'passed' "the line did not name the outcome"
  pass "attach: a passed run closes the keyed decision"
}

test_a_failed_run_replaces_the_key_with_a_blocker() {
  local line
  line=$(classify_case failed "$FIXTURES/axi-status-failed.toon" 1)
  [ "$(printf '%s\n' "$line" | wc -l)" = 1 ] || fail "more than one line: $line"
  case "$line" in
    "blocked [key=nm-run]: "*) ;;
    *) fail "a failed run must report blocked under the same key, got: $line" ;;
  esac
  assert_contains "$line" 'failed' "the line did not name the outcome"
  assert_contains "$line" 'step review failed' "the line did not carry the run's own error"
  pass "attach: a failed run replaces the keyed decision with a blocker carrying the error"
}

test_monitoring_return() {
  local mode dir line raw expected_lines capture failed=0
  local -a args
  for mode in run respond; do
    args=()
    expected_lines=1
    if [ "$mode" = respond ]; then
      args=(--respond --step document --action approve)
      expected_lines=2
    fi
    dir=$(make_case "monitor-$mode" "$MONITOR_TASK" "$FIXTURES/axi-status-ci-monitoring.toon")
    cp "$FIXTURES/axi-drive-checks-passed.toon" "$dir/$mode.stdout"
    run_attach "$dir" "$MONITOR_TASK" "${args[@]}" >/dev/null || fail "attach refused in $mode"
    await_status "$dir" "$MONITOR_TASK" 15 "$expected_lines" || fail "no return for $mode"
    raw=$(status_raw_of "$dir" "$MONITOR_TASK")
    printf '# axi %s\n%s\n' "$mode" "$raw"
    [ "$(wc -l < "$dir/home/state/$MONITOR_TASK.status")" -eq "$expected_lines" ] || failed=1
    while IFS= read -r line; do
      [ -n "$(status_line_epoch "$line")" ] || failed=1
    done <<< "$raw"
    if [ "$mode" = respond ]; then
      line=$(status_line_body "${raw%%$'\n'*}")
      [[ "$line" = "resolved [key=nm-run]: responded to the gate for $MONITOR_TASK;"* ]] || failed=1
    fi
    for capture in "$dir"/tmp/nm-attach-*; do
      cmp -s "$capture/drive.stdout" "$dir/$mode.stdout" || fail "$mode stdout was lost or mixed with status"
      cmp -s "$capture/status.stdout" "$FIXTURES/axi-status-ci-monitoring.toon" || fail "$mode status capture differs"
      [ "$(cat "$capture/drive.rc")" = 0 ] || fail "$mode lost the drive exit status"
      grep -q 'attach returned rc=0' "$capture"/*.log || fail "$mode lost the logged exit status"
    done
    line=$(status_line_body "${raw##*$'\n'}")
    [ "$line" = "resolved [key=nm-run]: run $MONITOR_RUN checks-passed" ] || failed=1
  done
  [ "$failed" = 0 ] || fail "a checks-passed drive on the monitored head must resolve exactly once at return"
  pass "attach: run and respond each report the verified drive outcome once while CI monitors the open PR"
}

# Change one observation in the captured pair per case. The parked and failed
# records use the existing fixture's fields on the incident run identity.
test_monitoring_counterexamples() {
  local label dir drive status line expected drive_rc drive_edit status_edit
  for label in short-status short-drive both-short remote-advanced superseded-head superseded-run other-branch missing-branch \
    malformed-head duplicate-id duplicate-outcome malformed-outcome nested stderr stale-log missing-drive drive-error \
    no-status status-error parked failed; do
    status="$TMP_ROOT/$label.toon"
    cp "$FIXTURES/axi-status-ci-monitoring.toon" "$status"
    drive_rc=0
    [ "$label" != drive-error ] || drive_rc=1
    dir=$(make_case "pair-$label" "$MONITOR_TASK" "$status" 0 "$drive_rc")
    drive="$dir/run.stdout"
    cp "$FIXTURES/axi-drive-checks-passed.toon" "$drive"
    expected='blocked [key=nm-run]:'
    drive_edit=""
    status_edit=""
    case "$label" in
      short-status|short-drive|both-short)
        if [ "$label" != short-drive ]; then status_edit='/^  head_sha:/d'; fi
        if [ "$label" != short-status ]; then drive_edit='/^  head_sha:/d'; fi
        if [ "$label" != both-short ]; then expected="resolved [key=nm-run]: run $MONITOR_RUN checks-passed"; fi ;;
      remote-advanced) printf 'branch_sync:\n  state: remote_advanced\n' >> "$status" ;;
      # The newer full SHA deliberately shares all eight display digits.
      superseded-head) status_edit='s/94c870d9/94c870da/' ;;
      superseded-run) status_edit="s/$MONITOR_RUN/01KZRQJJ2JX66ECFBTNPKPSKGH/" ;;
      other-branch) drive_edit="s|fm/$MONITOR_TASK|fm/$FIXTURE_TASK|" ;;
      missing-branch) status_edit='/^  branch:/d' ;;
      malformed-head) drive_edit='s/^  head: .*/  head: dd/' ;;
      duplicate-id) status_edit='/^  id:/p' ;;
      duplicate-outcome) drive_edit='/^outcome:/p' ;;
      malformed-outcome) drive_edit='s/^outcome: /outcome:/' ;;
      nested) drive_edit='s/^outcome:/  outcome:/' ;;
      stderr) mv "$drive" "$dir/drive.stderr" ;;
      stale-log) mv "$drive" "$dir/tmp/nm-attach-previous.log" ;;
      missing-drive) : > "$drive" ;;
      drive-error) ;; # the stub returns a nonzero exit with otherwise valid stdout
      no-status) : > "$status"
        expected='blocked [key=nm-daemon]:' ;;
      status-error) echo 1 > "$dir/status.rc"
        expected='blocked [key=nm-daemon]:' ;;
      parked|failed)
        sed -e "s/$FIXTURE_TASK/$MONITOR_TASK/g" -e "s/01KZRQJJ2JX66ECFBTNPKPSKGH/$MONITOR_RUN/g" \
          -e 's/a316b52d/dd73c639/g' "$FIXTURES/axi-status-$label.toon" > "$status"
        if [ "$label" = parked ]; then
          expected="needs-decision [key=nm-run]: run $MONITOR_RUN parked at review"
        else
          expected="blocked [key=nm-run]: run $MONITOR_RUN failed: step review failed"
        fi ;;
    esac
    if [ -n "$drive_edit" ]; then
      sed "$drive_edit" "$FIXTURES/axi-drive-checks-passed.toon" > "$drive"
    fi
    if [ -n "$status_edit" ]; then
      sed "$status_edit" "$FIXTURES/axi-status-ci-monitoring.toon" > "$status"
    fi
    run_attach "$dir" "$MONITOR_TASK" >/dev/null || fail "attach refused for $label"
    await_status "$dir" "$MONITOR_TASK" 15 || fail "no classification for $label"
    line=$(status_of "$dir" "$MONITOR_TASK")
    [[ "$line" = "$expected"* && "$line" != *$'\n'* ]] || fail "$label expected $expected, got $line"
  done
  pass "attach: matches full and abbreviated heads and rejects ambiguous, stale or superseded drive evidence"
}

test_an_elapsed_wait_is_a_declared_pause() {
  local line dir elapsed started
  # Model a 1s deadline with a further second spent returning the result.
  # emitAxiWaitElapsed at ed1a908 supplies the exact stdout error and exit 1.
  dir=$(make_case elapsed "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-wedged.toon" 2 1)
  echo 'error: wait of 1s elapsed while driving the run' > "$dir/run.stdout"
  started=$(date +%s)
  FM_NM_ATTACH_WAIT=1s run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "elapsed attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "no elapsed classification"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  [ "$(printf '%s\n' "$line" | wc -l)" = 1 ] || fail "more than one line: $line"
  case "$line" in
    "paused [key=nm-run]: "*) ;;
    *) fail "an elapsed wait on a live run must be a declared pause, got: $line" ;;
  esac
  assert_contains "$line" 'still running at ci' "the line did not name the status and the live step"
  [[ "$line" =~ after\ ([0-9]+)s\ \(wait\ limit\ 1s\) ]] || fail "missing elapsed time and bound: $line"
  elapsed=${BASH_REMATCH[1]}
  (( elapsed >= 2 && elapsed <= $(date +%s) - started )) || fail "reported time outside measured hold: $line"
  printf '# timeout: %s\n' "$line"
  assert_contains "$line" 'reattach' "the line did not say what to do next"
  pass "attach: an elapsed wait on a live run is a declared pause naming the step"
}

test_an_unreachable_daemon_blocks_under_its_own_key() {
  local dir line
  # No fixture: `axi status` prints nothing recognizable, which is the shape a
  # daemon that is not answering produces.
  dir=$(make_case daemon-dead "$FIXTURE_TASK" "" 0 1)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "never classified"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  case "$line" in
    "blocked [key=nm-daemon]: "*) ;;
    *) fail "an unreachable daemon must block under its own key, got: $line" ;;
  esac
  pass "attach: an unreachable daemon blocks under a key of its own, not the run's"
}

test_another_branchs_run_is_never_reported_as_this_task() {
  local dir line
  # The real `other_branch_run:` capture. Its body carries an id and an
  # `outcome: failed`, so a follower that read it positionally would pin another
  # task's failure on this one.
  dir=$(make_case foreign-run other-task "$FIXTURES/axi-status-other-branch.toon" 0 0)
  run_attach "$dir" other-task >/dev/null || fail "attach refused"
  await_status "$dir" other-task 15 || fail "never classified"
  line=$(status_of "$dir" other-task)
  assert_not_contains "$line" '01KZH6AZ75WXZG5JKQEMFBK6EJ' "the foreign run's id was reported as this task's"
  assert_contains "$line" 'no run exists for fm/other-task' "a record for another branch must read as no run of our own"
  pass "attach: a record for another branch is discarded, not reported as this task's run"
}

test_no_run_at_all_blocks_rather_than_pausing() {
  local dir line
  dir=$(make_case no-run other-task "$FIXTURES/axi-status-no-run.toon" 0 0)
  run_attach "$dir" other-task >/dev/null || fail "attach refused"
  await_status "$dir" other-task 15 || fail "never classified"
  line=$(status_of "$dir" other-task)
  case "$line" in
    "blocked [key=nm-run]: "*) ;;
    *) fail "an attach that started no run must block, not pause, got: $line" ;;
  esac
  pass "attach: an attach that left no run blocks rather than pausing on nothing"
}

test_a_killed_follower_still_reports() {
  local dir pid line waited
  # The wrapper's whole value is that the hold's return becomes a wake. A hold
  # that dies without classifying would take that wake with it silently, and the
  # worker's turn is long over, so nothing else would notice. A hold killed
  # mid-attach is the plausible version of that (a sweep, the OOM killer, a
  # teardown racing the run) and bash runs an EXIT trap on SIGTERM, so it is the
  # one form of that death a test can actually observe.
  dir=$(make_case follower-killed "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 60)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  pid=$(sed -n '1p' "$dir/home/state/$FIXTURE_TASK.nm-attach")
  # Wait for the hold to have actually begun before signalling it. The parent
  # returns before the re-executed follower has installed its handler, and a
  # signal landing inside that window kills a hold that has not started the
  # attach and so has nothing to report - which is not the case under test.
  waited=0
  while [ -z "$(find "$dir/tmp" -name 'nm-attach-*.log' -size +0 2>/dev/null)" ]; do
    sleep 1
    waited=$((waited + 1))
    [ "$waited" -lt 10 ] || fail "the hold never started; no attach log was written"
  done
  # The whole process GROUP, which setsid made the hold the leader of. Signalling
  # only the bash pid would be deferred until the attach it is blocked on returns,
  # because bash finishes a foreground command before it runs a trap - and killing
  # the group is what a sweep or the OOM killer does anyway.
  kill -TERM -"$pid" 2>/dev/null || fail "could not signal the hold's process group at $pid"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "a killed hold reported nothing at all"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  case "$line" in
    "blocked [key=nm-run]: "*) ;;
    *) fail "a hold killed before it classified must still block, got: $line" ;;
  esac
  assert_contains "$line" 'stopped before it could report' "the line did not say the hold never reported"
  [ ! -e "$dir/home/state/$FIXTURE_TASK.nm-attach" ] \
    || fail "the killed hold left its liveness marker behind"
  pass "attach: a hold killed before it classified still reports, and clears its marker"
}

test_a_vanished_tool_still_reports() {
  local dir line
  # The other half of the same guarantee, on the path that does reach the
  # classifier: the tool itself is gone by the time `axi status` is read, so
  # nothing can be learned about the run - and that still has to wake firstmate
  # rather than go quiet.
  dir=$(make_case tool-vanishes "$FIXTURE_TASK" "" 0 0)
  cat > "$dir/bin/no-mistakes" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/invocations"
find "$dir/bin" -name no-mistakes -delete
exit 0
SH
  chmod +x "$dir/bin/no-mistakes"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "a vanished tool reported nothing at all"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  case "$line" in
    blocked*) ;;
    *) fail "a hold that could learn nothing about the run must block, got: $line" ;;
  esac
  [ ! -e "$dir/home/state/$FIXTURE_TASK.nm-attach" ] \
    || fail "the hold left its liveness marker behind"
  pass "attach: a hold that could not read the run at all still blocks, and clears its marker"
}

# --- the refusals -----------------------------------------------------------

test_refuses_an_off_branch_working_directory() {
  local dir out rc=0
  dir=$(make_case off-branch "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  ( cd "$dir/repo" && git checkout -q -b some/other-branch )
  out=$(run_attach "$dir" "$FIXTURE_TASK" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "the wrapper accepted a working directory on the wrong branch"
  assert_contains "$out" "not fm/$FIXTURE_TASK" "the refusal did not name the branch it expected"
  [ ! -e "$dir/invocations" ] || fail "the wrapper attached anyway from the wrong branch"
  pass "attach: refuses a working directory that is not the task's own branch"
}

test_refuses_outside_a_git_worktree() {
  local dir out rc=0
  dir=$(make_case no-worktree "$FIXTURE_TASK" "" 0)
  out=$( cd "$dir/tmp" \
    && PATH="$dir/bin:$PATH" FM_HOME="$dir/home" FM_TASK_TMP_OVERRIDE="$dir/tmp" \
       "$ATTACH" "$FIXTURE_TASK" 2>&1 ) || rc=$?
  [ "$rc" -ne 0 ] || fail "the wrapper accepted a non-worktree working directory"
  assert_contains "$out" 'not a git worktree' "the refusal did not say why"
  pass "attach: refuses a working directory that is not a git worktree"
}

test_refuses_a_second_live_attach() {
  local dir out rc=0 pid
  dir=$(make_case second-attach "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 30)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "the first attach refused"
  pid=$(sed -n '1p' "$dir/home/state/$FIXTURE_TASK.nm-attach")
  out=$(run_attach "$dir" "$FIXTURE_TASK" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a second attach was accepted while one was still live"
  expect_code 3 "$rc" "the live-hold refusal did not exit 3, so a caller cannot tell it from a failure"
  assert_contains "$out" 'already running' "the refusal did not say a hold is already driving the run"
  assert_contains "$out" "$dir/tmp/nm-attach-" "the refusal did not point at the live log"
  kill "$pid" 2>/dev/null || true
  pass "attach: refuses a second attach while one is live, and points at its log"
}

test_a_dead_marker_does_not_block_a_fresh_attach() {
  local dir out
  dir=$(make_case stale-marker "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  # A pid that cannot be alive: the marker is the record of a hold that died
  # without cleaning up, and it must not strand the task.
  printf '%s\n%s\n' 999999999 "$dir/tmp/old.log" > "$dir/home/state/$FIXTURE_TASK.nm-attach"
  out=$(run_attach "$dir" "$FIXTURE_TASK" 2>&1) || fail "a dead marker blocked a fresh attach: $out"
  assert_contains "$out" 'attached in the background' "the fresh attach did not start"
  pass "attach: a marker left by a dead hold does not strand the task"
}

test_refuses_an_oversized_intent_with_the_measured_size() {
  local dir out rc=0 limit body raw
  dir=$(make_case oversize "$FIXTURE_TASK" "" 0)
  # Sized from the limit the wrapper reads, not from a number that happens to be
  # big today: one raw byte past the largest intent that fits in the base64 cap.
  limit=$(sed -n 's/^INTENT_B64_LIMIT=\([0-9]*\)$/\1/p' "$ATTACH")
  [ -n "$limit" ] || fail "could not read INTENT_B64_LIMIT from $ATTACH"
  raw=$(( limit / 4 ))
  body=$(head -c $(( raw * 3 + 1 )) /dev/zero | tr '\0' 'x')
  printf 'You are a crewmate.\n\n# Task\n%s\n\n# Setup\nnope.\n' "$body" \
    > "$dir/home/data/$FIXTURE_TASK/brief.md"
  out=$(run_attach "$dir" "$FIXTURE_TASK" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an intent over the push-option limit was accepted"
  assert_contains "$out" "over the $limit-byte push-option limit" "the refusal did not name the limit"
  assert_contains "$out" 'bytes base64' "the refusal did not give the measured size"
  assert_contains "$out" 'fm-nm-intent.sh' "the refusal did not name what to compact"
  assert_contains "$out" '--set-from' "the refusal must name the command that shortens the task text"
  [ ! -e "$dir/invocations" ] || fail "the wrapper started a run with an oversized intent"
  pass "attach: refuses an oversized intent with the measured size and what to compact"
}

test_an_intent_at_the_limit_is_accepted() {
  local dir out limit body raw
  dir=$(make_case at-limit "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  limit=$(sed -n 's/^INTENT_B64_LIMIT=\([0-9]*\)$/\1/p' "$ATTACH")
  raw=$(( limit / 4 ))
  body=$(head -c $(( raw * 3 )) /dev/zero | tr '\0' 'x')
  printf 'You are a crewmate.\n\n# Task\n%s\n\n# Setup\nnope.\n' "$body" \
    > "$dir/home/data/$FIXTURE_TASK/brief.md"
  out=$(run_attach "$dir" "$FIXTURE_TASK" 2>&1) || fail "an intent exactly at the limit was refused: $out"
  assert_contains "$out" 'attached in the background' "the boundary intent did not attach"
  pass "attach: an intent exactly at the limit is accepted, so the cap is not off by one"
}

test_the_intent_cap_stays_under_the_kernels_argv_limit() {
  local limit groups raw probe n
  # The intent reaches the detached half as ONE argv entry, and an argv payload
  # dies at its threshold rather than degrading. So the cap has to stay under the
  # kernel's per-argument limit, and that limit is MEASURED here rather than
  # written down: a hardcoded number would keep passing on exactly the day a cap
  # raise crossed the real one.
  limit=$(sed -n 's/^INTENT_B64_LIMIT=\([0-9]*\)$/\1/p' "$ATTACH")
  groups=$(( limit / 4 ))
  raw=$(( groups * 3 ))
  probe=0
  for n in 8192 16384 32768 65536 131072 262144; do
    /bin/true "$(head -c "$n" /dev/zero | tr '\0' 'x')" 2>/dev/null || break
    probe=$n
  done
  [ "$probe" -gt 0 ] || fail "could not measure this kernel's per-argument limit at all"
  [ "$raw" -lt "$probe" ] \
    || fail "the intent cap allows $raw raw bytes, which this kernel cannot pass on argv (measured safe at $probe)"
  # The measured numbers go in the OUTPUT, never in the assertion's name: a name
  # built from a runtime value is a different string on every run, which
  # bin/fm-assert-tests-kept.sh reports as `unstable:` and refuses to merge over.
  printf '# intent cap allows %s raw bytes; this kernel passed %s on argv\n' "$raw" "$probe"
  pass "attach: the intent cap stays under this kernel's argv limit"
}

test_refuses_yes_in_a_respond() {
  local dir out rc spelling
  dir=$(make_case respond-yes "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  # Every spelling Cobra accepts. Missing one silently auto-resolves the ask-user
  # findings the captain owns, which is the whole reason it is refused here.
  for spelling in --yes --yes=true -y -yh; do
    rc=0
    out=$(run_attach "$dir" "$FIXTURE_TASK" --respond --action approve "$spelling" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$spelling was accepted"
    assert_contains "$out" 'auto-resolves every ask-user finding' \
      "the refusal of $spelling did not say why"
    [ ! -e "$dir/invocations" ] || fail "the wrapper responded anyway on $spelling"
  done
  # And an ordinary instruction value is not mistaken for one, even when it
  # contains the letter.
  rc=0
  out=$(run_attach "$dir" "$FIXTURE_TASK" --respond --action fix --findings r1 \
    --instructions 'Keep the 503-only retry: a 4xx is a caller bug and retrying it hides the bug, so yes to the split and no to a blanket retry-all.' 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "a legitimate instruction containing 'yes' was refused: $out"
  pass "attach: refuses every --yes spelling, and does not mistake an instruction value for one"
}

test_refuses_a_fix_round_with_no_substantive_instructions() {
  local dir out rc=0
  command -v node >/dev/null 2>&1 || { pass "node not installed, skipping the instructions floor"; return; }
  dir=$(make_case respond-thin "$FIXTURE_TASK" "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" 0)
  out=$(run_attach "$dir" "$FIXTURE_TASK" --respond --action fix --findings r1 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a fix round with no --instructions was accepted"
  assert_contains "$out" 'no --instructions' "the refusal was not the fix-instructions one"
  [ ! -e "$dir/invocations" ] || fail "the wrapper responded anyway"
  pass "attach: the fix-instructions floor still applies through the wrapper"
}

test_a_substantive_fix_round_is_sent_and_closes_the_gate() {
  local dir invocations status instructions
  command -v node >/dev/null 2>&1 || { pass "node not installed, skipping"; return; }
  # A test-step gate: the pipeline's own fixer applies test, document and lint
  # fixes, so this is where a fix round is still the right response.
  sed 's/^  step: review$/  step: test/' "$FIXTURES/axi-status-parked.toon" > "$TMP_ROOT/parked-test-gate.toon"
  dir=$(make_case respond-ok "$FIXTURE_TASK" "$TMP_ROOT/parked-test-gate.toon" 0)
  instructions='The uploader deliberately retries only on 503 because a 4xx is a caller bug and retrying it hides the caller bug; keep that split, and do not reintroduce a blanket retry-all.'
  run_attach "$dir" "$FIXTURE_TASK" --respond --action fix --findings r1 --instructions "$instructions" >/dev/null \
    || fail "a substantive fix round was refused"
  await_status "$dir" "$FIXTURE_TASK" 15 2 || fail "the hold never classified its return"

  invocations=$(cat "$dir/invocations")
  assert_contains "$invocations" 'axi respond --action fix --findings r1' "the response did not reach the tool"
  assert_contains "$invocations" '--wait 3h' "the response hold did not carry the long wait"
  assert_contains "$invocations" '--step test --wait 3h' "the response was not pinned to the live gate's step"
  assert_not_contains "$invocations" 'axi run' "a response must not also start a run"

  # Sending the response is what answers the gate the previous hold opened, so
  # the keyed decision is closed at send time rather than left open behind the
  # new hold's own line.
  status=$(status_of "$dir" "$FIXTURE_TASK")
  case "$(printf '%s\n' "$status" | head -1)" in
    "resolved [key=nm-run]: responded to the gate"*) ;;
    *) fail "the send did not close the keyed gate decision, got: $(printf '%s\n' "$status" | head -1)" ;;
  esac
  pass "attach: a substantive fix round is sent with the long wait and closes the keyed gate"
}

test_rejects_an_unknown_argument() {
  local dir out rc=0
  dir=$(make_case bad-arg "$FIXTURE_TASK" "" 0)
  out=$(run_attach "$dir" "$FIXTURE_TASK" --wait 8m 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an unknown argument was accepted"
  assert_contains "$out" 'expected --respond' "the refusal did not name the only accepted flag"
  pass "attach: rejects an unknown argument rather than passing it through"
}

# --- the await: the worker receives its own return --------------------------
#
# The 2026-11-25 incident (bin/fm-nm-attach.sh's header): a worker the captain
# was driving under a signed record parked at review with warning-severity
# ask-user findings, wrote them to its status log as needs-decision lines, and
# told him it had sent them to firstmate. The watcher keeps a captain-driven
# task's needs-decision lines with the captain (tests/fm-watch-triage.test.sh's
# test_captain_driven_signal_absorbed), so nobody received them for 2 h 53 min.
# These cases hold the worker-side half: the await hands the worker the parked
# result itself and routes the decision to the captain's window.

# Sign a real exemption through the owner that mints them, exactly as the
# captain's own command does; a hand-written record is rejected by design.
grant_captain_control() {  # <case-dir> <task-id>
  mkdir -p "$1/home/config"
  # bin/fm-monitor.sh exempts only a task it supervises. No window= field, so the
  # attached-client reading never asks this machine's real tmux.
  fm_write_meta "$1/home/state/$2.meta" 'kind=ship'
  head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$1/home/config/ci-waiver-secret"
  chmod 600 "$1/home/config/ci-waiver-secret"
  FM_HOME="$1/home" "$ROOT/bin/fm-monitor.sh" --exempt "$2" \
    --reason "Captain requested direct control and will drive this ELN session." >/dev/null 2>&1 \
    || fail "could not mint a signed exemption for $2"
}

run_await() {  # <case-dir> <task-id> [--max <seconds>]
  local dir=$1 id=$2
  shift 2
  PATH="$dir/bin:$PATH" FM_HOME="$dir/home" FM_TASK_TMP_OVERRIDE="$dir/tmp" "$ATTACH" "$id" --await "$@"
}

test_await_hands_a_captain_driven_worker_its_parked_review() {
  local dir out rc=0
  dir=$(make_case await-captain "$FIXTURE_TASK" "$FIXTURES/axi-status-parked.toon" 2)
  grant_captain_control "$dir" "$FIXTURE_TASK"
  out=$(run_attach "$dir" "$FIXTURE_TASK") || fail "attach refused under captain control: $out"
  assert_contains "$out" "neither firstmate nor its monitoring will relay it" \
    "the launch under captain control still implied firstmate would read the status line"
  assert_contains "$out" "$FIXTURE_TASK --await" "the launch under captain control did not name the await"
  out=$(run_await "$dir" "$FIXTURE_TASK") || rc=$?
  expect_code 0 "$rc" "the await did not report the hold's return"
  assert_contains "$out" "received: [t=" "the await did not hand over the line the hold recorded"
  assert_contains "$out" "needs-decision [key=nm-run]: run 01KZRQJJ2JX66ECFBTNPKPSKGH parked at review" \
    "the await did not hand over the parked gate"
  assert_contains "$out" 'review-1,warning,main.go,ask-user' \
    "the await did not show the worker the published ask-user finding"
  assert_contains "$out" 'to the captain in this window now' \
    "the await did not route the warning to the captain's window"
  assert_not_contains "$out" 'to firstmate with keyed needs-decision lines' \
    "the await sent a captain-driven worker's decision to firstmate, the destination that drops it"
  assert_contains "$(status_of "$dir" "$FIXTURE_TASK")" 'needs-decision [key=nm-run]' \
    "the hold no longer records the parked gate as the durable audit line"
  pass "await: a captain-driven worker receives its parked review and is routed to the captain's window"
}

test_await_routes_an_ordinary_worker_to_firstmate() {
  local dir out
  dir=$(make_case await-ordinary "$FIXTURE_TASK" "$FIXTURES/axi-status-parked.toon" 2)
  out=$(run_attach "$dir" "$FIXTURE_TASK") || fail "attach refused: $out"
  assert_contains "$out" 'that line is what wakes firstmate' \
    "the ordinary launch no longer says the status line is what wakes firstmate"
  assert_not_contains "$out" '--await' "the ordinary launch changed: it now asks for the await"
  out=$(run_await "$dir" "$FIXTURE_TASK") || fail "the await failed in ordinary mode: $out"
  assert_contains "$out" 'to firstmate with keyed needs-decision lines (rule 6)' \
    "the await did not route an ordinary worker's warning to firstmate"
  assert_not_contains "$out" 'in this window now' "the await sent an ordinary worker to a captain who is not there"
  pass "await: an ordinary worker is routed to firstmate and its launch text is unchanged"
}

test_await_with_no_live_hold_reports_the_latest_result() {
  local dir out rc=0
  dir=$(make_case await-none "$FIXTURE_TASK" "$FIXTURES/axi-status-parked.toon" 0)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  sleep 1
  out=$(run_await "$dir" "$FIXTURE_TASK") || rc=$?
  expect_code 2 "$rc" "an await with no live hold did not say so through its exit code"
  assert_contains "$out" 'no attach is live' "the await did not say no hold was live"
  assert_contains "$out" 'evidence only' "the await let an old result read as a new return"
  assert_contains "$out" 'review-1,warning,main.go,ask-user' "the await did not show the latest recorded result"
  assert_not_contains "$out" 'Escalate these' "the await turned an old result into a new escalation"
  pass "await: with no live hold it reports the latest recorded result and exits 2"
}

# Walking the captain path: once he has answered, a second await must not put
# the same decision to him again. A hold already received, and the record of a
# hold that is no longer live, are evidence; only a fresh return is a question.
# And the result and the findings it came from must be the same hold's.
test_a_second_await_after_the_answer_does_not_ask_again() {
  local dir status out rc=0
  status="$TMP_ROOT/await-again.status.toon"
  cp "$FIXTURES/axi-status-parked.toon" "$status"
  dir=$(make_case await-again "$FIXTURE_TASK" "$status" 2)
  grant_captain_control "$dir" "$FIXTURE_TASK"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  run_await "$dir" "$FIXTURE_TASK" > "$dir/first.out" &
  local first=$!
  out=$(run_await "$dir" "$FIXTURE_TASK") || fail "the second await on the same hold failed"
  wait "$first" || fail "the first await on the same hold failed"
  out="$out
$(cat "$dir/first.out")"
  [ "$(printf '%s\n' "$out" | grep -c 'to the captain in this window now')" = 1 ] \
    || fail "two awaits on one hold put the same decision to the captain other than exactly once"
  assert_contains "$out" 'evidence, not a new question' "the await that lost the claim did not say its copy is evidence"

  # The captain answers; the worker responds, and that hold's run has passed.
  cp "$NM_STALL_FIXTURES/axi-status-ci-advanced.toon" "$status"
  run_attach "$dir" "$FIXTURE_TASK" --respond --step review --action approve >/dev/null \
    || fail "the respond after the captain's answer was refused"
  out=$(run_await "$dir" "$FIXTURE_TASK") || fail "the await on the respond's hold failed"
  assert_contains "$out" 'resolved [key=nm-run]: run' "the await did not hand over the respond's own return"
  assert_contains "$out" 'outcome: passed' "the result and the status it came from were not the same hold's"
  assert_not_contains "$out" 'review-1,warning' "the await paired the new return with the old hold's findings"
  assert_not_contains "$out" 'in this window now' "the await asked an answered decision again"

  out=$(run_await "$dir" "$FIXTURE_TASK") || rc=$?
  expect_code 2 "$rc" "a further await with no live hold did not say so"
  assert_not_contains "$out" 'in this window now' "a further await asked an answered decision again"
  assert_contains "$out" 'outcome: passed' "a further await did not show the latest hold's own record"
  pass "await: one hold is asked once, and a later await never asks an answered decision again"
}

# The installed `no-mistakes axi answer --help` says a reviewer's live question
# also appears among the gate's findings as `question-<id>`. Routed as an
# ordinary ask-user warning it would be asked twice, by the worker in the window
# and by firstmate through bin/fm-nm-questions.sh, with two owners answering.
test_await_keeps_reviewer_questions_with_their_one_owner() {
  local dir out human
  dir=$(make_case await-questions "$FIXTURE_TASK" "$FIXTURES/axi-status-parked-questions.toon" 2)
  grant_captain_control "$dir" "$FIXTURE_TASK"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  out=$(run_await "$dir" "$FIXTURE_TASK") || fail "the await failed on a gate with reviewer questions"
  human=$(printf '%s\n' "$out" | grep 'to the captain in this window now' || true)
  assert_contains "$human" 'review-1' "the ask-user warning was not routed to the captain"
  assert_not_contains "$human" 'question-q1' "the worker was told to ask a reviewer question firstmate also asks"
  assert_not_contains "$human" 'review-questions-omitted' "the worker was told to ask the omitted questions itself"
  assert_not_contains "$human" 'review-3' "an auto-fix finding was routed to the captain"
  assert_not_contains "$human" 'review-2' "an info finding the worker answers was routed to the captain"
  assert_contains "$out" 'live questions, not findings for you to route or answer: question-q1 review-questions-omitted' \
    "the await did not hand the reviewer's questions to their one owner"
  assert_contains "$out" 'Yours to answer under your brief, unless one is security-shaped: review-2' \
    "the await did not leave the info finding with the worker"
  pass "await: a reviewer's live questions stay with firstmate's question owner, and findings are routed by severity"
}

# bin/fm-worker-wake.sh wakes a captain-driven worker after its hold has
# returned, so nothing is live by the time the worker runs the await it was told
# to. The `woken` marker that owner leaves in the hold's capture directory is
# what lets that first await claim the hold rather than read it as old evidence,
# and the same `received` claim still makes a second await evidence only.
test_an_await_after_a_worker_wake_claims_that_hold() {
  local dir out rc=0 capture
  dir=$(make_case await-woken "$FIXTURE_TASK" "$FIXTURES/axi-status-parked.toon" 0)
  grant_captain_control "$dir" "$FIXTURE_TASK"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the hold never classified its return"
  sleep 1
  for capture in "$dir"/tmp/nm-attach-*; do :; done
  printf 'gate:woken\n' > "$capture/woken"
  out=$(run_await "$dir" "$FIXTURE_TASK") || rc=$?
  expect_code 0 "$rc" "the await after a worker wake did not claim the returned hold"
  assert_not_contains "$out" 'evidence only' "the await after a worker wake read its hold as old evidence"
  assert_contains "$out" 'to the captain in this window now' "the await after a worker wake did not route the decision"
  rc=0
  out=$(run_await "$dir" "$FIXTURE_TASK") || rc=$?
  expect_code 2 "$rc" "a second await after the wake claimed the hold again"
  assert_not_contains "$out" 'in this window now' "a second await after the wake asked the decision again"
  pass "await: the first await after a worker wake claims that hold once, and a later one is evidence"
}

test_await_bound_reports_a_hold_still_running() {
  local dir out rc=0 pid started elapsed
  dir=$(make_case await-bound "$FIXTURE_TASK" "$FIXTURES/axi-status-parked.toon" 30)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  pid=$(sed -n '1p' "$dir/home/state/$FIXTURE_TASK.nm-attach")
  started=$(date +%s)
  out=$(run_await "$dir" "$FIXTURE_TASK" --max 1) || rc=$?
  elapsed=$(( $(date +%s) - started ))
  kill "$pid" 2>/dev/null || true
  expect_code 3 "$rc" "a bounded await on a live hold did not exit 3"
  [ "$elapsed" -le 5 ] || fail "the bounded await took ${elapsed}s; --max 1 must return promptly"
  assert_contains "$out" 'still running' "the bounded await did not say the hold is still running"
  pass "await: --max returns exit 3 while the hold is still live"
}

test_await_rejects_anything_but_max() {
  local dir out rc=0
  dir=$(make_case await-args "$FIXTURE_TASK" "" 0)
  out=$(run_await "$dir" "$FIXTURE_TASK" --wait 8m 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "the await accepted an argument other than --max"
  assert_contains "$out" 'takes only --max' "the refusal did not name the only accepted flag"
  rc=0
  out=$(run_await "$dir" "$FIXTURE_TASK" --max soon 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "the await accepted a non-numeric --max"
  pass "await: refuses any argument but a numeric --max"
}

# --- the PreToolUse denial that makes the wrapper the only route ------------

deny_code() {  # <command> -> the deny code, or "allow"
  local out
  out=$(node "$POLICY" --command "$1" 2>/dev/null) || { printf 'error'; return; }
  case "$out" in
    deny*) printf '%s' "$out" | cut -f2 ;;
    *) printf 'allow' ;;
  esac
}

test_the_gate_denies_every_raw_attach_form() {
  command -v node >/dev/null 2>&1 || { pass "node not installed, skipping"; return; }
  local cmd
  # Leading env assignments, chained commands, a nested shell, and a
  # path-qualified program name are all forms a worker actually types, and each
  # is one the shell classifier has to see through.
  for cmd in \
    'no-mistakes axi run --intent x' \
    'no-mistakes axi run --intent x --wait 8m' \
    'no-mistakes axi respond --action approve' \
    'no-mistakes axi respond --action skip --step review' \
    'no-mistakes axi respond --action fix --findings r1 --instructions "a genuinely long instruction that clears the substance floor comfortably, naming the design reasoning and the principle to preserve"' \
    'FOO=1 no-mistakes axi run --intent x' \
    'cd /tmp && no-mistakes axi run --intent x' \
    'git status && no-mistakes axi respond --action approve' \
    'bash -c "no-mistakes axi run --intent x"' \
    '/usr/local/bin/no-mistakes axi run --intent x' \
    'no-mistakes axi run --intent="x"' \
    'no-mistakes axi run --intent "x --help y"'
  do
    [ "$(deny_code "$cmd")" = nm-raw-attach ] \
      || fail "the gate did not deny a raw attach: $cmd"
  done
  pass "gate: denies every raw axi run/respond form, including env prefixes, chains and nested shells"
}

test_the_gate_leaves_the_read_only_subcommands_alone() {
  command -v node >/dev/null 2>&1 || { pass "node not installed, skipping"; return; }
  local cmd
  for cmd in \
    'no-mistakes axi status' \
    'no-mistakes axi status --run 01KZH6AZ75WXZG5JKQEMFBK6EJ' \
    'no-mistakes axi logs --step review --full' \
    'no-mistakes axi sync' \
    'no-mistakes axi abort' \
    'no-mistakes --help' \
    'no-mistakes --version' \
    'no-mistakes doctor' \
    'no-mistakes init' \
    'no-mistakes axi run --help' \
    'no-mistakes axi respond --help' \
    'no-mistakes axi run --intent x --help'
  do
    [ "$(deny_code "$cmd")" = allow ] || fail "the gate denied a command it must allow: $cmd"
  done
  pass "gate: axi status/logs/sync/abort, doctor, init and every --help stay allowed"
}

test_the_gate_never_denies_the_wrapper_itself() {
  command -v node >/dev/null 2>&1 || { pass "node not installed, skipping"; return; }
  local cmd rc=0
  # The wrapper runs the raw command as a subprocess of a SCRIPT, which the hook
  # never sees: the payload it reads is the model's own command string. So the
  # only thing that has to hold is that the wrapper's own command string allows.
  for cmd in \
    "$ATTACH $FIXTURE_TASK" \
    "$ATTACH $FIXTURE_TASK --respond --action approve" \
    "$ATTACH $FIXTURE_TASK --respond --action fix --findings r1 --instructions 'why'"
  do
    [ "$(deny_code "$cmd")" = allow ] || fail "the gate denied the sanctioned wrapper: $cmd"
    "$CHECK" --command "$cmd" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || fail "the transport denied the sanctioned wrapper: $cmd"
  done
  pass "gate: the wrapper's own command is never denied"
}

test_the_denial_names_the_exact_wrapper_command() {
  command -v node >/dev/null 2>&1 || { pass "node not installed, skipping"; return; }
  local reason
  reason=$(node "$POLICY" --command 'no-mistakes axi run --intent x' | cut -f3-)
  assert_contains "$reason" "$ROOT/bin/fm-nm-attach.sh <task-id>" \
    "the denial did not give the absolute wrapper command for starting a run"
  assert_contains "$reason" '--respond --action <approve|fix|skip>' \
    "the denial did not give the wrapper command for answering a gate"
  assert_contains "$reason" 'axi status' "the denial did not say which subcommands remain allowed"
  pass "gate: the denial hands back the exact wrapper command, by absolute path"
}

test_the_fix_instructions_only_mode_allows_the_raw_attach() {
  command -v node >/dev/null 2>&1 || { pass "node not installed, skipping"; return; }
  local out
  # The mode the wrapper calls: the raw-attach rule must not refuse the very
  # command the wrapper exists to run, while the substance floor still applies.
  out=$(node "$POLICY" --fix-instructions-only --command 'no-mistakes axi run --intent x')
  [ "$out" = allow ] || fail "--fix-instructions-only denied a raw run: $out"
  out=$(node "$POLICY" --fix-instructions-only --command 'no-mistakes axi respond --action approve')
  [ "$out" = allow ] || fail "--fix-instructions-only denied a non-fix response: $out"
  out=$(node "$POLICY" --fix-instructions-only --command 'no-mistakes axi respond --action fix --instructions short' | cut -f2)
  [ "$out" = fix-instructions-thin ] || fail "--fix-instructions-only lost the substance floor: $out"
  pass "gate: --fix-instructions-only keeps the floor without refusing the sanctioned attach"
}

test_the_transport_denies_on_the_claude_payload() {
  command -v node >/dev/null 2>&1 || { pass "node not installed, skipping"; return; }
  command -v jq >/dev/null 2>&1 || { pass "jq not installed, skipping the stdin transport"; return; }
  local err out rc=0
  # Claude is the harness this fleet runs, and it ignores a PreToolUse deny when
  # stdout is non-empty, so --claude must keep stdout empty.
  err="$TMP_ROOT/claude-deny.err"
  out=$(printf '{"tool_input":{"command":"no-mistakes axi run --intent x"}}' \
    | "$CHECK" --claude 2>"$err") || rc=$?
  [ "$rc" -eq 2 ] || fail "the claude transport did not deny with exit 2, got $rc"
  [ -z "$out" ] || fail "the claude transport wrote to stdout on deny: $out"
  assert_contains "$(cat "$err")" '"permissionDecision":"deny"' "stderr did not carry the claude deny object"
  assert_contains "$(cat "$err")" 'nm-raw-attach' "the deny object did not carry the reason code"
  pass "gate: denies through the real claude stdin transport with stdout empty"
}

test_the_transport_denies_on_the_grok_payload() {
  command -v node >/dev/null 2>&1 || { pass "node not installed, skipping"; return; }
  command -v jq >/dev/null 2>&1 || { pass "jq not installed, skipping the stdin transport"; return; }
  local out rc=0
  out=$(printf '{"toolInput":{"command":"no-mistakes axi respond --action approve"}}' \
    | "$CHECK" 2>/dev/null) || rc=$?
  [ "$rc" -eq 2 ] || fail "the grok transport did not deny with exit 2, got $rc"
  assert_contains "$out" '"decision":"deny"' "stdout did not carry the grok decision object"
  pass "gate: denies through the grok stdin transport"
}


# --- a launch the pipeline refused ------------------------------------------
#
# The incident shape (no-mistakes v1.85.2, 2026-12-01): a run started from
# commit A, its rebase step merged the base into its private copy at B without
# publishing it, and the worker committed its review fixes at C on top of A.
# The relaunch exited 1 with a branch_sync refusal, the status read that followed
# succeeded and described the earlier run still parked at review, and the hold
# reported that old gate as the new launch's outcome. The two fixtures are that
# capture's field structure with every identifier replaced (PROVENANCE.md).
#
# <slug> <submitted:A|C> <drive:refused|none> [respond] -> echoes the case dir.
# The worktree holds A (seed) and C (a local fix on top); B is a synthetic head
# the pipeline holds but never published.
refusal_case() {
  local slug=$1 submitted=$2 drive=$3 dir a c b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb sub
  dir=$(make_case "$slug" "$FIXTURE_TASK" "$TMP_ROOT/$slug.status.toon" 0 1)
  ( cd "$dir/repo" && echo fix > fix.txt && git add fix.txt && git commit -qm 'review fix' )
  a=$(git -C "$dir/repo" rev-parse HEAD~1)
  c=$(git -C "$dir/repo" rev-parse HEAD)
  sub=$a; [ "$submitted" = A ] || sub=$c
  render() { sed -e "s/@LOCAL@/$c/" -e "s/@SUBMITTED@/$sub/" -e "s/@CURRENT@/$b/" -e "s/@CURRENT8@/${b:0:8}/" "$1"; }
  render "$FIXTURES/axi-status-parked-branch-sync.toon" > "$TMP_ROOT/$slug.status.toon"
  if [ "$drive" = refused ]; then
    render "$FIXTURES/axi-drive-refused-pipeline-owned.toon" > "$dir/${4:-run}.stdout"
  fi
  printf '%s\n' "$dir"
}

test_a_refused_launch_is_never_reported_as_the_earlier_gate() {
  local dir line
  dir=$(refusal_case refused-launch A refused)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused before launch"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the refused launch was never classified"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  printf '# refused: %s\n' "$line"
  [ "$(printf '%s\n' "$line" | wc -l)" = 1 ] || fail "more than one line: $line"
  case "$line" in
    "blocked [key=nm-run]: the pipeline refused this attach (rc=1) and drove no run: "*) ;;
    *) fail "a refused launch must report the refusal, got: $line" ;;
  esac
  assert_not_contains "$line" 'parked at' "the earlier run's gate was reported as the refused launch's outcome"
  assert_contains "$line" 'do not make local follow-up commits yet' "the line did not carry the CLI's own error"
  assert_contains "$line" 'continue_active_run (no-mistakes axi status)' "the line did not carry the CLI's next action"
  assert_contains "$line" 'holds unpublished commits of its own (head bbbbbbbb)' "the line did not name the pipeline's custody"
  assert_contains "$line" 'you still implement the review fix yourself' "the line took the review fix away from the worker"
  assert_contains "$line" 'blocked [key=nm-custody]' "the line did not say to report the custody blocker"
  assert_not_contains "$line" '--action fix' "the line handed the review fix to the pipeline fixer"
  pass "attach: a refused launch reports its own error and way forward, never the earlier run's gate"
}

test_a_refused_respond_is_never_reported_as_the_same_gate() {
  local dir line
  command -v node >/dev/null 2>&1 || { pass "node not installed, skipping"; return; }
  dir=$(refusal_case refused-respond A refused respond)
  run_attach "$dir" "$FIXTURE_TASK" --respond --action approve >/dev/null || fail "respond refused before launch"
  await_status "$dir" "$FIXTURE_TASK" 15 2 || fail "the refused respond was never classified"
  line=$(status_of "$dir" "$FIXTURE_TASK" | tail -1)
  case "$line" in
    "blocked [key=nm-run]: the pipeline refused this attach (rc=1)"*) ;;
    *) fail "a refused respond must report the refusal, got: $line" ;;
  esac
  pass "attach: a refused respond is reported as refused rather than as the gate it tried to answer"
}

# Counterexamples: the same nonzero error-only drive is NOT a refusal when the
# status run is the one this commit submitted - an intentional reattach, or a
# new run whose internal head has since legitimately moved on.
test_a_reattach_by_the_submitted_commit_still_reports_its_gate() {
  local dir line
  dir=$(refusal_case reattach-own C refused)
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused before launch"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the reattach was never classified"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  case "$line" in
    "needs-decision [key=nm-run]: run 01KZRQJJ2JX66ECFBTNPKPSKGH parked at review (awaiting_approval)"*) ;;
    *) fail "a run this commit submitted must still report its gate, got: $line" ;;
  esac
  assert_contains "$line" 'holds unpublished commits of its own (head bbbbbbbb)' \
    "the gate did not warn that a local commit cannot supersede this run"
  pass "attach: a run the launched commit submitted reports its gate even after its internal head moved"
}

test_ordinary_supersession_carries_no_custody_warning() {
  local dir line out
  dir=$(refusal_case ordinary-supersede C none)
  sed -i "s/^    current_head: .*/    current_head: $(git -C "$dir/repo" rev-parse HEAD)/" "$TMP_ROOT/ordinary-supersede.status.toon"
  : > "$dir/run.stdout"
  echo 0 > "$dir/status.rc"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the gate was never classified"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  case "$line" in
    "needs-decision [key=nm-run]: run 01KZRQJJ2JX66ECFBTNPKPSKGH parked at review (awaiting_approval) - respond through "*) ;;
    *) fail "an ordinary parked review must open its gate, got: $line" ;;
  esac
  assert_not_contains "$line" 'unpublished commits' "a run with no commits of its own was reported as pipeline-owned"
  out=$(run_await "$dir" "$FIXTURE_TASK") || true
  assert_not_contains "$out" 'unpublished commits' "the await forbade an ordinary superseding commit"
  pass "attach: a parked review whose head the pipeline has not moved keeps ordinary supersession"
}

test_await_checks_custody_before_directing_a_review_fix() {
  local dir out
  dir=$(refusal_case await-custody C none)
  : > "$dir/run.stdout"
  # A two-second hold, so the await below is the one that receives it.
  sed -i 's/^sleep 0$/sleep 2/' "$dir/bin/no-mistakes"
  run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  out=$(run_await "$dir" "$FIXTURE_TASK") || fail "the await failed: $out"
  assert_contains "$out" 'holds unpublished commits of its own (head bbbbbbbb)' \
    "the await directed a review fix without checking the pipeline's custody"
  assert_contains "$out" 'never hand the fix to the pipeline fixer' "the await did not keep the review fix with the worker"
  pass "await: a parked review the pipeline holds unpublished commits on routes fixes through the gate"
}

test_an_elapsed_wait_is_never_a_refusal() {
  local dir line
  dir=$(refusal_case elapsed-not-refused A none)
  echo 'error: wait of 1s elapsed while driving the run' > "$dir/run.stdout"
  sed -i 's/^    review,awaiting_approval,1,183573$/    review,running,0,0/; /^gate:$/,$d' "$TMP_ROOT/elapsed-not-refused.status.toon"
  FM_NM_ATTACH_WAIT=1s run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "attach refused"
  await_status "$dir" "$FIXTURE_TASK" 15 || fail "the elapsed hold was never classified"
  line=$(status_of "$dir" "$FIXTURE_TASK")
  case "$line" in
    "paused [key=nm-run]: run 01KZRQJJ2JX66ECFBTNPKPSKGH still running at review"*) ;;
    *) fail "an elapsed wait must stay a declared pause, got: $line" ;;
  esac
  pass "attach: an elapsed wait stays a declared pause whatever commit is checked out"
}


# Who implements a review fix: the original worker, always, captain-decided
# warnings included. The one response path every worker shares enforces it, so a
# worker on an older brief that says "let the pipeline apply it" is refused too.
test_a_review_fix_is_never_handed_to_the_pipeline_fixer() {
  local dir out rc=0 status
  dir=$(make_case review-fix-refused "$FIXTURE_TASK" "$FIXTURES/axi-status-parked.toon" 0)
  out=$(run_attach "$dir" "$FIXTURE_TASK" --respond --action fix --findings review-1 \
    --instructions 'The uploader deliberately retries only on 503 because a 4xx is a caller bug and retrying it hides the caller bug; keep that split, and do not reintroduce a blanket retry-all.' 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a review fix round was handed to the pipeline fixer"
  assert_contains "$out" 'you implement it yourself, captain-decided warning and error findings included' \
    "the refusal did not say who implements a review fix"
  assert_contains "$out" "re-attach with" "the refusal did not give the worker's next step"
  assert_not_contains "$(cat "$dir/invocations" 2>/dev/null)" 'axi respond' "a refused review fix still reached the tool"
  status=$(status_of "$dir" "$FIXTURE_TASK")
  [ -z "$status" ] || fail "a refused review fix still closed the gate decision: $status"
  pass "attach: a review fix is refused at the response path, so the original worker implements it"
}

test_a_review_approve_is_pinned_to_the_live_step() {
  local dir
  dir=$(make_case review-approve "$FIXTURE_TASK" "$FIXTURES/axi-status-parked.toon" 0)
  run_attach "$dir" "$FIXTURE_TASK" --respond --action approve >/dev/null || fail "a review approve was refused"
  await_status "$dir" "$FIXTURE_TASK" 15 2 || fail "the approve hold never classified its return"
  assert_contains "$(cat "$dir/invocations")" 'axi respond --action approve --step review --wait 3h' \
    "the approve was not pinned to the live review step"
  pass "attach: approving a review gate still works and is pinned to the step that is live"
}

test_a_response_to_a_gate_that_moved_is_refused() {
  local dir out rc=0
  dir=$(make_case moved-gate "$FIXTURE_TASK" "$FIXTURES/axi-status-parked.toon" 0)
  out=$(run_attach "$dir" "$FIXTURE_TASK" --respond --action approve --step test 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a response naming a step that is not live was sent"
  assert_contains "$out" 'is parked at review, not test' "the refusal did not name the live and the requested step"
  assert_not_contains "$(cat "$dir/invocations" 2>/dev/null)" 'axi respond' "the mismatched response still reached the tool"
  pass "attach: a response naming a step other than the live gate is refused"
}


# The same rule at fix-review, on both an ordinary and a private-merge head:
# fix-review follows a fix round, so a pipeline fixer may already have committed
# work on the private head. That work stays with the pipeline, the worker's own
# commit stays on its branch, and the next review edit is still the worker's.
test_fix_review_keeps_the_next_review_edit_with_the_worker() {
  local head dir out rc status_file line
  for head in ordinary private-merge; do
    dir=$(refusal_case "fix-review-$head" C none)
    status_file="$TMP_ROOT/fix-review-$head.status.toon"
    sed -i 's/^    review,awaiting_approval,1,183573$/    review,fix_review,1,183573/; s/^  status: awaiting_approval$/  status: fix_review/' "$status_file"
    [ "$head" = private-merge ] \
      || sed -i "s/^    current_head: .*/    current_head: $(git -C "$dir/repo" rev-parse HEAD)/" "$status_file"
    rc=0
    out=$(run_attach "$dir" "$FIXTURE_TASK" --respond --action fix --findings review-1 \
      --instructions 'The uploader deliberately retries only on 503 because a 4xx is a caller bug and retrying it hides the caller bug; keep that split, and do not reintroduce a blanket retry-all.' 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "a fix-review response handed the next review edit to the pipeline fixer ($head)"
    assert_contains "$out" 'you implement it yourself' "the fix-review refusal did not keep the edit with the worker ($head)"
    : > "$dir/run.stdout"
    run_attach "$dir" "$FIXTURE_TASK" >/dev/null || fail "the reattach was refused ($head)"
    await_status "$dir" "$FIXTURE_TASK" 15 || fail "the fix-review gate was never classified ($head)"
    line=$(status_of "$dir" "$FIXTURE_TASK")
    case "$line" in
      "needs-decision [key=nm-run]: run 01KZRQJJ2JX66ECFBTNPKPSKGH parked at review (fix_review)"*) ;;
      *) fail "fix-review was not reported as the review gate ($head), got: $line" ;;
    esac
    if [ "$head" = private-merge ]; then
      assert_contains "$line" 'keep both copies' "the private-merge gate did not preserve both copies"
    else
      assert_not_contains "$line" 'unpublished commits' "an ordinary fix-review head was reported as pipeline-owned"
    fi
  done
  pass "attach: at fix-review on ordinary and private-merge heads the next review edit stays with the worker"
}

test_monitoring_return
test_monitoring_counterexamples
test_every_appended_line_is_stamped
test_scripts_are_shellcheck_clean() {
  command -v shellcheck >/dev/null 2>&1 || { pass "shellcheck not installed, skipping"; return; }
  shellcheck "$ATTACH" >/dev/null 2>&1 || fail "bin/fm-nm-attach.sh is not shellcheck-clean"
  pass "bin/fm-nm-attach.sh is shellcheck-clean"
}

test_returns_immediately_while_the_hold_still_blocks
test_the_hold_uses_a_long_wait_and_the_pinned_intent
test_the_conversation_reaches_a_no_mistakes_that_knows_the_flag
test_an_older_no_mistakes_runs_without_the_conversation
test_every_run_carries_the_decisions_record
test_a_task_with_no_decisions_sends_an_empty_record
test_refuses_a_damaged_decisions_record
test_every_run_carries_the_main_test_overrides_record
test_a_task_with_no_overrides_sends_an_empty_record
test_an_old_main_tests_stop_hands_the_worker_the_runs_own_protocol
test_await_hands_decision_record_findings_to_the_worker
test_the_recorded_pid_is_the_hold_even_with_job_control_on
test_the_wait_is_overridable
test_a_parked_gate_opens_a_keyed_decision
test_a_passed_run_closes_the_key
test_a_failed_run_replaces_the_key_with_a_blocker
test_an_elapsed_wait_is_a_declared_pause
test_an_unreachable_daemon_blocks_under_its_own_key
test_another_branchs_run_is_never_reported_as_this_task
test_no_run_at_all_blocks_rather_than_pausing
test_a_killed_follower_still_reports
test_a_vanished_tool_still_reports
test_refuses_an_off_branch_working_directory
test_refuses_outside_a_git_worktree
test_refuses_a_second_live_attach
test_a_dead_marker_does_not_block_a_fresh_attach
test_refuses_an_oversized_intent_with_the_measured_size
test_an_intent_at_the_limit_is_accepted
test_the_intent_cap_stays_under_the_kernels_argv_limit
test_refuses_yes_in_a_respond
test_refuses_a_fix_round_with_no_substantive_instructions
test_a_substantive_fix_round_is_sent_and_closes_the_gate
test_rejects_an_unknown_argument
test_await_hands_a_captain_driven_worker_its_parked_review
test_await_routes_an_ordinary_worker_to_firstmate
test_await_with_no_live_hold_reports_the_latest_result
test_await_bound_reports_a_hold_still_running
test_an_await_after_a_worker_wake_claims_that_hold
test_a_second_await_after_the_answer_does_not_ask_again
test_await_keeps_reviewer_questions_with_their_one_owner
test_await_rejects_anything_but_max
test_the_gate_denies_every_raw_attach_form
test_the_gate_leaves_the_read_only_subcommands_alone
test_the_gate_never_denies_the_wrapper_itself
test_the_denial_names_the_exact_wrapper_command
test_the_fix_instructions_only_mode_allows_the_raw_attach
test_the_transport_denies_on_the_claude_payload
test_the_transport_denies_on_the_grok_payload
test_a_refused_launch_is_never_reported_as_the_earlier_gate
test_a_refused_respond_is_never_reported_as_the_same_gate
test_a_reattach_by_the_submitted_commit_still_reports_its_gate
test_ordinary_supersession_carries_no_custody_warning
test_await_checks_custody_before_directing_a_review_fix
test_an_elapsed_wait_is_never_a_refusal
test_a_review_fix_is_never_handed_to_the_pipeline_fixer
test_a_review_approve_is_pinned_to_the_live_step
test_a_response_to_a_gate_that_moved_is_refused
test_fix_review_keeps_the_next_review_edit_with_the_worker
test_a_merge_conflict_hands_the_worker_the_runs_own_protocol
test_a_merge_commit_not_taken_reaches_the_worker
test_a_taken_merge_commit_is_not_custody
test_a_pr_text_request_during_docs_reaches_the_worker_and_the_hold_carries_on
test_a_pr_text_request_nobody_answers_keeps_one_hold_waiting
test_a_cleared_pr_text_request_on_a_live_run_attaches_again
test_a_run_started_without_the_setting_is_still_reattached
test_pr_text_with_ai_credit_lines_is_never_sent
test_an_older_no_mistakes_is_not_handed_the_pr_text_flag
test_scripts_are_shellcheck_clean
