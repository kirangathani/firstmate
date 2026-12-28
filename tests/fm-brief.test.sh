#!/usr/bin/env bash
# Behavior tests for bin/fm-brief.sh.
#
# Regression coverage for the heredoc-in-command-substitution parse bug (issue
# #166): each ship-mode branch builds its Definition-of-done text with
# `VAR=$(cat <<EOF ... EOF)`. Bash's lexer tracks quote state through the
# heredoc body while it scans for the matching `)` of the command
# substitution, so a single unescaped apostrophe anywhere in that body breaks
# parsing of the *entire rest of the script* - `bash -n` fails, not just the
# generated brief. A plain `cat > file <<EOF ... EOF` (not wrapped in `$(...)`)
# is unaffected, so the secondmate charter block does not need this guard.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-brief)
BRIEF_HOME="$TMP_ROOT/home"
mkdir -p "$BRIEF_HOME/data"

# The script itself must always parse. This is the direct regression test for
# issue #166: a stray apostrophe in any of the three DOD heredoc bodies
# (no-mistakes/direct-PR/local-only) breaks `bash -n` on the whole file.
test_script_parses() {
  local out rc
  out=$(bash -n "$ROOT/bin/fm-brief.sh" 2>&1); rc=$?
  expect_code 0 "$rc" "bash -n bin/fm-brief.sh must parse cleanly (got: $out)"
  [ -z "$out" ] || fail "bash -n bin/fm-brief.sh emitted unexpected output: $out"
  pass "fm-brief.sh: bash -n succeeds"
}

test_help_includes_entire_header() {
  local help
  help=$("$ROOT/bin/fm-brief.sh" --help)
  assert_contains "$help" "Refuses to overwrite an existing brief." "fm-brief.sh --help omitted its header terminator"
  pass "fm-brief.sh: --help renders the complete header"
}

# Registry with one project per delivery mode, so each ship-mode DOD branch is
# exercised. A project absent from the registry defaults to no-mistakes.
write_registry() {
  local home=$1
  mkdir -p "$home/data"
  cat > "$home/data/projects.md" <<'EOF'
- direct-proj [direct-PR] - fixture for direct-PR mode (added 2026-07-01)
- local-proj [local-only] - fixture for local-only mode (added 2026-07-01)
EOF
}

