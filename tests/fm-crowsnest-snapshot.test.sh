#!/usr/bin/env bash
# Behavior tests for the per-agent pipeline snapshot behind the fleet flow view.
#
# The fixtures below are EXACT bytes captured from the real tools on
# 2026-08-08 against no-mistakes v1.37.0 (78e4dcb) and kirangathani/firstmate
# PR 25, not hand-written approximations. That distinction has bitten this repo
# before: every composer fixture once carried an ASCII space where claude emits
# U+00A0, which hid a reproducible bin/fm-send.sh failure behind a green suite
# (docs/herdr-backend.md, 2026-07-30).
#
# Capture commands, for refreshing them:
#   no-mistakes axi status --run 01KZETHEHPT5RQFB14A83FMZCK
#   no-mistakes axi status --run 01KZGM44YAB57YWGBN0E0XFZF4
#   gh pr view 25 --repo kirangathani/firstmate --json statusCheckRollup
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SNAPSHOT="$ROOT/bin/fm-crowsnest-snapshot.sh"
TMP_ROOT=$(fm_test_tmproot fm-crowsnest-snapshot)
# fm_test_tmproot registers its cleanup trap inside the command substitution's
# own subshell, so the directory is already gone by the time the path is
# returned. Siblings survive this only because they mkdir their subdirectories
# afterwards; this file writes at the root, so it recreates it explicitly.
mkdir -p "$TMP_ROOT"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v sqlite3 >/dev/null 2>&1 || { echo "skip: sqlite3 not found"; exit 0; }

# A real directory, created here rather than a path that happens to exist on one
# machine. The collector runs `no-mistakes axi status --run` from the directory
# the RUN's own record names, falling back to the task's project - that command
# resolves the repository from its working directory - and this fixture's runs
# are recorded against this path, so a project that does not exist is a fixture
# whose run cannot be read at all. This used to be a hardcoded absolute path, which existed on the author's
# machine and on no CI runner, and every assertion about a step reaching the wire
# failed there and nowhere else.
PROJECT="$TMP_ROOT/project"
mkdir -p "$PROJECT"
# Physically resolved, because the cwd probe below compares against `pwd -P` and
# a temp root reached through a symlink would otherwise never match.
PROJECT=$(cd "$PROJECT" && pwd -P)

# --- captured fixtures ------------------------------------------------------

cat > "$TMP_ROOT/axi-running.txt" <<'TOON'
run:
  id: "01KZETHEHPT5RQFB14A83FMZCK"
  branch: fm/eager-dispatch-e2
  status: running
  head: bb73f233
  pr: "https://github.com/kirangathani/firstmate/pull/25"
  findings: 2 info
  steps[9]{step,status,findings,duration_ms}:
    intent,completed,0,22
    rebase,completed,0,981
    review,completed,0,176257
    test,completed,1,249567
    document,completed,1,149799
    lint,completed,0,1127597
    push,completed,0,2411
    pr,completed,0,36162
    ci,running,0,0
  active_steps[3]{step,status,active_for,last_activity,agent_pid,round}:
    ci,running,18h32m,"37s ago: log: warning: could not check CI: gh pr checks: exit status 1","",starting
    review,running,2w3d,"","",starting
    document,running,12m,"","",starting
TOON

cat > "$TMP_ROOT/axi-failed.txt" <<'TOON'
run:
  id: "01KZGM44YAB57YWGBN0E0XFZF4"
  branch: fm/arm-lock-gate-q4
  status: failed
  head: 653a676f
  findings: "4 awaiting, 3 auto-fix"
  steps[9]{step,status,findings,duration_ms}:
    intent,skipped,0,6
    rebase,completed,0,811
    review,failed,7,444127
    test,pending,0,0
    document,pending,0,0
    lint,pending,0,0
    push,pending,0,0
    pr,pending,0,0
    ci,pending,0,0
outcome: failed
error: "step review failed: agent fix: claude start: fork/exec /home/kiran/.local/bin/claude: argument list too long"
TOON

# Two workflows carry a check of the SAME name ("CI testing waiver"), which is
# why the rollup is keyed on workflow plus name rather than name alone.
#
# The last three entries are the two shapes that made these counts disagree with
# `gh pr checks`, both captured from real PRs on 2026-08-09:
#   - PR 40 held TWO attempts of "PR must be raised via no-mistakes" after a
#     re-run. Counting both reported 11/13 with two failures where gh reports
#     10/11 with one, so the older attempt must be superseded, not counted.
#   - PR 33's "Repo invariants" was IN_PROGRESS while still carrying the SUCCESS
#     conclusion of its previous attempt. Reading the conclusion without the
#     status put it in the passed AND the pending bucket, 8+3+1 over 11 checks.
cat > "$TMP_ROOT/ci-rollup.json" <<'JSON'
{"statusCheckRollup":[
{"__typename":"CheckRun","name":"CI testing waiver","status":"COMPLETED","conclusion":"SUCCESS","workflowName":"CI"},
{"__typename":"CheckRun","name":"CI testing waiver","status":"COMPLETED","conclusion":"SUCCESS","workflowName":"Require no-mistakes"},
{"__typename":"CheckRun","name":"Lint shell scripts","status":"COMPLETED","conclusion":"SUCCESS","workflowName":"CI"},
{"__typename":"CheckRun","name":"Behavior tests (shard 1)","status":"COMPLETED","conclusion":"FAILURE","workflowName":"CI"},
{"__typename":"CheckRun","name":"Behavior tests (shard 2)","status":"IN_PROGRESS","conclusion":"","workflowName":"CI"},
{"__typename":"CheckRun","name":"PR must be raised via no-mistakes","status":"COMPLETED","conclusion":"FAILURE","workflowName":"Require no-mistakes","startedAt":"2026-08-09T11:49:46Z"},
{"__typename":"CheckRun","name":"PR must be raised via no-mistakes","status":"COMPLETED","conclusion":"SUCCESS","workflowName":"Require no-mistakes","startedAt":"2026-08-09T11:59:26Z"},
{"__typename":"CheckRun","name":"Repo invariants","status":"IN_PROGRESS","conclusion":"SUCCESS","workflowName":"CI","startedAt":"2026-08-09T12:15:59Z"}
]}
JSON

# --- fixture no-mistakes database -------------------------------------------
# Schema copied from the live database (sqlite3 state.sqlite '.schema runs'),
# trimmed to the columns this script reads plus the keys they depend on.

NM_DB="$TMP_ROOT/state.sqlite"
sqlite3 "$NM_DB" <<SQL
CREATE TABLE repos (
  id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE, upstream_url TEXT NOT NULL,
  fork_url TEXT, default_branch TEXT NOT NULL DEFAULT 'main', created_at INTEGER NOT NULL);
CREATE TABLE runs (
  id TEXT PRIMARY KEY, repo_id TEXT NOT NULL REFERENCES repos(id), branch TEXT NOT NULL,
  head_sha TEXT NOT NULL, base_sha TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
  pr_url TEXT, error TEXT, awaiting_agent_since INTEGER,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, worktree_dir TEXT);
INSERT INTO repos VALUES ('repo1','$PROJECT','git@github.com:x/y.git',NULL,'main',1000);
INSERT INTO runs VALUES
  ('01KZETHEHPT5RQFB14A83FMZCK','repo1','fm/eager-dispatch-e2','bb73f233','base','running',NULL,NULL,NULL,2000,2500,NULL),
  ('01KZGM44YAB57YWGBN0E0XFZF4','repo1','fm/arm-lock-gate-q4','653a676f','base','failed',NULL,
   'step review failed: agent fix: claude start: fork/exec /home/kiran/.local/bin/claude: argument list too long',NULL,3000,3500,NULL),
  ('01KZOLDOLDOLDOLDOLDOLDOLDX','repo1','fm/arm-lock-gate-q4','aaaaaaa','base','completed',NULL,NULL,NULL,1500,1600,NULL),
  ('01KZWEDGEDWEDGEDWEDGEDWEDG','repo1','fm/stale-runner-s9','ccccccc','base','running',NULL,NULL,NULL,500,600,NULL);
SQL

# --- fake tools -------------------------------------------------------------

FAKEBIN=$(fm_fakebin "$TMP_ROOT")
# The attached-client reading behind captain_driving is answered by this
# suite's own tmux fake below, pointed at an empty list by default, so every
# row reads a controlled verdict instead of whichever tmux window the operator
# happens to be looking at.
CLIENTS="$TMP_ROOT/tmux-clients"
: > "$CLIENTS"
export FM_FAKE_TMUX_CLIENTS="$CLIENTS"
cat > "$FAKEBIN/no-mistakes" <<SH
#!/usr/bin/env bash
set -u
# The real binary writes its version-update banner to stderr, so stdout stays
# clean TOON. Reproduced here so a parser that wrongly reads stderr would fail.
printf 'A new version of no-mistakes is available\n' >&2
run=""
prev=""
for a in "\$@"; do
  [ "\$prev" = "--run" ] && run=\$a
  prev=\$a
done
# FM_FAKE_NM_SLOW_RUN names one run whose read takes FM_FAKE_NM_SLOW_SECS, so a
# case can make an early row finish last.
[ "\$run" != "\${FM_FAKE_NM_SLOW_RUN:-}" ] || sleep "\${FM_FAKE_NM_SLOW_SECS:-1}"
case "\$run" in
  01KZETHEHPT5RQFB14A83FMZCK) cat "$TMP_ROOT/axi-running.txt" ;;
  01KZGM44YAB57YWGBN0E0XFZF4) cat "$TMP_ROOT/axi-failed.txt" ;;
  01KZWEDGEDWEDGEDWEDGEDWEDG)
    # The real binary prints its diagnosis on STDOUT; stderr carries only the
    # version banner, which every successful call writes too.
    printf 'error: could not open the run database\n'
    exit 1 ;;
  *) exit 1 ;;
esac
exit 0
SH
cat > "$FAKEBIN/gh" <<SH
#!/usr/bin/env bash
cat "$TMP_ROOT/ci-rollup.json"
SH
# A worker with no pipeline carries a state read through the REAL
# bin/fm-crew-state.sh, so that reader's own pane primitives have to resolve.
# This is the same fake tmux tests/fm-crew-state.test.sh drives it with: an
# endpoint that exists, an agent process behind it, and a busy banner under
# FM_FAKE_BUSY.
cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  display-message)
    for arg in "$@"; do
      if [ "$arg" = '#{pane_current_command}' ]; then
        printf '%s\n' "${FM_FAKE_TMUX_COMMAND:-claude}"
        exit 0
      fi
    done
    printf '%%1\n' ;;
  list-panes)
    _t=""; _p=""
    for _a in "$@"; do [ "$_p" = "-t" ] && _t="$_a"; _p="$_a"; done
    printf '%s\n' "${_t##*:}" ;;
  capture-pane)
    if [ "${FM_FAKE_BUSY:-0}" = 1 ]; then printf 'work in progress\nesc to interrupt\n'
    else printf 'all quiet\n> \n'; fi ;;
  list-clients)
    # The attached-client reading behind captain_driving
    # (bin/fm-captain-driven-lib.sh). Rows come from a file so a case can change
    # who is attached; tests/lib.sh's fm_fake_tmux_client_row writes one.
    if [ -n "${FM_FAKE_TMUX_CLIENTS:-}" ] && [ -f "$FM_FAKE_TMUX_CLIENTS" ]; then
      cat "$FM_FAKE_TMUX_CLIENTS"
    fi ;;
esac
exit 0
SH
chmod +x "$FAKEBIN/no-mistakes" "$FAKEBIN/gh" "$FAKEBIN/tmux"

# --- fixture fleet document -------------------------------------------------
#
# The live home behind it. bin/fm-crew-state.sh reads each worker's own
# state/<id>.meta and refuses to read a worktree that is not there, so the two
# non-ship workers get real records over real directories rather than a canned
# verdict: what this file asserts is then the reader's actual bytes.
LIVE_HOME="$TMP_ROOT/home-live"
mkdir -p "$LIVE_HOME/state" "$TMP_ROOT/wt/scout" "$TMP_ROOT/wt/sm"
printf 'window=fm:5\nworktree=%s\nproject=%s\nkind=scout\nharness=claude\n' \
  "$TMP_ROOT/wt/scout" "$PROJECT" > "$LIVE_HOME/state/some-scout-x1.meta"
printf 'window=fm:6\nworktree=%s\nproject=%s\nkind=secondmate\nharness=claude\n' \
  "$TMP_ROOT/wt/sm" "$PROJECT" > "$LIVE_HOME/state/idle-sm-z2.meta"

make_fleet() {  # <file>
  jq -n --arg p "$PROJECT" --arg h "$LIVE_HOME" --arg w "$TMP_ROOT/wt" '{tasks:[
    {id:"eager-dispatch-e2",kind:"ship",mode:"no-mistakes",project:$p,
     paths:{worktree:{path:"/wt/1"}},endpoint:{target:"fm:1",exists:true},
     pr:{url:"https://github.com/kirangathani/firstmate/pull/25"}},
    {id:"arm-lock-gate-q4",kind:"ship",mode:"no-mistakes",project:$p,
     paths:{worktree:{path:"/wt/2"}},endpoint:{target:"fm:2",exists:true},
     pr:{url:null}},
    {id:"stale-runner-s9",kind:"ship",mode:"no-mistakes",project:$p,
     paths:{worktree:{path:"/wt/3"}},endpoint:{target:"fm:3",exists:false},
     pr:{url:null}},
    {id:"no-run-yet-n1",kind:"ship",mode:"no-mistakes",project:$p,
     paths:{worktree:{path:"/wt/4"}},endpoint:{target:"fm:4",exists:true},
     pr:{url:null}},
    {id:"some-scout-x1",kind:"scout",mode:"local-only",project:$p,
     paths:{worktree:{path:($w+"/scout")},
            meta:{path:($h+"/state/some-scout-x1.meta"),present:true}},
     endpoint:{target:"fm:5",exists:true},pr:{url:null}},
    {id:"idle-sm-z2",kind:"secondmate",mode:"",project:$p,
     paths:{worktree:{path:($w+"/sm")},
            meta:{path:($h+"/state/idle-sm-z2.meta"),present:true}},
     endpoint:{target:"fm:6",exists:true},pr:{url:null}},
    {id:"gone-scout-d4",kind:"scout",mode:"local-only",project:$p,
     paths:{worktree:{path:"/wt/7"}},endpoint:{target:"fm:7",exists:false},
     pr:{url:null}}
  ]}' > "$1"
}
make_fleet "$TMP_ROOT/fleet.json"

run_snapshot() {  # <extra args...>
  PATH="$FAKEBIN:$PATH" \
  FM_HOME="${FM_HOME:-$LIVE_HOME}" \
  FM_FAKE_BUSY=1 \
  FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet.json" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
    "$SNAPSHOT" "$@"
}

OUT="$TMP_ROOT/out.json"
run_snapshot --no-ci > "$OUT" 2>"$TMP_ROOT/err.txt"
expect_code 0 $? "snapshot exits clean"
[ -s "$OUT" ] || fail "snapshot produced no output"

# --- schema -----------------------------------------------------------------

got=$(jq -r '.schema' "$OUT")
[ "$got" = "crowsnest-snapshot.v2" ] || fail "wrong schema id: $got"
pass "emits the crowsnest-snapshot.v2 schema id"

