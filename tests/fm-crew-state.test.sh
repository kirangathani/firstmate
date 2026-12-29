#!/usr/bin/env bash
# Behavior tests for bin/fm-crew-state.sh - the deterministic crew-current-state
# helper.
#
# The status file (state/<id>.status) is a best-effort append-only EVENT LOG, so
# `tail -1` of it reports the last event, not the current state. fm-crew-state
# reads the AUTHORITATIVE source (a matching no-mistakes run-step, else the
# pane busy-signature) and reconciles the possibly-stale log against it. These
# cases pin every branch of that logic, hermetically, over real throwaway git
# repos with a fake `no-mistakes` (run-step source) and a fake `tmux` (pane
# source):
#   (a) active run-step is authoritative                          -> run-step
#   (b) needs-decision/blocked log + resumed run = SUPERSEDED     -> run-step
#   (c) genuine parked run + needs-decision log = NOT superseded  -> run-step
#   (d) terminal run-step (passed/failed) is authoritative        -> run-step
#   (e) cross-branch attribution: this branch's own run found via list lookup
#   (f) no run + busy pane                                        -> pane
#   (g) no run + idle pane falls to the status-log verb           -> status-log
#   (h) dead pane: no run -> unknown/none; with a run -> run-step (not the shell)
#   (i) kind=scout skips the run lookup                           -> pane/status-log
#   (j) torn-down worktree / missing meta                         -> unknown/none
#   (k) crew_is_provably_working end-to-end over the REAL helper (not a canned
#       fake fm-crew-state.sh verdict): cross-branch attribution via the runs
#       list -> absorbed; genuinely no run anywhere + idle pane -> surfaced.
#       This is the direct regression pair for the 2026-07-02 herdr incident,
#       proving the watcher's own absorb-only-when-provably-working predicate
#       benefits from the fix in both directions.
#   (l) recycled worktree slot: a task whose meta records a pool slot that has
#       since been re-leased to a DIFFERENT live task must never inherit the
#       new occupant's run as its own. Regression set for the 2026-07-30
#       incident (nm-flow-view-r7 / fm-upstream-sync-b3 / kept-exec-p2, three
#       metas recording one identical slot path): the dead tasks report their
#       own terminal run (via the runs list) or unknown, never working; the
#       live occupant still reports working; a crew whose own fm/<id> run is
#       genuinely in flight still reports from its run step; a stale `running`
#       row with no CONFIRMED-alive agent reads unknown, not working; and every
#       verdict states the observed branch mismatch, never a re-lease it cannot
#       prove.
#   (m) ownership, not the branch name, decides attribution: a crew off the
#       fm/<id> contract but in a worktree no other task records keeps full
#       run-step attribution WHILE its own agent process is confirmed alive (so
#       a gate-parked crew surfaces instead of being absorbed as a busy pane),
#       loses it on any other liveness reading, and loses it outright once
#       another meta records the same resolved worktree path. Wherever
#       attribution is withheld like that, none of the three healthy-verdict
#       sites may hand one back: an active run record, a coarse `running` row
#       and a busy pane all read unknown, so the backends and harnesses that can
#       never read `alive` do not recover one through a side door. A crew still
#       on its own fm/<id> is never in that tier, so a closed window over an
#       in-flight run keeps reporting working. The repo-wide runs list is
#       queried for fm/<id> only, never a shared branch name.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"

CREW_STATE="$ROOT/bin/fm-crew-state.sh"
TMP_ROOT=$(fm_test_tmproot fm-crew-state)
fm_git_identity fmtest fmtest@example.invalid

# A real git repo checked out on <branch>, so the helper's branch attribution
# (git symbolic-ref) resolves like it would for a live crew worktree.
make_repo_on_branch() {  # <dir> <branch>
  local dir=$1 branch=$2
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" commit -q --allow-empty -m init
  git -C "$dir" checkout -q -b "$branch"
}

# A fakebin with a fake `no-mistakes` (serves the env-driven run output) and a
# fake `tmux` (serves a busy or idle pane). The fake no-mistakes mirrors the real
# command surface the helper uses: `axi status`, `axi status --run <id>` (the
# `axi` surface - no runs-listing subcommand exists under it, verified against
# the real CLI), and the actual top-level run-listing command, `no-mistakes
# runs --limit N`, which is plain text - no run id, no quoting - serving
# FM_FAKE_RUNS_LIST verbatim.
make_fakebin() {  # <dir> -> echoes fakebin path
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  axi)
    shift
    case "${1:-}" in
      status)
        shift
        if [ "${1:-}" = --run ]; then printf '%s\n' "${FM_FAKE_AXI_STATUS_RUN:-}"
        else printf '%s\n' "${FM_FAKE_AXI_STATUS:-}"; fi ;;
      logs)
        printf '%s\n' "${FM_FAKE_CI_LOGS:-}" ;;
    esac
    ;;
  runs)
    printf '%s\n' "${FM_FAKE_RUNS_LIST:-}" ;;
esac
exit 0
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  display-message)
    [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] && exit 1
    # The agent-liveness probe (fm_backend_tmux_agent_alive) asks for the pane's
    # foreground command; every other display-message read wants the pane id.
    for arg in "$@"; do
      if [ "$arg" = '#{pane_current_command}' ]; then
        printf '%s\n' "${FM_FAKE_TMUX_COMMAND:-claude}"
        exit 0
      fi
    done
    printf '%%1\n' ;;
  list-panes)
    # Endpoint-liveness primitive (bin/backends/tmux.sh
    # fm_backend_tmux_target_exists): real tmux resolves the target and prints
    # its '#{window_name}', failing on a gone window - which is what
    # FM_FAKE_TMUX_MISSING models here.
    [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] && exit 1
    _t=""; _p=""
    for _a in "$@"; do [ "$_p" = "-t" ] && _t="$_a"; _p="$_a"; done
    printf '%s\n' "${_t##*:}" ;;
  capture-pane)
    [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] && exit 1
    if [ "${FM_FAKE_BUSY:-0}" = 1 ]; then printf 'work in progress\nesc to interrupt\n'
    else printf 'all quiet\n> \n'; fi ;;
esac
exit 0
SH
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  status)
    [ "${2:-}" = --json ] && {
      printf '{"client":{"version":"0.7.1","protocol":14},"server":{"running":true}}\n'
      exit 0
    } ;;
  server)
    exit 0 ;;
  pane)
    case "${2:-}" in
      read)
        [ "${FM_FAKE_HERDR_MISSING:-0}" = 1 ] && exit 1
        if [ "${FM_FAKE_HERDR_BUSY:-0}" = 1 ]; then printf 'work in progress\nesc to interrupt\n'
        else printf 'all quiet\n> \n'; fi
        exit 0 ;;
    esac ;;
  agent)
    case "${2:-}" in
      get)
        [ -n "${FM_FAKE_HERDR_AGENT_STATUS:-}" ] || exit 1
        printf '{"result":{"agent":{"agent_status":"%s"}}}\n' "$FM_FAKE_HERDR_AGENT_STATUS"
        exit 0 ;;
    esac ;;
esac
exit 0
SH
  chmod +x "$fb/no-mistakes" "$fb/tmux" "$fb/herdr"
  printf '%s\n' "$fb"
}

make_no_timeout_toolbin() {  # <dir> -> echoes toolbin path
  local dir=$1 tb="$1/notimeoutbin" tool real
  mkdir -p "$tb"
  for tool in bash git grep sed head cut tail dirname perl; do
    real=$(command -v "$tool" || true)
    [ -n "$real" ] || fail "missing tool for no-timeout path: $tool"
    ln -s "$real" "$tb/$tool"
  done
  printf '%s\n' "$tb"
}

# Run the helper for one case dir. FM_FAKE_* env (run output, busy flag) are read
# from the caller's environment by the fakes above.
# FM_CREW_STATE_DB is pinned for EVERY case, never left to inherit: unset, the
# reader defaults to the operator's own ~/.no-mistakes/state.sqlite, and a case
# whose branch happened to match a real run there would measure that machine
# instead of its fixture. The default here is a path that does not exist, which
# is the "no database" answer; a case that wants one sets FM_FAKE_NM_DB.
run_crew_state() {  # <case-dir> <id>
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" \
    FM_CREW_STATE_DB="${FM_FAKE_NM_DB:-$1/no-such-database.sqlite}" \
    "$CREW_STATE" "$2"
}

new_case() {  # <name> -> echoes case dir with an empty state/
  local d="$TMP_ROOT/$1"
  mkdir -p "$d/state"
  printf '%s\n' "$d"
}

# Clear the fake-driver vars and (re-)mark them exported, so the per-test plain
# assignments below stay exported into the fakes without an `export VAR=$(...)`
# command-substitution assignment (SC2155).
reset_fakes() {
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_AXI_STATUS_RUN=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=0
  FM_FAKE_TMUX_MISSING=0
  # The pane's foreground command, which drives fm_backend_agent_alive: a
  # harness name reads `alive`, a bare shell reads `dead`, anything else
  # (e.g. a generic interpreter) reads `unknown`.
  FM_FAKE_TMUX_COMMAND=claude
  FM_FAKE_HERDR_BUSY=0
  FM_FAKE_HERDR_MISSING=0
  FM_FAKE_HERDR_AGENT_STATUS=""
  FM_FAKE_CI_LOGS=""
  FM_FAKE_NM_DB=""
  export FM_FAKE_NM_DB
  export FM_FAKE_AXI_STATUS FM_FAKE_AXI_STATUS_RUN FM_FAKE_RUNS_LIST FM_FAKE_BUSY FM_FAKE_TMUX_MISSING
  export FM_FAKE_TMUX_COMMAND
  export FM_FAKE_HERDR_BUSY FM_FAKE_HERDR_MISSING FM_FAKE_HERDR_AGENT_STATUS FM_FAKE_CI_LOGS
}

# --- run-object fixtures (TOON, as `no-mistakes axi status` emits) -----------

run_running() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "abc1234"
  pr: ""
  findings: none
  steps[2]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,running,0,0
EOF
}

run_fixing() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: fixing
  head: "abc1234"
  pr: ""
  findings: none
EOF
}

run_top_level_ci() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: ci
  head: "abc1234"
  pr: "https://github.com/o/r/pull/2"
  findings: none
EOF
}

run_parked() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: awaiting_approval
  awaiting_agent: parked 2m10s
  head: "abc1234"
  pr: ""
  findings[2]{id,severity,file,line,action,description}:
    r1,warning,a.go,,auto-fix,ignored error
    r2,error,b.go,,ask-user,changes product behavior
gate: review
EOF
}

run_parked_scalar_gate_running() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "abc1234"
  pr: ""
  findings[1]{id,severity,file,line,action,description}:
    r1,error,b.go,,ask-user,changes product behavior
gate: review
EOF
}

run_parked_in_gate_block() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "abc1234"
  pr: ""
  findings[1]{id,severity,file,line,action,description}:
    r1,error,b.go,,ask-user,changes product behavior
gate:
  step: review
  status: fix_review
