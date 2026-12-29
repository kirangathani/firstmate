#!/usr/bin/env bash
# Stale-base sweep: which in-flight tasks are measuring CI against a base that
# has already moved underneath them.
#
# When a change lands on a project's default branch, every other open branch
# that predates it keeps reporting CI results measured against the OLD base.
# Those results look like verdicts on the branch and are not. On 2026-08-09 a
# red assertion on firstmate's main was fixed and merged while four other
# branches were open; three of them then showed a purely inherited red for
# about twenty minutes and were relayed as if they described those branches.
# Nothing in the system had asked the one deterministic question below.
#
# THE QUESTION, per in-flight task with a branch pushed to origin:
#   git -C <project> merge-base --is-ancestor <origin/default> <origin/branch>
# Non-zero means the branch does not contain the current base, so any CI result
# on it was measured against a base that no longer exists.
#
# WHERE IT RUNS (three places, one predicate - this file owns the predicate):
#   IMMEDIATE - bin/fm-fleet-sync.sh, per project, right after that clone's
#               refresh. That is the exact instant the base MOVES locally, and
#               the first instant the new base exists here at all, so the answer
#               is fresh by construction with no extra network.
#   BACKSTOP  - bin/fm-turnend-guard.sh, which already blocks a turn that would
#               end without supervision. A turn that would end with a stale
#               sibling unaddressed is blocked the same way, so the immediate
#               trigger being missed (an absorbed wake, a skipped refresh)
#               cannot let the condition survive a whole turn.
#   VIEW      - bin/fm-crowsnest-snapshot.sh, through --records below, which draws
#               "behind main" on the fleet view from this answer rather than
#               asking the question a second time.
#
# NO NETWORK, NO WRITES TO ANY CLONE. Every read is a local ref lookup, so the
# sweep cannot hang a turn end and cannot cross firstmate's project-write
# boundary. It deliberately does NOT fetch: fetching writes the clone's ref
# store, and a guard on the critical path of every turn end must never make a
# network call. Freshness is supplied by the caller that already fetched -
# bin/fm-fleet-sync.sh is the ONLY path that advances a clone's origin refs, and
# it is reached on every merge wake, every session start, and every
# bin/fm-teardown.sh of a landed task.
#
# BRANCH RESOLUTION is git's own durable record, never agent prose: one
# `git -C <project> worktree list --porcelain` read per project maps each task's
# recorded worktree to the branch checked out in it. That reads only the parent
# clone's administrative files, so it never touches a worker's worktree.
#
# NO FALSE ALARMS. Silent for: a scout or secondmate record (no ship branch by
# design), a project clone with no origin remote at all (nothing is published
# and no CI runs, so there is no verdict to misread), a task whose local copy is
# still on the pristine detached base (no branch yet), a branch with no origin
# ref (never pushed), and a branch that already contains the base (level or
# ahead).
#
# NO FALSE GREENS. Anything it cannot determine - a missing project record or
# clone, a non-git project, an unresolvable default branch, an absent
# origin/<default>, a vanished or unlinked local copy, a detached HEAD carrying
# its own commits, or a git comparison that errors - is reported as
# undeterminable, never folded into silence.
#
# THE LANDING QUEUE (captain's ruling, 2026-09-14). A branch that is behind is
# not automatically a branch that should merge the base forward NOW. Landing one
# PR moves main under every sibling, so steering all of them at once makes each
# sibling pay one merge-forward and one full re-run per LANDING rather than one
# per landing cycle: on 2026-09-14 four ELN PRs landed in an afternoon and one
# feature branch was driven through five full pipeline runs, three of them caused
# purely by main moving. So this sweep splits its findings per project:
#   NEXT   - the one branch at the head of that project's landing queue. Reported
#            as `STALE BASE:`, blocks a turn end, takes the merge-forward steer.
#   PARKED - every other behind branch in the same project. Reported as
#            `PARKED BASE:`, blocks nothing and asks for nothing; it becomes NEXT
#            on its own once the branch ahead of it lands and moves the base
#            again, and merges forward exactly once at that point.
# The order is the one bin/fm-merge-green.sh lands in, read from the one owner of
# that question, bin/fm-landing-queue-lib.sh. A branch with no PR has never been
# validated and nothing is waiting on it, so it sorts last and is NEXT only when
# no PR of that project is behind.
#
# THE QUEUE IS RANKED OVER EVERY PR BRANCH, NOT ONLY THE BEHIND ONES. A branch
# that has ALREADY merged the base forward and is waiting on its checks is still
# the head of its project's landing queue, and it is silent here only because it
# has nothing left to do. Ranking just the behind branches dropped it out of the
# ordering and handed NEXT to the branch behind it, which then merged forward
# immediately, watched the real head land, and paid a SECOND merge-forward and a
# second full re-run - the exact double round the 2026-09-14 ruling above exists
# to prevent (evidence 2026-09-22: firstmate PRs 116 level, 120 and 118 behind;
# bin/fm-merge-green.sh named 116 next to land while this sweep named 120).
# So a level or ahead branch that carries a recorded PR is ranked too, and when
# it holds the head of the queue NO branch is NEXT: every behind branch is
# PARKED behind it, nothing blocks, and nobody is steered until it lands.
#
# NEVER NEXT: HELD, OR WITHOUT A WORKER. A task held in the backlog, or whose
# worker is not running, is not going to land, so it is never NEXT and never
# holds the head of its project's queue: the branch behind it is NEXT instead. It
# stays visible as `PARKED BASE:` naming why, and blocks nothing. Before this,
# nm-upstream-port-test-gate-g2, held by the captain since 2026-09-29 with its
# worker gone, was named next to land after every no-mistakes merge and its
# alarm blocked a turn end each time.
#   - Held is the backlog's own answer, `held: yes` from
#     `tasks-axi show <id> --file $FM_HOME/data/backlog.md`.
#   - No worker is bin/fm-backend.sh's fm_backend_agent_alive reading `dead`,
#     the same probe bin/fm-merge-green.sh steers by. It is read only when the
#     endpoint's label is pinned (fm_backend_expected_label_of_meta), because an
#     unpinned gone tmux window can resolve to a neighbour's.
#   - Any read that cannot be made - no tasks-axi, an item the backlog does not
#     hold, no endpoint, an unpinned label, an `alive` or `unknown` verdict -
#     leaves the task in the queue exactly as before.
#   - Both are read only when something is behind, so a turn end with nothing
#     behind pays neither.
#
# ACKNOWLEDGEMENT. A finding is silenced by `--ack <id>`, which records the
# finding's situation key in state/<id>.stale-base-ack. The key embeds the base
# commit, so the same finding stays quiet while firstmate's steer is in flight
# and the sweep re-alarms the moment the base moves again. That is what keeps
# the backstop from decaying into the ignored-because-constant noise this repo
# has already seen once.
#
# Usage:
#   fm-stale-base.sh [--project <dir>] [--all]   report; exit 1 if anything to report
#   fm-stale-base.sh --ack <task-id> [<id>...]   silence those findings at the current base
#   fm-stale-base.sh --ack-all                   silence every current finding
#   fm-stale-base.sh --records [<task-id>...]    machine records for the fleet view
#   fm-stale-base.sh --queue <task-id>...        each task's place in the landing queue
#
# --queue prints `<task-id><TAB><place><TAB><detail>` for each named task that
# is in its project's landing queue, for bin/fm-pr-polls.sh, and always exits 0:
#   next       it is the head of the queue
#   parked     detail is the task at the head, which it waits behind
#   sidelined  it would be the head but is never next; detail says why
# A task the queue does not hold (no branch pushed, captain-driven, or not
# determinable) prints nothing. Unlike a report it asks whether a task is
# sidelined even when nothing is behind, and only from the front of the queue up
# to its head, so a held task that is level cannot hide the ones after it.
#
# --records prints one tab-separated line per ship task this sweep can place,
# for bin/fm-crowsnest-snapshot.sh, which draws "behind main" from it rather than
# asking the question a second time. It reports every task, captain-driven and
# upstream-waiting ones included, because the view draws those too, and it
# prints nothing else and always exits 0. Named ids restrict it to those tasks,
# so a caller asking about one row pays for one row:
#   <status> <id> <acked> <base> <pushed> <local-head> <local-has-base> <reason>
# status is behind, level, unknown, or unpushed (a branch with no origin ref);
# acked is 1 when --ack recorded this exact finding at this base; local-has-base
# is 1 or 0 for whether the worker's own copy already contains the base. No
# field is ever empty: a dash means none, or that git could not say, so a
# reader splitting on tabs never sees two fields run together. reason is the
# sentence of an unknown record.
# Exit: 0 nothing that needs acting on (a PARKED-only report still prints and
#   still exits 0), 1 at least one unacknowledged NEXT or undeterminable
#   finding, 2 bad usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# default_branch() - the one owner of "which branch is this clone's default".
# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"

