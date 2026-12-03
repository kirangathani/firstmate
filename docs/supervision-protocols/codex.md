Mode: Codex wake relay.

When this session owns supervision and away mode is not active:
1. Drain first with `bin/fm-wake-drain.sh`.
2. First cycle: run `bin/fm-codex-relay.sh ensure` once as an ordinary command; it starts one background watcher for this home, returns at once, and prints one line.
   The turn-end hook re-runs the same ensure at every turn end with this session's own id, so the relay never depends on remembering it.
3. Supervision then needs nothing from this session: end the turn when the work is done.
   Each actionable wake reaches this session as a queued message starting with `[firstmate wake relay]`, which starts a turn even when the session is idle.
4. A `[firstmate wake relay]` message is an automated wake, not the captain: drain queued wakes, handle what the drain shows, then end the turn.
   Do not start a watcher, a checkpoint, or another relay; the relay is already watching again.
5. Session lock: if ensure prints `relay: read-only - another firstmate session holds this home's session lock`, it declined and exited 3.
   That is correct, not a failure: stay read-only, tell the captain another session controls this fleet, and do not start supervision.
   `relay: unavailable - no live session holds this home's session lock` means run `bin/fm-session-start.sh` to claim it, then ensure again.
6. Never use shell `&`, Codex background terminals, or a yielded command for watcher supervision, and do not run `bin/fm-watch-arm.sh`.
   If it is ever shelled anyway, a backgrounded, piped, or bundled arm anti-pattern is denied automatically by the PreToolUse seatbelt (`bin/fm-arm-pretool-check.sh`) registered in `.codex/hooks.json`.
7. Fallback only when ensure reports that `codex queue` is not available: run one foreground watcher checkpoint with `bin/fm-watch-checkpoint.sh --seconds "${FM_CODEX_WATCH_CHECKPOINT:-180}"`, wait for it to return, handle any wake it prints, and repeat; a checkpoint still running when a turn ends wakes nobody.
   Source `__FM_X_MODE_ENV__` before that checkpoint when X mode is active; the relay sources it itself.

An idle Codex session is woken only by a message, never by a background process finishing.
`bin/fm-codex-relay.sh` is the single owner of the relay's lifecycle, its message, and its single-supervisor rules.
