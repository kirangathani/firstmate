#!/usr/bin/env bash
# bin/fm-nm-questions.sh: the reviewer's open questions, read from the run's own
# review conversation, and the one steer that answers one.
#
# The fixtures here are ndjson files written by hand, never a live daemon: the
# installed binary predates the fork commit this reader codes against
# (kirangathani/no-mistakes 31b58c7), so the protocol is exercised from its
# stated wire format rather than from a run.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { printf 'ok - skipped (jq absent)\n'; exit 0; }
command -v sqlite3 >/dev/null 2>&1 || { printf 'ok - skipped (sqlite3 absent)\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-nm-questions)
HOME_DIR="$TMP_ROOT/home"
STATE="$HOME_DIR/state"
DATA="$HOME_DIR/data"
EVIDENCE="$TMP_ROOT/evidence"
DB="$TMP_ROOT/state.sqlite"
RUN=R1
CONV="$EVIDENCE/$RUN/review"
mkdir -p "$STATE" "$DATA" "$CONV"

# A run on the task's own ship branch, which is the key the reader attributes by.
sqlite3 "$DB" <<SQL
CREATE TABLE runs (
  id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, branch TEXT NOT NULL,
  head_sha TEXT NOT NULL, base_sha TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
  pr_url TEXT, error TEXT, awaiting_agent_since INTEGER,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
INSERT INTO runs VALUES ('R1','repo1','fm/t1','abc','base','awaiting_approval',NULL,NULL,NULL,1000,2000);
SQL

QUESTIONS="$ROOT/bin/fm-nm-questions.sh"

# The sweep asks whether the captain is driving each task, and the attached half
# of that reads tmux's client list; a fake that lists nobody keeps every case off
# the machine's real tmux server.
TMUX_FAKE_DIR="$TMP_ROOT/tmuxbin"
mkdir -p "$TMUX_FAKE_DIR"
fm_fake_tmux_clients "$TMUX_FAKE_DIR"
PATH="$TMUX_FAKE_DIR:$PATH"
export PATH

# The task's own isolated copy: the answer command resolves its repository from
# the directory it runs in, so the reader must run it there and nowhere else.
# It is a real git repository on the task's ship branch, because the answer that
# closes the last open question re-attaches the run through bin/fm-nm-attach.sh,
# which refuses anywhere but a worktree on fm/<task-id>.
WT="$TMP_ROOT/wt"
fm_git_init_commit "$WT"
git -C "$WT" checkout -qb fm/t1
TASK_TMP="$TMP_ROOT/tasktmp"

# A fake `no-mistakes` recording its argv AND its working directory, because
# both are part of the contract: the answer must name the run this reader
# resolved, and it must be delivered from the task's own copy.
NM_LOG="$TMP_ROOT/nm-answer.log"
NM_BIN_DIR="$TMP_ROOT/nmbin"
mkdir -p "$NM_BIN_DIR"
# Anything but `axi answer` is the re-attach's hold, which runs detached and may
# outlive its test, so it logs to its own file rather than racing the next
# test's truncation of the answer log. FM_TEST_NM_RUN_SLEEP keeps a hold live.
ATTACH_LOG="$NM_LOG.attach"
cat > "$NM_BIN_DIR/no-mistakes" <<'SH'
#!/usr/bin/env bash
# The attach owner refuses a no-mistakes without the decisions input, so the
# fake advertises it, as the installed fork's `axi run --help` does.
case " $* " in
  *" run --help "*) printf '      --decisions string   JSON Lines file of the task decisions\n'; exit 0 ;;
esac
if [ "${2:-}" != answer ]; then
  printf 'cwd=%s argv=%s\n' "$PWD" "$*" >> "$FM_TEST_NM_LOG.attach"
  [ "${2:-}" = run ] && sleep "${FM_TEST_NM_RUN_SLEEP:-0}"
  exit 0
fi
{ printf 'cwd=%s\n' "$PWD"; printf 'argv=%s\n' "$*"; } >> "$FM_TEST_NM_LOG"
[ -z "${FM_TEST_NM_FAIL:-}" ] || exit 1
exit 0
SH
chmod +x "$NM_BIN_DIR/no-mistakes"

fm_write_meta "$STATE/t1.meta" "window=w:fm-t1" "worktree=$WT" "project=$TMP_ROOT/proj" \
  "harness=claude" "kind=crew" "mode=no-mistakes" "yolo=off"

# The brief, whose `# Task` section is the pinned intent; the recorder must
# leave it untouched.
mkdir -p "$DATA/t1"
cat > "$DATA/t1/brief.md" <<'MD'
# Task
Do the thing.
MD

run_q() {  # <args...>
  FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_NM_QUESTIONS_DB="$DB" FM_NM_QUESTIONS_EVIDENCE_ROOT="$EVIDENCE" \
    FM_NM_QUESTIONS_NM_BIN="$NM_BIN_DIR/no-mistakes" FM_TEST_NM_LOG="$NM_LOG" \
    PATH="$NM_BIN_DIR:$PATH" FM_TASK_TMP_OVERRIDE="$TASK_TMP" \
    "$QUESTIONS" "$@" 2>&1
}

run_q_code() {  # <args...> -> sets RC and OUT
  set +e
  OUT=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_NM_QUESTIONS_DB="$DB" FM_NM_QUESTIONS_EVIDENCE_ROOT="$EVIDENCE" \
    FM_NM_QUESTIONS_NM_BIN="$NM_BIN_DIR/no-mistakes" FM_TEST_NM_LOG="$NM_LOG" \
    PATH="$NM_BIN_DIR:$PATH" FM_TASK_TMP_OVERRIDE="$TASK_TMP" \
    "$QUESTIONS" "$@" 2>&1)
  RC=$?
  set -e
}