# fm_landing_queue_key(), fm_landing_has_pr() - the one owner of the landing
# order bin/fm-merge-green.sh lands in and therefore the order this sweep
# queues in.
# shellcheck source=bin/fm-landing-queue-lib.sh
. "$SCRIPT_DIR/fm-landing-queue-lib.sh"

# fm_supervision_suspended() - the one owner of "should this worker wake or alarm
# firstmate at all". Two standing declarations answer no: the captain driving it
# himself, and a verified upstream wait. A task under either is left out of this
# sweep's findings, because firstmate is not steering it and naming it would be
# an alarm nobody is allowed to act on. It stays visible where blind spots are
# reported (bin/fm-monitor.sh, bin/fm-bootstrap.sh, the fleet view), not here.
# shellcheck source=bin/fm-ack-lib.sh
. "$SCRIPT_DIR/fm-ack-lib.sh"

# fm_backend_agent_alive(), fm_backend_expected_label_of_meta() - the one owner
# of whether a task's worker is running (see "NEVER NEXT" above).
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"

TAB=$'\t'
# A project path can never equal this, so the first task always opens a group.
NO_PROJECT_YET=$'\001'

usage() {
  cat >&2 <<'EOF'
usage: fm-stale-base.sh [--project <dir>] [--all]
       fm-stale-base.sh --ack <task-id> [<task-id>...]
       fm-stale-base.sh --ack-all
       fm-stale-base.sh --queue <task-id> [<task-id>...]
EOF
}

