#!/usr/bin/env node
// fm-crowsnest-tui.mjs - the crowsnest's renderer.
//
// Reads a crowsnest-snapshot.v2 document on stdin and draws one row per LIVE
// worker: a full pipeline row for an agent carrying `pipeline:true`, and a
// compact identity-and-state row for one carrying `pipeline:false`. docs/crowsnest.md
// owns the wire format and the design reasoning; this header owns the flags.
//
// Usage:
//   bin/fm-crowsnest.sh                                    (the captain-facing entry point)
//   fm-crowsnest-snapshot.sh --json | fm-crowsnest-tui.mjs [--cols N] [--rows N] [--tick N]
//   fm-crowsnest-snapshot.sh --json | fm-crowsnest-tui.mjs --watch [--refresh-cmd CMD]
//
//   --cols N          terminal width to render for (default: the tty's, else 130)
//   --rows N          terminal height to render for (default: the tty's, else 45)
//   --tick N          animation frame to draw, fixed. Passing it also pins the
//                     stated data age to 0, so one-shot output is deterministic,
//                     which is what allows byte-exact frame tests.
//   --watch           live mode: alternate screen, raw-mode keys, diff repaint.
//   --refresh-cmd C   watch only. Shell command re-run every --refresh-ms whose
//                     stdout must be a fresh snapshot. OPT-IN, no default.
//   --refresh-ms N    watch only, default 10000. Snapshot re-read cadence. Only
//                     one refresh runs at a time, so a collector slower than
//                     this sets the real cadence and the interval never stacks.
//   --open-cmd C      watch only. Shell command run when the captain presses
//                     enter on an agent, with FM_CROWSNEST_ID, FM_CROWSNEST_WINDOW,
//                     FM_CROWSNEST_WORKTREE, FM_CROWSNEST_PROJECT and FM_CROWSNEST_PR in its
//                     environment. OPT-IN, no default. The viewer SUSPENDS for
//                     it - alternate screen off, raw mode off, the controlling
//                     terminal handed over on stdin and stdout - so the command
//                     may itself be a full-screen program such as `tmux
//                     attach`, and the view is restored when it returns.
//   --open-hint T     watch only. What the selected agent's row says enter will
//                     do. The caller owns this text because the caller owns
//                     --open-cmd, and only it knows what that command does to
//                     the captain's terminal or how to get back. Default:
//                     "enter: open this worker's window".
//   --open-pr-cmd C   watch only. Shell command run when the captain presses
//                     enter while the stage cursor is on one of the two cells
//                     that BELONG to the PR - push+PR and GITHUB CI - with the
//                     same FM_CROWSNEST_* environment --open-cmd gets. OPT-IN, no
//                     default. Unlike --open-cmd the viewer does NOT suspend
//                     for it: opening a browser is not something the captain
//                     watches happen in this terminal, so it runs in the
//                     background and its own first line of output is flashed
//                     when it returns.
//   --open-pr-hint T  watch only. What the row says enter will do while the
//                     cursor is on one of those two cells. Same reason the
//                     caller owns it. Default: "enter: open this PR in your
//                     browser".
//
// THE TWO CHANNELS ARE SEPARATE, AND THAT IS THE WHOLE POINT.
// The snapshot arrives on stdin, so stdin is a PIPE and can never be a
// keyboard. Keystrokes are therefore read from the controlling terminal
// directly, /dev/tty, which is a different file descriptor from stdin. The
// shipped version armed its key handler behind `process.stdin.isTTY`, which is
// false for every invocation that has data, so no key ever reached it.
//
// This program shells out to NOTHING unless the operator hands it an explicit
// command with --refresh-cmd or --open-cmd, and never in one-shot
// mode. That is what keeps byte-exact frame tests possible: `render()` is a
// pure function of the snapshot plus the frame options, and the default
// renderer cannot reach past its input to change what it draws.
//
// Exit codes: 0 a frame was emitted, 1 stdin was not a readable snapshot,
// 2 usage error.

import fs from "node:fs";
import path from "node:path";
import tty from "node:tty";
import { execFile, spawn, spawnSync } from "node:child_process";

const ESC = "\x1b[";
const R = `${ESC}0m`;

// Colour policy: use the terminal's OWN palette slots, never absolute RGB.
// `\x1b[92m` means "this theme's bright green", so the view re-skins itself
// when the captain changes terminal theme. Hardcoded 256-colour values stay
// neon against a muted palette and stop matching the moment the theme changes.
const sgr = (codes) => (s) => `${ESC}${codes}m${s}${R}`;
const dim = sgr("2");
const green = sgr("92");
const greenBold = sgr("1;92");
const yellow = sgr("93");
const cyan = sgr("96");
const white = sgr("97");
const whiteBold = sgr("1;97");
const magenta = sgr("95");
// `skipped` needs a slot of its own. It used to share dim with `pending`, so a
// stage the captain deliberately switched off looked exactly like one that had
// not been reached - the difference surviving only in the timer word beneath
// it. Deliberately-not-run and not-yet-run are different facts and must not be
// told apart by squinting at four characters.
//
// This slot carries `failed` and the run counter as well as `skipped` and
// `scouting`, since the captain's rulings of 2026-09-24: "change the run numbers
// to make them pink instead of red" and "change the githubci FAIL and other
// failed boxes to the same pink not red". That note called the slot pink, but his
// screenshots of 2026-12-29 show it as BLUE, the same as `skipped`, and he calls
// it blue: what a terminal palette slot looks like depends on the theme, so this
// file names it by its code, 94. The one thing he now asks to be pink, the
// `GitHub` role name and its key, gets a fixed 256-colour pink of its own below. `magenta` (95) stays the unreadable slot and is
// deliberately NOT merged into it: "nobody could find out" must stay
// distinguishable from "this failed".
const blue = sgr("94");
// LILAC, and the one place in this view that is not a terminal palette slot.
// The captain asked for "waiting on action from upstream" to sit "in lilac next
// to the 'captain driving directly from window' message", and the palette has
// no slot left that is not already carrying a meaning: 94 is now failure,
// skipped and scouting; 95 is unreadable; 96 is identity; 93 is waiting on the
// captain. A sixteen-colour view cannot grow a seventh meaning without one of
// those becoming ambiguous, so this one meaning gets a 256-colour value of its
// own.
//
// The colour policy above still holds for everything else, and the exception is
// narrow on purpose: this token is used by exactly two places, both drawing the
// same fact, so if it reads wrong against a theme there is one value to change
// rather than a hue spread through the frame.
const lilac = sgr("38;5;147");
// PURPLE, the captain's colour for a branch catching up with main and for a
// step an LLM does. It is his theme's own purple, palette slot 35 (#B16286 in
// his Gruvbox Dark), by his ruling of 2026-12-29: "i like the idea of keeping it
// using gruvbox own colors". It is close to the GitHub pink (slot 95, #D3869B),
// so the role name under each box is what tells the two apart without colour.
// config/crowsnest-colours.json's `llm` may name a #RRGGBB instead, drawn in
// 24-bit colour, for trying another shade; crowsnestStyle() below owns that.
// It replaced the fixed 256-colour 140 (and before it 135) everywhere.
const THEME_PURPLE = "35";
let PURPLE_CODE = THEME_PURPLE;
// Painters, not fixed sequences, because the code above is chosen at start.
const purple = (s) => sgr(PURPLE_CODE)(s);
const purpleBold = (s) => sgr(`1;${PURPLE_CODE}`)(s);
// Neutral: the terminal's own default foreground, for a run the no-mistakes
// restart stopped. It is not a verdict, so it wears no verdict colour.
const neutral = sgr("39");

// The marching trail. Hard rule, learned by looking at it against the
// captain's skin: NO cell of the trail may be darker than the border it runs
// along, or it reads as a hole punched in the box rather than a trail behind a
// head. That rules out slot 32 and every dim variant. The palette offers one
// bright green and one foreground, so length comes from holding each step
// across several cells rather than from more hues.
//
// The trail is built from the NAMED painters, not from raw codes, because its
// centre - `green` - is also the paint of every finished box (PAINT.done) and
// of a CI cell whose checks passed on the head that will land (PAINT.passed).
// The captain's rule is that those three are the same colour, and one token
// spelled once is what keeps them the same when the palette is next tuned.
const TAIL = [greenBold, greenBold, green, green, green, whiteBold, white];
// The same band in purple, drawn around the stage of a branch that is merging
// main in. No cell of it is darker than the dim border it runs along.
const PURPLE_TAIL = [purpleBold, purpleBold, purple, purple, purple, purpleBold, purple];
// The same band in the GitHub pink, for the GITHUB CI box in `by-role`.
const pinkBold = sgr("1;95");
const PINK_TAIL = [pinkBold, pinkBold, pink95, pink95, pink95, pinkBold, pink95];
function pink95(s) { return sgr("95")(s); }

// --- crowsnest colours: by status or by who does the step --------------------
//
// config/crowsnest-colours.json, read at start (docs/configuration.md owns the
// file): `boxes` is `by-status`, today's look where a finished box is green and
// a running band green, or `by-role`, the captain's rule of 2026-12-29 where a
// finished or running box takes the colour of who does its step - purple for
// an LLM, green for code, pink for GitHub - which is the role name's own colour
// (rolePaint below), so the box and the name under it can never disagree.
// Failed, stopped, skipped, waiting, superseded and not-yet-run keep their
// colours in both modes. `llm` is `theme` (slot 35) or a #RRGGBB.
export const CROWSNEST_DEFAULT = { boxes: "by-status", llm: "theme" };
let STYLE = { boxes: "by-status" };
const HEX = /^#([0-9a-fA-F]{2})([0-9a-fA-F]{2})([0-9a-fA-F]{2})$/;
// The style a config document asks for, and `error`, the one line the frame
// shows when part of it could not be used. Any bad part falls back whole to
// the default, so a half-understood file never draws a half-applied look.
export function crowsnestStyle(doc) {
  if (doc === undefined) return { boxes: "by-status", purple: THEME_PURPLE, error: "" };
  const bad = (why) => ({ boxes: "by-status", purple: THEME_PURPLE, error: `crowsnest colours: ${why}; drawing by-status` });
  if (!doc || typeof doc !== "object" || Array.isArray(doc)) return bad("the file is not a JSON object");
  const boxes = doc.boxes ?? CROWSNEST_DEFAULT.boxes;
  const llm = doc.llm ?? CROWSNEST_DEFAULT.llm;
  if (boxes !== "by-status" && boxes !== "by-role") return bad(`unknown boxes ${JSON.stringify(boxes)}`);
  let code = THEME_PURPLE;
  if (llm !== "theme") {
    const m = typeof llm === "string" && HEX.exec(llm);
    if (!m) return bad(`unknown llm ${JSON.stringify(llm)}`);
    code = `38;2;${m.slice(1).map((h) => parseInt(h, 16)).join(";")}`;
  }
  return { boxes, purple: code, error: "" };
}
// Reads the file: absent is the default with nothing to say, unreadable or not
// JSON is the default with the reason on screen.
export function loadCrowsnest(file) {
  if (!file) return crowsnestStyle(undefined);
  let text;
  try { text = fs.readFileSync(file, "utf8"); } catch (e) {
    if (e.code === "ENOENT") return crowsnestStyle(undefined);
    return { ...crowsnestStyle(undefined), error: `crowsnest colours: ${file} could not be read; drawing by-status` };
  }
  try { return crowsnestStyle(JSON.parse(text)); } catch {
    return { ...crowsnestStyle(undefined), error: `crowsnest colours: ${file} is not JSON; drawing by-status` };
  }
}
function withStyle(style, fn) {
  const prev = [STYLE, PURPLE_CODE];
  STYLE = style;
  PURPLE_CODE = style.purple;
  try { return fn(); } finally { [STYLE, PURPLE_CODE] = prev; }
}
const byRole = () => STYLE.boxes === "by-role";
// Who does the step, as the role name says it: `llm`, `code` or `github`.
const roleKind = (who) => (who === "GitHub" ? "github" : CODE_ROLES.has(who) ? "code" : "llm");
// The paint and band of a finished or running box in `by-role`.
const ROLE_TONE = {
  llm: () => ({ paint: purple, tail: PURPLE_TAIL }),
  code: () => ({ paint: green, tail: TAIL }),
  github: () => ({ paint: pink95, tail: PINK_TAIL }),
};
// The tone a box in `state` takes for a step done by `who`, or null for the
// default status paint. Only finished and running boxes change.
function roleTone(state, who) {
  if (!byRole() || !["done", "passed", "live"].includes(state)) return null;
  return ROLE_TONE[roleKind(who)]();
}
// The band of a branch catching up with main: in `by-role` the colour of the
// box it runs around, otherwise purple.
const catchUpTail = (who) => (byRole() ? ROLE_TONE[roleKind(who)]().tail : PURPLE_TAIL);
// The mark a moving band leaves on the box itself, so a frame read without
// colour or movement still shows which box is under way: the band used to be
// backed up by the word `running` beneath it, which the captain removed to save
// a row (2026-12-29).
const BAND_MARK = "▶";
// The snake's two halves: the head, its first SNAKE_HEAD cells, in heavy line
// characters, and the rest of its length in light dashes. A corner in the tail
// keeps its light corner, since there is no dashed corner. Every character is
// one column wide in Cascadia Mono, the captain's font.
export const SNAKE_HEAD = 2;
export const HEAVY = new Map([["─", "━"], ["│", "┃"], ["┌", "┏"], ["┐", "┓"], ["└", "┗"], ["┘", "┛"]]);
export const DASHED = new Map([["─", "╌"], ["│", "┆"]]);

// THE ROW'S STAGES ARE THE RUN'S OWN. A no-mistakes build decides its own step
// list and order, and the list moves between builds: one branch recorded intent
// rebase review test document lint push pr ci under the fork's ed1a908 and
// intent rebase lint test review screenshots document push pr ci under 77b9e26.
// A fixed list here drew the second run in the first run's order and dropped
// `screenshots` entirely, and the next binary would have needed a source edit.
// So each row is laid out from its own run's steps, in the order the collector
// read them (the run's step_order), and a step this file has never heard of is
// drawn under its own name. Before a run exists the row uses the plan the
// collector verified for it (`agent.plan`: this repository, the installed
// build), and with no plan it draws only what every task has: building, and
// the push+PR box.
//
// `building` is the worker's own implementation phase - from the moment
// dispatch wrote its record until the pipeline run for that branch starts - so
// the row covers every stage of a task's life rather than beginning at the
// gate. It always comes first.
//
// push and pr fold into one box where the first of them sits. The run's own
// `ci` step is not a box: the GITHUB CI cell after the stages reports the same
// checks from GitHub itself.
const BUILDING = { key: "building", label: "building" };
const PR_SPEC = { key: "pr", label: "push+PR", folds: ["push", "pr"] };
// `rebase` is drawn as `merge`, by the captain's order of 2026-12-29: the label
// only, so the step keeps its own name everywhere it is data.
const LABELS = new Map([["document", "docs"], ["rebase", "merge"]]);
const DELIVERY = new Set(["building", "push", "pr", "ci"]);
// Whether a stage is part of the LOCAL validation pipeline, which is what a
// --local-skip or a direct-PR delivery removes: every stage a run names except
// the worker's own building phase and the delivery of the PR.
export const isLocalStage = (key) => typeof key === "string" && key !== "" && !DELIVERY.has(key);

const ownStepNames = (agent) =>
  agent?.run?.present === true && agent?.collection?.ok !== false
    ? (agent.steps ?? []).map((s) => s?.step).filter((k) => typeof k === "string" && k !== "")
    : [];

export function rowSteps(agent) {
  const own = ownStepNames(agent);
  const names = own.some((k) => k !== "building")
    ? own
    : (Array.isArray(agent?.plan) ? agent.plan : []).filter((k) => typeof k === "string" && k !== "");
  const specs = [BUILDING];
  const seen = new Set(["building", "ci"]);
  for (const k of names) {
    if (seen.has(k)) continue;
    if (k === "push" || k === "pr") {
      seen.add("push"); seen.add("pr");
      specs.push(PR_SPEC);
      continue;
    }
    seen.add(k);
    specs.push({ key: k, label: LABELS.get(k) ?? k });
  }
  if (!seen.has("pr")) specs.push(PR_SPEC);
  return specs;
}
// The stage boxes plus GITHUB CI and pre-merge.
export const cellCount = (agent) => rowSteps(agent).length + 2;
// The narrowest each box is ever drawn: a stage box, GITHUB CI, pre-merge.
// A frame with columns to spare widens them, one width per kind for the whole
// frame so the columns stay lined up (frameSizes below); between frames they
// are always these.
export const BASE_W = 9, BASE_CIW = 13, BASE_MW = 9;
let W = BASE_W;
let CIW = BASE_CIW;
let MW = BASE_MW;
// One PIPELINE block: the head, the three box rows, the TWO timer rows, the
// TWO model rows, one further detail row, a blank, and the facts row. One
// COMPACT block: the head, the state row, and one blank. scrollWindow() below derives the frame from these two numbers, so a
// row added to either builder has to be added here in the same edit or the
// frame runs past the bottom of the terminal.
//
// The timer is two rows because the two states the captain actually watches -
// a step that is running, and one parked on its findings - each have a word to
// say AND a time to say it for, and neither fits beside the other in a
// nine-column cell. The second row is drawn unconditionally, blank where a cell
// has no time, so the frame height does not depend on which states happen to be
// on screen.
//
// Two further rows carry WHICH MODEL is pushing the active cell through, split
// one axis per row for the reason modelLabel() states, and drawn on the same
// unconditional terms for the same reason.
// A fifth detail row follows them, blank under every step box. It exists for
// the GITHUB CI cell alone: when that cell's checks describe a head a newer run
// will replace, the captain's two plain sentences - "main moved, must retest"
// and "new branch commit, must retest" - wrap at word boundaries to two and
// three fifteen-column rows, so both together need five. Widening the cell by
// one column, the ruled alternative, still leaves them at five, because the
// second sentence's longest word pair is eighteen columns. The row is drawn
// unconditionally for the same reason every other detail row is.
// A blank row then separates those detail rows from the check tally, so the
// tally reads as the agent's summary rather than as one more per-stage line.
export const BLOCK = 12;
export const COMPACT_BLOCK = 3;

// Whether this agent has a no-mistakes pipeline to draw. The snapshot STATES
// it rather than leaving it to be inferred from the kind string, so a kind this
// renderer has never heard of still lands on the right side of the question.
// A record with the field missing keeps its boxes, because the failure that
// direction is a scout drawn too richly, and the other direction is a ship task
// silently stripped of the pipeline the view exists to show.
export const hasPipeline = (agent) => agent?.pipeline !== false;
export const blockRows = (agent) => (hasPipeline(agent) ? BLOCK : COMPACT_BLOCK);

