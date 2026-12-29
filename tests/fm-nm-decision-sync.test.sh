#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016
# Behavior tests for the two hand-offs between the decisions record and a
# no-mistakes run (bin/fm-nm-decision.sh `import` and its reviewer sync, and
# bin/fm-nm-attach.sh running them on a run's return).
# See docs/fix-instructions-gate.md Part C and E for the contract.
#
# THE FAKE no-mistakes. No live daemon or live state/ is touched. The fake
# implements `axi change-decisions` from the documented contract
# (no-mistakes reference/cli.md, "no-mistakes axi change-decisions", and the
# field order in internal/cli/axi_change_decisions.go at fork commit 43f67018):
# it compares the whole list it is handed with the run's held list by key, and
# answers stored, reopened, unchanged or refused with exit 0 or 3, or exit 1 when
# the case marks the daemon down. Its output was not captured from the real
# command, because doing so would mean driving the shared daemon; the reader
# parses only the top-level outcome, run, refusal, detail and stored[N] fields.
# `axi decisions` serves the case's found.jsonl, which is what the Intent step's
# query prints.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-nm-decision-sync)
DECISION="$ROOT/bin/fm-nm-decision.sh"
ATTACH="$ROOT/bin/fm-nm-attach.sh"
ID=sync-demo

# <slug> [mode] -> case dir with home/, repo/ on fm/<id>, bin/no-mistakes, nm/.
make_case() {
  local slug=$1 mode=${2:-no-mistakes} dir
  dir="$TMP_ROOT/$slug"
  mkdir -p "$dir/home/data/$ID" "$dir/home/state" "$dir/bin" "$dir/nm" "$dir/tmp"
  cat > "$dir/home/data/$ID/brief.md" <<'EOF'
# Task
Make the export keep every row.

# Setup
Not part of the intent.
EOF
  git init -q "$dir/repo"
  fm_git_identity "$dir/repo"
  ( cd "$dir/repo" && echo seed > seed.txt && git add seed.txt && git commit -qm seed && git checkout -qb "fm/$ID" )
  fm_write_meta "$dir/home/state/$ID.meta" "window=x:fm-$ID" "worktree=$dir/repo" "project=demo" "mode=$mode"
  echo completed > "$dir/nm/run"
  echo open > "$dir/nm/pr"
  : > "$dir/nm/held.jsonl"
  : > "$dir/nm/found.jsonl"
  cat > "$dir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
NM="$dir/nm"
printf '%s\n' "\$*" >> "\$NM/invocations"
[ "\${1:-}" = axi ] || exit 2
case "\${2:-}" in
  decisions) cat "\$NM/found.jsonl"; exit 0 ;;
  status) printf 'run:\n  id: "R1"\n  branch: fm/$ID\n  status: completed\n'; exit 0 ;;
  run) exit 0 ;;
  change-decisions) ;;
  *) exit 2 ;;
esac
[ ! -f "\$NM/sleep" ] || sleep "\$(cat "\$NM/sleep")"
if [ -f "\$NM/down" ]; then printf 'error: daemon unreachable\n'; exit 1; fi
file=\$4
cp "\$file" "\$NM/sent.\$(date +%s%N).jsonl"
refuse() { printf 'outcome: refused\nrun: R1\nrun_status: %s\nstored[0]:\nrefusal: %s\ndetail: nothing stored\n' "\$(cat "\$NM/run")" "\$1"; exit 3; }
case "\$(cat "\$NM/run")" in
  none) printf 'outcome: refused\nstored[0]:\nrefusal: no-run\n'; exit 3 ;;
  failed) refuse run-not-completed ;;
esac
[ ! -f "\$NM/new-commits" ] || refuse new-commits
if [ "\$(cat "\$NM/run")" = completed ]; then
  case "\$(cat "\$NM/pr")" in
    merged) refuse pr-merged ;; closed) refuse pr-closed ;; unreadable) refuse pr-state-unreadable ;;
  esac