steps[3]{step,status,findings,duration_ms}:
  intent,completed,0,0
  review,fix_review,1,0
  test,pending,0,0
EOF
}

# The review conversation's own park (kirangathani/no-mistakes 31b58c7): each
# still-open question is carried as an ask-user finding, the gate is marked
# `waiting_on: answers`, and the questions are listed beside it with their own
# options. Nothing is running and nothing is wedged - the reviewer has said
# everything it can and is waiting on the captain.
run_parked_on_answers() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: awaiting_approval
  awaiting_agent: parked 12m4s
  head: "abc1234"
  pr: ""
  findings[2]{id,severity,file,line,action,description}:
    review-question-q1,warning,a.go,,ask-user,Review question awaiting an answer
    review-question-q2,warning,b.go,,ask-user,Review question awaiting an answer
gate:
  step: review
  status: awaiting_approval
  waiting_on: answers
  review_questions[2]{id,question,options,file}:
    q1,Keep the legacy route?,Keep | Remove,a.go
    q2,Is the cache bound deliberate?,Deliberate | Raise it,b.go
steps[3]{step,status,findings,duration_ms}:
  intent,completed,0,0
  review,awaiting_approval,2,0
  test,pending,0,0
EOF
}

run_passed() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: completed
  head: "abc1234"
  pr: "https://github.com/o/r/pull/1"
  findings: none
outcome: passed
EOF
}

run_failed() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: completed
  head: "abc1234"
  pr: ""
  findings: none
outcome: failed
EOF
}

run_ci_monitoring() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "abc1234"
  pr: "https://github.com/o/r/pull/2"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,running,0,0
EOF
}

run_fixing_ci_running() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: fixing
  head: "abc1234"
  pr: "https://github.com/o/r/pull/2"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,running,0,0
EOF
}

run_ci_fixing() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: fixing
  head: "abc1234"
  pr: "https://github.com/o/r/pull/2"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,fixing,0,0
EOF
}

# ---------------------------------------------------------------------------
# (a) active run-step is authoritative
test_active_run_is_authoritative() {
  reset_fakes
  local d; d=$(new_case active)
  make_repo_on_branch "$d/wt" fm/feat-a
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-a.meta" "window=fm:fm-feat-a" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/feat-a)"
  local out; out=$(run_crew_state "$d" feat-a)
  assert_contains "$out" "state: working" "active run -> working"
  assert_contains "$out" "source: run-step" "active run -> run-step source"
  assert_contains "$out" "validating (running)" "active run reports the step"
  pass "active run-step is authoritative"
}

# (b) needs-decision log + a resumed (running/fixing) run = SUPERSEDED
test_stale_needs_decision_superseded() {
  reset_fakes
  local d; d=$(new_case superseded)
  make_repo_on_branch "$d/wt" fm/feat-b
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-b.meta" "window=fm:fm-feat-b" "worktree=$d/wt" "kind=ship"
  printf 'working: started\nneeds-decision: pick A or B\n' > "$d/state/feat-b.status"
  FM_FAKE_AXI_STATUS="$(run_fixing fm/feat-b)"
  local out; out=$(run_crew_state "$d" feat-b)
  assert_contains "$out" "state: working" "resumed run -> working despite needs-decision log"
  assert_contains "$out" "source: run-step" "resumed run -> run-step source"
  assert_contains "$out" "superseded" "stale needs-decision log flagged superseded"
  pass "stale needs-decision over active run is superseded"
}

# blocked log + a resumed run is also superseded
test_stale_blocked_superseded() {
  reset_fakes
  local d; d=$(new_case superseded-blocked)
  make_repo_on_branch "$d/wt" fm/feat-bb
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-bb.meta" "window=fm:fm-feat-bb" "worktree=$d/wt" "kind=ship"
  printf 'blocked: waiting on review answer\n' > "$d/state/feat-bb.status"
  FM_FAKE_AXI_STATUS="$(run_running fm/feat-bb)"
  local out; out=$(run_crew_state "$d" feat-bb)
  assert_contains "$out" "state: working" "resumed run -> working despite blocked log"
  assert_contains "$out" "superseded" "stale blocked log flagged superseded"
  pass "stale blocked over active run is superseded"
}

# (c) genuine parked run + needs-decision log AGREE -> parked, NOT superseded
test_genuine_parked_not_superseded() {
  reset_fakes
  local d; d=$(new_case parked)
  make_repo_on_branch "$d/wt" fm/feat-c
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-c.meta" "window=fm:fm-feat-c" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: review gate\n' > "$d/state/feat-c.status"
  FM_FAKE_AXI_STATUS="$(run_parked fm/feat-c)"
  local out; out=$(run_crew_state "$d" feat-c)
  assert_contains "$out" "state: parked" "genuine parked run -> parked"
  assert_contains "$out" "source: run-step" "parked -> run-step source"
  assert_contains "$out" "2 finding(s)" "parked includes gate finding count"
  assert_contains "$out" "ask-user" "parked surfaces ask-user finding"
  assert_not_contains "$out" "superseded" "agreeing parked+needs-decision not flagged stale"
  pass "genuine parked run is not flagged superseded"
}

test_scalar_gate_parked_not_superseded() {
  reset_fakes
  local d; d=$(new_case parked-scalar-gate)
  make_repo_on_branch "$d/wt" fm/feat-cs
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cs.meta" "window=fm:fm-feat-cs" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: review gate\n' > "$d/state/feat-cs.status"
  FM_FAKE_AXI_STATUS="$(run_parked_scalar_gate_running fm/feat-cs)"
  local out; out=$(run_crew_state "$d" feat-cs)
  assert_contains "$out" "state: parked" "scalar gate wait -> parked"
  assert_contains "$out" "source: run-step" "scalar gate wait -> run-step source"
  assert_contains "$out" "parked at review" "scalar gate wait names the gate"
  assert_contains "$out" "1 finding(s)" "scalar gate wait includes finding count"
  assert_not_contains "$out" "superseded" "scalar gate wait not flagged stale"
  pass "scalar gate parked run is not flagged superseded"
}

test_waiting_on_answers_is_named_apart_from_an_ordinary_gate_park() {
  reset_fakes
  local d; d=$(new_case parked-on-answers)
  make_repo_on_branch "$d/wt" fm/feat-qa
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-qa.meta" "window=fm:fm-feat-qa" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_parked_on_answers fm/feat-qa)"
  local out; out=$(run_crew_state "$d" feat-qa)
  assert_contains "$out" "state: parked" "a run waiting on answers is not parked"
  assert_contains "$out" "parked at review" "the answers park does not name its gate"
  assert_contains "$out" "waiting on answers: 2 review question(s) for the captain" \
    "the answers park reads like an ordinary gate park, so nobody can see what it is owed"
  assert_not_contains "$out" "validating" "a run waiting on answers was reported as still validating"
  pass "a run waiting on the captain's answers is named apart from an ordinary gate park"
}

test_waiting_on_answers_offers_no_progress_token() {
  reset_fakes
  local d; d=$(new_case answers-no-token)
  make_repo_on_branch "$d/wt" fm/feat-qb
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-qb.meta" "window=fm:fm-feat-qb" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_parked_on_answers fm/feat-qb)"
  # The helper passes one argument, so the flag is given to the reader directly.
  local out
  out=$(PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" \
    FM_CREW_STATE_DB="$d/no-such-database.sqlite" "$CREW_STATE" --progress feat-qb)
  assert_not_contains "$out" "progress: " \
    "a run waiting on answers offered a frozen-step token, which would make the stall alarm fire on a captain who has not answered yet"
  pass "waiting on answers offers no progress token, so the stalled-validation alarm cannot fire on it"
}

test_gate_block_parked_not_superseded() {
  reset_fakes
  local d; d=$(new_case parked-gate-block)
  make_repo_on_branch "$d/wt" fm/feat-cb
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cb.meta" "window=fm:fm-feat-cb" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: review gate\n' > "$d/state/feat-cb.status"
  FM_FAKE_AXI_STATUS="$(run_parked_in_gate_block fm/feat-cb)"
  local out; out=$(run_crew_state "$d" feat-cb)
  assert_contains "$out" "state: parked" "gate block wait -> parked"
  assert_contains "$out" "source: run-step" "gate block wait -> run-step source"
  assert_contains "$out" "parked at review" "gate block wait names the gate"
  assert_contains "$out" "1 finding(s)" "gate block wait includes finding count"
  assert_not_contains "$out" "superseded" "gate block wait not flagged stale"
  pass "gate block parked run is not flagged superseded"
}

test_ci_ready_done_log_beats_monitoring_run() {
  reset_fakes
  local d; d=$(new_case ci-ready)
  make_repo_on_branch "$d/wt" fm/feat-ci
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-ci.meta" "window=fm:fm-feat-ci" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-ci.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-ci)"
  local out; out=$(run_crew_state "$d" feat-ci)
  assert_contains "$out" "state: done" "ci-ready status log -> done"
  assert_contains "$out" "source: status-log" "ci-ready state comes from the status log"
  assert_contains "$out" "checks green" "ci-ready detail preserves the report"
  assert_not_contains "$out" "state: working" "ci-ready is not hidden by monitoring run"
  pass "ci-ready status log beats monitoring run"
}

# Regression for the PR #252 incident: the crew's own status log never got a
# "done: ... checks green" line (log_reports_ci_ready above does not apply),
# but the ci step's log tail shows CI is actually green and only waiting on
# merge/close. fm-crew-state must surface this as done, not "validating
# (running)", so a green PR is never silently absorbed as still-in-progress.
test_ci_monitoring_checks_green_surfaces_done() {
  reset_fakes
  local d; d=$(new_case ci-green)
  make_repo_on_branch "$d/wt" fm/feat-cigreen
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cigreen.meta" "window=fm:fm-feat-cigreen" "worktree=$d/wt" "kind=ship"
  # No status-log line at all: the crew never reported its own checks-green line.
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cigreen)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
CI checks running, waiting for results...
all CI checks passed - still monitoring until merged or closed
EOF
)
  local out; out=$(run_crew_state "$d" feat-cigreen)
  assert_contains "$out" "state: done" "green ci-monitor run -> done"
  assert_contains "$out" "source: run-step" "green ci-monitor -> run-step source"
  assert_contains "$out" "checks green" "green ci-monitor detail mentions checks green"
  assert_not_contains "$out" "state: working" "green ci-monitor must not read as still validating"
  pass "ci-monitoring run with checks already green surfaces done"
}

test_top_level_ci_checks_green_surfaces_done() {
  reset_fakes
  local d; d=$(new_case top-level-ci-green)
  make_repo_on_branch "$d/wt" fm/feat-topcigreen
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-topcigreen.meta" "window=fm:fm-feat-topcigreen" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_top_level_ci fm/feat-topcigreen)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-topcigreen)
  assert_contains "$out" "state: done" "top-level ci with green log -> done"
  assert_contains "$out" "source: run-step" "top-level ci green -> run-step source"
  assert_contains "$out" "checks green" "top-level ci green detail mentions checks green"
  assert_not_contains "$out" "state: working" "top-level ci green must not stay working"
  pass "top-level ci status uses ci log green marker"
}

