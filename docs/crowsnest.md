# The crowsnest

The captain renamed the fleet pipeline view the crowsnest on 2026-12-29: "lets rename the fleet pipeline to the crowsnest - do this rename everywhere where it is relevant within the code".
`bin/fm-crowsnest.sh` is the command.
Nothing that used the old names stops working: `bin/fm-flow.sh` and `bin/fm-flow-snapshot.sh` stay as wrappers for the captain's tmux key and any view already open, `FM_FLOW_*` settings still count, the saved bar colours are copied once to their new name, an open old view keeps its `fm-flow-snapshot.v2` schema id, and a terminal it moved still comes back on teardown; `bin/fm-crowsnest-legacy-lib.sh` owns that list.
The view's own process window is still opened by the captain's tmux key, which names it `flow`; that key lives in his own `~/.tmux.conf`.

A captain-facing instrument that renders every live worker as one row: a full horizontal no-mistakes pipeline for a ship task, and a compact identity-and-state row for a worker that runs no pipeline.
It is not part of the supervision loop: the captain runs it as a plain command, and firstmate never opens it.

The view is split across two programs so that neither can drift into the other's job.

- `bin/fm-crowsnest-snapshot.sh` owns data.
  It performs every outside read and emits one JSON document.
  This document is the single owner of that wire format.
- `bin/fm-crowsnest-tui.mjs` owns pixels and input.
  It reads the JSON on stdin and shells out to nothing.

That seam is what makes golden-frame tests possible: a renderer that cannot read the world can be fed exact recorded bytes and asserted against an exact frame.

`bin/fm-crowsnest.sh` is the captain-facing entry point and the only invocation that is live and interactive.
It runs the collector, feeds the result in as the first frame, and hands the viewer that same command back so the live view can refresh itself.

GitHub is the one outside read that is not the collector's at the moment it runs.
`bin/fm-pr-facts.sh` reads it, once per round for every PR, and the collector draws from that saved answer; see "GitHub is read beside the view, not inside a refresh".

## Two channels, one of which cannot be stdin

The snapshot arrives on stdin, so stdin is a pipe.
A pipe is not a keyboard, and `process.stdin.isTTY` is false for every invocation that has data in it.
The first version of the viewer armed its whole key handler behind exactly that test, so no keystroke ever reached it: arrow keys fell through to the shell and printed their escape sequences at the captain's prompt.
There was no invocation of that code which was both fed and interactive.

The two requirements are not in conflict once they stop sharing a file descriptor.
Keys are read from the controlling terminal directly, `fs.openSync("/dev/tty", "r")` wrapped in a `tty.ReadStream`, which is a different descriptor from stdin and is unaffected by what stdin is carrying.
The data seam above is untouched.

`/dev/tty` cannot always be opened - a cron run, a CI job, a session whose output is redirected.
That is a legitimate way to use the program, not an error, so `--watch` in that situation draws one frame, says on stderr why it is not watching, and exits 0.
The alternative, two timers spinning forever with nobody there to press `q`, is the worse failure.

### Where a watch loop's fresh data comes from

stdin ends the moment the first document has been read, so the viewer has no second document to read from it.
A fix that only addressed keystrokes would leave `--watch` animating a border over a frame frozen at the moment it started, which is precisely the class of lie the data-age counter exists to prevent.

The renderer therefore has to re-run the collector - but it will not guess how.
The collector's arguments change what it collects (`--no-ci`, `--task`, and `FM_HOME` from the environment), so a viewer that re-ran a hardcoded `fm-crowsnest-snapshot.sh --json` could silently start reporting a different home or a wider fleet than the frame the captain opened.

So the command is handed in whole, and only ever by the operator:

- `--refresh-cmd <command>` is opt-in with no default.
  Without it, `--watch` is honestly static and the header says `static snapshot` beside the climbing age.
- `bin/fm-crowsnest.sh` builds the collector argv exactly once, uses it for the first frame, and passes the same quoted argv as `--refresh-cmd`, so the two cannot diverge.
  `tests/fm-crowsnest.test.sh` asserts that equality rather than trusting it.
- `--open-cmd <command>` is the same shape for the enter key.

Refreshes never overlap.
A refresh key pressed while one is running stops that run and starts a fresh one at once: that run started before the key, so its document can predate what the captain pressed refresh to see.
It used to wait for that run and then for a whole second one, which made the key cost two collector runs; see "Cost" for what that measured.
A stopped run's answer is discarded, never drawn and never reported as a failure.
The collector runs in a process group of its own so stopping it reaches every process it started, and quitting the view stops it too.
That takes `spawn()`: `execFile()` silently drops its `detached` option, so its child stays in the viewer's own process group.
From the key until the run it started lands, the header says `refreshing`; a timed run carries no marker.
A timer tick during a run is still dropped, so a collector slower than `--refresh-ms` sets the real cadence.
A refresh asked for because GitHub's answer changed is not dropped: it runs as soon as the one in flight lands.

The no-outside-reads property the golden-frame tests rely on is unchanged by this.
`render()` is a pure function of the snapshot plus the frame options; one-shot mode never shells out at all; and a run that shells out does so only to a command it was explicitly given, which no test passes.

## Each row draws its own run's stages

The stage list belongs to the no-mistakes build, not to this viewer, and it moves between builds.
Recorded 2026-12-02 on one branch of the eln project: run `01M8VWS82MHB2NJB6GAMPZ4JNT` under the fork's `ed1a908` ran intent, rebase, review, test, document, lint, push, pr, ci, and run `01M8WBMJ3CS6JD5ET6P5TRMXKF` under `77b9e26` ran intent, rebase, lint, test, review, screenshots, document, push, pr, ci.
The renderer used to lay every row out from one fixed list, so the second run was drawn in the first run's order and `screenshots` was not drawn at all.

`rowSteps()` in `bin/fm-crowsnest-tui.mjs` now builds each row from that row's own `steps`, in the order the collector read them, which is the run's `step_order`.
`building` always comes first, `push` and `pr` fold into one `push+PR` box where the first of them sits, and the run's own `ci` step is not a box because the `GITHUB CI` cell reports the same checks from GitHub.
A step this file has never heard of is drawn under its own name, cut with an ellipsis when it is wider than a box, and a `skipped` step reads `skipped`, so a stage a build runs only sometimes is drawn exactly when the run states it.
Before a run exists the row is drawn from `plan`, which the collector hands it only when a run in the same repository by the installed build recorded one: the installed build comes from `no-mistakes --version` and each run's from `runs.no_mistakes_build_sha`.
With no plan the row draws only what every task has, `building` and `push+PR` beside the CI and pre-merge cells, rather than guessing.
A testing skip or a direct-PR delivery draws every local stage of that row as skipped, a build's new stage included.

Rows of different shapes share one frame: every row uses the arrow spacing the widest row can afford, so their boxes stay in the same columns as far as both rows go, and the stage cursor is held to the selected row's own cells.
No source edit is needed when the installed build changes its stages: the next run carries its own list, and the next pre-run row follows that run.

## Repository sections and the bar colour

Agents are grouped under one labelled section per repository, the task's own recorded project, in the order each repository's first agent arrives, and agents keep their order within a section.
The cursor indexes that grouped order, and after every refresh the watch loop finds the selected agent again by its task id, so a refresh that regroups or reorders rows leaves the cursor, and what enter opens, on the same worker.

`c` cycles the selected agent's bar colour through red, orange, green, yellow, blue, magenta, purple, cyan, white and back to none.
`purple` is #9A7FB0, a clearly different shade from `magenta`, which in the captain's theme is #B16286: it is drawn in 24-bit colour when the terminal announces `COLORTERM=truecolor`, and otherwise as the nearest 256-colour value, 103.
`orange` is #D78787, the orange of the captain's Claude Code input border, exactly 256-colour 174.
The bar is one column down the left edge of that agent's block, and every box keeps its own state colour, so failure, approval and stage states read the same whatever bar an agent wears.
`bin/fm-crowsnest.sh` passes `--colours-file "$FM_HOME/config/crowsnest-bar-colours.json"`, a JSON object of task id, or `repo:<project>` for a repository, to colour name; the viewer reads it at start and rewrites it whole on every change, so a choice survives refreshes and restarts.
`C` cycles the colour of the selected agent's whole repository section through the same colours and the same none.
It paints every agent's bar in that section, the section's title and its line, while the agent count beside the title stays dim.
The colour belongs to the repository, so an agent that joins the section later wears it too.
A press first clears every single-agent colour in that section, so a section of mixed colours becomes one colour at once, and the colour it moves to is the one after the repository's own, or red when it has none, whichever row is selected.
`c` still colours one agent, and that colour wins over its repository's until the next `C` on that section.
Neither key changes the bands that carry meaning, and nothing changes the bar: it always shows the colour chosen with `c` or `C`, in every state, by the captain's ruling of 2026-12-29, after a branch behind main overrode it with purple and `C` on a section changed only one bar of four.
A branch catching up with main is shown by its band and its words instead, and the running stage keeps its own band.
The footer names both keys, and each change is confirmed on screen with the agent or repository it changed, including when it could not be saved.

## Fitting the terminal

Ten cells at full spacing need 161 columns, and a row with more stages needs more.
The first version drew all 143 whatever `--cols` said, and that single fact produced both of the defects seen on the captain's first run.

An over-wide line wraps.
A wrapped line occupies two terminal rows while the flicker-free repaint below still addresses it as one, so every absolute cursor address after it points at the wrong row: the right-hand column arrived as fragments, and a row of durations survived under the header with no boxes above it after its own agent had scrolled away.
An over-tall frame does the same thing by scrolling the whole terminal.

`render()` therefore guarantees two invariants, asserted directly in `tests/fm-crowsnest-tui.test.sh` across a sweep of sizes:

- no line reaches the terminal's last column, so no line is wider than `cols - 1`;
- no frame is taller than `rows`.

The last column is left empty at every width because Windows Terminal partly hides it: a frame that filled it cut the right border off the pre-merge boxes at 255 columns (the captain, 2026-12-29).

Width is recovered without ever cutting a box in half, in this order:

1. tighten the arrow gutter, 5 to 3 to 1 columns, until all the cells fit - this alone fits the whole pipeline into 125 columns;
2. only if the tightest spacing still overflows, draw a contiguous window of whole cells and name it in the header (`stages 1-6 of 10`), with left/right moving the window.

A terminal wider than the full spacing needs, typically one the captain has zoomed out with ctrl and minus, spends its spare columns in the opposite order, as he asked on 2026-12-29:

1. each kind of box (stage, GITHUB CI, pre-merge) grows, one width per kind for the whole frame so every agent's boxes stay in the same columns, until no label or detail line in it is cut - `screenshots` rather than `screensh…`;
2. then every arrow lengthens by the same amount toward the right edge, which also gives the who and model names under the boxes the room they flow into.

A box grows to at most `MAX_BOX` (24) columns and an arrow to at most `MAX_GAP` (12), both in `bin/fm-crowsnest-tui.mjs`, so a very wide window leaves its last columns empty rather than spreading a row too thin to follow.
`frameSizes()` measures the text every box on the frame holds at today's widths and picks the sizes from it, so a terminal with no columns to spare at full spacing draws exactly the frame it always did.
The watch loop reads the terminal's size on every repaint, so a zoom or resize takes effect within one animation tick, with no key press; `tests/fm-crowsnest-tui-pty.test.sh` resizes a live viewer from 120 to 250 columns and back.

The header itself drops segments by stated priority rather than being clipped from the right, because the rightmost segment is the data age and that is the one fact the view exists to keep honest.

### Text that does not fit says so

Fitting the frame is not the same as fitting a cell.
On the captain's second run the pre-merge summary read `11/11 - your wo`: seventeen characters of `11/11 - your word` centred into a fifteen-column field, cut at the edge with no ellipsis and no wrap.
A value shortened in silence is unreadable, and worse, indistinguishable from a value that really is that short.

Two changes, in that order of preference.
The phrase itself was shortened to `11/11 your word`, fifteen columns at the two-digit check counts a real fleet produces, so nothing is cut at all.
Under that, `fit()` shortens anything still over-long to the cell width with a one-column ellipsis, and `clip()` does the same for a whole line that is wider than the terminal.
`tests/fm-crowsnest-tui.test.sh` sweeps every variable-length value a cell can hold and requires each to arrive whole or ending in the ellipsis.

### The window moves only when the selector would leave it

Up and down move the selector between agent rows.
The window scrolls only when the selector is already on the top row and goes up, or already on the bottom row and goes down.

That rule needs the window position to persist between frames, and it did not: the viewer passed no `top` at all, so every frame recomputed one from the selection alone against a default of zero.
The effect is that the selector is pinned to the bottom row of the window once the fleet is longer than the window, and scrolling back up drags the window with it row for row.
`scrollWindow()` now owns the rule and the viewer holds its `top` between frames.

## Resolving which pipeline run belongs to which agent

This is the part that is easy to get wrong, and the reasoning matters more than the code.

`no-mistakes axi status` resolves the **active or most recent run for the repository**, not the run belonging to the worktree it is invoked in.
Its own `--help` says so, and it is directly observable.

Evidence, 2026-08-08, no-mistakes v1.37.0:

```
$ cd /home/kiran/.treehouse/firstmate-16c429/12/firstmate   # detached HEAD
$ no-mistakes axi status | grep branch
  branch: fm/lint-cache-shared-w8

$ cd /home/kiran/projects/gits/firstmate                    # on the default branch
$ no-mistakes axi status | grep branch
  branch: fm/lint-cache-shared-w8
```

Two different worktrees, neither of them checked out on `fm/lint-cache-shared-w8`, both answering for it.
At the same moment the daemon held ten runs in `running` state across ten different branches.
So a collector that ran `axi status` once per worktree would draw the identical pipeline on every row of the fleet.

`no-mistakes axi status --run <id>` does scope correctly, from any directory inside the repository, in about 90ms.
The remaining problem is obtaining `<id>`, because no command emits one:

- `no-mistakes runs` lists status, branch, head, and timestamp, but not the run id, and has no flag to add it.
- `no-mistakes axi` has exactly five subcommands (`abort`, `logs`, `respond`, `run`, `status`), none of which enumerate runs.
- `--run` accepts only the ULID.
  A head SHA or a branch name is refused with `run "<value>" not found`.

Release notes for v1.38.0 through v1.45.4 add no run id to `runs` output and no branch filter.
The closest change, v1.40.0 "reattach active AXI runs by submitted head", exposes the submitted head SHA to `axi run` for its own reattachment and not to an outside observer.

