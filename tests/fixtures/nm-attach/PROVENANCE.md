# Where each `no-mistakes axi status` fixture in this directory came from

`bin/fm-nm-attach.sh`'s follower classifies a returned hold by re-reading `no-mistakes axi status`, so every fixture its tests read has to be the real tool's bytes.
This file records, per fixture, exactly which bytes are a capture and which are composed, because two of the five shapes cannot be captured on this machine.

Environment: `no-mistakes version v1.70.1 (9c380d4) 2026-09-07T20:47:40Z`, checked 2026-09-15.

Source read for every composed line: the clone at `projects/no-mistakes`, **at revision `v1.70.1`**, which `git rev-parse` resolves to `9c380d4` - the exact commit the installed binary reports.
That is stated because the clone's own checkout is at `ce2d749` (`v1.75.3-1-gce2d749`), five minor versions AHEAD of the installed tool, so reading its working tree would describe a renderer this machine does not run.
Every citation below was re-read with `git show v1.70.1:<path>` for that reason, and the field order, key names, and test assertions quoted are the installed version's own.

## Captured verbatim from the installed tool

| Fixture | Command | Notes |
| --- | --- | --- |
| `axi-status-no-run.toon` | `no-mistakes axi status` in a worktree on a branch with no run | stdout only; the "a new version is available" banner is stderr and is not part of the record |
| `axi-status-other-branch.toon` | `no-mistakes axi status --run 01KZH6AZ75WXZG5JKQEMFBK6EJ` from a worktree on another branch | the `other_branch_run:` key plus a leading `current_branch:`, which is the shape the follower must refuse to read as its own run |

Two further real captures are reused rather than copied, so there is one owner per set of bytes:

| Fixture | Shape it provides |
| --- | --- |
| `../nm-stall/axi-status-ci-advanced.toon` | an on-branch `run:` that reached `outcome: passed` |
| `../nm-stall/axi-status-ci-wedged.toon` | an on-branch `run:` still `status: running` with a live `ci` step |

Both were captured from a real incident; `tests/fm-nm-stall.test.sh`'s header owns their provenance.

## Composed, and why capture was impossible

`axi-status-parked.toon` and `axi-status-failed.toon` are the run block of the real `../nm-stall/axi-status-ci-advanced.toon` capture with only the terminal fields changed.

A parked run could not be captured: gate states are not durable.
Checked 2026-09-15 against `~/.no-mistakes/state.sqlite` opened `mode=ro`, `select distinct status from step_results` returns `completed`, `failed`, `pending`, `skipped`, `running`, `fixing` - and no `awaiting_approval` or `fix_review` row across all 73 recorded runs, so there is no historical parked record to render either.

Every composed line is instead a byte-exact string the tool's own test suite asserts it emits, which is a stronger source than a hand-written approximation:

| Composed line | Asserted by |
| --- | --- |
| `    review,awaiting_approval,0,183573` (steps-table row form) | `v1.70.1:internal/cli/axi_test.go` `TestWriteRunObjectShape` (line 105), which pins `    steps[2]{step,status,findings,duration_ms}:` and `    test,awaiting_approval,0,0` |
| `gate:`, `  step: review`, `  status: awaiting_approval`, `  summary: 1 blocking issue`, `  findings[1]{id,severity,file,action,description}:` and its row | `v1.70.1:internal/cli/axi_test.go` `TestWriteGateShape` (line 348), which pins each of those strings including the finding row's quoting |
| the `note:` text on a review gate | `v1.70.1:internal/cli/axi_render.go` `gateFieldsWithHelp` (line 538) emits it verbatim when the gate step is `review` |
| the gate block's field ORDER, and that a gated run emits no `outcome:` | the same function builds step, status, summary, risk, note, findings in that order; `v1.70.1:internal/cli/axi_query.go` line 107 emits `outcome:`/`error:` only in the `else if terminalStatus(...)` arm, never alongside a gate |
| `outcome: failed` followed by `error: "..."` | the same arm, lines 108-111, which appends `error` immediately after `outcome` and only when the run carries one |
| the `run:` vs `other_branch_run:` key choice, and that only the foreign case carries a leading `current_branch:` | `v1.70.1:internal/cli/axi_query.go` lines 84-88 |

Neither composed fixture carries a `help[...]:` block.
The follower never reads one, and copying the tool's help text here would add bytes nothing asserts and that change with every release.

## CI monitoring after checks passed

