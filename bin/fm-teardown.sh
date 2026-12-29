#!/usr/bin/env bash
# Tear down a finished task: return the treehouse worktree, release the Orca
# worktree, or retire a secondmate home; kill the recorded runtime endpoint (for
# an ordinary task, before the return and together with every process the task
# provably owns - see "stopping the worker's processes" below),
# clear volatile state, refresh/prune the project's clone for PR-based ship
# tasks, then print a backlog-refresh reminder for ship and scout teardowns
# (a secondmate teardown prints none, since secondmates are not backlog items).
# Every unlanded-work refusal prints a `REFUSED:` line and a `REFUSED REMEDY:`
# line. Both prefixes are load-bearing: this command is detached, and
# bin/fm-detach-run.sh selects the lines that reach firstmate by their prefix, so
# a remedy written without one would refuse the teardown into a log nobody reads.
# REFUSES if the worktree holds work that has not LANDED, because cleanup
# hard-resets/removes the worktree and kills its processes. Work has landed when it is
# reachable from any remote-tracking branch (a fork counts as a remote, so
# upstream-contribution PRs pushed to a fork satisfy this in any mode), OR - for a
# normal ship task whose commits are not so reachable - when its PR is merged and
# GitHub reports a PR head that contains the current local work, or its content is
# already present in the up-to-date default branch. This recognizes the common
# squash-merge-then-delete-branch flow, where the branch's own commits live nowhere
# on a remote yet the change is fully in main.
# The PR itself is resolved from the task's recorded pr= when present, or - when
# no pr= was ever recorded (e.g. a yolo-authorized merge on a repo with no PR CI,
# where the usual "checks green" fm-pr-check.sh trigger never fires) - by looking
# up a merged PR whose head branch matches the worktree's branch, fetching its head
# via refs/pull/<n>/head when the branch itself was deleted. So a missing pr= never
# by itself causes a false refusal of landed work.
# A gh lookup error falls back to the content check; if that is also inconclusive,
# teardown refuses rather than risk discarding unlanded work.
# Uncommitted changes are never landed.
# local-only projects additionally accept work merged into the local default
# branch (firstmate performs that merge after configured approval) as a fallback
# for the common case where there is no remote at all.
# Scout tasks (kind=scout in meta) carve out of that check: their worktree is
# declared scratch and the report at data/<task-id>/report.md is the work
# product. Teardown proceeds only once the report exists and the shared
# unresolved-decision completion gate verifies its captain-held inventory.
# Before destructive cleanup, teardown validates task check artifacts and any
# matching quarantine entries as ordinary single-link files on the state
# device. It refuses and preserves task state when that proof fails; otherwise
# it removes the task's check, trust record, PR sidecar, publication record, and
# quarantine entries with the rest of the volatile state.
# SLOT OWNERSHIP, checked before every destructive step and NOT waivable by
# --force: a recorded `worktree=` path is a pool LEASE, not a task identity.
# treehouse returns a slot to the pool when a task ends and leases the same path
# to a later task, so an old meta can name a slot a DIFFERENT task now holds, and
# acting on it terminates that task's live agent and resets its worktree.
# Verified twice on the captain's fleet: 2026-07-31 a teardown of
# fm-watcher-identity-p6 read its stale meta and killed the LIVE kept-exec-p2
# agent that had been leased the same slot ("Terminated lingering processes:
# bash (595616), claude (596596)"), reporting success; 2026-08-09
# ci-contention-consult-w4 and fm-stale-base-guard-b8 named the same slot at once
# with b8 live, and the collision had to be caught by hand.
# slot_is_foreign owns the proof and is deliberately ordered so that positive
# self-proof wins over any marker a previous occupant may have left behind:
#   1. the worktree's .fm-task marker names THIS task            -> owned
#   2. the worktree's checked-out branch is fm/<task-id>         -> owned
#   3. .fm-task names another task, or .fm-secondmate-home names
#      another home                                              -> FOREIGN
#   4. another state/<other>.meta names the same worktree path   -> FOREIGN
#   5. no evidence either way                                    -> owned
# Steps 3 and 4 both refuse, because the other task's uncommitted work is at risk
# whether or not its agent is still running. --force authorizes discarding THIS
# task's unlanded work; it is never authority to discard another task's, so the
# check runs regardless of it.
# A refused task is not left un-clearable: --release-lost-slot re-proves foreign
# ownership and then clears only this task's own durable records - state files,
# its own labeled runtime endpoint, its own temp root - never touching the slot.
# It accepts only step 3's marker proof, which names the holder outright. Step 4
# proves a collision without saying which of the two records is the stale one, so
# clearing either could be the one that cuts a live worker off from its records;
# that case refuses both paths and is left for the operator to establish.
# Orca tasks use the same safety checks, then close the recorded terminal and
# remove the recorded worktree through `orca worktree rm`; teardown never guesses
# an Orca target from ambient CLI state.
# Secondmates (kind=secondmate in meta) are retired explicitly. Normal
# teardown refuses while their home has in-flight crewmate meta files; --force
# is the approved discard path that prevalidates child removal targets, discards
# child work, kills child runtime endpoints, and removes the retired home. Removing a
# leased home releases its durable treehouse lease so the pool slot is freed,
# never left leased forever. If the treehouse return fails, teardown leaves the
# leased home and state in place instead of hiding a still-held lease.
# Before the first removal, and after every refusal gate, a ship task's row is
# appended to the task timeline ledger through bin/fm-timeline.sh, which owns
# that record. A failed ledger write is reported on stderr and never blocks
# cleanup.
# Teardown hands its work to a detached child and returns in milliseconds
# (bin/fm-detach-lib.sh owns that); its completion line, its backlog reminder and
# every refusal arrive with the next wake.
# Usage: fm-teardown.sh <task-id> [--force | --release-lost-slot]
#   --force skips ordinary-task dirty and landed-work checks, skips scout report
#   checks, and discards secondmate child work for kind=secondmate. Only use it
#   when the captain has explicitly said to discard the work. It never waives the
#   slot-ownership check.
#   --release-lost-slot clears this task's own records after proving its recorded
#   worktree now belongs to someone else. It touches no worktree and refuses when
#   the task still owns its slot. The two flags are mutually exclusive.
#
# Transient / stale worktree git lock recovery (teardown-lock-race): a crew process
# killed mid-git-operation can leave a .git/worktrees/<wt>/index.lock (or, for a
# non-linked worktree, .git/index.lock) that makes `treehouse return --force` fail
# with Unable to create '...index.lock': File exists. That lock is usually transient
# (the dying process finishes or exits within seconds) and must never be force-deleted
# while a live git process might still own it - the fix is patience, not rm.
#
# On that failure signature only, teardown_treehouse_return:
#   1. Retries up to FM_TREEHOUSE_RETURN_LOCK_RETRIES times (default 3), waiting
#      FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS (default 1s; falls back to the older
#      FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS name when the new one is unset) between
#      attempts. Retries key off the error text, not whether the lock file still
#      exists after the failed attempt - a lock that self-clears mid-check still
#      deserves a retry of the return.
#   2. Other treehouse return failures still abort immediately and loudly (no retry).
#   3. If every retry still hits the lock signature and the lock remains, it is removed
#      and the return tried once more ONLY when the lock is provably stale per
#      bin/fm-lock-lib.sh's fm_lock_is_provably_stale, passing the worktree dir as the
#      companion directory and FM_STALE_WORKTREE_LOCK_AGE_SECS (default 30s) as the age
#      threshold. That shared proof owns the exact lsof-holder, mtime-age, and fail-safe
#      rules.
#   4. If retries exhaust and the lock is not provably stale, teardown fails as loudly
#      as a normal return failure and notes that the lock persisted across the retry
#      window. A missing `lsof`, or a lock that fails any stale check, is treated as
#      NOT provably stale (fail safe): the lock is left untouched.
# The same proof is used when non-force safety inspection cannot run because the lock
# is present; teardown clears only a provably stale lock, then re-runs the safety
# checks before any destructive return. Teardown output notes every wait, retry, and
# removal so the operator can see what happened.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
SECONDMATE_REG="$DATA/secondmates.md"
SUB_HOME_MARKER=".fm-secondmate-home"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-lock-lib.sh
. "$SCRIPT_DIR/fm-lock-lib.sh"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-detach-lib.sh
. "$SCRIPT_DIR/fm-detach-lib.sh"
if [ "$#" -lt 1 ] || ! fm_task_id_path_safe "$1"; then
  echo "error: invalid teardown request" >&2
  exit 2
fi
# Captured before the shift, because a detached re-launch has to be the SAME
# call, task id included.
DETACH_ARGV=("$@")
ID=$1
shift
FORCE=
RELEASE_LOST_SLOT=0
# Set here, not at the ownership check, so every function that reads it is safe
# under `set -u` whatever order the flow reaches them in.
SLOT_LOST=0
# Parsed strictly rather than read off $2: a mistyped flag must not read as "no
# flag" and silently take a different path than the operator asked for.
for teardown_arg in "$@"; do
  case "$teardown_arg" in
    --force) FORCE=--force ;;
    --release-lost-slot) RELEASE_LOST_SLOT=1 ;;
    *) echo "error: unknown teardown option $teardown_arg" >&2; exit 2 ;;
  esac
done
if [ "$FORCE" = "--force" ] && [ "$RELEASE_LOST_SLOT" = 1 ]; then
  echo "error: --force and --release-lost-slot are mutually exclusive; --release-lost-slot discards no work" >&2
  exit 2
fi
# Fail closed before any fleet mutation: a no-mistakes gate agent must never tear
# down a worktree (see bin/fm-gate-refuse-lib.sh).
fm_refuse_if_gate_agent

