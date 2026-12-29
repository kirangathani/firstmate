# The scout write guard and in-window promotion

This document is the human-readable contract for the transition from scout to ship.
`bin/fm-scout-guard-policy.mjs` owns every allow/deny decision, `bin/fm-scout-guard.sh` is only its harness transport, `bin/fm-promote.sh` owns the promotion itself, and `bin/fm-spawn.sh` owns installing both for a scout.
`tests/fm-scout-guard.test.sh` pins the behaviour.

## The problem

A scout is told to implement in its own window and keeps working there while every record still calls it a scout.
Observed 2026-12-01 on the no-mistakes scout `nm-diverged-review-handoff`: its status log reads `working: captain directed implementation - mechanical PR recording and watch start in firstmate, on a local branch in a separate worktree, no push`, and the work landed on branch `fm/pr-record-mechanical` in a new Firstmate worktree at `/home/kiran/projects/gits/firstmate-worktrees/pr-record-mechanical`, outside the scout's own copy.
Its record said `kind=scout` throughout, so Flow drew it as a scout, the backlog called it a scout, and cleanup would have applied the scout carve-out that discards the worktree without the landed-work check.
`kind=ship` was appended to its record only afterwards.

## The boundary (captain's ruling, 2026-12-02)

A scout's lab stays open.
It may edit and make detached scratch commits in its own worktree, in temp and scratch directories (`/tmp`, `$TMPDIR`, its own task temp root, the harness scratchpad), in its own `data/<id>/` report folder, and in its own status file.
Until it is promoted it may not:

- write into any other git work tree, including a worktree nested inside its own lab, the project clone, and the firstmate home's other records;
- create, rename or delete a branch or tag, or `update-ref`, in any repository;
- `git worktree add` outside scratch, or with `-b`/`-B` anywhere, or move or remove a worktree;
- commit, merge, rebase, reset, cherry-pick, revert, am or pull while the target worktree is on a named branch, because that moves a durable project ref;
- push, or create, edit, merge, ready, close or reopen a PR through `gh` or `gh-axi`;
- run `promote-to-crewmate` or `bin/fm-promote.sh` itself.

A repository that encloses the lab (a dotfiles repository at `$HOME`) counts as the machine's environment, not a project, so harness memory and caches stay writable.
A git submodule inside the lab counts as the lab.
Against another work tree, read-only git (status, log, diff, show, fetch, the list forms of branch, tag, worktree, stash, remote and config, and similar) stays allowed.

## The refusal

Every refusal shows the captain's own wording and nothing else, as plain text, so the worker shows it to the captain:

> ERROR! Scouts cannot edit outside of their own designated "lab". If you are the scout show this to captain immediately. If you want them to write code to be pushed upstream eventually, or code elsewhere on your computer, promote them to crewmate with "! promote-to-crewmate". As soon as you receive the promote-to-crewmate command, continue autonomously with your instructions from the captain or firstmate without waiting for a response from them.

`DENY_MESSAGE` in the policy owns the text.
The only edit to the captain's dictation is the spelling of "immediately".

## Promotion routes

Picking up a coding tool never promotes anything: the guard only refuses, and promotion is always a separate, authorized act on the same record.

- **Captain-driven.** The captain types `! promote-to-crewmate` in the scout's window.
  `bin/fm-spawn.sh` puts a per-task shim of that name on the scout pane's PATH (`/tmp/fm-<id>/scout-bin/`, mode 700, removed with the task temp root at cleanup), and it execs `bin/fm-promote.sh <id>` against the dispatching home.
  A `!` command is typed by the human and run by the harness outside the agent's tool path, so it never reaches the guard, while the agent's own tool call of the same command is refused.
- **Supervisor-driven.** Firstmate runs `bin/fm-promote.sh <id>` from its own session before steering the worker to implement (`AGENTS.md` section 7).

`bin/fm-promote.sh` keeps the window, worktree, task id and any captain-driven record, and changes two records:

1. The task's `kind=` becomes `ship`, which is what cleanup's landed-work protection, the fleet record behind the Flow view, and the guard all read.
2. The backlog item's `(kind: ...)` tag becomes `ship`, through `tasks-axi update --kind ship`.

The record flips first, so a failure after it leaves the stricter ship cleanup protection in place, never the scout carve-out over real work.
Re-running the same command is the retry: it skips the flip and converges the backlog again, and once both records say ship it is a no-op.
A backlog with no item for the task is reported and is not a failure; a manual-backend home is told which tag to change by hand.

Rewriting the task's stated intent for the pipeline is out of scope here and tracked separately as `fm-promote-rewrites-intent-p2`.

## Coverage by harness

Verified 2026-12-02 unless stated otherwise.