// --- display-state model ----------------------------------------------------
//
// Motion is a claim about autonomy: it says the system is progressing WITHOUT
// the captain. It is shown only for `live`. Animating a stage that is blocked
// on the captain would tell them work is happening when the thing it waits for
// is them, and a failed stage has stopped, so neither gets motion.
//
// Every status no-mistakes can emit maps to exactly one state here. An
// unrecognised status maps to `unknown`, NEVER to `pending`: pending reads as
// "not started yet", which is a different and unearned claim.
//
// `skipped` gets its own state rather than folding into `done` or `pending`.
// A gate that was deliberately skipped is neither finished nor unreached, and
// firstmate discloses skips at merge, so the view must not hide one.
const STATE_BY_STATUS = new Map([
  ["running", "live"],
  ["fixing", "live"],
  ["awaiting_approval", "waiting"],
  ["fix_review", "waiting"],
  ["completed", "done"],
  ["failed", "failed"],
  ["cancelled", "failed"],
  ["pending", "pending"],
  ["skipped", "skipped"],
]);

export function stepState(status) {
  if (status == null || status === "") return "pending";
  return STATE_BY_STATUS.get(status) ?? "unknown";
}

// `done` is the runner's own centre green, by the captain's rule: a finished
// box is painted the colour the trail leaves behind it, so a row reads as
// green up to the box the runner is circling, white for that one, dim beyond.
// `passed` is the same token on the GITHUB CI cell, and means the checks passed
// on the head that will land; that cell's colour is its verdict and nothing
// else, so waiting on the captain's word is no longer drawn there.
// Exported because a test asserting "the failed box wears the failure colour"
// must read the slot from here rather than write an SGR code of its own down:
// a palette change the captain asks for has to move the assertion with it, not
// leave a green suite asserting the colour he replaced.
export const PAINT = {
  live: white,
  done: green,
  passed: green,
  waiting: yellow,
  failed: blue,
  pending: dim,
  skipped: blue,
  unknown: magenta,
  stopped: neutral,
  // Not a step state: no pipeline step is ever `upstream`. It is here so the
  // CI cell reaches its colour through the same table every other cell does,
  // rather than painting itself.
  upstream: lilac,
};

// --- the captain's testing skips --------------------------------------------
//
// A task dispatched with a testing skip does not run the same journey, and the
// view drew the full chain for it anyway - nine boxes, six of which were never
// going to light, leaving the captain to wonder what was stuck.
//
// WHAT EACH FLAG ACTUALLY REMOVES, from bin/fm-spawn.sh's flag contract and
// bin/fm-brief.sh's definitions of done. The two are independent and they do
// NOT both mean "skip everything before merge":
//
//   local_skip=on  The local validation pipeline is switched off, mechanically:
//                  the `no-mistakes` on the worker's PATH is a shim that
//                  explains the skip and exits. So no pipeline run exists at
//                  all, and intent, rebase, review, test, docs and lint never
//                  happen in any form. Push and PR still DO happen - the brief
//                  sends the worker straight to `git push` and `gh-axi` - so
//                  that box is not skipped, it is done by hand, and the CI
//                  behind it is real.
//   ci_skip=on     Waives the PR's expensive lint and test JOBS, by a signature
//                  CI itself verifies. It removes no local stage whatsoever;
//                  its whole effect lands in the GitHub CI cell, where the
//                  waived jobs report as skipped checks.
//
// The pre-merge cell is never skipped under either flag: it is the captain's
// word and the merge, which every flag still needs. A SIGNED ci_skip does skip
// the base's own test assertions inside it (bin/fm-pr-merge.sh's header owns
// that rule and its merge-time disclosure); the view verifies no signature on
// its refresh timer, so it does not draw that.
//
// The rule is "every local stage", which isLocalStage() above decides for any
// step a run or plan names, a build's new stage included. LOCAL_SKIP_STAGES is
// that rule applied to the fixed step columns bin/fm-timeline.sh's ledger
// carries, which mirrors it; the viewer itself draws from isLocalStage().
export const LOCAL_SKIP_STAGES = new Set(["intent", "rebase", "review", "test", "document", "lint"]);

// A `direct-PR` PROJECT never enters the pipeline at all: its delivery mode
// says the worker pushes and opens the PR itself. That removes exactly the
// stages local_skip removes, for a different reason - a delivery-mode
// consequence, not a captain-authorised testing skip - so the two share the
// drawing and are named apart in the title.
// The mode is READ from the task's own record: bin/fm-fleet-snapshot.sh takes
// `mode=` out of state/<id>.meta and the collector carries it through. It is
// never inferred from an absent run, because an absent run is also what a
// wedged worker and a pipeline that has not started yet look like.
export const isDirectPR = (agent) => agent?.mode === "direct-PR";

// A RECORD THAT REALITY REFUTES LOSES. Both reasons above say the same thing
// about the world - no validation pipeline runs for this task - so a pipeline
// run the collector actually READ for this branch is not a detail beside them,
// it is the claim being false. The row then draws the stages the run reports
// and nothing is overridden.
//
// This is the opposite of inferring the mode from an ABSENT run, which the
// comment above rightly refuses: absence is also what a wedged worker and a
// pipeline that has not started yet look like, so it says nothing. A run that
// was read, with steps on it, says something and nothing else has to be
// guessed. `collection.ok` false is excluded for the same reason: a read that
// failed observed nothing, so it refutes nothing.
//
// The captain watched the two disagree on 2026-09-16 and the record win: a task
// live on its eighth run, at the review step, drawn with intent, rebase,
// review, test, docs and lint all `skipped`, because its project ships
// direct-PR while its instructions sent it through the pipeline against another
// repository. bin/fm-spawn.sh --mode is how that dispatch now records what it
// actually is; this is what the view does about a record already written.
const ranThePipeline = (agent) =>
  agent?.run?.present === true &&
  agent?.collection?.ok !== false &&
  ownStepNames(agent).some(isLocalStage);

// What authorised the short journey this row draws, named in the title so the
// skipped cells are never a mystery. The delivery mode comes first because it
// is the reason the stages are gone; a testing skip is a separate axis and is
// named by the FLAG the captain actually passed, from the record, so the
// captain can match what is on screen against what they signed.
export function skipAuthority(agent) {
  const parts = [];
  // Not while a run of its own is on the row: the word explains stages that are
  // missing, and under a real pipeline run none of them are.
  if (isDirectPR(agent) && !ranThePipeline(agent)) parts.push("direct-PR");
  const s = skipsOf(agent);
  if (s.local) parts.push("--local-skip");
  if (s.ci) parts.push("--ci-skip");
  return parts.join(" ");
}

// Whether this agent draws any stage cell as skipped, which is what the
// header's `skipped` legend is shown for.
export const drawsSkippedStages = (agent) =>
  (isDirectPR(agent) || skipsOf(agent).local) &&
  !ranThePipeline(agent) &&
  rowSteps(agent).some((spec) => isLocalStage(spec.key));

export function skipsOf(agent) {
  return { local: agent?.skips?.local === true, ci: agent?.skips?.ci === true };
}

// The one sentence naming what this task's record says was authorised. Empty
// when it records no skip, which is every ordinary task.
//
// The halves are comma-joined rather than joined with " and " for four columns:
// with both skips and an unevaluated CI tally sharing the line, those four are
// the difference between the sentence finishing and being cut at 130 columns,
// which is an ordinary terminal width.
export function skipDisclosure(agent) {
  const s = skipsOf(agent);
  const parts = [];
  if (s.local) parts.push("local pipeline");
  if (s.ci) parts.push("CI test jobs");
  if (!parts.length) return "";
  return `captain-authorised skip: ${parts.join(", ")}`;
}

// --- who is doing the work ---------------------------------------------------
//
// The captain's own short form for a model id. Anything unrecognised is
// printed VERBATIM rather than mapped to a friendly guess: a new model id on
// screen as itself is readable, and a wrong familiar name is not.
const MODEL_SHORT = new Map([
  ["claude-opus-5", "opus 5"],
  ["claude-fable-5-1", "fable 5.1"],
  ["claude-sonnet-5", "sonnet 5"],
  ["claude-haiku-4-5-20251001", "haiku 4.5"],
]);

// Both axes are named on every render, and an axis with no machine record
// behind it is a dash - never a zero, never a blank, and never the config
// file's opinion of what would run next.
// An id the table does not list still reads short when it has the plain
// `claude-<family>-<major>[-<minor>][-<date>]` shape: `claude-opus-5-5` is
// `opus 5.5`. Anything else is still printed verbatim.
const MODEL_ID = /^claude-([a-z]+)-(\d+)(?:-(\d{1,2}))?(?:-\d{8})?$/;
export function modelShort(model) {
  if (!model) return "-";
  const known = MODEL_SHORT.get(model);
  if (known) return known;
  const m = MODEL_ID.exec(String(model));
  return m ? `${m[1]} ${m[2]}${m[3] ? `.${m[3]}` : ""}` : String(model);
}

export const effortShort = (effort) => (effort ? String(effort) : "-");

// The one-line form, for the row that has a whole line to spend. A cell does
// not: the two axes are drawn on two rows of their own there, because the
// widest pair - `fable 5.1` and `xhigh` - is fifteen columns against an
// eleven-column field, and shortening either half is exactly the mid-token cut
// this label must never make. `opus` is a different claim from `opus 5`.
export function modelLabel(model, effort) {
  return `${modelShort(model)} ${effortShort(effort)}`;
}

export const workerLabel = (agent) =>
  modelLabel(agent?.worker?.model, agent?.worker?.effort);

// Which model is pushing ONE cell through, and it is asked only of the cell
// that is currently active. A finished cell states its duration and nothing
// more: the question "which model is doing this" is about work in progress,
// and a label on every finished box would be six answers to a question nobody
// is asking beside the one that matters.
//
// `building` is the worker's own model, from the record dispatch wrote. Every
// other cell is the model the PIPELINE launched for that step, which the
// collector attributes from the run's own session transcripts. Neither is ever
// inferred from the other: the worker and the gate agents are separate agents
// and routinely run on different models.
export function stepModel(agent, spec) {
  if (spec.key === "building") return agent?.worker ?? null;
  const keys = spec.folds ?? [spec.key];
  return (agent?.active_steps ?? []).find((a) => keys.includes(a?.step)) ?? null;
}

export function dur(ms) {
  if (ms == null) return "";
  if (ms < 1000) return `${ms}ms`;
  const s = ms / 1000;
  if (s < 60) return `${s.toFixed(1)}s`;
  const m = Math.floor(s / 60);
  const r = Math.round(s % 60);
  if (m < 60) return `${m}m${String(r).padStart(2, "0")}s`;
  return `${Math.floor(m / 60)}h${String(m % 60).padStart(2, "0")}m`;
}

// The ellipsis is ONE column wide, on purpose. A three-dot "..." costs three of
// the columns it is trying to buy back, and in a 15-column cell that is a fifth
// of the value.
const ELLIPSIS = "…";

// Shorten to `w` columns VISIBLY, and say so. A cell that quietly drops its
// tail produced the captain's `11/11 - your wo`: unreadable, and indis-
// tinguishable from a value that really is that short. Nothing in this frame
// may cut text without leaving the mark that says it was cut.
//
// Callers must still choose text that fits. This is the floor under them, not
// the layout: an ellipsis is a deliberate shortening, which is better than a
// silent one and worse than a phrase that fits.
export function fit(s, w) {
  const str = String(s ?? "");
  if (!Number.isFinite(w) || w <= 0) return "";
  if (str.length <= w) return str;
  if (w === 1) return ELLIPSIS;
  return str.slice(0, w - 1) + ELLIPSIS;
}

function pad(s, w) {
  const t = fit(s, w);
  if (t.length >= w) return t;
  const left = Math.floor((w - t.length) / 2);
  return " ".repeat(left) + t + " ".repeat(w - t.length - left);
}

// The detail rows under a box read as a left-hand column, not as four centred
// captions: the eye follows one vertical edge down the stage rather than a
// ragged middle. Same width as pad(), so a cell still occupies exactly its own
// columns and neighbours cannot collide.
function padLeft(s, w) {
  const t = fit(s, w);
  return t.length >= w ? t : t + " ".repeat(w - t.length);
}

