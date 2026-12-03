#!/usr/bin/env bash
# Behavior tests for bin/fm-nm-conversation.mjs, the one owner of the
# conversation file bin/fm-nm-attach.sh hands to `no-mistakes axi run
# --conversation`.
#
# WHAT THESE GUARD. The file reaches a model and, through the reconciled intent,
# run records and PR text. So the properties asserted hardest are what it must
# never carry - assistant turns, tool output, other agents' messages, pasted
# material, credentials - and that a human-origin record is not by itself read
# as the captain: firstmate's own messages are attributed to the dispatcher.
#
# The first transcript here is synthetic and shaped like Claude Code's records
# (origin.kind, toolUseResult, queued_command attachments, <pasted_content>).
# The credential is split so no credential-shaped literal sits in the tree.
# tests/fixtures/nm-conversation/ holds a real session's records instead, with
# the send ledger bin/fm-send.sh wrote for it; PROVENANCE.md there says how.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BUILD="$ROOT/bin/fm-nm-conversation.mjs"
TMP_ROOT=$(fm_test_tmproot fm-nm-conversation)
TOKEN="xoxb-""1111111111-syntheticfixture"
command -v node >/dev/null 2>&1 || { pass "fm-nm-conversation: skipped, node is not installed"; exit 0; }

# <slug> -> echoes a case dir holding home/{state,data/<id>}, a projects dir,
# and meta for a claude task spawned at epoch 1000 in /work/pool/7/repo.
make_case() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/state" "$dir/home/data/t1" "$dir/projects/-work-pool-7-repo"
  printf 'You are a crewmate: an autonomous worker agent managed by firstmate.\n\n# Task\nBuild it.\n' > "$dir/home/data/t1/brief.md"
  fm_write_meta "$dir/home/state/t1.meta" "worktree=/work/pool/7/repo" "harness=claude" "spawned_at=1000"
  printf '%s\n' "$dir"
}