test_ci_monitoring_no_checks_terminal_surfaces_done() {
  reset_fakes
  local d; d=$(new_case ci-nochecks)
  make_repo_on_branch "$d/wt" fm/feat-cinochecks
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cinochecks.meta" "window=fm:fm-feat-cinochecks" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cinochecks)"
  FM_FAKE_CI_LOGS="no CI checks reported - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-cinochecks)
  assert_contains "$out" "state: done" "terminal no-checks ci-monitor run -> done"
  assert_contains "$out" "checks green" "terminal no-checks ci-monitor detail mentions checks green"
  pass "terminal no-checks ci-monitor marker surfaces done"
}

test_ci_monitoring_green_then_rearm_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-green-then-rearm)
  make_repo_on_branch "$d/wt" fm/feat-cirearm
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cirearm.meta" "window=fm:fm-feat-cirearm" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cirearm)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
all CI checks passed - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
EOF
)
  local out; out=$(run_crew_state "$d" feat-cirearm)
  assert_contains "$out" "state: working" "base-advance rearm marker -> working"
  assert_not_contains "$out" "state: done" "base-advance rearm marker must not read as done"
  assert_not_contains "$out" "checks green" "base-advance rearm marker must not read as checks green"
  pass "base-advance rearm after green stays working"
}

test_ci_monitoring_no_checks_yet_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-nochecks-yet)
  make_repo_on_branch "$d/wt" fm/feat-cinochecksyet
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cinochecksyet.meta" "window=fm:fm-feat-cinochecksyet" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cinochecksyet)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
no CI checks reported - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
no CI checks reported yet, waiting for checks to register...
EOF
)
  local out; out=$(run_crew_state "$d" feat-cinochecksyet)
  assert_contains "$out" "state: working" "pending no-checks marker -> working"
  assert_not_contains "$out" "state: done" "pending no-checks marker must not read as done"
  assert_not_contains "$out" "checks green" "pending no-checks marker must not read as checks green"
  pass "pending no-checks ci-monitor marker stays working"
}

test_ci_monitoring_still_waiting_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-waiting)
  make_repo_on_branch "$d/wt" fm/feat-ciwait
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-ciwait.meta" "window=fm:fm-feat-ciwait" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-ciwait)"
  FM_FAKE_CI_LOGS="CI checks running, waiting for results..."
  local out; out=$(run_crew_state "$d" feat-ciwait)
  assert_contains "$out" "state: working" "ci step still red -> working"
  assert_not_contains "$out" "checks green" "no green marker present -> no checks-green detail"
  pass "ci-monitoring run with checks not yet green stays working"
}

# A later merge-conflict auto-fix round after an earlier green reading must
# not be masked: the MOST RECENT marker in the log tail wins.
test_ci_monitoring_green_then_new_issue_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-green-then-issue)
  make_repo_on_branch "$d/wt" fm/feat-cirelapse
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cirelapse.meta" "window=fm:fm-feat-cirelapse" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cirelapse)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
all CI checks passed - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
issues detected: merge conflict - auto-fixing (attempt 2/10)...
EOF
)
  local out; out=$(run_crew_state "$d" feat-cirelapse)
  assert_contains "$out" "state: working" "a later relapse marker must win over an earlier green one"
  assert_not_contains "$out" "state: done" "relapsed ci run must not read as done"
  pass "a fresh issue after an earlier green reading is not masked"
}

test_ci_ready_done_log_relapse_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-ready-then-relapse)
  make_repo_on_branch "$d/wt" fm/feat-cireadyrelapse
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cireadyrelapse.meta" "window=fm:fm-feat-cireadyrelapse" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-cireadyrelapse.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cireadyrelapse)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
all CI checks passed - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
CI checks running, waiting for results...
EOF
)
  local out; out=$(run_crew_state "$d" feat-cireadyrelapse)
  assert_contains "$out" "state: working" "a stale ready status must not mask a later CI relapse"
  assert_contains "$out" "source: run-step" "relapsed ci run remains run-step sourced"
  assert_not_contains "$out" "state: done" "relapsed ci run with stale done log must not read as done"
  pass "stale checks-green status log does not mask CI relapse"
}

test_ci_fixing_after_green_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-fixing-after-green)
  make_repo_on_branch "$d/wt" fm/feat-cifixing
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cifixing.meta" "window=fm:fm-feat-cifixing" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-cifixing.status"
  FM_FAKE_AXI_STATUS="$(run_ci_fixing fm/feat-cifixing)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-cifixing)
  assert_contains "$out" "state: working" "ci fixing step must stay working"
  assert_contains "$out" "source: run-step" "ci fixing remains run-step sourced"
  assert_not_contains "$out" "state: done" "ci fixing must not read as checks-green done"
  pass "ci fixing is not overridden by an earlier green marker"
}

test_top_level_fixing_ci_running_after_green_stays_working() {
  reset_fakes
  local d; d=$(new_case top-level-fixing-ci-running)
  make_repo_on_branch "$d/wt" fm/feat-topfixingci
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-topfixingci.meta" "window=fm:fm-feat-topfixingci" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_fixing_ci_running fm/feat-topfixingci)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-topfixingci)
  assert_contains "$out" "state: working" "top-level fixing with ci running must stay working"
  assert_contains "$out" "source: run-step" "top-level fixing with ci running remains run-step sourced"
  assert_contains "$out" "validating (fixing)" "top-level fixing keeps fixing detail"
  assert_not_contains "$out" "state: done" "top-level fixing must not use stale green marker"
  pass "top-level fixing is not overridden by a stale ci running row"
}

test_top_level_fixing_done_log_stays_working() {
  reset_fakes
  local d; d=$(new_case top-level-fixing-done-log)
  make_repo_on_branch "$d/wt" fm/feat-topfixing
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-topfixing.meta" "window=fm:fm-feat-topfixing" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-topfixing.status"
  FM_FAKE_AXI_STATUS="$(run_fixing fm/feat-topfixing)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-topfixing)
  assert_contains "$out" "state: working" "top-level fixing must stay working"
  assert_contains "$out" "source: run-step" "top-level fixing remains run-step sourced"
  assert_contains "$out" "validating (fixing)" "top-level fixing keeps fixing detail"
  assert_not_contains "$out" "state: done" "top-level fixing must not read as stale checks-green done"
  pass "top-level fixing is not overridden by a stale done log"
}

# (d) terminal run-step is authoritative
test_terminal_passed() {
  reset_fakes
  local d; d=$(new_case passed)
  make_repo_on_branch "$d/wt" fm/feat-d
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-d.meta" "window=fm:fm-feat-d" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_passed fm/feat-d)"
  local out; out=$(run_crew_state "$d" feat-d)
  assert_contains "$out" "state: done" "passed run -> done"
  assert_contains "$out" "source: run-step" "passed -> run-step source"
  pass "terminal passed run is authoritative"
}

test_terminal_failed() {
  reset_fakes
  local d; d=$(new_case failed)
  make_repo_on_branch "$d/wt" fm/feat-e
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-e.meta" "window=fm:fm-feat-e" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_failed fm/feat-e)"
  local out; out=$(run_crew_state "$d" feat-e)
  assert_contains "$out" "state: failed" "failed run -> failed"
  assert_contains "$out" "source: run-step" "failed -> run-step source"
  pass "terminal failed run is authoritative"
}

# A run that stopped on a merge conflict with main handed its Merge step to the
# worker, so it is the worker's next attach that is owed, not a dead run. The
# status is the real capture (tests/fixtures/nm-attach/PROVENANCE.md).
test_a_merge_conflict_stop_is_parked_not_failed() {
  reset_fakes
  local d; d=$(new_case base-merge)
  make_repo_on_branch "$d/wt" fm/eln-drop-variables-w7
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/eln-drop-variables-w7.meta" "window=fm:fm-eln-drop-variables-w7" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(cat "$ROOT/tests/fixtures/nm-attach/axi-status-base-merge-conflict.toon")"
  local out; out=$(run_crew_state "$d" eln-drop-variables-w7)
  assert_contains "$out" "state: parked" "a merge conflict stop must read as owed to the worker"
  assert_contains "$out" "BASE_MERGE_CONFLICT" "the detail must name the outcome"
  pass "a run stopped on a merge conflict with main is parked on the worker, not failed"
}

# (e) cross-branch attribution: `axi status` returns ANOTHER branch's run (the
# routine case once more than one crew validates the same underlying repo
# concurrently - they share ONE no-mistakes repo registration), so the helper
# falls back to the real top-level `no-mistakes runs` listing to learn whether
# THIS branch has an active run of its own. Regression coverage for the
# 2026-07-02 herdr incident: the old fallback shelled out to `no-mistakes axi`
# (bare) expecting a `runs[N]{...}:` TOON table that the real CLI never emits
# (verified against the installed v1.32.2 - the `axi` surface has no
# runs-listing subcommand at all), so attribution silently failed every time
# the repo-wide answer was not this crew's own branch.
test_cross_branch_attribution_via_runs_list() {
  reset_fakes
  local d; d=$(new_case crossbranch)
  make_repo_on_branch "$d/wt" fm/feat-f
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-f.meta" "window=fm:fm-feat-f" "worktree=$d/wt" "kind=ship"
  # The repo-wide active/most-recent run belongs to a different crew's branch.
  FM_FAKE_AXI_STATUS="$(run_running fm/other-crew)"
  # Real `no-mistakes runs` shape: plain text, newest-first, no run id, no
  # quoting - "<status> <branch> <short-sha> <date> [<pr-url>]".
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/other-crew aaaaaaa  2026-07-02 22:10
  running    fm/feat-f bbbbbbb  2026-07-02 22:05
EOF
)"
  local out; out=$(run_crew_state "$d" feat-f)
  assert_contains "$out" "state: working" "this branch's own run attributed via the runs list"
  assert_contains "$out" "source: run-step" "runs-list-resolved run -> run-step source"
  pass "cross-branch run is attributed via the real runs list"
}

# The runs list is newest-first; a branch with an OLDER completed run must not
# shadow its own newer active one - the first (topmost) matching row wins.
test_cross_branch_attribution_picks_most_recent_row() {
  reset_fakes
  local d; d=$(new_case crossbranch-mostrecent)
  make_repo_on_branch "$d/wt" fm/feat-fq
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-fq.meta" "window=fm:fm-feat-fq" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/other-crew)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/other-crew aaaaaaa  2026-07-02 22:10
  running    fm/feat-fq ccccccc  2026-07-02 21:50
  completed  fm/feat-fq bbbbbbb  2026-07-02 20:00  https://github.com/o/r/pull/1
EOF
)"
  local out; out=$(run_crew_state "$d" feat-fq)
  assert_contains "$out" "state: working" "most recent (running) row wins over an older completed row"
  assert_contains "$out" "source: run-step" "most-recent-row resolution -> run-step source"
  pass "cross-branch attribution picks the branch's most recent row"
}

