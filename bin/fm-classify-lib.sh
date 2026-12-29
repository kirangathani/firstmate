#!/usr/bin/env bash
# Shared wake classifier: the common source of truth for captain-relevant status
# tests, declared-external-wait vocabulary, and the working/paused absorb
# classification that makes no-verb signal and stale-pane wakes safe to absorb.
# Sourced by BOTH the always-on watcher
# (bin/fm-watch.sh) and the away-mode daemon (bin/fm-supervise-daemon.sh) so the
# overlapping triage policy lives in one place instead of two copies that can
# drift apart.
#
# Most functions are pure, side-effect-free reads of status files: each takes
# what it needs as arguments and touches no globals beyond the optional
# FM_CAPTAIN_RE override. Consumers layer their own dedup/marker state on top (the
# daemon keeps its escalation-digest seen-markers; the watcher keeps its .seen-*
# signatures).
#
# The one exception is the absorb classification (crew_absorb_class and its
# working/paused wrappers). It is NOT a pure status-file read: it reuses
# bin/fm-crew-state.sh, which may make a bounded no-mistakes call, to decide
# whether a crew that just stopped its turn or went stale is working, deliberately
# paused, or neither. Callers run it ONLY on no-verb signal handling and first
# sighting of a stale hash, never on every wake, so the per-wake triage stays
# cheap.

# Directory of this library, used to locate the sibling fm-crew-state.sh reader.
# Resolved at source time from BASH_SOURCE so it works whether sourced by a
# bin/ script (which sets its own SCRIPT_DIR) or directly by a test.
_FM_CLASSIFY_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd 2>/dev/null)" || _FM_CLASSIFY_LIB_DIR="."

# The crew current-state reader used for the "provably working" decision.
# Overridable so tests can stub the run-step/pane verdict without a real worktree
# or no-mistakes install; absent, it points at the real sibling script.
FM_CREW_STATE_BIN="${FM_CREW_STATE_BIN:-$_FM_CLASSIFY_LIB_DIR/fm-crew-state.sh}"

# Captain-relevant status verbs. A status line carrying any of these is work
# firstmate must see. Lines without these verbs are no-verb signals: the watcher
# absorbs them only with positive provably-working evidence, while the daemon uses
# its away-mode classification. FM_CAPTAIN_RE overrides the whole set when a home
# needs a custom verb vocabulary; absent, this default applies.
FM_CLASSIFY_CAPTAIN_RE_DEFAULT='done:|needs-decision:|blocked:|failed:|PR ready|checks green|ready in branch|merged'

# The deliberate-external-wait verb. A crew (or firstmate steering it) appends
#   paused: <reason>
# to declare it is intentionally idling on a KNOWN external dependency - an
# upstream release, a vendor rate-limit reset, a scheduled window. Unlike
# `blocked:` (stuck, firstmate must help) an idle `paused:` pane is EXPECTED, so
# the stale path absorbs it instead of escalating a possible wedge. It is
# deliberately NOT in the captain-relevant set above: a pause is a "stop
# wedge-nagging this idle pane" signal, not work to keep surfacing. This constant
# is the ONE definition of the verb; both the watcher and the daemon read it here
# (status_is_paused) rather than hardcoding the literal, so the vocabulary cannot
# drift between the two consumers. FM_CLASSIFY_PAUSED_VERB overrides it.
FM_CLASSIFY_PAUSED_VERB_DEFAULT='paused'

# Bounded re-surface cadence for a declared pause or a dead-agent captain hold.
# Far longer than the wedge threshold (FM_STALE_ESCALATE_SECS, default 240s), it
# avoids nagging a deliberate wait while ensuring a forgotten hold cannot rot
# invisibly - it re-surfaces once for a recheck every window. One hour by default;
# both consumers read FM_PAUSE_RESURFACE_SECS with this default so the cadence has
# one owner.
# shellcheck disable=SC2034 # Read by the watcher and daemon (fm-watch.sh, fm-supervise-daemon.sh), not this lib.
FM_PAUSE_RESURFACE_SECS_DEFAULT=3600

# Seconds between watcher poll cycles: the watcher's own loop cadence
# (bin/fm-watch.sh's sleep), and the unit every "younger or older than one
# cycle" judgement elsewhere is measured in. A detached subprocess that has
# outlived a poll cycle is doing real work rather than rendering a status line
# (bin/fm-crew-state.sh), and a liveness beacon younger than one cycle belongs to
# a watcher that was beating normally right up to the moment it exited
# (fm_watcher_takeover_pending, bin/fm-wake-lib.sh). Those three readings must
# agree, so the number is defined here once and read from here by all of them.
# FM_POLL overrides it, and may be fractional for tests that want a fast loop -
# every integer-arithmetic consumer coerces it for itself.
FM_WATCH_POLL_SECS_DEFAULT=15
# shellcheck disable=SC2034 # Read by the watcher, the state reader, and the turn-end guard, not this lib.
FM_WATCH_POLL_SECS=${FM_POLL:-$FM_WATCH_POLL_SECS_DEFAULT}
# The same cadence as a whole number of seconds, for the consumers that compare
# it with `[ ... -lt ... ]`. Test loops legitimately set a sub-second FM_POLL
# (FM_POLL=0.2 in tests/fm-watcher-lock.test.sh), and shell arithmetic aborts on
# that, so the fractional part is dropped and the result floored at one second -
# the smallest window that can mean anything, and the safe direction for both
# consumers, since a shorter window absorbs less.
FM_WATCH_POLL_SECS_INT=${FM_WATCH_POLL_SECS%%.*}
case "$FM_WATCH_POLL_SECS_INT" in
  ''|*[!0-9]*|0) FM_WATCH_POLL_SECS_INT=1 ;;