ONLY_PROJECT=
SHOW_ACKED=0
RECORDS_MODE=0
ONLY_IDS=
QUEUE_IDS=
MODE=report
ACK_IDS=

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --project)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      ONLY_PROJECT=$2
      shift 2
      ;;
    --all) SHOW_ACKED=1; shift ;;
    --records)
      RECORDS_MODE=1
      shift
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -*) break ;;
          *) ONLY_IDS="$ONLY_IDS $1"; shift ;;
        esac
      done
      ;;
    --ack-all) MODE=ack-all; shift ;;
    --queue)
      MODE=queue
      shift
      [ "$#" -ge 1 ] || { usage; exit 2; }
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -*) break ;;
          *) QUEUE_IDS="$QUEUE_IDS $1"; shift ;;
        esac
      done
      ;;
    --ack)
      MODE=ack
      shift
      [ "$#" -ge 1 ] || { usage; exit 2; }
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -*) break ;;
          *) ACK_IDS="$ACK_IDS $1"; shift ;;
        esac
      done
      ;;
    *) usage; exit 2 ;;
  esac
done

[ -d "$STATE" ] || exit 0

TMP_DIR=
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap below.
cleanup() {
  [ -z "$TMP_DIR" ] || rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-stale-base.XXXXXX") || {
  echo "fm-stale-base: could not create a scratch dir" >&2
  exit 2
}

# --- helpers ----------------------------------------------------------------

# Canonical absolute path, falling back to the literal input when the path does
# not exist, so a missing local copy still compares and still gets reported.
real_path() {
  ( cd "$1" 2>/dev/null && pwd -P ) || printf '%s\n' "$1"
}

project_label() {
  printf '%s\n' "${1##*/}"
}

# Read the three fields this sweep needs in ONE pass, with no subprocess per
# field: this runs on every turn end, once per in-flight task. Last occurrence
# wins, matching how every other reader treats a meta key.
META_KIND=
META_PROJECT=
META_WORKTREE=
read_meta() {  # <meta-file>
  local line
  META_KIND=
  META_PROJECT=
  META_WORKTREE=
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      kind=*) META_KIND=${line#kind=} ;;
      project=*) META_PROJECT=${line#project=} ;;
      worktree=*) META_WORKTREE=${line#worktree=} ;;
    esac
  done < "$1"
}

# emit <status> <id> <situation-key> <field>...: one record, tab-separated.
# An `unknown` carries its finished sentence; a `behind` carries the fields the
# queue pass needs. Trailing fields a reader does not use simply read as empty.
emit() {
  local rec=$1 f
  shift
  for f in "$@"; do rec=$rec$TAB$f; done
  printf '%s\n' "$rec"
}

ack_path() {  # <task-id>
  printf '%s/%s.stale-base-ack\n' "$STATE" "$1"
}

acked() {  # <task-id> <situation-key>
  local recorded
  recorded=$(cat "$(ack_path "$1")" 2>/dev/null) || return 1
  [ "$recorded" = "$2" ]
}