test_coarse_run_does_not_probe_other_branch_ci_log_for_ready_status() {
  reset_fakes
  local d; d=$(new_case coarse-ready-other-log)
  make_repo_on_branch "$d/wt" fm/feat-coarseready
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-coarseready.meta" "window=fm:fm-feat-coarseready" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/4 checks green\n' > "$d/state/feat-coarseready.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/other-crew)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/other-crew aaaaaaa  2026-07-02 22:10
  running    fm/feat-coarseready bbbbbbb  2026-07-02 22:05
EOF
)"
  FM_FAKE_CI_LOGS="CI checks running, waiting for results..."
  local out; out=$(run_crew_state "$d" feat-coarseready)
  assert_contains "$out" "state: done" "coarse ready status -> done"
  assert_contains "$out" "source: status-log" "coarse ready status remains status-log sourced"
  assert_not_contains "$out" "state: working" "coarse ready status must not be suppressed by another branch log"
  pass "coarse run does not probe another branch's ci log"
}

# A different-branch run with NO matching runs-list row must NOT be
# misattributed, and must not be treated as a false "working" verdict either.
test_other_branch_run_ignored() {
  reset_fakes
  local d; d=$(new_case otherbranch)
  make_repo_on_branch "$d/wt" fm/feat-g
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-g.meta" "window=fm:fm-feat-g" "worktree=$d/wt" "kind=ship"
  printf 'done: implemented, ready to validate\n' > "$d/state/feat-g.status"
  FM_FAKE_AXI_STATUS="$(run_running fm/some-other)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/some-other aaaaaaa  2026-07-02 22:10
EOF
)"
  FM_FAKE_BUSY=0
  local out; out=$(run_crew_state "$d" feat-g)
  assert_not_contains "$out" "source: run-step" "another branch's run not misattributed"
  assert_contains "$out" "source: status-log" "no own run -> falls back to status-log"
  assert_contains "$out" "state: done" "falls back to the log verb"
  pass "another branch's run is ignored, falls back"
}

# (l) The exact 2026-07-30 incident shape: three metas record the IDENTICAL
# worktree slot path. The slot's first two lessees (nm-flow-view-r7,
# fm-upstream-sync-b3) died without teardown, so their metas survived; the
# slot was then re-leased to kept-exec-p2, which is live and mid-validation
# on its own branch fm/kept-exec-p2. Before the fix, the run attribution
# keyed on the branch the recorded worktree is checked out on, so BOTH dead
# tasks matched the live task's run and reported `working - validating
# (running)`. Keyed on each task's own fm/<id>: the dead task with a real
# terminal run reports failed from the runs list, the dead task with no run
# at all reports unknown (its own endpoint is gone), and the live occupant
# still reports working from its full run-step.
test_recycled_slot_dead_tasks_not_working() {
  reset_fakes
  local d; d=$(new_case recycled-slot)
  # ONE slot directory, checked out on the CURRENT lessee's branch.
  make_repo_on_branch "$d/slot" fm/kept-exec-p2
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/nm-flow-view-r7.meta"   "window=fm:fm-nm-flow-view-r7"   "worktree=$d/slot" "kind=ship"
  fm_write_meta "$d/state/fm-upstream-sync-b3.meta" "window=fm:fm-fm-upstream-sync-b3" "worktree=$d/slot" "kind=ship"
  fm_write_meta "$d/state/kept-exec-p2.meta"      "window=fm:fm-kept-exec-p2"      "worktree=$d/slot" "kind=ship"
  # `axi status` from inside the slot answers for the current lessee's run.
  FM_FAKE_AXI_STATUS="$(run_running fm/kept-exec-p2)"
  # Repo-wide runs list, newest-first: the live run, and nm-flow-view-r7's own
  # real terminal outcome (failed - "daemon shutting down" in the incident).
  # fm-upstream-sync-b3 never had a run at all.
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/kept-exec-p2 bbbbbbb  2026-07-30 11:00
  failed     fm/nm-flow-view-r7 aaaaaaa  2026-07-30 10:00
EOF
)"
  # Both dead tasks' windows are gone (and the live one's health is judged by
  # its run-step, not the shell, so one shared dead-tmux fake serves all three).
  FM_FAKE_TMUX_MISSING=1

  local out
  out=$(run_crew_state "$d" nm-flow-view-r7)
  assert_not_contains "$out" "state: working" "dead first lessee must not inherit the new occupant's run"
  assert_contains "$out" "state: failed" "dead first lessee reports its own terminal run"
  assert_contains "$out" "source: run-step" "own terminal run found via the runs list"
  assert_contains "$out" "worktree not on fm/nm-flow-view-r7 (now on fm/kept-exec-p2)" \
    "detail states the observed branch mismatch"
  assert_not_contains "$out" "re-leased" "the detail must not claim more than the mismatch proves"

  # The no-run-row case carries the same observation: with no run to report,
  # this line is all recovery has to learn that the recorded worktree may no
  # longer hold this task's unlanded work.
  out=$(run_crew_state "$d" fm-upstream-sync-b3)
  assert_not_contains "$out" "state: working" "dead second lessee must not inherit the new occupant's run"
  assert_contains "$out" "state: unknown" "no run of its own + dead endpoint -> unknown"
  assert_contains "$out" "source: none" "no run of its own + dead endpoint -> none source"
  assert_contains "$out" "worktree not on fm/fm-upstream-sync-b3 (now on fm/kept-exec-p2)" \
    "the branch-mismatch observation survives onto the no-run path"

  out=$(run_crew_state "$d" kept-exec-p2)
  assert_contains "$out" "state: working" "the live current lessee still reports working"
  assert_contains "$out" "source: run-step" "the live current lessee keeps its full run-step source"
  assert_contains "$out" "validating (running)" "the live current lessee keeps step detail"
  assert_not_contains "$out" "worktree not on" "the current lessee's own worktree draws no mismatch note"
  pass "recycled slot: dead lessees are not reported working, live lessee is"
}

# The precedence's intended case must survive the recycling fix even ACROSS a
# re-lease: a crew whose own fm/<id> run is genuinely still in flight after its
# slot lapsed still reports working from the runs list. The coarse row alone is
# not enough for that (see the uncorroborated cases below) - it is corroborated
# by a CONFIRMED-alive agent process, the pane's foreground command being one of
# the verified harness binaries.
test_recycled_slot_own_run_still_in_flight_reports_working() {
  reset_fakes
  local d; d=$(new_case recycled-slot-live-run)
  make_repo_on_branch "$d/slot" fm/new-occupant
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-lapsed.meta" "window=fm:fm-feat-lapsed" "worktree=$d/slot" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/new-occupant)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/new-occupant bbbbbbb  2026-07-30 11:00
  running    fm/feat-lapsed aaaaaaa  2026-07-30 10:30
EOF
)"
  FM_FAKE_TMUX_COMMAND=claude
  local out; out=$(run_crew_state "$d" feat-lapsed)
  assert_contains "$out" "state: working" "own genuinely in-flight run still reports working"
  assert_contains "$out" "source: run-step" "own in-flight run found via the runs list"
  assert_contains "$out" "worktree not on fm/feat-lapsed (now on fm/new-occupant)" \
    "detail still states the observed branch mismatch"
  pass "a genuinely in-flight run survives its slot being re-leased"
}

# The runs list is not rewritten when a worker is killed, so a row left at
# `running` for a task that already lost its worktree slot is not evidence of a
# live worker. Nothing short of a CONFIRMED-alive agent corroborates it, and all
# three non-alive readings must land on unknown - which SURFACES - rather than
# working, which crew_absorb_class would absorb as healthy:
#   - a bare shell: the canonical dead-without-teardown shape, since the harness
#     is launched INTO the endpoint's shell and only teardown removes the window,
#     so pane presence alone would still read as live here;
#   - an unclassifiable foreground command (fm_backend_agent_alive's `unknown`,
#     which its contract forbids licensing anything from);
#   - a gone endpoint.
test_recycled_slot_stale_running_row_without_live_agent_is_unknown() {
  reset_fakes
  local d; d=$(new_case recycled-slot-stale-row)
  make_repo_on_branch "$d/slot" fm/new-occupant2
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-killed.meta" "window=fm:fm-feat-killed" "worktree=$d/slot" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/new-occupant2)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/new-occupant2 bbbbbbb  2026-07-30 11:00
  running    fm/feat-killed aaaaaaa  2026-07-30 10:30
EOF
)"

  local out probe
  for probe in bash node; do
    FM_FAKE_TMUX_COMMAND=$probe
    out=$(run_crew_state "$d" feat-killed)
    assert_not_contains "$out" "state: working" \
      "a stale running row with no confirmed agent ($probe) must not read working"
    assert_contains "$out" "state: unknown" "uncorroborated running row ($probe) -> unknown"
    assert_contains "$out" "no live agent process is confirmed" \
      "detail says why the row was not trusted ($probe)"
    PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-killed \
      && fail "a killed crew ($probe) with only a stale running row was treated as provably working"
  done

  reset_fakes
  FM_FAKE_AXI_STATUS="$(run_running fm/new-occupant2)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/new-occupant2 bbbbbbb  2026-07-30 11:00
  running    fm/feat-killed aaaaaaa  2026-07-30 10:30
EOF
)"
  FM_FAKE_TMUX_MISSING=1
  out=$(run_crew_state "$d" feat-killed)
  assert_contains "$out" "state: unknown" "a gone endpoint also fails to corroborate the row"
  assert_contains "$out" "no live agent process is confirmed" "detail says why the row was not trusted"
  pass "a stale running row on a lapsed slot is not reported working"
}

# The same not-proven-so-not-healthy rule reaches the case with NO foreign-slot
# evidence at all: a crew that created fm/<id>, started validating, moved its own
# worktree onto another branch and then died. No other meta records the slot, so
# WT_FOREIGN is 0, `axi status` answers for some other branch, and the repo-wide
# list still carries this task's own fm/<id> row at `running` because that list
# is never rewritten when a worker is killed. Without a confirmed-live agent
# that row must not report working - it would be absorbed as healthy - and with
# one it still must, so both directions are pinned here.
test_off_contract_coarse_running_row_needs_a_live_agent() {
  reset_fakes
  local d; d=$(new_case off-contract-coarse-running)
  make_repo_on_branch "$d/wt" my-own-fix
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-moved.meta" "window=fm:fm-feat-moved" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/some-other)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/some-other bbbbbbb  2026-07-30 11:00
  running    fm/feat-moved aaaaaaa  2026-07-30 10:30
EOF
)"

  local out probe
  for probe in bash node; do
    FM_FAKE_TMUX_COMMAND=$probe
    out=$(run_crew_state "$d" feat-moved)
    assert_not_contains "$out" "state: working" \
      "an off-contract crew with no confirmed agent ($probe) must not read working off a stale row"
    assert_contains "$out" "state: unknown" "uncorroborated running row on an off-contract worktree -> unknown"
    assert_contains "$out" "no live agent process is confirmed" \
      "detail says why the row was not trusted ($probe)"
    PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-moved \
      && fail "an off-contract crew ($probe) with only a stale running row was absorbed"
  done

  FM_FAKE_TMUX_COMMAND=claude
  out=$(run_crew_state "$d" feat-moved)
  assert_contains "$out" "state: working" "with a live agent the same row still reports working"
  assert_contains "$out" "source: run-step" "and keeps the run-step source"
  pass "an off-contract coarse running row reports working only with a live agent"
}