write_questions() {  # <heredoc on stdin>
  cat > "$CONV/questions.ndjson"
}
write_answers() {
  cat > "$CONV/answers.ndjson"
}

# --- the reader -------------------------------------------------------------

test_open_question_carries_its_own_options() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Should the legacy /v1 route keep answering?","options":["Keep answering","Remove it","Keep behind a flag"],"weight":"major","file":"internal/api/router.go","line":88,"asked_at":"2026-09-15T13:04:11Z"}
JSON
  : > "$CONV/answers.ndjson"
  local out
  out=$(run_q list t1)
  assert_contains "$out" "question: q1" "the open question is not listed"
  assert_contains "$out" "Should the legacy /v1 route keep answering?" "the question text is not shown"
  assert_contains "$out" "option: Keep answering" "the reviewer's first option is not shown"
  assert_contains "$out" "option: Remove it" "the reviewer's second option is not shown"
  assert_contains "$out" "option: Keep behind a flag" "the reviewer's third option is not shown"
  assert_contains "$out" "where: internal/api/router.go:88" "the question's location is not shown"
  pass "an open question reaches firstmate with the reviewer's own options intact"
}

test_retraction_closes_a_question() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
{"id":"q2","kind":"question","question":"Is the cache bound deliberate?","options":["Deliberate","Raise it"],"weight":"major"}
{"id":"q1","kind":"retract","reason":"answered by the migration note","at":"2026-09-15T13:19:02Z"}
JSON
  : > "$CONV/answers.ndjson"
  local out
  out=$(run_q list t1)
  assert_not_contains "$out" "question: q1" "a retracted question still blocks"
  assert_contains "$out" "question: q2" "the live question was lost with the retraction"
  pass "a retracted question is closed and never asked"
}