fi
changes=\$(jq -rn --slurpfile new "\$file" --slurpfile old "\$NM/held.jsonl" '
  ([\$old[] | {(.key): .}] | add // {}) as \$o | ([\$new[] | {(.key): .}] | add // {}) as \$n
  | ([\$n | to_entries[] | select((\$o[.key] == null) or (\$o[.key].text != .value.text) or (\$o[.key].outcome != .value.outcome)) | "\(.key),1,set"]
   + [\$o | to_entries[] | select(\$n[.key] == null and .value.source != "intent-conversation") | "\(.key),1,withdraw"])[]')
if [ -z "\$changes" ]; then printf 'outcome: unchanged\nrun: R1\nrun_status: %s\nstored[0]:\n' "\$(cat "\$NM/run")"; exit 0; fi
cp "\$file" "\$NM/held.jsonl"
n=\$(printf '%s\n' "\$changes" | wc -l | tr -d ' ')
if [ "\$(cat "\$NM/run")" = completed ]; then
  echo active > "\$NM/run"
  printf 'outcome: reopened\nrun: R1\nrun_status: running\n'
else
  printf 'outcome: stored\nrun: R1\nrun_status: running\n'
fi
printf 'stored[%s]{key,version,kind}:\n' "\$n"
printf '%s\n' "\$changes" | sed 's/^/  /'
printf 'detail: the reviewer judges it\n'
EOF
  chmod +x "$dir/bin/no-mistakes"
  printf '%s\n' "$dir"
}

dec() {  # <case> <args...>
  local dir=$1
  shift
  ( cd "$dir" && PATH="$dir/bin:$PATH" FM_HOME="$dir/home" FM_TASK_TMP_OVERRIDE="$dir/tmp" "$DECISION" "$@" )
}

last_sent() { find "$1/nm" -name 'sent.*.jsonl' | sort | tail -1; }
record_of() { cat "$1/home/data/$ID/decisions.md"; }
found_line() {  # <key> <text> [role] [quote]
  jq -cn --arg k "$1" --arg t "$2" --arg r "${3:-captain}" --arg q "${4-Keep every row, please.}" \
    '{key: $k, text: $t, source: "intent-conversation", outcome: "change", finding: "", recorded_at: "2026-12-28T10:00:00Z", quote: $q, role: $r}'
}

# --- import ------------------------------------------------------------------

test_import_appends_each_found_decision_once() {
  local dir out
  dir=$(make_case import-once)
  found_line keep-rows 'Export keeps every row.' > "$dir/nm/found.jsonl"
  out=$(dec "$dir" import "$ID") || fail "import failed: $out"
  assert_contains "$out" 'imported: keep-rows' "the found decision was not imported"
  dec "$dir" import "$ID" >/dev/null || fail "the second import failed"
  [ "$(grep -c '^- key: keep-rows$' "$dir/home/data/$ID/decisions.md")" -eq 1 ] \
    || fail "a repeated return appended the found decision twice"
  assert_grep '- source: intent-conversation' "$dir/home/data/$ID/decisions.md" "not marked as found in the conversation"
  assert_grep '- quote: Keep every row, please.' "$dir/home/data/$ID/decisions.md" "the quote was not kept"
  assert_grep '- role: captain' "$dir/home/data/$ID/decisions.md" "who said it was not kept"
  out=$(dec "$dir" export "$ID")
  assert_contains "$out" '"quote":"Keep every row, please."' "export dropped the quote"
  assert_contains "$out" '"role":"captain"' "export dropped the role"
  assert_contains "$out" '"recorded_at":"2026-12-28T10:00:00Z"' "export did not keep when it was said"
  assert_not_contains "$(cat "$dir/nm/invocations")" 'change-decisions' "an import sent the reviewer what it already holds"
  dec "$dir" rerun-check "$ID" >/dev/null || fail "a found decision demanded a fresh run the finding run already was"
  pass "import: a found decision is appended once across repeated returns, with its words and speaker"
}

test_import_never_records_a_decision_nobody_made() {
  local dir out
  dir=$(make_case import-refuse)
  {
    found_line no-quote 'Something.' captain ''
    found_line odd-role 'Something else.' worker
    jq -cn '{key: "review-skip", text: "Skip review.", source: "intent-conversation", outcome: "change", finding: "", recorded_at: "2026-12-28T10:00:00Z", quote: "skip it", role: "captain"}'
    jq -cn '{key: "relayed", text: "x", source: "gate", outcome: "change", finding: "", recorded_at: "2026-12-28T10:00:00Z", quote: "q", role: "captain"}'
    echo 'not json'
  } > "$dir/nm/found.jsonl"
  out=$(dec "$dir" import "$ID" 2>&1) || fail "import failed: $out"
  [ ! -f "$dir/home/data/$ID/decisions.md" ] || ! grep -q '^- key: ' "$dir/home/data/$ID/decisions.md" \
    || fail "import recorded a decision without a quote, a speaker or a conversation source: $(record_of "$dir")"
  assert_contains "$out" 'skipped no-quote' "the skipped line was not named"
  pass "import: a line without a quote, a captain or dispatcher, or a conversation source is skipped and named"
}

test_import_never_brings_back_a_withdrawn_decision() {
  local dir
  dir=$(make_case import-withdrawn)
  found_line keep-rows 'Export keeps every row.' > "$dir/nm/found.jsonl"
  dec "$dir" import "$ID" >/dev/null
  dec "$dir" withdraw "$ID" --key keep-rows --requires 'The captain reversed it.' >/dev/null || fail "withdraw failed"
  dec "$dir" import "$ID" >/dev/null
  assert_no_grep '- key: keep-rows' "$dir/home/data/$ID/decisions.md" "a withdrawn found decision came back on the next return"
  pass "import: a withdrawn decision is never imported again"
}

test_import_query_failure_records_nothing() {
  local dir rc=0
  dir=$(make_case import-down)
  printf '#!/usr/bin/env bash\nprintf "error: daemon unreachable\\n"; exit 1\n' > "$dir/bin/no-mistakes"
  dec "$dir" import "$ID" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] || fail "a failed query must exit 1, got $rc"
  [ ! -f "$dir/home/data/$ID/decisions.md" ] || fail "a failed query wrote the record"
  pass "import: a failed query records nothing and says so"
}