# The same rule at the FULL run-record site: `axi status` run from inside a
# worktree with no run for its current branch falls back to some other branch's
# run as informational display, which can be this task's own fm/<id> record -
# and a record is no more rewritten when its worker is killed than a runs-list
# row is. Off the contract with no confirmed-live agent that must read unknown;
# with a live agent it keeps its full step detail.
test_off_contract_full_run_record_needs_a_live_agent() {
  reset_fakes
  local d; d=$(new_case off-contract-full-record)
  make_repo_on_branch "$d/wt" my-own-fix
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-record.meta" "window=fm:fm-feat-record" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/feat-record)"
  FM_FAKE_RUNS_LIST=""

  local out probe
  for probe in bash node; do
    FM_FAKE_TMUX_COMMAND=$probe
    out=$(run_crew_state "$d" feat-record)
    assert_not_contains "$out" "state: working" \
      "an active run record is not a live worker on the unproven tier ($probe)"
    assert_contains "$out" "state: unknown" "unproven tier + active record -> unknown ($probe)"
    assert_contains "$out" "run record still reads active" "detail says what was and was not proven ($probe)"
    PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-record \
      && fail "an off-contract crew ($probe) was absorbed off a stale active run record"
  done

  FM_FAKE_TMUX_COMMAND=claude
  out=$(run_crew_state "$d" feat-record)
  assert_contains "$out" "state: working" "with a live agent the same record still reports working"
  assert_contains "$out" "validating (running)" "and keeps its full step detail"
  pass "an off-contract active run record reports working only with a live agent"
}

# The hard acceptance criterion the guard above must never touch: a crew whose
# window closed mid-validation is still on its own fm/<id>, so it is not in the
# unproven tier at all and run-step-over-pane precedence still reports working.
# Pinned here against the liveness reading the closed window actually produces.
test_on_contract_closed_window_in_flight_run_still_working() {
  reset_fakes
  local d; d=$(new_case on-contract-closed-window)
  make_repo_on_branch "$d/wt" fm/feat-inflight
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-inflight.meta" "window=fm:fm-feat-inflight" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/feat-inflight)"
  FM_FAKE_RUNS_LIST=""
  local out probe
  for probe in 1 0; do
    FM_FAKE_TMUX_MISSING=$probe
    # A bare shell left behind reads `dead`, the strongest not-alive verdict.
    FM_FAKE_TMUX_COMMAND=bash
    out=$(run_crew_state "$d" feat-inflight)
    assert_contains "$out" "state: working" \
      "an on-contract in-flight run keeps reporting working (tmux missing=$probe)"
    assert_contains "$out" "source: run-step" "and keeps run-step precedence (tmux missing=$probe)"
    assert_not_contains "$out" "no live agent process is confirmed" \
      "the ownership guard must not fire on the contract branch (tmux missing=$probe)"
  done
  pass "an on-contract closed-window crew with an in-flight run still reports working"
}

# A crew that (against the fm/<id> contract) works on an unconventional branch
# IN ITS OWN worktree keeps full run-step attribution while its own agent
# process is confirmed alive: no other task records that path, it is not another
# task's fm/<other-id> branch, and a live agent means the worktree cannot have
# been recycled out from under a dead worker. This is the parked-crew safety
# case - a gate-parked crew must reach the captain, and the pane fallback could
# not tell its blocked-in-`axi run` busy banner apart from real work.
test_off_contract_branch_own_worktree_keeps_attribution() {
  reset_fakes
  local d; d=$(new_case unconventional-branch-parked)
  make_repo_on_branch "$d/wt" my-own-fix
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-uncv.meta" "window=fm:fm-feat-uncv" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_parked my-own-fix)"
  FM_FAKE_RUNS_LIST=""
  # Blocked in a synchronous `axi run`, so the agent process is real and the
  # pane still renders the busy banner.
  FM_FAKE_TMUX_COMMAND=claude
  FM_FAKE_BUSY=1
  local out; out=$(run_crew_state "$d" feat-uncv)
  assert_contains "$out" "state: parked" "a gate-parked crew on its own worktree still reports parked"
  assert_contains "$out" "source: run-step" "its own worktree's run-step is still authoritative"
  assert_contains "$out" "parked at review" "the gate detail survives"
  assert_contains "$out" "worktree not on fm/feat-uncv (now on my-own-fix)" \
    "the off-contract checkout is still reported"
  PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-uncv \
    && fail "a gate-parked crew on an off-contract branch was absorbed as provably working"
  pass "an off-contract branch in its own worktree keeps run attribution"
}

# The other half of that gate. A worktree on an off-contract branch is NOT proof
# of ownership by itself - an unrecorded occupant (a human, a tool, a crew from
# another FM_HOME) leaves both foreign-worktree proofs false - so with no live
# agent of our own the in-worktree `axi status` answer may not be attributed
# here at all, however well its branch matches.
test_off_contract_branch_without_live_agent_loses_attribution() {
  reset_fakes
  local d; d=$(new_case unconventional-branch-dead-agent)
  make_repo_on_branch "$d/wt" my-own-fix
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-uncv3.meta" "window=fm:fm-feat-uncv3" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running my-own-fix)"
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=0
  local out probe
  for probe in bash node; do
    FM_FAKE_TMUX_COMMAND=$probe
    out=$(run_crew_state "$d" feat-uncv3)
    assert_not_contains "$out" "source: run-step" \
      "an off-contract run is not attributed without a live agent ($probe)"
    assert_not_contains "$out" "state: working" "and it never reads working ($probe)"
    assert_contains "$out" "worktree not on fm/feat-uncv3 (now on my-own-fix)" \
      "the off-contract checkout is still reported ($probe)"
  done
  pass "an off-contract branch with no live agent loses run attribution"
}

# ... and having withheld that attribution, the pane must not hand back a
# healthy verdict through the back door. `node` is not a contrived reading: the
# pi harness execs into a generic node process, and the zellij, orca and cmux
# backends have no classifier at all, so `unknown` is the PERMANENT reading for
# those supported configurations. A busy banner there is indistinguishable from
# a crew blocked at a gate inside a synchronous `axi run`, so the verdict must
# surface rather than be absorbed by crew_absorb_class.
test_off_contract_branch_without_live_agent_busy_pane_surfaces() {
  reset_fakes
  local d; d=$(new_case unconventional-branch-dead-agent-busy)
  make_repo_on_branch "$d/wt" my-own-fix
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-uncv4.meta" "window=fm:fm-feat-uncv4" "worktree=$d/wt" "kind=ship"
  # No run is attributable: the repo-wide answer is another branch's and the
  # coarse list has no fm/<id> row.
  FM_FAKE_AXI_STATUS="$(run_running fm/some-other)"
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  local out probe
  for probe in node bash; do
    FM_FAKE_TMUX_COMMAND=$probe
    out=$(run_crew_state "$d" feat-uncv4)
    assert_not_contains "$out" "state: working" \
      "a busy pane must not read working where attribution was withheld ($probe)"
    assert_contains "$out" "state: unknown" "unattributable busy pane -> unknown ($probe)"
    assert_contains "$out" "source: pane" "the busy pane is still the source ($probe)"
    assert_contains "$out" "worktree not on fm/feat-uncv4 (now on my-own-fix)" \
      "the off-contract checkout is still reported ($probe)"
    PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-uncv4 \
      && fail "an off-contract crew with no confirmed agent ($probe) was absorbed off its busy pane"
  done
  pass "a busy pane cannot restore a verdict attribution deliberately withheld"
}

# The repo-wide runs list is only ever queried for fm/<id>. A crew sitting on a
# shared branch name must never inherit whatever run someone else last started
# on that name.
test_coarse_lookup_never_keyed_on_the_shared_crew_branch() {
  reset_fakes
  local d; d=$(new_case coarse-shared-branch)
  make_repo_on_branch "$d/wt" develop
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-shared.meta" "window=fm:fm-feat-shared" "worktree=$d/wt" "kind=ship"
  # `axi status` answers for a third branch, so attribution falls to the coarse
  # list, where only somebody else's run on the shared branch is listed.
  FM_FAKE_AXI_STATUS="$(run_running fm/other-crew)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    develop aaaaaaa  2026-07-30 11:00
EOF
)"
  FM_FAKE_BUSY=0
  local out; out=$(run_crew_state "$d" feat-shared)
  assert_not_contains "$out" "source: run-step" "another task's run on a shared branch is not attributed"
  assert_not_contains "$out" "state: working" "and it never reads working"
  pass "the coarse lookup is keyed on fm/<id> only, never a shared branch name"
}

# The same crew with no run anywhere still degrades to its pane, unchanged.
test_off_contract_branch_own_worktree_falls_back_to_pane() {
  reset_fakes
  local d; d=$(new_case unconventional-branch-pane)
  make_repo_on_branch "$d/wt" my-own-fix
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-uncv2.meta" "window=fm:fm-feat-uncv2" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/some-other)"
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  local out; out=$(run_crew_state "$d" feat-uncv2)
  assert_not_contains "$out" "source: run-step" "another branch's run is never attributed"
  assert_contains "$out" "state: working" "a live busy pane in this crew's own worktree still reads working"
  assert_contains "$out" "source: pane" "degradation lands on the pane source"
  pass "an off-contract branch with no run of its own degrades to the pane"
}

# But a busy pane must NOT read working once the recorded worktree is provably
# another task's: with no attributable run, the busy banner cannot be told apart
# from a crew parked at a gate, so absorbing it would swallow a captain
# decision. Two metas record this one path, which is the ownership proof.
test_foreign_worktree_busy_pane_is_not_absorbed() {
  reset_fakes
  local d; d=$(new_case foreign-wt-busy-pane)
  make_repo_on_branch "$d/slot" hotfix-branch
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-lost.meta" "window=fm:fm-feat-lost" "worktree=$d/slot" "kind=ship"
  fm_write_meta "$d/state/newer-task.meta" "window=fm:fm-newer-task" "worktree=$d/slot" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running hotfix-branch)"
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  local out; out=$(run_crew_state "$d" feat-lost)
  assert_not_contains "$out" "source: run-step" "a worktree another task records is never attributed"
  assert_not_contains "$out" "state: working" "a busy pane must not read working on a foreign worktree"
  assert_contains "$out" "state: unknown" "unattributable busy pane -> unknown"
  assert_contains "$out" "worktree not on fm/feat-lost (now on hotfix-branch)" \
    "the observation is reported on the pane path too"
  PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-lost \
    && fail "a crew on a worktree another task records was absorbed as provably working"
  pass "a busy pane on a foreign worktree surfaces instead of being absorbed"
}