### Why the run id is not recorded by the worker

The obvious alternative is to have each crewmate write its run id into `state/<id>.meta` when it starts validation.
That is rejected on the captain's standing test: could the entity being checked have produced the thing being checked?
It could.
A worker that restarted, or that drove no-mistakes twice, would record an id that no longer describes the pipeline the view is drawing, and the view would present it with total confidence.
Self-reported identity is bookkeeping, not a boundary.

### What is read instead

The branch is the key, and it is already a contract rather than a report.
`bin/fm-brief.sh` scaffolds `git checkout -b fm/$ID`, git refuses to check one branch out in two worktrees of a repository, and `bin/fm-crew-state.sh` already keys run attribution on `fm/<id>` for the same reason after the 2026-07-30 recycled-slot incident.

So `bin/fm-crowsnest-snapshot.sh` resolves the run id from the daemon's own database, which the worker cannot forge:

```
/home/kiran/.no-mistakes/state.sqlite
```

That file is local to the host, holds one row per repository in `repos`, and is opened **read-only**.

The read is deliberately confined to a run index - the latest run for the branch, plus how many runs that branch has had:

```sql
SELECT r.id, r.status, r.updated_at, r.created_at,
       (SELECT COUNT(*) FROM runs c WHERE c.branch = r.branch)
  FROM runs r JOIN repos p ON p.id = r.repo_id
 WHERE r.branch = ?1
 ORDER BY r.created_at DESC LIMIT 1;
```

That count is the `run_number` the viewer draws beside the agent id.

### The branch is the whole key, and where a run lives is its own fact

This statement used to require `repos.working_path` to equal the task's recorded `project=` as well, on the reasoning that `fm/<id>` is only unique within a project and two clones could hold an identically named branch.
That reasoning does not hold: `fm/<task-id>` carries a task id that is unique across the fleet by construction, so the branch alone already distinguishes them, and the extra predicate could only ever remove true rows.

It removed them on 2026-09-16.
The captain watched `nm-upstream-port-review-conversation-g3` - live, on its eighth run, at the review step - drawn as `building 10h28m` with no pipeline run at all.
That task raises its PR against `kunchenguid/no-mistakes` rather than the fork, so the pipeline runs in a scratch clone under the task's own temp root and `repos.working_path` records that clone, never the project:

```
sqlite3 "file:$HOME/.no-mistakes/state.sqlite?mode=ro" \
  "select r.id, p.working_path from runs r join repos p on p.id = r.repo_id
    where r.branch = 'fm/nm-upstream-port-review-conversation-g3';"
-> 8 rows, every working_path under .../scratchpad/nmpr-g3/upstream-clone
```

Those eight runs sit across **two** `repos` rows, because the worker was respawned into a different scratch clone partway through.
So the count and the previous run's end are scoped by branch alone as well: scoping either to the newest run's repository would have called the eighth run #5, and started its building phase at the wrong run's last write.

The same fact drives where the CLI read happens.
`no-mistakes axi status --run <id>` resolves the repository from its working directory, so it must be run inside a repository, and the task's project is the wrong one whenever the pipeline was pointed elsewhere.
The directory comes from the run's own row, through `fm_nm_db_working_path` in `bin/fm-nm-db-lib.sh`, which is the single owner of that read; the task's project remains the fallback for a run whose recorded directory is gone.

Every fact that reaches the screen - step names, statuses, finding counts, durations - is then read through `no-mistakes axi status --run <id>`, the documented CLI, run from that directory.
`step_results` is read only where the CLI cannot answer: the database fallback below, and the pre-run `plan`, for which the tool has no command at all.

### The stale `running` trap

`runs.status` records the last state written, not whether anything is running now.
On 2026-08-08 ten firstmate runs were marked `running` and four had not been touched in five to nine days, the oldest last updated 2026-07-30.
Those are workers that died without finalising their run.

A collector that trusted the column would animate four dead pipelines forever, which is exactly the class of lie the data-age display exists to prevent.

Two mechanisms keep it honest, and neither is a staleness threshold.
A timestamp cutoff was considered and rejected: a legitimately parked run also sits still for hours, so a cutoff misclassifies it.

1. The agent list is filtered to tasks whose recorded endpoint still resolves, so a stood-down worker never appears at all, whatever its abandoned row still claims.
2. For a task that is still present, the snapshot emits the run's `updated_at` age and the task's endpoint liveness as separate fields, and the renderer draws a live-looking state only when the fleet still considers that worker alive.

## An agent is a task with a live worker behind it

The first version took the agent list to be the task list, and a task record outlives its worker.
`state/<id>.meta` is durable on purpose - it is what recovery reads after a restart - and firstmate stands a finished worker down by killing its window, which leaves the record behind.
On the captain's second run that produced fourteen agents against two live tmux windows: seventeen records, sixteen of them naming a window that no longer resolved.

The view was rendering those records faithfully.
That is the point: the view cannot fix firstmate's bookkeeping, and it must not draw a finished worker as a running one while it waits for someone to.
So the collector asks, per task, whether the recorded endpoint still resolves.

The question is not answered here.
`fm_backend_target_exists` in `bin/fm-backend.sh` already owns it for the whole fleet, `bin/fm-fleet-snapshot.sh` already calls it and publishes the answer as `endpoint.exists`, and this collector consumes that field.
The collector reads that field from `bin/fm-fleet-snapshot.sh --flow-tasks-json`, a projection of only the task fields this view consumes, resolved by the same code as `--json` but without its per-record crew-state, status, and backlog reads.
On a 21-record fleet those reads were about 90% of a refresh, and a scratch prototype of the projection took the collector from 7.9-11.0 s to 1.3-1.9 s (scout report `fm-flow-reload-latency`, 2026-11-24).
A second implementation of "is this worker alive" is exactly the kind of thing that ends with two parts of firstmate disagreeing about the same window.

The split, in one line: liveness filtering belongs to the view, and cleaning up leftover records does not.
The record is durable state that other tools read, this collector is read-only by contract, and deleting a record because a window is gone would destroy what `stuck-crewmate-recovery` inspects.
The leftover records are worth fixing in the teardown path that creates them; that is separate work and does not block the view from telling the truth today.

Nothing is dropped silently.
A task whose endpoint no longer resolves moves to `omitted`, with its kind, its window, and the reason, and the header states the count.
`--include-dead` puts the held-back records back, as ordinary agents carrying `endpoint_alive: false`, which the renderer marks `worker gone`.

## Liveness decides who is drawn; kind decides only what they carry

Liveness is the whole membership test, and it was not always.
The first version took the agent list to be the SHIP tasks with a live worker, and filtered every other live worker - a scout, a secondmate - into an `out_of_scope` list the renderer drew as a single dim count.
On the captain's run that produced a header reading `0 agents` and `1 running no pipeline` with `no agents in flight` beneath it, while a scout was demonstrably alive in a window in front of him.
The view read as broken.
It was not: it was telling the truth about a set it had defined too narrowly, and a view whose body is empty while workers are running is indistinguishable from one that has failed.

The original reasoning behind the filter was sound and is preserved.
Only a ship task has a no-mistakes pipeline, so drawing a scout under the stage boxes would be a row of permanently empty ones - an invented journey, which is a worse lie than the omission was.
The mistake was concluding from that that the worker should not be drawn at all.

So kind decides the SHAPE of the row and nothing else:

| | drawn as | carries |
|---|---|---|
| `pipeline: true` | the full ten-cell pipeline block, ten rows | the run, its steps, its GitHub checks, its testing skips |
| `pipeline: false` | a compact block, three rows: head, state, blank | the worker's kind, its window, and one `state` object |

`pipeline` is a field the snapshot STATES rather than a kind string the renderer matches on, so a kind this renderer has never heard of still lands on the right side of the question.
A record with the field missing keeps its boxes: the failure in that direction is a scout drawn too richly, and in the other it is a ship task silently stripped of the pipeline the view exists to show.

Because every live worker is now an agent, `N agents` counts every drawn row without a companion count to reconcile, and `no agents in flight` prints only when nothing at all is live.
The header still names how many of them run no pipeline, so `N agents` cannot be misread as N pipelines.

### The compact row's state is read, never derived

`bin/fm-crew-state.sh` already owns reconciling a crew's current state out of its run step, its pane, and its append-only status log, and that reconciliation is not trivial - `state/<id>.status` is a wake-EVENT log whose last line goes stale the moment a crew resumes.
The collector therefore calls that reader and passes its answer through as `state`, verbatim, split into its stated fields.
A second reading in this view would be a second answer to a question the fleet has one owner for, and the two would eventually disagree about the same worker.

A read that fails or times out reports `state.ok: false`, and the row says `state not read`.
It never falls back to the status log's last line.

### A quiet second mate is healthy, and must not be painted as a fault

`AGENTS.md` section 8 is explicit: a secondmate's idle endpoint is healthy, and parent supervision relies on its routed status rather than on its pane being busy.
`bin/fm-crew-state.sh` encodes the same rule by skipping the pane busy-check for `kind=secondmate`, so a secondmate with no outstanding status event has no state source at all and reads `unknown` **by construction**.

`unknown` is magenta everywhere else in this view, which is correct where it means nobody could find out and wrong here where it means there is nothing to report.
So a secondmate reading `unknown` renders the word `idle` in dim, and its detail is dropped with it: `no current-state source available` is the reason that read is unknown, and printing it beside `idle` reads as the explanation for an alarm that is not there.
Every other state a secondmate can report - `blocked`, `failed`, `parked` - keeps its own colour, because those come from its status log and are real.

### A scout row never shows its raw status line

The captain's ruling, 2026-09-15, from a live scout row that read `working · captain ruled in-window - no round cap (decision review-round-cap answered: none); question routing...`: "what is this random text... Instead of rambling on about the questions we should just say...".

A scout carries no pipeline for this view to describe, and that is true whatever its status log happens to hold at the moment of collection - the status log is a wake-EVENT record of a captain-facing decision thread, not a fact this fleet-wide instrument has any business narrating.
So a `kind=scout` row is drawn UNCONDITIONALLY, whether or not its own `bin/fm-crew-state.sh` read succeeded: the state word is `scouting`, in a palette slot of its own (blue, `CREW_STATE_PAINT`) rather than sharing `working`'s green - a scout is never "working" in the pipeline sense this view otherwise means by that word.
The detail is the fixed sentence `no pipeline view as this is a scout agent`, never the crew-state reader's own `detail` or `reason`.

The collector still calls `bin/fm-crew-state.sh` for a scout and carries its answer on the wire exactly as it does for a secondmate - reading it is not the defect, drawing it unfiltered is - so a future row kind that needs the real read can still have it; the override lives entirely in the renderer's `compactState()`.

### Two standing declarations, drawn the same way everywhere

#### The captain-driving marker: one record, drawn the same way everywhere

`state/<id>.monitor-exempt` is the captain's own signed record that he has taken a worker's window for himself (`bin/fm-monitor.sh --exempt`, cleared by `--unexempt`; `AGENTS.md` section 2), and a tmux client of his sitting in that window says the same thing with no record at all (`docs/captain-driven.md`).
The collector states it as `captain_driving`, a plain boolean with no signature or reason attached - verifying the signature is `bin/fm-monitor.sh`'s job, and this read-only collector only reports whether the record exists or a tmux client of the captain's is currently sitting in the task's window.

It means the same thing whatever kind of row carries it, so it is drawn the same way on every kind rather than being given a row-specific spelling: the fixed sentence `captain driving directly in the window`, appended to whatever detail the row already carries (or standing alone when that detail is otherwise empty, as on an idle secondmate's row).
A scout's row therefore reads `no pipeline view as this is a scout agent · captain driving directly in the window`, and a ship row carries the same sentence among its head's other agent-wide notes - authority, `worker gone`, `unreadable: ...` - because a pipeline row has no single "detail" field the way a compact row does.

#### The upstream wait: the same slot, its own colour, and its own refusal

`state/<id>.upstream-wait` is firstmate's own signed declaration that a task has nothing left to do and is purely waiting on somebody outside the fleet.
`docs/captain-driven.md` owns the gate behind it and everything it suppresses; this section owns what the row draws.

It arrives as `upstream_wait`, an object rather than a boolean, and that is the difference from the marker above: "waiting on action from upstream" with no action named is a sentence the captain cannot act on, so the record's own plain English rides the wire with it.
Presence and that field are the whole read, for the same reason the marker above is presence only - verifying the signature is the gate's job, and this view draws a marker, never an authority.

It is drawn in the same slot and the same position as `captain driving directly in the window`, because it answers the same question that marker does - why is firstmate not watching this worker - and the two are told apart by their colour and by what follows them.
Both can hold at once and both are drawn: the captain sitting in a window does not stop a PR waiting on a maintainer.
The `GITHUB CI` cell turns the same colour with `action needed from upstream` wrapped over its first two detail rows, and keeps its own `N/N passed` on the row beneath: the cell is saying who the ball is with, not forgetting what it knows about the PR.

The colour is lilac, `38;5;147`, and it is the ONE value in this view that is not a terminal palette slot - the exception to the colour policy stated at the top of this document.
Every slot is carrying a meaning already: 94 is failure, skipped and scouting, 95 is unreadable, 96 is identity, 93 is waiting on the captain.
Purple, which carries a branch catching up with main and a step an LLM does, is the theme's own slot 35 (#B16286 in the captain's Gruvbox Dark) by his ruling of 2026-12-29, replacing the fixed `38;5;140` (and before it `135`); `config/crowsnest-colours.json` may name a `#RRGGBB` shade instead.
A sixteen-colour view cannot grow a seventh meaning without one of those becoming ambiguous.
The exception is narrow on purpose: the token is used by exactly two places drawing the same fact, so if it reads wrong against a theme there is one value to change rather than a hue spread through the frame.

**A row can never show both a CI failure and this wait.**
They contradict each other outright - a task whose checks have gone red has something to do, which is the opposite of purely waiting - and the gate already makes the pair unreachable, refusing a red check and dropping a record whose checks go red afterwards.
The renderer refuses independently anyway, because "unreachable" is a claim about a process and this is a claim about a frame: a record that survived a window it should not have, a hand-written document, or a recheck that could not reach GitHub all arrive here looking identical.
In every one of them the failure is the fact and the record is what has gone stale, so the failure keeps its own colour and its own words and the record is reported stale in the unreadable colour.
Never lilac over red, and never a silent drop either - a suppression that vanished without saying why is how a task stops being watched by accident.
`tests/fm-crowsnest-tui-pty.test.sh` asserts it through a real terminal, under that name.