const ANSI = /\x1b\[[0-9;]*m/g;
// Sticky, and deliberately its own object: it carries a mutable lastIndex, and
// sharing that with the global ANSI above would couple two scanners through
// one piece of hidden state for no gain.
const ANSI_AT = /\x1b\[[0-9;]*m/y;
export const visLen = (s) => s.replace(ANSI, "").length;

// Cut a coloured line to `cols` VISIBLE columns. Escape sequences are zero
// width and must survive the cut, and a cut that lands mid-colour has to close
// it or the colour bleeds across the rest of the terminal line.
//
// This is the last line of defence, not the layout: a line that reaches here
// over-wide has already lost. It matters because a single over-wide line
// WRAPS, and a wrapped line desynchronises every absolute cursor address in
// the diff repaint below - which is how the shipped version produced both
// half-drawn boxes on the right and an orphaned row of durations under the
// header.
//
// A line it does cut ends in the ellipsis, in the last visible column, for the
// same reason fit() does: a free-text line - an agent id, a project, a refresh
// error - that simply stops mid-word reads as a rendering fault rather than as
// a line too long for the terminal.
export function clip(line, cols) {
  if (!Number.isFinite(cols) || cols <= 0) return line;
  if (visLen(line) <= cols) return line;
  const keep = Math.max(0, Math.floor(cols) - 1);
  let out = "";
  let vis = 0;
  let i = 0;
  while (i < line.length && vis < keep) {
    ANSI_AT.lastIndex = i;
    const m = ANSI_AT.exec(line);
    if (m) {
      out += m[0];
      i = ANSI_AT.lastIndex;
      continue;
    }
    out += line[i];
    vis++;
    i++;
  }
  return out + ELLIPSIS + R;
}

// Border cells of a 3-row box, clockwise from the top-left, so a marching
// highlight can walk them in order.
function perimeter(w) {
  const cells = [];
  for (let c = 0; c < w + 2; c++) cells.push(`0,${c}`);
  cells.push(`1,${w + 1}`);
  for (let c = w + 1; c >= 0; c--) cells.push(`2,${c}`);
  cells.push("1,0");
  return cells;
}

// ONE renderer for step boxes, the CI container, and pre-merge, so they cannot
// drift apart in how they signal the same thing.
function box(label, state, width, opts = {}) {
  const {
    dashed = false, badge = false, timer = "", timer2 = "",
    who = "", model = "", effort = "", anim = 0, band = null, tone = null,
  } = opts;
  if (needs) {
    const k = label === "GITHUB CI" ? "ci" : label === "pre-merge" ? "pre" : "step";
    needs[k] = Math.max(needs[k], String(label).length,
      String(timer).length - 2, String(timer2).length - 2);
  }
  const base = tone?.paint ?? PAINT[state] ?? dim;
  const [tl, tr, bl, br, hz, vt] = dashed
    ? ["+", "+", "+", "+", "-", ":"]
    : ["┌", "┐", "└", "┘", "─", "│"];

  const grid = [
    (tl + hz.repeat(width) + tr).split(""),
    (vt + pad(label, width) + vt).split(""),
    (bl + hz.repeat(width) + br).split(""),
  ];
  if (badge) grid[0][width] = "*";

  // A live box carries the green band, and a box handed `band` carries that
  // band instead whatever its state, which is how the purple catch-up band
  // rides a box that is otherwise finished.
  const trail = band ?? (state === "live" ? tone?.tail ?? TAIL : null);
  if (trail) grid[0][width] = BAND_MARK;
  const hi = new Map();
  if (trail) {
    const per = perimeter(width);
    const head = anim % per.length;
    trail.forEach((fn, i) => hi.set(per[(head - i + per.length) % per.length], fn));
  }

  // The snake (the captain's order of 2026-12-29): on a solid border the band's
  // head is drawn in heavy line characters and its tail breaks up into light
  // dashes, the way it looks running round the dashed GITHUB CI box. Only the
  // cells the band covers change, so a box at rest keeps today's border, and
  // the dashed box keeps its own characters.
  if (trail && !dashed) {
    const per = perimeter(width);
    const head = anim % per.length;
    trail.forEach((_, i) => {
      const [r, c] = per[(head - i + per.length) % per.length].split(",").map(Number);
      const ch = grid[r][c];
      if (ch === BAND_MARK) return;
      grid[r][c] = (i < SNAKE_HEAD ? HEAVY : DASHED).get(ch) ?? ch;
    });
  }
  const row = (r) =>
    grid[r].map((ch, c) => (hi.get(`${r},${c}`) ?? base)(ch)).join("");

  return {
    top: row(0), mid: row(1), bot: row(2),
    timer: padLeft(timer, width + 2), timer2: padLeft(timer2, width + 2),
    // Who, model and effort stay raw text here: agentBlock lays them out, so a
    // name wider than its cell can use the free gutter to its right.
    who, model, effort,
  };
}

// --- horizontal layout ------------------------------------------------------
//
// Nine cells at their full spacing need 143 columns. The shipped renderer drew
// all 143 whatever `--cols` said, so on the captain's terminal the tail of
// every row wrapped onto the row below and the right-hand column arrived as
// fragments. A frame must fit the terminal it is drawn on.
//
// Two levers, in order, because losing a stage is worse than losing whitespace:
//   1. tighten the arrow gutter (5 -> 3 -> 1) until all nine cells fit;
//   2. only if even the tightest spacing overflows, show a contiguous WINDOW of
//      cells and say so in the header.
// Either way every cell that is drawn is drawn whole. There is no third option
// where a box is cut in half.
const GAPS = [5, 3, 1];
// The longest an arrow grows on a wide terminal, and the widest a box grows to
// fit its own text. Past them the spare columns stay empty: a row spread
// across a 400-column window is harder to read than one that stops.
export const MAX_GAP = 12;
export const MAX_BOX = 24;

// While set, box() records the width each kind of box needs to show its label
// and timers whole; frameSizes() sets it for one measuring pass.
let needs = null;

// The box widths and arrow length for one frame, using the width the terminal
// has, in the captain's order (2026-12-29): first every box grows until no
// label or timer under it is cut, then the arrows lengthen evenly toward the
// right edge, up to MAX_GAP. A terminal with no room to spare at today's
// widest spacing gets today's sizes exactly, so a narrow frame is unchanged.
export function frameSizes(agents, cols, build) {
  const base = { W: BASE_W, CIW: BASE_CIW, MW: BASE_MW, gap: GAPS[0] };
  const pipes = agents.filter(hasPipeline);
  if (pipes.length === 0) return base;
  const need = { step: 0, ci: 0, pre: 0 };
  needs = need;
  try { for (const a of pipes) build(a); } finally { needs = null; }
  const steps = Math.max(...pipes.map((a) => rowSteps(a).length));
  const avail = Math.floor(cols) - INDENT;
  // Every row is at most `steps` stage boxes plus GITHUB CI and pre-merge, and
  // the PR's gutter is never narrower than its label.
  const total = (z) => steps * (z.W + 2) + z.CIW + 2 + z.MW + 2 +
    (steps + 1) * z.gap + Math.max(0, PR_LABEL_W - z.gap);
  const z = { ...base };
  if (total(z) > avail) return base;
  const want = {
    W: Math.min(MAX_BOX, need.step), CIW: Math.min(MAX_BOX, need.ci), MW: Math.min(MAX_BOX, need.pre),
  };
  for (let grew = true; grew;) {
    grew = false;
    for (const k of ["W", "CIW", "MW"]) {
      if (z[k] >= want[k]) continue;
      z[k]++;
      if (total(z) > avail) z[k]--; else grew = true;
    }
  }
  while (z.gap < MAX_GAP && total({ ...z, gap: z.gap + 1 }) <= avail) z.gap++;
  return z;
}

// Draws with a frame's sizes in force and puts the base widths back after,
// so nothing outside render() ever sees a frame's widths.
function withSizes(z, fn) {
  [W, CIW, MW] = [z.W, z.CIW, z.MW];
  try { return fn(); } finally { [W, CIW, MW] = [BASE_W, BASE_CIW, BASE_MW]; }
}
// A row's SHAPE: the width of every cell, left to right, and which gutter the
// PR number rides. It comes from the row's own stages, so two rows from two
// builds each lay out their own cells. Exported so a test addresses a cell by
// the renderer's own arithmetic rather than by a column copied out of a frame.
export function rowShape(agent) {
  const steps = rowSteps(agent);
  const pr = steps.findIndex((s) => s.key === "pr");
  return {
    widths: [...steps.map(() => W + 2), CIW + 2, MW + 2],
    // The gutter LEAVING push+PR, wherever that box sits in this row.
    prConnector: pr + 1,
    // The two cells that are ABOUT the PR rather than about the worker: the
    // box that pushed it and the box reporting its checks.
    prCells: new Set([pr, steps.length]),
  };
}
const INDENT = 2;

// The PR number is drawn under the arrow leaving push+PR, so that ONE gutter is
// never narrower than the label it carries. Five columns holds `#9999`; a wider
// number is clipped there rather than allowed to widen the gutter, because a
// gutter whose width came from a value would put two agents' cells in different
// columns on the same frame. The widest ordinary spacing is already five, so at
// full width nothing moves at all.
const PR_LABEL_W = 5;
export const isPRCell = (agent, cell) => rowShape(agent).prCells.has(cell);
// The width of the gutter drawn BEFORE cell `i` of a row of this shape.
export const gutterWidth = (i, gap, shape) =>
  (i === shape.prConnector ? Math.max(gap, PR_LABEL_W) : gap);

const span = (shape, first, count, gap) => {
  let total = 0;
  for (let i = first; i < first + count; i++) {
    total += shape.widths[i] + (i > first ? gutterWidth(i, gap, shape) : 0);
  }
  return total;
};

// `maxGap` lets every row on one frame share the spacing the widest row can
// afford, so a short row does not spread out and put its cells in other
// columns than a long row's above it.
export function layout(cols, focus = 0, shape = rowShape({}), maxGap = GAPS[0]) {
  const avail = Math.max(1, Math.floor(cols) - INDENT);
  const n = shape.widths.length;

  for (const gap of maxGap > GAPS[0] ? [maxGap, ...GAPS] : GAPS) {
    if (gap > maxGap) continue;
    const total = span(shape, 0, n, gap);
    if (total <= avail) return { gap, first: 0, count: n, width: INDENT + total, n };
  }

  const gap = GAPS[GAPS.length - 1];
  const fitFrom = (first) => {
    let used = 0;
    let count = 0;
    for (let i = first; i < n; i++) {
      const add = (count === 0 ? 0 : gutterWidth(i, gap, shape)) + shape.widths[i];
      if (used + add > avail) break;
      used += add;
      count++;
    }
    // A terminal too narrow for even one cell still gets one whole cell and
    // lets clip() take the overflow, because half a box is not information.
    return count > 0 ? { count, used } : { count: 1, used: shape.widths[first] };
  };

  const want = Math.max(0, Math.min(n - 1, Math.floor(focus)));
  let first = 0;
  for (;;) {
    const f = fitFrom(first);
    if (want < first + f.count || first >= n - 1) {
      return { gap, first, count: f.count, width: INDENT + f.used, n };
    }
    first++;
  }
}

// A run whose worker is gone cannot be reported as live, however the database
// still describes it. Nothing updates a dead run's row, so it stays `running`
// forever; drawing motion there would animate a pipeline that stopped days ago.
function liveIsCredible(agent) {
  return agent.endpoint_alive !== false;
}

function stepFor(agent, spec) {
  const byKey = new Map((agent.steps ?? []).map((s) => [s.step, s]));
  if (!spec.folds) return byKey.get(spec.key);
  // push and pr are folded into one box: both are seconds and neither is a
  // gate. The fold shows the least-advanced of the two, so the box cannot
  // claim completion while half of it is still pending.
  const parts = spec.folds.map((k) => byKey.get(k)).filter(Boolean);
  if (parts.length === 0) return undefined;
  const rank = { failed: 0, unknown: 1, waiting: 2, live: 3, pending: 4, skipped: 5, done: 6 };
  const worst = parts.slice().sort(
    (a, b) => rank[stepState(a.status)] - rank[stepState(b.status)],
  )[0];
  return {
    ...worst,
    duration_ms: parts.reduce((t, p) => t + (p.duration_ms ?? 0), 0),
    findings: parts.reduce((t, p) => t + (p.findings ?? 0), 0),
  };
}

// What a recorded testing skip does to ONE stage box, or null when it does
// nothing to it. Read from the task's own state/<id>.meta by the collector, so
// this never guesses from a status log, a brief, or the absence of a run.
// How long the worker has been reworking its own PR, as the marker that rides
// under the push+PR box, or "" when it is not.
//
// The collector states this rather than the renderer deriving it: it is claimed
// only on a recorded PR, no pipeline run to own the work instead, and a worker
// still there, and this view performs no outside reads of its own. A gone
// worker leaves the line blank rather than counting time against nobody.
//
// The captain's ruling, 2026-09-15: the old caption, `rework <dur>` in
// `dur()`'s own seconds-precise shape, arrived at the cell as `rework 2m3…` -
// he could not tell what it meant. Two changes. The word is plain: `since PR`
// says what the clock is timing, where `rework` needed the box label above it
// to make sense of. And the duration is rounded to the coarsest two units that
// still say something - hours-and-minutes once the count reaches an hour,
// otherwise bare minutes, otherwise bare seconds - because the cell this rides
// under is nine columns wide plus its border, and seconds-of-minutes precision
// is not free at that width whatever the word count wanted.
//
// `since PR` alone is 8 columns and this box is never narrower than 9, so it
// always fits; the duration is appended only when the WHOLE caption still
// fits the cell, and dropped rather than cut short when it does not - an
// ellipsis mid-duration is exactly the illegible cell this replaces.
function sincePRDuration(ms) {
  const totalSec = Math.round(ms / 1000);
  const h = Math.floor(totalSec / 3600);
  const m = Math.floor((totalSec % 3600) / 60);
  const s = totalSec % 60;
  if (h > 0) return `${h}h${String(m).padStart(2, "0")}m`;
  if (m > 0) return `${m}m`;
  return `${s}s`;
}

function reworkFor(agent) {
  const ms = agent?.rework?.active_ms;
  if (typeof ms !== "number") return "";
  const bare = "since PR";
  const full = `${bare} ${sincePRDuration(ms)}`;
  return full.length <= W + 2 ? full : bare;
}

function skipOverride(agent, spec) {
  if (!skipsOf(agent).local && !isDirectPR(agent)) return null;
  // Every branch below, `by hand` included: a run that pushed and opened the PR
  // itself did not do it by hand either.
  if (ranThePipeline(agent)) return null;
  if (isLocalStage(spec.key)) return { state: "skipped", timer: "skipped" };
  if (spec.key === "pr") {
    // The pipeline did not push or open this PR, but somebody did: the brief
    // sends a local-skip worker straight to `git push` and `gh-axi`. Drawing
    // this box as skipped would contradict the live CI cell one step to its
    // right, so it reports the hand-run delivery it actually is, and the
    // recorded PR link is what says it has happened.
    //
    // The work AFTER that PR - answering review, which on a `direct-PR` project
    // is the whole of the rest of the task's life - rides the box's second line
    // as a marker rather than a stage of its own. It belongs here because it is
    // this box's own aftermath, and a column would have said the row grew a
    // stage the pipeline does not have.
    //
    // A PR the worker REPORTED that nothing could verify is neither: the
    // collector carries it as `pr.reported` only when GitHub could not confirm
    // it is this task's own, so the box says it was reported and not confirmed.
    if (reportedOnly(agent)) {
      return { state: "unknown", timer: "reported", timer2: "unverified" };
    }
    return {
      state: agent.pr?.url ? "done" : "pending",
      timer: "by hand",
      timer2: reworkFor(agent),
    };
  }
  return null;
}

// How long a LIVE step has been running, in milliseconds, or null when the run
// does not state it. The collector owns this read - a running step's steps[]
// duration_ms is 0 until it ends, so the tool's own active_steps row is the
// only elapsed there is - and this renderer only picks the row that belongs to
// the box being drawn. A folded box takes whichever of its halves is active.
function activeMs(agent, spec) {
  const keys = spec.folds ?? [spec.key];
  const hit = (agent.active_steps ?? []).find((a) => keys.includes(a?.step));
  return typeof hit?.active_ms === "number" ? hit.active_ms : null;
}

// Who runs each stage, and on which model and effort: the three lines under
// every box after its time, for every stage rather than only the active one
// (the captain's final layout, 2026-12-29). The names are his where he named
// them - crewmate, reviewer, reviewer-council, ui-checker, docs-controller -
// and filled in to match for the rest:
//   building     crewmate, on the worker's own recorded model and effort
//   intent       intent-controller
//   merge        crewmate, conflict or not, with no model under it
//   lint, test   deterministic (the captain's word for code doing the step)
//   review       reviewer when one agent reviews, reviewer-council when
//                several do, as the run's own records say; reviewing, with
//                no model, while they do not say which
//   screenshots  ui-checker
//   docs         docs-controller
//   push+PR      crewmate, on the worker's own model, because the crewmate
//                writes the PR text; pr-writer, on its own model, only for a
//                run whose own records show no-mistakes' agent wrote it
//   GITHUB CI    GitHub (drawn by ciBox)
// A stage this view does not know is `agent`. `deterministic`, `GitHub` and merge have
// no model or effort. A no-mistakes agent's model, effort and review mode come
// from the run's own records as the collector read them (`agent.stage_agents`:
// its step_agents table, else its finished agent_invocations), else, for a
// stage still running, from the transcript attribution in `active_steps`;
// never from a guess, so an agent stage with none shows a dash for its model
// and no effort. A stage that has not run yet names who will run it, dimmed,
// with no model; a skipped stage names nobody, because its time line already
// says `skipped`.
const STAGE_WHO = new Map([
  ["building", "crewmate"], ["intent", "intent-controller"], ["rebase", "crewmate"],
  ["lint", "deterministic"], ["test", "deterministic"], ["review", "reviewer"],
  ["screenshots", "ui-checker"], ["document", "docs-controller"], ["pr", "crewmate"],
]);
// The shorter spelling used ONLY where a cell and the gutter beside it are too
// narrow for the full name, so a name is never cut off mid-word.
export const WHO_SHORT = new Map([
  ["reviewer-council", "council"], ["docs-controller", "docs-ctrl"],
  ["intent-controller", "intent-ctrl"], ["ui-checker", "ui-check"],
]);
export function stageWho(agent, spec, state) {
  const none = { who: "", model: "", effort: "", later: false };
  if (state === "skipped") return none;
  const later = state === "pending";
  const rec = agent?.stage_agents ?? {};
  const keys = spec.folds ?? [spec.key];
  const who = STAGE_WHO.get(spec.key) ?? "agent";
  if (later) return { who, model: "", effort: "", later: true };
  if (who === "deterministic" || spec.key === "rebase") return { who, model: "", effort: "", later: false };
  const byPRWriter = spec.key === "pr" && keys.some((k) => rec[k]);
  if (spec.key === "building" || (spec.key === "pr" && !byPRWriter)) {
    const w = agent?.worker ?? {};
    return { who, model: modelShort(w.model), effort: effortShort(w.effort), later: false };
  }
  if (spec.key === "review") {
    const mode = rec.review?.mode;
    if (mode !== "single" && mode !== "council") return { who: "reviewing", model: "", effort: "", later: false };
  }
  const named = (mode) => (spec.key === "review" ? (mode === "council" ? "reviewer-council" : "reviewer")
    : spec.key === "pr" ? "pr-writer" : who);
  const pick = (f) => keys.map((k) => rec[k]?.[f]).find((v) => typeof v === "string" && v !== "");
  const live = stepModel(agent, spec);
  const model = pick("model") || (live && live.model) || "";
  const effort = pick("effort") || (live && live.effort ? String(live.effort) : "");
  return { who: named(rec.review?.mode), model: modelShort(model), effort, later: false };
}

// The role name's colour, by the captain's rule (2026-12-29): purple when an
// LLM does the step, green when code does, and the same colour dimmed for a
// stage that has not run yet. Only the name takes it; model and effort keep
// cyan and dim, never one of this view's alarm slots.
// GitHub is the exception, PINK, by his ruling of the same day: his palette is
// Gruvbox Dark, whose own pink is terminal slot 95 (bright magenta, #d3869b
// there), so that slot it is - never 94, which his screenshots show as the blue
// `skipped` wears. Slot 95 is also this view's unknown colour; it is used here
// only for the role NAME, where nothing is ever unknown. The GITHUB CI box
// itself keeps its status colours.
const CODE_ROLES = new Set(["deterministic"]);
const dimPurple = (t) => sgr(`2;${PURPLE_CODE}`)(t);
const dimGreen = sgr("2;92");
const PINK_CODE = "95";
const pink = sgr(PINK_CODE);
const dimPink = sgr(`2;${PINK_CODE}`);
export function rolePaint(name, later) {
  if (name === "GitHub") return later ? dimPink : pink;
  const code = CODE_ROLES.has(name);
  if (later) return code ? dimGreen : dimPurple;
  return code ? green : purple;
}
function underRows(w) {
  return {
    who: [w.who, rolePaint(w.who, w.later)],
    model: [w.model, cyan],
    effort: [w.effort, dim],
  };
}

function stepBox(agent, spec, anim, band = null) {
  // The skip is checked BEFORE the unreadable case, because it does not depend
  // on the pipeline read at all: it comes from the task's own record, and under
  // local_skip there is no pipeline run for that read to have failed on. A
  // failed read leaves the stage unknown; a recorded skip leaves it skipped,
  // whatever the read did.
  const forced = skipOverride(agent, spec);
  if (forced) {
    // A PR opened by hand was opened by the crewmate.
    const hand = spec.key === "pr" && forced.timer === "by hand"
      ? stageWho(agent, BUILDING, "done") : stageWho(agent, spec, "skipped");
    const tone = roleTone(forced.state, hand.who);
    const b = box(spec.label, forced.state, W, {
      timer: forced.timer,
      timer2: forced.timer2 ?? "",
      ...underRows(hand),
      band, anim, tone,
    });
    // The marker is dim whatever the box's own state is: it reports work still
    // going on, not a verdict on the stage above it.
    return { ...b, state: forced.state, doer: hand.who, timer: (tone?.paint ?? PAINT[forced.state] ?? dim)(b.timer), timer2: dim(b.timer2) };
  }
  if (agent.collection?.ok === false) {
    return { ...box(spec.label, "unknown", W, { timer: "?" }), state: "unknown" };
  }
  const st = stepFor(agent, spec);
  let state = stepState(st?.status ?? "pending");
  if (state === "live" && !liveIsCredible(agent)) state = "unknown";
  // The step a no-mistakes restart cut off did not fail: nothing was wrong with
  // the code, so it is drawn stopped, in no verdict colour.
  if (state === "failed" && restartStopped(agent)) state = "stopped";

  let timer = "";
  if (state === "failed") timer = "FAIL";
  else if (state === "stopped") timer = "stopped";
  // A review parked on its own reviewer's questions is not parked on findings
  // somebody has to fix: it is waiting on the captain's answers, which is a
  // different thing to do about it. The collector states which park it is.
  else if (state === "waiting" && st?.step === "review" && agent.run?.waiting_on === "answers")
    timer = agent.run?.open_questions ? `${agent.run.open_questions} ask` : "answers";
  else if (state === "waiting") timer = st?.findings ? `${st.findings} find` : "parked";
  // A running step states its elapsed time on the first line: the moving band
  // already says it is running, so the word that used to sit here is gone.
  else if (state === "live") timer = dur(activeMs(agent, spec));
  else if (state === "done") timer = dur(st?.duration_ms);
  else if (state === "skipped") timer = "skipped";
  // A building phase the collector cannot call ended or not, because the
  // worker reported a PR nothing could verify, is a question, not a stale run.
  else if (state === "unknown") timer = st && !(spec.key === "building" && reportedOnly(agent)) ? "stale" : "?";

  // The second line says how long a parked step's word has been true. A running
  // step's time is already on the first line, and a finished step states its
  // own duration there too.
  let timer2 = "";
  if (state === "waiting") timer2 = st?.duration_ms ? dur(st.duration_ms) : "";

  // Who runs this stage and on which model, on the two rows below the timers,
  // for every stage rather than only the active one (the captain's order of
  // 2026-12-29). stageWho() owns the words and where each model comes from.
  const who = stageWho(agent, spec, state);
  const tone = roleTone(state, who.who);
  const b = box(spec.label, state, W, { timer, timer2, ...underRows(who), anim, band, tone });
  const paint = tone?.paint ?? PAINT[state] ?? dim;
  return {
    ...b, state, doer: who.who,
    timer: timer ? paint(b.timer) : b.timer,
    timer2: timer2 ? paint(b.timer2) : b.timer2,
  };
}

// CI green does NOT mean ready to merge: the pre-merge gate only runs when a
// merge is attempted. So a fully green run parks HERE, amber, asking for the
// captain's word, rather than advancing into a stage nothing has started.
//
// `failed` here excludes the ONE check bin/fm-pr-merge.sh excuses, because the
// collector already moved it into its own class through that gate's own owner.
// That is the whole of the defect this cell used to carry: firstmate ships
// direct-PR, so `PR must be raised via no-mistakes` fails on every one of its
// PRs by construction, and this box painted a permanent red `10/11 FAIL` over
// PRs the merge gate would have taken. An indicator that is red whatever
// happens is an indicator nobody reads.
//
// One function decides what this cell means, and the header's "ready to merge"
// count reads the SAME one, so a PR the cell parks on cannot be counted ready
// in the line above it.
export function ciVerdict(agent) {
  const ci = agent.ci;
  if (!ci || ci.collection?.ok === false) return agent.pr?.url || reportedOnly(agent) ? "unread" : "none";
  // The worker's copy is ahead of the PR - it is merging main in, has merged it
  // and not pushed, or holds commits the PR does not - so these checks describe
  // the version before that, whatever they say.
  if (catchUpHolds(agent)) return "old-version";
  const { total = 0, failed = 0, pending = 0, excused = 0 } = ci;
  // A failure is this cell's VERDICT only once there is nothing left to hear
  // from. While checks on this same head are still running, the run has not
  // finished and `N/N FAIL` is a final-sounding claim about a thing that is
  // still happening - which is exactly what the captain reported on
  // 2026-09-24: "the whole time we are progressing it just says FAIL and is
  // red instead of showing the runner bar".
  //
  // Measured on kunchenguid/no-mistakes PR 1104, head ca88ebd, that day. The
  // rollup carried no stale head and no excusable check: `Greptile Review`
  // completed FAILURE at 10:09:48 while `test (windows-steps)` ran until
  // 10:24:31, so for fifteen minutes the cell reported a finished failure
  // beside a counter that was still climbing. Both facts are true, and the
  // cell now says both: it keeps the runner band and the counter, and states
  // the failure in its own words on a row of its own.
  if (failed > 0) return pending > 0 ? "running-failed" : "failed";
  // A rollup that was READ and holds nothing is a recorded PR with no checks,
  // never "not reached": PR 139 shipped with [skip ci] under a signed CI skip
  // and the cell drew dim beside a PR that was open (2026-11-24).
  if (total === 0) return agent.pr?.url ? "no-checks" : "none";
  // An excused check is an authorized RED, not evidence that anything ran, so
  // bin/fm-pr-merge.sh subtracts it before asking whether this PR reported any
  // checks at all - and refuses a PR whose only entries were excused exactly
  // like one that reported none. Nothing here may be readier than that gate.
  if (total - excused === 0) return "nothing-ran";
  // Checks on a head that a newer run will replace are not this PR's verdict,
  // whether they passed or are still running: the push at the end of that run
  // re-runs them. The collector states the comparison (`ci.superseded`, an
  // object when the checked head is not the run's head and the run is past its
  // rebase); this only reads it, so a green here can never outrun the facts.
  if (ci.superseded && typeof ci.superseded === "object") return "superseded";
  if (pending > 0) return "running";
  return "ready";
}

// The captain's own sentences for a CI cell whose checks describe a head a
// newer run will replace, wrapped at word boundaries to the cell's rows. The
// words are never shortened: a word that does not fit its row starts the next.
export function wrapWords(text, width) {
  const lines = [];
  let cur = "";
  for (const w of String(text).split(/\s+/).filter(Boolean)) {
    if (!cur) cur = w;
    else if (cur.length + 1 + w.length <= width) cur += ` ${w}`;
    else { lines.push(cur); cur = w; }
  }
  if (cur) lines.push(cur);
  return lines;
}

// Why, in two fifteen-column rows, the captain's order: main moved first, new
// commits second, both when both hold. When the heads differ but the collector
// could not read why, the cell still says what is certain - the branch changed
// - so the yellow is never left unexplained. Two rows, because the rows below
// them now say who runs the cell (2026-12-29), so the captain's longer
// sentences were shortened to fit them.
export function supersededLines(sup) {
  if (sup?.main_moved && sup?.new_commits) return ["main moved, new", "commit, retest"];
  if (sup?.main_moved) return ["main moved,", "must retest"];
  if (sup?.new_commits) return ["new branch", "commit, retest"];
  return ["branch changed,", "must retest"];
}

const shortSha = (s) => (typeof s === "string" && /^[0-9a-f]{7,}$/i.test(s) ? s.slice(0, 7) : "");

// The commit the checks actually ran on, for the facts line. It is stated
// whenever the collector read it, so the superseded cell's sha lives here in
// full width rather than crowding the sentences above.
export function ciCommit(agent) {
  const head = shortSha(agent?.ci?.head);
  return head ? `checks ran on commit ${head}` : "";
}

// GITHUB CI is GitHub's, so its who row says so on every frame - dimmed before
// there is a PR for it to check - and its model row stays blank. Every text the
// cell has is on its two timer rows.
function ciBox(agent, anim, band = null) {
  const c = ciCell(agent, anim, band);
  return { model: ["", cyan], ...c, who: ["GitHub", rolePaint("GitHub", ciVerdict(agent) === "none")], effort: ["", dim] };
}

function ciCell(agent, anim, band = null) {
  const ci = agent.ci;
  const { passed = 0, total = 0, failed = 0 } = ci ?? {};
  // Checks for the version before the worker's own copy. Neutral border, the
  // words in purple, and the tally kept beneath them: this cell is saying the
  // checks are about the old version, not replacing what it knows of them.
  if (ciVerdict(agent) === "old-version") {
    const tally = total ? `${passed}/${total} passed` : "no checks";
    const b = box("GITHUB CI", "pending", CIW, {
      dashed: true, timer: "for old version", timer2: tally, band, anim,
    });
    // In `by-role` the words take GitHub's pink, the colour of the band round
    // this box; `merging in main` on the head line stays purple.
    return { ...b, state: "old-version", timer: (byRole() ? pink95 : purple)(b.timer), timer2: dim(b.timer2) };
  }
  // Asked BEFORE the verdict, and only ever reached when the checks are not a
  // failure - upstreamWaitState is what guarantees that, so the invariant is
  // enforced in one place rather than re-derived here. The checks keep their
  // own count on the row below the sentence: this cell is saying who the ball
  // is with, not replacing what it knows about the PR.
  if (upstreamWaitState(agent) === "waiting") {
    // The sentence takes both timer rows, so the tally it keeps rides the row
    // under GitHub, which no model ever fills for this cell.
    const [l1 = "", l2 = ""] = wrapWords("action needed from upstream", CIW + 2);
    const tally = total ? `${passed}/${total} passed` : "";
    const b = box("GITHUB CI", "upstream", CIW, {
      dashed: true, timer: l1, timer2: l2, model: [tally, green],
    });
    return {
      ...b,
      state: "upstream",
      timer: lilac(b.timer),
      timer2: l2 ? lilac(b.timer2) : b.timer2,
    };
  }
  switch (ciVerdict(agent)) {
    // No PR yet is a real "not reached". Having a PR whose checks were not
    // collected is NOT: drawing it dim would claim CI has not started when the
    // truth is that nobody looked.
    case "none":
      return box("GITHUB CI", "pending", CIW, { dashed: true });
    case "unread": {
      const b = box("GITHUB CI", "unknown", CIW, { dashed: true, timer: "not read" });
      return { ...b, timer: magenta(b.timer) };
    }
    case "failed": {
      const b = box("GITHUB CI", "failed", CIW, { dashed: true, timer: `${passed}/${total} FAIL` });
      return { ...b, timer: PAINT.failed(b.timer) };
    }
    case "running":
    case "running-failed": {
      const state = liveIsCredible(agent) ? "live" : "unknown";
      // CI is the pipeline's longest wait, so it counts up exactly like the
      // step boxes beside it, through the same one owner of the active row so
      // the two cannot drift. Only the credibly live case gets a second line: a
      // cell drawn `unknown` because its worker is gone is not counting, and an
      // elapsed under a state that is not counting would be a lie.
      // The elapsed rides the count on the first line, where the word
      // `running` used to be: the moving band already says it is running.
      const elapsed = state === "live" ? dur(activeMs(agent, { key: "ci" })) : "";
      // A check that has already gone red while its siblings are still running
      // is stated here rather than promoted to the box's verdict. Hiding it
      // until the run finishes would cost the captain the fifteen minutes he
      // could have spent fixing it; drawing the whole cell red would be the
      // finished-failure claim this branch exists to stop making. `12 fail so
      // far` is 14 columns inside the 15-column detail row, so the count never
      // needs shortening.
      const failing = failed > 0 ? `${failed} fail so far` : "";
      const tone = roleTone(state, "GitHub");
      const b = box("GITHUB CI", state, CIW, {
        dashed: true, tone,
        // With no elapsed to state - no pipeline run is timing it - a live
        // cell says `running`, the captain's own picture for a task whose
        // local skip leaves GitHub as the only check (2026-12-29); a cell whose
        // worker is gone is not counting, so it says only how far it got.
        timer: elapsed ? `${passed}/${total}  ${elapsed}`
          : state === "live" ? `${passed}/${total} running` : `${passed}/${total} so far`,
        timer2: failing,
        anim,
      });
      const paint = tone?.paint ?? PAINT[state] ?? dim;
      return {
        ...b,
        timer: paint(b.timer),
        timer2: failing ? PAINT.failed(b.timer2) : b.timer2,
      };
    }
    case "no-checks":
    case "nothing-ran": {
      const word = ciVerdict(agent) === "no-checks" ? "no checks" : "nothing ran";
      // Absent BY DECISION - the collector found one of the merge gate's own
      // two authorities for an empty rollup - is the skipped colour with that
      // authority beneath it. Without one the gate refuses, so it stays unknown.
      const why = zeroChecksOk(agent);
      if (why) {
        const b = box("GITHUB CI", "skipped", CIW, { dashed: true, timer: word, timer2: why });
        return { ...b, timer: PAINT.skipped(b.timer), timer2: PAINT.skipped(b.timer2) };
      }
      const b = box("GITHUB CI", "unknown", CIW, { dashed: true, timer: word });
      return { ...b, timer: magenta(b.timer) };
    }
    case "superseded": {
      // Yellow, and the sentences in yellow with it: the colour is the verdict
      // "passed, but not on the head that will land", and the words say why.
      const [l1 = "", l2 = ""] = supersededLines(ci.superseded);
      const b = box("GITHUB CI", "waiting", CIW, { dashed: true, timer: l1, timer2: l2 });
      return { ...b, state: "waiting", timer: yellow(b.timer), timer2: yellow(b.timer2) };
    }
    default: {
      // Every check passed on the head that will land. Green is the verdict and
      // the only thing this cell says; whether the captain has given the word
      // is a different fact and is drawn on the pre-merge box, which is the
      // gate that actually waits for it. "N/N passed" is 12 columns at
      // two-digit counts and 14 at three, inside the 15-column timer field.
      const tone = roleTone("passed", "GitHub");
      const b = box("GITHUB CI", "passed", CIW, {
        dashed: true, tone,
        timer: `${passed}/${total} passed`,
      });
      return { ...b, timer: (tone?.paint ?? green)(b.timer) };
    }
  }
}

// The complete check tally, on its own line, because a 15-column timer cannot
// hold five counts and the captain's standing rule forbids solving that by
// dropping one: every class is named on every render, zeros included, and a
// class that was never evaluated renders as a dash rather than as a 0 so
// "checked, nothing found" is never confused with "never checked".
//
// The words are spelled out rather than abbreviated to a legend, so nothing on
// screen needs a key to read. `excused` and `skipped` are separate on purpose:
// one is a red check firstmate's merge gate authorises, the other is a job
// GitHub never ran. Neither is a pass, and folding either into passing is the
// exact false-green this line exists to prevent. The total is unchanged by the
// split and every check lands in exactly one class, so the comparison against
// `gh pr checks` still holds where it always did.
export function ciTally(agent) {
  const ci = agent.ci;
  const ok = ci && ci.collection?.ok !== false;
  const cell = (n) => (ok ? String(n ?? 0) : "-");
  const counts =
    `${cell(ci?.passed)} pass  ${cell(ci?.failed)} fail  ` +
    `${cell(ci?.excused)} excused  ${cell(ci?.skipped)} skipped  ${cell(ci?.pending)} pending`;
  if (ok) return `CI ${ci.total ?? 0} checks:  ${counts}`;
  // "no PR" rather than "no PR yet": those three columns are the difference
  // between the skip sentence sharing this line finishing and being cut at 130
  // columns, and the distinction that matters here is against "not read" -
  // nobody looked - which the other branch states in full.
  //
  // "no PR" is a CLAIM, and it is only made from evidence. A task's PR reaches
  // this row from the metadata, a run, or a verified delivery report. An
  // unverified report or an unreadable run leaves its existence undecided.
  // The captain's 2026-09-15 ruling that these captions be plain English
  // applies to certainty too: say it does not know, rather than assert
  // something that may be false.
  const why = agent.pr?.url
    ? `not read: ${ci?.collection?.reason || "no reason recorded"}`
    : reportedOnly(agent)
      ? `PR reported, not verified: ${agent.pr.reported.unverified || "no reason recorded"}`
      : agent.collection?.ok === false
        ? "PR unknown: could not read this task's pipeline"
        : lookupFailed(agent)
          ? `PR unknown: ${agent.pr.lookup.reason || "GitHub could not be read"}`
          : "no PR";
  return `CI checks:  ${counts}  (${why})`;
}

// Whether this PR is still the captain's to decide, which is a DIFFERENT
// question from what its checks did: a merged PR's checks are green forever,
// and a green tally is no evidence that anything is still open. The view once
// asked only the checks, and on 2026-09-16 it drew PR 92 - merged the night
// before - as parked on the captain's word and counted it `1 ready to merge`.
//
// One function answers it, and the pre-merge cell and the header's
// "ready to merge" count both read THIS one, so a row cannot park on a decision
// the line above it has not counted, or the other way round.
//
//   merged / closed  the PR's own lifecycle, from GitHub. Terminal: there is
//                    nothing left to decide, whatever the checks say.
//   unknown          a recorded PR whose lifecycle the collector LOOKED FOR and
//                    could not read. Said plainly rather than drawn as a clean
//                    cell, because a pre-merge box with nothing in it reads as
//                    "not reached".
//   ready            every check passed on the head that will land AND GitHub
//                    reports the PR open. Only then.
//   pending          not reached: no PR, or its checks are not a pass yet.
//
// A `pr_state` that is PRESENT and empty is not the same fact as one that is
// ABSENT, and conflating them is what `?? ""` used to do here.
// Present-and-empty is the collector's own statement that it looked and got
// nothing back, which is the "unknown" above. An absent key is no claim either
// way - it comes from a document whose collector never asked the question - so
// it falls through to the checks rather than reporting a read that never
// happened as a failed one.
// The distinction is observable in hand-written documents only:
// bin/fm-crowsnest-snapshot.sh has exactly two constructors of the `ci` object and
// both always write the key, `CI_EMPTY` baking in `pr_state:""` for every
// unread reason and `ci_json` passing it explicitly, so a collected document
// can never carry an absent one.
//
// A recorded PR whose checks were not read at all - `--no-ci`, or a failed
// read - is also `unknown`: nobody knows whether it is still open, and an empty
// cell there claimed "not reached" about a PR that existed. A PR whose checks
// are running, red or superseded stays `pending`, because the CI cell beside it
// already states that wait.
// A PR with no checks counts as a pass only on one of the merge gate's own two
// authorities for an empty rollup (`ci.zero_checks_ok`), never on the bare
// flag line, so a direct-PR task pushed with [skip ci] under a signed CI skip
// asks for the captain's word like any green PR.
export const zeroChecksOk = (agent) =>
  typeof agent?.ci?.zero_checks_ok === "string" ? agent.ci.zero_checks_ok : "";

export function premergeVerdict(agent) {
  const raw = agent?.ci?.pr_state;
  const state = String(raw ?? "").toUpperCase();
  if (state === "MERGED") return "merged";
  if (state === "CLOSED") return "closed";
  const v = ciVerdict(agent);
  const clear = v === "ready" || ((v === "no-checks" || v === "nothing-ran") && zeroChecksOk(agent) !== "");
  if (!clear) return v === "unread" ? "unknown" : "pending";
  // Whether the worker's copy is level with the PR could not be read, so the
  // captain's word is not asked for on a PR that may be out of date.
  if (catchUpState(agent) === "unknown") return "unknown";
  if (state === "OPEN") return "ready";
  return raw === undefined || raw === null ? "ready" : "unknown";
}

// The final box is the pre-merge check: the base branch's own assertions run
// against this branch. It cannot show a verdict before the captain acts,
// because it does not run until a merge is attempted - so when every check has
// passed on the head that will land and the PR is still open, THIS is the box
// that parks amber and asks for the captain's word. The CI cell beside it keeps
// its verdict colour.
function premergeBox(agent) {
  switch (premergeVerdict(agent)) {
    case "ready": {
      const b = box("pre-merge", "waiting", MW, { timer: "your word" });
      return { ...b, timer: yellow(b.timer) };
    }
    // Landed. Green, and the only cell on the row that says so, because the
    // merge is what this box was waiting for.
    case "merged": {
      const b = box("pre-merge", "passed", MW, { timer: "merged" });
      return { ...b, timer: green(b.timer) };
    }
    // Closed without merging. Not a check failure and not a pass, so it gets
    // neither colour: the words say what happened and the box stays neutral.
    case "closed": {
      const b = box("pre-merge", "unknown", MW, { timer: "closed", timer2: "not merged" });
      return { ...b, timer: magenta(b.timer), timer2: magenta(b.timer2) };
    }
    case "unknown": {
      const b = box("pre-merge", "unknown", MW, { timer: "not read" });
      return { ...b, timer: magenta(b.timer) };
    }
    default:
      return box("pre-merge", "pending", MW);
  }
}

// The number the snapshot derived from the recorded PR link, which
// bin/fm-crowsnest-snapshot.sh parses through the one owner of that grammar. A task
// with no PR recorded reads as a dash, never as empty space.
export function prLabel(agent) {
  const n = agent?.pr?.number;
  if (n === null || n === undefined || n === "") return reportedOnly(agent) ? "?" : "-";
  return `#${n}`;
}

// A PR the worker reported that the collector could not verify as this task's
// own, and so is not this row's PR. Every cell that would otherwise say "no PR"
// says "reported, not verified" instead, because both claims would be false.
function reportedOnly(agent) {
  return !agent?.pr?.url && !!agent?.pr?.reported?.url;
}

// The collector asked GitHub for this task's branch PRs and got no answer, so
// whether a PR exists is not known - a different fact from GitHub confirming
// there is none (`pr.lookup.result` "none").
function lookupFailed(agent) {
  return !agent?.pr?.url && agent?.pr?.lookup?.result === "failed";
}

function missingPRMessage(agent) {
  if (reportedOnly(agent)) return "reported PR is unverified";
  if (lookupFailed(agent)) return "GitHub could not be read for this task's PR";
  return "no PR recorded for this task yet";
}

const DEFAULT_OPEN_HINT = "enter: open this worker's window";
const DEFAULT_OPEN_PR_HINT = "enter: open this PR in your browser";

// What the selected row says enter will do, which now depends on WHERE the
// stage cursor is. It has to be the truth for that exact cell: the row already
// promised on every frame what enter would do, and a promise that stopped being
// true the moment the cursor moved one cell right would be worse than the
// silence this replaced.
//
// A row with no PR recorded says so rather than advertising an action that
// would do nothing. That is the same rule the cell beneath it follows, where a
// task with no PR draws a dash instead of a blank.
// Whether enter on THIS row, with the cursor HERE, is about the PR. A worker
// with no pipeline draws none of these cells, so the stage cursor says nothing
// about its row whatever index it happens to be parked at, and enter there
// keeps meaning what it always did.
export const opensPR = (agent, cell) => hasPipeline(agent) && isPRCell(agent, cell);

export function enterHint(agent, cell, hints = {}) {
  if (!opensPR(agent, cell)) return hints.window || DEFAULT_OPEN_HINT;
  if (!agent?.pr?.url) return `enter: ${missingPRMessage(agent)}`;
  return hints.pr || DEFAULT_OPEN_PR_HINT;
}

// How many times this branch has been through the pipeline, INCLUDING the run
// on screen. A run is one `no-mistakes axi run` - one row in the daemon's own
// `runs` table for the branch - so a run that fails and is restarted from
// building is the next number, while the auto-fix rounds INSIDE one run are not
// (the row already states those as `auto-fix n/3`). Red, from the same palette
// slot every other colour on this view comes from, so it re-skins with the
// terminal theme rather than staying neon against it.
//
// It is drawn on EVERY row, and that is the captain's own ruling of 2026-09-16:
// "why does it say run #1 for this agent but doesn't say that for any of the
// other agent even though they are also on their first runs... make it
// consistent". The rows he was comparing were self-consistent - the bare ones
// had no run yet - but a blank said so in the same way it said two other
// things, so three different facts arrived on screen as the same nothing.
//
// Three classes, each with its own mark, by his standing display rule that a
// thing never evaluated must never look like a zero:
//   Run #N   this branch has been through the pipeline N times, that run
//            included
//   Run -    no run exists yet: a task still building, or a worker that runs no
//            pipeline at all
//   Run ?    the collector could not read this task's pipeline, so it has no
//            number to state either way
//
// Slot 94 rather than red, by his ruling of 2026-09-24 - the same slot
// `scouting` already uses, which his 2026-12-29 screenshots show as blue - except the unreadable class, which wears this view's unknown
// colour everywhere else and has to stay tellable apart from the two classes
// that are a real reading.
function runCounter(agent) {
  const nRuns = agent.run_number;
  if (Number.isInteger(nRuns) && nRuns > 0) return `  ${blue(`Run #${nRuns}`)}`;
  if (agent.collection?.ok === false) return `  ${magenta("Run ?")}`;
  return `  ${blue("Run -")}`;
}

// How the branch's latest run ended, when it ended without completing, in the
// tool's own words: `run failed: daemon shutting down`. The run's record says
// `failed` or `cancelled` and its error line often repeats that word
// (`cancelled: aborted by user`), so the repeat is dropped rather than printed
// twice. Nothing for a run that is still going or that completed.
export function runEnd(agent) {
  const status = agent?.run?.status;
  if (status !== "failed" && status !== "cancelled") return "";
  if (restartStopped(agent)) return RESTART_NOTE;
  if (restartCutCIOnly(agent)) return "";
  let reason = String(agent.run?.error ?? "").trim();
  if (reason.toLowerCase().startsWith(`${status}:`)) reason = reason.slice(status.length + 1).trim();
  return reason ? `run ${status}: ${reason}` : `run ${status}`;
}

// A run the no-mistakes service restart stopped, which is not a failure of the
// code: installing a new no-mistakes restarts its service, and every run in
// progress is recorded failed with exactly this error. Matched exactly, never by
// a loose word, so any other failure keeps its FAIL and its own message.
const RESTART_ERROR = "daemon shutting down";
const RESTART_NOTE = "stopped: no-mistakes restarted";
const restarted = (agent) =>
  agent?.run?.status === "failed" && String(agent?.run?.error ?? "").trim() === RESTART_ERROR;
// The restart cut off only the pipeline's own CI watching: every step before it
// finished, so the PR is out and GitHub's own checks are the truth from there.
export function restartCutCIOnly(agent) {
  if (!restarted(agent)) return false;
  const steps = (agent.steps ?? []).filter((s) => s?.step && s.step !== "building" && s.step !== "ci");
  return steps.length > 0 && steps.every((s) => ["done", "skipped"].includes(stepState(s.status)));
}
export function restartStopped(agent) {
  return restarted(agent) && !restartCutCIOnly(agent);
}

// --- catching up with main --------------------------------------------------
//
// A branch bringing main's latest code in OUTSIDE a pipeline run, read by the
// collector into `catch_up` (docs/crowsnest.md "Catching up with main" owns the
// states). The view draws it in purple: the words on the head line where the
// run message goes, and - while the merge is under way or done but not pushed -
// a purple band around the stage the branch is at.
export function catchUpState(agent) {
  const st = agent?.catch_up?.state;
  return typeof st === "string" ? st : "";
}
// Whether the worker's copy holds anything the PR does not, so the PR's checks
// and the captain's word describe an older version.
export function catchUpHolds(agent) {
  return ["behind", "merging", "merged", "unpushed"].includes(catchUpState(agent));
}
export function catchUpNote(agent) {
  switch (catchUpState(agent)) {
    case "behind": return "behind main";
    case "merging": return "merging in main";
    case "merged": return "merged main, not pushed yet";
    case "unpushed": {
      const n = agent.catch_up?.ahead;
      return Number.isInteger(n) && n > 0
        ? `${n} commit${n === 1 ? "" : "s"} not pushed yet`
        : "commits not pushed yet";
    }
    case "unknown": return `up to date with main? not read: ${agent.catch_up?.reason || "no reason recorded"}`;
    default: return "";
  }
}
// The band rides only while the work is happening: merging, or merged and
// waiting on the push. Behind main alone is words, with no band.
const catchUpBand = (agent) => ["merging", "merged"].includes(catchUpState(agent));

// The name the captain gave this worker with `! crewmate-rename`, else its id.
// Display only: every command this view runs is still handed the id.
function shownName(agent) {
  return typeof agent.name === "string" && agent.name !== "" ? agent.name : agent.id;
}

// One of the three under-rows, laid out across the cells on screen. Each text
// starts at its own cell's left edge; one longer than the room up to the next
// cell (keeping a column clear before it) shifts left into the free space the
// text before it left, so a name is never cut to its cell's width. Only a name
// too long even for that takes its shorter spelling (WHO_SHORT), and only then
// the visible ellipsis fit() leaves.
export function underLine(shown, lay, shape, row) {
  const starts = [];
  let x = 0;
  shown.forEach((c, i) => {
    const idx = lay.first + i;
    if (i > 0) x += gutterWidth(idx, lay.gap, shape);
    starts.push(x);
    x += shape.widths[idx];
  });
  let out = "";
  let cursor = 0;
  shown.forEach((c, i) => {
    const [raw = "", paint = (v) => v] = Array.isArray(c[row]) ? c[row] : [];
    let t = String(raw ?? "");
    if (!t) return;
    const limit = i < shown.length - 1 ? starts[i + 1] - 1 : x;
    const room = limit - cursor;
    if (t.length > room) t = WHO_SHORT.get(t) ?? t;
    t = fit(t, room);
    if (!t) return;
    const at = Math.max(cursor, Math.min(starts[i], limit - t.length));
    out += " ".repeat(at - visibleLen(out)) + paint(t);
    cursor = at + t.length + 1;
  });
  return out + " ".repeat(Math.max(0, x - visibleLen(out)));
}
const visibleLen = (s) => s.replace(ANSI, "").length;

// --- Docs and the PR text at the same time --------------------------------------
//
// The captain's approved design (2026-12-29: "just a line in between and band
// running around both"): no-mistakes asks the crewmate for the PR text when
// Docs starts, and the crewmate writes it while Docs runs. The start and the
// finish come from no-mistakes' own record (`pr_text`, the collector's read of
// its run_pr_texts table), never from a log. A text reused from an earlier run
// counts as accepted from the start. No record means today's drawing.
//   1. Docs running, text being written: the band runs round both boxes, and
//      push+PR says how long since the text was asked for, `writing text`.
//   2. Text accepted, Docs running: only Docs has the band; push+PR says
//      `text ready`.
//   3. Docs finished: push+PR is drawn as any stage is.
//   4. While 1 or 2 holds, the arrow from Docs to push+PR is a plain line.
//   5. Docs finished, text still missing: push+PR has the band and says
//      `writing text`.
// `writing` or `ready`, or null when there is no record to go by.
export function prTextState(agent) {
  const t = agent?.pr_text;
  if (!t || typeof t.requested_at !== "number") return null;
  return t.accepted_at || t.reused_from ? "ready" : "writing";
}
const PR_TEXT_LIVE = new Set(["live"]);
// The push+PR cell for a text being written or ready while the pipeline's own
// push and PR have not finished; null where the design leaves the cell as is.
function prTextCell(agent, spec, docsState, prCell, anim) {
  const pt = prTextState(agent);
  if (!pt || ["done", "failed", "stopped", "skipped", "unknown"].includes(prCell.state)) return null;
  const docsRunning = PR_TEXT_LIVE.has(docsState);
  if (!docsRunning && !(docsState === "done" && pt === "writing")) return null;
  const who = { ...stageWho(agent, spec, "live"), who: "crewmate" };
  if (pt === "ready") {
    const b = box(spec.label, "pending", W, { timer: "text ready", ...underRows(who) });
    return { ...b, state: "pending", doer: "crewmate", timer: white(b.timer), plainBefore: true };
  }
  const now = agent.collection?.epoch;
  const since = typeof now === "number" ? dur(Math.max(0, now - agent.pr_text.requested_at) * 1000) : "";
  const tone = roleTone("live", "crewmate");
  const b = box(spec.label, "live", W, { timer: since, timer2: "writing text", ...underRows(who), anim, tone });
  const paint = tone?.paint ?? PAINT.live;
  return {
    ...b, state: "live", doer: "crewmate",
    timer: since ? paint(b.timer) : b.timer,
    // `writing text` is one column wider than the cell's own field, so it is
    // laid out with the gutter after the box, which no timer row uses.
    timer2: "", timer2Wide: [b.timer2 && "writing text", paint],
    plainBefore: docsRunning,
  };
}

// The cell a catching-up branch's band runs around: the first stage that has
// not finished, which is GITHUB CI once its checks are for the old version.
const catchUpAt = (cells) => cells.findIndex((c) => !["done", "passed", "skipped"].includes(c.state));


// How old this row's GitHub answer is, in seconds, when that is worth saying
// on the row itself: older than STALE_GITHUB_S AND older than the newest
// round by as much, so a row the header already speaks for stays quiet and
// only a PR that this round could not answer carries its own age. The answer
// is the collector's `ci.read`, or the shared reader's newer read of the same
// content when the view holds one (`gh.prs`, matched by hash, so a newer
// confirmation is credited only to the answer it confirmed). A merged or
// closed PR is not asked again and says nothing: its facts cannot change.
export const STALE_GITHUB_S = 10;
export function githubRowAge(agent, gh) {
  const read = agent?.ci?.read;
  if (!read?.epoch || agent.ci.collection?.ok === false) return null;
  if (["MERGED", "CLOSED"].includes(String(agent.ci.pr_state ?? "").toUpperCase())) return null;
  const seen = gh?.prs?.[read.key];
  const at = seen && seen.hash && seen.hash === read.hash ? Math.max(read.epoch, seen.read_epoch || 0) : read.epoch;
  const now = gh?.now ?? 0;
  const age = now - at;
  const newest = gh?.read_epoch ? now - gh.read_epoch : 0;
  return age > STALE_GITHUB_S && age - newest > STALE_GITHUB_S ? age : null;
}

function agentBlock(agent, n, selected, cell, anim, lay, openHint, gh = null) {
  const shape = rowShape(agent);
  const specs = rowSteps(agent);
  const cells = specs.map((s) => stepBox(agent, s, anim));
  cells.push(ciBox(agent, anim));
  cells.push(premergeBox(agent));
  // The purple band goes round the stage the branch is at: the first stage
  // that has not finished, which is GITHUB CI once its checks are marked as
  // being for the old version.
  // Docs and the PR text at the same time (prTextCell above).
  {
    const d = specs.findIndex((s) => s.key === "document");
    const p = specs.findIndex((s) => s.key === "pr");
    if (d >= 0 && p >= 0) {
      const c = prTextCell(agent, specs[p], cells[d].state, cells[p], anim);
      if (c) {
        // The plain line joins the two only where they sit side by side.
        if (p !== d + 1) c.plainBefore = false;
        cells[p] = c;
      }
    }
  }
  // In `by-role` the band takes the colour of the box it runs around.
  if (catchUpBand(agent)) {
    const at = catchUpAt(cells);
    if (at >= 0 && at < specs.length) cells[at] = stepBox(agent, specs[at], anim, catchUpTail(cells[at].doer));
    else if (at === specs.length) cells[at] = ciBox(agent, anim, catchUpTail("GitHub"));
  }

  // Selection is reverse video, deliberately NOT green: green already means
  // "the agent is here" and must keep exactly one meaning.
  if (selected && cell >= 0 && cell < cells.length) {
    const c = cells[cell];
    const mark = (s) => `${ESC}7m${s.replace(ANSI, "")}${R}`;
    cells[cell] = { ...c, top: mark(c.top), mid: mark(c.mid), bot: mark(c.bot) };
  }

  const shown = cells.slice(lay.first, lay.first + lay.count);
  const top = [], mid = [], bot = [], tim = [], tim2 = [];
  let wideTaken = false;
  shown.forEach((c, i) => {
    const idx = lay.first + i;
    if (i > 0) {
      const g = gutterWidth(idx, lay.gap, shape);
      const blank = " ".repeat(g);
      top.push(blank);
      mid.push(dim(c.plainBefore ? "─".repeat(g) : "─".repeat(Math.max(0, g - 1)) + "→"));
      // The one labelled gutter. It rides the row UNDER the arrow so it reads
      // as belonging to the connector rather than to either box, and it is
      // drawn on every frame a PR cell is on: a task with no PR gets a dash,
      // because not evaluated and absent are different answers and a blank
      // says neither.
      bot.push(idx === shape.prConnector ? dim(pad(prLabel(agent), g)) : blank);
      tim.push(blank);
      // A wide second timer line from the cell before takes this gutter.
      if (!wideTaken) tim2.push(blank);
      wideTaken = false;
    }
    top.push(c.top); mid.push(c.mid); bot.push(c.bot);
    tim.push(c.timer);
    if (c.timer2Wide?.[0]) {
      const next = i + 1 < shown.length ? gutterWidth(idx + 1, lay.gap, shape) : 0;
      const w = shape.widths[idx] + next;
      tim2.push(c.timer2Wide[1](padLeft(c.timer2Wide[0], w)));
      wideTaken = next > 0;
    } else tim2.push(c.timer2);

  });

  const onHead = selected && cell < 0;
  const marker = selected ? greenBold("▸") : " ";
  const name = (onHead
    ? `${ESC}7m Agent ${n}  ${shownName(agent)} ${R}`
    : `${cyan(`Agent ${n}`)}  ${white(shownName(agent))}`) + runCounter(agent);
  const authority = skipAuthority(agent);
  const notes = [];
  if (authority) notes.push(blue(authority));
  // The captain's own switch, and it means the same thing on every row kind:
  // he has taken this worker's window for himself. A pipeline row has no
  // separate "detail" field the way a compact row does, so the note rides the
  // head beside the other agent-wide facts rather than any one step cell.
  if (agent.captain_driving === true) notes.push(cyan(CAPTAIN_DRIVING_NOTE));
  // Beside it, never instead of it: both can hold, and each says a different
  // thing about why firstmate is not watching this worker.
  const waitNote = upstreamWaitHeadNote(agent);
  if (waitNote) notes.push(waitNote);
  if (agent.collection?.ok === false) notes.push(magenta(`unreadable: ${agent.collection.reason}`));
  else if (agent.endpoint_alive === false) notes.push(magenta("worker gone"));
  // A run that ended without completing says how, here, because a nine-column
  // cell cannot hold `daemon shutting down` and a bare FAIL under the step that
  // died leaves the captain to go and find out. It sits beside `worker gone`
  // rather than replacing it: the run's end and the worker's absence are two
  // facts, and either can hold without the other.
  // Catching up with main sits in the same place, in purple, ahead of a run's
  // end: it is what the worker is doing now.
  const catching = catchUpNote(agent);
  if (catching) notes.push(catchUpState(agent) === "unknown" ? magenta(catching) : purple(catching));
  const ended = runEnd(agent);
  if (ended) notes.push(ended === RESTART_NOTE ? neutral(ended) : PAINT.failed(ended));
  // A run the CLI would not render, read straight from the daemon database
  // instead. Muted, because the row is healthy - but stated, because these
  // steps are not the view `no-mistakes axi status` would have printed. It sits
  // beside the notes above rather than replacing one: a worker being gone is a
  // separate fact from where its run record was read.
  if (agent.collection?.source === "db") notes.push(dim("run read from database"));
  // The hint rides the SELECTED agent whatever cell is highlighted, because
  // enter is agent-scoped: it opens the worker, and no cell has an action of
  // its own. It used to appear only while the head itself was selected, so
  // stepping right onto GITHUB CI left the captain with a highlighted cell and
  // nothing on screen saying what enter would do to it.
  const head =
    `${marker} ${name}` +
    `  ${dim(shortProject(agent.project))}` +
    (notes.length ? `  ${notes.join("  ")}` : "") +
    (selected ? `  ${dim(openHint || DEFAULT_OPEN_HINT)}` : "");

  // The facts line. It carries the two things no cell has room for and no
  // reader should have to infer: the complete check tally, and - when the task
  // carries one - the plain sentence saying its short chain is authorised
  // rather than broken.
  //
  // The tally goes FIRST, and that ordering was measured rather than chosen.
  // The captain's standing rule is that a count is never dropped, and with the
  // sentence in front the two together ran 124 columns, so a 120-column
  // terminal cut the tally mid-class. The sentence is the half that can be
  // shortened without breaking a rule: the stages above already say `skipped`
  // in their own colour, so it explains what is on screen rather than being the
  // only trace of it, and a clip leaves its opening words - which are the ones
  // that matter - intact.
  const skip = skipDisclosure(agent);
  // The commit the checks ran on comes last: it is the newest fact on the line
  // and the one a narrow terminal can afford to lose first.
  const commit = ciCommit(agent);
  const rowAge = githubRowAge(agent, gh);
  const facts = dim(ciTally(agent)) +
    (rowAge != null ? `  ${dim("·")}  ${yellow(`GitHub answer ${rowAge}s old${agent.ci.read.error ? `: ${agent.ci.read.error}` : ""}`)}` : "") +
    (skip ? `  ${dim("·")}  ${blue(skip)}` : "") +
    (commit ? `  ${dim("·")}  ${dim(commit)}` : "");

  return [
    head,
    "  " + top.join(""),
    "  " + mid.join(""),
    "  " + bot.join(""),
    "  " + tim.join(""),
    "  " + tim2.join(""),
    "  " + underLine(shown, lay, shape, "who"),
    "  " + underLine(shown, lay, shape, "model"),
    "  " + underLine(shown, lay, shape, "effort"),
    // One blank row, always, so the tally below is read as a summary of the
    // whole agent rather than as a fifth detail line under the last box.
    "",
    "  " + facts,
  ];
}

function shortProject(p) {
  if (!p) return "";
  const parts = String(p).split("/").filter(Boolean);
  return parts[parts.length - 1] ?? "";
}

// --- workers with no pipeline ------------------------------------------------
//
// A scout and a secondmate are live workers, and a live worker is drawn. The
// shipped view filtered them out of the body and reported them as a dim count,
// so a captain watching a running scout read `0 agents` with `no agents in
// flight` under it and took the view for broken. It was not: it was telling the
// truth about a set it had defined too narrowly.
//
// What it must NOT do in fixing that is invent a journey. There is no
// no-mistakes run behind a scout, so there are no steps, and nine permanently
// empty boxes would be a worse lie than the omission was. The row is therefore
// compact: who it is, what kind of worker it is, where its window is, and what
// state it is in.
//
// The state is READ, never derived here. bin/fm-crew-state.sh already owns
// reconciling a crew's current state out of its run step, its pane, and its
// append-only status log, and the collector calls it; a second reading in the
// renderer would be a second answer to a question the fleet has one owner for.
const CREW_STATE_PAINT = new Map([
  ["working", green],
  ["done", green],
  ["parked", yellow],
  ["blocked", yellow],
  ["paused", dim],
  // Through the paint table, not a painter of its own: a failed worker and a
  // failed stage are the same fact to the captain and he changes their colour
  // in one place.
  ["failed", PAINT.failed],
  ["unknown", magenta],
  // The captain's ruling, 2026-09-15: a scout row must never show its raw
  // status line - he read "working · captain ruled in-window - no round cap
  // ..." and asked "what is this random text". A scout carries no pipeline for
  // this view to describe, so `working` is wrong twice over: it is not this
  // view's word for what a scout is doing, and the sentence behind it belongs
  // to the crew's own status log, not to a fleet-wide instrument. `scouting` is
  // this view's own word for the state, painted its own slot rather than
  // sharing green with `working` - a scout is never "working" in the pipeline
  // sense this view otherwise means by that word.
  ["scouting", blue],
]);

// Firstmate's own house word for each kind, because the row is read by the
// captain. AGENTS.md section 9 keeps `scout` and `second mate` as house
// vocabulary that needs no translation; anything else is passed through as the
// snapshot spelled it rather than being guessed at.
const KIND_LABEL = new Map([
  ["scout", "scout"],
  ["secondmate", "second mate"],
]);
export const kindLabel = (kind) => KIND_LABEL.get(kind) ?? String(kind ?? "worker");

// Whether the captain has taken this worker's window for himself - the one
// fact `captain_driving` states, read from state/<id>.monitor-exempt's
// presence or from a tmux client of his sitting in that window
// (docs/captain-driven.md). It means the same thing on every row, so it is
// appended the same way everywhere it is drawn, never given a row-specific
// spelling.
const CAPTAIN_DRIVING_NOTE = "captain driving directly in the window";

// The sibling standing declaration, and the captain's own words for it. It sits
// in the same slot and the same position, because it answers the same question
// the marker beside it does - why is firstmate not watching this worker - and
// the two are told apart by their colour and by what follows them, never by
// where they are.
//
// Both can hold at once, so both are drawn: the captain sitting in a window
// does not stop a PR waiting on an upstream maintainer, and a row that showed
// one and swallowed the other would say firstmate is not watching for a reason
// that is only half the truth.
//
// The recorded action follows the sentence, because "waiting on action from
// upstream" alone is not something the captain can act on. The record carries
// the plain English the crewmate was asked for and the gate verified, and it is
// the whole point of the declaration being a record rather than a flag.
const UPSTREAM_WAIT_NOTE = "waiting on action from upstream";

// Whether this row carries a standing upstream wait, and what it says is being
// awaited. The snapshot STATES it, like every other fact on this row.
export const upstreamWaiting = (agent) => agent?.upstream_wait?.waiting === true;

export function upstreamWaitNote(agent) {
  if (!upstreamWaiting(agent)) return "";
  const action = String(agent?.upstream_wait?.action ?? "").trim();
  return action ? `${UPSTREAM_WAIT_NOTE}: ${action}` : UPSTREAM_WAIT_NOTE;
}

// THE INVARIANT: a row can never show a CI failure AND "waiting on action from
// upstream" at once. They contradict each other outright - a task whose checks
// have gone red has something to do, which is the opposite of purely waiting -
// and the captain asked for a test that the rendered view cannot show both.
//
// The gate makes the pair unreachable upstream of here: a red check refuses the
// declaration, and the recheck drops a record whose checks went red afterwards.
// This is the renderer refusing INDEPENDENTLY, because "unreachable" is a claim
// about a process and this is a claim about a frame. A record that survived a
// window it should not have, a hand-written document, or a recheck that could
// not reach GitHub all arrive here looking identical, and in every one of them
// the failure is the fact and the record is the thing that has gone stale.
//
// So the row says so: the failure keeps its own colour and its own words, and
// the record is reported in the unreadable colour as stale. Never lilac over
// red, and never a silent drop either - a suppression that vanished without
// saying why is how a task stops being watched by accident.
export function upstreamWaitState(agent) {
  if (!upstreamWaiting(agent)) return "none";
  const v = ciVerdict(agent);
  return v === "failed" || v === "running-failed" ? "stale" : "waiting";
}

const UPSTREAM_WAIT_STALE_NOTE =
  "upstream-wait record is stale: a check on this PR has failed, so this task is not purely waiting";

// The note this row's head carries for its standing upstream wait, already
// painted, or "" when it has none. One owner, because the pipeline head and the
// compact facts row must not describe the same record two ways.
export function upstreamWaitHeadNote(agent) {
  switch (upstreamWaitState(agent)) {
    case "waiting": return lilac(upstreamWaitNote(agent));
    case "stale": return magenta(UPSTREAM_WAIT_STALE_NOTE);
    default: return "";
  }
}
function withDriving(detail, driving) {
  if (!driving) return detail;
  return detail ? `${detail} · ${CAPTAIN_DRIVING_NOTE}` : CAPTAIN_DRIVING_NOTE;
}

export function compactState(agent) {
  const driving = agent?.captain_driving === true;
  // The captain's ruling, 2026-09-15: a scout row must never show its raw
  // status line - he read "working · captain ruled in-window - no round cap
  // ..." and asked "what is this random text". A scout carries no pipeline for
  // this view to describe, and this is true whether or not its own status
  // read succeeded, so the word and the detail are fixed and unconditional -
  // never the crew-state reader's value, never its reason.
  if (agent?.kind === "scout") {
    return {
      word: "scouting",
      paint: CREW_STATE_PAINT.get("scouting"),
      detail: withDriving("no pipeline view as this is a scout agent", driving),
    };
  }
  const s = agent?.state;
  if (!s || s.ok === false) {
    return { word: "state not read", paint: magenta, detail: withDriving(s?.reason ?? "", driving) };
  }
  const value = s.value || "unknown";
  // A quiet second mate is HEALTHY, and AGENTS.md section 8 says so outright:
  // its idle endpoint is the normal condition and parent supervision relies on
  // its routed status rather than on its pane being busy. bin/fm-crew-state.sh
  // encodes the same rule by skipping the pane busy-check for kind=secondmate,
  // so a secondmate with no outstanding status event has no state source at all
  // and reads `unknown` BY CONSTRUCTION - the ordinary idle case, not a fault,
  // and it must not be painted like one.
  //
  // The detail goes with it. `no current-state source available` is the reason
  // that read is unknown, and printing it beside the word `idle` reads as the
  // explanation for an alarm that is not there.
  if (agent.kind === "secondmate" && value === "unknown") {
    return { word: "idle", paint: dim, detail: withDriving("", driving) };
  }
  return {
    word: value,
    paint: CREW_STATE_PAINT.get(value) ?? magenta,
    detail: withDriving(s.detail ?? "", driving),
  };
}

// Two content rows, matching the pipeline block's own head-then-facts shape so
// the two read as one view rather than as two. Everything between them - the
// boxes - is exactly what this worker does not have.
function compactBlock(agent, n, selected, openHint) {
  const marker = selected ? greenBold("▸") : " ";
  const name = (selected
    ? `${ESC}7m Agent ${n}  ${shownName(agent)} ${R}`
    : `${cyan(`Agent ${n}`)}  ${white(shownName(agent))}`) + runCounter(agent);
  const notes = [];
  // Only reachable under the collector's --include-dead; the live view holds
  // these back. Drawn the same way the pipeline block draws it, so the captain
  // learns one signal rather than two.
  if (agent.endpoint_alive === false) notes.push(magenta("worker gone"));
  const head =
    `${marker} ${name}` +
    `  ${blue(kindLabel(agent.kind))}  ${dim(shortProject(agent.project))}` +
    (notes.length ? `  ${notes.join("  ")}` : "") +
    (selected ? `  ${dim(openHint || DEFAULT_OPEN_HINT)}` : "");

  // The facts row, in the pipeline block's facts position. Its segments are
  // ordered by what has to survive a narrow terminal: the state word first,
  // because it is the row's whole point, then the evidence behind it, then the
  // window - which the captain reconciles against the panes in front of them,
  // and which clip() shortens visibly rather than dropping in silence.
  const st = compactState(agent);
  const bits = [st.paint(st.word)];
  if (st.detail) bits.push(dim(st.detail));
  // The standing upstream wait rides this row, in its own colour, beside the
  // captain-driving sentence compactState already folded into the detail. It is
  // a segment of its own rather than part of that detail because it has a
  // colour of its own, and it is drawn here for the same reason it is drawn on
  // a pipeline head: a scout waiting for a maintainer to stamp an issue is the
  // captain's named no-PR case, so this row kind is one that will carry it.
  const waitNote = upstreamWaitHeadNote(agent);
  if (waitNote) bits.push(waitNote);
  // This worker has no step cells to hang its model on, and it is still an
  // agent working on one. It rides the facts row rather than the title,
  // painted cyan - never an alarm slot, because a healthy idle second mate's
  // row must carry no alarm colour and this label rides that row too.
  bits.push(cyan(workerLabel(agent)));
  if (agent.window) bits.push(dim(agent.window));
  return [head, "  " + bits.join(`  ${dim("·")}  `)];
}

// The header, the two rules, the key hints, and the flash line when one is up.
// One owner, because scrollWindow() and the caller that keeps `top` between
// frames must agree to the row about how much room the agents get.
export const chromeRows = (flash) => 4 + (flash ? 1 : 0);

// Which agent blocks are on screen, and where the window starts given where it
// started LAST frame.
//
// This is one function rather than a height and a top, because the two cannot
// be solved apart any more. Blocks are no longer all BLOCK rows tall - a worker
// with no pipeline is COMPACT_BLOCK - so how MANY fit depends on WHICH is
// first, and dividing the available rows by a single constant would answer for
// a frame that is not being drawn. That disagreement is not cosmetic: an
// over-tall frame scrolls the terminal, every absolute cursor address in the
// repaint below then points one row too high, and last frame's durations
// survive under the header with no boxes above them. That was the orphaned
// timing row.
//
// The scroll rule the captain asked for is unchanged, and the three clauses
// below are it in order: up and down move the SELECTOR between agent rows, and
// the window moves only when the selector would otherwise leave it - already on
// the top row and pressing up, already on the bottom row and pressing down.
// Anywhere in between the window stands still.
//
// That rule needs `top` to persist across frames, and it did not. The viewer
// passed no top at all, so every frame recomputed one from `sel` alone against
// a default of 0, which pins the selector to the bottom row of the window
// forever: scrolling back up then dragged the whole window with it even though
// the selector had rows above it to move through. Holding `top` between frames
// is the fix; this function is where it is held to the rule.
export function scrollWindow(heights, avail, top, sel) {
  const n = heights.length;
  if (n === 0) return { top: 0, count: 0 };
  const room = Math.max(1, Math.floor(avail));
  // A terminal too short for even one block still gets one whole block, and
  // render()'s own slice takes the overflow: half a block is not information,
  // and a frame with no agent in it at all is worse than one that is cut.
  const countFrom = (first) => {
    let used = 0;
    let k = 0;
    for (let i = first; i < n; i++) {
      if (used + heights[i] > room) break;
      used += heights[i];
      k++;
    }
    return Math.max(1, k);
  };

  const s = Math.max(0, Math.min(Math.floor(sel) || 0, n - 1));
  let t = Number.isFinite(top) ? Math.max(0, Math.min(Math.floor(top), n - 1)) : 0;
  if (s < t) t = s;
  // Never strand the window past the point where the whole remainder fits: a
  // fleet that shrank under it must not leave blank rows at the bottom with
  // agents scrolled off the top.
  while (t > 0 && t - 1 + countFrom(t - 1) >= n) t--;
  while (s >= t + countFrom(t) && t < n - 1) t++;
  return { top: t, count: countFrom(t) };
}

// A status header that does not fit is worse than a shorter one: clipping cuts
// the RIGHTMOST segment, and the rightmost segment is the data age, the one
// fact the view exists to keep honest. So segments are dropped by stated
// priority and the survivors keep their reading order. A count that is zero is
// the first thing to go; a count that is not, and the stage window, are not
// droppable while anything less important is still on the line.
const HEADER_JOIN_WIDTH = 5;

export function headerLine(segs, cols) {
  const join = `  ${dim("·")}  `;
  const limit = Number.isFinite(cols) && cols > 0 ? cols : Infinity;
  const keep = new Set([0]);
  let width = visLen(segs[0].s);
  const byPriority = segs
    .map((seg, i) => ({ ...seg, i }))
    .slice(1)
    .sort((a, b) => a.pri - b.pri || a.i - b.i);
  for (const seg of byPriority) {
    if (!seg.s) continue;
    const add = HEADER_JOIN_WIDTH + visLen(seg.s);
    if (width + add > limit) continue;
    width += add;
    keep.add(seg.i);
  }
  return segs.filter((seg, i) => keep.has(i) && seg.s).map((seg) => seg.s).join(join);
}

// --- repository sections ------------------------------------------------------
//
// Agents are drawn grouped under the repository each one works in, so a fleet
// spread over several projects reads as one labelled section per project rather
// than one interleaved list. The repository is the task's own recorded project.
// Sections keep the order their first agent arrived in and agents keep their
// order inside a section, so a refresh that changes nothing moves nothing.
//
// Selection is by POSITION IN THIS ORDER, never in the snapshot's own order, and
// the watch loop re-finds the selected agent by id after every refresh: a row
// that regroups under the cursor must not hand enter to a different worker.
export const repoKey = (agent) => String(agent?.project ?? "");

export function groupByRepo(agents) {
  const order = [];
  const by = new Map();
  for (const a of agents ?? []) {
    const k = repoKey(a);
    if (!by.has(k)) { by.set(k, []); order.push(k); }
    by.get(k).push(a);
  }
  return order.flatMap((k) => by.get(k));
}

const startsSection = (agents, i) => i === 0 || repoKey(agents[i]) !== repoKey(agents[i - 1]);

// Every agent's height on the frame, its section label included when it is the
// first of its section. One owner, so the scroll window and the frame agree.
export const frameHeights = (agents) =>
  agents.map((a, i) => blockRows(a) + (startsSection(agents, i) ? 1 : 0));

// A section's name on screen, and in the flash that confirms its colour.
function sectionName(agents, key) {
  const short = shortProject(key);
  // Two repositories sharing a last path segment are told apart by full path.
  const clash = agents.some((a) => repoKey(a) !== key && shortProject(repoKey(a)) === short);
  return key === "" ? "no repository recorded" : clash ? key : short;
}

function sectionLabel(agents, i, width, colours = {}) {
  const key = repoKey(agents[i]);
  const name = sectionName(agents, key);
  const n = agents.filter((a) => repoKey(a) === key).length;
  const text = `── ${name} `;
  const tail = `${n} agent${n === 1 ? "" : "s"} `;
  const line = "─".repeat(Math.max(2, width - text.length - tail.length));
  // The repository's own colour paints its title and its line; the count keeps
  // its dim colour either way.
  const code = BAR_SGR.get(colours[repoColourKey(key)]);
  if (!code) return white(text) + dim(tail + line);
  const paint = sgr(code);
  return paint(text) + dim(tail) + paint(line);
}

// --- the captain's bar colour per agent -----------------------------------------
//
// One glyph column down the left edge of an agent's block, in a colour the
// captain picks for that agent with `c`. It is a separate column on purpose:
// every box keeps its state colour, so failure, approval and stage states read
// the same whatever bar an agent wears. Chosen per task id and saved by the
// watch loop to the file --colours-file names (bin/fm-crowsnest.sh passes
// config/crowsnest-bar-colours.json), so it survives refreshes and restarts.
// `purple` is the captain's addition of 2026-12-29: `magenta` is already his
// theme's #B16286, so this is a clearly different shade, #9A7FB0, in 24-bit
// colour where the terminal announces it (COLORTERM) and otherwise the nearest
// 256-colour value, 103 (#8787af).
// `orange` is the captain's addition of the same day, the orange of his Claude
// Code input border, measured exactly #D78787: 256-colour 174, so it needs no
// truecolor.
const TRUECOLOR = /^(truecolor|24bit)$/i.test(process.env.COLORTERM ?? "");
export const BAR_COLOURS = [
  ["red", "31"], ["orange", "38;5;174"], ["green", "32"], ["yellow", "33"], ["blue", "34"],
  ["magenta", "35"], ["purple", TRUECOLOR ? "38;2;154;127;176" : "38;5;103"], ["cyan", "36"], ["white", "37"],
];
const BAR_SGR = new Map(BAR_COLOURS);
// A repository's colour, chosen with `C`, is saved in the same file under
// `repo:<project>`. A task id cannot contain `:` (fm_task_id_path_safe in
// bin/fm-pr-lib.sh), so the two kinds of key can never clash, and a file from
// before repository colours is read unchanged.
export const repoColourKey = (project) => `repo:${project}`;
// The bar an agent wears: its own colour, else its repository's.
export const barColourOf = (colours, a) => colours[a.id] ?? colours[repoColourKey(repoKey(a))];
// `C` on any agent: the whole section moves to the colour after the
// repository's own, and the single-agent colours in it are cleared, so a mixed
// section becomes one colour at once. "" means none.
export function cycleRepoColour(colours, agents, project) {
  const key = repoColourKey(project);
  const next = nextBarColour(colours[key] ?? "");
  const updated = { ...colours };
  for (const a of agents) if (repoKey(a) === project) delete updated[a.id];
  if (next) updated[key] = next; else delete updated[key];
  return { colours: updated, next };
}
// The colour after `cur` in the cycle; after the last one, back to none.
export function nextBarColour(cur) {
  const i = BAR_COLOURS.findIndex(([n]) => n === cur);
  return i === BAR_COLOURS.length - 1 ? "" : BAR_COLOURS[i + 1][0];
}

// The bar always wears the colour chosen with c or C, in every state: the
// captain's ruling of 2026-12-29, after a branch behind main overrode it with
// purple and C on a section changed only one bar of four. Catching up with
// main is shown by the band and the words, never by the bar.
function withBar(lines, colour) {
  const code = BAR_SGR.get(colour);
  if (!code) return lines;
  const bar = `${ESC}${code}m▌${R}`;
  return lines.map((l, i) => {
    if (i === 0) return l;
    if (l === "") return bar;
    return l.startsWith(" ") ? bar + l.slice(1) : l;
  });
}

export function loadColours(file) {
  if (!file) return {};
  try {
    const v = JSON.parse(fs.readFileSync(file, "utf8"));
    if (!v || typeof v !== "object" || Array.isArray(v)) return {};
    return Object.fromEntries(Object.entries(v).filter(([, c]) => BAR_SGR.has(c)));
  } catch {
    return {};
  }
}

// Written whole to a sibling file and renamed over the old one, so a viewer
// stopped mid-write never leaves a half file to be read back as no choices.
export function saveColours(file, colours) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(colours, null, 2) + "\n");
  fs.renameSync(tmp, file);
}

