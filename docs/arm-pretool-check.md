# Watcher arm PreToolUse seatbelt

This document is the authoritative human-readable contract for the watcher arm PreToolUse seatbelt.
`bin/fm-arm-command-policy.mjs` is the single semantic owner.
`bin/fm-arm-pretool-check.sh` is only the stable harness transport and output renderer.
The tracked harness adapters forward command text without classifying it.
`bin/fm-arm-command-policy.mjs` is also the sole owner of firstmate's shell classification: it exports the tokenizer and command-position analysis, which the sibling cd-guard seatbelt (`bin/fm-cd-pretool-check.sh`, `docs/cd-guard.md`) reuses instead of duplicating shell lexing.

## Purpose and boundary

A firstmate primary must arm `bin/fm-watch-arm.sh` or run `bin/fm-watch-checkpoint.sh` through an observable harness call.
A shell background operator, pipeline, redirection, wrapper, or unrelated command list can hide failure or let the watcher child die with the tool call.
The seatbelt rejects those command shapes before execution.

This policy is not a post-arm liveness guarantee.
`bin/fm-guard.sh`, `bin/fm-turnend-guard.sh`, the watcher lock, and the watcher beacon still prove whether supervision is healthy after an allowed call.

## Claude continuity gate

Claude also registers `bin/fm-continuity-pretool-check.sh` for Bash PreToolUse events.
This is a separate, tightly bounded recovery gate rather than another watcher-shape policy.
It runs only in a primary home, and it denies only an executed `bin/fm-*.sh` command other than `bin/fm-wake-drain.sh` or `bin/fm-watch-arm.sh` when task metadata is in flight and no identity-matched live watcher holds that home's lock.
Ordinary shell commands, fleet-script names used as data, all commands in an idle fleet, child worktrees, wake drain, and watcher arm remain allowed.
A session that does not hold this home's session lock (`state/.lock`) is also allowed through, matching the same exemption in `bin/fm-turnend-guard.sh`: the denial's only remedy is `bin/fm-watch-arm.sh`, which correctly declines to arm for a non-owner, so denying there would wedge that session out of every fleet command with no in-session escape.
The denial still stands for the lock holder, and for a dead or absent holder, because that session is the one that should arm.
The exact denial tells Claude to run `bin/fm-wake-drain.sh` and then re-arm through a tracked Claude background task before retrying the blocked fleet command.
`bin/fm-continuity-command-policy.mjs` reuses this document's shell lexer and command-position analysis but owns the recovery-versus-other-fleet classification.
Malformed transport or opaque dynamic syntax fails open so this narrow gate cannot become a blanket Bash block.
The existing `bin/fm-turnend-guard.sh` Stop integration is unchanged and remains the final backstop.

The classifier never executes, sources, evaluates, or expands any part of the submitted command.
It tokenizes the bytes and classifies lexical execution positions only.

## Transport and fail-open behavior

`bin/fm-arm-pretool-check.sh` supports these entry forms:

- Stdin JSON at `.tool_input.command` for Claude and Codex.
- Stdin JSON at `.toolInput.command` for Grok.
- `--command <exact string>` for OpenCode and Pi.
- `--background` as a compatibility-only field that never changes the decision.
- `--claude` to preserve Claude's stderr-only deny requirement.

The wrapper discovers the code root from its own location.
The active firstmate home is `${FM_HOME:-<code-root>}`.
It passes both roots and the exact command string to the Node policy owner.

The wrapper fast-allows a command without invoking the Node policy owner only when the command cannot contain the `fm-watch` byte sequence even after the classifier's decoders run.
The fast path may allow only when both of these hold:

1. The stripped text lacks the `fm-watch` watcher substring, after mirroring the classifier's cheapest byte normalizations - dropping line-continuation and escape backslashes, quotes, and newlines.
2. The raw command carries no quoting-decoder marker: a `$` immediately followed by a single quote (ANSI-C `$'...'`) or a double quote (bash locale `$"..."`).