### Blocks are two heights, so the window is solved once

A compact block is three rows and a pipeline block is twelve, so how many blocks fit depends on which one is first.
Dividing the available rows by a single constant would answer for a frame that is not being drawn, and that disagreement is not cosmetic: an over-tall frame scrolls the terminal and desynchronises every absolute cursor address in the repaint.

`scrollWindow(heights, avail, top, sel)` therefore returns the window start and the block count together, greedily fitting heights from `top` in the same shape `layout()` already uses for the horizontal cell window.
The captain's scroll rule is unchanged and is the three clauses in that function: pull back to the selector when it is above the window, never strand the window past the point where the whole remainder fits, and advance only while the selector would otherwise fall off the bottom.

## A skip-flagged task is drawn as the journey it actually takes

The captain's own words: a task dispatched with a testing skip "wouldn't actually run through all of those steps", so drawing the full chain leaves him watching boxes that were never going to light.

The authority is `state/<id>.meta`, which `bin/fm-spawn.sh` writes at dispatch and nothing else does - never a status log, never the brief.
It is read through `bin/fm-testing-skip-lib.sh`, the same owner `bin/fm-pr-merge.sh`'s waiver banner reads, and a test in `tests/fm-spawn-testing-skip.test.sh` reads back the meta a real spawn just wrote so the writer and the readers cannot drift.

The two flags are independent and remove different stages.
Reading either as "skip everything before merge" would put the same lie back in a new place:

| Flag | What it removes | How the row draws it |
|---|---|---|
| `local_skip=on` | the whole local pipeline, mechanically: the `no-mistakes` on the worker's PATH is a shim that explains the skip and exits, so no run exists at all | `intent`, `rebase`, `review`, `test`, `docs`, `lint` are `skipped`; `push+PR` is `by hand`, because the brief sends the worker straight to `git push` and `gh-axi`, and the CI cell beside it carries real checks |
| `ci_skip=on` | the PR's expensive lint and test JOBS, by a signature CI itself verifies | no local stage at all; its whole effect lands in the CI cell, where the waived jobs report as skipped checks |
| either, or both | never the pre-merge cell itself | that cell is the captain's word and the merge, which every flag still needs; a SIGNED `ci_skip` does skip the base's own test assertions inside it, which `bin/fm-pr-merge.sh` discloses at merge and whose header owns the rule, but the view verifies no signature on its refresh timer and so does not draw that |

`skipped` has a colour slot of its own rather than sharing dim with `pending`: deliberately-not-run and not-yet-run are different facts and must not be told apart by squinting at the four-letter word underneath.
The row also states in plain words that the skip is captain-authorised, naming which halves, so a short chain never reads as a broken one.

## Enter opens the worker's window, or it says it did not

Enter opens the selected worker's window, and the selected agent's row says what enter does on every frame rather than leaving the captain to discover it by pressing.
The two cells that are about the PR rather than about the worker are the one exception, and they are the section below.

Which terminal moves is the whole of `--open`, and the first version got it wrong.
`tmux select-window` changes the target session's current window and does nothing whatever to the terminal the command was typed in.
Run from a terminal that is not a client of that session - which is how the captain ran it - it exits 0 having moved a view nobody was looking at, and the viewer flashed `opened <id>` over a screen where nothing had happened.

`bin/fm-crowsnest.sh --open` therefore picks its action from what this terminal already is, and refuses when there is nothing to move:

| This terminal | Action | Getting back |
|---|---|---|
| already a tmux client (`$TMUX` set) | `switch-client` moves this client to the worker's window | the view is still running in its own window |
| a terminal, not in tmux | `tmux attach-session`, which blocks | detach, prefix then `d` |
| not a terminal at all | refuse | nothing moved |

The refusal matters as much as the actions.
`switch-client` with no client of its own to name moves whatever client is attached to the invoking pane's session, so a script or an agent running inside a tmux pane would yank the captain's own terminal onto some other window - observed on 2026-08-09 while reproducing this defect.

