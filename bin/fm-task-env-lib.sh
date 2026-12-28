# shellcheck shell=bash
# fm-task-env-lib.sh - the one owner of a worker pane's task-bound environment:
# the per-task temp root, the in-window command shims under it, and the export
# lines that put them in front of the harness.
#
# Two callers share it, so a recovered worker gets exactly what a fresh one got:
#   bin/fm-spawn.sh     at dispatch, sends each line into the new pane before
#                       the harness launch;
#   bin/fm-task-env.sh  at every relaunch, resume or reboot recovery, applies the
#                       same lines to the harness it then execs.
#
# Usage: . bin/fm-task-env-lib.sh with FM_ROOT, FM_HOME, STATE_REAL, DATA and
# CONFIG set to the dispatching home's resolved paths.
#   fm_task_env_install <id> <kind> <local_skip on|off>
#       Validates /tmp/fm-<id>/, creates whatever of it is missing, and writes
#       every shim that kind is eligible for. Idempotent: it rewrites only its
#       own named files, each atomically, and leaves every other file under the
#       root alone, so a missing, partial or current root all converge. Sets
#       TASK_TMP, SKIP_BIN, SCOUT_BIN and CREW_BIN (empty when not installed).
#       Returns 1 with the reason on stderr when the root cannot be trusted.
#   fm_task_env_lines <id> <kind>
#       Prints the pane's export lines, one per line, in launch order. Call it
#       after fm_task_env_install.
#
# ELIGIBILITY, per kind, read from the task's record at relaunch:
#   gotmp/      every kind, including a secondmate.
#   crew-bin/   ship and scout: crewmate-teardown, crewmate-rename,
#               authorise-crewmate-push, captain-driven, firstmate-driven.
#   scout-bin/  scout only: promote-to-crewmate. A promoted task's record says
#               ship, so a relaunch after promotion does not offer it again.
#   skip-bin/   local_skip on: the no-mistakes refusal shim.
# Each shim bakes in this task's id and home, and the script it execs re-proves
# the pane and worktree are this task's before acting (bin/fm-crewmate-lib.sh,
# docs/scout-guard.md), so nothing here widens who may act on the task.
#
# WHY A RELAUNCH NEEDS THIS (evidence 2026-12-26). The pane's PATH lives in the
# pane shell, and the shims live under /tmp, so a lost pane loses the PATH and a
# reboot loses the files - two independent losses. On 2026-12-26 the machine
# booted at 16:36 (systemd-tmpfiles `D /tmp` emptied /tmp; its oldest entry
# afterwards was 16:36:32) and firstmate relaunched eight workers with a
# hand-written routine that ran `mkdir -p -m700 /tmp/fm-$id/gotmp` and
# `env FM_CREW_ID=... GOTMPDIR=... claude --resume ...` in fresh tmux windows.
# nm-stage-duration-audit was one of them: its temp root then held only gotmp/,
# its PATH had no crew-bin, and the captain's `! crewmate-teardown` was "command
# not found". The same task's 2026-12-19 recovery had worked only because that
# session's routine happened to rebuild crew-bin and export its PATH.

fm_task_env_q() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

# fm_task_env_dir <dir>: create one shim directory, mode 700, refusing a link.
fm_task_env_dir() {
  if [ -L "$1" ]; then
    echo "error: refusing $1: it is a symlink, so a shim written through it cannot be trusted" >&2
    return 1
  fi
  mkdir -p "$1" && chmod 700 "$1"
}

# fm_task_env_write <path>: stdin becomes <path>, mode 755, by rename, so a
# shim that is running while it is rewritten is never seen half-written.
fm_task_env_write() {
  local tmp="$1.tmp.$$"
  cat > "$tmp" && chmod 755 "$tmp" && mv -f "$tmp" "$1"
}