# The names from before the crowsnest rename (bin/fm-crowsnest-legacy-lib.sh):
# a view opened before it refreshes through bin/fm-flow-snapshot.sh and reads
# only the old id, and a home's FM_FLOW_SNAPSHOT_* settings still count, the new
# name winning when both are set.
old=$(PATH="$FAKEBIN:$PATH" FM_HOME="${FM_HOME:-$LIVE_HOME}" FM_FAKE_BUSY=1 \
  FM_FLOW_SNAPSHOT_DB="$NM_DB" FM_FLOW_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet.json" \
  FM_FLOW_SNAPSHOT_NOW_EPOCH=10000 "$ROOT/bin/fm-flow-snapshot.sh" --no-ci 2>/dev/null)
[ "$(printf '%s' "$old" | jq -r .schema)" = fm-flow-snapshot.v2 ] ||
  fail "the old collector path did not give an open old view its schema id"
[ "$(printf '%s' "$old" | jq -c '.agents | map(.id)')" = "$(jq -c '.agents | map(.id)' "$OUT")" ] ||
  fail "the old collector path and its old settings drew a different fleet"
both=$(PATH="$FAKEBIN:$PATH" FM_HOME="${FM_HOME:-$LIVE_HOME}" FM_FAKE_BUSY=1 \
  FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet.json" \
  FM_FLOW_SNAPSHOT_FLEET_JSON=/nonexistent FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  "$SNAPSHOT" --no-ci 2>/dev/null | jq -r .schema)
[ "$both" = crowsnest-snapshot.v2 ] || fail "an old setting overrode the new one it shares a name with"
pass "the old collector path still gives an open old view its schema id, and old settings count unless a new one is set"

# --- an agent is a task with a LIVE worker behind it, of ANY kind ------------
#
# `state/<id>.meta` outlives the window it names: firstmate stands a finished
# worker down by killing the window, and the record stays for recovery to read.
# Enumerating records alone put finished workers on screen as though they were
# running - the captain's second run showed 14 agents against two live windows.
# A task whose recorded endpoint no longer resolves is named in `omitted` and
# drawn nowhere.
#
# Liveness is the WHOLE membership test, and it was not always: the shipped
# collector additionally required kind=ship, so a live scout was filtered into
# a count the renderer drew as one dim word. Both directions are pinned here,
# because a change that only draws the live worker and forgets the dead one
# puts a finished worker back on screen beside running ones.
got=$(jq -r '[.agents[].id] | sort | join(",")' "$OUT")
[ "$got" = "arm-lock-gate-q4,eager-dispatch-e2,idle-sm-z2,no-run-yet-n1,some-scout-x1" ] \
  || fail "unexpected agent set: $got"
pass "every task with a live endpoint is an agent, whatever its kind"

got=$(jq -r '[.omitted[].id] | sort | join(",")' "$OUT")
[ "$got" = "gone-scout-d4,stale-runner-s9" ] || fail "unexpected omitted set: $got"
got=$(jq -r '.omitted[] | select(.id=="stale-runner-s9") | .reason' "$OUT")
assert_contains "$got" "no longer exists" "the omission gave no reason"
# The dead SCOUT is the direction the shipped collector dropped entirely: it was
# in neither the agent list, nor `omitted`, nor `out_of_scope`.
got=$(jq -r '.omitted[] | select(.id=="gone-scout-d4") | .kind' "$OUT")
[ "$got" = "scout" ] || fail "a held-back non-ship record lost its kind: $got"
pass "a task whose recorded endpoint is gone is named in omitted, not drawn as an agent"

# `out_of_scope` was the field naming live workers the view refused to draw.
# The view draws them, so the field is gone rather than left empty: an empty
# array would mean the opposite of what it used to.
got=$(jq -r 'has("out_of_scope")' "$OUT")
[ "$got" = "false" ] || fail "out_of_scope survived into v2"
pass "out_of_scope is removed rather than emitted empty"

# The record is still readable on request - the point is that it is not drawn
# beside running workers by default.
got=$(run_snapshot --no-ci --include-dead | jq -r '[.agents[].id] | sort | join(",")')
[ "$got" = "arm-lock-gate-q4,eager-dispatch-e2,gone-scout-d4,idle-sm-z2,no-run-yet-n1,some-scout-x1,stale-runner-s9" ] \
  || fail "--include-dead did not restore the dead records: $got"
got=$(run_snapshot --no-ci --include-dead | jq -r '.omitted | length')
[ "$got" = 0 ] || fail "--include-dead still omitted $got task(s)"
pass "--include-dead puts the gone-worker records back for diagnosis"

# --- a worker with no pipeline carries a state, and no pipeline --------------
#
# Being drawn is what liveness earns; what kind decides is only what the row
# CARRIES. Nine permanently empty boxes over a scout would be an invented
# journey, so the collector states `pipeline:false` and emits no steps, no run
# and no checks for it.
got=$(jq -r '[.agents[] | "\(.id):\(.pipeline)"] | sort | join(" ")' "$OUT")
[ "$got" = "arm-lock-gate-q4:true eager-dispatch-e2:true idle-sm-z2:false no-run-yet-n1:true some-scout-x1:false" ] \
  || fail "pipeline flags wrong: $got"
pass "pipeline is stated per agent rather than left to be inferred from the kind"

got=$(jq -r '.agents[] | select(.id=="some-scout-x1")
  | "\(.steps|length)/\(.active_steps|length)/\(.run.present)/\(.ci.checks|length)"' "$OUT")
[ "$got" = "0/0/false/0" ] || fail "a worker with no pipeline was given one: $got"
# collection.ok stays TRUE: nothing failed to read. A false there is what the
# renderer draws as `unreadable`, and a scout is not unreadable, it is pipeline-
# less. The two are different claims.
got=$(jq -r '.agents[] | select(.id=="some-scout-x1") | .collection.ok' "$OUT")
[ "$got" = "true" ] || fail "a pipeline-less worker was reported as an unreadable one"
pass "no run, no steps and no checks for a worker that has none of them"

# Ordered pipeline-first, so the wire order is the draw order and the renderer
# needs no sort of its own.
got=$(jq -r '[.agents[].pipeline] | join(",")' "$OUT")
[ "$got" = "true,true,true,false,false" ] || fail "agents not ordered pipeline-first: $got"
pass "pipeline agents are emitted before the compact ones"

# Rows are collected concurrently (docs/crowsnest.md "Cost"), so the order on the
# wire must come from the fleet, never from which row happened to finish first.
# The first pipeline row is made the slowest here; it must still come first.
want=$(jq -r '[.agents[].id] | join(",")' "$OUT")
SCRATCH="$TMP_ROOT/row-scratch"
mkdir -p "$SCRATCH"
got=$(FM_FAKE_NM_SLOW_RUN=01KZETHEHPT5RQFB14A83FMZCK TMPDIR="$SCRATCH" run_snapshot --no-ci |
  jq -r '[.agents[].id] | join(",")')
printf 'order: %s\n' "$got"
[ "$got" = "$want" ] || fail "a slow early row changed the agent order: $got, want $want"
[ -z "$(ls -A "$SCRATCH")" ] || fail "the snapshot left scratch files behind"
pass "agent order is the fleet order however long each row takes, and no scratch is left behind"

# The viewer stops a superseded refresh by sending its process group SIGTERM.
# A trap that only cleaned up would let bash carry on with the next row, so the
# run must end, and leave nothing behind.
if command -v python3 >/dev/null 2>&1; then
  rc=$(FM_FAKE_NM_SLOW_RUN=01KZETHEHPT5RQFB14A83FMZCK FM_FAKE_NM_SLOW_SECS=20 TMPDIR="$SCRATCH" \
    PATH="$FAKEBIN:$PATH" FM_HOME="$LIVE_HOME" FM_FAKE_BUSY=1 FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" \
    FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet.json" FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
    python3 -c '
import os, signal, subprocess, sys, time
p = subprocess.Popen([sys.argv[1], "--no-ci"], start_new_session=True,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(1.5)
os.killpg(p.pid, signal.SIGTERM)
try:
    print(p.wait(timeout=10))
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    print("still running 10 s after SIGTERM")' "$SNAPSHOT")
  printf 'stopped snapshot exit: %s\n' "$rc"
  [ "$rc" = 143 ] || fail "a stopped snapshot did not end on SIGTERM: $rc"
  [ -z "$(ls -A "$SCRATCH")" ] || fail "a stopped snapshot left scratch files behind"
  pass "a snapshot stopped with SIGTERM ends at once and leaves no scratch behind"
fi

# The state is READ, through bin/fm-crew-state.sh - the fleet's own owner of a
# crew's current state - and not derived here. These are that reader's real
# bytes over real records: the scout's pane is busy, so it reports working from
# the pane; the second mate's is skipped by that reader on purpose (AGENTS.md
# section 8: a quiet second mate is healthy), so it reports unknown with no
# source, which the renderer draws as idle rather than as a fault.
got=$(jq -r '.agents[] | select(.id=="some-scout-x1")
  | "\(.state.ok)/\(.state.value)/\(.state.source)/\(.state.detail)"' "$OUT")
[ "$got" = "true/working/pane/harness busy" ] || fail "scout state not read through the owner: $got"
got=$(jq -r '.agents[] | select(.id=="idle-sm-z2")
  | "\(.state.ok)/\(.state.value)/\(.state.source)"' "$OUT")
[ "$got" = "true/unknown/none" ] || fail "second mate state not read through the owner: $got"
# A pipeline agent pays none of that cost and carries no state at all.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .state' "$OUT")
[ "$got" = "null" ] || fail "a pipeline agent was given a state reading: $got"
pass "a compact agent's state comes from bin/fm-crew-state.sh, split into its own fields"

# --- the defect this script exists to fix -----------------------------------
#
# `no-mistakes axi status` without --run answers for the repository's most
# recent run regardless of which worktree it is called from, so a collector
# built on it draws one identical pipeline across every row. Each agent must
# resolve to the run for its OWN fm/<id> branch.

a=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .run.id' "$OUT")
b=$(jq -r '.agents[] | select(.id=="arm-lock-gate-q4") | .run.id' "$OUT")
[ "$a" = "01KZETHEHPT5RQFB14A83FMZCK" ] || fail "eager-dispatch resolved to $a"
[ "$b" = "01KZGM44YAB57YWGBN0E0XFZF4" ] || fail "arm-lock-gate resolved to $b"
[ "$a" != "$b" ] || fail "two branches collapsed onto one run"
pass "each agent resolves the run for its own fm/<id> branch"

# The branch has an older completed run as well as the newest failed one.
# Picking the newest by created_at is what keeps a finished attempt from
# masking the current one.
got=$(jq -r '.agents[] | select(.id=="arm-lock-gate-q4") | .run.status' "$OUT")
[ "$got" = "failed" ] || fail "expected the newest run for the branch, got status $got"
pass "resolves the newest run when a branch has several"

# --- status passthrough -----------------------------------------------------
#
# Mapping a status onto a display state belongs to the renderer, which asserts
# that mapping exhaustively. The snapshot must not flatten an unfamiliar status
# on the way through: `skipped` is a real status the five-state model in the
# design report never enumerated.

got=$(jq -r '.agents[] | select(.id=="arm-lock-gate-q4") | .steps[] | select(.step=="intent") | .status' "$OUT")
[ "$got" = "skipped" ] || fail "status not passed through verbatim: $got"
pass "passes unfamiliar step statuses through unmapped"

got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .steps | length' "$OUT")
[ "$got" = 10 ] || fail "expected 10 steps, got $got"
# The tool's own nine, in its own order, unchanged - that is what this assertion
# has always been for and its name stays exactly as it was.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2")
  | [.steps[] | select(.step != "building") | .step] | join(",")' "$OUT")
[ "$got" = "intent,rebase,review,test,document,lint,push,pr,ci" ] || fail "step order wrong: $got"
pass "carries all nine steps in pipeline order"

# The worker's building phase sits in front of them, so the row covers the whole
# of a task's life rather than only the part the pipeline owns.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .steps[0].step' "$OUT")
[ "$got" = "building" ] || fail "building is not the first step of the row: $got"
pass "the building phase leads the row, in front of the pipeline's own steps"

got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .steps[] | select(.step=="lint") | .duration_ms' "$OUT")
[ "$got" = 1127597 ] || fail "duration lost: $got"
pass "preserves step durations and finding counts"

# active_steps carries a quoted field containing commas; splitting on every
# comma rather than on unquoted ones truncates it.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .active_steps[0].last_activity' "$OUT")
assert_contains "$got" "gh pr checks: exit status 1" "active_steps last_activity truncated at an embedded comma"
pass "parses quoted active_steps fields containing commas"

# A RUNNING step's steps[] duration_ms is 0 until it ends - the fixture above
# carries `ci,running,0,0` - so the humanised active_for is the only elapsed the
# tool states for it. It is parsed to milliseconds HERE, on the collector side
# of the seam, because the renderer performs no outside reads and may not invent
# a time of its own.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .active_steps[0].active_for' "$OUT")
[ "$got" = "18h32m" ] || fail "active_for lost: $got"
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .active_steps[0].active_ms' "$OUT")
[ "$got" = 66720000 ] || fail "18h32m did not parse to milliseconds: $got"
pass "a running step's elapsed reaches the wire as milliseconds"

# The parse is validated END TO END, so a value carrying a unit it does not know
# emits null and the viewer says nothing. Summing only the tokens it recognised
# would report the fixture's `2w3d` as three days - a materially understated
# time, and a guessed time on this view is worse than no time at all.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .active_steps[1].active_for' "$OUT")
[ "$got" = "2w3d" ] || fail "the unparseable active_for was not passed through verbatim: $got"
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .active_steps[1].active_ms' "$OUT")
[ "$got" = "null" ] || fail "an unrecognised active_for shape parsed to a number: $got"
pass "an active_for shape the parser does not recognise reaches the wire as null"

# --- failure renders as unknown, never as pending ---------------------------
#
# A read that failed and a step that has not started are different claims. If a
# timed-out collection emitted pending steps, the view would state as fact that
# the pipeline has not begun.

# Read through --include-dead: the only fixture task with a failing axi read is
# also the one whose endpoint is gone, and the default view no longer draws it.
DEADOUT="$TMP_ROOT/out-include-dead.json"
run_snapshot --no-ci --include-dead > "$DEADOUT" 2>/dev/null

ok=$(jq -r '.agents[] | select(.id=="stale-runner-s9") | .collection.ok' "$DEADOUT")
[ "$ok" = "false" ] || fail "failed axi read reported collection.ok=$ok"
n=$(jq -r '.agents[] | select(.id=="stale-runner-s9") | .steps | length' "$DEADOUT")
[ "$n" = 0 ] || fail "failed collection still emitted $n steps"
pass "a failed read reports collection.ok false and emits no steps"

# A task with no run at all is a distinct third case: collection succeeded and
# the answer is genuinely "nothing has started".
p=$(jq -r '.agents[] | select(.id=="no-run-yet-n1") | .run.present' "$OUT")
ok=$(jq -r '.agents[] | select(.id=="no-run-yet-n1") | .collection.ok' "$OUT")
[ "$p" = "false" ] || fail "no-run task reported run.present=$p"
[ "$ok" = "true" ] || fail "no-run task conflated with a failed read"
pass "no run yet is distinct from a failed read"

# --- the stale running row --------------------------------------------------
#
# runs.status records the last state written, not whether anything runs now. On
# the live host four rows read `running` with no update for five to nine days.
# The age must reach the renderer so a dead pipeline cannot be animated.

age=$(jq -r '.agents[] | select(.id=="stale-runner-s9") | .run.db_age_seconds' "$DEADOUT")
[ "$age" = 9400 ] || fail "expected db_age_seconds 9400, got $age"
alive=$(jq -r '.agents[] | select(.id=="stale-runner-s9") | .endpoint_alive' "$DEADOUT")
[ "$alive" = "false" ] || fail "endpoint liveness not carried through: $alive"
pass "carries run age and endpoint liveness so staleness cannot be hidden"

# --- CI rollup --------------------------------------------------------------

CIOUT="$TMP_ROOT/ci-out.json"
run_snapshot > "$CIOUT" 2>/dev/null
expect_code 0 $? "snapshot with CI exits clean"

got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .ci.total' "$CIOUT")
[ "$got" = 7 ] || fail "expected 7 checks from 8 rollup entries, got $got"
# Both same-named checks must survive: keying on name alone drops one.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | [.ci.checks[] | select(.name=="CI testing waiver")] | length' "$CIOUT")
[ "$got" = 2 ] || fail "duplicate check name collapsed: kept $got of 2"
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | [.ci.checks[] | select(.name=="CI testing waiver") | .workflow] | sort | join(",")' "$CIOUT")
[ "$got" = "CI,Require no-mistakes" ] || fail "workflow not distinguishing same-named checks: $got"
pass "keys checks on workflow plus name so duplicates both survive"

got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | "\(.ci.passed)/\(.ci.failed)/\(.ci.pending)"' "$CIOUT")
[ "$got" = "4/1/2" ] || fail "rollup counts wrong (passed/failed/pending): $got"
pass "rolls up passed, failed, and pending counts"

# --- the counts must agree with `gh pr checks` ------------------------------
#
# That is the comparison the captain makes, so these are the two ways the
# rollup disagreed with it.

# A re-run leaves the earlier attempt in the rollup. The LATEST attempt of a
# workflow-plus-name is the verdict; counting the superseded one as well turned
# one failing check into two.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2")
  | [.ci.checks[] | select(.name=="PR must be raised via no-mistakes")] | length' "$CIOUT")
[ "$got" = 1 ] || fail "a superseded re-run was counted: kept $got attempts, want 1"
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2")
  | .ci.checks[] | select(.name=="PR must be raised via no-mistakes") | .conclusion' "$CIOUT")
[ "$got" = "SUCCESS" ] || fail "kept the superseded attempt, not the latest: $got"
pass "a re-run supersedes its earlier attempt instead of being counted twice"

# Every class must PARTITION the checks. A check still running carries whatever
# conclusion its previous attempt left behind, and reading that without the
# status put it in two buckets at once. The sum is over all five classes: a
# class added without being counted here would go missing silently.
sum=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2")
  | .ci | (.passed + .failed + .pending + .skipped + .excused)' "$CIOUT")
tot=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .ci.total' "$CIOUT")
[ "$sum" = "$tot" ] || fail "buckets overlap or leak: class counts sum to $sum over $tot checks"
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2")
  | .ci.checks[] | select(.name=="Repo invariants") | .verdict' "$CIOUT")
[ "$got" = "pending" ] || fail "a running check with a stale conclusion counted as $got"
pass "a check that has not completed is pending and nothing else"

# An agent with no PR must not be reported as having a clean CI result.
got=$(jq -r '.agents[] | select(.id=="arm-lock-gate-q4") | .ci.collection.ok' "$CIOUT")
[ "$got" = "false" ] || fail "agent without a PR reported a CI collection as ok"
pass "an agent with no PR reports no CI result rather than an empty pass"

# --- read-only --------------------------------------------------------------
#
# A viewer documented not to write is not a boundary. Hash the home before and
# after, including the fixture database, and require them identical.

HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/data"
printf 'x\n' > "$HOME_DIR/state/some.meta"
printf 'y\n' > "$HOME_DIR/data/backlog.md"
hash_tree() {  # <dir>
  { find "$1" -type f -exec cksum {} \; ; cksum "$NM_DB"; } | LC_ALL=C sort
}
before=$(hash_tree "$HOME_DIR")
FM_HOME="$HOME_DIR" run_snapshot >/dev/null 2>&1
after=$(hash_tree "$HOME_DIR")
[ "$before" = "$after" ] || fail "snapshot mutated state, data, or the no-mistakes database"
pass "leaves state, data, and the no-mistakes database byte-identical"

# Measured again over the home the COMPACT path reads, because that path calls
# a whole second script - bin/fm-crew-state.sh - per pipeline-less worker, and
# the read-only contract has to hold across it. The reader is documented
# side-effect free; this is what makes that a boundary rather than a claim.
before=$(hash_tree "$LIVE_HOME")
run_snapshot --no-ci >/dev/null 2>&1
after=$(hash_tree "$LIVE_HOME")
[ "$before" = "$after" ] || fail "reading a pipeline-less worker's state mutated the home it read"
pass "reading a compact worker's current state writes nothing"

# --- refusing to invent an empty fleet --------------------------------------
#
# fm-fleet-snapshot.sh can fail outright (it exceeds ARG_MAX at real fleet
# size). Emitting an empty agents array on that failure would read as "no work
# in flight", which is a false and much more dangerous claim than an error.

printf 'not json\n' > "$TMP_ROOT/broken.json"
out=$(PATH="$FAKEBIN:$PATH" FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/broken.json" "$SNAPSHOT" 2>&1)
rc=$?
expect_code 1 $rc "unreadable fleet document must fail loudly"
assert_contains "$out" "refusing to emit an empty fleet" "no explanation for the refusal"
pass "refuses to emit an empty fleet when the fleet read fails"

# --- targeted refresh -------------------------------------------------------

got=$(run_snapshot --no-ci --task eager-dispatch-e2 | jq -r '[.agents[].id] | join(",")')
[ "$got" = "eager-dispatch-e2" ] || fail "--task did not restrict the snapshot: $got"
pass "--task restricts the snapshot to one agent"

# --- the excused attestation check ------------------------------------------
#
# `PR must be raised via no-mistakes` cannot pass on a PR the pipeline did not
# raise, so it fails on every firstmate PR by construction and bin/fm-pr-merge.sh
# excuses it on exactly that authority. Counting it as a plain failure is what
# painted a permanent red over healthy PRs on the captain's screen 2026-08-09.
#
# The verdict is resolved through bin/fm-attestation-lib.sh, the same owner the
# merge gate reaches its verdict through, so the two cannot disagree - and the
# authority is what decides, never the name alone. Both directions are asserted.

ATT_HOME="$TMP_ROOT/att"
mkdir -p "$ATT_HOME/state" "$ATT_HOME/data" "$ATT_HOME/config"
{
  echo '# Projects'
  echo '- shipped [direct-PR] - a project whose PRs are raised without the pipeline (added 2026-08-09)'
  echo '- gated [no-mistakes] - a project whose PRs must come from the pipeline (added 2026-08-09)'
} > "$ATT_HOME/data/projects.md"

# Minimal task records: only the fields the excusal reads. The format they are
# written in is bin/fm-spawn.sh's, and tests/fm-spawn-testing-skip.test.sh holds
# the drift guard between what that script writes and what this one reads.
while IFS=' ' read -r task proj; do
  [ -n "$task" ] || continue
  printf 'window=fm:%s\nworktree=/wt/%s\nproject=/p/%s\nkind=ship\n' "$task" "$task" "$proj" \
    > "$ATT_HOME/state/$task.meta"
done <<'ROWS'
shipped-a1 shipped
gated-b2 gated
ROWS

cat > "$TMP_ROOT/att-rollup.json" <<'JSON'
{"statusCheckRollup":[
{"__typename":"CheckRun","name":"Lint shell scripts","status":"COMPLETED","conclusion":"SUCCESS","workflowName":"CI"},
{"__typename":"CheckRun","name":"Behavior tests (shard 1)","status":"COMPLETED","conclusion":"SKIPPED","workflowName":"CI"},
{"__typename":"CheckRun","name":"PR must be raised via no-mistakes","status":"COMPLETED","conclusion":"FAILURE","workflowName":"Require no-mistakes"}
]}
JSON
cat > "$FAKEBIN/gh" <<SH
#!/usr/bin/env bash
cat "\${FM_TEST_ROLLUP:-$TMP_ROOT/ci-rollup.json}"
SH
chmod +x "$FAKEBIN/gh"

jq -n --arg h "$ATT_HOME" '{tasks:[
  {id:"shipped-a1",kind:"ship",mode:"direct-PR",project:"/p/shipped",
   paths:{worktree:{path:"/wt/1"},meta:{path:($h+"/state/shipped-a1.meta"),present:true}},
   endpoint:{target:"fm:1",exists:true},
   pr:{url:"https://github.com/o/r/pull/51"}},
  {id:"gated-b2",kind:"ship",mode:"no-mistakes",project:"/p/gated",
   paths:{worktree:{path:"/wt/2"},meta:{path:($h+"/state/gated-b2.meta"),present:true}},
   endpoint:{target:"fm:2",exists:true},
   pr:{url:"https://github.com/o/r/pull/52"}}
]}' > "$TMP_ROOT/att-fleet.json"

ATTOUT="$TMP_ROOT/att-out.json"
# Hashed across this run too, not only the earlier one: resolving the exemption
# reads a signing key, a project registry and a task record, and a viewer that
# is documented not to write is not a boundary until it is measured on the path
# that reads the most.
att_hash() { find "$ATT_HOME" -type f -exec cksum {} \; | LC_ALL=C sort; }
att_before=$(att_hash)
PATH="$FAKEBIN:$PATH" FM_HOME="$ATT_HOME" \
  FM_TEST_ROLLUP="$TMP_ROOT/att-rollup.json" \
  FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/att-fleet.json" \
  "$SNAPSHOT" --json > "$ATTOUT" 2>/dev/null
expect_code 0 $? "the attestation snapshot exits clean"
[ "$att_before" = "$(att_hash)" ] ||
  fail "resolving the attestation exemption mutated the home it read"

got=$(jq -r '.agents[] | select(.id=="shipped-a1")
  | "\(.ci.failed)/\(.ci.excused)/\(.ci.passed)/\(.ci.skipped)"' "$ATTOUT")
[ "$got" = "0/1/1/1" ] ||
  fail "a direct-PR project's excused check was not moved out of failing (failed/excused/passed/skipped: $got)"
got=$(jq -r '.agents[] | select(.id=="shipped-a1") | .ci.excused_authority[0]' "$ATTOUT")
assert_contains "$got" "direct-PR" "the excusal did not record what authorised it"
pass "the one excusable check is counted as excused when an authority exists"

got=$(jq -r '.agents[] | select(.id=="gated-b2")
  | "\(.ci.failed)/\(.ci.excused)"' "$ATTOUT")
[ "$got" = "1/0" ] ||
  fail "the same red check was excused with no authority for it (failed/excused: $got)"
got=$(jq -r '.agents[] | select(.id=="gated-b2") | .ci.excused_authority | length' "$ATTOUT")
[ "$got" = 0 ] || fail "an unexcused check still recorded an authority"
pass "the same check with no authority behind it stays a failure"

# The name is matched by exact equality and taken from the merge gate's own
# owner, so a rename stops the exemption applying in the safe direction: the
# renamed check is not recognised, so it is not excused.
ATT_NAME=$(bash -c '. "'"$ROOT"'/bin/fm-attestation-lib.sh"; printf "%s" "$FM_ATTESTATION_CHECK_NAME"')
[ -n "$ATT_NAME" ] || fail "bin/fm-attestation-lib.sh names no excusable check"
assert_grep "$ATT_NAME" "$ROOT/.github/workflows/no-mistakes-required.yml" \
  "the excused name no longer matches the workflow job that reports it"
sed "s/$ATT_NAME/PR must be raised via the pipeline/" "$TMP_ROOT/att-rollup.json" \
  > "$TMP_ROOT/att-renamed.json"
got=$(PATH="$FAKEBIN:$PATH" FM_HOME="$ATT_HOME" \
  FM_TEST_ROLLUP="$TMP_ROOT/att-renamed.json" \
  FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/att-fleet.json" \
  "$SNAPSHOT" --json 2>/dev/null |
  jq -r '.agents[] | select(.id=="shipped-a1") | "\(.ci.failed)/\(.ci.excused)"')
[ "$got" = "1/0" ] || fail "a differently-named red check was excused (failed/excused: $got)"
pass "only the exact excused name is excused; a renamed check stays a failure"

# --- the captain's testing skips reach the view ------------------------------
#
# Read from the task's own record and nothing else. A worker writes its status
# lines into this same directory, so the flag is disclosure-grade evidence, not
# authority - which is why it is read through the flags' own owner and not by a
# grep invented here.

printf 'local_skip=on\nci_skip=on\n' >> "$ATT_HOME/state/shipped-a1.meta"
got=$(PATH="$FAKEBIN:$PATH" FM_HOME="$ATT_HOME" \
  FM_TEST_ROLLUP="$TMP_ROOT/att-rollup.json" \
  FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/att-fleet.json" \
  "$SNAPSHOT" --json 2>/dev/null |
  jq -r '.agents[] | "\(.id):\(.skips.local)/\(.skips.ci)"' | sort | tr '\n' ' ')
[ "$got" = "gated-b2:false/false shipped-a1:true/true " ] ||
  fail "the recorded testing skips did not reach the view: $got"
pass "a task's recorded testing skips reach the view, and an unflagged task's do not"

# --- a PR with no checks is absent CI by decision only on the gate's authority -
#
# PR 139, 2026-11-24: a direct-PR task with a signed CI skip pushed with
# [skip ci], so GitHub reported no checks at all, and the view drew its CI cell
# as not reached and its pre-merge cell blank over a PR that was open and that
# bin/fm-pr-merge.sh's zero-checks gate would take. That gate names two
# authorities for an empty rollup - the project's no-pr-ci marker and a SIGNED
# CI skip - and `ci.zero_checks_ok` states which one held, asked through the same
# owners. A bare ci_skip=on line is neither, so it must state nothing.
ZC_HOME="$TMP_ROOT/home-zero-checks"
mkdir -p "$ZC_HOME/state" "$ZC_HOME/data"
printf 'window=fm:7\nworktree=/wt/7\nproject=/p/quiet\nkind=ship\nmode=direct-PR\nci_skip=on\n' \
  > "$ZC_HOME/state/quiet-z1.meta"
printf '{"statusCheckRollup":[],"headRefOid":"%s","state":"OPEN"}\n' \
  2f631f4ae7779f4c4b82f136c65780f61f63a78e > "$TMP_ROOT/zero-rollup.json"
jq -n --arg h "$ZC_HOME" '{tasks:[
  {id:"quiet-z1",kind:"ship",mode:"direct-PR",project:"/p/quiet",
   paths:{worktree:{path:"/wt/7"},meta:{path:($h+"/state/quiet-z1.meta"),present:true}},
   endpoint:{target:"fm:7",exists:true},
   pr:{url:"https://github.com/o/r/pull/139"}}
]}' > "$TMP_ROOT/zero-fleet.json"
zero_read() {
  PATH="$FAKEBIN:$PATH" FM_HOME="$ZC_HOME" \
    FM_TEST_ROLLUP="$TMP_ROOT/zero-rollup.json" \
    FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
    FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/zero-fleet.json" \
    "$SNAPSHOT" --json 2>/dev/null |
    jq -r '.agents[] | select(.id=="quiet-z1")
      | "\(.ci.collection.ok)/\(.ci.total)/\(.ci.pr_state)/\(.ci.zero_checks_ok)"'
}
got=$(zero_read)
[ "$got" = "true/0/OPEN/" ] ||
  fail "an unsigned ci_skip line was taken as authority for a PR with no checks: $got"
pass "a PR with no checks and only a bare ci_skip line states no authority for it"
mkdir -p "$ZC_HOME/data/no-pr-ci"
: > "$ZC_HOME/data/no-pr-ci/quiet"
got=$(zero_read)
[ "$got" = "true/0/OPEN/no PR CI" ] ||
  fail "the captain's no-pr-ci marker was not stated for a PR with no checks: $got"
pass "a PR with no checks states the project no-pr-ci marker as its authority"
got=$(jq -r '.zero_checks_ok' <<<"$(sed -n "s/^CI_EMPTY='\(.*\)'$/\1/p" "$SNAPSHOT")")
[ "$got" = "" ] || fail "the unread CI object does not carry an empty zero_checks_ok: $got"
pass "an unread CI object carries an empty zero-checks authority"

# --- a recorded PR ends building even when its time is unusable --------------
#
# The PR is what ends the phase and the record's time only measures it, so a
# recorded PR whose record is dated no later than dispatch - a rewrite the
# start reading cannot see past - and one with no spawned_at record, whose
# start then falls back to that same record's time, both end it, with no duration, rather than leaving `running` or `unknown`
# beside a delivered PR.
NT_HOME="$TMP_ROOT/home-no-time"
mkdir -p "$NT_HOME/state"
printf 'window=fm:8\nworktree=/wt/8\nproject=/p/late\nkind=ship\nmode=direct-PR\nspawned_at=1780000600\npr=https://github.com/o/r/pull/25\n' \
  > "$NT_HOME/state/late-t1.meta"
touch -d "@1780000000" "$NT_HOME/state/late-t1.meta"
jq -n --arg h "$NT_HOME" '{tasks:[
  {id:"late-t1",kind:"ship",mode:"direct-PR",project:"/p/late",
   paths:{worktree:{path:"/wt/8"},meta:{path:($h+"/state/late-t1.meta"),present:true}},
   endpoint:{target:"fm:8",exists:true},
   pr:{url:"https://github.com/o/r/pull/25"}}
]}' > "$TMP_ROOT/no-time-fleet.json"
nt_read() {
  PATH="$FAKEBIN:$PATH" FM_HOME="$NT_HOME" \
    FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
    FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/no-time-fleet.json" \
    FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=1780008000 \
    "$SNAPSHOT" --json --no-ci 2>/dev/null |
    jq -r '.agents[] | select(.id=="late-t1")
      | "\([.steps[] | select(.step=="building")][0] | "\(.status)/\(.duration_ms)")|\([.active_steps[] | select(.step=="building")] | length)|\(.rework)"'
}
got=$(nt_read)
[ "$got" = "completed/null|0|null" ] ||
  fail "a recorded PR dated before dispatch left building open: $got"
pass "a recorded PR dated no later than dispatch still ends building, with no duration"
printf 'window=fm:8\nworktree=/wt/8\nproject=/p/late\nkind=ship\nmode=direct-PR\npr=https://github.com/o/r/pull/25\n' \
  > "$NT_HOME/state/late-t1.meta"
got=$(nt_read)
[ "${got%%|*}" = "completed/null" ] ||
  fail "a recorded PR with no spawned_at record left building open: $got"
pass "a recorded PR with no spawned_at record still ends building"

# --- the CI read must name the PR's OWN repository ---------------------------
#
# `gh pr view <n>` with no --repo resolves the repository from the process's
# working directory, and this view runs from the firstmate root while a task's
# PR belongs to that task's project. Measured 2026-09-07: an ELN PR 28 carrying
# four checks rendered as 11/11 because firstmate PR 28 is a merged, green,
# eleven-check PR of the same number.

cat > "$FAKEBIN/gh" <<SH
#!/usr/bin/env bash
set -u
printf '%s\n' "\$*" >> "$TMP_ROOT/gh-args.txt"
cat "\${FM_TEST_ROLLUP:-$TMP_ROOT/ci-rollup.json}"
SH
chmod +x "$FAKEBIN/gh"

jq -n --arg h "$ATT_HOME" '{tasks:[
  {id:"shipped-a1",kind:"ship",mode:"direct-PR",project:"/p/shipped",
   paths:{worktree:{path:"/wt/1"},meta:{path:($h+"/state/shipped-a1.meta"),present:true}},
   endpoint:{target:"fm:1",exists:true},
   pr:{url:"https://github.com/kirangathani/eln/pull/28"}}
]}' > "$TMP_ROOT/repo-fleet.json"

REPOOUT="$TMP_ROOT/repo-out.json"
: > "$TMP_ROOT/gh-args.txt"
PATH="$FAKEBIN:$PATH" FM_HOME="$ATT_HOME" \
  FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/repo-fleet.json" \
  "$SNAPSHOT" --json > "$REPOOUT" 2>/dev/null
expect_code 0 $? "the cross-repository snapshot exits clean"
got=$(cat "$TMP_ROOT/gh-args.txt")
assert_contains "$got" "--repo kirangathani/eln" \
  "the CI read did not name the recorded link's own repository"
assert_contains "$got" "pr view 28" "the CI read did not ask for the recorded PR number"
pass "a PR link naming another repository is queried with --repo, not against the cwd repo"

got=$(jq -r '.agents[] | select(.id=="shipped-a1") | .pr.number' "$REPOOUT")
[ "$got" = 28 ] || fail "the PR number was not taken from the parsed link: $got"
pass "the PR number comes from the parsed link"

# A link the one parser refuses is NOT EVALUATED. Guessing a number off it is
# exactly how a query landed on another repository's PR of that number.
jq -n --arg h "$ATT_HOME" '{tasks:[
  {id:"shipped-a1",kind:"ship",mode:"direct-PR",project:"/p/shipped",
   paths:{worktree:{path:"/wt/1"},meta:{path:($h+"/state/shipped-a1.meta"),present:true}},
   endpoint:{target:"fm:1",exists:true},
   pr:{url:"https://example.invalid/kirangathani/eln/pull/28"}}
]}' > "$TMP_ROOT/badlink-fleet.json"