# Each backend records worktree= from its own cwd read, which is physical for
# some and possibly symlinked for others, so two metas naming ONE slot can
# differ as raw strings. The ownership scan compares resolved paths, or a
# recycled slot recorded through a symlink would read as unclaimed.
test_foreign_worktree_detected_through_a_symlinked_meta_path() {
  reset_fakes
  local d; d=$(new_case foreign-wt-symlinked)
  make_repo_on_branch "$d/slot" hotfix-branch
  ln -s "$d/slot" "$d/slot-link"
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-symlost.meta" "window=fm:fm-feat-symlost" "worktree=$d/slot" "kind=ship"
  fm_write_meta "$d/state/newer-task.meta" "window=fm:fm-newer-task" "worktree=$d/slot-link" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running hotfix-branch)"
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  local out; out=$(run_crew_state "$d" feat-symlost)
  assert_not_contains "$out" "source: run-step" "a symlink-recorded co-lessee still blocks attribution"
  assert_not_contains "$out" "state: working" "and the busy pane still must not read working"
  assert_contains "$out" "state: unknown" "symlink-recorded foreign worktree -> unknown"
  pass "the ownership scan compares resolved worktree paths"
}

# (f) no run for this crew + a busy pane -> working via pane
test_no_run_busy_pane() {
  reset_fakes
  local d; d=$(new_case busy)
  make_repo_on_branch "$d/wt" fm/feat-h
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-h.meta" "window=fm:fm-feat-h" "worktree=$d/wt" "kind=ship"
  # No matching run anywhere.
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  local out; out=$(run_crew_state "$d" feat-h)
  assert_contains "$out" "state: working" "busy pane -> working"
  assert_contains "$out" "source: pane" "busy pane -> pane source"
  pass "no run + busy pane reads working from the pane"
}

test_no_run_herdr_unknown_uses_backend_capture() {
  command -v jq >/dev/null 2>&1 || { pass "herdr pane fallback skipped without jq"; return; }
  reset_fakes
  local d; d=$(new_case herdr-busy)
  make_repo_on_branch "$d/wt" fm/feat-herdr
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-herdr.meta" "window=default:w1:p2" "worktree=$d/wt" "kind=ship" "backend=herdr"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  FM_FAKE_HERDR_BUSY=1
  FM_FAKE_HERDR_AGENT_STATUS=""
  local out; out=$(run_crew_state "$d" feat-herdr)
  assert_contains "$out" "state: working" "herdr busy pane -> working"
  assert_contains "$out" "source: pane" "herdr busy pane -> pane source"
  pass "herdr unknown native state falls back to backend capture busy regex"
}

# Regression: herdr's agent.get reports generation state ("working" only while
# the model is actively streaming a turn - docs/herdr-backend.md "Busy state"),
# not "this crew's tool call is still in progress". A crew blocked on its own
# long-running foreground `no-mistakes axi run` (no --yes; blocks until a gate
# or outcome) is not generating for that whole span, so agent.get can read
# idle while the pane's own rendered text still shows the busy banner
# (BUSY_REGEX) for the entire call. `idle` must be corroborated with that text
# exactly like `unknown` already is, not trusted outright - the bug this
# regression pins: crew_pane_is_busy previously returned "not busy" on a bare
# `idle` verdict without ever looking at the pane.
test_no_run_herdr_idle_agent_status_corroborated_by_busy_pane() {
  command -v jq >/dev/null 2>&1 || { pass "herdr idle corroboration skipped without jq"; return; }
  reset_fakes
  local d; d=$(new_case herdr-idle-busy-pane)
  make_repo_on_branch "$d/wt" fm/feat-herdr-idle
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-herdr-idle.meta" "window=default:w1:p3" "worktree=$d/wt" "kind=ship" "backend=herdr"
  # No run attributable (mirrors a no-mistakes run-step lookup that found no
  # matching row within the configured runs-list window): the pane fallback is
  # the only remaining signal.
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  FM_FAKE_HERDR_AGENT_STATUS=idle
  FM_FAKE_HERDR_BUSY=1
  local out; out=$(run_crew_state "$d" feat-herdr-idle)
  assert_contains "$out" "state: working" "herdr idle agent_status with a busy-banner pane -> working"
  assert_contains "$out" "source: pane" "herdr idle agent_status with a busy-banner pane -> pane source"
  pass "herdr idle agent_status is corroborated by the pane text, not trusted outright"
}

# The corroboration must not mask a genuinely idle/human-blocked agent: idle
# agent_status AND an idle-looking pane (no busy banner) still reads not-busy.
test_no_run_herdr_idle_agent_status_and_idle_pane_stays_idle() {
  command -v jq >/dev/null 2>&1 || { pass "herdr idle+idle-pane skipped without jq"; return; }
  reset_fakes
  local d; d=$(new_case herdr-idle-idle-pane)
  make_repo_on_branch "$d/wt" fm/feat-herdr-stopped
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-herdr-stopped.meta" "window=default:w1:p4" "worktree=$d/wt" "kind=ship" "backend=herdr"
  printf 'working: implementing\n' > "$d/state/feat-herdr-stopped.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  FM_FAKE_HERDR_AGENT_STATUS=idle
  FM_FAKE_HERDR_BUSY=0
  local out; out=$(run_crew_state "$d" feat-herdr-stopped)
  assert_not_contains "$out" "source: pane" "herdr idle agent_status with an idle pane must not read as busy from the pane"
  assert_contains "$out" "source: status-log" "herdr idle agent_status with an idle pane falls to the status log"
  pass "herdr idle agent_status with a genuinely idle pane stays not-busy (no regression for a human-blocked agent)"
}

# (g) no run + idle pane -> the status-log verb, as-is
test_no_run_idle_pane_uses_log() {
  reset_fakes
  local d; d=$(new_case idle)
  make_repo_on_branch "$d/wt" fm/feat-i
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-i.meta" "window=fm:fm-feat-i" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: which database?\n' > "$d/state/feat-i.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  local out; out=$(run_crew_state "$d" feat-i)
  assert_contains "$out" "state: parked" "needs-decision log -> parked"
  assert_contains "$out" "source: status-log" "idle pane -> status-log source"
  pass "no run + idle pane uses the status-log verb"
}

test_no_run_idle_pane_uses_keyed_log() {
  reset_fakes
  local d; d=$(new_case keyed-idle)
  make_repo_on_branch "$d/wt" fm/feat-keyed
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-keyed.meta" "window=fm:fm-feat-keyed" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision [key=q1]: which database?\n' > "$d/state/feat-keyed.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  local out; out=$(run_crew_state "$d" feat-keyed)
  assert_contains "$out" "state: parked" "keyed needs-decision log -> parked"
  assert_contains "$out" "which database?" "key token is excluded from status detail"
  pass "no run + idle pane parses keyed status syntax"
}

# (g') no run + idle pane on a DECLARED external-wait pause -> state: paused, so a
# supervisor reading the crew sees a distinct pause (and its reason) rather than a
# wedge-suspect idle. This is the reader half the watcher/daemon build on.
test_no_run_idle_pane_paused() {
  reset_fakes
  local d; d=$(new_case paused)
  make_repo_on_branch "$d/wt" fm/feat-pause
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-pause.meta" "window=fm:fm-feat-pause" "worktree=$d/wt" "kind=ship"
  printf 'paused: holding for the upstream tool release\n' > "$d/state/feat-pause.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  local out; out=$(run_crew_state "$d" feat-pause)
  assert_contains "$out" "state: paused" "paused log -> paused"
  assert_contains "$out" "source: status-log" "idle pause -> status-log source"
  assert_contains "$out" "holding for the upstream tool release" "the pause reason is carried in the detail"
  pass "no run + idle pane on a paused: status reports state: paused with its reason"
}

test_no_run_idle_pane_custom_paused_verb() {
  reset_fakes
  local d; d=$(new_case custom-paused)
  make_repo_on_branch "$d/wt" fm/feat-custom-pause
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-custom-pause.meta" "window=fm:fm-feat-custom-pause" "worktree=$d/wt" "kind=ship"
  printf 'awaiting: vendor maintenance window\n' > "$d/state/feat-custom-pause.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  local out; out=$(FM_CLASSIFY_PAUSED_VERB=awaiting run_crew_state "$d" feat-custom-pause)
  assert_contains "$out" "state: paused" "custom paused verb -> paused"
  assert_contains "$out" "source: status-log" "custom paused verb -> status-log source"
  assert_contains "$out" "vendor maintenance window" "custom pause preserves its reason"
  printf 'paused: default verb no longer selected\n' > "$d/state/feat-custom-pause.status"
  out=$(FM_CLASSIFY_PAUSED_VERB=awaiting run_crew_state "$d" feat-custom-pause)
  assert_contains "$out" "state: unknown" "custom paused verb replaces the default"
  pass "no run + idle pane honors the configured paused verb"
}

# A trailing keyed resolved: event is a decision-CLOSING event, not a run-state
# verb. It must never become the current state or leak its resolution prose as the
# detail: a healthy idle secondmate that just closed a keyed decision falls through
# to the idle default (unknown/none), not `unknown` with the resolution note as its
# `doing`. Regression for the bearings render bug where such a secondmate showed
# state=unknown with resolution prose. The one-owner keyed fold in fm-classify-lib.sh
# is untouched; this only stops the deriver from reading a non-state event as state.
test_no_run_idle_secondmate_resolved_event_not_state() {
  reset_fakes
  local d; d=$(new_case resolved-idle)
  mkdir -p "$d/wt"
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/mate.meta" "window=fm:fm-mate" "worktree=$d/wt" "kind=secondmate" "home=$d/wt"
  printf 'needs-decision [key=race]: pick subscribe order\n' > "$d/state/mate.status"
  printf 'resolved [key=race]: went with subscribe-before-write\n' >> "$d/state/mate.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  local out; out=$(run_crew_state "$d" mate)
  assert_contains "$out" "state: unknown" "resolved-then-idle secondmate is not a spurious run-state"
  assert_contains "$out" "source: none" "a resolved event is not treated as a status-log state source"
  assert_not_contains "$out" "subscribe-before-write" "resolution prose must not leak into the detail"
  # A bare (non-keyed) resolved: closes the default key and behaves the same.
  printf 'blocked: waiting on infra\nresolved: infra access granted\n' > "$d/state/mate.status"
  out=$(run_crew_state "$d" mate)
  assert_contains "$out" "source: none" "a bare resolved: is not a state source either"
  assert_not_contains "$out" "infra access granted" "bare resolution prose must not leak into the detail"
  # Control: a genuine trailing state verb still renders from the log.
  printf 'working: reconciling routed items\n' > "$d/state/mate.status"
  out=$(run_crew_state "$d" mate)
  assert_contains "$out" "state: working" "a real trailing state verb still renders"
  assert_contains "$out" "reconciling routed items" "a real state line still carries its detail"
  pass "a trailing resolved: event does not corrupt state render (idle stays idle)"
}