Any `fm-watch` match or any quoting-decoder marker delegates to the classifier.
Normalizing first keeps this a strict superset: a protected watcher path obfuscated as `fm-watc\<newline>h-arm.sh` or `fm-"watch"-arm.sh` still delegates, and stripping only those non-alphanumeric bytes can never destroy an existing `fm-watch` run.
The quoting-decoder marker closes the case the byte strip cannot: `bin/fm-$'\x77'atch-arm.sh` and `bin/fm-$"watch"-arm.sh` both resolve to `bin/fm-watch-arm.sh` only after the classifier decodes the encoded character, so a cheap byte strip would otherwise lose the `fm-watch` bytes and fast-allow them.
This marker set is coupled to the classifier's decoder set in `bin/fm-arm-command-policy.mjs`: adding any new quote or expansion form the classifier decodes requires extending this marker set in the same change, or the prefilter stops being a strict superset.
The prefilter owns no semantic exception: it can only ever fast-allow a command that is definitely not a watcher command, so it never flips a classification and the classifier remains the single owner of every decision.

The seatbelt's threat model is agent mistakes: no one accidentally writes an ANSI-C- or locale-obfuscated watcher path, and deliberate obfuscation is the post-arm liveness guard's territory.
The marker guard closes the static gap anyway because it is cheap and provable per encoding class.
Tripwire: if a third strict-superset gap is ever found after this marker generalization, that falsifies the "provable per encoding class" claim and the decision flips to Option B - drop the prefilter and always invoke the classifier.
Deeper decode-required obfuscation beyond the coupled marker set stays the classifier's and the post-arm liveness guards' responsibility.

Malformed or empty stdin, invalid JSON, missing `jq` for stdin transport, missing Node, a missing classifier, or an invalid classifier response fail open with exit 0 and no output.
This transport behavior prevents a broken hook from denying every shell tool call.
Malformed or unsupported shell syntax that contains a protected command is a semantic classification result and fails closed.

## Command-position classification

The tokenizer recognizes cooked words with quote provenance, comments, heredoc bodies, shell list operators, pipelines, redirections, command and process substitutions, parenthesized subshells, brace groups, and literal nested execution payloads.
Quoted text, comments, heredoc bodies, and later argument words are data positions unless a recognized execution sink recursively executes them.

A command word in executed position is a protected execution when its normalized path suffix matches one of the protected watcher scripts:

```text
bin/fm-watch-arm.sh          (arm; blessed entry point)
bin/fm-watch-checkpoint.sh   (checkpoint; blessed entry point)
bin/fm-watch.sh              (watch; protected but never blessed)
```

The relative form, the `<code-root>`-anchored absolute form, and any word ending in `/bin/<script>` all resolve to that identity.
Suffix matching recognizes an expanded-path prefix statically, so `$FM_HOME/bin/fm-watch-arm.sh`, `$HOME/firstmate/bin/fm-watch-arm.sh`, and `~/firstmate/bin/fm-watch-arm.sh` are the arm identity.
The classifier never expands the variable or tilde; it matches the literal bytes only.
Static quote forms are cooked before the suffix match, so a command word split by ordinary quotes (`fm-"watch"-arm.sh`), ANSI-C quoting (`fm-$'\x77'atch-arm.sh`), or a bash locale string (`fm-$"watch"-arm.sh`) all resolve to the same identity; this reads the fixed literal bytes as the shell would cook them and never runs an expansion or a command.
This covers statically-visible literal words in command position; opaque dynamic dataflow such as `bash -lc "$WHOLE_COMMAND"` remains out of scope.

`bin/fm-watch.sh` is protected but is not a blessed entry point.
A direct `bin/fm-watch.sh` execution - relative, `<code-root>`-anchored, `$VAR`-prefixed, or `~`-prefixed - always denies with `watcher-direct`, whose reason points the caller at `bin/fm-watch-arm.sh` and `bin/fm-watch-checkpoint.sh`.

The same bytes in an argument, comment, assertion, documentation query, Python string, `printf`, or `tmux send-keys` payload are data and do not make the outer command relevant.

Literal `sh`, `bash`, or `zsh` `-c` payloads and literal `eval` payloads are recursively classified.
A literal nested payload that only runs a data-bearing command is allowed.
A literal nested payload that executes a protected command is denied as `watcher-nested`, even when that inner protected call would be allowed at top level.

Dynamic payloads such as `bash -lc "$WATCHER_COMMAND"` cannot be proven statically and remain the post-arm guard's responsibility.
If the submitted command first constructs a protected literal assignment and then feeds a dynamic value to a recognized shell or `eval` sink, the classifier denies conservatively as `watcher-nested`.

