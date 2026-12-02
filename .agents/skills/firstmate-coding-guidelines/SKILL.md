---
name: firstmate-coding-guidelines
description: >-
  Agent-only reference for changing firstmate's shared, tracked material per AGENTS.md section 1.
  Use before editing any of that material, whether working as firstmate directly or as a crewmate briefed on a firstmate-repo task.
  Covers the knowledge-placement decision tree, the one-owner rule for contracts, the inline-stub pattern for content moved into a skill, AGENTS.md size discipline, trigger hygiene for new skills, and repo style rules (one sentence per line, plain dash, no agent co-author, shellcheck-clean bin scripts, jq payloads off argv, colocated tests sized from the limit they guard, and backend-verification evidence).
user-invocable: false
metadata:
  internal: true
---

# firstmate-coding-guidelines

Load this before changing firstmate's shared, tracked material, as defined by `AGENTS.md` section 1.
It exists because `AGENTS.md` grew from 585 to 958 lines between its last two restructures, entirely from conditional detail added inline instead of routed to its right home.
Applying the rules below on every change is what keeps that from happening again.

## Knowledge-placement decision tree

Before writing a new fact anywhere in this repo, ask where it belongs, in this order.

1. Does the firstmate AGENT need this on every session or every turn to operate?
   If yes: `AGENTS.md`, inline.
2. Does the agent need it only in a nameable situation - a spawn, a recovery, a specific wake type, a specific lifecycle step?
   If yes: an agent-only skill under `.agents/skills/`, plus a one-line trigger pointer left inline in `AGENTS.md` (usually section 13).
3. Is it human/reference detail - a wire format, a verification record, a mechanism narrative, an incident writeup?
   If yes: `docs/`.
4. Is it mechanics - exact flags, exact commands, exact paths?
   If yes: the script's own header comment plus its `--help` output, not prose in `AGENTS.md` or a skill.

Stop at the first tier that answers yes.
Do not place a fact at a more convenient tier than the one this tree gives you.

## One-owner rule

Every contract - a data format, a state machine, a decision procedure - is stated in full exactly once.
Every other mention of it is a one-line cross-reference, never a restatement.
A single deliberate one-line reinforcement at a genuine risk point is allowed, for example a "don't forget X" placed exactly where forgetting X is costly.
Restating the contract's substance a second time is not allowed: the two copies will drift the moment only one is edited.
When you touch a contract, grep the repo for its other mentions and update the cross-references, not duplicate the change into a second full copy.

## Inline-stub pattern

When content moves out of `AGENTS.md` into a skill, decide what stays behind by asking one question: what must survive with no skill loaded?
That is the trigger condition for loading the skill, plus any safety-critical fact that fires on a wake the skill itself is not loaded for.
Everything else - the procedure, the mechanism, the surrounding detail - moves out completely.
Do not leave a partial restatement behind "just in case".
A partial copy is exactly the duplication the one-owner rule forbids.
The model to copy is `AGENTS.md` section 8's "Away-mode stub": it keeps only the marker format, the ownership-transfer rule, and the exit condition inline, and points everything else at the `/afk` skill.

## Size discipline

Apply the decision tree above to every line you are about to add to `AGENTS.md`.
If an addition needs more than a few lines of conditional detail (detail that matters only in a specific situation) or reference detail (a wire format, an exact schema, historical rationale), you are almost certainly adding it to the wrong file.
`AGENTS.md`'s token cost is paid by every session of every fleet member, every time, whether or not that session ever hits the situation the new lines describe.
A skill's cost is paid only by the sessions that actually load it.
When in doubt, write the fact into the skill or doc first, and add only the one-line trigger to `AGENTS.md`.

## Trigger hygiene