test_dead_window_ignores_stale_status_log() {
  reset_fakes
  local d; d=$(new_case dead-window)
  make_repo_on_branch "$d/wt" fm/feat-dead
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-dead.meta" "window=fm:fm-feat-dead" "worktree=$d/wt" "kind=ship"
  printf 'done: old completion event\n' > "$d/state/feat-dead.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  local out; out=$(run_crew_state "$d" feat-dead)
  assert_contains "$out" "state: unknown" "dead window -> unknown"
  assert_contains "$out" "source: none" "dead window -> none source"
  assert_not_contains "$out" "source: status-log" "dead window does not reuse stale log"
  pass "dead window ignores stale status log"
}

# A closed/unreadable pane must NOT mask an authoritative run-step: judge by the
# run-step, not the shell. The common case is a finished crew whose agent has
# exited and closed its window (the normal gap between completion and teardown) -
# it must still report its terminal run-step state (e.g. done), never unknown.
test_dead_window_still_reports_terminal_run_step() {
  reset_fakes
  local d; d=$(new_case dead-window-done)
  make_repo_on_branch "$d/wt" fm/feat-dead-done
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-dead-done.meta" "window=fm:fm-feat-dead-done" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/3 checks green\n' > "$d/state/feat-dead-done.status"
  FM_FAKE_AXI_STATUS="$(run_passed fm/feat-dead-done)"
  FM_FAKE_TMUX_MISSING=1   # the crew's window has closed
  local out; out=$(run_crew_state "$d" feat-dead-done)
  assert_contains "$out" "state: done" "closed pane still reports terminal run-step done"
  assert_contains "$out" "source: run-step" "closed pane does not mask the run-step"
  assert_not_contains "$out" "state: unknown" "closed pane with a run must never be unknown"
  pass "closed pane still reports a terminal run-step"
}

# The same for an active run: an agent pane that crashed mid-validation while the
# daemon-backed run continues must report the live run-step, not unknown.
test_dead_window_still_reports_active_run_step() {
  reset_fakes
  local d; d=$(new_case dead-window-active)
  make_repo_on_branch "$d/wt" fm/feat-dead-act
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-dead-act.meta" "window=fm:fm-feat-dead-act" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/feat-dead-act)"
  FM_FAKE_TMUX_MISSING=1
  local out; out=$(run_crew_state "$d" feat-dead-act)
  assert_contains "$out" "state: working" "closed pane still reports active run-step"
  assert_contains "$out" "source: run-step" "closed pane does not mask the active run-step"
  assert_not_contains "$out" "state: unknown" "closed pane with an active run must never be unknown"
  pass "closed pane still reports an active run-step"
}

test_no_timeout_uses_perl_bound() {
  reset_fakes
  local d toolbin out start elapsed calls_file calls
  d=$(new_case no-timeout)
  make_repo_on_branch "$d/wt" fm/feat-timeout
  make_fakebin "$d" >/dev/null
  calls_file="$d/no-mistakes.calls"
  : > "$calls_file"
  cat > "$d/fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_NM_CALLS:-/dev/null}"
while :; do :; done
SH
  chmod +x "$d/fakebin/no-mistakes"
  toolbin=$(make_no_timeout_toolbin "$d")
  fm_write_meta "$d/state/feat-timeout.meta" "window=fm:fm-feat-timeout" "worktree=$d/wt" "kind=ship"
  FM_FAKE_BUSY=1
  start=$SECONDS
  out=$(FM_FAKE_NM_CALLS="$calls_file" PATH="$d/fakebin:$toolbin" FM_STATE_OVERRIDE="$d/state" FM_CREW_STATE_NM_TIMEOUT=1 "$CREW_STATE" feat-timeout)
  elapsed=$((SECONDS - start))
  assert_contains "$out" "state: working" "timed-out no-mistakes falls back to pane"
  assert_contains "$out" "source: pane" "timed-out no-mistakes -> pane source"
  [ "$elapsed" -lt 5 ] || fail "perl timeout did not bound no-mistakes calls (elapsed ${elapsed}s)"
  calls=$(awk 'END { print NR + 0 }' "$calls_file" 2>/dev/null || echo 0)
  [ "$calls" -eq 1 ] || fail "empty no-mistakes status triggered extra lookups ($calls calls)"
  pass "no timeout command uses perl bound"
}

# --- an axi status that prints NOTHING falls back to the daemon database -----
#
# Measured 2026-09-07 on no-mistakes v1.37.0: `axi status` exited 0 and printed
# an EMPTY body for a healthy running task while two sibling runs printed
# theirs. That left this reader with no run-step source at all and it fell
# through to the pane. The daemon's own database still held the run, so it is
# read there, keyed on this task's own fm/<id>, and rendered as the TOON this
# file already parses. The step-to-state mapping is unchanged; only the source.

# A fixture database in the schema the live one uses, trimmed to the columns
# this path reads plus the keys they depend on.
make_nm_db() {  # <path> <branch> <run-status> <step-name> <step-status>
  sqlite3 "$1" <<SQL
CREATE TABLE runs (
  id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, branch TEXT NOT NULL,
  head_sha TEXT NOT NULL, base_sha TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
  pr_url TEXT, error TEXT, awaiting_agent_since INTEGER,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
CREATE TABLE step_results (
  id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL,
  step_order INTEGER NOT NULL, status TEXT NOT NULL DEFAULT 'pending', exit_code INTEGER,
  duration_ms INTEGER, log_path TEXT, findings_json TEXT, error TEXT,
  started_at INTEGER, completed_at INTEGER, last_activity_at INTEGER,
  last_activity TEXT, agent_pid INTEGER, auto_fix_limit INTEGER);
INSERT INTO runs VALUES
  ('R1','repo1','$2','abc123','base','$3',NULL,NULL,NULL,1000,2000);
INSERT INTO step_results
  (id,run_id,step_name,step_order,status,duration_ms,findings_json,started_at,completed_at)
VALUES
  ('p1','R1','intent',1,'completed',6,NULL,1000,1006),
  ('p2','R1','rebase',2,'completed',3225,NULL,1006,1009),
  ('p3','R1','$4',3,'$5',19890,'{"findings":[{"id":"a"},{"id":"b"}]}',1009,NULL),
  ('p4','R1','document',4,'pending',0,NULL,NULL,NULL),
  ('p5','R1','lint',5,'pending',0,NULL,NULL,NULL),
  ('p6','R1','push',6,'pending',0,NULL,NULL,NULL),
  ('p7','R1','pr',7,'pending',0,NULL,NULL,NULL),
  ('p8','R1','ci',8,'pending',0,NULL,NULL,NULL);
SQL
}

test_silent_axi_reads_the_database() {
  reset_fakes
  command -v sqlite3 >/dev/null 2>&1 || { echo "skip: sqlite3 not found"; return 0; }
  local d out; d=$(new_case silent-axi)
  make_repo_on_branch "$d/wt" fm/silent-run-s1
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/silent-run-s1.meta" "window=fm:fm-silent-run-s1" "worktree=$d/wt" "kind=ship"
  make_nm_db "$d/nm.sqlite" fm/silent-run-s1 running review fixing
  # The CLI answers with nothing at all, which is the whole failure.
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_NM_DB="$d/nm.sqlite"
  out=$(run_crew_state "$d" silent-run-s1)
  assert_contains "$out" "source: run-step" "a silent CLI lost the run-step source"
  assert_contains "$out" "state: working" "a fixing run read from the database was not working"
  assert_contains "$out" "run read from database" "the database read did not name its source"
  pass "an empty axi status reads the run from the daemon database"
}

# The mapping is the SAME mapping, whichever source the record came from: a run
# parked at a gate is parked, and its findings are still counted.
test_database_read_maps_a_gate_the_same_way() {
  reset_fakes
  command -v sqlite3 >/dev/null 2>&1 || { echo "skip: sqlite3 not found"; return 0; }
  local d out; d=$(new_case silent-axi-gate)
  make_repo_on_branch "$d/wt" fm/silent-gate-s2
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/silent-gate-s2.meta" "window=fm:fm-silent-gate-s2" "worktree=$d/wt" "kind=ship"
  make_nm_db "$d/nm.sqlite" fm/silent-gate-s2 awaiting_approval test awaiting_approval
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_NM_DB="$d/nm.sqlite"
  out=$(run_crew_state "$d" silent-gate-s2)
  assert_contains "$out" "state: parked" "a gate read from the database was not parked"
  assert_contains "$out" "test" "the parked gate was not named from the database record"
  assert_contains "$out" "2 finding" "the gate's findings were lost on the database path"
  pass "a gate read from the database maps to parked exactly as the CLI's own does"
}

# A CLI that ANSWERS is still the source: the fallback is a fallback and never
# overrides a working read, or the two could disagree with the database winning.
test_answering_axi_is_still_the_source() {
  reset_fakes
  command -v sqlite3 >/dev/null 2>&1 || { echo "skip: sqlite3 not found"; return 0; }
  local d out; d=$(new_case answering-axi)
  make_repo_on_branch "$d/wt" fm/answering-s3
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/answering-s3.meta" "window=fm:fm-answering-s3" "worktree=$d/wt" "kind=ship"
  # The database says parked; the CLI says running. The CLI answered, so it wins.
  make_nm_db "$d/nm.sqlite" fm/answering-s3 awaiting_approval test awaiting_approval
  FM_FAKE_AXI_STATUS="$(run_running fm/answering-s3)"
  FM_FAKE_NM_DB="$d/nm.sqlite"
  out=$(run_crew_state "$d" answering-s3)
  assert_contains "$out" "state: working" "the database overrode a CLI that answered"
  assert_not_contains "$out" "run read from database" "a CLI read was labelled a database read"
  pass "a CLI that answers is still the source, and is never overridden"
}

# Both silent is the unchanged old behaviour: no run to attribute, so the pane
# is read. The fallback must not invent a run where neither source has one.
test_silent_axi_and_no_database_falls_through() {
  reset_fakes
  local d out; d=$(new_case silent-axi-no-db)
  make_repo_on_branch "$d/wt" fm/silent-nodb-s4
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/silent-nodb-s4.meta" "window=fm:fm-silent-nodb-s4" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=1
  out=$(run_crew_state "$d" silent-nodb-s4)
  assert_contains "$out" "source: pane" "a silent CLI with no database did not fall through to the pane"
  assert_not_contains "$out" "run read from database" "a run was reported with no database to read it from"
  pass "a silent CLI with no database still falls through to the pane"
}

# (i) kind=scout skips the run lookup entirely (its deliverable is a report).
test_scout_skips_run_lookup() {
  reset_fakes
  local d; d=$(new_case scout)
  make_repo_on_branch "$d/wt" fm/scout-j
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/scout-j.meta" "window=fm:fm-scout-j" "worktree=$d/wt" "kind=scout"
  # Even if a run existed on this branch, a scout must not read it.
  FM_FAKE_AXI_STATUS="$(run_running fm/scout-j)"
  FM_FAKE_BUSY=1
  local out; out=$(run_crew_state "$d" scout-j)
  assert_not_contains "$out" "source: run-step" "scout ignores no-mistakes run-step"
  assert_contains "$out" "source: pane" "scout reads pane busy-signature"
  pass "scout skips the run lookup"
}

# (j) torn-down worktree and missing meta are graceful (unknown/none, exit 0)
test_torn_down_worktree() {
  reset_fakes
  local d; d=$(new_case torndown)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/gone-k.meta" "window=fm:fm-gone-k" "worktree=$d/no-such-worktree" "kind=ship"
  local out rc
  out=$(run_crew_state "$d" gone-k); rc=$?
  expect_code 0 "$rc" "torn-down worktree exits 0"
  assert_contains "$out" "state: unknown" "torn-down -> unknown"
  assert_contains "$out" "source: none" "torn-down -> none source"
  pass "torn-down worktree is handled gracefully"
}

test_missing_meta() {
  reset_fakes
  local d; d=$(new_case nometa)
  make_fakebin "$d" >/dev/null
  local out rc
  out=$(run_crew_state "$d" ghost-z); rc=$?
  expect_code 0 "$rc" "missing meta exits 0"
  assert_contains "$out" "state: unknown" "missing meta -> unknown"
  assert_contains "$out" "source: none" "missing meta -> none source"
  pass "missing meta is handled gracefully"
}

# (k) crew_is_provably_working end-to-end over the REAL fm-crew-state.sh (not a
# canned fake verdict, unlike tests/fm-watch-triage.test.sh's classifier
# coverage). This is the direct regression pair for the 2026-07-02 herdr
# incident: a validating crew whose bare `axi status` answer belongs to
# another branch must still be absorbed by the watcher via the runs-list
# fallback (working), while a crew with genuinely no run anywhere and an idle
# pane must still surface (the safety property the fix must never widen away).
test_provably_working_via_runs_list_fallback() {
  reset_fakes
  local d; d=$(new_case provably-working-crossbranch)
  make_repo_on_branch "$d/wt" fm/feat-provable
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-provable.meta" "window=fm:fm-feat-provable" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/other-crew)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/other-crew aaaaaaa  2026-07-02 22:10
  running    fm/feat-provable bbbbbbb  2026-07-02 22:05
EOF
)"
  PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-provable \
    || fail "cross-branch attribution via the runs list was not treated as provably working"
  pass "crew_is_provably_working absorbs a validating crew found only via the runs-list fallback"
}

