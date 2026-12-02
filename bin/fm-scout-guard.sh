#!/usr/bin/env bash
# PreToolUse transport for the scout write guard.
#
# bin/fm-spawn.sh installs this in every SCOUT worker's harness hooks with the
# task's own meta path and firstmate home baked in. While that meta says
# kind=scout, a tool call that would leave durable work outside the scout's lab
# is refused before it runs; once bin/fm-promote.sh flips the meta to ship, the
# fast path below returns at once and the same call goes through. The decision
# is owned by bin/fm-scout-guard-policy.mjs; this wrapper only checks the kind,
# hands over the payload, and renders the established harness responses. It
# never executes, sources, evaluates, or expands the command.
# See docs/scout-guard.md for the contract, the boundary, and per-harness
# coverage.
#
# Usage:
#   <PreToolUse JSON on stdin> | fm-scout-guard.sh --meta <state/id.meta> --home <FM_HOME> [--claude]
#   fm-scout-guard.sh --meta <m> --home <h> --tool <name> [--command <cmd>] [--path <p>]... [--cwd <dir>]
#
# Every harness adapter uses stdin mode (OpenCode and Pi send a Claude-shaped
# {tool_name, tool_input, cwd} object); CLI mode serves tests and manual checks.
#
# Exit/output contract:
#   ALLOW - exit 0 and no output; also whenever the meta is not kind=scout.
#   DENY - exit 2, the refusal text alone on stderr, and a Grok-shaped deny
#          object on stdout unless --claude was supplied.
#   FAIL OPEN - a missing meta, missing Node or policy owner, or an invalid
#               policy response: exit 0 with no output, like every sibling
#               seatbelt; the gap is recorded in docs/scout-guard.md.
set -u

META=""
CLAUDE_MODE=0
POLICY_ARGS=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --meta)
      [ "$#" -gt 1 ] || exit 0
      META=$2
      POLICY_ARGS+=("$1" "$2")
      shift 2
      ;;
    --home|--tool|--command|--path|--cwd)
      [ "$#" -gt 1 ] || exit 0
      POLICY_ARGS+=("$1" "$2")
      shift 2
      ;;
    --claude)
      CLAUDE_MODE=1
      shift
      ;;
    -h|--help)
      sed -n '2,29p' "$0"
      exit 0
      ;;
    *)
      exit 0
      ;;
  esac
done

[ -n "$META" ] && [ -f "$META" ] || exit 0
grep -qx 'kind=scout' "$META" 2>/dev/null || exit 0

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
POLICY="$SCRIPT_DIR/fm-scout-guard-policy.mjs"
command -v node >/dev/null 2>&1 || exit 0
[ -f "$POLICY" ] || exit 0

POLICY_OUTPUT=$(node "$POLICY" "${POLICY_ARGS[@]}" 2>/dev/null) || exit 0
TAB=$(printf '\t')
DECISION=${POLICY_OUTPUT%%"$TAB"*}
[ "$DECISION" = "deny" ] || exit 0
REASON=${POLICY_OUTPUT#*"$TAB"}
REASON=${REASON#*"$TAB"}
[ -n "$REASON" ] || exit 0

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' '
}

ESCAPED=$(json_escape "$REASON")
# The captain's wording alone, as plain text: exit 2 makes Claude, Codex,
# OpenCode and Pi show stderr as the refusal, and he ruled that this message is
# all the worker sees.
printf '%s\n' "$REASON" >&2
[ "$CLAUDE_MODE" -eq 1 ] || printf '{"decision":"deny","reason":"%s"}\n' "$ESCAPED"
exit 2