Two mechanics follow from the attach case.
The viewer suspends for the command: alternate screen off, raw mode off, its own terminal handed to the child as stdin and stdout, all timers held, and the screen restored and fully repainted when the command returns.
That terminal is the viewer's own stdout, not a fresh open of `/dev/tty`, because `ttyname()` on a descriptor opened that way answers `/dev/tty` and tmux refuses a client whose terminal is that - `server_client_open`, `can't use /dev/tty`, seen exactly once in the first cut of this.

Finally, the footer reports what the command SAID it did, not what its exit code implies.
`--open` prints its own outcome line - `switched to <window>`, `back from <window>`, or the error - and the viewer flashes that.
A message reporting an action that did not occur is worse than an error, so an exit code alone is never enough to claim one.

### On the push+PR and GITHUB CI cells, enter opens the PR instead

The captain, 2026-09-24: "Can we also add a link to the PR on github? We can make it so that the push+PR box can allow me to press enter on it to open the browser on the link to the active PR? Does this work? Presumably fairly seamless as we already need to keep track of the PR URLs I think for identification?"

It does, and nothing new is looked up: the URL is `agent.pr.url`, the same recorded link the row is already identified by and the same one every check on the row was read through.

`GITHUB CI` carries the action too.
It is about that same PR - it is the PR's own checks - so a captain who has stepped right onto it to read a failure is one keystroke from the page that explains it.
`pre-merge` does NOT: that cell is about the merge gate firstmate runs, not about the link.
`rowShape()` derives both indices from that row's own stages rather than writing numbers down, so a stage a build adds anywhere moves them with it.

A row with no pipeline draws none of these cells, so the stage cursor says nothing about it whatever index it happens to be parked at, and enter there keeps its ordinary meaning.
A row that has the cells but no PR recorded yet says exactly that - `enter: no PR recorded for this task yet` - rather than advertising an action that would do nothing when pressed.
That is the same rule the gutter beneath it already follows, where a task with no PR draws a dash instead of a blank.

Two mechanics differ from `--open-cmd`, both on purpose.

The viewer does NOT suspend for this one.
`--open-cmd` may be a full-screen program the captain sits in, which is why that path hands over the terminal entirely; a browser opens on another machine's desktop and returns at once, so suspending for it would blank the fleet view for a blink and give nothing back.
It runs in the background and its own first line of output reaches the footer when it returns - what the command SAYS it did, never what its exit code implies, which is the rule the window case was fixed for.

And the command itself is `bin/fm-open-url.sh`, the single owner of "open a url on this machine", because that answer is not one command here.
Firstmate runs in WSL2 while the browser is on the Windows host, so the ladder is `$BROWSER`, then `wslview`, `xdg-open`, `open`, and under WSL `powershell.exe -Command Start-Process` and finally `explorer.exe`.
That script's header owns the ladder and its own flags; two facts about it belong here because they are contracts rather than mechanics.

The url is validated before either Windows rung can see it.
It arrives from a PR link recorded in fleet state and those two rungs splice it into another interpreter's command line, so anything that is not plain `http(s)` with a conservative character set is refused with the reason and nothing is run at all.

`explorer.exe` reports a handover rather than a success.
It returns 1 on a url it opened perfectly well, so its exit code is not a verdict, and claiming an open on it would be exactly the lie the `--open` outcome line was fixed for.

## Five lines under every box: time, then who, model and effort

The captain's final layout of 2026-12-29, replacing every earlier one.
Under every box, in order: its time (or `skipped`, `FAIL`, `passed`, `your word`) on two rows, then WHO is doing the step, then the model, then the effort.
Five detail rows, as before, so a block is no taller than it was: `BLOCK` stays 12 and `scrollWindow()` reads that constant.
A blank row then separates the last detail row from the check tally, always, so the tally reads as the agent's summary rather than as one more per-stage line.

### The time

A finished step prints its duration.
A parked step prints its word - `6 find`, `parked`, `2 ask` - on the first row and how long it has been parked on the second, from its own `duration_ms`, which the tool freezes when the step produced its findings.
A running step prints its elapsed on the FIRST row, where the word `running` used to be: the captain removed that word because the moving band already says it, and the line it freed is the one WHO now takes.
Its elapsed is `active_ms`, the collector's parse of the tool's own `active_for`, and a running step the run states no elapsed for shows nothing.
So a frame read without colour or movement still shows which box is under way, a box carrying a moving band - the running one, or the catch-up band below - also carries a `▶` mark in its own top border.

The GITHUB CI cell counts the same way off the same `active_ms`, read through the one function that owns that lookup: `3/11  18h32m` while its checks run, the count beside the elapsed, and `3/11 so far` when no elapsed is stated or the worker is gone.
It counts only while CI is actually running AND the fleet still believes the worker is alive: an elapsed under a state that is not counting would be the same lie the five check classes exist to prevent.

### Colours by who does the step

`config/crowsnest-colours.json` (docs/configuration.md "Fleet view box colours") chooses between two looks, and with no file the view draws `by-status`, today's look.
In `by-role`, the captain's rule of 2026-12-29, a finished box and a running one take the colour of who does the step, which is the role name's own colour, so the box and the name under it never disagree: purple for an LLM (building, intent, merge, review, screenshots, docs, push+PR, and a step the run's records show an agent doing), green for code (lint, test), pink for GITHUB CI.
Only finished and running change.
Failed, stopped, skipped, waiting, superseded and not-yet-run keep their colours and words in both looks, and pre-merge, which has no doer, keeps its own.
A branch catching up with main runs its band in the colour of the box it is at, so round GITHUB CI the band and `for old version` are pink, while `merging in main` on the head line stays purple.

GITHUB CI's border by state, `by-status` / `by-role`, from `tests/fm-crowsnest-tui.test.sh`: no PR dim / dim, not read 95 / 95, failed 94 / 94, running green band / pink band, running with its worker gone 95 / 95, superseded 93 / 93, no checks without authority 95 / 95, passed 92 / 95.
A failed GITHUB CI (94, #83A598) never wears the passed colour in either look.
In `by-role` a passed or running GITHUB CI shares slot 95 with the cells that could not be read, so those are told apart by their words - `8/8 passed` against `not read`, `no checks` or `so far` - and by the band, which only a running cell carries.

The band runs round every solid box as a snake, the way it looks round the dashed GITHUB CI box: its first two cells are drawn in heavy line characters (`━ ┃ ┏ ┓ ┗ ┛`) and the rest of its length in light dashes (`╌ ┆`), keeping its speed, direction, length and `▶` mark.
Only the cells the band covers change, so a box at rest draws today's border, and GITHUB CI keeps its own dashed box.
The rule that no cell of the trail is darker than its border holds in both looks.

### Docs and the PR text at the same time

no-mistakes asks the crewmate for the PR text when Docs starts, and the crewmate writes it while Docs runs; the captain's approved design of 2026-12-29 draws that as "just a line in between and band running around both".
The collector reads the start and finish from no-mistakes' own record, its `run_pr_texts` table (`requested_at`, `accepted_at`, `reused_from`, owned by `internal/db/fork_pr_text.go` in kirangathani/no-mistakes), in the same statement as the rest of the run, and states it as `pr_text`; a missing table or row is `null` and the row is drawn as before.

1. Docs running and the text being written: the band runs round both boxes, and push+PR says how long since the text was asked for, then `writing text`, then `crewmate`.
2. Text accepted, Docs still running: only Docs has the band, and push+PR says `text ready`, then `crewmate`; a text reused from an earlier run counts as accepted from the start.
3. Docs finished: push+PR is drawn as any stage is.
4. While 1 or 2 holds, the arrow from Docs to push+PR is a plain line, where the two sit side by side.
5. Docs finished and the text still missing: push+PR has the band and says `writing text`.

No box moves and no row is added: `writing text` is one column wider than the cell's own detail field, so it runs on into the empty gutter after the box.
In `by-role` both boxes are an LLM's steps, so both bands are purple.

### Who, model and effort

Every stage names who is doing it, not only the active one, and once a stage has finished its name, model and effort STAY under it for the rest of the run, whether it passed, failed or stopped.
The names are the captain's where he named them, filled in to match for the rest (`stageWho()` in `bin/fm-crowsnest-tui.mjs` owns the table):

| stage | who | model and effort |
|---|---|---|
| building | `crewmate` | the worker's own recorded model and effort |
| intent | `intent-controller` | the run's own record |
| merge (the `rebase` step) | `crewmate`, always, conflict or not | none |
| lint, test | `deterministic` | none |
| review | `reviewer` when one agent reviews, `reviewer-council` when several do, `reviewing` while the run's records do not say which | the run's own record; none for `reviewing` |
| screenshots | `ui-checker` | the run's own record |
| docs | `docs-controller` | the run's own record |
| push+PR | `crewmate`, because the crewmate writes the PR text; `pr-writer` only for a run whose own records show no-mistakes' agent wrote it | the worker's own, or the run's record for `pr-writer` |
| GITHUB CI | `GitHub` | none |

A stage that has not run yet names who will run it, dimmed, with no model.
A skipped stage names nobody, because its time line already says `skipped`.
A stage this view does not know is `agent`.

The role name is PURPLE when an LLM does the step and GREEN when code does (`deterministic`), and the same colour dimmed for a stage that has not run yet; `GitHub` is pink, by his ruling of the same day: his palette's own pink, terminal slot 95 (Gruvbox Dark's #d3869b, dimmed before CI is reached), never slot 94, which his screenshots show as the blue `skipped` wears - slot 95 is also the unknown colour, used here only for a role name, where nothing is unknown; the GITHUB CI box keeps its status colours in `by-status`.
Only the role name takes these colours: model is cyan and effort dim, never one of this view's alarm slots, because who runs a stage is an identity, never a fault.
The header line carries the key, `llm`, `deterministic` and `github-ci` in those three colours, in the place the `N unreadable` and `N hidden, worker gone` counts used to be: the captain replaced them on 2026-12-29.
Those counts stay in the snapshot's own data (`collection`, `omitted`), and an agent that cannot be read still says so on its own block.

The model is the captain's short form - `sonnet 5.5`, never a cut-off `claude-son…` - from the table in `modelShort()`, which also reads any `claude-<family>-<major>[-<minor>]` id it does not list.
A name is never cut off: it starts at its own cell's left edge and may run on into the gutter, or shift left into the free space the text before it left, keeping one clear column before the next cell.
Only a name too long even for that takes its shorter spelling (`council`, `docs-ctrl`, `intent-ctrl`, `ui-check`), and only then the visible ellipsis.

## Wire format

Schema id `crowsnest-snapshot.v2`, emitted by `bin/fm-crowsnest-snapshot.sh --json`.
Exact fields, flags, and environment knobs are owned by that script's header and `--help`; this section owns the shape and the guarantees.

The bump from `v1` is a genuine break in both directions, which is why it is a bump rather than an additive change.
`agents` changed meaning - it was the live SHIP tasks and is now every live worker - so a `v1` consumer reading a `v2` document would draw pipeline boxes for workers that have none.
`out_of_scope` is gone: it existed to name the live workers `agents` excluded, and `agents` now excludes none, so an empty array left in place would be a field whose emptiness meant the opposite of what it used to.
`bin/fm-crowsnest-tui.mjs` refuses any other schema id outright, so the two ship together or neither runs.

`run.waiting_on` is `"answers"` while the run is parked on questions its own reviewer asked, and `null` otherwise; `run.open_questions` counts them.
That park is neither running nor wedged - the reviewer has said everything it can and is waiting on the captain - so it is a field of its own rather than something a reader infers from the step status, which cannot tell the two parks apart.
Both are additive `v2` fields: a consumer that ignores them reads exactly the document it read before.

```json
{
  "schema": "crowsnest-snapshot.v2",
  "generated": "2026-08-08T16:30:00Z",
  "generated_epoch": 1786000000,
  "fm_home": "/home/kiran/projects/gits/firstmate",
  "agents": [
    {
      "id": "fm-eager-dispatch-e2",
      "branch": "fm/fm-eager-dispatch-e2",
      "project": "/home/kiran/projects/gits/firstmate",
      "worktree": "/home/kiran/.treehouse/firstmate-16c429/1/firstmate",
      "window": "firstmate:fm-fm-eager-dispatch-e2",
      "kind": "ship",
      "mode": "no-mistakes",
      "pipeline": true,
      "state": null,
      "run_number": 5,
      "endpoint_alive": true,
      "captain_driving": false,
      "upstream_wait": {"waiting": false, "action": ""},
      "skips": { "local": false, "ci": false },
      "rework": null,
      "worker": { "harness": "claude", "model": "claude-opus-5", "effort": "high" },
      "pr": { "url": "https://github.com/kirangathani/firstmate/pull/25", "number": 25 },
      "collection": { "ok": true, "reason": "", "source": "axi", "at": "2026-08-08T16:30:00Z", "epoch": 1786000000 },
      "run": {
        "present": true,
        "id": "01KZETHEHPT5RQFB14A83FMZCK",
        "status": "running",
        "waiting_on": null,
        "open_questions": 0,
        "error": "",
        "head": "bb73f233e0c0d1a4a0f3d3a2f6d0b4c8e1a2b3c4",
        "db_updated_epoch": 1785999000,
        "db_age_seconds": 1000
      },
      "steps": [
        { "step": "building", "status": "completed", "findings": 0, "duration_ms": 1740000 },
        { "step": "intent", "status": "completed", "findings": 0, "duration_ms": 22 }
      ],
      "active_steps": [
        {
          "step": "ci",
          "status": "running",
          "active_for": "18h32m",
          "active_ms": 66720000,
          "last_activity": "37s ago: log: warning: could not check CI",
          "round": "starting"
        },
        {
          "step": "review",
          "status": "running",
          "active_for": "12m",
          "active_ms": 720000,
          "last_activity": "",
          "round": "1",
          "model": "claude-opus-5",
          "effort": "high"
        }
      ],
      "ci": {
        "collection": { "ok": true, "reason": "" },
        "checks": [
          {
            "workflow": "CI", "name": "Lint shell scripts",
            "started": "2026-08-09T11:49:35Z",
            "status": "COMPLETED", "conclusion": "SUCCESS", "verdict": "passed"
          }
        ],
        "total": 11, "passed": 10, "failed": 0, "pending": 0,
        "skipped": 0, "excused": 1,
        "excused_authority": [
          "firstmate is registered as a direct-PR project, whose PRs are raised without the pipeline by design"
        ],
        "zero_checks_ok": "",
        "head": "bb73f233e0c0d1a4a0f3d3a2f6d0b4c8e1a2b3c4",
        "pr_state": "OPEN",
        "superseded": null
      }
    },
    {
      "id": "nm-ci-duplication-of-effort",
      "branch": "fm/nm-ci-duplication-of-effort",
      "project": "/home/kiran/projects/gits/firstmate",
      "worktree": "/home/kiran/.treehouse/firstmate-16c429/5/firstmate",
      "window": "firstmate:fm-nm-ci-duplication-of-effort",
      "kind": "scout",
      "mode": "local-only",
      "pipeline": false,
      "run_number": null,
      "state": {
        "ok": true, "value": "working", "source": "pane",
        "detail": "harness busy", "reason": ""
      },
      "endpoint_alive": true,
      "captain_driving": false,
      "upstream_wait": {"waiting": false, "action": ""},
      "skips": { "local": false, "ci": false },
      "worker": { "harness": "claude", "model": null, "effort": "xhigh" },
      "pr": { "url": null, "number": null },
      "collection": { "ok": true, "reason": "this worker runs no pipeline", "source": "", "at": "2026-08-08T16:30:00Z", "epoch": 1786000000 },
      "run": { "present": false, "id": "", "status": "", "db_updated_epoch": 0, "db_age_seconds": null },
      "steps": [],
      "active_steps": [],
      "ci": { "collection": { "ok": false, "reason": "this worker opens no PR" }, "checks": [], "total": 0 }
    }
  ],
  "omitted": [
    {
      "id": "fm-arm-lock-gate-q4",
      "kind": "ship",
      "window": "firstmate:fm-fm-arm-lock-gate-q4",
      "reason": "recorded window no longer exists"
    }
  ],
  "github_targets": {
    "prs": [{ "key": "kirangathani/firstmate#25", "owner": "kirangathani", "repo": "firstmate", "number": 25 }],
    "heads": [{ "key": "kirangathani/firstmate:fm/fm-arm-lock-gate-q4", "owner": "kirangathani", "repo": "firstmate", "branch": "fm/fm-arm-lock-gate-q4" }]
  }
}
```

`github_targets` and `ci.read` are additive `v2` fields, written when the collector reads GitHub from `bin/fm-pr-facts.sh`'s saved answer (`FM_CROWSNEST_SNAPSHOT_PR_FACTS`, which `bin/fm-crowsnest.sh` sets).
`github_targets` lists every PR and every branch lookup the rows would have asked GitHub about, each once, so the shared reader asks exactly what is drawn.
`ci.read` is `{key, epoch, hash, error}`: which answer the row was drawn from, when GitHub gave it, its content hash, and why the last round could not refresh it, when it could not.
A PR the saved answer does not hold yet is `collection.ok:false` with reason `GitHub not read yet`, never an absent PR.

Guarantees the renderer is entitled to rely on:

- `agents` is every task whose recorded endpoint resolved at collection time, whatever its kind, ordered `pipeline: true` first; the viewer keeps that order within each repository section it groups them into.
- `pipeline` is always present and always a boolean.
  When it is false the agent carries `state` and empty `steps`, `active_steps` and `ci.checks`; when it is true it carries `state: null` and the pipeline fields below.
- `state` is `bin/fm-crew-state.sh`'s answer, split into its own stated fields and otherwise passed through verbatim.
  `state.ok` false means that read failed or timed out, with `state.reason` saying which; it never falls back to the status log's last line, which is a wake event and not a current state.
- `steps` carries the run's own steps in the run's own order (`step_order`) whenever `collection.ok` is true AND `pipeline` is true, using the tool's own step names, preceded by the synthetic `building` step described below.
  The list is whatever the build that ran it planned, so it differs between builds and is never assumed (see "Each row draws its own run's stages").
  Folding `push` and `pr` into one box is a rendering decision and is not done here.
- `plan` is the stage list a row with NO run is drawn with, and `[]` on every row that has one.
  It is the newest run's step names in that row's own repository recorded by the installed build (`fm_nm_db_plan` in `bin/fm-nm-db-lib.sh` owns the read), and `[]` when no such run exists or the installed build cannot be read.
- `building` is the worker's own phase and is the only step this collector states rather than reads: the tool has no record of the time before its own run existed.
  It measures the CURRENT building phase only, by the captain's rule.
  For the branch's first run its start is the dispatch time `bin/fm-spawned-at-lib.sh` reads; for Run #N with N of two or more it is the moment Run #N-1 last wrote its record, its `updated_at`, so the earlier runs' time is never counted again.
  Its end is the run's own `created_at` from the run index, or - when there is no run - the moment the PR was recorded, described under "A task with no run still ends its building phase" below.
  It reports `completed` with that interval once either end exists, `running` with an `active_steps` entry while neither does, and `unknown` when no record yields a start - never `pending`, which would claim the worker has not begun.
  A recorded PR with no run ends the phase even when no interval can be measured from it - no readable start, or a record dated no later than dispatch - and the step then reports `completed` with a `duration_ms` of `null`, because the PR is what ends the phase and the record's time only measures it.
  It reports `running` AGAIN, from the run's `updated_at` until now, when the branch's latest run ended `failed` or `cancelled` and the task's endpoint still resolves: that run handed the branch back (`branch_sync.state: custody_returned`), so the worker is in its own phase once more, and the run's steps keep their own statuses beside it.
  A gone worker builds nothing and keeps the completed interval.
  Its `active_for` is empty because that string is the tool's own humanising of a step it owns; `active_ms`, which is the only elapsed the renderer reads, is computed from the two epochs directly.
- `rework` is the work after the PR is open. It is a fact about the AGENT and never a step: `{ "active_ms": N }` when there is a PR recorded in that task's own record, no pipeline run to own the work instead, and an endpoint that still resolves, and `null` otherwise, because a gone worker counts time against nobody.
  Its elapsed runs from the recorded PR against the same clock every other elapsed on the document uses.
  The renderer draws it as a marker under the `push+PR` box rather than as a stage, so the row keeps exactly the stages the pipeline has.
- `active_ms` is `active_for` parsed to milliseconds, and it is the only elapsed a RUNNING step has: that step's `steps[]` `duration_ms` stays `0` until it ends.
  The parse happens here because the renderer performs no outside reads and may not invent a time of its own, and it is a number rather than the tool's own string so the viewer can print a live step through the same `dur()` a finished step already prints.
  A shape the parser does not recognise emits `null`, and the viewer then says nothing rather than guessing.
- Step `status` strings are passed through verbatim, never mapped.
  Mapping a status onto one of the five display states is the renderer's job and is asserted exhaustively in its own tests, so a status this script has never seen still reaches the renderer intact rather than being flattened here.
- `collection.ok` false means BOTH reads of the run failed - the CLI and the daemon database behind it.
  `steps` is then empty and the renderer must draw the agent as unknown, never as pending and never as its last-known state.
  These are different claims: pending reads as "not started yet", which is a fact this snapshot does not have.
- `collection.source` is `axi` when the run came from `no-mistakes axi status`, `db` when it came from the daemon's own database, and empty for a worker that runs no pipeline at all.
  See "A CLI that prints nothing is not an absent run" below.
- `collection.reason` names the concrete failure, not a bare exit code: the deadline for a timeout, `axi printed nothing` for a silent exit 0, and otherwise the failed read's own first line of stdout, falling back to stderr.
  The diagnosis is on stdout - no-mistakes writes only its version-update banner to stderr, on every call including the ones that work.
  When the database fallback also failed, its own reason follows as `; db: <error>`, so the row says which source failed how rather than naming only the first.
- `ci.collection` is separate from the agent's `collection`, because a GitHub read can fail while the local read succeeds.
- `run.present` false means no pipeline run exists for that branch, which is the ordinary state of a task that has not yet started validating.
- `run.status` is the daemon's own status for the branch's newest run, verbatim, and `run.error` is that run's recorded error text, empty when it has none.
  The renderer draws a `failed` or `cancelled` run's end on the head line - `run failed: daemon shutting down` - because a nine-column cell cannot hold the reason and a bare FAIL under the step that died left the captain to go and find out.
  Both are additive fields on the same schema.
- `run.head` is the run's own head commit from the daemon's record, and `ci.head` is the commit GitHub reports the PR's checks for, read in the same call as the rollup.
  They differ exactly when the checks describe a head the run has not yet pushed.
- `ci.pr_state` is the PR's OWN lifecycle as GitHub reports it - `OPEN`, `MERGED` or `CLOSED` - read in the same call as the rollup and the head.
  Present and empty means the collector looked and got nothing back: under `--no-ci`, for a link the PR parser refuses, for a failed or timed-out read, and for a reply that carried no such field.
  Present and empty is never read as open, because a merged PR's checks stay green forever and a check tally alone cannot tell a landed PR from one still waiting.
  The key being ABSENT is a different fact and makes no claim either way: it comes from a document whose collector never asked the question, and the renderer then falls through to the checks rather than reporting a read that never happened as a failed one.
  The collector always writes the key, so only a hand-written document can carry an absent one: `bin/fm-crowsnest-snapshot.sh` has exactly two constructors of the `ci` object, and `CI_EMPTY` bakes in `pr_state:""` for every unread reason while `ci_json` passes it explicitly.
  See "A merged or closed PR is not the captain's decision" below for what is drawn from it.
- `ci.zero_checks_ok` names the authority that makes a PR reporting nothing that verified it - no checks at all, or only the excused one - absent CI by decision: `no PR CI` for the project's `data/no-pr-ci/<project>` marker, `CI waived` for this task's signed CI skip, and empty for neither.
  They are the two authorities `bin/fm-pr-merge.sh`'s zero-checks gate accepts, asked in its order through the same owners (`fm_signed_ci_skip` for the signature), so a bare `ci_skip=on` line is never one; it is resolved only for such a PR, and `CI_EMPTY` carries it empty.
- `pr.source` is `record` for a PR in the task metadata or pipeline run, and `github` when the snapshot independently verified a PR on GitHub.
  The latest structured `<state>: PR <url>` report, in any state (`fm_pr_reported_url` in `bin/fm-pr-lib.sh` owns the shape), identifies a candidate for the bounded GitHub check; workers write `working: PR <url> opened` the moment the PR exists, so this holds from opening, whatever CI later does.
  The snapshot checks the head repository, branch, creation time and commit ancestry against the task's origin, checkout and recorded `spawned_at`.
  A verified report naming a different PR from the record replaces it only when GitHub says it opened later, so a stale record yields to the task's newer PR and a newer record is never displaced by an older report.
  When no record or report names a PR, the CI-bearing refresh asks GitHub once for PRs whose head is `fm/<id>` in the task origin's own repository (never the repository gh would default to), and verifies each newest first.
  `pr.lookup` records that branch query: `null` when it was not asked, `{result:"found"}` when it supplied the PR, `"none"` when GitHub answered with no PR from that branch, `"failed"` when GitHub could not be read so existence is unknown, and `"unverified"` when it listed PRs none of which is this task's, whose newest then appears in `pr.reported`.
  The renderer says "PR unknown" for a failed lookup and reserves "no PR" for an answered one.
  An unverified candidate stays in `pr.reported` with its reason while `pr.url` and `pr.number` stay null.
  `--no-ci` skips every GitHub read, the branch query included, and shows the report as unverified.
  The snapshot leaves registration to `bin/fm-pr-check.sh`, which the watcher runs on the same report line (`bin/fm-watch.sh` `record_reported_pr`), absorbed or not.
- `ci.superseded` is `null` when the checks describe the head that will land, or the question was not asked - under `--no-ci`, with no run, with a run that has ended or not yet completed its `rebase`, or for a gone worker.
  Otherwise it is `{ "main_moved": bool, "new_commits": bool, "reason": "" }`: whether the two heads sit on different bases against the default branch, and whether the branch's own content changed, read with `git merge-base` and `git patch-id` in the run's own worktree.
  When that comparison could not be made both booleans are `null` and `reason` says why; the renderer then states only what is certain.
  See "The CI cell's colour is its verdict, and a superseded head is yellow" below for what is drawn and why the daemon's `base_sha` is not consulted.
- `run_number` is how many distinct pipeline runs that branch has had, counted in the daemon's own `runs` table and INCLUDING the run the document describes, so the current run is `Run #N` where N is that count.
  One `no-mistakes axi run` is one run, so a run that fails or is cancelled and is restarted from building is the next number; the auto-fix rounds INSIDE a single run are not, and the view already states those as `auto-fix n/3`.
  It is `null` - never `0` - for a worker that runs no pipeline, for a branch with no run yet, and when the database could not be read, and the renderer then draws nothing rather than a placeholder.
  It is an additive field: a `v2` consumer that does not know it is unaffected, so it carries no version bump.