META="$STATE/$ID.meta"
[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }
# Detached from here on, once the task id, the flags and the task's own record
# are known good so a mistyped call still fails in the caller's own turn.
# Everything below is the measured cost - the landed-work proof, the endpoint
# kill, the worktree return and the clone refresh - at 8.6 s median, 17.4 s p90
# and 78.0 s max over 54 unbundled calls (data/fm-foreground-audit-f9), and it
# is bookkeeping whose result firstmate does not need before its next action.
# A REFUSAL IS NOT SILENCE. Every gate below prints a `REFUSED:` line and a
# `REFUSED REMEDY:` line, both of which bin/fm-detach-run.sh selects, so a
# refused teardown reaches firstmate as a failure line naming what to do
# instead. So does the `Backlog:` line a completed teardown ends with.
fm_detach "${DETACH_ARGV[@]}"
FM_LOCK_LOG_PREFIX=teardown
"$FM_ROOT/bin/fm-guard.sh" || true
WT=$(grep '^worktree=' "$META" | cut -d= -f2-)
T=$(grep '^window=' "$META" | cut -d= -f2-)
PROJ=$(grep '^project=' "$META" | cut -d= -f2-)
BACKEND=$(fm_backend_of_meta "$META")
if [ "$BACKEND" = orca ]; then
  T_ORCA=$(grep '^terminal=' "$META" | tail -1 | cut -d= -f2- || true)
  [ -n "$T_ORCA" ] && T=$T_ORCA
fi
HOME_PATH=$(grep '^home=' "$META" | cut -d= -f2- || true)
PR_URL=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
# tasktmp is recorded by fm-spawn for tasks that set up a per-task temp root
# (/tmp/fm-<id>/); absent for tasks spawned before that change, so tolerate empty.
TASK_TMP=$(grep '^tasktmp=' "$META" | cut -d= -f2- || true)
ORCA_WORKTREE_ID=$(fm_meta_get "$META" orca_worktree_id)
ORCA_PATH_MATCH_VERIFIED=0

KIND=$(grep '^kind=' "$META" | cut -d= -f2- || true)
[ -n "$KIND" ] || KIND=ship
MODE=$(grep '^mode=' "$META" | cut -d= -f2- || true)
[ -n "$MODE" ] || MODE=no-mistakes

default_branch() {
  local ref branch
  ref=$(git -C "$PROJ" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    echo "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch"; then
      echo "$branch"
      return 0
    fi
  done
  return 1
}

meta_value() {
  local meta=$1 key=$2
  fm_meta_get "$meta" "$key"
}

require_orca_worktree_id() {
  local meta=$1 id
  id=$(meta_value "$meta" orca_worktree_id)
  if [ -z "$id" ]; then
    echo "error: missing orca_worktree_id in $meta; cannot remove Orca worktree" >&2
    return 1
  fi
  printf '%s\n' "$id"
}

require_orca_terminal() {
  local meta=$1 terminal
  terminal=$(meta_value "$meta" terminal)
  if [ -z "$terminal" ]; then
    echo "error: missing terminal in $meta; cannot close Orca terminal" >&2
    return 1
  fi
  printf '%s\n' "$terminal"
}

if [ "$BACKEND" = orca ] && [ "$KIND" != secondmate ]; then
  ORCA_WORKTREE_ID=$(require_orca_worktree_id "$META") || exit 1
  T_ORCA=$(meta_value "$META" terminal)
  [ -z "$T_ORCA" ] || T=$T_ORCA
fi

remove_grok_turnend_auth() {
  local state_dir=$1 id=$2 token hooks_dir
  token=$(cat "$state_dir/$id.grok-turnend-token" 2>/dev/null || true)
  case "$token" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  hooks_dir="${GROK_HOME:-$HOME/.grok}/hooks/fm-turn-end.d"
  rm -f "$hooks_dir/$token"
}

validate_pr_poll_cleanup() {
  local state_dir=$1 id=$2 quarantine state_device artifact has_artifact=0
  fm_task_id_path_safe "$id" || return 0
  quarantine="$state_dir/.pr-check-quarantine"
  if [ "$id" = _noncanonical ] \
    && { [ -e "$quarantine/_noncanonical.diagnostic.pending-noncanonical" ] \
      || [ -L "$quarantine/_noncanonical.diagnostic.pending-noncanonical" ] \
      || [ -e "$quarantine/_noncanonical.diagnostic.noncanonical" ] \
      || [ -L "$quarantine/_noncanonical.diagnostic.noncanonical" ]; }; then
    echo "REFUSED: legacy PR-check quarantine migration is incomplete; preserving task state." >&2
    return 1
  fi
  for artifact in "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.check-trust"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    has_artifact=1
  done
  if [ -e "$quarantine" ] || [ -L "$quarantine" ]; then
    has_artifact=1
  fi
  [ "$has_artifact" -eq 1 ] || return 0
  [ -d "$state_dir" ] && [ ! -L "$state_dir" ] || return 1
  state_device=$(fm_pr_file_device "$state_dir") || return 1
  for artifact in "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.check-trust"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    if [ ! -f "$artifact" ] || [ -L "$artifact" ] \
      || [ "$(fm_pr_file_device "$artifact")" != "$state_device" ] \
      || [ "$(fm_pr_file_link_count "$artifact")" != 1 ]; then
      echo "REFUSED: unsafe task PR-check artifact; preserving task state." >&2
      return 1
    fi
  done
  [ -e "$quarantine" ] || [ -L "$quarantine" ] || return 0
  if [ ! -d "$state_dir" ] || [ -L "$state_dir" ] \
    || [ ! -d "$quarantine" ] || [ -L "$quarantine" ]; then
    echo "REFUSED: unsafe PR-check quarantine path $quarantine; preserving task state." >&2
    return 1
  fi
  if [ "$(fm_pr_file_device "$quarantine")" != "$state_device" ] \
    || [ "$(fm_pr_file_mode "$quarantine")" != 700 ]; then
    echo "REFUSED: PR-check quarantine is not on the task state device; preserving task state." >&2
    return 1
  fi
  for artifact in "$quarantine/$id."*; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    if ! fm_pr_private_file_valid "$artifact" 600 "$state_device"; then
      echo "REFUSED: unsafe task quarantine entry; preserving task state." >&2
      return 1
    fi
  done
}

remove_pr_poll_artifacts() {
  local state_dir=$1 id=$2 quarantine artifact
  validate_pr_poll_cleanup "$state_dir" "$id" || return 1
  rm -f "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.check-trust" || return 1
  if fm_task_id_path_safe "$id"; then
    quarantine="$state_dir/.pr-check-quarantine"
    if [ -d "$quarantine" ] && [ ! -L "$quarantine" ]; then
      for artifact in "$quarantine/$id."*; do
        [ -e "$artifact" ] || [ -L "$artifact" ] || continue
        rm -f -- "$artifact" || return 1
      done
      rmdir "$quarantine" 2>/dev/null || true
    fi
  fi
}

# Resolve the PR number for a worktree branch via gh-axi. Echoes the number on a
# single match and returns 0; returns non-zero on no match or any lookup failure,
# so the caller treats it as "no PR found" (fail-safe).
pr_number_from_branch() {
  local branch=$1 out n
  [ -n "$branch" ] && [ "$branch" != HEAD ] || return 1
  out=$( cd "$WT" && gh-axi pr list --state all --head "$branch" --limit 1 2>/dev/null ) || return 1
  n=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*\([0-9][0-9]*\),.*/\1/p' | head -1)
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

pr_number_from_target() {
  local target=$1 n
  case "$target" in
    '' ) return 1 ;;
    *"/pull/"*)
      n=${target##*/pull/}
      n=${n%%[!0-9]*}
      ;;
    [0-9]*)
      n=${target%%[!0-9]*}
      ;;
    *) return 1 ;;
  esac
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

ensure_commit_object() {
  local target=$1 commit=$2 n
  git -C "$WT" cat-file -e "$commit^{commit}" 2>/dev/null && return 0
  n=$(pr_number_from_target "$target") || return 1
  git -C "$WT" remote get-url origin >/dev/null 2>&1 || return 1
  git -C "$WT" fetch --quiet origin "refs/pull/$n/head" >/dev/null 2>&1 || return 1
  git -C "$WT" cat-file -e "$commit^{commit}" 2>/dev/null
}

patch_id_for_commit() {
  local commit=$1
  git -C "$WT" show --pretty=medium --no-ext-diff "$commit" 2>/dev/null \
    | git patch-id --stable 2>/dev/null \
    | awk 'NR == 1 { print $1 }'
}

unpushed_patches_are_in_pr_head() {
  local pr_head=$1 current base pr_patch_ids commit patch_id unpushed
  current=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null) || return 1
  base=$(git -C "$WT" merge-base "$current" "$pr_head" 2>/dev/null) || return 1
  pr_patch_ids=$(
    git -C "$WT" log --format=%H "$base..$pr_head" -- 2>/dev/null \
      | while IFS= read -r commit; do
          patch_id_for_commit "$commit"
        done \
      | sed '/^$/d' \
      | sort -u
  ) || return 1
  [ -n "$pr_patch_ids" ] || return 1
  unpushed=$(git -C "$WT" log --format=%H HEAD --not --remotes -- 2>/dev/null) || return 1
  [ -n "$unpushed" ] || return 1
  while IFS= read -r commit; do
    [ -n "$commit" ] || continue
    patch_id=$(patch_id_for_commit "$commit") || return 1
    [ -n "$patch_id" ] || return 1
    printf '%s\n' "$pr_patch_ids" | grep -qxF "$patch_id" || return 1
  done <<EOF