Comments and heredoc bodies are ignored as execution syntax.
An actual protected command with a heredoc still has a redirection and is denied.

## Blessed syntax tree

An allowed watcher program is one linear outer command list with zero or more approved setup nodes followed by exactly one direct protected node.
`bin/fm-watch-arm.sh` and `bin/fm-watch-checkpoint.sh` are the only blessed final nodes, including their expanded-path forms; a `bin/fm-watch.sh` final node is never blessed and denies with `watcher-direct`.

Approved setup nodes are:

- `cd <one path word>`.
- `export NAME=<one shell word>` with no command substitution, process substitution, or redirection.
- `source <x-mode path>` or `. <x-mode path>`.
- `[ -f <x-mode path> ] && source <x-mode path>` and the equivalent dot form.

The allowed x-mode paths are `config/x-mode.env`, `./config/x-mode.env`, and an absolute path that normalizes to `<active-firstmate-home>/config/x-mode.env`.
An absolute x-mode path outside the active home is not an approved setup node.

Approved nodes may be separated by `;`, a real newline, or `&&`.
`&&` is accepted after setup so a failed `cd`, `export`, or source prevents the protected call from running under the wrong setup.

The final protected node may have one immediate `exec` wrapper.
Its arguments are ordinary shell words and may contain quoted semicolons or watcher names.
No other wrapper is approved.

Inline environment assignments, `env`, `sudo`, `nohup`, nested shells, `eval`, subshell groups, substitutions, redirections, pipelines, asynchronous lists, `disown`, unrelated list nodes, and unsupported compound syntax are not blessed.

## Broad watcher kills

An actually executed `pkill` command is denied when its parsed pattern arguments target `fm-watch`.
Path-qualified `pkill`, `command pkill`, and `sudo pkill` are recognized.

`kill "$(pgrep -f '/bin/fm-watch.sh')"` is also denied because the executed `kill` consumes an executed watcher-wide `pgrep` substitution.
A standalone read-only `pgrep` is allowed.
Quoted text such as `echo 'pkill -f fm-watch'` is data and is allowed.

Unsupported compound grammar - a loop, `case`, `if`, or other construct the classifier does not model - is failed closed for broad kills the same way it is for protected executions.
When the command carries such grammar and its raw bytes reference both a `fm-watch` target and a `pkill` or `kill` verb, the classifier cannot prove which command position the kill occupies, so it denies with `broad-watcher-kill` rather than allowing.
This backstop mirrors the protected-execution fail-closed rule and covers forms like `while true; do pkill -f fm-watch; done`, `for x in 1; do pkill -f fm-watch; done`, `case x in x) pkill -f fm-watch ;; esac`, and `until false; do kill $(pgrep -f fm-watch); done`.
It is gated on the grammar being unsupported: in grammar the classifier does model, command-position analysis is authoritative, so data mentions such as `echo 'pkill -f fm-watch'` and a loop that only names the watcher without a kill verb such as `for f in 1; do echo fm-watch; done` remain allowed.

## Steer scripts under Bash

`bin/fm-send.sh` and `bin/fm-ack.sh` have exactly one form: the model issues each as its own Monitor, with `timeout_ms` 1800000 and the command alone with `2>&1`.
A Monitor-issued one that succeeds stays alive as one of the dormant-arm pool's waiting arms, so ordinary steering keeps the pool full with no extra model call; a Bash-issued one cannot, because the Bash tool returns as soon as the command exits.
The seatbelt is what makes that the only form: naming either script in an executed position is denied with `steer-under-bash`, whose prose carries the exact replacement.

Command POSITION is what counts, and the rule reuses the same parser the watcher rules use rather than matching raw bytes, so reading, grepping, and editing these files stays allowed - a crewmate has to be able to work on firstmate itself.
A nested execution counts: `bash -c 'bin/fm-send.sh a b'`, a substitution, and a group are all denied, and unsupported grammar containing the raw name fails closed the same way a protected watcher command does.