[F] The 2026-11-24 ELN attach log `nm-attach-1795551164.log` from no-mistakes v1.85.2-11-ged1a908 records `outcome: checks-passed` on line 42 and `attach returned rc=0` on line 47.
[F] `axi-drive-checks-passed.toon` preserves lines 17-36 and 40-42 of that response.
[F] `axi-status-ci-monitoring.toon` independently preserves lines 51-70 and 74-75 from the subsequent status read, including `status: running` and `ci,running,0,0`.
[F] The invocation was `axi respond --step document --action approve --wait 3h` and both drive verbs call `renderDriveResult` (ed1a908, internal/cli/axi_drive.go), so the tests replay the captured drive result through each verb.

## Reviewer questions among a review gate's findings

`axi-status-parked-questions.toon` is `axi-status-parked.toon` with its gate's findings table replaced, for `bin/fm-nm-attach.sh --await`'s routing tests.
It is composed because a gate carrying reviewer questions has never been recorded on this machine: `review_questions` in `~/.no-mistakes/state.sqlite` has no row newer than 2026-10-01, and every run since then has had `review.conversation` off.

| Composed part | Source |
| --- | --- |
| the header `  findings[N]{id,severity,file,action,description}:` under `gate:`, with rows indented four spaces | [F] a real v1.85.2-11-ged1a908 review gate, line 60 of an ELN attach capture from 2026-11-26; its content is private and is not copied here |
| a live question's row id `question-<id>`, severity `warning`, action `ask-user` | [F] `ed1a908:internal/pipeline/steps/review_questions.go` line 416 (`return "question-" + questionID`), lines 501 and 505 |
| the row `review-questions-omitted`, severity `warning`, action `ask-user` | [F] the same file, line 525 |
| that these questions appear among the gate's findings at all | [F] `no-mistakes axi answer --help` on v1.85.2-11-ged1a908: "Questions appear in `no-mistakes axi status` as the review gate's `question-<id>` findings" |

The description column and the `review-1`/`review-2`/`review-3` rows are placeholders.
The routing under test reads only the id, severity and action columns.

`axi-status-parked-intent-records.toon` is `axi-status-parked-questions.toon` with the gate moved to the intent step and its findings table replaced by the intent step's decision-record findings, for `bin/fm-nm-attach.sh --await`'s routing of them.
It is composed because no real intent-step gate has been captured yet; the installed no-mistakes v1.85.2-17-g77b9e26 carries the step.

| Composed part | Source |
| --- | --- |
| the findings table header and row shape | [F] `axi-status-parked-questions.toon` above |
| the row ids `decision-record-<n>` | [F] `kirangathani/no-mistakes@77b9e26:internal/pipeline/steps/intent_reconcile.go` line 257 (`fmt.Sprintf("decision-record-%d", i+1)`) |
| a repository record's row: severity `warning`, action `auto-fix`, the record as `file` | [F] the same file, line 263 |
| the dispatcher-brief row: severity `info`, action `no-op`, no file | [F] the same file, line 261 |

[F] The `auto-fix` action does not mean the pipeline fixes the record: `no-mistakes axi respond --help` on v1.85.2-17-g77b9e26 lists only `approve | retry | skip`, and `axi run --help` says "No Mistakes has no fixer", so `bin/fm-nm-attach.sh` routes the row to the worker's own commit.

## A launch refused while the pipeline holds unpublished commits

[F] `axi-drive-refused-pipeline-owned.toon` is the stdout of a real `axi run --intent <pinned> --wait 3h` that exited 1 on no-mistakes v1.85.2-11-ged1a908 on 2026-12-01, with its trailing `help[2]:` block dropped.
[F] `axi-status-parked-branch-sync.toon` is `axi-status-parked.toon` with a `head_sha:` line and that same `branch_sync:` block inserted before `gate:`, which is where the real status read after that refusal printed it.
Every identifier is replaced: the branch is this suite's fixture task, the run id is `axi-status-parked.toon`'s, the remote URL is a placeholder, and the heads are the `@LOCAL@`, `@SUBMITTED@`, `@CURRENT@` and `@CURRENT8@` tokens that `tests/fm-nm-attach.test.sh`'s `refusal_case` fills from each case's own throwaway repository.
The captured project's content and findings are private and are not copied here.

## A run stopped on main's old tests alone

`axi-status-old-main-tests-only.toon` is `axi-status-failed.toon` with its test step failed and its terminal fields replaced, for `bin/fm-nm-attach.sh`'s handling of the `OLD_MAIN_TESTS_ONLY` outcome.
It is composed because no run on this machine has stopped that way: the outcome arrived with no-mistakes v1.85.2-25-g33677d6d (PR 23), installed 2026-12-29.