$unpushed
EOF
}

# Is the worktree's PR merged for local work contained in that PR? Resolves the
# PR from the recorded pr= URL first, then from the branch name, and asks GitHub
# for both the PR state and head. Returns non-zero when the PR is not merged, the
# current work is not contained in the PR head, no PR is found, or any gh error
# occurs - the caller then falls back to the content check.
pr_is_merged() {
  local branch=$1 target view state head current
  if [ -n "$PR_URL" ]; then
    target=$PR_URL
  else
    target=$(pr_number_from_branch "$branch") || return 1
  fi
  [ -n "$target" ] || return 1
  view=$(cd "$WT" && gh pr view "$target" --json state,headRefOid -q '.state + "\t" + .headRefOid' 2>/dev/null) || return 1
  state=${view%%$'\t'*}
  head=${view#*$'\t'}
  [ "$state" != "$view" ] || return 1
  case "$state" in
    MERGED|merged) ;;
    *) return 1 ;;
  esac
  [ -n "$head" ] || return 1
  ensure_commit_object "$target" "$head" || return 1
  current=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null) || return 1
  git -C "$WT" merge-base --is-ancestor "$current" "$head" 2>/dev/null && return 0
  unpushed_patches_are_in_pr_head "$head"
}

# Is the branch's content already present in the up-to-date default branch? Fetches
# first, then 3-way merges the default branch with HEAD: when HEAD introduces nothing
# the default branch does not already contain (e.g. its change landed via squash) the
# merged tree equals the default branch's tree. This isolates branch-only changes, so
# unrelated commits the default branch gained past the merge-base do not count as
# "added". Returns non-zero when inconclusive (no default ref, or a merge conflict),
# so the caller refuses rather than guesses.
content_in_default() {
  local name ref default_tree merged_tree
  name=$(default_branch) || return 1
  if git -C "$WT" remote get-url origin >/dev/null 2>&1; then
    git -C "$WT" fetch --quiet origin "+refs/heads/$name:refs/remotes/origin/$name" >/dev/null 2>&1 || return 1
    ref="refs/remotes/origin/$name"
  elif git -C "$WT" rev-parse --quiet --verify "refs/heads/$name" >/dev/null 2>&1; then
    ref="refs/heads/$name"
  else
    return 1
  fi
  default_tree=$(git -C "$WT" rev-parse --quiet --verify "$ref^{tree}" 2>/dev/null) || return 1
  [ -n "$default_tree" ] || return 1
  merged_tree=$(git -C "$WT" merge-tree --write-tree "$ref" HEAD 2>/dev/null) || return 1
  merged_tree=$(printf '%s\n' "$merged_tree" | head -1)
  [ "$merged_tree" = "$default_tree" ]
}

# Has the worktree's committed work actually LANDED, though its commits are not
# reachable from any remote-tracking branch? True when a merged PR proves the
# current local work is contained in the PR head, OR the content is already in the
# default branch (fallback, which also covers the no-PR and gh-error paths). False
# only for genuinely unlanded work.
work_is_landed() {
  local branch=$1
  pr_is_merged "$branch" && return 0
  content_in_default
}

backlog_refresh_reminder() {
  local pr done_cmd report_path
  [ "$KIND" = secondmate ] && return 0
  # A released lost slot is not a finished task: its worker is gone and whatever
  # it had not landed went with the slot. Prompting for `done` here would record
  # a completion that never happened.
  if [ "$SLOT_LOST" = 1 ]; then
    printf '%s\n' "Backlog: $ID's worker and worktree are gone, so it did not finish. Judge from its own PR or report whether the work landed, record it accordingly, and re-queue anything that has to be redone."
    return 0
  fi
  if fm_tasks_axi_backend_available "$CONFIG"; then
    case "$KIND" in
      scout)
        report_path="data/$ID/report.md"
        done_cmd="tasks-axi done $ID --report $report_path"
        ;;
      *)
        if [ "$MODE" = local-only ]; then
          done_cmd="tasks-axi done $ID --note \"local main\""
        else
          pr=$PR_URL
          if [ -n "$pr" ]; then
            done_cmd="tasks-axi done $ID --pr $pr"
          else
            done_cmd="tasks-axi done $ID --pr PR_URL"
          fi
        fi
        ;;
    esac
    printf '%s\n' "Backlog: $ID just finished. Run $done_cmd, then run tasks-axi ready for dependency-cleared candidates, check date gates, and dispatch only work whose blockers are gone and date is due."
  else
    printf '%s\n' "Backlog: $ID just finished. Update data/backlog.md - move $ID to Done, keep Done to the 10 most recent, then re-scan Queued and dispatch only work whose blockers are gone and date is due."
  fi
}

