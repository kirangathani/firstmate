#!/usr/bin/env bash
# Single owner of firstmate SESSION-LOCK ownership resolution.
#
# state/.lock is the SESSION lock: it records the harness process of the one
# firstmate session that controls this home's fleet.
# state/.watch.lock is a different lock with a confusingly similar name: it is
# the watcher singleton (a symlink to an owner directory) owned by
# bin/fm-wake-lib.sh, and it only decides which PROCESS is the single watcher.
# Nothing in this file reads, writes, or reasons about the watcher singleton.
# Conflating the two has already produced one wrong analysis; keep them apart.
#
# Every caller that must answer "does THIS process's session control the fleet?"
# resolves it here and nowhere else: bin/fm-lock.sh (including its `ownership`
# subcommand, which is how the OpenCode and Pi adapters ask), bin/fm-watch-arm.sh,
# bin/fm-watch-checkpoint.sh, bin/fm-codex-relay.sh, bin/fm-turnend-guard.sh,
# bin/fm-continuity-pretool-check.sh, bin/fm-sessionstart-nudge.sh, and
# bin/fm-statusline.sh.
# Four near-identical private copies of this walk are what let the Claude path
# drift into arming a watcher for a home a different session owned.
#
# Sourcing has no side effects: no state directory is created, nothing is
# written, and no lock is acquired.

# Ownership is resolved by ANCESTRY, never by the immediate parent: a watcher
# sits at least three shell levels below its session (verified live:
# watcher <- bash <- bash <- claude), so a parent-only check would fail for every
# harness. Eight parents is the depth the adapters and docs/sessionstart-nudge.md
# already record.
FM_SESSION_LOCK_ANCESTRY_DEPTH=${FM_SESSION_LOCK_ANCESTRY_DEPTH:-8}

# Known harness command names; extend when a new adapter is verified.
# The same list in two forms, because the two questions are different. The regex
# matches a BASENAME and is deliberately loose, which is the acquire rule this
# library has always applied. The name list is for the exact directory-component
# test in fm_session_path_is_harness, where a loose match would accept `.claude`,
# the config directory every tool shell's arguments mention.
FM_SESSION_HARNESS_RE='claude|codex|opencode|grok|^pi$'
FM_SESSION_HARNESS_NAMES='claude codex opencode grok pi'

# Environment variables in which a harness advertises the pid of the process
# running THIS session, in the order they are consulted. Claude Code sets
# CLAUDE_PID in every process it spawns for a session - tool shells, hooks, and
# the status line - which is how a session can name its own process even when no
# ancestor of it is recognisable by name. Extend this list only when another
# harness's marker has been VERIFIED; .agents/skills/harness-adapters owns the
# evidence.
#
# A marker is never believed on its own. It can be inherited STALE by a process
# the harness did not spawn: a tmux server started by one session hands its
# CLAUDE_PID to every pane opened later, including panes belonging to a
# different session (verified 2026-09-15, scout report section 2.1). Every read
# of it goes through fm_session_marker_names_pid below.
FM_SESSION_HARNESS_PID_ENV='CLAUDE_PID'

# --- process start-tick identity ---------------------------------------------
# The kernel's own start time for a pid, in clock ticks since boot. It is the
# same identity the watcher singleton already uses through bin/fm-wake-lib.sh's
# fm_pid_identity, which sources THIS file so there is exactly one definition.
# The dependency runs one way only (wake lib -> session lock lib) because this
# file must stay side-effect free on source: bin/fm-statusline.sh sources it on
# every status-line render and must never create state/.
#
# Ticks are Linux-only (/proc). Every caller here treats them as OPTIONAL, on
# both the writing and the matching side, so a host without /proc resolves
# ownership exactly as before.

