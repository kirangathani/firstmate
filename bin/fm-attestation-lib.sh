#!/usr/bin/env bash
# fm-attestation-lib.sh - the ONE owner of the no-mistakes attestation check's
# name, of the two authorities that may excuse it, and of the signed-testing-skip
# verdict those authorities are built from.
#
# That last one is here rather than in bin/fm-testing-skip-lib.sh because it is a
# verdict, not a reading. That file answers "what does this task's record SAY",
# which bin/fm-spawn.sh and bin/fm-brief.sh need with no crypto in sight; this one
# answers "is what it says AUTHORITY", which needs the HMAC primitives and is only
# ever asked at merge time. bin/fm-pr-merge.sh now asks it at two independent
# gates - the attestation exemption below, and the zero-checks refusal - so it is
# stated once here rather than open-coded at each.
#
# The policy itself - what that check is, why it fails on a PR the pipeline did
# not raise, what the exemption does and does not grant, and why the name is
# matched by exact string equality - is owned and documented by
# bin/fm-pr-merge.sh's header. This file is its single implementation, extracted
# for the same reason bin/fm-supersession-lib.sh was: bin/fm-pr-merge.sh decides
# whether a merge proceeds, and the read-only fleet pipeline view
# (bin/fm-flow-snapshot.sh) only classifies the same check for display. Both
# must answer "is this check excused here?" identically.
#
# They previously did not, and the cost was the whole point of that view. Every
# firstmate PR is opened with `gh pr create` because the project is registered
# direct-PR, so this check fails on every one of them by construction; the
# viewer knew nothing about the exemption and painted a permanent red `10/11
# FAIL` over healthy PRs. Observed on the captain's own screen 2026-08-09, on
# two live agents at once, with GitHub reporting 10 passed and 1 failed of 11 on
# both. An indicator that is red whatever happens is an indicator nobody reads.
#
# fm_attestation_check_name
#   Prints the exact check name. Duplicated from
#   .github/workflows/no-mistakes-required.yml's `check` job by necessity - no
#   script here can read a workflow that lives in another repository - so
#   tests/fm-pr-merge.test.sh asserts the two still agree. A rename therefore
#   stops the exemption applying, in the safe direction: the renamed check is no
#   longer recognised, so it is no longer excused, so a failing one refuses the
#   merge. A rename can only ever cost a merge, never grant one.
#
# fm_signed_ci_skip <task-id> <meta-file> <secret-file>
# fm_signed_local_skip <task-id> <meta-file> <secret-file>
# fm_signed_push_default <task-id> <meta-file> <secret-file>
# fm_signed_push_pr <task-id> <meta-file> <secret-file>
#   0 iff the task's record carries that axis's skip flag AND a signature this
#   home's own key reproduces for this task id. These two are the entry points
#   every caller uses, and they exist so that no caller ever assembles the
#   verification itself: pairing a meta field with the checker for its payload
#   domain is a contract, and a caller that got the pair wrong would verify a
#   ci_skip against the local-skip domain and answer confidently wrong.
#   Both re-read the record through bin/fm-testing-skip-lib.sh, so they leave
#   FM_TESTING_SKIP_LOCAL/FM_TESTING_SKIP_CI holding THAT file's flags; a caller
#   that needs those globals for a different record must copy them out first, as
#   bin/fm-flow-snapshot.sh's agent_json already does.
#
# THE REGISTRY IS THE SOURCE FOR THE DELIVERY-MODE AUTHORITY, AND THE TASK'S OWN
# RECORD MAY ONLY WITHDRAW IT. bin/fm-pr-merge.sh's header owns why that authority
# reads $FM_HOME/data/projects.md: it is firstmate's private navigation record, and
# no brief or status protocol ever points a worker at it, unlike state/<id>.meta,
# which sits in the directory a worker appends its own status lines to. So the
# exemption is never GRANTED from the meta - a worker could write `mode=direct-PR`
# into its own record and excuse its own missing-pipeline check.
#
# Since 2026-09-16 bin/fm-spawn.sh's --mode can dispatch one task under a mode its
# project is not registered for, which is the case this asymmetry has to answer: a
# port to an upstream repository from a fork registered direct-PR runs the full
# pipeline, so a failed attestation on ITS PR means the pipeline did not raise it,
# which is the one thing that check exists to catch. Reading the meta only to
# WITHDRAW the registry's exemption is safe in the same way this file's check-name
# mismatch already is: a forged value there can only ever cost a merge, never gain
# one. The reverse override - a direct-PR task on a project registered no-mistakes -
# deliberately gets no exemption, because granting one from a worker-writable field
# is the direction that cannot be made safe without a signature, and nothing has
# asked for it.
#
# The withdrawal keys on the `mode_override=on` line bin/fm-spawn.sh writes when
# --mode actually changed the answer, NOT on the record and the registry merely
# disagreeing. Those are different facts, and only the first one names a task the
# captain dispatched under another mode. A project re-registered after its tasks
# were dispatched disagrees too, and so does a record written by hand or by a test
# fixture; withdrawing on any of those would change the answer for tasks that never
# used this flag at all.
#
# fm_attestation_authority <task-id> <meta-file> <config-dir> <fm-home> <bin-dir>
#   Prints the newline-delimited authority lines that excuse that one check for
#   that one task, and returns 0 iff there is at least one. Empty output plus a
#   non-zero return means nothing is excused, which is the answer every
#   unverifiable path gives.
#
#   Both authorities are read on the captain's machine, from records the PR
#   cannot influence, and both are stated in full by bin/fm-pr-merge.sh's
#   header. Neither the flag line nor the registry is taken on trust: the flag
#   line is worthless without a signature this home's own key reproduces for
#   this task id, and the registry is firstmate's own private navigation record
#   that no brief or status protocol ever points a worker at.
#
# Diagnostics go to stderr, and every one of them explains a refusal rather than
# a grant. FM_ATTESTATION_QUIET=1 suppresses them for a caller that re-resolves
# on a timer and would otherwise repeat the same note every refresh; it changes
# no verdict, and the loud place for an unexcused red check is the merge that
# refuses it, not a view redrawn every ten seconds.