registry_home_for_line() {
  sed -n 's/^[^(]*(home: \([^;)]*\);.*/\1/p'
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
    "$ancestor"/*) return 0 ;;
  esac
  return 1
}

removal_target_abs_path() {
  local target=$1
  if [ -d "$target" ]; then
    cd "$target" && pwd -P
  else
    cd "$(dirname "$target")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$target")"
  fi
}

worktree_registered_for_project() {
  local project=$1 target=$2 abs_target listed line listed_abs
  [ -n "$project" ] || return 1
  [ -d "$project" ] || return 1
  git -C "$project" rev-parse --git-dir >/dev/null 2>&1 || return 1
  abs_target=$(removal_target_abs_path "$target")
  listed=$(git -C "$project" -c core.quotePath=false worktree list --porcelain 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in
      worktree\ *)
        listed_abs=$(removal_target_abs_path "${line#worktree }" 2>/dev/null || true)
        [ "$listed_abs" = "$abs_target" ] && return 0
        ;;
    esac
  done <<EOF
$listed
EOF
  return 1
}

inspectable_git_worktree() {
  local target=$1 top
  [ -n "$target" ] || return 1
  [ -d "$target" ] || return 1
  top=$(git -C "$target" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$top" ] || return 1
  [ -d "$top" ] || return 1
  git -C "$top" rev-parse --git-dir >/dev/null 2>&1
}

canonical_existing_dir() {
  local target=$1
  [ -n "$target" ] || return 1
  [ -d "$target" ] || return 1
  ( cd "$target" && pwd -P )
}

# --- Slot ownership ---------------------------------------------------------
# The script header owns why a recorded worktree path cannot stand in for a task
# identity, and the ordered proof these functions implement.
FM_TASK_MARKER=.fm-task
SLOT_HOLDER=
# Which evidence proved a foreign holder: `marker` names the holder directly and
# is conclusive, `record` only says two durable records name one worktree and
# cannot say which of them is stale. Both refuse the destructive path; only
# `marker` licenses --release-lost-slot, because clearing the wrong side of an
# ambiguous collision would orphan a live worker from its own records.
SLOT_PROOF=

# The task id in <worktree>'s .fm-task marker, or nothing when it carries none or
# an unreadable one. bin/fm-spawn.sh writes it when it claims the slot and this
# script removes it before returning the slot, so a marker found in a pooled
# worktree names that worktree's current occupant.
slot_marker_task_id() {  # <worktree>
  local wt=$1 marker first id
  [ -n "$wt" ] && [ -d "$wt" ] || return 0
  marker="$wt/$FM_TASK_MARKER"
  { [ -f "$marker" ] && [ ! -L "$marker" ]; } || return 0
  first=
  IFS= read -r first < "$marker" 2>/dev/null || true
  case "$first" in id=*) id=${first#id=} ;; *) return 0 ;; esac
  fm_task_id_path_safe "$id" || return 0
  printf '%s' "$id"
}

# The secondmate id in <dir>'s .fm-secondmate-home marker, or nothing. A leased
# secondmate home occupies a slot in the same pool as this repo's own task
# worktrees, so it is the other identity a recycled slot can be carrying.
slot_marker_secondmate_id() {  # <dir>
  local dir=$1 marker id
  [ -n "$dir" ] || return 0
  marker="$dir/$SUB_HOME_MARKER"
  { [ -f "$marker" ] && [ ! -L "$marker" ]; } || return 0
  id=$(cat "$marker" 2>/dev/null || true)
  fm_task_id_path_safe "$id" || return 0
  printf '%s' "$id"
}

# Ids of OTHER tasks recorded in <state-dir> whose meta names <worktree>, as a
# comma-separated list, or nothing.
slot_colliding_task_ids() {  # <worktree> <task-id> <state-dir>
  local wt=$1 id=$2 state_dir=$3 wt_abs meta other other_wt other_abs out=
  [ -d "$state_dir" ] || return 0
  wt_abs=$(canonical_existing_dir "$wt") || wt_abs=$wt
  for meta in "$state_dir"/*.meta; do
    [ -f "$meta" ] || continue
    other=$(basename "$meta" .meta)
    [ "$other" != "$id" ] || continue
    other_wt=$(fm_meta_get "$meta" worktree)
    [ -n "$other_wt" ] || continue
    other_abs=$(canonical_existing_dir "$other_wt") || other_abs=$other_wt
    [ "$other_abs" = "$wt_abs" ] || continue
    out="${out:+$out, }$other"
  done
  printf '%s' "$out"
}

# 0 when a DIFFERENT holder of <worktree> is proven, with SLOT_HOLDER set to a
# description of who holds it; 1 when <task-id> still owns the worktree, or when
# there is no worktree left to hold.
slot_is_foreign() {  # <worktree> <task-id> <state-dir>
  local wt=$1 id=$2 state_dir=$3 marker sub branch collide label
  SLOT_HOLDER=
  SLOT_PROOF=
  { [ -n "$wt" ] && [ -d "$wt" ]; } || return 1
  # Positive self-proof first, so a marker a previous occupant left behind can
  # never false-refuse a task that demonstrably still holds the slot.
  marker=$(slot_marker_task_id "$wt")
  if [ -n "$marker" ] && [ "$marker" = "$id" ]; then
    return 1
  fi
  branch=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
  if [ "$branch" = "fm/$id" ]; then
    return 1
  fi
  if [ -n "$marker" ]; then
    SLOT_HOLDER="task $marker, per the $FM_TASK_MARKER marker in that worktree"
    SLOT_PROOF=marker
    return 0
  fi
  sub=$(slot_marker_secondmate_id "$wt")
  if [ -n "$sub" ] && [ "$sub" != "$id" ]; then
    SLOT_HOLDER="secondmate home $sub, per the $SUB_HOME_MARKER marker in that directory"
    SLOT_PROOF=marker
    return 0
  fi
  collide=$(slot_colliding_task_ids "$wt" "$id" "$state_dir")
  if [ -n "$collide" ]; then
    label=task
    case "$collide" in *,*) label=tasks ;; esac
    SLOT_HOLDER="$label $collide, whose durable record names the same worktree"
    SLOT_PROOF=record
    return 0
  fi
  return 1
}

refuse_foreign_slot() {  # <worktree> <task-id>
  local wt=$1 id=$2
  echo "REFUSED: worktree $wt is no longer task $id's; it is held by $SLOT_HOLDER." >&2
  echo "Returning it would terminate that work's processes and reset its worktree, so teardown stops here." >&2
  echo "--force does not apply: it authorizes discarding THIS task's unlanded work, never another task's." >&2
  if [ "$SLOT_PROOF" = marker ]; then
    echo "To clear only $id's own records and leave that worktree alone, run: $FM_ROOT/bin/fm-teardown.sh $id --release-lost-slot" >&2
  else
    echo "Nothing here can say which of those records is the stale one, so establish that first; clearing the wrong one would cut a live worker off from its own records." >&2
  fi
}

retry_wait_secs_is_valid() {
  [[ "$1" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]]
}

STALE_WORKTREE_LOCK_AGE_SECS=${FM_STALE_WORKTREE_LOCK_AGE_SECS:-30}
# Bounded patience window for transient index.lock after killing a crew process.
# New knobs are preferred; FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS remains an alias
# for the per-attempt wait so existing tests and operators keep working.
TREEHOUSE_RETURN_LOCK_RETRIES=${FM_TREEHOUSE_RETURN_LOCK_RETRIES:-3}
TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=${FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS:-${FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS:-1}}
if ! retry_wait_secs_is_valid "$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS"; then
  echo "teardown: invalid treehouse return lock retry wait '$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS'; using 1s" >&2
  TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=1
fi
# Compatibility alias used by the safety-check wait path and older call sites.
STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS
TEARDOWN_TREEHOUSE_LOCK_REFUSED=2
TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED=3

# True when treehouse/git stderr shows the transient index.lock "File exists" race.
# Other return failures must not enter the retry path.
treehouse_return_is_index_lock_error() {
  local text=$1
  printf '%s\n' "$text" | grep -Eq "Unable to create ['\"].*index\\.lock['\"]: File exists"
}

# Absolute path to the git index lock for a worktree/repo dir, or empty when it
# cannot be resolved (dir missing or not a git worktree at all).
worktree_git_lock_path() {
  local dir=$1 lock abs_dir
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  lock=$(git -C "$dir" rev-parse --git-path index.lock 2>/dev/null) || return 1
  [ -n "$lock" ] || return 1
  case "$lock" in
    /*) printf '%s\n' "$lock" ;;
    *)
      abs_dir=$(canonical_existing_dir "$dir") || return 1
      printf '%s/%s\n' "$abs_dir" "$lock"
      ;;
  esac
}

# The lock-staleness proof (lsof holder check, mtime age, fail-safe defaults)
# is owned by bin/fm-lock-lib.sh's fm_lock_is_provably_stale, sourced above.
# Teardown passes the worktree dir as the companion directory and its own
# STALE_WORKTREE_LOCK_AGE_SECS threshold.

worktree_safety_blocked_by_lock() {
  local reason=$1 lock
  lock=$(worktree_git_lock_path "$WT") || lock=""
  [ -n "$lock" ] && [ -e "$lock" ] || return 1
  echo "teardown: cannot inspect worktree $WT for $reason while git lock $lock is present; checking whether the lock is stale" >&2
  return 0
}

cleanup_stale_lock_for_safety_check() {
  local dir=$1 lock
  lock=$(worktree_git_lock_path "$dir") || lock=""
  [ -n "$lock" ] && [ -e "$lock" ] || return 0

  echo "teardown: worktree safety check blocked by git lock $lock; waiting ${STALE_WORKTREE_LOCK_RETRY_WAIT_SECS}s and retrying (owning process may be exiting)" >&2
  sleep "$STALE_WORKTREE_LOCK_RETRY_WAIT_SECS"

  if [ ! -e "$lock" ]; then
    echo "teardown: worktree safety check lock cleared on its own; retrying safety checks" >&2
    return 0
  fi

  if fm_lock_is_provably_stale "$lock" "$dir" "$STALE_WORKTREE_LOCK_AGE_SECS"; then
    rm -f "$lock"
    echo "teardown: removed provably-stale git lock $lock (age >= ${STALE_WORKTREE_LOCK_AGE_SECS}s, no live holder) and retrying worktree safety checks" >&2
    return 0
  fi

  echo "teardown: worktree safety check blocked by git lock $lock that is not provably stale (may belong to a live process); leaving it in place" >&2
  return "$TEARDOWN_TREEHOUSE_LOCK_REFUSED"
}

# Return a worktree/home via `treehouse return --force`, tolerating a transient or
# stale git index.lock left by a killed crew process. See the script header.
teardown_treehouse_return() {
  local dir=$1 cd_dir=$2 label=$3 post_cleanup_check=${4:-}
  local out lock attempt=0 max_retries lock_desc

  # Capture stdout+stderr so non-lock failures stay visible and lock failures can
  # be matched by signature even when the lock file is already gone mid-check.
  if out=$( ( cd "$cd_dir" && treehouse return --force "$dir" ) 2>&1 ); then
    [ -n "$out" ] && printf '%s\n' "$out"
    return 0
  fi
  [ -n "$out" ] && printf '%s\n' "$out" >&2

  if ! treehouse_return_is_index_lock_error "$out"; then
    return 1
  fi

  lock=$(worktree_git_lock_path "$dir") || lock=""
  if [ -n "$lock" ]; then
    lock_desc=$lock
  else
    lock_desc="index.lock"
  fi

  max_retries=$TREEHOUSE_RETURN_LOCK_RETRIES
  case "$max_retries" in ''|*[!0-9]*) max_retries=3 ;; esac

  while [ "$attempt" -lt "$max_retries" ]; do
    attempt=$(( attempt + 1 ))
    echo "teardown: $label return failed with transient git lock ($lock_desc); waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s and retrying ($attempt/${max_retries})" >&2
    sleep "$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS"

    if out=$( ( cd "$cd_dir" && treehouse return --force "$dir" ) 2>&1 ); then
      [ -n "$out" ] && printf '%s\n' "$out"
      echo "teardown: $label return succeeded on retry; lock cleared on its own" >&2
      return 0
    fi
    [ -n "$out" ] && printf '%s\n' "$out" >&2

    if ! treehouse_return_is_index_lock_error "$out"; then
      echo "teardown: $label return failed with a non-lock error after retry; aborting" >&2
      return 1
    fi
  done

  # Refresh lock path after the patience window; it may have appeared, moved, or
  # cleared while we waited.
  lock=$(worktree_git_lock_path "$dir") || lock=""
  if [ -n "$lock" ] && [ -e "$lock" ]; then
    lock_desc=$lock
    if fm_lock_is_provably_stale "$lock" "$dir" "$STALE_WORKTREE_LOCK_AGE_SECS"; then
      rm -f "$lock"
      echo "teardown: removed provably-stale git lock $lock (age >= ${STALE_WORKTREE_LOCK_AGE_SECS}s, no live holder) and retrying $label return" >&2
      if [ -n "$post_cleanup_check" ]; then
        if ! "$post_cleanup_check"; then
          echo "teardown: $label return aborted after stale-lock cleanup because safety checks failed" >&2
          return 1
        fi
      fi
      if out=$( ( cd "$cd_dir" && treehouse return --force "$dir" ) 2>&1 ); then
        [ -n "$out" ] && printf '%s\n' "$out"
        echo "teardown: $label return succeeded after stale-lock cleanup" >&2
        return 0
      fi
      [ -n "$out" ] && printf '%s\n' "$out" >&2
      echo "teardown: $label return still failing after stale-lock cleanup" >&2
      return 1
    fi

    echo "teardown: $label return failed: git lock $lock_desc persisted across ${max_retries} retries (waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s each) and is not provably stale (may belong to a live process); leaving it in place" >&2
    return "$TEARDOWN_TREEHOUSE_LOCK_REFUSED"
  fi

  echo "teardown: $label return failed: git index.lock signature persisted across ${max_retries} retries (waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s each) even after the lock file disappeared" >&2
  return 1
}

# --- stopping the worker's processes before the worktree return --------------
# The window is closed and every process this task provably owns has exited
# BEFORE treehouse returns the worktree, never after. The pane's own
# `treehouse get` is waiting for the worktree subshell it opened, and its cwd is
# the project, not the worktree, so `treehouse return` does not terminate it.
# Returning first kills that subshell, and the still-live `get` then runs a
# second return of the same worktree concurrently. Reproduced 2026-12-02 on
# treehouse v2.0.0 in a private pool through this script: the pane's return
# printed "Terminated lingering processes: git (<pid>)", killing teardown's own
# `git reset --hard` as a lingering process, so teardown's return failed with an
# empty git error, teardown stopped before closing the window, and the outer
# shell stayed open at the project prompt with the slot already back in the
# pool. That matches the PR #151 incident, whose `git checkout --detach --force`
# failed the same way. A window closed first takes `get` down by SIGHUP before it
# returns anything, and waiting for every owned process to exit means nothing of
# the task's is left running to race the return or to outlive the teardown.
#
# OWNERSHIP IS POSITIVE, never a cwd, a pid, or a record alone:
#   - every pane of the task's own window, and every descendant of those panes,
#     read through bin/fm-backend.sh's fm_backend_pane_pids with the task's
#     exact label, so a renamed or prefix-matched neighbour is never read. That
#     covers the outer shell, `treehouse get`, the agent, a busy foreground job,
#     background jobs, and extra panes the worker split off. Only tmux exposes
#     pane pids; every other backend gets only the proof below plus its own kill.
#   - a process carrying this task's own GOTMPDIR (bin/fm-spawn.sh exports
#     GOTMPDIR=<tasktmp>/gotmp into the task's pane before the agent starts, so
#     everything the agent starts inherits it, setsid and nohup included), whose
#     cwd is also inside this task's worktree or temp root. The cwd condition is
#     what keeps a shared service a worker happened to start - the no-mistakes
#     daemon chdirs to its own root - out of the set: it carries the marker too,
#     and stopping it would take down every other lane. A marked process
#     working anywhere else is named in the log and left running.
# Every pid is held with its kernel start time, so a pid recycled to an
# unrelated process during the wait is never signalled. This process and its
# ancestors are never in the set.
TEARDOWN_STOP_GRACE_SECS=${FM_TEARDOWN_STOP_GRACE_SECS:-5}
TEARDOWN_TERM_GRACE_SECS=${FM_TEARDOWN_TERM_GRACE_SECS:-3}
TEARDOWN_KILL_GRACE_SECS=${FM_TEARDOWN_KILL_GRACE_SECS:-2}

path_is_within() {  # <path> <dir>
  [ -n "$2" ] || return 1
  case "$1" in "$2"|"$2"/*) return 0 ;; esac
  return 1
}

# 0 while <pid> is still the process that started at <ticks> and not a zombie.
# It is also the last gate before every signal, so it refuses anything that is
# not a real, recorded, signallable pid: kill(2) reads 0 and negative pids as
# whole process groups, and an empty start time must never compare equal.
owned_pid_alive() {  # <pid> <ticks>
  local line='' rest
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  case "$2" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -gt 1 ] && [ "$1" != "$$" ] || return 1
  IFS= read -r line 2>/dev/null < "/proc/$1/stat" || return 1
  [ "$(fm_pid_parse_start_ticks "$line")" = "$2" ] || return 1
  rest=${line##*) }
  case "$rest" in Z*|X*) return 1 ;; esac
}

# Prints "<pid> <ticks>" for every process this task positively owns.
task_owned_processes() {
  local table roots marked pid cwd ticks wt_real tmp_real
  table=$(ps -eo pid=,ppid= 2>/dev/null) || table=
  roots=$(fm_backend_pane_pids "$BACKEND" "$T" "fm-$ID" 2>/dev/null) || roots=
  marked=
  if [ -n "$TASK_TMP" ]; then
    marked=$(grep -lzxF -- "GOTMPDIR=$TASK_TMP/gotmp" /proc/[0-9]*/environ 2>/dev/null \
      | sed -n 's#^/proc/\([0-9][0-9]*\)/environ$#\1#p') || marked=
  fi
  wt_real=$(canonical_existing_dir "$WT" 2>/dev/null) || wt_real=$WT
  tmp_real=$(canonical_existing_dir "$TASK_TMP" 2>/dev/null) || tmp_real=$TASK_TMP
  {
    printf '%s\n' "$table" | awk -v roots="$roots" -v self="$$" '
      { par[$1 + 0] = $2 + 0; kids[$2 + 0] = kids[$2 + 0] " " $1 + 0 }
      END {
        for (p = self; p > 1 && !(p in mine); p = par[p]) mine[p] = 1
        n = split(roots, q, "\n")
        for (i = 1; i <= n; i++) {
          p = q[i] + 0
          if (p <= 1 || (p in mine) || (p in out)) continue
          out[p] = 1; print p
          m = split(kids[p], c, " ")
          for (j = 1; j <= m; j++) q[++n] = c[j]
        }
      }' | sed 's/$/ tree/'
    for pid in $marked; do
      printf '%s marked\n' "$pid"
    done
  } | awk '!seen[$1]++' | while read -r pid how; do
    [ "$pid" != "$$" ] || continue
    if [ "$how" = marked ]; then
      cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null) || continue
      if ! path_is_within "$cwd" "$wt_real" && ! path_is_within "$cwd" "$tmp_real" \
        && ! path_is_within "$cwd" "$WT" && ! path_is_within "$cwd" "$TASK_TMP"; then
        printf 'teardown: left running %s (%s): it carries this task'"'"'s environment but works in %s, outside its worktree and temp root, so it may be a shared service\n' \
          "$pid" "$(cat "/proc/$pid/comm" 2>/dev/null)" "$cwd" >&2
        continue
      fi
    fi
    ticks=$(fm_pid_start_ticks "$pid") || continue
    printf '%s %s\n' "$pid" "$ticks"
  done
}

