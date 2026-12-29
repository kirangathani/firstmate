#!/usr/bin/env bash
# tests/fm-teardown-shells.test.sh - end-to-end tests that bin/fm-teardown.sh
# closes a worker's shells and processes, whether or not the worktree return
# succeeds, and touches nothing it cannot prove is the task's.
#
# THE INCIDENT THESE REPLAY (PR #151 teardown, 2026-12-02): teardown ran
# `treehouse return` while the task's window was still open. That killed the
# worktree subshell, the pane's own `treehouse get` - whose cwd is the project,
# so the return does not kill it - woke and returned the same worktree
# concurrently, and its sweep killed teardown's own git command. Teardown's
# return failed, teardown stopped before closing the window, and the outer shell
# stayed open at the project prompt while the slot read available. Reproduced
# with the real treehouse v2.0.0 in a private pool before the fix (2 of 4 runs
# failed, and every successful run still left a detached job running).
#
# The fake treehouse below models exactly that measured mechanism: `get` opens
# an interactive subshell in the worktree and, when the subshell exits, returns
# the worktree itself, terminating whatever works in it; `return` terminates
# what works in the worktree, holds a checkout window, and fails with the
# incident's empty git error if a `get` return overlapped it. Both die on SIGHUP
# without returning anything, as the real binary was measured to.
#
# Isolation: every tmux call goes to a private server (`tmux -L`) through a shim
# first on PATH, as tests/fm-worker-wake.test.sh does, so the live fleet's
# windows are never read or touched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
[ -r /proc/self/environ ] || { echo "skip: no /proc to attribute processes with"; exit 0; }

REAL_TMUX=$(command -v tmux)
SOCKET="fm-teardown-shells-$$"
TMP_ROOT=$(fm_test_tmproot fm-teardown-shells)
# fm_test_tmproot's own trap fires in the command substitution and removes the
# root before it is seen, and the registration goes with that subshell, so
# recreate and register it here (as tests/fm-latency.test.sh does).
mkdir -p "$TMP_ROOT"
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT")
# Every process this suite starts inherits this marker, through the private tmux
# server's environment as much as through teardown's own, and the fake treehouse
# below signals nothing that lacks it.
export FM_TEARDOWN_SHELLS_FIXTURE="$TMP_ROOT"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
FLOW="$ROOT/bin/fm-crowsnest-snapshot.sh"
TRACKED="$TMP_ROOT/tracked-pids"
: > "$TRACKED"
# Each case's per-task temp root, named as bin/fm-spawn.sh names it.
for _id in ok1 bad1 keep1 gone1 old1; do FM_TEST_CLEANUP_DIRS+=("/tmp/fm-$_id"); done

start_ticks() {  # <pid>
  local line=''
  IFS= read -r line 2>/dev/null < "/proc/$1/stat" || return 1
  line=${line##*) }
  # shellcheck disable=SC2086 # field split is the point
  set -- $line
  [ "$#" -ge 20 ] && printf '%s' "${20}"
}

# Kills only a tracked pid that still holds the start time it was recorded
# with, so a pid the kernel recycled to an unrelated process is never touched.
cleanup_all() {
  local p t
  while read -r p t; do
    case "$p" in ''|*[!0-9]*) continue ;; esac
    [ "$p" -gt 1 ] && [ -n "$t" ] || continue
    [ "$(start_ticks "$p")" = "$t" ] && kill -KILL "$p" 2>/dev/null
  done < "$TRACKED"
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  "$REAL_TMUX" -L "$SOCKET-decoy" kill-server >/dev/null 2>&1 || true
  fm_test_cleanup
}
trap cleanup_all EXIT

