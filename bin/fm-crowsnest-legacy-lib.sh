# shellcheck shell=bash
# fm-crowsnest-legacy-lib.sh - the one owner of what the crowsnest still honours
# from before it was renamed from the fleet pipeline view (the captain's order of
# 2026-12-29), so nothing that already works stops working on the day:
#
#   - Settings. Every FM_FLOW_<NAME> a home or a shell still sets is taken as
#     FM_CROWSNEST_<NAME> when the new name is not set itself; the new name wins.
#   - The old commands. bin/fm-flow.sh and bin/fm-flow-snapshot.sh stay as thin
#     wrappers, because the captain's tmux key and every view already open run
#     them by path.
#   - The snapshot schema. A view opened before the rename only understands
#     `fm-flow-snapshot.v2`, and refreshes through bin/fm-flow-snapshot.sh, so
#     that path asks for the old id (FM_CROWSNEST_LEGACY_SCHEMA=1); the new
#     viewer reads both ids, the format being the same.
#   - The bar colours. config/flow-bar-colours.json is copied once to
#     config/crowsnest-bar-colours.json on the first start that finds the new
#     file absent; after that each file belongs to the views that write it, so
#     an old view still open and a new one never overwrite each other.
#   - The viewer record. bin/fm-crewmate-teardown.sh reads
#     `@fm_flow_return_*` when no `@fm_crowsnest_return_*` exists.

# Export FM_CROWSNEST_<X> from FM_FLOW_<X> wherever only the old one is set.
fm_crowsnest_legacy_env() {
  local v n
  for v in $(compgen -v FM_FLOW_); do
    n="FM_CROWSNEST_${v#FM_FLOW_}"
    [ -n "${!n+x}" ] || export "$n=${!v}"
  done
}

# Copy the old bar colours file to the new name once, never replacing a new
# file that exists: copied to a temporary name and linked into place only while
# the new name is still absent, so a half copy is never read as the choices and
# two views starting together cannot both write it.
fm_crowsnest_migrate_colours() {  # <config-dir>
  local old="$1/flow-bar-colours.json" new="$1/crowsnest-bar-colours.json" tmp
  [ -f "$old" ] && [ ! -e "$new" ] || return 0
  tmp="$new.$$.tmp"
  if cp -p "$old" "$tmp" 2>/dev/null; then
    ln "$tmp" "$new" 2>/dev/null || true
  fi
  unlink "$tmp" 2>/dev/null || true
}