# Waits up to <secs> for <owned> ("<pid> <ticks>" lines) to exit; prints the
# survivors.
wait_owned_exit() {  # <owned> <secs>
  local owned=$1 deadline left pid ticks
  deadline=$(( $(date +%s) + $2 ))
  while :; do
    left=
    while read -r pid ticks; do
      [ -n "$pid" ] || continue
      owned_pid_alive "$pid" "$ticks" && left="$left$pid $ticks"$'\n'
    done <<EOF
$owned
EOF
    owned=$left
    [ -n "$owned" ] && [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 0.2
  done
  printf '%s' "$owned"
}

signal_owned() {  # <signal> <owned>
  local sig=$1 pid ticks
  while read -r pid ticks; do
    [ -n "$pid" ] || continue
    owned_pid_alive "$pid" "$ticks" || continue
    kill -s "$sig" "$pid" 2>/dev/null || true
    # A job stopped with ^Z holds a TERM until it is continued.
    [ "$sig" != TERM ] || kill -s CONT "$pid" 2>/dev/null || true
  done <<EOF
$2
EOF
}

owned_names() {  # <owned>
  local pid ticks out=
  while read -r pid ticks; do
    [ -n "$pid" ] || continue
    out="${out:+$out, }$(cat "/proc/$pid/comm" 2>/dev/null || echo '?') ($pid)"
  done <<EOF
$1
EOF
  printf '%s' "$out"
}

# Closes the task's endpoint and waits for everything it owns to exit,
# escalating to TERM and then KILL for whatever outlives the close. Non-zero,
# with the survivors named, only when an owned process outlived even KILL.
stop_task_processes() {
  local owned
  owned=$(task_owned_processes)
  fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" 2>/dev/null || true
  [ -n "$owned" ] || return 0
  owned=$(wait_owned_exit "$owned" "$TEARDOWN_STOP_GRACE_SECS")
  [ -n "$owned" ] || return 0
  echo "teardown: still running after the window closed, sending TERM: $(owned_names "$owned")" >&2
  signal_owned TERM "$owned"
  owned=$(wait_owned_exit "$owned" "$TEARDOWN_TERM_GRACE_SECS")
  [ -n "$owned" ] || return 0
  echo "teardown: still running after TERM, sending KILL: $(owned_names "$owned")" >&2
  signal_owned KILL "$owned"
  owned=$(wait_owned_exit "$owned" "$TEARDOWN_KILL_GRACE_SECS")
  [ -n "$owned" ] || return 0
  echo "REFUSED: task $ID's processes did not exit even after KILL: $(owned_names "$owned"); its worktree was not returned and its records are kept." >&2
  echo "REFUSED REMEDY: find out what is holding them (often uninterruptible I/O), then re-run $FM_ROOT/bin/fm-teardown.sh $ID." >&2
  return 1
}

validate_worktree_teardown_safety() {
  local dirty_raw dirty unpushed_raw unpushed DEFAULT unmerged_raw unmerged branch
  [ -d "$WT" ] || return 0
  [ "$FORCE" != "--force" ] || return 0
  case "$KIND" in
    secondmate|scout) return 0 ;;
  esac

  if ! dirty_raw=$(git -C "$WT" status --porcelain 2>/dev/null); then
    if worktree_safety_blocked_by_lock "uncommitted changes"; then
      return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
    fi
    echo "REFUSED: cannot inspect worktree $WT for uncommitted changes." >&2
    echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi
  # fm-spawn.sh excludes its own worktree files from git, so they normally never
  # appear here at all; this filter is the backstop for a worktree whose exclude
  # write did not take, so firstmate's own bookkeeping can never read as the
  # crewmate's uncommitted work.
  dirty=$(printf '%s\n' "$dirty_raw" | grep -vE '^\?\? (\.claude/|\.fm-grok-turnend$|\.fm-task$)' | head -1 || true)

  if ! unpushed_raw=$(git -C "$WT" log --oneline HEAD --not --remotes -- 2>/dev/null); then
    if worktree_safety_blocked_by_lock "commits not on a remote"; then
      return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
    fi
    echo "REFUSED: cannot inspect worktree $WT for commits not on a remote." >&2
    echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi
  unpushed=$(printf '%s\n' "$unpushed_raw" | head -5)

  if [ -n "$unpushed" ] && [ "$MODE" = local-only ]; then
    DEFAULT=$(default_branch) || { echo "REFUSED: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master." >&2; return 1; }
    if ! unmerged_raw=$(git -C "$WT" log --oneline HEAD --not "$DEFAULT" -- 2>/dev/null); then
      if worktree_safety_blocked_by_lock "commits not on $DEFAULT"; then
        return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
      fi
      echo "REFUSED: cannot inspect worktree $WT for commits not on $DEFAULT." >&2
      echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
    unmerged=$(printf '%s\n' "$unmerged_raw" | head -5)
    if [ -n "$dirty" ] || [ -n "$unmerged" ]; then
      echo "REFUSED: local-only worktree $WT has work not yet merged into $DEFAULT and not on any remote." >&2
      [ -n "$dirty" ] && echo "uncommitted changes present" >&2
      [ -n "$unmerged" ] && printf 'commits not yet on %s:\n%s\n' "$DEFAULT" "$unmerged" >&2
      echo "REFUSED REMEDY: merge the branch into local $DEFAULT first (bin/fm-merge-local.sh after the captain approves), or push to a fork/remote, or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
  elif [ -n "$dirty" ]; then
    echo "REFUSED: worktree $WT has uncommitted changes." >&2
    echo "uncommitted changes present" >&2
    echo "REFUSED REMEDY: commit them (or get the captain's explicit OK to discard, then --force)." >&2
    return 1
  elif [ -n "$unpushed" ]; then
    branch=${TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY:-}
    if [ -z "$branch" ]; then
      branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
      TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY=$branch
    fi
    if ! work_is_landed "$branch"; then
      echo "REFUSED: worktree $WT has work not on any remote and not landed." >&2
      printf 'unpushed commits:\n%s\n' "$unpushed" >&2
      echo "REFUSED REMEDY: push the branch, land its PR, or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
  fi
}