BADOUT="$TMP_ROOT/badlink-out.json"
: > "$TMP_ROOT/gh-args.txt"
PATH="$FAKEBIN:$PATH" FM_HOME="$ATT_HOME" \
  FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/badlink-fleet.json" \
  "$SNAPSHOT" --json > "$BADOUT" 2>/dev/null
expect_code 0 $? "the unparseable-link snapshot exits clean"
got=$(jq -r '.agents[] | select(.id=="shipped-a1")
  | "\(.ci.collection.ok)/\(.ci.total)/\(.pr.number)"' "$BADOUT")
[ "$got" = "false/0/null" ] ||
  fail "an unparseable PR link was evaluated instead of reported unread: $got"
got=$(jq -r '.agents[] | select(.id=="shipped-a1") | .ci.collection.reason' "$BADOUT")
[ -n "$got" ] || fail "an unread CI cell carried no reason"
[ ! -s "$TMP_ROOT/gh-args.txt" ] || fail "an unparseable PR link still cost a gh query"
pass "an unparseable PR link yields an unread CI cell with a reason and no query"
# PR 138 was OPEN when gh pr view returned the fixture on 2026-11-24.
# Replace its commit with one from this disposable repository for the ancestry check.
R_HOME="$TMP_ROOT/reported-home"
R_WT="$TMP_ROOT/reported-repo"
R_ID=fm-steer-monitor-hook-m1
R_URL=https://github.com/kirangathani/firstmate/pull/138
R_META="$R_HOME/state/$R_ID.meta"
R_STATUS="$R_HOME/state/$R_ID.status"
mkdir -p "$R_HOME/state"
fm_git_init_commit "$R_WT"
git -C "$R_WT" checkout -qb "fm/$R_ID"
git -C "$R_WT" remote add origin https://github.com/kirangathani/firstmate.git
r_head=$(git -C "$R_WT" rev-parse HEAD)
git -C "$R_WT" -c user.name=fixture -c user.email=fixture@example.invalid commit --allow-empty -qm 'local work after push'
printf 'project=%s\nworktree=%s\nspawned_at=1795040879\n' "$R_WT" "$R_WT" > "$R_META"
printf '[t=1795041479] done: PR %s open\n' "$R_URL" > "$R_STATUS"
jq --arg id "$R_ID" --arg wt "$R_WT" --arg meta "$R_META" \
  '.tasks[0] |= (.id=$id | .project=$wt | .paths.worktree.path=$wt | .paths.meta.path=$meta | .pr.url=null)' \
  "$TMP_ROOT/repo-fleet.json" > "$R_HOME/fleet.json"
jq --arg sha "$r_head" '.headRefOid=$sha' "$ROOT/tests/fixtures/crowsnest-snapshot/gh-pr-138-open.json" > "$R_HOME/open.json"
reported_read() {
  local rollup=$1
  shift
  PATH="$FAKEBIN:$PATH" FM_HOME="$R_HOME" FM_STATE_OVERRIDE="$R_HOME/state" \
    FM_TEST_ROLLUP="$rollup" FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
    FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$R_HOME/fleet.json" "$SNAPSHOT" "$@" > "$R_HOME/out.json"
}
reported_read "$R_HOME/open.json"
jq -e '.agents[0] | .pr.number == 138 and .pr.source == "github" and .ci.pr_state == "OPEN"
  and .steps[0].status == "completed" and .steps[0].duration_ms == 600000' "$R_HOME/out.json" >/dev/null ||
  fail "the unrecorded open PR on the task branch did not reach the row"
pass "a reported open PR ends building when its head is an ancestor of the task branch"

: > "$TMP_ROOT/gh-args.txt"
reported_read "$R_HOME/open.json" --no-ci
# shellcheck disable=SC2015  # fail exits, so it runs only when the test itself failed.
[ ! -s "$TMP_ROOT/gh-args.txt" ] && jq -e '.agents[0] | .pr.url == null and
  .pr.reported.url != null and .steps[0].status == "unknown"' "$R_HOME/out.json" >/dev/null ||
  fail "the offline refresh queried GitHub or claimed a reported PR was verified"
pass "an offline refresh keeps reported delivery unverified without querying GitHub"

# Each variant changes one of the identity checks, keeping the same PR URL.
unrelated=$(git -C "$R_WT" -c user.name=fixture -c user.email=fixture@example.invalid commit-tree 'HEAD^{tree}' -m unrelated)
# shellcheck disable=SC2016  # $other is jq's own variable, bound by --arg.
for change in '.headRefName="fm/another"' '.headRepository.nameWithOwner="fork/firstmate"' \
    '.createdAt="2020-01-01T00:00:00Z"' '.headRefOid=$other'; do
  jq --arg other "$unrelated" "$change" "$R_HOME/open.json" > "$R_HOME/mismatch.json"
  reported_read "$R_HOME/mismatch.json"
  jq -e '.agents[0] | .pr.url == null and (.pr.reported.unverified | length > 0)' "$R_HOME/out.json" >/dev/null ||
    fail "the reported PR passed the changed identity field $change"
done
pass "a different head branch, fork, earlier run or unrelated commit fails PR verification"

git -C "$R_WT" checkout -qb recycled
: > "$TMP_ROOT/gh-args.txt"
reported_read "$R_HOME/open.json"
# shellcheck disable=SC2015  # fail exits, so it runs only when the test itself failed.
[ ! -s "$TMP_ROOT/gh-args.txt" ] && jq -e '.agents[0].pr.url == null' "$R_HOME/out.json" >/dev/null ||
  fail "a recycled worktree verified a PR for its previous task"
pass "a recycled worktree cannot verify an earlier task branch still in the repository"

git -C "$R_WT" checkout -q "fm/$R_ID"
printf 'working: quoted a previous done: PR %s\n' "$R_URL" > "$R_STATUS"
# The prose link is never read; the row's own branch query is the only read, and
# this fake answers it with a non-list, so the lookup reports itself failed.
reported_read "$R_HOME/open.json"
# shellcheck disable=SC2015  # fail exits, so it runs only when the test itself failed.
! grep -q 'pr view' "$TMP_ROOT/gh-args.txt" && jq -e '.agents[0] | .pr.reported == null and .pr.url == null
  and .pr.lookup.result == "failed"' "$R_HOME/out.json" >/dev/null ||
  fail "a link embedded in status prose was treated as a delivery report"
pass "a quoted delivery report in status prose does not trigger a GitHub read"

# --- a PR recorded from the moment it opens, and re-read on every reload ------
#
# kirangathani/no-mistakes#10, 2026-12-01. A direct-PR worker reported its PR
# only as `working: PR <url> open` while its replay continued, then `blocked:
# infrastructure` when macOS CI was cancelled; the task carried no PR record and
# a GitHub-enabled refresh still drew `building` and `no PR` after the captain
# squash-merged it. The status lines below are that task's real ones, and the
# GitHub replies are real captures made the same day from the merged PR with
# `gh pr view 10 --repo kirangathani/no-mistakes --json <the ci_json fields>`
# (gh-nm-pr-10-merged.json) and `gh pr list --repo kirangathani/no-mistakes
# --head fm/nm-behavior-review-replay --state all --limit 5 --json url,createdAt`
# (gh-nm-pr-list-branch.json). The OPEN states are derived from the merged
# capture by jq, as is the head commit, swapped for this disposable repository's.
# The same worktree's own gh defaulted to the upstream repository, whose #10 is
# unrelated, so every read here must name kirangathani/no-mistakes explicitly.
N_HOME="$TMP_ROOT/open-pr-home"
N_WT="$TMP_ROOT/open-pr-repo"
N_ID=nm-behavior-review-replay
N_URL=https://github.com/kirangathani/no-mistakes/pull/10
N_META="$N_HOME/state/$N_ID.meta"
N_STATUS="$N_HOME/state/$N_ID.status"
N_FIX="$ROOT/tests/fixtures/crowsnest-snapshot"
mkdir -p "$N_HOME/state" "$N_HOME/views"
fm_git_init_commit "$N_WT"
git -C "$N_WT" checkout -qb "fm/$N_ID"
git -C "$N_WT" remote add origin https://github.com/kirangathani/no-mistakes.git
n_head=$(git -C "$N_WT" rev-parse HEAD)
printf 'project=%s\nworktree=%s\nmode=direct-PR\nspawned_at=1796143335\n' "$N_WT" "$N_WT" > "$N_META"
cat > "$N_STATUS" <<'STATUS'
[t=1796144577] working: deep first review implemented with focused tests; answer key frozen; starting blind replay
[t=1796146467] working: PR https://github.com/kirangathani/no-mistakes/pull/10 open; replay single arm done, deep arm running
[t=1796148921] blocked: infrastructure - infrastructure: test (macos-latest) - it reported that it timed out, was cancelled, went stale, or failed to start (PR https://github.com/kirangathani/no-mistakes/pull/10 at c5df727; all other checks pass)
STATUS
n_fleet() {  # [recorded-url]
  jq -n --arg id "$N_ID" --arg wt "$N_WT" --arg meta "$N_META" --arg pr "${1-}" '{tasks:[
    {id:$id,kind:"ship",mode:"direct-PR",project:$wt,
     paths:{worktree:{path:$wt},meta:{path:$meta,present:true}},
     endpoint:{target:"fm:9",exists:true},
     pr:{url:(if $pr == "" then null else $pr end)}}]}' > "$N_HOME/fleet.json"
}
jq --arg sha "$n_head" '.headRefOid=$sha' "$N_FIX/gh-nm-pr-10-merged.json" > "$N_HOME/merged.json"
jq '.state="OPEN" | .statusCheckRollup |= map(if .name == "test (macos-latest)"
  then .status="IN_PROGRESS" | .conclusion="" else . end)' "$N_HOME/merged.json" > "$N_HOME/open-pending.json"
jq '.state="OPEN"' "$N_HOME/merged.json" > "$N_HOME/open-cancelled.json"
cat > "$FAKEBIN/gh" <<SH
#!/usr/bin/env bash
set -u
printf '%s\n' "\$*" >> "$TMP_ROOT/gh-args.txt"
if [ "\$1 \$2" = "pr list" ]; then
  [ "\${FM_TEST_LIST_FAIL:-0}" != 1 ] || exit 1
  cat "\${FM_TEST_LIST:-\${FM_TEST_ROLLUP:-$TMP_ROOT/ci-rollup.json}}"
  exit 0
fi
if [ "\$1 \$2" = "pr view" ] && [ -n "\${FM_TEST_VIEW_DIR:-}" ] && [ -f "\$FM_TEST_VIEW_DIR/\$3.json" ]; then
  cat "\$FM_TEST_VIEW_DIR/\$3.json"
  exit 0
fi
cat "\${FM_TEST_ROLLUP:-$TMP_ROOT/ci-rollup.json}"
SH
chmod +x "$FAKEBIN/gh"
n_read() {  # <view-json> [snapshot args...]
  local view=$1
  shift
  : > "$TMP_ROOT/gh-args.txt"
  PATH="$FAKEBIN:$PATH" FM_HOME="$N_HOME" FM_STATE_OVERRIDE="$N_HOME/state" \
    FM_TEST_ROLLUP="$view" FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
    FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$N_HOME/fleet.json" "$SNAPSHOT" "$@" > "$N_HOME/out.json"
}

n_fleet
n_read "$N_HOME/open-pending.json"
jq -e '.agents[0] | .pr.number == 10 and .pr.source == "github" and .ci.pr_state == "OPEN"
  and .ci.pending == 1 and .steps[0].status == "completed"' "$N_HOME/out.json" >/dev/null ||
  fail "an open PR reported by a working: line, with a check still pending, did not reach the empty-record row"
# shellcheck disable=SC2015  # fail exits, so it runs only when the test itself failed.
grep -q -- '--repo kirangathani/no-mistakes' "$TMP_ROOT/gh-args.txt" && ! grep -q 'pr list' "$TMP_ROOT/gh-args.txt" ||
  fail "the reported PR was not read by its exact repository and URL alone"
pass "an empty record shows the PR a working: line reported at open time, checks still pending"

n_read "$N_HOME/open-cancelled.json"
jq -e '.agents[0] | .pr.number == 10 and .ci.pr_state == "OPEN" and .ci.failed >= 1' "$N_HOME/out.json" >/dev/null ||
  fail "a cancelled check at opening hid the open PR"
pass "a cancelled check at opening leaves the open PR on the row with its failure counted"

n_read "$N_HOME/merged.json"
jq -e '.agents[0] | .pr.number == 10 and .ci.pr_state == "MERGED" and .steps[0].status == "completed"' "$N_HOME/out.json" >/dev/null ||
  fail "the reload after the squash-merge did not show the PR merged"
pass "the reload after the merge shows the same PR merged"

# Same number, wrong repository: the upstream's unrelated #10 is what a bare
# `gh pr view 10` in that worktree resolves to. It is refused before any read.
printf '[t=1796146467] working: PR https://github.com/kirangathani/firstmate/pull/10 open\n' > "$N_HOME/state/wrong.status"
cp "$N_STATUS" "$N_HOME/state/observed.status"
cp "$N_HOME/state/wrong.status" "$N_STATUS"
n_read "$N_HOME/merged.json"
# shellcheck disable=SC2015  # fail exits, so it runs only when the test itself failed.
! grep -q 'pr view' "$TMP_ROOT/gh-args.txt" && jq -e '.agents[0] | .pr.url == null
  and (.pr.reported.unverified | test("not this task.s repository"))' "$N_HOME/out.json" >/dev/null ||
  fail "a same-number PR in another repository was read or drawn as the task's own"
pass "a same-number PR in another repository is refused without a GitHub read"

# The old reporting format: no structured PR line at all. The reload asks GitHub
# by this task's exact branch, in its origin's repository, and verifies the hit.
printf '[t=1796146467] working: opened the PR; replay running\n' > "$N_STATUS"
FM_TEST_LIST="$N_FIX/gh-nm-pr-list-branch.json" n_read "$N_HOME/merged.json"
jq -e '.agents[0] | .pr.number == 10 and .pr.source == "github" and .pr.lookup.result == "found"
  and .ci.pr_state == "MERGED"' "$N_HOME/out.json" >/dev/null ||
  fail "a worker that never reported its PR in the structured form was not recovered from its branch"
grep -q -- "pr list --repo kirangathani/no-mistakes --head fm/$N_ID" "$TMP_ROOT/gh-args.txt" ||
  fail "the branch query did not name the task's own repository and branch"
pass "an unreported PR is recovered by an exact branch query, including after it merged"