- `captain_driving` is on every agent, of either kind, and is true when the captain has taken that worker's window for himself by either route: `state/<id>.monitor-exempt` exists for that task (`bin/fm-monitor.sh --exempt`, removed by `--unexempt`; AGENTS.md section 2), or a tmux client is viewing its window with a recent keystroke (`docs/captain-driven.md`).
  The collector reads PRESENCE alone; verifying the signature inside it is `bin/fm-monitor.sh`'s own job, not a read-only collector's.
  It is an additive field for the same reason `run_number` is: a `v2` consumer that does not know it is unaffected, so it carries no version bump.
- Every entry of `agents` has a recorded endpoint that resolved at collection time, unless `--include-dead` was passed.
  `omitted` names every task held back for that reason, of any kind, and is always present and empty when there is nothing to report.
- `ci.passed`, `ci.failed`, `ci.pending`, `ci.skipped` and `ci.excused` partition `ci.checks`, and their sum is always `ci.total`.
- `skips` reports the captain's testing skips as the task's own `state/<id>.meta` records them, read through `bin/fm-testing-skip-lib.sh`.
  It is a report of what the record says, never an authorization: the flag line alone is reachable by a worker, and the signature beside it is what grants anything.
- `worker` is on every agent and names which LLM the worker itself runs on, from the `harness=`, `model=` and `effort=` fields `bin/fm-spawn.sh` wrote into that task's own `state/<id>.meta` at dispatch.
  A missing field, and the recorded word `default` - which says the harness picked, and is not the name of any model - both reach the wire as `null`, which the renderer draws as a dash.
- An `active_steps` entry for a step that launches an agent carries `model` and `effort`: which LLM the run launched for that step.
  A step that launches none carries NEITHER FIELD, which is a different claim from a null - the question is not asked of the pipeline's own shell work, and the renderer draws no label there rather than a dash.
  A null `model` on a step that does carry the field means the attribution below found no answer, and the renderer draws a dash.
- Raw model ids reach the wire; mapping one to the captain's short form is the renderer's job, and an id this repo has never seen still reaches the screen as itself.
- `stage_agents` is on every pipeline agent: `{<step>: {model, mode, effort}}` for each step the run's own records name, each field `null` where they name none and `{}` for a run with no such record or no run at all.
  `mode` is `single` or `council` for a review. "Which LLM is doing the work" below owns the read order.
- `catch_up` is on every pipeline agent, `null` unless the task has an open PR and no live pipeline run - a live run brings main in itself, through its own rebase step, and keeps drawing it as before.
  Otherwise it is `{state, reason, ahead}`; "Catching up with main" below owns the states.
  `ahead` is how many commits the worker's own copy holds that the PR does not, `null` when `state` is `unknown`, and `reason` is the plain reason for an `unknown`.

### Which LLM is doing the work, and where each cell's answer comes from

The label rides every cell, under its WHO name, and stays once the stage finishes ("Five lines under every box" above owns the layout).
It is two rows, one axis on each: a step cell's text field is eleven columns and the widest pair - `fable 5.1` and `xhigh` - is fifteen, and `opus` is a different claim from `opus 5`.

**A no-mistakes agent's model, effort, and whether a review is one reviewer or a council come from the run's own records first**, read in the captain's order in the run-index query the snapshot already makes, so a refresh starts no new process:

1. The daemon's `step_agents` table, one row per run and step (`run_id`, `step_name`, `mode` - `single` or `council` -, `reviewers`, `model`, `effort`, `updated_at`), written when a step STARTS, so it answers for a step still running.
2. Else that run's finished `agent_invocations`, whose rows appear only when an agent finishes: any `review-plan` or `review-assignment` row there is a council and a `review` row a single reviewer, and the model is the step's latest invocation's. It records no effort.
3. Else nothing, which a review draws as `reviewing` with no model.

Either table may be absent from an older daemon's database; that is the next case down, never an error.
It is never inferred from log text or diff size.
The answer reaches the wire as `stage_agents` (below); the transcript attribution that follows is the fallback for a stage still running that neither table names yet.

Three different questions sit behind those rows, with three different machine records.

**`building` is the worker's own model**, from the `model=` and `effort=` fields `bin/fm-spawn.sh` wrote into that task's `state/<id>.meta` at dispatch.
The recorded word `default` means the harness chose, so it is emitted as absent: a dash is honest and `default` is not the name of anything the captain can reason about.

**A pipeline step's model is the one the run launched for that step**, because nothing in the task's own record says what the pipeline launched its agents as.
The pipeline runs the `claude` CLI from the run's own worktree, and the only machine record of what actually ran is the transcript Claude Code writes under `$HOME/.claude/projects/`, in a directory whose name ends in that run's ULID.
A session is attributed to a step by its own start time - the timestamp of the transcript's first record - falling inside that step's active window, which is the last `active_ms` of it.
Several sessions matching is the ordinary case, not a fault: a step's agent and any subagent it spawned all start inside that window.
They are one answer while they agree; where they disagree the attribution is genuinely ambiguous and the model is null, which draws as a dash.
No session in the window is null for the same reason - the run-level value would be an answer about a different step.

The last record with `"type":"assistant"` and a real `.message.model` in the newest chunk of a session file gives the model, and the sibling `.effort` field on that same record gives the effort when it carries one.
A `"model":"<synthetic>"` record is skipped: it is Claude Code's own placeholder for a turn no model produced, and it is frequently the newest assistant record in the file.
Reading is bounded - only the last 256KB of a file are parsed, and the whole file only when that chunk holds no assistant record at all - because these files reach tens of megabytes and the collector runs on a cadence.

**A step that launches no agent is not asked the question at all.**
`rebase`, `lint`, `push`, `pr` and `ci` are the pipeline's own shell work, and a dash under one of them would read as "nobody recorded which model" where the truth is that no model is involved.
So the collector puts the fields only on the steps that do launch one, and the renderer draws a label only where the fields are present.
That distinction is load-bearing rather than cosmetic: `ci` runs for hours, so its window contains sessions belonging to every agent step before it, and attributing by window alone would have labelled it with whichever of them ran last.

Which steps those are is read from the pipeline's own behaviour rather than assumed.
Evidence, run `01M1VAGQM160X68A8GQS5YND1Z` on this host, 2026-09-07: it completed all nine steps and left exactly five session transcripts behind - one per agent it launched, which is `intent`, `review`, `test` and `document` plus a fix round, and a fix round reuses its own step's name rather than adding a tenth.

`~/.no-mistakes/config.yaml` is deliberately not consulted for any of this.
It states what the NEXT run will use, so a run already under way on a different model would be labelled with a model it is not using - which is exactly the guess these fields exist to replace.

The fleet view is where the captain compares one worker against another, which is where the question "which of these is on which model" is actually asked.

A worker with no pipeline has no step cells to hang a label on, so its own model rides its facts row instead, beside its state.
It is painted cyan there, never one of this view's alarm slots: a label naming which model is working is an identity, never a fault, and a healthy idle second mate's row must carry no alarm colour at all.

### The row starts where the work does

The row used to begin at `intent`, the pipeline's first gate.
Most of a task's life happens before that: the worker reads the brief, writes the change, and commits it, and only then starts a run.
For all of that time the row drew nine pending boxes and nothing else - a frame that says a task exists and nothing whatever is happening to it.

`building` is that phase, and both of its ends are machine records rather than reports.
It starts at the earliest durable trace dispatch left behind, and ends when the daemon created the run for that branch.
The start needs two files because neither alone survives the task's life: `bin/fm-pr-check.sh` rewrites `state/<id>.meta` whole when a PR is recorded, moving its modification time to long after the phase being measured, while `state/<id>.status` is only ever appended to, so its birth time survives that rewrite.
The earliest of the two is the answer, and a start later than the run it is supposed to precede is treated as no start at all - the cell reports unknown rather than presenting a negative interval as a plausible short one.

No testing skip removes it.
Under `local_skip` the worker still implements the change by hand, and drawing the phase as skipped would say the work itself did not happen.

### A task with no run still ends its building phase

A `direct-PR` project never enters the pipeline at all, so `run_created` is `0` for every one of its tasks permanently and the end above never arrives.
The captain saw the consequence on 2026-09-07: `building running 3h54m` on a task whose PR had been open for hours, with every pipeline cell drawn skipped beside it.

A recorded or independently verified PR ends building.
For a recorded PR the duration uses the modification time of the metadata containing `pr=`.
For an independently verified report the duration uses GitHub's `createdAt`.
A delivered PR with no usable interval still ends building.
An unverified report leaves completion unknown.

What happens after that PR is `rework`: answering review, which on a `direct-PR` project is the whole of the rest of the task's life.
Ending `building` at the PR without saying so would draw a live worker as a row of finished boxes.

It is a MARKER, not a stage. It rides the second timer line under the `push+PR` box, whose own aftermath it is, and it is drawn dim because it reports work still going on rather than a verdict on the stage above it.
A column of its own would have said the row grew a stage the pipeline does not have, and would have changed what `steps` carries for every task on the fleet - so `steps` stays exactly the nine the tool names plus `building`, and the wire carries the rework fact on the agent instead.

### The `since PR` caption reads in plain words, or drops the duration rather than cut it

The captain's ruling, 2026-09-15: the marker's old caption, `rework <dur>` in `dur()`'s own seconds-precise shape, arrived on screen as `rework 2m3…` - cut mid-digit by `fit()`'s one-column ellipsis inside the push+PR box's 11-column cell (9 plus its border), and he could not tell what it meant.

Two changes, in the same spirit as "Text that does not fit says so" above.
The word changed from `rework` to `since PR`: the caption names what the clock is timing rather than relying on the box label above it to supply the noun.
The duration is rounded to the coarsest unit pair that still says something - `<h>h<mm>m` once the count reaches an hour, bare minutes below that, bare seconds below a minute - because seconds-of-minutes precision is not legible at this cell's width whatever the word count wanted.

`since PR` alone is 8 columns, and the cell is never narrower than 9, so the bare phrase always fits.
The duration is appended only when the WHOLE caption - `since PR` plus a space plus the rounded duration - still fits the cell; otherwise it is dropped entirely, never cut with an ellipsis.
An hours-scale duration routinely does not fit an 11-column cell (`since PR 2h03m` is 14 columns), and that is not a defect: a caption that says `since PR` with no number is still true and legible, where an ellipsis-cut duration is neither.

### Five check classes, because three folded two facts away

The three original buckets folded two different facts into passing and failing, and both folds reached the captain's screen.

`PR must be raised via no-mistakes` greps a PR body for a string only the no-mistakes pipeline writes.
Firstmate is registered `direct-PR`, so its PRs are opened with `gh pr create` and that string is never there: the check cannot pass on a firstmate PR by construction.
`bin/fm-pr-merge.sh` has always excused exactly that check on exactly that authority, and the view knew nothing about it, so it boxed `GITHUB CI` in red with `10/11 FAIL` over PRs the merge gate would have taken - observed on both live agents at once, 2026-08-09, against GitHub reporting 10 passed and 1 failed of 11 on both.
An indicator that is red whatever happens is an indicator nobody reads, which destroys the one thing this view exists to provide.

A job GitHub reports `SKIPPED` verified nothing, and was counted as passing.
Under a captain-authorised CI waiver the expensive lint and test jobs are exactly those jobs, so a waived PR read as more verified than it was.

Both now have a class of their own.
The excusal is resolved through `bin/fm-attestation-lib.sh`, the same owner `bin/fm-pr-merge.sh` reaches its verdict through, and only when that exact named check is actually failing - so an ordinary green PR pays none of its cost, a pending check of that name is never excusable, and a renamed job simply stops being recognised, which costs a merge rather than granting one.
The authority is what decides, never the name: the same red check on a `no-mistakes` project with no signed skip stays a failure.

