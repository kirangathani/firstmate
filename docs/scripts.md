# The bin/ toolbelt

The first mate drives these; interactive entrypoints work by hand too, while `*-lib.sh` files are sourced helpers.
Each row is one purpose clause only: the script's own header comment is the authoritative description of its behavior, flags, and contracts, so read the header before first use.
If you have changed away from the firstmate home in an interactive shell, invoke these scripts by absolute path through the repo's `bin/` directory; the scripts self-locate internally after they start.
The shared no-mistakes gate refusal for fleet lifecycle entrypoints is summarized in [architecture.md](architecture.md#no-mistakes-gate-authority-boundary), while `docs/sessionstart-nudge.md` covers the silent hook-nudge use; `fm-gate-refuse-lib.sh`'s header owns its exact contract.

| Script                   | Purpose                                                                              |
| ------------------------ | ------------------------------------------------------------------------------------ |
| `fm-session-start.sh`    | Compose lock, bootstrap, and wake drain into the single ordered session-start digest |
| `fm-sessionstart-nudge.sh` | Print the native session-start hook nudge when the primary has not already run the digest |
| `fm-bootstrap.sh`        | Detect toolchain and fleet problems, run the locked session-start sweeps, and install approved tools |
| `fm-fleet-sync.sh`       | Refresh project clones with safe fast-forwards, self-heals, `STUCK:` reports, branch pruning, and bounded recovery from an orphaned `.git/packed-refs.lock` |
| `fm-fleet-snapshot.sh`   | Print the read-only structured fleet snapshot JSON (schema `fm-fleet-snapshot.v1`)   |
| `fm-fleet-view.sh`       | Render the fleet snapshot as a human Markdown view                                   |
| `fm-bearings-snapshot.sh` | Project the fleet snapshot to the compact TOON bearings view; local-only unless `--include-prs` |
| `fm-update.sh`           | Fast-forward-only self-update of firstmate and secondmate homes from origin          |
| `fm-backlog-handoff.sh`  | Validate and delegate queued backlog-item moves into a secondmate home               |
| `fm-decision-hold.sh`    | Create, verify, complete, and resolve durable captain-held decisions                 |
| `fm-brief.sh`            | Scaffold ship, scout, secondmate-charter, and Herdr-lab briefs, and apply a dispatch's testing skip to an existing ship brief |
| `fm-herdr-lab.sh`        | Provision and guardedly operate an isolated, never-default Herdr lab session         |
| `fm-ensure-agents-md.sh` | Ensure a project's real `AGENTS.md` and the canonical self-governance section, removing any leftover `CLAUDE.md` compatibility file |
| `fm-guard.sh`            | Warn on primary-checkout tangles, pending queued wakes, stale watcher liveness, unactioned direct reports, and stalled validations |
| `fm-ack.sh`              | Record that firstmate acted on a direct report's terminal or firstmate-owed state    |
| `fm-latency.sh`          | Report firstmate's own response, thinking, and command latency from `data/latency.tsv` |
| `fm-latency-lib.sh`      | Shared writer for the self-latency ledger; owns its columns and its never-fail-the-caller contract |
| `fm-ack-lib.sh`          | Shared ack record, owed-state sets, and the unactioned-direct-report predicate       |
| `fm-primary-scope-lib.sh` | Shared marker-or-plain-checkout primary-home predicate for tracked hooks             |
| `fm-handoff.sh`          | Own the handoff document's path, its unread marker, and the post-`/clear` SessionStart pickup (docs/handoff.md) |
| `fm-turnend-guard.sh`    | Shared primary turn-end guard predicate so no turn ends blind (docs/turnend-guard.md) |
| `fm-turnend-guard-grok.sh` | Grok Stop-hook adapter for the primary turn-end guard                              |
| `fm-arm-pretool-check.sh` | Stable PreToolUse transport for the watcher-arm command policy (docs/arm-pretool-check.md) |
| `fm-arm-command-policy.mjs` | Semantic owner of the watcher-arm PreToolUse policy (docs/arm-pretool-check.md)   |
| `fm-continuity-pretool-check.sh` | Narrow Claude recovery gate when in-flight work has no live watcher lock (docs/arm-pretool-check.md) |
| `fm-continuity-command-policy.mjs` | Semantic owner of Claude continuity-gate fleet-command classification (docs/arm-pretool-check.md) |
| `fm-nm-conversation.mjs` | Build the redacted captain/dispatcher conversation `fm-nm-attach.sh` hands to `no-mistakes axi run --conversation` |
| `fm-supervision-instructions.sh` | Render the session-start primary-harness supervision block or the one-line repair instruction |
| `fm-home-seed.sh`        | Transactionally provision a secondmate home and maintain `data/secondmates.md`       |
| `fm-spawn.sh`            | Spawn crewmates, scouts, `id=repo` batches, and secondmates on the resolved harness and runtime backend |
| `fm-testing-skip-lib.sh` | Own the captain-only testing-skip flags and both refusal matrices, shared by the brief scaffold and the spawn so they cannot drift |
| `fm-dispatch-select.sh`  | Resolve a matched crew-dispatch rule to one concrete profile, owning `quota-balanced` selection |
| `fm-backend.sh`          | Runtime-backend selection, meta helpers, selector resolution, and operation dispatch |
| `fm-backend-hometag-lib.sh` | Shared per-installation home-tag derivation for zellij tab and cmux workspace titles |
| `fm-composer-lib.sh`     | Single fleet-wide owner of composer-content classification for all backends          |
| `backends/tmux.sh`       | Verified tmux session-provider adapter                                               |
| `backends/herdr.sh`      | Experimental herdr session-provider adapter                                          |
| `backends/zellij.sh`     | Experimental zellij session-provider adapter                                         |
| `backends/orca.sh`       | Experimental Orca backend adapter owning both worktree and terminal                  |
| `backends/cmux.sh`       | Experimental cmux session-provider adapter                                           |
| `fm-config-push.sh`      | Push declared inherited local material to live secondmate homes mid-session          |
| `fm-project-mode.sh`     | Resolve a project's delivery mode and `+yolo` flag from `data/projects.md`           |
| `fm-merge-local.sh`      | Fast-forward a `local-only` project's local default branch after approval, refusing commit messages carrying AI attribution |
| `fm-review-diff.sh`      | Review a crewmate branch or resolved PR head against the authoritative base          |
| `fm-marker-lib.sh`       | Shared from-firstmate request marker, detector, and idempotent transformation         |
| `fm-gate-refuse-lib.sh`  | Shared no-mistakes gate-context refusal for fleet lifecycle entrypoints               |
| `fm-watch-arm.sh`        | Verified home-scoped watcher arm wrapper, gated on session-lock ownership, with loud cycle endings and bounded lifecycle ledger |
| `fm-codex-relay.sh` | Codex wake relay: one background watcher per home that queues each wake into the lock-holding Codex session with `codex queue` |
| `fm-watch-checkpoint.sh` | Run one bounded foreground watcher checkpoint, Codex's fallback when the wake relay is unavailable, gated on session-lock ownership |
| `fm-watch.sh`            | Singleton-safe always-on watcher: absorb benign wakes, queue and exit on actionable ones |
| `fm-afk-start.sh`        | Run the common sourceable away-mode daemon entry in the foreground                      |
| `fm-afk-launch.sh`       | Own away-mode entry, exit, rollback, and any backend terminal lifecycle                 |
| `fm-afk-return.sh`       | Own deterministic return shutdown, catch-up evidence, and the firstmate-actionable blocker gate |
| `fm-supervisor-target-lib.sh` | Resolve the shared supervisor target and backend for the daemon and launcher       |
| `fm-supervise-daemon.sh` | Presence-gated away-mode sub-supervisor: self-handle routine wakes, escalate batched digests, alert on failed delivery |
| `fm-crew-state.sh`       | Print one deterministic current-state line for a crew                                |
| `fm-nm-stall.sh`         | Report and acknowledge validations whose no-mistakes step has stopped advancing (docs/turnend-guard.md) |
| `fm-worker-wake.sh`      | A captain-driven worker's own run waking its own window for its parked gates, outcomes, and reviewer questions; the watcher never does (docs/captain-driven.md) |
| `fm-release-watch.sh`    | Report a newly failed post-merge release workflow run on an opted-in project's default branch |
| `fm-tangle-lib.sh`       | Shared default-branch resolution and primary-checkout tangle classification          |
| `fm-supervision-lib.sh`  | Shared in-flight-work-without-fresh-watcher-beacon predicate                         |
| `fm-ff-lib.sh`           | Shared guarded fast-forward helper for origin pulls and local secondmate syncs       |
| `fm-lock-lib.sh`         | Shared "is this git lock provably abandoned?" proof used by teardown and fleet-sync   |
| `fm-bounded-lib.sh`      | Shared wall-clock bound (timeout/gtimeout/perl ladder) for external calls that can hang |
| `fm-config-inherit-lib.sh` | Shared primary-to-secondmate inherited local-material propagation                  |
| `fm-tasks-axi-lib.sh`    | Shared backlog-backend selector and `tasks-axi` compatibility probe                  |
| `fm-wake-drain.sh`       | Atomically drain queued watcher wakes, emit bounded best-effort status-event annotations, then assert watcher liveness |
| `fm-wake-lib.sh`         | Shared durable wake queue, portable locks, and watcher identity/health helpers       |
| `fm-classify-lib.sh`     | Shared captain-relevant and declared-external-wait wake classification vocabulary    |
| `fm-send.sh`             | Send one verified literal line or supported key through the target's recorded backend |
| `fm-tmux-lib.sh`         | Shared tmux pane primitives for busy detection, composer capture, and verified submit |
| `fm-peek.sh`             | Print a bounded tail of a crewmate endpoint                                          |
| `fm-check-register.sh`   | Bind an intentional custom watcher check to its current bytes                       |
| `fm-check-lib.sh`        | Validate custom-check registrations and prepare private execution snapshots          |
| `fm-pr-lib.sh`           | Own canonical task validation, the GitHub PR-link and git-remote-address grammars, the read of which branch a PR targets, plus private atomic PR-poll and provenance publication |
| `fm-pr-polls.sh`         | The one poll that tells firstmate a recorded PR merged or went green, for every task at once: it reads `bin/fm-pr-facts.sh` instead of asking GitHub, and reports each fact once through the durable wake queue |
| `fm-pr-poll.sh`          | The per-task form of that poll, for a home without node or jq: the byte-static watcher program for validated PR-poll sidecars; it emits `merged` for a merged PR, and under the captain's standing merge rule (`config/merge-green`) also wakes firstmate for an open PR that has gone green, reading greenness from `bin/fm-pr-green.sh` rather than deciding it |
| `fm-pr-check-migrate.sh` | Quarantine older task polls without execution and rebuild only canonical polls       |
| `fm-pr-check.sh`         | Record validated `pr=` and `pr_head=` values, then atomically arm a static merge poll; refuses a PR missing work the task has already committed (that script's header owns the contract) |
| `fm-pr-green.sh`         | Report whether a task's PR is green, read from the PR's own head commit by URL so it works from any directory and from a detached HEAD, reporting a check that never delivered a verdict as a distinct `infrastructure` outcome rather than a red; the check a no-mistakes ship worker polls instead of waiting on the pipeline's broken CI-monitor step. The one excusable check is resolved through `bin/fm-attestation-lib.sh`, the same owner the merge gate uses, and an excusal is named on stderr as a liftable `excused: <name> - <authority>` line while the stdout green line stays byte-identical. Both authorities are read from the task's record under `FM_HOME`, so run it with the dispatching home's `FM_HOME`; a home holding no record for the task says so and names the re-run rather than reporting a verdict |
| `fm-merge-green.sh`      | The captain's mechanical merge switch: land every task PR that is genuinely green, one at a time, through `bin/fm-pr-merge.sh`'s own gates, and steer exactly one worker when a merge moves the base under its branch |
| `fm-pr-merge.sh`         | Record PR metadata, gate on AI attribution in the PR's commits and description, on every landed merge resolution being additive, on the PR's head already containing the current tip of the branch it targets, on `fm-assert-tests-kept.sh`, and on the PR's checks being green, then merge a task's canonical full GitHub URL |
| `fm-attribution-lib.sh`  | Single owner of the AI-attribution pattern set and the scan every enforcer reads (docs/attribution-gate.md) |
| `fm-commit-msg-check.sh` | Refuse a commit message carrying AI attribution; the git `commit-msg` hook target    |
| `fm-install-commit-hook.sh` | Install the `commit-msg` hook carrying both authorship-time checks into the repository behind a task worktree, never clobbering a project's own |
| `fm-merge-additive-lib.sh` | Single owner of the additive-merge-resolution verdict every enforcer reads (docs/merge-resolution-gate.md) |
| `fm-merge-resolution-check.sh` | Refuse a merge commit whose resolution deletes content one side introduced; the second `commit-msg` hook check |
| `fm-assert-tests-kept.sh` | Report the base's test assertions the branch under review lost, broke, could not execute at all, or named unstably across two runs (its header owns the finding classes and exit codes) |
| `fm-reverify-base.sh`   | Re-verify a branch against a base that moved by running only the base test files that differ, rendering verified, nothing-to-verify, superseded and could-not-verify as four distinct outcomes; a thin caller of `fm-assert-tests-kept.sh`, run as CI's required `Base assertions re-verified` check |
| `fm-reverify-premise.sh` | Establish, from this head's own check runs, whether its behaviour suite is verified green, waived, or unreadable - the premise `fm-reverify-base.sh`'s skip rests on |
| `fm-test-exec-lib.sh`   | Shared per-language test runners (shell, pytest, vitest, jest) and scratch-tree environment lifecycle that `fm-assert-tests-kept.sh` check 2 drives |
| `fm-supersession-lib.sh` | Single parser and matcher for the approved supersession record, shared by the merge gate that enforces it, the viewer that displays it, and CI, which is handed its canonical entries and never the record (`fm-pr-merge.sh`'s header owns the entry grammar) |
| `fm-supersession-attest.sh` | Publish a repository's attestation key, and sign the captain's approvals for one commit so CI can honour them; refuses without an approval record, without this home's key, or for a repository the task does not push to |
| `fm-supersession-verify.sh` | Decide in CI which approvals a PR's body carries a valid signature for, reading that body live because an approval always arrives after the check first ran |
| `fm-supersession-attest-lib.sh` | Own the attestation's signed payload, entry token, and published line grammar, shared by signer and verifier; its HMAC domain and published key are separate from the CI waiver's |
| `fm-review-attest.sh`   | Prove from the pipeline's own database that its review step completed on a PR's exact head commit, then sign that fact under its own payload domain and publish one line into the PR body so a project's own AI review can skip it |
| `fm-authority.sh`        | Record the captain's mid-task grant of a testing skip, a push of the worker's PR branch (`! authorise-crewmate-push` in its window), or a push to the default branch, and let a worker verify it read-only |
| `fm-ci-waiver.sh`        | Generate, publish, sign, and (as `waive`) issue from the worker's own request the CI testing waiver, refusing to sign for a task the captain did not dispatch with a CI skip or for a repository that task does not push to |
| `fm-ci-waiver-verify.sh` | Decide in CI whether a published waiver line covers the pull request's current head commit |
| `fm-ci-waiver-lib.sh`    | Own the waiver's signed payload, per-repository key derivation, published line grammar, and constant-time comparison, shared by signer and verifier |
| `fm-promote.sh`          | Promote a scout task in place to a protected ship task, converging its runtime record and backlog kind; re-running finishes a half-done promotion |
| `fm-scout-guard.sh`      | Scout worker PreToolUse transport: refuses a write outside the scout's lab until the task is promoted (docs/scout-guard.md) |
| `fm-scout-guard-policy.mjs` | Sole owner of the scout write guard's allow/deny decision over edit tools, shell writes, git, and PR commands |
| `fm-teardown.sh`         | Fail-closed teardown: return landed ship worktrees, require completed scout deliverables, retire secondmate homes |
| `fm-harness.sh`          | Detect the running harness and resolve crew or secondmate harness, model, and effort |
| `fm-lock.sh`             | Per-home firstmate session lock; `ownership` also answers owned/other/missing read-only for the adapters, and any other argument prints the usage and exits 2 rather than acquiring |
| `fm-session-lock-lib.sh` | Single implementation of session-lock ownership: the ancestry walk, holder liveness, the owned/other/missing verdict every gate consumes, and the one holder description and remedy every refusal prints |
| `fm-statusline.sh`       | Harness-neutral status line saying whether this session is in control of the current home's fleet, composed beneath the operator's own status line |
| `fm-x-lib.sh`            | Shared X-mode config, relay, and reply-threading helpers                             |
| `fm-x-poll.sh`           | One bounded X relay poll: stash newly offered mentions and emit their once-only wake |
| `fm-x-reply.sh`          | Post or dry-run preview a composed X-mode reply or follow-up                         |
| `fm-x-dismiss.sh`        | Dismiss a skipped X-mode mention at the relay without replying                       |
| `fm-x-link.sh`           | Link a spawned task to its originating X-mode mention in task meta                   |
| `fm-x-followup.sh`       | Detect, post, and cap completion follow-ups for an X-mode-linked task                |