printf '[]\n' > "$N_HOME/empty-list.json"
FM_TEST_LIST="$N_HOME/empty-list.json" n_read "$N_HOME/merged.json"
jq -e '.agents[0] | .pr.url == null and .pr.lookup.result == "none"' "$N_HOME/out.json" >/dev/null ||
  fail "GitHub listing no PR for the branch was not reported as a confirmed absence"
FM_TEST_LIST_FAIL=1 n_read "$N_HOME/merged.json"
jq -e '.agents[0] | .pr.url == null and .pr.lookup.result == "failed"
  and (.pr.lookup.reason | length > 0)' "$N_HOME/out.json" >/dev/null ||
  fail "a failed GitHub lookup was not distinguished from a confirmed absence"
pass "a failed GitHub lookup is reported apart from a confirmed absence"

n_read "$N_HOME/merged.json" --no-ci
# shellcheck disable=SC2015  # fail exits, so it runs only when the test itself failed.
[ ! -s "$TMP_ROOT/gh-args.txt" ] && jq -e '.agents[0] | .pr.url == null and .pr.lookup == null' "$N_HOME/out.json" >/dev/null ||
  fail "the offline refresh asked GitHub for the branch's PRs"
pass "an offline refresh makes no branch query"

# A stale record names an older PR of the same task: the newer verified report
# wins. A newer record is never displaced by an older report still in the log.
cp "$N_HOME/state/observed.status" "$N_STATUS"
jq '.createdAt="2026-12-01T17:00:00Z" | .state="CLOSED"' "$N_HOME/merged.json" > "$N_HOME/views/9.json"
jq '.createdAt="2026-12-01T18:30:00Z" | .state="OPEN"' "$N_HOME/merged.json" > "$N_HOME/views/11.json"
cp "$N_HOME/merged.json" "$N_HOME/views/10.json"
n_fleet https://github.com/kirangathani/no-mistakes/pull/9
FM_TEST_VIEW_DIR="$N_HOME/views" n_read "$N_HOME/merged.json"
jq -e '.agents[0] | .pr.number == 10 and .pr.source == "github" and .ci.pr_state == "MERGED"' "$N_HOME/out.json" >/dev/null ||
  fail "a stale record of an older PR outranked the newer PR the task reported"
n_fleet https://github.com/kirangathani/no-mistakes/pull/11
FM_TEST_VIEW_DIR="$N_HOME/views" n_read "$N_HOME/merged.json"
jq -e '.agents[0] | .pr.number == 11 and .pr.source == "record" and .ci.pr_state == "OPEN"
  and .pr.reported == null' "$N_HOME/out.json" >/dev/null ||
  fail "an older reported PR displaced a newer recorded one"
pass "a newer verified report replaces a stale record, and never the reverse"

# The shared parser reads the open-time line in every state, keyed or not, and
# still refuses a link quoted inside prose.
got=$(bash -c '. "$1/bin/fm-pr-lib.sh"; fm_pr_reported_url "$2"' _ "$ROOT" "$N_HOME/state/observed.status")
[ "$got" = "$N_URL" ] || fail "the observed working: PR line was not read as a PR report: $got"
printf 'needs-decision [key=ci]: PR %s/ open\n' "$N_URL" > "$N_HOME/state/keyed.status"
printf 'blocked [key=ci]: PR %s.\n' "$N_URL" > "$N_HOME/state/keyed.status"
got=$(bash -c '. "$1/bin/fm-pr-lib.sh"; fm_pr_reported_url "$2"' _ "$ROOT" "$N_HOME/state/keyed.status")
[ "$got" = "$N_URL" ] || fail "a keyed blocked: PR line was not read as a PR report: $got"
pass "the PR report parser reads any state's PR line, keyed or not"

# --- which LLM is doing the work --------------------------------------------
#
# Two different questions with two different machine records behind them, and
# neither may be answered from prose or from a config file's intention.
#
# The WORKER's model and effort are the fields bin/fm-spawn.sh wrote into the
# task's own state/<id>.meta at dispatch.
#
# A PIPELINE STEP's model is what the run actually launched that step's agent
# as, and the only machine record of it is the transcript Claude Code writes
# from the run's own worktree, in a directory whose name ends in the run's ULID.
# A session is attributed to the step whose active window its start falls in.
#
# The two records below are EXACT bytes, captured on 2026-09-07 from
#   ~/.claude/projects/-home-kiran--no-mistakes-worktrees-3b169b9eb68e-01M1VAGQM160X68A8GQS5YND1Z/
# by grepping each record out by its own "uuid" field:
#   grep -h -F '"uuid":"f0b24c05-6bc4-49e6-b2e2-4999061064f5"' <dir>/*.jsonl
#   grep -h -F '"uuid":"6f85f260-33ce-4cc0-83f6-48ea5617f2c7"' <dir>/*.jsonl
# Nothing is redacted: `.type`, `.message.model` and `.effort` are exactly what
# the parser reads, and the run id inside the captured `cwd` is what named the
# directory it came from.
#
# The synthetic record is written LAST on purpose. It is the newest assistant
# record in the file and it carries a `model`, so a parser that simply took the
# last one would report `<synthetic>` as the model.
#
# Only the FIRST line is generated rather than captured, and it must be: it is
# the record whose timestamp says when the session started, and attribution
# compares that against a window measured back from now. A captured absolute
# time would fall out of every window as the clock moved on and the test would
# start passing for the wrong reason. Its shape is the queue-operation record a
# real session file opens with.