SHIM="$TMP_ROOT/shim"
mkdir -p "$SHIM" "$TMP_ROOT/userhome"
cat > "$SHIM/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
# The fake terminates processes by cwd, so it must never run without a worktree
# it can prove is one of this suite's own: an empty path turns "$wt"/* into /*,
# which is every process the user owns. An earlier draft had exactly that
# defect: teardown ran it with FAKE_TH_DIR unset, and the operator's live tmux
# server exited during that run (2026-12-02). It refuses (exit 97) unless the
# path is a directory under this run's own temp root, and even then signals only
# a process carrying this run's FM_TEARDOWN_SHELLS_FIXTURE marker, so a slip in
# those checks still cannot reach a process this suite did not start.
# test_the_fake_treehouse_signals_only_this_suites_processes proves both.
cat > "$SHIM/treehouse" <<SH
#!/usr/bin/env bash
fixture_root=$(printf '%q' "$TMP_ROOT")
SH
cat >> "$SHIM/treehouse" <<'SH'
# Fake treehouse: see the file header. FAKE_TH_DIR holds wt, log, fail-return.
refuse() { echo "fake treehouse: refusing: $1" >&2; exit 97; }
dir=${FAKE_TH_DIR:-}
[ -n "$dir" ] || refuse "FAKE_TH_DIR is unset"
case "$dir" in "$fixture_root"/th-*) ;; *) refuse "FAKE_TH_DIR $dir is not this suite's" ;; esac
wt=$(cat "$dir/wt" 2>/dev/null) || refuse "no worktree recorded in $dir"
case "$wt" in "$fixture_root"/wt-?*) ;; *) refuse "worktree '$wt' is not this suite's" ;; esac
[ -d "$wt" ] || refuse "worktree $wt does not exist"
log=$dir/log
terminate_in_worktree() {
  local p cwd
  for p in /proc/[0-9]*; do
    p=${p#/proc/}
    [ "$p" != "$$" ] || continue
    cwd=$(readlink "/proc/$p/cwd" 2>/dev/null) || continue
    case "$cwd" in "$wt"|"$wt"/*) ;; *) continue ;; esac
    grep -qzxF -- "FM_TEARDOWN_SHELLS_FIXTURE=$fixture_root" "/proc/$p/environ" 2>/dev/null || continue
    kill -TERM "$p" 2>/dev/null
  done
}
case "${1:-}" in
  get)
    ( cd "$wt" && exec bash --norc --noprofile -i )
    echo get-return >> "$log"
    terminate_in_worktree
    sleep 1
    echo "Worktree returned to pool."
    ;;
  return)
    if [ -f "$dir/fail-return" ]; then
      echo "failed to return worktree: injected failure" >&2
      exit 1
    fi
    echo return-begin >> "$log"
    if tmux list-panes -t "$(cat "$dir/window")" >/dev/null 2>&1; then
      echo window-open-at-return >> "$log"
    fi
    terminate_in_worktree
    sleep 1
    if sed -n '/^return-begin$/,$p' "$log" | grep -qx get-return; then
      echo "failed to return worktree: git reset --hard refs/remotes/origin/main: " >&2
      exit 1
    fi
    echo return-end >> "$log"
    echo "Worktree returned to pool."
    ;;
  *) exit 0 ;;
esac
SH
# The fake agent: a background job, a job that ignores SIGHUP, and a job
# detached into its own session from the task's temp root, then a busy
# foreground loop. Each records its pid so the test can prove it gone.
cat > "$SHIM/claude" <<'SH'
#!/usr/bin/env bash
pids=${FAKE_TH_DIR:?}/agent-pids
echo $$ >> "$pids"
sleep 3600 & echo $! >> "$pids"
nohup sleep 3601 >/dev/null 2>&1 & echo $! >> "$pids"
( cd "${GOTMPDIR%/gotmp}" && setsid sh -c 'echo $$ >> "$1"; exec sleep 3602' sh "$pids" >/dev/null 2>&1 & )
while :; do sleep 3610; done
SH
cat > "$SHIM/gh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
cp "$SHIM/gh" "$SHIM/gh-axi"
chmod +x "$SHIM"/*
# A signal the fake sends under this recorder is written down, never delivered:
# its BASH_ENV disables the kill builtin and puts a recording kill first on PATH.
RECORDER="$TMP_ROOT/recorder"
mkdir -p "$RECORDER/bin"
cat > "$RECORDER/bin/kill" <<SH
#!/bin/sh
echo "\$*" >> "$RECORDER/signals"
SH
chmod +x "$RECORDER/bin/kill"
# shellcheck disable=SC2016 # $PATH is expanded when the fake's bash sources this
printf 'enable -n kill\nPATH=%s:$PATH\n' "$RECORDER/bin" > "$RECORDER/env"
export PATH="$SHIM:$PATH"

"$REAL_TMUX" -L "$SOCKET" new-session -d -s firstmate -x 200 -y 50

# One fleet home and one project clone with an origin, shared by every case.
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config"
touch "$HOME_DIR/state/.last-watcher-beat"
git init -q --bare "$TMP_ROOT/origin.git"
git -C "$TMP_ROOT/origin.git" symbolic-ref HEAD refs/heads/main
git clone -q "$TMP_ROOT/origin.git" "$TMP_ROOT/seed" 2>/dev/null
git -C "$TMP_ROOT/seed" commit -q --allow-empty -m base
git -C "$TMP_ROOT/seed" push -q origin main
PROJ="$TMP_ROOT/project"
git clone -q "$TMP_ROOT/origin.git" "$PROJ"
git -C "$PROJ" remote set-head origin main 2>/dev/null || true

track() {  # <pid>...
  local p t
  for p in "$@"; do
    t=$(start_ticks "$p") || continue
    printf '%s %s\n' "$p" "$t" >> "$TRACKED"
  done
}

# Every pid in <file> plus the pane trees of <window>, one per line.
window_tree_pids() {  # <window>
  local roots
  roots=$(tmux list-panes -t "$1" -F '#{pane_pid}' 2>/dev/null) || return 0
  ps -eo pid=,ppid= | awk -v roots="$roots" '
    { kids[$2 + 0] = kids[$2 + 0] " " $1 + 0 }
    END {
      n = split(roots, q, "\n")
      for (i = 1; i <= n; i++) {
        print q[i]
        m = split(kids[q[i] + 0], c, " ")
        for (j = 1; j <= m; j++) q[++n] = c[j]
      }
    }'
}

alive_among() {  # <pid-list>
  local p out=
  for p in $1; do
    [ -d "/proc/$p" ] || continue
    case "$(awk '{ print $3 }' "/proc/$p/stat" 2>/dev/null)" in Z|X|'') continue ;; esac
    out="$out $p"
  done
  printf '%s' "$out"
}

count_words() {  # <list>
  # shellcheck disable=SC2086 # counting the words is the point
  set -- $1
  printf '%s' "$#"
}

wait_for_file_lines() {  # <file> <count>
  local _
  for _ in $(seq 1 100); do
    [ "$(wc -l < "$1" 2>/dev/null || echo 0)" -ge "$2" ] && return 0
    sleep 0.1
  done
  return 1
}

# Launch a worker the way bin/fm-spawn.sh does on tmux: a pinned window in the
# project, `treehouse get`, the GOTMPDIR export, then the agent. Optionally
# split a second pane running its own job. Prints the task's fake-treehouse dir.
start_worker() {  # <id> [split]
  local id=$1 split=${2:-} dir wt wid _
  dir="$TMP_ROOT/th-$id"
  wt="$TMP_ROOT/wt-$id"
  mkdir -p "$dir" "/tmp/fm-$id/gotmp"
  git -C "$PROJ" worktree add -q --detach "$wt" origin/main
  git -C "$wt" checkout -q -b "fm/$id"
  git -C "$wt" branch -q --set-upstream-to=origin/main 2>/dev/null || true
  printf '%s\n' "$wt" > "$dir/wt"
  printf 'firstmate:fm-%s\n' "$id" > "$dir/window"
  : > "$dir/log"
  : > "$dir/agent-pids"
  # --norc and a private HOME: an operator's rc file must never put the REAL
  # treehouse or harness ahead of the shims, which would lease a slot in the
  # operator's own pool and launch a real agent.
  wid=$(tmux new-window -dP -F '#{window_id}' -t firstmate: -n "fm-$id" -c "$PROJ" \
    -e "FAKE_TH_DIR=$dir" -e "PATH=$PATH" -e "HOME=$TMP_ROOT/userhome" \
    bash --norc --noprofile -i)
  tmux set-window-option -t "$wid" automatic-rename off >/dev/null
  tmux set-window-option -t "$wid" allow-rename off >/dev/null
  [ "$(tmux display-message -p -t "$wid" '#{pane_current_command}')" = bash ] || sleep 0.3
  tmux send-keys -t "$wid" 'treehouse get' Enter
  for _ in $(seq 1 50); do
    [ "$(tmux display-message -p -t "$wid" '#{pane_current_path}')" = "$wt" ] && break
    sleep 0.1
  done
  [ "$(tmux display-message -p -t "$wid" '#{pane_current_path}')" = "$wt" ] \
    || fail "the fake treehouse get never entered the worktree"
  printf 'id=%s\n' "$id" > "$wt/.fm-task"
  echo .fm-task >> "$(git -C "$wt" rev-parse --git-path info/exclude)"
  tmux send-keys -t "$wid" "export GOTMPDIR=/tmp/fm-$id/gotmp" Enter
  tmux send-keys -t "$wid" 'claude' Enter
  if [ -n "$split" ]; then
    tmux split-window -d -t "$wid" -c /tmp "sleep 3603"
  fi
  wait_for_file_lines "$dir/agent-pids" 4 || fail "the fake agent never started its jobs"
  sleep 0.3
  fm_write_meta "$HOME_DIR/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "worktree=$wt" \
    "project=$PROJ" \
    "harness=claude" \
    "kind=ship" \
    "mode=direct-PR" \
    "tasktmp=/tmp/fm-$id" \
    "tmux_window_pinned=1"
  # shellcheck disable=SC2046 # one pid per word
  track $(cat "$dir/agent-pids") $(window_tree_pids "firstmate:fm-$id")
  printf '%s\n' "$dir"
}

# FAKE_TH_DIR is set for teardown too, because teardown is what runs the fake
# `treehouse return`; the window's copy of the variable never reaches it.
run_teardown() {  # <id> [args...]
  FAKE_TH_DIR="$TMP_ROOT/th-$1" FM_HOME="$HOME_DIR" \
    FM_TEARDOWN_STOP_GRACE_SECS=1 FM_TEARDOWN_TERM_GRACE_SECS=2 \
    "$TEARDOWN" "$@" 2>&1
}

window_exists() {  # <id>
  tmux list-windows -t firstmate -F '#{window_name}' | grep -qx "fm-$1"
}

# Runs the fake `treehouse return` under the recorder with exactly the given
# environment assignments and prints its exit code.
fake_return_recorded() {  # [NAME=value...]
  : > "$RECORDER/signals"
  env -u FAKE_TH_DIR BASH_ENV="$RECORDER/env" "$@" "$SHIM/treehouse" return --force >/dev/null 2>&1
  printf '%s' "$?"
}

# Runs first, so a fake that could reach beyond this suite stops the run before
# any case calls it for real. Every invalid input runs under the recorder, so a
# guard that regressed reports the processes it would have hit instead of
# hitting them; only an input the recorder proved safe then runs live. The
# decoys stand for what the 2026-12-02 run took down: an unmarked process in /
# (the session bus) and another tmux server, unmarked and working inside the
# very worktree being returned.
test_the_fake_treehouse_signals_only_this_suites_processes() {
  local dir="$TMP_ROOT/th-guard" wt="$TMP_ROOT/wt-guard" own bus decoy_tmux input rc spec _
  mkdir -p "$dir" "$wt" "$TMP_ROOT/th-guard-nowt"
  : > "$dir/log"
  printf 'firstmate:fm-guard\n' > "$dir/window"
  printf '%s\n' "$wt" > "$dir/wt"
  for spec in "empty:" "root:/" "outside:/tmp" "gone:$TMP_ROOT/wt-gone"; do
    mkdir -p "$TMP_ROOT/th-guard-${spec%%:*}"
    printf '%s\n' "${spec#*:}" > "$TMP_ROOT/th-guard-${spec%%:*}/wt"
  done
  ( cd "$wt" && exec sleep 3710 ) >/dev/null 2>&1 &
  own=$!
  ( cd / && exec env -u FM_TEARDOWN_SHELLS_FIXTURE sleep 3711 ) >/dev/null 2>&1 &
  bus=$!
  ( cd "$wt" && exec env -u FM_TEARDOWN_SHELLS_FIXTURE "$REAL_TMUX" -L "$SOCKET-decoy" \
      new-session -d -s decoy "sleep 3712" ) || fail "the decoy tmux server did not start"
  decoy_tmux=$("$REAL_TMUX" -L "$SOCKET-decoy" display-message -p -t decoy '#{pid}') \
    || fail "the decoy tmux server has no pid"
  for _ in $(seq 1 50); do
    [ "$(cat "/proc/$own/comm" 2>/dev/null)" = sleep ] && [ "$(cat "/proc/$bus/comm" 2>/dev/null)" = sleep ] && break
    sleep 0.1
  done
  track "$own" "$bus" "$decoy_tmux"

  rc=$(fake_return_recorded "FAKE_TH_DIR=$dir")
  [ "$rc" = 0 ] || fail "the fake treehouse refused a valid input: exit $rc"
  [ "$(awk '{ print $NF }' "$RECORDER/signals" | sort -u | tr '\n' ' ')" = "$own " ] \
    || fail "the fake treehouse would signal more than this suite's own process: $(tr '\n' ' ' < "$RECORDER/signals") (own $own)"
  pass "on a valid input the fake treehouse would signal only this suite's process in the worktree"

  for input in "" "FAKE_TH_DIR=" "FAKE_TH_DIR=/" "FAKE_TH_DIR=$TMP_ROOT" \
    "FAKE_TH_DIR=$TMP_ROOT/th-guard-nowt" "FAKE_TH_DIR=$TMP_ROOT/th-guard-empty" \
    "FAKE_TH_DIR=$TMP_ROOT/th-guard-root" "FAKE_TH_DIR=$TMP_ROOT/th-guard-outside" \
    "FAKE_TH_DIR=$TMP_ROOT/th-guard-gone"; do
    rc=$(fake_return_recorded ${input:+"$input"})
    [ "$rc" = 97 ] || fail "the fake treehouse did not refuse '$input': exit $rc"
    [ ! -s "$RECORDER/signals" ] \
      || fail "the fake treehouse would have signalled on '$input': $(tr '\n' ' ' < "$RECORDER/signals")"
  done
  [ "$(count_words "$(alive_among "$own $bus $decoy_tmux")")" = 3 ] \
    || fail "a process died while the fake treehouse refused invalid inputs"
  pass "the fake treehouse refuses every invalid input and signals nothing"

  FAKE_TH_DIR="$dir" "$SHIM/treehouse" return --force >/dev/null 2>&1 \
    || fail "the fake treehouse failed a valid return"
  for _ in $(seq 1 30); do
    [ -z "$(alive_among "$own")" ] && break
    sleep 0.1
  done
  [ -z "$(alive_among "$own")" ] || fail "the fake treehouse left this suite's own process in the worktree running"
  [ -n "$(alive_among "$bus")" ] || fail "a valid return signalled an unrelated process"
  [ -n "$(alive_among "$decoy_tmux")" ] || fail "a valid return signalled another tmux server working in the worktree"
  "$REAL_TMUX" -L "$SOCKET-decoy" has-session -t decoy 2>/dev/null \
    || fail "a valid return took another tmux server's session down"
  pass "a valid return stops this suite's process while unrelated processes and other tmux servers survive"
}

test_a_successful_teardown_stops_every_shell_before_the_return() {
  local dir owned out left
  dir=$(start_worker ok1 split) || exit 1
  owned="$(cat "$dir/agent-pids") $(window_tree_pids firstmate:fm-ok1)"
  out=$(run_teardown ok1) || fail "teardown of a landed worker failed: $out"
  assert_contains "$out" "teardown ok1 complete" "teardown reports completion"
  window_exists ok1 && fail "the worker window is still open after teardown"
  left=$(alive_among "$owned")
  [ -z "$left" ] || fail "worker processes outlived teardown:$left"
  assert_no_grep window-open-at-return "$dir/log" "the return ran while the worker window was still open"
  assert_no_grep get-return "$dir/log" "the pane's own get returned the worktree, racing teardown's return"
  assert_grep return-end "$dir/log" "teardown's return did not complete"
  assert_absent "$HOME_DIR/state/ok1.meta" "the task record outlived a completed teardown"
  pass "a successful teardown stops every shell, job and pane before the worktree return"
}

test_a_failed_return_still_closes_the_window_and_keeps_recovery_state() {
  local dir owned out rc left flow other
  dir=$(start_worker bad1 split) || exit 1
  owned="$(cat "$dir/agent-pids") $(window_tree_pids firstmate:fm-bad1)"
  touch "$dir/fail-return"
  out=$(run_teardown bad1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "teardown reported success over a failed return"
  assert_contains "$out" "error: treehouse return failed" "the failed return is reported"
  window_exists bad1 && fail "the worker window stayed open after a failed return"
  left=$(alive_among "$owned")
  [ -z "$left" ] || fail "worker processes outlived a failed return:$left"
  assert_present "$HOME_DIR/state/bad1.meta" "the task record was dropped though the return failed"
  assert_grep id=bad1 "$(cat "$dir/wt")/.fm-task" "the slot marker was not restored after the failed return"
  flow=$(FM_HOME="$HOME_DIR" "$FLOW" --json --no-ci 2>/dev/null) || fail "the Flow snapshot did not run"
  [ "$(printf '%s' "$flow" | jq -r '[.agents[] | select(.id == "bad1")] | length')" = 0 ] \
    || fail "Flow still draws the retired worker: $flow"
  [ "$(printf '%s' "$flow" | jq -r '[.omitted[] | select(.id == "bad1")] | length')" = 1 ] \
    || fail "Flow does not account for the retired worker's record: $flow"
  pass "a failed return still closes the window and every process, keeping the record and marker"

  # The incident's retry met older records naming the same path and refused;
  # the restored marker is the positive proof that lets this task's retry run.
  for other in stale-a1 stale-b2 stale-c3; do
    fm_write_meta "$HOME_DIR/state/$other.meta" \
      "window=firstmate:fm-$other" "worktree=$(cat "$dir/wt")" "project=$PROJ" "kind=ship" "mode=direct-PR"
  done
  rm -f "$dir/fail-return"
  out=$(run_teardown bad1) || fail "the retry after a failed return did not complete: $out"
  assert_contains "$out" "teardown bad1 complete" "the retry completes"
  assert_grep return-end "$dir/log" "the retry's return did not complete"
  assert_absent "$HOME_DIR/state/bad1.meta" "the task record outlived the completed retry"
  for other in stale-a1 stale-b2 stale-c3; do
    assert_present "$HOME_DIR/state/$other.meta" "teardown removed another task's record"
    rm -f "$HOME_DIR/state/$other.meta"
  done
  out=$(run_teardown bad1)
  assert_contains "$out" "no meta for task bad1" "a third teardown finds nothing left to do"
  pass "a retry after a failed return completes despite stale records naming the same slot"
}

test_processes_it_cannot_prove_are_the_tasks_survive() {
  local keep_dir out op_pid svc_pid keep_owned left recycled_wt
  keep_dir=$(start_worker keep1 split) || exit 1
  keep_owned="$(cat "$keep_dir/agent-pids") $(window_tree_pids firstmate:fm-keep1)"
  start_worker gone1 >/dev/null || exit 1
  # An operator shell in the same repository the outer shells sit in.
  tmux new-window -d -t firstmate: -n operator -c "$PROJ" "sleep 3604"
  op_pid=$(window_tree_pids firstmate:operator | tail -1)
  # A process that inherited gone1's environment but works elsewhere, the shape
  # of a shared service a worker happened to start.
  # shellcheck disable=SC2016 # $$ and $1 are the inner shell's
  ( cd "$TMP_ROOT" && GOTMPDIR=/tmp/fm-gone1/gotmp \
      setsid sh -c 'echo $$ > "$1"; exec sleep 3605' sh "$TMP_ROOT/svc-pid" >/dev/null 2>&1 & )
  wait_for_file_lines "$TMP_ROOT/svc-pid" 1 || fail "the stand-in service never started"
  svc_pid=$(cat "$TMP_ROOT/svc-pid")
  track "$op_pid" "$svc_pid"
  out=$(run_teardown gone1) || fail "teardown of gone1 failed: $out"
  assert_contains "$out" "teardown: left running $svc_pid" "the marked process outside the task's directories is named"
  [ -n "$(alive_among "$svc_pid")" ] || fail "a marked process working outside the task's directories was killed"
  [ -n "$(alive_among "$op_pid")" ] || fail "an unrelated shell in the shared repository was killed"
  window_exists keep1 || fail "another worker's window was closed"
  left=$(alive_among "$keep_owned")
  [ "$(count_words "$left")" = "$(count_words "$keep_owned")" ] \
    || fail "another worker's processes were killed (tracked: $keep_owned; still alive:$left)"

  # A recycled slot: an old record naming keep1's live worktree.
  recycled_wt=$(cat "$keep_dir/wt")
  tmux new-window -d -t firstmate: -n fm-old1 -c /tmp "sleep 3606"
  fm_write_meta "$HOME_DIR/state/old1.meta" \
    "window=firstmate:fm-old1" "worktree=$recycled_wt" "project=$PROJ" \
    "kind=ship" "mode=direct-PR" "tasktmp=/tmp/fm-old1" "tmux_window_pinned=1"
  out=$(run_teardown old1)
  assert_contains "$out" "REFUSED: worktree $recycled_wt is no longer task old1's" "the recycled slot is refused"
  out=$(run_teardown old1 --release-lost-slot) || fail "releasing the lost slot failed: $out"
  window_exists old1 && fail "the lost-slot task's own window stayed open"
  window_exists keep1 || fail "releasing a lost slot closed the slot holder's window"
  left=$(alive_among "$keep_owned")
  [ "$(count_words "$left")" = "$(count_words "$keep_owned")" ] \
    || fail "releasing a lost slot killed the slot holder's processes (tracked: $keep_owned; still alive:$left)"
  pass "unrelated shells, other workers, shared services and a recycled slot's holder survive"

  out=$(run_teardown keep1) || fail "teardown of keep1 failed: $out"
  left=$(alive_among "$keep_owned")
  [ -z "$left" ] || fail "keep1's processes outlived its own teardown:$left"
  pass "the surviving worker is then stopped by its own teardown"
}

test_the_fake_treehouse_signals_only_this_suites_processes
test_a_successful_teardown_stops_every_shell_before_the_return
test_a_failed_return_still_closes_the_window_and_keeps_recovery_state
test_processes_it_cannot_prove_are_the_tasks_survive
