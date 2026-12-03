# Provenance of the conversation fixtures

[F] `claude-2.1.335-session.jsonl` holds lines copied byte for byte from one real Claude Code 2.1.335 session transcript, captured on 2026-12-03 in a disposable git repository under a private tmux server with no route to the fleet's.
[F] The session ran `claude --dangerously-skip-permissions --model haiku "$(cat claude-2.1.335-brief.md)"`, the launch shape `bin/fm-spawn.sh` uses, so its first record is the brief.
[F] Every word in it is synthetic: the brief, the captain's lines and firstmate's lines were written for the capture, and the "email" is invented.
[F] Kept lines: every `user` record that is not `isMeta`, every `queued_command` attachment (none occurred), the assistant record holding the `AskUserQuestion` tool use, and the first text-only assistant record. Every other record (attachments, hook output, the session's environment, API bookkeeping) is dropped, because it carries the capturing machine's own configuration.

How each input reached the window:

| Turn (in order) | Path | Recorded shape |
| --- | --- | --- |
| the brief | launch argument | plain string, `origin.kind: human` |
| "Firstmate here with a scope change..." (378 characters) | the real `bin/fm-send.sh`, against a fixture home | plain string, `origin.kind: human` |
| "Also keep the TypeError..." | `tmux send-keys -l`, as the captain typing | plain string, `origin.kind: human` |
| "Okay so I have thought about this again..." | `tmux paste-buffer -p`, as a dictation paste | plain string, `origin.kind: human` |
| "For context only, here is the email: ..." | typed text around a bracketed paste of a multi-line email | the email inside `<pasted_content id="...">` |
| "[firstmate worker-wake] ..." | `tmux send-keys -l`, the way `bin/fm-worker-wake.sh` types it | plain string, `origin.kind: human` |
| "Firstmate: also add a one-line docstring." and "Firstmate: before changing anything else..." | the real `bin/fm-send.sh` | plain string, `origin.kind: human` |
| "Floats too" | the captain picking an option in the agent's `AskUserQuestion` prompt | a `tool_result` with `toolUseResult.answers` |
| "Firstmate relaying a captain decision that supersedes..." (858 characters, one line) | the real `bin/fm-send.sh` | wrapped whole in `<pasted_content id="...">`, so its raw text does not match the send ledger |
| "Right, one more correction from me..." (two long lines) | `tmux paste-buffer -p`, as a dictation paste | plain string, `origin.kind: human` |

[F] `claude-2.1.335-session.sends` is the ledger `bin/fm-send.sh` wrote for the four firstmate lines, unchanged.
[F] Across the 120 most recent crewmate transcripts on the capturing machine, all 12 single-line human records that Claude Code wrapped whole in `<pasted_content>` were 808 characters or longer.
[O] The exact length or line count at which Claude Code wraps typed or pasted input is not documented; the two-line dictation above was not wrapped while the seven-line email was.
