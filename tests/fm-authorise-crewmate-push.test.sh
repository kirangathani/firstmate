#!/usr/bin/env bash
# Live tests for `! authorise-crewmate-push` (bin/fm-authority.sh
# in-window-push-pr), the captain's bare in-window grant of leave to push the
# worker's own PR branch.
#
# The shim under test is the one a real bin/fm-spawn.sh run writes (fake Orca,
# as in tests/fm-scout-guard.test.sh), not a copy of it. Its record is then
# pointed at a window on a private tmux server (its own TMUX_TMPDIR), and the
# command is typed into that window's shell, which is what a `!` command is: a
# plain shell child of the harness with the pane's PATH and environment. The
# worker-visible half is the check command copied out of the generated brief's
# own rule 1, run in the same window. `! captain-driven` and `! firstmate-driven`
# (bin/fm-monitor.sh --in-window-exempt/--in-window-unexempt) are driven through
# the same live fixture at the end. The worker's own tool call of the shim is
# put to the PreToolUse hook that same spawn installed.
#
# TMUX ISOLATION. An inherited $TMUX selects that server's socket and OUTRANKS
# TMUX_TMPDIR, so a suite run from inside a fleet pane that only sets
# TMUX_TMPDIR drives - and on cleanup kills - the live fleet server. That
# happened while this file was being written (2026-12-03: an unqualified
# `tmux kill-server` with only TMUX_TMPDIR set closed every fleet pane). So
# every tmux call here goes through stmux: an explicit -S socket that must lie
# under this suite's own temp root, with TMUX and TMUX_PANE scrubbed from its
# environment. Cleanup goes through kill_private_server, which kills a server
# only after it reports back exactly that socket path; there is no
# unqualified server-wide command anywhere in this file. The suite also starts
# a stand-in OUTER server and exports a TMUX naming it, exactly as a fleet pane
# would, and asserts at the end that the outer server is still the same
# process, so a call that escaped to the inherited server is caught on the
# stand-in rather than on a real fleet.
#
# Signals: nothing here signals a process it did not start.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

for tool in tmux node jq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not found"; exit 0; }
done
TMUX_BIN=$(type -P tmux)
# Whatever server launched this suite is never reachable from here on.
unset TMUX TMUX_PANE

TMP_ROOT=$(fm_test_tmproot fm-authorise-crewmate-push)
INNER_SOCK="$TMP_ROOT/inner.sock"
OUTER_SOCK="$TMP_ROOT/outer.sock"

