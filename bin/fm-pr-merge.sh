#!/usr/bin/env bash
# Merge a task's PR after recording pr= and any available pr_head= through
# bin/fm-pr-check.sh, so teardown can verify landed work after squash merges.
# The full canonical GitHub PR URL is parsed by bin/fm-pr-lib.sh and the derived
# owner/repository and PR number are passed to gh-axi as separate arguments.
#
# Merge method defaults to --squash when the caller passes none of --squash,
# --merge, --rebase, or --method after the optional -- separator. Extra args
# must not include --repo or -R because the repository comes only from the URL.
#
# AI-attribution gate: before any other gate, the PR's commit messages and its
# description are scanned for AI attribution, and a finding is a hard refusal
# with no override flag. bin/fm-attribution-lib.sh owns the patterns and
# docs/attribution-gate.md owns the contract, including what the gate cannot
# reach. It runs first because it is one cheap read and the test-keep gate below
# is the expensive one. Like that gate this is firstmate-side, so it protects
# every repo this fleet ships to.
#
# Merge-resolution gate: after the attribution gate and before the expensive
# test-keep gate, every merge commit this PR would land is replayed from its own
# two parents and their merge base, and a resolution that DELETED content one
# side introduced is a hard refusal. bin/fm-merge-additive-lib.sh owns the
# verdict and docs/merge-resolution-gate.md owns the contract, including the
# measured evidence and what the check cannot catch.
# It has no approval record and no override flag, and does not need either: a
# deliberate deletion is still allowed, it just may not hide inside a conflict
# resolution. Keep both sides in the merge, then delete the content in its own
# commit - this gate reads only merge commits, so that lands, and the deletion
# shows up in the PR diff as a decision somebody can review.
# This does NOT overlap the test-keep gate below. That one catches a resolution
# that ate the base's asserted BEHAVIOR by running the base's own tests; this one
# catches deleted CONTENT no test asserts, which is what a suite is blind to.
#
# Up-to-date gate: after the PR and head are resolved and before the expensive
# test-keep and checks-green gates, the PR's head must already CONTAIN the
# current tip of the branch the PR targets. The base branch is read through
# bin/fm-pr-lib.sh's fm_pr_base_branch_read - the one owner of that question, so
# this gate, the test-keep gate, and the merge-gate preview never resolve
# different bases - fetched fresh from origin, and the verdict is
# `git merge-base --is-ancestor <base> <head>`. It is a hard refusal with no
# override flag, and yolo is not one.
# WHY: a branch whose CI passed against a base that has since moved carries no
# verdict about what would actually land. Firstmate already steers a worker to
# merge the moved base forward and re-verify when a merge lands under it
# (AGENTS.md section 8); that steer is advisory, and this makes it mechanical at
# the one place every task PR merge goes through (captain decision 2026-09-07).
# The remedy the refusal names is that same steer: merge the base into the
# branch, NEVER rebase, push, let CI re-run, then re-run this command.
# GitHub's own mergeable_state is NOT a substitute and is deliberately unused:
# it is frequently `unknown` and it lags the branch, so it can report either
# answer wrongly. The head is GitHub's recorded pr_head when this local copy has
# that object and the local branch tip otherwise, which is the same resolution
# the attribution gate above makes, reused rather than re-derived.
# A PR living in a repository other than this local copy's origin is already
# refused by fm_pr_base_branch_read itself, so this gate does not repeat it, and
# a local copy that does not resolve is noted rather than refused because the
# test-keep gate below refuses that condition outright.
#
# Open-review-question gate: before the expensive gates, every question the
# run's reviewer asked must be answered. bin/fm-nm-questions.sh owns the
# predicate and reads the run's own review conversation; a still-open question
# is a hard refusal with no override flag, and yolo is not one, because a human
# can approve the review gate over an open question and this is what stops that
# landing unanswered.
#
# Test-keep gate: after recording and before merging, bin/fm-assert-tests-kept.sh
# must confirm every test assertion present on the authoritative base is still
# present (check 1, by name) and still passing against the branch's code
# (check 2, by running the base's own test files). A missing or failing
# assertion is a hard refusal with no override flag, and a check that cannot
# run at all also refuses, because a merge that cannot be verified must not
# proceed silently. An assertion check 2 could not execute at all is a third
# finding class whose blocking is per-project (see "Unexecuted findings" below).
# An assertion the base test file NAMED DIFFERENTLY on check 2's two runs is a
# fourth class, `unstable:`, and it refuses unconditionally for every project:
# it means the base's own test builds its assertion name from a runtime value,
# so the gate cannot tell a vanished assertion from a moving name, and it has
# never been able to verify that assertion at all. The fix is in the base's test
# (a constant assertion name), and bin/fm-assert-tests-kept.sh's header owns why.
# This gate is firstmate-side, so it protects every repo including ones with no
# PR CI. A signed CI skip is the one thing that skips it; see "A signed CI skip
# skips the test-keep gate" below.
#
# Check 2's cost control, and why this script is what makes it honest: running
# every base test file twice is the dominant cost of landing a PR (~20-35
# minutes on firstmate itself). bin/fm-assert-tests-kept.sh can skip a base test
# file the branch's copy matches BYTE FOR BYTE, because the branch's own suite
# runs that identical file against that same branch code - but only when a
# caller passes --assume-branch-suite-green to assert that suite is verified
# green. That assertion is THIS script's to make, and it rests on the
# checks-green gate below refusing to merge a PR whose checks are failing,
# pending or unreadable: within one run of this command, a skip taken under the
# flag can never carry a merge whose suite was not verified green. The gate's
# order in the file does not weaken that - both must pass before the merge, and
# a conjunction does not care which is evaluated first.
# The flag is therefore WITHHELD in exactly the two cases where the checks-green
# gate cannot supply the premise, and check 2 then runs in full as it always has:
#   - the task carries an UNSIGNED ci_skip=on: the flag says the PR's CI test
#     jobs may not have run, so there is no green branch suite to lean on, and
#     without the signature it is not the captain's authority to skip the gate
#     either. A SIGNED ci_skip skips the whole gate instead (see "A signed CI
#     skip skips the test-keep gate" below), so it never reaches this choice.
#   - $FM_HOME/data/no-pr-ci/<project> is present: the project intentionally
#     runs no PR CI, so a zero-check rollup passes the checks-green gate without
#     any suite having run.
# Those two are exactly the two conditions the zero-checks rule below can proceed
# on, so the premise survives that rule having them: whenever the flag IS passed,
# neither holds, and an empty rollup therefore still refuses the merge outright.
# Every identifier the check does skip is reported by it as `assumed-covered:`
# and echoed here as a note, so a merge log never shows a green over assertions
# nothing re-ran. The class does not block: it is accounted for, not a finding.
#
# A refusal has two causes the coder cannot reliably tell apart. Rebase damage:
# the conflict resolution ate the base's behavior; redoing the resolution makes
# the base's assertion pass again and the gate clears itself. Deliberate
# supersession: the branch intentionally changes behavior the base asserted;
# that is a product decision, so it is escalated needs-decision to the captain
# and never decided by the coder or by firstmate.
#
# The supersession record is the ONE deliberate exception to "no suppression":
# without it a legitimate behavior change could never merge, because the base's
# old assertion would keep failing no matter what the coder does.
#   - Location: $FM_HOME/data/supersessions/<project>.md, where <project> is
#     the basename of the task meta's project= path. It lives in firstmate's
#     gitignored data/, never inside the project (firstmate must never write
#     under projects/), so it is private to this fleet by construction.
#   - Absent means empty means no approvals. It is created lazily by the
#     captain's approval, never auto-generated - not at project registration,
#     not at session start, not by this script.
#   - Entry format, one entry per line. This header is the ONE owner of the
#     entry grammar; every other mention of it elsewhere is a cross-reference.
#       - id: <file>::<name> | project: <project> | date: <YYYY-MM-DD> | reason: <captain's stated reason>
#       - ids: <glob> | project: <project> | kind: <class> | date: <YYYY-MM-DD> | reason: <captain's stated reason>
#     Fields:
#       id      an exact <file>::<name>, matched by string equality. Exactly one
#               of id or ids must be present, and it must be the entry's first
#               field so a line is recognizable as an entry at all. Its value may
#               not contain " | ", because that is this grammar's own field
#               separator, so an identifier holding it is inherently ambiguous;
#               such an entry is refused rather than guessed at.
#       ids     a glob matched against the identifier with bash pattern matching
#               ([[ "$ident" == $glob ]]), e.g. `src/legacy/*::*` or `*`. This is
#               the batch form: one entry covers many identifiers arising from a
#               single cause, such as a dependency bump. Its value carries the
#               same " | " restriction as id.
#       project must equal <project> (the record's own project).
#       kind    OPTIONAL, restricting which finding class the entry excuses:
#               missing, failing, unexecuted, unstable, or any. An ABSENT kind
#               means any,
#               which is what keeps every pre-existing entry behaving exactly as
#               it did before this field existed.
#       date    must be YYYY-MM-DD.
#       reason  the captain's stated reason. It must be the LAST field, because
#               it is the only field allowed to contain " | ". An entry with any
#               recognized field written after reason is refused rather than
#               parsed loosely: that field would be swallowed into the reason
#               text, and a swallowed kind would silently widen the entry to any.
#               The after-reason check matches the field marker without requiring
#               a space after its colon, so a one-character typo like
#               `reason: bumped runner | kind:unexecuted` is refused too.
#     Field order is otherwise free (id/ids first, reason last).
#     An entry is NOT honored - warned about and ignored - when it carries both
#     id and ids, is missing project, date, or reason, has an empty field, has a
#     malformed date, names a different project, carries an unparseable or
#     unrecognized field name, repeats a recognized field, or names a kind
#     outside the five above. A "- " bullet holding pipe-delimited `key: value`
#     fields but not starting with id: or ids: is warned about too, so a
#     forgotten identifier is visible rather than silently skipped. Any other
#     line (a heading, prose, a blank line) is ignored without comment.
#     Why those last cases refuse instead of taking a best guess: every other
#     malformed case in this grammar fails closed, and this file governs what is
#     permitted to BYPASS the merge gate, so silent scope-widening is the one
#     behavior it must never have. A repeated field taking its last value and a
#     typo'd field swallowed into reason both widen an entry past what the
#     captain wrote, which is exactly that failure.
#   - SAFETY: kind is a safety feature, not a convenience. A batch written
#     `ids: * | kind: unexecuted` excuses only unexecuted findings, so it can
#     never silently excuse a genuinely deleted (missing) or rewritten (failing)
#     assertion. A batch entry WITHOUT kind is a loaded gun: `ids: *` with no
#     kind excuses every class for every identifier in that project, which
#     disables this gate for that project entirely. That is the documented
#     back-compat behavior of an absent kind, not an oversight, so always write
#     the narrowest kind that covers the approved cause.
#   - Only the captain approves an entry. There is no mechanical guarantee of
#     this: nothing physically prevents another writer, and the required fields
#     exist so a fabricated entry is visible rather than silent.
#   - CI cannot read this record, and must not: it is private by design. So the
#     required `Base assertions re-verified` check re-runs the same assertions on
#     a runner, reports the same findings, and stays red. The base-re-verification
#     exemption below excuses exactly that, from THIS run's own local verdict, so
#     a captain's approval lands the merge on its own - no line published into the
#     PR, no CI re-run, no second decision.
#     Turning that check itself green is a separate and OPTIONAL step for anyone
#     who wants the PR's own record to read green: bin/fm-supersession-attest.sh
#     publishes a captain-signed line carrying each entry's matching half and
#     nothing else, and bin/fm-supersession-attest-lib.sh owns its wire. Neither
#     changes anything in this grammar, in this gate, or in that exemption.
#
# Unexecuted findings and per-project enablement: check 2 reports
# `unexecuted: <file>::<name>` for a base assertion it could not execute at all
# against the branch, so that assertion is name-checked only. A green result
# that means "nothing ran" is worse than no result because it reads as verified,
# which is why the detector exits non-zero for these too. Whether they BLOCK is
# a per-project decision, read here at MERGE time rather than from the task's
# meta, so enabling a project takes effect for already-in-flight tasks:
#   - Marker: $FM_HOME/data/exec-gate/<project> (any file or directory).
#     Present means unexecuted findings count toward refusal for that project,
#     subject to supersession like any other class. Absent means warn-only: each
#     one is printed as `note: unexecuted (not gated for <project>): <ident>` and
#     does not block, which is the behavior every project had before this class
#     existed.
#   - Default absent for every project, so the class ships inert and the flip is
#     made one project at a time. Same ownership model as the supersession
#     record above: firstmate's gitignored data/, lazily created, captain-
#     controlled, never auto-generated by any script.
#
# An unstable finding's identifier is the name the base RUN reported, which by
# definition differs run to run, so an `id:` entry can never match one twice; a
# supersession over the class needs the `ids:` glob form, and the honest answer is
# to fix the test rather than excuse it.
#
# Decision rule, which this header owns: every
# missing:/failing:/unexecuted:/unstable:
# line is parsed, the exec-gate policy is applied to the unexecuted ones, and
# supersession excusal is applied to whatever is left counted. The merge is then
# refused iff any COUNTED finding is unexcused, plus two independent refusals: a
# findings exit whose output held no parseable finding line at all, and an exit
# other than 0 or 1 (the check could not run). The decision must never be taken
# from a single class's path or from the detector's exit code alone: doing so is
# how an unexecuted finding riding alongside an EXCUSED missing/failing one
# could be silently ignored, which is the exact inverse of what this gate is for.
#
# Checks-green gate: after the test-keep gate and before the merge, the PR's
# own CI must be green, enforcing AGENTS.md's "never merge a red PR" in code
# rather than discipline. The PR's current check rollup is read with
# `gh pr view <url> --json statusCheckRollup`, addressed by PR URL so it never
# depends on the current branch. `gh pr checks` is unsuitable here: its exit
# code conflates pending with failing (exit 8 for merely-pending checks,
# reproduced 2026-08-02 on microsoft/vscode#328615), and without an argument it
# fails outright from a detached HEAD ("could not determine current branch",
# reproduced same day), which every gate worktree is.
#
# Each rollup entry is classified by this table, the ONE owner of the mapping:
#   - passing: a CheckRun COMPLETED with conclusion SUCCESS, NEUTRAL, or
#     SKIPPED, or a StatusContext in state SUCCESS.
#   - failing: a CheckRun COMPLETED with conclusion FAILURE, CANCELLED,
#     TIMED_OUT, ACTION_REQUIRED, STALE, or STARTUP_FAILURE, or a
#     StatusContext in state FAILURE or ERROR.
#   - pending: a CheckRun still queued or running (status QUEUED, IN_PROGRESS,
#     PENDING, WAITING, or REQUESTED), or a StatusContext in state PENDING or
#     EXPECTED.
# Before the table is applied, a run that a later run of the same check name
# superseded is dropped, so a cancelled run left behind by a re-trigger on the
# same head commit cannot block a PR its replacement turned green;
# fm_pr_rollup_classify (bin/fm-pr-lib.sh) owns that rule in full.
# Any failing check refuses with the check named (a red PR). Otherwise any
# pending check refuses with a DISTINCT message, because the remedy differs:
# a red PR needs fixing, a pending one needs waiting. An entry the table
# cannot classify refuses as unverified rather than guessed at, and a rollup
# the query cannot read at all (gh error, no network, no auth) also refuses as
# unverified: a merge that cannot be verified must not proceed silently.
#
# ZERO checks is NOT green. An empty rollup is indistinguishable from CI that
# has not reported yet, which is the same false-green shape the unexecuted:
# class above exists to prevent. What the refusal actually tests for is that
# distinction: CI absent BY A CAPTAIN'S DECISION, versus CI silently broken. So
# it is satisfied by a captain's decision to that effect and by nothing else.
# TWO such decisions exist, at two different scopes, and either one satisfies it:
#   - PER-PROJECT marker: $FM_HOME/data/no-pr-ci/<project> (any file or
#     directory). Present means the captain has confirmed the project
#     intentionally runs no PR CI, so a zero-check PR proceeds with a note.
#     Same ownership model as the two records above: firstmate's gitignored
#     data/, lazily created, captain-controlled, never auto-generated by any
#     script.
#     A durable marker was chosen over a per-call flag because a flag would be
#     re-supplied mechanically on every refusal - the exact reflex this gate
#     exists to stop - while the marker records one considered decision per
#     project, made once, away from the pressure of a blocked merge.
#   - PER-TASK, a SIGNED ci_skip on this task: ci_skip=on paired with a
#     ci_skip_auth= this home's config/ci-waiver-secret reproduces for this task
#     id. That is per-task authority of exactly the same kind as the marker,
#     minted on the captain's machine at dispatch and forgery-resistant for the
#     same reason, and it says the same thing about the same PR: this PR's CI was
#     deliberately not run. Refusing the merge for missing CI evidence on a task
#     whose CI the captain deliberately waived would be this gate contradicting
#     its own authority.
#     The CONSEQUENCE is accepted rather than mitigated, and is the point of the
#     flag rather than a surprise: such a PR lands with no test evidence at all,
#     because a signed ci_skip also skips the test-keep gate above (see "A signed
#     CI skip skips the test-keep gate" below). The banners below disclose it, so
#     it can never be silent in a merge log.
#     THE SIGNATURE IS THE AUTHORITY, NOT THE FLAG LINE. A bare ci_skip=on
#     satisfies nothing here, exactly as it grants nothing at the attestation
#     exemption below, and for the same reason: a worker appends its status lines
#     into this same state directory, so it can append that line to its own record
#     just as easily. bin/fm-attestation-lib.sh owns the one verification both
#     gates reach it through.
#   - local_skip is deliberately NOT a third. A local skip waives the LOCAL
#     pipeline; it carries no claim whatever about whether this PR's CI ran, so
#     under it an empty rollup still means exactly what it means with no skip at
#     all - possibly CI that never reported - and the two states this refusal
#     exists to tell apart stay indistinguishable. It remains an authority for
#     the attestation exemption below, which asks a different question.
#
# The attestation exemption, the FIRST of exactly TWO checks whose failure this
# gate may excuse - the other is the base-re-verification exemption below, which
# rests on a different authority and grants nothing here. That check is
# `PR must be raised via no-mistakes`, the `check` job of that name in
# .github/workflows/no-mistakes-required.yml. It fails on every PR the pipeline
# did not raise, and firstmate itself authorizes exactly two ways for a PR to be
# raised without the pipeline, so without this the checks-green gate above
# refuses every such PR permanently - which is precisely the state this exemption
# was added to end.
#
# MATCHED BY EXACT NAME, never a prefix, a substring, or a pattern. Renaming that
# job therefore stops the exemption applying, in the safe direction: the renamed
# check is no longer recognized, so it is no longer excused, so a failing one
# refuses the merge. A rename can only ever cost a merge, never grant one.
# tests/fm-pr-merge.test.sh asserts the constant still equals that workflow's job
# name, so the drift is caught by firstmate's own CI rather than discovered at a
# captain's next merge.
#
# The name, and the resolution of the two authorities below, are IMPLEMENTED in
# bin/fm-attestation-lib.sh rather than here, so the read-only fleet pipeline
# view can show the captain the same verdict this gate will reach without a
# second copy of either. This header remains the policy's owner.
#
# TWO AUTHORITIES, either of which excuses that one check. Both are read on the
# captain's machine, from records the PR cannot influence:
#   - A captain-authorized testing skip on THIS task, carrying a signature this
#     home's config/ci-waiver-secret reproduces for this task id: local_skip=on
#     with a valid local_skip_auth=, or ci_skip=on with a valid ci_skip_auth=.
#     The bare flag line is NOT authority. A worker appends its status lines into
#     this same state directory, so it can append the flag line to its own record
#     just as easily; the token is an HMAC minted only by bin/fm-spawn.sh at
#     dispatch. bin/fm-ci-waiver-lib.sh owns both payload domains and states the
#     residual same-user limit no design in this space can remove. With no
#     secret, no token, a wrong token, or no node to verify with, nothing
#     verifies, so nothing is excused.
#   - The project's delivery mode, resolved through bin/fm-project-mode.sh, is
#     direct-PR. That mode is DEFINED as "push and open a PR without the
#     pipeline", so its PRs cannot carry the attestation by construction. The
#     registry it reads, $FM_HOME/data/projects.md, is firstmate's own private
#     navigation record: firstmate and bin/fm-home-seed.sh are the only writers,
#     and no brief, scaffold, or status protocol ever points a worker at it, so
#     unlike the flag line above it is not a file a worker is invited to touch.
#     An unregistered project, an unknown mode, or an absent registry all resolve
#     to no-mistakes, which grants nothing.
#
# WHAT IT DOES NOT GRANT, all enforced below:
#   - Any OTHER failing check still refuses, including a second failing check on
#     an otherwise-exempted PR. The one other excusable name is excused by its
#     own authority below, never by this one.
#   - A pending check still refuses. Only a COMPLETED failure of that one name is
#     excusable, because "not finished yet" and "authorized to be red" are
#     different states with different remedies.
#   - A check the classification table cannot read still refuses as unverified.
#   - The kept-tests gate above still runs, and still refuses, unchanged,
#     except under a signed CI skip (see "A signed CI skip skips the test-keep
#     gate" above).
#   - An exempted check is not evidence that anything ran, so it does not count
#     toward "this PR has checks": a rollup whose only entries were exempted is
#     handed to the zero-check case above and takes whichever answer that gate
#     gives it, refusing unless one of that gate's two authorities applies.
#     Counting it as evidence would rebuild the false-green shape that whole rule
#     exists to prevent.
#   - Nothing about the merge method, the recording step, or any other gate.
# Every merge that uses the exemption prints a loud banner naming the check and
# the authority, before the gates and again on the line before the merge, on the
# same model as the waiver banner below.
#
# The base-re-verification exemption: the SECOND and last check whose failure
# this gate may excuse. That check is `Base assertions re-verified`, the
# reverify-base job of that name in .github/workflows/reverify-base.yml. It
# re-runs the base's own assertions on a GitHub runner, so it reports exactly
# what the test-keep gate above reports - except that a runner cannot read the
# captain's private approval record, so an approved supersession leaves it
# permanently red with nothing the branch can push to fix it.
# Without this exemption a captain's approval landed nothing by itself: it
# cleared the test-keep gate and was then refused by the checks-green gate below,
# and the merge additionally needed an attestation published into the PR body and
# a full CI re-run before it could go (measured 2026-09-07 on PR 64: six further
# minutes spent re-deciding a decision the captain had already made). That round
# trip is what this removes.
#
# MATCHED BY EXACT NAME, on the same terms and in the same safe direction as the
# attestation exemption above: a rename stops the exemption applying, so it can
# only ever cost a merge and never grant one, and tests/fm-pr-merge.test.sh
# asserts the constant still equals that workflow's job name.
#
# ITS AUTHORITY IS THIS RUN'S OWN LOCAL VERDICT, and nothing else. The test-keep
# gate above ran the base's assertions HERE, minutes ago, against the same
# branch, on the captain's machine - and it is the only runner that can read the
# private approval record at all. So it is strictly the better evidence, and it
# is evidence the PR cannot manufacture: a worker can neither run this gate nor
# write the record it reads, which is the same test the attestation's own
# authority is held to. Exactly two local verdicts excuse the red check, and both
# are read off counts the decision rule above has already produced:
#   - EVERY COUNTED FINDING WAS EXCUSED by a captain-approved entry: excused > 0,
#     with no unexcused finding (there cannot be one, or this run refused above).
#     The approval is precisely the decision the red check is asking about, and
#     the banner names each entry it covered.
#   - THE LOCAL RUN FOUND NOTHING AT ALL: exit 0, no finding line. The two runs
#     then disagree, and the local one is both fresher and measured against the
#     base as it is now, which is the staleness re-running that workflow exists
#     to clear.
# Nothing else grants it, and that deliberately includes a run whose only
# findings were unexecuted ones this project does not gate: those are assertions
# nothing verified rather than decisions anybody made, so they may not excuse a
# check that is reporting the same thing.
#
# WHAT IT DOES NOT GRANT is the attestation exemption's list unchanged, read
# against this name: any other failing check still refuses, a PENDING check of
# this name still refuses, an unclassifiable one still refuses, and an excused
# check is not evidence that anything ran, so a rollup holding nothing else takes
# the zero-checks refusal above. There is no override flag, and yolo is not one.
# A red `Base assertions re-verified` with no covering local verdict refuses
# exactly as it did before this existed.
# Every merge that uses it prints a banner naming the check, the entries that
# excused it, and that every other check must still be green, before the
# remaining gates and again on the line before the merge.
#
# WHY IT IS NOT IN bin/fm-attestation-lib.sh with the other one: that file exists
# so the read-only fleet pipeline view can reach the same verdict this gate does
# without a second copy. This verdict cannot be reached without running the
# base's own test files, which is the dominant cost of landing a PR, and a view
# redrawn on a timer must never pay it. So this one is merge-time only, and the
# view keeps showing the check as failing until the merge decides otherwise.
#
# Testing-waiver disclosure: when the task was dispatched with a testing skip
# (bin/fm-spawn.sh's --local-skip / --ci-skip / --all-testing-skip), this script
# prints a loud banner naming exactly what was skipped, both before the gates run
# and again on the line immediately before the merge, so a waived PR is never
# indistinguishable in the log from one that actually passed. Three properties
# of that disclosure are deliberate:
#   - It is read from the task's own state/<id>.meta, on the captain's machine,
#     and never from the PR, the branch, or the CI result. Nothing the PR carries
#     can add, remove, or alter this banner. A worker reaches that meta file to
#     the same extent it reaches its own status file, so it could ADD a spurious
#     banner to its own merge log; it cannot remove one, and per the next bullet
#     an unsigned flag grants nothing, so the most that buys is noise.
#   - It grants exactly two things, both only when signed, and both stated in
#     full where they are enforced rather than here. A signed skip of EITHER axis
#     is one of the two authorities that excuse the single named attestation
#     check above. A signed CI skip additionally satisfies the zero-checks
#     refusal above, because that refusal's whole question is whether absent CI
#     was a captain's decision, and a signed CI waiver is that decision. Nothing
#     else, and no other gate moves: a failing, pending, or unclassifiable check
#     still refuses under either skip, and a signed LOCAL skip satisfies nothing
#     at the zero-checks gate. Note which half needs the signature: both GRANTS
#     do, the BANNER deliberately does not, so disclosure appears on the bare
#     flag and a merge log can never be made quieter by withholding a token.
#   - The banner states whether the test-keep gate runs, because a SIGNED
#     ci_skip skips it (next section) and an unsigned one does not.
#
# A signed CI skip skips the test-keep gate. This section is the ONE owner of
# that rule; every other mention of it is a pointer here.
#   - The rule: when the task carries ci_skip=on with a ci_skip_auth= this
#     home's config/ci-waiver-secret reproduces for this task id, verified
#     through fm_signed_ci_skip in bin/fm-attestation-lib.sh, bin/fm-assert-tests-
#     kept.sh is not run at all. The captain's words, 2026-12-28: "if we have
#     skipped ci then github ci shouldnt be running at all", and "If we have the
#     ci skip waiver then it needs to also skip these pre-merge checks". It
#     reverses the earlier rule that no skip flag disables this gate: under that
#     rule a waived one-line label rename spent over 27 minutes re-running every
#     base test file on the captain's machine (PR 166).
#   - The consequence, which the captain accepted when he was told it first: a
#     PR merged this way can break main and nothing in this merge warns. The
#     merge prints a "MAIN'S TESTS NOT RUN" banner before the remaining gates and
#     again on the line before the merge, naming the authority, so a skipped
#     gate never reads as a passed one.
#   - The signature is the authority, exactly as at the zero-checks gate above.
#     A bare ci_skip=on, a token this home's key does not reproduce, a missing
#     secret, or no node to verify with all run the gate as before, at full cost
#     per the premise rule above. A local_skip, signed or not, never skips it: it
#     says nothing about whether this PR's CI ran.
#   - Nothing else moves. The AI-attribution, merge-resolution, up-to-date, and
#     open-review-question gates run as before, and so does the checks-green gate:
#     a failing, pending, or unclassifiable check still refuses. Because the
#     test-keep gate is what refused a task with no resolvable local copy, a
#     signed skip refuses that condition itself, since the attribution,
#     merge-resolution, and up-to-date gates cannot run without one.
#   - The base-re-verification exemption below needs this run's own local
#     verdict, so with the gate skipped it has none and grants nothing: a RED
#     `Base assertions re-verified` still refuses. On GitHub that check reports
#     the waiver instead of a verdict only when the repository's own
#     FM_CI_WAIVER_SECRET verifies the commit-bound waiver line in the PR body;
#     .github/workflows/reverify-base.yml owns that. The refusal names the
#     likely cause, a repository that was never given its key with
#     `bin/fm-ci-waiver.sh publish <owner/repo>`, which is what left PR 166 red.
#
# No-mistakes' own record of main's old tests. A no-mistakes run's Test step
# runs main's version of every test file the branch changed against the branch,
# and `no-mistakes axi main-tests`, read from the task's local copy, prints what
# it found and the overrides its reviewer approved (no-mistakes'
# docs/src/content/docs/concepts/main-tests.md owns that record). This merge
# hands it to bin/fm-assert-tests-kept.sh as --main-test-record only when its
# head is the PR's head as GitHub reports it now; that script then accepts it
# only when its head and base tip are the exact commits it compares, and owns
# which tests the record vouches for, which it still runs, and the refusals the
# record adds. The rule is that the check gets lighter, never looser: a failing
# or missing old test with no approved override still refuses, and a test the
# record does not cover or marks not-run is checked as before.
#   - With no matching record - a direct-PR project, an older run, a later push,
#     a moved base, no no-mistakes installed - the gate runs exactly as it did
#     before the record existed.
#   - The merge prints which of the two it used, and why when it used none.
#   - An approved override excuses only the test it names, so a test it excuses
#     needs no entry in the supersession record; entries already there are read
#     as before.
#   - A signed CI skip skips the gate and so reads no record.
#
# GitHub's own base re-verification as evidence. The `Base assertions
# re-verified` check (see the base-re-verification exemption above) runs this
# same bin/fm-assert-tests-kept.sh on a runner, against the base as it was when
# its job ran. When it passed on the PR's exact current head AND ran against the
# exact current base tip, it already answered what the test-keep gate asks, so
# the gate is not run here at all. Measured on PR 170 (2026-12-29): that local
# re-run of three of main's test files took over 9 minutes after the check had
# passed on the same head.
#   - Order of evidence: no-mistakes' record first, then this check, then a
#     local run. The check is asked only when no record is in play, so a
#     no-mistakes project keeps PR 170's behaviour, and the merge prints one
#     `main's old tests:` line naming which was used, or why neither was.
#   - Proof, every link of which must hold: exactly one check run of that name
#     created by GitHub Actions on the head, completed with success; the
#     Actions job of that same id, of that name, on that head, passed; its
#     workflow run is this repository's own .github/workflows/reverify-base.yml
#     on a pull_request for that head; and the job's log names exactly one
#     `base <sha>` line, printed by its fetch step, equal to the base tip the
#     up-to-date gate just fetched, plus a `reverify: verified` or `reverify:
#     nothing-to-verify` verdict. A commit status, a check run another app or a
#     workflow's API call posted under the name, or one from any other workflow
#     fails a link.
#   - A red, pending, older-head, older-base, or unprovable check, a `waived`
#     or `superseded` verdict, and any read that fails all leave the verdict to
#     the local run, exactly as before. A failed check therefore keeps the
#     base-re-verification exemption above working: the local run reads the
#     captain's supersession records and decides.
#   - It is not asked when the PR changes what that job runs from the PR's own
#     tree, since a pull_request run executes the PR's copies and an edited
#     check could pass itself: the workflow file, or any bin/ script its run
#     steps name or those scripts source or execute, derived from the head's
#     tree at merge time by reverify_job_files_changed. Only the supersession
#     verifier comes from the base's checkout, so it is not in that set.
#     Measured 2026-12-29: that set is 26 scripts, fm-assert-tests-kept.sh and
#     fm-reverify-base.sh among them.
#   - It is not asked when the local run would re-run every base test file (an
#     unsigned ci_skip, or a no-pr-ci project), because the check's own verdict
#     leans on the branch's green suite exactly as that skip does.
#   - The up-to-date gate runs first, so a moved base refuses before any of
#     this is read, and a signed CI skip skips the whole gate as before.
#
# Machine-readable refusal code: every gate refusal above prints, as its LAST
# stderr line, `fm-pr-merge-refusal: <code>` with one of these codes:
#   attribution       the AI-attribution gate
#   merge-resolution  the merge-resolution gate
#   up-to-date        the up-to-date gate
#   tests-kept        the test-keep gate
#   checks-green      the checks-green gate, zero-checks refusal included
# It exists so bin/fm-merge-green.sh - the captain's mechanical switch, which
# runs THIS script per candidate and adds no gate of its own - can tell a branch
# that main moved under (up-to-date) from a PR that is genuinely not green
# (checks-green), without a second reader parsing these English sentences and
# drifting from them. The codes are additive: the human sentences above each one
# are unchanged, and a refusal that prints NO code is an unclassified machinery
# failure the caller must treat as unverified rather than as a named gate.
#
# Usage: fm-pr-merge.sh <task-id> <pr-url> [-- <extra gh-axi pr merge args>]
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-supersession-lib.sh
. "$SCRIPT_DIR/fm-supersession-lib.sh"
# shellcheck source=bin/fm-ci-waiver-lib.sh
. "$SCRIPT_DIR/fm-ci-waiver-lib.sh"
# shellcheck source=bin/fm-attestation-lib.sh
. "$SCRIPT_DIR/fm-attestation-lib.sh"
# shellcheck source=bin/fm-attribution-lib.sh
. "$SCRIPT_DIR/fm-attribution-lib.sh"
# shellcheck source=bin/fm-merge-additive-lib.sh
. "$SCRIPT_DIR/fm-merge-additive-lib.sh"
# shellcheck source=bin/fm-detach-lib.sh
. "$SCRIPT_DIR/fm-detach-lib.sh"