# --- worktree -> branch, from git's own record ------------------------------
#
# Returns 0 and sets WT_BRANCH/WT_HEAD/WT_DETACHED for <path> from a cached
# `git worktree list --porcelain` capture of the project clone; 1 if <path> is
# not one of that clone's worktrees.
WT_BRANCH=
WT_HEAD=
WT_DETACHED=0
lookup_worktree() {  # <porcelain-file> <path> [<resolved-path>]
  local file=$1 want=$2 want_real=${3:-$2} line cur='' head='' branch='' detached=0
  WT_BRANCH=
  WT_HEAD=
  WT_DETACHED=0
  [ -n "$want" ] || return 1
  [ -f "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      worktree\ *)
        cur=${line#worktree }
        head=
        branch=
        detached=0
        ;;
      HEAD\ *) head=${line#HEAD } ;;
      branch\ *) branch=${line#branch } ;;
      detached) detached=1 ;;
      '')
        if [ "$cur" = "$want" ] || [ "$cur" = "$want_real" ]; then
          WT_HEAD=$head
          WT_BRANCH=${branch#refs/heads/}
          WT_DETACHED=$detached
          return 0
        fi
        cur=
        ;;
    esac
  done < "$file"
  # A capture whose final record is not terminated by a blank line still counts.
  if [ -n "$cur" ] && { [ "$cur" = "$want" ] || [ "$cur" = "$want_real" ]; }; then
    WT_HEAD=$head
    WT_BRANCH=${branch#refs/heads/}
    WT_DETACHED=$detached
    return 0
  fi
  return 1
}

# Whether the worker's own copy - WT_HEAD, its checked-out commit - already
# contains <base>, the same question asked of the local copy rather than of the
# pushed branch: 1, 0, or empty when git could not compare them.
local_has_base() {  # <project> <base>
  [ -n "$WT_HEAD" ] || { printf -; return 0; }
  git -C "$1" merge-base --is-ancestor "$2" "$WT_HEAD" 2>/dev/null
  case $? in 0) printf 1 ;; 1) printf 0 ;; *) printf - ;; esac
}