MODEL_HOME="$TMP_ROOT/home-model"
TRANSCRIPTS="$TMP_ROOT/transcripts"
RUN_WITH_TRANSCRIPT=01KZETHEHPT5RQFB14A83FMZCK
MODEL_DIR="$TRANSCRIPTS/-home-kiran--no-mistakes-worktrees-3b169b9eb68e-$RUN_WITH_TRANSCRIPT"
mkdir -p "$MODEL_HOME/state" "$MODEL_DIR"
{
  # Epoch 9880, which is two minutes before the pinned clock of 10000 below and
  # therefore inside the fixture's 12m `document` window and nothing narrower.
  printf '{"type":"queue-operation","operation":"enqueue","timestamp":"%s","sessionId":"251866a3-c09a-4a88-8ef5-3fec8ba0935a","content":"Workspace boundary (important):"}\n' \
    "$(date -u -d @9880 +%Y-%m-%dT%H:%M:%S.000Z)"
  cat <<'REAL'
{"parentUuid":"33e6910a-cc77-435f-98df-10cb8265a120","isSidechain":false,"message":{"model":"claude-opus-5","id":"msg_011CeoEagoQYT6K9LEkm9iYE","type":"message","role":"assistant","content":[{"type":"text","text":"Phase 8 of 18."}],"stop_reason":"tool_use","stop_sequence":null,"stop_details":null,"usage":{"input_tokens":2,"cache_creation_input_tokens":635,"cache_read_input_tokens":281915,"output_tokens":141,"output_tokens_details":{"thinking_tokens":0},"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier":"standard","cache_creation":{"ephemeral_1h_input_tokens":635,"ephemeral_5m_input_tokens":0},"inference_geo":"not_available","iterations":[{"input_tokens":2,"output_tokens":141,"cache_read_input_tokens":281915,"cache_creation_input_tokens":635,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":635},"type":"message"}],"speed":"standard"},"diagnostics":null},"apiBlockIndex":0,"requestId":"req_011CeoEa6eq4LrywaMZN5d7d","type":"assistant","uuid":"f0b24c05-6bc4-49e6-b2e2-4999061064f5","timestamp":"2026-09-07T01:46:25.013Z","effort":"high","userType":"external","entrypoint":"sdk-cli","cwd":"/home/kiran/.no-mistakes/worktrees/3b169b9eb68e/01M1VAGQM160X68A8GQS5YND1Z","sessionId":"251866a3-c09a-4a88-8ef5-3fec8ba0935a","version":"2.1.263","gitBranch":"HEAD"}
REAL
  cat <<'SYNTHETIC'
{"parentUuid":"83bb96f5-4d5f-4c35-8d0e-3ebb2ddbcfda","isSidechain":false,"type":"assistant","uuid":"6f85f260-33ce-4cc0-83f6-48ea5617f2c7","timestamp":"2026-09-06T21:32:20.150Z","message":{"diagnostics":null,"id":"c0f998d5-e07a-4649-b75e-5b53d0359deb","container":null,"model":"<synthetic>","role":"assistant","stop_details":null,"stop_reason":"stop_sequence","stop_sequence":"","type":"message","usage":{"output_tokens_details":null,"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier":null,"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0},"inference_geo":null,"iterations":null,"speed":null},"content":[{"type":"text","text":"No response requested."}],"context_management":null},"isApiErrorMessage":false,"userType":"external","entrypoint":"sdk-cli","cwd":"/home/kiran/.no-mistakes/worktrees/3b169b9eb68e/01M1VAGQM160X68A8GQS5YND1Z","sessionId":"4d6070dc-37d8-47a7-a2f2-f28e4791066a","version":"2.1.263","gitBranch":"HEAD"}
SYNTHETIC
} > "$MODEL_DIR/251866a3-c09a-4a88-8ef5-3fec8ba0935a.jsonl"

# eager-dispatch-e2 owns the run that has a transcript; arm-lock-gate-q4's run
# has none, which is the ordinary state of a run that has not reached an agent
# step yet. `default` is what bin/fm-spawn.sh records when the harness picked
# the model, so it is not the name of a model and must not reach the screen.
printf 'window=fm:1\nharness=claude\nmodel=claude-opus-5\neffort=high\n' \
  > "$MODEL_HOME/state/eager-dispatch-e2.meta"
printf 'window=fm:2\nmodel=default\neffort=xhigh\n' \
  > "$MODEL_HOME/state/arm-lock-gate-q4.meta"
# No model or effort line at all, which is what a record written before those
# fields existed looks like.
printf 'window=fm:4\n' > "$MODEL_HOME/state/no-run-yet-n1.meta"

# The building phase is measured from these records' own times, so the fixture
# sets them explicitly rather than leaving them at "whenever this test ran":
# 1200 is before the fixture run's created_at of 2000, and the pinned clock
# below is 10000.
touch -d @1200 "$MODEL_HOME/state/eager-dispatch-e2.meta"
touch -d @1200 "$MODEL_HOME/state/arm-lock-gate-q4.meta"
touch -d @1200 "$MODEL_HOME/state/no-run-yet-n1.meta"

MODELOUT="$TMP_ROOT/model-out.json"
PATH="$FAKEBIN:$PATH" FM_HOME="$MODEL_HOME" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet.json" \
  FM_CROWSNEST_SNAPSHOT_TRANSCRIPT_ROOT="$TRANSCRIPTS" \
  "$SNAPSHOT" --json --no-ci > "$MODELOUT" 2>/dev/null
expect_code 0 $? "the model-label snapshot exits clean"

got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2")
  | "\(.worker.harness)/\(.worker.model)/\(.worker.effort)"' "$MODELOUT")
[ "$got" = "claude/claude-opus-5/high" ] ||
  fail "the worker's recorded model and effort did not reach the view: $got"

# `default` is the harness's choice, not a model, so it is emitted as absent -
# the renderer draws a dash. The effort beside it is real and survives.
got=$(jq -r '.agents[] | select(.id=="arm-lock-gate-q4")
  | "\(.worker.model)/\(.worker.effort)"' "$MODELOUT")
[ "$got" = "null/xhigh" ] ||
  fail "model=default was reported as a known model: $got"

got=$(jq -r '.agents[] | select(.id=="no-run-yet-n1")
  | "\(.worker.model)/\(.worker.effort)"' "$MODELOUT")
[ "$got" = "null/null" ] ||
  fail "a record carrying no model or effort invented one: $got"

# Every agent carries the worker object whatever its kind.
got=$(jq -r '[.agents[] | select(.worker == null)] | length' "$MODELOUT")
[ "$got" = 0 ] || fail "$got agents reached the wire with no worker object at all"
pass "the worker's model and effort are read from its own record, and default is not a model"

# The session started two minutes ago, so it falls inside the 12m `document`
# window and not inside anything narrower. The captured record's own model and
# effort are what reach the wire, and the synthetic record after it does not.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .active_steps[]
  | select(.step=="document") | "\(.model)/\(.effort)"' "$MODELOUT")
[ "$got" = "claude-opus-5/high" ] ||
  fail "the running step did not take its model from the session in its window: $got"

# `review` is an agent step whose active_for the parser cannot read, so it has
# no window to attribute against. That is a stated null - a dash on screen -
# never the value belonging to another step.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .active_steps[]
  | select(.step=="review") | "\(.model)/\(.effort)"' "$MODELOUT")
[ "$got" = "null/null" ] ||
  fail "a step with no readable window was given another step's model: $got"

# `ci` launches no agent, so the question is not asked of it at all: it carries
# no model field rather than a null one, and the renderer draws no label there.
# Its 18h32m window contains the session, which is exactly why this matters.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .active_steps[]
  | select(.step=="ci") | has("model")' "$MODELOUT")
[ "$got" = "false" ] ||
  fail "a step that launches no agent was given a model question anyway"
pass "a running agent step names the model of the session in its window, and only an agent step is asked"

# A run with no transcript at all - the ordinary state of one that has not
# reached an agent step - states nulls rather than borrowing another run's.
got=$(jq -r '.agents[] | select(.id=="arm-lock-gate-q4") | [.active_steps[]
  | select(has("model")) | "\(.model)"] | join(",")' "$MODELOUT")
case $got in
  *claude*) fail "a run with no transcript was given a model: $got" ;;
esac
pass "a run with no transcript of its own is not given one"

# The config file states what the NEXT run will use, so it can disagree with a
# run already under way; reading it would turn this label into a guess. The
# assertion is behavioural rather than a grep of the source, because the source
# names that file in the comment saying why it is not read: a config declaring
# a different model must not move the label of a run that is already going.
mkdir -p "$TMP_ROOT/fake-nm-config"
printf 'model: claude-haiku-4-5-20251001\n' > "$TMP_ROOT/fake-nm-config/config.yaml"
got=$(PATH="$FAKEBIN:$PATH" FM_HOME="$MODEL_HOME" \
  HOME="$TMP_ROOT/fake-nm-config-home" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet.json" \
  FM_CROWSNEST_SNAPSHOT_TRANSCRIPT_ROOT="$TRANSCRIPTS" \
  "$SNAPSHOT" --json --no-ci 2>/dev/null |
  jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .active_steps[]
    | select(.step=="document") | .model')
[ "$got" = "claude-opus-5" ] ||
  fail "the model moved when the environment around the run changed: $got"
pass "the model is the run's own transcript, not the config file's intention"

# --- the building phase ------------------------------------------------------
#
# The worker's own implementation phase, which no pipeline record describes. Its
# start is the earliest durable record dispatch left behind and its end is the
# run's own created_at, both machine times.

got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .steps[0].step' "$MODELOUT")
[ "$got" = "building" ] || fail "building is not the first step of the row: $got"

# no-run-yet-n1 has no run at all, so it is still building and says so with an
# elapsed rather than with a duration.
got=$(jq -r '.agents[] | select(.id=="no-run-yet-n1")
  | .steps[] | select(.step=="building") | .status' "$MODELOUT")
[ "$got" = "running" ] || fail "a task with no run yet is not still building: $got"
got=$(jq -r '.agents[] | select(.id=="no-run-yet-n1")
  | [.active_steps[] | select(.step=="building") | .active_ms] | length' "$MODELOUT")
[ "$got" = 1 ] || fail "a task still building states no elapsed for it"

# eager-dispatch-e2's run exists, so building has ended and states a duration.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2")
  | .steps[] | select(.step=="building") | .status' "$MODELOUT")
[ "$got" = "completed" ] || fail "building did not end when the run began: $got"
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2")
  | [.active_steps[] | select(.step=="building")] | length' "$MODELOUT")
[ "$got" = 0 ] || fail "a finished building phase was still reported as active"
pass "building runs from the record dispatch left to the moment the run began"

# A failed pipeline read leaves the whole step list unknown, and building is not
# smuggled in beside it: one fact inside a frame that says nothing is known
# would be read as the frame being readable.
n=$(jq -r '.agents[] | select(.id=="stale-runner-s9") | .steps | length' "$DEADOUT")
[ "$n" = 0 ] || fail "an unreadable agent still emitted $n steps"
pass "an unreadable pipeline emits no steps at all, building included"

# --- the run read is done in the project, not in whatever cwd we inherited ----
#
# `no-mistakes axi status --run <id>` resolves the repository from the CURRENT
# WORKING DIRECTORY. The run id scopes which run inside that repository; it does
# not say which repository. So the command inherits whatever directory the
# captain opened the view from, and from anywhere outside a git repository it
# fails on every task that has a run at all.
#
# Verified on this host, 2026-09-07, against the real binary and a real
# completed run: from ~ it exits 1 with "error: repo not initialized (run
# 'no-mistakes init' first)", from /tmp it exits 1 with "error: not in a git
# repository", and from the project it exits 0 with the run's TOON. That is what
# the captain saw as `unreadable: axi status failed (exit 1)` on every row at
# once, from a view opened in the home directory.
#
# The fake below reproduces exactly that: it answers only when its own cwd is
# the project, and the collector is run from a directory that is not a git
# repository at all.

CWDBIN=$(fm_fakebin "$TMP_ROOT/cwd")
cat > "$CWDBIN/no-mistakes" <<SH
#!/usr/bin/env bash
set -u
printf 'A new version of no-mistakes is available\n' >&2
run=""
prev=""
for a in "\$@"; do
  [ "\$prev" = "--run" ] && run=\$a
  prev=\$a
done
if [ "\$(pwd -P)" != "$PROJECT" ]; then
  # On STDOUT, exactly where the real binary puts it.
  printf "error: repo not initialized (run 'no-mistakes init' first)\n"
  exit 1
fi
# FM_FAKE_NM_SLOW_RUN names one run whose read takes FM_FAKE_NM_SLOW_SECS, so a
# case can make an early row finish last.
[ "\$run" != "\${FM_FAKE_NM_SLOW_RUN:-}" ] || sleep "\${FM_FAKE_NM_SLOW_SECS:-1}"
case "\$run" in
  01KZETHEHPT5RQFB14A83FMZCK) cat "$TMP_ROOT/axi-running.txt" ;;
  01KZGM44YAB57YWGBN0E0XFZF4) cat "$TMP_ROOT/axi-failed.txt" ;;
  *) exit 1 ;;
esac
SH
chmod 755 "$CWDBIN/no-mistakes"

NOTAREPO="$TMP_ROOT/not-a-repo"
mkdir -p "$NOTAREPO"
CWDOUT="$TMP_ROOT/cwd-out.json"
( cd "$NOTAREPO" && PATH="$CWDBIN:$PATH" FM_HOME="$MODEL_HOME" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet.json" \
  FM_CROWSNEST_SNAPSHOT_TRANSCRIPT_ROOT="$TRANSCRIPTS" \
  "$SNAPSHOT" --json --no-ci ) > "$CWDOUT" 2>/dev/null
expect_code 0 $? "the snapshot run from a non-repo directory exits clean"

got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .collection.ok' "$CWDOUT")
[ "$got" = "true" ] ||
  fail "a run read from outside a repository was reported unreadable: $(
    jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .collection.reason' "$CWDOUT")"
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .steps | length' "$CWDOUT")
[ "$got" = 10 ] || fail "the run read from the project produced $got steps"
# Named as the base names it. What this case guarantees is unchanged - the read
# does not inherit whatever directory the view was opened from - and this
# fixture records its run against the task's own project, so the base's own
# wording is still true of it. The run-versus-project distinction has its own
# case below, under its own name.
pass "the run read happens in the task's own project, whatever directory the view was opened from"

# One task's directory must not be carried into the next: the collector reads
# several tasks in one pass, and the change of directory is scoped to the read.
got=$(jq -r '[.agents[] | select(.collection.ok == false)] | length' "$CWDOUT")
[ "$got" = 0 ] || fail "$got agents were left unreadable after another task's read"
pass "the directory change is scoped to one read and does not leak into the next"

# A recorded project that no longer exists is not a reason to refuse the read.
# The directory change is a precondition to satisfy, not a lookup key - the
# daemon does not scope `--run` to the resolved repository - so there is nothing
# better to do than run where we already are, which is what this did before the
# change and is no worse. Refusing instead would make a removed clone break a
# read that would otherwise have worked.
GONE_HOME="$TMP_ROOT/home-gone"
mkdir -p "$GONE_HOME/state"
cp "$MODEL_HOME/state/eager-dispatch-e2.meta" "$GONE_HOME/state/"
jq --arg p "$TMP_ROOT/project-that-was-removed" \
  '.tasks |= map(.project = $p)' "$TMP_ROOT/fleet.json" > "$TMP_ROOT/fleet-gone.json"
sqlite3 "$NM_DB" \
  "UPDATE repos SET working_path='$TMP_ROOT/project-that-was-removed' WHERE id='repo1';"
got=$(PATH="$FAKEBIN:$PATH" FM_HOME="$GONE_HOME" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet-gone.json" \
  FM_CROWSNEST_SNAPSHOT_TRANSCRIPT_ROOT="$TRANSCRIPTS" \
  "$SNAPSHOT" --json --no-ci 2>/dev/null |
  jq -r '.agents[] | select(.id=="eager-dispatch-e2") | "\(.collection.ok)/\(.steps|length)"')
[ "$got" = "true/10" ] ||
  fail "a task whose project directory is gone was refused its run read: $got"
sqlite3 "$NM_DB" "UPDATE repos SET working_path='$PROJECT' WHERE id='repo1';"
pass "a task whose recorded project is gone still gets its run read, from where we already are"

# --- the run read happens where the RUN lives, not where the task's project is
#
# The upstream-port shape. The task's project is its fork clone under
# projects/, but the pipeline was pointed at a different repository, so it ran
# in a scratch clone under the task's own temp root and `repos.working_path`
# records THAT. `no-mistakes axi status --run` still resolves the repository
# from its working directory, so cd-ing to the task's project is cd-ing to a
# repository the run is not in.
#
# The fake below answers only from the scratch clone, exactly as the real binary
# does from a repository holding the run, and refuses everywhere else with the
# words it printed on this host on 2026-09-07.

WL_ROOT="$TMP_ROOT/wrong-repo"
WL_HOME="$WL_ROOT/home"
WL_PROJECT="$WL_ROOT/fork-clone"
WL_SCRATCH="$WL_ROOT/scratchpad/upstream-clone"
mkdir -p "$WL_HOME/state" "$WL_PROJECT" "$WL_SCRATCH" "$WL_ROOT/no-transcripts"
WL_PROJECT=$(cd "$WL_PROJECT" && pwd -P)
WL_SCRATCH=$(cd "$WL_SCRATCH" && pwd -P)

WL_DB="$WL_ROOT/state.sqlite"
sqlite3 "$WL_DB" <<SQL
CREATE TABLE repos (
  id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE, upstream_url TEXT NOT NULL,
  fork_url TEXT, default_branch TEXT NOT NULL DEFAULT 'main', created_at INTEGER NOT NULL);
CREATE TABLE runs (
  id TEXT PRIMARY KEY, repo_id TEXT NOT NULL REFERENCES repos(id), branch TEXT NOT NULL,
  head_sha TEXT NOT NULL, base_sha TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
  pr_url TEXT, error TEXT, awaiting_agent_since INTEGER,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, worktree_dir TEXT);
INSERT INTO repos VALUES ('up1','$WL_SCRATCH','git@github.com:upstream/tool.git',NULL,'main',1000);
INSERT INTO runs VALUES
  ('WLRUN1','up1','fm/upstream-port-u7','h1','base','running',NULL,NULL,NULL,3000,3100,NULL);
SQL

WLBIN=$(fm_fakebin "$WL_ROOT/bin")
cat > "$WLBIN/no-mistakes" <<SH
#!/usr/bin/env bash
set -u
printf 'A new version of no-mistakes is available\n' >&2
if [ "\$(pwd -P)" != "$WL_SCRATCH" ]; then
  printf "error: repo not initialized (run 'no-mistakes init' first)\n"
  exit 1
fi
cat "$WL_ROOT/axi.txt"
SH
chmod 755 "$WLBIN/no-mistakes"

cat > "$WL_ROOT/axi.txt" <<'TOON'
run:
  id: "WLRUN1"
  branch: fm/upstream-port-u7
  status: running
  head: h1
  steps[9]{step,status,findings,duration_ms}:
    intent,completed,0,22
    rebase,completed,0,981
    review,running,0,0
    test,pending,0,0
    document,pending,0,0
    lint,pending,0,0
    push,pending,0,0
    pr,pending,0,0
    ci,pending,0,0
TOON

jq -n --arg p "$WL_PROJECT" '{tasks:[
  {id:"upstream-port-u7",kind:"ship",mode:"no-mistakes",project:$p,
   paths:{worktree:{path:"/wt/70"}},endpoint:{target:"fm:70",exists:true},pr:{url:null}}
]}' > "$WL_ROOT/fleet.json"

WLOUT="$WL_ROOT/out.json"
( cd "$WL_PROJECT" && PATH="$WLBIN:$PATH" FM_HOME="$WL_HOME" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  FM_CROWSNEST_SNAPSHOT_DB="$WL_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$WL_ROOT/fleet.json" \
  FM_CROWSNEST_SNAPSHOT_TRANSCRIPT_ROOT="$WL_ROOT/no-transcripts" \
  "$SNAPSHOT" --json --no-ci ) > "$WLOUT" 2>/dev/null
expect_code 0 $? "the upstream-port snapshot exits clean"

got=$(jq -r '.agents[] | select(.id=="upstream-port-u7") | .run.id' "$WLOUT")
[ "$got" = "WLRUN1" ] ||
  fail "a run recorded against a scratch clone was not found from the task's branch: $got"
got=$(jq -r '.agents[] | select(.id=="upstream-port-u7") | "\(.collection.ok)/\(.steps|length)"' "$WLOUT")
[ "$got" = "true/10" ] ||
  fail "the run was not read from the directory its own record names: $got ($(
    jq -r '.agents[] | select(.id=="upstream-port-u7") | .collection.reason' "$WLOUT"))"
pass "a run is read from the repository its own record names, not from the task's project"

# A failure that is real still says why, in the command's own words. An exit
# code alone is what hid the defect above for as long as it did. The version
# banner is on stderr of every call, successful ones included, so it is not the
# diagnosis and must not be reported as one.
reason=$(jq -r '.agents[] | select(.id=="stale-runner-s9") | .collection.reason' "$DEADOUT")
assert_contains "$reason" "could not open the run database" \
  "the failure reason did not carry the command's own first line"
assert_not_contains "$reason" "A new version" \
  "the version banner was reported as the reason the read failed"
n=$(jq -r '.agents[] | select(.id=="stale-runner-s9") | .steps | length' "$DEADOUT")
[ "$n" = 0 ] || fail "a failed read still emitted $n steps"
pass "a failed read stays unreadable and says why in the command's own words"

# stdout is where v1.37.0 puts its diagnosis, so stdout is read first. stderr is
# the fallback for a failure mode that writes there instead, and the banner is
# still not a diagnosis on that path either.
ERRBIN=$(fm_fakebin "$TMP_ROOT/onlystderr")
cat > "$ERRBIN/no-mistakes" <<SH
#!/usr/bin/env bash
set -u
printf 'A new version of no-mistakes is available\n' >&2
printf 'error: the daemon refused the connection\n' >&2
exit 1
SH
chmod 755 "$ERRBIN/no-mistakes"

reason=$( ( cd "$NOTAREPO" && PATH="$ERRBIN:$PATH" FM_HOME="$MODEL_HOME" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet.json" \
  FM_CROWSNEST_SNAPSHOT_TRANSCRIPT_ROOT="$TRANSCRIPTS" \
  "$SNAPSHOT" --json --no-ci ) 2>/dev/null |
  jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .collection.reason')
assert_contains "$reason" "the daemon refused the connection" \
  "a failure that wrote only to stderr was reported as a bare exit code"
assert_not_contains "$reason" "A new version" \
  "the version banner was reported as the reason on the stderr path"
pass "a failure that writes only to stderr still says why, and the banner is not the why"

# --- the delivery mode reaches the wire --------------------------------------
#
# The view draws a direct-PR project's stages as skipped, and it must read that
# from the task's own record rather than infer it from an absent run: an absent
# run is also what a wedged worker and a pipeline that has not started yet look
# like. bin/fm-fleet-snapshot.sh takes `mode=` out of state/<id>.meta and this
# collector carries it through unchanged, including the empty string for a task
# whose record names no mode at all.

got=$(jq -r '.agents[] | "\(.id):\(.mode)"' "$ATTOUT" | sort | tr '\n' ' ')
[ "$got" = "gated-b2:no-mistakes shipped-a1:direct-PR " ] ||
  fail "the recorded delivery mode did not reach the wire: $got"
pass "each agent carries the delivery mode its own record names"

# --- a CLI that prints NOTHING falls back to the daemon database -------------
#
# Measured 2026-09-07 on no-mistakes v1.37.0: `axi status --run
# 01M1YFPB01T3AR66BPT6Y6JSXM` exited 0 and printed an EMPTY stdout for a healthy
# running task while the same command for two sibling runs printed their normal
# body. The view drew that row `unreadable: axi status failed (exit 0)` with
# every step `?`. The run itself was fine - the daemon's database held the row
# and its step_results - so the database is read instead, and the row says so.
#
# The step rows below are the exact columns that run's own step_results held,
# read out of the live database that day.

sqlite3 "$NM_DB" <<'SQL'
CREATE TABLE step_results (
  id TEXT PRIMARY KEY, run_id TEXT NOT NULL REFERENCES runs(id), step_name TEXT NOT NULL,
  step_order INTEGER NOT NULL, status TEXT NOT NULL DEFAULT 'pending', exit_code INTEGER,
  duration_ms INTEGER, log_path TEXT, findings_json TEXT, error TEXT,
  started_at INTEGER, completed_at INTEGER, last_activity_at INTEGER,
  last_activity TEXT, agent_pid INTEGER, auto_fix_limit INTEGER);
INSERT INTO runs VALUES
  ('01M1YFPB01T3AR66BPT6Y6JSXM','repo1','fm/silent-axi-s5','1d006fd7','base','running',
   NULL,NULL,NULL,4000,4500,NULL);
INSERT INTO step_results
  (id,run_id,step_name,step_order,status,duration_ms,findings_json,started_at,completed_at,last_activity)
VALUES
  ('s1','01M1YFPB01T3AR66BPT6Y6JSXM','intent',1,'completed',6,NULL,4000,4006,'status: completed'),
  ('s2','01M1YFPB01T3AR66BPT6Y6JSXM','rebase',2,'completed',3225,NULL,4006,4009,'status: completed'),
  ('s3','01M1YFPB01T3AR66BPT6Y6JSXM','review',3,'completed',1659356,
   '{"findings":[{"id":"a"}]}',4009,5668,'status: completed'),
  ('s4','01M1YFPB01T3AR66BPT6Y6JSXM','test',4,'awaiting_approval',19890,
   '{"findings":[{"id":"b"}]}',5668,NULL,'status: awaiting_approval'),
  ('s5','01M1YFPB01T3AR66BPT6Y6JSXM','document',5,'pending',0,NULL,NULL,NULL,NULL),
  ('s6','01M1YFPB01T3AR66BPT6Y6JSXM','lint',6,'pending',0,NULL,NULL,NULL,NULL),
  ('s7','01M1YFPB01T3AR66BPT6Y6JSXM','push',7,'pending',0,NULL,NULL,NULL,NULL),
  ('s8','01M1YFPB01T3AR66BPT6Y6JSXM','pr',8,'pending',0,NULL,NULL,NULL,NULL),
  ('s9','01M1YFPB01T3AR66BPT6Y6JSXM','ci',9,'pending',0,NULL,NULL,NULL,NULL);
SQL

# Exit 0 and an empty stdout, with the version banner on stderr every real call
# writes. That is the whole failure: nothing distinguishes it from a successful
# read but the absence of a body.
SILENTBIN="$TMP_ROOT/silentbin"
mkdir -p "$SILENTBIN"
cat > "$SILENTBIN/no-mistakes" <<SH
#!/usr/bin/env bash
printf 'A new version of no-mistakes is available\n' >&2
exit 0
SH
chmod 755 "$SILENTBIN/no-mistakes"

SILENT_HOME="$TMP_ROOT/home-silent"
mkdir -p "$SILENT_HOME/state"
jq -n --arg p "$PROJECT" '{tasks:[
  {id:"silent-axi-s5",kind:"ship",mode:"no-mistakes",project:$p,
   paths:{worktree:{path:"/wt/8"}},endpoint:{target:"fm:8",exists:true},pr:{url:null}},
  {id:"stale-runner-s9",kind:"ship",mode:"no-mistakes",project:$p,
   paths:{worktree:{path:"/wt/3"}},endpoint:{target:"fm:3",exists:true},pr:{url:null}}
]}' > "$TMP_ROOT/fleet-silent.json"

SILENTOUT="$TMP_ROOT/out-silent.json"
PATH="$SILENTBIN:$PATH" FM_HOME="$SILENT_HOME" \
  FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet-silent.json" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  "$SNAPSHOT" --json --no-ci > "$SILENTOUT" 2>/dev/null

ok=$(jq -r '.agents[] | select(.id=="silent-axi-s5") | .collection.ok' "$SILENTOUT")
[ "$ok" = "true" ] || fail "a run the database could answer for was reported unreadable: $(
  jq -r '.agents[] | select(.id=="silent-axi-s5") | .collection.reason' "$SILENTOUT")"
got=$(jq -r '.agents[] | select(.id=="silent-axi-s5")
  | [.steps[] | select(.step != "building") | .step] | join(",")' "$SILENTOUT")
[ "$got" = "intent,rebase,review,test,document,lint,push,pr,ci" ] ||
  fail "the database read did not produce the pipeline's own steps in order: $got"
pass "an axi status that prints nothing falls back to the daemon database"

# The statuses, durations and finding counts are the database's own, not a
# placeholder shape: a fallback that filled the row with pending would state as
# fact that nothing has started.
got=$(jq -r '.agents[] | select(.id=="silent-axi-s5")
  | .steps[] | select(.step=="test") | "\(.status)/\(.findings)/\(.duration_ms)"' "$SILENTOUT")
[ "$got" = "awaiting_approval/1/19890" ] || fail "step facts lost on the database path: $got"
got=$(jq -r '.agents[] | select(.id=="silent-axi-s5")
  | .steps[] | select(.step=="review") | .duration_ms' "$SILENTOUT")
[ "$got" = 1659356 ] || fail "a completed step lost its duration on the database path: $got"
pass "the database path carries each step's real status, findings and duration"

# The one step in flight - started and not completed - reaches active_steps with
# its elapsed, so a live cell counts time exactly as it does off the CLI. The
# fixture's step started at 5668 and the clock is pinned at 10000.
got=$(jq -r '.agents[] | select(.id=="silent-axi-s5")
  | .active_steps[] | select(.step=="test") | "\(.active_for)/\(.active_ms)"' "$SILENTOUT")
[ "$got" = "4332s/4332000" ] || fail "the in-flight step's elapsed was wrong: $got"
pass "a step in flight reaches the wire with its elapsed on the database path"

# WHERE the record came from is stated, because these steps are not the view
# `no-mistakes axi status` would have printed and nobody may mistake them for it.
got=$(jq -r '.agents[] | select(.id=="silent-axi-s5") | .collection.source' "$SILENTOUT")
[ "$got" = "db" ] || fail "a database read did not name its source: $got"
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .collection.source' "$OUT")
[ "$got" = "axi" ] || fail "a normal CLI read did not name its source: $got"
pass "the wire names whether a run was read from the CLI or from the database"

# BOTH failing is the only case left that is unreadable, and the reason names
# each failure: the run in this fixture database has no steps recorded at all.
ok=$(jq -r '.agents[] | select(.id=="stale-runner-s9") | .collection.ok' "$SILENTOUT")
[ "$ok" = "false" ] || fail "a run neither source could answer for was reported readable"
reason=$(jq -r '.agents[] | select(.id=="stale-runner-s9") | .collection.reason' "$SILENTOUT")
assert_contains "$reason" "axi printed nothing" "the silent CLI failure was not named"
# The database half must name its OWN failure, not just carry the label. The
# library states it in FM_NM_DB_REASON, and reading the fallback through a
# command substitution would lose that assignment to the subshell and leave a
# bare `db: ` behind.
assert_contains "$reason" "db: no steps recorded for" "the database failure was not named"
pass "only both sources failing is unreadable, and the reason names each failure"

# --- a task with no pipeline run ends building at its PR ---------------------
#
# A `direct-PR` project never enters the pipeline, so `run_created` is 0 for
# every one of its tasks forever. The building phase used to have no end at all
# on that path: the captain saw `building running 3h54m` on a task whose PR had
# been open for hours. The PR is the end, and bin/fm-pr-check.sh's whole rewrite
# of state/<id>.meta when it records `pr=` is when that happened.

DPR_HOME="$TMP_ROOT/home-directpr"
mkdir -p "$DPR_HOME/state"
# Dispatch, then the PR recorded 600 seconds later. Both ends come from the one
# file, and from the two things bin/fm-spawned-at-lib.sh distinguishes about it:
# the `spawned_at=` bin/fm-spawn.sh records at dispatch is the START, and the
# file's modification time - moved by bin/fm-pr-check.sh's rewrite when it
# recorded the `pr=` - is when the PR happened.
#
# The times are stated rather than derived from the filesystem: a birth time
# cannot be faked with `touch`, so a fixture leaning on one would measure a real
# creation on a filesystem that records births and a touched mtime on one that
# does not. Every value here is a value the script actually reads.
DPR_BASE=1780000000
DPR_PR_AT=$((DPR_BASE + 600))
DPR_NOW=$((DPR_BASE + 8000))
printf 'working: under way\n' > "$DPR_HOME/state/shipped-d1.status"
printf 'window=fm:9\nworktree=/wt/9\nproject=%s\nkind=ship\nmode=direct-PR\nspawned_at=%s\npr=%s\n' \
  "$PROJECT" "$DPR_BASE" "https://github.com/kirangathani/firstmate/pull/25" \
  > "$DPR_HOME/state/shipped-d1.meta"
touch -d "@$DPR_PR_AT" "$DPR_HOME/state/shipped-d1.meta"

jq -n --arg p "$PROJECT" --arg h "$DPR_HOME" '{tasks:[
  {id:"shipped-d1",kind:"ship",mode:"direct-PR",project:$p,
   paths:{worktree:{path:"/wt/9"},meta:{path:($h+"/state/shipped-d1.meta"),present:true}},
   endpoint:{target:"fm:9",exists:true},
   pr:{url:"https://github.com/kirangathani/firstmate/pull/25"}}
]}' > "$TMP_ROOT/fleet-directpr.json"

DPROUT="$TMP_ROOT/out-directpr.json"
PATH="$FAKEBIN:$PATH" FM_HOME="$DPR_HOME" \
  FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet-directpr.json" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH="$DPR_NOW" \
  "$SNAPSHOT" --json --no-ci > "$DPROUT" 2>/dev/null

got=$(jq -r '.agents[] | select(.id=="shipped-d1")
  | .steps[] | select(.step=="building") | "\(.status)/\(.duration_ms)"' "$DPROUT")
[ "$got" = "completed/600000" ] ||
  fail "building did not end at the recorded PR: $got"
n=$(jq -r '.agents[] | select(.id=="shipped-d1")
  | [.active_steps[] | select(.step=="building")] | length' "$DPROUT")
[ "$n" = 0 ] || fail "a finished building phase was still counting time"
pass "a task with no pipeline run ends its building phase at the recorded PR"

# The work after the PR is a fact about the AGENT, not a tenth step: the row
# still carries exactly the nine the tool names plus `building`, and the marker
# rides under the push+PR box the work is the aftermath of. It counts from the
# PR against the same clock.
got=$(jq -r '.agents[] | select(.id=="shipped-d1") | .rework.active_ms' "$DPROUT")
[ "$got" = 7400000 ] || fail "rework counted from the wrong moment: $got"
got=$(jq -r '.agents[] | select(.id=="shipped-d1")
  | [.steps[] | select(.step != "building") | .step] | join(",")' "$DPROUT")
[ "$got" = "" ] || fail "a task with no pipeline run was given pipeline steps: $got"
n=$(jq -r '.agents[] | select(.id=="shipped-d1")
  | [.steps[] | select(.step=="rework")] | length' "$DPROUT")
[ "$n" = 0 ] || fail "rework was emitted as a step rather than as a fact about the agent"
pass "work after the PR is reported on the agent, not added to its step list"

# A task the pipeline DOES own is untouched: its building phase still ends when
# the run was created, and nothing after that is the worker's rework.
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .rework' "$OUT")
[ "$got" = "null" ] || fail "a pipeline task was given rework it is not doing: $got"
pass "a task the pipeline owns is never given a rework phase"

# A worker that is gone leaves the cell pending rather than counting time
# against nobody.
jq -n --arg p "$PROJECT" --arg h "$DPR_HOME" '{tasks:[
  {id:"shipped-d1",kind:"ship",mode:"direct-PR",project:$p,
   paths:{worktree:{path:"/wt/9"},meta:{path:($h+"/state/shipped-d1.meta"),present:true}},
   endpoint:{target:"fm:9",exists:false},
   pr:{url:"https://github.com/kirangathani/firstmate/pull/25"}}
]}' > "$TMP_ROOT/fleet-directpr-dead.json"
got=$(PATH="$FAKEBIN:$PATH" FM_HOME="$DPR_HOME" \
  FM_CROWSNEST_SNAPSHOT_DB="$NM_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet-directpr-dead.json" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH="$DPR_NOW" \
  "$SNAPSHOT" --json --no-ci --include-dead 2>/dev/null |
  jq -r '.agents[] | select(.id=="shipped-d1") | .rework')
[ "$got" = "null" ] || fail "a gone worker was reported as reworking: $got"
pass "a gone worker is not counted as reworking its PR"

# --- how many runs this branch has had ---------------------------------------
#
# The captain's ask: the number of runs through the pipeline so far, beside the
# agent id. A run is one row in the daemon's `runs` table for the branch - one
# `no-mistakes axi run` - so a run that fails and is restarted from building is
# the next number, and the auto-fix rounds inside one run are not.
#
# The count is scoped by BRANCH NAME, because `fm/<task-id>` names exactly one
# task: task ids are unique across the fleet by construction, so no two tasks
# can present the same branch here. It deliberately spans repositories, because
# one task's runs genuinely do. A task that raises its PR against an upstream
# repository runs the pipeline in a scratch clone under its own temp root, and
# a respawn puts the next run in a DIFFERENT clone, so the daemon records those
# runs against two `repos` rows for one branch. Scoping the count to one of them
# would call the fourth run #3.

RC_DB="$TMP_ROOT/runcount.sqlite"
RC_P1="$TMP_ROOT/rc-project-1"
RC_P2="$TMP_ROOT/rc-project-2"
mkdir -p "$RC_P1" "$RC_P2"
RC_P1=$(cd "$RC_P1" && pwd -P)
RC_P2=$(cd "$RC_P2" && pwd -P)
sqlite3 "$RC_DB" <<SQL
CREATE TABLE repos (
  id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE, upstream_url TEXT NOT NULL,
  fork_url TEXT, default_branch TEXT NOT NULL DEFAULT 'main', created_at INTEGER NOT NULL);
CREATE TABLE runs (
  id TEXT PRIMARY KEY, repo_id TEXT NOT NULL REFERENCES repos(id), branch TEXT NOT NULL,
  head_sha TEXT NOT NULL, base_sha TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
  pr_url TEXT, error TEXT, awaiting_agent_since INTEGER,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, worktree_dir TEXT);
INSERT INTO repos VALUES ('rc1','$RC_P1','git@github.com:x/one.git',NULL,'main',1000);
INSERT INTO repos VALUES ('rc2','$RC_P2','git@github.com:x/two.git',NULL,'main',1000);
INSERT INTO runs VALUES
  ('RCA1','rc1','fm/run-count-r3','h1','base','failed',NULL,NULL,NULL,1000,1100,NULL),
  ('RCA2','rc1','fm/run-count-r3','h2','base','cancelled',NULL,NULL,NULL,2000,2100,NULL),
  ('RCA3','rc1','fm/run-count-r3','h3','base','running',NULL,NULL,NULL,3000,3100,NULL),
  ('RCB1','rc2','fm/run-count-r3','h4','base','running',NULL,NULL,NULL,3500,3600,NULL),
  ('RCB2','rc2','fm/other-branch-z1','h6','base','running',NULL,NULL,NULL,4500,4600,NULL),
  ('RCA9','rc1','fm/other-branch-z1','h5','base','running',NULL,NULL,NULL,4000,4100,NULL);
SQL

RC_HOME="$TMP_ROOT/home-runcount"
mkdir -p "$RC_HOME/state"

rc_run_number() {  # <project-path>
  jq -n --arg p "$1" '{tasks:[
    {id:"run-count-r3",kind:"ship",mode:"no-mistakes",project:$p,
     paths:{worktree:{path:"/wt/20"}},endpoint:{target:"fm:20",exists:true},pr:{url:null}}
  ]}' > "$TMP_ROOT/fleet-runcount.json"
  PATH="$FAKEBIN:$PATH" FM_HOME="$RC_HOME" \
    FM_CROWSNEST_SNAPSHOT_DB="$RC_DB" \
    FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet-runcount.json" \
    FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
    "$SNAPSHOT" --json --no-ci 2>/dev/null |
    jq -r '.agents[] | select(.id=="run-count-r3") | .run_number'
}

got=$(rc_run_number "$RC_P1")
[ "$got" = "4" ] ||
  fail "four runs on the branch, across two scratch clones, did not report Run #4: $got"
pass "run_number counts every run this task's branch has had, across the repositories they were recorded in"

# THE UPSTREAM-PORT SHAPE, and the defect this replaced. The task's recorded
# project is the fork clone under projects/, while every run lives in a scratch
# clone of the repository the PR targets, so NO repos row matches the project.
# Keying the lookup on the project as well as the branch found nothing, and the
# view drew a task on its eighth run as having no pipeline run at all (the
# captain, 2026-09-16). The branch alone finds them.
got=$(rc_run_number "$TMP_ROOT/a-project-no-run-was-recorded-against")
[ "$got" = "4" ] ||
  fail "a task whose runs live outside its own project was reported as having none: $got"
pass "a run recorded against a scratch clone is found by the task's branch"

# A branch the daemon has no run for gets no number at all. Never 0: zero is a
# count, and the snapshot has no count to state here.
jq -n --arg p "$RC_P1" '{tasks:[
  {id:"never-validated-n0",kind:"ship",mode:"no-mistakes",project:$p,
   paths:{worktree:{path:"/wt/21"}},endpoint:{target:"fm:21",exists:true},pr:{url:null}}
]}' > "$TMP_ROOT/fleet-runcount-none.json"
got=$(PATH="$FAKEBIN:$PATH" FM_HOME="$RC_HOME" \
  FM_CROWSNEST_SNAPSHOT_DB="$RC_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet-runcount-none.json" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  "$SNAPSHOT" --json --no-ci 2>/dev/null |
  jq -r '.agents[] | select(.id=="never-validated-n0") | .run_number')
[ "$got" = "null" ] || fail "a branch with no run was given a run number: $got"

# An unreadable database is the same answer, for the same reason.
got=$(PATH="$FAKEBIN:$PATH" FM_HOME="$RC_HOME" \
  FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet-runcount.json" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  "$SNAPSHOT" --json --no-ci 2>/dev/null |
  jq -r '.agents[] | select(.id=="run-count-r3") | .run_number')
[ "$got" = "null" ] || fail "an unreadable database still produced a run number: $got"
pass "a branch with no run, and an unreadable database, carry no run number rather than zero"

# A worker that runs no pipeline has no runs to count.
got=$(jq -r '.agents[] | select(.pipeline == false) | .run_number' "$OUT" | sort -u | tr '\n' ' ')
[ "$got" = "null " ] || fail "a worker with no pipeline was given a run number: $got"
pass "a worker that runs no pipeline carries no run number"

# --- a run that ended under a live worker, the per-run building phase, and a
#     CI head the live run will replace -----------------------------------------
#
# Reproduced from the captain's fleet on 2026-09-15, where `building 1h29m` and
# `review FAIL` were drawn over a worker that had been busy for 27 minutes since
# the daemon died under its review, and Run #5's `building 14h38m` counted four
# earlier runs (data/fm-pipeline-view-stale-run-r4/report.md). The rulings: the
# building box measures the CURRENT phase only, running again from a failed or
# cancelled run's last write while the worker is still there; the run's end
# reason reaches the wire; and checks GitHub reports for a head the live run
# will replace are stated as superseded, with why.
#
# The TOON bodies below are in the shape `no-mistakes axi status --run` printed
# that day (v1.37.0), trimmed to the blocks this collector parses. The rollup is
# the shape `gh pr view --json statusCheckRollup,headRefOid` printed for
# kirangathani/eln PR 50 the same day.

TERM_ROOT="$TMP_ROOT/terminal"
TERM_HOME="$TERM_ROOT/home"
TERM_PROJECT="$TERM_ROOT/project"
TERM_DB="$TERM_ROOT/state.sqlite"
mkdir -p "$TERM_HOME/state" "$TERM_PROJECT" "$TERM_ROOT/no-transcripts"
TERM_BIN=$(fm_fakebin "$TERM_ROOT")

# A real repository, built with real git, so merge-base and patch-id are the
# tool's own answers: A is the base, X the branch's commit, B a later main
# commit, Y a further branch commit.
#   H1  = A + X            the head GitHub checked
#   H2A = B + X'           X rebased onto the moved main   -> main moved
#   H3  = A + X + Y        a new commit on the old base    -> new commits
#   H2B = B + X' + Y'      both
SUP="$TERM_ROOT/suprepo"
mkdir -p "$SUP"
g() { git -C "$SUP" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false "$@"; }
git init -q "$SUP"
g symbolic-ref HEAD refs/heads/main
printf 'a\n' > "$SUP/a"; g add a; g commit -q -m A
g checkout -q -b br1
printf 'x\n' > "$SUP/x"; g add x; g commit -q -m X
H1=$(g rev-parse HEAD)
g checkout -q main
printf 'b\n' > "$SUP/b"; g add b; g commit -q -m B
g checkout -q -b br2 main
g cherry-pick "$H1" >/dev/null
H2A=$(g rev-parse HEAD)
printf 'y\n' > "$SUP/y"; g add y; g commit -q -m Y
H2B=$(g rev-parse HEAD)
g checkout -q -b br3 "$H1"
printf 'y\n' > "$SUP/y"; g add y; g commit -q -m Y
H3=$(g rev-parse HEAD)
g update-ref refs/remotes/origin/main refs/heads/main
g checkout -q main

sqlite3 "$TERM_DB" <<SQL
CREATE TABLE repos (
  id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE, upstream_url TEXT NOT NULL,
  fork_url TEXT, default_branch TEXT NOT NULL DEFAULT 'main', created_at INTEGER NOT NULL);
CREATE TABLE runs (
  id TEXT PRIMARY KEY, repo_id TEXT NOT NULL REFERENCES repos(id), branch TEXT NOT NULL,
  head_sha TEXT NOT NULL, base_sha TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
  pr_url TEXT, error TEXT, awaiting_agent_since INTEGER,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, worktree_dir TEXT);
INSERT INTO repos VALUES ('t1','$TERM_PROJECT','git@github.com:x/y.git',NULL,'main',1000);
INSERT INTO runs VALUES
  ('01TERMFAILALIVE00000000A1','t1','fm/rebuild-alive-a1','aaaa1','0000000','failed',NULL,'daemon shutting down',NULL,3000,3500,NULL),
  ('01TERMFAILGONE000000000G1','t1','fm/rebuild-gone-g1','aaaa2','0000000','failed',NULL,'daemon shutting down',NULL,3000,3500,NULL),
  ('01TERMSECONDFIRST00000S21','t1','fm/second-run-s2','aaaa3','0000000','cancelled',NULL,'cancelled: aborted by user',NULL,1000,1500,NULL),
  ('01TERMSECONDAGAIN00000S22','t1','fm/second-run-s2','aaaa4','aaaa3','running',NULL,NULL,NULL,3000,3100,NULL),
  ('01TERMSUPMAIN0000000000M1','t1','fm/sup-main-m1','$H2A','0000000','running','https://github.com/o/r/pull/50',NULL,NULL,5000,5100,'$SUP'),
  ('01TERMSUPNEW00000000000N1','t1','fm/sup-new-n1','$H3','0000000','running','https://github.com/o/r/pull/50',NULL,NULL,5000,5100,'$SUP'),
  ('01TERMSUPBOTH0000000000B1','t1','fm/sup-both-b1','$H2B','0000000','running','https://github.com/o/r/pull/50',NULL,NULL,5000,5100,'$SUP'),
  ('01TERMSUPNOWT0000000000X1','t1','fm/sup-nowt-x1','$H2B','0000000','running','https://github.com/o/r/pull/50',NULL,NULL,5000,5100,'$TERM_ROOT/missing'),
  ('01TERMSUPSAME0000000000E1','t1','fm/sup-same-e1','$H1','0000000','running','https://github.com/o/r/pull/50',NULL,NULL,5000,5100,'$SUP'),
  ('01TERMSUPPRE000000000000P1','t1','fm/sup-pre-p1','$H2B','0000000','running','https://github.com/o/r/pull/50',NULL,NULL,5000,5100,'$SUP');
SQL

cat > "$TERM_ROOT/axi-ended.txt" <<'TOON'
run:
  id: "RUN"
  branch: fm/x
  status: failed
  head: ef1d5be5
  head_sha: ef1d5be5766ad8bb1df5c3b7163aad61e7922175
  findings: 1 awaiting
  steps[9]{step,status,findings,duration_ms}:
    intent,completed,0,57
    rebase,completed,0,5104
    review,failed,1,12014770
    test,pending,0,0
    document,pending,0,0
    lint,pending,0,0
    push,pending,0,0
    pr,pending,0,0
    ci,pending,0,0
outcome: failed
error: daemon shutting down
TOON
cat > "$TERM_ROOT/axi-live.txt" <<'TOON'
run:
  id: "RUN"
  branch: fm/x
  status: running
  head: d1127afd
  head_sha: d1127afd90ec49611f6ebc64ca01ced2b5ca4d1f
  findings: 1 awaiting
  steps[9]{step,status,findings,duration_ms}:
    intent,completed,0,115
    rebase,completed,0,2889
    review,fixing,1,527054
    test,pending,0,0
    document,pending,0,0
    lint,pending,0,0
    push,pending,0,0
    pr,pending,0,0
    ci,pending,0,0
  active_steps[1]{step,status,active_for,last_activity,agent_pid,round}:
    review,fixing,31m44s,"10m11s","0s ago: claude producing output",2
TOON
cat > "$TERM_ROOT/axi-prerebase.txt" <<'TOON'
run:
  id: "RUN"
  branch: fm/x
  status: running
  head: d1127afd
  head_sha: d1127afd90ec49611f6ebc64ca01ced2b5ca4d1f
  findings: 0
  steps[9]{step,status,findings,duration_ms}:
    intent,running,0,0
    rebase,pending,0,0
    review,pending,0,0
    test,pending,0,0
    document,pending,0,0
    lint,pending,0,0
    push,pending,0,0
    pr,pending,0,0
    ci,pending,0,0
  active_steps[1]{step,status,active_for,last_activity,agent_pid,round}:
    intent,running,2s,"","",1
TOON
cat > "$TERM_BIN/no-mistakes" <<SH
#!/usr/bin/env bash
set -u
printf 'A new version of no-mistakes is available\n' >&2
run=""; prev=""
for a in "\$@"; do [ "\$prev" = "--run" ] && run=\$a; prev=\$a; done
case "\$run" in
  01TERMFAILALIVE00000000A1|01TERMFAILGONE000000000G1) cat "$TERM_ROOT/axi-ended.txt" ;;
  01TERMSUPPRE000000000000P1) cat "$TERM_ROOT/axi-prerebase.txt" ;;
  *) cat "$TERM_ROOT/axi-live.txt" ;;
esac
exit 0
SH
cat > "$TERM_BIN/gh" <<SH
#!/usr/bin/env bash
printf '{"headRefOid":"%s","statusCheckRollup":[' "$H1"
printf '{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS","workflowName":"ci","startedAt":"2026-09-15T02:11:50Z"},'
printf '{"__typename":"CheckRun","name":"review-gate","status":"COMPLETED","conclusion":"SUCCESS","workflowName":"ci","startedAt":"2026-09-15T02:11:50Z"},'
printf '{"__typename":"StatusContext","context":"Vercel","state":"SUCCESS"},'
printf '{"__typename":"CheckRun","name":"Vercel Preview Comments","status":"COMPLETED","conclusion":"SUCCESS","workflowName":"","startedAt":"2026-09-15T02:13:24Z"}]}\n'
SH
chmod +x "$TERM_BIN/no-mistakes" "$TERM_BIN/gh"

TERM_IDS="rebuild-alive-a1 rebuild-gone-g1 second-run-s2 sup-main-m1 sup-new-n1 sup-both-b1 sup-nowt-x1 sup-same-e1 sup-pre-p1"
for id in $TERM_IDS; do
  printf 'window=fm:9\nspawned_at=1200\nharness=claude\nkind=ship\nmode=no-mistakes\n' > "$TERM_HOME/state/$id.meta"
done
jq -n --arg p "$TERM_PROJECT" '{tasks:[
  {id:"rebuild-alive-a1",kind:"ship",mode:"no-mistakes",project:$p,paths:{worktree:{path:"/wt/a"}},endpoint:{target:"fm:9",exists:true},pr:{url:null}},
  {id:"rebuild-gone-g1",kind:"ship",mode:"no-mistakes",project:$p,paths:{worktree:{path:"/wt/g"}},endpoint:{target:"fm:9",exists:false},pr:{url:null}},
  {id:"second-run-s2",kind:"ship",mode:"no-mistakes",project:$p,paths:{worktree:{path:"/wt/s"}},endpoint:{target:"fm:9",exists:true},pr:{url:null}},
  {id:"sup-main-m1",kind:"ship",mode:"no-mistakes",project:$p,paths:{worktree:{path:"/wt/m"}},endpoint:{target:"fm:9",exists:true},pr:{url:"https://github.com/o/r/pull/50"}},
  {id:"sup-new-n1",kind:"ship",mode:"no-mistakes",project:$p,paths:{worktree:{path:"/wt/n"}},endpoint:{target:"fm:9",exists:true},pr:{url:"https://github.com/o/r/pull/50"}},
  {id:"sup-both-b1",kind:"ship",mode:"no-mistakes",project:$p,paths:{worktree:{path:"/wt/b"}},endpoint:{target:"fm:9",exists:true},pr:{url:"https://github.com/o/r/pull/50"}},
  {id:"sup-nowt-x1",kind:"ship",mode:"no-mistakes",project:$p,paths:{worktree:{path:"/wt/x"}},endpoint:{target:"fm:9",exists:true},pr:{url:"https://github.com/o/r/pull/50"}},
  {id:"sup-same-e1",kind:"ship",mode:"no-mistakes",project:$p,paths:{worktree:{path:"/wt/e"}},endpoint:{target:"fm:9",exists:true},pr:{url:"https://github.com/o/r/pull/50"}},
  {id:"sup-pre-p1",kind:"ship",mode:"no-mistakes",project:$p,paths:{worktree:{path:"/wt/p"}},endpoint:{target:"fm:9",exists:true},pr:{url:"https://github.com/o/r/pull/50"}}
]}' > "$TERM_ROOT/fleet.json"