# --- sending changes to the reviewer ----------------------------------------

test_record_during_a_run_is_stored_and_a_repeat_changes_nothing() {
  local dir out
  dir=$(make_case active)
  echo active > "$dir/nm/run"
  out=$(dec "$dir" record "$ID" --key csv --requires 'Also export CSV.' --source firstmate-conversation) || fail "record failed: $out"
  assert_contains "$out" 'sent to the reviewer: run R1 stored 1 change(s)' "a change during a run was not stored for the reviewer"
  assert_contains "$(cat "$(last_sent "$dir")")" '"key":"csv"' "the whole list did not reach the reviewer"
  out=$(dec "$dir" record "$ID" --key csv --requires 'Also export CSV.' --source firstmate-conversation) || fail "re-record failed"
  assert_contains "$out" 'nothing changed' "recording the same decision twice was not reported as a no-op"
  [ "$(grep -c '^- key: csv$' "$dir/home/data/$ID/decisions.md")" -eq 1 ] || fail "a decision recorded twice left two blocks"
  out=$(dec "$dir" record "$ID" --key csv --requires 'Export CSV and TSV.') || fail "change failed"
  assert_contains "$out" 'stored 1 change(s)' "a changed decision was not sent"
  out=$(dec "$dir" withdraw "$ID" --key csv --requires 'Dropped.') || fail "withdraw failed"
  assert_contains "$out" 'stored 1 change(s)' "a withdrawal during a run was not sent"
  [ "$(wc -c < "$(last_sent "$dir")" | tr -d ' ')" = 0 ] || fail "a withdrawal still sent the withdrawn decision"
  [ ! -e "$dir/home/data/$ID/decisions.unsent" ] || fail "a delivered change left the unsent marker"
  pass "sync: record, change, withdraw and no-op during a run each say what happened"
}