// The header's word on GitHub in a live view: nothing while its answer is
// fresh, its age once older than STALE_GITHUB_S, why the last round failed,
// and the rate rule's own words when it is spacing reads out.
export function githubHeader(github) {
  if (!github) return "";
  const parts = [];
  if (!github.read_epoch) parts.push(github.round?.error ? `GitHub not read: ${github.round.error}` : "GitHub not read yet");
  else {
    const age = github.now - github.read_epoch;
    if (age > STALE_GITHUB_S) parts.push(`GitHub ${age}s old${github.round?.ok === false && github.round.error ? `: ${github.round.error}` : ""}`);
  }
  if (github.slowed) parts.push(github.slowed);
  return parts.length ? yellow(parts.join("  ")) : "";
}
// Measures what every box on the frame needs to show whole, picks the frame's
// sizes from it (frameSizes), and draws with them.
const sizesFor = (snap, cols) => frameSizes(groupByRepo(snap.agents ?? []), cols, (a) => {
  for (const s of rowSteps(a)) stepBox(a, s, 0);
  ciBox(a, 0);
  premergeBox(a);
});

// `opts.crowsnest` is the style crowsnestStyle() or loadCrowsnest() returned;
// absent, the frame is drawn by-status in the theme purple.
//
// The frame never draws in the terminal's last column: Windows Terminal partly
// hides it, which cut the right border off the pre-merge boxes at 255 columns
// (the captain, 2026-12-29). usable() is that one column less, everywhere.
const usable = (cols) => Math.max(1, Math.floor(cols) - 1);
export function render(snap, opts) {
  const style = opts.crowsnest ?? crowsnestStyle(undefined);
  const cols = usable(opts.cols);
  return withStyle(style, () => {
    const z = sizesFor(snap, cols);
    return withSizes(z, () => drawFrame(snap, { ...opts, cols, maxGap: z.gap, styleError: style.error }));
  });
}