# --- the scan ---------------------------------------------------------------
#
# Emits one tab-separated record per REPORTABLE task:
#   unknown<TAB><id><TAB><situation-key><TAB><sentence>
#   behind<TAB><id><TAB><situation-key><TAB><project><TAB><label><TAB><branch><TAB><default><TAB><behind-by>
#   level<TAB><id><TAB><situation-key><TAB><project>...
# A `level` record is never reported and never acknowledged: it exists only so
# the queue pass can see a caught-up PR branch holding the head of its project's
# landing queue. Any other determinate all-clear emits nothing. The situation key is what an
# acknowledgement is recorded against, so it embeds the base commit and a base
# that moves again re-alarms. A `behind` record carries fields rather than a
# finished sentence because what that finding READS as - NEXT or PARKED - is a
# property of the project's whole queue, which no single task's scan can see.
scan() {
  local meta id tasks only_real
  local cur_project=$NO_PROJECT_YET proj_state=ok label='' default='' base='' wt_list=''
  local proj_dir project worktree rc pushed behind_by want_real

  tasks="$TMP_DIR/tasks"
  : > "$tasks"
  wt_list="$TMP_DIR/worktrees"

  only_real=
  [ -z "$ONLY_PROJECT" ] || only_real=$(real_path "$ONLY_PROJECT")

  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    if [ -n "$ONLY_IDS" ]; then
      case "$ONLY_IDS " in *" $id "*) ;; *) continue ;; esac
    fi
    read_meta "$meta"
    # A scout has no ship branch by design, and a secondmate is a persistent
    # home rather than a branch-bearing work item. Neither can be behind a base.
    case "$META_KIND" in
      scout|secondmate) continue ;;
    esac
    [ "$RECORDS_MODE" = 1 ] || ! fm_supervision_suspended "$STATE" "$id" || continue
    project=$META_PROJECT
    worktree=$META_WORKTREE
    # A record naming neither a project nor a local copy cannot have a branch at
    # all, so it is outside this check's domain rather than an unchecked item;
    # corrupt task metadata is bin/fm-crew-state.sh's to report.
    [ -n "$project" ] || [ -n "$worktree" ] || continue
    if [ -n "$only_real" ]; then
      [ -n "$project" ] || continue
      [ "$(real_path "$project")" = "$only_real" ] || continue
    fi
    printf '%s\t%s\t%s\n' "$project" "$id" "$worktree" >> "$tasks"
  done

  [ -s "$tasks" ] || return 0

  # Grouped by project so each clone is inspected once however many tasks it holds.
  while IFS=$TAB read -r proj_dir id worktree; do
    if [ "$proj_dir" != "$cur_project" ]; then
      cur_project=$proj_dir
      label=$(project_label "$proj_dir")
      proj_state=ok
      default=
      base=
      if [ -z "$proj_dir" ]; then
        proj_state='no-project'
      elif [ ! -d "$proj_dir" ]; then
        proj_state='project-missing'
      elif ! git -C "$proj_dir" rev-parse --git-dir >/dev/null 2>&1; then
        proj_state='not-a-repo'
      elif ! git -C "$proj_dir" remote get-url origin >/dev/null 2>&1; then
        # A clone with no origin at all publishes no branch and runs no CI on
        # one, so nothing here can be a misread verdict. That is out of this
        # check's domain, not an unchecked item - it is exactly the shape
        # bin/fm-fleet-sync.sh skips as a local-only project.
        proj_state='no-origin-remote'
      elif ! default=$(default_branch "$proj_dir"); then
        proj_state='no-default-branch'
      elif ! base=$(git -C "$proj_dir" rev-parse --verify --quiet "refs/remotes/origin/$default^{commit}" 2>/dev/null) \
        || [ -z "$base" ]; then
        proj_state='no-origin-base'
      elif ! git -C "$proj_dir" worktree list --porcelain > "$wt_list" 2>/dev/null; then
        proj_state='worktree-list-failed'
      fi
    fi

    case "$proj_state" in
      no-origin-remote) continue ;;
      no-project)
        emit unknown "$id" "unknown:no-project:none" \
          "cannot tell whether $id is behind: its record names no project"
        continue
        ;;
      project-missing)
        emit unknown "$id" "unknown:project-missing:none" \
          "cannot tell whether $id is behind: the local copy of $label ($proj_dir) is not there"
        continue
        ;;
      not-a-repo)
        emit unknown "$id" "unknown:not-a-repo:none" \
          "cannot tell whether $id is behind: $proj_dir is not a git repository"
        continue
        ;;
      no-default-branch)
        emit unknown "$id" "unknown:no-default-branch:none" \
          "cannot tell whether $id is behind: $label's default branch cannot be resolved"
        continue
        ;;
      no-origin-base)
        emit unknown "$id" "unknown:no-origin-base:none" \
          "cannot tell whether $id is behind: $label has no origin/$default ref to measure against"
        continue
        ;;
      worktree-list-failed)
        emit unknown "$id" "unknown:worktree-list-failed:$base" \
          "cannot tell whether $id is behind: git could not list $label's local copies"
        continue
        ;;
    esac

    want_real=$(real_path "$worktree")
    if ! lookup_worktree "$wt_list" "$worktree" "$want_real"; then
      if [ -z "$worktree" ]; then
        emit unknown "$id" "unknown:no-worktree-record:$base" \
          "cannot tell whether $id is behind: its record names no local copy to read a branch from"
      elif [ -d "$worktree" ]; then
        emit unknown "$id" "unknown:worktree-unlinked:$base" \
          "cannot tell whether $id is behind: its local copy $worktree is not one of $label's local copies"
      else
        emit unknown "$id" "unknown:worktree-gone:$base" \
          "cannot tell whether $id is behind: its local copy $worktree is gone"
      fi
      continue
    fi

    if [ "$WT_DETACHED" = 1 ] || [ -z "$WT_BRANCH" ]; then
      # Still parked on the pristine base with no commits of its own: the task
      # has not branched yet, a determinate "nothing here can be behind".
      if [ -n "$WT_HEAD" ] && git -C "$proj_dir" merge-base --is-ancestor "$WT_HEAD" "$base" 2>/dev/null; then
        continue
      fi
      emit unknown "$id" "unknown:detached-head:$base" \
        "cannot tell whether $id is behind: its local copy carries its own commits with no branch to name"
      continue
    fi

    # Never pushed, so no CI verdict exists on it to be misread.
    pushed=$(git -C "$proj_dir" rev-parse --verify --quiet "refs/remotes/origin/$WT_BRANCH^{commit}" 2>/dev/null) || pushed=
    if [ -z "$pushed" ]; then
      [ "$RECORDS_MODE" = 0 ] || emit unpushed "$id" "unpushed:$base" "$base" - "$(local_has_base "$proj_dir" "$base")" "${WT_HEAD:--}"
      continue
    fi

    git -C "$proj_dir" merge-base --is-ancestor "$base" "$pushed" 2>/dev/null
    rc=$?
    if [ "$rc" -eq 0 ]; then
      # Level or ahead: this branch owes nothing and is reported nowhere. It is
      # still recorded when it carries a PR, because it holds the head of the
      # landing queue while it waits to land and nothing behind it should be
      # steered past it.
      if [ "$RECORDS_MODE" = 1 ]; then
        emit level "$id" "level:$base" "$base" "$pushed" "$(local_has_base "$proj_dir" "$base")" "${WT_HEAD:--}"
      elif fm_landing_has_pr "$STATE" "$id"; then
        emit level "$id" "level:$base" "$proj_dir" "$label" "$WT_BRANCH" "$default" ''
      fi
      continue
    fi
    if [ "$rc" -ne 1 ]; then
      emit unknown "$id" "unknown:git-compare-failed:$base" \
        "cannot tell whether $id is behind: git could not compare $WT_BRANCH with origin/$default"
      continue
    fi

    behind_by=$(git -C "$proj_dir" rev-list --count "$pushed..$base" 2>/dev/null) || behind_by=
    if [ "$RECORDS_MODE" = 1 ]; then
      emit behind "$id" "behind:$base" "$base" "$pushed" "$(local_has_base "$proj_dir" "$base")" "${WT_HEAD:--}"
    else
      emit behind "$id" "behind:$base" "$proj_dir" "$label" "$WT_BRANCH" "$default" "$behind_by"
    fi
  done < <(sort "$tasks")
}