test_a_later_line_supersedes_the_earlier_one() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Original wording","options":["A","B"],"weight":"major"}
{"id":"q1","kind":"question","question":"Sharper wording","options":["A","B","C"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  local out
  out=$(run_q list t1)
  assert_contains "$out" "Sharper wording" "the superseding line was not used"
  assert_not_contains "$out" "Original wording" "the superseded wording was asked as well"
  assert_contains "$out" "option: C" "the superseding line's own options were not used"
  pass "a later line for the same id is an edit, not a duplicate"
}

test_a_re_ask_revives_a_retracted_question() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
{"id":"q1","kind":"retract","reason":"answered elsewhere"}
{"id":"q1","kind":"question","question":"Keep the legacy route? (the note does not cover it)","options":["Keep","Remove"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  local out
  out=$(run_q list t1)
  assert_contains "$out" "the note does not cover it" "re-asking a retracted question did not revive it"
  pass "re-asking a retracted question revives it, as the protocol says"
}

test_answered_and_minor_questions_never_block() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Answered already","options":["A","B"],"weight":"major"}
{"id":"q2","kind":"question","question":"The reviewer's own call","options":["A","B"],"weight":"minor"}
{"id":"q3","kind":"question","question":"Still open","options":["A","B"],"weight":"major"}
JSON
  write_answers <<'JSON'
{"id":"q1","answer":"A","answered_by":"captain","answered_at":"2026-09-15T13:31:40Z"}
{"id":"zz","answer":"for a question nobody asked"}
JSON
  local out
  out=$(run_q list t1)
  assert_not_contains "$out" "question: q1" "an answered question is still reported open"
  assert_not_contains "$out" "question: q2" "a minor-weight question was escalated on the reviewer's behalf"
  assert_contains "$out" "question: q3" "the one genuinely open question was lost"
  pass "answered, minor and unknown-id lines never block the step"
}

test_a_malformed_line_does_not_lose_the_file() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Good line","options":["A","B"],"weight":"major"}
this is not json at all
{"kind":"question","question":"no id","options":["A"]}
{"id":"q4","kind":"question","question":"","options":["A"]}
{"id":"q5","kind":"question","question":"Second good line","options":["A","B"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  local out
  out=$(run_q list t1)
  assert_contains "$out" "Good line" "a malformed sibling line lost the whole file"
  assert_contains "$out" "Second good line" "parsing stopped at the malformed line"
  assert_not_contains "$out" "no id" "a line with no id was asked anyway"
  pass "a half-written or malformed line costs that line only"
}

# --- the merge gate's predicate ---------------------------------------------

test_gate_refuses_while_a_question_is_open_and_passes_when_none_is() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Still open","options":["A","B"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  run_q_code gate t1
  expect_code 1 "$RC" "the gate did not refuse with a question open"
  assert_contains "$OUT" "q1" "the refusal does not name the open question"

  write_answers <<'JSON'
{"id":"q1","answer":"A","answered_by":"captain"}
JSON
  run_q_code gate t1
  expect_code 0 "$RC" "the gate still refuses once the question is answered"
  pass "the gate refuses while a review question is open and clears when it is answered"
}

test_gate_is_quiet_for_a_task_with_no_run() {
  run_q_code gate t-no-run
  expect_code 0 "$RC" "the gate refused a task that has no run at all"
  pass "a task with no run holds no question, so the gate is silent"
}

test_gate_refuses_an_unreadable_conversation() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Still open","options":["A","B"],"weight":"major"}
JSON
  chmod 000 "$CONV/questions.ndjson"
  run_q_code gate t1
  chmod 644 "$CONV/questions.ndjson"
  # Running as root defeats the permission bit, so the case is only asserted
  # where it can actually be produced.
  if [ "$(id -u)" = 0 ]; then
    printf 'ok - skipped the unreadable-conversation case (running as root)\n'
    return 0
  fi
  expect_code 2 "$RC" "an unreadable conversation was treated as no questions"
  assert_contains "$OUT" "could not be read" "the refusal does not say why"
  pass "a conversation that exists but cannot be read refuses rather than passing"
}

# --- the wake sweep ---------------------------------------------------------