# Parse field 22 (starttime, clock ticks since boot) out of one /proc/<pid>/stat
# line. Field 2 (comm) is parenthesized and may itself contain spaces or
# parentheses, which shifts every positional field, so counting from the left is
# unsafe. Split on the LAST ')' instead: the remainder is field 3 onward, which
# makes field 22 that remainder's 20th whitespace-separated token.
fm_pid_parse_start_ticks() {
  local line=$1 rest fields
  [ -n "$line" ] || return 1
  rest=${line##*)}
  [ "$rest" != "$line" ] || return 1
  IFS=' ' read -r -a fields <<< "$rest"
  [ "${#fields[@]}" -ge 20 ] || return 1
  case "${fields[19]}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf '%s\n' "${fields[19]}"
}

fm_pid_start_ticks() {
  local pid=$1 line=
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  # stderr is redirected BEFORE the input redirect so that a dead pid's missing
  # stat file fails silently: redirections apply left to right, so the usual
  # trailing 2>/dev/null would arrive too late to swallow the open failure.
  # The trailing `|| true` keeps a missing stat file from tripping a caller's
  # errexit; the parser's own validation is what actually gates the result.
  IFS= read -r line 2>/dev/null < "/proc/$pid/stat" || true
  fm_pid_parse_start_ticks "$line"
}

# One parent hop. Prints the parent pid, or fails at pid 1, an unknown pid, or
# any unparseable ps output.
fm_pid_parent() {
  local pid=$1 parent
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  parent=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
  case "$parent" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$parent" -gt 1 ] || return 1
  printf '%s\n' "$parent"
}

# True when $1 is $2 (default: this script's own pid) or one of its ancestors,
# walking at most $3 (default FM_SESSION_LOCK_ANCESTRY_DEPTH) parents.
fm_pid_ancestry_contains() {
  local target=$1 pid=${2:-$$} depth=${3:-$FM_SESSION_LOCK_ANCESTRY_DEPTH} i=0
  case "$target" in
    ''|*[!0-9]*) return 1 ;;
  esac
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  while [ "$i" -lt "$depth" ]; do
    [ "$pid" = "$target" ] && return 0
    pid=$(fm_pid_parent "$pid") || return 1
    i=$((i + 1))
  done
  [ "$pid" = "$target" ]
}

# --- the harness's own claim about which process runs this session ------------
# ONE validated reader for every marker in FM_SESSION_HARNESS_PID_ENV, used by
# both the finder (fm_session_harness_pid) and the ownership resolver
# (fm_session_lock_ownership), so a marker cannot be trusted on one path and
# distrusted on the other.
#
# True when a marker names pid $1, walking ancestry from $2 (default: this
# process). A marker is believed only when all four hold:
#   - it is numeric;
#   - it names the pid asked about;
#   - that pid is alive;
#   - that pid is a harness, and is this process or one of its ancestors.
# The last two are what make a stale inherited marker harmless. Dropping the
# ancestry check would make this cheaper - the marker alone would answer the
# question with no ps forks at all - but it would also let a pane that merely
# INHERITED another session's CLAUDE_PID claim ownership of that session's home,
# which is the split brain this whole change exists to remove.
fm_session_marker_names_pid() {
  local target=$1 start=${2:-$$} var value
  case "$target" in
    ''|*[!0-9]*) return 1 ;;
  esac
  for var in $FM_SESSION_HARNESS_PID_ENV; do
    value=${!var:-}
    case "$value" in
      ''|*[!0-9]*) continue ;;
    esac
    [ "$value" = "$target" ] || continue
    kill -0 "$value" 2>/dev/null || continue
    fm_session_pid_is_harness "$value" || continue
    fm_pid_ancestry_contains "$value" "$start" || continue
    return 0
  done
  return 1
}

# The pid a validated marker names, walking ancestry from $1, or failure when no
# marker is set, or none of them survives validation.
fm_session_marker_harness_pid() {
  local start=${1:-$$} var value
  for var in $FM_SESSION_HARNESS_PID_ENV; do
    value=${!var:-}
    if fm_session_marker_names_pid "$value" "$start"; then
      printf '%s\n' "$value"
      return 0
    fi
  done
  return 1
}