# fm-brief.sh must exit 0 and produce a brief with no unreplaced shell
# metacharacter corruption for every ship delivery mode. This also guards
# against any *new* unescaped apostrophe or unbalanced quote later added to
# one of these DOD blocks, since a broken heredoc corrupts or empties the
# generated brief content, not just the script's own syntax.
test_ship_modes_generate_clean_briefs() {
  local home id brief status
  home="$TMP_ROOT/ship-home"
  write_registry "$home"

  for id_proj in "brief-nomistakes-a1:no-registry-proj" "brief-directpr-a2:direct-proj" "brief-localonly-a3:local-proj"; do
    id=${id_proj%%:*}
    proj=${id_proj##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" "$proj" >/dev/null 2>&1; status=$?
    expect_code 0 "$status" "fm-brief.sh $id $proj should exit 0"
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$id: brief was not scaffolded"
    assert_grep "# Definition of done" "$brief" "$id: brief missing Definition of done section"
    assert_grep "{TASK}" "$brief" "$id: brief missing the {TASK} placeholder"
    assert_no_grep "EOF" "$brief" "$id: brief leaked a heredoc EOF marker (unterminated heredoc)"
  done
  pass "fm-brief.sh: no-mistakes/direct-PR/local-only briefs generate cleanly"
}

test_faster_paths_use_configured_authority_without_stacked_review() {
  local home id brief
  home="$TMP_ROOT/configured-authority-home"
  write_registry "$home"
  id="brief-direct-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority decides whether to merge the PR; firstmate relays the outcome." "$brief" \
    "direct-PR brief lost configured merge authority"
  assert_no_grep "The captain reviews and merges the PR" "$brief" \
    "direct-PR brief hard-coded captain-only authority"
  id="brief-local-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" local-proj >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path." "$brief" \
    "local-only brief lost configured merge authority and guarded landing"
  assert_no_grep "The captain approves the ready branch" "$brief" \
    "local-only brief hard-coded captain-only authority"
  assert_no_grep "Firstmate then reviews your branch diff" "$brief" \
    "local-only brief retained a personal review stacked on the selected delivery path"
  pass "fm-brief.sh: faster paths use configured authority without stacked review"
}

# No generated brief may tell a worker to rebase. bin/fm-pr-merge.sh refuses a
# landing whose head does not contain the current base tip and a global settings
# rule denies `git push --force*`, so a rebased branch cannot even be published:
# the local-only DOD carried that instruction until 2026-09-14 anyway.
test_no_generated_brief_tells_a_worker_to_rebase() {
  local home id_proj id proj brief
  home="$TMP_ROOT/no-rebase-home"
  write_registry "$home"
  for id_proj in "brief-norebase-nm:no-registry-proj" "brief-norebase-pr:direct-proj" "brief-norebase-lo:local-proj"; do
    id=${id_proj%%:*}
    proj=${id_proj##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" "$proj" >/dev/null 2>&1
    brief="$home/data/$id/brief.md"
    assert_no_grep "rebase onto" "$brief" "$id: brief told the worker to rebase"
  done
  brief="$home/data/brief-norebase-lo/brief.md"
  assert_grep "NEVER rebase" "$brief" \
    "local-only brief lost the never-rebase rule it used to contradict"
  assert_grep "merge it forward only when firstmate tells you to" "$brief" \
    "local-only brief must defer the merge-forward to firstmate's landing queue"
  pass "fm-brief.sh: no generated brief tells a worker to rebase"
}

# Pin the specific line the bug lived on: the no-mistakes DOD's no-mistakes
# reference must render as plain prose with no dangling apostrophe artifact.
test_no_mistakes_dod_wording() {
  local home id brief
  home="$TMP_ROOT/wording-home"
  mkdir -p "$home/data"
  id="brief-wording-b1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "no-mistakes itself provides for the mechanics" "$brief" \
    "no-mistakes DOD lost its guidance-reference sentence"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`no-mistakes axi run --help`' "$brief" \
    "no-mistakes DOD must render literal backticks around the help command"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`help`' "$brief" \
    "no-mistakes DOD must render literal backticks around help"
  assert_no_grep "no-mistakes' own guidance" "$brief" \
    "no-mistakes DOD regressed to the apostrophe form that breaks bash -n"
  pass "fm-brief.sh: no-mistakes DOD wording avoids the apostrophe regression"
}

# The no-mistakes ship brief must let the run's own `ci` step watch the PR, and
# must never tell the worker to abort a run to shortcut it. The step resolves
# the PR by number/URL from the run record (internal/pipeline/steps/ci.go;
# internal/scm/github/github.go's prSelector refuses a cwd-inferred branch since
# v1.40.2 - verified on v1.70.1 and on the fork build ce2d749/v1.75.3 installed
# 2026-09-15), so the detached-HEAD blindness the old instruction was written
# for is gone. The abort accounted for 63 of 78
# run cancellations (audit R6, 2026-09-15), and the captain ruled it out that
# day. One confirming read of bin/fm-pr-green.sh stays, because that command is
# still what distinguishes an infrastructure outcome from a red.
test_no_mistakes_dod_lets_the_run_watch_ci() {
  local home id brief
  home="$TMP_ROOT/ci-verify-home"
  mkdir -p "$home/data"
  id="brief-ci-verify-b2"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  # The abort instruction and its poll loop must never come back.
  # `axi abort` is still named once, in the list of commands the attach gate
  # leaves alone; what must never come back is an instruction to USE it.
  assert_no_grep "abort it" "$brief" \
    "no-mistakes DOD tells the worker to abort a run again"
  assert_no_grep "CI-monitor step was aborted" "$brief" \
    "no-mistakes DOD still has the worker report an aborted CI step as done"
  assert_no_grep "Do NOT wait for the pipeline to report CI green" "$brief" \
    "no-mistakes DOD carries the withdrawn wait-nothing-out instruction again"
  assert_no_grep "Wait 60 seconds and run it again" "$brief" \
    "no-mistakes DOD reintroduced the worker-side CI poll loop"
  assert_no_grep "could not determine current branch" "$brief" \
    "no-mistakes DOD carries the stale detached-HEAD rationale again"
  assert_grep "Do NOT abort a run to shortcut" "$brief" \
    "no-mistakes DOD does not forbid aborting a run to shortcut its ci step"
  assert_grep "never a polling loop" "$brief" \
    "no-mistakes DOD does not cap the worker at one confirming read"
  assert_grep "bin/fm-pr-green.sh" "$brief" \
    "no-mistakes DOD does not point the worker at the command that reads the PR's own checks"
  assert_grep "checks green at {sha}" "$brief" \
    "no-mistakes DOD's done report does not carry the verified head commit"
  # The captain's standing rule of 2026-09-07: a timed-out review is an alarm,
  # never a re-run. The brief must route that outcome to blocked-and-stop, not
  # to a retry loop that would bury it.
  assert_grep "is not a red and is never re-run" "$brief" \
    "no-mistakes DOD does not distinguish an infrastructure outcome from a red"
  assert_grep "blocked: infrastructure" "$brief" \
    "no-mistakes DOD does not tell the worker to report an infrastructure outcome and stop"
  assert_grep "do not push an empty commit to retrigger it" "$brief" \
    "no-mistakes DOD does not forbid retriggering a check that never delivered a verdict"
  # The decision-verification requirement predates this contract and must
  # survive it: the done report still depends on it.
  assert_grep "rerun-check" "$brief" \
    "no-mistakes DOD lost its decision re-run verification"
  pass "fm-brief.sh: the no-mistakes DOD lets the run's own ci step watch the PR"
}

# The re-attach loop must be stated as a MECHANISM in the generated brief, not
# left implicit in a sentence about who OWNS the run. Measured 2026-09-16: three
# workers (eln-sidebar-toggle-key-s3, eln-gantt-bar-centre-highlight-g7,
# nm-upstream-port-review-conversation-g3) each started a run and then went idle
# with it parked at a gate, g3 for four hours, each saying in its own pane that
# it would wait to be woken. The brief they read said the hold "appends ONE line
# to your status file. That line is what wakes firstmate", which is true and
# which a worker can faithfully read as "something else is watching this now".
# Nothing was: bin/fm-nm-attach.sh's hold ends when it appends that line, its
# `--wait` defaults to 3h, and bin/fm-nm-stall.sh is deliberately silent on a
# parked run, so the four-hour gap is one elapsed hold nobody re-attached.
#
# SIZED FROM THE LIMIT IT GUARDS: the non-terminal status verbs are read out of
# bin/fm-nm-attach.sh itself, so a verb added or renamed there fails this test
# until the brief teaches the worker what to do about it, rather than pinning a
# list that rots the moment the attach owner gains a case.
test_no_mistakes_dod_states_the_reattach_loop_as_a_mechanism() {
  local home id brief verb verbs
  home="$TMP_ROOT/reattach-loop-home"
  mkdir -p "$home/data"
  id="brief-reattach-loop-a3"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"

  # Every non-terminal `[key=nm-run]` verb the attach owner can append is a
  # point the worker must act from, so the brief has to name each one.
  verbs=$(grep -oE 'note "(needs-decision|paused) \[key=nm-run\]' "$ROOT/bin/fm-nm-attach.sh" \
    | sed -e 's/^note "//' -e 's/ .*//' | sort -u)
  [ -n "$verbs" ] || fail "could not read the non-terminal status verbs out of bin/fm-nm-attach.sh"
  for verb in $verbs; do
    assert_grep "\`$verb [key=nm-run]" "$brief" \
      "no-mistakes DOD does not tell the worker what to do on a \`$verb\` return from the attach owner"
  done

  # The bound itself: one hold covers one return, and nothing is attached after.
  assert_grep "ONE ATTACH COVERS EXACTLY ONE RETURN" "$brief" \
    "no-mistakes DOD no longer bounds a hold to a single return"
  assert_grep "nothing is attached to this run at all" "$brief" \
    "no-mistakes DOD does not say the run is left unattended once the hold returns"
  assert_grep "never stop here and wait to be woken" "$brief" \
    "no-mistakes DOD does not forbid the idle-until-woken reading that stalled three runs"

  # The `paused` return is the silent one: firstmate deliberately leaves a
  # paused pane alone (bin/fm-classify-lib.sh's declared-external-wait case), so
  # the brief must say that line is the worker's to act on and not firstmate's.
  assert_grep "addressed to YOU, not to firstmate" "$brief" \
    "no-mistakes DOD does not tell the worker the elapsed-wait line is its own to act on"

  # The old unbounded framing, in the exact shape a worker quoted back, must not
  # return anywhere in the brief.
  assert_no_grep "do not re-attach to \"check\"" "$brief" \
    "no-mistakes DOD carries the unqualified no-re-attach instruction again"

  # AGENTS.md section 7 states the same rule and must not drift from the brief.
  assert_grep "One attach covers one return" "$ROOT/AGENTS.md" \
    "AGENTS.md's Validate section no longer carries the one-return bound the brief teaches"
  pass "fm-brief.sh: the no-mistakes DOD states the re-attach loop as a mechanism"
}

# A testing skip is authorized at DISPATCH and nowhere else, so scaffolding takes
# no skip flag at all. This is what removes the silent half-specified skip: there
# is no longer a second invocation that could be given the flag on its own and
# quietly produce a brief the dispatch never authorized.
test_scaffold_refuses_every_testing_skip_flag() {
  local home out status flag id i=0
  home="$TMP_ROOT/skip-refuse-home"
  write_registry "$home"
  for flag in --local-skip --ci-skip --all-testing-skip --skip-testing; do
    i=$((i + 1))
    id="brief-skipflag-d$i"
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" no-registry-proj "$flag" 2>&1); status=$?
    [ "$status" -ne 0 ] || fail "scaffolding must refuse $flag"
    assert_contains "$out" "is a bin/fm-spawn.sh flag" \
      "$flag refusal did not name the one script that owns a testing skip"
    assert_contains "$out" "bin/fm-spawn.sh $id" \
      "$flag refusal did not print the dispatch to run instead"
    assert_absent "$home/data/$id/brief.md" "a refused scaffold still wrote a brief"
  done
  pass "fm-brief.sh: scaffolding refuses every testing-skip flag and names the dispatch that owns it"
}

# apply_skip <home> <id> <mode> [<flag>]: the call bin/fm-spawn.sh makes.
apply_skip() {
  local home=$1 id=$2 mode=$3
  shift 3
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" --apply-testing-skip "$id" --mode "$mode" "$@" 2>&1
}

# scaffold_ship <home> <id> <project>: a real scaffolded ship brief.
scaffold_ship() {
  FM_HOME="$1" "$ROOT/bin/fm-brief.sh" "$2" "$3" >/dev/null 2>&1
}

# Every ship brief is born in its ordinary shape, with the three regions a
# dispatch may rewrite delimited, and labelled with BOTH axes they were written
# for - the delivery mode on its own marker, the skip on the definition-of-done
# one. The labels are what let an apply tell "already correct" from "needs
# rewriting", so a dispatch that changes nothing rewrites nothing, and recording
# only one axis let a dispatch that changed the OTHER one rewrite nothing either.
test_ship_brief_carries_labelled_skip_regions() {
  local home brief
  home="$TMP_ROOT/skip-regions-home"
  write_registry "$home"
  scaffold_ship "$home" brief-regions-e1 no-registry-proj
  brief="$home/data/brief-regions-e1/brief.md"
  assert_grep '<!-- fm:setup-steps -->' "$brief" "ship brief lost the setup-steps region"
  assert_grep '<!-- /fm:setup-steps -->' "$brief" "ship brief lost the setup-steps region end"
  assert_grep '<!-- fm:rule-1 -->' "$brief" "ship brief lost the rule-1 region"
  assert_grep '<!-- /fm:rule-1 -->' "$brief" "ship brief lost the rule-1 region end"
  assert_grep '<!-- fm:definition-of-done skip=none -->' "$brief" \
    "a freshly scaffolded ship brief must record that it carries no testing skip"
  assert_grep '<!-- fm:delivery-mode no-mistakes -->' "$brief" \
    "a freshly scaffolded ship brief must record the delivery mode it was written for"
  assert_grep '<!-- /fm:definition-of-done -->' "$brief" "ship brief lost the definition-of-done region end"
  pass "fm-brief.sh: a ship brief carries the three machine-owned regions, labelled with its skip"
}

# The worker-facing half itself. The point of each assertion is that the worker
# is told the skip is deliberate and told exactly what to do instead, because an
# agent that reads a missing pipeline as a fault will try to repair it.
test_applied_testing_skip_briefs() {
  local home brief out
  home="$TMP_ROOT/skip-apply-home"
  write_registry "$home"

  scaffold_ship "$home" brief-localskip-c1 no-registry-proj
  brief="$home/data/brief-localskip-c1/brief.md"
  out=$(apply_skip "$home" brief-localskip-c1 no-mistakes --local-skip); status=$?
  expect_code 0 "$status" "applying --local-skip to a no-mistakes brief failed: $out"
  assert_grep "local testing skipped" "$brief" "--local-skip brief did not say testing is skipped"
  assert_grep "enforced, not requested" "$brief" "--local-skip brief did not say the skip is enforced"
  assert_grep "Do NOT run /no-mistakes" "$brief" "--local-skip brief still points at the pipeline"
  assert_no_grep "no-mistakes doctor" "$brief" "--local-skip brief kept the pipeline setup step"
  assert_no_grep "CI waiver handshake" "$brief" "--local-skip alone must not add the CI handshake"
  assert_no_grep "EOF" "$brief" "--local-skip brief leaked a heredoc marker"
  assert_grep '<!-- fm:definition-of-done skip=local -->' "$brief" \
    "the applied brief did not record which skip it now carries"
  assert_grep '<!-- fm:delivery-mode no-mistakes -->' "$brief" \
    "the applied brief did not record which delivery mode it now carries"

  scaffold_ship "$home" brief-ciskip-c2 direct-proj
  brief="$home/data/brief-ciskip-c2/brief.md"
  out=$(apply_skip "$home" brief-ciskip-c2 direct-PR --ci-skip); status=$?
  expect_code 0 "$status" "applying --ci-skip to a direct-PR brief failed: $out"
  assert_grep "CI waiver handshake" "$brief" "--ci-skip brief lost the waiver handshake"
  assert_grep "git rev-parse HEAD" "$brief" "handshake did not tell the worker how to read its head commit"
  assert_grep "blocked: ci-waiver needed for" "$brief" "handshake did not tell the worker how to ask for a signature"
  assert_grep "VERBATIM" "$brief" "handshake did not require the line to be copied verbatim"
  assert_grep "you cannot produce and must not try to produce" "$brief" \
    "handshake did not tell the worker the signature is not its to make"
  assert_no_grep "local testing skipped" "$brief" "--ci-skip must not claim the local pipeline was skipped"
  assert_no_grep "EOF" "$brief" "--ci-skip brief leaked a heredoc marker"

  scaffold_ship "$home" brief-allskip-c3 no-registry-proj
  brief="$home/data/brief-allskip-c3/brief.md"
  out=$(apply_skip "$home" brief-allskip-c3 no-mistakes --all-testing-skip); status=$?
  expect_code 0 "$status" "applying --all-testing-skip failed: $out"
  assert_grep "local testing skipped" "$brief" "--all-testing-skip brief lost the local skip"
  assert_grep "CI waiver handshake" "$brief" "--all-testing-skip brief lost the CI handshake"
  pass "fm-brief.sh: an applied testing skip renders the enforced skip and the waiver handshake"
}

# An applied skip must be exactly reversible, because bin/fm-spawn.sh applies on
# EVERY ship spawn: an unflagged dispatch of a brief that carries skip text has
# to put the ordinary instructions back, and it must put back the same bytes the
# scaffold wrote rather than an approximation of them.
test_applying_and_removing_a_skip_round_trips() {
  local home brief orig out
  home="$TMP_ROOT/skip-roundtrip-home"
  write_registry "$home"
  scaffold_ship "$home" brief-roundtrip-e2 no-registry-proj
  brief="$home/data/brief-roundtrip-e2/brief.md"
  orig="$home/roundtrip-original"
  cp "$brief" "$orig"

  out=$(apply_skip "$home" brief-roundtrip-e2 no-mistakes --all-testing-skip)
  assert_contains "$out" "testing skip none -> all" "the first apply did not report the transition it made"
  out=$(apply_skip "$home" brief-roundtrip-e2 no-mistakes --all-testing-skip)
  [ -z "$out" ] || fail "re-applying the same skip must rewrite nothing, got: $out"

  out=$(apply_skip "$home" brief-roundtrip-e2 no-mistakes)
  assert_contains "$out" "testing skip all -> none" "removing the skip did not report the transition"
  diff -u "$orig" "$brief" >/dev/null \
    || fail "removing an applied skip did not restore the scaffolded brief byte for byte"
  pass "fm-brief.sh: applying and removing a testing skip round-trips to the scaffolded bytes"
}

# The refusals. A brief that cannot be brought into agreement with its dispatch
# must stop the dispatch, never launch a worker whose instructions and whose
# durable record disagree.
test_apply_refuses_what_it_cannot_write() {
  local home brief out status
  home="$TMP_ROOT/skip-apply-refuse-home"
  write_registry "$home"

  # A brief with no machine-owned regions at all: silent when nothing is asked
  # of it, a refusal when a skip is.
  mkdir -p "$home/data/brief-legacy-e3"
  printf 'a brief written before this contract existed\n' > "$home/data/brief-legacy-e3/brief.md"
  out=$(apply_skip "$home" brief-legacy-e3 no-mistakes); status=$?
  expect_code 0 "$status" "an unflagged apply must leave a pre-contract brief alone: $out"
  assert_contains "$out" "predates the machine-written testing-skip regions" \
    "the no-op on a pre-contract brief was silent about what it did"
  out=$(apply_skip "$home" brief-legacy-e3 no-mistakes --all-testing-skip); status=$?
  [ "$status" -eq 0 ] && fail "a flagged apply must refuse a brief with no regions to write into"
  assert_contains "$out" "has no machine-written testing-skip regions" \
    "the refusal did not say why the brief could not be brought into agreement"

  # Half a set of markers is a structure the scaffold never produces, so it is
  # refused rather than partially rewritten.
  scaffold_ship "$home" brief-halfmarked-e4 no-registry-proj
  brief="$home/data/brief-halfmarked-e4/brief.md"
  grep -v -- '<!-- /fm:rule-1 -->' "$brief" > "$brief.tmp" && mv "$brief.tmp" "$brief"
  out=$(apply_skip "$home" brief-halfmarked-e4 no-mistakes --all-testing-skip); status=$?
  [ "$status" -eq 0 ] && fail "a brief missing a region marker must refuse"
  assert_contains "$out" "does not carry exactly one of each machine-written region marker" \
    "the malformed-marker refusal did not name the problem"

  # The same delivery-mode matrix bin/fm-spawn.sh checks, re-checked here so a
  # disagreement between the two stops rather than writing half an answer. Every
  # row of that matrix is exercised through THIS entry point, not just the one
  # that happened to be convenient: a defence-in-depth check tested on one row is
  # a check nobody has established holds on the others.
  scaffold_ship "$home" brief-modemismatch-e5 direct-proj
  out=$(apply_skip "$home" brief-modemismatch-e5 direct-PR --local-skip); status=$?
  [ "$status" -eq 0 ] && fail "applying --local-skip on a direct-PR brief must refuse"
  assert_contains "$out" "already runs no local pipeline" "direct-PR local-skip refusal wording"

  out=$(apply_skip "$home" brief-modemismatch-e5 direct-PR --all-testing-skip); status=$?
  [ "$status" -eq 0 ] && fail "applying --all-testing-skip on a direct-PR brief must refuse"
  assert_contains "$out" "already runs no local pipeline" "direct-PR all-testing-skip refusal wording"

  scaffold_ship "$home" brief-modemismatch-e8 no-registry-proj
  out=$(apply_skip "$home" brief-modemismatch-e8 no-mistakes --ci-skip); status=$?
  [ "$status" -eq 0 ] && fail "applying --ci-skip alone on a no-mistakes brief must refuse"
  assert_contains "$out" "cannot be honoured for a no-mistakes project" \
    "no-mistakes ci-skip-alone refusal wording"

  scaffold_ship "$home" brief-modemismatch-e9 local-proj
  out=$(apply_skip "$home" brief-modemismatch-e9 local-only --ci-skip); status=$?
  [ "$status" -eq 0 ] && fail "applying any skip on a local-only brief must refuse"
  assert_contains "$out" "does not apply to a local-only project" "local-only refusal wording"

  out=$(apply_skip "$home" brief-modemismatch-e9 local-only --skip-testing); status=$?
  [ "$status" -eq 0 ] && fail "--skip-testing on a local-only brief must refuse"
  assert_contains "$out" "nothing to skip on a local-only project" \
    "local-only --skip-testing refusal wording"

  out=$(apply_skip "$home" brief-modemismatch-e5 direct-PR --local-skip --ci-skip); status=$?
  [ "$status" -eq 0 ] && fail "two skip flags at once must refuse"
  assert_contains "$out" "pass exactly one testing-skip flag" "two-flag refusal wording"

  out=$(apply_skip "$home" brief-absent-e6 no-mistakes --all-testing-skip); status=$?
  [ "$status" -eq 0 ] && fail "applying to a brief that does not exist must refuse"
  assert_contains "$out" "needs a regular brief file" "the missing-brief refusal did not say what it needed"
  pass "fm-brief.sh: an apply refuses every brief it cannot bring into agreement with the dispatch"
}

# A brief is PROSE. It is not, and must never become, evidence that a skip was
# authorized: the only authority is the keyed token bin/fm-spawn.sh writes into
# state/<id>.meta. This is the property that keeps a worker - which can reach
# both its own brief and its own status file - from writing itself a skip.
test_applying_a_skip_grants_no_authority() {
  local home
  home="$TMP_ROOT/skip-noauth-home"
  write_registry "$home"
  mkdir -p "$home/state" "$home/config"
  scaffold_ship "$home" brief-noauth-e7 no-registry-proj
  apply_skip "$home" brief-noauth-e7 no-mistakes --all-testing-skip >/dev/null
  assert_absent "$home/state/brief-noauth-e7.meta" \
    "applying a skip to a brief wrote a durable task record"
  assert_grep "CI waiver handshake" "$home/data/brief-noauth-e7/brief.md" \
    "the applied brief lost the handshake this case depends on"
  # Nothing anywhere under the home now carries an authorization, so
  # bin/fm-ci-waiver.sh has nothing to find: the brief said "skip" and granted
  # nothing at all.
  if grep -rqE 'ci_skip=on|ci_skip_auth=|local_skip_auth=' "$home/state" "$home/config" 2>/dev/null; then
    fail "applying a skip to a brief produced something that looks like an authorization"
  fi
  pass "fm-brief.sh: applying a skip writes prose and grants no authority"
}

test_ship_project_memory_wording() {
  local home id brief
  home="$TMP_ROOT/project-memory-home"
  mkdir -p "$home/data"
  id="brief-memory-c1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "Record only project knowledge useful to almost every future session." "$brief" \
    "project-memory contract lost the durable-knowledge bar"
  assert_grep "prefer a pointer to the authoritative file, command, or doc over copying the detail" "$brief" \
    "project-memory contract lost pointer-over-copy guidance"
  assert_grep "lacks \`## Maintaining this file\`, add that short self-governance section" "$brief" \
    "project-memory contract lost the self-governance add-in-same-pass rule"
  pass "fm-brief.sh: ship project-memory wording carries the AGENTS.md authoring bar"
}

test_herdr_lab_contract_is_explicit_and_complete() {
  local home id brief
  home="$TMP_ROOT/herdr-lab-home"
  mkdir -p "$home/data"
  id="brief-herdr-lab-d1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "Herdr lab brief was not scaffolded"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "Herdr lab brief missing its hard safety contract"
  assert_grep "HERDR_LAB_HELPER='$ROOT/bin/fm-herdr-lab.sh'" "$brief" \
    "Herdr lab brief must bind the absolute Firstmate helper path"
  assert_grep "HERDR_LAB_SESSION=\$(\"\$HERDR_LAB_HELPER\" name $id)" "$brief" \
    "Herdr lab brief missing helper-owned session naming"
  assert_grep "\"\$HERDR_LAB_HELPER\" provision \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned provisioning"
  assert_grep "\"\$HERDR_LAB_HELPER\" teardown \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned teardown"
  assert_grep "required trailing \`--session \"\$HERDR_LAB_SESSION\"\`" "$brief" \
    "Herdr lab brief missing the per-call trailing session contract"
  assert_grep "direct \`herdr server stop\`" "$brief" \
    "Herdr lab brief missing the forbidden server-global command list"
  assert_grep "records the live default session before provisioning" "$brief" \
    "Herdr lab brief missing the before tripwire"
  assert_grep "verifies the identical fleet state after teardown" "$brief" \
    "Herdr lab brief missing the after tripwire"
  assert_no_grep "Herdr lifecycle declaration - NOT ENABLED" "$brief" \
    "Herdr lab brief retained the unguarded declaration"
  pass "fm-brief.sh: --herdr-lab emits the complete hard safety contract"
}

test_herdr_lab_contract_quotes_foreign_firstmate_path() {
  local home id brief foreign_root helper
  home="$TMP_ROOT/herdr-lab-foreign-home"
  foreign_root="$TMP_ROOT/firstmate helper's root"
  mkdir -p "$home/data"
  id="brief-herdr-lab-foreign-d2"
  helper=$(printf '%s' "$foreign_root/bin/fm-herdr-lab.sh" | sed "s/'/'\\\\''/g")
  helper="'$helper'"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$foreign_root" "$ROOT/bin/fm-brief.sh" "$id" foreign --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "HERDR_LAB_HELPER=$helper" "$brief" \
    "Herdr lab brief must shell-quote an absolute Firstmate helper path"
  assert_no_grep "bin/fm-herdr-lab.sh name $id" "$brief" \
    "Herdr lab brief must not invoke a worktree-relative helper"
  pass "fm-brief.sh: --herdr-lab uses its quoted Firstmate-owned helper path"
}

test_herdr_lab_omission_is_loud_for_ship_and_scout() {
  local home id brief
  home="$TMP_ROOT/herdr-gate-home"
  mkdir -p "$home/data"
  for kind in ship scout; do
    id="brief-herdr-gate-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_grep "# Herdr lifecycle declaration - NOT ENABLED" "$brief" \
      "$kind brief silently omitted the Herdr declaration"
    assert_grep "regenerate the brief with \`--herdr-lab\` before dispatch" "$brief" \
      "$kind brief missing the fail-visible regeneration instruction"
  done
  pass "fm-brief.sh: ship and scout scaffolds make omitted Herdr intent fail-visible"
}

test_secondmate_no_projects_charter() {
  local home brief status
  home="$TMP_ROOT/no-projects-home"
  mkdir -p "$home/data"

  # The deliberate --no-projects signal scaffolds a valid project-less charter for
  # a domain whose subject is the firstmate repo itself (no clones needed).
  FM_HOME="$home" FM_SECONDMATE_CHARTER='firstmate self-development' \
    FM_SECONDMATE_SCOPE='firstmate repo work' \
    "$ROOT/bin/fm-brief.sh" fdev --secondmate --no-projects >/dev/null 2>&1; status=$?
  expect_code 0 "$status" "--no-projects secondmate brief should exit 0"
  brief="$home/data/fdev/brief.md"
  assert_present "$brief" "project-less charter was not scaffolded"
  assert_grep "# Project clones" "$brief" "project-less charter dropped the Project clones heading"
  assert_grep "None. This is a project-less domain" "$brief" \
    "project-less charter did not render a sensible no-clones note"
  assert_grep "its crews take pooled worktrees of that repo" "$brief" \
    "project-less charter operating model lost the pooled-worktree note"
  assert_no_grep "The projects above are local clones" "$brief" \
    "project-less charter kept the with-projects operating-model line"
  assert_grep 'working [key=<work-slug>]' "$brief" \
    "secondmate charter did not key material routed-work phases"
  assert_grep 'resolved [key=<work-slug>]' "$brief" \
    "secondmate charter did not close a quietly ended routed-work phase"
  assert_grep 'use the same key on its later' "$brief" \
    "secondmate charter did not supersede working phases with later states"
  if grep -nE '^-[[:space:]]*$' "$brief" >/dev/null; then
    fail "project-less charter left a stray empty project bullet"
  fi

  # Accidental omission (no projects, no signal) still fails loudly, writing nothing.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops --secondmate >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "secondmate brief with no projects and no --no-projects must fail"
  assert_absent "$home/data/oops/brief.md" "loud-failure secondmate brief still wrote a file"

  # --no-projects is mutually exclusive with a project list.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops2 --secondmate --no-projects alpha >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects combined with a project list must fail"

  # --no-projects applies only to secondmate charters, never a ship/scout brief.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" oops3 somerepo --no-projects >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects on a ship brief must fail"

  pass "fm-brief.sh: --no-projects scaffolds a project-less charter and guards misuse"
}

test_herdr_lab_contract_applies_to_scouts_but_not_secondmates() {
  local home brief status=0
  home="$TMP_ROOT/herdr-kind-home"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" herdr-scout firstmate --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/herdr-scout/brief.md"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "scout --herdr-lab brief missing the contract"

  FM_HOME="$home" FM_SECONDMATE_CHARTER=ops "$ROOT/bin/fm-brief.sh" herdr-secondmate --secondmate firstmate --herdr-lab >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "secondmate --herdr-lab must be rejected"
  assert_absent "$home/data/herdr-secondmate/brief.md" \
    "rejected secondmate --herdr-lab still wrote a brief"
  pass "fm-brief.sh: Herdr lab contract covers scouts and rejects secondmate misuse"
}

test_pause_verb_override_renders_all_brief_scaffolds() {
  local home kind id brief
  home="$TMP_ROOT/pause-verb-home"
  mkdir -p "$home/data"

  for kind in ship scout secondmate; do
    id="brief-pause-verb-$kind"
    case "$kind" in
      ship)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate >/dev/null 2>&1
        ;;
      scout)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
        ;;
      secondmate)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" --secondmate --no-projects >/dev/null 2>&1
        ;;
    esac
    brief="$home/data/$id/brief.md"
    assert_grep "States: working, needs-decision, blocked, awaiting, done, failed." "$brief" \
      "$kind brief did not render the configured pause verb in its states list"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_grep 'Use `awaiting: {why}`' "$brief" \
      "$kind brief did not instruct the configured pause status"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_no_grep '`paused: {why}`' "$brief" \
      "$kind brief still instructs the default paused status"
    assert_grep 'or a blocker clears' "$brief" \
      "$kind brief did not require durable resolution when a blocker clears"
  done
  pass "fm-brief.sh: custom pause verb renders in every scaffold"
}