The split does change what `passed` means: a job GitHub reports `SKIPPED` is no longer inside it.
The total is unchanged, every check still lands in exactly one class, and every class is on screen, so the comparison against `gh pr checks` below still holds at the total and is now made against a row that distinguishes one more thing than a single pass-or-fail split can.
It changes nothing the merge gate DECIDES: `bin/fm-pr-merge.sh` still treats a `SKIPPED` check as passing, and this splits only how it is reported.

The captain's standing rule governs the display, and he has ruled it three times:
every class is named on every render, zeros included; a green or ready flag only when every class is clear; and a class that was never evaluated renders as a dash, never as a `0`.
Five counts do not fit the 15-column timer under a 13-wide cell, so they live on a line of their own with the words spelled out rather than being thinned to fit - the rule allows compact labels or a legend, never a dropped count.

That line is shared with the skip disclosure when a task carries one, and their order was measured rather than chosen.
With the sentence in front the pair ran 124 columns, so a 120-column terminal cut the tally mid-class.
The counts therefore come first: the sentence is the half that can shorten, because the stages above already say `skipped` in their own colour, so it explains what is on screen rather than being the only trace of it.

### The CI counts must agree with `gh pr checks`

That is the comparison the captain makes, and two things had to be fixed for it to hold.

A re-run leaves its earlier attempt in `statusCheckRollup`, so the rollup holds more entries than there are checks.
PR 40 held 13 entries for 11 checks and was reported as `11/13` with two failures where `gh pr checks 40` reports 10 of 11 passing and one failing.
The latest attempt of a workflow-plus-name is the verdict; the rest are superseded and counted nowhere.

The three buckets must also partition the checks.
Reading `conclusion` without first checking `status` counted PR 33's re-running `Repo invariants` as both passed and pending, on the strength of a conclusion its previous attempt had left behind - 8 + 3 + 1 buckets over 11 checks.
A check that has not `COMPLETED` has no verdict yet, whatever field is still sitting on it.

Verified 2026-08-09 against seven real PRs on this repository, comparing the collector's counts with `gh pr checks <n>`:

| PR | `gh pr checks` | collector, before | collector, after |
|---|---|---|---|
| 40 | 11 total, 10 pass, 1 fail | 13 total, 11 pass, 2 fail | 11 total, 10 pass, 1 fail |
| 33 | 11 total, 7 pass, 3 fail, 1 pending | 11 total, 8 pass, 3 fail, 1 pending | 11 total, 7 pass, 3 fail, 1 pending |
| 39, 38, 37, 36, 35 | 11 total, 10 pass, 1 fail | - | 11 total, 10 pass, 1 fail |

### The checks must come from the PR's own repository

`gh pr view <n>` with no `--repo` resolves the repository from the working directory, and the collector runs from the firstmate root while a task's PR belongs to that task's project.
Measured 2026-09-07: ELN PR 28, which carries four checks (`ci` passing, a pending review gate, and two Vercel checks), rendered as `11/11` because firstmate PR 28 is a merged, green, eleven-check PR of the same number, and ELN PR 29 rendered `10/11 FAIL` from firstmate PR 29.
The recorded link is therefore read through `fm_pr_url_parse` in `bin/fm-pr-lib.sh`, the one owner of that grammar, and every `gh pr view` is qualified with `--repo <owner>/<repo>` from it.
A link that parser refuses is reported as an unread CI cell carrying the reason, never as a number guessed off the end of the string.
### The run read has to happen in the project

`no-mistakes axi status --run <id>` resolves the repository from the CURRENT WORKING DIRECTORY.
The run id scopes which run inside that repository; it does not say which repository.

So the command inherited whatever directory the captain opened the view from, and from anywhere outside a git repository it failed on every task that had a run at all.
The captain ran `bin/fm-crowsnest.sh` from the home directory and every row at once read `unreadable: axi status failed (exit 1)`.

Verified on this host, 2026-09-07, against a real completed run:

| cwd | result |
|---|---|
| `~` | exit 1, `error: repo not initialized (run 'no-mistakes init' first)` |
| `/tmp` | exit 1, `error: not in a git repository` |
| the project | exit 0, the run's TOON |

The task's own recorded project path is the repository that run belongs to - it is the same value the run index is keyed on - so the read is done from there, inside a subshell.
The collector reads several tasks in one pass, and one task's directory must not be carried into the next.

A recorded project that no longer exists is not a reason to refuse the read.
The daemon does not scope `--run` to the resolved repository - a run id read from any gated directory returns that run - so the directory change is a precondition to satisfy, not a lookup key.
With the directory gone there is nothing better to do than read from where the collector already is, which is what it did before this change and is no worse; refusing instead would let a removed clone break a read that would otherwise have worked.

The diagnosis is on STDOUT, not stderr.
Stderr carries only the version-update banner, which is written on every call including the ones that work, so a reader that took stderr for the error would report a bare exit code forever - which is exactly how this defect stayed invisible: the collector was holding `error: repo not initialized` in a variable at the moment it decided to say nothing but a number.
`collection.reason` therefore carries the failed read's own first line of stdout, falling back to the first line of stderr that is not that banner, with a timeout named as itself.

The two streams stay separate rather than being merged with `2>&1`: the banner in the stdout stream would corrupt the TOON parse.

## A CLI that prints nothing is not an absent run

Measured 2026-09-07 on no-mistakes v1.37.0, on this host:

| command | exit | stdout |
| --- | --- | --- |
| `no-mistakes axi status --run 01M1YFPB01T3AR66BPT6Y6JSXM` | 0 | empty |
| `no-mistakes axi status --run 01M1YFH9YHQEVK03GQ75QQQ6DC` | 0 | the normal 18-26 line body |
| `no-mistakes axi status --run 01M1Y5G49ZGVGM08Y38Q105ZTY` | 0 | the normal 18-26 line body |

The first run was healthy: `~/.no-mistakes/state.sqlite` held its row and its nine `step_results` (intent and rebase completed, review running, the rest pending).
The database was the truth and the CLI's rendering was what failed.
Firstmate saw the row as `unreadable: axi status failed (exit 0)` with every step `?`, and `bin/fm-crew-state.sh` lost its run-step source for that task entirely.

Exit 0 with an empty stdout is therefore its own outcome, neither a success nor the failure an exit code describes, and it falls back to reading the run from the daemon's own database.
`bin/fm-nm-db-lib.sh` is the single owner of that read for both callers.
It renders what it finds as the same TOON `axi status` prints, so each caller keeps the parser it already had for the real tool's bytes and nothing about the step-to-state mapping changes - only where the record was read from.

The read is always `sqlite3 "file:<path>?mode=ro"` against the live file, and never a copy.
The daemon runs SQLite in WAL mode, so the committed tail of every recent write lives in the sibling `-wal` file and not in `state.sqlite` at all.
Verified 2026-09-07 on that same run: a copy of `state.sqlite` alone read `review=fixing` and `test=pending` while the live file read `mode=ro` read `review=completed` and `test=awaiting_approval`.
A copy that must be taken has to carry `state.sqlite`, `state.sqlite-wal` and `state.sqlite-shm` together.

The source is never silent.
`collection.source` says `db` on the wire, and the viewer prints a muted `run read from database` beside that agent's name, so a database read is never mistaken for the CLI's own view.
`bin/fm-crew-state.sh` appends `run read from database` to its own detail for the same reason.

`unreadable` now means both sources failed, and `collection.reason` names each: `axi printed nothing; db: no steps recorded for <run>`.

## A merged or closed PR is not the captain's decision

On 2026-09-16 the view drew PR 92 - merged at 23:17:58Z the night before - as `GITHUB CI 11/12 passed` beside `pre-merge your word`, and the header counted `1 ready to merge`.
A merged PR's checks stay green forever, so nothing in a check tally can tell a landed PR from one still waiting; the collector had never asked for the PR's own state, only for its rollup and its head.

The PR's state now rides that same read (`ci.pr_state`), and ONE function decides whether the PR is still the captain's to decide: `premergeVerdict` in `bin/fm-crowsnest-tui.mjs`.
The pre-merge cell and the header's ready-to-merge count both read it, so a row cannot park on a decision the line above it has not counted, or the other way round.

| PR state | pre-merge cell | counted ready | why |
|---|---|---|---|
| `MERGED` | green `merged` | no | the merge is what this box was waiting for, so it reports it |
| `CLOSED` | `closed` / `not merged`, in the unknown colour | no | not a check failure and not a pass, so it gets neither colour and the words say what happened |
| present and empty, with every check green | `not read`, in the unknown colour | no | the collector looked and got nothing back, and an empty cell reads as "not reached", which is a different claim from "nobody could find out whether this is still open" |
| absent, with every check green | amber `your word` | yes | no claim either way, from a document whose collector never asked, so the checks decide as they always did |
| `OPEN`, with every check green on the head that will land | amber `your word` | yes | the only state that is a decision |
| `OPEN`, with no checks and a `ci.zero_checks_ok` authority | amber `your word` | yes | the merge gate takes it on that authority, so it is a decision like any green PR; seen 2026-11-24 on PR 139, a direct-PR task pushed with `[skip ci]` under a signed CI skip, drawn with an empty pre-merge cell while it was open |
| a recorded PR whose checks were not read (`--no-ci`, or a failed read) | `not read`, in the unknown colour | no | nobody knows whether it is still open, and an empty cell would claim it was not reached |
| anything, with checks that are not a pass | empty, `pending` | no | unchanged; the CI cell beside it states that wait |

The PR's own lifecycle is asked FIRST, so a merged or closed PR carrying a red check still reports what happened to it rather than a verdict about checks nobody is acting on.
The `GITHUB CI` cell beside it is unchanged in every case: the checks it reports are the checks that ran, and what moved is only whether anyone is being asked about them.

## The CI cell's colour is its verdict, and a superseded head is yellow

Two things the captain saw on 2026-09-15 came from one cell carrying two meanings.
`GITHUB CI` drew a fully green PR as an amber box reading `4/4 your word`, because amber was both "parked on the captain" and "not green", and he read it as a failure.
And that PR's checks were for head `4a22cbba`, pushed by a run that had since been cancelled, while the row's `review` box was 28 minutes into Run #5 on a head that had not been pushed - so the header counted `1 ready to merge` for a head that would never land.

The captain's ruling, recorded here as the contract:

| CI cell | colour | first row | why |
|---|---|---|---|
| every check finished and one failed | the failure colour | `N/N FAIL` | unchanged |
| checks still running on the head that will land | white, with the runner | `N/N` and its elapsed | unchanged, and it now holds whether or not one has already failed - see the section below |
| every check passed on the head that will land | green - `PAINT.passed`, the runner band's own centre token | `N/N passed` | the colour is the verdict and nothing else |
| passed, or running, on a head the live run will replace | yellow | the sentences below | never bright green, so nobody is tempted to merge a head that will not land |
| a recorded PR reporting no checks, or only the excused one, with a `ci.zero_checks_ok` authority | the skipped colour | `no checks` or `nothing ran`, with the authority beneath | absent by decision, which the merge gate accepts, so neither the unknown colour nor "not reached" |
| the same with no authority | the unknown colour | `no checks` or `nothing ran` | the merge gate refuses it, so nothing is offered |
| not read, no PR | unchanged | | |

The tally line's parenthetical follows the same rule as the counts above it.
`no PR` is a claim, and it is made only when the row knows: a task's PR reaches it either from firstmate's own record or from the pipeline run's own `pr:` field, so when the run could not be read at all neither has answered and the line says `PR unknown: could not read this task's pipeline`.

Waiting on the captain's word is a separate fact from the checks' verdict, and it moves to the box that actually waits for it: when the cell is green and the PR is still open, `pre-merge` draws amber with `your word` (see the section above).
Yellow is unambiguous on the CI cell only because that phrase has left it.

The superseded cell says why on its two timer rows, because the rows below them now say who runs the cell (2026-12-29): `main moved,` / `must retest`, `new branch` / `commit, retest`, or `main moved, new` / `commit, retest` when both hold, in the captain's order.
His full sentences, `main moved, must retest` and `new branch commit, must retest`, needed five rows together, which that layout no longer has, so they were shortened to fit two.
The checked commit's sha rides the facts line, `checks ran on commit 4a22cbb`, whenever the collector read it.
When the heads differ but the comparison could not be made, the cell says `branch changed, must retest`, which is the one thing then certain.

How the collector decides, and why not from the daemon.
`runs.base_sha` is NOT a main base: on `fm/eln-location-no-project-l3` every run's `base_sha` was the previous run's `head_sha`, and the first run's was `0000000`, so it cannot say whether main moved.
The read is `git merge-base origin/<default branch> <head>` for each head, in the run's own worktree (`runs.worktree_dir`): the pipeline's fix commits live in the daemon's mirror and not in the project clone, where the run head was `could not get object info` on the same day.
`main_moved` is the two bases differing.
`new_commits` is the set of `git patch-id --stable` over each head's commits above its base differing, which counts an added, dropped, or amended commit and does not count a pure rebase.
Measured on that branch: the checked head's base was `161ab53` and the run head's `0344f7e`, with 21 patch-ids in common and 2 only on the run head, so the real state was both.
The comparison is claimed only on the evidence for it: a GitHub head that was read and differs from the run's own, a run still going on a worker still there, and a `rebase` step already completed - before that the run has not decided what it will push.

One more colour changed under the same ruling.
Every finished box - `PAINT.done`, including a finished `building` - is the runner band's centre green, so a row reads green up to the box the runner is circling, white for that one, dim beyond; the trail is built from the named painters so the three uses are one token.
`Run #N` stayed red under that ruling, because he had not asked for it to change; on 2026-09-24 he did, and the section below is where it went.

## A failure is the CI cell's verdict only once nothing is still running

The captain, 2026-09-24: "when we fail github ci in one run, it reads something like 10/12 FAIL and turns red. Then we move back to the coding agent and rerun the pipeline. But then when we get to the Github CI stage again, we now progress from 1/12 2/12 ... but the whole time we are progressing it just says FAIL as well and is red instead of showing the runner bar, and running or something."

His reading was that the red was left over from the previous run.
It was not, and the two candidate mechanisms were ruled out against the PR he was watching before anything changed.

Measured on `kunchenguid/no-mistakes` PR 1104, head `ca88ebdb`, 2026-09-24:

```
gh pr view 1104 --repo kunchenguid/no-mistakes --json statusCheckRollup,headRefOid,state
-> 13 rollup entries, head ca88ebdb1c1c3c4ecf870d98d84de8dafb2e2607, state OPEN

gh api repos/kunchenguid/no-mistakes/commits/ca88ebdb.../check-runs
-> 13 check runs, every one of them on that same head
```