# --- run --------------------------------------------------------------------

SCAN=$(scan) || { echo "fm-stale-base: sweep failed" >&2; exit 2; }

if [ "$RECORDS_MODE" = 1 ]; then
  # Records-mode fields are never empty - a dash stands for "none" - because
  # read collapses consecutive tabs and would shift every later field.
  while IFS=$TAB read -r status id key f4 r_pushed r_lhb r_head; do
    [ -n "$status" ] || continue
    a=0
    acked "$id" "$key" && a=1
    if [ "$status" = unknown ]; then
      printf 'unknown\t%s\t%s\t-\t-\t-\t-\t%s\n' "$id" "$a" "$f4"
    else
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t-\n' "$status" "$id" "$a" "$f4" "$r_pushed" "$r_head" "$r_lhb"
    fi
  done <<< "$SCAN"
  exit 0
fi
RECORDS=$SCAN

if [ "$MODE" = ack ] || [ "$MODE" = ack-all ]; then
  if [ "$MODE" = ack ] && [ -z "${ACK_IDS# }" ]; then
    usage
    exit 2
  fi
  ACKED_ANY=0
  while IFS=$TAB read -r status id key text; do
    [ -n "$status" ] || continue
    # A level record is not a finding, so there is nothing about it to silence.
    [ "$status" != level ] || continue
    if [ "$MODE" = ack ]; then
      case " ${ACK_IDS# } " in
        *" $id "*) ;;
        *) continue ;;
      esac
    fi
    # The id came from a state/*.meta basename this sweep just read, so the
    # marker path is never caller-controlled.
    printf '%s\n' "$key" > "$(ack_path "$id")" || exit 2
    printf 'acknowledged: %s\n' "$id"
    ACKED_ANY=1
  done <<< "$RECORDS"
  [ "$ACKED_ANY" = 1 ] || printf 'no current stale-base finding to acknowledge\n'
  exit 0
fi

# --- the landing queue ------------------------------------------------------
#
# Per project, at most one branch is NEXT and every other behind branch is
# PARKED behind the head of that project's landing queue. The order comes from
# bin/fm-landing-queue-lib.sh, the one owner shared with bin/fm-merge-green.sh;
# ties are broken by id here, so one branch is always the head.
#
# The head is ranked over every branch of the project the queue can see - behind
# and level alike - so a branch that has already caught up and is waiting to
# land keeps the head it holds. When it does, no branch is NEXT.