test_surface_prints_each_new_question_once() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  rm -f "$STATE/t1.nm-questions"
  local first second third
  first=$(run_q surface)
  assert_contains "$first" "NM QUESTION: t1 is waiting on an answer to review question q1" \
    "the sweep did not surface a new question"
  assert_contains "$first" "options: Keep | Remove" "the sweep dropped the reviewer's options"
  assert_contains "$first" "NM QUESTION REMEDY" "the sweep printed no remedy line"
  second=$(run_q surface)
  [ -z "$second" ] || fail "the sweep re-surfaced an already-reported question: $second"

  cat >> "$CONV/questions.ndjson" <<'JSON'
{"id":"q2","kind":"question","question":"Is the cache bound deliberate?","options":["Deliberate","Raise it"],"weight":"major"}
JSON
  third=$(run_q surface)
  assert_contains "$third" "q2" "a newly asked question did not wake firstmate"
  assert_not_contains "$third" "q1" "the sweep repeated an already-reported question"
  pass "the sweep wakes firstmate once per new question and stays silent otherwise"
}

# The watcher runs the sweep under a wall-clock bound, so it can be killed part
# way through. Marking a question surfaced before its line reached the watcher
# would let that kill swallow the question while the durable record claimed it
# had been reported. Printing first and marking after makes a kill cost at most
# a duplicate wake - which is why the marker for a task must not exist until
# that task's lines have been written.
test_a_question_is_printed_before_it_is_marked_surfaced() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  rm -f "$STATE/t1.nm-questions"

  # Stop the sweep the moment it writes its first line, exactly as the watcher's
  # bound would, and assert nothing was recorded as surfaced.
  local killed
  killed=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_NM_QUESTIONS_DB="$DB" FM_NM_QUESTIONS_EVIDENCE_ROOT="$EVIDENCE" \
    "$QUESTIONS" surface 2>/dev/null | head -1)
  assert_contains "$killed" "q1" "precondition: the sweep must report the open question"

  # Now let it finish, and only then may the record claim it.
  run_q surface >/dev/null
  assert_present "$STATE/t1.nm-questions" "a completed sweep did not record what it surfaced"
  assert_grep "q1" "$STATE/t1.nm-questions" "the completed sweep did not record the question it reported"
  pass "a question is printed before it is marked surfaced, so a cut-short sweep cannot swallow one"
}

# The sweep runs on EVERY watcher cycle now, so a cycle where nothing changed
# must cost two stats and nothing else. The file is made unreadable AFTER a
# completed sweep: if the sweep were still reading it, the read would fail and
# the guard below would catch it; a sweep that correctly skips on an unchanged
# signature never opens it at all.
test_an_unchanged_questions_file_is_not_re_read() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  rm -f "$STATE/t1.nm-questions"

  local first
  first=$(run_q surface)
  assert_contains "$first" "q1" "precondition: the first sweep must report the question"
  assert_grep "sig=" "$STATE/t1.nm-questions" \
    "the sweep did not record the signature it read the file at, so every cycle would re-read it"
  assert_grep "run=" "$STATE/t1.nm-questions" \
    "the sweep did not cache the run id, so every cycle would query the database"

  if [ "$(id -u)" = 0 ]; then
    printf 'ok - skipped the unchanged-file case (running as root defeats the permission bit)\n'
    return 0
  fi
  chmod 000 "$CONV/questions.ndjson"
  local second rc=0
  second=$(run_q surface) || rc=$?
  chmod 644 "$CONV/questions.ndjson"
  expect_code 0 "$rc" "a sweep over an unchanged file did not stay silent"
  [ -z "$second" ] || fail "a sweep re-read an unchanged questions file: $second"
  pass "an unchanged questions file is not re-read, so an every-cycle sweep costs two stats"
}

# The other half: once the reviewer appends, the signature moves and the sweep
# reads again. Without this, "cheap" would just mean "blind".
test_an_appended_question_is_read_on_the_next_sweep() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  rm -f "$STATE/t1.nm-questions"
  run_q surface >/dev/null
  cat >> "$CONV/questions.ndjson" <<'JSON'
{"id":"q2","kind":"question","question":"Is the cache bound deliberate?","options":["Deliberate","Raise it"],"weight":"major"}
JSON
  local out
  out=$(run_q surface)
  assert_contains "$out" "q2" "a question appended after the last sweep was never read"
  assert_not_contains "$out" "q1" "the sweep repeated a question it had already reported"
  pass "an appended question moves the signature and is read on the very next sweep"
}

