#!/usr/bin/env bash
# fm-flow-snapshot.sh - the crowsnest collector's name before the captain's
# rename of 2026-12-29. A view opened before the rename refreshes through this
# path and only reads the old schema id, so it is asked for here;
# bin/fm-crowsnest-snapshot.sh is the command, and
# bin/fm-crowsnest-legacy-lib.sh owns what else the old names still mean.
FM_CROWSNEST_LEGACY_SCHEMA=1 exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-crowsnest-snapshot.sh" "$@"