// Where each of an agent's cells sits on this frame, as [start column, width]
// for every cell index, so a test reads a cell exactly where render() put it.
// A cell outside the frame's stage window is null.
export function cellSpans(snap, cols, agent, focus = 0) {
  const { shape, lay } = frameRow(snap, cols, agent, focus);
  let x = INDENT;
  return shape.widths.map((w, i) => {
    if (i < lay.first || i >= lay.first + lay.count) return null;
    if (i > lay.first) x += gutterWidth(i, lay.gap, shape);
    const at = x;
    x += w;
    return [at, w];
  });
}

// One agent's row shape and layout as render() draws it on this frame, so a
// test addresses a cell by the frame's own widths rather than the base ones.
export function frameRow(snap, termCols, agent, focus = 0) {
  const cols = usable(termCols);
  const z = sizesFor(snap, cols);
  return withSizes(z, () => {
    const shape = rowShape(agent);
    return { shape, lay: layout(cols, focus, shape, z.gap) };
  });
}

function drawFrame(snap, opts) {
  const {
    rows, cols, anim = 0, sel = 0, cell = -1, top: topIn = 0,
    flash = "", note = "", openHint = "", openPrHint = "", refreshing = false,
    colours = {}, github = null,
  } = opts;
  // GitHub's answer, as the view holds it: the shared reader's saved answer in
  // a live view, or nothing, in which case each row's own read time is
  // measured against the snapshot's.
  const gh = { now: github?.now ?? snap.generated_epoch ?? 0, prs: github?.prs ?? {}, read_epoch: github?.read_epoch ?? 0 };
  const agents = groupByRepo(snap.agents ?? []);
  // Rows can have different stages, so the cursor is held to the selected
  // row's own cells, and every row shares the spacing the widest one affords.
  const pipes = agents.filter(hasPipeline);
  const widest = pipes.reduce((m, a) => (cellCount(a) > cellCount(m) ? a : m), pipes[0] ?? {});
  const widestShape = rowShape(widest);
  const gapCap = layout(cols, 0, widestShape, opts.maxGap).gap;
  const selAgent = agents[sel];
  const selCell = selAgent && hasPipeline(selAgent) ? Math.min(cell, cellCount(selAgent) - 1) : cell;
  const focus = selCell < 0 ? 0 : selCell;
  const rowLay = (a) => layout(cols, focus, rowShape(a), gapCap);
  const lay = selAgent && hasPipeline(selAgent) ? rowLay(selAgent) : layout(cols, focus, widestShape, gapCap);
  const fullWidth = Math.max(lay.width, ...pipes.map((a) => layout(cols, 0, rowShape(a), gapCap).width));
  const out = [];

  // The data age must be honest and prominent. A green box that is thirty
  // seconds stale is a lie the captain has no way to detect.
  const ageSec = opts.ageSeconds ?? 0;
  const needs = agents.filter((a) => premergeVerdict(a) === "ready").length;
  // The unreadable and hidden counts left this line on the captain's order of
  // 2026-12-29, for the colour key below. They stay in the snapshot's own data
  // (`collection`, `omitted`), and an agent that cannot be read still says so
  // on its own block.
  // Every live worker is an agent and every agent is drawn, so `N agents` needs
  // no companion count to be honest. What it does need is not to be read as N
  // PIPELINES: the workers without one are named so the two numbers can be told
  // apart at a glance rather than by counting boxes down the frame.
  const flat = agents.filter((a) => !hasPipeline(a)).length;
  // Whether any stage box is on screen at all. The stage-window segment below
  // describes cells that are being DRAWN, so a fleet of scouts alone must not
  // carry `stages 1-6 of 9`: there are no stages in that frame to be showing a
  // window of, and a header naming one is the same class of untruth as the
  // count this view was reported for.
  const wide = agents.some(hasPipeline);
  out.push(headerLine([
    // The view is the crowsnest, the captain's name for it (2026-12-29).
    { s: white("crowsnest"), pri: 0 },
    { s: dim(`${agents.length} agents`), pri: 3 },
    { s: needs ? yellow(`${needs} ready to merge`) : dim("0 ready to merge"), pri: needs ? 1 : 4 },
    // The key to the role names' colours under the boxes: who does a step.
    { s: wide ? rolePaint("crewmate")("llm") : "", pri: 3 },
    { s: wide ? rolePaint("deterministic")("deterministic") : "", pri: 3 },
    { s: wide ? rolePaint("GitHub")("github-ci") : "", pri: 3 },
    { s: flat ? dim(`${flat} without a pipeline`) : "", pri: 3 },
    { s: wide && lay.count < lay.n ? yellow(`stages ${lay.first + 1}-${lay.first + lay.count} of ${lay.n}`) : "", pri: 1 },
    // The legend for the one colour a reader cannot decode from the word
    // alone. It appears exactly when a skipped cell is on screen, and never
    // otherwise, so it names something the captain can actually see.
    { s: agents.some(drawsSkippedStages) ? blue("skipped") : "", pri: 2 },
    { s: dim(`updated ${ageSec}s ago`), pri: 2 },
    // How old GitHub's answer is, once that is worth saying: the local half of
    // this frame is as old as `updated` says, and the GitHub half is read
    // beside it, so the two ages are different facts.
    { s: githubHeader(github), pri: 1 },
    // The answer to "did my key land": shown from a refresh key until the run
    // it started returns, so a slow collector is visibly working, never idle.
    { s: refreshing ? cyan("refreshing") : "", pri: 1 },
    // Belongs beside the age, not in the key hints: an age that keeps climbing
    // while nothing on screen changes needs its reason on the same line.
    { s: note ? magenta(note) : "", pri: 1 },
    // A colours file that could not be used says so once, here, naming why.
    { s: opts.styleError ? magenta(opts.styleError) : "", pri: 1 },
  ], cols));

  // The rule spans the pipeline only when a pipeline is on screen. A fleet of
  // scouts alone draws nothing that wide, and a rule reaching past every row
  // beneath it implies content that is not there.
  const ruleW = Math.max(1, Math.min(cols, agents.length ? (wide ? fullWidth : 60) : 40));
  const rule = dim("─".repeat(ruleW));
  out.push(rule);

  // Reached only when NOTHING is live. Every live worker is an agent now,
  // whatever kind it is, so this line can no longer print over a running scout.
  if (agents.length === 0) {
    out.push(dim("  no agents in flight"));
    out.push(rule);
    return out.map((l) => clip(l, cols));
  }

  const win = scrollWindow(frameHeights(agents), rows - chromeRows(flash), topIn, sel);
  const shown = agents.slice(win.top, win.top + win.count);
  shown.forEach((a, i) => {
    const n = win.top + i;
    const selected = n === sel;
    if (startsSection(agents, n)) out.push(sectionLabel(agents, n, ruleW, colours));
    // The sentence is resolved per ROW and per CELL rather than handed down as
    // one string, because enter no longer does one thing.
    const c = selected ? selCell : cell;
    const hint = enterHint(a, c, { window: openHint, pr: openPrHint });
    const block = hasPipeline(a)
      ? agentBlock(a, n + 1, selected, c, anim, rowLay(a), hint, gh)
      : compactBlock(a, n + 1, selected, hint);
    out.push(...withBar([...block, ""], barColourOf(colours, a)));
  });

  out.push(rule);
  const more = agents.length - (win.top + shown.length);
  const scroll = (win.top > 0 ? `^${win.top} above  ` : "") + (more > 0 ? `v${more} below  ` : "");
  out.push(
    (scroll ? green(scroll) : "") +
      dim(
        // Which of the two enter does is named on the selected row itself, per
        // cell, so this line says only that there are two rather than spelling
        // out cell names a row's own hint states more precisely.
        "up/down agent   left/right stage   enter open worker or PR   " +
          "c bar colour   C repo colour   r/R refresh   q quit",
      ),
  );
  if (flash) out.push(yellow(flash));

  // Both invariants in one place, so the frame the captain sees can never be
  // wider or taller than the box it is being drawn into.
  return out.slice(0, Math.max(1, Math.floor(rows))).map((l) => clip(l, cols));
}