if [ "$#" -lt 2 ]; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
ID=$1
RAW_URL=$2
if ! fm_pr_task_id_valid "$ID" || ! fm_pr_url_parse "$RAW_URL"; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
URL=$FM_PR_URL
PR_OWNER=$FM_PR_OWNER
PR_REPO=$FM_PR_REPO
PR_NUMBER=$FM_PR_NUMBER
# Detached from here on. The arguments are validated above so a malformed call
# still fails in the caller's own turn; everything below is gate work, which is
# the entire measured cost of this command (16.7 s median, 391 s max, and 20 to
# 35 minutes when bin/fm-assert-tests-kept.sh does a full run).
fm_detach "$@"
shift 2
[ "${1:-}" = "--" ] && shift

caller_has_merge_method() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --squash|--merge|--rebase|--method|--method=*) return 0 ;;
    esac
  done
  return 1
}

reject_repo_overrides() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --repo|--repo=*|-R|-R?*)
        echo "error: extra merge arguments must not override the repository" >&2
        return 1
        ;;
    esac
  done
}

reject_repo_overrides "$@" || exit 1

# refuse <code>: print the machine-readable half of a gate refusal and exit 1.
# The English diagnosis is printed by the gate itself, immediately above; this
# adds only the code that names WHICH gate refused (contract in this script's
# header). Used at gate refusals only, never for a usage error or a machinery
# failure, because those are not a gate's verdict about the branch.
refuse() {  # <code>
  printf 'fm-pr-merge-refusal: %s\n' "$1" >&2
  exit 1
}