esac

# The resolution verb and durable-backlog-transfer verb that CLOSE a keyed
# status decision opened by needs-decision or blocked. See status_open_decisions
# below for the status-fold contract. The transfer verb is written only after
# fm-decision-hold.sh has verified the corresponding captain-held backlog item.
FM_CLASSIFY_RESOLVE_VERB_DEFAULT='resolved'
FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT='captain-held'

# Return the last non-blank line of a status file (empty if missing/blank).
last_status_line() {
  local f=$1
  [ -e "$f" ] || return 0
  grep -v '^[[:space:]]*$' "$f" 2>/dev/null | tail -1
}

# 0 if the given (last) status line matches a captain-relevant verb.
status_is_captain_relevant() {
  local line=$1 verb
  [ -n "$line" ] || return 1
  status_is_paused "$line" && return 1
  if [ -z "${FM_CAPTAIN_RE+x}" ]; then
    verb=$(status_line_verb "$line")
    case "$verb" in
      done|needs-decision|blocked|failed) return 0 ;;
    esac
  fi
  printf '%s' "$line" | grep -qiE "${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT}"
}

# 0 if a status line's leading verb is the pause verb (paused: <reason>). A pure
# read of the line itself, so the daemon's classify_stale can reuse the last line
# it already read without a fm-crew-state.sh call. Matches only the verb before the
# first colon, so a reason mentioning "paused" elsewhere does not false-match.
status_is_paused() {  # <status-line>
  local line=$1 verb
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  [ "$verb" = "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}" ]
}

# 0 if a status line declares either an external-wait pause or a verified
# captain-held transfer.
# Both declarations can intentionally leave an exited crew's endpoint idle, so
# the watcher applies its bounded pause cadence when agent death confirms that
# no live decision gate is being silenced.
status_is_paused_or_captain_held() {  # <status-line>
  local line=$1 verb
  status_is_paused "$line" && return 0
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  [ "$verb" = "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}" ]
}