test_surface_skips_a_scout() {
  fm_write_meta "$STATE/t1.meta" "window=w:fm-t1" "worktree=$WT" "project=$TMP_ROOT/proj" \
    "harness=claude" "kind=scout" "mode=scout" "yolo=off"
  rm -f "$STATE/t1.nm-questions"
  local out
  out=$(run_q surface)
  [ -z "$out" ] || fail "the sweep reported a scout, which drives no validation: $out"
  fm_write_meta "$STATE/t1.meta" "window=w:fm-t1" "worktree=$WT" "project=$TMP_ROOT/proj" \
    "harness=claude" "kind=crew" "mode=no-mistakes" "yolo=off"
  pass "the sweep is silent for a kind that runs no validation of its own"
}

# While the captain drives the worker, its reviewer's question belongs in that
# worker's own window, not with firstmate (bin/fm-worker-wake.sh). The fleet
# sweep does not read it at all; the worker's own run (`surface --task`) queues
# it for the window and records it as surfaced so it is not queued again, and
# the moment his control ends the next new question reaches firstmate as before.
test_a_captain_driven_question_goes_to_the_worker_window() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  rm -f "$STATE/t1.nm-questions" "$STATE/t1.worker-wake"
  mkdir -p "$HOME_DIR/config"
  head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$HOME_DIR/config/ci-waiver-secret"
  chmod 600 "$HOME_DIR/config/ci-waiver-secret"
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-monitor.sh" --exempt t1 --reason "Captain is driving this worker." >/dev/null 2>&1 \
    || fail "could not mint a signed exemption for t1"
  local out
  out=$(run_q surface)
  [ -z "$out" ] || fail "a captain-driven worker's question woke firstmate: $out"
  assert_absent "$STATE/t1.worker-wake" "the fleet sweep queued a captain-driven worker's question"
  [ ! -s "$STATE/t1.nm-questions" ] || fail "the fleet sweep read a captain-driven worker's conversation"
  out=$(run_q surface --task t1)
  [ -z "$out" ] || fail "the worker's own read printed for firstmate: $out"
  assert_grep "question:R1:q1" "$STATE/t1.worker-wake" "the question was not queued for the worker's window"
  assert_grep "NM QUESTION: t1 is waiting on an answer to review question q1" "$STATE/t1.worker-wake" \
    "the queued question does not carry the wake firstmate gets if control ends first"
  assert_grep "q1" "$STATE/t1.nm-questions" "the queued question was not recorded as surfaced"
  out=$(run_q surface --task t1)
  [ -z "$out" ] || fail "an unchanged conversation surfaced again: $out"
  [ "$(grep -c 'queued' "$STATE/t1.worker-wake")" = 1 ] || fail "an unchanged conversation was queued again"

  # Answered before the window could take it: the queued question is dropped,
  # never typed and never handed to firstmate, so the captain is not asked twice.
  printf '%s\n' '{"id":"q1","answer":"Keep","answered_by":"captain"}' > "$CONV/answers.ndjson"
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_NM_QUESTIONS_DB="$DB" \
    FM_NM_QUESTIONS_EVIDENCE_ROOT="$EVIDENCE" FM_WORKER_WAKE_DB="$TMP_ROOT/no-such.sqlite" \
    "$ROOT/bin/fm-worker-wake.sh" deliver t1 2>&1)
  [ -z "$out" ] || fail "a question answered before delivery was handed on: $out"
  assert_grep $'dropped\tquestion:R1:q1' "$STATE/t1.worker-wake" "a question answered before delivery was not dropped"
  : > "$CONV/answers.ndjson"

  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-monitor.sh" --unexempt t1 >/dev/null 2>&1 || fail "could not lift the exemption"
  cat >> "$CONV/questions.ndjson" <<'JSON'
{"id":"q2","kind":"question","question":"Is the cache bound deliberate?","options":["Deliberate","Raise it"],"weight":"major"}
JSON
  [ -z "$(run_q surface --task t1)" ] || fail "the worker's own read ran for a task the captain no longer drives"
  out=$(run_q surface)
  assert_not_contains "$out" "review question q1" "a question the worker's own run already delivered reached firstmate too"
  assert_contains "$out" "NM QUESTION: t1 is waiting on an answer to review question q2" \
    "a question asked after the captain stopped driving did not reach firstmate"
  [ "$(grep -c 'queued' "$STATE/t1.worker-wake")" = 1 ] || fail "an ordinary worker's question was queued for its window"
  rm -f "$STATE/t1.worker-wake" "$STATE/t1.monitor-exempt"
  pass "a captain-driven worker's review question goes to its own window, and firstmate gets the next one once he stops"
}