# Task-derived paths are constructed only after the canonical ID validation.
META="$STATE/$ID.meta"
if [ ! -f "$META" ] || [ -L "$META" ]; then
  echo "error: task metadata is unavailable" >&2
  exit 1
fi

PROJ_PATH=$(grep '^project=' "$META" | tail -1 | cut -d= -f2- || true)
PROJ_NAME=
[ -z "$PROJ_PATH" ] || PROJ_NAME=$(basename "$PROJ_PATH")
SUPERSESSIONS_FILE="$FM_HOME/data/supersessions/$PROJ_NAME.md"
EXEC_GATE_FILE="$FM_HOME/data/exec-gate/$PROJ_NAME"
NO_PR_CI_FILE="$FM_HOME/data/no-pr-ci/$PROJ_NAME"

# --- testing-waiver disclosure (contract in this script's header) -------------
# Read through bin/fm-testing-skip-lib.sh, the owner of the flags in both the
# form they are typed and the form they are recorded, so this banner and the
# fleet view's skipped-stage rendering cannot disagree about what a task's
# record says.
fm_testing_skip_read "$META"
LOCAL_SKIP=$FM_TESTING_SKIP_LOCAL
CI_SKIP=$FM_TESTING_SKIP_CI

# Whether the CI skip is the captain's authority rather than a bare flag line,
# verified once here through the shared owner because it decides whether the
# test-keep gate runs at all (contract in this script's header, "A signed CI
# skip skips the test-keep gate"). A task with no ci_skip=on pays nothing.
CI_SKIP_SIGNED=0
if [ "$CI_SKIP" = on ] && fm_signed_ci_skip "$ID" "$META" "$CONFIG/ci-waiver-secret"; then
  CI_SKIP_SIGNED=1
fi