# --- what counts as a harness process ----------------------------------------
# ONE predicate, used by both halves of this library: fm_session_harness_pid,
# which finds the pid to RECORD, and fm_session_lock_holder_is_harness, which
# judges the pid already recorded. They used to disagree, and both were wrong in
# opposite directions. The finder matched `basename(comm)` only, so it could not
# see a Claude Code session launched by its own daemon, whose processes run the
# VERSIONED binary directly and are therefore named `2.1.273` rather than
# `claude`; on 2026-09-15 that left a home with no way to re-acquire its own lock
# from inside the session. The judge grepped the harness regex over the whole
# `ps -o args=` line, so any bash tool shell - whose arguments name
# `~/.claude/shell-snapshots/...` - read as a live harness.
#
# A process is a harness when any of these holds:
#   - basename(comm) matches FM_SESSION_HARNESS_RE, the rule the finder already
#     applied, kept unchanged;
#   - basename(argv0), or basename of /proc/<pid>/exe, matches it;
#   - a DIRECTORY component of argv0 or of exe is EXACTLY a harness name, which
#     is the versioned install layout ~/.local/share/claude/versions/<version>;
#   - comm is a bare interpreter (node, python) and argv[1], the script it runs,
#     satisfies either path rule above.
# The substring grep over the whole argument line is gone deliberately: it is
# what made a tool shell readable as a harness, and nothing replaces it.
#
# Residual false-positive surface: a process whose executable or script lives
# under a directory named exactly `claude`, `codex`, `opencode`, `grok`, or `pi`,
# AND that sits in the ancestry of a firstmate shell. Ancestors are shells,
# terminal multiplexers, init, and harnesses, so that is accepted.

# True when basename $1 is a harness command name.
fm_session_name_is_harness() {
  printf '%s' "$1" | grep -qE "$FM_SESSION_HARNESS_RE"
}

# True when path $1 names a harness, either by its basename or because one of
# its directory components is exactly a harness name. Wrapping the path in
# slashes makes the first and last components testable with the one pattern, and
# requiring the slashes is what keeps `.claude` from matching `claude`.
fm_session_path_is_harness() {
  local path=$1 name
  [ -n "$path" ] || return 1
  fm_session_name_is_harness "${path##*/}" && return 0
  for name in $FM_SESSION_HARNESS_NAMES; do
    case "/$path/" in
      */"$name"/*) return 0 ;;
    esac
  done
  return 1
}

# True when pid $1 is a harness process. Liveness is NOT part of this answer;
# callers that need it ask separately, because a dead pid and a live non-harness
# are different verdicts to them.
fm_session_pid_is_harness() {
  local pid=$1 comm args exe rest
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
  [ -n "$comm" ] || return 1
  fm_session_name_is_harness "${comm##*/}" && return 0
  args=$(ps -o args= -p "$pid" 2>/dev/null)
  fm_session_path_is_harness "${args%% *}" && return 0
  # /proc/<pid>/exe is the kernel's own answer and is readable for a same-user
  # process whatever its comm says. A versions directory pruned by a later
  # upgrade leaves a ` (deleted)` suffix on the link, which must come off before
  # the path is read.
  exe=$(readlink "/proc/$pid/exe" 2>/dev/null)
  exe=${exe% (deleted)}
  fm_session_path_is_harness "$exe" && return 0
  # Bare interpreter: the harness is the SCRIPT it runs, which is argv[1].
  case "${comm##*/}" in
    *node*|*python*)
      rest=${args#* }
      [ "$rest" != "$args" ] || return 1
      fm_session_path_is_harness "${rest%% *}" && return 0
      ;;
  esac
  return 1
}