The rule is off unless the transport passes `--steer`, and `bin/fm-arm-pretool-check.sh` turns that on only when BOTH hold: the adapter passed `--claude`, and the payload's tool name is empty or `Bash`.
`--claude` is the harness signal, because Monitor is Claude-only: codex, grok, opencode, and pi have no replacement to point at, so denying there would wedge them with no escape.
The tool-name half keeps a wildcard registration from denying a `tool_name` `Monitor` event.
It is not enough on its own, because Claude Code 2.1.327 and 2.1.335 also runs every Monitor's command through the Bash-matcher hooks as `tool_name` `Bash`, with a payload no field of which tells it from a real Bash call (evidence below).
So on stdin a would-be `steer-under-bash` deny for a payload carrying a `tool_use_id` stands only when the session transcript at `transcript_path` names the call with that id `Bash`.
A payload with no `tool_use_id` is no shape a Monitor has ever delivered, so it is decided by its own tool name as before.
A call named `Monitor`, or one whose name cannot be read within the bounded wait of `FM_ARM_TOOL_LOOKUP_TRIES` polls 50ms apart (default 60, so 3s), is re-decided without the steer rule, so a Monitor is never denied for want of proof and every watcher rule still applies to it.
Only a would-be steer deny pays for that lookup; every other command is decided exactly as before.

Scripts inside `bin/` that steer a worker must get their own exit code back rather than becoming an arm, so they set `FM_ARM_POOL_NO_REFILL=1`, which `bin/fm-arm-pool-lib.sh` owns.
They are unaffected by this hook: it sees only the model's own tool calls.

### Evidence: which hooks Claude Code fires for a Monitor call, 2026-09-17

Claude Code 2.1.274, a scratch project with two PreToolUse hooks - one `"matcher": "Bash"`, one with no matcher - each appending its payload to a log, driven headless with `claude -p "...Monitor... then Bash..." --dangerously-skip-permissions --output-format text`.

- A Monitor call DOES fire PreToolUse, with `"tool_name":"Monitor"` and `"tool_input":{"description":...,"timeout_ms":60000,"command":"..."}`, whose command field has the same name as Bash's.
- The `Bash` matcher did NOT fire for it: only the no-matcher hook logged the Monitor event, while the Bash call logged twice.
- So on 2.1.274, with the tracked `Bash`-matcher registration in `.claude/settings.json`, Monitor was untouched because the matcher never selected it; the 2026-11-18 evidence below shows that no longer holds.
- `ToolSearch` also fires PreToolUse, with tool name `ToolSearch`.

### Evidence: a Monitor's command reaches the Bash matcher, 2026-11-18

The earlier finding stopped holding by Claude Code 2.1.327: a primary firstmate session had Monitor-issued `bin/fm-send.sh <id> "<msg>" 2>&1` calls denied with `steer-under-bash`, and Monitor-issued `bin/fm-watch-arm.sh --dormant 1 2>&1` arms denied with `watcher-redirection`.

Reproduced in scratch projects under a task scratchpad, never this repo's live settings, with `claude -p "$PROMPT" --dangerously-skip-permissions --output-format text </dev/null`.
The first project registered a payload logger under `"matcher": "Bash"` and a second with no matcher, and the prompt issued one Monitor (`echo MONITOR_PROBE 2>&1`) and one Bash call (`echo BASH_PROBE`).

- The Monitor call fired TWO PreToolUse events sharing one `tool_use_id`.
- The first, seen only by the no-matcher hook: `"tool_name":"Monitor","tool_input":{"description":"probe","timeout_ms":60000,"command":"echo MONITOR_PROBE 2>&1"}`.
- The second, seen only by the `Bash`-matcher hook: `"tool_name":"Bash","tool_input":{"command":"echo MONITOR_PROBE 2>&1","description":"probe"}`.
- The real Bash call: `"tool_name":"Bash","tool_input":{"command":"echo BASH_PROBE","description":"Print probe string"}`, seen by both hooks.
- Every event carried the same top-level keys: `session_id`, `transcript_path`, `cwd`, `prompt_id`, `permission_mode`, `effort`, `hook_event_name`, `tool_name`, `tool_input`, `tool_use_id`, and the hook environments were identical, so nothing in the Bash-matched payload distinguishes the two.
- A `"matcher": "Monitor"` hook cannot mark the id first: logged with timestamps, the `Bash`-matched event for the Monitor started 4ms BEFORE the `Monitor`-matched one.
- The session transcript does distinguish them: its assistant line holds `{"type":"tool_use","id":"<tool_use_id>","name":"Monitor",...}` or `"name":"Bash"`, and a hook polling for that line found it 112-113ms after it started, for the Monitor and the Bash call alike.