# sidelined <id>: 0, with SIDELINED_WHY set, when the task is held in the
# backlog or its worker is not running (contract in the header, "NEVER NEXT").
# 1 when neither is established, including when a read cannot be made.
SIDELINED_WHY=
sidelined() {  # <task-id>
  local id=$1 meta=$STATE/$1.meta show backend target label verdict
  SIDELINED_WHY=
  if command -v tasks-axi >/dev/null 2>&1 \
    && show=$(tasks-axi show "$id" --file "$FM_HOME/data/backlog.md" 2>/dev/null) \
    && [ "$(printf '%s\n' "$show" | sed -n 's/^  held: //p' | head -1)" = yes ]; then
    SIDELINED_WHY="it is held in the backlog"
    return 0
  fi
  target=$(fm_backend_target_of_meta "$meta")
  label=$(fm_backend_expected_label_of_meta "$meta" "$id")
  [ -n "$target" ] && [ -n "$label" ] || return 1
  backend=$(fm_backend_of_meta "$meta")
  verdict=$(fm_backend_agent_alive "$backend" "$target" "$label" 2>/dev/null) || return 1
  [ "$verdict" = dead ] || return 1
  SIDELINED_WHY="it has no live worker"
}

# Every branch in a queue, one `<project><TAB><queue-key><TAB><task-id><TAB>
# <behind|level>` line each, projects together and each in landing order.
queue_rows() {
  local q_status q_id q_proj
  while IFS=$TAB read -r q_status q_id _ q_proj _; do
    case "$q_status" in behind|level) ;; *) continue ;; esac
    printf '%s\t%s\t%s\t%s\n' "$q_proj" "$(fm_landing_queue_key "$STATE" "$q_id")" "$q_id" "$q_status"
  done <<< "$RECORDS" | sort -t"$TAB" -k1,1 -k2,2 -k3,3
}

if [ "$MODE" = queue ]; then
  ROWS=$(queue_rows)
  # Only a project holding a task that was asked about is worth a probe.
  ASKED_PROJECTS=$(printf '%s\n' "$ROWS" | awk -F'\t' -v ids="$QUEUE_IDS " \
    'index(ids, " " $3 " ") && !seen[$1]++ { print $1 }')
  cur=$NO_PROJECT_YET
  head_id=
  while IFS=$TAB read -r q_proj _ q_id _; do
    [ -n "$q_id" ] || continue
    printf '%s\n' "$ASKED_PROJECTS" | grep -qxF -- "$q_proj" || continue
    if [ "$q_proj" != "$cur" ]; then
      cur=$q_proj
      head_id=
    fi
    if [ -n "$head_id" ]; then
      place="parked$TAB$head_id"
    elif sidelined "$q_id"; then
      place="sidelined$TAB$SIDELINED_WHY"
    else
      head_id=$q_id
      place="next$TAB-"
    fi
    case "$QUEUE_IDS " in *" $q_id "*) printf '%s\t%s\n' "$q_id" "$place" ;; esac
  done <<< "$ROWS"
  exit 0
fi

# One `<task-id><TAB><why>` line per sidelined task, read only when a branch is
# behind, since only then does the queue decide anything.
SIDELINED=
if printf '%s\n' "$RECORDS" | grep -q "^behind$TAB"; then
  while IFS=$TAB read -r s_status s_id _s_rest; do
    case "$s_status" in behind|level) ;; *) continue ;; esac
    if sidelined "$s_id"; then
      SIDELINED="$SIDELINED$s_id$TAB$SIDELINED_WHY"$'\n'
    fi
  done <<< "$RECORDS"
fi

sidelined_why() {  # <task-id> -> the reason, or nothing
  printf '%s' "$SIDELINED" | awk -F'\t' -v i="$1" '$1 == i { print $2; exit }'
}

# One `<project><TAB><task-id><TAB><behind|level>` line per project that has a
# branch in the queue, naming that project's head and what state it is in.
QUEUE_HEADS=$(
  queue_rows | while IFS=$TAB read -r q_proj q_key q_id q_status; do
    [ -z "$(sidelined_why "$q_id")" ] || continue
    printf '%s\t%s\t%s\t%s\n' "$q_proj" "$q_key" "$q_id" "$q_status"
  done | awk -F'\t' '!seen[$1]++ { print $1 "\t" $3 "\t" $4 }'
)

head_of_project() {  # <project> -> "<task-id><TAB><behind|level>"
  printf '%s\n' "$QUEUE_HEADS" | awk -F'\t' -v p="$1" '$1 == p { print $2 "\t" $3; exit }'
}