run_terminal() {  # <extra args...>
  PATH="$TERM_BIN:$PATH" \
  FM_HOME="$TERM_HOME" \
  FM_CROWSNEST_SNAPSHOT_DB="$TERM_DB" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TERM_ROOT/fleet.json" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  FM_CROWSNEST_SNAPSHOT_TRANSCRIPT_ROOT="$TERM_ROOT/no-transcripts" \
    "$SNAPSHOT" "$@"
}
TERM_OUT="$TERM_ROOT/out.json"
run_terminal --json --include-dead > "$TERM_OUT" 2>"$TERM_ROOT/err.txt"
expect_code 0 $? "the ended-run snapshot exits clean"
tq() { jq -r --arg id "$1" ".agents[] | select(.id == \$id) | $2" "$TERM_OUT"; }

# The run ended `failed` 6500 s before the pinned clock and the worker is still
# there, so it is building again from the run's last write, with the reason on
# the wire in the daemon's own words.
got=$(tq rebuild-alive-a1 '[.steps[] | select(.step=="building") | .status][0]')
[ "$got" = running ] || fail "a live worker after a failed run is not building again: $got"
got=$(tq rebuild-alive-a1 '[.active_steps[] | select(.step=="building") | .active_ms][0]')
[ "$got" = 6500000 ] || fail "the rebuild does not count from the run's last write: $got"
got=$(tq rebuild-alive-a1 '"\(.run.status)|\(.run.error)|\(.run.head)"')
[ "$got" = "failed|daemon shutting down|aaaa1" ] || fail "the run's end did not reach the wire: $got"
got=$(tq rebuild-alive-a1 '[.steps[] | select(.step=="review") | .status][0]')
[ "$got" = failed ] || fail "the failed step lost its own status beside the rebuild: $got"
# The same run with the worker gone builds nothing: the phase keeps the
# interval dispatch (1200) to the run's creation (3000).
got=$(tq rebuild-gone-g1 '"\(.endpoint_alive)|\([.steps[] | select(.step=="building")][0] | "\(.status)/\(.duration_ms)")|\([.active_steps[] | select(.step=="building")] | length)"')
[ "$got" = "false|completed/1800000|0" ] || fail "a gone worker was drawn building again: $got"
pass "a failed run under a live worker re-opens the building phase from the run's end, and a gone worker keeps the finished interval"

# Run #2's building phase starts where Run #1 ended (1500), not at dispatch
# (1200), and ends where Run #2 began (3000).
got=$(tq second-run-s2 '"\(.run_number)|\([.steps[] | select(.step=="building")][0] | "\(.status)/\(.duration_ms)")|\(.run.status)"')
[ "$got" = "2|completed/1500000|running" ] || fail "Run #2's building phase did not start at Run #1's end: $got"
pass "the building phase of a later run measures only that run's own phase"

# The checked head is GitHub's, the run head is the daemon's, and the
# comparison is git's own, made in the run's worktree.
got=$(tq sup-main-m1 '"\(.ci.head)|\(.run.head)"')
[ "$got" = "$H1|$H2A" ] || fail "the two heads did not reach the wire: $got"
got=$(tq sup-main-m1 '.ci.superseded | "\(.main_moved)|\(.new_commits)|\(.reason)"')
[ "$got" = "true|false|" ] || fail "a rebase onto a moved main did not read as main moved alone: $got"
got=$(tq sup-new-n1 '.ci.superseded | "\(.main_moved)|\(.new_commits)|\(.reason)"')
[ "$got" = "false|true|" ] || fail "a new commit on the same base did not read as new commits alone: $got"
got=$(tq sup-both-b1 '.ci.superseded | "\(.main_moved)|\(.new_commits)|\(.reason)"')
[ "$got" = "true|true|" ] || fail "a rebase plus a new commit did not read as both: $got"
got=$(tq sup-nowt-x1 '.ci.superseded | "\(.main_moved)|\(.new_commits)|\(.reason | length > 0)"')
[ "$got" = "null|null|true" ] || fail "a missing run worktree did not report both reasons unknown with a reason: $got"
# Not asked when the checks are for the run's own head, or before the run has
# completed its rebase, or when no GitHub read was made.
got=$(tq sup-same-e1 '.ci.superseded')
[ "$got" = null ] || fail "checks on the run's own head were called superseded: $got"
got=$(tq sup-pre-p1 '.ci.superseded')
[ "$got" = null ] || fail "a run that has not rebased yet was called a superseding run: $got"
run_terminal --json --no-ci > "$TERM_ROOT/noci.json" 2>/dev/null
got=$(jq -r '.agents[] | select(.id == "sup-both-b1") | "\(.ci.head)|\(.ci.superseded)"' "$TERM_ROOT/noci.json")
[ "$got" = "|null" ] || fail "--no-ci still claimed a GitHub head or a comparison: $got"
pass "checks on a head the live run will replace are stated as superseded, with main moved and new commits read from git"

# --- the captain-driving marker: state/<id>.monitor-exempt -------------------
#
# AGENTS.md section 2: state/<id>.monitor-exempt is the captain's own signed
# record that he has taken a worker's window for himself, written by
# bin/fm-monitor.sh --exempt and removed by --unexempt. This view draws a
# marker from its PRESENCE alone - the signature inside it is bin/fm-monitor.sh's
# own thing to verify, never this read-only collector's - so the field is a
# plain boolean and carries no signature or reason text.
# The same marker is drawn, with no record at all, for a worker the captain is
# simply sitting in the window of (docs/captain-driven.md).
#
# Before either marker exists, every kind reads false: this is the ordinary
# case for every task in the base fixture.
got=$(jq -r '.agents[] | select(.id=="some-scout-x1") | .captain_driving' "$OUT")
[ "$got" = false ] || fail "a scout with no exemption record read captain_driving true: $got"
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .captain_driving' "$OUT")
[ "$got" = false ] || fail "a ship task with no exemption record read captain_driving true: $got"
pass "captain_driving is false for every agent absent an exemption record"

touch "$LIVE_HOME/state/some-scout-x1.monitor-exempt"
touch "$LIVE_HOME/state/eager-dispatch-e2.monitor-exempt"
run_snapshot --no-ci > "$TMP_ROOT/driving.json" 2>/dev/null

got=$(jq -r '.agents[] | select(.id=="some-scout-x1") | .captain_driving' "$TMP_ROOT/driving.json")
[ "$got" = true ] || fail "a scout carrying the exemption record did not read captain_driving true: $got"
got=$(jq -r '.agents[] | select(.id=="eager-dispatch-e2") | .captain_driving' "$TMP_ROOT/driving.json")
[ "$got" = true ] || fail "a ship task carrying the exemption record did not read captain_driving true: $got"
got=$(jq -r '.agents[] | select(.id=="idle-sm-z2") | .captain_driving' "$TMP_ROOT/driving.json")
[ "$got" = false ] || fail "a worker with no exemption record of its own read captain_driving true: $got"
pass "captain_driving reads true only for the agent whose own exemption record exists"

