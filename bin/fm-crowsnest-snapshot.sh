#!/usr/bin/env bash
# fm-crowsnest-snapshot.sh - read-only per-agent fleet snapshot.
#
# Output contract: `--json` prints one object with schema
# `crowsnest-snapshot.v2`. docs/crowsnest.md owns that wire format, the run
# resolution reasoning, and the verification evidence; this header owns the
# flags, environment knobs, and exit codes.
#
# The command is read-only. It does not acquire the session lock, drain wakes,
# arm watchers, mutate backlog state, write reports, or open the no-mistakes
# database for anything but reading. Every write path is absent rather than
# guarded.
#
# It layers over bin/fm-fleet-snapshot.sh, which stays the single owner of
# fleet state, and adds two things that view does not carry: the named pipeline
# step each agent is on, and its GitHub check rollup. It reads that owner's
# --flow-tasks-json projection rather than the full --json document, because
# the full document's per-record crew-state and backlog reads cost about 90% of
# a refresh and this view reads none of them.
#
# An agent in this document is a task with a LIVE worker behind it - EVERY live
# worker, whatever its kind. A `state/<id>.meta` outlives the window it names -
# firstmate stands finished workers down by killing the window, and the record
# is what recovery reads afterwards - so enumerating the records alone put
# finished workers on screen beside running ones with nothing to tell them
# apart. Every task is therefore checked against its recorded endpoint, through
# the same `fm_backend_target_exists` the rest of the fleet resolves liveness
# with, and one that no longer resolves moves to `omitted` instead of `agents`:
# named, counted, and not drawn. --include-dead puts them back for diagnosis.
#
# Liveness is the only membership test. Kind decides only what each agent
# CARRIES: `pipeline:true` agents carry a no-mistakes run, its steps, and its
# GitHub checks, and `pipeline:false` agents - a scout, a secondmate - carry a
# `state` object read through bin/fm-crew-state.sh, the fleet's own owner of a
# crew's current state, instead. They are emitted pipeline agents first; the
# viewer keeps that order inside each repository section it groups them into.
#
# Cleaning up the leftover records is a SEPARATE question, and not this
# command's: the record is durable state other tools depend on, and this one is
# read-only by contract.
#
# Usage:
#   fm-crowsnest-snapshot.sh [--json] [--no-ci] [--task <id>] [--include-dead]
#
#   --json        emit the snapshot (default; accepted explicitly for symmetry
#                 with bin/fm-fleet-snapshot.sh)
#   --no-ci       skip every GitHub read, so the whole snapshot is local.
#   --task <id>   restrict the snapshot to one task, for a targeted refresh
#                 rather than a whole-fleet sweep.
#   --include-dead  keep tasks whose recorded endpoint no longer resolves. They
#                 arrive as ordinary agents carrying endpoint_alive:false, which
#                 the renderer marks "worker gone". For looking at a record
#                 after its worker is gone, never for the live view.
#
# Environment knobs:
#   FM_CROWSNEST_SNAPSHOT_NM_TIMEOUT   seconds bounding one `no-mistakes axi status`
#                                 (default 10)
#   FM_CROWSNEST_SNAPSHOT_GH_TIMEOUT   seconds bounding one `gh pr view` (default 20).
#                                 Every such read is qualified with --repo from
#                                 the recorded link, parsed by bin/fm-pr-lib.sh.
#   FM_CROWSNEST_SNAPSHOT_STATE_TIMEOUT  seconds bounding one bin/fm-crew-state.sh
#                                 read for a non-pipeline agent (default 15,
#                                 above that reader's own 10s no-mistakes bound
#                                 so its answer arrives rather than being cut)
#   FM_CROWSNEST_SNAPSHOT_PR_FACTS     read GitHub from this saved answer of
#                                 bin/fm-pr-facts.sh (state/.pr-facts.json)
#                                 instead of running `gh`: the snapshot is then
#                                 local and never waits on the network, and
#                                 every PR or branch it would have asked about
#                                 is listed in `github_targets` for that reader
#                                 to ask. Each `ci` carries `read`, the answer's
#                                 key, read time and hash. A PR the answer does
#                                 not hold yet is reported as not read, never as
#                                 absent. --no-ci wins.
#   FM_CROWSNEST_SNAPSHOT_DB           override the no-mistakes state database path
#                                 (default $HOME/.no-mistakes/state.sqlite).
#                                 Tests point this at a fixture database.
#   FM_CROWSNEST_SNAPSHOT_FLEET_JSON   consume this file instead of running
#                                 bin/fm-fleet-snapshot.sh --flow-tasks-json.
#                                 Tests use it to feed a recorded fleet
#                                 document; a full --json document also works.
#   FM_CROWSNEST_SNAPSHOT_TRANSCRIPT_ROOT  override the Claude Code transcript root
#                                 (default $HOME/.claude/projects), which is
#                                 where the agents the pipeline launches record
#                                 the model they actually ran on. Tests point
#                                 this at a fixture tree.
#   FM_CROWSNEST_SNAPSHOT_TRANSCRIPT_TAIL  bytes of a transcript read from the end
#                                 before falling back to the whole file
#                                 (default 262144)
#
# Exit codes: 0 snapshot emitted, 1 a dependency or the fleet read failed,
# 2 usage error. A per-agent collection failure is NOT an error: it is reported
# in that agent's `collection` object and the snapshot still succeeds, because
# one wedged worker must not blank the whole view.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Settings named before the crowsnest rename still count.
# shellcheck source=bin/fm-crowsnest-legacy-lib.sh
. "$SCRIPT_DIR/fm-crowsnest-legacy-lib.sh"
fm_crowsnest_legacy_env
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE_DIR="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

NM_TIMEOUT=${FM_CROWSNEST_SNAPSHOT_NM_TIMEOUT:-10}
GH_TIMEOUT=${FM_CROWSNEST_SNAPSHOT_GH_TIMEOUT:-20}
GH_CACHE=${FM_CROWSNEST_SNAPSHOT_PR_FACTS:-}
STATE_TIMEOUT=${FM_CROWSNEST_SNAPSHOT_STATE_TIMEOUT:-15}
NM_DB=${FM_CROWSNEST_SNAPSHOT_DB:-$HOME/.no-mistakes/state.sqlite}
TRANSCRIPT_ROOT=${FM_CROWSNEST_SNAPSHOT_TRANSCRIPT_ROOT:-$HOME/.claude/projects}
TRANSCRIPT_TAIL=${FM_CROWSNEST_SNAPSHOT_TRANSCRIPT_TAIL:-262144}

WANT_CI=1
ONLY_TASK=
INCLUDE_DEAD=0

usage() {
  sed -n '2,94p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --json) ;;
    --no-ci) WANT_CI=0 ;;
    --include-dead) INCLUDE_DEAD=1 ;;
    --task)
      shift
      [ $# -gt 0 ] || { echo "fm-crowsnest-snapshot: --task needs an id" >&2; exit 2; }
      ONLY_TASK=$1
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

command -v jq >/dev/null 2>&1 || { echo "fm-crowsnest-snapshot: jq not found" >&2; exit 1; }

# shellcheck source=bin/fm-backend.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backend.sh"
# The merge gate's own owner of the excused check and its authorities, and the
# owner of the recorded testing-skip flags. Both are read here rather than
# reimplemented, so this view can never claim a verdict bin/fm-pr-merge.sh would
# not reach.
# shellcheck source=bin/fm-attestation-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-attestation-lib.sh"
# The ONE owner of the GitHub PR-link grammar. A recorded link is read through
# fm_pr_url_parse rather than by stripping its trailing number, because the
# number alone does not say WHICH repository it belongs to: `gh pr view <n>`
# with no --repo resolves the repository from the process's working directory,
# and this view runs from the firstmate root while the PR belongs to the task's
# own project.
# shellcheck source=bin/fm-pr-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-nm-db-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-nm-db-lib.sh"
# When this task's worker was dispatched, which is where the `building` step
# starts. bin/fm-timeline.sh's build_s asks the same question, so one answer is
# shared rather than two written.
# shellcheck source=bin/fm-spawned-at-lib.sh
. "$SCRIPT_DIR/fm-spawned-at-lib.sh"
# The automatic half of "the captain is driving this worker": a human sitting in
# its window. Only this half is sourced, never bin/fm-ack-lib.sh's combined
# verdict, because that one verifies the signed record's signature and this
# collector deliberately verifies nothing.
# shellcheck source=bin/fm-captain-driven-lib.sh
. "$SCRIPT_DIR/fm-captain-driven-lib.sh"

NOW_EPOCH=${FM_CROWSNEST_SNAPSHOT_NOW_EPOCH:-$(date -u +%s)}
# The database fallback measures an in-flight step against the SAME clock every
# other elapsed on this snapshot is measured against, so a pinned clock pins the
# whole document rather than every part of it but one.
FM_NM_DB_NOW=$NOW_EPOCH
NOW_ISO=${FM_CROWSNEST_SNAPSHOT_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}

# Bound one external read. `timeout` is not on stock macOS, so its absence
# degrades to an unbounded call rather than to a failed snapshot: losing the
# bound is worse than losing the data, but losing both is worst.
#
# --foreground keeps the read in this snapshot's own process group. Without it
# GNU timeout moves itself and its child into a group of their own, so the
# viewer stopping a superseded snapshot by its group left every `timeout gh`
# it had started running on for up to GH_TIMEOUT: measured 2026-12-29, each
# `timeout 20 gh ...` had its own pgid beside the collector's (docs/crowsnest.md).
# A timeout without that flag (busybox) still bounds the read, in its own group.
TIMEOUT_ARGS=()
if command -v timeout >/dev/null 2>&1 && timeout --foreground 5 true 2>/dev/null; then
  TIMEOUT_ARGS=(--foreground)
fi
run_bounded() {  # <seconds> <command...>
  local secs=$1
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${TIMEOUT_ARGS[@]+"${TIMEOUT_ARGS[@]}"}" "$secs" "$@"
  else
    "$@"
  fi
}

# The run index, the read that finds this task's pipeline run. Four columns plus
# the branch's run count, keyed on the task's own fm/<id> branch and nothing
# else.
#
# THE BRANCH IS THE WHOLE KEY. This used to require `repos.working_path` to
# equal the task's recorded project as well, on the reasoning that two projects
# could hold an identically named branch. They cannot: `fm/<task-id>` carries a
# unique task id by construction, so the branch alone already distinguishes
# them, and the extra predicate only ever removed true rows. It removed them on
# 2026-09-16, when the captain watched a task on its EIGHTH run drawn as having
# no pipeline run at all: it raises its PR against an upstream repository, so
# the pipeline runs in a scratch clone and `working_path` records that clone
# rather than the project. bin/fm-nm-db-lib.sh's header carries the evidence and
# owns the read of where a run actually lives.
#
# The count and the previous run's end are scoped by branch alone for the same
# reason, and it matters for exactly this shape: those eight runs are spread
# across TWO `repos` rows, because the worker was respawned into a different
# scratch clone partway through, so scoping either to the newest run's repo
# would have called the eighth run #5 and started its building phase at the
# wrong run's last write.
#
# Every fact that reaches the screen is read afterwards through
# `no-mistakes axi status --run <id>`, the tool's documented CLI. step_results
# is deliberately never touched: it is a private undocumented schema and the
# installed binary trails the current release by several minor versions, so
# the run index is kept as the smallest surface that solves the problem.
#
# The worker cannot forge this row. That is the whole point of reading it here
# instead of having each crewmate report its own run id, which would be the
# checked entity producing the thing being checked.
# Which columns the daemon's `runs` table actually has, read once per process,
# so run_index() can ask for an optional column only where it exists.
RUN_INDEX_COLS=''
run_index_has() {  # <column> -> 0 when the runs table has it
  if [ -z "$RUN_INDEX_COLS" ]; then
    RUN_INDEX_COLS=" $(sqlite3 "file:$NM_DB?mode=ro" "PRAGMA table_info(runs); SELECT '0|' || name FROM sqlite_master WHERE type = 'table' AND name IN ('agent_invocations', 'step_agents', 'run_pr_texts');" 2>/dev/null |
      cut -d'|' -f2 | tr '\n' ' ') "
  fi
  case "$RUN_INDEX_COLS" in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# Whether the database has the agent_invocations table, which an older daemon's
# does not. The column probe above answers it, and step_agents, in the same
# read: it lists each table as a token beside the runs columns.
run_index_has_invocations() { run_index_has agent_invocations; }

run_index() {  # <branch> -> "<id>|<status>|<updated_at>|<created_at>|<count>|<prev_ended>|<head>|<worktree>|<default_branch>|<invocations>|<pr_text>|<error>" or empty
  [ -f "$NM_DB" ] || return 0
  command -v sqlite3 >/dev/null 2>&1 || return 0
  # created_at is read as well as updated_at because it is the one machine
  # record of WHEN the pipeline took over from the worker, which is what ends
  # the building step. `no-mistakes axi status` states no such time.
  #
  # The fifth column is how many runs this branch has had, which is the run
  # number the view puts beside the agent. It is counted in the SAME statement.
  #
  # The sixth column is when the run BEFORE this one ended - its last write -
  # which is where this run's building phase starts: the captain's rule is that
  # the box measures the current phase only, so Run #N begins where Run #N-1
  # stopped and never counts the earlier runs' time. 0 when there is none.
  #
  # Then the run's head, its own worktree, the project's default branch, and
  # LAST its error text, which is the one column free to contain the separator.
  #
  # `worktree_dir` is read only when the table has it. The daemon's schema has
  # grown since this collector was written and the installed binary trails the
  # current one by several minor versions, so a column this version records is
  # not one every database on every host is guaranteed to carry; naming an
  # absent column would refuse the whole statement and lose the run index
  # entirely, which is a far worse answer than one blank field.
  local wt_col="''"
  if run_index_has worktree_dir; then
    wt_col="COALESCE(r.worktree_dir, '')"
  fi
  # Who each of the run's own agents is, from the daemon's own records, in this
  # same statement so the refresh starts no new process: `<step>=<model>=<mode>=<effort>`
  # per step, `;`-separated, mode being `single` or `council` for a review.
  # Read in the captain's order (2026-12-29): `step_agents`, written when a
  # step STARTS, so it answers for a step still running; else the run's
  # finished `agent_invocations`, whose rows appear only when an agent finishes
  # - any review-plan or review-assignment row there is a council, a review row
  # a single reviewer - with the model of the step's latest invocation (SQLite
  # takes a bare column from the row MAX() picked); else nothing, which the
  # viewer draws as not yet known. Either table may be absent from an older
  # daemon's database, which is the next case down, never an error.
  local inv_col="''" inv_sel="SELECT '' AS step, NULL AS model, '' AS mode WHERE 0"
  if run_index_has_invocations; then
    inv_sel="SELECT a.step_name AS step, a.model AS model, MAX(a.started_at) AS at,
               CASE WHEN SUM(a.purpose IN ('review-plan', 'review-assignment')) > 0 THEN 'council'
                    WHEN SUM(a.purpose = 'review') > 0 THEN 'single' ELSE '' END AS mode
          FROM agent_invocations a WHERE a.run_id = r.id GROUP BY a.step_name"
  fi
  if run_index_has step_agents; then
    inv_col="COALESCE((SELECT group_concat(n.step || '=' || COALESCE(s.model, i.model, '') || '='
                 || COALESCE(s.mode, i.mode, '') || '=' || COALESCE(s.effort, ''), ';')
        FROM (SELECT step_name AS step FROM step_agents WHERE run_id = r.id
              UNION SELECT step FROM ($inv_sel)) n
        LEFT JOIN step_agents s ON s.run_id = r.id AND s.step_name = n.step
        LEFT JOIN ($inv_sel) i ON i.step = n.step), '')"
  elif run_index_has_invocations; then
    inv_col="COALESCE((SELECT group_concat(i.step || '=' || COALESCE(i.model, '') || '=' || i.mode || '=', ';')
        FROM ($inv_sel) i), '')"
  fi
  # The PR text the crewmate writes while Docs runs, from no-mistakes' own
  # record (`run_pr_texts`, owned by internal/db/fork_pr_text.go in
  # kirangathani/no-mistakes): `<requested_at>=<accepted_at>=<reused_from>`,
  # epoch seconds, accepted_at 0 while the text is still being written. An
  # older daemon has no such table, and a run without a request has no row;
  # both read as empty, which the viewer draws as it always did.
  local pt_col="''"
  if run_index_has run_pr_texts; then
    pt_col="COALESCE((SELECT t.requested_at || '=' || t.accepted_at || '=' || t.reused_from
        FROM run_pr_texts t WHERE t.run_id = r.id), '')"
  fi
  sqlite3 "file:$NM_DB?mode=ro" \
    "SELECT r.id, r.status, r.updated_at, r.created_at,
            (SELECT COUNT(*) FROM runs c WHERE c.branch = r.branch),
            COALESCE((SELECT c.updated_at FROM runs c
                       WHERE c.branch = r.branch AND c.created_at < r.created_at
                       ORDER BY c.created_at DESC LIMIT 1), 0),
            COALESCE(r.head_sha, ''), $wt_col,
            COALESCE(p.default_branch, 'main'), $inv_col, $pt_col, COALESCE(r.error, '')
       FROM runs r JOIN repos p ON p.id = r.repo_id
      WHERE r.branch = '$(printf '%s' "$1" | sed "s/'/''/g")'
      ORDER BY r.created_at DESC LIMIT 1;" 2>/dev/null | head -1
}