test_scout_and_secondmate_load_decision_hold_policy() {
  local home scout charter
  home="$TMP_ROOT/decision-policy-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-brief.sh" sample-investigation sample --scout >/dev/null 2>&1
  scout="$home/data/sample-investigation/brief.md"
  assert_grep "$ROOT/.agents/skills/decision-hold-lifecycle/SKILL.md" "$scout" \
    "scout brief did not load the unresolved-decision policy before done"
  assert_grep "pass its shared completion gate for the report and any visual review" "$scout" \
    "scout brief did not cross-reference visual-review completion"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_SECONDMATE_CHARTER='sample reviews' \
    "$ROOT/bin/fm-brief.sh" sample-mate --secondmate --no-projects >/dev/null 2>&1
  charter="$home/data/sample-mate/brief.md"
  assert_grep "load \`decision-hold-lifecycle\`" "$charter" \
    "secondmate charter did not load the shared decision policy for detailed investigations"
  pass "fm-brief.sh: investigation and visual-review completions load the shared decision policy"
}

# Scout and secondmate paths still scaffold well-formed briefs.
test_scout_and_secondmate_scaffold() {
  local brief
  FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-scout-q6 alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-scout-q6/brief.md"
  assert_present "$brief" "scout brief was not scaffolded"
  assert_grep "SCOUT task" "$brief" "scout brief must declare itself a scout task"
  assert_grep "report.md" "$brief" "scout brief must point at the report deliverable"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-sm-q6 --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh secondmate scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-sm-q6/brief.md"
  assert_present "$brief" "secondmate charter was not scaffolded"
  assert_grep "persistent second mate" "$brief" \
    "secondmate charter must declare its role"
  pass "fm-brief: scout and secondmate code paths still scaffold well-formed briefs"
}