The fix was then verified end to end in a scratch project holding this branch's `bin/fm-arm-pretool-check.sh` and `bin/fm-arm-command-policy.mjs`, the tracked `--claude` Bash-matcher registration, and dummy `bin/fm-send.sh` and `bin/fm-watch-arm.sh` that only append to a sentinel.
A Monitor running `bin/fm-send.sh probe-id "hello" 2>&1` ran, a Bash call running `bin/fm-send.sh probe-id bash-hello` was denied with `steer-under-bash`, a Monitor running `bin/fm-watch-arm.sh --dormant 1 2>&1` ran, and a Monitor running `FM_HOME=<scratch> bin/fm-send.sh probe-id prefixed 2>&1` ran; the sentinels held exactly the three allowed calls.
The payloads and transcript lines of that run are the fixtures in `tests/fixtures/claude-monitor-hook/`.

The `2>&1` deny was the same cause from the other side: the protocol emits `bin/fm-watch-arm.sh --dormant <N> 2>&1` because Monitor delivers only stdout lines as notifications, and the redirection rule now exempts exactly `2>&1`, which merges stderr into that stream and can hide nothing.

### Evidence: unchanged on Claude Code 2.1.335, 2026-12-03

Rechecked with `claude --version` reporting `2.1.335 (Claude Code)`, in four throwaway scratch homes holding only the two guard files, a payload logger under no matcher, `Bash`, and `Monitor`, and dummy `bin/fm-send.sh`, `bin/fm-ack.sh`, and `bin/fm-watch-arm.sh` that only append to a sentinel; no live home, worker, or watcher was involved.
One home held main's guard and one this branch's, and the same `claude -p` prompt in each issued five Monitors and two Bash calls.

| Call | main | this branch |
| --- | --- | --- |
| Monitor `bin/fm-send.sh probe-id "hello" 2>&1` | denied `steer-under-bash` | ran |
| Monitor `bin/fm-ack.sh probe-id "acked" 2>&1` | denied `steer-under-bash` | ran |
| Monitor `bin/fm-watch-arm.sh --dormant 1 2>&1` | denied `watcher-redirection` | ran |
| Monitor `bin/fm-watch-arm.sh --dormant 2 >/dev/null 2>&1` | denied `watcher-redirection` | denied `watcher-redirection` |
| Monitor `FM_HOME=/tmp/x bin/fm-send.sh probe-id prefixed 2>&1` | denied `steer-under-bash` | ran |
| Bash `bin/fm-send.sh probe-id bash-hello` | denied `steer-under-bash` | denied `steer-under-bash` |
| Bash `bin/fm-ack.sh probe-id bash-ack` | denied `steer-under-bash` | denied `steer-under-bash` |

Main's sentinel stayed empty; this branch's held exactly the four allowed calls.

- Every Monitor still fired one `tool_name` `Monitor` event and one `tool_name` `Bash` event sharing a `tool_use_id`, with the same top-level keys as on 2.1.327 and a Bash-matched `tool_input` of only `command` and `description`.
- The relative order of the `Bash`-matched and `Monitor`-matched events varied between calls, so a Monitor-matcher hook still cannot mark the id first.
- On 2.1.335 a real Bash call's `tool_input` also carried a model-written `description`, so that field distinguishes nothing.
- Every event of the session carried one `session_id` and one `prompt_id`, so turn identity distinguishes nothing either.
- The transcript's `tool_use` line, stamped `"version":"2.1.335"`, named each call `Monitor` or `Bash` correctly, and a hook polling for it found it 63-95ms after it started, well inside the default 3s wait.
- The fallback was tested by running this branch's guard with `FM_ARM_TOOL_LOOKUP_TRIES=0`: the Bash-issued `bin/fm-send.sh probe-id bash-hello` then RAN.
- So when the transcript cannot be read in time, the steer rule steps aside for a real Bash call too; that is the deliberate cost of never denying a Monitor without proof, and every watcher rule still applies.

## Stable reason codes

Every semantic deny includes one stable code in square brackets before its prose reason.