# And the other route to the same marker: no record, a client in the window.
find "$LIVE_HOME/state" -maxdepth 1 -name '*.monitor-exempt' -delete
fm_fake_tmux_client_row "$CLIENTS" "fm:5" "$(date +%s)"
run_snapshot --no-ci > "$TMP_ROOT/sitting.json" 2>/dev/null
got=$(jq -r '.agents[] | select(.id=="some-scout-x1") | .captain_driving' "$TMP_ROOT/sitting.json")
[ "$got" = true ] || fail "a worker the captain is sitting in the window of did not read captain_driving true: $got"
got=$(jq -r '.agents[] | select(.id=="idle-sm-z2") | .captain_driving' "$TMP_ROOT/sitting.json")
[ "$got" = false ] || fail "a worker in another window read captain_driving true off a sibling's attached client: $got"
: > "$CLIENTS"
pass "captain_driving is equally true for a worker the captain is merely sitting in the window of"

# --- the PR's own lifecycle rides the same read as its checks ----------------
#
# A merged PR's checks stay green forever, so a check tally alone cannot tell an
# open PR from a landed one. The read used to ask for the rollup and the head
# commit only, and the view then drew the captain's own already-taken decision
# back at him: on 2026-09-16, PR 92 - merged at 23:17:58Z the night before -
# rendered `11/12 passed` beside `pre-merge your word` and was counted in
# `1 ready to merge`.
#
# The fixture is that exact PR, exact bytes, captured with
#   gh pr view 92 --repo kirangathani/firstmate \
#     --json state,headRefOid,statusCheckRollup
# on 2026-09-16 into tests/fixtures/crowsnest-snapshot/gh-pr-92-merged.json. Its
# twelve checks are the eleven that passed plus the one attestation failure
# firstmate's direct-PR registration excuses, which is what made the captain's
# row read as a clean green one.
# The excusal is resolved from the project registry, which is keyed on the
# project directory's own name, so the fixture project is a directory named
# firstmate rather than a registry row pointing at an unrelated path.
MERGED_HOME="$TMP_ROOT/home-merged"
FM_PROJECT="$TMP_ROOT/firstmate"
mkdir -p "$MERGED_HOME/state" "$MERGED_HOME/data" "$FM_PROJECT"
printf '# Projects\n\n- firstmate [direct-PR] - the supervisor repo itself\n' \
  > "$MERGED_HOME/data/projects.md"
printf 'window=fm:1\nworktree=/wt/1\nproject=%s\nkind=ship\nmode=direct-PR\nspawned_at=1780000000\npr=%s\n' \
  "$FM_PROJECT" "https://github.com/kirangathani/firstmate/pull/92" \
  > "$MERGED_HOME/state/landed-l8.meta"

jq -n --arg p "$FM_PROJECT" --arg h "$MERGED_HOME" '{tasks:[
  {id:"landed-l8",kind:"ship",mode:"direct-PR",project:$p,
   paths:{worktree:{path:"/wt/1"},meta:{path:($h+"/state/landed-l8.meta"),present:true}},
   endpoint:{target:"fm:1",exists:true},
   pr:{url:"https://github.com/kirangathani/firstmate/pull/92"}}
]}' > "$TMP_ROOT/merged-fleet.json"

MERGEDOUT="$TMP_ROOT/merged-out.json"
PATH="$FAKEBIN:$PATH" FM_HOME="$MERGED_HOME" \
  FM_TEST_ROLLUP="$ROOT/tests/fixtures/crowsnest-snapshot/gh-pr-92-merged.json" \
  FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/merged-fleet.json" \
  "$SNAPSHOT" --json > "$MERGEDOUT" 2>/dev/null
expect_code 0 $? "the merged-PR snapshot exits clean"

got=$(jq -r '.agents[] | select(.id=="landed-l8") | .ci.pr_state' "$MERGEDOUT")
[ "$got" = "MERGED" ] || fail "the PR's own state did not reach the wire: $got"
# And the tally the captain compared it against is unchanged by carrying it.
got=$(jq -r '.agents[] | select(.id=="landed-l8")
  | "\(.ci.passed)/\(.ci.total) excused \(.ci.excused) failed \(.ci.failed)"' "$MERGEDOUT")
[ "$got" = "11/12 excused 1 failed 0" ] ||
  fail "the merged PR's check tally changed: $got"
pass "a PR's own merged state reaches the wire beside its checks"

# A rollup GitHub answered without the field - which is what every reply looked
# like before this read asked for it - is a state that was NOT READ, and the
# renderer has to be able to tell that from an open PR. Empty is that claim;
# "OPEN" would be a guess.
got=$(PATH="$FAKEBIN:$PATH" FM_HOME="$MERGED_HOME" \
  FM_TEST_ROLLUP="$TMP_ROOT/ci-rollup.json" \
  FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/merged-fleet.json" \
  "$SNAPSHOT" --json 2>/dev/null |
  jq -r '.agents[] | select(.id=="landed-l8") | .ci.pr_state')
[ "$got" = "" ] || fail "a reply carrying no state was given one: $got"
pass "a reply that carries no PR state leaves it unread rather than assuming open"

# Under --no-ci there is no GitHub read at all, so the field is unread for the
# same reason every other check fact is.
got=$(PATH="$FAKEBIN:$PATH" FM_HOME="$MERGED_HOME" \
  FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/merged-fleet.json" \
  "$SNAPSHOT" --json --no-ci 2>/dev/null |
  jq -r '.agents[] | select(.id=="landed-l8") | "\(.ci.collection.ok)/\(.ci.pr_state)"')
[ "$got" = "false/" ] || fail "the local-only snapshot claimed a PR state: $got"
pass "the local-only snapshot claims no PR state"

# --- one row, one answer about whether a PR exists --------------------------
#
# The stage cell's end-of-building and the PR, checks and pre-merge cells used
# to ask two different sources: the building phase grepped state/<id>.meta for
# `^pr=` itself while the PR cells took the fleet document's resolved link. On
# 2026-09-16 those disagreed on one row, which reported both "no PR exists" and
# "this PR is awaiting your word".
#
# With no PR resolved, building stays open and nothing downstream is drawn - and
# the meta's own modification time, which is what dates a recorded PR, must not
# be read as one.
NOPR_HOME="$TMP_ROOT/home-nopr"
mkdir -p "$NOPR_HOME/state"
printf 'window=fm:1\nworktree=/wt/1\nproject=%s\nkind=ship\nmode=direct-PR\nspawned_at=1780000000\n' \
  "$PROJECT" > "$NOPR_HOME/state/respawned-r9.meta"
touch -d "@1780000600" "$NOPR_HOME/state/respawned-r9.meta"
jq -n --arg p "$PROJECT" --arg h "$NOPR_HOME" '{tasks:[
  {id:"respawned-r9",kind:"ship",mode:"direct-PR",project:$p,
   paths:{worktree:{path:"/wt/1"},meta:{path:($h+"/state/respawned-r9.meta"),present:true}},
   endpoint:{target:"fm:1",exists:true},
   pr:{url:null}}
]}' > "$TMP_ROOT/nopr-fleet.json"

NOPROUT="$TMP_ROOT/nopr-out.json"
PATH="$FAKEBIN:$PATH" FM_HOME="$NOPR_HOME" \
  FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/absent.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/nopr-fleet.json" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=1780008000 \
  "$SNAPSHOT" --json > "$NOPROUT" 2>/dev/null
expect_code 0 $? "the no-PR snapshot exits clean"
got=$(jq -r '.agents[] | select(.id=="respawned-r9")
  | .steps[] | select(.step=="building") | "\(.status)/\(.duration_ms)"' "$NOPROUT")
[ "$got" = "running/0" ] ||
  fail "building ended for a task with no PR resolved: $got"
got=$(jq -r '.agents[] | select(.id=="respawned-r9") | "\(.pr.url)/\(.rework)"' "$NOPROUT")
[ "$got" = "null/null" ] ||
  fail "a task with no PR resolved was given one, or work after it: $got"
pass "with no PR resolved the building phase stays open and no PR is invented for the row"

# --- each row carries its own run's stage order, and a pre-run plan only where
# --- history speaks for that row ---------------------------------------------
#
# The step list is the installed build's, not this repo's. One branch recorded
# intent rebase review test document lint push pr ci under the fork's ed1a908
# (run 01M8VWS82MHB2NJB6GAMPZ4JNT) and intent rebase lint test review
# screenshots document push pr ci under 77b9e26 (run 01M8WBMJ3CS6JD5ET6P5TRMXKF).
# Both are on screen together here, read through the database fallback so the
# order asserted is the order the rows are stored in, not a fake's printout.
# A task with no run is handed a plan only from a run of ITS repository by the
# build installed NOW: a newer run by the older build, and a newer run in
# another repository with a stage of its own, are both decoys.

PLAN_DB="$TMP_ROOT/plan.sqlite"
PROJ_A="$TMP_ROOT/proj-a"
PROJ_B="$TMP_ROOT/proj-b"
PROJ_C="$TMP_ROOT/proj-c"
mkdir -p "$PROJ_A" "$PROJ_B" "$PROJ_C"
{
  cat <<SQL
CREATE TABLE repos (
  id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE, upstream_url TEXT NOT NULL,
  fork_url TEXT, default_branch TEXT NOT NULL DEFAULT 'main', created_at INTEGER NOT NULL);
CREATE TABLE runs (
  id TEXT PRIMARY KEY, repo_id TEXT NOT NULL REFERENCES repos(id), branch TEXT NOT NULL,
  head_sha TEXT NOT NULL, base_sha TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
  pr_url TEXT, error TEXT, awaiting_agent_since INTEGER,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, worktree_dir TEXT,
  no_mistakes_version TEXT, no_mistakes_build_sha TEXT);
CREATE TABLE step_results (
  id TEXT PRIMARY KEY, run_id TEXT NOT NULL REFERENCES runs(id), step_name TEXT NOT NULL,
  step_order INTEGER NOT NULL, status TEXT NOT NULL DEFAULT 'pending', exit_code INTEGER,
  duration_ms INTEGER, log_path TEXT, findings_json TEXT, error TEXT,
  started_at INTEGER, completed_at INTEGER, last_activity_at INTEGER,
  last_activity TEXT, agent_pid INTEGER, auto_fix_limit INTEGER);
INSERT INTO repos VALUES ('ra','$PROJ_A','git@github.com:x/a.git',NULL,'main',1),
                         ('rb','$PROJ_B','git@github.com:x/b.git',NULL,'main',1);
INSERT INTO runs VALUES
  ('R_OLD','ra','fm/old-run-o1','a1','b','running',NULL,NULL,NULL,1000,1100,NULL,'v1.85.2-11-ged1a908','ed1a908'),
  ('R_NEW','ra','fm/new-run-n2','a2','b','running',NULL,NULL,NULL,2000,2100,NULL,'v1.85.2-17-g77b9e26','77b9e26'),
  ('R_STALE','ra','fm/elsewhere','a3','b','completed',NULL,NULL,NULL,3000,3100,NULL,'v1.85.2-11-ged1a908','ed1a908'),
  ('R_OTHER','rb','fm/other-repo','a4','b','completed',NULL,NULL,NULL,4000,4100,NULL,'v1.85.2-17-g77b9e26','77b9e26');
SQL
  i=0
  # Every step row is inserted in REVERSE of step_order (the `tac` below), so a
  # reader that took table order instead of sorting by step_order fails here.
  for pair in "R_OLD:intent rebase review test document lint push pr ci" \
              "R_NEW:intent rebase lint test review screenshots document push pr ci" \
              "R_STALE:intent rebase review test document lint push pr ci" \
              "R_OTHER:intent audit rebase lint test review screenshots document push pr ci"; do
    run=${pair%%:*}; n=0
    for step in ${pair#*:}; do
      i=$((i + 1)); n=$((n + 1))
      printf "INSERT INTO step_results (id,run_id,step_name,step_order,status,duration_ms) VALUES ('p%03d','%s','%s',%d,'pending',0);\n" \
        "$((1000 - i))" "$run" "$step" "$n"
    done
  done | tac
} | sqlite3 "$PLAN_DB"

PLANBIN="$TMP_ROOT/planbin"
mkdir -p "$PLANBIN"
# `--version` answers as the real binary's cobra template does; every axi read
# prints nothing, which sends each row through the database fallback.
cat > "$PLANBIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  [ -n "${FM_FAKE_NM_VERSION:-}" ] && printf 'no-mistakes version %s\n' "$FM_FAKE_NM_VERSION"
  exit 0
fi
exit 0
SH
chmod 755 "$PLANBIN/no-mistakes"

PLAN_HOME="$TMP_ROOT/home-plan"
mkdir -p "$PLAN_HOME/state"
jq -n --arg a "$PROJ_A" --arg c "$PROJ_C" '{tasks:[
  {id:"old-run-o1",kind:"ship",mode:"no-mistakes",project:$a,
   paths:{worktree:{path:"/wt/o1"}},endpoint:{target:"fm:1",exists:true},pr:{url:null}},
  {id:"new-run-n2",kind:"ship",mode:"no-mistakes",project:$a,
   paths:{worktree:{path:"/wt/n2"}},endpoint:{target:"fm:2",exists:true},pr:{url:null}},
  {id:"prerun-p1",kind:"ship",mode:"no-mistakes",project:$a,
   paths:{worktree:{path:"/wt/p1"}},endpoint:{target:"fm:3",exists:true},pr:{url:null}},
  {id:"prerun-q1",kind:"ship",mode:"no-mistakes",project:$c,
   paths:{worktree:{path:"/wt/q1"}},endpoint:{target:"fm:4",exists:true},pr:{url:null}}
]}' > "$TMP_ROOT/fleet-plan.json"

plan_snapshot() {  # <installed-version-line-or-empty>
  PATH="$PLANBIN:$FAKEBIN:$PATH" FM_HOME="$PLAN_HOME" FM_FAKE_NM_VERSION="$1" \
    FM_CROWSNEST_SNAPSHOT_DB="$PLAN_DB" \
    FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet-plan.json" \
    FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
    "$SNAPSHOT" --json --no-ci 2>/dev/null
}
PLANOUT="$TMP_ROOT/plan-out.json"
plan_snapshot 'v1.85.2-17-g77b9e26 (77b9e26) 2026-12-02T10:00:00Z' > "$PLANOUT"
row_steps() { jq -r --arg id "$1" '.agents[] | select(.id==$id) | [.steps[].step] | join(" ")' "$2"; }
row_plan() { jq -r --arg id "$1" '.agents[] | select(.id==$id) | .plan | join(" ")' "$2"; }

got=$(row_steps old-run-o1 "$PLANOUT")
[ "$got" = "building intent rebase review test document lint push pr ci" ] ||
  fail "the ed1a908 run did not keep its own order: $got"
got=$(row_steps new-run-n2 "$PLANOUT")
[ "$got" = "building intent rebase lint test review screenshots document push pr ci" ] ||
  fail "the 77b9e26 run did not keep its own order or lost screenshots: $got"
pass "two runs from two builds each carry their own stages in their own order"

got=$(row_plan prerun-p1 "$PLANOUT")
[ "$got" = "intent rebase lint test review screenshots document push pr ci" ] ||
  fail "the pre-run plan is not this repository's run under the installed build: $got"
got=$(row_plan prerun-q1 "$PLANOUT")
[ -z "$got" ] || fail "a repository with no run under the installed build was handed a plan: $got"
got=$(row_plan new-run-n2 "$PLANOUT")
[ -z "$got" ] || fail "a row with a run of its own was handed a plan: $got"
pass "a pre-run plan comes only from this repository's runs by the installed build"

plan_snapshot 'v1.85.2-11-ged1a908 (ed1a908) 2026-11-30T10:00:00Z' > "$PLANOUT"
got=$(row_plan prerun-p1 "$PLANOUT")
[ "$got" = "intent rebase review test document lint push pr ci" ] ||
  fail "switching the installed build did not switch the pre-run plan: $got"
plan_snapshot '' > "$PLANOUT"
got=$(row_plan prerun-p1 "$PLANOUT")
[ -z "$got" ] || fail "an unreadable installed build still produced a plan: $got"
pass "the plan follows a binary switch, and an unknown installed build claims none"

# --- a branch catching up with main, outside a pipeline run ------------------
#
# ELN PR 144 was green, main moved, and its worker was told to merge main in and
# push; no pipeline run starts for that, so the view drew the old green PR as
# ready. `catch_up` is the collector's answer, read from bin/fm-stale-base.sh
# --records (the one owner of "is this branch behind main" and its
# acknowledgement) and from the worker's own copy, never from prose. Each state
# below is a real git fixture: an origin, a project clone, and one worktree per
# task.
fm_git_identity
CU="$TMP_ROOT/catchup"
CU_HOME="$CU/home"
mkdir -p "$CU_HOME/state"
fm_git_init_commit "$CU/project"
CU_PROJECT=$(cd "$CU/project" && pwd -P)
git -C "$CU_PROJECT" branch -M main
fm_git_add_origin "$CU_PROJECT" "$CU/origin.git"
git -C "$CU_PROJECT" fetch -q origin
cu_task() {  # <id>: a worktree on fm/<id>, one commit, pushed
  git -C "$CU_PROJECT" worktree add -q -b "fm/$1" "$CU/wt-$1" main
  git -C "$CU/wt-$1" commit -q --allow-empty -m "work on $1"
  git -C "$CU/wt-$1" push -q origin "fm/$1"
  fm_write_meta "$CU_HOME/state/$1.meta" kind=ship mode=direct-PR "project=$CU_PROJECT" \
    "worktree=$CU/wt-$1" "window=fm:$1" spawned_at=1
}
for t in cu-level cu-behind cu-acked cu-merging cu-merged cu-unpushed; do cu_task "$t"; done
# Main moves on, from somewhere else, and the clone learns of it the way
# bin/fm-fleet-sync.sh would.
git clone -q "$CU/origin.git" "$CU/elsewhere"
git -C "$CU/elsewhere" commit -q --allow-empty -m "another PR lands"
git -C "$CU/elsewhere" push -q origin HEAD:main
git -C "$CU_PROJECT" fetch -q origin
# Pushed: merged main in and pushed it.
git -C "$CU/wt-cu-level" merge -q --no-edit origin/main
git -C "$CU/wt-cu-level" push -q origin fm/cu-level
# Behind, untouched: nothing to do. Acked: firstmate has told the worker.
FM_HOME="$CU_HOME" "$ROOT/bin/fm-stale-base.sh" --ack cu-acked >/dev/null
# Merging: a merge in progress in the worker's copy.
git -C "$CU/wt-cu-merging" merge -q --no-ff --no-commit origin/main >/dev/null 2>&1
# Merged, not pushed.
git -C "$CU/wt-cu-merged" merge -q --no-edit origin/main
# Level with main, and holding commits the PR does not.
git -C "$CU/wt-cu-unpushed" merge -q --no-edit origin/main
git -C "$CU/wt-cu-unpushed" push -q origin fm/cu-unpushed
git -C "$CU/wt-cu-unpushed" commit -q --allow-empty -m "local one"
git -C "$CU/wt-cu-unpushed" commit -q --allow-empty -m "local two"
# Unreadable: the record names a copy that is not there.
fm_write_meta "$CU_HOME/state/cu-gone.meta" kind=ship mode=direct-PR "project=$CU_PROJECT" \
  "worktree=$CU/wt-cu-gone" window=fm:cu-gone spawned_at=1
jq -n --arg p "$CU_PROJECT" --arg cu "$CU" '{tasks: [
  "cu-level", "cu-behind", "cu-acked", "cu-merging", "cu-merged", "cu-unpushed", "cu-gone"
  ] | to_entries | map({id: .value, kind: "ship", mode: "direct-PR", project: $p,
    paths: {worktree: {path: ($cu + "/wt-" + .value)}},
    endpoint: {target: ("fm:" + .value), exists: true},
    pr: {url: ("https://github.com/x/y/pull/" + ((.key + 1) | tostring))}})}' > "$CU/fleet.json"
CU_BEFORE=$(cd "$CU" && find . -path ./home -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 cksum)
PATH="$FAKEBIN:$PATH" FM_HOME="$CU_HOME" FM_FAKE_BUSY=1 FM_CROWSNEST_SNAPSHOT_DB="$CU/none.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$CU/fleet.json" FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  "$SNAPSHOT" --no-ci > "$TMP_ROOT/cu-out.json" 2>"$TMP_ROOT/cu-err.txt" || fail "the catch-up snapshot failed: $(cat "$TMP_ROOT/cu-err.txt")"
CU_AFTER=$(cd "$CU" && find . -path ./home -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 cksum)
cu_state() { jq -r --arg id "$1" '.agents[] | select(.id == $id) | .catch_up | "\(.state)|\(.ahead)"' "$TMP_ROOT/cu-out.json"; }
for pair in cu-level:level\|0 cu-behind:behind\|0 cu-acked:merging\|0 cu-merging:merging\|0 \
            cu-merged:merged\|2 cu-unpushed:unpushed\|2 cu-gone:unknown\|null; do
  got=$(cu_state "${pair%%:*}")
  [ "$got" = "${pair#*:}" ] || fail "catch-up state for ${pair%%:*} is $got, want ${pair#*:}"
done
pass "each catch-up state is read from git and firstmate's own records"
reason=$(jq -r '.agents[] | select(.id == "cu-gone") | .catch_up.reason' "$TMP_ROOT/cu-out.json")
case $reason in *"is gone"*) ;; *) fail "an unreadable copy did not say why: $reason" ;; esac
[ "$CU_BEFORE" = "$CU_AFTER" ] || fail "the catch-up read wrote to a repository:
$(diff <(printf '%s\n' "$CU_BEFORE") <(printf '%s\n' "$CU_AFTER"))"
git -C "$CU/wt-cu-merging" rev-parse -q --verify MERGE_HEAD >/dev/null || fail "the read disturbed a merge in progress"
pass "an unreadable copy is unknown with its reason, and the read writes to no repository"

# A live pipeline run brings main in itself, through its own rebase step, so the
# question is not asked of it: the suite's running fixture row carries no
# catch-up record.
got=$(jq -c '.agents[] | select(.id == "eager-dispatch-e2") | .catch_up' "$OUT")
[ "$got" = null ] || fail "a live run was given a catch-up record: $got"
pass "a live pipeline run keeps its own rebase step, with no catch-up record"