# The commit-early cadence rule is structural scaffold text, not per-task
# advice (see the header's rationale: hand-added cadence notes measurably
# failed, 2026-08-02). Every ship mode must carry it; scouts, whose worktree
# is scratch by contract, carry the incremental-report rule instead.
test_commit_cadence_is_scaffold_text() {
  local home id proj brief
  home="$TMP_ROOT/cadence-home"
  write_registry "$home"
  for id_proj in "brief-cadence-n1:no-registry-proj" "brief-cadence-d2:direct-proj" "brief-cadence-l3:local-proj"; do
    id=${id_proj%%:*}
    proj=${id_proj##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" "$proj" >/dev/null 2>&1 \
      || fail "fm-brief.sh $id $proj exited non-zero"
    brief="$home/data/$id/brief.md"
    assert_grep "Commit early and often" "$brief" "$id: ship brief lost the commit-early cadence rule"
    assert_grep "discarded when this worktree is recycled" "$brief" "$id: ship brief lost the worktree-recycling justification"
  done
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-cadence-s4 no-registry-proj --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout cadence scaffold exited non-zero"
  brief="$home/data/brief-cadence-s4/brief.md"
  assert_grep "Write findings into the report file as you go" "$brief" "scout brief lost the incremental-report rule"
  assert_no_grep "Commit early and often" "$brief" "scout brief wrongly carries the ship commit-cadence rule (its worktree is scratch)"
  pass "fm-brief: commit-early cadence is scaffold text in every ship mode; scouts carry the incremental-report rule"
}

# The lockstep property finding 3 is about: bin/fm-brief.sh and bin/fm-spawn.sh
# must refuse the same combinations with the same words, so a brief can never be
# scaffolded for a combination spawn will then refuse. They drifted while each
# held its own copy, so this asserts the matrix is stated in exactly ONE place
# and both scripts consume it - the structural fact, not just today's strings.
test_skip_matrix_has_exactly_one_owner() {
  local lib="$ROOT/bin/fm-testing-skip-lib.sh" f n
  assert_present "$lib" "the shared testing-skip owner is missing"
  for f in bin/fm-brief.sh bin/fm-spawn.sh; do
    assert_grep 'fm-testing-skip-lib.sh' "$ROOT/$f" "$f must consume the shared testing-skip owner"
    assert_grep 'fm_testing_skip_check_mode' "$ROOT/$f" "$f must use the shared delivery-mode matrix"
    assert_grep 'fm_testing_skip_check_args' "$ROOT/$f" "$f must use the shared argument-only rules"
    # The refusal text must exist only in the owner, never re-spelled downstream.
    n=$(grep -c 'cannot be honoured for a no-mistakes project' "$ROOT/$f" || true)
    [ "$n" -eq 0 ] || fail "$f re-spells the no-mistakes refusal; it belongs only in bin/fm-testing-skip-lib.sh"
  done
  n=$(grep -c 'cannot be honoured for a no-mistakes project' "$lib" || true)
  [ "$n" -eq 1 ] || fail "the no-mistakes refusal must be stated exactly once in the owner, found $n"
  pass "testing-skip matrix: stated once, consumed by both brief and spawn"
}


# --- who applies a review fix, and the round convention ---------------------

# The captain's ruling of 2026-09-15: review findings are fixed by the author in
# its own worktree and pushed - the parked run is superseded and a fresh cold
# reviewer re-checks - so the brief must no longer forbid a mid-run commit for a
# review finding, while the pipeline keeps owning test, document and lint fixes.
test_review_findings_are_the_authors_to_fix() {
  local home id brief
  home="$TMP_ROOT/review-fix-home"
  mkdir -p "$home/data"
  id="brief-review-fix-r1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "REVIEW findings are yours to fix, in your own worktree" "$brief" \
    "the ship brief does not hand review fixes to the author"
  assert_grep "supersedes the parked run" "$brief" \
    "the ship brief does not say what the author's push does to the parked run"
  assert_grep "not a fault" "$brief" \
    "the ship brief still reads a mid-run commit for a review finding as a fault"
  assert_grep "a TEST, DOCUMENT or LINT finding is applied by the pipeline" "$brief" \
    "the ship brief gave away the fixes the pipeline still owns"
  assert_no_grep "Do not hand-edit, commit, or fix findings yourself while a run is active" "$brief" \
    "the ship brief still carries the blanket no-mid-run-fix rule the ruling replaced"
  # Captain's confirmation of 2026-12-01: the original worker also implements
  # captain-decided warning and error findings, and No Mistakes only reviews the
  # resulting commit, including when the pipeline holds a private head.
  assert_grep "implement every accepted review fix" "$brief" \
    "the ship brief does not say the original worker implements every accepted review fix"
  assert_grep "implement it yourself exactly as decided" "$brief" \
    "the ship brief does not give captain-decided review findings to the original worker"
  assert_no_grep "let the pipeline apply it" "$brief" \
    "the ship brief still hands decided review findings to the pipeline's fixer"
  assert_grep "blocked [key=nm-custody]" "$brief" \
    "the ship brief does not say to report a custody blocker instead of handing the fix over"
  pass "fm-brief.sh: the ship brief gives review fixes to the author and keeps the rest with the pipeline"
}

# "There is no round cap we have introduced here" (captain, 2026-09-15). The
# convention stays as guidance for the worker's own judgement; it must not read
# as a limit, and nothing may enforce one.
test_the_round_convention_is_not_a_cap() {
  local home id brief
  home="$TMP_ROOT/round-convention-home"
  mkdir -p "$home/data"
  id="brief-rounds-r1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "THERE IS NO ROUND CAP" "$brief" \
    "the ship brief does not state that there is no round cap"
  assert_grep "a convention, not a cap" "$brief" \
    "the round guidance does not name itself a convention"
  assert_no_grep "At most two fix rounds per run" "$brief" \
    "the ship brief still states the round guidance as a limit"
  assert_no_grep "you get at most TWO further fix rounds" "$brief" \
    "the ship brief still states the round guidance as an allowance to be spent"
  pass "fm-brief.sh: the two-round guidance is a convention the worker judges, never an enforced cap"
}

# The captain's ruling of 2026-09-15: the answer goes straight from firstmate to
# the reviewer, so the worker is not a middleman. The brief must say that plainly,
# because a worker that sees its run resume on its own would otherwise read it as
# something going wrong - and it must NOT hand the worker a command or a
# `resolved` line it no longer owes.
test_the_brief_keeps_the_worker_out_of_the_answer_loop() {
  local home id brief
  home="$TMP_ROOT/answer-verb-home"
  mkdir -p "$home/data"
  id="brief-answer-a1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "A review QUESTION is not yours." "$brief" \
    "the ship brief does not tell the worker that review questions are not its own"
  assert_grep "you never run \`axi answer\` yourself" "$brief" \
    "the ship brief does not keep the worker off firstmate's own answer command"
  assert_grep "may therefore resume without you having done anything" "$brief" \
    "the ship brief does not warn the worker that its run can resume without it"
  assert_grep "settles only the question it answers" "$brief" \
    "the ship brief does not carry the settles-only-this-question instruction"
  assert_no_grep "resolved [key=<question-id>]" "$brief" \
    "the ship brief still makes the worker owe a resolved line for an answer it no longer relays"
  pass "fm-brief.sh: the ship brief keeps the worker out of the review-answer loop"
}

# The 2026-11-25 incident: a worker the captain was driving followed the brief's
# "escalate to firstmate (rule 6)" for five warning-severity review findings and
# one security-related info finding. The
# watcher keeps a captain-driven task's needs-decision lines with the captain,
# so the escalation reached nobody for 2 h 53 min. The brief must route those
# decisions to the window, tell the worker how it receives the hold's return,
# and keep a reviewer's live question distinct from a final finding.
test_captain_driven_review_decisions_go_to_the_window() {
  local home id brief
  home="$TMP_ROOT/captain-window-home"
  mkdir -p "$home/data"
  id="brief-captain-window-a1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_no_grep "escalate to firstmate (rule 6) and stop" "$brief" \
    "the ship brief still sends every warning or error finding to firstmate, the destination that drops it under captain control"
  assert_grep "to the captain in this window while he drives this worker, otherwise to firstmate" "$brief" \
    "the ship brief does not route warning or error findings to the captain's window"
  assert_grep "firstmate does not receive that line: put the decision to him in this window instead" "$brief" \
    "rule 6 does not tell a captain-driven worker where its decisions actually go"
  assert_grep "A status line is a record, never proof that anyone read it." "$brief" \
    "rule 6 lets the worker report a recorded line as delivered"
  assert_grep "fm-nm-attach.sh' $id --await" "$brief" \
    "the ship brief does not tell a captain-driven worker how it receives the hold's return"
  assert_grep "it is not a finding: findings arrive only when the review pass ends" "$brief" \
    "the ship brief does not separate a reviewer's live question from a final finding"
  assert_grep "those rows are firstmate's to ask and answer, never yours to route as ask-user findings" "$brief" \
    "the ship brief lets the worker route a reviewer question's question-<id> row as its own finding"
  pass "fm-brief.sh: under captain control review decisions go to the window, with a received result and a keyed record"
}

# 2026-12-01: a captain-driven worker sat idle at an empty prompt while its hold
# recorded a parked review nobody read. bin/fm-worker-wake.sh now types a line
# into its window instead, so the brief must say what that line is, that the
# worker ends its turn rather than waiting in the foreground, and how a
# reviewer's question is answered from the window without the raw answer verb.
test_captain_driven_worker_is_woken_in_its_window() {
  local home id brief
  home="$TMP_ROOT/worker-wake-home"
  mkdir -p "$home/data"
  id="brief-worker-wake-a1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "this worker's own pipeline hold types one \`[crewmate watcher-wake]\` line into this window when the hold returns" "$brief" \
    "the ship brief does not tell a captain-driven worker how the hold's return reaches it"
  assert_grep "end your turn after every start, reattach and respond, and run that await when the line arrives" "$brief" \
    "the ship brief still keeps a captain-driven worker waiting in the foreground for its hold"
  assert_grep "command that line gives, which records his answer and tells the reviewer directly" "$brief" \
    "the ship brief does not say how a captain-driven worker answers the reviewer's question"
  assert_grep "so still never run \`axi answer\` yourself" "$brief" \
    "the ship brief lets a captain-driven worker run the raw answer verb"
  pass "fm-brief.sh: a captain-driven worker is told its run's updates arrive as a line in its own window"
}

test_skip_matrix_has_exactly_one_owner
test_script_parses
test_help_includes_entire_header
test_ship_modes_generate_clean_briefs
test_faster_paths_use_configured_authority_without_stacked_review
test_no_generated_brief_tells_a_worker_to_rebase
test_no_mistakes_dod_wording
test_no_mistakes_dod_lets_the_run_watch_ci
test_no_mistakes_dod_states_the_reattach_loop_as_a_mechanism
test_scaffold_refuses_every_testing_skip_flag
test_ship_brief_carries_labelled_skip_regions
test_applied_testing_skip_briefs
test_applying_and_removing_a_skip_round_trips
test_apply_refuses_what_it_cannot_write
test_applying_a_skip_grants_no_authority
test_ship_project_memory_wording
test_herdr_lab_contract_is_explicit_and_complete
test_herdr_lab_contract_quotes_foreign_firstmate_path
test_herdr_lab_omission_is_loud_for_ship_and_scout
test_herdr_lab_contract_applies_to_scouts_but_not_secondmates
test_secondmate_no_projects_charter
test_pause_verb_override_renders_all_brief_scaffolds
test_scout_and_secondmate_load_decision_hold_policy
test_scout_and_secondmate_scaffold
test_commit_cadence_is_scaffold_text
test_review_findings_are_the_authors_to_fix
test_the_round_convention_is_not_a_cap

# A PR-raising ship brief must define done as PUSHED AND VERIFIED, and must state
# it as a loop over every change to the branch rather than a first-pass sequence.
# Measured 2026-09-16 on fm-brief-attach-ownership-a3: the worker made its fix
# commit 0b16c1b3, reported `done: PR .../97`, and stopped with the PR's head
# still at the pre-fix 8b2da7d5, so firstmate read a red that was CI's verdict on
# the version BEFORE the fix. The brief had told it completion was "committed on
# your branch", and its only push instruction was welded to opening the PR - an
# event that happens once, so a later fix round was addressed by nothing at all.
# The `done:` line must therefore be owed to bin/fm-pr-green.sh's verdict, which
# reads the PR's OWN head commit and so cannot be satisfied by an unpushed fix.
test_pr_briefs_define_done_as_pushed_and_verified() {
  local home id proj brief
  home="$TMP_ROOT/done-pushed-home"
  write_registry "$home"

  for id_proj in "brief-done-nm-d1:no-registry-proj" "brief-done-dpr-d2:direct-proj"; do
    id=${id_proj%%:*}
    proj=${id_proj##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" "$proj" >/dev/null 2>&1
    brief="$home/data/$id/brief.md"
    assert_grep "fm-pr-green.sh" "$brief" \
      "$id: the brief must owe its done line to fm-pr-green.sh's verdict"
    assert_grep 'done: PR {url} checks green at {sha}' "$brief" \
      "$id: the brief must require the verified done line quoting the confirmed sha"
  done

  # The direct-PR brief is the one the incident happened on: it has no pipeline
  # pushing for it, so both defects have to be gone from its own text.
  brief="$home/data/brief-done-dpr-d2/brief.md"
  assert_no_grep "The task is complete only when committed on your branch." "$brief" \
    "direct-PR: completion must not be defined as merely committed"
  assert_grep "PUSHED and the PR carrying it is green" "$brief" \
    "direct-PR: completion must be defined as pushed and green"
  assert_grep "the same loop applies, not just the first time" "$brief" \
    "direct-PR: the push-and-confirm rule must be stated as a loop over later changes"
  pass "fm-brief.sh: a PR brief defines done as pushed and verified, as a loop"
}

# The local-only brief is the one mode where "committed, never pushed" is right:
# it has no remote at all. The loop above must not have leaked into it.
test_local_only_brief_still_stops_at_committed() {
  local home brief
  home="$TMP_ROOT/done-local-home"
  write_registry "$home"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-done-lo-d3 local-proj >/dev/null 2>&1
  brief="$home/data/brief-done-lo-d3/brief.md"
  assert_grep "Do NOT push, do NOT open a PR, do NOT merge." "$brief" \
    "local-only: the brief must still forbid pushing"
  assert_no_grep "fm-pr-green.sh" "$brief" \
    "local-only: a mode with no PR must not be sent to confirm one"
  pass "fm-brief.sh: the local-only brief still completes at committed"
}

# On a CI-waived task the waiver line has to be in the PR body BEFORE the push
# that starts CI, because editing a body afterwards re-runs nothing. So the
# loop's own push order must defer to the handshake rather than state a second,
# wrong order ("commit, push") for exactly the later rounds it exists to address.
test_waived_brief_states_one_push_order_for_later_rounds() {
  local home brief
  home="$TMP_ROOT/done-waived-home"
  write_registry "$home"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-done-ci-d4 direct-proj >/dev/null 2>&1
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" --apply-testing-skip brief-done-ci-d4 \
    --mode direct-PR --ci-skip >/dev/null 2>&1
  brief="$home/data/brief-done-ci-d4/brief.md"
  assert_grep "take the handshake step 5 below" "$brief" \
    "waived: the later-round loop must defer its push order to the waiver handshake"
  assert_no_grep "the same first time: commit, push," "$brief" \
    "waived: the loop must not state a bare push order beside the handshake's"
  assert_grep "and only THEN push." "$brief" \
    "waived: step 5 must put the fresh waiver line in the body before the push"
  pass "fm-brief.sh: a waived brief states one push order for later rounds"
}

test_the_brief_keeps_the_worker_out_of_the_answer_loop
test_captain_driven_review_decisions_go_to_the_window
test_pr_briefs_define_done_as_pushed_and_verified
test_local_only_brief_still_stops_at_committed
test_waived_brief_states_one_push_order_for_later_rounds
test_captain_driven_worker_is_woken_in_its_window