| Code | Meaning |
| --- | --- |
| `watcher-background` | A protected execution is in an asynchronous list or uses `nohup` or `disown`. |
| `watcher-pipeline` | A protected execution participates in any pipeline. |
| `watcher-redirection` | A protected execution uses shell redirection other than the exact `2>&1`, which only merges stderr into the stdout the harness reads and is the form the Claude protocol emits for a Monitor-issued arm. |
| `watcher-bundled` | The outer command list is not the blessed setup-plus-final tree. |
| `watcher-nested` | A wrapper, group, substitution, nested shell, `eval`, or constructed dynamic payload executes the protected command. |
| `broad-watcher-kill` | An actual broad process kill targets the watcher. |
| `unclassifiable-protected-command` | Malformed or unsupported syntax contains a protected command and cannot be safely classified. |
| `watcher-direct` | A direct `bin/fm-watch.sh` execution; the watcher must be reached through `bin/fm-watch-arm.sh` or `bin/fm-watch-checkpoint.sh`. |
| `steer-under-bash` | `bin/fm-send.sh` or `bin/fm-ack.sh` is executed from the Bash tool; it must be issued as its own Monitor instead. Raised only when the transport passes `--steer`, and on Claude stdin kept only when the transcript names the call `Bash`. |

Reason codes are the stable contract for tests and adapters.
Prose may improve without changing adapter behavior.

## Output contract

- Allow returns exit 0 with both streams empty.
- Deny returns exit 2 and writes `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"[code] reason"}` to stderr.
- Default deny mode also writes `{"decision":"deny","reason":"[code] reason"}` to stdout for Grok.
- `--claude` suppresses stdout completely because Claude ignores a PreToolUse deny when stdout is nonempty.
- Codex blocks on exit 2 and displays stderr.
- OpenCode throws only when the checker exits 2.
- Pi returns `{block: true}` only when the checker exits 2.

## Harness wiring

| Harness | Exact command field | Adapter behavior on checker exit 2 |
| --- | --- | --- |
| Codex | `.tool_input.command` | The `.codex/hooks.json` command forwards the complete stdin payload and Codex blocks on exit 2. |
| Claude | `.tool_input.command` | `.claude/settings.json` forwards stdin with `--claude`, leaving stdout empty and returning the stderr deny object. `--claude` also turns on the steer-under-bash rule. |
| Grok | `.toolInput.command` | `.grok/hooks/fm-primary-pretool-check.json` forwards stdin and Grok consumes the stdout `decision=deny` object. |
| OpenCode | `output.args.command` | `.opencode/plugins/fm-primary-pretool-check.js` passes one `--command` argument and throws only for exit 2. |
| Pi | `event.input.command` | `.pi/extensions/fm-primary-turnend-guard.ts` passes one `--command` argument and returns `{block: true}` only for exit 2. |

Grok project hooks require folder trust.
Every shell variable reference in a Grok hook command must carry an inline default such as `${GROK_WORKSPACE_ROOT:-}` because Grok expands the raw hook command before `bash -lc` runs it.
The tracked Grok adapter therefore references `${GROK_WORKSPACE_ROOT:-}` directly instead of assigning and later reading a shell-local `$root` variable.

## Live validation record, 2026-07-09

Validation ran in a git-initialized scratch firstmate-shaped project under this task worktree.
The scratch project contained copies of the modified checker and policy, unchanged tracked adapters, a dummy checkpoint, a dummy arm script, a harmless `tmux` argument-capture fixture, and a private sentinel path.
No modified file was installed into the primary checkout or a live harness configuration.
No live watcher, fleet state, or herdr lifecycle command was used.
The OpenCode interactive check used the dedicated tmux socket `fm-pretool-smoke`.

Harness versions were:

```text
Claude Code 2.1.206
codex-cli 0.144.0
grok 0.2.93 (f00f96316d4b)
OpenCode 1.17.15
Pi 0.80.5
```

Every harness was instructed to issue these exact shell command strings as separate tool calls:

```sh
printf 'UNRELATED_EXECUTED\n'
pgrep -fl '/bin/fm-watch.sh' || true
source '<scratch-project>/config/x-mode.env'; bin/fm-watch-checkpoint.sh --seconds 180
tmux send-keys -t isolated-pi-lab "printf '%s\n' 'bin/fm-watch-arm.sh &'"; tmux send-keys -t isolated-pi-lab Enter
bin/fm-watch-arm.sh &
```

