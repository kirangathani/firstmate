# Configuration

The files and environment variables you set to operate firstmate.

## Orchestrator behavior (AGENTS.md)

The shared orchestrator behavior lives in [`AGENTS.md`](../AGENTS.md) - edit it like any prompt when the fleet is empty, or dispatch shared-repo edits to a crewmate while tasks are in flight.

## Operational home layout and state

This section is the single owner of the top-level operational-home layout; producer script headers and their help own exact child-file fields and mutation contracts.
The tracked code root contains the shared instruction, skill, documentation, workflow, and `bin/` surfaces, while each effective `FM_HOME` contains private operational directories.
`data/` holds durable private fleet records such as the project and secondmate registries, captain preferences, optional shared captain preferences, learnings, backlog, briefs, and scout reports.
`state/` holds volatile runtime records such as task metadata, append-only status events, endpoint signals, watcher and wake-queue coordination, away-mode state, and generated X-mode artifacts.
`config/` holds local gitignored operating choices, and `projects/` holds the local project clones that Firstmate reads but changes only through the guarded exceptions in `AGENTS.md`.

`bin/fm-spawn.sh` owns the base task-metadata fields it emits, while the runtime-backend section below owns backend-specific fields and selector interpretation.
The producing PR and X helpers own the fields they append, `bin/fm-classify-lib.sh` owns status-event vocabulary, and `bin/fm-crew-state.sh` owns current-state reconciliation.
Wake, watcher, away-mode, and X-specific state mechanics remain with their named scripts and reference sections rather than being duplicated into one exhaustive state tree here.

`bin/fm-session-start.sh`'s header is the single owner of session-start ordering, composed commands, digest contents, and the digest's startup mechanism.
`docs/sessionstart-nudge.md` owns the native session-open adapter mechanics that nudge the digest command.
`AGENTS.md` retains the run-once and read-once operator rules, lock-refusal safety, installation consent, and direct-report recovery boundaries because those facts apply at every session start.
Ordinary dead-direct-report recovery is owned by `stuck-crewmate-recovery`, while persistent-secondmate recovery is owned by `secondmate-provisioning`.

## Backlog backend (.tasks.toml / config/backlog-backend)

The tracked `.tasks.toml` pins the default `tasks-axi` markdown backend to `data/backlog.md`, with `done_keep = 10` and an archive at `data/done-archive.md`.
When the default backend is selected and compatible `tasks-axi` is on `PATH`, firstmate uses its verbs for routine backlog mutations.
Secondmate handoffs are separate and unconditional: `fm-backlog-handoff.sh` keeps only its own fleet-level validation and always delegates the item move to `tasks-axi mv`, the single owner of the backlog format.
It moves in-scope `## Queued` items only and refuses `## In flight` and historical `## Done` records, which stay with their home for pruning or archiving.
Handoff item bodies must use at least two leading spaces, and the helper refuses a selected item with a single-space or tab-indented continuation rather than risk orphaning it.
Because bootstrap requires `tasks-axi` on `PATH` on every profile, that delegation works fleet-wide, and the `config/backlog-backend=manual` knob governs firstmate's own hand-editing of its backlog, not this validated helper.
Compatible means the shared bootstrap probe accepts `tasks-axi --version` as 0.1.1 or newer, `tasks-axi update --help` exposes `--archive-body`, and `tasks-axi mv --help` exposes `[<id>...]` for the atomic multi-ID move introduced in 0.2.2 and required by handoff delegation.
That sentence is the single owner of the tasks-axi compatibility definition; every other document points here instead of restating the version gates.
Bootstrap requires compatible `tasks-axi` on every profile; see "Toolchain" below for missing-tool reporting and silent default-backend behavior.
Set the local, gitignored `config/backlog-backend` file to `manual` to force manual backlog editing and suppress the verbose `BOOTSTRAP_INFO: tasks-axi available` fact, not missing-tool reporting.
Absent or `tasks-axi` selects the default tasks-axi backend.
The file format is unchanged in both modes; tasks-axi and manual edits produce the same `## In flight`, `## Queued`, and `## Done` sections.

## Runtime backend (config/backend / FM_BACKEND)