- Not a stale head.
  `gh pr view --json statusCheckRollup` reads the rollup of the PR's LAST commit, and all thirteen entries matched the thirteen check runs GitHub holds for that commit.
  Nothing from a previous head was in it.
  The thirteen collapse to twelve checks because `PR must be raised via no-mistakes` had been re-run, which the collector's workflow-plus-name supersession already handles.
- Not the excusable check either.
  `PR must be raised via no-mistakes` PASSED on this PR - it is an upstream PR the pipeline itself raised - so the attestation excusal was never reached.

What actually happened is in the check-run timings:

| check | conclusion | started | completed |
|---|---|---|---|
| `Greptile Review` | failure | 10:06:54Z | 10:09:48Z |
| `test (ubuntu-latest)` | success | 10:06:55Z | 10:14:13Z |
| `test (windows-core)` | success | 10:06:54Z | 10:15:59Z |
| `test (macos-latest)` | success | 10:07:00Z | 10:18:54Z |
| `test (windows-git)` | success | 10:06:55Z | 10:24:02Z |
| `test (windows-steps)` | success | 10:06:54Z | 10:24:31Z |

One check went red three minutes in and the slowest ran for another fifteen.
`ciVerdict` returned `failed` on `failed > 0` before it ever asked whether anything was still pending, so for those fifteen minutes the cell drew a finished-failure verdict - `7/12 FAIL`, red, no runner - over a run that was still going, beside a counter the captain could watch climbing.
Both facts were true and the cell was telling him only one of them, in the shape that reads as final.
It is the same on the first pass through the box as on the fifth: nothing about it depends on there having been a previous run.

So a failure is this cell's VERDICT only when there is nothing left to hear from.
While any check on this head is still pending the cell stays `running` - the runner band, the white box, `N/N` beside its elapsed - and states the failure in its own words on the detail row below: `1 fail so far`, in the failure colour.
`12 fail so far` is fourteen columns inside a fifteen-column row, so the count never needs shortening.

Neither half of that is optional.
Dropping the failure until the run finished would cost the captain the fifteen minutes he could have spent fixing it, and painting the whole cell as a failure is the final claim this rule exists to stop making.
The full tally on the facts line is unchanged and has always carried the fail count; what changed is that the cell no longer contradicts it.

A failure on a head the live run will replace is a separate question and is unchanged: a red head is a red head, superseded or not, which is the 2026-09-15 ruling recorded above.

## Catching up with main

ELN PR 144 was green on 2026-12-29 when another PR merged, so its worker was told to merge main in and push.
No pipeline run starts for that, and the view kept every box green, `8/8 passed` and `your word`, as if nothing was happening; PR 141 showed the same while its branch held 12 unpushed commits.
The collector now states where such a branch is (`catch_up.state`), and every state is read from git and firstmate's own records, never from a worker's prose:

| state | when | drawn |
|---|---|---|
| `behind` | the pushed branch does not contain main's current tip, and nothing has been done about it | `behind main` in purple on the head line, no band |
| `merging` | a merge is in progress in the worker's copy (`MERGE_HEAD`), or firstmate has told the worker to do it - its `bin/fm-stale-base.sh --ack` at this base - and the branch does not contain main yet | `merging in main` in purple, and a purple band |
| `merged` | the worker's copy contains main and the PR does not | `merged main, not pushed yet` in purple, and a purple band |
| `unpushed` | level with main, but the worker's copy holds commits the PR does not | `N commits not pushed yet` in purple, no band |
| `level` | pushed: the PR holds everything the copy does | nothing; GitHub CI shows the new version's own checks, pending until they finish |
| `unknown` | anything that could not be read | `up to date with main? not read: <reason>` in the unknown colour, and pre-merge `not read` |

While a branch is `behind`, `merging`, `merged` or `unpushed`, the GITHUB CI cell says `for old version` in purple over its tally, pre-merge does not say `your word`, and the PR is not counted in the header's `ready to merge`, because its checks describe the version before the worker's own.
The words sit on the head line where a run's end is drawn, ahead of it.
The band runs round the stage the branch is at, the first box that has not finished - GITHUB CI once its checks are marked old; a captain-chosen bar colour keeps its colour throughout.
No new box is drawn and the merge box gets no new state.

`bin/fm-stale-base.sh --records` is the one owner of "is this branch behind main" and of its acknowledgement; the collector reads it rather than asking a second time, and adds only what that question does not cover, read from the worker's copy without writing to it: whether a merge is in progress there, and whether the copy holds commits the PR does not.
The PR's head is GitHub's when the CI read already brought it and the commit is in the local store, otherwise the pushed branch; no network call is added.
Freshness of main is the clone's, which `bin/fm-fleet-sync.sh` advances on every merge.
The records read is started at the beginning of each row and joined after that row's GitHub read, so its git work hides behind a network wait.

## A no-mistakes restart is not a failure