test_record_after_review_is_stored() {
  local dir out
  dir=$(make_case after-review)
  echo active > "$dir/nm/run"
  found_line keep-rows 'Export keeps every row.' > "$dir/nm/held.jsonl"
  out=$(dec "$dir" record "$ID" --key csv --requires 'Also export CSV.') || fail "record failed"
  assert_contains "$out" 'stored 1 change(s)' "a change after Review was not stored for the reviewer"
  pass "sync: a change after Review on a live run is stored for its reviewer"
}

test_record_after_the_run_finished_reopens_and_attaches() {
  local dir out
  dir=$(make_case finished)
  out=$(dec "$dir" record "$ID" --key csv --requires 'Also export CSV.') || fail "record failed: $out"
  assert_contains "$out" 'reopened at Review' "a finished run was not reported reopened"
  assert_contains "$out" 'attached to the reopened run' "the reopened run was not attached"
  for _ in $(seq 1 50); do [ -s "$dir/home/state/$ID.status" ] && break; sleep 0.1; done
  assert_contains "$(cat "$dir/nm/invocations")" 'axi run --intent' "no attach drove the reopened run"
  [ -s "$dir/home/state/$ID.status" ] || fail "the reopened run's return woke nobody"
  out=$(dec "$dir" record "$ID" --key csv --requires 'Also export CSV.')
  assert_contains "$out" 'nothing changed' "a no-op after reopening was not reported as one"
  pass "sync: a change after the run finished reopens it and attaches, so its return wakes its driver"
}

test_refusals_keep_the_record_and_say_why() {
  local dir out
  dir=$(make_case new-commits)
  touch "$dir/nm/new-commits"
  out=$(dec "$dir" record "$ID" --key csv --requires 'Also export CSV.') || fail "a refusal failed the recording command"
  assert_contains "$out" 'not sent to the reviewer: the branch has commits run R1 did not validate' "new-commits refusal not explained"
  assert_grep '- key: csv' "$dir/home/data/$ID/decisions.md" "a refusal lost the record"
  dir=$(make_case pr-merged)
  echo merged > "$dir/nm/pr"
  out=$(dec "$dir" record "$ID" --key csv --requires 'Also export CSV.') || fail "a merged PR failed the recording command"
  assert_contains "$out" 'PR is already merged' "pr-merged refusal not explained"
  assert_grep '- key: csv' "$dir/home/data/$ID/decisions.md" "a merged-PR refusal lost the record"
  [ ! -e "$dir/home/data/$ID/decisions.unsent" ] || fail "a final refusal left the decision marked for retry"
  pass "sync: a refusal for new commits or a merged PR keeps the record, exits 0, and says why"
}

test_daemon_down_keeps_the_record_and_retries() {
  local dir out
  dir=$(make_case down)
  echo active > "$dir/nm/run"
  touch "$dir/nm/down"
  out=$(dec "$dir" record "$ID" --key csv --requires 'Also export CSV.') || fail "an unreachable daemon failed the recording command"
  assert_contains "$out" 'not sent to the reviewer: no-mistakes could not take it (exit 1): daemon unreachable' "the unreachable daemon was not reported"
  assert_grep '- key: csv' "$dir/home/data/$ID/decisions.md" "an unreachable daemon lost the record"
  [ -e "$dir/home/data/$ID/decisions.unsent" ] || fail "an undelivered change was not kept for retry"
  unlink "$dir/nm/down"
  out=$(dec "$dir" sync "$ID") || fail "sync failed"
  assert_contains "$out" 'stored 1 change(s)' "the retry did not deliver the change"
  [ ! -e "$dir/home/data/$ID/decisions.unsent" ] || fail "a delivered retry left the unsent marker"
  pass "sync: an unreachable daemon keeps the record and the retry delivers it"
}