// --- entry point ------------------------------------------------------------

function parseArgs(argv) {
  const o = {
    watch: false, cols: null, rows: null, tick: 0, tickGiven: false,
    refreshCmd: "", refreshMs: 10000, openCmd: "", openHint: "",
    openPrCmd: "", openPrHint: "", coloursFile: "", crowsnestFile: "", prFacts: "",
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--watch") o.watch = true;
    else if (a === "--cols") o.cols = Number(argv[++i]);
    else if (a === "--rows") o.rows = Number(argv[++i]);
    else if (a === "--tick") { o.tick = Number(argv[++i]); o.tickGiven = true; }
    else if (a === "--refresh-cmd") o.refreshCmd = String(argv[++i] ?? "");
    else if (a === "--refresh-ms") o.refreshMs = Number(argv[++i]);
    else if (a === "--open-cmd") o.openCmd = String(argv[++i] ?? "");
    else if (a === "--open-hint") o.openHint = String(argv[++i] ?? "");
    else if (a === "--open-pr-cmd") o.openPrCmd = String(argv[++i] ?? "");
    else if (a === "--open-pr-hint") o.openPrHint = String(argv[++i] ?? "");
    else if (a === "--colours-file") o.coloursFile = String(argv[++i] ?? "");
    else if (a === "--crowsnest-file") o.crowsnestFile = String(argv[++i] ?? "");
    else if (a === "--pr-facts") o.prFacts = String(argv[++i] ?? "");
    else if (a === "-h" || a === "--help") o.help = true;
    else { o.bad = a; }
  }
  return o;
}

