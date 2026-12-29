#!/usr/bin/env bash
# Live tests for `! crewmate-teardown` (bin/fm-crewmate-teardown.sh) and
# `! crewmate-rename` (bin/fm-crewmate-rename.sh).
#
# Everything runs on a private tmux server (its own TMUX_TMPDIR) against a
# disposable firstmate home, with the REAL crowsnest (bin/fm-crowsnest.sh driving
# bin/fm-crowsnest-tui.mjs), the real bin/fm-teardown.sh and a fake treehouse/gh.
# The path under test is the captain's own: the view opens a worker, the
# captain types the command in the worker's window, and the same terminal must
# end up back on the view - by the switch route (a terminal already in tmux)
# and by the attach route (a plain terminal the view attached).
#
# Signals: nothing here signals a process it did not start. The tmux server is
# this suite's own socket directory, and the only pids killed are the `script`
# terminals this file launched, by their recorded pid.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

for tool in tmux script node setsid; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not found"; exit 0; }
done

TMP_ROOT=$(fm_test_tmproot fm-crewmate-teardown)
H="$TMP_ROOT/home"
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$H/state" "$H/data" "$H/config" "$FAKEBIN"
touch "$H/state/.last-watcher-beat"

export TMUX_TMPDIR="$TMP_ROOT/tmux"
# tmux refuses to attach a client on an unset or dumb TERM ("terminal does not
# support clear"), which is what a CI runner has: every attach below would exit
# at once. Pinned for the whole suite so the view, its attach and every test
# terminal get a real one (same cause as tests/fm-worker-wake.test.sh's).
export TERM=xterm-256color
mkdir -p "$TMUX_TMPDIR"
SCRIPT_PIDS=()
HOLD_FDS=()
cleanup_live() {
  local pid
  for pid in "${SCRIPT_PIDS[@]+"${SCRIPT_PIDS[@]}"}"; do kill "$pid" 2>/dev/null || true; done
  tmux kill-server 2>/dev/null || true
}
trap '[ -n "${KEEP:-}" ] || { cleanup_live; fm_test_cleanup; }' EXIT

cat >"$FAKEBIN/treehouse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_TREEHOUSE_LOG"
exit 0
SH
cat >"$FAKEBIN/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []"; exit 0 ;;
  "pr view") echo "error: pull request not found" >&2; exit 1 ;;
