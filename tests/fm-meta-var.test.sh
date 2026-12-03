#!/usr/bin/env bash
# tests/fm-meta-var.test.sh - fm_meta_var and fm_meta_get in bin/fm-backend.sh.
#
# fm_meta_var replaced `grep "^key=" | tail -1 | cut -d= -f2-` with builtins,
# and every record reader in the fleet goes through it, so each shape that
# pipeline answered is pinned here against the pipeline itself.
#
# This lives in its own file rather than in tests/fm-backend.test.sh on purpose:
# the base re-verification gate runs a changed base test file from a copy that
# is not a git repository, and that file's baseline needs one, so changing it
# reports all of its assertions unexecuted (2026-12-02, PR 156).
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-backend.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-backend.sh"

TMP_ROOT=$(fm_test_tmproot fm-meta-var)
mkdir -p "$TMP_ROOT"

meta=$TMP_ROOT/meta-var.meta
printf 'a=1\nb=x=y\na=2\nempty=\n  a=3\nwin=s:w\r\nlast=no-newline' > "$meta"
for key in a b empty win last missing; do
  want=$(grep "^$key=" "$meta" | tail -1 | cut -d= -f2-)
  fm_meta_var v "$meta" "$key"
  [ "$v" = "$want" ] || fail "fm_meta_var $key read [$v], the pipeline read [$want]"
  got=$(fm_meta_get "$meta" "$key")
  [ "$got" = "$want" ] || fail "fm_meta_get $key read [$got], the pipeline read [$want]"
done
v=stale
fm_meta_var v "$TMP_ROOT/no-such.meta" a
[ -z "$v" ] || fail "fm_meta_var kept a stale value for an absent file"
pass "fm_meta_var / fm_meta_get: the same answers as the grep, tail, cut pipeline they replaced"