# --- the session lock file ---------------------------------------------------
# state/.lock format:
#   line 1  holder pid          (required)
#   line 2  holder start ticks  (optional; absent on a non-Linux writer and on
#                                every lock written before this format existed)
# Line 1 stays a bare pid so bin/fm-session-start.sh's `sed -n '1p'` comparison
# and every fixture that writes one bare pid keep working unchanged.

FM_SESSION_LOCK_PID=
FM_SESSION_LOCK_TICKS=

# Read $1/.lock into FM_SESSION_LOCK_PID and FM_SESSION_LOCK_TICKS. Fails when
# the lock is absent, unreadable, empty, non-numeric, or names pid 0/1 (never a
# real harness); an unparseable second line simply leaves the ticks empty.
#
# Validation is on the PARSED VALUES, never on read's exit status: a lock whose
# final line carries no trailing newline still assigns the variable while read
# reports failure, and reading that as "no lock" would make bin/fm-watch-arm.sh
# arm over a live rival owner - the exact case the gate exists to stop.
fm_session_lock_read() {
  local state=$1 pid='' ticks=''
  FM_SESSION_LOCK_PID=
  FM_SESSION_LOCK_TICKS=
  # stderr is redirected BEFORE the input redirect: redirections apply left to
  # right, so a trailing 2>/dev/null would arrive too late to swallow the open
  # failure for an absent lock (the same trap bin/fm-wake-lib.sh documents).
  {
    IFS= read -r pid
    IFS= read -r ticks
  } 2>/dev/null < "$state/.lock" || true
  pid=${pid//[[:space:]]/}
  ticks=${ticks//[[:space:]]/}
  case "$pid" in
    ''|*[!0-9]*|0|1) return 1 ;;
  esac
  case "$ticks" in
    *[!0-9]*) ticks= ;;
  esac
  FM_SESSION_LOCK_PID=$pid
  FM_SESSION_LOCK_TICKS=$ticks
  return 0
}

# Record pid $2 as the holder of $1/.lock, with its start ticks when the kernel
# offers them. This is the only writer of the format the readers above parse.
#
# The write lands through a temporary file in the SAME directory plus a rename,
# never a truncate in place, because a reader that lands inside a truncate-then-
# write window reads a short file, fm_session_lock_read rejects it, and ownership
# resolves `missing` for a lock that is perfectly healthy a moment either side.
# That used to be harmless - the next read self-corrected - but a `missing`
# verdict now makes bin/fm-watch.sh re-acquire and, when no live session sits
# above it, stand supervision down, so a torn read became a way to lose the
# fleet rather than a blip. A rename within one directory is atomic, so every
# reader sees the old holder or the new one and never a half-written file.
fm_session_lock_write() {
  local state=$1 pid=$2 ticks tmp
  tmp=$state/.lock.tmp.${BASHPID:-$$}
  if ticks=$(fm_pid_start_ticks "$pid"); then
    printf '%s\n%s\n' "$pid" "$ticks" > "$tmp" || { rm -f "$tmp"; return 1; }
  else
    printf '%s\n' "$pid" > "$tmp" || { rm -f "$tmp"; return 1; }
  fi
  mv -f "$tmp" "$state/.lock" || { rm -f "$tmp"; return 1; }
}

# True when live pid $1 is still the process whose start ticks were recorded as
# $2. A LEGACY pid-only lock (no recorded ticks) and a host with no /proc both
# match on the pid alone, exactly as before: ticks are optional on both sides and
# resolution never fails because they are unavailable. That legacy shape CANNOT
# detect pid reuse, which is why fm_session_lock_write records ticks now.
fm_session_lock_identity_matches() {
  local pid=$1 recorded=${2:-} current
  [ -n "$recorded" ] || return 0
  current=$(fm_pid_start_ticks "$pid") || return 0
  [ "$current" = "$recorded" ]
}