# --- durable keyed decisions ------------------------------------------------
#
# The status stream is an append-only EVENT log. Reading it last-event-wins
# (last_status_line above) cannot represent "an earlier decision is still open
# after a later, unrelated event": a subsequent done/paused/working line silently
# masks a still-open needs-decision. status_open_decisions is the ONE authoritative
# statement of the status-fold contract that fixes this - a needs-decision/blocked
# line OPENS a keyed decision, and only an explicit resolution or a verified
# captain-held backlog transfer referencing that key CLOSES it; a later unrelated
# terminal line never clears an open captain decision.
#
# Decision key grammar (backward-compatible with the existing "<verb>: <note>"
# format): an OPTIONAL "[key=<slug>]" token sits between the verb and the colon,
#   needs-decision [key=api-shape]: <summary>
#   resolved       [key=api-shape]: <how it was decided>
# A line with no token uses the key "default", preserving the historical
# one-open-decision-per-task behavior (a bare "resolved:" closes "default").
# The three parsers are pure reads of a single line; the verb parser strips any
# key token before the colon so the leading word is recovered cleanly.
#
# THE TOKEN IS ALSO ACCEPTED IMMEDIATELY AFTER THE COLON,
#   needs-decision: [key=api-shape] <summary>
# because that is the form real workers emit. bin/fm-brief.sh's status protocol
# shows the line as "resolved: {how it was decided}" and then says to "add the
# same [key=<slug>]" without naming a position, so both spellings are in the
# wild. Measured consequence of parsing only the pre-colon form (2026-09-14,
# state/eln-location-no-project-l3.status and state/eln-live-comments-a1.status):
# every keyed line in both logs collapsed to "default", so a resolution of one
# decision closed an unrelated open one, status_open_decisions folded to EMPTY,
# and two captain requests sat unanswered for 50 minutes with no alarm. Only the
# token at the very start of the note is read, so a key-shaped string deeper in a
# summary cannot re-key the line.
#
# THE OPTIONAL REPORT-TIME PREFIX. A status line MAY begin with the epoch
# SECONDS at which it was written, as a leading "[t=<digits>] " token:
#
#   [t=1789580411] needs-decision [key=api-shape]: which shape?
#
# This is the ONE statement of that token's grammar, and bin/fm-brief.sh's
# status protocol is the template crews copy. The time is there so firstmate's
# own records can say how long it took to answer a crew, which nothing before
# this could derive; docs/configuration.md's "Self-latency ledger" section is
# what reads it. It sits BEFORE the verb rather than after the note because the
# note is the only free-text cell on the line, and a trailing field would have
# to be delimited out of arbitrary prose; epoch seconds carry no colon, so a
# leading token also cannot disturb the "<verb>: <note>" split below.
#
# BOTH FORMS ARE PERMANENTLY VALID, not a migration. Every status file on disk
# when the token was introduced is untimestamped, live tasks keep appending to
# those same files, and a crew that copies the template imperfectly still has to
# be understood. So an absent token is normal and simply means the report time
# is unknown - never an error, never a reason to drop the line. A token that is
# not exactly "[t=" digits "]" is not a time prefix at all and is left in the
# body untouched, so a note that happens to start with a bracket is unharmed.
#
# Every parser below reads the BODY, so the token is invisible to the verb, the
# note, the decision key, and the folds. Consumers outside this library that
# match a status line themselves must accept both forms; bin/fm-pr-poll.sh is
# the only one, because it is a standalone static poll that cannot source this.
_FM_STATUS_T=
_FM_STATUS_BODY=
_fm_status_split_time() {  # <status-line> -> sets _FM_STATUS_T, _FM_STATUS_BODY
  local line=$1 tok rest
  line=${line#"${line%%[![:space:]]*}"}
  _FM_STATUS_T=
  _FM_STATUS_BODY=$line
  case "$line" in \[t=*\]*) ;; *) return 0 ;; esac
  tok=${line#\[t=}
  rest=${tok#*\]}
  tok=${tok%%\]*}
  case "$tok" in ''|*[!0-9]*) return 0 ;; esac
  _FM_STATUS_T=$tok
  _FM_STATUS_BODY=${rest#"${rest%%[![:space:]]*}"}
}
# The epoch seconds a status line reports it was written at, or empty when the
# line carries no time prefix. Pure read; no fork.
status_line_epoch() {  # <status-line> -> epoch seconds, or empty
  _fm_status_split_time "$1"
  printf '%s' "$_FM_STATUS_T"
}
# The status line with any time prefix and leading whitespace removed.
status_line_body() {  # <status-line> -> "<verb>[ [key=..]]: <note>"
  _fm_status_split_time "$1"
  printf '%s' "$_FM_STATUS_BODY"
}
status_line_verb() {  # <status-line> -> leading verb word
  local v
  _fm_status_split_time "$1"
  v=${_FM_STATUS_BODY%%:*}
  v=${v%%\[key=*}
  v=${v#"${v%%[![:space:]]*}"}
  v=${v%"${v##*[![:space:]]}"}
  printf '%s' "$v"
}
status_line_note() {  # <status-line> -> text after the first colon, trimmed
  local n
  _fm_status_split_time "$1"
  case "$_FM_STATUS_BODY" in
    *:*) n=${_FM_STATUS_BODY#*:}; printf '%s' "${n#"${n%%[![:space:]]*}"}" ;;
    *) printf '%s' "$_FM_STATUS_BODY" ;;
  esac
}
_fm_decision_key() {  # <status-line> -> key slug, or "default" when no token
  local body prefix note k
  _fm_status_split_time "$1"
  body=$_FM_STATUS_BODY
  prefix=${body%%:*}
  case "$prefix" in
    *\[key=*\]*)
      k=${prefix#*\[key=}
      k=${k%%\]*}
      ;;
    *)
      case "$body" in
        *:*) note=${body#*:}; note=${note#"${note%%[![:space:]]*}"} ;;
        *) note= ;;
      esac
      case "$note" in
        \[key=*\]*)
          k=${note#\[key=}
          k=${k%%\]*}
          ;;
        *) printf 'default'; return 0 ;;
      esac
      ;;
  esac
  case "$k" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
    *) printf '%s' "$k" ;;
  esac
}
# Drop the record for <key> from a newline-terminated "<key>\t<verb>\t<note>" set.
# Portable (no associative arrays) so the fold runs on bash 3.2 as well as 4+.
_fm_decision_drop() {  # <open-set> <key>
  local set=$1 key=$2 line out=''
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      "$key"$'\t'*) : ;;
      *) out="${out}${line}"$'\n' ;;
    esac
  done <<EOF
$set
EOF
  printf '%s' "$out"
}
# Fold the WHOLE status stream into the set of decisions still open. Prints one
# TAB-separated "<key>\t<verb>\t<summary>" line per still-open decision, in
# most-recently-opened-last order; prints nothing when none are open. Pure read of
# the file, no globals beyond the optional FM_CLASSIFY_RESOLVE_VERB override. This
# is the durable open-set the fleet snapshot and any point-in-time consumer must use
# instead of trusting the last status line.
# With --reports the third field preserves the original worker line for delivery.
status_open_decisions() {  # <status-file-or-dash> [--reports]
  local f=$1
  if [ "$f" = - ]; then
    _fm_status_open_decisions_stream "${2:-}"
    return 0
  fi
  [ -f "$f" ] || return 0
  _fm_status_open_decisions_stream "${2:-}" < "$f"
}