waiver_banner() {  # <where>
  [ "$LOCAL_SKIP" = on ] || [ "$CI_SKIP" = on ] || return 0
  {
    echo "================================================================================"
    echo "TESTING WAIVER ($1): this PR does NOT carry full test evidence."
    echo "  task:            $ID"
    if [ "$LOCAL_SKIP" = on ]; then
      echo "  local pipeline:  SKIPPED - the captain dispatched this task with the local"
      echo "                   validation pipeline switched off, so no review, test, lint,"
      echo "                   or docs stage ever ran against this branch."
    fi
    if [ "$CI_SKIP" = on ]; then
      echo "  CI test jobs:    WAIVED - the captain authorized a CI waiver for this task,"
      echo "                   so the expensive lint and test jobs did not run on the PR."
    fi
    if [ "$CI_SKIP_SIGNED" -eq 1 ]; then
      echo "  main's tests:    NOT RUN - the CI skip carries this home's signature, so the"
      echo "                   base's own test assertions (fm-assert-tests-kept.sh) are"
      echo "                   skipped too, on the captain's authority."
      echo "  still enforced:  every PR check gate below."
    else
      echo "  still enforced:  the base's own test assertions (fm-assert-tests-kept.sh) and"
      echo "                   every PR check gate below."
    fi
    if [ "$CI_SKIP" = on ] && [ "$CI_SKIP_SIGNED" -eq 0 ]; then
      echo "                   The CI skip carries no signature this home's key reproduces,"
      echo "                   so it skips nothing here, and with CI possibly waived there is"
      echo "                   no green branch suite to lean on, so"
      echo "                   EVERY base test file is re-run here rather than assumed covered."
    fi
    echo "================================================================================"
  } >&2
}
waiver_banner "before gates"

# --- the attestation exemption (contract in this script's header) -------------
# The name and the two authorities are implemented once, in
# bin/fm-attestation-lib.sh, so the read-only fleet pipeline view that shows the
# captain which red check this gate will excuse reads them through the same
# owner rather than a second copy that could drift from it. The POLICY stays
# documented in this script's header; that file is only its implementation.
ATTESTATION_CHECK_NAME=$FM_ATTESTATION_CHECK_NAME
# Newline-delimited rather than an array so an EMPTY value stays safe to expand
# under `set -u` on every Bash this repo supports, stock macOS 3.2 included.
# Empty means no authority, which is what makes it the exemption's own test.
ATTESTATION_AUTHORITY=

# Resolves ATTESTATION_AUTHORITY, and is called ONLY when that named check is
# actually failing on this PR, so an ordinary green merge pays none of its cost
# and prints none of its notes.
resolve_attestation_exemption() {
  ATTESTATION_AUTHORITY=$(
    fm_attestation_authority "$ID" "$META" "$CONFIG" "$FM_HOME" "$SCRIPT_DIR"
  ) || ATTESTATION_AUTHORITY=
}

attestation_banner() {  # <where>
  [ -n "$ATTESTATION_AUTHORITY" ] || return 0
  local line
  {
    echo "================================================================================"
    # Deliberately states what was EXCUSED rather than what the merge will do:
    # this prints before the remaining refusals too, so a run that still refuses
    # on a pending or unrelated red check must not read as an announced merge.
    echo "ATTESTATION CHECK EXEMPTED ($1): one FAILING PR check was excused."
    echo "  task:            $ID"
    echo "  check:           $ATTESTATION_CHECK_NAME"
    echo "  why it is red:   this PR was not raised through the no-mistakes pipeline, so"
    echo "                   its body carries no pipeline attestation for that check to find."
    echo "  authority:"
    while IFS= read -r line; do
      echo "                   - $line"
    done <<EOF_AUTH
$ATTESTATION_AUTHORITY
EOF_AUTH
    echo "  still enforced:  every OTHER check must be green, no check may be pending, an"
    echo "                   unreadable check still refuses, and the base's own test"
    echo "                   assertions still gate this merge. Only the check named"
    echo "                   above was excused, matched by its exact name."
    echo "================================================================================"
  } >&2
}

# --- the base-re-verification exemption (contract in this script's header) ----
# The second and last excusable check name. It lives here rather than in
# bin/fm-attestation-lib.sh with the other one because its authority is THIS
# run's own test-keep verdict, which costs the base's whole test suite to
# produce; the read-only view that shares that library is redrawn on a timer and
# must never pay it.
BASE_REVERIFY_CHECK_NAME='Base assertions re-verified'

# Non-empty only once the test-keep gate above has produced a verdict that
# excuses that check, which happens before the rollup is read - so unlike the
# attestation exemption there is nothing to resolve lazily and no cost to defer.
BASE_REVERIFY_AUTHORITY=
# The identifiers the record actually excused, newline-delimited, so the banner
# names the entries rather than only their count. Empty for the no-findings
# authority, which excused no entry because there was none.
BASE_REVERIFY_ENTRIES=

# --- GitHub's check as the old-tests verdict (contract in this script's header,
# --- "GitHub's own base re-verification as evidence") ------------------------
BASE_REVERIFY_WORKFLOW_PATH=.github/workflows/reverify-base.yml

# reverify_check_proof <head-sha> <base-tip>: 0, with GHRV_USED describing the
# evidence, iff the repository's own reverify workflow passed that check on
# exactly <head-sha> AND its job log shows it fetched exactly <base-tip>.
# Otherwise 1, with GHRV_NOTE saying which link of the proof failed. Every read
# that fails or answers anything unexpected is a failed link, never a pass.
reverify_check_proof() {
  local head=$1 base=$2 api="repos/$PR_OWNER/$PR_REPO" rows row_count
  local id _app name sha status conclusion run_id run_path run_repo run_sha run_event
  local log bases verdicts
  GHRV_USED='' GHRV_NOTE=''
  # Check runs, not the rollup: a commit status can carry any name anyone
  # posts, and a check run can be created by any app, so only the one created
  # by GitHub Actions is read on, and the job behind it is what proves it.
  rows=$(fm_pr_bounded gh api -X GET "$api/commits/$head/check-runs" \
    -f check_name="$BASE_REVERIFY_CHECK_NAME" -f filter=latest \
    --jq '.check_runs[] | [.id, .app.slug, .name, .head_sha, .status, .conclusion] | map(. // "-" | tostring) | @tsv' \
    2>/dev/null) || { GHRV_NOTE="its check runs could not be read"; return 1; }
  rows=$(printf '%s\n' "$rows" | awk -F '\t' -v n="$BASE_REVERIFY_CHECK_NAME" '$2 == "github-actions" && $3 == n')
  row_count=$(printf '%s' "$rows" | grep -c . || true)
  if [ "$row_count" -ne 1 ]; then
    GHRV_NOTE="GitHub Actions reports $row_count such check run(s) on head $head, not exactly one"
    return 1
  fi
  IFS=$'\t' read -r id _app name sha status conclusion <<< "$rows"
  if [ "$sha" != "$head" ] || [ "$status" != completed ] || [ "$conclusion" != success ]; then
    GHRV_NOTE="it is $status/$conclusion on head $sha"
    return 1
  fi
  case "$id" in ''|*[!0-9]*) GHRV_NOTE="its check run id is unreadable"; return 1 ;; esac
  # The check run id of an Actions job is the job's id. A check run some
  # workflow merely POSTED under this name has no such job and stops here.
  IFS=$'\t' read -r run_id name sha status conclusion < <(fm_pr_bounded gh api "$api/actions/jobs/$id" \
    --jq '[.run_id, .name, .head_sha, .status, .conclusion] | map(. // "-" | tostring) | @tsv' 2>/dev/null || true) || true
  if [ "${name:-}" != "$BASE_REVERIFY_CHECK_NAME" ] || [ "${sha:-}" != "$head" ] \
    || [ "${status:-}" != completed ] || [ "${conclusion:-}" != success ]; then
    GHRV_NOTE="check run $id is not a passed Actions job of that name on head $head"
    return 1
  fi
  case "$run_id" in ''|*[!0-9]*) GHRV_NOTE="job $id names no readable workflow run"; return 1 ;; esac
  IFS=$'\t' read -r run_path run_repo run_sha run_event < <(fm_pr_bounded gh api "$api/actions/runs/$run_id" \
    --jq '[.path, .repository.full_name, .head_sha, .event] | map(. // "-" | tostring) | @tsv' 2>/dev/null || true) || true
  if [ "${run_path:-}" != "$BASE_REVERIFY_WORKFLOW_PATH" ] \
    || [ "$(printf '%s' "${run_repo:-}" | tr '[:upper:]' '[:lower:]')" != "$(printf '%s' "$PR_OWNER/$PR_REPO" | tr '[:upper:]' '[:lower:]')" ] \
    || [ "${run_sha:-}" != "$head" ] || [ "${run_event:-}" != pull_request ]; then
    GHRV_NOTE="job $id did not come from this repository's own $BASE_REVERIFY_WORKFLOW_PATH on a pull_request for head $head"
    return 1
  fi
  # The base it ran against is the one its "Fetch the base branch as it is NOW"
  # step printed as `base <sha> <subject>`, which is what it then compared. The
  # log carries colour codes, which gh prints only when asked to; a gh too old
  # to know the flag prints them anyway.
  log=$(fm_pr_bounded gh api --allow-escape-sequences "$api/actions/jobs/$id/logs" 2>/dev/null \
    || fm_pr_bounded gh api "$api/actions/jobs/$id/logs" 2>/dev/null) || {
    GHRV_NOTE="the log of job $id could not be read, so the base it ran against cannot be proved"
    return 1
  }
  log=$(printf '%s\n' "$log" | tr -d '\r')
  bases=$(printf '%s\n' "$log" | sed -nE 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z base ([0-9a-f]{40})( .*)?$/\1/p' | sort -u)
  verdicts=$(printf '%s\n' "$log" | sed -nE 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z reverify: ([a-z-]+)$/\1/p' | sort -u)
  if [ -z "$bases" ] || [ "$(printf '%s\n' "$bases" | wc -l | tr -d ' ')" -ne 1 ]; then
    GHRV_NOTE="the log of job $id does not name exactly one base it ran against"
    return 1
  fi
  if [ "$bases" != "$base" ]; then
    GHRV_NOTE="it ran against base $bases, but the base is now $base"
    return 1
  fi
  # Only a verdict over assertions it actually checked: a waiver report or a
  # captain-signed supersession is left to the local run, which reads the
  # captain's own records.
  case "$verdicts" in
    verified|nothing-to-verify) ;;
    *) GHRV_NOTE="its log reports '$(printf '%s' "$verdicts" | tr '\n' ' ' | sed 's/ $//')' rather than one verified verdict"; return 1 ;;
  esac
  GHRV_USED="job $id, $verdicts, head $head, base $base"
}