function readStdin() {
  return new Promise((resolve, reject) => {
    let buf = "";
    process.stdin.setEncoding("utf8");
    process.stdin.on("data", (d) => (buf += d));
    process.stdin.on("end", () => resolve(buf));
    process.stdin.on("error", reject);
  });
}

const ageOf = (snap) =>
  snap?.generated_epoch
    ? Math.max(0, Math.floor(Date.now() / 1000) - snap.generated_epoch)
    : 0;

// The shared GitHub read's cadence while a view is open: the captain's 3 s.
const GH_EVERY_MS = 3000;

const firstLine = (s) => String(s ?? "").split("\n").find((l) => l.trim()) ?? "";

function parseSnapshot(raw) {
  let snap;
  try {
    snap = JSON.parse(raw);
  } catch {
    return { error: "not valid JSON" };
  }
  // The id before the crowsnest rename is the same format, still produced for
  // views opened before it (bin/fm-crowsnest-legacy-lib.sh).
  if (snap?.schema !== "crowsnest-snapshot.v2" && snap?.schema !== "fm-flow-snapshot.v2") {
    return { error: `expected schema crowsnest-snapshot.v2, got ${snap?.schema ?? "none"}` };
  }
  return { snap };
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.help) {
    process.stdout.write(
      "usage: fm-crowsnest-snapshot.sh --json | fm-crowsnest-tui.mjs [--cols N] [--rows N] [--tick N]\n" +
        "       [--watch [--refresh-cmd CMD] [--refresh-ms N] [--open-cmd CMD] [--open-hint TEXT]\n" +
        "       [--open-pr-cmd CMD] [--open-pr-hint TEXT] [--pr-facts STATE_DIR]] [--colours-file PATH]\n" +
        "       [--crowsnest-file PATH]\n" +
        "       --crowsnest-file chooses how boxes are coloured (by-status or by-role).\n" +
        "       --pr-facts reads GitHub every 3 s through bin/fm-pr-facts.sh's shared\n" +
        "       answer in STATE_DIR, beside the refresh rather than inside it.\n" +
        "       --colours-file holds each agent's bar colour; c in --watch cycles the\n" +
        "       selected agent's colour and C its whole repository's, saved there.\n" +
        "       bin/fm-crowsnest.sh is the captain-facing entry point and wires all three up.\n",
    );
    return 0;
  }
  if (opts.bad) {
    process.stderr.write(`fm-crowsnest-tui: unknown argument ${opts.bad}\n`);
    return 2;
  }
  if (!opts.watch && (opts.refreshCmd || opts.openCmd || opts.openHint ||
      opts.openPrCmd || opts.openPrHint || opts.prFacts)) {
    process.stderr.write(
      "fm-crowsnest-tui: --refresh-cmd, --open-cmd, --open-hint, --open-pr-cmd, " +
        "--open-pr-hint and --pr-facts need --watch\n",
    );
    return 2;
  }
  // Without this the process waits forever on a keyboard that is never going
  // to send it a snapshot, which reads as a hang rather than a mistake.
  if (process.stdin.isTTY) {
    process.stderr.write(
      "fm-crowsnest-tui: no snapshot on stdin; run bin/fm-crowsnest.sh, or pipe fm-crowsnest-snapshot.sh --json\n",
    );
    return 2;
  }

  const raw = await readStdin();
  const { snap, error } = parseSnapshot(raw);
  if (error) {
    process.stderr.write(`fm-crowsnest-tui: stdin is ${error}\n`);
    return 1;
  }

  // A non-numeric --cols/--rows must not reach the layout: NaN propagates
  // silently through every Math.floor below and ends as an empty frame with no
  // hint that a flag was mistyped.
  const dimension = (v, fallback) => (Number.isFinite(v) && v > 0 ? Math.floor(v) : fallback);
  const cols = dimension(opts.cols, dimension(process.stdout.columns, 130));
  const rows = dimension(opts.rows, dimension(process.stdout.rows, 45));

  if (!opts.watch) {
    const frame = render(snap, {
      rows,
      cols,
      anim: opts.tick,
      ageSeconds: opts.tickGiven ? 0 : ageOf(snap),
      colours: loadColours(opts.coloursFile),
      crowsnest: loadCrowsnest(opts.crowsnestFile),
    });
    process.stdout.write(frame.join("\n") + "\n");
    return 0;
  }

  return watch(snap, cols, rows, opts);
}

// --- keyboard ---------------------------------------------------------------

// The controlling terminal, NOT stdin. stdin is carrying the snapshot.
//
// Returns null when there is no controlling terminal to open - a cron run, a
// CI job, a session whose stdout is redirected. That is a legitimate way to
// use this program, so the caller degrades to a single frame rather than
// crashing or spinning forever on timers nobody is watching.
function openKeyboard() {
  let fd;
  try {
    fd = fs.openSync("/dev/tty", "r");
  } catch {
    return null;
  }
  try {
    const stream = new tty.ReadStream(fd);
    if (!stream.isTTY || typeof stream.setRawMode !== "function") {
      stream.destroy();
      return null;
    }
    return stream;
  } catch {
    try { fs.closeSync(fd); } catch { /* already gone */ }
    return null;
  }
}