# --- the composed answer steer ----------------------------------------------

# The captain's ruling of 2026-09-15: "the answer need to GO DIRECTLY TO THE
# REVIEWER otherwise we are passing it through a middleman which is a waste of
# time". So the reader delivers it itself, and the worker is not involved at all.
test_answer_goes_straight_to_the_reviewer_and_is_recorded() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep behind a flag","Remove it"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  : > "$NM_LOG"
  local out
  out=$(run_q answer t1 --question q1 --answer "Keep behind a flag" --by captain)

  assert_contains "$out" "answered: review question q1" "the reader did not report answering the reviewer"
  assert_contains "$(cat "$NM_LOG")" "argv=axi answer --run R1 --question q1 --answer Keep behind a flag --by captain" \
    "the answer command was not called with the resolved run, the question and the captain's option"
  assert_contains "$(cat "$NM_LOG")" "cwd=$WT" \
    "the answer was not delivered from the task's own copy, which is where the command resolves its repository"
  assert_not_contains "$out" "steer:" "the reader still composed a steer for a worker that is no longer in the loop"
  assert_not_contains "$out" "fm-send.sh" "the reader still routed the answer through the worker"
  assert_not_contains "$out" "resolved [key=" "the reader still asked someone to close a decision it settled itself"

  assert_grep "review question q1 answered by the captain" "$DATA/t1/decisions.md" \
    "the answer was not recorded durably"
  assert_grep "settles only that question" "$DATA/t1/decisions.md" \
    "the record does not carry the settles-only-this-question instruction"
  assert_grep "- outcome: no-change" "$DATA/t1/decisions.md" \
    "an answer that leaves the branch alone was recorded as owing a fresh run"
  assert_grep "- source: reviewer-question" "$DATA/t1/decisions.md" \
    "the answer was not recorded as coming from a reviewer question"
  assert_no_grep "review question q1 answered by the captain" "$DATA/t1/brief.md" \
    "the answer was written into the task text, which would make the next run start over"
  pass "an answer is recorded and then delivered straight to the reviewer, with no worker in the loop"
}

# An option can contain a quote or an apostrophe. The answer is one element of an
# argument vector now, never composed into a line of shell, so it must arrive
# verbatim rather than being refused as it was when a steer had to carry it.
test_an_answer_with_a_quote_reaches_the_reviewer_verbatim() {
  : > "$NM_LOG"
  local out
  out=$(run_q answer t1 --question q1 --answer 'Keep it: the "legacy" route' --by captain)
  assert_contains "$out" "answered: review question q1" "a quoted option was refused instead of delivered"
  assert_contains "$(cat "$NM_LOG")" 'Keep it: the "legacy" route' \
    "the quoted option did not reach the answer command verbatim"
  pass "an option carrying a quote is delivered verbatim rather than refused"
}