test_not_provably_working_when_stopped() {
  reset_fakes
  local d; d=$(new_case provably-working-stopped)
  make_repo_on_branch "$d/wt" fm/feat-stopped
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-stopped.meta" "window=fm:fm-feat-stopped" "worktree=$d/wt" "kind=ship"
  # Repo-wide run belongs to someone else, and this branch has no row in the
  # runs list either (it never validated, or genuinely finished/stopped) - the
  # only remaining signal is the pane, which is idle.
  FM_FAKE_AXI_STATUS="$(run_running fm/other-crew)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/other-crew aaaaaaa  2026-07-02 22:10
EOF
)"
  FM_FAKE_BUSY=0
  PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-stopped \
    && fail "a stopped crew with no run anywhere and an idle pane was treated as provably working"
  pass "crew_is_provably_working still surfaces a genuinely stopped crew (safety property preserved)"
}

# Usage error (no id) is the one non-zero exit.
test_usage_error() {
  reset_fakes
  local rc
  "$CREW_STATE" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "no-arg usage error exits 2"
  pass "usage error exits 2"
}

# --- --activity: how long the run's active step has been quiet ---------------
# bin/fm-watch.sh's wedge timer asks this once before escalating, so a worker
# waiting on a review that is still writing output is not reported as wedged.

# The run record below is the exact `no-mistakes axi status` body a live task
# printed on 2026-12-28 (v1.85.2, run 01MAYK4N2MVE8D1MN5DSDMD61N), branch renamed,
# including the round_active_for column that version added to active_steps.
run_live_review_activity() {  # <branch>
  cat <<EOF
run:
  id: "01MAYK4N2MVE8D1MN5DSDMD61N"
  branch: $1
  status: running
  head: 164dd16e
  head_sha: 164dd16e29ee5b853f224f4b48de83ada30abda9
  verification_plan: none
  findings: none
  steps[10]{step,status,findings,duration_ms}:
    intent,completed,0,109815
    rebase,completed,0,36197
    lint,completed,0,66496
    test,completed,0,63091
    review,running,0,0
    screenshots,pending,0,0
    document,pending,0,0
    push,pending,0,0
    pr,pending,0,0
    ci,pending,0,0
  active_steps[1]{step,status,active_for,round_active_for,last_activity,agent_pid,round}:
    review,running,33m4s,33m4s,"9s ago: claude producing output","1294880",starting
EOF
}

run_crew_state_activity() {  # <case-dir> <id>
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" \
    FM_CREW_STATE_DB="${FM_FAKE_NM_DB:-$1/no-such-database.sqlite}" \
    "$CREW_STATE" --activity "$2"
}

test_activity_reports_the_active_steps_quiet_age() {
  reset_fakes
  local d out tab; d=$(new_case activity-live); tab=$(printf '\t')
  make_repo_on_branch "$d/wt" fm/feat-act
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-act.meta" "window=fm:fm-feat-act" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_live_review_activity fm/feat-act)"
  out=$(run_crew_state_activity "$d" feat-act)
  assert_contains "$out" "state: working" "the live review run was not working"
  assert_contains "$out" "activity: review${tab}running${tab}9" "the live review row did not report its quiet age by column name"
  out=$(run_crew_state "$d" feat-act)
  assert_not_contains "$out" "activity: " "the activity line appeared without the flag"
  FM_FAKE_AXI_STATUS="$(run_live_review_activity fm/feat-act | sed 's/"9s ago: claude producing output"/"1h2m3s ago: log: a, b"/')"
  out=$(run_crew_state_activity "$d" feat-act)
  assert_contains "$out" "activity: review${tab}running${tab}3723" "a compound age with a comma in the text was misread"
  FM_FAKE_AXI_STATUS="$(run_live_review_activity fm/feat-act | sed 's/"9s ago: claude producing output"/""/')"
  out=$(run_crew_state_activity "$d" feat-act)
  assert_contains "$out" "activity: review${tab}running${tab}-" "a row with no age was not reported as unknown"
  pass "--activity reports the active step and how long it has been quiet"
}

test_activity_is_absent_for_a_parked_run() {
  reset_fakes
  local d out; d=$(new_case activity-parked)
  make_repo_on_branch "$d/wt" fm/feat-actp
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-actp.meta" "window=fm:fm-feat-actp" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_parked_on_answers fm/feat-actp)"
  out=$(run_crew_state_activity "$d" feat-actp)
  assert_contains "$out" "state: parked" "a run waiting on answers was not parked"
  assert_not_contains "$out" "activity: " "a parked run offered an activity line, which could silence a worker that owes an answer"
  pass "--activity offers nothing for a parked run"
}

test_activity_reads_the_age_from_the_database() {
  reset_fakes
  command -v sqlite3 >/dev/null 2>&1 || { echo "skip: sqlite3 not found"; return 0; }
  local d out tab; d=$(new_case activity-db); tab=$(printf '\t')
  make_repo_on_branch "$d/wt" fm/feat-actd
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-actd.meta" "window=fm:fm-feat-actd" "worktree=$d/wt" "kind=ship"
  make_nm_db "$d/nm.sqlite" fm/feat-actd running review running
  sqlite3 "$d/nm.sqlite" "UPDATE step_results SET last_activity_at=1950, last_activity='claude producing output' WHERE id='p3';"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_NM_DB="$d/nm.sqlite"
  out=$(FM_NM_DB_NOW=2000 run_crew_state_activity "$d" feat-actd)
  assert_contains "$out" "run read from database" "the database read did not name its source"
  assert_contains "$out" "activity: review${tab}running${tab}50" "the database record did not carry the quiet age"
  pass "--activity reads the same quiet age from the daemon database"
}


test_active_run_is_authoritative
test_stale_needs_decision_superseded
test_stale_blocked_superseded
test_genuine_parked_not_superseded
test_scalar_gate_parked_not_superseded
test_gate_block_parked_not_superseded
test_waiting_on_answers_is_named_apart_from_an_ordinary_gate_park
test_waiting_on_answers_offers_no_progress_token
test_ci_ready_done_log_beats_monitoring_run
test_ci_monitoring_checks_green_surfaces_done
test_top_level_ci_checks_green_surfaces_done
test_ci_monitoring_no_checks_terminal_surfaces_done
test_ci_monitoring_green_then_rearm_stays_working
test_ci_monitoring_no_checks_yet_stays_working
test_ci_monitoring_still_waiting_stays_working
test_ci_monitoring_green_then_new_issue_stays_working
test_ci_ready_done_log_relapse_stays_working
test_ci_fixing_after_green_stays_working
test_top_level_fixing_ci_running_after_green_stays_working
test_top_level_fixing_done_log_stays_working
test_terminal_passed
test_terminal_failed
test_a_merge_conflict_stop_is_parked_not_failed
test_cross_branch_attribution_via_runs_list
test_cross_branch_attribution_picks_most_recent_row
test_coarse_run_does_not_probe_other_branch_ci_log_for_ready_status
test_other_branch_run_ignored
test_recycled_slot_dead_tasks_not_working
test_recycled_slot_own_run_still_in_flight_reports_working
test_recycled_slot_stale_running_row_without_live_agent_is_unknown
test_off_contract_coarse_running_row_needs_a_live_agent
test_off_contract_full_run_record_needs_a_live_agent
test_on_contract_closed_window_in_flight_run_still_working
test_off_contract_branch_own_worktree_keeps_attribution
test_off_contract_branch_without_live_agent_loses_attribution
test_off_contract_branch_without_live_agent_busy_pane_surfaces
test_coarse_lookup_never_keyed_on_the_shared_crew_branch
test_off_contract_branch_own_worktree_falls_back_to_pane
test_foreign_worktree_busy_pane_is_not_absorbed
test_foreign_worktree_detected_through_a_symlinked_meta_path
test_no_run_busy_pane
test_no_run_herdr_unknown_uses_backend_capture
test_no_run_herdr_idle_agent_status_corroborated_by_busy_pane
test_no_run_herdr_idle_agent_status_and_idle_pane_stays_idle
test_no_run_idle_pane_uses_log
test_no_run_idle_pane_uses_keyed_log
test_no_run_idle_pane_paused
test_no_run_idle_pane_custom_paused_verb
test_no_run_idle_secondmate_resolved_event_not_state
test_dead_window_ignores_stale_status_log
test_dead_window_still_reports_terminal_run_step
test_dead_window_still_reports_active_run_step
test_no_timeout_uses_perl_bound
test_silent_axi_reads_the_database
test_activity_reports_the_active_steps_quiet_age
test_activity_is_absent_for_a_parked_run
test_activity_reads_the_age_from_the_database
test_database_read_maps_a_gate_the_same_way
test_answering_axi_is_still_the_source
test_silent_axi_and_no_database_falls_through
test_scout_skips_run_lookup
test_torn_down_worktree
test_missing_meta
test_provably_working_via_runs_list_fallback
test_not_provably_working_when_stopped
test_usage_error

echo "all fm-crew-state tests passed"
