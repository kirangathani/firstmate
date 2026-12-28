#!/usr/bin/env bash
# Live tests for bin/fm-task-env.sh and bin/fm-task-env-lib.sh: a worker that is
# relaunched, resumed or recovered after a reboot gets back the in-window
# commands and PATH a fresh spawn gave it.
#
# The incident this reproduces (2026-12-26, bin/fm-task-env-lib.sh's header):
# after a reboot emptied /tmp, firstmate relaunched workers in fresh tmux windows
# with a hand-written routine that recreated only /tmp/fm-<id>/gotmp and passed
# only FM_CREW_ID, FM_CREW_STATE and GOTMPDIR, so `! crewmate-teardown` was
# "command not found". A `!` command is a plain shell child of the harness with
# the harness's PATH, so here the harness is a stand-in bash and each command is
# typed into it.
#
# The tasks are spawned by the real bin/fm-spawn.sh (fake Orca, as in
# tests/fm-scout-guard.test.sh) against a fixture code root whose bin/ links
# every real script except the five handlers the shims exec. Those are harmless
# recorders that write down which command ran, for which task and home, and
# whether the real caller-identity proof (bin/fm-crewmate-lib.sh) accepts the
# pane it ran in, so dispatch is real and nothing is torn down.
#
# TMUX ISOLATION, as in tests/fm-authorise-crewmate-push.test.sh: every tmux
# call goes through stmux, an explicit socket under this suite's temp root with
# TMUX and TMUX_PANE scrubbed; a stand-in outer server is exported as TMUX and
# checked at the end, so a call that escaped to an inherited server is caught on
# the stand-in rather than on a live fleet.
#
# Signals: nothing here signals a process it did not start.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

for tool in tmux jq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not found"; exit 0; }
done
TMUX_BIN=$(type -P tmux)
unset TMUX TMUX_PANE
# A suite run from inside a worker inherits that worker's own task environment,
# shims included, which would answer for the commands under test.
unset GOTMPDIR FM_CREW_ID FM_CREW_STATE FM_STATUSLINE_BASE
clean_path=
IFS=: read -ra path_entries <<<"$PATH"
for entry in "${path_entries[@]}"; do
  case "$entry" in /tmp/fm-*/crew-bin|/tmp/fm-*/skip-bin|/tmp/fm-*/scout-bin) continue ;; esac
  clean_path=${clean_path:+$clean_path:}$entry
done
export PATH=$clean_path

TMP_ROOT=$(fm_test_tmproot fm-task-env)
INNER_SOCK="$TMP_ROOT/inner.sock"
OUTER_SOCK="$TMP_ROOT/outer.sock"