FM_ATTESTATION_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=bin/fm-ci-waiver-lib.sh
# shellcheck disable=SC1091
. "$FM_ATTESTATION_LIB_DIR/fm-ci-waiver-lib.sh"
# shellcheck source=bin/fm-testing-skip-lib.sh
# shellcheck disable=SC1091
. "$FM_ATTESTATION_LIB_DIR/fm-testing-skip-lib.sh"

# The ONE check name whose failure may be excused, and only ever by exact string
# equality against a rollup entry's name - never a prefix, a substring, or a
# pattern.
FM_ATTESTATION_CHECK_NAME='PR must be raised via no-mistakes'

fm_attestation_check_name() {
  printf '%s' "$FM_ATTESTATION_CHECK_NAME"
}

fm_attestation_note() {  # <message>
  [ -n "${FM_ATTESTATION_QUIET:-}" ] || echo "$1" >&2
}

# fm_signed_testing_skip: 0 iff this task's meta pairs a testing-skip flag
# with a token this home's own secret reproduces for THIS task id. The pairing
# is the whole point: the flag line alone is reachable by the worker, the token
# is not. Every failure path here - no flag, no token, a malformed token, no
# secret, no node - returns non-zero, so an unverifiable claim is never an
# authorization.
#
# Callers reach it through fm_signed_ci_skip / fm_signed_local_skip below, which
# own the field/checker/label triple for each axis, never by passing their own.
fm_signed_testing_skip() {  # <task-id> <meta-file> <secret-file> <meta-field> <checker-fn> <label> [<extra-payload>]
  local id=$1 meta=$2 secret=$3 field=$4 checker=$5 label=$6 auth
  auth=$(grep -m1 "^$field=" "$meta" | cut -d= -f2- || true)
  if [ -z "$auth" ] || ! fm_ci_waiver_valid_sig "$auth"; then
    fm_attestation_note "note: this task records a $label but no usable $field= signature, so the skip authorizes nothing here"
    return 1
  fi
  if ! fm_ci_waiver_secret_readable "$secret"; then
    fm_attestation_note "note: this task records a $label with a $field= signature, but this home has no signing key at $secret to check it against, so the skip authorizes nothing here"
    return 1
  fi
  if ! command -v node >/dev/null 2>&1; then
    fm_attestation_note "note: node is unavailable, so this task's $field= signature cannot be checked and the skip authorizes nothing here"
    return 1
  fi
  if ! "$checker" "$id" "$auth" "${@:7}" < "$secret"; then
    fm_attestation_note "error: this task records a $label whose $field= signature this home's key does NOT reproduce for $id; treating it as unauthorized"
    fm_attestation_note "error: that pairing means the flag line was not written by this home's own dispatch - re-dispatch the task with the flag rather than editing its record"
    return 1
  fi
  return 0
}

