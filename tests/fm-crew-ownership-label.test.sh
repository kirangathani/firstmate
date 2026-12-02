#!/usr/bin/env bash
# The worker's own status line says who drives it: `captain-driven` or
# `firstmate-driven`, beside the operator's own line (bin/fm-statusline.sh).
#
# The reading is the pipeline view's display rule, shared through
# bin/fm-captain-driven-lib.sh's fm_captain_driving_marker: a signed exemption
# present, or a human tmux client in the worker's window that typed inside the
# grace. The live half runs on a private tmux server with a real attached
# client, because "a human is in this window" is a tmux fact a stand-in would
# only imitate.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

STATUSLINE="$ROOT/bin/fm-statusline.sh"
TMP_ROOT=$(fm_test_tmproot fm-crew-ownership-label)
CREW_STATE="$TMP_ROOT/home/state"
WT="$TMP_ROOT/worktree"
EMPTY_CONFIG="$TMP_ROOT/no-user-config"
mkdir -p "$CREW_STATE" "$WT" "$EMPTY_CONFIG"
printf 'window=crew:fm-w1\nkind=ship\ntmux_window_pinned=1\n' >"$CREW_STATE/w1.meta"

BASE="$TMP_ROOT/base.sh"
cat >"$BASE" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf 'Opus · project · branch fm/w1\n'
SH
chmod +x "$BASE"

render() {  # [extra env assignments...]
  printf '{"session_id":"t"}' | env -u FM_STATUSLINE_BASE FM_HOME="$WT" CLAUDE_CONFIG_DIR="$EMPTY_CONFIG" \
    FM_CREW_ID=w1 FM_CREW_STATE="$CREW_STATE" "$@" "$STATUSLINE" 2>&1
}

# --- composition, without tmux ------------------------------------------------

out=$(render FM_STATUSLINE_BASE="$BASE")
[ "$out" = "Opus · project · branch fm/w1 · firstmate-driven" ] \
  || fail "the label is not on the end of the operator's line: $out"
pass "firstmate-driven sits beside the project and branch on the operator's own line"

out=$(render FM_STATUSLINE_BASE=none)
[ "$out" = firstmate-driven ] || fail "with no base line the label must stand alone, got: $out"
pass "with no base line the label stands on its own"

out=$(printf '{}' | env -u FM_CREW_ID -u FM_CREW_STATE FM_HOME="$WT" CLAUDE_CONFIG_DIR="$EMPTY_CONFIG" \
  FM_STATUSLINE_BASE="$BASE" "$STATUSLINE" 2>&1)
assert_not_contains "$out" "driven" "a pane that is no crewmate must not carry a label"
pass "a pane with no crew identity shows no label"

# A handover in an existing window: the same pane, re-rendered, follows the record.
printf '1\tsig\treason\n' >"$CREW_STATE/w1.monitor-exempt"
out=$(render FM_STATUSLINE_BASE="$BASE")
assert_contains "$out" "· captain-driven" "a captain exemption must read captain-driven"
rm -f "$CREW_STATE/w1.monitor-exempt"
out=$(render FM_STATUSLINE_BASE="$BASE")
assert_contains "$out" "· firstmate-driven" "lifting the exemption must hand the label back"
pass "the label follows a captain exemption both ways on the next render"
[ -z "$(find "$WT" -mindepth 1 -print -quit)" ] || fail "the status line wrote into the worktree"
pass "rendering writes nothing"

# --- live: a human tmux client in the worker's window -------------------------

for tool in tmux script; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not found"; exit 0; }
done
export TMUX_TMPDIR="$TMP_ROOT/tmux"
# tmux refuses to attach a client on an unset or dumb TERM ("terminal does not
# support clear"), which is what a CI runner has: every attach below would exit
# at once. Pinned for the whole suite so the view, its attach and every test
# terminal get a real one (same cause as tests/fm-worker-wake.test.sh's).
export TERM=xterm-256color
mkdir -p "$TMUX_TMPDIR"
SCRIPT_PID=
trap '[ -z "$SCRIPT_PID" ] || kill "$SCRIPT_PID" 2>/dev/null; tmux kill-server 2>/dev/null; fm_test_cleanup' EXIT
tmux -f /dev/null new-session -d -s crew -n fm-w1 -x 120 -y 30 || { echo "skip: no private tmux server"; exit 0; }
tmux set-option -g automatic-rename off
tmux new-window -d -t crew: -n elsewhere
SOCK=$(tmux display-message -p '#{socket_path}')
PANE=$(tmux list-panes -t crew:fm-w1 -F '#{pane_id}')

keys="$TMP_ROOT/client.in"
mkfifo "$keys"
script -qfc "tmux attach-session -t crew:fm-w1" "$TMP_ROOT/client.log" <"$keys" >/dev/null 2>&1 &
SCRIPT_PID=$!
exec 9>"$keys"
i=0
until [ "$(tmux list-clients | wc -l)" -ge 1 ]; do
  i=$((i + 1)); [ "$i" -lt 50 ] || fail "the test client never attached"; sleep 0.2
done

# Rendered the way the harness in that pane renders it: inside the pane's own
# tmux environment.
live() { render FM_STATUSLINE_BASE="$BASE" TMUX="$SOCK,0,0" TMUX_PANE="$PANE" "$@"; }

out=$(live FM_CAPTAIN_DRIVEN_GRACE=0)
assert_contains "$out" "· firstmate-driven" "a viewer outside the grace must not take the worker"
pass "a client parked in the window without typing leaves it firstmate-driven"

printf 'x' >&9
sleep 0.5
out=$(live)
assert_contains "$out" "· captain-driven" "a human typing in the worker's window must read captain-driven"
pass "a real keystroke in the worker's window makes it captain-driven"

tmux select-window -t crew:elsewhere
out=$(live)
assert_contains "$out" "· firstmate-driven" "leaving the window must hand the worker back at once"
pass "leaving the window hands the label back to firstmate-driven"
exec 9>&-