# --- who each of a run's own agents is ----------------------------------------
#
# Read order, the captain's (2026-12-29): the step_agents table, written when a
# step starts; else the run's finished agent_invocations; else nothing. Either
# table may be absent from an older daemon's database.
sa_db() {  # <file> <with-step-agents 0|1> <with-invocations 0|1> <sql>
  sqlite3 "$1" <<SQL
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT, upstream_url TEXT, fork_url TEXT,
  default_branch TEXT DEFAULT 'main', created_at INTEGER);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, head_sha TEXT, base_sha TEXT,
  status TEXT, pr_url TEXT, error TEXT, awaiting_agent_since INTEGER, created_at INTEGER,
  updated_at INTEGER, worktree_dir TEXT);
INSERT INTO repos VALUES ('r1','$PROJECT','u',NULL,'main',1);
INSERT INTO runs VALUES ('RUN1','r1','fm/sa-task','h','b','completed',NULL,NULL,NULL,2000,2500,NULL);
$( [ "$2" = 1 ] && printf '%s\n' "CREATE TABLE step_agents (run_id TEXT, step_name TEXT, mode TEXT, reviewers INTEGER,
  model TEXT, effort TEXT, updated_at INTEGER, PRIMARY KEY (run_id, step_name));" )
$( [ "$3" = 1 ] && printf '%s\n' "CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT,
  round INTEGER, purpose TEXT, agent TEXT, model TEXT, started_at INTEGER);" )
$4
SQL
}
sa_read() {  # <db> -> the row's stage_agents
  jq -n --arg p "$PROJECT" '{tasks: [{id: "sa-task", kind: "ship", mode: "no-mistakes", project: $p,
    paths: {worktree: {path: "/wt/sa"}}, endpoint: {target: "fm:sa", exists: true}, pr: {url: null}}]}' \
    > "$TMP_ROOT/sa-fleet.json"
  PATH="$FAKEBIN:$PATH" FM_HOME="$LIVE_HOME" FM_FAKE_BUSY=1 FM_CROWSNEST_SNAPSHOT_DB="$1" \
    FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/sa-fleet.json" FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
    "$SNAPSHOT" --no-ci 2>/dev/null | jq -c '.agents[0].stage_agents'
}
INV="INSERT INTO agent_invocations VALUES
  ('i1','RUN1','review',1,'review-plan','claude','claude-opus-5',10),
  ('i2','RUN1','review',1,'review-assignment','claude','claude-opus-5',11),
  ('i3','RUN1','intent',1,'intent','claude','claude-sonnet-5',5);"
# 1. step_agents answers first, including for a step still running, and for a
#    council that fell back to one reviewer the record it rewrote wins over the
#    plan the finished invocations still show.
sa_db "$TMP_ROOT/sa1.sqlite" 1 1 "$INV
INSERT INTO step_agents VALUES ('RUN1','review','single',1,'claude-fable-5-1','high',20);"
got=$(sa_read "$TMP_ROOT/sa1.sqlite")
[ "$got" = '{"intent":{"model":"claude-sonnet-5","mode":"single","effort":null},"review":{"model":"claude-fable-5-1","mode":"single","effort":"high"}}' ] ||
  [ "$got" = '{"intent":{"model":"claude-sonnet-5","mode":null,"effort":null},"review":{"model":"claude-fable-5-1","mode":"single","effort":"high"}}' ] ||
  fail "step_agents did not answer first: $got"
sa_db "$TMP_ROOT/sa1b.sqlite" 1 1 "INSERT INTO step_agents VALUES ('RUN1','review','council',4,'claude-opus-5',NULL,20);"
got=$(sa_read "$TMP_ROOT/sa1b.sqlite")
[ "$got" = '{"review":{"model":"claude-opus-5","mode":"council","effort":null}}' ] ||
  fail "a council in step_agents did not read as one: $got"
pass "step_agents answers who a step's agent is first, and a council that fell back reads as one reviewer"
# 2. No step_agents table at all: the finished invocations answer.
sa_db "$TMP_ROOT/sa2.sqlite" 0 1 "$INV"
got=$(sa_read "$TMP_ROOT/sa2.sqlite")
[ "$got" = '{"intent":{"model":"claude-sonnet-5","mode":null,"effort":null},"review":{"model":"claude-opus-5","mode":"council","effort":null}}' ] ||
  fail "with no step_agents table the invocations did not answer: $got"
pass "an older database with no step_agents table falls back to the finished invocations"
# 3. Neither table: nothing is claimed.
sa_db "$TMP_ROOT/sa3.sqlite" 0 0 ""
got=$(sa_read "$TMP_ROOT/sa3.sqlite")
[ "$got" = '{}' ] || fail "with neither table the row claimed agents: $got"
pass "with no record of a run's agents nothing is claimed"

# --- the PR text the crewmate writes while Docs runs ---------------------------
#
# The captain's approved design (2026-12-29): the start and finish of the text
# come from no-mistakes' own record, its run_pr_texts table, read in the same
# statement as the rest of the run. An older daemon has no such table and a run
# with no request has no row; both are null, which the view draws as today.
PT_TABLE="CREATE TABLE run_pr_texts (run_id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, branch TEXT NOT NULL,
  described_head TEXT NOT NULL, code_digest TEXT NOT NULL, files_json TEXT NOT NULL DEFAULT '[]',
  requested_at INTEGER NOT NULL, title TEXT NOT NULL DEFAULT '', body TEXT NOT NULL DEFAULT '',
  accepted_at INTEGER NOT NULL DEFAULT 0, reused_from TEXT NOT NULL DEFAULT '');"
pt_read() {  # <db> -> the row's pr_text
  sa_read "$1" >/dev/null
  PATH="$FAKEBIN:$PATH" FM_HOME="$LIVE_HOME" FM_FAKE_BUSY=1 FM_CROWSNEST_SNAPSHOT_DB="$1" \
    FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/sa-fleet.json" FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
    "$SNAPSHOT" --no-ci 2>/dev/null | jq -c '.agents[0].pr_text'
}
sa_db "$TMP_ROOT/pt0.sqlite" 0 0 ""
[ "$(pt_read "$TMP_ROOT/pt0.sqlite")" = null ] || fail "a database with no run_pr_texts table gave a PR text record"
sa_db "$TMP_ROOT/pt1.sqlite" 0 0 "$PT_TABLE"
[ "$(pt_read "$TMP_ROOT/pt1.sqlite")" = null ] || fail "a run with no PR text request gave a record"
sa_db "$TMP_ROOT/pt2.sqlite" 0 0 "$PT_TABLE
INSERT INTO run_pr_texts (run_id, repo_id, branch, described_head, code_digest, requested_at) VALUES ('RUN1','r1','fm/sa-task','h','d',2100);"
got=$(pt_read "$TMP_ROOT/pt2.sqlite")
[ "$got" = '{"requested_at":2100,"accepted_at":null,"reused_from":null}' ] || fail "an open PR text request read wrong: $got"
sa_db "$TMP_ROOT/pt3.sqlite" 0 0 "$PT_TABLE
INSERT INTO run_pr_texts (run_id, repo_id, branch, described_head, code_digest, requested_at, accepted_at, reused_from)
  VALUES ('RUN1','r1','fm/sa-task','h','d',2100,2200,'');"
got=$(pt_read "$TMP_ROOT/pt3.sqlite")
[ "$got" = '{"requested_at":2100,"accepted_at":2200,"reused_from":null}' ] || fail "an accepted PR text read wrong: $got"
sa_db "$TMP_ROOT/pt4.sqlite" 0 0 "$PT_TABLE
INSERT INTO run_pr_texts (run_id, repo_id, branch, described_head, code_digest, requested_at, accepted_at, reused_from)
  VALUES ('RUN1','r1','fm/sa-task','h','d',2100,2101,'RUN0');"
got=$(pt_read "$TMP_ROOT/pt4.sqlite")
[ "$got" = '{"requested_at":2100,"accepted_at":2101,"reused_from":"RUN0"}' ] || fail "a reused PR text read wrong: $got"
# The rest of the run still reads beside it: the error text stays last.
sa_db "$TMP_ROOT/pt5.sqlite" 0 0 "$PT_TABLE
UPDATE runs SET error = 'a|b' WHERE id = 'RUN1';
INSERT INTO run_pr_texts (run_id, repo_id, branch, described_head, code_digest, requested_at) VALUES ('RUN1','r1','fm/sa-task','h','d',2100);"
sa_read "$TMP_ROOT/pt5.sqlite" >/dev/null
got=$(PATH="$FAKEBIN:$PATH" FM_HOME="$LIVE_HOME" FM_FAKE_BUSY=1 FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/pt5.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/sa-fleet.json" FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  "$SNAPSHOT" --no-ci 2>/dev/null | jq -r '.agents[0].run.error')
[ "$got" = 'a|b' ] || fail "the run's error text was cut by the PR text column: $got"
pass "the PR text record is read from run_pr_texts when present, and a missing table or row reads as none"

# --- a local testing skip granted after earlier runs makes them history -------
#
# The captain's rule (2026-12-29): ELN's Bureaucrat was granted a local skip
# after run #10 and kept drawing run #10, its FAIL and "daemon shutting down".
# A run created before bin/fm-authority.sh's local_skip_granted_at is history:
# the row carries no run, and its plan is the old run's own stages so the view
# draws them all skipped. A run created after the grant is drawn as normal, a
# task that never ran draws the short line, and with no readable grant time a
# run still going stays while a finished one is history.
LS="$TMP_ROOT/local-skip"
mkdir -p "$LS/home/state"
sqlite3 "$LS/db.sqlite" <<SQL
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT, upstream_url TEXT, fork_url TEXT,
  default_branch TEXT DEFAULT 'main', created_at INTEGER);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, head_sha TEXT, base_sha TEXT,
  status TEXT, pr_url TEXT, error TEXT, awaiting_agent_since INTEGER, created_at INTEGER,
  updated_at INTEGER, worktree_dir TEXT);
CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, step_order INTEGER,
  status TEXT, exit_code INTEGER, duration_ms INTEGER);
INSERT INTO repos VALUES ('r1','$PROJECT','u',NULL,'main',1);
INSERT INTO runs VALUES
  ('RUNOLD','r1','fm/ls-history','h','b','failed',NULL,'daemon shutting down',NULL,2000,2500,NULL),
  ('RUNNEW','r1','fm/ls-newer','h','b','completed',NULL,NULL,NULL,6000,6500,NULL),
  ('RUNFIN','r1','fm/ls-notime-done','h','b','completed',NULL,NULL,NULL,2000,2500,NULL),
  ('RUNLIVE','r1','fm/ls-notime-live','h','b','running',NULL,NULL,NULL,2000,2500,NULL);
INSERT INTO step_results VALUES
  ('s1','RUNOLD','intent',1,'completed',0,10),('s2','RUNOLD','rebase',2,'completed',0,10),
  ('s3','RUNOLD','review',3,'failed',1,10),('s4','RUNOLD','push',4,'pending',NULL,0),
  ('s5','RUNOLD','pr',5,'pending',NULL,0),('s6','RUNOLD','ci',6,'pending',NULL,0);
SQL
for t in ls-never:5000 ls-history:5000 ls-newer:5000 ls-notime-done: ls-notime-live:; do
  id=${t%%:*} at=${t#*:}
  fm_write_meta "$LS/home/state/$id.meta" kind=ship mode=no-mistakes "project=$PROJECT" \
    worktree=/wt/ls "window=fm:$id" spawned_at=1 local_skip=on ${at:+local_skip_granted_at=$at}
done
jq -n --arg p "$PROJECT" --arg h "$LS/home" '{tasks: ["ls-never", "ls-history", "ls-newer", "ls-notime-done", "ls-notime-live"]
  | map({id: ., kind: "ship", mode: "no-mistakes", project: $p, paths: {worktree: {path: "/wt/ls"},
         meta: {path: ($h + "/state/" + . + ".meta"), present: true}},
         endpoint: {target: ("fm:" + .), exists: true}, pr: {url: null}})}' > "$LS/fleet.json"
PATH="$FAKEBIN:$PATH" FM_HOME="$LS/home" FM_FAKE_BUSY=1 FM_CROWSNEST_SNAPSHOT_DB="$LS/db.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$LS/fleet.json" FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  "$SNAPSHOT" --no-ci > "$LS/out.json" 2>/dev/null || fail "the local-skip snapshot failed"
ls_row() { jq -r --arg id "$1" '.agents[] | select(.id == $id)
  | "\(.run.present)|\(.run_number)|\(.plan | join(" "))"' "$LS/out.json"; }
[ "$(ls_row ls-history)" = "false|null|intent rebase review push pr ci" ] ||
  fail "a run older than the local-skip grant was not history: $(ls_row ls-history)"
[ "$(ls_row ls-never)" = "false|null|" ] || fail "a local-skip task that never ran did not draw the short line: $(ls_row ls-never)"
[ "$(ls_row ls-newer)" = "true|1|" ] || fail "a run created after the grant was not drawn as a run: $(ls_row ls-newer)"
[ "$(ls_row ls-notime-done)" = "false|null|" ] || fail "with no grant time a finished run was not history: $(ls_row ls-notime-done)"
[ "$(ls_row ls-notime-live)" = "true|1|" ] || fail "with no grant time a live run was not drawn as today: $(ls_row ls-notime-live)"
pass "a local skip granted after a run makes it history, drawn as its stages skipped, and a newer or live run is drawn as a run"

# --- the captain's approved picture for a skip that follows earlier runs ------
#
# One test, end to end, built from ELN's Bureaucrat as it stood on 2026-12-29:
# ten earlier runs, the last failed at review with "daemon shutting down", a
# local testing skip granted after it, a new commit pushed by hand, and 5 of 8
# GitHub checks finished. The collector's document is drawn by the real viewer
# and every box is checked against the picture the captain approved.
BC="$TMP_ROOT/bureaucrat"
BC_ID=eln-bureaucrat-integration
mkdir -p "$BC/home/state" "$BC/bin"
git -C "$CU_PROJECT" worktree add -q -b "fm/$BC_ID" "$CU/wt-$BC_ID" origin/main
git -C "$CU/wt-$BC_ID" commit -q --allow-empty -m "work pushed by hand after the skip"
git -C "$CU/wt-$BC_ID" push -q origin "fm/$BC_ID"
BC_HEAD=$(git -C "$CU/wt-$BC_ID" rev-parse HEAD)
{
  printf '%s\n' "CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT, upstream_url TEXT, fork_url TEXT,
    default_branch TEXT DEFAULT 'main', created_at INTEGER);
  CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, head_sha TEXT, base_sha TEXT,
    status TEXT, pr_url TEXT, error TEXT, awaiting_agent_since INTEGER, created_at INTEGER,
    updated_at INTEGER, worktree_dir TEXT);
  CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, step_order INTEGER,
    status TEXT, exit_code INTEGER, duration_ms INTEGER);
  INSERT INTO repos VALUES ('r1','$CU_PROJECT','u',NULL,'main',1);"
  for n in 1 2 3 4 5 6 7 8 9; do
    printf "INSERT INTO runs VALUES ('RUN%02d','r1','fm/%s','h','b','failed',NULL,'step test failed',NULL,%d,%d,NULL);\n" \
      "$n" "$BC_ID" "$((n * 100))" "$((n * 100 + 50))"
  done
  printf "INSERT INTO runs VALUES ('RUN10','r1','fm/%s','h','b','failed',NULL,'daemon shutting down',NULL,1000,1050,NULL);\n" "$BC_ID"
  o=0
  for step in intent:completed rebase:completed lint:completed test:completed review:failed \
              screenshots:pending document:pending push:pending pr:pending ci:pending; do
    o=$((o + 1))
    printf "INSERT INTO step_results VALUES ('s%d','RUN10','%s',%d,'%s',NULL,60000);\n" "$o" "${step%%:*}" "$o" "${step#*:}"
  done
} | sqlite3 "$BC/db.sqlite"
fm_write_meta "$BC/home/state/$BC_ID.meta" kind=ship mode=no-mistakes "project=$CU_PROJECT" \
  "worktree=$CU/wt-$BC_ID" "window=fm:$BC_ID" "spawned_at=$(( $(date +%s) - 5400 ))" harness=claude model=claude-sonnet-5-5 effort=medium \
  local_skip=on local_skip_granted_at=2000 "pr=https://github.com/kirangathani/eln/pull/141"
jq -n --arg p "$CU_PROJECT" --arg h "$BC/home" --arg wt "$CU/wt-$BC_ID" --arg id "$BC_ID" '{tasks: [{
  id: $id, kind: "ship", mode: "no-mistakes", project: $p,
  paths: {worktree: {path: $wt}, meta: {path: ($h + "/state/" + $id + ".meta"), present: true}},
  endpoint: {target: ("fm:" + $id), exists: true},
  pr: {url: "https://github.com/kirangathani/eln/pull/141"}}]}' > "$BC/fleet.json"
# GitHub as `gh pr view` reports it: 5 of 8 checks finished, on the new head.
jq -n --arg head "$BC_HEAD" --arg id "$BC_ID" '{
  statusCheckRollup: ([range(5) | {__typename: "CheckRun", workflowName: "CI", name: "job \(.)",
      status: "COMPLETED", conclusion: "SUCCESS", startedAt: "2026-12-29T09:00:00Z"}]
    + [range(5; 8) | {__typename: "CheckRun", workflowName: "CI", name: "job \(.)",
      status: "IN_PROGRESS", conclusion: "", startedAt: "2026-12-29T09:00:00Z"}]),
  headRefOid: $head, headRefName: ("fm/" + $id),
  headRepository: {nameWithOwner: "kirangathani/eln"}, createdAt: "2026-12-28T09:00:00Z", state: "OPEN"}' \
  > "$BC/rollup.json"
printf '#!/usr/bin/env bash\ncat %q\n' "$BC/rollup.json" > "$BC/bin/gh"
chmod +x "$BC/bin/gh"
PATH="$BC/bin:$FAKEBIN:$PATH" FM_HOME="$BC/home" FM_FAKE_BUSY=1 FM_CROWSNEST_SNAPSHOT_DB="$BC/db.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$BC/fleet.json" FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=10000 \
  "$SNAPSHOT" > "$BC/out.json" 2>"$BC/err.txt" || fail "the Bureaucrat snapshot failed: $(cat "$BC/err.txt")"
cat > "$BC/picture.mjs" <<'JS'
const m = await import(process.argv[2]);
const snap = JSON.parse(await (await import("node:fs/promises")).readFile(process.argv[3], "utf8"));
const a = snap.agents[0];
const specs = m.rowSteps(a);
const raw = m.render(snap, { rows: 60, cols: 200, sel: -1, cell: -1 });
const plain = (l) => l.replace(/\x1b\[[0-9;]*m/g, "");
const frame = raw.map(plain);
const head = frame.findIndex((l) => l.includes(a.id));
// Each cell where this frame drew it: a wide terminal widens the boxes.
const spans = m.cellSpans(snap, 200, a);
const cell = (row, i) => (frame[head + row] ?? "").slice(spans[i][0], spans[i][0] + spans[i][1]).trim();
const paint = (i) => {
  const out = new Set();
  const line = raw[head + 2];
  let cur = "", col = 0;
  for (let k = 0; k < line.length;) {
    const mm = /^\x1b\[([0-9;]*)m/.exec(line.slice(k));
    if (mm) { cur = mm[1] === "0" ? "" : mm[1]; k += mm[0].length; continue; }
    const ch = line[k++];
    if (col >= spans[i][0] && col < spans[i][0] + spans[i][1] && ch !== " " && cur) out.add(cur);
    col++;
  }
  return [...out].sort().join(" ");
};
const NAMES = { 94: "blue", 92: "green", 97: "white", 93: "yellow", 95: "magenta", 2: "dim" };
let bad = 0;
const say = (msg) => { console.error(msg); bad++; };
const at = (k) => specs.findIndex((s) => s.key === k);
for (const k of ["intent", "rebase", "lint", "test", "review", "screenshots", "document"]) {
  const i = at(k);
  if (i < 0) { say(`${k} is not drawn`); continue; }
  if (paint(i) !== "94") say(`${k} is not blue alone: ${paint(i)}`);
  if (cell(4, i) !== "skipped") say(`${k} reads "${cell(4, i)}", want skipped`);
  for (const r of [5, 6, 7, 8]) if (cell(r, i) !== "") say(`${k} carries "${cell(r, i)}" under skipped`);
}
const pr = at("pr");
if (paint(pr) !== "92") say(`push+PR is not green: ${paint(pr)}`);
if (cell(4, pr) !== "by hand" || cell(6, pr) !== "crewmate") say(`push+PR reads "${cell(4, pr)}" / "${cell(6, pr)}"`);
const CI = specs.length, PRE = specs.length + 1;
if (cell(4, CI) !== "5/8 running") say(`GITHUB CI reads "${cell(4, CI)}"`);
// Running is the white box a live cell wears, with its band.
if (!paint(CI).split(" ").includes("97")) say(`GITHUB CI is not running: ${paint(CI)}`);
if (cell(4, PRE) === "your word") say("pre-merge asks for the word");
const h = frame[head];
for (const word of ["Run #", "run failed", "daemon shutting down"]) if (h.includes(word)) say(`the header says "${word}": ${h}`);
if (bad) process.exit(1);
// The rendered picture, for the PR description, with each box's colour named.
console.log([frame[0], ...frame.slice(head, head + 11)].map((l) => l.replace(/[ \t]+$/, "")).join("\n"));
console.log(spans.map((_, i) => `${i < specs.length ? specs[i].label : i === CI ? "GITHUB CI" : "pre-merge"}: ${paint(i).split(" ").map((c) => NAMES[c] ?? c).join("+")}`).join(", "));
JS
node "$BC/picture.mjs" "$ROOT/bin/fm-crowsnest-tui.mjs" "$BC/out.json" > "$BC/picture.txt" ||
  fail "the Bureaucrat picture is not the one the captain approved:
$(cat "$BC/picture.txt")"
[ -z "${FM_BUREAUCRAT_PICTURE:-}" ] || cp "$BC/picture.txt" "$FM_BUREAUCRAT_PICTURE"
pass "a local skip after ten runs draws the captain's approved picture: every no-mistakes stage blue and skipped, push+PR by hand, CI running, no old run"