# Resolve this process's relationship to the session lock in state dir $1,
# starting the ancestry walk at $2 (default: this script's own pid). Always
# exits 0 and prints exactly one word:
#   owned   - the recorded holder is this process or one of its ancestors
#   other   - a different, still-live session holds the lock
#   missing - no lock, an unreadable or malformed lock, a dead holder, or a
#             holder pid the kernel says is a DIFFERENT process than the one
#             that took the lock
# Identity is checked first, then ancestry, then liveness. A recycled pid (after
# a reboot, state/ is not tmpfs and the lock survives) therefore reads as
# missing, so the arm arms with its announced notice and the blind-turn alarm
# still fires, instead of the two combining into a silently unsupervised home.
# Refusal for a genuinely live rival is unchanged.
fm_session_lock_ownership() {
  local state=$1 start=${2:-$$} holder ticks
  fm_session_lock_read "$state" || { printf 'missing\n'; return 0; }
  holder=$FM_SESSION_LOCK_PID
  ticks=$FM_SESSION_LOCK_TICKS
  if ! fm_session_lock_identity_matches "$holder" "$ticks"; then
    printf 'missing\n'
    return 0
  fi
  # There is deliberately NO marker shortcut here, though a marker naming the
  # holder looks like one. Validating it means asking whether the marker is in
  # this process's ancestry, and the marker would BE the holder, so the question
  # is character-for-character the walk on the next line: the branch could only
  # ever answer owned where that walk already does, at the cost of two extra
  # process reads on the hottest path in this library. An UNVALIDATED marker
  # would be cheaper and would answer more often, which is exactly the problem -
  # it would hand a pane that merely inherited another session's CLAUDE_PID the
  # verdict `owned` for that session's home. The marker earns its place on the
  # acquisition side (fm_session_harness_pid), where the question is "which pid
  # should I record?" rather than "is this recorded pid mine?".
  if fm_pid_ancestry_contains "$holder" "$start"; then
    printf 'owned\n'
    return 0
  fi
  if kill -0 "$holder" 2>/dev/null; then
    printf 'other\n'
  else
    printf 'missing\n'
  fi
}

# Convenience predicate for callers that only care about the owned case.
fm_session_lock_owned() {
  [ "$(fm_session_lock_ownership "$@")" = owned ]
}

# --- acquisition-side helpers (bin/fm-lock.sh) -------------------------------
# Acquiring writes the HARNESS pid found by walking the shell's ancestry, which
# lives as long as the firstmate session - unlike the transient subshell pid of
# any one tool call, which is dead moments after it is written. Both helpers here
# decide what a harness is through fm_session_pid_is_harness above, so the finder
# and the judge cannot drift apart again.

# Walk up from $1 (default: this process) and return the NEAREST harness. Nearest
# matters: the incident's chain had a `claude`-comm daemon above the session's own
# two version-named processes, and recording the daemon is what made ownership
# depend on a process Claude Code restarts on every auto-update.
fm_session_harness_pid() {
  local pid=${1:-$$} i=0 found
  # Fast path: the harness's own marker, validated. It is consulted before the
  # walk because it is independent of how the harness process happens to be
  # NAMED: the incident's session processes were called `2.1.272`, and a future
  # launch shape could be unrecognisable to the predicate below while the marker
  # still identifies the session exactly. The walk remains the answer for every
  # harness that sets no marker.
  # The local is deliberately not called `marker`: bin/fm-wake-lib.sh carries a
  # `# shellcheck source=` directive for this library, so shellcheck follows the
  # chain into here from files that source fm-wake-lib.sh inside a subshell, and
  # a name shared with one of THEIR variables is reported against them. A local
  # called `marker` here put three SC2031 findings on tests/fm-afk-launch.test.sh,
  # a file this change never touched.
  if found=$(fm_session_marker_harness_pid "$pid"); then
    printf '%s\n' "$found"
    return 0
  fi
  while [ "$i" -lt "$FM_SESSION_LOCK_ANCESTRY_DEPTH" ]; do
    if fm_session_pid_is_harness "$pid"; then
      printf '%s\n' "$pid"
      return 0
    fi
    pid=$(fm_pid_parent "$pid") || return 1
    i=$((i + 1))
  done
  return 1
}