# no-mistakes axi status emits TOON on stdout; the version-update banner goes to
# stderr, so stdout needs no pre-filtering. The steps block is a header line
# naming the columns followed by one comma-separated row per step.
steps_json() {  # <axi-status-output>
  printf '%s\n' "$1" | awk '
    /^  steps\[[0-9]+\]\{/ { in_steps = 1; next }
    in_steps {
      if ($0 !~ /^    [a-z]/) { in_steps = 0; next }
      line = $0
      sub(/^    /, "", line)
      n = split(line, f, ",")
      if (n < 4) next
      printf "%s{\"step\":\"%s\",\"status\":\"%s\",\"findings\":%d,\"duration_ms\":%d}",
        (emitted++ ? "," : ""), f[1], f[2], f[3], f[4]
    }
    END { }
  ' | awk 'BEGIN { printf "[" } { printf "%s", $0 } END { printf "]\n" }'
}

active_steps_json() {  # <axi-status-output>
  printf '%s\n' "$1" | awk '
    # A RUNNING step publishes no duration: its steps[] duration_ms stays 0
    # until the step ends, and the only elapsed the tool states for it is this
    # humanised `active_for` ("23h11m", "2m59s"). It is parsed back to
    # milliseconds here, on the collector side of the seam, so the renderer can
    # print a live step through the same dur() every finished step already uses
    # instead of inventing a second time format on screen. A shape this parser
    # does not recognise yields null and the cell simply stays blank, which is
    # the honest answer rather than a guessed one.
    function active_ms(v,   total, tok, num, unit, rest) {
      # The value is validated END TO END before a single token is summed, so a
      # string carrying a unit this parser does not know ("2w3d") yields null
      # rather than the materially understated time a partial parse would give.
      if (v !~ /^([0-9]+(\.[0-9]+)?(ms|[dhms]))+$/) return "null"
      rest = v; total = 0
      while (match(rest, /[0-9]+(\.[0-9]+)?(ms|[dhms])/)) {
        tok = substr(rest, RSTART, RLENGTH)
        rest = substr(rest, RSTART + RLENGTH)
        if (tok ~ /ms$/) { num = substr(tok, 1, length(tok) - 2) + 0; unit = "ms" }
        else { num = substr(tok, 1, length(tok) - 1) + 0; unit = substr(tok, length(tok)) }
        if (unit == "ms") total += num
        else if (unit == "s") total += num * 1000
        else if (unit == "m") total += num * 60000
        else if (unit == "h") total += num * 3600000
        else if (unit == "d") total += num * 86400000
      }
      return sprintf("%d", total)
    }
    /^  active_steps\[[0-9]+\]\{/ { in_a = 1; next }
    in_a {
      if ($0 !~ /^    [a-z]/) { in_a = 0; next }
      line = $0
      sub(/^    /, "", line)
      # Fields can be quoted and can themselves contain commas, so split on
      # commas that sit outside quotes rather than on every comma.
      n = 0; cur = ""; q = 0
      delete f
      for (i = 1; i <= length(line); i++) {
        c = substr(line, i, 1)
        if (c == "\"") { q = !q; continue }
        if (c == "," && !q) { f[++n] = cur; cur = ""; continue }
        cur = cur c
      }
      f[++n] = cur
      if (n < 6) next
      gsub(/\\/, "\\\\", f[4]); gsub(/"/, "\\\"", f[4])
      printf "%s{\"step\":\"%s\",\"status\":\"%s\",\"active_for\":\"%s\",\"active_ms\":%s,\"last_activity\":\"%s\",\"agent_pid\":\"%s\",\"round\":\"%s\"}",
        (emitted++ ? "," : ""), f[1], f[2], f[3], active_ms(f[3]), f[4], f[5], f[6]
    }
  ' | awk 'BEGIN { printf "[" } { printf "%s", $0 } END { printf "]\n" }'
}

toon_field() {  # <axi-status-output> <key>
  printf '%s\n' "$1" | awk -v key="$2" '
    $0 ~ "^  " key ": " {
      sub("^  " key ": ", "")
      gsub(/^"|"$/, "")
      print
      exit
    }'
}

CI_EMPTY='{"collection":{"ok":false,"reason":""},"checks":[],"total":0,"passed":0,"failed":0,"pending":0,"skipped":0,"excused":0,"excused_authority":[],"zero_checks_ok":"","head":"","head_ref":"","head_repo":"","created_epoch":0,"pr_state":"","superseded":null}'
ci_unread() {  # <reason>
  printf '%s' "$CI_EMPTY" | jq --arg r "$1" '.collection.reason = $r'
}

# Every GitHub question this snapshot asks or would ask, one line per question,
# appended to the row's own file and gathered into `github_targets` at the end,
# so bin/fm-pr-facts.mjs asks exactly what the rows draw and nothing else.
target_add() {  # <pr|head> <key> <owner> <repo> <number|branch>
  [ -n "${FM_TARGETS_FILE:-}" ] || return 0
  printf '%s\t%s\t%s\t%s\t%s\n' "$@" >> "$FM_TARGETS_FILE"
}

# One PR's answer from the GitHub cache: sets FM_CACHE_RAW, the object
# `gh pr view --json` would have printed, with FM_CACHE_EPOCH, FM_CACHE_HASH and
# FM_CACHE_ERR beside it. Returns 1 with FM_CACHE_WHY when there is no answer to
# use. Fields are split on the unit separator, because `read` folds runs of a
# whitespace separator such as a tab, and an empty error would shift the rest.
cache_pr() {  # <key>
  local line
  FM_CACHE_RAW=
  FM_CACHE_EPOCH=0
  FM_CACHE_HASH=
  FM_CACHE_ERR=
  FM_CACHE_WHY=
  line=$(jq -r --arg k "$1" '.prs[$k] // empty
    | [(.read_epoch // 0 | tostring), (.hash // ""), (.error // ""),
       (if .data then (.data | tojson) else "" end)] | join("\u001f")' "$GH_CACHE" 2>/dev/null) || line=
  if [ -n "$line" ]; then
    IFS=$'\x1f' read -r FM_CACHE_EPOCH FM_CACHE_HASH FM_CACHE_ERR FM_CACHE_RAW <<< "$line"
  fi
  if [ -z "$FM_CACHE_RAW" ]; then
    FM_CACHE_WHY=${FM_CACHE_ERR:+GitHub: $FM_CACHE_ERR}
    FM_CACHE_WHY=${FM_CACHE_WHY:-GitHub not read yet}
    return 1
  fi
}

ci_json() {  # <pr-url> <task-id> <meta-file>
  local url=$1 id=$2 meta=$3 raw norm excuse=false authority='[]'
  local owner repo num
  # A link the one parser refuses is NOT EVALUATED, never guessed at: reading a
  # trailing number off an unrecognised string and querying it is how this view
  # reported another repository's PR of the same number as the task's own.
  if ! fm_pr_url_parse "$url"; then
    ci_unread "not a github pull request link"
    return
  fi
  owner=$FM_PR_OWNER
  repo=$FM_PR_REPO
  num=$FM_PR_NUMBER
  local key read_epoch=$NOW_EPOCH read_hash='' read_error=''
  key="$(fm_pr_github_slug_fold "$owner" "$repo")#$num"
  target_add pr "$key" "$owner" "$repo" "$num"
  if [ -n "$GH_CACHE" ]; then
    if ! cache_pr "$key"; then
      ci_unread "$FM_CACHE_WHY"
      return
    fi
    raw=$FM_CACHE_RAW
    read_epoch=$FM_CACHE_EPOCH
    read_hash=$FM_CACHE_HASH
    read_error=$FM_CACHE_ERR
  elif ! command -v gh >/dev/null 2>&1; then
    ci_unread "gh not found"
    return
  else
  # --repo is what makes the answer the TASK's repository. Without it gh
  # resolves the repository from the working directory, which is the firstmate
  # root for every task this view draws: measured 2026-09-07, an ELN PR 28 with
  # four checks rendered as firstmate PR 28's eleven green ones.
  # headRefOid rides the same call: it is the commit these checks describe, and
  # the renderer compares it with the run's own head to tell checks that passed
  # on a head the run will replace from checks on the head that will land.
  #
  # `state` rides it too, and it is the PR's OWN lifecycle rather than anything
  # about its checks: OPEN, MERGED or CLOSED. Without it a merged PR whose
  # checks were green read exactly like an open green one, so the view parked
  # amber asking for a decision the captain had already made and the header
  # counted it ready to merge - seen 2026-09-16 on PR 92, merged the night
  # before. A green check tally is not evidence that anything is still open.
  # A worker-reported PR needs its head repository, branch and creation time
  # in the same response so verify_reported_pr can check ownership in one read.
  raw=$(run_bounded "$GH_TIMEOUT" gh pr view "$num" --repo "$owner/$repo" --json statusCheckRollup,headRefOid,headRefName,headRepository,headRepositoryOwner,createdAt,state 2>/dev/null) || raw=
  fi
  if [ -z "$raw" ]; then
    ci_unread "gh read failed or timed out"
    return
  fi
  # The counts here have ONE job: agree with what `gh pr checks <n>` prints for
  # the same PR, because that is what the captain compares them against. Two
  # things are needed for that, and the shipped version did neither.
  #
  # 1. Supersession. Checks are keyed on workflow PLUS name - names alone are
  #    not unique, "CI testing waiver" appears under both the CI and Require
  #    no-mistakes workflows on this repo - but the rollup also keeps EVERY
  #    attempt of that key, so a re-run leaves the old one in it. PR #40 held 13
  #    entries for 11 checks and was counted 11/13 with 2 failures where gh
  #    reports 10/11 and one. The latest attempt of a key wins; the rest are
  #    superseded and counted nowhere.
  # 2. Exclusive buckets. Passed, failed and pending must partition the checks.
  #    Reading `conclusion` without first checking `status` counted PR #33's
  #    re-running "Repo invariants" as both passed and pending, on the strength
  #    of a conclusion left over from its previous attempt - 8+3+1 buckets over
  #    11 checks. A check that has not COMPLETED has no verdict yet, whatever
  #    field is still lying around on it.
  #
  # A StatusContext (a commit status, not a check run) carries `state` and
  # `context` instead; gh counts those too, so they are normalised rather than
  # dropped into the pending bucket by virtue of having no `status` field.
  #
  # 3. A deliberately-not-run check is its OWN class, never folded into passing.
  #    A job GitHub reports SKIPPED did not verify anything, and under a
  #    captain-authorized CI waiver the expensive lint and test jobs are exactly
  #    those jobs - so counting them as passed reported a waived PR as more
  #    verified than it was. bin/fm-pr-merge.sh still MERGES on a skipped check
  #    (its verdict table treats SKIPPED as passing, unchanged); this splits how
  #    it is COUNTED, not what the gate decides.
  norm=$(printf '%s' "$raw" | jq -c '
    def normalize:
      if (.__typename // "") == "StatusContext" then
        { workflow: "", name: (.context // ""), started: (.startedAt // .createdAt // ""),
          status: (if (.state // "") == "PENDING" or (.state // "") == "EXPECTED"
                   then "IN_PROGRESS" else "COMPLETED" end),
          conclusion: (if (.state // "") == "SUCCESS" then "SUCCESS" else (.state // "") end) }
      else
        { workflow: (.workflowName // ""), name: (.name // ""),
          started: (.startedAt // ""),
          status: (.status // ""), conclusion: (.conclusion // "") }
      end;
    (.statusCheckRollup // [])
    | map(normalize)
    | to_entries
    | map(.value + {seq: .key})
    | group_by([.workflow, .name])
    | map(max_by([.started, .seq]))
    | sort_by(.seq)
    | map(del(.seq))
    | map(. + {verdict:
        (if .status != "COMPLETED" then "pending"
         elif .conclusion == "SKIPPED" then "skipped"
         elif .conclusion == "SUCCESS" or .conclusion == "NEUTRAL" then "passed"
         else "failed" end)})') || norm=

  if [ -z "$norm" ]; then
    ci_unread "check rollup could not be read"
    return
  fi

  # The attestation exemption, resolved through bin/fm-attestation-lib.sh - the
  # same owner bin/fm-pr-merge.sh reaches its verdict through, never a second
  # copy of the name or of the two authorities.
  #
  # Resolved ONLY when that named check is actually failing here, exactly as the
  # merge gate does: an ordinary green PR pays none of its cost, and a task whose
  # PR is fine never runs a signature check on a refresh timer. A PENDING check of
  # that name is deliberately not excusable, because "not finished yet" and
  # "authorized to be red" are different states.
  if printf '%s' "$norm" | jq -e --arg n "$FM_ATTESTATION_CHECK_NAME" \
      'any(.[]; .verdict == "failed" and .name == $n)' >/dev/null 2>&1; then
    local lines
    if lines=$(FM_ATTESTATION_QUIET=1 fm_attestation_authority \
        "$id" "$meta" "$CONFIG_DIR" "$FM_HOME" "$SCRIPT_DIR" 2>/dev/null); then
      excuse=true
      authority=$(printf '%s' "$lines" | jq -R -s 'split("\n") | map(select(. != ""))')
    fi
  fi

  # Whether a PR that reports NOTHING that verified it - no checks at all, or
  # only the excused one - is absent CI by decision rather than broken CI.
  # bin/fm-pr-merge.sh's zero-checks gate accepts exactly two authorities for
  # that, and this asks the same two in its order: the captain's per-project
  # data/no-pr-ci/<project> marker, then this task's signed CI skip through
  # fm_signed_ci_skip, the owner that gate itself calls - a bare ci_skip=on line
  # is not one. Paid only for such a PR, so an ordinary PR never runs a signature
  # check on a refresh timer. The value is the cell's own words, "" for neither.
  # Seen 2026-11-24 on PR 139: a direct-PR task with a signed CI skip pushed
  # with [skip ci], so GitHub reported no checks, and the view drew CI as not
  # reached and pre-merge blank over a PR that was open and mergeable.
  local zero_ok='' proj
  if printf '%s' "$norm" | jq -e --argjson excuse "$excuse" --arg n "$FM_ATTESTATION_CHECK_NAME" \
      'all(.[]; $excuse and .verdict == "failed" and .name == $n)' >/dev/null 2>&1; then
    proj=$(grep '^project=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    if [ -n "$proj" ] && [ -e "$FM_HOME/data/no-pr-ci/$(basename "$proj")" ]; then
      zero_ok="no PR CI"
    elif FM_ATTESTATION_QUIET=1 fm_signed_ci_skip "$id" "$meta" "$CONFIG_DIR/ci-waiver-secret" 2>/dev/null; then
      zero_ok="CI waived"
    fi
  fi

  local head pr_state head_ref head_repo created_epoch
  # One jq for the five, split on the unit separator (see row_common). A
  # state GitHub did not report stays empty, which the renderer treats as a
  # state it could not read rather than as an open PR.
  IFS=$'\x1f' read -r head head_ref head_repo created_epoch pr_state <<< "$(printf '%s' "$raw" | jq -r '[
      (.headRefOid // ""), (.headRefName // ""),
      (.headRepository.nameWithOwner
        // (if (.headRepositoryOwner.login // "") != "" and (.headRepository.name // "") != ""
            then "\(.headRepositoryOwner.login)/\(.headRepository.name)" else "" end)),
      ((.createdAt // "") | (fromdateiso8601? // 0)), (.state // "")]
    | map(tostring) | join("\u001f")' 2>/dev/null)"
  case "$created_epoch" in ''|*[!0-9]*) created_epoch=0 ;; esac
  printf '%s' "$norm" | jq \
    --arg attest "$FM_ATTESTATION_CHECK_NAME" \
    --arg head "$head" \
    --arg pr_state "$pr_state" \
    --arg zero_ok "$zero_ok" \
    --arg head_ref "$head_ref" \
    --arg head_repo "$head_repo" \
    --argjson created_epoch "$created_epoch" \
    --arg read_key "$key" \
    --argjson read_epoch "${read_epoch:-0}" \
    --arg read_hash "$read_hash" \
    --arg read_error "$read_error" \
    --argjson excuse "$excuse" \
    --argjson authority "$authority" '
    map(if $excuse and .verdict == "failed" and .name == $attest
        then .verdict = "excused" else . end)
    | {
        collection: {ok: true, reason: ""},
        checks: .,
        total: length,
        passed: (map(select(.verdict == "passed")) | length),
        failed: (map(select(.verdict == "failed")) | length),
        pending: (map(select(.verdict == "pending")) | length),
        skipped: (map(select(.verdict == "skipped")) | length),
        excused: (map(select(.verdict == "excused")) | length),
        excused_authority: $authority,
        zero_checks_ok: $zero_ok,
        head: $head,
        head_ref: $head_ref,
        head_repo: $head_repo,
        created_epoch: $created_epoch,
        pr_state: $pr_state,
        superseded: null,
        read: {key: $read_key, epoch: $read_epoch, hash: $read_hash, error: $read_error}
      }'
}

# Whether a PR the worker REPORTED, but that nothing has recorded yet, is this
# task's own - and if so its CI document, from the same single read.
#
# The open-window case, seen 2026-11-24 on PR 139: the worker wrote
# `done: PR <url>` at 20:20:41, the watcher that turns that line into the
# recorded `pr=` (bin/fm-watch.sh -> bin/fm-pr-check.sh) never processed it,
# and the record was first written at 20:23:56, after the 20:23:19 merge. The
# row drew `building running` and push+PR not done for the whole of the time
# the PR was open. bin/fm-pr-check.sh stays the ONE writer of the record and
# nothing here writes; this only decides what a fresh frame may DRAW while the
# record lags.
#
# The status line is a hint about which PR to ask after, read through its one
# owner (fm_pr_reported_url), never evidence. GitHub is the evidence, and every
# test below must pass or the PR stays unverified and is drawn as such:
#   - the link parses as a pull request link;
#   - it is in the repository this task's own copy names as origin, decided
#     both ways - an origin that is not GitHub verifies nothing;
#   - GitHub reports its head branch as this task's own, fm/<id>, AND its head
#     REPOSITORY as that same origin, so a fork's same-named branch - a PR from
#     somebody else's copy of the repository - is never this task's;
#   - GitHub reports it opened no earlier than this task was dispatched, so an
#     older PR from an earlier task of the same id is never drawn as this one's;
#   - its head commit is ON this task's own branch: the local fm/<id> tip, or
#     an ancestor of it, which also holds when the task has committed locally
#     past what it pushed. Merely being in the object store proves nothing,
#     because every worktree of a project shares one store.
# Sets FM_REPORTED_CI on success and FM_REPORTED_WHY, the plain reason, on
# failure. Under --no-ci it is never called: nothing is read from the network.
verify_reported_pr() {  # <url> <task-id> <meta> <worktree>
  local url=$1 id=$2 meta=$3 wt=$4 owner repo origin since ci ref created head head_repo branch
  FM_REPORTED_CI=
  FM_REPORTED_WHY=
  if ! fm_pr_url_parse "$url"; then
    FM_REPORTED_WHY="not a pull request link"
    return 1
  fi
  owner=$FM_PR_OWNER
  repo=$FM_PR_REPO
  origin=
  [ -z "$wt" ] || [ ! -d "$wt" ] || origin=$(git -C "$wt" remote get-url origin 2>/dev/null || true)
  if [ -z "$origin" ] || ! fm_pr_remote_parse "$origin"; then
    FM_REPORTED_WHY="this task's copy names no GitHub origin to match it against"
    return 1
  fi
  # Folded once, here: the GitHub read below runs other parsers, and this
  # identity must not depend on what they leave behind in shared globals.
  local origin_slug
  origin_slug=$(fm_pr_github_slug_fold "$FM_PR_REMOTE_OWNER" "$FM_PR_REMOTE_REPO")
  if [ "$(fm_pr_github_slug_fold "$owner" "$repo")" != "$origin_slug" ]; then
    FM_REPORTED_WHY="it is in $owner/$repo, not this task's repository"
    return 1
  fi
  branch=$(git -C "$wt" symbolic-ref --quiet HEAD 2>/dev/null || true)
  if [ "$branch" != "refs/heads/fm/$id" ]; then
    FM_REPORTED_WHY="the worktree is not on this task's branch fm/$id"
    return 1
  fi
  # The display can estimate a duration from file times. A reused status log's
  # age cannot establish which dispatch a PR belongs to.
  since=$(fm_meta_get "$meta" spawned_at)
  case "$since" in
    ''|*[!0-9]*|0) FM_REPORTED_WHY="this task's dispatch time is unknown"; return 1 ;;
  esac
  ci=$(ci_json "$url" "$id" "$meta")
  if [ "$(printf '%s' "$ci" | jq -r '.collection.ok')" != true ]; then
    FM_REPORTED_WHY="GitHub $(printf '%s' "$ci" | jq -r '.collection.reason')"
    return 1
  fi
  ref=$(printf '%s' "$ci" | jq -r '.head_ref // ""')
  created=$(printf '%s' "$ci" | jq -r '.created_epoch // 0')
  head=$(printf '%s' "$ci" | jq -r '.head // ""')
  head_repo=$(printf '%s' "$ci" | jq -r '.head_repo // ""')
  if [ "$ref" != "fm/$id" ]; then
    FM_REPORTED_WHY="its branch is ${ref:-not stated}, not fm/$id"
    return 1
  fi
  if [ -z "$head_repo" ] || [ "$(fm_pr_github_slug_fold "${head_repo%%/*}" "${head_repo#*/}")" != "$origin_slug" ]; then
    FM_REPORTED_WHY="its branch lives in ${head_repo:-an unstated repository}, not this task's"
    return 1
  fi
  if [ "${created:-0}" -lt "$since" ]; then
    FM_REPORTED_WHY="it was opened before this task was dispatched"
    return 1
  fi
  if ! fm_pr_head_valid "$head" || ! git -C "$wt" merge-base --is-ancestor "$head" "$branch" 2>/dev/null; then
    FM_REPORTED_WHY="its head commit is not on this task's branch fm/$id"
    return 1
  fi
  FM_REPORTED_CI=$ci
}

# The task's PR found by asking GitHub for it by BRANCH, for a row that neither
# the record nor any structured report names: a worker that reported in prose
# (`working: opened the PR`), a report whose line has scrolled out of reach, or
# a worker dispatched before the open-time report existed. It is one exact
# query - this task's own fm/<id> head in the repository its own copy names as
# origin, never a sweep and never the repository gh would default to, which in
# a fork's copy is the upstream with unrelated PRs of the same numbers (seen
# 2026-11-30 on kirangathani/no-mistakes#10). Every PR it lists is still only a
# candidate: verify_reported_pr is the evidence, newest first.
#
# Sets FM_LOOKUP_RESULT to one of:
#   ""       not asked: the copy names no GitHub origin or is not on fm/<id>, so
#            no PR of this task's can be found by its branch at all;
#   found    FM_REPORTED_CI and FM_LOOKUP_URL hold the verified PR;
#   none     GitHub answered and lists no PR from fm/<id>: a confirmed absence;
#   failed   GitHub could not be read, so whether a PR exists is NOT known;
#   unverified  GitHub lists PRs from that branch name and none is this task's;
#            FM_LOOKUP_URL is the newest and FM_LOOKUP_REASON says why not.
lookup_branch_pr() {  # <task-id> <meta> <worktree>
  local id=$1 meta=$2 wt=$3 origin raw urls url first='' first_why=''
  FM_LOOKUP_RESULT=
  FM_LOOKUP_REASON=
  FM_LOOKUP_URL=
  [ -n "$wt" ] && [ -d "$wt" ] || return 1
  [ "$(git -C "$wt" symbolic-ref --quiet HEAD 2>/dev/null || true)" = "refs/heads/fm/$id" ] || return 1
  origin=$(git -C "$wt" remote get-url origin 2>/dev/null || true)
  [ -n "$origin" ] && fm_pr_remote_parse "$origin" || return 1
  local key cache_why='GitHub not read yet'
  key="$(fm_pr_github_slug_fold "$FM_PR_REMOTE_OWNER" "$FM_PR_REMOTE_REPO"):fm/$id"
  target_add head "$key" "$FM_PR_REMOTE_OWNER" "$FM_PR_REMOTE_REPO" "fm/$id"
  if [ -n "$GH_CACHE" ]; then
    # The cache holds the branch's PRs newest first; each carries its opening
    # time from the PR's own entry so the sort below keeps that order.
    raw=$(jq -c --arg k "$key" '. as $c | .heads[$k] // empty
      | if .urls then .urls | map(. as $u | {url: $u, createdAt: (($u
          | capture("^https://github\\.com/(?<o>[^/]+)/(?<r>[^/]+)/pull/(?<n>[0-9]+)$")
          | "\(.o | ascii_downcase)/\(.r | ascii_downcase)#\(.n)") as $pk
          | $c.prs[$pk].data.createdAt // "")})
        else empty end' "$GH_CACHE" 2>/dev/null) || raw=
    if [ -z "$raw" ]; then
      local err
      err=$(jq -r --arg k "$key" '.heads[$k].error // ""' "$GH_CACHE" 2>/dev/null) || err=
      [ -z "$err" ] || cache_why="GitHub: $err"
    fi
  else
    raw=$(run_bounded "$GH_TIMEOUT" gh pr list --repo "$FM_PR_REMOTE_OWNER/$FM_PR_REMOTE_REPO" \
      --head "fm/$id" --state all --limit 5 --json url,createdAt 2>/dev/null) || raw=
  fi
  if [ -z "$raw" ] && [ -n "$GH_CACHE" ]; then
    FM_LOOKUP_RESULT=failed
    FM_LOOKUP_REASON=$cache_why
    return 1
  fi
  if [ -z "$raw" ] || ! urls=$(printf '%s' "$raw" | jq -r 'if type == "array"
      then sort_by(.createdAt // "") | reverse | .[].url // empty else error end' 2>/dev/null); then
    FM_LOOKUP_RESULT=failed
    FM_LOOKUP_REASON="GitHub could not list this task's branch PRs (gh read failed, timed out or was unreadable)"
    return 1
  fi
  if [ -z "$urls" ]; then
    FM_LOOKUP_RESULT=none
    FM_LOOKUP_REASON="GitHub lists no PR from fm/$id"
    return 1
  fi
  while IFS= read -r url; do
    if verify_reported_pr "$url" "$id" "$meta" "$wt"; then
      FM_LOOKUP_RESULT=found
      FM_LOOKUP_URL=$url
      return 0
    fi
    [ -n "$first" ] || { first=$url; first_why=$FM_REPORTED_WHY; }
  done <<< "$urls"
  FM_LOOKUP_RESULT=unverified
  FM_LOOKUP_URL=$first
  FM_LOOKUP_REASON=$first_why
  return 1
}

# Whether the checks GitHub reports for `ci_head` describe a head that the live
# run, whose own head is `run_head`, will replace when it pushes - and why.
#
# Two reasons, each a machine fact rather than a guess, and both can hold:
#   main_moved   the two heads sit on different bases: `git merge-base` of each
#                against the default branch differs, so the run has taken a
#                newer main under the branch than the checks ever saw.
#   new_commits  the branch's own content changed: the set of `git patch-id`s
#                over each head's commits above its base differs. A pure rebase
#                keeps every patch-id, so it is NOT counted here; it is counted
#                above.
#
# The daemon's `runs.base_sha` is NOT a main base and cannot answer the first
# question: measured 2026-09-15 on branch fm/eln-location-no-project-l3, every
# run's base_sha was the previous run's head_sha and the first run's was
# 0000000. The read is done in the run's OWN worktree (`runs.worktree_dir`):
# the pipeline's fix commits live in the daemon's mirror and not in the project
# clone, where the run head was `could not get object info` on the same day.
# A missing directory or an unreadable head reports both reasons as null with
# the reason named, and the renderer then says only what is certain.
superseded_json() {  # <run-worktree> <ci-head> <run-head> <default-branch> -> json
  local wt=$1 ci_head=$2 run_head=$3 main=${4:-main} b1 b2 ids1 ids2
  local main_moved=false new_commits=false
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    jq -cn '{main_moved:null, new_commits:null, reason:"the run has no copy of the repository left to compare"}'
    return
  fi
  b1=$(git -C "$wt" merge-base "origin/$main" "$ci_head" 2>/dev/null) || b1=
  b2=$(git -C "$wt" merge-base "origin/$main" "$run_head" 2>/dev/null) || b2=
  if [ -z "$b1" ] || [ -z "$b2" ]; then
    jq -cn '{main_moved:null, new_commits:null, reason:"one of the two commits could not be compared with main"}'
    return
  fi
  [ "$b1" = "$b2" ] || main_moved=true
  ids1=$(git -C "$wt" rev-list "$b1..$ci_head" 2>/dev/null |
    git -C "$wt" diff-tree --stdin -p 2>/dev/null |
    git -C "$wt" patch-id --stable 2>/dev/null | cut -d' ' -f1 | sort -u)
  ids2=$(git -C "$wt" rev-list "$b2..$run_head" 2>/dev/null |
    git -C "$wt" diff-tree --stdin -p 2>/dev/null |
    git -C "$wt" patch-id --stable 2>/dev/null | cut -d' ' -f1 | sort -u)
  [ "$ids1" = "$ids2" ] || new_commits=true
  jq -cn --argjson m "$main_moved" --argjson n "$new_commits" \
    '{main_moved:$m, new_commits:$n, reason:""}'
}

# Whether this task's branch is catching up with main OUTSIDE a pipeline run,
# and how far it has got. docs/crowsnest.md "Catching up with main" owns the
# states and what each one draws. Every input is git or firstmate's own record:
# bin/fm-stale-base.sh --records, the one owner of "is this branch behind main",
# answers whether the pushed branch and the worker's own copy contain main and
# whether firstmate has already told the worker to merge it (its
# acknowledgement). This adds only the two facts that question does not cover,
# read from the worker's copy without writing to it: whether a merge is in
# progress there, and whether that copy holds commits the PR does not. The PR's
# head is GitHub's when the CI read already brought it and the commit is in the
# local store, otherwise the pushed branch.
#
# Asked only of a task with an open PR and no live run; null otherwise. Anything
# that cannot be read is `unknown` with its reason, never an all-clear.
catch_up_json() {  # <stale-ok> <stale-file> <id> <worktree> <pr-url> <live-run> <ci-json>
  local ok=$1 file=$2 id=$3 wt=$4 pr=$5 live=$6 ci=$7 rec status acked pushed head lhb reason
  local pr_head merging=0 ahead='' state
  if [ -z "$pr" ] || [ "$live" = 1 ]; then printf 'null'; return; fi
  case "$(printf '%s' "$ci" | jq -r '.pr_state // ""')" in
    MERGED|CLOSED|merged|closed) printf 'null'; return ;;
  esac
  if [ "$ok" != true ]; then catch_up_unknown "the behind-main check could not run"; return; fi
  rec=$(awk -F'\t' -v id="$id" '$2 == id { print; exit }' "$file" 2>/dev/null)
  if [ -z "$rec" ]; then catch_up_unknown "the behind-main check has no answer for this task"; return; fi
  # bin/fm-stale-base.sh --records never leaves a field empty (a dash is none),
  # because read collapses consecutive tabs.
  IFS=$'\t' read -r status _ acked _ pushed head lhb reason <<< "$rec"
  [ "$pushed" != - ] || pushed=
  [ "$head" != - ] || head=
  case "$status" in
    unknown) catch_up_unknown "$reason"; return ;;
    unpushed) catch_up_unknown "the PR's branch is not in the local copy"; return ;;
    behind|level) ;;
    *) catch_up_unknown "the behind-main check gave an answer this view does not know"; return ;;
  esac
  if [ -z "$head" ] || [ -z "$pushed" ] || [ -z "$wt" ] || [ ! -d "$wt" ]; then
    catch_up_unknown "the worker's copy cannot be read"; return
  fi
  git -C "$wt" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 && merging=1
  pr_head=$(printf '%s' "$ci" | jq -r '.head // ""')
  if [ -z "$pr_head" ] || ! git -C "$wt" cat-file -e "$pr_head^{commit}" 2>/dev/null; then
    pr_head=$pushed
  fi
  if [ "$head" = "$pr_head" ] || git -C "$wt" merge-base --is-ancestor "$head" "$pr_head" 2>/dev/null; then
    ahead=0
  else
    ahead=$(git -C "$wt" rev-list --count "$pr_head..$head" 2>/dev/null) || ahead=
  fi
  case "$ahead" in ''|*[!0-9]*) catch_up_unknown "the worker's copy could not be compared with the PR"; return ;; esac
  if [ "$status" = behind ]; then
    if [ "$merging" = 1 ]; then state=merging
    elif [ "$lhb" = 1 ]; then state=merged
    elif [ "$lhb" != 0 ]; then catch_up_unknown "the worker's copy could not be compared with main"; return
    elif [ "$acked" = 1 ]; then state=merging
    else state=behind
    fi
  elif [ "$merging" = 1 ]; then state=merging
  elif [ "$ahead" -gt 0 ]; then state=unpushed
  else state=level
  fi
  jq -cn --arg s "$state" --argjson a "$ahead" '{state:$s, reason:"", ahead:$a}'
}

catch_up_unknown() {  # <reason>
  jq -cn --arg r "${1:-the behind-main check could not tell}" '{state:"unknown", reason:$r, ahead:null}'
}

# Which model is pushing ONE PIPELINE STEP through, which is a different
# question from which model the task worker runs: the pipeline launches its own
# review, test, document and fix agents, and nothing in the task's own record
# says what it launched them as.
#
# The only machine record of what ACTUALLY ran is the transcript Claude Code
# writes from the run's own worktree, under a directory whose name ends in the
# run's ULID. `~/.no-mistakes/config.yaml` is deliberately NOT read: it states
# what the NEXT run will use, so a run already under way on a different model
# would be labelled with a model it is not using, which is exactly the guess
# this field exists to replace.
session_pick() {  # <jsonl on stdin> -> {model, effort}, or nothing
  # A tail chunk starts mid-line, and `fromjson?` discards that partial record
  # rather than this having to guess where the first whole line begins.
  #
  # A "<synthetic>" model is Claude Code's own placeholder for a turn no model
  # produced, and it is frequently the NEWEST assistant record in a file, so a
  # reader that simply took the last one would report it as the model.
  jq -sR '
    split("\n") | map(fromjson?)
    | map(select(.type == "assistant"
                 and (.message.model // "") != ""
                 and .message.model != "<synthetic>"))
    | last
    | if . == null then empty
      else {
        model: .message.model,
        effort: (if (.effort // "") == "" then null else .effort end)
      } end'
}

# Every session transcript this run wrote, as {start, model, effort}. `start` is
# the epoch of the file's FIRST record, which is when the pipeline launched that
# agent; it is what attributes a session to the step that was active at the
# time. These files reach tens of megabytes, so only the last TRANSCRIPT_TAIL
# bytes are parsed, and the whole file only when that chunk holds no assistant
# record at all.
sessions_json() {  # <run-id> -> [ {start, model, effort} ]
  local run_id=$1 dir f ts start pick out='[]'
  [ -n "$run_id" ] || { printf '[]'; return 0; }
  for dir in "$TRANSCRIPT_ROOT"/*-"$run_id"; do
    [ -d "$dir" ] || continue
    for f in "$dir"/*.jsonl; do
      [ -f "$f" ] || continue
      ts=$(head -1 "$f" | jq -r '.timestamp // empty' 2>/dev/null) || ts=
      [ -n "$ts" ] || continue
      start=$(date -u -d "$ts" +%s 2>/dev/null) || continue
      pick=$(tail -c "$TRANSCRIPT_TAIL" "$f" | session_pick)
      [ -n "$pick" ] || pick=$(session_pick < "$f")
      [ -n "$pick" ] || continue
      out=$(printf '%s' "$out" | jq -c --argjson s "$start" --argjson p "$pick" \
        '. + [$p + {start: $s}]')
    done
    break
  done
  printf '%s' "$out"
}

# Attribute a session to a step by its start time falling inside that step's
# active window - the step has been active for `active_ms`, so the window is
# the last `active_ms` of it - and hang the model on the step.
#
# A step's own agent and any subagent it spawned all start inside that window,
# so several sessions matching is the ordinary case rather than a fault. They
# are one answer while they agree; where they DISAGREE the attribution is
# genuinely ambiguous and the model is emitted as null, which the renderer draws
# as a dash. No session in the window is null for the same reason: the run-level
# value would be a guess about a different step.
# Which steps launch an agent at all, which is what decides whether the model
# question is even asked of a cell. The rest - rebase, lint, push, pr, ci - are
# the pipeline's own shell work, and a dash under one of those would read as
# "nobody recorded which model" where the truth is that no model is involved.
#
# Evidence, run 01M1VAGQM160X68A8GQS5YND1Z on this host, 2026-09-07: it
# completed all nine steps and left exactly five session transcripts behind, one
# per agent the pipeline launched - the four steps below plus a fix round, which
# reuses its own step's name rather than adding a tenth.
NM_AGENT_STEPS='["intent","review","test","document"]'

attribute_models() {  # <actives-json> <sessions-json> <now-epoch>
  printf '%s' "$1" | jq -c --argjson ss "$2" --argjson now "$3" \
    --argjson agentsteps "$NM_AGENT_STEPS" '
    def agreed(f): (map(f) | unique) as $u
      | if ($u | length) == 1 then $u[0] else null end;
    map(
      . as $a
      | if ($agentsteps | index($a.step)) == null then $a
        else
          (if ($a.active_ms // null) == null then []
           else ($ss | map(select(.start >= ($now - (($a.active_ms / 1000) | floor)))))
           end) as $c
          | $a + (if ($c | length) == 0
                  then {model: null, effort: null}
                  else ($c | {model: agreed(.model), effort: agreed(.effort)})
                  end)
        end
    )' 2>/dev/null || printf '%s' "$1"
}

# `no-mistakes axi status --run <id>` resolves the repository from the CURRENT
# WORKING DIRECTORY, not from the run id it is handed. The run id scopes WHICH
# run inside that repository; it does not say which repository.
#
# So the command inherits whatever directory the captain happened to run
# bin/fm-crowsnest.sh from, and from anywhere outside a git repository it fails on
# every task that has a run at all. Verified on this host, 2026-09-07, against
# a real completed run:
#
#   cd ~                          exit 1, "error: repo not initialized"
#   cd /tmp                       exit 1, "error: not in a git repository"
#   cd <the project>              exit 0, the run's TOON
#
# That is what the captain saw as `unreadable: axi status failed (exit 1)` on
# every row at once, from a view opened in the home directory.
#
# The repository the RUN belongs to is where the read is done, and the run's own
# record is what names it: a task that points the pipeline at another repository
# runs it in a scratch clone, which is not the task's project. The task's
# project is the fallback for a run whose recorded directory is gone.
# bin/fm-nm-db-lib.sh owns that resolution. The subshell keeps the change local:
# this collector reads several tasks in one pass and must not carry one task's
# directory into the next.
#
# The diagnosis is on STDOUT, not stderr. Stderr carries only the version-update
# banner, which is written on every call including the ones that work, so a
# reader that took stderr for the error would report a bare exit code forever.
#
# The two streams stay SEPARATE. Merging them with 2>&1 would put that banner
# into the TOON that steps_json() parses, so stderr goes to a file the caller
# names and is consulted only on the failure path, as a fallback for a future
# failure mode that does write there.
# The directory change is a precondition to satisfy, not a lookup key: the
# daemon does not scope `--run` to the resolved repository, so a run id read
# from any gated directory returns that run. A recorded project that no longer
# exists is therefore not a reason to refuse the read - there is nothing better
# to do than run where we already are, which is exactly what this did before and
# is no worse. What it must never do is `cd` nowhere silently and call that the
# project, so the two cases are written out rather than leaning on `cd ... ||`.
axi_read() {  # <fallback-dir> <run-id> <stderr-file>
  local dir
  dir=$(fm_nm_db_working_path "$NM_DB" "$2") || dir=$1
  if [ -d "$dir" ]; then
    ( cd "$dir" && run_bounded "$NM_TIMEOUT" no-mistakes axi status --run "$2" 2>"$3" )
  else
    run_bounded "$NM_TIMEOUT" no-mistakes axi status --run "$2" 2>"$3"
  fi
}

# The failed read's own words: its first line of stdout, and failing that the
# first line of stderr that is not the version-update banner.
axi_error() {  # <stdout> <stderr-file>
  local line
  line=$(printf '%s\n' "$1" | grep -v '^[[:space:]]*$' | head -1)
  if [ -z "$line" ] && [ -s "$2" ]; then
    line=$(sed 's/\x1b\[[0-9;]*m//g' "$2" 2>/dev/null |
      grep -v -e '^[[:space:]]*$' -e 'version of no-mistakes' -e '^Run "no-mistakes update"' |
      head -1)
  fi
  printf '%s' "$line" | cut -c1-160
}

# When this task's PR was recorded, which is the moment its BUILDING phase ended
# for a task that never enters the pipeline at all.
#
# A `direct-PR` project has no no-mistakes run, so `run_created` is 0 for every
# one of them and the building step used to have no end at all: the captain saw
# `building running 3h54m` beside a PR that had been open for hours. The end is
# the PR, and this is where the record of it is.
#
# bin/fm-pr-check.sh rewrites state/<id>.meta when it records the PR, so once
# that file names a `pr=` its modification time is when the PR was recorded.
# That later write is exactly what bin/fm-spawned-at-lib.sh works around to find
# the START - it prefers the `spawned_at=` bin/fm-spawn.sh recorded at dispatch,
# and treats the meta's own mtime as approximate for the same reason - so the
# two readings are two halves of one fact about the same file rather than two
# independent guesses.
#
# It answers WHEN only. WHETHER there is a PR at all is asked of the resolved
# link this row's PR, checks and pre-merge cells were all drawn from, at the one
# call site below, and never re-derived here: this function used to grep the same
# meta for `^pr=` itself, which made the stage cell a second answer to a question
# the fleet document already owns - and on 2026-09-16 the two answers differed,
# one row reporting both "no PR exists" and "this PR awaits your word".
#
# It is the record's time, not GitHub's `createdAt`: GitHub's is exact but is
# only read on the CI-bearing cadence, and a building cell that ended at one
# time on the slow refresh and at another on the fast one would move on screen
# for no reason the captain could see. Nothing is invented - an unreadable
# record yields nothing, and the building phase then stays open.
pr_recorded_at() {  # <meta-path> -> epoch seconds, or empty
  [ -e "$1" ] || return 0
  stat -c %Y "$1" 2>/dev/null || true
}

# The fields every agent carries whether or not it has a pipeline, resolved
# once so the two builders below cannot drift apart in how they read the fleet
# document. Sets the FM_ROW_* globals rather than echoing, because several of
# them are needed as separate jq arguments.
row_common() {  # <task-json>
  local task=$1 backend
  # Every field this row reads from its task, in ONE jq rather than one each:
  # a row used to launch twelve here, and launches are most of what a local
  # refresh costs (docs/crowsnest.md "Why it came back"). Split on the unit
  # separator, which `read` does not fold the way it folds a tab.
  IFS=$'\x1f' read -r FM_ROW_ID FM_ROW_KIND FM_ROW_MODE FM_ROW_PROJECT FM_ROW_WORKTREE \
    FM_ROW_WINDOW FM_ROW_ENDPOINT_ALIVE FM_ROW_AGENT_ALIVE backend FM_ROW_PR_URL FM_ROW_META \
    FM_ROW_HARNESS <<< "$(printf '%s' "$task" | jq -r '[.id, (.kind // ""), (.mode // ""),
      (.project // ""), (.paths.worktree.path // ""), (.endpoint.target // ""),
      (if .endpoint.exists then "true" else "false" end), (.endpoint.agent_alive // "not_checked"),
      (.backend // "tmux"), (.pr.url // ""), (.paths.meta.path // ""), (.harness // "")]
      | map(tostring) | join("\u001f")')"
  # Whether the captain has taken this worker's window himself, by either of the
  # two routes bin/fm-ack-lib.sh's fm_captain_driven combines: his own
  # state/<id>.monitor-exempt record (`bin/fm-monitor.sh --exempt`, removed by
  # `--unexempt`), or a tmux client of his sitting in the window right now.
  # Presence is the whole answer for the record - the signature inside it is
  # bin/fm-monitor.sh's own thing to verify, and this view only draws a marker,
  # never an authority - while the attached reading needs no signature at all.
  # The captain's name for this worker after `! crewmate-rename`, or empty
  # (bin/fm-crewmate-rename.sh). Emitted only when set, so a record that was
  # never renamed snapshots byte-identically to before.
  fm_meta_var FM_ROW_NAME "$STATE_DIR/$FM_ROW_ID.meta" display_name
  FM_ROW_CAPTAIN_DRIVING=false
  if fm_captain_driving_marker "$STATE_DIR" "$FM_ROW_ID"; then
    FM_ROW_CAPTAIN_DRIVING=true
  fi
  # The sibling standing declaration: firstmate verified this task has nothing
  # left to do and is purely waiting on somebody outside the fleet
  # (bin/fm-upstream-wait.sh's gate, signed by bin/fm-monitor.sh
  # --upstream-wait). It is carried as its OWN field rather than folded into the
  # one above, because they are different facts about a worker and the row draws
  # each of them - both can hold at once.
  #
  # The ACTION is on the wire as well as the boolean, and that is the difference
  # from the captain-driving marker: "waiting on action from upstream" with no
  # action named is a sentence the captain cannot act on, and the record carries
  # the plain English he asked the crewmate for. Presence and the third field
  # are the whole read, for the same reason the marker above is presence only -
  # verifying the signature is the gate's job, and this view draws a marker,
  # never an authority. A record that does not verify still draws the marker
  # here and is reported as NOT verifying everywhere authority is decided
  # (bin/fm-monitor.sh, bin/fm-bootstrap.sh), which is where a forged one has to
  # surface.
  FM_ROW_UPSTREAM_WAITING=false
  FM_ROW_UPSTREAM_ACTION=
  if [ -f "$STATE_DIR/$FM_ROW_ID.upstream-wait" ]; then
    FM_ROW_UPSTREAM_WAITING=true
    FM_ROW_UPSTREAM_ACTION=$(awk -F'\t' 'NR==1 {print $3; exit}' \
      "$STATE_DIR/$FM_ROW_ID.upstream-wait" 2>/dev/null || true)
  fi
  # `endpoint.exists` only says a pane is there. The deeper probe asks what is
  # RUNNING in it, which distinguishes a torn-down worker from a live one for
  # about 15ms. fm-fleet-snapshot.sh runs it for secondmates only, so it is
  # called directly here rather than widened there.
  #
  # It reports the pane's foreground command, so it cannot see a WEDGED agent:
  # a stuck claude is still claude. It upgrades "a pane exists" to "an agent
  # process exists" and nothing further, which is why the renderer treats
  # `unknown` as unknown rather than as alive.
  if [ "$FM_ROW_AGENT_ALIVE" = "not_checked" ] \
     && [ "$FM_ROW_ENDPOINT_ALIVE" = true ] && [ -n "$FM_ROW_WINDOW" ]; then
    FM_ROW_AGENT_ALIVE=$(fm_backend_agent_alive "$backend" "$FM_ROW_WINDOW" 2>/dev/null || printf 'unknown')
  fi
  # The path comes from the fleet document when it carries one, because
  # bin/fm-fleet-snapshot.sh is this view's owner of fleet state and already
  # resolved it; the standard construction is the fallback for a fleet document
  # that predates the field.
  [ -n "$FM_ROW_META" ] || FM_ROW_META="$STATE_DIR/$FM_ROW_ID.meta"
  # Which model and effort the WORKER itself runs on, from the one machine
  # record of it: the fields bin/fm-spawn.sh wrote at dispatch. `default` means
  # the harness picked, which is not a known model, so it is emitted as absent
  # rather than as the word - a dash on screen is honest and "default" is not
  # the name of anything.
  [ -n "$FM_ROW_HARNESS" ] || FM_ROW_HARNESS=$(fm_meta_get "$FM_ROW_META" harness)
  FM_ROW_MODEL=$(fm_meta_get "$FM_ROW_META" model)
  [ "$FM_ROW_MODEL" != default ] || FM_ROW_MODEL=
  FM_ROW_EFFORT=$(fm_meta_get "$FM_ROW_META" effort)
  [ "$FM_ROW_EFFORT" != default ] || FM_ROW_EFFORT=
}

agent_json() {  # <task-json>
  local task=$1 id kind mode project worktree window branch endpoint_alive agent_alive pr_url
  local idx run_id run_status run_updated run_created run_number axi rc steps actives ci meta skip_local skip_ci
  local run_count prev_ended run_head run_worktree run_error default_branch run_inv='' run_pr_text='' pr_text=null

  row_common "$task"
  id=$FM_ROW_ID
  FM_TARGETS_FILE="$ROWS_DIR/targets.$id"
  # The behind-main read, started now and joined after the GitHub read below,
  # so its git work hides behind a network wait rather than adding to the row.
  local stale_file="$ROWS_DIR/stale.$id" stale_pid
  "$SCRIPT_DIR/fm-stale-base.sh" --records "$id" > "$stale_file" 2>/dev/null &
  stale_pid=$!
  kind=$FM_ROW_KIND
  mode=$FM_ROW_MODE
  project=$FM_ROW_PROJECT
  worktree=$FM_ROW_WORKTREE
  window=$FM_ROW_WINDOW
  endpoint_alive=$FM_ROW_ENDPOINT_ALIVE
  agent_alive=$FM_ROW_AGENT_ALIVE
  pr_url=$FM_ROW_PR_URL
  meta=$FM_ROW_META
  branch="fm/$id"

  # The captain's testing skips, read from the task's OWN record and nothing
  # else - never a status log, never the brief. bin/fm-spawn.sh is the only
  # thing that writes them at dispatch, and bin/fm-testing-skip-lib.sh is the
  # one reader of what it wrote, so this view and the merge gate's waiver
  # banner cannot disagree about which stages a task never runs.
  #
  # Copied out of the library's globals immediately, because the attestation
  # resolution below reads the same flags for its own purposes and leaves those
  # globals holding ITS answer. Reading them again after that call would work
  # today only because it happens to be handed the same record.
  fm_testing_skip_read "$meta"
  skip_local=false
  skip_ci=false
  [ "$FM_TESTING_SKIP_LOCAL" = off ] || skip_local=true
  [ "$FM_TESTING_SKIP_CI" = off ] || skip_ci=true

  steps='[]'
  actives='[]'
  waiting_on=''
  open_questions=0
  run_id=''
  run_status=''
  run_updated=0
  run_created=0
  run_number=null
  prev_ended=0
  run_head=''
  run_worktree=''
  run_error=''
  default_branch=main
  local collect_ok=true collect_reason='' collect_source=axi

  local plan='[]' history='' granted hist_created hist_status
  idx=$(run_index "$branch")
  # A LOCAL testing skip, the captain's rule (2026-12-29). Granted after the
  # branch had already run no-mistakes, its runs are history: ELN's Bureaucrat
  # was granted one after run #10 and kept drawing run #10, its FAIL and its
  # restart message. The row then draws the whole pipeline the last run had,
  # every stage skipped, with none of that run's number, message, times or
  # results. bin/fm-authority.sh records the grant's time as
  # local_skip_granted_at: a run created after it is newer than the grant and
  # drawn as a normal run; with no readable grant time a run still going is
  # drawn as today and a finished one counts as history. A local-skip task that
  # never ran no-mistakes draws the short line, building to pre-merge.
  if [ "$skip_local" = true ]; then
    if [ -z "$idx" ]; then
      history=never
    else
      hist_status=$(printf '%s' "$idx" | cut -d'|' -f2)
      hist_created=$(printf '%s' "$idx" | cut -d'|' -f4)
      granted=$(fm_meta_get "$meta" local_skip_granted_at)
      case "$granted" in
        ''|*[!0-9]*)
          case $hist_status in completed|failed|cancelled) history=$(printf '%s' "$idx" | cut -d'|' -f1) ;; esac ;;
        *)
          case "$hist_created" in
            ''|*[!0-9]*) ;;
            *) [ "$granted" -le "$hist_created" ] || history=$(printf '%s' "$idx" | cut -d'|' -f1) ;;
          esac ;;
      esac
      [ -z "$history" ] || idx=
    fi
  fi
  if [ -z "$idx" ]; then
    collect_reason='no pipeline run for this branch'
    # What this row will run, only where history speaks for it: this row's
    # repository under the build installed now. Empty otherwise, and the viewer
    # then draws only the stages every task has.
    case "$history" in
      '') plan=$(fm_nm_db_plan "$NM_DB" "$project" "${NM_BUILD:-}" 2>/dev/null | jq -R . | jq -sc .) ;;
      never) ;;
      *)
        collect_reason="the local testing skip was granted after this branch's last pipeline run"
        plan=$(sqlite3 "file:$NM_DB?mode=ro" "SELECT step_name FROM step_results WHERE run_id = '$history' ORDER BY step_order;" \
          2>/dev/null | jq -R . | jq -sc .) ;;
    esac
    [ -n "$plan" ] || plan='[]'
  else
    # The error text is the last field on purpose: `read` hands the remainder
    # of the line to the last name, so a separator inside the text stays in it.
    IFS='|' read -r run_id run_status run_updated run_created run_count \
      prev_ended run_head run_worktree default_branch run_inv run_pr_text run_error <<<"$idx"
    # Never 0: a branch with a run always has at least one, so a zero here would
    # mean the read went wrong, and blank is the honest answer for that.
    case ${run_count:-} in
      ''|0|*[!0-9]*) run_number=null ;;
      *) run_number=$run_count ;;
    esac
    case ${prev_ended:-} in ''|*[!0-9]*) prev_ended=0 ;; esac
    # The PR text record, stated only when it reads cleanly: a request time,
    # an acceptance time or null while it is being written, and the run whose
    # text was reused, which the viewer counts as accepted from the start.
    if [ -n "$run_pr_text" ]; then
      local pt_req pt_acc pt_from
      IFS='=' read -r pt_req pt_acc pt_from <<<"$run_pr_text"
      case "$pt_req:$pt_acc" in
        *[!0-9:]*|:*|*:) ;;
        *) pr_text=$(jq -nc --argjson r "$pt_req" --argjson a "$pt_acc" --arg f "$pt_from" \
             '{requested_at:$r, accepted_at:(if $a == 0 then null else $a end),
               reused_from:(if $f == "" then null else $f end)}') ;;
      esac
    fi
    case ${run_updated:-} in ''|*[!0-9]*) run_updated=0 ;; esac
    case ${run_created:-} in ''|*[!0-9]*) run_created=0 ;; esac
    local axi_err
    axi_err="$ROWS_DIR/axi-err.$id"
    axi=$(axi_read "$project" "$run_id" "$axi_err")
    rc=$?
    if [ $rc -ne 0 ] || [ -z "$axi" ]; then
      # A failed, timed-out, or SILENT read is reported in the command's own
      # words. An exit code alone tells the captain a read failed and nothing
      # they can act on, and the whole of the cwd defect above was invisible
      # behind one.
      #
      # Exit 0 with an empty stdout is its own outcome, neither of the other
      # two: measured 2026-09-07 on v1.37.0, one healthy running task's
      # `axi status --run` printed nothing at all while its siblings printed
      # their normal body (bin/fm-nm-db-lib.sh's header carries the evidence).
      local why
      if [ "$rc" = 124 ]; then
        why="axi status timed out after ${NM_TIMEOUT}s"
      elif [ "$rc" = 0 ]; then
        why='axi printed nothing'
      else
        why=$(axi_error "$axi" "$axi_err")
        if [ -n "$why" ]; then
          why="axi status failed (exit $rc): $why"
        else
          why="axi status failed (exit $rc)"
        fi
      fi
      # The daemon's own database is the truth the CLI was rendering, so it is
      # read directly rather than reporting a healthy run as unreadable. It
      # must NOT fall back to the last known state or to pending: pending reads
      # as "not started yet", which is a different claim from "we could not
      # find out", and that claim is only made when BOTH sources fail.
      # Through a FILE, not a command substitution. The library states why it
      # returned nothing in FM_NM_DB_REASON, and a substitution runs in a
      # subshell, so that assignment dies with it and the captain is handed a
      # bare `db: ` where the reason should be.
      local db_out="$ROWS_DIR/db.$id"
      if fm_nm_db_toon "$NM_DB" "$run_id" > "$db_out" 2>/dev/null; then
        axi=$(cat "$db_out")
        collect_source=db
      else
        collect_ok=false
        collect_reason="$why; db: ${FM_NM_DB_REASON:-no reason recorded}"
      fi
      rm -f "$db_out"
    fi
    rm -f "$axi_err"
    if [ "$collect_ok" = true ]; then
      steps=$(steps_json "$axi")
      actives=$(active_steps_json "$axi")
      [ -n "$pr_url" ] || pr_url=$(toon_field "$axi" pr)
      # The review conversation's own park. The fork's review step
      # (kirangathani/no-mistakes 31b58c7) marks the gate `waiting_on: answers`
      # and lists the still-open questions beside it, and that state is neither
      # running nor wedged: the reviewer has said everything it can and is
      # waiting on the captain. It is carried as its own field rather than
      # inferred from the step status, which cannot tell the two parks apart.
      # The value is under the gate object, so it is grepped rather than read
      # through toon_field, which only reads top-level keys.
      if printf '%s\n' "$axi" | grep -Eq '^[[:space:]]*waiting_on:[[:space:]]*"?answers"?'; then
        waiting_on=answers
        open_questions=$(printf '%s\n' "$axi" | grep -oE 'review_questions\[[0-9]+\]' | head -1 | grep -oE '[0-9]+')
        [ -n "$open_questions" ] || open_questions=0
      fi
    fi
  fi

  # Where this row's PR comes from: the record (or the run's own `pr:` field),
  # GitHub after verifying the worker's report, GitHub's own answer for the
  # task's branch, or nowhere. A report that could not be verified - under
  # --no-ci, or failing any test above - is carried as `pr.reported` with its
  # reason and is never this row's PR.
  #
  # A report naming a DIFFERENT PR from the record is the record lagging: a task
  # that has moved on to a newer PR, or a record the watcher has not caught up
  # with. It wins only once verified AND opened later than the recorded one, so
  # a newer record is never displaced by an older report still in the log.
  local pr_source='' pr_created=0 ci_pre='' reported='' reported_why='' ci_rec=''
  local lookup_result='' lookup_reason=''
  [ -z "$pr_url" ] || pr_source=record
  reported=$(fm_pr_reported_url "$STATE_DIR/$id.status")
  if [ -n "$reported" ] && [ "$reported" = "$pr_url" ]; then
    reported=
  elif [ -n "$reported" ]; then
    if [ "$WANT_CI" != 1 ]; then
      reported_why="GitHub is not read with --no-ci"
    elif verify_reported_pr "$reported" "$id" "$meta" "$worktree"; then
      local rep_created
      rep_created=$(printf '%s' "$FM_REPORTED_CI" | jq -r '.created_epoch // 0')
      if [ -n "$pr_url" ]; then
        ci_rec=$(ci_json "$pr_url" "$id" "$meta")
      fi
      if [ -z "$pr_url" ] || [ "$(printf '%s' "$ci_rec" | jq -r '.created_epoch // 0')" -lt "$rep_created" ]; then
        pr_url=$reported
        pr_source=github
        ci_pre=$FM_REPORTED_CI
        pr_created=$rep_created
      else
        ci_pre=$ci_rec
      fi
      reported=
    else
      reported_why=$FM_REPORTED_WHY
    fi
    # A recorded PR stands over a report that could not displace it.
    [ -z "$pr_url" ] || { reported=; reported_why=; }
  fi
  if [ -z "$pr_url" ] && [ -z "$reported" ] && [ "$WANT_CI" = 1 ] && [ "$mode" != local-only ]; then
    if lookup_branch_pr "$id" "$meta" "$worktree"; then
      pr_url=$FM_LOOKUP_URL
      pr_source=github
      ci_pre=$FM_REPORTED_CI
      pr_created=$(printf '%s' "$ci_pre" | jq -r '.created_epoch // 0')
    elif [ "$FM_LOOKUP_RESULT" = unverified ]; then
      reported=$FM_LOOKUP_URL
      reported_why=$FM_LOOKUP_REASON
    fi
    lookup_result=$FM_LOOKUP_RESULT
    lookup_reason=$FM_LOOKUP_REASON
  fi

  # The worker's own implementation phase, which no pipeline record describes
  # because it happens before the pipeline exists. Both ends are machine
  # records: it starts at the dispatch time bin/fm-spawned-at-lib.sh reads, and
  # it ends when the daemon created the run for that branch. A task with no run
  # yet is still building, and that is the ordinary state of most of a task's
  # life.
  #
  # No readable dispatch time means the start is not known, and the step reports
  # a status this renderer maps to unknown rather than to pending - "not started
  # yet" is a claim, and it is the wrong one for a worker that is demonstrably
  # running.
  # Only when the pipeline read succeeded. `collection.ok` false means the whole
  # of this agent's step list could not be established, and the renderer draws
  # every cell unknown on the strength of it; one step slipped in beside that
  # would be a fact reported inside a frame that says nothing is known.
  local built_at build_step build_active=''
  built_at=$(fm_spawned_at "$STATE_DIR" "$id")
  # Run #N, for N of two or more, begins where Run #N-1 ended. The captain's
  # rule is that this box measures the CURRENT building phase: the time the
  # earlier runs took, and the building before them, is not counted again, so
  # a fifth run does not open on `building 14h38m` (seen 2026-09-15). Run #1
  # still starts at dispatch.
  if [ "${prev_ended:-0}" -gt 0 ]; then
    built_at=$prev_ended
  fi
  # A start later than the run it is supposed to precede is not a start. It
  # means every record of the real one has been rewritten since, so the length
  # of the building phase is not known and the cell says so rather than
  # reporting a negative interval as a plausible short one.
  if [ -n "$built_at" ] && [ "${run_created:-0}" -gt 0 ] && [ "$built_at" -gt "$run_created" ]; then
    built_at=
  fi
  # A task with no pipeline run of its own ends its building phase at the PR.
  # Every `direct-PR` task is in that position permanently, and a no-mistakes
  # task is in it only before its run exists, where there is no PR yet either.
  # The PR is what ENDS the phase; the record's time only measures it. So a
  # recorded PR ends it even when that time is unusable - no readable dispatch
  # time, or a record rewritten no later than dispatch - and the cell then says
  # done with no duration rather than `running` beside a delivered PR, or
  # `unknown` about a phase whose end is a fact.
  local build_end=${run_created:-0}
  local pr_at='' pr_delivered=0
  if [ "${run_created:-0}" -le 0 ] && [ -n "$pr_url" ]; then
    pr_delivered=1
    # A PR verified on GitHub has no record to date it, and GitHub's own
    # opening time is exact; it is only ever read on the CI-bearing refresh,
    # which is the only refresh that can verify it at all.
    if [ "$pr_source" = github ]; then
      pr_at=$pr_created
    else
      pr_at=$(pr_recorded_at "$meta")
    fi
    if [ -n "$pr_at" ] && [ -n "$built_at" ] && [ "$pr_at" -gt "$built_at" ]; then
      build_end=$pr_at
    else
      pr_at=
    fi
  fi
  # A run that ended without completing - failed or cancelled - handed the
  # branch back to its worker (`branch_sync.state: custody_returned`). While
  # that worker's endpoint still resolves it is building AGAIN, from the run's
  # last write until now, and the row says so with the running band instead of
  # drawing a finished phase beside a dead run's steps: on 2026-09-15 the
  # captain watched `building 1h29m` and `review FAIL` over a worker that had
  # been busy for 27 minutes since the daemon died under its review. A gone
  # worker builds nothing and keeps the completed interval.
  local rebuilding=0
  case $run_status in
    failed|cancelled)
      if [ "$endpoint_alive" = true ] && [ "${run_updated:-0}" -gt 0 ]; then
        rebuilding=1
      fi ;;
  esac
  if [ "$rebuilding" = 1 ]; then
    local since=$(( (NOW_EPOCH - run_updated) * 1000 ))
    [ "$since" -ge 0 ] || since=0
    build_step='{"step":"building","status":"running","findings":0,"duration_ms":0}'
    build_active="{\"step\":\"building\",\"status\":\"running\",\"active_for\":\"\",\"active_ms\":$since,\"last_activity\":\"\",\"agent_pid\":\"\",\"round\":\"\"}"
  elif [ "$pr_delivered" = 1 ] && [ "$build_end" -le 0 ]; then
    build_step='{"step":"building","status":"completed","findings":0,"duration_ms":null}'
  elif [ -n "$reported" ] && [ "${run_created:-0}" -le 0 ]; then
    # The worker says it delivered and nothing could confirm it, so whether the
    # phase has ended is not known: neither `running` nor done.
    build_step='{"step":"building","status":"unknown","findings":0,"duration_ms":0}'
  elif [ -z "$built_at" ]; then
    build_step='{"step":"building","status":"unknown","findings":0,"duration_ms":0}'
  elif [ "$build_end" -gt 0 ]; then
    local ms=$(( (build_end - built_at) * 1000 ))
    build_step="{\"step\":\"building\",\"status\":\"completed\",\"findings\":0,\"duration_ms\":$ms}"
  else
    build_step='{"step":"building","status":"running","findings":0,"duration_ms":0}'
    # active_for is the tool's own humanised string for a step it owns; this
    # step is not one of its own, so the field is empty and active_ms - the only
    # value the renderer reads - is computed from the two epochs directly.
    build_active="{\"step\":\"building\",\"status\":\"running\",\"active_for\":\"\",\"active_ms\":$(( (NOW_EPOCH - built_at) * 1000 )),\"last_activity\":\"\",\"agent_pid\":\"\",\"round\":\"\"}"
  fi

  # What the worker is doing AFTER its PR is open, which is not building and is
  # not the pipeline either: it is answering review, and on a `direct-PR`
  # project it is the whole of the rest of the task's life. Ending building at
  # the PR without stating this would draw a live worker as a row of finished
  # boxes.
  #
  # It is a FACT ABOUT THE AGENT, not a tenth step. The renderer draws it as a
  # marker under the push+PR box, whose own aftermath it is; a step of its own
  # would have said the row grew a stage the pipeline does not have, and
  # `steps` stays exactly the run's own steps, in its order, plus `building`.
  #
  # It is claimed only on the evidence for it: a recorded PR, no pipeline run to
  # own the work instead, and a worker still there. A gone worker leaves it null
  # rather than counting time against nobody.
  local rework=null
  if [ -n "$pr_at" ] && [ "$endpoint_alive" = true ]; then
    rework="{\"active_ms\":$(( (NOW_EPOCH - pr_at) * 1000 ))}"
  fi

  # Which model is pushing each ACTIVE pipeline step through, attributed from
  # the run's own session transcripts. Paid only when there is an active step to
  # attribute, so a finished or not-yet-started run reads no transcript at all.
  if [ "$actives" != '[]' ] && [ -n "$run_id" ]; then
    actives=$(attribute_models "$actives" "$(sessions_json "$run_id")" "$NOW_EPOCH")
  fi
  # building is the WORKER's own step, so its model is the worker's own record
  # and never a transcript. The renderer reads it from `worker` directly.
  if [ "$collect_ok" = true ]; then
    steps=$(printf '%s' "$steps" | jq -c --argjson b "$build_step" '[$b] + .')
    if [ -n "$build_active" ]; then
      actives=$(printf '%s' "$actives" | jq -c --argjson b "$build_active" '[$b] + .')
    fi
  else
    actives='[]'
  fi

  # A live no-mistakes run brings main in itself, through its own rebase step,
  # so the catch-up read below is not asked of it.
  local run_present_live=0
  if [ -n "$run_id" ]; then
    case $run_status in completed|failed|cancelled) ;; *) run_present_live=1 ;; esac
  fi

  ci=$(ci_unread "skipped")
  if [ "$WANT_CI" = 1 ] && [ -n "$pr_url" ]; then
    if [ -n "$ci_pre" ]; then ci=$ci_pre; else ci=$(ci_json "$pr_url" "$id" "$meta"); fi
    # Checks on a head the live run will replace. Claimed only on the evidence
    # for it: a GitHub head that was read and differs from the run's own, a run
    # still going on a worker still there, and a rebase step already completed -
    # before that the run has not decided what head it will push. Under --no-ci
    # there is no GitHub head and the question is not asked. A completed run's
    # head IS the pushed head, and a terminal run pushes nothing more.
    local ci_head sup=null
    ci_head=$(printf '%s' "$ci" | jq -r '.head // ""')
    if [ "$collect_ok" = true ] && [ "$endpoint_alive" = true ] &&
       [ -n "$ci_head" ] && [ -n "$run_head" ] && [ "$ci_head" != "$run_head" ]; then
      case $run_status in
        failed|cancelled|completed) ;;
        *)
          if [ "$(printf '%s' "$steps" | jq -r '[.[] | select(.step == "rebase") | .status][0] // ""')" = completed ]; then
            sup=$(superseded_json "$run_worktree" "$ci_head" "$run_head" "$default_branch")
          fi ;;
      esac
    fi
    ci=$(printf '%s' "$ci" | jq -c --argjson s "$sup" '.superseded = $s')
  fi

  # The run's own agents, by step: `{<step>: {model, mode, effort}}`, each null
  # where the records name none.
  local invocations
  invocations=$(printf '%s' "$run_inv" | jq -Rc 'split(";") | map(select(. != "") | split("=")
    | {key: .[0], value: ([.[1], .[2], .[3]] | map(if (. // "") == "" then null else . end)
        | {model: .[0], mode: .[1], effort: .[2]})}) | from_entries')
  [ -n "$invocations" ] || invocations='{}'
  local stale_ok=true catch_up
  wait "$stale_pid" || stale_ok=false
  catch_up=$(catch_up_json "$stale_ok" "$stale_file" "$id" "$worktree" "$pr_url" "$run_present_live" "$ci")

  # The number the view labels the PR with comes from the same parser the CI
  # read used, so a link one of them refuses cannot be numbered by the other.
  local pr_num=
  if [ -n "$pr_url" ] && fm_pr_url_parse "$pr_url"; then
    pr_num=$FM_PR_NUMBER
  fi

  jq -n \
    --arg id "$id" \
    --arg branch "$branch" \
    --arg project "$project" \
    --arg worktree "$worktree" \
    --arg window "$window" \
    --arg kind "$kind" \
    --arg mode "$mode" \
    --arg pr_url "$pr_url" \
    --arg pr_source "$pr_source" \
    --arg reported "$reported" \
    --arg reported_why "$reported_why" \
    --arg lookup_result "$lookup_result" \
    --arg lookup_reason "$lookup_reason" \
    --arg run_id "$run_id" \
    --arg run_status "$run_status" \
    --arg waiting_on "$waiting_on" \
    --argjson open_questions "${open_questions:-0}" \
    --arg run_error "$run_error" \
    --arg run_head "$run_head" \
    --arg agent_alive "$agent_alive" \
    --arg collect_reason "$collect_reason" \
    --arg collect_source "$collect_source" \
    --arg now_iso "$NOW_ISO" \
    --argjson now_epoch "$NOW_EPOCH" \
    --argjson run_updated "${run_updated:-0}" \
    --argjson endpoint_alive "$endpoint_alive" \
    --argjson collect_ok "$collect_ok" \
    --argjson pr_num "${pr_num:-null}" \
    --argjson rework "$rework" \
    --argjson captain_driving "$FM_ROW_CAPTAIN_DRIVING" \
    --arg display_name "$FM_ROW_NAME" \
    --argjson upstream_waiting "$FM_ROW_UPSTREAM_WAITING" \
    --arg upstream_action "$FM_ROW_UPSTREAM_ACTION" \
    --argjson skip_local "$skip_local" \
    --argjson skip_ci "$skip_ci" \
    --argjson run_number "$run_number" \
    --arg harness "$FM_ROW_HARNESS" \
    --arg w_model "$FM_ROW_MODEL" \
    --arg w_effort "$FM_ROW_EFFORT" \
    --argjson steps "$steps" \
    --argjson actives "$actives" \
    --argjson plan "$plan" \
    --argjson ci "$ci" \
    --argjson catch_up "$catch_up" \
    --argjson stage_agents "$invocations" \
    --argjson pr_text "$pr_text" \
    '{
      id:$id, branch:$branch, project:$project, worktree:$worktree,
      window:$window, kind:$kind, mode:$mode,
      pipeline:true,
      catch_up:$catch_up,
      stage_agents:$stage_agents,
      pr_text:$pr_text,
      state:null,
      run_number:$run_number,
      endpoint_alive:$endpoint_alive,
      agent_alive:$agent_alive,
      captain_driving:$captain_driving,
      upstream_wait:{waiting:$upstream_waiting, action:$upstream_action},
      skips:{local:$skip_local, ci:$skip_ci},
      rework:$rework,
      worker:{
        harness:(if $harness == "" then null else $harness end),
        model:(if $w_model == "" then null else $w_model end),
        effort:(if $w_effort == "" then null else $w_effort end)
      },
      pr:{url:(if $pr_url == "" then null else $pr_url end), number:$pr_num,
          source:(if $pr_source == "" then null else $pr_source end),
          reported:(if $reported == "" then null else {url:$reported, unverified:$reported_why} end),
          lookup:(if $lookup_result == "" then null else {result:$lookup_result, reason:$lookup_reason} end)},
      collection:{ok:$collect_ok, reason:$collect_reason, source:$collect_source,
                  at:$now_iso, epoch:$now_epoch},
      run:{
        present:($run_id != ""),
        id:$run_id, status:$run_status,
        waiting_on:(if $waiting_on == "" then null else $waiting_on end),
        open_questions:$open_questions,
        error:$run_error, head:$run_head,
        db_updated_epoch:$run_updated,
        db_age_seconds:(if $run_updated > 0 then ($now_epoch - $run_updated) else null end)
      },
      steps:$steps,
      active_steps:$actives,
      plan:$plan,
      ci:$ci
    } + (if $display_name == "" then {} else {name:$display_name} end)'
}

# A live worker that runs no no-mistakes pipeline: a scout, a secondmate.
#
# It gets an agent record like any other live worker, because being drawn is
# what liveness earns - the view once filtered these out entirely and reported
# `0 agents` beside a demonstrably running scout, which reads as a fault in the
# view rather than as the healthy fleet it was. What it does NOT get is a run,
# steps, or checks: there is no pipeline behind it, and nine permanently empty
# boxes would be an invented journey. `pipeline:false` is the field that says
# so, stated rather than left for the renderer to infer from the kind string.
#
# Its one substantive fact is the state, and that is READ rather than derived.
# bin/fm-crew-state.sh already owns reconciling a crew's current state out of
# its run step, its pane and its append-only status log, so a second reading
# here would be a second answer to a question the fleet already has one owner
# for. A read that fails or times out reports ok:false; it never falls back to
# the status log's last line, which is a wake EVENT and not a current state.
crew_state_json() {  # <task-id>
  local id=$1 line rest
  # FM_HOME and FM_ROOT_OVERRIDE are passed because this script defaults them
  # internally and an internal default is not in the environment. Anything the
  # CALLER set - FM_STATE_OVERRIDE above all - is already exported and inherits
  # on its own, so re-passing it would be a second copy that could disagree.
  line=$(
    run_bounded "$STATE_TIMEOUT" env \
      FM_ROOT_OVERRIDE="$FM_ROOT" FM_HOME="$FM_HOME" \
      "$SCRIPT_DIR/fm-crew-state.sh" "$id" 2>/dev/null | head -1
  ) || line=
  case "$line" in
    "state: "*) ;;
    *)
      jq -n --arg r "${line:-current-state read failed or timed out}" \
        '{ok:false, value:"", source:"", detail:"", reason:$r}'
      return ;;
  esac
  # `state: <v> · source: <s> · <detail>`, whose separator and field order are
  # bin/fm-crew-state.sh's own contract. The detail is everything after the
  # second separator and may contain further separators of its own, so it is
  # taken as the remainder rather than as a third field.
  rest=${line#state: }
  local value=${rest%% · *}
  rest=${rest#"$value"}
  rest=${rest# · }
  local source=${rest%% · *}
  source=${source#source: }
  local detail=${rest#*" · "}
  [ "$detail" != "$rest" ] || detail=
  jq -n --arg v "$value" --arg s "$source" --arg d "$detail" \
    '{ok:true, value:$v, source:$s, detail:$d, reason:""}'
}

compact_json() {  # <task-json>
  local task=$1 state

  row_common "$task"
  state=$(crew_state_json "$FM_ROW_ID")

  jq -n \
    --arg id "$FM_ROW_ID" \
    --arg branch "fm/$FM_ROW_ID" \
    --arg project "$FM_ROW_PROJECT" \
    --arg worktree "$FM_ROW_WORKTREE" \
    --arg window "$FM_ROW_WINDOW" \
    --arg kind "$FM_ROW_KIND" \
    --arg mode "$FM_ROW_MODE" \
    --arg agent_alive "$FM_ROW_AGENT_ALIVE" \
    --arg harness "$FM_ROW_HARNESS" \
    --arg w_model "$FM_ROW_MODEL" \
    --arg w_effort "$FM_ROW_EFFORT" \
    --arg pr_url "$FM_ROW_PR_URL" \
    --arg now_iso "$NOW_ISO" \
    --argjson now_epoch "$NOW_EPOCH" \
    --argjson endpoint_alive "$FM_ROW_ENDPOINT_ALIVE" \
    --argjson state "$state" \
    --argjson captain_driving "$FM_ROW_CAPTAIN_DRIVING" \
    --arg display_name "$FM_ROW_NAME" \
    --argjson upstream_waiting "$FM_ROW_UPSTREAM_WAITING" \
    --arg upstream_action "$FM_ROW_UPSTREAM_ACTION" \
    --argjson ci "$CI_EMPTY" \
    '{
      id:$id, branch:$branch, project:$project, worktree:$worktree,
      window:$window, kind:$kind, mode:$mode,
      pipeline:false,
      run_number:null,
      state:$state,
      endpoint_alive:$endpoint_alive,
      agent_alive:$agent_alive,
      captain_driving:$captain_driving,
      upstream_wait:{waiting:$upstream_waiting, action:$upstream_action},
      skips:{local:false, ci:false},
      rework:null,
      worker:{
        harness:(if $harness == "" then null else $harness end),
        model:(if $w_model == "" then null else $w_model end),
        effort:(if $w_effort == "" then null else $w_effort end)
      },
      pr:{url:(if $pr_url == "" then null else $pr_url end), number:null},
      collection:{ok:true, reason:"this worker runs no pipeline", source:"",
                  at:$now_iso, epoch:$now_epoch},
      run:{present:false, id:"", status:"", waiting_on:null, open_questions:0,
           db_updated_epoch:0, db_age_seconds:null},
      steps:[],
      active_steps:[],
      ci:($ci | .collection.reason = "this worker opens no PR")
    } + (if $display_name == "" then {} else {name:$display_name} end)'
}

if [ -n "${FM_CROWSNEST_SNAPSHOT_FLEET_JSON:-}" ]; then
  FLEET=$(cat "$FM_CROWSNEST_SNAPSHOT_FLEET_JSON") || {
    echo "fm-crowsnest-snapshot: cannot read $FM_CROWSNEST_SNAPSHOT_FLEET_JSON" >&2
    exit 1
  }
else
  FLEET=$(
    FM_ROOT_OVERRIDE="$FM_ROOT" FM_HOME="$FM_HOME" \
      "$SCRIPT_DIR/fm-fleet-snapshot.sh" --flow-tasks-json 2>/dev/null
  ) || FLEET=
fi

# The fleet read is the one hard dependency: without the agent list there is
# nothing to draw, and an empty document would read as an empty fleet, which is
# a different and much more dangerous claim than a failure.
if [ -z "$FLEET" ] || ! printf '%s' "$FLEET" | jq -e '.tasks' >/dev/null 2>&1; then
  echo "fm-crowsnest-snapshot: fleet snapshot unavailable; refusing to emit an empty fleet" >&2
  exit 1
fi

SCOPED=$(printf '%s' "$FLEET" | jq -c --arg only "$ONLY_TASK" '
  [ .tasks[] | select($only == "" or .id == $only) ]')
# Membership is liveness and nothing else. Kind decides what an agent carries,
# never whether it is on screen: a scout and a secondmate run no pipeline, so
# they carry a state reading instead of a run, and they are drawn compactly
# rather than under boxes they do not have.
#
# `endpoint.exists` is bin/fm-fleet-snapshot.sh's own reading of
# fm_backend_target_exists, the fleet's single owner of "does this recorded
# endpoint still resolve". It is consumed here rather than re-derived, so the
# view can never disagree with the rest of firstmate about which workers are
# running. null means no endpoint was ever recorded, which is not a live worker
# either, and is a different reason worth naming.
#
# The live set is emitted pipeline-agents-first so the wire order is the draw
# order and the renderer needs no sort of its own.
ORDER='([ .[] | select(.kind == "ship") ] + [ .[] | select(.kind != "ship") ])[]'
if [ "$INCLUDE_DEAD" = 1 ]; then
  TASKS=$(printf '%s' "$SCOPED" | jq -c "$ORDER")
  OMITTED='[]'
else
  TASKS=$(printf '%s' "$SCOPED" | jq -c "[ .[] | select(.endpoint.exists == true) ] | $ORDER")
  OMITTED=$(printf '%s' "$SCOPED" | jq -c '[
    .[]
    | select(.endpoint.exists != true)
    | {id, kind:(.kind // ""), window:(.endpoint.target // null),
       reason:(if .endpoint.exists == false
               then "recorded window no longer exists"
               else "no endpoint recorded" end)}
  ]')
fi

# Every scratch file of this run, the rows' own included, lives in ROWS_DIR, so
# a run the viewer stops part way leaves nothing behind.
ROWS_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-crowsnest-agents.XXXXXX")
AGENTS_FILE="$ROWS_DIR/agents.json"
trap 'rm -rf "$ROWS_DIR"' EXIT
# A signal ends the run. A trap that only cleaned up would let bash carry on
# with the next row, and the viewer stops a superseded refresh with SIGTERM.
trap 'exit 130' INT
trap 'exit 143' TERM

row_json() {  # <task-json>
  if [ "$(printf '%s' "$1" | jq -r '.kind // ""')" = ship ]; then
    agent_json "$1" | jq -c '.'
  else
    compact_json "$1" | jq -c '.'
  fi
}

# Rows are collected concurrently, because each row's time is mostly a GitHub
# or daemon read that waits on something else: one after another, nine rows
# took 7.5-15 s, about 4 s of it six GitHub reads in a row (docs/crowsnest.md
# "Cost"). Each row writes only its own numbered file and is joined in number
# order, so the wire order is still the draw order. The run-index column probe
# is primed here so the rows inherit it rather than each repeating it.
# ponytail: a fixed cap of 8 rows at once, a knob if a fleet ever needs another.
ROW_JOBS=8
# The installed no-mistakes build, read once: `no-mistakes --version` prints
# `no-mistakes version <version> (<commit>) <date>` (buildinfo.String() under
# cobra's default template). Only the commit in parentheses is kept, because it
# is what runs.no_mistakes_build_sha records, and it is what decides whether a
# past run's plan is the plan this binary will run (bin/fm-nm-db-lib.sh's
# fm_nm_db_plan). Unreadable means no plan is claimed for any row.
NM_BUILD=$(run_bounded "$NM_TIMEOUT" no-mistakes --version 2>/dev/null |
  sed -n 's/.*(\([0-9a-f]\{7,40\}\)).*/\1/p' | head -1)
export NM_BUILD
if [ -f "$NM_DB" ] && command -v sqlite3 >/dev/null 2>&1; then
  run_index_has id || true
fi
ROWS=0
ROW_PIDS=()
while IFS= read -r task; do
  [ -n "$task" ] || continue
  ROWS=$((ROWS + 1))
  row_json "$task" > "$ROWS_DIR/$ROWS" &
  ROW_PIDS+=("$!")
  if [ "${#ROW_PIDS[@]}" -ge "$ROW_JOBS" ]; then
    wait "${ROW_PIDS[0]}"
    ROW_PIDS=("${ROW_PIDS[@]:1}")
  fi
done <<EOF
$TASKS
EOF
wait
{
  printf '['
  i=1
  while [ "$i" -le "$ROWS" ]; do
    [ "$i" = 1 ] || printf ','
    cat "$ROWS_DIR/$i"
    i=$((i + 1))
  done
  printf ']'
} > "$AGENTS_FILE"

# What GitHub is to be asked, gathered from every row and de-duplicated: a PR
# two rows name is one question.
TARGETS_FILE="$ROWS_DIR/github-targets.json"
cat "$ROWS_DIR"/targets.* 2>/dev/null | sort -u | jq -R -s '
  split("\n") | map(select(. != "") | split("\t"))
  | { prs: map(select(.[0] == "pr") | {key: .[1], owner: .[2], repo: .[3], number: (.[4] | tonumber)}),
      heads: map(select(.[0] == "head") | {key: .[1], owner: .[2], repo: .[3], branch: .[4]}) }' > "$TARGETS_FILE"

# The agents array is passed by FILE, never as an argv string. fm-fleet-snapshot.sh
# passes its whole document through a single --argjson argument, so it stops
# working entirely once the fleet outgrows ARG_MAX; this script must not inherit
# that ceiling.
# The old id for a view opened before the rename, which refreshes through
# bin/fm-flow-snapshot.sh (bin/fm-crowsnest-legacy-lib.sh).
SCHEMA=crowsnest-snapshot.v2
[ "${FM_CROWSNEST_LEGACY_SCHEMA:-}" != 1 ] || SCHEMA=fm-flow-snapshot.v2
jq -n \
  --arg schema "$SCHEMA" \
  --arg generated "$NOW_ISO" \
  --argjson generated_epoch "$NOW_EPOCH" \
  --arg fm_home "$FM_HOME" \
  --argjson omitted "$OMITTED" \
  --slurpfile agents "$AGENTS_FILE" \
  --slurpfile targets "$TARGETS_FILE" \
  '{
    schema:$schema,
    generated:$generated,
    generated_epoch:$generated_epoch,
    fm_home:$fm_home,
    agents:($agents[0] // []),
    omitted:$omitted,
    github_targets:($targets[0] // {prs:[], heads:[]})
  }'