esac
exit 0
SH
cp "$FAKEBIN/gh-axi" "$FAKEBIN/gh"
chmod +x "$FAKEBIN"/*
export FAKE_TREEHOUSE_LOG="$TMP_ROOT/treehouse.log"
export PATH="$FAKEBIN:$PATH"

git init -q --bare "$TMP_ROOT/origin.git"
git -C "$TMP_ROOT/origin.git" symbolic-ref HEAD refs/heads/main
git clone -q "$TMP_ROOT/origin.git" "$TMP_ROOT/project" 2>/dev/null
git -C "$TMP_ROOT/project" commit -q --allow-empty -m base
git -C "$TMP_ROOT/project" push -q origin main
git -C "$TMP_ROOT/project" remote set-head origin main

tmux -f /dev/null new-session -d -s crew -n hold -x 160 -y 40 || { echo "skip: could not start a private tmux server"; exit 0; }
tmux set-option -g automatic-rename off
tmux set-option -g allow-rename off
tmux new-session -d -s view -n viewer -x 160 -y 40
tmux new-session -d -s other -n bystander -x 160 -y 40

# One task: a pushed (so landed) branch in its own worktree with a
# subdirectory, a window named fm-<id> whose shell has the task's shim on PATH,
# and the record bin/fm-spawn.sh would have written.
make_task() {  # <id>
  local id=$1 wt="$TMP_ROOT/wt-$1" shimdir="$TMP_ROOT/shim-$1"
  git -C "$TMP_ROOT/project" worktree add -q -b "fm/$id" "$wt" main
  git -C "$wt" commit -q --allow-empty -m "work for $id"
  git -C "$wt" push -q origin "fm/$id"
  printf 'id=%s\n' "$id" >"$wt/.fm-task"
  printf '.fm-task\n' >>"$(git -C "$wt" rev-parse --git-common-dir)/info/exclude"
  mkdir -p "$wt/sub/deeper" "$shimdir"
  # The same shim bin/fm-spawn.sh installs, with this home baked in.
  cat >"$shimdir/crewmate-teardown" <<EOF
#!/usr/bin/env bash
[ \$# -eq 0 ] || { echo "crewmate-teardown takes no arguments" >&2; exit 2; }
exec env FM_HOME='$H' FM_STATE_OVERRIDE='$H/state' FM_DATA_OVERRIDE='$H/data' FM_CONFIG_OVERRIDE='$H/config' '$ROOT/bin/fm-crewmate-teardown.sh' '$id'
EOF
  chmod 755 "$shimdir/crewmate-teardown"
  tmux new-window -d -t crew: -n "fm-$id" -c "$wt/sub/deeper"
  tmux send-keys -t "crew:fm-$id" "export PATH='$shimdir:$FAKEBIN':\"\$PATH\" FM_GATE_REFUSE_BYPASS=1 FAKE_TREEHOUSE_LOG='$FAKE_TREEHOUSE_LOG'" Enter
  {
    echo "window=crew:fm-$id"
    echo "worktree=$wt"
    echo "project=$TMP_ROOT/project"
    echo "harness=claude"
    echo "kind=ship"
    echo "mode=direct-PR"
    echo "yolo=off"
    echo "tasktmp="
    echo "spawned_at=$(date +%s)"
    echo "tmux_window_pinned=1"
  } >"$H/state/$id.meta"
}

pane_of() { tmux list-panes -t "$1" -F '#{pane_id}' 2>/dev/null | head -1; }
client_pane() { tmux list-clients -F '#{client_tty} #{pane_id}' | awk -v t="$1" '$1 == t { print $2 }'; }
wait_for() {  # <secs> <command...>
  local secs=$1 i=0
  shift
  while [ "$i" -lt $((secs * 5)) ]; do
    "$@" && return 0
    sleep 0.2
    i=$((i + 1))
  done
  return 1
}
pane_says() { tmux capture-pane -p -J -S -200 -t "$1" 2>/dev/null | grep -qF -- "$2"; }
clients_more_than() { [ "$(tmux list-clients | wc -l)" -gt "$1" ]; }
client_on() { [ "$(client_pane "$1")" = "$2" ]; }
some_client_on() { tmux list-clients -F '#{pane_id}' | grep -qxF -- "$1"; }
file_gone() { [ ! -e "$1" ]; }
window_gone() { ! tmux list-panes -t "$1" >/dev/null 2>&1; }

# A terminal attached to <session>, on its own pty. Sets ATTACHED_TTY.
attach_terminal() {  # <session> <log>
  local before after hold
  before=$(tmux list-clients -F '#{client_tty}' | sort)
  # A held-open stdin: on /dev/null, script(1) exits at EOF and takes the
  # client with it.
  mkfifo "$2.in"
  script -qfc "tmux attach-session -t $1" "$2" <"$2.in" >/dev/null 2>&1 &
  SCRIPT_PIDS+=("$!")
  exec {hold}>"$2.in"
  HOLD_FDS+=("$hold")
  wait_for 10 clients_more_than "$(printf '%s\n' "$before" | grep -c .)" || return 1
  after=$(tmux list-clients -F '#{client_tty}' | sort)
  ATTACHED_TTY=$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | head -1)
  [ -n "$ATTACHED_TTY" ]
}

for id in t1 t2 t3; do make_task "$id"; done
T1=$(pane_of crew:fm-t1)
T2=$(pane_of crew:fm-t2)
T3=$(pane_of crew:fm-t3)
VIEW=$(pane_of view:viewer)

# The crowsnest, real, in its own tmux window, scoped to t1.
tmux send-keys -t view:viewer "export PATH='$FAKEBIN':\"\$PATH\" FM_HOME='$H'; '$ROOT/bin/fm-crowsnest.sh' --no-ci --task t1" Enter
attach_terminal view "$TMP_ROOT/viewer-client.log" || fail "could not attach a terminal to the view"
viewer_tty=$ATTACHED_TTY
attach_terminal other "$TMP_ROOT/bystander-client.log" || fail "could not attach a bystander terminal"
bystander_tty=$ATTACHED_TTY
wait_for 20 pane_says view:viewer t1 || fail "the crowsnest never drew task t1"
pass "the real pipeline view is up on a private tmux server"

# --- identity guards, before anything can run ---------------------------------

out=$(cd "$TMP_ROOT/wt-t1/sub" && TMUX="$(tmux display -p '#{socket_path}'),0,0" TMUX_PANE="$T2" \
  FM_HOME="$H" "$ROOT/bin/fm-crewmate-teardown.sh" t1 2>&1); rc=$?
expect_code 1 "$rc" "a shim run from another worker's pane must refuse"
assert_contains "$out" "not t1's window" "the refusal does not name the wrong window: $out"
pass "a shim inherited by another worker's pane refuses"

out=$(cd "$TMP_ROOT/wt-t2/sub" && TMUX="$(tmux display -p '#{socket_path}'),0,0" TMUX_PANE="$T1" \
  FM_HOME="$H" "$ROOT/bin/fm-crewmate-teardown.sh" t1 2>&1); rc=$?
expect_code 1 "$rc" "a directory in another worktree must refuse"
assert_contains "$out" "not t1's worktree" "the refusal does not name the worktree: $out"
pass "a directory outside the task's own worktree refuses"

printf 'id=someone-else\n' >"$TMP_ROOT/wt-t1/.fm-task"
out=$(cd "$TMP_ROOT/wt-t1/sub" && TMUX="$(tmux display -p '#{socket_path}'),0,0" TMUX_PANE="$T1" \
  FM_HOME="$H" "$ROOT/bin/fm-crewmate-teardown.sh" t1 2>&1); rc=$?
expect_code 1 "$rc" "a worktree marked for another task must refuse"
assert_contains "$out" "marked for task someone-else" "the refusal does not name the holder: $out"
printf 'id=t1\n' >"$TMP_ROOT/wt-t1/.fm-task"
pass "a re-leased worktree marked for another task refuses"

out=$(cd "$TMP_ROOT/wt-t1/sub" && TMUX_PANE="$T1" FM_HOME="$H" "$ROOT/bin/fm-crewmate-teardown.sh" t1 extra 2>&1); rc=$?
expect_code 2 "$rc" "extra arguments must be a usage error"
pass "the command takes no arguments"
[ -z "$(cat "$FAKE_TREEHOUSE_LOG" 2>/dev/null)" ] || fail "a refused identity check reached treehouse"
pass "no identity refusal touched the worktree"

# --- `! crewmate-rename`, before the renamed worker is opened and torn down ----
#
# The view, its attach and the guarded teardown below all run against a worker
# that has been renamed here, so they prove a rename leaves every target alone.

SOCK_ENV="$(tmux display -p '#{socket_path}'),0,0"
rename_as() {  # <task> <pane> <name> - the shim's call, from the task's subdirectory
  (cd "$TMP_ROOT/wt-$1/sub/deeper" && TMUX="$SOCK_ENV" TMUX_PANE="$2" FM_HOME="$H" \
    "$ROOT/bin/fm-crewmate-rename.sh" "$1" "$3")
}
shown_name() {  # <task> -> the name the crowsnest draws
  FM_HOME="$H" "$ROOT/bin/fm-crowsnest-snapshot.sh" --json --no-ci --task "$1" 2>/dev/null \
    | jq -r --arg id "$1" '.agents[] | select(.id == $id) | (.name // .id)'
}

tmux set-option -gw window-status-format '#I:#W#F'
start_ns=$(date +%s%N)
out=$(rename_as t1 "$T1" alpha 2>&1); rc=$?
elapsed_ms=$(( ($(date +%s%N) - start_ns) / 1000000 ))
printf 'crewmate-rename took %s ms\n' "$elapsed_ms"
expect_code 0 "$rc" "a valid rename from a subdirectory must succeed: $out"
assert_contains "$out" "renamed t1 to alpha" "the rename did not say what it did"
[ "$(shown_name t1)" = alpha ] || fail "the crowsnest does not draw the new name: $(shown_name t1)"
[ "$(tmux show-options -wv -t crew:fm-t1 window-status-format)" = '#I:alpha#F' ] \
  || fail "the worker window's tab does not show the new name"
[ "$(tmux display -p -t "$T1" '#{window_name}')" = fm-t1 ] || fail "a rename changed the window's real name"
grep -qx 'window=crew:fm-t1' "$H/state/t1.meta" || fail "a rename changed the recorded window"
[ "$(git -C "$TMP_ROOT/wt-t1" rev-parse --abbrev-ref HEAD)" = fm/t1 ] || fail "a rename changed the branch"
pass "a rename from a subdirectory changes the view's and the window's name and leaves window, record and branch alone"

tmux send-keys -t "$VIEW" r
wait_for 15 pane_says view:viewer alpha || fail "the running view never drew the new name"
pass "the running pipeline view draws the new name"

out=$(rename_as t1 "$T1" alpha 2>&1); rc=$?
expect_code 1 "$rc" "renaming to the current name must refuse"
assert_contains "$out" "already named alpha" "the refusal does not name the current name: $out"
out=$(rename_as t2 "$T2" alpha 2>&1); rc=$?
expect_code 1 "$rc" "another worker's display name must refuse"
assert_contains "$out" "task t1" "the refusal does not name the holder: $out"
out=$(rename_as t2 "$T2" t3 2>&1); rc=$?
expect_code 1 "$rc" "another worker's id must refuse"
out=$(rename_as t2 "$T2" '-bad name' 2>&1); rc=$?
expect_code 2 "$rc" "an invalid name must be a usage error"
[ "$(shown_name t2)" = t2 ] || fail "a refused rename changed the name"
pass "a duplicate, another worker's id or name, and an invalid name each refuse and keep the old name"

out=$(rename_as t1 "$T1" bravo 2>&1) || fail "a second rename failed: $out"
[ "$(shown_name t1)" = bravo ] || fail "the second rename did not take"
out=$(rename_as t2 "$T2" alpha 2>&1) || fail "the first name was not released by the second rename: $out"
out=$(rename_as t2 "$T2" t2 2>&1) || fail "renaming back to its own id must work: $out"
[ ! -e "$H/state/.crew-names/alpha" ] || fail "renaming back to the id left the old claim held"
pass "a second rename works, releases the old name, and a worker can go back to its own id"

# Concurrent claims: two workers ask for the same name at the same moment, over
# several rounds. Exactly one wins each time and the loser keeps its name.
round=0
while [ "$round" -lt 8 ]; do
  name="race-$round"
  rename_as t2 "$T2" "$name" >/dev/null 2>&1 & p2=$!
  rename_as t3 "$T3" "$name" >/dev/null 2>&1 & p3=$!
  wait "$p2"; r2=$?
  wait "$p3"; r3=$?
  winners=0
  [ "$r2" -ne 0 ] || winners=$((winners + 1))
  [ "$r3" -ne 0 ] || winners=$((winners + 1))
  [ "$winners" = 1 ] || fail "round $round: $winners workers won the same name"
  holders=0
  [ "$(shown_name t2)" != "$name" ] || holders=$((holders + 1))
  [ "$(shown_name t3)" != "$name" ] || holders=$((holders + 1))
  [ "$holders" = 1 ] || fail "round $round: $holders workers ended up named $name"
  round=$((round + 1))
done
pass "concurrent claims of one name have exactly one winner, and the loser keeps its name"

# --- switch route: view -> worker -> refused teardown stays put ----------------

tmux send-keys -t "$VIEW" Enter
wait_for 10 client_on "$viewer_tty" "$T1" \
  || fail "enter in the view did not put the terminal on t1 (on $(client_pane "$viewer_tty"))"
pass "enter in the view switches the terminal onto the worker"

echo dirty >"$TMP_ROOT/wt-t1/sub/uncommitted.txt"
tmux send-keys -t "$T1" "crewmate-teardown" Enter
wait_for 60 pane_says "$T1" "did not complete" || fail "a refused teardown never reported in the window"
pane_says "$T1" "REFUSED: worktree" || fail "the refusal reason did not reach the window"
tmux list-panes -t crew:fm-t1 >/dev/null 2>&1 || fail "a refused teardown closed the worker window"
[ "$(client_pane "$viewer_tty")" = "$T1" ] || fail "a refused teardown moved the captain off the worker"
[ -f "$H/state/t1.meta" ] || fail "a refused teardown removed the task record"
pass "a refused teardown keeps the worker, the record and the captain's view, and says why"
rm -f "$TMP_ROOT/wt-t1/sub/uncommitted.txt"

# --- switch route: guarded teardown succeeds, terminal returns to the view ----

# The record is moved to the name a view from before the crowsnest rename
# wrote it under, so this teardown proves such a terminal still comes back.
rec_key=$(printf '%s' "$viewer_tty" | tr -c 'A-Za-z0-9' '_')
rec=$(tmux show-option -sqv "@fm_crowsnest_return_$rec_key")
[ -n "$rec" ] || fail "the view left no record of where to return the terminal"
tmux set-option -sq "@fm_flow_return_$rec_key" "$rec"
tmux set-option -squ "@fm_crowsnest_return_$rec_key"

tmux send-keys -t "$T1" "clear; crewmate-teardown" Enter
wait_for 60 window_gone crew:fm-t1 || fail "a clean teardown never closed the worker window"
[ "$(client_pane "$viewer_tty")" = "$VIEW" ] || fail "the terminal is on $(client_pane "$viewer_tty"), not back on the view $VIEW"
pass "after the teardown the same terminal is back on the pipeline view"
[ -z "$(tmux show-option -sqv "@fm_flow_return_$rec_key")" ] || fail "the old-named record was left behind"
pass "a terminal recorded under the name from before the crowsnest rename still comes back, and the record is cleared"
wait_for 30 file_gone "$H/state/t1.meta" || fail "teardown did not finish after the window closed"
grep -q "return --force $TMP_ROOT/wt-t1" "$FAKE_TREEHOUSE_LOG" || fail "teardown never returned the worktree: $(cat "$FAKE_TREEHOUSE_LOG")"
pass "teardown finished outside the closed window and returned the worktree"
[ ! -e "$H/state/.crew-names/bravo" ] || fail "teardown left the renamed worker's name claimed"
pass "teardown of a renamed worker releases its name"
[ "$(client_pane "$bystander_tty")" = "$(pane_of other:bystander)" ] || fail "the bystander terminal was moved"
tmux list-panes -t crew:fm-t2 >/dev/null 2>&1 || fail "another worker's window was closed"
[ -f "$H/state/t2.meta" ] || fail "another worker's record was removed"
pass "other terminals and other workers are untouched"

# --- attach route: a plain terminal running the view --------------------------

# The worker opened by this route has been renamed, so the attach and the
# teardown below run against a renamed worker by its unchanged id.
rename_as t3 "$T3" charlie >/dev/null || fail "could not rename t3 before the attach route"

fifo="$TMP_ROOT/attach-keys"
mkfifo "$fifo"
attach_log="$TMP_ROOT/attach-view.log"
script -qfc "env -u TMUX -u TMUX_PANE PATH='$PATH' FM_HOME='$H' '$ROOT/bin/fm-crowsnest.sh' --no-ci --task t3" "$attach_log" <"$fifo" >/dev/null 2>&1 &
SCRIPT_PIDS+=("$!")
exec 9>"$fifo"
wait_for 20 grep -qF t3 "$attach_log" || fail "the plain-terminal view never drew t3"
before=$(tmux list-clients -F '#{client_tty}' | sort)
printf '\r' >&9
wait_for 10 some_client_on "$T3" || fail "enter in a plain-terminal view did not attach it to t3"
attached_tty=$(comm -13 <(printf '%s\n' "$before") <(tmux list-clients -F '#{client_tty}' | sort) | head -1)
[ -n "$attached_tty" ] || fail "could not identify the attached terminal"
pass "enter in a plain-terminal view attaches it to the worker"

tmux send-keys -t "$T3" "crewmate-teardown" Enter
wait_for 60 window_gone crew:fm-t3 || fail "the attach-route teardown never closed the worker window"
wait_for 10 grep -qF "back from crew:fm-t3" "$attach_log" || fail "the plain terminal never came back to the view"
tmux list-clients -F '#{client_tty}' | grep -qxF "$attached_tty" && fail "the attached terminal was left attached"
pass "after the teardown the attached terminal is detached back to its pipeline view"
exec 9>&-

[ "$(client_pane "$viewer_tty")" = "$VIEW" ] || fail "the first view terminal moved during the second teardown"
[ "$(client_pane "$bystander_tty")" = "$(pane_of other:bystander)" ] || fail "the bystander terminal moved during the second teardown"
tmux list-panes -t crew:fm-t2 >/dev/null 2>&1 || fail "the untouched worker did not survive"
pass "the second teardown left every other terminal and worker alone"