# True when $1 is a live process that still looks like a harness AND still
# matches the start ticks recorded as $2 (optional). Acquisition applies the same
# start-tick identity fm_session_lock_ownership applies, so the two halves of
# this library cannot disagree about whether one lock file is stale.
fm_session_lock_holder_is_harness() {
  local pid=$1 recorded=${2:-}
  kill -0 "$pid" 2>/dev/null || return 1
  fm_session_lock_identity_matches "$pid" "$recorded" || return 1
  fm_session_pid_is_harness "$pid"
}

# --- describing the holder ----------------------------------------------------
# Every surface that has to explain a refusal says the same thing about the same
# holder, so the description and the remedy are each written once here and quoted
# nowhere: bin/fm-lock.sh's acquire refusal and `status` today, and the arm,
# checkpoint, watcher, and status-line surfaces as they adopt them.
# Both are READ-ONLY: they fork ps, and never write, create state, or acquire.

# Describe lock holder $1, judged against the start ticks recorded as $2 when
# the lock carries them. Prints one line:
#   pid <N> (<comm>, argv0 <word>, started <lstart>, <alive|dead|reused>,
#            <is|is not> an ancestor of this process)
# A field the kernel cannot answer for - every one of them, for a dead pid - is
# left out rather than printed empty. `reused` is a live pid whose start ticks
# are not the ones recorded, which is a stale lock rather than a live rival, and
# naming it is the difference `status` could not report before.
fm_session_lock_describe_holder() {
  local pid=$1 recorded=${2:-} comm args started liveness part out=''
  local parts=()
  case "$pid" in
    ''|*[!0-9]*) printf 'an unreadable holder pid\n'; return 0 ;;
  esac
  comm=$(ps -o comm= -p "$pid" 2>/dev/null | tr -d '[:space:]')
  args=$(ps -o args= -p "$pid" 2>/dev/null)
  # LC_ALL=C so the start time reads the same for every operator and in every log.
  started=$(LC_ALL=C ps -o lstart= -p "$pid" 2>/dev/null)
  started=$(printf '%s' "$started" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  [ -n "$comm" ] && parts+=("$(basename "$comm")")
  [ -n "$args" ] && parts+=("argv0 ${args%% *}")
  [ -n "$started" ] && parts+=("started $started")
  if ! kill -0 "$pid" 2>/dev/null; then
    liveness=dead
  elif ! fm_session_lock_identity_matches "$pid" "$recorded"; then
    liveness=reused
  else
    liveness=alive
  fi
  parts+=("$liveness")
  if fm_pid_ancestry_contains "$pid"; then
    parts+=("is an ancestor of this process")
  else
    parts+=("is not an ancestor of this process")
  fi
  for part in "${parts[@]}"; do
    if [ -n "$out" ]; then out="$out, "; fi
    out="$out$part"
  done
  printf 'pid %s (%s)\n' "$pid" "$out"
}

# The remedy printed after the description wherever a live holder that is not
# this session blocks the caller. One owner so that a new sanctioned recovery
# path reaches every surface at once.
# It names the holder's pid because `take-over` refuses every other pid, so a
# remedy that did not carry it would not be runnable as printed. A caller with no
# pid to give still gets the first half rather than an uncompletable command.
fm_session_lock_remedy() {  # <holder pid>
  local pid=${1:-}
  case "$pid" in
    ''|*[!0-9]*)
      printf 'end that session and rerun bin/fm-session-start.sh here\n'
      return 0
      ;;
  esac
  printf 'end that session and rerun bin/fm-session-start.sh here, or, if you are certain it is not managing this fleet, bin/fm-lock.sh take-over %s (captain only)\n' "$pid"
}