# The two per-axis entry points (contract in this file's header). The flag check
# and the signature check are deliberately inside the SAME function: a caller that
# could ask for one without the other is a caller that can treat a bare flag line
# as authority, which is the exact failure the tokens exist to prevent.
fm_signed_ci_skip() {  # <task-id> <meta-file> <secret-file>
  fm_testing_skip_read "$2"
  [ "$FM_TESTING_SKIP_CI" = on ] || return 1
  fm_signed_testing_skip "$1" "$2" "$3" \
    ci_skip_auth fm_ci_waiver_dispatch_check "captain-authorized CI skip"
}

fm_signed_local_skip() {  # <task-id> <meta-file> <secret-file>
  fm_testing_skip_read "$2"
  [ "$FM_TESTING_SKIP_LOCAL" = on ] || return 1
  fm_signed_testing_skip "$1" "$2" "$3" \
    local_skip_auth fm_ci_waiver_dispatch_local_check "captain-authorized local-pipeline skip"
}

# The captain's leave to push straight to the default branch, granted mid-task
# by bin/fm-authority.sh. Not a testing skip and excuses no check: it lives here
# only so its flag-plus-signature pairing has the same single owner as theirs.
fm_signed_push_default() {  # <task-id> <meta-file> <secret-file>
  grep -qx 'push_default=on' "$2" 2>/dev/null || return 1
  fm_signed_testing_skip "$1" "$2" "$3" \
    push_default_auth fm_ci_waiver_dispatch_push_default_check "captain-authorized push to the default branch"
}

# The captain's leave to push the task's own PR branch, the one branch named by
# push_pr_branch= and bound into the signature (bin/fm-authority.sh push-pr).
# Never the default branch and never implied by, or implying, any other scope.
fm_signed_push_pr() {  # <task-id> <meta-file> <secret-file>
  local branch
  grep -qx 'push_pr=on' "$2" 2>/dev/null || return 1
  branch=$(grep -m1 '^push_pr_branch=' "$2" | cut -d= -f2- || true)
  [ -n "$branch" ] || return 1
  fm_signed_testing_skip "$1" "$2" "$3" \
    push_pr_auth fm_ci_waiver_dispatch_push_pr_check "captain-authorized push of the PR branch" "$branch"
}

fm_attestation_authority() {  # <task-id> <meta-file> <config-dir> <fm-home> <bin-dir>
  local id=$1 meta=$2 config=$3 home=$4 bindir=$5
  local out='' secret mode yolo proj_path proj_name task_mode task_override

  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1

  secret="$config/ci-waiver-secret"

  if fm_signed_local_skip "$id" "$meta" "$secret"; then
    out="${out}${out:+
}a captain-authorized local-pipeline skip on this task, signed at dispatch by this home's own key"
  fi
  if fm_signed_ci_skip "$id" "$meta" "$secret"; then
    out="${out}${out:+
}a captain-authorized CI skip on this task, signed at dispatch by this home's own key"
  fi

  proj_path=$(grep '^project=' "$meta" | tail -1 | cut -d= -f2- || true)
  proj_name=
  [ -z "$proj_path" ] || proj_name=$(basename "$proj_path")
  if [ -n "$proj_name" ] && [ -x "$bindir/fm-project-mode.sh" ]; then
    read -r mode yolo <<EOF_MODE
$(FM_HOME="$home" "$bindir/fm-project-mode.sh" "$proj_name")
EOF_MODE
    : "$yolo"
    task_mode=$(grep '^mode=' "$meta" | tail -1 | cut -d= -f2- || true)
    task_override=$(grep -cx 'mode_override=on' "$meta" || true)
    if [ "$mode" = direct-PR ] && [ "$task_override" != 0 ] && [ "$task_mode" != direct-PR ]; then
      fm_attestation_note "note: $proj_name is registered direct-PR, but this task was dispatched --mode $task_mode, so that registration does not excuse its missing pipeline attestation"
    elif [ "$mode" = direct-PR ]; then
      out="${out}${out:+
}$proj_name is registered as a direct-PR project, whose PRs are raised without the pipeline by design"
    fi
  fi

  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
  return 0
}