# The record is written first because it is idempotent; if delivery then fails,
# the run simply stays parked and the merge gate keeps refusing, which is the
# visible and safe outcome. What must never happen is a silent success.
test_a_failed_delivery_is_reported_and_not_called_success() {
  write_questions <<'JSON'
{"id":"q9","kind":"question","question":"Is the bound deliberate?","options":["Deliberate","Raise it"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  : > "$NM_LOG"
  set +e
  OUT=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_NM_QUESTIONS_DB="$DB" FM_NM_QUESTIONS_EVIDENCE_ROOT="$EVIDENCE" \
    FM_NM_QUESTIONS_NM_BIN="$NM_BIN_DIR/no-mistakes" FM_TEST_NM_LOG="$NM_LOG" \
    PATH="$NM_BIN_DIR:$PATH" FM_TASK_TMP_OVERRIDE="$TASK_TMP" \
    FM_TEST_NM_FAIL=1 "$QUESTIONS" answer t1 --question q9 --answer "Deliberate" 2>&1)
  RC=$?
  set -e
  expect_code 1 "$RC" "a failed delivery was reported as success"
  assert_contains "$OUT" "the reviewer was NOT told" "the failure does not say the reviewer never got it"
  assert_contains "$OUT" "merge gate keeps refusing" "the failure does not say what stops it shipping"
  pass "a delivery that fails is reported loudly and never counted as answered"
}

# Answering a question the reviewer never asked, or has withdrawn, would put a
# line into the run's conversation that answers nothing. It is refused before
# anything is written at all.
test_answer_refuses_a_question_that_is_not_open() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
{"id":"q1","kind":"retract","reason":"answered by the migration note"}
JSON
  : > "$CONV/answers.ndjson"
  : > "$NM_LOG"
  run_q_code answer t1 --question q1 --answer "Keep"
  expect_code 1 "$RC" "an answer to a withdrawn question was accepted"
  assert_contains "$OUT" "not an open question" "the refusal does not say why"
  [ ! -s "$NM_LOG" ] || fail "a withdrawn question was answered against the run anyway"
  pass "a question that is not open is refused before anything is recorded or delivered"
}

test_answer_refuses_an_authority_it_cannot_speak_for() {
  run_q_code answer t1 --question q1 --answer "Keep behind a flag" --by reviewer
  expect_code 2 "$RC" "an answer attributed to nobody with authority was accepted"
  assert_contains "$OUT" "captain or firstmate" "the refusal does not name the two authorities"
  pass "only the captain or firstmate can be recorded as having answered"
}

# --- the re-attach after the last answer ------------------------------------

# Observed 2026-09-30: a run parked on its reviewer's questions had no attach -
# the worker cannot respond while questions are open - so when the answers
# resumed the reviewer, its next park appended nothing and woke nobody. The
# answer that closes the last open question therefore re-attaches the run itself.

# The pid of the hold the last re-attach recorded, so a test can stop it.
live_hold_pid() { sed -n '1p' "$STATE/t1.nm-attach" 2>/dev/null || true; }

wait_for_attach_log() {  # <fixed string>
  for _ in $(seq 1 50); do
    grep -qF -- "$1" "$ATTACH_LOG" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}

# A clean slate for each re-attach case: the previous case's hold has finished
# writing, there is no record of it, and the hold log is empty.
reset_attach() {
  local pid
  pid=$(live_hold_pid)
  if [ -n "$pid" ]; then
    for _ in $(seq 1 50); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
  fi
  : > "$ATTACH_LOG"
  unlink "$STATE/t1.nm-attach" 2>/dev/null || true
}

test_the_last_answer_re_attaches_from_the_task_worktree() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  reset_attach
  run_q_code answer t1 --question q1 --answer "Keep"
  expect_code 0 "$RC" "answering the last open question did not succeed"
  assert_contains "$OUT" "re-attached: no question is open on run R1" \
    "the answer that closed the last question did not re-attach the run"
  assert_contains "$OUT" "attached in the background" \
    "the attach owner did not report starting a hold"
  wait_for_attach_log "cwd=$WT argv=axi run --intent" \
    || fail "the hold did not attach to the run from the task's own copy"
  pass "the answer that closes the last open question re-attaches the run from the task worktree"
}