# The fold itself, over stdin. Split out so a caller that has ALREADY read the
# log - bin/fm-wake-lib.sh's annotation phase reads it once, bounded and with
# O_NOFOLLOW - can fold that same text with `status_open_decisions -` instead of
# opening the file a second time on a deliberately hardened path.
_fm_status_open_decisions_stream() {
  local line verb key note resolve held open='' trimmed
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  while IFS= read -r line || [ -n "$line" ]; do
    # The prefilter below matches the verb at the START of the line, so an
    # optional time prefix has to come off first or every timestamped decision
    # would be filtered out as unactionable. Pure parameter expansion, no fork.
    _fm_status_split_time "$line"
    trimmed=$_FM_STATUS_BODY
    [ -n "$trimmed" ] || continue
    # Skip every line the fold below cannot act on, WITHOUT forking. The two
    # parsers are command substitutions, so an unfiltered fold pays two
    # subprocesses for every working: note a long-running task ever wrote:
    # measured 270ms for one 60-line log, and this predicate is on the turn-end
    # path (bin/fm-ack-lib.sh), where per-task cost is multiplied by the fleet.
    # Exact, not a heuristic: status_line_verb takes the leading word, so a line
    # the case below acts on must begin with that verb once indented.
    case "$trimmed" in
      needs-decision*|blocked*|"$resolve"*|"$held"*) ;;
      *) continue ;;
    esac
    verb=$(status_line_verb "$line")
    key=$(_fm_decision_key "$line") || continue
    case "$verb" in
      needs-decision|blocked)
        if [ "${1:-}" = --reports ]; then
          note=$line
        else
          note=$(status_line_note "$line")
        fi
        open=$(_fm_decision_drop "$open" "$key")
        [ -n "$open" ] && open="${open}"$'\n'
        open="${open}${key}"$'\t'"${verb}"$'\t'"${note}"$'\n'
        ;;
      "$resolve"|"$held")
        open=$(_fm_decision_drop "$open" "$key")
        [ -n "$open" ] && open="${open}"$'\n'
        ;;
    esac
  done
  printf '%s' "$open"
}

# Fold material routed-work phases in the same keyed event stream.
# A working or declared-pause event opens or replaces one phase for its key.
# A later done, failed, needs-decision, blocked, or resolved event carrying that
# key closes the phase, because it has moved to a terminal or separately tracked
# state.
# A bare legacy event uses the default key, preserving one-phase behavior.
# This fold is evidence about whether a parent event was explicitly superseded.
# It is never authoritative current crew state, and consumers must not let an open
# phase outrank a structured home snapshot or fm-crew-state result.
_fm_status_open_activities_stream() {
  local line verb key note resolve held open='' stripped pause
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  pause=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
  while IFS= read -r line || [ -n "$line" ]; do
    stripped=${line//[[:space:]]/}
    [ -n "$stripped" ] || continue
    verb=$(status_line_verb "$line")
    key=$(_fm_decision_key "$line") || continue
    case "$verb" in
      working|"$pause")
        note=$(status_line_note "$line")
        open=$(_fm_decision_drop "$open" "$key")
        [ -n "$open" ] && open="${open}"$'\n'
        open="${open}${key}"$'\t'"${verb}"$'\t'"${note}"$'\n'
        ;;
      done|failed|needs-decision|blocked|"$resolve"|"$held")
        open=$(_fm_decision_drop "$open" "$key")
        [ -n "$open" ] && open="${open}"$'\n'
        ;;
    esac
  done
  printf '%s' "$open"
}

status_open_activities() {  # <status-file-or-dash>
  local f=$1
  if [ "$f" = - ]; then
    _fm_status_open_activities_stream
    return 0
  fi
  [ -f "$f" ] || return 0
  _fm_status_open_activities_stream < "$f"
}