# reverify_job_files_changed <head-sha> <base-tip>: 0, with GHRV_NOTE naming the
# files, iff this PR changes the workflow behind that check or any script its
# job runs from the PR's own tree; a pull_request run executes the PR's copies,
# so an edited check could pass itself. The set is derived from the head's own
# tree on every call: the bin/ scripts the workflow's run steps name, outside
# the .fm-base/ copy it takes from the base, then every bin/ file those scripts
# source or execute through a $DIR/ or $ROOT/bin/ path on a non-comment line,
# followed to closure. 1 when none changed; a diff that cannot be read counts
# as changed.
# ponytail: paths built at run time are not followed, except bin/backends/,
# which bin/fm-backend.sh sources by name and is included whenever it is.
reverify_job_files_changed() {
  local head=$1 base=$2 wt=$ATTR_WT changed todo seen f n hits
  changed=$(git -C "$wt" diff --name-only "$base" "$head" 2>/dev/null) || {
    GHRV_NOTE="what this PR changes could not be read, so it cannot be shown to leave that check's own scripts alone"
    return 0
  }
  todo=$(git -C "$wt" show "$head:$BASE_REVERIFY_WORKFLOW_PATH" 2>/dev/null \
    | grep -vE '^[[:space:]]*#' \
    | grep -oE '(^|[^./A-Za-z0-9_-])bin/fm-[A-Za-z0-9_.-]+' | sed -E 's#.*bin/##' | sort -u)
  seen=
  while [ -n "$todo" ]; do
    f=${todo%%$'\n'*}
    [ "$f" = "$todo" ] && todo= || todo=${todo#*$'\n'}
    case " $seen " in *" $f "*) continue ;; esac
    seen="$seen $f"
    for n in $(git -C "$wt" show "$head:bin/$f" 2>/dev/null | grep -vE '^[[:space:]]*#' \
      | grep -oE '\$\{?[A-Z_]+\}?/(bin/)?fm-[A-Za-z0-9_.-]+' | sed -E 's#.*/##' | sort -u); do
      todo="$todo${todo:+$'\n'}$n"
    done
  done
  hits=
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in
      "$BASE_REVERIFY_WORKFLOW_PATH") hits="$hits $f" ;;
      bin/backends/*) case " $seen " in *" fm-backend.sh "*) hits="$hits $f" ;; esac ;;
      bin/*) case " $seen " in *" ${f#bin/} "*) hits="$hits $f" ;; esac ;;
    esac
  done <<< "$changed"
  [ -n "$hits" ] || return 1
  GHRV_NOTE="not used, because this PR changes what that check runs from its own tree:$hits"
}

base_reverify_banner() {  # <where>
  [ -n "$BASE_REVERIFY_AUTHORITY" ] || return 0
  local line
  {
    echo "================================================================================"
    # States what was EXCUSED, not what the merge will do: this prints ahead of
    # the remaining refusals too (same reason the attestation banner does).
    echo "BASE RE-VERIFICATION EXEMPTED ($1): one FAILING PR check was excused."
    echo "  task:            $ID"
    echo "  check:           $BASE_REVERIFY_CHECK_NAME"
    echo "  why it is red:   that check re-runs the base's own assertions on a GitHub"
    echo "                   runner, which cannot read the captain's private approval"
    echo "                   record, so it reports findings this merge has already"
    echo "                   settled and nothing the branch can push would clear it."
    echo "  authority:       $BASE_REVERIFY_AUTHORITY"
    if [ -n "$BASE_REVERIFY_ENTRIES" ]; then
      echo "  excused here:"
      while IFS= read -r line; do
        [ -n "$line" ] && echo "                   - $line"
      done <<EOF_ENTRIES
$BASE_REVERIFY_ENTRIES
EOF_ENTRIES
    fi
    echo "  still enforced:  every OTHER check must be green, no check may be pending, an"
    echo "                   unreadable check still refuses, and the base's own test"
    echo "                   assertions still gate this merge - running them here is what"
    echo "                   excused this one. Only the check named above was excused,"
    echo "                   matched by its exact name."
    echo "================================================================================"
  } >&2
}

# --- a signed CI skip over an empty rollup (contract in this script's header) --
# signed_ci_skip: 0 iff this task carries a captain-authorized CI skip that this
# home's own key signs for this task id. Read from CI_SKIP_SIGNED, which was
# resolved once above through bin/fm-attestation-lib.sh, so this gate and the
# test-keep skip can never disagree about the same signature.
signed_ci_skip() {
  [ "$CI_SKIP_SIGNED" -eq 1 ]
}

# Non-empty only once a signed CI skip has ACTUALLY been used to satisfy the
# zero-checks refusal, so an ordinary merge prints nothing and a merge that took
# the project's no-pr-ci marker instead prints its own note rather than this. It
# holds the gate's own words for WHY the rollup counted as empty, so the two
# cases that reach it - no checks at all, and nothing left after an exempted
# check was discounted - are never disclosed as the same thing.
CI_SKIP_ZERO_REASON=

ci_skip_zero_check_banner() {  # <where>
  [ -n "$CI_SKIP_ZERO_REASON" ] || return 0
  {
    echo "================================================================================"
    echo "NO CI EVIDENCE ($1): nothing on this PR verified the branch."
    echo "  task:            $ID"
    echo "  rollup:          $CI_SKIP_ZERO_REASON."
    echo "  authority:       a captain-authorized CI skip on this task, signed at dispatch"
    echo "                   by this home's own key. The captain waived this PR's CI, so an"
    echo "                   empty rollup is that waiver working rather than CI silently"
    echo "                   failing to report - which is the one thing the zero-checks"
    echo "                   refusal exists to catch."
    echo "  still enforced:  a failing, pending, or unclassifiable check would still have"
    echo "                   refused; this grant covers an EMPTY rollup and nothing else."
    echo "                   The base's own test assertions were NOT run either, on the"
    echo "                   same signed skip, so this merge carries no test evidence."
    echo "================================================================================"
  } >&2
}

# --- a signed CI skip skips the test-keep gate (contract in this script's
# --- header) ------------------------------------------------------------------
tests_not_run_banner() {  # <where>
  [ "$CI_SKIP_SIGNED" -eq 1 ] || return 0
  {
    echo "================================================================================"
    echo "MAIN'S TESTS NOT RUN ($1): the base's test assertions were NOT checked."
    echo "  task:            $ID"
    echo "  skipped:         bin/fm-assert-tests-kept.sh did not run, so nothing here"
    echo "                   verified that this branch keeps and passes main's tests."
    echo "  authority:       a captain-authorized CI skip on this task, signed at dispatch"
    echo "                   by this home's own key. A skipped check is not a passed one."
    echo "  consequence:     this PR can break main, and nothing in this merge would warn."
    echo "  still enforced:  the attribution, merge-resolution, up-to-date, and"
    echo "                   open-review-question gates, and every PR check: a failing,"
    echo "                   pending, or unclassifiable check still refuses."
    echo "================================================================================"
  } >&2
}

# supersession_approved <file>::<name> <finding-class>: 0 iff this project's
# supersession record holds a fully-formed captain-approved entry that covers
# that identifier for that finding class (grammar in this script's header,
# which stays this file's to own). The matcher itself lives in
# bin/fm-supersession-lib.sh so every other reader of the record goes through
# the exact same parser rather than a second one that could drift from it.
supersession_approved() {
  fm_supersession_approved "$SUPERSESSIONS_FILE" "$PROJ_NAME" "$1" "$2"
}

"$SCRIPT_DIR/fm-pr-check.sh" "$ID" "$URL"
grep -qxF "pr=$URL" "$META" || {
  echo "error: PR metadata recording failed" >&2
  exit 1
}

KEPT_OUT=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-kept.XXXXXX")
CHECKS_ERR=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-checks.XXXXXX")
ATTR_JSON=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-attr.XXXXXX")
ATTR_ERR=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-attrerr.XXXXXX")
MAIN_TEST_RECORD=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-maintests.XXXXXX")
trap 'rm -f "$KEPT_OUT" "$CHECKS_ERR" "$ATTR_JSON" "$ATTR_ERR" "$MAIN_TEST_RECORD"' EXIT

# --- AI-attribution gate (contract in docs/attribution-gate.md) ---------------
# The captain's standing rule is that no AI attribution leaves this machine, and
# THIS is where that rule is actually enforced for a PR: firstmate runs it, over
# the artefact the worker already produced, and the worker cannot reach it. The
# commit-msg hook bin/fm-spawn.sh installs into the task's repository catches the
# same thing earlier and more cheaply, but it is skippable with --no-verify, so
# it is fast feedback rather than the boundary.
#
# It runs FIRST, ahead of the kept-tests gate, because it is one cheap API read
# and that gate is the dominant cost of landing a PR. A PR that will be refused
# for attribution should not spend 20-35 minutes re-running the base's tests to
# find that out.
#
# Both halves of the artefact are read, because two different paths produce them:
# the branch's commit messages (which a squash carries into the default branch's
# history) and the PR description (which is published on GitHub the moment the
# PR is opened, and which no gate can un-publish - see the doc).
#
# WHY THE COMMIT MESSAGES COME FROM GIT AND NOT FROM THE API
# They are read out of the task's own local copy, not through `gh`. Git is the
# authority for what a commit message says, and reading it there costs no
# network call and cannot be answered wrongly by anything but git itself. It
# also keeps this gate from being the one input a caller has to arrange before
# the merge can be verified at all.
# The ref this reads is chosen exactly as bin/fm-assert-tests-kept.sh chooses
# its compare side, deliberately: the PR head when it is recorded and resolvable
# locally, and the local branch with a warning when it is not. The merge already
# trusts that same resolution for its test verdict, so the attribution verdict is
# measured against the same commits, never a second opinion about which they are.
attr_findings=""
attr_dirty=0
attr_scan() {  # <label>; text on stdin
  local found rc=0
  found=$(fm_attribution_scan_stdin "$1") || rc=$?
  if [ "$rc" -ne 0 ]; then
    attr_dirty=1
    attr_findings="${attr_findings}${found}"$'\n'
  fi
}

# A local copy that does not resolve is NOT refused here, and that is a reasoned
# exception rather than a hole. bin/fm-assert-tests-kept.sh, two gates below in
# this same run, refuses outright when it cannot resolve the task's worktree, so
# a merge whose local copy is missing cannot proceed whatever this gate says.
# Refusing here as well would buy nothing and would make this gate the first
# thing to break on an unrelated worktree problem, reported as an attribution
# failure. It says so out loud instead of skipping quietly.
ATTR_WT=$(grep '^worktree=' "$META" | tail -1 | cut -d= -f2- || true)
if [ -n "$ATTR_WT" ] && git -C "$ATTR_WT" rev-parse --git-dir >/dev/null 2>&1; then
  # The base this diffs against is resolved locally, the same three-step
  # bin/fm-merge-local.sh uses for the same question: origin/HEAD when the local
  # copy tracks one, else main, else master. No network read and no dependence on
  # a configured remote, so a local copy without one is still verifiable.
  attr_base=$(git -C "$ATTR_WT" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -z "$attr_base" ]; then
    for attr_candidate in main master; do
      if git -C "$ATTR_WT" rev-parse --verify --quiet "$attr_candidate^{commit}" >/dev/null 2>&1; then
        attr_base=$attr_candidate
        break
      fi
    done
  fi
  if [ -z "$attr_base" ]; then
    echo "error: cannot determine the base this PR would land on, so the commits it would add cannot be enumerated; refusing to merge unverified" >&2
    exit 1
  fi

  ATTR_HEAD_RECORDED=$(grep '^pr_head=' "$META" | tail -1 | cut -d= -f2- || true)
  attr_compare=HEAD
  if [ -n "$ATTR_HEAD_RECORDED" ] \
    && git -C "$ATTR_WT" rev-parse --verify --quiet "$ATTR_HEAD_RECORDED^{commit}" >/dev/null 2>&1; then
    attr_compare=$ATTR_HEAD_RECORDED
  else
    echo "note: the PR head is not present in this local copy, so the attribution gate reads the local branch; it may lag the open PR (bin/fm-assert-tests-kept.sh degrades the same way for the same reason)" >&2
  fi

  # Commits already on the project's UPSTREAM are not scanned: a fork merging
  # its upstream forward carries other people's trailers it must not rewrite.
  # The upstream is the PR's own repository's GitHub fork parent, and its tip is
  # the commit GitHub reports for that parent's default branch - both read from
  # the API, never from the local copy, whose remotes, refs, and insteadOf
  # rewrites a worker can edit. The fetch below only supplies objects: they are
  # addressed by that API-reported id, so whatever answers the fetch cannot
  # substitute its own commits. Anything undeterminable scans everything, as
  # before. docs/attribution-gate.md owns the contract and its exposure.
  attr_upstream_not=()
  # shellcheck disable=SC2016  # a GraphQL query: $o and $r are its variables, not shell expansions.
  attr_parent=$(gh api graphql \
    -f query='query($o:String!,$r:String!){repository(owner:$o,name:$r){parent{nameWithOwner url defaultBranchRef{name target{oid}}}}}' \
    -f o="$PR_OWNER" -f r="$PR_REPO" \
    -q '.data.repository.parent // empty | [.nameWithOwner, .url, .defaultBranchRef.name, .defaultBranchRef.target.oid] | @tsv' \
    2>/dev/null || true)
  attr_up_name='' attr_up_url='' attr_up_branch='' attr_up_oid=''
  [ -n "$attr_parent" ] && IFS=$'\t' read -r attr_up_name attr_up_url attr_up_branch attr_up_oid <<< "$attr_parent"
  if [[ "$attr_up_oid" =~ ^[0-9a-f]{40}$ ]] && [ -n "$attr_up_url" ] && [ -n "$attr_up_branch" ]; then
    if ! git -C "$ATTR_WT" cat-file -e "$attr_up_oid^{commit}" 2>/dev/null; then
      git -C "$ATTR_WT" fetch --quiet --no-tags --no-write-fetch-head \
        "$attr_up_url" "refs/heads/$attr_up_branch" >/dev/null 2>&1 || true
    fi
    if git -C "$ATTR_WT" cat-file -e "$attr_up_oid^{commit}" 2>/dev/null; then
      attr_upstream_not=(--not "$attr_up_oid")
      attr_up_count=$(git -C "$ATTR_WT" rev-list --count "$attr_base..$attr_compare" "^$attr_up_oid" 2>/dev/null || echo '?')
      attr_all_count=$(git -C "$ATTR_WT" rev-list --count "$attr_base..$attr_compare" 2>/dev/null || echo '?')
      echo "note: the attribution gate scans $attr_up_count of $attr_all_count commits; the rest are already on upstream $attr_up_name $attr_up_branch at ${attr_up_oid:0:12}" >&2
    else
      echo "note: upstream $attr_up_name $attr_up_branch at ${attr_up_oid:0:12} could not be fetched, so the attribution gate scans every commit" >&2
    fi
  fi

  attr_shas=$(git -C "$ATTR_WT" rev-list "$attr_base..$attr_compare" "${attr_upstream_not[@]+"${attr_upstream_not[@]}"}" 2>/dev/null) || {
    echo "error: could not enumerate the commits $attr_base..$attr_compare would land; refusing to merge unverified" >&2
    exit 1
  }
  while IFS= read -r attr_sha; do
    [ -n "$attr_sha" ] || continue
    attr_msg=$(git -C "$ATTR_WT" log -1 --format=%B "$attr_sha" 2>/dev/null) || {
      echo "error: could not read the commit message of $attr_sha; refusing to merge unverified" >&2
      exit 1
    }
    attr_scan "commit ${attr_sha:0:12}" <<EOF_COMMIT
$attr_msg
EOF_COMMIT
  done <<EOF_SHAS
$attr_shas
EOF_SHAS
else
  echo "note: task $ID has no resolvable local copy, so the attribution gate read its PR description only; the kept-tests gate below refuses that same condition, so this merge cannot proceed on it" >&2
fi

# The PR description has no local source, so this half is the one API read. It
# asks for the field as raw text rather than as JSON: on a real PR the answer IS
# the description, and a PR with no description legitimately answers with
# nothing, which carries no attribution and is therefore not a finding. A read
# that actually FAILS still exits non-zero and still refuses below. The limit of
# that choice is named in docs/attribution-gate.md rather than left implicit.
set +e
gh pr view "$URL" --json body -q '.body' > "$ATTR_JSON" 2> "$ATTR_ERR"
attr_read_rc=$?
set -e
if [ "$attr_read_rc" -ne 0 ]; then
  cat "$ATTR_ERR" >&2
  echo "error: could not read the PR's description (gh exit $attr_read_rc, see above); refusing to merge unverified" >&2
  echo "error: restore GitHub access so the attribution gate can read it, then re-run fm-pr-merge.sh" >&2
  exit 1
fi
attr_scan 'PR body' < "$ATTR_JSON"

if [ "$attr_dirty" -ne 0 ]; then
  {
    echo "error: this PR carries AI attribution; refusing to merge it onto the default branch"
    printf '%s' "$attr_findings" | while IFS= read -r attr_line; do
      [ -n "$attr_line" ] && echo "error:   $attr_line"
    done
    fm_attribution_explain
    echo "Have the worker rewrite the offending commit message(s) and force-update the"
    echo "branch, and edit the PR description, then re-run fm-pr-merge.sh. A PR body"
    echo "finding is already public on GitHub; editing it is damage control, not"
    echo "prevention (docs/attribution-gate.md)."
  } >&2
  refuse attribution
fi

# --- merge-resolution gate (contract in docs/merge-resolution-gate.md) --------
# Every merge commit this PR would land carried a conflict resolution somebody
# made. This replays each one from its own parents and refuses when the
# resolution deleted content one side introduced.
#
# It sits here for the same reason the attribution gate sits above it: the read
# is git-local and cheap, and a PR that will be refused should not first spend
# the 20-35 minutes the kept-tests gate costs.
#
# It does NOT overlap the kept-tests gate and must not be read as covering it.
# That gate catches a resolution that ate the base's asserted BEHAVIOR, by
# running the base's own tests. This one catches deleted CONTENT that no test
# asserts - documentation, comments, an evidence section - which is exactly what
# a test suite is blind to.
#
# A local copy that does not resolve is noted rather than refused, the same
# reasoned exception the attribution gate above makes and for the same reason:
# bin/fm-assert-tests-kept.sh refuses that condition outright two gates below, so
# a merge whose local copy is missing cannot proceed whatever this gate says.
if [ -n "$ATTR_WT" ] && [ -n "${attr_base:-}" ] && [ -n "${attr_compare:-}" ]; then
  res_merges=$(git -C "$ATTR_WT" rev-list --merges "$attr_base..$attr_compare" 2>/dev/null) || {
    echo "error: could not enumerate the merge commits $attr_base..$attr_compare would land; refusing to merge unverified" >&2
    exit 1
  }
  res_dirty=0
  res_findings=
  res_unverifiable=
  while IFS= read -r res_sha; do
    [ -n "$res_sha" ] || continue
    # Parents are read one ref at a time rather than with `set --`, which would
    # clobber this script's own positional parameters - they are still needed
    # further down, where the caller's extra arguments are forwarded to
    # `gh-axi pr merge`.
    #
    # An octopus merge has no two-side verdict, so it is reported as unverifiable
    # rather than answered wrongly. Git cannot produce a conflicted octopus
    # commit, so this is a completeness case, not an expected one.
    res_p1=$(git -C "$ATTR_WT" rev-parse --verify --quiet "$res_sha^1" 2>/dev/null || true)
    res_p2=$(git -C "$ATTR_WT" rev-parse --verify --quiet "$res_sha^2" 2>/dev/null || true)
    res_p3=$(git -C "$ATTR_WT" rev-parse --verify --quiet "$res_sha^3" 2>/dev/null || true)
    if [ -z "$res_p1" ] || [ -z "$res_p2" ] || [ -n "$res_p3" ]; then
      res_unverifiable="$res_unverifiable  ${res_sha:0:12} is not a two-parent merge, so the two-side verdict does not apply"$'\n'
      continue
    fi
    res_base=$(git -C "$ATTR_WT" merge-base "$res_p1" "$res_p2" 2>/dev/null | head -1 || true)
    set +e
    res_out=$(fm_additive_scan "$ATTR_WT" "$res_base" "$res_p1" "$res_p2" "$res_sha")
    res_rc=$?
    set -e
    if [ "$res_rc" -eq 2 ]; then
      res_unverifiable="$res_unverifiable  ${res_sha:0:12} could not be scanned"$'\n'
      continue
    fi
    [ "$res_rc" -eq 1 ] || continue
    res_dirty=1
    res_findings="$res_findings$(printf 'merge %s:\n' "${res_sha:0:12}")"$'\n'
    res_findings="$res_findings$res_out"$'\n'
  done <<EOF_RES_SHAS
$res_merges
EOF_RES_SHAS

  # An unverifiable merge is reported and does NOT block. This gate is a content
  # check over history that already exists; the merges it cannot read are the
  # octopus shape git cannot produce conflicted, and treating them as findings
  # would refuse a merge for a shape that carries no resolution decision.
  if [ -n "$res_unverifiable" ]; then
    echo "note: the merge-resolution gate could not verify every merge this PR lands:" >&2
    printf '%s' "$res_unverifiable" >&2
  fi

  if [ "$res_dirty" -ne 0 ]; then
    {
      echo "error: a merge resolution on this branch deletes content one side introduced; refusing to merge"
      printf '%s' "$res_findings" | while IFS= read -r res_line; do
        [ -n "$res_line" ] && echo "  $res_line"
      done
      echo
      fm_additive_explain "this PR's branch" "the base it merged in"
      echo
      echo "There is no approval record and no override flag for this gate, because"
      echo "it never needs one. If (a) is right, have the worker merge the base"
      echo "forward again and redo the resolution keeping both sides. If (b) is"
      echo "right - the captain's decision, not the worker's - the deletion still"
      echo "does not belong inside a conflict resolution: have the worker keep both"
      echo "sides in the merge and then delete the content in its OWN commit, with"
      echo "its own message. This gate only reads merge commits, so a deliberate"
      echo "deletion passes it, and the PR diff shows the decision instead of"
      echo "burying it in a resolution nobody reviews. Never rebase to escape the"
      echo "refusal: a rebased branch cannot be pushed at all."
    } >&2
    refuse merge-resolution
  fi
else
  echo "note: task $ID has no resolvable local copy, so the merge-resolution gate did not run; the kept-tests gate below refuses that same condition, so this merge cannot proceed on it" >&2
fi

# --- open-review-question gate (contract in this script's header) -------------
# The reviewer's own questions are answered before the branch lands, never
# after. bin/fm-nm-questions.sh owns the predicate: it reads the task's active
# run's review conversation, applies retractions and supersedes, and reports
# every question that is neither retracted nor answered.
# It sits here, ahead of the up-to-date gate's fetch and the kept-tests gate's
# 20-35 minutes, because it is one database read and one small file read.
# There is no override flag and yolo is not one: a question the reviewer raised
# and nobody answered is a decision the PR is asking for, and a human can
# approve the review gate OVER an open question, which is precisely the case
# this refuses to let land unanswered.
# A task with no run, or a run with no conversation, holds no question and
# passes silently. A conversation that EXISTS and cannot be read refuses, for
# the same reason an unreadable check rollup does: an open question could be
# sitting in it.
if [ -x "$SCRIPT_DIR/fm-nm-questions.sh" ]; then
  nmq_rc=0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-nm-questions.sh" gate "$ID" || nmq_rc=$?
  if [ "$nmq_rc" -ne 0 ]; then
    {
      echo "error: this task's reviewer is still waiting on an answer, so the PR is asking for a decision nobody has given; refusing to merge."
      echo "error: read the question with bin/fm-nm-questions.sh list $ID, put it to the captain as the multiple choice the reviewer wrote, then send the answer with bin/fm-nm-questions.sh answer."
      echo "error: there is no override flag for this gate and yolo is not one."
    } >&2
    refuse open-review-question
  fi
fi

# --- up-to-date gate (contract in this script's header) -----------------------
# A branch whose CI passed against a base that has since moved carries no
# verdict about what would actually land, so it must not land unverified. The
# existing "stale base" steer said the same thing advisorily; this makes it
# mechanical, at the one place every task PR merge goes through.
#
# It sits here, ahead of the kept-tests and checks-green gates, because it is a
# fetch and one ancestry query: a stale branch is refused before the 20-35
# minutes the kept-tests gate costs, and before any rollup read.
#
# The base is read through bin/fm-pr-lib.sh's fm_pr_base_branch_read, the one
# owner of which branch a PR targets, so this gate, the kept-tests gate below,
# and the merge-gate preview cannot resolve three different bases. That reader
# also refuses a PR living in a repository other than this local copy's origin,
# so this gate does not repeat that check.
# GitHub's own mergeable_state is deliberately NOT used: it is frequently
# `unknown` and it lags the branch, so it can report either answer wrongly. A
# freshly fetched origin/<base> and `git merge-base --is-ancestor` is the
# authority, measured on the captain's machine over refs git itself resolves.
# The head is the recorded PR head when this local copy has it and the local
# branch tip otherwise - the same resolution the attribution gate above made,
# reused rather than re-derived so the two verdicts are never about different
# commits.
# There is no override flag and yolo is not one: an unverified merge is exactly
# what this refuses, and a captain who wants it merged still wants CI to have
# seen the base it lands on.
# A local copy that does not resolve is noted rather than refused, the same
# reasoned exception the two gates above make and for the same reason: the
# kept-tests gate below refuses that condition outright.
if [ -n "$ATTR_WT" ] && [ -n "${attr_compare:-}" ]; then
  UTD_DIAG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-pr-merge-utdbase.XXXXXX") || {
    echo "error: cannot create a private scratch directory to record why the PR base could not be read; refusing to merge unverified" >&2
    exit 1
  }
  utd_base_branch=$(fm_pr_base_branch_read "$ATTR_WT" "$URL" "$UTD_DIAG_DIR/cause") || {
    echo "error: cannot read the base branch of $URL from GitHub, so whether this branch is up to date with it cannot be established; refusing to merge unverified" >&2
    if [ -s "$UTD_DIAG_DIR/cause" ]; then
      echo "error: cause:" >&2
      sed 's/^/error:   /' "$UTD_DIAG_DIR/cause" >&2
    fi
    rm -rf "$UTD_DIAG_DIR"
    exit 1
  }
  rm -rf "$UTD_DIAG_DIR"

  # Fetched fresh, and into the remote-tracking ref itself, exactly as
  # bin/fm-assert-tests-kept.sh does it and for the same two reasons: a bare
  # single-branch fetch can leave origin/<branch> stale on some Git versions,
  # and git's own failure lines print the remote address as configured, which
  # can carry an embedded credential this script's stderr would publish.
  # A local copy with no origin compares against the local base branch, which is
  # the only reading available there and the one the kept-tests gate takes too.
  UTD_FETCH_ERR=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-utdfetch.XXXXXX") || {
    echo "error: cannot create a scratch file to capture the base fetch's output; refusing to merge unverified" >&2
    exit 1
  }
  if git -C "$ATTR_WT" remote get-url origin >/dev/null 2>&1; then
    if ! git -C "$ATTR_WT" fetch origin \
      "+refs/heads/$utd_base_branch:refs/remotes/origin/$utd_base_branch" \
      --quiet 2>"$UTD_FETCH_ERR"; then
      echo "error: cannot fetch base branch $utd_base_branch from origin, so whether this branch is up to date with it cannot be established; refusing to merge unverified" >&2
      sed -E 's#(://)[^/@[:space:]]*@#\1<redacted>@#g' "$UTD_FETCH_ERR" >&2
      rm -f "$UTD_FETCH_ERR"
      exit 1
    fi
    utd_base_ref="origin/$utd_base_branch"
  else
    utd_base_ref=$utd_base_branch
  fi
  rm -f "$UTD_FETCH_ERR"

  if ! git -C "$ATTR_WT" rev-parse --verify --quiet "$utd_base_ref^{commit}" >/dev/null; then
    echo "error: base $utd_base_ref does not resolve in this local copy, so whether this branch is up to date with it cannot be established; refusing to merge unverified" >&2
    exit 1
  fi
  if ! git -C "$ATTR_WT" merge-base --is-ancestor "$utd_base_ref" "$attr_compare" >/dev/null 2>&1; then
    {
      echo "error: this PR's head does not contain the current $utd_base_ref, so its checks were measured against a base that has since moved; refusing to merge unverified"
      echo "error: have the worker merge $utd_base_ref into the branch (never rebase - a rebased branch cannot be pushed at all), push, let CI re-run, then re-run fm-pr-merge.sh"
      echo "error: there is no override flag for this gate and yolo is not one: nothing has verified this branch against the base it would land on."
    } >&2
    refuse up-to-date
  fi
else
  echo "note: task $ID has no resolvable local copy, so the up-to-date gate did not run; the kept-tests gate below refuses that same condition, so this merge cannot proceed on it" >&2
fi

# --- the premise behind check 2's identical-file skip (contract in this
# --- script's header) ---------------------------------------------------------
# Decided from facts this script already holds, BEFORE the check runs, so no
# reordering of the gates is needed to establish it honestly.
KEPT_ARGS=()
FULL_RERUN_REASON=
kept_rc=0
ghrv_used=0
if [ "$CI_SKIP_SIGNED" -eq 1 ]; then
  # The three gates above only noted a missing local copy, because this gate
  # refused it; with this gate skipped, nothing else would (header contract).
  if [ -z "${attr_compare:-}" ]; then
    echo "error: task $ID has no resolvable local copy, so the attribution, merge-resolution, and up-to-date gates could not run; a signed CI skip skips main's tests but not those, so refusing to merge unverified" >&2
    exit 1
  fi
  tests_not_run_banner "before the remaining gates"
else
  if [ "$CI_SKIP" = on ]; then
    FULL_RERUN_REASON="this task records a CI skip with no signature this home's key reproduces, so it skips nothing and the branch's own suite may never have run on the PR"
  elif [ -n "$PROJ_NAME" ] && [ -e "$NO_PR_CI_FILE" ]; then
    FULL_RERUN_REASON="$PROJ_NAME is marked as running no PR CI, so no branch suite runs on the PR"
  else
    KEPT_ARGS+=(--assume-branch-suite-green)
  fi

  # The evidence for main's old tests, in the order this script's header owns:
  # no-mistakes' record, then GitHub's own re-verification check, then a local
  # run. Any failure to read either piece of evidence only means it is not used.
  # The PR's head is read from GitHub once, here, for both.
  ev_pr_head=
  ev_head=
  ev_base_tip=
  if [ -n "${attr_compare:-}" ]; then
    ev_pr_head=$(fm_pr_bounded gh pr view "$URL" --json headRefOid -q .headRefOid 2>/dev/null || true)
    ev_head=$(git -C "$ATTR_WT" rev-parse --verify --quiet "$attr_compare^{commit}" 2>/dev/null || true)
    ev_base_tip=$(git -C "$ATTR_WT" rev-parse --verify --quiet "${utd_base_ref:-}^{commit}" 2>/dev/null || true)
  fi
  mtr_note=
  mtr_used=0
  if [ -z "${attr_compare:-}" ]; then
    mtr_note="this task has no resolvable local copy to read it from"
  elif ! command -v no-mistakes >/dev/null 2>&1; then
    mtr_note="no-mistakes is not installed"
  elif ! ( cd "$ATTR_WT" && fm_pr_bounded no-mistakes axi main-tests ) > "$MAIN_TEST_RECORD" 2>/dev/null; then
    mtr_note="no-mistakes holds no run for this branch"
  else
    mtr_head=$(jq -r 'select(.type == "record") | .head // empty' "$MAIN_TEST_RECORD" 2>/dev/null | head -1 || true)
    mtr_base=$(jq -r 'select(.type == "record") | .base_tip // empty' "$MAIN_TEST_RECORD" 2>/dev/null | head -1 || true)
    if [ -z "$mtr_head" ]; then
      mtr_note="the branch's latest run stored no record of main's old tests"
    elif [ -z "$ev_pr_head" ]; then
      mtr_note="the PR's head could not be read from GitHub to match it against"
    elif [ "$mtr_head" != "$ev_pr_head" ]; then
      mtr_note="it holds for head $mtr_head, but the PR's head is $ev_pr_head"
    elif [ -n "$ev_base_tip" ] && [ "$mtr_base" != "$ev_base_tip" ]; then
      # Settled here rather than left to bin/fm-assert-tests-kept.sh, which
      # refuses it too, so a stale record does not keep GitHub's check unasked.
      mtr_note="it holds for base ${mtr_base:-none}, not $ev_base_tip"
    else
      KEPT_ARGS+=(--main-test-record "$MAIN_TEST_RECORD")
      mtr_used=1
    fi
  fi

  # GitHub's check is asked only when no record is in play, and only when the
  # local run would itself lean on the branch's green suite: the check's verdict
  # rests on that same premise.
  ghrv_note=
  if [ "$mtr_used" -eq 1 ]; then
    :
  elif [ -n "$FULL_RERUN_REASON" ]; then
    ghrv_note="not consulted, because the base's tests must be re-run in full here"
  elif [ -z "$ev_pr_head" ] || [ "$ev_pr_head" != "$ev_head" ]; then
    ghrv_note="the PR's head on GitHub (${ev_pr_head:-unreadable}) is not the commit checked here (${ev_head:-unresolved})"
  elif [ -z "$ev_base_tip" ]; then
    ghrv_note="the current base tip could not be resolved"
  elif reverify_job_files_changed "$ev_pr_head" "$ev_base_tip"; then
    ghrv_note=$GHRV_NOTE
  elif reverify_check_proof "$ev_pr_head" "$ev_base_tip"; then
    ghrv_used=1
  else
    ghrv_note=$GHRV_NOTE
  fi

  if [ "$ghrv_used" -eq 1 ]; then
    : > "$KEPT_OUT"
    record_covered=0
    echo "note: main's old tests: used GitHub's '$BASE_REVERIFY_CHECK_NAME' check ($GHRV_USED), so nothing was run here" >&2
  else
    set +e
    "$SCRIPT_DIR/fm-assert-tests-kept.sh" ${KEPT_ARGS[@]+"${KEPT_ARGS[@]}"} "$ID" > "$KEPT_OUT"
    kept_rc=$?
    set -e
    cat "$KEPT_OUT"
    mtr_line=$(grep -m1 '^main-test-record: ' "$KEPT_OUT" || true)
    record_covered=$(grep -c '^record-covered: ' "$KEPT_OUT" || true)
    ghrv_tail=
    [ -z "$ghrv_note" ] || ghrv_tail=" and no usable GitHub '$BASE_REVERIFY_CHECK_NAME' check ($ghrv_note)"
    case "$mtr_line" in
      'main-test-record: used '*)
        echo "note: main's old tests: used the no-mistakes record (${mtr_line#main-test-record: used }); ${record_covered:-0} base assertion(s) it vouches for were not re-run here, and everything it does not cover was checked as before" >&2 ;;
      'main-test-record: not used: '*)
        echo "note: main's old tests: no matching no-mistakes record (${mtr_line#main-test-record: not used: })$ghrv_tail, so they were checked here as before" >&2 ;;
      *)
        echo "note: main's old tests: no matching no-mistakes record ($mtr_note)$ghrv_tail, so they were checked here as before" >&2 ;;
    esac
  fi
  if [ "$ghrv_used" -eq 1 ]; then
    :
  elif [ -n "$FULL_RERUN_REASON" ]; then
    echo "note: the base's test assertions were re-run in full: $FULL_RERUN_REASON" >&2
  else
    assumed_covered=$(grep -c '^assumed-covered: ' "$KEPT_OUT" || true)
    if [ "${assumed_covered:-0}" -gt 0 ]; then
      echo "note: $assumed_covered base assertion(s) were not re-run here because the branch's copy of their test file is byte-identical, so the branch's own suite already ran them against this code; the checks-green gate below is what holds that premise up" >&2
    fi
  fi
  if [ "$kept_rc" -ne 0 ] && [ "$kept_rc" -ne 1 ]; then
    echo "error: could not verify the base's tests are kept (fm-assert-tests-kept.sh exit $kept_rc, see above); refusing to merge unverified" >&2
    echo "error: repair the task's worktree/project so the check can run, then re-run fm-pr-merge.sh" >&2
    exit 1
  fi
fi

# Whether unexecuted findings block is read here, at merge time, so enabling a
# project takes effect for tasks that are already in flight (header contract).
exec_gate_enabled=0
if [ -n "$PROJ_NAME" ] && [ -e "$EXEC_GATE_FILE" ]; then
  exec_gate_enabled=1
fi

# The refuse/proceed decision is driven off the parsed-and-policy-applied counts
# rather than the detector's exit code, because an unexecuted finding can appear
# alongside a still-refusing exit while not itself counting for this project.
parsed=0
excused=0
unexcused=0
unexcused_unexecuted=0
unexcused_unstable=0
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    'missing: '*) finding_class=missing ; ident=${line#missing: } ;;
    'failing: '*) finding_class=failing ; ident=${line#failing: } ;;
    'unexecuted: '*) finding_class=unexecuted ; ident=${line#unexecuted: } ;;
    'unstable: '*) finding_class=unstable ; ident=${line#unstable: } ;;
    *) continue ;;
  esac
  parsed=$((parsed + 1))
  if [ "$finding_class" = unexecuted ] && [ "$exec_gate_enabled" -eq 0 ]; then
    echo "note: unexecuted (not gated for ${PROJ_NAME:-unknown project}): $ident" >&2
    continue
  fi
  if supersession_approved "$ident" "$finding_class"; then
    excused=$((excused + 1))
    BASE_REVERIFY_ENTRIES="$BASE_REVERIFY_ENTRIES$ident ($finding_class)"$'\n'
    echo "note: captain-approved supersession covers: $ident ($finding_class)" >&2
  else
    unexcused=$((unexcused + 1))
    if [ "$finding_class" = unexecuted ]; then
      unexcused_unexecuted=$((unexcused_unexecuted + 1))
    fi
    if [ "$finding_class" = unstable ]; then
      unexcused_unstable=$((unexcused_unstable + 1))
    fi
    echo "error: no captain-approved supersession entry covers: $ident ($finding_class)" >&2
  fi
done < "$KEPT_OUT"

if [ "$unexcused" -gt 0 ]; then
  echo "error: base test assertion(s) are missing, failing, unexecuted, or unstably named on the PR branch (named above); refusing to merge" >&2
  echo "error: if this is rebase damage, have the coder redo the conflict resolution so the base's assertions pass again, then re-run fm-pr-merge.sh" >&2
  if [ "$unexcused_unexecuted" -gt 0 ]; then
    echo "error: an unexecuted finding means the base's assertion could not be run at all against the branch, so it is unverified rather than proven broken; fix whatever stops it executing, or escalate for a captain-approved 'kind: unexecuted' entry" >&2
  fi
  if [ "$unexcused_unstable" -gt 0 ]; then
    echo "error: an unstable finding is a defect in the BASE's test, not in this branch: that test names its own assertion with a runtime value, so two runs of the identical file report two different names and nothing can be compared. Fix the test to use a constant assertion name (put the runtime value in its fail message), land that, then re-run fm-pr-merge.sh" >&2
  fi
  echo "error: if the branch deliberately supersedes the base's behavior, that is the captain's decision - escalate needs-decision naming each assertion; only a captain-approved entry in $SUPERSESSIONS_FILE (entry format in this script's header) lets the merge proceed" >&2
  refuse tests-kept
fi
if [ "$kept_rc" -eq 1 ] && [ "$parsed" -eq 0 ]; then
  echo "error: fm-assert-tests-kept.sh reported findings (exit 1) but none of its output parsed as a missing:/failing:/unexecuted:/unstable: line (see above); refusing to merge unverified" >&2
  exit 1
fi
if [ "$excused" -gt 0 ]; then
  echo "note: all $excused counted base assertion finding(s) are covered by captain-approved supersession entries in $SUPERSESSIONS_FILE; proceeding" >&2
fi

# The base-re-verification exemption's authority, decided here because here is
# where the local verdict exists (header contract). Only these two verdicts, in
# this order: a run that excused every counted finding, or a run that found none
# at all. A run whose only findings were ungated unexecuted ones reaches neither,
# and grants nothing.
# A skipped gate produced no verdict, so under a signed CI skip neither applies.
if [ "$excused" -gt 0 ]; then
  BASE_REVERIFY_AUTHORITY="all $excused counted base-assertion finding(s) were covered by captain-approved entries in $SUPERSESSIONS_FILE, read and applied by this merge"
elif [ "$ghrv_used" -eq 1 ]; then
  # GitHub's own check passed, so there is no red one of that name to excuse,
  # and this run checked nothing that could excuse one.
  :
elif [ "$kept_rc" -eq 0 ] && [ "$CI_SKIP_SIGNED" -eq 0 ] && [ "${record_covered:-0}" -gt 0 ]; then
  BASE_REVERIFY_AUTHORITY="the base's own assertions were just checked here against this branch, those no-mistakes' record for this exact head and base vouches for taken from that record, and reported no finding at all, so the runner's red result is the staler of the two readings"
elif [ "$kept_rc" -eq 0 ] && [ "$CI_SKIP_SIGNED" -eq 0 ]; then
  BASE_REVERIFY_AUTHORITY="the base's own assertions were just re-run here against this branch and reported no finding at all, so the runner's red result is the staler of the two readings"
fi

# --- checks-green gate (classification table and zero-checks contract in this
# --- script's header) ---------------------------------------------------------
# The rollup read and its classification live in bin/fm-pr-lib.sh so this gate
# and bin/fm-pr-green.sh, which is how a ship worker learns its own PR is green,
# cannot answer "is this PR green" two different ways. The POLICY below - the
# exemption, the zero-checks authorities, and every refusal - stays here, where
# this script's header owns it.
set +e
fm_pr_rollup_read "$URL" "$CHECKS_ERR"
checks_rc=$?
set -e
if [ "$checks_rc" -ne 0 ]; then
  cat "$CHECKS_ERR" >&2
  echo "error: could not read the PR's check status (gh exit $checks_rc, see above); refusing to merge unverified" >&2
  echo "error: restore GitHub access so the checks can be read, then re-run fm-pr-merge.sh" >&2
  exit 1
fi

# The attestation check is passed as the exempt name so the classifier diverts
# it rather than counting it failing. That is DEFERRED, not decided: its
# authority is resolved once below, after the pass, and only if that named check
# turned out to be failing at all. The count is kept because a re-run can leave
# the same name in the rollup more than once.
# This gate's SECOND excusable name is diverted below instead, out of the
# collected failing names, because that argument carries one name and its
# diverted count is what attestation_failing is taken from. Excusal is the
# caller's own policy either way: bin/fm-pr-lib.sh's header states that those
# functions decide nothing and that the two callers legitimately differ about
# what they excuse.
fm_pr_rollup_classify "$FM_PR_ROLLUP_TSV" "$ATTESTATION_CHECK_NAME"
checks_total=$FM_PR_ROLLUP_TOTAL
# The classifier splits a check that reached a no verdict from one that never
# delivered a verdict at all (bin/fm-pr-lib.sh owns that split). THIS GATE DOES
# NOT DISTINGUISH THEM: both mean the PR is not verified green, and a merge must
# refuse either way, so they are added back together here and reported in the
# one wording this gate has always used. The distinction matters to the reader
# who has to act on it, which is bin/fm-pr-green.sh's worker, not to the merge.
checks_failing=$((FM_PR_ROLLUP_FAILING + FM_PR_ROLLUP_INFRA))
checks_pending=$FM_PR_ROLLUP_PENDING
checks_unknown=$FM_PR_ROLLUP_UNKNOWN
checks_exempted=0
# How the zero-checks refusal below names what it discounted, accumulated as the
# refusal's own words rather than as bare check names. With only the attestation
# check excused this is byte-identical to what that refusal said when the
# attestation exemption was the only one, which is what keeps a base's own copy
# of tests/fm-pr-merge.test.sh passing against this branch.
checks_exempted_label=
attestation_failing=$FM_PR_ROLLUP_EXEMPT_FAILING
# The second excusable name, diverted out of the collected names by EXACT
# equality on the same terms - so a renamed job falls straight through to the
# ordinary refusal, and a rename can only ever cost a merge. It is deferred the
# same way and counted the same way, because a re-run can leave the same name in
# the rollup more than once. Both shapes a failure can take are diverted, so an
# excused check cannot come back as an infrastructure finding either.
base_reverify_failing=0
while IFS= read -r ck_name; do
  if [ "$ck_name" = "$BASE_REVERIFY_CHECK_NAME" ]; then
    base_reverify_failing=$((base_reverify_failing + 1))
    checks_failing=$((checks_failing - 1))
    continue
  fi
  echo "error: PR check is failing: $ck_name" >&2
done < <(fm_pr_rollup_each "$FM_PR_ROLLUP_FAILING_NAMES")
while IFS= read -r ck_name; do
  if [ "$ck_name" = "$BASE_REVERIFY_CHECK_NAME" ]; then
    base_reverify_failing=$((base_reverify_failing + 1))
    checks_failing=$((checks_failing - 1))
    continue
  fi
  echo "error: PR check is failing: $ck_name" >&2
done < <(fm_pr_rollup_each "$FM_PR_ROLLUP_INFRA_NAMES")
while IFS= read -r ck_name; do
  echo "note: PR check has not finished: $ck_name" >&2
done < <(fm_pr_rollup_each "$FM_PR_ROLLUP_PENDING_NAMES")
while IFS= read -r ck_name; do
  echo "error: PR check state could not be classified: $ck_name" >&2
done < <(fm_pr_rollup_each "$FM_PR_ROLLUP_UNKNOWN_NAMES")

if [ "$attestation_failing" -gt 0 ]; then
  resolve_attestation_exemption
  if [ -n "$ATTESTATION_AUTHORITY" ]; then
    checks_exempted=$((checks_exempted + attestation_failing))
    checks_exempted_label="${checks_exempted_label:+$checks_exempted_label and }the exempted attestation check"
    attestation_banner "before the remaining gates"
  else
    # One line per occurrence, so the count in the refusal below still matches
    # the checks named above it when a re-run left the name in twice.
    attestation_seen=0
    while [ "$attestation_seen" -lt "$attestation_failing" ]; do
      attestation_seen=$((attestation_seen + 1))
      checks_failing=$((checks_failing + 1))
      echo "error: PR check is failing: $ATTESTATION_CHECK_NAME" >&2
    done
    echo "error: that check can only be excused by a captain-authorized testing skip carrying this home's own signature, or by the project being registered as direct-PR; neither applies here (contract in this script's header)" >&2
  fi
fi

if [ "$base_reverify_failing" -gt 0 ]; then
  if [ -n "$BASE_REVERIFY_AUTHORITY" ]; then
    checks_exempted=$((checks_exempted + base_reverify_failing))
    checks_exempted_label="${checks_exempted_label:+$checks_exempted_label and }the exempted base re-verification check"
    base_reverify_banner "before the remaining gates"
  else
    # One line per occurrence, for the same reason the attestation path does it:
    # a re-run can leave the same name in the rollup twice, and the count in the
    # refusal below must match the checks named above it.
    base_reverify_seen=0
    while [ "$base_reverify_seen" -lt "$base_reverify_failing" ]; do
      base_reverify_seen=$((base_reverify_seen + 1))
      checks_failing=$((checks_failing + 1))
      echo "error: PR check is failing: $BASE_REVERIFY_CHECK_NAME" >&2
    done
    echo "error: that check can only be excused by this merge's own local re-run of the base's assertions, and only when that run found nothing or every counted finding it did find was covered by a captain-approved entry in $SUPERSESSIONS_FILE; neither applies here (contract in this script's header)" >&2
    if [ "$CI_SKIP_SIGNED" -eq 1 ]; then
      echo "error: this task's CI skip is signed, but GitHub ran that check instead of reporting the waiver, so GitHub did not verify the waiver line in the PR body: the repository may have no FM_CI_WAIVER_SECRET (bin/fm-ci-waiver.sh publish $PR_OWNER/$PR_REPO), or the body carries no waiver line for the PR's current head" >&2
    fi
  fi
fi

if [ "$checks_failing" -gt 0 ]; then
  echo "error: $checks_failing failing PR check(s) (named above); refusing to merge a red PR" >&2
  echo "error: fix the failure(s) on the PR branch until every check is green, then re-run fm-pr-merge.sh" >&2
  refuse checks-green
fi
if [ "$checks_unknown" -gt 0 ]; then
  echo "error: $checks_unknown PR check(s) could not be classified (named above); refusing to merge unverified" >&2
  refuse checks-green
fi
if [ "$checks_pending" -gt 0 ]; then
  echo "error: $checks_pending PR check(s) have not finished (named above); this PR is not red, it is unfinished - wait for the checks to complete, then re-run fm-pr-merge.sh" >&2
  refuse checks-green
fi
# An exempted check is an authorized RED, not evidence that anything ran, so it
# is subtracted before asking whether this PR reported any checks at all. A PR
# whose only entry was excused is the same false-green shape as an empty rollup
# and takes the same refusal (header contract).
checks_evidence=$((checks_total - checks_exempted))
if [ "$checks_evidence" -eq 0 ]; then
  if [ "$checks_total" -eq 0 ]; then
    zero_reason="the PR reports no checks at all"
  else
    zero_reason="the PR's only check(s) were $checks_exempted_label, so nothing on this PR actually verified the branch"
  fi
  # TWO authorities satisfy an empty rollup, and they answer the same question -
  # is CI absent BY DECISION rather than broken? - at two different scopes. The
  # project marker is checked first because it costs a stat where the signature
  # costs a node process. A local skip is deliberately NOT one of them: it waives
  # the LOCAL pipeline and says nothing whatever about whether this PR's CI ran,
  # so it cannot distinguish the two states this refusal exists to tell apart.
  if [ -n "$PROJ_NAME" ] && [ -e "$NO_PR_CI_FILE" ]; then
    echo "note: $zero_reason; captain-approved marker $NO_PR_CI_FILE confirms $PROJ_NAME intentionally runs no PR CI; proceeding" >&2
  elif signed_ci_skip; then
    CI_SKIP_ZERO_REASON=$zero_reason
    ci_skip_zero_check_banner "before the merge"
  else
    echo "error: $zero_reason; refusing to treat absent CI as green" >&2
    echo "error: either CI has not reported yet (wait, then re-run fm-pr-merge.sh), or this project runs no PR CI - only a captain-created marker at $NO_PR_CI_FILE (contract in this script's header) lets a zero-check PR merge - or this task's CI was waived at dispatch, which needs the signature this home's key reproduces for $ID and not merely a ci_skip=on line" >&2
    refuse checks-green
  fi
fi

merge_args=()
if ! caller_has_merge_method "$@"; then
  merge_args=(--squash)
fi

# Repeated on the line immediately before the merge so the disclosure cannot be
# lost above a long gate log.
waiver_banner "MERGING NOW"
tests_not_run_banner "MERGING NOW"
attestation_banner "MERGING NOW"
base_reverify_banner "MERGING NOW"
ci_skip_zero_check_banner "MERGING NOW"

merge_rc=0
gh-axi pr merge "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" "${merge_args[@]+"${merge_args[@]}"}" "$@" || merge_rc=$?

# THE CLONE REFRESH BELONGS TO THE MERGE, not to a second firstmate turn.
# A landed PR leaves this home's clone behind the remote, and every in-flight
# branch in that project measured against a base that no longer exists. That
# refresh used to be a separate call firstmate made after reading the merge
# result; detached, there is no such turn to make it in, so it happens here.
# FM_INLINE keeps it part of THIS command rather than forking a second detached
# copy, so its output lands in this log and its verdict in this results line.
# Teardown is deliberately NOT chained here: its refusal test is about unlanded
# work rather than unfinished intent, so a worker whose first PR has just merged
# has a clean tree and would be torn down mid-series (bin/fm-teardown.sh's
# header owns that test).
if [ "$merge_rc" -eq 0 ] && [ -n "${PROJ_NAME:-}" ]; then
  FM_INLINE=1 "$FM_ROOT/bin/fm-fleet-sync.sh" "$PROJ_NAME" || true
fi
exit "$merge_rc"
