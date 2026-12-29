#!/usr/bin/env bash
# Behavior tests for what the crowsnest still honours from before it was
# renamed from the fleet pipeline view (bin/fm-crowsnest-legacy-lib.sh owns the
# list): the old commands, the saved bar colours, and the viewer's schema id.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-crowsnest-legacy)
mkdir -p "$TMP_ROOT"
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }

# The captain's tmux key runs bin/fm-flow.sh by path: it is the new command.
for old in fm-flow.sh fm-flow-snapshot.sh; do
  [ -x "$ROOT/bin/$old" ] || fail "bin/$old is gone or not executable"
done
new_help=$("$ROOT/bin/fm-crowsnest.sh" --help 2>&1)
[ "$("$ROOT/bin/fm-flow.sh" --help 2>&1)" = "$new_help" ] || fail "bin/fm-flow.sh does not run the crowsnest"
"$ROOT/bin/fm-flow.sh" --nonsense >/dev/null 2>&1
expect_code 2 $? "bin/fm-flow.sh does not pass its arguments through"
pass "the old commands stay as wrappers that run the crowsnest with the same arguments"

# The saved bar colours come across once, byte for byte, and never replace a
# file under the new name.
# shellcheck source=bin/fm-crowsnest-legacy-lib.sh
. "$ROOT/bin/fm-crowsnest-legacy-lib.sh"
C="$TMP_ROOT/config"
mkdir -p "$C"
printf '{\n  "a1": "red",\n  "repo:/p/eln": "orange"\n}\n' > "$C/flow-bar-colours.json"
fm_crowsnest_migrate_colours "$C"
cmp -s "$C/flow-bar-colours.json" "$C/crowsnest-bar-colours.json" || fail "the saved colours did not come across whole"
# After that an old view still open writes the old file and a new view the new
# one: neither overwrites the other, and a second start copies nothing again.
printf '{"b1": "blue"}\n' > "$C/crowsnest-bar-colours.json"
printf '{"a1": "green"}\n' > "$C/flow-bar-colours.json"
fm_crowsnest_migrate_colours "$C"
[ "$(cat "$C/crowsnest-bar-colours.json")" = '{"b1": "blue"}' ] || fail "a later start replaced the new view's choices"
[ "$(cat "$C/flow-bar-colours.json")" = '{"a1": "green"}' ] || fail "the old view's file was touched"
[ -z "$(find "$C" -name '*.tmp')" ] || fail "the copy left a temporary file behind"
# No old file is nothing to do.
D="$TMP_ROOT/empty"; mkdir -p "$D"
fm_crowsnest_migrate_colours "$D"
[ -z "$(ls -A "$D")" ] || fail "a home with no old colours file gained a file"
pass "the saved bar colours are copied once to the new name, and an old and a new view never overwrite each other"

# Old settings count where the new name is not set; the new name wins.
# shellcheck disable=SC2016  # the inner shell expands them, not this one
got=$(env -u FM_CROWSNEST_X FM_FLOW_X=old bash -c '. "$1"; fm_crowsnest_legacy_env; printf %s "$FM_CROWSNEST_X"' _ "$ROOT/bin/fm-crowsnest-legacy-lib.sh")
[ "$got" = old ] || fail "an old setting was not taken: $got"
got=$(FM_FLOW_X=old FM_CROWSNEST_X=new bash -c '. "$1"; fm_crowsnest_legacy_env; printf %s "$FM_CROWSNEST_X"' _ "$ROOT/bin/fm-crowsnest-legacy-lib.sh")
[ "$got" = new ] || fail "an old setting overrode the new one: $got"
pass "a setting under its old FM_FLOW_ name counts, and the new FM_CROWSNEST_ name wins"

# The new viewer reads the old schema id as well, the format being the same.
for id in crowsnest-snapshot.v2 fm-flow-snapshot.v2; do
  out=$(printf '{"schema":"%s","generated_epoch":1,"agents":[]}' "$id" | node "$ROOT/bin/fm-crowsnest-tui.mjs" --cols 80 --rows 10 2>&1)
  expect_code 0 $? "the viewer refused the $id id: $out"
done
pass "the viewer reads the crowsnest schema id and the one before the rename"