require_orca_worktree_path_match() {
  local worktree_id=$1 inspected=$2 resolved inspected_abs resolved_abs
  resolved=$(fm_backend_worktree_path orca "$worktree_id") || {
    echo "REFUSED: cannot resolve Orca worktree id $worktree_id to a path; preserving metadata." >&2
    return 1
  }
  inspected_abs=$(canonical_existing_dir "$inspected") || {
    echo "REFUSED: cannot canonicalize inspected worktree ${inspected:-<missing>}; preserving metadata." >&2
    return 1
  }
  resolved_abs=$(canonical_existing_dir "$resolved") || {
    echo "REFUSED: Orca worktree id $worktree_id resolved to uninspectable path ${resolved:-<missing>}; preserving metadata." >&2
    return 1
  }
  if [ "$resolved_abs" != "$inspected_abs" ]; then
    echo "REFUSED: Orca worktree id $worktree_id resolves to $resolved_abs, not inspected worktree $inspected_abs." >&2
    echo "Cannot verify dirty or unlanded work for the worktree Orca would remove; preserving metadata." >&2
    return 1
  fi
}

require_orca_worktree_path_match_if_present() {
  local worktree_id=$1 inspected=$2
  [ -n "$inspected" ] && [ -e "$inspected" ] || return 0
  require_orca_worktree_path_match "$worktree_id" "$inspected"
}

firstmate_home_has_treehouse_slot() {
  local home=$1
  worktree_registered_for_project "$FM_ROOT" "$home"
}

validate_removal_target() {
  local target=$1 label=$2 abs_target abs_home abs_root
  [ -n "$target" ] || return 0
  [ -e "$target" ] || return 0
  abs_target=$(removal_target_abs_path "$target")
  if abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
    :
  else
    abs_home=
  fi
  abs_root=$(cd "$FM_ROOT" && pwd -P)
  case "$abs_target" in
    ''|/) echo "REFUSED: unsafe $label removal target $target" >&2; return 1 ;;
  esac
  if [ -n "$abs_home" ] && [ "$abs_target" = "$abs_home" ]; then
    echo "REFUSED: unsafe $label removal target $target is the active firstmate home" >&2
    return 1
  fi
  if [ "$abs_target" = "$abs_root" ]; then
    echo "REFUSED: unsafe $label removal target $target is the firstmate repo" >&2
    return 1
  fi
  if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_target" "$abs_home"; then
    echo "REFUSED: unsafe $label removal target $target is an ancestor of the active firstmate home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_target" "$abs_root"; then
    echo "REFUSED: unsafe $label removal target $target is an ancestor of the firstmate repo" >&2
    return 1
  fi
  if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_home" "$abs_target"; then
    echo "REFUSED: unsafe $label removal target $target is inside the active firstmate home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_target"; then
    echo "REFUSED: unsafe $label removal target $target is inside the firstmate repo" >&2
    return 1
  fi
  printf '%s\n' "$abs_target"
}

registered_descendant_home_for_removal() {
  local reg=$1 target=$2 line id registered_home registered_abs
  [ -f "$reg" ] || return 1
  while IFS= read -r line; do
    case "$line" in
      "- "*)
        id=${line#- }
        id=${id%% *}
        registered_home=$(printf '%s\n' "$line" | registry_home_for_line)
        [ -n "$registered_home" ] || continue
        registered_abs=$(removal_target_abs_path "$registered_home" 2>/dev/null || true)
        [ -n "$registered_abs" ] || continue
        [ "$registered_abs" = "$target" ] && continue
        if path_is_ancestor_of "$target" "$registered_abs"; then
          printf '%s\t%s\n' "$id" "$registered_abs"
          return 0
        fi
        ;;
    esac
  done < "$reg"
  return 1
}

validate_firstmate_operational_dirs_for_removal() {
  local home=$1 label=$2 name dir abs_home abs_dir
  abs_home=$(removal_target_abs_path "$home")
  for name in data state config projects; do
    dir="$home/$name"
    [ -e "$dir" ] || [ -L "$dir" ] || continue
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "REFUSED: unsafe $label $name path $dir is not a directory" >&2
      return 1
    else
      abs_dir=
    fi
    if [ -z "$abs_dir" ] || ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
      return 1
    fi
  done
}

validate_child_worktree_for_removal() {
  local target=$1 project=$2 abs_target abs_home abs_root
  [ -n "$target" ] || return 0
  [ -e "$target" ] || return 0
  abs_target=$(validate_removal_target "$target" "child worktree") || return 1
  if abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
    if path_is_ancestor_of "$abs_home" "$abs_target"; then
      echo "REFUSED: unsafe child worktree removal target $target is inside the active firstmate home" >&2
      return 1
    fi
  fi
  abs_root=$(cd "$FM_ROOT" && pwd -P)
  if path_is_ancestor_of "$abs_root" "$abs_target"; then
    echo "REFUSED: unsafe child worktree removal target $target is inside the firstmate repo" >&2
    return 1
  fi
  if ! worktree_registered_for_project "$project" "$target"; then
    echo "REFUSED: unsafe child worktree removal target $target is not a git worktree for ${project:-the recorded project}" >&2
    return 1
  fi
  printf '%s\n' "$abs_target"
}

safe_rm_rf() {
  local target=$1 label=$2
  validate_removal_target "$target" "$label" >/dev/null || return 1
  rm -rf -- "$target"
}

safe_rm_rf_child_worktree() {
  local target=$1 project=$2
  validate_child_worktree_for_removal "$target" "$project" >/dev/null || return 1
  rm -rf -- "$target"
}

validate_firstmate_home_for_removal() {
  local home=$1 label=$2 expected_id=${3:-} abs_home_path marker_id conflict child_id child_home
  [ -n "$home" ] || return 0
  [ -e "$home" ] || return 0
  abs_home_path=$(validate_removal_target "$home" "$label") || return 1
  if [ ! -f "$abs_home_path/$SUB_HOME_MARKER" ]; then
    echo "REFUSED: unsafe $label removal target $home is not a seeded secondmate home" >&2
    return 1
  fi
  if [ -n "$expected_id" ]; then
    marker_id=$(cat "$abs_home_path/$SUB_HOME_MARKER" 2>/dev/null || true)
    if [ "$marker_id" != "$expected_id" ]; then
      echo "REFUSED: unsafe $label removal target $home is marked for secondmate ${marker_id:-unknown}, expected $expected_id" >&2
      return 1
    fi
  fi
  validate_firstmate_operational_dirs_for_removal "$abs_home_path" "$label" || return 1
  conflict=$(registered_descendant_home_for_removal "$SECONDMATE_REG" "$abs_home_path" || true)
  if [ -z "$conflict" ]; then
    conflict=$(registered_descendant_home_for_removal "$abs_home_path/data/secondmates.md" "$abs_home_path" || true)
  fi
  if [ -n "$conflict" ]; then
    IFS=$'\t' read -r child_id child_home <<EOF
$conflict
EOF
    echo "REFUSED: unsafe $label removal target $home contains registered secondmate home $child_home for $child_id" >&2
    return 1
  fi
  printf '%s\n' "$abs_home_path"
}