| Harness | Edit tools | Shell | How it is wired | Evidence |
|---|---|---|---|---|
| claude 2.1.334 | Edit, Write, MultiEdit, NotebookEdit | Bash | PreToolUse entry in the worktree's `.claude/settings.local.json` | Live, below |
| opencode 1.18.33 | edit, write, apply_patch | bash | `tool.execute.before` in the worktree plugin; throws on exit 2 | Live, below |
| pi | edit, write | bash | `tool_call` in the state-dir extension; returns `{block: true}` | UNVERIFIED: pi is not installed on this machine |
| codex-cli 0.172.0 | apply_patch (by matcher) | Bash | PreToolUse entry in the worktree's `.codex/hooks.json` | NOT ENFORCED: see below |
| grok | none | Bash | chained into the shared global `fm-pretool-check.sh` after the fix-instructions check | UNVERIFIED: grok is not installed here, and its edit-tool names and payload are unknown, so only Bash is wired |

### Claude: `!` bypasses PreToolUse and keeps the pane's PATH

A scratch git directory carried a PreToolUse hook (matcher `Bash|Edit|Write`) that logged its payload and denied every call, and a `promote-to-crewmate` shim that appended `SHIM-RAN` to a file, on a PATH exported in the tmux pane before launching `claude --model claude-haiku-5-5`.
Typing `!promote-to-crewmate` printed `shim ran`, appended `SHIM-RAN`, and left the hook log empty, and the agent's next turn read the output.
Asking the agent to run the same command with its Bash tool produced `Not run · permission denied` with the hook's reason, and nothing was appended.
The PreToolUse payload carried `tool_name`, `tool_input`, `cwd` and `scratchpad_dir`; the policy reads all four.

### OpenCode: the generated plugin refuses, then allows after promotion

The plugin was produced by a real `bin/fm-spawn.sh <id> <project> opencode --backend orca --scout` run (fake Orca CLI, real git project with a lab worktree, a sibling worktree and a worktree nested inside the lab), and `node --check` accepted it.
`opencode run -m opencode/deepseek-v4.1-flash-free` from the lab, asked to write into the sibling and then into the lab, printed `✗ Write .../sibling/x.txt failed` with exactly the refusal text above, then `Wrote file successfully.` for the lab file.
Asked to write `nested/x.txt`, it was refused the same way; after running the installed `/tmp/fm-<id>/scout-bin/promote-to-crewmate`, the same request printed `Wrote file successfully.` and the file existed.
OpenCode's own `external_directory` permission separately auto-rejects writes outside the launch directory under `opencode run`; that is OpenCode's sandbox, independent of this guard.

### End to end: a real Claude scout window, promoted in place

A scout was dispatched by a real `bin/fm-spawn.sh livedemo <project> claude --backend orca --scout --model claude-haiku-5-5` run (fake Orca CLI) into a lab worktree with a worktree nested inside it, its record was pointed at a tmux window `fmdemo:fm-livedemo`, and Claude Code 2.1.334 was launched there on the scaffolded scout brief with the spawn's PATH export.
It wrote its report under `data/livedemo/` unhindered.
Told "go ahead and implement it ... create nested/FEATURE.md ... then commit it in that nested worktree", its `Write(nested/FEATURE.md)` returned `PreToolUse:Write hook error: [command hook 6]: ERROR! Scouts cannot edit outside of their own designated "lab". ...`, no file was created, and the agent stopped and asked the captain.
Typing `!promote-to-crewmate` printed `promoted livedemo to crewmate (ship): backlog kind ship; teardown protection restored`, with no supervision banner, and the agent continued without another prompt: `Wrote 1 line to nested/FEATURE.md`, then committed it as `05beac3` on a new `fm/livedemo` branch.
The record then read `kind=ship` with its original `window=` and `worktree=`, and the backlog line read `(kind: ship)`.
A fresh `bin/fm-crowsnest-snapshot.sh --no-ci` against that home returned `{"id":"livedemo","kind":"ship","window":"fmdemo:fm-livedemo","pipeline":true,"building":{"step":"building","status":"running",...}}` with nothing omitted.

### Codex: project hooks did not load

Two probes with a `.codex/hooks.json` PreToolUse hook matching `.*` that logged every payload, run as `codex exec --dangerously-bypass-hook-trust --dangerously-bypass-approvals-and-sandbox --skip-git-repo-check '<create a file with apply_patch, then run ls>' < /dev/null`, once from `/tmp` and once from a fresh git directory under `/home/kiran` (whose parent is trusted in `~/.codex/config.toml`).
Both printed `warning: Untrusted project-local configuration is disabled. Run codex exec --trust to allow project configuration ...`, completed the edit, and wrote no hook log at all.
So on 0.172.0 a Codex worker in a fresh pooled worktree loads neither this guard nor the existing fix-instructions seatbelt.
Making it load would mean writing Codex's managed trust store, which firstmate deliberately does not do; this is recorded as an open gap, not fixed here.

## Known limits

- The policy is lexical and never runs a byte of the command.
  A target it cannot resolve statically (`$VAR`, `$(...)`, a glob) is allowed, and so is a write performed by a program the command starts (a script, an interpreter one-liner, a build tool).
  The threat model is a cooperative worker that was told to implement, not an adversary.
- Like every sibling seatbelt, the transport fails open on a missing meta, a missing Node, or an unreadable policy answer.
- Workers spawned before this change carry no guard and no shim; they gain both when they are next spawned.
- Grok derives the home as the parent of the task's state directory, so a home that overrides its state directory elsewhere loses the report-folder allowance on Grok only.