| Composed part | Source |
| --- | --- |
| `outcome: OLD_MAIN_TESTS_ONLY` on a failed run, and the `old_main_tests` and `help` fields after `error:` | [F] `33677d6d:internal/cli/axi_drive.go` `outcomeForRun` and `33677d6d:internal/cli/axi_query.go` line 115, which appends `oldMainTestsFields` after `outcome` and `error` |
| the `old_main_tests` columns `file,name,status,main_blob` | [F] `33677d6d:internal/cli/axi_main_tests.go` `oldMainTestRow` |
| the five `help` strings | [F] `33677d6d:internal/maintests/maintests.go` `Protocol()`, copied verbatim |
| the inline quoted form of a `help[N]:` array | [F] a real `axi run` capture from v1.85.2-11-ged1a908, line 25 of an ELN drive capture from 2026-11-26 |
| the test row's file and name | [F] the override example in `33677d6d:docs/src/content/docs/concepts/main-tests.md` |

The handling under test copies the `old_main_tests` and `help` blocks verbatim, so it does not depend on the quoting inside them.

## A merge conflict with main, and the Merge step's merge commit

[F] Every fixture in this section is real stdout, captured 2026-12-29 from no-mistakes built from `kirangathani/no-mistakes@6ac4e884` (PR 26), which was not yet installed.
[F] It ran in that revision's own e2e harness (`internal/e2e`, build tag `e2e`), which gives every case its own temporary `NM_HOME`, daemon, bare upstream and the repository's fake agent, so the shared daemon was never contacted.
[F] Each command was `no-mistakes axi run --intent capture --wait 90s` or `no-mistakes axi status`, run in a worktree on branch `fm/captask`; only stdout was kept.
[F] Two substitutions were made and nothing else: the branch `fm/captask` became this suite's `fm/eln-drop-variables-w7`, and the harness's random upstream path became `/tmp/nm-e2e-UPSTREAM/upstream.git`.

| Fixture | Case |
| --- | --- |
| `axi-drive-base-merge-conflict.toon` | the drive (exit 1) of a branch and a moved `main` that both changed the same line of `shared.txt` |
| `axi-status-base-merge-conflict.toon` | the status read after it: `outcome: BASE_MERGE_CONFLICT`, `base_merge_conflicts`, `help[4]` |
| `axi-status-base-merge-conflict-again.toon` | the status after the worker merged and resolved that conflict, the next run passed, `main` changed the same line again and a new commit was run: a second conflict on a new run |
| `axi-drive-merge-commit-not-taken.toon` | the drive (exit 0) of a run whose Merge step merged a moved `main` cleanly and parked at a review gate, with the worktree made dirty while the review ran: `merge_commit: status: not_taken` with its `reason` and `next` |
| `axi-status-merge-commit-gate.toon` | the status read after it; it carries no `merge_commit` field |
| `axi-drive-merge-commit-taken.toon` | the same case with a clean worktree: `merge_commit: status: taken`, the worktree's head now that merge commit |
| `axi-status-merge-commit-taken-gate.toon` | the status read after it |

## The PR text

[F] Every fixture in this section is real stdout, captured 2026-12-29 the same way as the section above, from no-mistakes built from `kirangathani/no-mistakes` PR 27 at `242e511f`, which was not yet merged or installed.
[F] The case is that revision's Gitea e2e journey (`internal/e2e/gitea_provider_test.go`'s setup: a git URL rewrite and the fake `tea`), so the PR step really runs; the global config adds `pr_text_author: coding-agent` and `gate_reconcile_interval: "3s"`, and the fake agent's Document turn is delayed 3 s so the request is seen while Document runs.
[F] The same two substitutions as above were made and nothing else; `gitea.example.com` is the harness's own placeholder host.
[O] PR 27 is still adding `axi run --pr-text-author`, which `bin/fm-nm-attach.sh` passes; these captures were taken with the global setting instead, and the request shapes are expected to be unchanged by that flag. Re-capture once PR 27 merges.

| Fixture | Case |
| --- | --- |
| `axi-drive-pr-text-request.toon` | the drive (exit 0) returning as Document starts: `status: running`, `document,running`, `pr_text_request` and `help[3]` |
| `axi-status-pr-text-request.toon` | the status read right after it, carrying the same request |
| `axi-status-pr-text-wait.toon` | the status 8 s later with no text sent: the PR step parked on a gate whose one finding is `pr-text` |
| `axi-drive-pr-text-wait.toon` | a drive at that point: the same gate, with `pr_text_request` |
| `axi-pr-text-refused.toon` | `axi pr-text` (exit 1) with a body lacking `## What Changed` |
| `axi-pr-text-accepted.toon` | `axi pr-text` (exit 0) with a valid title and body |
| `axi-status-pr-text-passed.toon` | the status 15 s after acceptance: the run passed with its PR |
| `axi-drive-pr-text-passed.toon` | a drive after that; it started a new run on the same head, so it is kept as evidence only |