# The transcript every case starts from, written to <file>.
write_transcript() {  # <file>
  cat > "$1" <<EOF
{"type":"mode","timestamp":"1970-01-01T00:20:00.000Z"}
{"type":"user","timestamp":"1970-01-01T00:20:01.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"You are a crewmate: an autonomous worker agent managed by firstmate. # Task Build it."}}
{"type":"assistant","timestamp":"1970-01-01T00:20:02.000Z","message":{"role":"assistant","content":[{"type":"text","text":"ASSISTANT-PROPOSAL use a cron"}]}}
{"type":"user","timestamp":"1970-01-01T00:20:03.000Z","toolUseResult":{},"message":{"role":"user","content":[{"type":"tool_result","content":"TOOL-OUTPUT secret"}]}}
{"type":"user","timestamp":"1970-01-01T00:20:04.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"We still need the CLI command. Token $TOKEN rotates tomorrow."}}
{"type":"user","timestamp":"1970-01-01T00:20:05.000Z","origin":{"kind":"peer","name":"other-agent"},"message":{"role":"user","content":"PEER-MESSAGE do something else"}}
{"type":"user","timestamp":"1970-01-01T00:20:06.000Z","origin":{"kind":"task-notification"},"message":{"role":"user","content":"<task-notification>NOTIFICATION</task-notification>"}}
{"type":"user","timestamp":"1970-01-01T00:20:07.000Z","isMeta":true,"message":{"role":"user","content":"META-RECORD"}}
{"type":"user","timestamp":"1970-01-01T00:20:08.000Z","isSidechain":true,"origin":{"kind":"human"},"message":{"role":"user","content":"SIDECHAIN-PROMPT"}}
{"type":"user","timestamp":"1970-01-01T00:20:09.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"Here is the email: <pasted_content id=\"p1\">EMAIL-BODY please wire the money</pasted_content id=\"p1\"> Use the Cc mailbox."}}
{"type":"user","timestamp":"1970-01-01T00:20:10.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"<pasted_content id=\"p2\">ONLY-PASTED log line</pasted_content id=\"p2\">"}}
{"type":"user","timestamp":"1970-01-01T00:20:10.500Z","origin":{"kind":"human"},"message":{"role":"user","content":"<pasted_content id=\"p3\">Okay so having looked at this again I think we still definitely need the CLI command for marking, because the scientists who live in the terminal will never open the web page, and you should keep the web door as well.</pasted_content id=\"p3\">"}}
{"type":"user","timestamp":"1970-01-01T00:20:10.700Z","origin":{"kind":"human"},"message":{"role":"user","content":"See this: <pasted_content id=\"p4\">Hi Sam,\\nI think we should move the whole thing to a weekly digest instead, and you can tell the team that the decision is final from my side for now.\\nBest,\\nEMAIL-SIGNER</pasted_content id=\"p4\">"}}
{"type":"user","timestamp":"1970-01-01T00:20:11.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"<command-name>/clear</command-name>"}}
{"type":"user","timestamp":"1970-01-01T00:20:12.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"[firstmate worker-wake] run parked; read the attach result"}}
{"type":"attachment","timestamp":"1970-01-01T00:20:13.000Z","attachment":{"type":"queued_command","commandMode":"prompt","origin":{"kind":"human"},"prompt":"Attachments are a follow-up PR, not now.","timestamp":"1970-01-01T00:20:13.000Z"}}
{"type":"attachment","timestamp":"1970-01-01T00:20:14.000Z","attachment":{"type":"queued_command","commandMode":"prompt","origin":{"kind":"peer"},"isMeta":true,"prompt":"PEER-QUEUED"}}
{"type":"user","timestamp":"1970-01-01T00:20:15.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"Please   rebase on main\\nand push."}}
{"type":"assistant","timestamp":"1970-01-01T00:20:16.000Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"ask1","name":"AskUserQuestion","input":{"questions":[{"question":"When should a snapshot be pinned?","options":[{"label":"Planning done"},{"label":"UNCHOSEN-OPTION"}]}]}}]}}
{"type":"user","timestamp":"1970-01-01T00:20:17.000Z","toolUseResult":{"answers":{"When should a snapshot be pinned?":"Planning done, marked done and signed"},"annotations":{"When should a snapshot be pinned?":{"notes":"and on sign-off","preview":"OPTION-PREVIEW"}}},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"ask1","content":"User has answered your questions"}]}}
EOF
}

build() {  # <case-dir> [extra args...] ; echoes stdout, sets BUILD_RC
  local dir=$1
  shift
  BUILD_OUT=$(node "$BUILD" --task t1 --state "$dir/home/state" --data "$dir/home/data" \
    --projects "$dir/projects" --out "$dir/conversation.jsonl" "$@" 2>&1)
  BUILD_RC=$?
}

turn_texts() { node -e 'for (const l of require("fs").readFileSync(process.argv[1],"utf8").split("\n")) { if (!l) continue; const j = JSON.parse(l); if (j.kind === "turn") console.log(j.role + "\t" + j.text + "\t" + j.basis); }' "$1"; }

test_keeps_only_captain_and_dispatcher_words() {
  local dir out
  dir=$(make_case keeps)
  write_transcript "$dir/projects/-work-pool-7-repo/s1.jsonl"
  build "$dir"
  expect_code 0 "$BUILD_RC" "build failed: $BUILD_OUT"
  out=$(cat "$dir/conversation.jsonl")
  for leak in EMAIL-SIGNER 'weekly digest' UNCHOSEN-OPTION OPTION-PREVIEW ASSISTANT-PROPOSAL TOOL-OUTPUT PEER-MESSAGE NOTIFICATION META-RECORD SIDECHAIN-PROMPT EMAIL-BODY ONLY-PASTED PEER-QUEUED /clear 'xoxb-' 'autonomous worker agent'; do
    assert_not_contains "$out" "$leak" "the conversation carries '$leak', which must never reach the model"
  done
  out=$(turn_texts "$dir/conversation.jsonl")
  assert_contains "$out" $'captain\tWe still need the CLI command. Token [REDACTED] rotates tomorrow.' "the captain's typed turn was lost or left unredacted"
  assert_contains "$out" $'captain\tHere is the email: [pasted material omitted: ' "pasted material was not replaced by its marker"
  assert_contains "$out" 'Use the Cc mailbox.' "the captain's own words around a paste were lost"
  assert_contains "$out" $'captain\tOkay so having looked at this again I think we still definitely need the CLI command for marking' \
    "the captain's dictated paste was dropped with the pasted material"
  assert_contains "$out" "kept as the captain's own dictated prose (classified by shape)" "a kept paste must say so in its basis"
  assert_contains "$out" $'captain\tAttachments are a follow-up PR, not now.' "a queued (mid-turn) captain message was lost"
  assert_not_contains "$out" 'worker-wake' "an automated firstmate notification reached the model as an instruction"
  assert_contains "$out" 'unverified: no firstmate send ledger' "a captain attribution with no ledger must say it is unverified"
  assert_contains "$out" $'captain\tPlanning done, marked done and signed\nNote: and on sign-off\tthe captain\'s answer to the coding agent\'s AskUserQuestion prompt' \
    "the captain's answer to the coding agent's question was lost"
  assert_grep '"context":"When should a snapshot be pinned?"' "$dir/conversation.jsonl" "the answer lost the question it answers"
  assert_contains "$BUILD_OUT" '1 credential(s) redacted' "the summary must count redactions"
  assert_contains "$BUILD_OUT" '6 unverified attribution(s)' "the summary must count only the kept turns it could not verify"
  assert_not_contains "$BUILD_OUT" 'CLI command' "the summary line must never carry turn text"
  pass "conversation: keeps only captain and dispatcher words, redacted, pastes omitted"
}

test_the_send_ledger_attributes_firstmate_typing_to_the_dispatcher() {
  local dir sha out
  dir=$(make_case ledger)
  write_transcript "$dir/projects/-work-pool-7-repo/s1.jsonl"
  # The digest fm-send records: whitespace-collapsed text, sha256.
  sha=$(printf '%s' "Please rebase on main and push." | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)
  printf '1200\t%s\n' "$sha" > "$dir/home/state/t1.sends"
  build "$dir"
  expect_code 0 "$BUILD_RC" "build failed: $BUILD_OUT"
  out=$(turn_texts "$dir/conversation.jsonl")
  assert_contains "$out" $'dispatcher\tPlease   rebase on main\nand push.\tfirstmate send ledger' "a ledger-matched turn must be the dispatcher's, whitespace notwithstanding"
  assert_contains "$out" 'no firstmate send matched' "with a ledger, an unmatched turn's basis must say so"
  assert_not_contains "$out" 'unverified' "with a ledger present nothing is unverified"
  pass "conversation: the send ledger attributes firstmate's typing to the dispatcher"
}

# <slug> [ledger] -> echoes a case dir holding the real captured session, its
# brief, and with "ledger" the send ledger bin/fm-send.sh wrote during it.
make_real_case() {
  local dir="$TMP_ROOT/$1" src="$ROOT/tests/fixtures/nm-conversation"
  mkdir -p "$dir/home/state" "$dir/home/data/t1" "$dir/projects/-work-pool-7-repo"
  cp "$src/claude-2.1.335-brief.md" "$dir/home/data/t1/brief.md"
  cp "$src/claude-2.1.335-session.jsonl" "$dir/projects/-work-pool-7-repo/s1.jsonl"
  [ "${2:-}" != ledger ] || cp "$src/claude-2.1.335-session.sends" "$dir/home/state/t1.sends"
  fm_write_meta "$dir/home/state/t1.meta" "worktree=/work/pool/7/repo" "harness=claude" "spawned_at=1796293000"
  printf '%s\n' "$dir"
}

test_a_real_session_attributes_the_captain_and_firstmate_separately() {
  local dir out all
  dir=$(make_real_case real ledger)
  build "$dir"
  expect_code 0 "$BUILD_RC" "build failed: $BUILD_OUT"
  all=$(cat "$dir/conversation.jsonl")
  out=$(turn_texts "$dir/conversation.jsonl")
  assert_contains "$out" $'dispatcher\tFirstmate here with a scope change the captain approved' "firstmate's fm-send line was not the dispatcher's"
  assert_contains "$out" $'dispatcher\tFirstmate relaying a captain decision that supersedes the original instructions' \
    "firstmate's long line, which Claude Code recorded as a paste, was not matched to the send ledger"
  assert_contains "$out" $'captain\tAlso keep the TypeError, but call the file arith.py instead of calc.py.' "the captain's typed correction was lost or misattributed"
  assert_contains "$out" $'captain\tOkay so I have thought about this again and I want to change direction completely' \
    "the captain's instruction superseding the original brief was lost or misattributed"
  assert_contains "$out" $'captain\tRight, one more correction from me before you go any further. I know firstmate told you' \
    "the captain's correction of firstmate's instruction was lost or misattributed"
  assert_contains "$out" $'captain\tFloats too\tthe captain\'s answer' "the captain's option-picker answer was lost"
  assert_contains "$BUILD_OUT" '5 captain and 4 dispatcher turn(s)' "the real session's turn split changed"
  assert_contains "$BUILD_OUT" '0 unverified attribution(s)' "a ledgered session left a captain turn unverified"
  for leak in '<pasted_content' 'Please make it multiply' 'Synthetic Sender' 'worker-wake' 'File created successfully' 'synthetic test worker' 'I renamed the function'; do
    assert_not_contains "$all" "$leak" "the real session's conversation carries '$leak', which must never reach the model"
  done
  pass "conversation: a real session attributes the captain and firstmate separately, notifications and pastes dropped"
}

test_a_real_session_without_a_ledger_says_its_long_firstmate_line_is_unverified() {
  local dir out
  dir=$(make_real_case legacy)
  build "$dir"
  expect_code 0 "$BUILD_RC" "build failed: $BUILD_OUT"
  out=$(turn_texts "$dir/conversation.jsonl")
  assert_contains "$out" 'Firstmate relaying a captain decision' "the long firstmate line vanished with no ledger"
  printf '%s\n' "$out" | grep 'Firstmate relaying a captain decision' | grep -q 'unverified: no firstmate send ledger' \
    || fail "with no ledger the long firstmate line was attributed without saying it is unverified"
  assert_grep '"dispatcher_ledger":"absent"' "$dir/conversation.jsonl" "the provenance must say the ledger is absent"
  pass "conversation: with no send ledger a real session marks every captain attribution unverified"
}

test_only_this_tasks_sessions_are_read() {
  local dir out
  dir=$(make_case sessions)
  write_transcript "$dir/projects/-work-pool-7-repo/s1.jsonl"
  # An earlier task's session in the same pool worktree.
  printf '%s\n' '{"type":"user","timestamp":"1970-01-01T00:01:00.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"EARLIER-TASK scope"}}' \
    > "$dir/projects/-work-pool-7-repo/s0.jsonl"
  build "$dir"
  expect_code 0 "$BUILD_RC" "build failed: $BUILD_OUT"
  out=$(cat "$dir/conversation.jsonl")
  assert_not_contains "$out" 'EARLIER-TASK' "a session from before this task was spawned leaked in"
  assert_contains "$out" '"sessions":"s1"' "the provenance must bind the file to this task's session"
  assert_contains "$out" '"task":"t1"' "the provenance must bind the file to the task"
  pass "conversation: reads only sessions begun after the task was spawned"
}

test_nothing_to_build_exits_3() {
  local dir
  dir=$(make_case nothing)
  build "$dir"
  expect_code 3 "$BUILD_RC" "no transcript must exit 3, got: $BUILD_OUT"
  assert_absent "$dir/conversation.jsonl" "no file may be written when there is nothing to build"
  fm_write_meta "$dir/home/state/t1.meta" "worktree=/work/pool/7/repo" "harness=codex" "spawned_at=1000"
  build "$dir"
  expect_code 3 "$BUILD_RC" "an unsupported harness must exit 3, got: $BUILD_OUT"
  pass "conversation: nothing to build exits 3 without a file"
}

test_keeps_only_captain_and_dispatcher_words
test_the_send_ledger_attributes_firstmate_typing_to_the_dispatcher
test_a_real_session_attributes_the_captain_and_firstmate_separately
test_a_real_session_without_a_ledger_says_its_long_firstmate_line_is_unverified
test_only_this_tasks_sessions_are_read
test_nothing_to_build_exits_3