REPORT=
UNACKED=0
HAS_BEHIND=0
HAS_UNKNOWN=0
# f4 is the finished sentence on an `unknown` record and the project on a
# `behind` one; the fields after it are set on `behind` records only.
while IFS=$TAB read -r status id key f4 label branch default behind_by; do
  [ -n "$status" ] || continue
  # A level branch is in the queue only so it can hold the head; it is never
  # itself a finding.
  [ "$status" != level ] || continue
  marker='STALE BASE'
  if [ "$status" = behind ]; then
    gap="behind origin/$default"
    [ -z "$behind_by" ] || gap="$behind_by commit(s) behind origin/$default"
    IFS=$TAB read -r head_id head_state <<< "$(head_of_project "$f4")"
    why=$(sidelined_why "$id")
    if [ -n "$why" ]; then
      marker='PARKED BASE'
      text="$id ($label) is on $branch, $gap - not next to land, because $why; it merges the base forward once it is next, so nothing is owed here now"
    elif [ "$head_state" = behind ] && [ "$head_id" = "$id" ]; then
      text="$id ($label) is on $branch, $gap - every CI result on it was measured against a base that no longer exists; merge origin/$default into $branch and re-verify"
    elif [ "$head_state" = level ]; then
      marker='PARKED BASE'
      text="$id ($label) is on $branch, $gap - parked behind $head_id, which is already caught up and next to land for $label; it merges the base forward once, when it is next, so nothing is owed here now"
    else
      marker='PARKED BASE'
      text="$id ($label) is on $branch, $gap - parked behind $head_id, which is next to land for $label; it merges the base forward once, when it is next, so nothing is owed here now"
    fi
  else
    text=$f4
  fi
  if acked "$id" "$key"; then
    [ "$SHOW_ACKED" = 1 ] || continue
    REPORT="${REPORT}${marker} (acknowledged): ${text}"$'\n'
    continue
  fi
  # A parked finding asks for nothing, so it is reported without being counted:
  # it must not fail this sweep, block a turn end, or repeat as an alarm.
  if [ "$marker" = 'PARKED BASE' ]; then
    REPORT="${REPORT}PARKED BASE: ${text}"$'\n'
    continue
  fi
  UNACKED=1
  case "$status" in
    behind)
      HAS_BEHIND=1
      REPORT="${REPORT}STALE BASE: ${text}"$'\n'
      ;;
    *)
      HAS_UNKNOWN=1
      REPORT="${REPORT}STALE BASE UNDETERMINABLE: ${text}"$'\n'
      ;;
  esac
done <<< "$RECORDS"

[ -n "$REPORT" ] || exit 0

# EVERY line this script prints starts with "STALE BASE" or "PARKED BASE",
# including the remedy footer. bin/fm-bootstrap.sh's session-start relay is an
# allowlist that drops any fleet-sync line it does not recognise, so a report
# whose lines did not share one stable marker would have its remedy silently
# stripped, or the whole finding dropped, at exactly the moment firstmate is
# building its picture. bin/fm-turnend-guard.sh splits on the same two markers to
# decide what blocks a turn end, so neither may appear as a bare prefix of the
# other's text.
printf '%s' "$REPORT"
if [ "$HAS_BEHIND" = 1 ]; then
  printf 'STALE BASE REMEDY: steer the worker on each STALE BASE line above to do exactly the merge named on its line, then re-verify that branch. A PARKED BASE line is not one of them: that branch is not next to land and is owed nothing until it is.\n'
  # shellcheck disable=SC2016 # The backticked flag is literal text, not an expansion.
  printf 'STALE BASE REMEDY: Never rebase - a global settings rule denies `git push --force*`, so a rebased branch cannot be pushed at all.\n'
  # A fast read BEFORE that merge, never instead of it: the CI check re-runs the
  # base's own assertions against the branch without re-driving the suite, but
  # it never merges the base's SOURCE in, so it cannot see the two sets of
  # changes conflicting. The merge above is still what settles that.
  printf "STALE BASE REMEDY: for a fast first read on a branch that has an open PR, re-run its 'Base re-verification' workflow (gh run rerun <run-id>) - it re-fetches the base and re-runs only the base test files that differ, so it needs no new push. It answers whether the base's assertions still hold, NOT whether the two sets of source changes integrate; the merge above is still required.\n"
fi
if [ "$HAS_UNKNOWN" = 1 ]; then
  printf 'STALE BASE REMEDY: undeterminable is not clean - resolve each one above before treating any CI result on that branch as a verdict on the branch.\n'
fi
# Only when something is actually owed. A report of nothing but parked branches
# asks for no action, so a remedy footer on it would carry the blocking marker
# and re-arm the very alarm the queue exists to silence.
if [ "$HAS_BEHIND" = 1 ] || [ "$HAS_UNKNOWN" = 1 ]; then
  printf 'STALE BASE REMEDY: once acted on, silence a finding with bin/fm-stale-base.sh --ack <task-id>\n'
fi

[ "$UNACKED" = 1 ] && exit 1
exit 0