# task id from a recorded window target, falling back to the tmux-shaped
# "<session>:fm-<id>" form when no metadata state is available.
window_to_task() {
  local w=$1 state=${2:-${STATE:-${FM_STATE_OVERRIDE:-}}} meta mw mt t
  if [ -n "$state" ]; then
    for meta in "$state"/*.meta; do
      [ -e "$meta" ] || continue
      mw=$(grep '^window=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
      mt=$(grep '^terminal=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
      [ "$mw" = "$w" ] || [ "$mt" = "$w" ] || continue
      t=$(basename "$meta")
      t=${t%.meta}
      printf '%s' "$t"
      return 0
    done
  fi
  t="${w##*:}"; t="${t#fm-}"; printf '%s' "$t"
}

# 0 (actionable) if ANY status file listed in a "signal:" wake carries a
# captain-relevant last line; 1 otherwise. Pass the space-separated file list that
# follows the "signal:" prefix. Non-.status arguments (e.g. .turn-ended markers,
# which never carry a verb) are skipped. A 1 here is NOT "benign" on its own: a
# no-verb signal (a bare turn-end, a working: note) is only benign when the crew is
# also provably working (signal_crew_provably_working below); otherwise it surfaces.
signal_reason_is_actionable() {  # <file> ...
  local f last
  for f in "$@"; do
    [ -e "$f" ] || continue
    case "$f" in *.status) ;; *) continue ;; esac
    last=$(last_status_line "$f")
    [ -n "$last" ] || continue
    status_is_captain_relevant "$last" && return 0
  done
  return 1
}

# Classify WHY an idle/stale crew MIGHT be safely absorbed instead of surfaced,
# from bin/fm-crew-state.sh's one authoritative current-state line
# ("state: <s> · source: <src> · <detail>"). Prints exactly one token:
#   working - POSITIVE evidence the crew is mid-work on a static-looking pane:
#             an actively-running no-mistakes step (running/fixing/ci), a busy
#             pane, a detached subprocess that has outlived a poll cycle (a tool
#             shell the worker is waiting on while its own composer sits idle),
#             or a live pipeline attach. The last two are what a worker whose
#             own shell command is running looks like - the harness is not
#             generating, so nothing renders a busy footer - and neither can be
#             produced by a worker that has genuinely stopped;
#   paused  - the crew's authoritative current state is a declared external-wait
#             pause (paused:), which is EXPECTED to idle;
#   none    - neither, so the wake must surface (a stopped/finished/parked/failed/
#             torn-down/unknown crew, or an unreadable verdict).
# One fm-crew-state.sh read serves BOTH absorb reasons at once. Reading the state
# authoritatively (not the status log) is what keeps run-step precedence: a crew
# that appended paused: but then STARTED a run reports working, never paused.
# NOT a pure read: fm-crew-state.sh may make a bounded no-mistakes call, so callers
# run it only on no-verb signal and first-sighting stale paths, never every wake.
# FM_CREW_STATE_BIN lets tests stub the verdict.
crew_absorb_class() {  # <id>
  local id=$1 line state src
  [ -n "$id" ] || { printf 'none'; return; }
  line=$("$FM_CREW_STATE_BIN" "$id" 2>/dev/null) || true
  case "$line" in state:*) ;; *) printf 'none'; return ;; esac
  state=${line#state: }; state=${state%% *}
  if [ "$state" = paused ]; then printf 'paused'; return; fi
  if [ "$state" = working ]; then
    src=${line#*source: }; src=${src%% *}
    case "$src" in run-step|pane|subprocess|attach) printf 'working'; return ;; esac
  fi
  printf 'none'
}

# 0 if crew <id> shows POSITIVE evidence it is still working (crew_absorb_class
# reports `working`). This is the "provably working" predicate at the heart of
# absorb-only-when-provably-working: a no-verb turn-end or stale wake is absorbed
# ONLY when this returns 0, and SURFACED otherwise (the crew may be done, waiting
# on a decision, or wedged). For stale panes it is checked before trusting the
# status log so a pre-validation captain-relevant line does not override an active
# run. See crew_absorb_class for the exact working/paused/none decision.
crew_is_provably_working() {  # <id>
  [ "$(crew_absorb_class "$1")" = working ]
}

# 0 if crew <id>'s authoritative current state is a declared external-wait pause.
# The stale path absorbs such a crew (on a long re-surface cadence) instead of
# escalating a possible wedge.
crew_is_paused() {  # <id>
  [ "$(crew_absorb_class "$1")" = paused ]
}

# How long a running pipeline step may go without producing output before its
# run counts as quiet too. Measured 2026-12-28 across 160 recent pipeline agent
# sessions: the longest silence was 51 s at the median and 106 s at the 90th
# percentile, 153 never exceeded 4 minutes, and the other 7 all exceeded 10. The
# agentless steps agree from the daemon's own step_results: the final silence
# before completion never exceeded 327 s for test (314 runs) or 87 s for lint
# (312 runs), read from ~/.no-mistakes/state.sqlite as completed_at minus
# last_activity_at. This comment is the one record of that evidence.
FM_RUN_QUIET_SECS=${FM_RUN_QUIET_SECS:-600}
# Wall-clock bound on the one crew-state read below; expiry counts as unread.
FM_RUN_ACTIVITY_READ_TIMEOUT=${FM_RUN_ACTIVITY_READ_TIMEOUT:-30}

# 0 if crew <id>'s own no-mistakes run is still visibly doing something: the
# reader calls it `working` off its run step, and that run's active step is
# either producing output within FM_RUN_QUIET_SECS, or is the CI step waiting on
# the PR's checks. Anything else is 1 - a parked run (it waits on the worker or
# the captain, so the worker should be acting), a finished, failed or absent
# run, a pane-only verdict, an age the reader could not parse, a read that timed
# out, and a host with no bounder to time it out with.
#
# The CI exception is evidence, not a looser limit: the CI step writes one line
# ("CI checks running, waiting for results...") and nothing more until the
# checks settle (a live run's ci.log on 2026-12-28 held only that line while
# its last_activity aged past 6 minutes), and 50 of 98 recorded CI steps took
# longer than 10 minutes to reach green (runs.ci_ready_at minus the step's
# started_at). A CI step that has stopped advancing is still
# bin/fm-nm-stall.sh's to report; a CI step being FIXED uses the ordinary limit,
# since an agent is doing that work.
#
# The one caller is bin/fm-watch.sh's wedge_timer_check, and only at the moment
# it would otherwise escalate, so this costs one bounded read per escalation.
crew_run_is_active() {  # <id>
  local id=$1 out rc=0
  [ -n "$id" ] || return 1
  command -v fm_bounded_available >/dev/null 2>&1 && fm_bounded_available || return 1
  out=$(fm_bounded_run "$FM_RUN_ACTIVITY_READ_TIMEOUT" "$FM_CREW_STATE_BIN" --activity "$id" 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || return 1
  _crew_activity_is_recent "$out"
}

# The run half of crew_run_is_active, over an --activity read already taken.
_crew_activity_is_recent() {  # <fm-crew-state --activity output>
  local out=$1 act step='' status='' age='' limit
  limit=$FM_RUN_QUIET_SECS
  case "$limit" in ''|*[!0-9]*) limit=600 ;; esac
  case "$out" in 'state: working'*'source: run-step'*) ;; *) return 1 ;; esac
  act=$(printf '%s\n' "$out" | sed -n 's/^activity: //p' | head -n 1)
  [ -n "$act" ] || return 1
  IFS="$(printf '\t')" read -r step status age <<< "$act"
  if [ "$step" = ci ] && [ "$status" = running ]; then return 0; fi
  case "$age" in ''|*[!0-9]*) return 1 ;; esac
  [ "$age" -le "$limit" ]
}

# How long a worker's own background command may run, with its pane quiet,
# before the wedge escalation stops treating it as a wait. A chosen bound, not a
# measured one: long enough for a full local test suite, short enough that a hung
# command is reported within the hour. Counted from the first escalation the
# wait absorbed, so the real quiet is this plus FM_STALE_ESCALATE_SECS.
FM_WAIT_SUBPROCESS_SECS=${FM_WAIT_SUBPROCESS_SECS:-1800}
# The one shared GitHub PR reader (bin/fm-pr-facts.sh owns its request, cache,
# lock and JSON), the cache age this predicate accepts, and the wall-clock bound
# on that read; a missing reader, a failed read or an expired bound is unread.
FM_PR_FACTS_BIN="${FM_PR_FACTS_BIN:-$_FM_CLASSIFY_LIB_DIR/fm-pr-facts.sh}"
FM_PR_FACTS_MAX_AGE=${FM_PR_FACTS_MAX_AGE:-30}
FM_PR_FACTS_READ_TIMEOUT=${FM_PR_FACTS_READ_TIMEOUT:-30}

# What a quiet worker is waiting on, asked only when bin/fm-watch.sh's
# wedge_timer_check is about to escalate it. Prints one line, or nothing:
#
#   wait <why>    restart the timer silently; the worker is waiting on something
#   alert <why>   escalate as a possible wedge, adding <why> to the reason
#   (nothing)     escalate as a possible wedge, exactly as before
#
# Three waits, each over the one --activity read crew_run_is_active also takes:
#   - its own no-mistakes run is active (crew_run_is_active's terms);
#   - its recorded PR (meta pr=) has checks still running on a head equal to the
#     task copy's HEAD. Once they finish, the worker gets one more quiet window,
#     then one alert naming whether they passed or failed, then silence for that
#     same head and verdict until its pane moves;
#   - its own background command is running (crew-state source: subprocess), for
#     up to FM_WAIT_SUBPROCESS_SECS, then an alert on every window as today.
# A worker whose last status line is captain-relevant, or which has any decision
# or blocker open, is never waiting: it is owed an answer. A dead agent, a
# usage-limit dialog or a pane verdict never reach this (they are not read as
# working, or wake before triage). A PR that is closed, merged, has no checks, is
# missing from the reader's answer, or cannot be read gives no checks wait.
#
# 2026-12-29: direct-PR workers that had pushed and were waiting on GitHub
# (nm-record-step-agents, fm-merge-uses-test-record, eln-lint-changed-files,
# eln-bureaucrat-integration) read as working off a background shell and were
# escalated every FM_STALE_ESCALATE_SECS while their checks ran.
#
# <wait-file> is the watcher's per-window memory of the wait, one line:
#   checks <head> | settled <head> <verdict> | alerted <head> <verdict>
#   | pushed <head> | subprocess <since-epoch>
# The watcher removes it whenever the pane moves, so each quiet spell starts clean.
crew_quiet_wait() {  # <id> <state-dir> <wait-file>
  local id=$1 state=$2 wf=$3 out rc=0
  [ -n "$id" ] || return 0
  command -v fm_bounded_available >/dev/null 2>&1 && fm_bounded_available || return 0
  out=$(fm_bounded_run "$FM_RUN_ACTIVITY_READ_TIMEOUT" "$FM_CREW_STATE_BIN" --activity "$id" 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || return 0
  case "$out" in
    'state: working'*'source: run-step'*)
      if _crew_activity_is_recent "$out"; then echo 'wait run still active'; fi
      return 0 ;;
    'state: working'*) ;;
    *) return 0 ;;
  esac
  status_is_captain_relevant "$(last_status_line "$state/$id.status")" && return 0
  [ -z "$(status_open_decisions "$state/$id.status")" ] || return 0
  _crew_checks_wait "$id" "$state/$id.meta" "$wf" && return 0
  case "$out" in *'source: subprocess'*) _crew_subprocess_wait "$wf" ;; esac
  return 0
}

# "<head>\t<running|passed|failed|none|closed>[\t<failing check names>]" for
# <pr-url> from the shared reader, or exit 1 when it is missing, times out,
# fails outright, has no entry for that PR, holds an entry GitHub could not
# answer or one older than FM_PR_FACTS_MAX_AGE, or holds a check
# bin/fm-pr-lib.sh's table cannot classify.
# Reader exit 3 (an old or partial round) is not refused by itself: a partial
# round may only mean some OTHER recorded PR went unanswered, and refusing it
# would switch this wait off for every worker over one PR, so this PR's own
# entry decides, by its own error and read_epoch.
# fm_pr_rollup_classify over FM_PR_ROLLUP_JQ is the one owner of what each check
# state means, and fm_attestation_authority (bin/fm-attestation-lib.sh, the
# owner bin/fm-pr-green.sh uses) decides whether "PR must be raised via
# no-mistakes", red by design on a direct-PR task, is excused for <task-id>; an
# excused one is not counted, an unexcused one is a failing check like any
# other. The names are comma-separated, failing then infrastructure.
# Call it in a command substitution: it may source those two libraries.
_crew_pr_checks() {  # <pr-url> <task-id> <meta>
  # Never name a variable here `pr`: shellcheck then reads a sourcing file's
  # `id=pr-ready-z8` as arithmetic (SC2100, tests/fm-unactioned-guard.test.sh).
  local pr_url=$1 task=$2 meta=$3 facts rc=0 key entry head state merged epoch now max names='' name n
  [ -x "$FM_PR_FACTS_BIN" ] || return 1
  if ! command -v fm_pr_rollup_classify >/dev/null 2>&1; then
    # shellcheck source=bin/fm-pr-lib.sh
    . "$_FM_CLASSIFY_LIB_DIR/fm-pr-lib.sh" || return 1
  fi
  if ! command -v fm_attestation_authority >/dev/null 2>&1; then
    # shellcheck source=bin/fm-attestation-lib.sh
    . "$_FM_CLASSIFY_LIB_DIR/fm-attestation-lib.sh" || return 1
  fi
  max=$FM_PR_FACTS_MAX_AGE
  case "$max" in ''|*[!0-9]*) max=30 ;; esac
  fm_pr_url_parse "$pr_url" || return 1
  key="$(fm_pr_github_slug_fold "$FM_PR_OWNER" "$FM_PR_REPO")#$FM_PR_NUMBER"
  facts=$(fm_bounded_run "$FM_PR_FACTS_READ_TIMEOUT" "$FM_PR_FACTS_BIN" read --max-age "$max" 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || return 1
  # Schema fm-pr-facts.v1 (bin/fm-pr-facts.mjs): .prs[<folded key>] carries
  # read_epoch, .data, and an .error when GitHub could not answer it.
  entry=$(printf '%s' "$facts" | jq -er --arg k "$key" \
    '.prs[$k] | select(. != null and ((.error // "") == "")) | (.read_epoch // 0) as $e | .data
     | ([$e, .headRefOid // "", .state // "", (.merged == true | tostring)] | @tsv), ('"$FM_PR_ROLLUP_JQ"')' 2>/dev/null) || return 1
  IFS="$(printf '\t')" read -r epoch head state merged <<< "${entry%%$'\n'*}"
  case "$epoch" in ''|*[!0-9]*) return 1 ;; esac
  now=$(date +%s)
  [ $(( now - epoch )) -le "$max" ] || return 1
  [ -n "$head" ] || return 1
  if [ "$merged" = true ] || [ "$state" != OPEN ]; then
    printf '%s\tclosed\n' "$head"; return 0
  fi
  case "$entry" in
    *$'\n'*) fm_pr_rollup_classify "${entry#*$'\n'}" "$FM_ATTESTATION_CHECK_NAME" ;;
    *) fm_pr_rollup_classify '' "$FM_ATTESTATION_CHECK_NAME" ;;
  esac
  [ "$FM_PR_ROLLUP_UNKNOWN" -eq 0 ] || return 1
  if [ "$FM_PR_ROLLUP_EXEMPT_FAILING" -gt 0 ] \
    && ! FM_ATTESTATION_QUIET=1 fm_attestation_authority "$task" "$meta" \
      "${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}" "${FM_HOME:-}" "$_FM_CLASSIFY_LIB_DIR" >/dev/null 2>&1; then
    n=0
    while [ "$n" -lt "$FM_PR_ROLLUP_EXEMPT_FAILING" ]; do
      FM_PR_ROLLUP_FAILING=$(( FM_PR_ROLLUP_FAILING + 1 ))
      FM_PR_ROLLUP_FAILING_NAMES=$FM_PR_ROLLUP_FAILING_NAMES$FM_ATTESTATION_CHECK_NAME$'\n'
      n=$(( n + 1 ))
    done
  fi
  while IFS= read -r name; do
    names=${names:+$names, }$name
  done < <(fm_pr_rollup_each "$FM_PR_ROLLUP_FAILING_NAMES$FM_PR_ROLLUP_INFRA_NAMES")
  if [ "$FM_PR_ROLLUP_PENDING" -gt 0 ]; then printf '%s\trunning\n' "$head"
  elif [ $(( FM_PR_ROLLUP_FAILING + FM_PR_ROLLUP_INFRA )) -gt 0 ]; then printf '%s\tfailed\t%s\n' "$head" "$names"
  elif [ "$FM_PR_ROLLUP_TOTAL" -eq "$FM_PR_ROLLUP_EXEMPT_FAILING" ]; then printf '%s\tnone\n' "$head"
  else printf '%s\tpassed\n' "$head"
  fi
}

# The checks wait for crew_quiet_wait; exit 1 when it has nothing to say.
_crew_checks_wait() {  # <task-id> <meta> <wait-file>
  local task=$1 meta=$2 wf=$3 pr_url wt local_head res head verdict failing short prev detail=''
  pr_url=$(sed -n 's/^pr=//p' "$meta" 2>/dev/null | tail -n 1)
  wt=$(sed -n 's/^worktree=//p' "$meta" 2>/dev/null | tail -n 1)
  [ -n "$pr_url" ] && [ -n "$wt" ] || return 1
  local_head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || return 1
  res=$(_crew_pr_checks "$pr_url" "$task" "$meta") || return 1
  IFS="$(printf '\t')" read -r head verdict failing <<< "$res"
  [ -n "$head" ] || return 1
  [ -z "$failing" ] || detail=" ($failing)"
  short=${local_head:0:7}
  prev=$(cat "$wf" 2>/dev/null || true)
  if [ "$head" != "$local_head" ]; then
    # A push the reader has not seen yet waits one window, which outlasts the
    # reader's cache; a head still unmatched after that is unpushed work.
    [ "$prev" = "pushed $local_head" ] && return 1
    printf 'pushed %s\n' "$local_head" > "$wf"
    echo "wait pushed $short, not yet on the PR"
    return 0
  fi
  case "$verdict" in
    running)
      printf 'checks %s\n' "$head" > "$wf"
      echo "wait PR checks still running on $short" ;;
    passed|failed)
      case "$prev" in
        "checks $head")
          printf 'settled %s %s\n' "$head" "$verdict" > "$wf"
          echo "wait PR checks $verdict on $short just now" ;;
        "alerted $head $verdict")
          echo "wait PR checks $verdict on $short, already reported" ;;
        *)
          printf 'alerted %s %s\n' "$head" "$verdict" > "$wf"
          echo "alert quiet since its PR checks $verdict on $short$detail" ;;
      esac ;;
    *) return 1 ;;
  esac
}

# The background-command wait for crew_quiet_wait.
_crew_subprocess_wait() {  # <wait-file>
  local wf=$1 prev since now limit
  limit=$FM_WAIT_SUBPROCESS_SECS
  case "$limit" in ''|*[!0-9]*) limit=1800 ;; esac
  now=$(date +%s)
  prev=$(cat "$wf" 2>/dev/null || true)
  case "$prev" in subprocess\ *) since=${prev#subprocess } ;; *) since='' ;; esac
  case "$since" in ''|*[!0-9]*) since=$now; printf 'subprocess %s\n' "$now" > "$wf" ;; esac
  if [ $(( now - since )) -lt "$limit" ]; then
    echo "wait background command still running"
  else
    echo "alert its own background command has run $(( now - since ))s past the first quiet window, possibly hung"
  fi
}

# 0 (benign/absorb) if EVERY task referenced by a no-verb "signal:" wake is provably
# working; 1 (actionable/surface) if any is not, or no task can be resolved. Pass the
# same space-separated file list as signal_reason_is_actionable. Files are mapped to
# task ids by stripping the .status / .turn-ended suffix; a no-verb wake with nothing
# provably working must surface, so an empty/unresolvable list returns 1.
signal_crew_provably_working() {  # <file> ...
  local f base task seen=""
  for f in "$@"; do
    base=${f##*/}
    case "$base" in
      *.status)     task=${base%.status} ;;
      *.turn-ended) task=${base%.turn-ended} ;;
      *)            continue ;;
    esac
    [ -n "$task" ] || continue
    case " $seen " in *" $task "*) continue ;; esac
    seen="$seen $task"
    crew_is_provably_working "$task" || return 1
  done
  [ -n "$seen" ] || return 1
  return 0
}

# 0 (terminal/actionable) if a stale window's last status line is
# captain-relevant; 1 otherwise, including the no-status case. A 1 only means
# "non-terminal"; the always-on watcher then applies crew_is_provably_working,
# while the away-mode daemon applies its persistence recheck.
stale_is_terminal() {  # <window> <state>
  local win=$1 state=$2 last
  last=$(last_status_line "$state/$(window_to_task "$win" "$state").status")
  [ -n "$last" ] && status_is_captain_relevant "$last"
}

# Print "<file>\t<task>\t<last-line>" for every state/*.status whose last line is
# captain-relevant. This is the cheap fleet-scan both supervisors run as a
# catch-all backstop for a captain-relevant status the per-wake path might miss.
# No dedup is applied here: each consumer dedupes against its own seen-state (the
# daemon against .subsuper-seen-status-*, the watcher against .seen-* signatures).
scan_captain_relevant_statuses() {  # <state>
  local state=$1 f last task
  for f in "$state"/*.status; do
    [ -e "$f" ] || continue
    last=$(last_status_line "$f")
    status_is_captain_relevant "$last" || continue
    task=$(basename "$f"); task="${task%.status}"
    printf '%s\t%s\t%s\n' "$f" "$task" "$last"
  done
  return 0
}