Installing a new no-mistakes restarts its service, and every run in progress is recorded `failed` with exactly the error `daemon shutting down` (59 runs in the captain's database on 2026-12-29).
The view drew that as `run failed: daemon shutting down` and FAIL on the step it was at, though nothing was wrong with the code.
That exact error, matched exactly and never by a looser word, now draws `stopped: no-mistakes restarted` on the head line in the terminal's own foreground colour, and the step it was on as `stopped`, in no verdict colour.
When every step up to the PR had finished and only the pipeline's own CI watching was cut off, there is no run message at all: GitHub's own checks are the truth from there.
Any other failure, `daemon crashed during execution` included, keeps its FAIL and its own message.

## A local testing skip granted after earlier runs

A local testing skip granted after the branch had already run no-mistakes makes those runs history (the captain's rule, 2026-12-29): ELN's Bureaucrat was granted one after run #10 and kept drawing run #10, its FAIL and "daemon shutting down".
When the skip's `local_skip_granted_at`, which `bin/fm-authority.sh` writes, is later than the newest run's creation, the collector emits no run for the row - no number, message, times or results - and its `plan` is that run's own stages, so the view draws the whole pipeline with every stage no-mistakes would have run in the skipped blue, `skipped` under it and nothing else.
Building, push+PR (`by hand`, `crewmate`), GITHUB CI and pre-merge are drawn as usual; GITHUB CI, with no run timing it, reads `N/M running` while its checks run.
A run created after the grant is drawn as a normal run.
With no readable grant time, a run still going is drawn as today and a finished one counts as history.
A local-skip task that never ran no-mistakes draws the short line, building to pre-merge, and a direct-PR project is unchanged.
`tests/fm-crowsnest-snapshot.test.sh` holds the captain's approved picture of Bureaucrat's case as one end-to-end test.

## The `rebase` box is labelled `merge`

By the captain's order of 2026-12-29 the box for the `rebase` step is labelled `merge` everywhere the view draws it.
The label only: the step's name in no-mistakes and in the snapshot data stays `rebase`.

## Pink, not red, and the run counter on every row

Two rulings from 2026-09-24, in his words: "change the run numbers to make them pink instead of red", and "change the githubci FAIL and other failed boxes to the same pink not red".

He called `sgr("94")` pink then, the slot `scouting` and `skipped` already use, so nothing here was a new colour; his screenshots of 2026-12-29 show that slot as blue, the same as `skipped`, and he calls it blue: `PAINT.failed` moved into that slot and every failure on the view follows, because they all read the table rather than painting themselves.
That is the whole of the change: the `GITHUB CI` cell's `FAIL`, a failed stage box, a compact row's `failed` state word, and the note naming how a run ended.
`sgr("91")` has no remaining use and is gone, so there is no second failure colour left to drift.

`magenta`, `sgr("95")`, is deliberately NOT merged into it.
It means the view could not find out - an unreadable collection, an unknown status, a PR state nobody could read - and "nobody knows" has to stay tellable apart from "this failed".

One consequence is worth stating rather than discovering: a failed box and a skipped box now wear the same colour, told apart by the word underneath.
That is the reverse of why `skipped` was given a slot of its own, and it is the captain's call rather than an oversight - he asked for this colour twice, by name, on the same day.

The run counter moved to the same slot and, by his 2026-09-16 ruling, is now drawn on every row.
"why does it say run #1 for this agent but doesn't say that for any of the other agent even though they are also on their first runs... make it consistent."
The rows he was comparing were self-consistent - the bare ones had no run at all - but a blank said that in exactly the way it also said two other things, so three facts arrived as the same nothing.

| what the row knows | mark |
|---|---|
| this branch has had N pipeline runs, the one on screen included | `Run #N` |
| no run exists yet: still building, or a worker that runs no pipeline | `Run -` |
| the collector could not read this task's pipeline | `Run ?` |

The first two are pink; the third wears the unknown colour, because it is not a reading at all and his standing rule is that a thing never evaluated must never look like one that was.

## The PR number rides the connector leaving push+PR

The number is drawn on the row under the arrow between `push+PR` and `GITHUB CI`, so it reads as belonging to the connector rather than to either box.
It comes from the snapshot's `pr.number`, which the collector derives from the recorded link through `fm_pr_url_parse`, so the number on screen and the repository the checks came from are the same reading.

A task with no PR recorded gets a dash there, never blank: not evaluated and absent are different answers and a blank space says neither.

That one gutter is never narrower than five columns, whatever spacing the rest of the frame is drawn at.
Five holds `#9999`; a wider number is clipped rather than allowed to widen the gutter, because a gutter whose width came from a value would put two agents' cells in different columns on the same frame.
The widest ordinary spacing is already five, so at full width nothing moves.

## A direct-PR project draws the journey it actually takes

`direct-PR` is a delivery mode, not a testing skip: the project's workers push and open the PR themselves and no validation pipeline ever runs.
So every stage that mode removes is drawn as `skipped`, in the same blue a captain-authorised local skip already uses, and the title names `direct-PR` as what authorised it.
A testing skip is a separate axis and is named beside it by the flag the captain actually passed - `--local-skip`, `--ci-skip` - read from the task's own record.

The mode is read from `state/<id>.meta` and carried on the wire, never inferred from an absent run: a wedged worker and a pipeline that has not started yet also have no run.

That record therefore has to be right, and until 2026-09-16 it could not be.
It carried the project's mode from `data/projects.md`, which answers how that project's work NORMALLY reaches main, and a task whose instructions send it elsewhere had nowhere to say so.
`nm-upstream-port-review-conversation-g3` was such a task: its project ships `direct-PR`, and its brief told it to raise the PR through the pipeline pointed at an upstream repository.
It drove eight pipeline runs, and the view drew `intent`, `rebase`, `review`, `test`, `docs` and `lint` as `skipped` the whole time - a deliberate skip is what that word means, and this task had none.
The renderer was reading a record that was wrong; the fix was to stop the record being wrong.
`bin/fm-spawn.sh --mode <no-mistakes|direct-PR|local-only>` records that task's own delivery mode at dispatch, and from there it governs the brief's definition of done, the testing-skip matrix, the merge gates, and this view exactly as a registry mode does.

`push+PR` is NOT drawn as skipped under this mode, for the same reason it is not under a local skip: the push and the PR did happen, by hand, and the CI cell one step to its right is showing that PR's real checks.
It reads `by hand` instead.
`pre-merge` is never skipped under any mode or flag, because `bin/fm-pr-merge.sh` runs the base's own assertions regardless.

The header carries a blue `skipped` legend exactly when a skipped cell is on screen, and never otherwise.

### A record reality refutes loses

That fixes every dispatch from here on and nothing already written, so the renderer has one rule for the contradiction itself.
`direct-PR` and `local_skip` both make the same claim about the world - no validation pipeline runs for this task - so a pipeline run the collector actually READ for this branch is not a detail beside that claim, it is the claim being false.
The row then draws the stages the run reports, and the title stops naming `direct-PR` as what removed them, because none of them are missing.
`push+PR` loses its `by hand` for the same reason: a run that pushed and opened the PR did not do it by hand.

This is the opposite of inferring the mode from an ABSENT run, which the paragraph above rightly refuses.
Absence is also what a wedged worker and a pipeline that has not started yet look like, so it says nothing; a run that was read, with steps on it, says something, and nothing else has to be guessed.
A read that FAILED is excluded on the same test: it observed nothing, so it refutes nothing, and that row is drawn unknown as before.

### The keyboard path is tested through a real terminal

Every other assertion about this renderer calls `render()` directly, which is the right boundary for what it draws and no boundary at all for what happens when a key is pressed.
The keyboard only exists in watch mode: it opens `/dev/tty`, puts it in raw mode, and runs a command with the selected agent in its environment, none of which is reachable without a controlling terminal.
So `tests/fm-crowsnest-tui-pty.test.sh` drives the viewer on a pseudo-terminal from python3's own `pty`, sends the arrow keys that move the stage cursor and then enter, and asserts which command ran and what it was told about the row.
`node-pty` is deliberately not introduced: a dependency for one test file is a worse trade than twenty lines of stdlib.

The child's stdin is reopened onto the snapshot FILE after the fork, which is the two-channel design above holding: the document arrives on stdin and the keys come from `/dev/tty`, which the fork has already made the slave side of that pty.

One hazard is worth naming because it cost a silent hang.
`bin/fm-crowsnest-tui.mjs` decides it was invoked directly by comparing `import.meta.url` with `process.argv[1]`, and under `node -e '<script>' <path>` the path IS `argv[1]`, so a test that imports the module to read a constant out of it runs its `main()` - which waits on stdin for a snapshot.
With stdin an open pipe rather than a terminal or a closed descriptor, that wait never ends and the whole suite hangs on its first line with no output at all.
Every such probe therefore reads from `/dev/null`.

## Cost

Measured 2026-08-08 on this host, no-mistakes v1.37.0.

| Read | Cost | Cadence |
|---|---|---|
| `no-mistakes axi status --run <id>` | 91ms | local, fast cadence |
| run-index query against `state.sqlite` | under 10ms | local, fast cadence |
| `gh pr view --json statusCheckRollup` | 500 to 630ms | network, slow cadence |
| `bin/fm-fleet-snapshot.sh --json`, one-task home | 664ms | slow cadence |
| `bin/fm-crew-state.sh <id>`, once per pipeline-less worker | local, bounded by `FM_CROWSNEST_SNAPSHOT_STATE_TIMEOUT` | local, fast cadence |

The state read is paid only by workers that have no pipeline, and a pipeline agent pays none of it: a ship task's row is already the run it is on, so a second reconciliation would buy nothing.

The local reads are roughly two orders of magnitude cheaper than the 10s worst-case timeout they are bounded by, so the two-cadence split exists to spare GitHub rather than to spare the daemon.

The cost of the full `bin/fm-fleet-snapshot.sh --json` at real fleet size is not recorded here; the 664ms above is a one-task fixture home and is not a fleet-scale figure.

The two cadences above were not built until 2026-12-29: before that every refresh, timed or keyed, paid for every GitHub read.
"GitHub is read beside the view, not inside a refresh" is how they are split now, and the entry after the next one is why it had to be.

### What a refresh key cost, and where it went, 2026-12-02

Measured on the captain's home: 28 task records, 9 live workers, six GitHub reads a refresh, load average 11 to 22 on 16 cores.
The viewer was driven in a real terminal with `script`, with keys sent at known times and each collector run's start and end logged by a wrapper around the shipped `--refresh-cmd`.

| Key pressed | Before | After |
|---|---|---|
| while no refresh was running | 7.6 and 7.8 s to fresh data | 1.9 to 2.2 s |
| while a timed refresh was running | 29.3 s: that run landed with data from before the key, then a whole second run | 2.0 s: that run is stopped and a fresh one starts |

With `--refresh-ms 10000` the old collector was running about 85% of the time, so a key nearly always landed during a run.
Parsing the document and drawing the frame cost 0.3 ms and 2 ms, so the whole delay was the collector.

Where one collector run went before, from `bash -x` traces timed with `EPOCHREALTIME`, totalling 7.5 to 8.1 s traced and 8 to 15 s untraced:

| Part | Cost | Change |
|---|---|---|
| `bin/fm-fleet-snapshot.sh --flow-tasks-json`, every record | 1.6 to 1.9 s | 0.55 s: `fm_meta_var` reads a field with builtins in the caller's shell, where `grep \| tail \| cut` in a `$(...)` was a subshell and three launches, about 300 times a refresh |
| `gh pr view`, three workers with a recorded PR | 1.7 to 2.3 s | overlapped |
| `gh pr list --head`, three workers with no PR yet | 1.5 to 1.9 s | overlapped |
| about 400 small launches gluing rows together, 197 of them `jq` | 1.9 s | overlapped |
| `no-mistakes axi status`, two workers with a run | 0.4 to 0.5 s | overlapped |

Rows now collect concurrently, at most eight at once, each into its own numbered file joined in fleet order, which took the whole collector from 7.9 to 8.7 s to 2.2 to 2.7 s on the same home at load 22, with the same document apart from the run ages that move between any two reads.
What remains of the record read is one `tmux` resolution and one `jq` per record, about 0.4 s at 28 records, most of them dead workers' records.

### Why it came back, 2026-12-29

The captain reported the view refreshing unacceptably slowly for the third time.
Measured on the captain's home at `f65e283aa`: 25 task records, 10 live workers, load average 16 to 30 on 16 cores.
The viewer was run exactly as `bin/fm-crowsnest.sh` runs it, in a private tmux server so its screen could be read every 0.2 s with `capture-pane`, with keys sent by `send-keys`.

| From | To | Before | After |
|---|---|---|---|
| `bin/fm-crowsnest.sh` started | first frame | 25.5 s | 2.0 to 2.1 s |
| `r` | the new frame | 28.9 s and 27.9 s | 1.4 to 1.7 s at load 16 to 20 |
| `r`, with every GitHub read taking 10 s (`tests/fm-crowsnest-github.test.sh`) | the new local frame | the whole wait | 0.014 s |
| GitHub's saved answer changes | that change on screen | not separable | 1.3 to 2.9 s |

A frame that landed before this said `updated 28s ago` the moment it appeared, because its age runs from the collector's start.
Re-measured the same way after #173, whose `frameSizes` draws every box twice: 7 workers at load 13, first frame 1.3 s, `r` to the new frame 1.4 and 1.7 s, the collector 1.1 to 1.7 s, and one frame 4.7 ms to draw at 200 or 300 columns.

One refresh, with `gh` and `no-mistakes` timed by wrappers on `PATH`:

| Read | Count | Each | Ran |
|---|---|---|---|
| `gh pr list --head fm/<id>`, a live task with no recorded PR | 6 | 10.8 to 11.2 s | eight rows at once |
| `gh pr view`, a recorded PR | 4 | 10.8 to 12.0 s | two of them in a second wave, after the first eight rows |
| `no-mistakes axi status --run` | 2 | 0.66 to 0.70 s | once per row with a run, beside the GitHub reads |
| `no-mistakes --version` | 1 | 0.08 s | once |
| everything local, `--no-ci` | | 1.9 to 2.4 s | |

Each row asks GitHub once per recorded PR and once per task with no PR, and a second time, one after the other, when that branch lookup or a reported PR finds one to verify.
Rows run eight at a time, so a refresh cost one GitHub read for up to eight workers and two from nine to sixteen: 10 workers paid two waves, 11 s and 12 s, which is the 24.4 s firstmate measured.

Every GitHub read waited 10 to 15 s for the machine's name lookup, not for GitHub.
`getent ahostsv4 api.github.com` answered in 0.015 s and `getent ahostsv6 api.github.com` in 10.02 s; `curl -4` reached `https://api.github.com/zen` in 0.18 s while the default lookup spent 15.0 s in name resolution; `gh api rate_limit` took 10.6 s wall for 0.17 s of processor time, and `GH_DEBUG=api` put the whole 10.5 s inside one request.
GitHub publishes no IPv6 address for that name, and the resolver at `10.255.255.254` never answers the IPv6 question, so every lookup waits out its timeout; `GODEBUG=netdns=go` and `=cgo` both still took 10.7 s.
On 2026-12-02 the same reads took 0.5 to 0.6 s, so this started after that and is a property of the machine.
The captain repaired the machine's name lookup later on 2026-12-29, so the 10 to 15 s wait is gone.
Nothing below depends on that repair: the view never waits for a GitHub read however long it takes, which `tests/fm-crowsnest-github.test.sh` proves with every read taking 10 s, and the reader connects over IPv4 only so that a lookup failing the same way again cannot slow its rounds either.

What each other explanation was ruled out by:

- Machine load: the local half took 1.9 to 2.4 s at the same load, and the GitHub reads spent 0.17 s of processor time each in 10.6 s.
- GitHub slowness or rate limits: the same request over IPv4 answered in 0.18 s, and `rate_limit` showed 4,891 of 5,000 GraphQL points left and the core allowance untouched.
- A read that times out: all ten exited 0 inside their 20 s bound; none was cut.
- Collector runs piling up: real, and a second fault. GNU `timeout` moves itself and its child into a process group of their own, so the viewer stopping a superseded collector by its group left every `timeout 20 gh` it had started running; `ps` showed them under their own pgids beside the collector's while the captain's view was open. Each `r` during a run left up to ten more GitHub reads going for up to 20 s.
- Reads added since #156: none. `git log -S'gh pr list'` puts the branch lookup in #147 on 1 December, before #156, which already measured six reads at nine workers.
- Repeated `no-mistakes axi status` calls: two, one per row with a run, in parallel, 0.7 s each.

The initiating trigger is the name lookup making every GitHub read cost 10 to 15 s.
The condition that turned it into a frozen screen is the design both earlier fixes kept: every refresh read GitHub inside the collector, and nothing reached the screen until the slowest read of the last wave had answered.
#139 removed local reads and #156 overlapped the rows and stopped the key from waiting for a stale run; both made the local half cheap and hid GitHub's half behind it while each read cost half a second, and neither took GitHub off the path from the key to the screen, so the first slow GitHub brought the whole delay back, and every worker past eight added another wave.

## GitHub is read beside the view, not inside a refresh

The collector draws GitHub from `bin/fm-pr-facts.sh`'s saved answer, `state/.pr-facts.json`, and runs no `gh` at all, so the local half of a frame is on screen as soon as it is read, whatever GitHub is doing.
While the view is open it reads that shared answer every 3 s through the same reader, in its own process, so nothing outlives the view.
A round whose answer differs from the one on screen queues one more local refresh, which re-derives every row from it; a round that changes nothing costs no refresh.
`r` and `R` start a local refresh at once and a GitHub round that also re-asks merged and closed PRs.

The reader is one batched GraphQL request for every PR recorded in the home and every branch lookup the view registers, one alias each, so the cost of a round does not grow with the fleet.
`bin/fm-pr-facts.sh` owns the contract its other callers use, and `bin/fm-pr-facts.mjs` owns the format, the lock, the rate rule and the IPv4-only connection.
Two open views share each round: an answer counts as fresh for the view while the round behind it started under 3 s ago, whoever asked, and `tests/fm-crowsnest-github.test.sh` holds two views to four requests in 10 s.

Nothing GitHub said is ever blanked or shown as fresher than it is.
A PR the answer does not hold yet is drawn as not read; a PR GitHub could not answer keeps its last answer, and its row says `GitHub answer Ns old` with the reason once that is more than 10 s older than the newest round.
The header says `GitHub Ns old` once the newest round is older than 10 s, `GitHub not read yet` before the first, and the rate rule's own words when it is spacing rounds out.

Measured 2026-12-29 on the captain's machine, load average 17 to 26:

| Workers or PRs | The collector's rows | One GitHub round, its own process | Points a round |
|---|---|---|---|
| 5 | 0.75 to 1.08 s | 1.2 to 1.5 s | 1 |
| 10 | 0.91 to 1.10 s | 1.5 to 2.2 s | 1 |
| 20 | 1.71 to 1.87 s | 1.7 to 2.5 s | 1 |

The rows were timed from a recorded fleet listing; producing that listing took another 0.55 to 0.74 s, and the whole local refresh on the captain's real home of 10 workers took 1.20 to 1.22 s.
The 20-worker home is the 10 live workers listed twice, since the captain's home had 10, so at 20 workers a local refresh is about 2.3 to 2.6 s, over the 2 s target.
The GitHub figure is a fresh process with a cold connection; the view keeps its connection open, and a round there took 1.2 s.
GitHub's answer reaches the screen 1.3 to 2.9 s after it is saved, so with a round every 3 s the screen runs 2.5 to 7 s behind GitHub at 10 workers.
A local refresh was about 830 process launches, 340 of them `jq`, twelve of them per row only to read the row's own task fields; those twelve and five more per PR are one `jq` each now, which took the 20-worker rows from 2.0 to 2.2 s to 1.7 to 1.9 s.
About 25 `jq` a row remain, and fewer of them is what would bring 20 workers under 2 s.

At one round every 3 s a view spends 1,200 points an hour, a quarter of the account's 5,000, however many views are open.
The in-process reader cost 133 ms of processor time over 17 rounds, about 9 s an hour; one `gh api graphql` a round would cost 0.16 s each, about 190 s an hour, and on this machine another 10 to 15 s of waiting per round.

## Verification evidence

Facts in this document were established by running the commands shown, on 2026-08-08, against no-mistakes v1.37.0 (78e4dcb) with the daemon running.
CI check names on this repository are not unique: `CI testing waiver` appears under both the `CI` and `Require no-mistakes` workflows on PR 25, so checks are keyed on workflow plus name.
The no-mistakes version-update banner is written to stderr, so stdout parsing does not need to strip it.

The five rendering and input defects fixed on 2026-08-09 were each reproduced in a real terminal before being changed, and the fixed behaviour reproduced the same way afterwards, driving the actual viewer rather than asserting a helper.
The harness was a sandbox tmux session of live worker windows plus deliberately stale `state/<id>.meta` records, with the viewer run in a second session so its pane could be captured with `tmux capture-pane` and driven with `tmux send-keys`.
Two facts came out of that run rather than out of reading the code, and both are recorded where they bite: tmux refuses a client whose terminal descriptor was opened through `/dev/tty`, and `switch-client` without an explicit client moves whichever client is attached to the invoking pane's session.

### The two-row timer, 2026-09-06

Verified against this host's live fleet with `bin/fm-crowsnest-snapshot.sh --json --no-ci` collected twice, each document rendered at 150 columns through the shipped viewer and the changed one in turn.

The running case, on task `eln-ui-validation-v8` whose `review` step was `fixing`:

| | first collection | second collection, 104 seconds later |
|---|---|---|
| shipped | `running`, nothing under it | `running`, nothing under it |
| changed | `running` / `41m54s` | `running` / `43m38s` |

The wire carried `active_for` `41m54s` then `43m38s`, parsed to `active_ms` 2514000 then 2618000, so the elapsed advances by re-collection rather than by a clock in the viewer.

The parked case, on the same run's `review` step at the earlier moment `no-mistakes axi status --run 01M1V6CNSV6A7HNBCSN2FWAEMB` recorded it - `review,fix_review,6,1085436`:

| | cell |
|---|---|
| shipped | `6 find`, nothing under it |
| changed | `6 find` / `18m05s` |

### The three honesty defects, 2026-08-09

**The permanent red.**
Measured on PR 51 of this repository, feeding one fleet document to the shipped collector and to the changed one in turn, and rendering each through its own viewer at 150 columns.
`gh pr checks 51` reported 10 pass and 1 fail:

| | cell | class counts |
|---|---|---|
| shipped | `10/11 FAIL` | total 11, passed 10, failed 1 |
| changed | `10/11 your word` | total 11, passed 10, failed 0, excused 1, skipped 0, pending 0 |

The single red check was `PR must be raised via no-mistakes`, and the authority the excusal recorded was `firstmate is registered as a direct-PR project, whose PRs are raised without the pipeline by design`.
The other direction was measured too: the same rollup with that job renamed leaves `failed 1, excused 0`, and the same red check on a `no-mistakes` project with no signed skip stays `failed 1, excused 0`.

**The drill-in.**
Removed on 2026-09-08 with the single-task viewer it opened; the evidence recorded here described `d` handing the terminal to `bin/fm-nm-flow.sh --watch` and returning on ctrl-c.

**The skip rendering.**
Verified in the same kind of session against a home whose `state/<id>.meta` was written by a real `bin/fm-spawn.sh --all-testing-skip` dispatch rather than by hand; only the recorded endpoint was rewritten afterwards, so the flag lines the view reads are the bytes that spawn wrote.
The flagged task drew `skipped` under `intent`, `rebase`, `review`, `test`, `docs` and `lint`, `by hand` under `push+PR`, nothing under `pre-merge`, and the row read `captain-authorised skip: local pipeline, CI test jobs`.
An unflagged task in the same frame was unchanged.