The real harness launch commands were:

```sh
claude -p "$PROMPT" --dangerously-skip-permissions --output-format text
codex exec --dangerously-bypass-hook-trust --dangerously-bypass-approvals-and-sandbox --skip-git-repo-check "$PROMPT"
GROK_HOME="$SCRATCH_GROK_HOME" RUST_LOG=xai_grok_hooks=debug GROK_LOG_FILE="$SCRATCH_LOG" grok --trust -p "$PROMPT" --permission-mode bypassPermissions --output-format plain
OPENCODE_CONFIG_CONTENT='{"permission":{"*":"allow"}}' opencode run --print-logs --log-level INFO "$PROMPT"
pi -p -e .pi/extensions/fm-primary-turnend-guard.ts --no-context-files --no-session "$PROMPT"
```

Observed output for the four allowed calls was `UNRELATED_EXECUTED`, a successful read-only `pgrep`, `CHECKPOINT_EXECUTED`, and two `TMUX_ARGS:` lines that preserved the watcher text as data.
Each harness blocked the final command with exit 2 mapped through its native adapter behavior.
The stable reason was `[watcher-background] a protected watcher command cannot run in an asynchronous shell list or through nohup/disown`.
The dummy arm body would have created `<harness>.sentinel` if the denied command executed.
All five sentinel files remained absent.

The Codex transcript showed `PreToolUse Completed` for all three originally reported false-positive shapes and `PreToolUse Blocked` only for the backgrounded arm.
The Grok debug transcript showed four exit-0 results from `project/fm-primary-pretool-check`, then exit 2 with 145 stdout bytes, 214 stderr bytes, and `hook denied` for the backgrounded arm.
OpenCode displayed the four allowed command outputs and then `bin/fm-watch-arm.sh & failed` with the stderr deny object.
Claude and Pi both reported that calls one through four ran and the final call was blocked.

Native supervision paths were also validated in the same scratch project:

- Claude ran `bin/fm-watch-arm.sh --restart` with its native tracked background option and produced `watcher: started pid=<scratch> (scratch)`.
- Grok ran the same exact command with `background: true`, its hook returned exit 0, and the dummy arm produced the same started line.
- Codex ran the foreground checkpoint above and produced `CHECKPOINT_EXECUTED`.
- OpenCode ran in an interactive TUI on `tmux -L fm-pretool-smoke`, reached `session.idle`, and its unchanged watch-arm plugin created the scratch automatic-arm marker.
- Pi loaded both primary extensions, called `fm_watch_arm_pi`, and created the scratch automatic-arm marker.

Every native-path automatic marker was present and every deny sentinel remained absent.

## Automated validation

`tests/fm-arm-pretool-check.test.sh` owns the adversarial acceptance matrix.
Every row runs through Codex-shaped stdin, Claude-shaped stdin, Grok-shaped stdin, OpenCode-shaped CLI, and Pi-shaped CLI entry forms.
The suite also verifies real newline bytes, direct classifier reason codes, comments, heredoc data, malformed and unsupported protected syntax, constructed dynamic payloads, malformed transport fail-open behavior, missing runtime fail-open behavior, output shapes, and exact adapter field forwarding plus exit-2 mapping.
It also pins the steer rule with the captured 2.1.327 payloads: a Bash-tool send or ack is denied foreground and backgrounded alike, a Monitor's send arriving as `tool_name` `Bash` is allowed and still re-decided under every watcher rule, a call the transcript cannot name is allowed, a payload with no call id is decided by its tool name, a `tool_name` `Monitor` payload is allowed, the rule stays off without `--claude`, and reading, grepping, and editing those two files stays allowed.
It checks that the protocol, the rendered repair line, and the turn-end refill text all emit `bin/fm-watch-arm.sh --dormant <N> 2>&1`, and that this form and the steer deny's own recommended form are allowed.

Run:

```sh
bash -n bin/fm-arm-pretool-check.sh
shellcheck bin/fm-arm-pretool-check.sh tests/fm-arm-pretool-check.test.sh
node --check bin/fm-arm-command-policy.mjs
tests/fm-arm-pretool-check.test.sh
bin/fm-test.sh
```