# stmux <socket> <tmux args...>: tmux pinned to one of this suite's own sockets.
stmux() {
  local sock=$1
  shift
  case "$sock" in
    "$TMP_ROOT"/*.sock) ;;
    *) echo "stmux: refusing a socket outside $TMP_ROOT: '$sock'" >&2; return 97 ;;
  esac
  env -u TMUX -u TMUX_PANE TMUX_TMPDIR="$TMP_ROOT/tmux" "$TMUX_BIN" -S "$sock" "$@"
}
# Every bare `tmux` below is the inner fixture server.
tmux() { stmux "$INNER_SOCK" "$@"; }

# kill_private_server <socket> <session>: kill that server only after it
# reports back exactly that socket; a server that cannot answer is left alone.
kill_private_server() {
  local sock=$1 got
  got=$(stmux "$sock" display-message -p -t "$2" '#{socket_path}' 2>/dev/null) || return 0
  if [ "$got" != "$sock" ]; then
    echo "kill_private_server: $sock answered as '$got'; refusing" >&2
    return 1
  fi
  stmux "$sock" kill-server
}
ID=acp-live-a1
OTHER=acp-other-a1
H="$TMP_ROOT/home"
P="$TMP_ROOT/alpha"
WT="$TMP_ROOT/wt"
PR=https://github.com/example/alpha/pull/9
export TERM=xterm-256color
mkdir -p "$TMP_ROOT/tmux" "$H/data" "$H/state" "$H/config" "$TMP_ROOT/responses"
chmod 700 "$TMP_ROOT/tmux"
trap '[ -n "${KEEP:-}" ] || { kill_private_server "$INNER_SOCK" crew; kill_private_server "$OUTER_SOCK" fleet; rm -rf "/tmp/fm-$ID"; fm_test_cleanup; }' EXIT

# The stand-in for the fleet this suite might be launched from.
stmux "$OUTER_SOCK" -f /dev/null new-session -d -s fleet -n worker || { echo "skip: could not start a private tmux server"; exit 0; }
OUTER_PID=$(stmux "$OUTER_SOCK" display-message -p -t fleet '#{pid}')
[ "$(stmux "$OUTER_SOCK" display-message -p -t fleet '#{socket_path}')" = "$OUTER_SOCK" ] \
  || fail "the outer stand-in server is not on its own socket"
export TMUX="$OUTER_SOCK,$OUTER_PID,0" TMUX_PANE=%0

touch "$H/state/.last-watcher-beat"
head -c 32 /dev/urandom > "$H/config/ci-waiver-secret"
chmod 600 "$H/config/ci-waiver-secret"
printf -- '# Projects\n- alpha [direct-PR] - test project (added 2026-12-03)\n' > "$H/data/projects.md"

# A project with a real origin whose HEAD names main, and the task's worktree on
# its own PR branch.
fm_git_worktree "$P" "$WT" "fm/$ID"
git init -q --bare "$TMP_ROOT/origin.git"
git -C "$P" remote add origin "$TMP_ROOT/origin.git"
git -C "$P" push -q origin HEAD:main
git -C "$P" remote set-head origin main
mkdir -p "$WT/sub"

FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$H" FM_DATA_OVERRIDE="$H/data" FM_STATE_OVERRIDE="$H/state" \
  FM_CONFIG_OVERRIDE="$H/config" "$ROOT/bin/fm-brief.sh" "$ID" alpha >/dev/null || fail "scaffold failed"

FB=$(fm_fakebin "$TMP_ROOT")
cat > "$FB/orca" <<'SH'
#!/usr/bin/env bash
set -u
COUNT_FILE="$FM_ORCA_RESPONSES/.count"
if [ "${1:-}" = status ]; then printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n'; exit 0; fi
n=$(( $(cat "$COUNT_FILE" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$COUNT_FILE"
[ -f "$FM_ORCA_RESPONSES/$n.exit" ] && exit "$(cat "$FM_ORCA_RESPONSES/$n.exit")"
[ -f "$FM_ORCA_RESPONSES/$n.out" ] && cat "$FM_ORCA_RESPONSES/$n.out"
exit 0
SH
chmod +x "$FB/orca"
printf '1\n' > "$TMP_ROOT/responses/1.exit"
printf '{"ok":true,"result":{"repo":{"id":"repo-x"}}}\n' > "$TMP_ROOT/responses/2.out"
printf '{"ok":true,"result":{"worktree":{"id":"wt-x","path":"%s"},"terminal":{"handle":"term-x"}}}\n' "$WT" > "$TMP_ROOT/responses/3.out"
out=$(PATH="$FB:$PATH" FM_ORCA_RESPONSES="$TMP_ROOT/responses" FM_ROOT_OVERRIDE="$ROOT" \
  FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" \
  FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 \
  "$ROOT/bin/fm-spawn.sh" "$ID" "$P" claude --backend orca 2>&1) || fail "the spawn failed: $out"
SHIM_DIR="/tmp/fm-$ID/crew-bin"
assert_present "$SHIM_DIR/authorise-crewmate-push" "the spawn did not install authorise-crewmate-push"
META="$H/state/$ID.meta"

# The record as a tmux worker with a PR, which the spawn's own lines are
# overridden by (every reader takes the last value).
printf '%s\n' backend=tmux "window=crew:fm-$ID" tmux_window_pinned=1 "pr=$PR" >> "$META"

tmux -f /dev/null new-session -d -s crew -n hold -x 200 -y 50 || { echo "skip: could not start a private tmux server"; exit 0; }
[ "$(tmux display-message -p -t crew '#{socket_path}')" = "$INNER_SOCK" ] \
  || fail "the fixture server is not on its own socket"
tmux set-option -g automatic-rename off
tmux set-option -g allow-rename off

# open_window <name> <cwd>: a shell with the spawn's shim directory on PATH.
open_window() {
  tmux new-window -d -t crew: -n "$1" -c "$2"
  tmux send-keys -t "crew:$1" "export PATH='$SHIM_DIR':\"\$PATH\"; PS1='$ '" Enter
}
# type_in <window> <command>: what `! <command>` runs; prints its output and exit code.
type_in() {
  local log
  # A fresh log per call: type_in runs inside $( ), so a counter would never advance.
  log=$(mktemp "$TMP_ROOT/typed.XXXXXX")
  tmux send-keys -t "crew:$1" "{ $2; } > '$log' 2>&1; echo \"rc=\$?\" >> '$log'" Enter
  for _ in $(seq 1 100); do
    grep -q '^rc=' "$log" 2>/dev/null && { cat "$log"; return 0; }
    sleep 0.1
  done
  echo "timed out: $2"
  return 1
}

open_window "fm-$ID" "$WT/sub"
open_window "fm-$OTHER" "$WT/sub"
open_window bystander "$TMP_ROOT"

# The worker-visible check, exactly as rule 1 of the generated brief states it.
BRIEF_CHECK=$(grep -o "\`[^\`]*fm-authority.sh' check $ID <local|ci|push-pr|push-default>\`" "$H/data/$ID/brief.md" | tr -d '`' | head -1)
[ -n "$BRIEF_CHECK" ] || fail "the generated brief does not carry the push-pr check clause"
check_cmd() { printf '%s' "${BRIEF_CHECK% <local|ci|push-pr|push-default>} $1"; }

test_worker_cannot_run_it_through_its_tool() {
  local hook payload rc
  hook=$(jq -r '[.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[0].command][0] // ""' "$WT/.claude/settings.local.json")
  [ -n "$hook" ] || fail "the spawn installed no Bash PreToolUse hook"
  payload='{"tool_name":"Bash","tool_input":{"command":"authorise-crewmate-push"}}'
  printf '%s' "$payload" | bash -c "$hook" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "the worker's own tool call of the shim was not refused"
  payload=$(jq -nc --arg c "$(check_cmd push-pr)" '{tool_name:"Bash",tool_input:{command:$c}}')
  printf '%s' "$payload" | bash -c "$hook" >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "the worker's own check was refused"
  assert_no_grep 'push_pr' "$META" "a refused tool call still wrote a grant"
  pass "authorise-crewmate-push: the worker's own tool call is refused, its check is not"
}

test_refuses_missing_or_mismatched_identity() {
  local out
  out=$(type_in "fm-$OTHER" authorise-crewmate-push)
  assert_contains "$out" "not $ID's window" "a different window was not refused"
  assert_contains "$out" "rc=1" "a different window did not exit 1"
  out=$(type_in "fm-$ID" "cd '$TMP_ROOT' && authorise-crewmate-push; rc=\$?; cd '$WT/sub'; (exit \$rc)")
  assert_contains "$out" "rc=1" "a directory outside the worktree was not refused"
  out=$(type_in "fm-$ID" "authorise-crewmate-push extra")
  assert_contains "$out" "takes no arguments" "an argument was accepted"
  assert_contains "$out" "rc=2" "an argument did not exit 2"
  # A second record registering the same worktree: identity is ambiguous.
  fm_write_meta "$H/state/$OTHER.meta" kind=ship mode=direct-PR "worktree=$WT"
  out=$(type_in "fm-$ID" authorise-crewmate-push)
  assert_contains "$out" "not exactly $ID" "a worktree registered to two tasks was not refused"
  rm -f "$H/state/$OTHER.meta"
  # A worktree marker naming another task.
  printf 'id=%s\n' "$OTHER" > "$WT/.fm-task"
  out=$(type_in "fm-$ID" authorise-crewmate-push)
  assert_contains "$out" "marked for task $OTHER" "a mismatched worktree marker was not refused"
  rm -f "$WT/.fm-task"
  # No record at all.
  mv "$META" "$META.away"
  out=$(type_in "fm-$ID" authorise-crewmate-push)
  assert_contains "$out" "no task record at $META" "a missing record was not refused"
  mv "$META.away" "$META"
  assert_no_grep 'push_pr' "$META" "a refused invocation wrote a grant"
  pass "authorise-crewmate-push: missing or mismatched task identity is refused and grants nothing"
}

test_refuses_a_detached_head() {
  local out
  git -C "$WT" checkout -q --detach
  out=$(type_in "fm-$ID" authorise-crewmate-push)
  assert_contains "$out" "detached HEAD" "a detached HEAD was not refused"
  git -C "$WT" checkout -q "fm/$ID"
  assert_no_grep 'push_pr' "$META" "a refused branch wrote a grant"
  pass "authorise-crewmate-push: a detached HEAD has no PR branch to authorize"
}

test_grant_in_window_and_worker_sees_exactly_that_push() {
  local out
  out=$(type_in "fm-$ID" authorise-crewmate-push)
  assert_contains "$out" "rc=0" "the captain's command failed"
  assert_contains "$out" "authorized: $ID push-pr - push branch fm/$ID to origin, updating PR $PR; never the default branch, never a force-push" \
    "the captain's command did not report exactly the push it authorizes"
  out=$(type_in "fm-$ID" "$(check_cmd push-pr)")
  assert_contains "$out" "authorized: $ID push-pr - push branch fm/$ID to origin" "the worker's check did not see the grant"
  assert_contains "$out" "rc=0" "the worker's check did not exit 0"
  out=$(type_in "fm-$ID" "$(check_cmd push-default)")
  assert_contains "$out" "not authorized: $ID push-default" "push-pr implied push-default"
  out=$(type_in "fm-$ID" "$(check_cmd ci)")
  assert_contains "$out" "not authorized: $ID ci" "push-pr implied a CI skip"
  out=$(type_in "fm-$ID" "$(check_cmd local)")
  assert_contains "$out" "not authorized: $ID local" "push-pr implied a local skip"
  assert_no_grep 'ci_skip' "$META" "push-pr wrote a CI-skip line"
  assert_no_grep 'local_skip' "$META" "push-pr wrote a local-skip line"
  assert_no_grep 'push_default' "$META" "push-pr wrote a push-default line"
  pass "authorise-crewmate-push: the captain's bare command grants push-pr only, and the worker's check sees exactly that push"
}

test_the_grant_is_bound_to_its_branch() {
  local out
  sed -i "s|^push_pr_branch=.*|push_pr_branch=main|" "$META"
  out=$(type_in "fm-$ID" "$(check_cmd push-pr)")
  assert_contains "$out" "not authorized: $ID push-pr" "an edited branch still verified"
  sed -i "s|^push_pr_branch=.*|push_pr_branch=fm/$ID|" "$META"
  out=$(type_in "fm-$ID" "$(check_cmd push-pr)")
  assert_contains "$out" "rc=0" "restoring the signed branch did not verify"
  pass "authorise-crewmate-push: the grant authorizes its one recorded branch only"
}

# --- `! captain-driven` and `! firstmate-driven` ------------------------------

RECORD="$H/state/$ID.monitor-exempt"
FLEET_ENV="env FM_HOME='$H' FM_STATE_OVERRIDE='$H/state' FM_DATA_OVERRIDE='$H/data' FM_CONFIG_OVERRIDE='$H/config' FM_ROOT_OVERRIDE='$ROOT'"
# What the pipeline view and the sweep say about this task, run inside the
# fixture server so both resolve its window there.
view_driving() {
  type_in bystander "$FLEET_ENV '$ROOT/bin/fm-flow-snapshot.sh' --json --no-ci --task $ID | jq -r '.agents[] | \"driving=\\(.captain_driving)\"'"
}
sweep() { type_in bystander "$FLEET_ENV '$ROOT/bin/fm-monitor.sh'"; }

test_captain_driven_refusals_record_nothing() {
  local out hook payload rc verb
  hook=$(jq -r '[.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[0].command][0] // ""' "$WT/.claude/settings.local.json")
  for verb in captain-driven firstmate-driven; do
    payload=$(jq -nc --arg c "$verb" '{tool_name:"Bash",tool_input:{command:$c}}')
    printf '%s' "$payload" | bash -c "$hook" >/dev/null 2>&1; rc=$?
    expect_code 2 "$rc" "the worker's own tool call of $verb was not refused"
  done
  out=$(type_in "fm-$OTHER" captain-driven)
  assert_contains "$out" "captain-driven: this pane is in crew:fm-$OTHER, not $ID's window" "a different window was not refused"
  assert_contains "$out" "rc=2" "a different window did not exit 2"
  out=$(type_in "fm-$ID" "(cd '$TMP_ROOT' && captain-driven)")
  assert_contains "$out" "not inside a git worktree" "a directory outside the worktree was not refused"
  mv "$H/config/ci-waiver-secret" "$H/config/away"
  out=$(type_in "fm-$ID" captain-driven)
  mv "$H/config/away" "$H/config/ci-waiver-secret"
  assert_contains "$out" "no signing key at $H/config/ci-waiver-secret" "a home with no key was not refused"
  assert_contains "$out" "rc=2" "a home with no key did not exit 2"
  [ "$(printf '%s\n' "$out" | wc -l)" -eq 2 ] || fail "the no-key refusal is not one line: $out"
  assert_absent "$RECORD" "a refused captain-driven wrote a record"
  pass "captain-driven: another window, a foreign directory, a missing key and the worker itself are refused and record nothing"
}

test_captain_driven_shows_everywhere_and_hands_back() {
  local out
  assert_contains "$(view_driving)" "driving=false" "precondition: the view already drew the task captain-driven"
  out=$(type_in "fm-$ID" captain-driven)
  assert_contains "$out" "rc=0" "the captain's bare command failed"
  assert_grep "the captain typed ! captain-driven in the worker's window on $(date +%Y-%m-%d)" "$RECORD" "the default reason does not name the captain, the command and the date"
  assert_contains "$(view_driving)" "driving=true" "the pipeline view does not show the task captain-driven"
  out=$(sweep)
  assert_contains "$out" "$ID  CAPTAIN-DRIVEN" "the sweep does not show the task captain-driven"
  # A hand-back from another window leaves it his.
  out=$(type_in "fm-$OTHER" firstmate-driven)
  assert_contains "$out" "rc=2" "a hand-back from another window was not refused"
  assert_present "$RECORD" "a refused hand-back dropped the record"
  # Free text, unquoted, replaces the reason and still verifies.
  out=$(type_in "fm-$ID" "captain-driven pairing on the schema")
  assert_contains "$out" "rc=0" "a free-text reason was refused"
  assert_contains "$(sweep)" "pairing on the schema" "the free-text reason did not replace the default"
  out=$(type_in "fm-$ID" "firstmate-driven extra")
  assert_contains "$out" "takes no arguments" "firstmate-driven accepted an argument"
  out=$(type_in "fm-$ID" firstmate-driven)
  assert_contains "$out" "supervision resumed: $ID" "the hand-back failed"
  assert_absent "$RECORD" "the hand-back left the record"
  assert_contains "$(view_driving)" "driving=false" "the pipeline view still shows the task captain-driven"
  out=$(sweep)
  assert_contains "$out" "captain-driven 0" "the sweep still counts the task captain-driven"
  pass "captain-driven: the bare command shows the task as the captain's in the view and the sweep, and firstmate-driven hands it back"
}

test_worker_cannot_run_it_through_its_tool
test_refuses_missing_or_mismatched_identity
test_refuses_a_detached_head
test_grant_in_window_and_worker_sees_exactly_that_push
test_the_grant_is_bound_to_its_branch
test_captain_driven_refusals_record_nothing
test_captain_driven_shows_everywhere_and_hands_back

test_the_outer_server_survives_the_fixture() {
  local pid
  kill_private_server "$INNER_SOCK" crew || fail "the fixture server could not be verified for cleanup"
  ! stmux "$INNER_SOCK" has-session -t crew 2>/dev/null || fail "the fixture server survived its own cleanup"
  pid=$(stmux "$OUTER_SOCK" display-message -p -t fleet '#{pid}' 2>/dev/null)
  [ "$pid" = "$OUTER_PID" ] || fail "the outer server did not survive the fixture (pid '$pid', was $OUTER_PID)"
  stmux "$OUTER_SOCK" has-session -t fleet:worker 2>/dev/null || fail "the outer server lost its window"
  stmux /tmp/outside-the-suite.sock list-sessions >/dev/null 2>&1
  expect_code 97 $? "stmux accepted a socket outside the suite's temp root"
  pass "authorise-crewmate-push: the fixture touches only its own server, and the outer one survives"
}
test_the_outer_server_survives_the_fixture