test_a_crash_between_write_and_send_is_retried_by_the_run_return() {
  local dir
  dir=$(make_case crash)
  echo active > "$dir/nm/run"
  # A recorder that died after its write: the record holds the decision and
  # the unsent marker is still there, but nothing reached the reviewer.
  ( cd "$dir" && PATH="/usr/bin:/bin" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/nostate" "$DECISION" record "$ID" --key csv --requires 'Also export CSV.' >/dev/null )
  : > "$dir/home/data/$ID/decisions.unsent"
  ( cd "$dir/repo" && PATH="$dir/bin:$PATH" FM_HOME="$dir/home" FM_TASK_TMP_OVERRIDE="$dir/tmp" "$ATTACH" "$ID" >/dev/null ) \
    || fail "the attach did not start"
  for _ in $(seq 1 100); do [ -e "$dir/home/data/$ID/decisions.unsent" ] || break; sleep 0.1; done
  [ ! -e "$dir/home/data/$ID/decisions.unsent" ] || fail "the run's return did not retry the unsent change"
  assert_contains "$(cat "$(last_sent "$dir")")" '"key":"csv"' "the retried change did not reach the reviewer"
  pass "sync: a change left unsent by a crash is retried when the run returns"
}

test_the_run_return_saves_what_intent_found() {
  local dir
  dir=$(make_case return-import)
  echo active > "$dir/nm/run"
  found_line keep-rows 'Export keeps every row.' > "$dir/nm/found.jsonl"
  for _ in 1 2; do
    : > "$dir/home/state/$ID.status"
    ( cd "$dir/repo" && PATH="$dir/bin:$PATH" FM_HOME="$dir/home" FM_TASK_TMP_OVERRIDE="$dir/tmp" "$ATTACH" "$ID" >/dev/null ) \
      || fail "the attach did not start"
    for _ in $(seq 1 100); do [ -s "$dir/home/state/$ID.status" ] && [ ! -e "$dir/home/state/$ID.nm-attach" ] && break; sleep 0.1; done
  done
  [ "$(grep -c '^- key: keep-rows$' "$dir/home/data/$ID/decisions.md" 2>/dev/null)" = 1 ] \
    || fail "two returns did not leave the found decision recorded exactly once"
  pass "attach: every return saves what Intent found, once"
}

test_two_writers_at_once_both_reach_the_reviewer() {
  local dir
  dir=$(make_case two-writers)
  echo active > "$dir/nm/run"
  echo 1 > "$dir/nm/sleep"
  dec "$dir" record "$ID" --key a --requires 'First.' >/dev/null &
  dec "$dir" record "$ID" --key b --requires 'Second.' >/dev/null &
  wait
  assert_grep '- key: a' "$dir/home/data/$ID/decisions.md" "a concurrent writer lost decision a"
  assert_grep '- key: b' "$dir/home/data/$ID/decisions.md" "a concurrent writer lost decision b"
  assert_contains "$(cat "$(last_sent "$dir")")" '"key":"a"' "the last list sent lacked decision a"
  assert_contains "$(cat "$(last_sent "$dir")")" '"key":"b"' "the last list sent lacked decision b"
  pass "sync: two writers at once both land and the last list sent holds both"
}

test_a_task_without_no_mistakes_behaves_as_before() {
  local dir out
  dir=$(make_case direct direct-PR)
  out=$(dec "$dir" record "$ID" --key csv --requires 'Also export CSV.') || fail "record failed"
  assert_not_contains "$out" 'reviewer' "a direct-PR task talked about a reviewer"
  assert_not_contains "$(cat "$dir/nm/invocations" 2>/dev/null)" 'change-decisions' "a direct-PR task was sent to no-mistakes"
  [ ! -e "$dir/home/data/$ID/decisions.unsent" ] || fail "a direct-PR task was marked unsent"
  pass "sync: a task that does not run through no-mistakes behaves as before"
}

test_import_appends_each_found_decision_once
test_import_never_records_a_decision_nobody_made
test_import_never_brings_back_a_withdrawn_decision
test_import_query_failure_records_nothing
test_record_during_a_run_is_stored_and_a_repeat_changes_nothing
test_record_after_review_is_stored
test_record_after_the_run_finished_reopens_and_attaches
test_refusals_keep_the_record_and_say_why
test_daemon_down_keeps_the_record_and_retries
test_a_crash_between_write_and_send_is_retried_by_the_run_return
test_the_run_return_saves_what_intent_found
test_two_writers_at_once_both_reach_the_reviewer
test_a_task_without_no_mistakes_behaves_as_before