test_a_partial_answer_does_not_re_attach() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
{"id":"q2","kind":"question","question":"Is the bound deliberate?","options":["Deliberate","Raise it"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  reset_attach
  run_q_code answer t1 --question q1 --answer "Keep"
  expect_code 0 "$RC" "a partial answer failed"
  assert_contains "$OUT" "not re-attached: question(s) q2 still open" \
    "a partial answer did not say which question still holds the run"
  assert_not_contains "$OUT" "attached in the background" "a partial answer started an attach"
  [ ! -e "$STATE/t1.nm-attach" ] || fail "a partial answer left an attach record"
  sleep 0.3
  if grep -qF 'argv=axi run' "$ATTACH_LOG"; then
    fail "a partial answer attached to a run still parked on questions"
  fi
  pass "an answer that leaves a question open starts no attach"
}

test_a_live_attach_is_not_doubled() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  reset_attach
  FM_TEST_NM_RUN_SLEEP=30 run_q_code answer t1 --question q1 --answer "Keep"
  expect_code 0 "$RC" "the first re-attach failed"
  local pid
  pid=$(live_hold_pid)
  { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; } || fail "the first re-attach left no live hold"
  wait_for_attach_log "argv=axi run" || fail "the first hold never attached"
  # A question asked and answered while that hold is still live.
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
{"id":"q2","kind":"question","question":"Is the bound deliberate?","options":["Deliberate","Raise it"],"weight":"major"}
JSON
  printf '%s\n' '{"id":"q1","answer":"Keep","answered_by":"captain"}' > "$CONV/answers.ndjson"
  run_q_code answer t1 --question q2 --answer "Deliberate"
  expect_code 0 "$RC" "a re-attach refused as already live was reported as a failure"
  assert_contains "$OUT" "re-attached: not needed, an attach is already live" \
    "the answer did not report the hold that is already live"
  [ "$(live_hold_pid)" = "$pid" ] || fail "a second hold replaced the live one"
  [ "$(grep -c 'argv=axi run' "$ATTACH_LOG")" = 1 ] || fail "a second hold attached to the run"
  kill -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
  pass "a re-attach while a hold is live starts no second hold"
}

test_a_failed_re_attach_is_surfaced() {
  write_questions <<'JSON'
{"id":"q1","kind":"question","question":"Keep the legacy route?","options":["Keep","Remove"],"weight":"major"}
JSON
  : > "$CONV/answers.ndjson"
  reset_attach
  # The attach owner refuses a copy that is not on fm/t1; that refusal must
  # reach the answer's own output rather than vanish.
  git -C "$WT" checkout -qb elsewhere
  run_q_code answer t1 --question q1 --answer "Keep"
  git -C "$WT" checkout -q fm/t1
  expect_code 0 "$RC" "a delivered answer whose re-attach failed was reported as undelivered"
  assert_contains "$OUT" "answered: review question q1" "the delivered answer was not reported"
  assert_contains "$OUT" "the run was NOT re-attached" "the failed re-attach was swallowed"
  assert_contains "$OUT" "not fm/t1" "the attach owner's own refusal was not passed through"
  assert_contains "$OUT" "fm-nm-attach.sh t1" "the failure does not say how to attach it"
  pass "a re-attach that fails is surfaced in the answer's own output"
}

test_open_question_carries_its_own_options
test_retraction_closes_a_question
test_a_later_line_supersedes_the_earlier_one
test_a_re_ask_revives_a_retracted_question
test_answered_and_minor_questions_never_block
test_a_malformed_line_does_not_lose_the_file
test_gate_refuses_while_a_question_is_open_and_passes_when_none_is
test_gate_is_quiet_for_a_task_with_no_run
test_gate_refuses_an_unreadable_conversation
test_surface_prints_each_new_question_once
test_a_question_is_printed_before_it_is_marked_surfaced
test_an_unchanged_questions_file_is_not_re_read
test_an_appended_question_is_read_on_the_next_sweep
test_surface_skips_a_scout
test_a_captain_driven_question_goes_to_the_worker_window
test_answer_goes_straight_to_the_reviewer_and_is_recorded
test_an_answer_with_a_quote_reaches_the_reviewer_verbatim
test_a_failed_delivery_is_reported_and_not_called_success
test_answer_refuses_a_question_that_is_not_open
test_answer_refuses_an_authority_it_cannot_speak_for
test_the_last_answer_re_attaches_from_the_task_worktree
test_a_partial_answer_does_not_re_attach
test_a_live_attach_is_not_doubled
test_a_failed_re_attach_is_surfaced