remove_firstmate_home() {
  local home=$1 label=$2 expected_id=${3:-} abs_home_path
  [ -n "$home" ] || return 0
  [ -e "$home" ] || return 0
  abs_home_path=$(validate_firstmate_home_for_removal "$home" "$label" "$expected_id") || return 1
  [ -n "$abs_home_path" ] || return 0
  if firstmate_home_has_treehouse_slot "$abs_home_path"; then
    command -v treehouse >/dev/null 2>&1 || {
      echo "error: treehouse command not found; cannot return $label $abs_home_path" >&2
      return 1
    }
    teardown_treehouse_return "$abs_home_path" "$FM_ROOT" "$label" || {
      echo "error: treehouse return failed for $label $abs_home_path; lease may still be held" >&2
      return 1
    }
    return 0
  fi
  safe_rm_rf "$abs_home_path" "$label"
}

validate_firstmate_home_children_removal() {
  local home=$1 sub_state child_meta child_id child_wt child_proj child_kind child_home child_backend child_orca_worktree_id
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    validate_pr_poll_cleanup "$sub_state" "$child_id" || return 1
    child_wt=$(meta_value "$child_meta" worktree)
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_backend=$(fm_backend_of_meta "$child_meta")
    if [ "$child_kind" = secondmate ]; then
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      validate_firstmate_home_for_removal "$child_home" "child firstmate home" "$child_id" >/dev/null || return 1
      validate_firstmate_home_children_removal "$child_home" || return 1
    elif [ "$child_backend" = orca ]; then
      child_orca_worktree_id=$(require_orca_worktree_id "$child_meta") || return 1
      if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
        child_proj=$(meta_value "$child_meta" project)
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        require_orca_worktree_path_match "$child_orca_worktree_id" "$child_wt" || return 1
      fi
    elif [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
      child_proj=$(meta_value "$child_meta" project)
      validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
    fi
    # A discarded home's child records can name a recycled slot for exactly the
    # reason the script header describes, and forced discard of THIS home is not
    # authority over whoever holds that slot now.
    if [ "$child_kind" != secondmate ] && slot_is_foreign "$child_wt" "$child_id" "$sub_state"; then
      echo "REFUSED: child task $child_id's worktree $child_wt is held by $SLOT_HOLDER." >&2
      echo "Discarding this home must not touch it; resolve that task first." >&2
      return 1
    fi
  done
}

cleanup_firstmate_home_children() {
  local home=$1 sub_state child_meta child_id child_t child_wt child_proj child_kind child_home child_backend child_orca_worktree_id child_return_rc
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    child_wt=$(meta_value "$child_meta" worktree)
    child_proj=$(meta_value "$child_meta" project)
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_backend=$(fm_backend_of_meta "$child_meta")
    if [ "$child_backend" = orca ]; then
      child_t=$(meta_value "$child_meta" terminal)
    else
      child_t=$(fm_backend_target_of_meta "$child_meta")
    fi
    if [ "$child_backend" = orca ] && [ "$child_kind" != secondmate ]; then
      child_orca_worktree_id=$(require_orca_worktree_id "$child_meta") || return 1
      if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
      fi
    fi
    if [ -n "$child_t" ]; then
      if [ "$child_backend" = zellij ]; then
        # Zellij titles are scoped by the owning home tag, so forced secondmate
        # cleanup must verify child tabs as that child home, not the parent.
        ( unset FM_ROOT_OVERRIDE; FM_HOME=$home FM_ROOT=$home fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" ) 2>/dev/null || true
      else
        fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" 2>/dev/null || true
      fi
    fi
    if [ "$child_kind" = secondmate ]; then
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      if [ -n "$child_home" ] && [ -d "$child_home" ]; then
        cleanup_firstmate_home_children "$child_home"
        remove_firstmate_home "$child_home" "child firstmate home" "$child_id"
      fi
    elif [ "$child_backend" = orca ]; then
      if [ -n "$child_wt" ] && [ -d "$child_wt" ]; then
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" "$child_wt/.fm-grok-turnend" "$child_wt/$FM_TASK_MARKER"
      fi
      fm_backend_remove_worktree "$child_backend" "$child_orca_worktree_id" || return 1
    elif [ -n "$child_wt" ] && [ -d "$child_wt" ]; then
      validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
      rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" "$child_wt/.fm-grok-turnend" "$child_wt/$FM_TASK_MARKER"
      if [ -n "$child_proj" ] && [ -d "$child_proj" ] && command -v treehouse >/dev/null 2>&1; then
        if teardown_treehouse_return "$child_wt" "$child_proj" "child worktree"; then
          :
        else
          child_return_rc=$?
          if [ "$child_return_rc" -eq "$TEARDOWN_TREEHOUSE_LOCK_REFUSED" ]; then
            return "$child_return_rc"
          fi
          safe_rm_rf_child_worktree "$child_wt" "$child_proj"
        fi
      else
        safe_rm_rf_child_worktree "$child_wt" "$child_proj"
      fi
    fi
    # bin/fm-send.sh's send ledger, on its own line so it never collides
    # with edits to the long list below.
    rm -f "$sub_state/$child_id.sends"
    remove_grok_turnend_auth "$sub_state" "$child_id"
    remove_pr_poll_artifacts "$sub_state" "$child_id" || return 1
    rm -f "$sub_state/$child_id.status" "$sub_state/$child_id.turn-ended" "$sub_state/$child_id.meta" "$sub_state/$child_id.pi-ext.ts" "$sub_state/$child_id.grok-turnend-token" "$sub_state/$child_id.acted" "$sub_state/$child_id.stale-base-ack" "$sub_state/$child_id.monitor-exempt" "$sub_state/$child_id.upstream-wait" "$sub_state/$child_id.captain-pause" "$sub_state/$child_id.captain-blockers" "$sub_state/$child_id.captain-blockers.tmp" "$sub_state/.upstream-rechecked-$child_id" "$sub_state/.unactioned-$child_id" "$sub_state/$child_id.nm-progress" "$sub_state/$child_id.nm-stall-ack" "$sub_state/$child_id.nm-questions" "$sub_state/$child_id.worker-wake" "$sub_state/$child_id.merge-green-rounds" "$sub_state/$child_id.pr-reported" "$sub_state/$child_id.decisions-seen"
  done
}

remove_secondmate_registry_entry() {
  local id=$1 tmp
  [ -f "$SECONDMATE_REG" ] || return 0
  tmp="$SECONDMATE_REG.tmp.$$"
  grep -vE "^- $id( |$)" "$SECONDMATE_REG" > "$tmp" || true
  mv "$tmp" "$SECONDMATE_REG"
}

# Slot ownership is proven before anything else is validated for removal, and
# ahead of every --force waiver, because --force waives only this task's own
# checks. See the script header for the ordered proof and the recorded incidents.
if [ "$KIND" != secondmate ]; then
  if slot_is_foreign "$WT" "$ID" "$STATE"; then
    if [ "$RELEASE_LOST_SLOT" = 1 ] && [ "$SLOT_PROOF" != marker ]; then
      echo "REFUSED: worktree $WT is claimed by $SLOT_HOLDER, but nothing proves which record is the stale one." >&2
      echo "Establish that first: clearing the wrong side would cut a live worker off from its own records." >&2
      exit 1
    elif [ "$RELEASE_LOST_SLOT" = 1 ]; then
      echo "teardown: worktree $WT is held by $SLOT_HOLDER; clearing task $ID's own records only and leaving that worktree untouched" >&2
      SLOT_LOST=1
    else
      refuse_foreign_slot "$WT" "$ID"
      exit 1
    fi
  elif [ "$RELEASE_LOST_SLOT" = 1 ]; then
    echo "REFUSED: task $ID still holds worktree $WT, so there is no lost slot to release." >&2
    echo "Use the ordinary teardown, which keeps the uncommitted-work and unlanded-work checks." >&2
    exit 1
  fi
elif [ "$RELEASE_LOST_SLOT" = 1 ]; then
  echo "error: --release-lost-slot does not apply to a secondmate home; its identity is already checked against $SUB_HOME_MARKER before removal" >&2
  exit 2
fi

validate_pr_poll_cleanup "$STATE" "$ID" || exit 1

if [ "$KIND" = secondmate ]; then
  [ -n "$HOME_PATH" ] || HOME_PATH=$WT
  validate_firstmate_home_for_removal "$HOME_PATH" "secondmate home" "$ID" >/dev/null || exit 1
  if [ "$FORCE" = "--force" ]; then
    validate_firstmate_home_children_removal "$HOME_PATH" || exit 1
  fi
fi

if [ "$KIND" = secondmate ] && [ "$FORCE" != "--force" ]; then
  SUB_STATE="$HOME_PATH/state"
  if [ -d "$SUB_STATE" ]; then
    for child_meta in "$SUB_STATE"/*.meta; do
      [ -e "$child_meta" ] || continue
      echo "REFUSED: secondmate $ID still has in-flight work in $SUB_STATE." >&2
      echo "Found $(basename "$child_meta"). Let that home finish or explicitly discard with --force." >&2
      exit 1
    done
  fi
fi

if [ "$KIND" = secondmate ] && [ "$FORCE" = "--force" ]; then
  cleanup_firstmate_home_children "$HOME_PATH"
fi

if [ "$KIND" = scout ] && [ "$FORCE" != "--force" ]; then
  REPORT="$DATA/$ID/report.md"
  if [ ! -f "$REPORT" ]; then
    echo "REFUSED: scout task $ID has no report at $REPORT." >&2
    echo "The report is the work product. Have the crewmate write it, or use --force after explicit discard approval." >&2
    exit 1
  fi
  if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-decision-hold.sh" verify "$ID" >/dev/null; then
    echo "REFUSED: scout task $ID has not passed the unresolved-decision completion gate." >&2
    echo "Inventory its report and any visual review through bin/fm-decision-hold.sh before teardown." >&2
    exit 1
  fi
fi

if [ "$BACKEND" = orca ] && [ "$KIND" != scout ] && [ "$KIND" != secondmate ] && [ "$FORCE" != "--force" ]; then
  if ! inspectable_git_worktree "$WT"; then
    echo "REFUSED: Orca ship task $ID has no inspectable git worktree at ${WT:-<missing>}." >&2
    echo "Cannot verify dirty or unlanded work; restore the worktree path or get explicit OK to discard, then --force." >&2
    exit 1
  fi
  require_orca_worktree_path_match "$ORCA_WORKTREE_ID" "$WT" || exit 1
  ORCA_PATH_MATCH_VERIFIED=1
fi

check_worktree_safety() {
  local safety_rc
  [ "$SLOT_LOST" != 1 ] && [ -d "$WT" ] && [ "$FORCE" != "--force" ] || return 0
  if validate_worktree_teardown_safety; then
    return 0
  else
    safety_rc=$?
  fi
  [ "$safety_rc" -eq "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED" ] || return 1
  cleanup_stale_lock_for_safety_check "$WT" || return 1
  validate_worktree_teardown_safety
}
check_worktree_safety || exit 1

# Every refusal gate the captain can still read in the worker's window has
# passed. When the teardown was started from that window
# (bin/fm-crewmate-teardown.sh), put each terminal the pipeline view sent there
# back on the view before stop_task_processes below closes the window. Earlier
# would move the captain away from a refusal he needs to read; later and the
# window is already gone, so the clients it held can no longer be found. The
# two gates after the stop (owned processes outliving KILL, and the re-check of
# the worktree) can only fire once the window is closed, so their refusal
# reaches firstmate through the teardown's own verdict either way. A failure
# here costs only the convenience.
if [ -n "${FM_TEARDOWN_RETURN_VIEWERS_FROM:-}" ] && [ "$BACKEND" = tmux ] && [ "$KIND" != secondmate ]; then
  "$SCRIPT_DIR/fm-crewmate-teardown.sh" --return-viewers "$ID" "$FM_TEARDOWN_RETURN_VIEWERS_FROM" \
    || echo "teardown: could not return the pipeline view for $ID; cleanup continues" >&2
fi

# The worker is stopped only now that the work is known safe to discard, and
# before anything is returned; see stop_task_processes for why that order is
# the fix and how ownership is proved. The safety check runs again afterwards
# because the worker was live until this moment and may have written since.
# A git lock the stopped worker left behind is not yet provably stale at that
# re-check, so it refuses with the window closed and the records kept, and a
# retry once the lock has aged clears it through the same stale-lock proof.
if [ "$SLOT_LOST" != 1 ] && [ "$BACKEND" != orca ] && [ "$KIND" != secondmate ]; then
  stop_task_processes || exit 1
  check_worktree_safety || exit 1
fi

# The last moment every record of this task still exists. Everything below
# removes them, and the durations they encode - dispatch to merged PR, and each
# stage in between - are readable nowhere else afterwards, so they are written to
# the ledger here, after every refusal gate above has passed and before the first
# removal. A failed write is reported and never blocks cleanup: the ledger is a
# record of work already finished, and refusing to clean up because history could
# not be filed would be the worse failure.
if [ "$KIND" != scout ] && [ "$KIND" != secondmate ]; then
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    "$FM_ROOT/bin/fm-timeline.sh" record "$ID" \
    || echo "teardown: could not record $ID in the task timeline ledger (reported above); cleanup continues" >&2
fi

# Best-effort: drop the local task branch so the shared repo does not accumulate refs.
if [ "$SLOT_LOST" = 1 ]; then
  # The recorded worktree belongs to another task: no branch delete, no hook
  # removal, no treehouse or Orca return. Only this task's own records go.
  :
elif [ "$BACKEND" = orca ] && [ "$KIND" != secondmate ]; then
  if [ "$ORCA_PATH_MATCH_VERIFIED" != 1 ]; then
    require_orca_worktree_path_match_if_present "$ORCA_WORKTREE_ID" "$WT" || exit 1
    ORCA_PATH_MATCH_VERIFIED=1
  fi
  if [ -d "$WT" ]; then
    branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
    if [ "$branch" != "HEAD" ]; then
      if git -C "$WT" checkout --detach -q 2>/dev/null; then
        git -C "$WT" branch -D "$branch" >/dev/null 2>&1 || true
      fi
    fi
    rm -f "$WT/.claude/settings.local.json" "$WT/.opencode/plugins/fm-turn-end.js" "$WT/.fm-grok-turnend" "$WT/$FM_TASK_MARKER"
  fi
  [ -z "$T_ORCA" ] || fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" 2>/dev/null || true
  fm_backend_remove_worktree "$BACKEND" "$ORCA_WORKTREE_ID"
elif [ -d "$WT" ] && [ "$KIND" != secondmate ]; then
  branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
  if [ "$branch" != "HEAD" ]; then
    if git -C "$WT" checkout --detach -q 2>/dev/null; then
      git -C "$WT" branch -D "$branch" >/dev/null 2>&1 || true
    fi
  fi
  # Remove our hook file so a reused pool worktree cannot fire signals for a dead task.
  rm -f "$WT/.claude/settings.local.json" "$WT/.opencode/plugins/fm-turn-end.js" "$WT/.fm-grok-turnend" "$WT/$FM_TASK_MARKER"
  # The task's own processes are already gone (stop_task_processes); treehouse
  # still terminates anything else working in the worktree, then resets it and
  # returns it to the pool. treehouse resolves the pool from the working directory,
  # so run it from the project. teardown_treehouse_return tolerates transient and stale git locks
  # left by a killed crew process; see the script header for retry and stale-lock proof.
  post_lock_cleanup_check=
  if [ "$FORCE" != "--force" ] && [ "$KIND" != scout ] && [ "$KIND" != secondmate ]; then
    post_lock_cleanup_check=validate_worktree_teardown_safety
  fi
  teardown_treehouse_return "$WT" "$PROJ" "worktree" "$post_lock_cleanup_check" || {
    # The marker went above so a recycled slot cannot carry it, but without it a
    # retry has no positive proof this task still holds the slot and any stale
    # record naming the same path refuses it outright. noclobber, so a marker a
    # new occupant already wrote is never overwritten.
    [ ! -d "$WT" ] || ( set -C; printf 'id=%s\n' "$ID" > "$WT/$FM_TASK_MARKER" ) 2>/dev/null || true
    echo "error: treehouse return failed for worktree $WT; teardown aborted with the worker stopped and its records kept, so re-running $FM_ROOT/bin/fm-teardown.sh $ID retries the return" >&2
    exit 1
  }
fi

if [ "$BACKEND" != orca ]; then
  fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" 2>/dev/null || true
fi
if [ "$KIND" = secondmate ]; then
  [ -n "$HOME_PATH" ] || HOME_PATH=$WT
  remove_firstmate_home "$HOME_PATH" "secondmate home" "$ID"
  remove_secondmate_registry_entry "$ID"
fi
remove_grok_turnend_auth "$STATE" "$ID"
fm_backend_clear_transition "$BACKEND" "$STATE" "$T" || true
# bin/fm-send.sh's send ledger, on its own line for the same reason as above.
rm -f "$STATE/$ID.sends"
# Remove the per-task temp root (/tmp/fm-<id>/, incl. its gotmp/) recorded by spawn.
# Read before the state-file rm below; empty (pre-fix tasks without tasktmp=) is a no-op.
[ -n "$TASK_TMP" ] && rm -rf "$TASK_TMP"
remove_pr_poll_artifacts "$STATE" "$ID" || exit 1
# Release the display name `! crewmate-rename` claimed, only if this task still
# holds it (bin/fm-crewmate-rename.sh owns the claim).
teardown_name=$(grep '^display_name=' "$META" 2>/dev/null | tail -n1 | cut -d= -f2-)
if [ -n "$teardown_name" ] && fm_task_id_path_safe "$teardown_name" \
  && [ "$(cat "$STATE/.crew-names/$teardown_name/owner" 2>/dev/null)" = "$ID" ]; then
  rm -rf "${STATE:?}/.crew-names/$teardown_name"
fi
rm -f "$STATE/$ID.status" "$STATE/$ID.turn-ended" "$STATE/$ID.meta" "$STATE/$ID.pi-ext.ts" "$STATE/$ID.grok-turnend-token" "$STATE/$ID.acted" "$STATE/$ID.stale-base-ack" "$STATE/$ID.monitor-exempt" "$STATE/$ID.upstream-wait" "$STATE/$ID.captain-pause" "$STATE/$ID.captain-blockers" "$STATE/$ID.captain-blockers.tmp" "$STATE/.upstream-rechecked-$ID" "$STATE/.unactioned-$ID" "$STATE/$ID.nm-progress" "$STATE/$ID.nm-stall-ack" "$STATE/$ID.nm-questions" "$STATE/$ID.worker-wake" "$STATE/$ID.merge-green-rounds" "$STATE/$ID.pr-reported" "$STATE/$ID.nm-attach" "$STATE/$ID.decisions-seen"
if [ "$KIND" != scout ] && [ "$KIND" != secondmate ] && [ "$MODE" != local-only ]; then
  # FM_INLINE: teardown's own refresh, part of this teardown rather than a
  # separate detached command whose verdict would arrive without its context.
  FM_INLINE=1 "$FM_ROOT/bin/fm-fleet-sync.sh" "$PROJ" || true
fi
if [ "$SLOT_LOST" = 1 ]; then
  echo "teardown $ID records released (window $T; worktree $WT left untouched, held by $SLOT_HOLDER)"
else
  echo "teardown $ID complete (window $T, worktree $WT)"
fi
backlog_refresh_reminder
