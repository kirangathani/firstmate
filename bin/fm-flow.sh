#!/usr/bin/env bash
# fm-flow.sh - the crowsnest's name before the captain's rename of 2026-12-29.
# Kept as a thin wrapper because his tmux key (prefix then f) and every view
# already open run it by path; bin/fm-crowsnest.sh is the command, and
# bin/fm-crowsnest-legacy-lib.sh owns what else the old names still mean.
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-crowsnest.sh" "$@"