stmux() {
  local sock=$1
  shift
  case "$sock" in
    "$TMP_ROOT"/*.sock) ;;
    *) echo "stmux: refusing a socket outside $TMP_ROOT: '$sock'" >&2; return 97 ;;
  esac
  env -u TMUX -u TMUX_PANE TMUX_TMPDIR="$TMP_ROOT/tmux" "$TMUX_BIN" -S "$sock" "$@"
}
tmux() { stmux "$INNER_SOCK" "$@"; }

kill_private_server() {
  local sock=$1 got
  got=$(stmux "$sock" display-message -p -t "$2" '#{socket_path}' 2>/dev/null) || return 0
  if [ "$got" != "$sock" ]; then
    echo "kill_private_server: $sock answered as '$got'; refusing" >&2
    return 1
  fi
  stmux "$sock" kill-server
}

ID=fte-ship-a1
SCOUT=fte-scout-a1
H="$TMP_ROOT/home"
OTHER_HOME="$TMP_ROOT/other-home"
FIXROOT="$TMP_ROOT/fmroot"
HANDLED="$TMP_ROOT/handled"
export TERM=xterm-256color
mkdir -p "$TMP_ROOT/tmux" "$H/data" "$H/state" "$H/config" "$OTHER_HOME/state" "$FIXROOT/bin"
chmod 700 "$TMP_ROOT/tmux"
trap '[ -n "${KEEP:-}" ] || { kill_private_server "$INNER_SOCK" crew; kill_private_server "$OUTER_SOCK" fleet; rm -rf "/tmp/fm-$ID" "/tmp/fm-$SCOUT"; fm_test_cleanup; }' EXIT
for t in "$ID" "$SCOUT"; do
  [ ! -e "/tmp/fm-$t" ] && [ ! -L "/tmp/fm-$t" ] || { echo "skip: /tmp/fm-$t already exists and is not this suite's"; exit 0; }
done

stmux "$OUTER_SOCK" -f /dev/null new-session -d -s fleet -n worker || { echo "skip: could not start a private tmux server"; exit 0; }
OUTER_PID=$(stmux "$OUTER_SOCK" display-message -p -t fleet '#{pid}')
export TMUX="$OUTER_SOCK,$OUTER_PID,0" TMUX_PANE=%0

touch "$H/state/.last-watcher-beat"
printf -- '# Projects\n- alpha [direct-PR] - test project (added 2026-12-27)\n' > "$H/data/projects.md"

# The fixture code root: every real bin/ entry, linked from the real tree at run
# time, then the five handlers the shims exec replaced by a recorder.
for f in "$ROOT"/bin/*; do
  ln -s "$f" "$FIXROOT/bin/$(basename "$f")"
done
for h in fm-crewmate-teardown.sh fm-crewmate-rename.sh fm-authority.sh fm-monitor.sh fm-promote.sh; do
  rm -f "$FIXROOT/bin/$h"
  cat > "$FIXROOT/bin/$h" <<EOF
#!/usr/bin/env bash
# Harmless stand-in for bin/$h: records the call and the identity verdict.
id=
for a in "\$@"; do case "\$a" in fte-*) id=\$a ;; esac; done
. "$ROOT/bin/fm-crewmate-lib.sh"
if verdict=\$(fm_crewmate_verify_caller "\$FM_STATE_OVERRIDE" "\$id" $h 2>&1); then verdict=ok; fi
{
  printf 'handler=%s\n' "$h"
  printf 'args=%s\n' "\$*"
  printf 'home=%s\n' "\$FM_HOME"
  printf 'state=%s\n' "\$FM_STATE_OVERRIDE"
  printf 'verified=%s\n' "\$verdict"
} > "$HANDLED.tmp" && mv "$HANDLED.tmp" "$HANDLED"
EOF
  chmod 755 "$FIXROOT/bin/$h"
done

# spawn_task <id> <worktree> [--scout]: the real bin/fm-spawn.sh on fake Orca,
# recording every line it sends with Enter, then the record as a tmux worker.
spawn_task() {
  local id=$1 wt=$2 flag=${3:-} d="$TMP_ROOT/spawn-$1" fb out
  mkdir -p "$d/responses"
  # shellcheck disable=SC2086 # flag is an intentional optional word
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$H" FM_DATA_OVERRIDE="$H/data" FM_STATE_OVERRIDE="$H/state" \
    FM_CONFIG_OVERRIDE="$H/config" "$ROOT/bin/fm-brief.sh" "$id" alpha $flag >/dev/null || fail "scaffold failed"
  fb=$(fm_fakebin "$d")
  cat > "$fb/orca" <<'SH'
#!/usr/bin/env bash
set -u
COUNT_FILE="$FM_ORCA_RESPONSES/.count"
if [ "${1:-}" = status ]; then printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n'; exit 0; fi
if [ "${1:-} ${2:-}" = "terminal send" ]; then
  text= enter=
  while [ $# -gt 0 ]; do
    case "$1" in --text) text=$2; shift ;; --enter) enter=1 ;; esac
    shift
  done
  [ -z "$enter" ] || printf '%s\n' "$text" >> "$FM_ORCA_RESPONSES/sent-lines"
  printf '{"ok":true}\n'
  exit 0
fi
n=$(( $(cat "$COUNT_FILE" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$COUNT_FILE"
[ -f "$FM_ORCA_RESPONSES/$n.exit" ] && exit "$(cat "$FM_ORCA_RESPONSES/$n.exit")"
[ -f "$FM_ORCA_RESPONSES/$n.out" ] && cat "$FM_ORCA_RESPONSES/$n.out"
exit 0
SH
  chmod +x "$fb/orca"
  printf '1\n' > "$d/responses/1.exit"
  printf '{"ok":true,"result":{"repo":{"id":"repo-x"}}}\n' > "$d/responses/2.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-%s","path":"%s"},"terminal":{"handle":"term-%s"}}}\n' "$id" "$wt" "$id" > "$d/responses/3.out"
  # shellcheck disable=SC2086 # flag is an intentional optional word
  out=$(PATH="$fb:$PATH" FM_ORCA_RESPONSES="$d/responses" FM_ROOT_OVERRIDE="$FIXROOT" \
    FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$TMP_ROOT/alpha" claude --backend orca $flag 2>&1) || fail "the spawn of $id failed: $out"
  printf '%s\n' backend=tmux "window=crew:fm-$id" tmux_window_pinned=1 >> "$H/state/$id.meta"
  grep '^export ' "$d/responses/sent-lines" > "$d/pane-exports" || fail "the spawn of $id sent no exports"
  cp -a "/tmp/fm-$id" "$d/fresh-tmp"
}

WT="$TMP_ROOT/wt"
SWT="$TMP_ROOT/swt"
fm_git_worktree "$TMP_ROOT/alpha" "$WT" "fm/$ID"
git -C "$TMP_ROOT/alpha" worktree add -q -b "fm/$SCOUT" "$SWT"
mkdir -p "$WT/sub" "$SWT/sub"
spawn_task "$ID" "$WT"
spawn_task "$SCOUT" "$SWT" --scout

tmux -f /dev/null new-session -d -s crew -n hold -x 200 -y 50 || { echo "skip: could not start a private tmux server"; exit 0; }
[ "$(tmux display-message -p -t crew '#{socket_path}')" = "$INNER_SOCK" ] || fail "the fixture server is not on its own socket"
tmux set-option -g automatic-rename off
tmux set-option -g allow-rename off

# worker_window <id> <cwd> <command>: a fresh fm-<id> window, the way a
# relaunch after a lost pane opens one, running <command> as its harness.
worker_window() {
  tmux kill-window -t "crew:=fm-$1" 2>/dev/null || true
  tmux new-window -d -t crew: -n "fm-$1" -c "$2" "$3"
  sleep 0.3
}
STANDIN="env PS1='$ ' bash --norc --noprofile"
# type_in <id> <command>: what `! <command>` runs in that worker; prints its
# output and exit code.
type_in() {
  local log
  log=$(mktemp "$TMP_ROOT/typed.XXXXXX")
  rm -f "$HANDLED"
  tmux send-keys -t "crew:=fm-$1" "{ $2; } > '$log' 2>&1; echo \"rc=\$?\" >> '$log'" Enter
  for _ in $(seq 1 100); do
    grep -q '^rc=' "$log" 2>/dev/null && { cat "$log"; return 0; }
    sleep 0.1
  done
  echo "timed out: $2"
  return 1
}
# reboot <id>: what a reboot does to the task's temp root.
reboot() { rm -rf "/tmp/fm-$1"; }
resume_cmd() {  # <id> [<home>]
  printf "FM_HOME='%s' '%s' '%s' -- %s" "${2:-$H}" "$FIXROOT/bin/fm-task-env.sh" "$1" "$STANDIN"
}

test_fresh_spawn_reaches_its_handler() {
  local out
  worker_window "$ID" "$WT/sub" "bash --norc --noprofile"
  while IFS= read -r line; do
    tmux send-keys -t "crew:=fm-$ID" "$line" Enter
  done < "$TMP_ROOT/spawn-$ID/pane-exports"
  out=$(type_in "$ID" crewmate-teardown)
  assert_contains "$out" "rc=0" "the fresh spawn's crewmate-teardown did not run"
  assert_grep "handler=fm-crewmate-teardown.sh" "$HANDLED" "the fresh spawn's shim reached another handler"
  assert_grep "args=$ID" "$HANDLED" "the fresh spawn's shim named another task"
  assert_grep "home=$H" "$HANDLED" "the fresh spawn's shim named another home"
  assert_grep "verified=ok" "$HANDLED" "the fresh spawn's pane failed the identity proof"
  pass "fresh spawn: crewmate-teardown typed in the pane reaches its handler for this task and home"
}

test_either_loss_alone_breaks_the_command() {
  local out
  # The pane is lost and the files survive: a new window with no exports.
  worker_window "$ID" "$WT/sub" "$STANDIN"
  out=$(type_in "$ID" crewmate-teardown)
  assert_contains "$out" "rc=127" "a lost PATH with the files present still found the command"
  # The files are lost and the PATH survives.
  reboot "$ID"
  worker_window "$ID" "$WT/sub" "env PATH='/tmp/fm-$ID/crew-bin':\"\$PATH\" $STANDIN"
  out=$(type_in "$ID" crewmate-teardown)
  assert_contains "$out" "rc=127" "missing files with the PATH present still found the command"
  pass "the trigger: losing the pane's PATH or the temp files, either one alone, makes crewmate-teardown not found"
}

test_the_hand_written_recovery_reproduces_the_symptom() {
  local out
  # The 2026-12-26 routine, verbatim apart from the harness and paths.
  reboot "$ID"
  # shellcheck disable=SC2174 # verbatim from the incident's routine
  mkdir -p -m700 "/tmp/fm-$ID/gotmp"
  worker_window "$ID" "$WT" "env FM_CREW_ID=$ID FM_CREW_STATE=$H/state GOTMPDIR=/tmp/fm-$ID/gotmp $STANDIN"
  out=$(type_in "$ID" crewmate-teardown)
  assert_contains "$out" "command not found" "the hand-written recovery did not reproduce the captain's symptom"
  assert_contains "$out" "rc=127" "the hand-written recovery's command did not exit 127"
  [ "$(ls "/tmp/fm-$ID")" = gotmp ] || fail "the hand-written recovery left more than gotmp/ in the temp root: $(ls "/tmp/fm-$ID")"
  out=$(type_in "$ID" "printf '%s\n' \"\$PATH\" | tr ':' '\n' | grep -c crew-bin")
  assert_contains "$out" "rc=1" "the hand-written recovery's PATH carried crew-bin"
  pass "the 2026-12-26 hand-written recovery leaves only gotmp/ and no crew-bin on PATH, and crewmate-teardown is not found"
}

# check_resumed_commands <cwd-label>: every crew command, typed in the resumed
# worker, reaches its own handler for this task and home through a pane the
# real identity proof accepts.
check_resumed_commands() {
  local out
  out=$(type_in "$ID" crewmate-teardown)
  assert_contains "$out" "rc=0" "crewmate-teardown did not run in the resumed worker ($1)"
  assert_grep "handler=fm-crewmate-teardown.sh" "$HANDLED" "crewmate-teardown reached another handler ($1)"
  assert_grep "args=$ID" "$HANDLED" "crewmate-teardown named another task ($1)"
  assert_grep "home=$H" "$HANDLED" "crewmate-teardown named another home ($1)"
  assert_grep "state=$(cd "$H/state" && pwd -P)" "$HANDLED" "crewmate-teardown named another state directory ($1)"
  assert_grep "verified=ok" "$HANDLED" "the resumed pane failed the identity proof ($1)"
  type_in "$ID" "crewmate-rename new-name" >/dev/null
  assert_grep "args=$ID new-name" "$HANDLED" "crewmate-rename did not reach its handler ($1)"
  type_in "$ID" authorise-crewmate-push >/dev/null
  assert_grep "args=in-window-push-pr $ID" "$HANDLED" "authorise-crewmate-push did not reach its handler ($1)"
  type_in "$ID" "captain-driven pairing" >/dev/null
  assert_grep "args=--in-window-exempt $ID pairing" "$HANDLED" "captain-driven did not reach its handler ($1)"
  type_in "$ID" firstmate-driven >/dev/null
  assert_grep "args=--in-window-unexempt $ID" "$HANDLED" "firstmate-driven did not reach its handler ($1)"
  out=$(type_in "$ID" "command -v promote-to-crewmate")
  assert_contains "$out" "rc=1" "a ship worker was given promote-to-crewmate ($1)"
}

test_resume_restores_every_command_from_a_missing_root() {
  reboot "$ID"
  worker_window "$ID" "$WT/sub" "$(resume_cmd "$ID")"
  check_resumed_commands "missing root"
  diff -r "$TMP_ROOT/spawn-$ID/fresh-tmp" "/tmp/fm-$ID" >/dev/null \
    || fail "the restored temp root differs from the fresh spawn's: $(diff -r "$TMP_ROOT/spawn-$ID/fresh-tmp" "/tmp/fm-$ID")"
  pass "resume after a reboot: every crew command dispatches to its handler and the files match the fresh spawn's byte for byte"
}

test_resume_restores_a_partial_root_and_keeps_unrelated_files() {
  local out
  reboot "$ID"
  # shellcheck disable=SC2174 # verbatim from the incident's routine
  mkdir -p -m700 "/tmp/fm-$ID/gotmp"
  printf 'keep\n' > "/tmp/fm-$ID/gotmp/build-cache"
  printf 'keep\n' > "/tmp/fm-$ID/worker-notes"
  worker_window "$ID" "$WT" "$(resume_cmd "$ID")"
  check_resumed_commands "partial root"
  assert_grep "keep" "/tmp/fm-$ID/gotmp/build-cache" "the resume removed a build file"
  assert_grep "keep" "/tmp/fm-$ID/worker-notes" "the resume removed an unrelated file"
  out=$(type_in "$ID" "printf '%s\n' \"\$GOTMPDIR \$FM_CREW_ID \$FM_CREW_STATE\"")
  assert_contains "$out" "/tmp/fm-$ID/gotmp $ID $(cd "$H/state" && pwd -P)" "the resumed worker lost the spawn's other exports"
  pass "resume from the 2026-12-26 partial root restores the commands and leaves unrelated files alone"
}

test_resume_is_idempotent_in_a_pane_that_kept_its_path() {
  local out
  # The pane survived with the spawn's PATH, and the relaunch runs again in it.
  # shellcheck disable=SC2016 # $PATH is the launcher's own
  printf 'export PATH=%s:"$PATH"\n%s\n' "/tmp/fm-$ID/crew-bin" "$(resume_cmd "$ID")" > "$TMP_ROOT/relaunch.sh"
  worker_window "$ID" "$WT/sub" "bash --norc --noprofile '$TMP_ROOT/relaunch.sh'"
  check_resumed_commands "kept PATH"
  out=$(type_in "$ID" "printf '%s\n' \"\$PATH\" | tr ':' '\n' | grep -c '^/tmp/fm-$ID/crew-bin\$'")
  assert_contains "$out" "1"$'\n'"rc=0" "the resume repeated crew-bin on PATH"
  pass "resume twice over: crew-bin is on PATH exactly once and the commands still dispatch"
}

test_scout_gets_promotion_until_it_is_promoted() {
  local out
  reboot "$SCOUT"
  worker_window "$SCOUT" "$SWT/sub" "$(resume_cmd "$SCOUT")"
  out=$(type_in "$SCOUT" promote-to-crewmate)
  assert_contains "$out" "rc=0" "promote-to-crewmate did not run in the resumed scout"
  assert_grep "handler=fm-promote.sh" "$HANDLED" "promote-to-crewmate reached another handler"
  assert_grep "args=$SCOUT" "$HANDLED" "promote-to-crewmate named another task"
  assert_grep "home=$H" "$HANDLED" "promote-to-crewmate named another home"
  assert_grep "verified=ok" "$HANDLED" "the resumed scout pane failed the identity proof"
  type_in "$SCOUT" crewmate-teardown >/dev/null
  assert_grep "args=$SCOUT" "$HANDLED" "the resumed scout has no crewmate-teardown"
  diff -r "$TMP_ROOT/spawn-$SCOUT/fresh-tmp" "/tmp/fm-$SCOUT" >/dev/null || fail "the restored scout root differs from the fresh spawn's"
  # Promotion flips the record; a relaunch after it must not offer promotion again.
  printf 'kind=ship\n' >> "$H/state/$SCOUT.meta"
  worker_window "$SCOUT" "$SWT/sub" "$(resume_cmd "$SCOUT")"
  out=$(type_in "$SCOUT" "command -v promote-to-crewmate")
  assert_contains "$out" "rc=1" "a promoted task was given promote-to-crewmate again"
  type_in "$SCOUT" crewmate-teardown >/dev/null
  assert_grep "args=$SCOUT" "$HANDLED" "the promoted task lost crewmate-teardown"
  pass "resume of a scout restores promote-to-crewmate, and a relaunch after promotion does not offer it again"
}

test_local_skip_shim_is_restored_in_front() {
  local out
  printf 'local_skip=on\n' >> "$H/state/$ID.meta"
  reboot "$ID"
  worker_window "$ID" "$WT/sub" "$(resume_cmd "$ID")"
  out=$(type_in "$ID" "command -v no-mistakes")
  assert_contains "$out" "/tmp/fm-$ID/skip-bin/no-mistakes" "the resumed worker does not resolve no-mistakes to the skip shim"
  out=$(type_in "$ID" "no-mistakes axi run 2>/dev/null")
  assert_contains "$out" "intentionally disabled" "the restored skip shim does not explain the skip"
  sed -i '/^local_skip=on$/d' "$H/state/$ID.meta"
  pass "resume of a locally skipped task puts the no-mistakes refusal back in front of PATH"
}

# refused <label> <expect-text> <cwd> <env...> -- : the wrapper refuses, never
# launches, and writes nothing under /tmp/fm-$ID.
refused() {
  local label=$1 want=$2 cwd=$3 out rc
  shift 3
  rm -f "$TMP_ROOT/launched"
  out=$(cd "$cwd" && env "$@" "$FIXROOT/bin/fm-task-env.sh" "$ID" -- touch "$TMP_ROOT/launched" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "the wrapper did not refuse: $label"
  assert_contains "$out" "$want" "the refusal did not say why: $label"
  assert_absent "$TMP_ROOT/launched" "the wrapper launched anyway: $label"
}

test_refusals_launch_nothing_and_write_nothing() {
  local meta="$H/state/$ID.meta"
  reboot "$ID"
  refused "no home" "FM_HOME must name" "$WT" -u FM_HOME
  refused "another home" "no record for $ID" "$WT" FM_HOME="$OTHER_HOME"
  refused "the primary checkout" "not $ID's worktree" "$TMP_ROOT/alpha" FM_HOME="$H"
  refused "outside any repository" "not inside a git worktree" "$TMP_ROOT" FM_HOME="$H"
  refused "a sibling task's worktree" "not $ID's worktree" "$SWT" FM_HOME="$H"
  assert_absent "/tmp/fm-$ID" "a refused relaunch created the temp root"
  printf 'id=%s\n' "$SCOUT" > "$WT/.fm-task.test" && mv "$WT/.fm-task" "$WT/.fm-task.keep" && mv "$WT/.fm-task.test" "$WT/.fm-task"
  refused "a worktree marked for another task" "marked for task $SCOUT" "$WT" FM_HOME="$H"
  mv "$WT/.fm-task.keep" "$WT/.fm-task"
  printf 'tasktmp=/tmp/elsewhere\n' >> "$meta"
  refused "a moved temp root" "not /tmp/fm-$ID" "$WT" FM_HOME="$H"
  sed -i '$d' "$meta"
  printf 'kind=secondmate\n' >> "$meta"
  refused "a secondmate" "second mate" "$WT" FM_HOME="$H"
  sed -i '$d' "$meta"
  assert_absent "/tmp/fm-$ID" "a refused relaunch created the temp root"
  mkdir -p "$TMP_ROOT/planted"
  ln -s "$TMP_ROOT/planted" "/tmp/fm-$ID"
  refused "a planted symlink" "refusing to use /tmp/fm-$ID" "$WT" FM_HOME="$H"
  rm -f "/tmp/fm-$ID"
  [ -z "$(ls -A "$TMP_ROOT/planted")" ] || fail "the wrapper wrote through a planted symlink"
  pass "fm-task-env refuses no home, another home, a foreign directory or marker, a moved root, a secondmate and a planted link, launching and writing nothing"
}

test_fresh_spawn_reaches_its_handler
test_either_loss_alone_breaks_the_command
test_the_hand_written_recovery_reproduces_the_symptom
test_resume_restores_every_command_from_a_missing_root
test_resume_restores_a_partial_root_and_keeps_unrelated_files
test_resume_is_idempotent_in_a_pane_that_kept_its_path
test_scout_gets_promotion_until_it_is_promoted
test_local_skip_shim_is_restored_in_front
test_refusals_launch_nothing_and_write_nothing

test_the_outer_server_survives_the_fixture() {
  [ "$(stmux "$OUTER_SOCK" display-message -p -t fleet '#{pid}')" = "$OUTER_PID" ] \
    || fail "the outer stand-in server was disturbed"
  pass "every tmux call stayed on this suite's own server"
}
test_the_outer_server_survives_the_fixture