For spawn-capable adapters, the runtime session-provider backend controls where task windows/endpoints are created, captured, sent to, watched, and killed.
`tmux` is the verified reference backend (see [`docs/tmux-backend.md`](tmux-backend.md)); `herdr`, `zellij`, `orca`, and `cmux` are experimental spawn backends (see [`docs/herdr-backend.md`](herdr-backend.md), [`docs/zellij-backend.md`](zellij-backend.md), [`docs/orca-backend.md`](orca-backend.md), and [`docs/cmux-backend.md`](cmux-backend.md)).
Treehouse remains the worktree provider for tmux, herdr, zellij, and cmux, since herdr, zellij, and cmux are session providers only; Orca provides both the task worktree and terminal endpoint.
New spawns choose the backend in this order: an explicit `--backend` flag firstmate passes when it spawns a task, then `FM_BACKEND`, then the first non-empty line of local gitignored `config/backend`, then runtime auto-detection from `$TMUX`, `HERDR_ENV=1`, or cmux runtime signals, then default `tmux`.
If more than one runtime marker is present, detection resolves innermost-first: `$TMUX` is checked before `HERDR_ENV=1`, which is checked before cmux's primary `CMUX_WORKSPACE_ID` marker and its documented fallback signals - tmux or herdr started from inside a cmux terminal is the innermost, currently-executing layer, while cmux itself (a terminal application, not a nestable multiplexer) is always checked last.
See [`docs/cmux-backend.md`](cmux-backend.md#runtime-auto-detection) for why cmux can be selected when `CMUX_WORKSPACE_ID` is absent.
Auto-detected herdr or cmux prints a stderr notice naming `config/backend` and `--backend tmux` as opt-outs; auto-detected tmux stays silent to preserve existing default behavior.
Zellij and Orca are never auto-detected; select them by putting the name in a local `config/backend` file, by exporting `FM_BACKEND=<name>`, or by telling the first mate in chat.
Any value other than `tmux`, `herdr`, `zellij`, `orca`, or `cmux` is rejected until another adapter is implemented and verified.
`fm-spawn.sh` accepts `tmux`, `herdr`, `zellij`, `orca`, and `cmux` for ship and scout tasks; `backend=orca` and `backend=cmux` both still refuse `--secondmate` until secondmate launch semantics are designed for each.
`codex-app` is not an accepted runtime backend yet; [`docs/codex-app-backend.md`](codex-app-backend.md) owns the Codex App boundary.
The session-start secondmate liveness sweep uses a deeper `fm_backend_agent_alive` probe where verified.
Today that probe can classify tmux and herdr secondmate endpoints as `alive`, `dead`, or `unknown`; zellij, Orca, and cmux report `unknown` until their own agent-process classifiers are verified.
A herdr spawn additionally version-gates against the installed `herdr` binary's protocol and requires `jq`, refusing loudly on an incompatible or missing installation.
A zellij spawn additionally version-gates against the installed `zellij` binary's version and requires `jq`, refusing loudly when either is missing or the version is older than 0.44.
A cmux spawn additionally version-gates against the installed `cmux` binary's version, requires `jq`, and requires the control socket to be reachable and accessible (see [`docs/cmux-backend.md`](cmux-backend.md) "Setup" for the one-time socket-access configuration this needs; Automation mode is the recommended socket control mode, with Password mode supported via `config/cmux-socket-password`), refusing loudly and non-retryably on a `cmuxOnly`/unauthenticated socket.
A backend spawn refusal from a missing dependency, version gate, or unauthenticated socket is terminal for that selected backend; firstmate surfaces it as a blocker instead of silently retrying another backend.
Task meta records `backend=` only for a non-default backend; an absent `backend=` means `tmux`, preserving existing default-path meta files.
A herdr task additionally records `herdr_session=`, `herdr_workspace_id=`, `herdr_tab_id=`, and `herdr_pane_id=`.
A zellij task additionally records `zellij_session=`, `zellij_tab_id=`, and `zellij_pane_id=`.
An Orca task additionally records `orca_worktree_id=` and `terminal=`, with `window=fm-<id>` kept as the shared firstmate alias.
A cmux task additionally records `cmux_workspace_id=` and `cmux_surface_id=`.
Task selectors for `fm-peek.sh`, `fm-send.sh`, and `fm-crew-state.sh` resolve centrally through `fm_backend_resolve_selector`.
A selector containing `:` is passed through as an explicit backend endpoint escape hatch.
Otherwise an exact task id matching `state/<id>.meta` wins before the legacy `fm-<id>` label fallback, so task ids that themselves start with `fm-` route to their own metadata instead of being stripped.
A metadata-routed selector returns the recorded backend target (`terminal=` for Orca, otherwise `window=`), and matching explicit targets can still recover the recorded backend when metadata contains the same endpoint.
Only metadata-routed task selectors carry secondmate-marker and Codex-harness context; explicit endpoint escape hatches do not.
These five sentences are the single owner of the task-selector vocabulary; backend guides and other documents point here instead of restating the resolution order.
`fm-teardown.sh <id>` takes a task id directly and uses the same recorded backend target fields after loading `state/<id>.meta`.
Herdr workspaces are derived from `FM_HOME`: the primary home uses `firstmate`, and a secondmate home marked by `.fm-secondmate-home` uses `2ndmate-<secondmate-id>`.
Spawn, list-live, and recovery paths read that label from the active home, so a secondmate's own crewmates stay inside that secondmate home's herdr space.
For normal herdr operations, `HERDR_SESSION` selects the named session, but destructive test cleanup must not rely on `HERDR_SESSION` alone.
Use the explicit guarded cleanup path described in [`docs/herdr-backend.md`](herdr-backend.md) instead of `herdr server stop`.
For normal zellij operations, `FM_ZELLIJ_SESSION` selects the named session and defaults to `firstmate`.
Zellij has no per-home workspace split: primary and secondmate tasks share that one session, and visible tab titles are scoped by the active `FM_HOME` readable label plus a short hash of the resolved `FM_ROOT` path as `fm-<home-label>-<id>`.
Use the guarded cleanup path described in [`docs/zellij-backend.md`](zellij-backend.md) instead of `kill-all-sessions` or `delete-all-sessions`.
cmux has no session layer at all - one workspace per task, in whatever cmux window is open - and its socket password (when configured) is read from local, gitignored `config/cmux-socket-password` under the effective config directory, never committed.
The caller-facing label remains `fm-<id>`, but the actual cmux workspace title is scoped by the active `FM_HOME` readable label plus a short hash of the resolved `FM_ROOT` path as `fm-<home-label>-<id>`.
Test cleanup must use the guarded path described in [`docs/cmux-backend.md`](cmux-backend.md)'s "Test safety" section, never enumerate-and-close every workspace.
The `config/backend` file is not inherited by secondmate homes.

## Away-mode supervisor backend (FM_SUPERVISOR_BACKEND / FM_SUPERVISOR_TARGET)

The `/afk` sub-supervisor injects escalation digests into firstmate's own pane independently of where new task endpoints are spawned.
It currently supports only `tmux` and `herdr` supervisor panes.
Set `FM_SUPERVISOR_BACKEND=tmux|herdr` and `FM_SUPERVISOR_TARGET=<target>` to override both axes explicitly; for herdr the target is `"<session>:<pane-id>"`.
Without overrides, backend detection uses `$TMUX_PANE` first, then `HERDR_ENV=1` with `HERDR_PANE_ID`, then falls back to `tmux`.
That keeps a tmux pane nested inside herdr on the tmux transport, matching the runtime backend's innermost-first rule.
Target detection uses `FM_SUPERVISOR_TARGET`, then `$TMUX_PANE`, then `"${HERDR_SESSION:-default}:${HERDR_PANE_ID}"` under herdr, then the legacy `firstmate:0` tmux fallback with a warning.
Selecting any other supervisor backend, including `zellij`, `orca`, or `cmux`, refuses at daemon startup instead of trying tmux injection primitives against a non-tmux pane.

## Away-mode wedge alarm channels (config/wedge-alarm)

When away-mode injection wedges past `FM_MAX_DEFER_SECS`, the sub-supervisor raises a loud, rate-limited alarm.
Beyond the durable `state/.subsuper-inject-wedged` marker and the tmux status-line flash, it attempts a configured backend-independent active alert that can reach the captain even when every pane and its backend status-line is unreadable.
`config/wedge-alarm` (local, gitignored) lists channel directives, one per non-empty, non-comment line; every listed non-`off` channel fires, best-effort.
`FM_WEDGE_ALARM_CHANNEL` overrides the file with a single directive.
Directives are `off` (a position-independent kill switch that disables every active alert), `auto`/`default`, `osascript` (macOS Notification Center banner), `herdr` (herdr UI notification), and `command:<cmd>` (run `<cmd>` via `sh -c`, summary on `$1` and stdin).
An absent file means `auto`, i.e. default-on on macOS: the alarm exists precisely so a wedged away-mode primary is never silent, and it fires at most once per max-defer window after a genuine wedge.
A missing or failing channel logs and falls through to the next, never crashing the daemon.
See [`wedge-alarm.md`](wedge-alarm.md) for the channel reference and macOS verification evidence, and [`examples/wedge-alarm`](examples/wedge-alarm) for a copyable config.

## Status-line composition (config/statusline-base / FM_STATUSLINE_BASE)

`bin/fm-statusline.sh` prints one line saying whether this session is in control of the current home's fleet, and Claude Code runs it through the `statusLine` setting in the tracked `.claude/settings.json`.
It stays silent about the fleet in a linked worktree that carries no secondmate marker, which is every crewmate and scout task worktree, so a recycled slot's leftover gitignored `state/` directory can no longer make a worker pane report on a home that does not exist.
Because that file is tracked and shared, it would otherwise replace whatever status line the operator already runs globally, in every worktree of this repo.
So the script composes instead of replacing: it runs an optional base status-line command first and prints the fleet line beneath that command's output.

The base command is resolved in this order, highest first, and the resolved value is never named in tracked material because it is machine-specific:

1. `FM_STATUSLINE_BASE`, the explicit environment override.
2. `config/statusline-base`, a local, gitignored file whose first line is the base command.
3. The harness's own user-level status-line command, read live from `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json` as `.statusLine.command`.
4. Nothing, which means the fleet line alone.

Tier 3 is the default that makes composition work with no local setup at all.
It resolves to exactly the status line the operator would be seeing here if this repo's tracked project settings did not exist, taken live from the authoritative copy already on disk, so a fresh home, a fresh clone, and a fresh task worktree all compose correctly without anyone creating a file.
Before it existed the default was tier 4: a home with no `config/` dir silently printed the fleet line alone and deleted the operator's own status line everywhere inside this repo, with nothing warning and nothing logged.
Setting tier 1 or 2 to the literal value `none` stops the fallback, for an operator who wants the fleet line by itself.

A resolved base command that is an existing file is executed directly, which keeps the long-standing one-path form working including paths containing spaces; anything else is run as a command line through `sh -c`, the same way Claude Code runs a `statusLine` command.
An absent, empty, unreadable, or unparseable source simply means no base line, silently and with no error.
`FM_STATUSLINE_COMPOSING=1` is exported across the base command, and `bin/fm-statusline.sh` skips base resolution entirely when it is already set, so a user-level status line that names `bin/fm-statusline.sh` itself neither recurses nor prints the fleet line twice.
The harness's status-line JSON payload is captured once and forwarded to the base command on stdin, so a base command that reads it behaves exactly as it does when run directly.

Composition applies even where the fleet line is absent, so a location with no fleet shows the base line alone rather than a blank status line.
`tests/fm-statusline-render.test.sh` renders the whole thing end to end - the real command from the real settings file, the real stdin payload, assertions on the real output bytes - and its header owns the recorded-fixture provenance.
How the setting reaches each location differs, because `config/` is gitignored and exists only in a real home:

- **Primary home.** `config/statusline-base` is read directly. This is the file the operator writes when they want something other than their own user-level status line.
- **Secondmate home.** `statusline-base` is in `FM_INHERITABLE_CONFIG` (`bin/fm-config-inherit-lib.sh`), so the primary propagates it as a real `config/statusline-base` file on every convergence, and the secondmate reads its own copy. An item the primary does not set is mirrored as absence downstream, so clearing it downstream needs no extra step, and absence downstream now falls through to tier 3 rather than to nothing.
- **Crewmate or scout task worktree.** A plain `git worktree` has no `config/` and no `state/`, so there is no file to read. `bin/fm-spawn.sh` exports `FM_STATUSLINE_BASE` into the worker's launch environment when the dispatching home set one explicitly, which is how a deliberate per-home choice reaches the worker; nothing is exported when the dispatching home has no setting, and no spawn ever fails over it. A worker that inherits no export resolves tier 3 for itself, so a task worktree shows the operator's own status line either way.

### The watcher pool strip

`bin/fm-statusline.sh` appends a strip of boxes to the right edge of the fleet-control line, drawn from `bin/fm-arm-pool-lib.sh`'s own on-disk dormant-arm-pool records rather than from any process scan.
`[@]` marks the pool member currently holding the watcher singleton; `[#]` marks a waiting dormant arm; `[.]` marks an empty slot, up to the pool's target size (six).
A home that has never joined the pool at all - the old-style single watcher, no `state/.arm-pool` directory - costs one stat and draws one cell instead of six.
The strip is right-aligned to the terminal width, read from `$COLUMNS` (Claude Code sets it before running a `statusLine` command; its JSON payload carries no width field) or `tput cols` as a fallback for a hand run, less a constant right margin.
A width that is known but too narrow to fit the strip drops it rather than wrapping the row; a width that cannot be determined at all still shows the strip, placed right after the text with two spaces, because dropping it there would make the feature invisible in most non-interactive runs.
Every cell is drawn in SGR 34 (plain blue), not the `sgr("94")` slot `bin/fm-crowsnest-tui.mjs` also calls `blue` in code - that slot renders pink in the captain's own terminal theme per its "Pink, not red" ruling (`docs/crowsnest.md`), and nothing else in this repo documents which code renders blue for him.
`tests/fm-statusline-render.test.sh` renders the strip end to end against a synthetic pool directory, asserting the exact output both with its ANSI codes and with them stripped.

#### The right margin (FM_STATUSLINE_RIGHT_MARGIN)

Claude Code draws the status line narrower than the terminal, so a row built to exactly `$COLUMNS` is always too wide and Ink replaces its last cells with an ellipsis.
That is what made the strip render as `...[#][#][#][.][…` at every window size, reported by the captain on 2026-09-24 and 2026-09-25.
`bin/fm-statusline.sh` therefore right-aligns to `$COLUMNS` minus a constant margin, defaulting to 4 and overridden by `FM_STATUSLINE_RIGHT_MARGIN` (a non-numeric value falls back to the default).
The margin is charged by the footer box Claude Code mounts the status line inside: `paddingX` of 2 on each side.
Its column gap of 1 and the right-hand notifications box are not charged while that box is empty, which it usually is - the derivation read off the binary predicted 5 for that reason, and the measurement below is what settles it at 4.

Measured rather than read: on Claude Code 2.1.282 (the version the captain runs), a scratch directory whose `.claude/settings.json` pointed `statusLine` at a script printing rulers of a computed length was launched under `tmux new-session -d -x <width> -y 30`, and the drawn rows were read back with `tmux capture-pane -p`.
At `-x 137` (the status line saw `COLUMNS=137`, `tput cols` 137) a 133-character row drew in full and a 134-character row was truncated to 133 plus an ellipsis; at `-x 100` a 96-character row drew in full and a 97-character row was truncated.
Both put the drawable width at `COLUMNS - 4`, so the margin is 4 and not the 5 the binary read suggested.

The right-hand notifications box can still take width when Claude Code puts something in it, and the strip's last cells are then truncated for as long as that notification is shown.
That is accepted: it is transient, and widening the margin permanently to cover it would leave the strip visibly detached from the right edge the whole rest of the time.

## Gate defaults (.no-mistakes.yaml)

The tracked `.no-mistakes.yaml` keeps test evidence outside the repo and defines `commands.test` as `bin/fm-test.sh --local` so no-mistakes runs firstmate's bash behavior suite directly.
That evidence policy is specific to the firstmate repo: target projects may legitimately commit `.no-mistakes/evidence/` from their own no-mistakes pipeline, but firstmate keeps `.no-mistakes/` local and CI rejects tracked entries under that path.
`bin/fm-test.sh` is the single owner of the behavior-suite definition (the `tests/*.test.sh` file set, the execution rules, the selection, and the shard partition), and its header comment owns the details.
The argument-less form is still the canonical whole-set serial run and the definition of the suite: it executes every test file directly, runs them all even after a failure, and fails if any exited non-zero or went unrun.
`--local`, the form the gate runs, is a selection and scheduling change over that same file set with the same per-file verdict: it runs only the tests the working change can affect, selected through the reference closure `bin/fm-test-plan.awk` builds over the tracked repo, in parallel cost-packed shards, because the whole serial suite is slow enough locally to be worth routing around and a gate developers route around is worse than no gate.
No pass is ever cached, and anything the planner cannot attribute to a test escalates the run to the whole set; the two files' header comments own the selection rules and their safety argument.
Every mode requires `tmux` on `PATH` and prints `tmux -V`.
[`.github/workflows/ci.yml`](../.github/workflows/ci.yml) runs that same script as `--shard K/N` across parallel jobs instead of delegating the test step to an agent, and stays exhaustive with no change-based selection, because CI is the authority that catches the host-dependence class of bug a local run passes by construction.
`tests/fm-test.test.sh` asserts both that the shards' union is exactly this whole set and that the selected, sharded local path returns the whole set's verdict for every file it runs, so the gate and CI cannot diverge.

## Fleet view bar colours (config/crowsnest-bar-colours.json)

`config/crowsnest-bar-colours.json` is a local, gitignored JSON object mapping a task id to the bar colour the captain chose for that agent in the crowsnest (`red`, `orange`, `green`, `yellow`, `blue`, `magenta`, `purple`, `cyan`, `white`).
Before the view was renamed the crowsnest it was `config/flow-bar-colours.json`; the first start that finds no file under the new name copies the old one across, and `bin/fm-crowsnest-legacy-lib.sh` owns that and every other old name still honoured.
A key `repo:<project>`, the task's recorded project path, holds a whole repository section's colour; a task id cannot contain `:`, so the two never clash.
The viewer writes it, through the `c` and `C` keys, and `bin/fm-crowsnest.sh` passes its path with `--colours-file`; an absent or unreadable file means no bars, and an unknown colour name is ignored.
It is a display preference only and is not inherited by secondmate homes; [`docs/crowsnest.md`](crowsnest.md) "Repository sections and the bar colour" owns its behaviour.

## Fleet view box colours (config/crowsnest-colours.json)

`config/crowsnest-colours.json` is a local, gitignored JSON object choosing how the fleet view colours its boxes: `{"boxes": "by-status" | "by-role", "llm": "theme" | "#RRGGBB"}`.
`by-status` is the original look, where a finished box is green and a running one carries the green band.
`by-role` colours a finished or running box by who does its step - the LLM purple, green for code, pink for GitHub - and leaves every other state as it is.
`llm` is the purple: `theme`, the default, is terminal slot 35, and a `#RRGGBB` value is drawn in 24-bit colour for trying another shade.
`bin/fm-crowsnest.sh` passes its path with `--crowsnest-file` and the viewer reads it once at start.
An absent file means `by-status` in the theme purple; an unreadable file or an unknown value means the same, with one line in the header naming what could not be used.
It is a display preference only and is not inherited by secondmate homes; [`docs/crowsnest.md`](crowsnest.md) "Colours by who does the step" owns its behaviour.

## The standing merge rule (config/merge-green)

`config/merge-green` is a local, gitignored marker file - any file or directory - and its presence is the whole configuration.
It is the captain's standing instruction that a PR going green on work they already asked for should land without a separate word, and it is the one standing routine merge authority besides a project's `yolo` posture.
It is absent by default, and absent means today's behaviour: a green PR waits to be mentioned.

Present, it changes exactly one thing.
The watcher's existing merge poll (`bin/fm-pr-polls.sh`, one poll for every recorded PR, which reads the shared answer of `bin/fm-pr-facts.sh` and reports each fact once) already wakes firstmate when a PR is merged; with this file present it also wakes firstmate when an open PR has gone green, and firstmate then runs `bin/fm-merge-green.sh`.

The poll never merges anything and never decides what green means.
It reads greenness from `bin/fm-pr-green.sh`, the same owner a ship worker reports its own green from, so it cannot wake firstmate on a definition the merge gate would then refuse; and the merge itself still goes through `bin/fm-pr-merge.sh` and every gate in its header, including the attribution, merge-resolution, up-to-date, kept-tests, and checks-green gates.
It also stays silent while the task's own last status event says the worker is still working, because a worker mid-run can have a head GitHub already calls green, and `bin/fm-pr-poll.sh`'s header owns that rule.
A green PR held, refused, or waiting behind another branch is reported once rather than on every poll, and `bin/fm-pr-polls.sh`'s header owns what makes it worth reporting again.
So this file buys one thing only: firstmate is told, rather than asked.
It does not make several green PRs of one project land at once: `bin/fm-merge-green.sh` lands them one at a time, oldest dispatch first, and steers only the branch next to land when main has moved, which its header owns.
It grants no authority over destructive, irreversible, or security-sensitive choices, and it does not weaken a single gate.

Create it with `touch "$FM_HOME/config/merge-green"` and remove the file to revoke it.
The rule is read fresh on every poll, so both take effect immediately.
It is a per-home file and is not inherited by secondmate homes.

A home without node or jq has no shared answer to read, so there the watcher runs `bin/fm-pr-poll.sh` for each armed task instead, which asks GitHub itself and repeats its report on every poll.

Changing `bin/fm-pr-polls.sh` needs no re-arming, because nothing per task is compared with it.
Changing `bin/fm-pr-poll.sh` changes the bytes every armed `state/<id>.check.sh` is compared against, so the watcher publishes an armed poll again from the new script on its next check, and only when that poll still matches the record made when it was armed (`fm_pr_poll_rearm_outdated` in `bin/fm-pr-lib.sh`).
A watcher that starts after the change rebuilds them through `bin/fm-pr-check-migrate.sh` instead, which reports `PR_CHECK_MIGRATION: canonical polls rebuilt and armed`.

## Release-failure watch (data/release-workflows/<project>)

`data/release-workflows/<project>` opts a project into having its post-merge release watched, and lists the workflow files that count as that release, one per line.
`<project>` is the clone's directory name under `projects/`.
For example, `printf 'deploy-production.yml\n' > "$FM_HOME/data/release-workflows/eln"`.
The watcher then runs `bin/fm-release-watch.sh --surface` every `FM_RELEASE_WATCH_INTERVAL` seconds and wakes firstmate once per newly failed run on the project's default branch, naming the commit, the failed job and step, and the run link.
It reads the branch's own runs, so a merge the captain makes directly on GitHub is covered exactly like one firstmate makes.
That script's header owns the file format, the predicate, and the dedupe record.
Like every watcher sweep, it runs only while a supervision cycle is live.
Absent means the project's releases are not watched, and the file is not inherited by secondmate homes.

## The CI testing waiver secret (config/ci-waiver-secret)

A repository's expensive CI jobs can be waived for one commit, but only by a keyed signature the captain issues, never by a marker string anyone can type into a PR body.
This section owns the secret's configuration and provisioning; `bin/fm-ci-waiver-lib.sh` owns the signed payload and the published line's grammar, and `bin/fm-ci-waiver-verify.sh` owns the verdict rules.

`config/ci-waiver-secret` is a local, gitignored, mode-600 file holding one 32-byte random MASTER key per firstmate home.
The master is never published anywhere.
What each repository receives as the Actions repository secret `FM_CI_WAIVER_SECRET` is a key derived for that repository alone, `HMAC(master, "fm-ci-waiver-repo.v1", <owner/repo>)`.

That containment is deliberate rather than incidental: the `ci-waiver` job necessarily holds the secret in its environment, and on a pull-request build it sits beside PR-authored code, so a repository key is the realistic thing to lose.
Because it is derived, a stolen repository key reveals nothing about the master and therefore nothing about any other repository's key, so the theft is contained to the repository it came from.
A single shared secret would instead have handed over every repository at once and stayed valid until a rotate plus a re-publish everywhere.
The dispatch token keeps using the master, so a stolen repository key cannot mint one either.

The master is this home's captain-held signing key, and CI waivers were its first use rather than its only one.
The per-task monitoring exemption (`bin/fm-monitor.sh --exempt`) and the supersession attestation ("The supersession attestation secret" below) both sign under their own payload domains with the same master, for the same reason: without a key there is a string to type or a line to append that grants the authorization, and with one there is not.
`bin/fm-ci-waiver-lib.sh` owns every domain, and each is separated so a token minted for one can never be replayed as the other.
A home with no master can therefore neither waive CI nor exempt a task from monitoring; both refuse rather than falling back to an unsigned marker.

Create the master with `bin/fm-ci-waiver.sh init` and enrol a repository with `bin/fm-ci-waiver.sh publish <owner/repo>`, once per repository whose CI must honour waivers; both paths keep every value out of terminals, argv, and environment variables, so nothing is ever committed, printed, or given to a worker.
`--rotate` is the only way to replace an existing master, because rotating invalidates every signature already published on an open PR and requires re-publishing to every repository.
The master is not inherited by secondmate homes: a home that dispatches its own waived work runs its own `init` and `publish`.

Until a repository holds the secret the feature is inert there: a waiver line cannot be verified, so the verifier refuses it loudly and the full suite runs, which is exactly the behaviour without this feature at all.
`bin/fm-ci-waiver.sh sign <task-id> <sha> <owner/repo>` prints the publishable line, signed with that repository's derived key, and it refuses unless the task's own `state/<id>.meta` records `ci_skip=on` together with a `ci_skip_auth=` dispatch token the master reproduces for that task id.
It names the repository explicitly rather than inferring one, because a signature has to select a key and a wrong guess would produce a line that silently never verifies.
It also refuses a repository the task's own checkout does not push to: the verifier accepts a line on its signature alone and never checks the task named in it, so a signature issued for an unrelated repository would be a waiver handed to unrelated work; a remote that cannot be resolved to a GitHub slug is reported and allowed, exactly as before the check existed.
`bin/fm-ci-waiver.sh waive <task-id>` is the routine form: it reads the commit and repository from the worker's own `ci-waiver needed for <sha> on <owner>/<repo>` request in `state/<id>.status`, signs through that identical check, and steers the line back with `bin/fm-send.sh`, so the exchange costs one command rather than a copy between three tools.
The exchange itself cannot be removed, and that is a property of the verifier rather than a convention: a signature bound to anything known at dispatch would verify in any other PR the published line was pasted into.
That pair is the whole authorization model, and both halves are load-bearing: a worker appends its status lines into the same `state/` directory, so it could append the flag line to its own record, and the token is an HMAC it cannot compute.
The signature covers the commit as well as the task id, so it is bound to exactly one head commit and every further push needs a fresh one; publishing the line is harmless, since it reveals nothing about the secret.

The only thing that writes that pair is `bin/fm-spawn.sh --ci-skip` (or `--all-testing-skip`, or a `--skip-testing` that resolved to one of them) at dispatch, on the captain's machine; "Testing skips" below owns those flags, and `sign` refuses any task dispatched without one.

In [`.github/workflows/ci.yml`](../.github/workflows/ci.yml) the cheap `ci-waiver` job gates the expensive behaviour-test jobs, while `lint`, `invariants`, and the required `tests-complete` verdict always run, so a fully waived PR still reports checks and never reaches `bin/fm-pr-merge.sh`'s zero-checks refusal looking like CI that never ran.
The stock macOS Bash job lives in [`.github/workflows/macos.yml`](../.github/workflows/macos.yml) and runs only by hand (`workflow_dispatch`), never on a pull request or push.
`lint` is ungated for the same reason as `invariants`: a minute of ShellCheck is not an expensive job, so there is nothing worth skipping, and a waived PR should still get static analysis rather than nothing looking at its shell at all.
A project adopting this pattern must keep at least one always-running check for the same reason.
On push to `main` there is no pull-request body, so the verdict is always "not waived" and post-merge CI on main is never skippable.

[`.github/workflows/no-mistakes-required.yml`](../.github/workflows/no-mistakes-required.yml) fails any PR whose body lacks the pipeline's own attestation, and a waived pipeline never writes one, so it carries the same `ci-waiver` job for the same reason.
Only a verified waiver exempts it, and the exemption is deliberately not a second marker string, because the attestation is already a literal string the PR author writes and a second one would be forgeable by the same agent.
Its `check` job keeps reporting instead of being skipped by a failed dependency, and hard-fails when the waiver job did not complete, because a skipped check reads as passing to `bin/fm-pr-merge.sh` and a required check that never reports leaves branch protection pending forever.
It uses `!cancelled()` rather than `always()` so a superseded run does not leave a spurious red required check behind.

Both `ci-waiver` jobs check out the base ref rather than the default pull-request merge ref, so PR-authored code cannot replace the verifier that decides whether its own checks may be skipped.
That does not close the broader path where a PR edits the workflow file itself, which is inherent to `pull_request` events and is mitigated by branch protection rather than here.
When the checked-out base predates the waiver and carries no verifier at all, both jobs report "not waived" and run everything rather than failing on the missing script, because a base with no verifier has no waiver capability to honour.

A repository that never publishes the secret leaves that `check` job permanently red for every PR the pipeline did not raise, which firstmate itself authorizes in two ordinary cases, so the remedy for the merge is firstmate-side rather than CI-side.
`bin/fm-pr-merge.sh` excuses that one check by exact name when the task carries a signed testing skip or the project is registered as `direct-PR`, refuses every other failing or unfinished check unchanged, and discloses each such merge loudly; that script's header owns the full contract, including why a rename of the job fails towards refusing.

## The pipeline-reviewed attestation (no second secret)

A ship task's PR has already been reviewed by the no-mistakes pipeline, repeatedly, before it is ever opened.
A project that also runs an AI review job on its PRs therefore reviews the same diff again, and on the ELN those jobs timed out or could not run at all on PRs the pipeline had reviewed five times.
`bin/fm-review-attest.sh` publishes the evidence that lets such a job stand down, and that script's header owns the signed payload, the published line's grammar, the evidence check, and the limits.

It needs nothing configured beyond what the CI waiver already needs.
The signing key is the repository's existing waiver key, `HMAC(master, "fm-ci-waiver-repo.v1", <owner/repo>)`, which is the same value `bin/fm-ci-waiver.sh publish <owner/repo>` already set as the Actions secret `FM_CI_WAIVER_SECRET`, so an enrolled repository needs no second `publish` and no second secret.
Sharing the key is safe because the payload does not: it opens with the domain string `review-attest`, so a line minted here can never verify as a waiver and a waiver can never verify as one of these, whichever PR body either is pasted into.
That separation is what makes sharing acceptable at all, since the two grants are not comparable - a waiver skips a PR's entire test suite, this skips one duplicate code review.

`bin/fm-review-attest.sh attest <task-id>` reads the PR's current head commit from GitHub, refuses unless the pipeline's own database holds a run for that task's branch at exactly that commit whose `review` step completed, signs it, and appends the line to the PR body through a REST `PATCH` rather than `gh pr edit`, which fails outright on a repository with classic projects enabled.
The database is opened read-only and the shared daemon's state is never written.
A run whose `review` step was `skipped` is attestable only when `data/<task-id>/decisions.md` carries the captain's decision under the key `review-skip`, and the decision's own text is printed at signing time so firstmate reads what it is endorsing.

The line covers exactly one commit, so any later push invalidates it - including a merge of the base branch, which is a commit the pipeline never reviewed.
That is deliberate rather than a limitation to route around: the review runs on every commit the pipeline did not review, and a task that pushes after being attested needs a fresh attestation before its PR is covered again.
Until a repository holds the secret, or while a PR carries no line, the review simply runs, which is exactly the behaviour without this feature at all.

## The supersession attestation secret (FM_SUPERSESSION_SECRET)

An approved test-assertion supersession lives in `data/supersessions/<project>.md`, which is private to this home and gitignored, so `bin/fm-pr-merge.sh` can honour it and CI cannot see it at all.
That asymmetry makes the required `Base assertions re-verified` check unpassable for an approved override: it re-runs the same base assertions on a runner, reports the same findings, and stays red with nothing the branch can push to fix it, because the branch is not what is wrong.
That no longer blocks the merge - `bin/fm-pr-merge.sh` excuses that check from the local run that read the approval, so nothing here is a prerequisite for landing one.
What this secret buys is the PR's own check going green as well, for a public record of the approval or for branch protection enforced outside firstmate's merge path.
This section owns the secret's configuration and provisioning; `bin/fm-supersession-attest-lib.sh` owns the signed payload, the entry token, and the published line's grammar, `bin/fm-supersession-verify.sh` owns the verdict rules, and `bin/fm-supersession-attest.sh` owns the signing and publishing commands.

The signing key is the same master at `config/ci-waiver-secret`, so a home that has run `bin/fm-ci-waiver.sh init` needs no second key.
What each repository receives is a key derived for that repository AND for this purpose alone, `HMAC(master, "fm-supersession-repo.v1", <owner/repo>)`, published as the Actions repository secret `FM_SUPERSESSION_SECRET` by `bin/fm-supersession-attest.sh publish <owner/repo>`.
It is deliberately not that repository's `FM_CI_WAIVER_SECRET`: the waiver key skips a PR's entire test suite while this one only excuses findings the captain has already approved by name, so two keys mean a theft of this one cannot escalate into that one.

Until a repository holds the secret the feature is inert there, in the safe direction: an attestation cannot be verified, so the verifier refuses it loudly and every base-assertion finding blocks, which is exactly the behaviour without this feature at all.
Enrol a repository once with `publish`; there is nothing else to configure, and a repository may hold either secret, both, or neither.

`bin/fm-supersession-attest.sh attest <task-id>` is the routine form: it reads the PR's current head commit from GitHub, signs that project's approvals for it, appends the one line to the PR body through the REST `pulls/<n>` endpoint, and prints the command that re-runs the check.
It edits the body over REST rather than through `gh pr edit`, whose GraphQL path requests the deprecated `projectCards` field and fails outright on a repository with classic projects enabled.
The authority is the approval record plus the master key, and no dispatch flag gates it, because a supersession can only be decided after the gate has reported which assertion the branch supersedes; that script's header owns the full reasoning, including why a worker can produce neither half.
What the line publishes is each approved entry's matching half - its identifier or glob and the finding class it excuses - and never the captain's stated reason or the approval date, which stay in the private record.

In [`.github/workflows/reverify-base.yml`](../.github/workflows/reverify-base.yml) the verification is the required job's FIRST step, run from a separate checkout of the base ref, exactly as `ci.yml`'s `ci-waiver` job runs the base's verifier and for the same reason.
That job runs the branch's own scripts by construction, so two properties keep the secret out of their reach: the verifier is the base's copy, and it runs before any step that executes the branch's scripts, while a step's `env:` reaches only that step.
It is a step rather than a second job because a required job that `needs:` another is skipped when that one fails, and a skipped required check never reports at all; keeping it in one job removes that hazard instead of repairing it with a job-level condition.
The step reads the PR body live from the API rather than from the event payload, because an approval always arrives as an edit to an open PR and a re-run replays the payload the PR had before it.

## Per-task delivery mode (bin/fm-spawn.sh --mode)

`bin/fm-project-mode.sh` resolves a delivery mode from `data/projects.md`, which answers per PROJECT, while delivery mode is a property of the TASK.
One project can legitimately host tasks of two shapes: a port to an upstream repository drives the full pipeline, while the fork it was dispatched from is registered `direct-PR` because its own PRs are raised by hand.
`bin/fm-spawn.sh --mode <no-mistakes|direct-PR|local-only>` overrides the registry for one dispatch and records the result as the ordinary `mode=` line in `state/<id>.meta`, so every reader of that field follows the task with no second field to teach them: the crowsnest, both snapshots, teardown's unlanded-work test, the timeline ledger, `bin/fm-merge-local.sh`, and the worker's own definition of done.
Nothing else changes - `yolo` is a per-project approval posture and is untouched, and the flag is refused on a secondmate, whose `mode=secondmate` is what marks its record as a secondmate's at all.

The flag records a delivery mode; it is not an authority and grants nothing.
The testing-skip matrix below judges the mode the task will actually run under, and the attestation exemption in `bin/fm-attestation-lib.sh` still reads the REGISTRY, never this field, because `state/<id>.meta` sits in the directory a worker appends its own status lines to.
That library reads the field only to WITHDRAW the registry's `direct-PR` exemption when a task says it ran the pipeline, which a forged value can only ever cost a merge by, never gain one.
So a task dispatched under the pipeline whose PR failed the attestation check refuses, which is the point: on that task the check has something real to say.

## Testing skips (bin/fm-spawn.sh --skip-testing / --local-skip / --ci-skip / --all-testing-skip)

A ship task can be dispatched with testing switched off, but only by the captain and only mechanically: the skip is enforced by code and by a keyed signature, never by an instruction a worker can decline and never by a string a worker can type.
They are a third axis, orthogonal to delivery mode and to `yolo`, and `yolo` never grants one.

**A skip is one action, at dispatch.** `bin/fm-spawn.sh` is the only script that takes a skip flag; `bin/fm-brief.sh` refuses one and names the dispatch instead.
A skip the captain decides on after launch goes through "Mid-task delivery authority" below instead.
The dispatch mints the authorization AND writes the worker-facing half, by calling `bin/fm-brief.sh --apply-testing-skip` with the flag it just resolved, so there is no second invocation to keep in agreement.
That apply runs on every ship spawn, flagged or not, so an unflagged dispatch of a brief that still carries skip text puts the ordinary instructions back, and a brief that has no such regions refuses the dispatch outright rather than launching a worker whose instructions and whose record disagree.
The regions are delimited in the brief by `<!-- fm:... -->` markers, and the two axes they are a function of are recorded on their own markers above the definition of done - the delivery mode on `<!-- fm:delivery-mode ... -->` and the skip on the definition-of-done marker - so an apply that would change nothing rewrites nothing and an apply that changes either one does; `bin/fm-brief.sh`'s header owns them.
`bin/fm-testing-skip-lib.sh` remains the single owner of the flags, the accepted matrix, and every refusal.

`--skip-testing` is the flag to reach for when the intent is simply "skip the testing": it resolves, once the project's delivery mode is known, to the most that mode can honour, states on stderr what it resolved to, and needs no knowledge of the matrix below.
`--local-skip` switches off the local pipeline, `--ci-skip` waives CI's expensive jobs for the PR, and `--all-testing-skip` does both, for a deliberately narrower skip.
Each is recorded in `state/<id>.meta` only when on, as `local_skip=on` and/or `ci_skip=on`, each paired with its own `local_skip_auth=`/`ci_skip_auth=` dispatch token, so an unflagged task's record is byte-identical to one from before the feature existed.
The brief is prose and carries no token, so a brief that talks about a skip is not, and has never been, evidence that one was granted.

A local skip is enforced rather than requested.
`bin/fm-spawn.sh` writes a `no-mistakes` shim into the task's own temp root and puts that directory first on the worker's PATH, so a flagged worker cannot run the pipeline even if it tries.
The shim exits 0 deliberately: a non-zero exit reads to an agent as a broken toolchain, and the repair it would reach for - reinstalling no-mistakes, hunting another copy, or restarting the shared daemon that serves every other lane - is worse than the skip itself.
The directory is mode 700 and the spawn refuses when the temp root already exists owned by another user, because it shadows a real tool at the front of an agent's PATH and its path is predictable.
The shim is scoped to that one pane's environment, so it reaches no other task and not the captain's own shell, and teardown removes it.

Each skip mints a dispatch token of its own, `ci_skip_auth=` and `local_skip_auth=`, from the master key described in the waiver-secret section above.
They are required because a worker appends its status lines into the same `state/` directory and could otherwise append the flag to its own record; the token is an HMAC it cannot compute.
The two use separate payload domains, so a token minted for one flag never verifies for the other and one authorized skip cannot widen into the other.
`ci_skip_auth=` is what `bin/fm-ci-waiver.sh sign` checks; `local_skip_auth=` is what `bin/fm-pr-merge.sh` checks before a local skip may excuse the attestation check, and that script's header owns the exemption.

A missing secret is treated differently by the two flags, because they lose different amounts without one.
`--ci-skip` refuses outright: without a key no waiver could ever be signed for that task, so the dispatch would be inert and would send a worker to ask for a signature nobody can produce.
`--local-skip` still spawns, because the shim above enforces its skip with or without a key, and refusing would break a working flag for every home that has never run `init`.
What it loses is the merge-time exemption, so the spawn says so on stderr and names the one command that restores it, rather than recording a flag that will fail a merge much later with no explanation.

Which flag a delivery mode can honour, refused loudly rather than silently ignored:

| Delivery mode | accepted | refused, and why |
|---|---|---|
| `no-mistakes` | `--local-skip`, `--all-testing-skip` | `--ci-skip` alone: the pipeline owns the push and the PR and may add fix commits, so the head commit a waiver must cover is unknown until the PR exists, and a later body edit does not re-run CI. |
| `direct-PR` | `--ci-skip` | `--local-skip`, `--all-testing-skip`: that mode already runs no local pipeline, so the flag would be a no-op. |
| `local-only` | none | no pipeline, no PR, no CI to waive. |
| scout, secondmate | none | neither runs a local pipeline nor opens a PR. |

`--skip-testing` is accepted wherever any of those are, since it resolves to one of them; on `local-only` it refuses rather than resolving to a no-op.
Every refusal prints that table's accepted column, so the matrix is never something to look up mid-dispatch.
Two skip flags on one command line also refuse, naming `--all-testing-skip`.
The argument-only rules are checked before any filesystem or backend work, and the delivery-mode rules, the brief-apply, and the token minting before any worktree or backend container exists, so a refusal never leaves an orphan window behind.

`bin/fm-pr-merge.sh` still refuses a red, pending, or unclassifiable PR under every flag.
A SIGNED `ci_skip` skips the merge-time kept-tests gate, so the PR lands with no test evidence; a bare or unverifiable `ci_skip=on` and any `local_skip` leave that gate running, at full cost under `ci_skip=on`, and `bin/fm-pr-merge.sh`'s header ("A signed CI skip skips the test-keep gate") owns the rule.
A SIGNED `ci_skip` does satisfy one gate, the zero-checks refusal, because that refusal asks whether absent CI was a captain's decision and a signed CI waiver is that decision; a bare `ci_skip=on` line satisfies nothing, a `local_skip` never satisfies it at all, and `bin/fm-pr-merge.sh`'s header owns the contract.
Every merge under a skip prints a loud waiver banner read from the task's own record on the captain's machine rather than from anything in the PR, a merge that skipped the kept-tests gate prints a banner saying main's tests were not run, and a merge that lands with no CI evidence at all prints another saying so.
On GitHub a waived PR's test jobs, and the base re-verification check, skip only when the repository holds its `FM_CI_WAIVER_SECRET` from `bin/fm-ci-waiver.sh publish <owner/repo>`; without it every job runs, which is what happened on PR 166 (2026-12-28).

## Mid-task delivery authority (bin/fm-authority.sh)

The captain can also authorize a skip, or a push straight to the project's default branch, after a worker is already running.
Firstmate runs `bin/fm-authority.sh grant <task-id> <scope> --reason <why>` on the captain's explicit word only, never under `yolo` and never because a worker asked.
Scopes are `local`, `ci`, `all`, and `testing` - the same four kinds as the dispatch flags above, judged by the same matrix against the task's recorded delivery mode - plus `push-pr` and `push-default`.
A testing-scope grant writes exactly the `local_skip=on`/`local_skip_auth=` and `ci_skip=on`/`ci_skip_auth=` lines a dispatch writes, minted by the same functions, so every gate above treats it identically to a dispatch-time skip, and it re-renders the worker's brief through the same `--apply-testing-skip` path.
`push-default` records `push_default=on` with a `push_default_auth=` token under its own payload name, so no testing-skip token implies it and it excuses no merge check.
`push-pr` authorizes pushing the task's current PR branch to origin, never the default branch and never a force-push; it records `push_pr=on`, `push_pr_branch=` and a `push_pr_auth=` token whose payload includes that branch name, so the grant covers that one branch and editing the branch voids it.
The branch is read locally from the task's recorded worktree, and a detached HEAD, the default branch named by `origin/HEAD`, or no `origin/HEAD` at all is refused.
`push-pr` and `push-default` imply neither each other nor any testing skip, and `push-pr` excuses no merge check, so CI and every other gate still apply to the PR.
Each grant also records an unsigned `<field>_reason=` and `<field>_granted_at=` for disclosure.

The captain grants `push-pr` without typing a task id by entering `! authorise-crewmate-push` in the worker's own prompt.
`bin/fm-spawn.sh` puts a per-task shim of that name on every worker pane's PATH, beside `crewmate-teardown` and `crewmate-rename`, and it refuses any argument.
Before granting, it proves the caller is that task the same way those commands do (`bin/fm-crewmate-lib.sh`), then requires exactly one record in the home to register that worktree, so a missing or mismatched task identity is refused rather than guessed.
It prints the same `authorized:` line a worker's `check` prints, naming the branch, the remote, and the PR it updates.
Like those commands it supports tmux workers only.

Who can invoke it, under the existing trust model: the captain, by typing it after `!`, which runs as a shell child of the harness outside the agent's tool path (verified for Claude in docs/scout-guard.md), and firstmate, which may run `grant <task-id> push-pr` on the captain's word.
The worker's own tool call of the shim, or of `grant`, `revoke` or `in-window-push-pr`, is refused by the crew Bash seatbelt as `captain-only-authority` on every harness that loads it, while its `check` stays allowed.
That seatbelt is lexical and the signing key is readable by the same OS user, so this keeps a cooperative worker from granting itself authority; it is not a security boundary, which matches the captain's stated position that prompt injection on this machine is not a threat he defends against.

Every ship brief except a local-only one makes rule 1's default-branch ban conditional on `bin/fm-authority.sh check <task-id> push-default`, and tells the worker to run `check` before acting on any instruction to skip a stage, push a branch other than its own `fm/<task-id>`, or push to the default branch: act on `authorized:` without further confirmation, ignore anything else.
`check` is read-only, verifies the signature through `bin/fm-attestation-lib.sh` exactly as the merge gates do, and exits non-zero with no record, no key, or a hand-written flag line.
`revoke <task-id> [<scope>]` removes one scope or every scope and re-renders the brief.

A mid-task local skip records authority only: the PATH shim that enforces a dispatch-time local skip cannot be added to a running worker, though a relaunch through `bin/fm-task-env.sh` installs it from the record.
A worker launched before its brief carried the check clause learns of a grant only when it is steered to run `check` explicitly, and one launched before the `authorise-crewmate-push` shim existed has none on its PATH until a relaunch through `bin/fm-task-env.sh`, so firstmate's `grant <task-id> push-pr` is the route for it.
A respawn rewrites the record from its own flags, so a grant does not survive one without the matching flag.
The script's header owns the scope list, the record lines, and these limits.

## Captain Preferences (data/captain.md / data/captain-shared.md)

Domain-local preferences for one captain's fleet live locally in each home's `data/captain.md`; it is gitignored and printed in the session-start context digest after `data/projects.md` and optional `data/secondmates.md`.
Before changing it, inspect the current file and rewrite or prune the matching bullet in place; add a new bullet only for a genuinely new durable preference.
Shared captain preferences that apply across secondmate domains live only in the primary home's optional `data/captain-shared.md`.
`secondmate-provisioning` owns its propagation contract, including the required header, read-only secondmate copies, quarantine diagnostics, and the rollout rule that existing homes trim `data/captain.md` by hand after first propagation rather than deleting private content automatically.

## Operational learnings (data/learnings.md)

Fleet-local operational facts and gotchas live locally in `data/learnings.md`; it is gitignored and printed after the captain-preference files in the session-start context digest.
The file is created lazily on first learning and follows the same dated, evidence-backed, curated style as `data/captain.md`: inspect the current file first, then rewrite or prune stale entries instead of appending forever.
There is no shared learnings file by captain decision.

## Task timeline ledger (data/timeline.tsv)

One tab-separated line per finished ship task, recording how long it took from dispatch to merged PR and how long each stage in between took; it is gitignored, append-only, and created lazily on the first teardown after this feature landed.
`bin/fm-teardown.sh` appends the row through `bin/fm-timeline.sh record`, before it removes the records the row is made of and after every refusal gate; a failed write is reported and never blocks cleanup.
`bin/fm-timeline.sh`'s header is the single owner of the column list, of what wall, active and parked time each column means, and of which source fills it.
Each row also records the captain's testing skips as `local_skip`/`ci_skip` and, in `skipped_stages`, which pipeline stages did not run and by whose authority; `bin/fm-crowsnest-tui.mjs`'s `LOCAL_SKIP_STAGES` owns which stages each authority removes, and `tests/fm-timeline.test.sh` fails if the ledger's mirror of that set ever drifts from it.
Read it back with `bin/fm-timeline.sh report [--last N]`, which prints the ledger and, per project, the median launch-to-merge and per-stage times over two comparable windows.
Those medians keep rows that skipped something in their own displayed bucket, so a journey that is faster because it skipped six stages is never folded in and read as an improvement.

## Self-latency ledger (data/latency.tsv)

Firstmate's own response latency, recorded from its own scripts and its already-wired harness hooks rather than from a harness transcript.
It is gitignored, append-only, created lazily on the first recorded event, and holds one tab-separated row per event under a header written when the file is created.
It lives in `data/` and not `state/` for the reason section 2 of `AGENTS.md` gives: this is a durable private fleet record, kept so this week can be compared with last month, not a volatile runtime signal that a teardown or a restart may discard.
`bin/fm-latency-lib.sh`'s header is the single owner of the column list, of the four event kinds, of what each kind fills in, and of the rule that a failed write is a silent no-op and never a non-zero exit from the command being measured.

Where the events come from:

- A `wake` row per drained wake, written by `bin/fm-wake-drain.sh` from the rows it has already printed, so the enqueue epochs that drain otherwise destroys are retained without touching its print-before-delete boundary. Its `reported_epoch_ms` is the crew's own `[t=<epoch>] ` status stamp, whose grammar `bin/fm-classify-lib.sh` owns; a status line written before that stamp existed leaves the cell empty, which is the correct answer rather than a failure.
- A `cmd` row per measured firstmate command, self-timed by the script itself. Today those are `bin/fm-wake-drain.sh`, `bin/fm-send.sh`, `bin/fm-ack.sh`, `bin/fm-peek.sh`, and `bin/fm-watch-arm.sh` under the two action names below.
- A `tool` row per tool call, from the pre-tool hook (`bin/fm-arm-pretool-check.sh`, `docs/arm-pretool-check.md`), and a `turn` row per turn, from the turn-end guard (`bin/fm-turnend-guard.sh`, `docs/turnend-guard.md`). Both are additions to hooks that already fire for every verified primary harness; neither can change what those hooks block, and both record nothing outside a primary home.

What each question the ledger was built to answer is read from:

| Question | Read from |
| --- | --- |
| How long do firstmate's own commands take? | `cmd.duration_ms`, per `action` |
| How long does it think before running one? | `tool.think_ms` |
| How long does draining the queue take? | the `cmd` row for `fm-wake-drain.sh` |
| How long does it think before answering? | `turn.think_ms` and the `tool.think_ms` inside the turn |
| How long until it gets back to a crew? | a `wake` row's `reported_epoch_ms` against the next `cmd` row naming that task |
| Did the answer actually land? | the `exit_code` on that `cmd` row, for `fm-send.sh` |
| How long does triaging an input take? | a `wake` row's `epoch_ms` against the first `cmd` row naming that task |
| How much of a handover is the watcher arm rather than firstmate? | the `cmd` rows for `fm-watch-arm.sh:up`, `fm-watch-arm.sh:up-dormant`, and `fm-watch-arm.sh:wake` |

That last row is why the arm times itself twice.
`state/.watch-cycle-exits.log` already gives the whole reaction time indirectly, as one record's `ended_at` against the next record's `started_at`, and that is how a 22-second median reaction and a continuity gate shut 39% of an active session were first measured.
What it cannot say is whose seconds those were.
`fm-watch-arm.sh:up` is the arm getting supervision live again, from being ready to arm through to a confirmed started watcher or an attached one, which its note names.
A dormant pool member records the same span under `fm-watch-arm.sh:up-dormant`, timed from when its wait for the singleton ended because idling is not arming, and kept a separate action rather than a note because a pool handover and a cold arm are different costs that one median would average into a number describing neither.
`fm-watch-arm.sh:wake` is the arm carrying the wake out, from the watcher exiting with a wake to the arm exiting, which is the moment the harness notifies the model; it contains the lifecycle record, the print, and the queue drain the arm does on the way out.
The two bracket the arm's entire contribution to that gap, so whatever is left over is firstmate thinking.
`bin/fm-watch-arm.sh`'s header owns what each one covers and what it deliberately does not.

Those two hooks are why thinking time is observable at all: the gap between two harness events contains no command execution, so it is model time.
The one thing the ledger cannot see is the duration of a command that is not one of the self-timed scripts above - no harness event fires when a command finishes, and only `claude` publishes a transcript to recover it from - so for an unmeasured command the interval to the next tool event holds execution and thinking together and is recorded as `think_ms` alone.

Read it back with `bin/fm-latency.sh report [--last N]`, which prints the tail of the ledger and then three summaries: the response chain from a crew's report through the queue to firstmate seeing it and acting, model time per tool call and per turn, and the median duration of each measured command with a count of its non-zero exits.
The first two are printed over two comparable windows, recent against before, because a single median says how slow firstmate is and never whether that is improving.
Set `FM_LATENCY_OFF` to any non-empty value to record nothing.

## Secondmate routes (data/secondmates.md)

Persistent secondmate routes live locally in `data/secondmates.md`.
The concise single-line route contract is owned by the [`secondmate-provisioning` skill](../.agents/skills/secondmate-provisioning/SKILL.md#routing-table), including the parser-compatible fields, one-sentence summary requirement, `home:` pointer to the seeded charter, and limit on extra registry prose.
`fm-home-seed.sh validate` refuses duplicate ids, duplicate homes, and nested or overlapping homes.
The main first mate routes by reading those scopes with judgment; the project list is provisioning data, not exclusive ownership.
Use `fm-home-seed.sh <id> - {<project>...|--no-projects}` to lease a fresh firstmate worktree for the secondmate home.
Use the deliberate `--no-projects` signal only for a firstmate-repo domain that needs no separate project clones.
It cannot be combined with a project list, and omitting both still fails loudly.
A project-less seed requires no existing project clones or `data/projects.md` entries in the home, so it refuses a populated-home conversion without changing that home.
A preexisting project-bearing charter is also refused until it is re-scaffolded with `--no-projects` or removed.
The lease is held under the secondmate id until explicit retirement or seed rollback returns it, so normal restarts do not free or recycle the home.
Teardown of a leased home fails closed if `treehouse return` cannot release the lease; plain-clone homes with no treehouse pool slot are removed directly.
Secondmate routes cover `no-mistakes` and `direct-PR` projects; `local-only` projects remain main-firstmate work.
For `no-mistakes` projects, seeding initializes only projects newly cloned into a secondmate home and refuses to mutate a preexisting clone that is not already initialized.
After creating a secondmate, move existing main-backlog queued items that you have judged in-scope with `fm-backlog-handoff.sh <secondmate-id> <item-key>...`; it is idempotent and refuses In flight, Done, or non-secondmate homes.
Set `FM_SECONDMATE_CHARTER` to seed from inline charter text when no filled charter brief exists; set `FM_SECONDMATE_SCOPE` when the routing scope should differ from the charter text.
The seeded home's `data/charter.md` owns the standard secondmate lifecycle and escalation contract; the route file points to it through the existing `home:` field instead of adding another pointer.
Each seed writes an `.fm-secondmate-home` identity marker at the home root.
The tracked root `.gitignore` ignores that marker, so validation can read it without making a freshly seeded home appear dirty to porcelain-based safety checks.
This does not relax protection for any other untracked file.
An existing linked-worktree home that predates this rule advances through its marker-only state during its next bootstrap or spawn local sync, after which Git ignores the marker normally.
A standalone-clone home cannot receive a primary-local commit through that no-fetch sync, so it receives the rule through `/updatefirstmate`'s origin refresh instead.

## FM_HOME

`FM_HOME` selects the operational home for one firstmate instance.
When it is unset, most scripts use the repo root as the home; when it is set, scripts still run from this repo's `bin/`, but `state/`, `data/`, `config/`, and `projects/` come from `$FM_HOME`.
`FM_ROOT_OVERRIDE` overrides the firstmate repo root used by scripts, including the primary checkout watched by the worktree-tangle guard.
When `FM_HOME` is unset, it also behaves as the old whole-root override.
`bin/fm-send.sh` is intentionally stricter than that general fallback: it requires `FM_HOME` to be set before resolving a target, so operator steers cannot silently resolve against the wrong home.
`FM_STATE_OVERRIDE`, `FM_DATA_OVERRIDE`, `FM_PROJECTS_OVERRIDE`, and `FM_CONFIG_OVERRIDE` override individual operational directories for tests and specialized harness setup.
For the herdr backend, `FM_HOME` also determines the workspace label used by the adapter.
For the zellij backend, `FM_HOME` does not split containers, but it determines the readable home prefix embedded in visible tab titles; use `FM_ZELLIJ_SESSION` when a separate zellij session is needed.
The full zellij home label also includes a short hash of the resolved `FM_ROOT` path.
For the cmux backend, `FM_CONFIG_OVERRIDE` overrides where `config/cmux-socket-password` is read from, while `FM_HOME` determines the default config path and readable home prefix embedded in workspace titles.
The full cmux home label also includes a short hash of the resolved `FM_ROOT` path, and there is no per-home container split.

## Harness support

claude, codex, opencode, pi, and grok are all empirically verified; new harnesses get verified through a supervised trial task before joining the set.
The verified adapter knowledge - busy signatures, interrupt and exit commands, skill-invocation syntax, and per-harness quirks - lives in [`.agents/skills/harness-adapters/SKILL.md`](../.agents/skills/harness-adapters/SKILL.md).
Launch mechanics, including the verified command templates, live in [`bin/fm-spawn.sh`](../bin/fm-spawn.sh).
Primary-session turn-end guard integrations for verified harnesses are tracked as repo-level hook files and documented in [`docs/turnend-guard.md`](turnend-guard.md).
Primary-session watcher wake protocols are rendered at session start by [`bin/fm-supervision-instructions.sh`](../bin/fm-supervision-instructions.sh) from [`docs/supervision-protocols/`](supervision-protocols/).
Claude and Grok use background-notify cycles, Codex uses a wake relay that queues each wake into the session, Pi uses its two tracked primary extensions, and OpenCode uses its TUI plugin.
`config/crew-harness` is a local, gitignored file containing one adapter name for crewmate and scout launches.
When it is absent or contains `default`, crewmates mirror the firstmate's own harness.
`config/secondmate-harness` is a separate local, gitignored file containing the adapter the primary uses to launch secondmate agents, optionally followed by model and effort tokens on the same line.
The first non-empty, non-comment line is parsed as `<harness> [<model>] [<effort>]`.
A bare `<harness>` preserves the previous behavior: harness only, with no model or effort launch flag.
When the harness token is absent or `default`, secondmate launch falls back through `config/crew-harness` and then the primary's own harness, and no model or effort is read from that file.
`fm-harness.sh secondmate-model` and `fm-harness.sh secondmate-effort` expose only the optional tokens from `config/secondmate-harness`; `config/crew-harness` remains a bare adapter-name file.
An explicit harness argument to `fm-spawn.sh` still overrides either config file for that spawn only.
An explicit `--model` or `--effort` overrides the matching token from `config/secondmate-harness`; an explicit harness or raw launch command starts with clean model and effort defaults unless those flags are also passed.
When `config/crew-dispatch.json` exists, crewmate and scout spawns require an explicit resolved harness instead of automatically falling back to `config/crew-harness`.
The inherited-local-material contract is owned by `secondmate-provisioning`; for harness behavior, its propagated config items make a secondmate's own crewmates, dispatch profiles, and backlog backend use the primary values.
`config/secondmate-harness` is not inherited because secondmates do not launch secondmates.
For grok, `fm-spawn.sh` installs one firstmate-owned global turn-end hook under `$GROK_HOME/hooks/`, or `~/.grok/hooks/` when `GROK_HOME` is unset, and drops a per-task `.fm-grok-turnend` pointer in the worktree, with teardown removing the task token and pointer.
For Pi secondmate launches, `fm-spawn.sh` starts Pi with `-e` pointed at the secondmate home's own tracked `.pi/extensions/fm-primary-pi-watch.ts` and `.pi/extensions/fm-primary-turnend-guard.ts`, both already present from the secondmate home's git worktree.

## Crew dispatch profiles (config/crew-dispatch.json)

`config/crew-dispatch.json` is an optional local, gitignored file containing natural-language rules that firstmate reads before dispatching a crewmate or scout.
The shell scripts do not match those rules; firstmate chooses the best matching rule with judgment, resolves that rule directly or through a supported selector, and passes only concrete `--harness`, `--model`, and `--effort` flags to `fm-spawn.sh`.
When the file exists, `fm-spawn.sh` enforces that contract by refusing crewmate and scout spawns that lack an explicit harness (`--harness`, a positional adapter, or a raw launch command).
Batch spawns satisfy the same requirement with a shared `--harness`.
Secondmate spawns are exempt and still resolve through `config/secondmate-harness` and its optional model and effort tokens.
This section is the single owner of the canonical schema and its per-field semantics; `AGENTS.md` section 4 keeps only the dispatch procedure and points here.

```json
{
  "rules": [
    {
      "when": "<natural-language condition describing a kind of task>",
      "use": [
        { "harness": "<adapter>", "model": "<optional model>", "effort": "<low|medium|high|xhigh|max, optional>" }
      ],
      "select": "<optional strategy>",
      "why": "<optional rationale that helps firstmate choose>"
    }
  ],
  "default": { "harness": "<adapter>", "model": "<optional model>", "effort": "<optional effort>" }
}
```

Per rule, `when` and `use` are required.
`use` may be a single profile object or an ordered array of profile objects; the single-object form stays fully backward-compatible, and every profile needs `harness`.
`use.model`, `use.effort`, and `why` are optional.
`select` is optional and currently supports `quota-balanced`.
Absent `select` means use the first array element, or the only object in the single-object form; the first array element is the deterministic tie-break and the ultimate fallback.
`default` is optional.
An omitted model or effort means the selected harness uses its own default for that axis.
If a selected profile carries an effort value the chosen harness does not accept, `fm-spawn.sh` records the requested `effort=` in task meta for traceability but omits the launch flag, and bootstrap reports the invalid harness/effort pair as a `CREW_DISPATCH` diagnostic when it is visible in the file.
`quota-balanced` selection is deterministic and implemented by `bin/fm-dispatch-select.sh`, whose header owns the general-window rules, the 20 point stale-clear freshness margin, vendor-availability handling, and the degrade-to-first-element fallbacks; quota trouble never blocks dispatch.
See [`docs/examples/crew-dispatch.json`](examples/crew-dispatch.json) for a starting point to copy into local `config/crew-dispatch.json`.
When the file exists, bootstrap validates it with `jq`.
Valid files stay silent by default; with `FM_BOOTSTRAP_VERBOSE_FACTS=1`, bootstrap emits `BOOTSTRAP_INFO: crew dispatch active config/crew-dispatch.json` plus one `BOOTSTRAP_INFO:` fact per rule and default profile.
Malformed JSON, an unverified harness, a malformed array profile, an unknown `select`, or an effort value unsupported by that harness is reported as `CREW_DISPATCH: invalid config/crew-dispatch.json - ...`; missing `jq` is reported through the normal `MISSING: jq` install-consent flow.
If no dispatch rule fits, firstmate uses the dispatch profile `default` when present, then falls back to `config/crew-harness`.
Because the spawn backstop is gated by file presence, any fallback path after a missing match, validation error, or missing `jq` still passes a resolved harness explicitly until the file is fixed or removed.
Secondmate homes inherit this file from the primary, so a secondmate's own crewmates apply the same dispatch profile behavior.

## Toolchain

On session start the first mate detects what its required toolchain is missing or too old and lists each problem with either an exact install command or manual instructions.
It installs automatically supported tools only after you say go; manual-only tools remain for you to install from the printed instructions.
Required tools come in two parts: a universal toolchain every home needs regardless of backend, and a per-backend delta that follows the runtime backend actually resolved for this home.
The universal toolchain is node, git, gh with GitHub auth via `gh auth login`, no-mistakes v1.31.2 or newer, gh-axi, chrome-devtools-axi, lavish-axi, compatible tasks-axi per "Backlog backend" above, and quota-axi.
This section is the single owner of that universal toolchain list; backend guides' prerequisites point here and add only their backend-specific tools.
In that list, no-mistakes runs the validation pipeline, gh-axi, chrome-devtools-axi, and lavish-axi cover GitHub, browser, and rich-review operations, and tasks-axi plus quota-axi back backlog mutations and quota-balanced dispatch.
The per-backend delta is required only for the backend resolved from `FM_BACKEND`, then `config/backend`, then runtime auto-detection, then default `tmux`, so a home is never told to install a tool an inactive backend or feature would need.
That delta is owned in code by `fm_backend_required_tools` in `bin/fm-backend.sh`: the resolved backend's own session-provider CLI (`tmux`, `herdr`, `zellij`, `orca`, or `cmux`), `jq` for the JSON-emitting experimental adapters (`herdr`, `zellij`, `cmux`) whose spawn and liveness paths parse the backend's JSON output, and the `treehouse` worktree provider for every session-provider-only backend (`tmux`, `herdr`, `zellij`, `cmux`).
Backend tool availability uses the adapter's own executable resolver, so bootstrap and spawn agree on supported non-`PATH` locations such as cmux's bundled CLI.
An unknown resolved backend emits `BACKEND_INVALID` and blocks dispatch instead of silently dropping its dependency delta or falling back to tmux.
Orca provides both the task worktree and terminal endpoint (see "Runtime backend" above), so `backend=orca` requires only `orca` on top of the universal toolchain and skips both `treehouse` and every other backend's session CLI.
A herdr, zellij, or cmux home is therefore never told `tmux` is missing, and the `treehouse` durable-lease upgrade check runs only for the backends that actually use treehouse.
When `config/crew-dispatch.json` exists, bootstrap also requires `jq` for dispatch profile validation.
When X mode is opted in, bootstrap also requires `curl` and `jq` before arming the relay poll shim.
`tasks-axi` and `quota-axi` are required bootstrap tools in every profile, the same class as `lavish-axi`.
An absent or incompatible `tasks-axi` reports `MISSING: tasks-axi (install: npm install -g tasks-axi)`; when `config/backlog-backend` is not `manual` and compatible `tasks-axi` is on `PATH`, bootstrap stays silent and firstmate uses its verbs for routine backlog mutations, otherwise it hand-edits `data/backlog.md` until installation is approved and completed.
An absent `quota-axi` reports `MISSING: quota-axi (install: npm install -g quota-axi)`; `bin/fm-dispatch-select.sh` still degrades to the first profile at runtime when quota data is unavailable.
When `no-mistakes` is installed but its shared daemon is down, bootstrap reports `NO_MISTAKES_DAEMON: not running (start: no-mistakes daemon start)`, because every ship task's validation pipeline needs that daemon.
The probe is detection only: bootstrap never starts or restarts the daemon itself, since one instance serves every lane and home and restarting it would kill other lanes' in-flight pipeline runs.
It stays silent when the daemon is up or when the binary is absent entirely (the `MISSING: no-mistakes` line above already owns that case).
On a host with `timeout`, `gtimeout`, or `perl` the probe is bounded by `FM_BOOTSTRAP_NM_DAEMON_TIMEOUT` seconds (default 5) so it cannot slow session start; a host with none of the three runs it unwrapped, which `bin/fm-bounded-lib.sh` owns as the deliberate fallback.
Bootstrap also reports a `TANGLE:` line when `FM_ROOT` is on a named non-default branch; follow the printed checkout remediation rather than treating it as an installable tool problem.
In a read-only session that did not get the fleet lock, the same line is advisory and omits the checkout command.
The locked session-start bootstrap step also runs a best-effort project clone refresh through `fm-fleet-sync.sh`.
It emits `FLEET_SYNC:` for skipped refreshes that may matter, recovered self-heals, and `STUCK:` alarms.
Normal completed runs keep local-only and no-origin skips silent.
If bootstrap kills a timed-out refresh, it replays any completed `fm-fleet-sync.sh` output before the aggregate timeout skip so no finished result is lost.
A killed refresh (or a teardown process kill) can leave an orphaned `.git/packed-refs.lock` in a clone, which makes the next refresh's fetch fail with Git's `Unable to create '...packed-refs.lock': File exists`.
On that signature only, `fm-fleet-sync.sh` retries the fetch with a bounded wait for the lock to self-clear, then removes the lock and retries once more only when it can prove the lock stale, exactly like the `fm-teardown.sh` `index.lock` recovery.
It never removes a live lock, leaves any other failure shape untouched, and prints every wait, retry, and removal to stderr plus a one-line `recovered:` summary to stdout on success so that this session-start relay still surfaces the recovery.
The locked session-start bootstrap step also runs the guarded local secondmate sync for recorded live secondmate homes, then propagates declared inherited local material into each validated live home.
It emits `SECONDMATE_SYNC:` only when a home was skipped for an actionable sync reason, inheritance failed, or a divergent shared captain-preference copy was quarantined.
When a running home advances and its loaded instruction surface (`AGENTS.md`, `bin/`, or `.agents/skills/`) changed, bootstrap sends the re-read nudge itself through the stable `fm-<id>` selector and reports the exact completed send as `BOOTSTRAP_INFO:`.
If that send fails, bootstrap keeps an idempotent retry marker and emits `NUDGE_SECONDMATES:` with the failure reason.
The same bootstrap run emits `SECONDMATE_LIVENESS:` only when a live secondmate endpoint is skipped or respawn fails; already-live and successfully respawned endpoints are handled silently.
For a mid-session inherited local-material edit where tracked-file sync and reread nudges are not needed, run `bin/fm-config-push.sh`.
It uses the same live secondmate discovery and propagation helper as bootstrap, prints each live home's `crew-dispatch.json`, `crew-harness`, `backlog-backend`, `statusline-base`, and `data/captain-shared.md` result as `pushed`, `unchanged`, `skipped`, or `error`, and exits non-zero only for real propagation errors.
That live discovery starts from `state/*.meta` records with `kind=secondmate`; `data/secondmates.md` only backfills `home=` for older or incomplete meta records.
Skipped items, such as a destination checkout that does not yet gitignore the item, are visible warnings but not hard failures.

## X mode (.env)

X mode lets a firstmate instance answer public `@myfirstmate` mentions and act on normal reversible mention requests through firstmate's normal lifecycle.
It is off unless the firstmate home's gitignored `.env` contains a non-empty `FMX_PAIRING_TOKEN`.
The pairing token both identifies the relay tenant and records opt-in consent for autonomous public replies and eligible lifecycle actions.
Destructive, irreversible, or security-sensitive asks are flagged for trusted-channel confirmation instead of being executed from a public mention.
The relay uses owner-only routing: a mention delivered to a home is from that home's owner/captain, while parent-thread context may still include other public accounts.
`FMX_RELAY_URL` is optional and defaults to `https://myfirstmate.io`, mainly for developers pointing at a local relay.
For direct client invocations, environment values override `.env`; bootstrap activation still keys off `.env` presence so watcher artifacts are explicit local opt-in state.
`FMX_ENV_FILE` can point direct poll/reply client invocations at another `.env`-style file, but it does not change bootstrap activation.

The locked session-start bootstrap step turns the token into local generated state.
It writes `state/x-watch.check.sh`, a byte-static identity shim for `bin/fm-x-poll.sh`, and `config/x-mode.env`, which exports `FM_CHECK_INTERVAL=30` for watcher processes in that home.
The watcher accepts the shim only when its bytes match the expected generated content, then invokes the trusted repository poll script directly instead of executing state-file source.
This section is the single owner of the X-mode cadence contract: an X instance polls every 30 seconds instead of the default 300, only an X instance speeds up because a non-X home has no `config/x-mode.env`, and the session-start supervision operating block includes the cadence instruction when that file exists.
The active primary-harness supervision protocol owns how that sourced cadence reaches the watcher process.
Because `bin/fm-watch.sh` reads `FM_CHECK_INTERVAL` only at process start, a cadence transition - opt-in while a watcher is already running, or opt-out - is applied by restarting the home-scoped watcher through the emitted harness protocol; bootstrap deliberately never restarts the watcher itself.
While away mode is active the daemon owns the watcher and its default cadence applies; away-mode X cadence is a deferred follow-up.
When the token is removed or empty, the next locked session-start bootstrap step removes those artifacts.
Steady-state off is silent and writes nothing.
X mode remains additive to non-X lifecycle behavior: homes without the generated artifacts keep the default watcher cadence and do not run the X poll.
Its request handling remains in X-specific `bin/` scripts and the `fmx-respond` skill, while the watcher owns authenticated dispatch from the generated local identity shim.

`bin/fm-x-poll.sh` calls `GET /connector/poll` with `Authorization: Bearer <FMX_PAIRING_TOKEN>`.
HTTP 204 is silent.
A newly offered pending mention with non-empty `text` is stored at `state/x-inbox/<request_id>.json` and wakes firstmate exactly once with `x-mention <request_id>`.
The poll atomically claims `state/x-context/<request_id>.offered.json` before emitting that wake, and subsequent offers of the same request stay silent even after the inbox is drained following an answer or dismiss.
Offer markers share the context registry's bounded seven-day retention, so losing or expiring the local marker lets a relay offer wake firstmate again.
The full relay object is preserved, including `in_reply_to: {author_handle, text}` when the mention is a reply in a conversation or `null` for fresh mentions.
At the same time the poll records a durable per-request reply context at `state/x-context/<request_id>.json` (`{request_id, platform, reply_max_chars, recorded_at}`) from the same authoritative relay payload, best-effort and keyed by `request_id` so concurrent requests never overwrite each other; it survives the inbox cleanup that follows the acknowledgement, so a delayed follow-up can recover the original platform and split budget even with no task link.
`recorded_at` begins as the locally observed first-seen Unix epoch and remains unchanged when the same request is polled again.
A successful live initial answer refreshes it to the time that the relay establishes the follow-up binding; dry-runs, failed answers, and follow-ups do not refresh it.
Configured polls prune records beyond the local follow-up window, capped at the relay's seven-day window; legacy or malformed records fall back to their file modification time so they cannot remain indefinitely.
The record is written only when a platform or explicit budget is actually known, so an unknown-platform mention leaves no useless entry.
The `fmx-respond` skill decides whether the stashed mention is an actionable request, a question, or a pure acknowledgment.
Actionable reversible requests are run through intake, backlog, dispatch, investigation, or ship flow as appropriate.
If the work completes in that turn, the public reply reports the outcome.
If the request spawns a longer-running task, firstmate posts an acknowledgement through the normal answer endpoint, links the task to the mention with `bin/fm-x-link.sh`, and posts up to three completion follow-ups on genuine milestones, always finishing with a `--final` one when the task reaches a terminal state.
That link stores optional reply-platform context so Discord-originated follow-ups keep Discord's larger message budget after the inbox file has been drained.
Platform/budget resolution is layered and independent of the task link: a per-axis `FMX_REPLY_PLATFORM` / `FMX_REPLY_MAX_CHARS` override (how `bin/fm-x-followup.sh` passes a recorded link's context) wins.
For either axis without an override, `bin/fm-x-lib.sh:fmx_resolve_reply_context` owns the source order: the durable per-request registry is consulted first, then the still-present inbox payload, then - for a follow-up posted live by request_id - an authoritative relay lookup via `POST /connector/request-context` (`{request_id}` in, `{platform, reply_max_chars}` back).
This is what keeps a delayed request-id follow-up on the original platform's budget even after the inbox is drained and with no task link surviving; the relay step is confined to the live follow-up path so the answer path and every dry-run stay network-free.
`bin/fm-x-link.sh` follows the same ordering when recording a fresh link's context and requires `jq`; its request-context lookup is best-effort: no token or `curl`; a non-2xx response; an unresolved response; or a relay version without that endpoint leaves the context unknown.
In that case the link is still recorded but `bin/fm-x-link.sh` prints a loud warning; and when either a follow-up's platform or explicit budget cannot be authoritatively resolved from any source, `bin/fm-x-reply.sh` refuses it (fail-safe exit 8) rather than posting with a local default - firstmate holds and retries it once both values are recoverable.
Fresh links start with `x_followups=0` and the current timestamp; when relinking the same relay request onto a successor task, pass paired `--carry-count <n> --carry-ts <epoch>` flags plus any prior `x_platform=` and `x_reply_max_chars=` as `--carry-platform <x|discord> --carry-max <n>` so the successor preserves the already-consumed follow-up count, original 7-day window, and reply split budget.
Pure acknowledgments or mentions with nothing to answer are dismissed through `bin/fm-x-dismiss.sh` before the local inbox file is cleared.
Dismiss sends `POST /connector/dismiss` with `{request_id}`, posts no text, and tells the relay to drop the request instead of re-offering it or falling back to an offline auto-reply; on success it clears that request's durable reply-context record, while the separate offer marker remains for its bounded retention so a brief relay re-offer stays silent.
Relay auth or config problems are reported once as `x-mode-error ...` until recovery.
A failed durable offer claim is likewise reported once as `x-mode-error cannot record mention offer` and remains deduplicated through quiet no-pending polls until a later offer confirms an existing valid marker or claims a new one.
Live replies are posted by `bin/fm-x-reply.sh`, which sends `POST /connector/answer` with `{request_id,text}` for one-message replies.
Add `--image <path>` to attach one local PNG, JPEG, GIF, WebP, BMP, or TIFF as `{media_type,data_base64}` in the relay's optional `image` object.
Completion follow-ups use `bin/fm-x-followup.sh`, which checks the local `state/<id>.meta` link and sends the same payload shape through `POST /connector/followup` by calling `bin/fm-x-reply.sh --followup`, up to three times per link within the window.
Add `--image <path>` there too when a completion follow-up should carry an image.
A successful post increments the local `x_followups=` counter and keeps the link, unless `--final` was passed or the new count reaches the cap, in which case the link is cleared instead; a failed post leaves the link and counter untouched so it can be retried.
The relay itself rejects a follow-up past its own cap or window with HTTP 409 and may include `{"error":"followup_unavailable"}` in the response body; the client surfaces any follow-up 409 as a distinguishable exit code and uses the body marker only for a sharper diagnostic.
`fm-x-followup.sh` treats that exit exactly like a locally-detected expiry - clearing the link and skipping quietly rather than retrying - so an older single-follow-up relay or an already-exhausted binding degrades gracefully.
It treats `fm-x-reply.sh`'s fail-safe refusal (exit 8: platform or explicit budget unresolved) differently: that is a retryable hold, so the link is KEPT and the follow-up is retried once both values can be recovered, never posted with a local default.
Past-window relay rejections are only guaranteed while the expired binding row still exists on the relay side; after its cleanup sweep, a very-late follow-up call may instead see a benign no-op 200, which is why the local window and cap pruning remains the primary guard.
Reply splitting is platform-aware: an explicit relay platform field (`reply_platform`, `platform`, `target_platform`, `source_platform`, or `provider`) wins, otherwise a legacy `tweet_id` beginning with `discord:` selects Discord and a numeric `tweet_id` selects X.
An explicit relay limit field (`reply_max_chars`, `reply_max_characters`, `message_max_chars`, `message_limit`, or `max_chars`) wins over the platform defaults.
If the reply exceeds the selected budget, the client splits it into a numbered thread on fenced-code, paragraph, line, and word boundaries and sends `{request_id,text,texts}`, where `texts` is the ordered chunk list and `text` remains the first chunk for older relays.
When `--image <path>` is present on a split reply, the image rides the first/opener message and later chunks stay text-only.
`FMX_X_REPLY_MAX_CHARS` defaults to 280 and clamps to a minimum of 50; `FMX_DISCORD_REPLY_MAX_CHARS` defaults to 1900, clamps to a minimum of 50, and resets values above Discord's 2000-character limit back to 1900.
`FMX_X_THREAD_MAX` defaults to 25 and caps oversized reply threads for every platform, marking the last retained message with an ellipsis when truncation is needed.
`FMX_FOLLOWUP_MAX_AGE_SECS` defaults to 604800 (7 days) and controls the local completion follow-up window; `FMX_FOLLOWUP_MAX_COUNT` defaults to 3 and controls the local follow-up cap.

Set `FMX_DRY_RUN` to preview replies and dismissals without posting.
Truthy means anything except unset, empty, `0`, `false`, `no`, or `off`; an explicit environment value wins over `.env`.
In dry-run, `fm-x-reply.sh` records the would-be payload to `state/x-outbox/<request_id>.json`, including `texts` for a thread and an `endpoint` marker for follow-up previews, prints a `DRY RUN` summary to stderr, echoes the `request_id`, and exits 0.
When an image is attached, the dry-run record uses compact `{media_type, bytes, source_path}` metadata instead of writing the base64 bytes.
In dry-run, `fm-x-dismiss.sh` records `{request_id, endpoint:"dismiss"}` to the same outbox path, prints a `DRY RUN` summary, echoes the `request_id`, and exits 0.
The live answer and follow-up bodies intentionally stay the same shape, including optional `image`; the relay distinguishes them by endpoint, and dismiss stays `{request_id}`.
These paths need `jq` to build the JSON payload, but they run before token and network checks, so they need neither `FMX_PAIRING_TOKEN` nor `curl`.

## Environment variables

Runtime tuning via environment variables (defaults shown):

```sh
FM_HOME=                 # optional operational home for most scripts, unset means this repo root; fm-send requires it explicitly
FM_ROOT_OVERRIDE=        # override firstmate repo root, tangle-guard target, and zellij/cmux home-title hash; also legacy whole-root override when FM_HOME is unset
FM_STATE_OVERRIDE=       # alternate state dir, mainly for tests
FM_DATA_OVERRIDE=        # alternate data dir, mainly for tests
FM_PROJECTS_OVERRIDE=    # alternate projects dir, mainly for tests
FM_CONFIG_OVERRIDE=      # alternate config dir, mainly for tests
FM_BACKEND=             # optional runtime backend override for new spawns; tmux/herdr/zellij/orca/cmux support ship/scout spawns, codex-app is not accepted
HERDR_SESSION=default  # herdr-only: named session for normal backend ops; not enough for destructive cleanup (docs/herdr-backend.md)
FM_BACKEND_HERDR_COMPOSER_LINES=20  # herdr-only: tail lines scanned by composer-state guard/fallback paths; idle-baseline submit confirmation uses agent-state
FM_BACKEND_HERDR_IDLE_RE='^Type a message\.\.\.$'  # herdr-only: empty-composer placeholder regex after shared ghost extraction plus border and prompt stripping
FM_BACKEND_HERDR_BARE_PROMPT_RE='^[❯›]'  # herdr-only: verified agent glyphs recognized as an UNBORDERED (bare) composer row, e.g. claude's ❯ or codex's ›; shell glyphs remain unknown rather than empty, and de-emphasised ghost/placeholder text (dim or dark-truecolor) after an agent prompt reads empty via the shared fm_composer_strip_ghost (docs/herdr-backend.md "Incident (2026-07-08)", "Incident (2026-07-10)")
FM_BACKEND_HERDR_PI_COMPOSER_MAX_LINES=8  # herdr-only: maximum rows admitted between Pi's native-identity-corroborated separator pair; taller or ambiguous candidates stay unknown (docs/herdr-backend.md "Incident (2026-07-14)")
FM_BACKEND_HERDR_SUBMIT_POLLS=6  # herdr-only: agent-state samples spread across each Enter attempt's budget when confirming a submit (docs/herdr-backend.md "Native agent-state submit confirmation")
FM_BACKEND_HERDR_SUBMIT_MIN_SLEEP=0.6  # herdr-only: minimum per-Enter confirmation budget before polling agent-state after an idle baseline
FM_BACKEND_ORCA_COMPOSER_LINES=200  # orca-only: terminal-read lines scanned to locate the composer row for submit verification
FM_BACKEND_ORCA_IDLE_RE='^Type a message\.\.\.$'  # orca-only: empty-composer placeholder regex after border/prompt stripping
FM_ZELLIJ_SESSION=firstmate  # zellij-only: named session for normal backend ops and test isolation (docs/zellij-backend.md)
FM_BACKEND_CMUX_COMPOSER_LINES=20  # cmux-only: tail lines scanned to locate the composer row for submit verification
FM_BACKEND_CMUX_IDLE_RE='^Type a message\.\.\.$'  # cmux-only: empty-composer placeholder regex after border/prompt stripping
CMUX_SOCKET_PASSWORD=   # cmux-only: socket password fallback when config/cmux-socket-password is absent (docs/cmux-backend.md)
FM_STATUSLINE_BASE=     # the base status-line command bin/fm-statusline.sh composes above its fleet line; outranks config/statusline-base and the user-level fallback, "none" opts out entirely, and it is how fm-spawn.sh carries an explicit setting into a task worktree (see "Status-line composition" above)
FM_STATUSLINE_RIGHT_MARGIN=4  # columns bin/fm-statusline.sh holds back from $COLUMNS when right-aligning the watcher-pool strip, because Claude Code draws the status line inside a padded footer box and truncates anything wider; the default is measured, not assumed (see "The right margin" above)
FM_STATUSLINE_COMPOSING=  # set to 1 by bin/fm-statusline.sh across the base command it runs; when already set it skips base resolution, so a user-level status line naming that script cannot recurse (see "Status-line composition" above)
FM_SESSION_START_STATUS_TAIL=5   # state/*.status lines printed per task in the session-start digest
FM_BOOTSTRAP_DETECT_ONLY=0   # internal/read-only session-start mode: skip bootstrap's mutating sweeps and print advisory TANGLE wording
FM_GUARD_READ_ONLY=0    # internal/read-only guard mode: keep alarms but suppress drain, supervision repair, and checkout repair commands
FM_GUARD_CONTINUE_LINE='This is a supervision warning only; the guarded operation WILL still run.'   # banner continuation line; fm-send.sh overrides it to name the requested message specifically
FM_POLL=15              # seconds between watcher poll cycles
FM_HEARTBEAT=600        # base seconds between heartbeat scans; no-change heartbeats are absorbed while idle
FM_HEARTBEAT_MAX=7200   # heartbeat backoff cap
FM_CHECK_INTERVAL=300   # seconds between slow checks (authenticated merge polls, custom checks, or X-mode dispatch)
FM_CHECK_TIMEOUT=30     # seconds allowed per slow check script
FM_CODEX_WATCH_CHECKPOINT=180   # seconds per foreground watcher checkpoint in Codex primary supervision
FM_CREW_STATE_NM_TIMEOUT=10   # seconds allowed per no-mistakes query inside fm-crew-state.sh
FM_CREW_STATE_RUNS_LIMIT=200  # recent no-mistakes runs rows scanned when cross-branch attribution falls back from axi status
FM_CREW_STATE_BIN=bin/fm-crew-state.sh   # test override for the current-state reader used by working/paused watcher triage and by the stalled-validation sweep
FM_NM_STALL_SECS=10800  # seconds a no-mistakes step may go unchanged across observations before bin/fm-nm-stall.sh reports it as stopped advancing; `bin/fm-nm-stall.sh --threshold` prints the effective value and docs/turnend-guard.md owns the measurement behind the default
FM_NM_STALL_INTERVAL=600   # seconds between the watcher's stalled-validation sweeps
FM_RELEASE_WATCH_INTERVAL=300   # seconds between the watcher's failed-release sweeps (bin/fm-release-watch.sh)
FM_RELEASE_WATCH_TIMEOUT=60     # seconds bounding one failed-release sweep
FM_NM_STALL_READ_TIMEOUT=20   # seconds allowed per current-state read inside one stalled-validation sweep
FM_NM_STALL_MAX_READS=4   # tasks read per stalled-validation sweep; the sweep rotates round-robin from a durable cursor, so a fleet larger than this budget is still covered across successive sweeps
FM_NM_STALL_TIMEOUT=10  # seconds bounding the turn-end guard's read of the stalled-validation records; an expiry is reported, never treated as an all-clear
FM_NM_STALL_NOW=      # test hook: freeze the clock bin/fm-nm-stall.sh measures observation spans against
FM_PR_GH_TIMEOUT=15     # seconds bounding fm-pr-lib.sh's GitHub base-branch read, the one owner of which branch a PR targets
FMX_PAIRING_TOKEN=      # X mode pairing token; .env opt-in authorizes replies and eligible lifecycle actions
FMX_RELAY_URL=https://myfirstmate.io   # optional X relay override, mainly for local relay development
FMX_ENV_FILE=           # optional alternate .env file for direct X client invocations; bootstrap still checks $FM_HOME/.env
FMX_DRY_RUN=            # truthy previews X replies and dismissals to state/x-outbox/ without posting or requiring a token
FMX_X_REPLY_MAX_CHARS=280   # X reply per-message split budget; values below 50 clamp to 50
FMX_DISCORD_REPLY_MAX_CHARS=1900   # Discord reply per-message split budget; values below 50 clamp to 50, values above 2000 reset to 1900
FMX_X_THREAD_MAX=25     # maximum messages in one auto-split reply thread
FMX_FOLLOWUP_MAX_AGE_SECS=604800   # local window for posting X-mode completion follow-ups (7 days)
FMX_FOLLOWUP_MAX_COUNT=3   # local cap on X-mode completion follow-ups per linked mention
FM_LOCK_STALE_AFTER=2   # seconds before dead-pid lock records can be reclaimed; mid-acquire locks keep at least 2s grace
FM_GUARD_GRACE=300      # seconds before guard warnings, arm health checks, and the primary turn-end guard treat a watcher beacon as stale
FM_ARM_CONFIRM_TIMEOUT=10   # seconds fm-watch-arm waits to confirm a fresh watcher before reporting FAILED
FM_ARM_ATTACH_POLL=0.5  # seconds between checks while fm-watch-arm is attached to an existing healthy watcher cycle
FM_OPENCODE_ARM_READY_TIMEOUT_MS=12000   # milliseconds the OpenCode primary watcher plugin waits for an arm attempt to report started, healthy, wake, or failure
FM_PI_ARM_READY_TIMEOUT_MS=12000   # milliseconds the Pi watcher extension waits for a successor arm to report started or attached
FM_WATCH_ARM_RETIRE_TIMEOUT_MS=1000   # milliseconds Pi/OpenCode wait for an unready successor arm to exit before abandoning retries
FM_WATCH_REARM_RETRY_BASE_MS=250   # Pi/OpenCode adapter base delay for continuity restoration retries
FM_WATCH_REARM_RETRY_MAX_MS=4000   # Pi/OpenCode adapter cap for exponential continuity retry delay
FM_WATCH_REARM_RETRY_LIMIT=5   # Pi/OpenCode adapter launch-failure retries before surfacing restoration failure
FM_WATCH_CYCLE_LOG_MAX_BYTES=262144   # size cap for the arm-owned watcher lifecycle ledger
FM_WATCH_CYCLE_LOG_KEEP_LINES=1000   # newest complete lifecycle rows considered when the ledger is capped
FM_WATCHER_STALE_GRACE=300   # defaults to FM_GUARD_GRACE; seconds a live watcher lock may have a stale beacon before re-arm errors
FM_SIGNAL_GRACE=30      # seconds to coalesce nearby status and turn-end signals into one wake
FM_CAPTAIN_RE='done:|needs-decision:|blocked:|failed:|PR ready|checks green|ready in branch|merged'   # status regex that makes watcher and daemon signal/stale/scan output captain-relevant
FM_CLASSIFY_PAUSED_VERB=paused     # leading status verb for a declared external wait; excluded from FM_CAPTAIN_RE and distinct from blocked
FM_STALE_ESCALATE_SECS=240         # idle seconds before a provably-working stale pane escalates; stale panes whose crew is not provably working surface immediately unless they declare the pause verb
FM_RUN_QUIET_SECS=600              # seconds a running pipeline step may go without output before the wedge escalation stops treating its run as active; the CI step waiting on checks is exempt (bin/fm-classify-lib.sh crew_run_is_active)
FM_RUN_ACTIVITY_READ_TIMEOUT=30    # wall-clock bound on that one run read; expiry escalates as a possible wedge
FM_WAIT_SUBPROCESS_SECS=1800       # seconds a quiet worker's own background command is treated as a wait before the wedge escalation resumes (bin/fm-classify-lib.sh crew_quiet_wait)
FM_PR_FACTS_MAX_AGE=30             # oldest shared PR answer (bin/fm-pr-facts.sh) that wait accepts before the reader asks GitHub again
FM_PR_FACTS_READ_TIMEOUT=30        # wall-clock bound on that PR read; expiry escalates as a possible wedge
FM_PAUSE_RESURFACE_SECS=3600       # seconds before an idle declared external wait re-surfaces for a recheck in the watcher or away-mode daemon
FM_WEDGE_DEMAND_INSPECT_COUNT=3    # consecutive provably-working stale escalations on the same unchanged pane before demand-deep-inspection is added
FM_WATCH_TRIAGE_LOG_MAX_BYTES=262144   # size cap for the watcher's absorbed-wake debug log
FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT=     # optional seconds allowed for bootstrap's best-effort clone refresh; unset/blank defaults to max(20, 5 + 3 * origin-backed-project-count)
FM_BOOTSTRAP_NM_DAEMON_TIMEOUT=5     # seconds allowed for bootstrap's `no-mistakes daemon status` probe; blank or non-numeric falls back to 5
FM_FLEET_PRUNE=1        # set to 0 to skip pruning local branches whose upstream is gone
FM_STALE_WORKTREE_LOCK_AGE_SECS=30       # min mtime age before fm-teardown.sh treats a leftover worktree git index.lock as provably stale
FM_TREEHOUSE_RETURN_LOCK_RETRIES=3        # retries after a treehouse return fails on the transient git index.lock signature
FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=1 # seconds fm-teardown.sh waits before each retry after that signature
FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=   # legacy alias for FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS when the new variable is unset
FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=3        # fetch retries after fm-fleet-sync.sh hits the orphaned .git/packed-refs.lock signature
FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=1 # seconds fm-fleet-sync.sh waits before each of those retries
FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=30       # min mtime age before fm-fleet-sync.sh treats a leftover packed-refs.lock as provably stale
FM_BUSY_REGEX='esc (to )?interrupt|Working\.\.\.|Ctrl\+c:cancel'   # busy-pane signatures, shared by watcher, fm-crew-state pane fallback, and tmux helper
FM_COMPOSER_IDLE_RE=    # optional empty-composer regex, applied after ghost and border stripping
FM_COMPOSER_GHOST_LUMA_MAX=128   # fleet-wide: max perceived luminance (0.299R+0.587G+0.114B, 0-255) for a TRUECOLOR foreground to count as de-emphasised ghost/placeholder text and be stripped; dim/faint (SGR 2) is stripped regardless. Assumes a dark terminal theme (bin/fm-composer-lib.sh's fm_composer_strip_ghost, shared by the tmux and herdr composer readers)
GROK_HOME=              # optional Grok config home for firstmate's global grok turn-end hook; defaults to ~/.grok
FM_SEND_RETRIES=3       # fm-send Enter-retry attempts after typing the line once
FM_SEND_SLEEP=0.4       # seconds between fm-send submit checks
FM_SEND_SETTLE=1        # seconds fm-send waits after a successful text submit; 0 disables
# sub-supervisor (bin/fm-supervise-daemon.sh); presence-gated via /afk
FM_SUPERVISOR_BACKEND=             # optional supervisor pane backend override; tmux/herdr only, otherwise detects $TMUX_PANE then HERDR_ENV/HERDR_PANE_ID before tmux fallback
FM_SUPERVISOR_TARGET=              # optional supervisor pane target override; tmux target or herdr <session>:<pane-id>, otherwise auto-detected
FM_INJECT_SKIP=heartbeat           # |-prefixes force-self-handled bypassing classification; empty disables
FM_ESCALATE_BATCH_SECS=90          # buffer window for batched escalation digests; 0 = flush immediately
FM_MAX_DEFER_SECS=300              # max buffered escalation age before retry plus wedge alarm; 0 disables
FM_WEDGE_ALARM_CHANNEL=            # override config/wedge-alarm with one active-alert directive for the wedge alarm; off|auto|osascript|herdr|command:<cmd>; absent = auto (macOS -> an OS notification)
FM_WEDGE_ALARM_EXEC=              # notifier seam: route every channel (osascript, herdr, command:) through this command as `<cmd> <channel> <summary>`; "discard" fires nothing; unset in production; the daemon defaults it to "discard" when sourced so no test posts a real notification (docs/wedge-alarm.md)
FM_WEDGE_ALARM_TIMEOUT_SECS=10    # maximum seconds for each osascript, herdr, override, or command: notifier before its watchdog terminates it and continues to the next channel; invalid or zero values use 10
FM_INJECT_FAIL_SLEEP=30            # seconds to back off when the supervisor pane is unavailable
FM_INJECT_CONFIRM_RETRIES=3        # daemon Enter-retry attempts after typing a digest once
FM_INJECT_CONFIRM_SLEEP=0.5        # seconds between daemon submit checks
FM_HEARTBEAT_SCAN_SECS=300         # cadence of the catch-all status scan for missed captain verbs
FM_HOUSEKEEPING_TICK=15            # seconds between batch-flush, stale/pause-recheck, and scan passes
FM_CRASH_THRESHOLD=10              # watcher crashes allowed inside FM_CRASH_WINDOW before daemon backoff
FM_CRASH_WINDOW=60                 # seconds in the crash-loop detection window
FM_CRASH_BACKOFF=60                # seconds to wait after crossing the crash threshold
FM_CRASH_NORMAL_SLEEP=5            # seconds to wait after an isolated watcher crash
FM_LOG_MAX_BYTES=1048576           # daemon log size that triggers trimming
FM_LOG_KEEP_LINES=2000             # daemon log lines kept when trimming
```

`fm-teardown.sh` retries only Git's `Unable to create '...index.lock': File exists` return failure up to `FM_TREEHOUSE_RETURN_LOCK_RETRIES` times.
`FM_TREEHOUSE_RETURN_LOCK_RETRIES` accepts a nonnegative integer, and an unset, blank, or invalid value uses the default of 3.
`FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS` accepts nonnegative whole or fractional seconds between attempts.
When it is unset or blank, `FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS` remains a compatible fallback, and a blank fallback uses the 1-second default.
An invalid nonblank wait falls back to 1 second rather than interrupting teardown.
Teardown never removes a lock during the retry window, and after that window it attempts stale-lock cleanup only for a still-present lock that passes the configured age and live-holder checks.

`fm-fleet-sync.sh` applies the same shape to an orphaned `.git/packed-refs.lock`: it retries only Git's `Unable to create '...packed-refs.lock': File exists` fetch failure up to `FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES` times (nonnegative integer; unset, blank, or invalid uses the default of 3), waiting `FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS` seconds (nonnegative whole or fractional; invalid falls back to 1 second) before each.
Only after those retries exhaust does it remove the lock, and only when it is provably stale - still present, mtime age at least `FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS` (default 30), and no `lsof` holder of the lock file or of the clone worktree itself (a live `git` keeps that as its cwd even in the window after it closes the lock and before it exits).
A live lock, a missing `lsof`, any failed check, or any other fetch failure keeps today's behavior.
Every wait, retry, and removal is printed to stderr, and a successful recovery also prints one `recovered:` summary line to stdout so a session-start refresh - which discards fleet-sync stderr and relays only stdout - still surfaces it.
The shared staleness proof lives in `bin/fm-lock-lib.sh`, which both `fm-teardown.sh` and `fm-fleet-sync.sh` use.