// One chunk of raw input can hold several keys: holding an arrow down delivers
// "\x1b[B\x1b[B", and a terminal in application-cursor mode sends "\x1bOB"
// instead of "\x1b[B" for the very same key. Comparing the whole chunk against
// one literal, as the shipped version did, drops both.
export function keysOf(chunk) {
  const s = typeof chunk === "string" ? chunk : chunk.toString("utf8");
  const keys = [];
  let i = 0;
  while (i < s.length) {
    if (s[i] === "\x1b") {
      const rest = s.slice(i);
      const m = /^\x1b(?:\[[0-9;]*[A-Za-z~]|O[A-Za-z])/.exec(rest);
      if (m) {
        keys.push(m[0]);
        i += m[0].length;
        continue;
      }
    }
    keys.push(s[i]);
    i++;
  }
  return keys;
}

const KEY = {
  down: new Set(["j", "\x1b[B", "\x1bOB"]),
  up: new Set(["k", "\x1b[A", "\x1bOA"]),
  right: new Set(["l", "\x1b[C", "\x1bOC"]),
  left: new Set(["h", "\x1b[D", "\x1bOD"]),
  quit: new Set(["q", "\x03", "\x04"]),
  open: new Set(["\r", "\n"]),
  refresh: new Set(["r", "R"]),
  first: new Set(["g", "\x1b[H"]),
  colour: new Set(["c"]),
  repoColour: new Set(["C"]),
  last: new Set(["G", "\x1b[F"]),
};

async function watch(snap0, cols0, rows0, opts) {
  let snap = snap0;
  let sel = 0, cell = -1, anim = 0, flash = "", flashUntil = 0;
  // Kept BETWEEN frames, which is the whole of the scroll rule: see
  // resolveTop(). A frame-local top makes the window follow the selector
  // instead of the other way round.
  let top = 0;
  // Each agent's bar colour, read once and written back on every change.
  let colours = loadColours(opts.coloursFile);
  // How boxes are coloured, read once at start (docs/configuration.md).
  const crowsnest = loadCrowsnest(opts.crowsnestFile);
  // The frame's own order, which is what `sel` indexes: agents grouped by
  // repository (groupByRepo), never the snapshot's order.
  const ordered = () => groupByRepo(snap.agents ?? []);
  const w = () => process.stdout.columns || cols0;
  const h = () => process.stdout.rows || rows0;
  // With no refresh source the age counter climbs while nothing on screen
  // changes. Saying so beside it is the difference between a stale view and a
  // dishonest one.
  const note = opts.refreshCmd ? "" : "static snapshot";

  const keyboard = openKeyboard();
  if (!keyboard || !process.stdout.isTTY) {
    // No keyboard and/or no screen. Draw the frame that was asked for, say why
    // it is not live, and exit. Spinning two timers forever in a cron job with
    // nobody to press q would be the worse failure.
    try { keyboard?.destroy(); } catch { /* nothing to close */ }
    process.stderr.write(
      `fm-crowsnest-tui: ${keyboard ? "output is not a terminal" : "no controlling terminal"}; ` +
        "drawing one frame instead of watching\n",
    );
    const frame = render(snap, {
      rows: h(),
      cols: w(),
      anim: opts.tick,
      ageSeconds: opts.tickGiven ? 0 : ageOf(snap),
      note,
      openHint: opts.openHint,
      openPrHint: opts.openPrHint,
      colours,
      crowsnest,
    });
    process.stdout.write(frame.join("\n") + "\n");
    return 0;
  }

  const enterScreen = () => process.stdout.write("\x1b[?1049h\x1b[2J\x1b[?25l");
  const leaveScreen = () => process.stdout.write("\x1b[?25h\x1b[?1049l");

  enterScreen();
  let restored = false;
  const restore = () => {
    if (restored) return;
    restored = true;
    try { keyboard.setRawMode(false); } catch { /* terminal already gone */ }
    try { keyboard.destroy(); } catch { /* terminal already gone */ }
    leaveScreen();
  };
  const quit = () => { restore(); process.exit(0); };
  process.on("exit", restore);
  for (const sig of ["SIGTERM", "SIGHUP"]) process.on(sig, quit);
  // SIGINT is NOT a quit here, and that is a consequence of raw mode rather
  // than a preference. With ISIG off, ctrl-c reaches this program as the byte
  // 0x03 on the keyboard stream - KEY.quit above is where it is handled - and
  // never as a signal. So the only way this process can receive SIGINT is while
  // a child owns the terminal, which is the captain closing that child, not the
  // view. Quitting on it would tear the fleet view down every time the captain
  // pressed ctrl-c to end a handed-over command, which is the way back from
  // one. A listener is still registered because the default action would
  // kill the process outright and leave the terminal in the alternate screen.
  process.on("SIGINT", () => { if (!suspended) paint(); });

  const setFlash = (msg) => { flash = msg; flashUntil = Date.now() + 5000; };

  // Flicker-free repaint. The big one first: NEVER clear the screen. `\x1b[2J`
  // blanks the pane and the redraw is a separate operation, so the terminal
  // briefly shows an empty frame - that gap IS the flicker. Instead each row is
  // overwritten in place, `\x1b[K` erases only that line's tail, only CHANGED
  // rows are emitted, and the whole frame goes out in ONE write so the terminal
  // never paints a half-updated screen. DECSET 2026 asks it to hold
  // presentation until the frame is complete; terminals that do not know it
  // ignore it.
  //
  // Every row of this scheme assumes frame line i occupies exactly terminal row
  // i+1. render() now guarantees that by fitting the frame to cols and rows; a
  // resize breaks the assumption for one frame, so a resize throws the cache
  // away instead of diffing against a layout that no longer exists.
  let prev = [];
  let prevW = w(), prevH = h();
  // True while the terminal belongs to an --open-cmd. Every timer in this
  // program calls paint(), so without this the animation would overwrite a
  // full-screen program the captain is looking at, one row at a time.
  let suspended = false;
  const paint = () => {
    if (suspended) return;
    if (w() !== prevW || h() !== prevH) {
      prevW = w(); prevH = h(); prev = [];
      process.stdout.write("\x1b[2J");
    }
    if (flash && Date.now() > flashUntil) flash = "";
    // Held here, not inside render(), so it survives from frame to frame.
    top = scrollWindow(frameHeights(ordered()), h() - chromeRows(flash), top, sel).top;
    const next = render(snap, {
      rows: h(),
      cols: w(),
      anim,
      sel,
      cell,
      top,
      flash,
      note,
      openHint: opts.openHint,
      openPrHint: opts.openPrHint,
      ageSeconds: ageOf(snap),
      refreshing: keyWait,
      colours,
      crowsnest,
      github: githubFrame(),
    });
    let buf = "\x1b[?2026h";
    const n = Math.max(prev.length, next.length);
    for (let i = 0; i < n; i++) {
      const line = next[i] ?? "";
      if (prev[i] === line) continue;
      buf += `\x1b[${i + 1};1H` + line + "\x1b[K";
    }
    buf += "\x1b[?2026l";
    process.stdout.write(buf);
    prev = next;
  };

  // --watch's second half: where fresh data comes from.
  //
  // stdin ended the moment the piped snapshot was read, so a watch loop has no
  // second document to read from it - the shipped version redrew the same
  // frozen frame forever while an animated border implied otherwise. The
  // renderer must therefore re-run the collector, and the collector's ARGUMENTS
  // matter (--no-ci, --task, FM_HOME), so it will not guess them: the command
  // is handed in whole with --refresh-cmd. bin/fm-crowsnest.sh builds the first
  // snapshot and that command from one array, so the two cannot diverge.
  // Without the flag the view stays honestly static and says so.
  //
  // Refreshes never overlap. A timer tick during one is dropped, so a slow
  // collector sets the cadence. A KEYPRESS during one stops it and starts a
  // fresh run at once: that run began before the key, so its document can
  // predate whatever the captain pressed refresh to see, and waiting for it
  // and then for a whole second run made the key cost two collector runs
  // (measured 29 s on 2026-12-02, docs/crowsnest.md). The header says
  // `refreshing` from the key until the run it started lands.
  //
  // The collector runs in its own process group, so stopping it reaches every
  // process it started rather than only the shell, and a superseded run's
  // answer is discarded rather than drawn or reported. That takes spawn():
  // execFile() silently drops `detached`, leaving the collector in this
  // process's own group where a group kill cannot single it out.
  let child = null;
  let keyWait = false;
  // The shared GitHub reader's state, below; declared here because paint()
  // and refresh() read it.
  let facts = null;
  let github = null;
  let ghBusy = false, ghForce = false, ghSeen = null, unregister = null;
  // A timed or GitHub-driven refresh asked for while one runs is remembered
  // and run when that one lands, because the reason it was asked for - a new
  // GitHub answer - is newer than the run in flight.
  let pending = false;
  const stop = (c) => {
    try { process.kill(-c.pid, "SIGTERM"); } catch { /* already gone */ }
  };
  process.on("exit", () => { if (child) stop(child); });
  const refresh = (byKey = false, queue = false) => {
    if (!opts.refreshCmd) return;
    if (child) {
      if (!byKey) { pending ||= queue; return; }
      stop(child);
    }
    pending = false;
    if (byKey) keyWait = true;
    let timedOut = false, out = "", err = "", done = false;
    const c = spawn("/bin/sh", ["-c", opts.refreshCmd], {
      detached: true, stdio: ["ignore", "pipe", "pipe"],
    });
    const timer = setTimeout(() => { timedOut = true; stop(c); }, 60000);
    c.stdout.setEncoding("utf8").on("data", (d) => { out += d; });
    c.stderr.setEncoding("utf8").on("data", (d) => { err += d; });
    const finish = (failure) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      if (child !== c) return;
      child = null;
      keyWait = false;
      if (pending) setImmediate(() => refresh(false, true));
      if (timedOut) { setFlash("refresh failed: the snapshot took longer than 60s"); paint(); return; }
      if (failure) { setFlash(`refresh failed: ${firstLine(err) || failure}`); paint(); return; }
      const { snap: next, error } = parseSnapshot(out);
      if (error) { setFlash(`refresh failed: snapshot is ${error}`); paint(); return; }
      // The cursor stays on the same WORKER, wherever the new document puts it.
      const was = ordered()[sel]?.id;
      snap = next;
      noteTargets();
      const now = ordered();
      const at = was == null ? -1 : now.findIndex((a) => a.id === was);
      sel = at >= 0 ? at : Math.max(0, Math.min(sel, now.length - 1));
      paint();
    };
    c.on("error", (e) => finish(e.message));
    c.on("close", (code, signal) => {
      finish(code === 0 ? "" : signal ? `killed by ${signal}` : `exit ${code}`);
    });
    child = c;
  };

  // GitHub, read beside the refresh rather than inside it (docs/crowsnest.md
  // "GitHub is read beside the view, not inside a refresh"). Every GH_EVERY_MS
  // this view asks bin/fm-pr-facts.mjs - the one shared reader, in this
  // process - for an answer at most that old; the reader asks GitHub only if
  // no other caller already has, and only one round is ever in flight here. A
  // round whose answer differs from the one on screen queues a local refresh,
  // which re-derives every row from it, so the local half is never held for
  // GitHub and GitHub's half lands as soon as it is read.
  if (opts.prFacts) {
    facts = await import(new URL("./fm-pr-facts.mjs", import.meta.url).href);
    ghSeen = facts.contentHash(facts.loadFacts(facts.factsPaths(opts.prFacts).file));
    process.on("exit", () => {
      try { unregister?.(); } catch { /* gone */ }
      facts.releaseLock(opts.prFacts);
      facts.closeTransport();
    });
  }
  function noteTargets() {
    if (!facts) return;
    try { unregister?.(); unregister = facts.registerTargets(opts.prFacts, snap.github_targets); } catch { /* read-only state dir */ }
  }
  function githubFrame() {
    return facts
      ? { ...(github ?? {}), now: Math.floor(Date.now() / 1000), read_epoch: github?.read_epoch ?? 0 }
      : null;
  }
  const ghRead = async (force = false) => {
    if (!facts) return;
    if (ghBusy) { ghForce ||= force; return; }
    ghBusy = true;
    try {
      // Fresh while its round started under GH_EVERY_MS ago, whoever asked,
      // so a second open view shares this round instead of adding its own.
      const { facts: f } = await facts.readFacts(opts.prFacts, { periodMs: GH_EVERY_MS, force });
      github = f;
      const h = facts.contentHash(f);
      if (h !== ghSeen) { ghSeen = h; refresh(false, true); }
    } catch (e) {
      setFlash(`GitHub read failed: ${e.message}`);
    }
    ghBusy = false;
    if (ghForce) { ghForce = false; ghRead(true); }
    paint();
  };
  // One round every GH_EVERY_MS, measured from the start of the last, and
  // never two at once: a round slower than the period sets the cadence.
  const ghLoop = async () => {
    const t0 = Date.now();
    await ghRead();
    setTimeout(ghLoop, Math.max(0, GH_EVERY_MS - (Date.now() - t0)));
  };

  // Hand the terminal to one command and take it back afterwards. Shared by
  // enter and by the pipeline drill-in, so the two cannot drift apart in how
  // they suspend the view, what they tell the child about the agent, or how
  // they report what happened.
  //
  // Two things this must never do, both of which it used to. It must not run
  // the command with the terminal still under the alternate screen and raw
  // mode: `tmux attach` needs a real terminal on stdin and stdout, and with the
  // viewer holding both it could do nothing visible at all. And it must not
  // report success on the strength of an exit code alone - `opened <id>` was
  // printed for a command that had only changed a detached session's current
  // window, which is the exact defect class this fleet cares about most. What
  // the command SAYS it did is what reaches the footer; the exit code only
  // decides whether that is an outcome or a failure.
  // What every command this view runs is told about the selected agent. One
  // object, because the two routes must describe the same row the same way.
  const flowEnv = (a) => ({
    FM_CROWSNEST_ID: a.id ?? "",
    FM_CROWSNEST_WINDOW: a.window ?? "",
    FM_CROWSNEST_WORKTREE: a.worktree ?? "",
    FM_CROWSNEST_PROJECT: a.project ?? "",
    FM_CROWSNEST_PR: a.pr?.url ?? "",
  });

  const handOver = (cmd, a) => {
    // Our OWN stdout, not a fresh open of /dev/tty, and it is handed to the
    // child as both its stdin and its stdout. A terminal is opened read-write,
    // so one descriptor serves for both, and this is the only handle that names
    // a concrete device: `ttyname()` on an fd opened through /dev/tty answers
    // "/dev/tty", and tmux REFUSES a client whose terminal is that
    // (server_client_open, "can't use /dev/tty"). Verified 2026-08-09 - the
    // first cut of this opened /dev/tty and `tmux attach` failed with exactly
    // that message. Watch mode has already established stdout is a terminal.
    const ttyFd = process.stdout.isTTY ? 1 : null;

    suspended = true;
    try { keyboard.setRawMode(false); } catch { /* terminal already gone */ }
    keyboard.pause();
    leaveScreen();

    let res = null;
    let threw = null;
    try {
      // No timeout. The command is allowed to be an interactive session the
      // captain sits in for as long as they like; a timeout here would kill it
      // out from under them.
      res = spawnSync("/bin/sh", ["-c", cmd], {
        encoding: "utf8",
        stdio: ttyFd == null ? ["ignore", "ignore", "pipe"] : [ttyFd, ttyFd, "pipe"],
        env: { ...process.env, ...flowEnv(a) },
      });
    } catch (e) {
      // spawnSync itself refusing to start is still a failure, and the screen
      // has to come back either way.
      threw = e;
    } finally {
      enterScreen();
      try { keyboard.setRawMode(true); } catch { /* terminal already gone */ }
      keyboard.resume();
      suspended = false;
      // The command owned the screen; nothing on it matches the diff cache.
      prev = [];
    }
    return { res, threw, ttyFd };
  };

  // Enter opens the PR when the stage cursor is on one of the two cells that
  // are about the PR, and the worker's window everywhere else. It is the only
  // cell-scoped key on this view, and it is cell-scoped for the reason the
  // captain gave: "the push+PR box can allow me to press enter on it to open
  // the browser on the link to the active PR". The URL is the one the row is
  // already identified by, so nothing new is looked up.
  //
  // This one does NOT suspend the view. --open-cmd may be a full-screen program
  // the captain sits in, which is why that path hands over the terminal; a
  // browser opens on another machine's desktop and returns at once, so
  // suspending for it would blank the fleet view for a blink and give nothing
  // back. It runs in the background and its own first line reaches the footer
  // when it returns, by the same rule: what the command SAYS it did, never what
  // its exit code implies.
  const openPR = (a) => {
    if (!a.pr?.url) { setFlash(`${a.id}: ${missingPRMessage(a)}`); return; }
    if (!opts.openPrCmd) { setFlash(`no PR-open command wired up; the PR is ${a.pr.url}`); return; }
    setFlash(`opening ${a.pr.url}`);
    execFile(
      "/bin/sh",
      ["-c", opts.openPrCmd],
      {
        encoding: "utf8", timeout: 30000, killSignal: "SIGKILL",
        env: { ...process.env, ...flowEnv(a) },
      },
      (err, stdout, stderr) => {
        const said = firstLine(stderr) || firstLine(stdout);
        setFlash(err ? `open failed: ${said || err.message}` : said || `opened ${a.pr.url}`);
        paint();
      },
    );
  };

  const open = () => {
    const a = ordered()[sel];
    if (!a) return;
    if (opensPR(a, Math.min(cell, cellCount(a) - 1))) { openPR(a); return; }
    if (!opts.openCmd) {
      setFlash(`no open command wired up; that worker is at ${a.window || "an unrecorded window"}`);
      return;
    }
    const { res, threw, ttyFd } = handOver(opts.openCmd, a);
    if (threw) { setFlash(`open failed: ${threw.message}`); return; }
    const said = firstLine(res.stderr);
    if (res.error) setFlash(`open failed: ${res.error.message}`);
    else if (res.status !== 0) {
      setFlash(`open failed: ${said || `exit ${res.status ?? `signal ${res.signal}`}`}`);
    } else if (ttyFd == null) {
      // No terminal to hand over, so whatever the command did, the captain was
      // not put anywhere. Saying it succeeded would be the original lie again.
      setFlash(said || `${a.id}: open command ran, but there is no terminal to show it in`);
    } else setFlash(said || `${a.id}: open command exited 0 without saying what it did`);
  };

  // Applies the change on screen first, then saves it, and says which.
  const commitColours = (updated, said) => {
    colours = updated;
    if (!opts.coloursFile) { setFlash(`${said} (not saved: no --colours-file)`); return; }
    try {
      saveColours(opts.coloursFile, colours);
      setFlash(said);
    } catch (e) {
      setFlash(`${said} (not saved: ${e.message})`);
    }
  };
  const cycleColour = () => {
    const a = ordered()[sel];
    if (!a?.id) return;
    const next = nextBarColour(colours[a.id] ?? "");
    const updated = { ...colours };
    if (next) updated[a.id] = next; else delete updated[a.id];
    commitColours(updated, `bar colour for ${a.name || a.id}: ${next || "none"}`);
  };
  const cycleRepo = () => {
    const a = ordered()[sel];
    if (!a) return;
    const project = repoKey(a);
    const { colours: updated, next } = cycleRepoColour(colours, snap.agents ?? [], project);
    commitColours(updated, `repo colour for ${sectionName(ordered(), project)}: ${next || "none"}`);
  };

  keyboard.setRawMode(true);
  keyboard.resume();
  keyboard.on("data", (b) => {
    const count = () => (snap.agents ?? []).length;
    const lastCell = () => {
      const a = ordered()[sel];
      return a && hasPipeline(a) ? cellCount(a) - 1 : Math.max(0, cell);
    };
    for (const k of keysOf(b)) {
      if (KEY.quit.has(k)) { quit(); return; }
      else if (KEY.down.has(k)) sel = Math.min(Math.max(0, count() - 1), sel + 1);
      else if (KEY.up.has(k)) sel = Math.max(0, sel - 1);
      else if (KEY.right.has(k)) cell = Math.min(lastCell(), cell + 1);
      else if (KEY.left.has(k)) cell = Math.max(-1, Math.min(lastCell(), cell) - 1);
      else if (KEY.colour.has(k)) cycleColour();
      else if (KEY.repoColour.has(k)) cycleRepo();
      else if (KEY.first.has(k)) sel = 0;
      else if (KEY.last.has(k)) sel = Math.max(0, count() - 1);
      else if (KEY.refresh.has(k)) { refresh(true); ghRead(true); }
      else if (KEY.open.has(k)) open();
    }
    paint();
  });

  // The border chase needs a frame rate the eye reads as motion; the data
  // behind it does not. Three timers, so a smooth animation never implies the
  // underlying state is polled eight times a second, and the collector runs on
  // its own slower cadence again.
  setInterval(() => { anim = (anim + 1) % 10000; paint(); }, 110);
  setInterval(paint, 1000);
  if (opts.refreshCmd) {
    const every = Number.isFinite(opts.refreshMs) && opts.refreshMs >= 500 ? opts.refreshMs : 10000;
    setInterval(refresh, every);
  }
  if (facts) {
    noteTargets();
    ghLoop();
  }
  paint();
  return new Promise(() => {});
}

const invokedDirectly =
  process.argv[1] && import.meta.url === `file://${process.argv[1]}`;
if (invokedDirectly) {
  main().then((code) => process.exit(code ?? 0));
}