A new skill is dead weight if nothing loads it.
Every new skill needs its load trigger declared inline: section 13 for agent-only reference skills, or the relevant operating section for anything else.
State the trigger as a condition ("load before X", "load on Y wake"), never as a vague pointer.
Briefs for tasks that touch firstmate's own tracked material should tell the crewmate to load this skill.
`bin/fm-brief.sh`'s `REPO` argument is a caller-supplied string with no reliable signal that it names firstmate's own repo, unlike a project registered in `data/projects.md`, so there is no clean point inside the scaffold to detect this case automatically.
Firstmate adds this skill's load instruction to firstmate-repo briefs by hand instead.
`CONTRIBUTING.md`'s "Development" section carries the same instruction as a durable reminder.

## Compatibility and enforcement

Before changing shared tracked behavior, review every affected supported primary harness and runtime backend rather than checking only the adapters active in the current fleet.
Mark an axis not applicable only after inspecting its integration surface, and update the corresponding verification evidence when behavior changes.

For critical safety, routing, startup, and supervision infrastructure, prefer deterministic and idempotent enforcement over relying on agent memory alone.
Keep instructions as the authority and discovery layer, but make repeated execution converge safely and make invalid or unsafe states fail closed wherever the runtime can enforce them.

## Repo style rules

- Put one full sentence per line in tracked Markdown.
- Never wrap multiple sentences onto one physical line.
- Plain dash `-`, never an em dash.
- Never add an agent name as a commit co-author.
- `bin/*.sh` and `bin/backends/*.sh` must pass `shellcheck`.
- `bin/fm-lint.sh` is the single owner of the lint definition (file set, config, and pinned shellcheck version) that CI and the no-mistakes pre-push gate both invoke, and it refuses to run under any other shellcheck version.
- CI runs it on every push, so CI holds the verdict; run it locally at most ONCE, before pushing, and never after each edit.
- It forks up to eight concurrent shellcheck processes over the whole tree, and a fleet runs several crewmates in separate worktrees of this repo at once, so "once per worker per push" is already up to eight times the workers.
- Four simultaneous runs took all 23 GB of the captain's machine on 2026-09-17 and every shellcheck had to be killed, which each worker saw as `ShellCheck exited 143` and an aborted run with no verdict.
- The script now takes a machine-wide lock itself so runs serialise however they are typed; a run that reports waiting is behaving correctly and must not be killed and retried.
- It also sizes its own shard count from free memory, so a single run on a loaded machine quietly uses fewer shellcheck processes rather than all eight.
- Never hand jq a payload that grows with the fleet through `--argjson`/`--arg`; use `fm_jq_object` from `bin/fm-jq-lib.sh`, whose header owns the contract.
- An argv payload dies at a size threshold rather than degrading, so it fails permanently and silently once crossed: `bin/fm-fleet-snapshot.sh --json` emitted zero bytes and exited 126 at 19 tasks and a 68737-byte backlog, taking the fleet view and bearings down with it (evidence 2026-08-08, `bin/fm-jq-lib.sh`).
- Colocate tests with the existing pattern in `tests/`, name them `<subject>.test.sh`, and extend an existing script rather than inventing a new runner.
- Name every assertion with a constant string: no `$`, no backtick, no backslash between the quotes of a `pass "..."`, because `bin/fm-assert-tests-kept.sh` compares the name a run emitted against its own static extraction of the same source line.
- A label built from a runtime value is a different string on every run, so that gate cannot match it against itself and reports it `unstable`, which refuses the merge with no override and none under `yolo` - and the branch it refuses is one that did nothing wrong: one measured label in `tests/fm-nm-attach.test.sh` blocked three unrelated PRs at once (evidence 2026-09-16, `tests/fm-assert-tests-kept.test.sh`'s `test_every_assertion_label_in_the_suite_is_a_constant_string`, which fails on any such label).
- An escaped `\$` is the same defect more quietly: bash unescapes it, so the emitted name never matches the source text and the gate reports the assertion `unaccounted` - green, and never actually verified.
- Put the runtime value in a `printf` line before the assertion, or in its `fail` message, never in its name.
- Size a boundary test from the limit it guards, read at runtime, not from a number that happened to work: a test at today's scale passes on exactly the code that today's scale broke.
- Commit a new `tests/*.test.sh` with its executable bit set (mode 100755), like every sibling: `bin/fm-test.sh`, the single owner of the behavior-suite definition that CI and the no-mistakes gate both run, executes each file directly, so a 100644 file exits 126 and fails the run.
- A fixture standing in for real terminal or tool output must be the exact bytes captured from the real thing, never a hand-written approximation of them, and the test should say where the capture came from.
- A hand-written approximation tests a shape the real tool may not emit, so the suite goes green while the real path fails: every composer fixture had been written with an ASCII space where claude actually emits a U+00A0, which hid a 100%-reproducible `bin/fm-send.sh` failure behind a green suite (evidence 2026-07-30, `docs/herdr-backend.md`).
- A test harness that mirrors a script's dependency set must derive it from the real tree at run time, never from a hand-maintained list, because the list is a second copy that rots the moment the script gains a dependency.
- A shim built against `merge-base HEAD main` hides that rot until after the merge, so the PR that breaks the suite is green and `main` goes red on landing: `tests/fm-backend.test.sh` hand-listed the siblings it symlinked next to the scripts it extracts, #35 added `. "$SCRIPT_DIR/fm-ack-lib.sh"` to `bin/fm-send.sh` without touching that list, and the extracted copy then aborted under `set -eu` before its first command, which surfaced only as `expected exit 1, got 0` (evidence 2026-08-09, CI run 31312882840).
- fm/fm-statusline-env-leak-e4
- A test that exercises a script reading an environment variable must control that variable for the invocation, setting it or scrubbing it with `env -u`, never leaving it inherited from whatever shell happens to run the suite.
- An inherited variable that outranks the fixture makes the assertion measure the operator's machine instead of the code, and `bin/fm-spawn.sh` forwards `FM_STATUSLINE_BASE` into every worker pane, so the leak is not hypothetical: `tests/fm-session-lock-gate.test.sh`'s `run_statusline` set only `FM_HOME`, and because `bin/fm-statusline.sh` resolves that env var ahead of `config/statusline-base`, its composition cases ran the operator's real base command instead of each fixture's and failed for every crewmate on a file byte-identical to `main` once the captain's home gained a base status line (evidence 2026-08-09, this file's `test_statusline_fixtures_are_isolated_from_an_inherited_base`).
- A test fake that signals processes must pick them by positive fixture ownership as well as by location: a marker every process the suite starts inherits, checked in `/proc/<pid>/environ`, and a path it refuses to act on when it is empty or outside the suite's own temp root.
- A location check alone signals the whole machine on one missing variable: an empty path turns `case "$cwd" in "$wt"|"$wt"/*)` into `/*`, every process the user owns, and a draft fake treehouse that read its worktree from a variable set only inside its private tmux windows ran from teardown without it and sent TERM to the live fleet's tmux server, the session bus and a container's process (evidence 2026-12-02, the draft of `tests/fm-teardown-shells.test.sh`).
- Prove such a guard with every invalid input run under a signal recorder, a `BASH_ENV` that runs `enable -n kill` and puts a recording `kill` first on `PATH`, never live, so a guard that regressed reports what it would have hit instead of hitting it.
- Resolve `uname` once at source time into a `FM_*_UNAME_S` variable rather than forking it inside a helper, because the OS cannot change during a process's life and the fork costs more than the `stat` flag it selects.
- Check first whether the suite fakes `uname` on `PATH` at CALL time to drive a macOS-only branch from Linux, because a source-time constant silently defeats that seam: `fm_backend_detect_cmux_fallback` (`bin/fm-backend.sh`) and `wedge_alarm_platform_default` (`bin/fm-supervise-daemon.sh`) must stay per-call, the latter unavoidably so, since `tests/fm-daemon.test.sh` needs `FM_FAKE_UNAME=Darwin` and `=Linux` to give different answers inside one sourced process (evidence 2026-08-09, `tests/fm-backend.test.sh`, `tests/fm-daemon.test.sh`).
- A backend-verification doc (`docs/*-backend.md`) records empirical facts, not assumptions.
- Include the date, version, exact commands run, and exact output.
- Write incidents the same way, as evidence, not narrative alone.