TASK_TMP=
SKIP_BIN=
SCOUT_BIN=
CREW_BIN=
fm_task_env_install() {  # <id> <kind> <local_skip>
  local id=$1 kind=$2 local_skip=$3 q_home q_state q_data q_config
  q_home=$(fm_task_env_q "$FM_HOME")
  q_state=$(fm_task_env_q "$STATE_REAL")
  q_data=$(fm_task_env_q "$DATA")
  q_config=$(fm_task_env_q "$CONFIG")
  SKIP_BIN=
  SCOUT_BIN=
  CREW_BIN=

  # Per-task temp root: /tmp/fm-<id>/ with Go's build temp nested at gotmp/.
  # Go won't create GOTMPDIR, so it is made before it is used; fm-teardown
  # removes the whole root. GOTMPDIR (not TMPDIR) is the targeted knob: TMPDIR
  # is too broad.
  #
  # Ownership, checked before anything is written into the root: /tmp/fm-<id>
  # is a predictable path under a world-writable sticky directory, so another
  # local user can pre-create it, and after a reboot empties /tmp the window is
  # open again for every relaunch. The root is refused when it is a symlink or
  # owned by somebody else, rather than written through. -e and -O both FOLLOW
  # a symlink, so the -L test is the one that rejects a planted link, and it is
  # asked first for that reason. The shims below go at the FRONT of a worker's
  # PATH, so writing them through a path somebody else chose would be code
  # execution as this user. It never falls back to another path: fm-teardown.sh
  # removes exactly the recorded tasktmp= and the PATH export names exactly
  # these directories, so a silent fallback would strand both.
  TASK_TMP="/tmp/fm-$id"
  if [ -L "$TASK_TMP" ] || { [ -e "$TASK_TMP" ] && [ ! -O "$TASK_TMP" ]; }; then
    echo "error: refusing to use $TASK_TMP as this task's temp root: it already exists as a symlink or is not owned by this user, so nothing written under it can be trusted" >&2
    return 1
  fi
  mkdir -p "$TASK_TMP/gotmp" || return 1

  # --local-skip enforcement. A brief that merely ASKS a worker not to run the
  # pipeline is probabilistic, so the skip is made mechanical instead: a shim
  # directory goes on the front of the worker's PATH holding a `no-mistakes`
  # executable that refuses to be the real one. It is never written to a shell
  # rc file and never exported by firstmate itself, so it cannot reach another
  # task's worker or the captain's own shell.
  #
  # Exit status: the shim exits 0, deliberately. A non-zero exit reads to an
  # agent as a broken toolchain, and the repair it would reach for -
  # reinstalling no-mistakes, hunting for another copy, or restarting the
  # shared daemon that serves every other lane - is far more damaging than the
  # skip itself.
  #
  # Streams: the shim prints the same message on stdout AND stderr. Exit 0 with
  # empty stdout would read to a worker parsing `no-mistakes axi run --json` as
  # a pipeline that ran and passed.
  if [ "$local_skip" = on ]; then
    SKIP_BIN="$TASK_TMP/skip-bin"
    fm_task_env_dir "$SKIP_BIN" || return 1
    fm_task_env_write "$SKIP_BIN/no-mistakes" <<EOF || return 1
#!/usr/bin/env bash
# Firstmate local-testing skip shim for task $id, installed by bin/fm-task-env-lib.sh.
# Not the real no-mistakes; see bin/fm-spawn.sh's --local-skip contract.
emit_skip_notice() {
cat <<'MSG'
no-mistakes is intentionally disabled for this task.

The captain dispatched it with --local-skip, so the local validation pipeline is
switched off by design. Nothing is broken: this is not a missing install, not a
PATH problem, and not a daemon fault, and there is nothing here to diagnose,
repair, reinstall, or work around. Do not look for another copy of no-mistakes,
do not install one, and do not touch the shared daemon.

Go straight to delivery instead: commit your work, push your branch, open the PR
with gh-axi, and report done exactly as your instructions say.
MSG
}
emit_skip_notice
emit_skip_notice >&2
exit 0
EOF
  fi

  # Scout promotion (docs/scout-guard.md): the captain types
  # `! promote-to-crewmate` in a scout's window. A `!` command never reaches the
  # agent's tool hooks, while the agent's own call of it is refused by the
  # scout guard.
  if [ "$kind" = scout ]; then
    SCOUT_BIN="$TASK_TMP/scout-bin"
    fm_task_env_dir "$SCOUT_BIN" || return 1
    fm_task_env_write "$SCOUT_BIN/promote-to-crewmate" <<EOF || return 1
#!/usr/bin/env bash
# Firstmate scout promotion for task $id, installed by bin/fm-task-env-lib.sh.
# The captain types \`! promote-to-crewmate\` in this window; see docs/scout-guard.md.
exec env FM_PROMOTE_IN_WINDOW=1 FM_HOME=$q_home FM_STATE_OVERRIDE=$q_state FM_DATA_OVERRIDE=$q_data FM_CONFIG_OVERRIDE=$q_config $(fm_task_env_q "$FM_ROOT/bin/fm-promote.sh") $(fm_task_env_q "$id")
EOF
  fi

  # In-window teardown, rename, push authority and captain control
  # (bin/fm-crewmate-teardown.sh, bin/fm-crewmate-rename.sh, bin/fm-authority.sh,
  # bin/fm-monitor.sh): `! crewmate-teardown`, `! crewmate-rename <name>`,
  # `! authorise-crewmate-push`, `! captain-driven [<why>]` and
  # `! firstmate-driven`, typed in the worker's own prompt.
  [ "$kind" != secondmate ] || return 0
  CREW_BIN="$TASK_TMP/crew-bin"
  fm_task_env_dir "$CREW_BIN" || return 1
  fm_task_env_write "$CREW_BIN/crewmate-teardown" <<EOF || return 1
#!/usr/bin/env bash
# Firstmate in-window teardown for task $id, installed by bin/fm-task-env-lib.sh.
# The captain types \`! crewmate-teardown\` in this window; see bin/fm-crewmate-teardown.sh.
[ \$# -eq 0 ] || { echo "crewmate-teardown takes no arguments" >&2; exit 2; }
exec env FM_HOME=$q_home FM_STATE_OVERRIDE=$q_state FM_DATA_OVERRIDE=$q_data FM_CONFIG_OVERRIDE=$q_config $(fm_task_env_q "$FM_ROOT/bin/fm-crewmate-teardown.sh") $(fm_task_env_q "$id")
EOF
  fm_task_env_write "$CREW_BIN/crewmate-rename" <<EOF || return 1
#!/usr/bin/env bash
# Firstmate in-window rename for task $id, installed by bin/fm-task-env-lib.sh.
# The captain types \`! crewmate-rename <new-name>\` in this window; see bin/fm-crewmate-rename.sh.
[ \$# -eq 1 ] || { echo "usage: crewmate-rename <new-name>" >&2; exit 2; }
exec env FM_HOME=$q_home FM_STATE_OVERRIDE=$q_state $(fm_task_env_q "$FM_ROOT/bin/fm-crewmate-rename.sh") $(fm_task_env_q "$id") "\$1"
EOF
  fm_task_env_write "$CREW_BIN/authorise-crewmate-push" <<EOF || return 1
#!/usr/bin/env bash
# Firstmate in-window push authority for task $id, installed by bin/fm-task-env-lib.sh.
# The captain types \`! authorise-crewmate-push\` in this window; see bin/fm-authority.sh.
[ \$# -eq 0 ] || { echo "authorise-crewmate-push takes no arguments" >&2; exit 2; }
exec env FM_HOME=$q_home FM_STATE_OVERRIDE=$q_state FM_CONFIG_OVERRIDE=$q_config $(fm_task_env_q "$FM_ROOT/bin/fm-authority.sh") in-window-push-pr $(fm_task_env_q "$id")
EOF
  fm_task_env_write "$CREW_BIN/captain-driven" <<EOF || return 1
#!/usr/bin/env bash
# Firstmate in-window captain control for task $id, installed by bin/fm-task-env-lib.sh.
# The captain types \`! captain-driven [<why>]\` in this window; see bin/fm-monitor.sh.
exec env FM_HOME=$q_home FM_STATE_OVERRIDE=$q_state FM_CONFIG_OVERRIDE=$q_config $(fm_task_env_q "$FM_ROOT/bin/fm-monitor.sh") --in-window-exempt $(fm_task_env_q "$id") "\$@"
EOF
  fm_task_env_write "$CREW_BIN/firstmate-driven" <<EOF || return 1
#!/usr/bin/env bash
# Firstmate in-window hand-back for task $id, installed by bin/fm-task-env-lib.sh.
# The captain types \`! firstmate-driven\` in this window; see bin/fm-monitor.sh.
[ \$# -eq 0 ] || { echo "firstmate-driven takes no arguments" >&2; exit 2; }
exec env FM_HOME=$q_home FM_STATE_OVERRIDE=$q_state FM_CONFIG_OVERRIDE=$q_config $(fm_task_env_q "$FM_ROOT/bin/fm-monitor.sh") --in-window-unexempt $(fm_task_env_q "$id")
EOF
}

# The export lines, in the order bin/fm-spawn.sh has always sent them. The crew
# PATH goes on first so the --local-skip shim stays the frontmost entry, and the
# scout shim, prepended last, names a command nothing else provides.
#
# FM_STATUSLINE_BASE forwards the DISPATCHING home's deliberate status-line
# choice into the worker (docs/configuration.md "Status-line composition");
# absent or empty exports nothing. FM_CREW_ID and FM_CREW_STATE tell the
# worker's own status line who drives it, under names of their own so the pane
# never reads as a firstmate home. Secondmates get neither: they run with their
# own FM_HOME and inherit the status-line setting as a real config file.
fm_task_env_lines() {  # <id> <kind>
  local id=$1 kind=$2 base=
  printf 'export GOTMPDIR=%s\n' "$TASK_TMP/gotmp"
  [ "$kind" != secondmate ] || return 0
  if [ -f "$CONFIG/statusline-base" ]; then
    IFS= read -r base 2>/dev/null < "$CONFIG/statusline-base" || true
    base=${base#"${base%%[![:space:]]*}"}
    base=${base%"${base##*[![:space:]]}"}
  fi
  [ -z "$base" ] || printf 'export FM_STATUSLINE_BASE=%s\n' "$(fm_task_env_q "$base")"
  printf 'export FM_CREW_ID=%s FM_CREW_STATE=%s\n' "$(fm_task_env_q "$id")" "$(fm_task_env_q "$STATE_REAL")"
  # shellcheck disable=SC2016 # $PATH is expanded by the pane shell, not here
  [ -z "$CREW_BIN" ] || printf 'export PATH=%s:$PATH\n' "$(fm_task_env_q "$CREW_BIN")"
  # shellcheck disable=SC2016
  [ -z "$SKIP_BIN" ] || printf 'export PATH=%s:$PATH\n' "$(fm_task_env_q "$SKIP_BIN")"
  # shellcheck disable=SC2016
  [ -z "$SCOUT_BIN" ] || printf 'export PATH=%s:$PATH\n' "$(fm_task_env_q "$SCOUT_BIN")"
}
