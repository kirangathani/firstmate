#!/usr/bin/env node
// Build the conversation file `no-mistakes axi run --conversation` reconciles a
// run's dispatch intent against: the captain's turns in a crewmate window and
// firstmate's own instructions to that crewmate. Nothing else.
//
// WHY. The run's --intent is the brief's `# Task` section, written at dispatch
// (bin/fm-nm-intent.sh). The captain refines scope in the crewmate window
// afterwards, and none of that reached the run: on 2026-12-01 a review scored
// correct code against an outdated goal and asked the captain about decisions
// he had already made. no-mistakes' intent step now reconciles the two in a
// separate agent; this script supplies the conversation half.
//
// WHAT IT READS. The crewmate's Claude Code session transcripts,
// <projects>/<mangled worktree>/<session>.jsonl, for every session that began
// after the task was spawned (state/<id>.meta spawned_at), or the transcripts
// named with --transcript. Only Claude Code transcripts are understood.
//
// WHAT IT KEEPS, and why authorship is not taken from the role marker alone.
// A transcript "user" record is also every tool result, hook output, injected
// reminder, peer-agent message, task notification, and every line firstmate
// typed into the pane. So a turn is eligible only when Claude Code itself
// stamped it origin.kind == "human" (typed or queued in the terminal), it is not
// a tool result, meta record, or sidechain, and it is not machine-shaped text.
// That proves terminal input, not who typed it, so each eligible turn is then
// attributed:
//   dispatcher  its text carries the from-firstmate label, or its digest is
//               in state/<id>.sends, the ledger bin/fm-send.sh appends for
//               every message it submits. The digest is also tried with Claude
//               Code's paste wrapper taken off, because a long single line
//               typed into the pane is recorded as a <pasted_content> block:
//               measured 2026-12-03, every one of 12 real single-line pastes
//               was 808 characters or longer, and an 858-character fm-send
//               line sent to a disposable session came back wrapped.
//   omitted     an automated firstmate notification typed into the pane
//               ([crewmate watcher-wake], formerly [firstmate worker-wake], [firstmate wake relay]), which
//               reports pipeline state and is never an instruction
//   omitted     it is the launch prompt (the brief, which already IS the
//               dispatch intent)
//   captain     everything else. Its `basis` says what that rests on, and says
//               "unverified" when no send ledger exists for the task, because a
//               firstmate message sent before the ledger existed would then be
//               indistinguishable from the captain's own typing. bin/fm-spawn.sh
//               creates the ledger at dispatch, so only a task dispatched before
//               it did is unverified; for such a task a long firstmate line can
//               still read as the captain's dictation, and its basis says so.
// One tool result is the captain's input too: his answer to the coding agent's
// own AskUserQuestion prompt, which Claude Code records as that tool's result.
// The answer he picked (and any note he typed) becomes a captain turn; the
// question goes in the turn's `context`, which no-mistakes shows the reconciler
// but never accepts as a citation, and the options he did not pick are dropped.
// Every other tool result, every assistant turn, and peer and task-notification
// records are never read into the output at all.
//
// WHAT IT CHANGES. Pasted material (emails, logs, documents) is replaced by a
// marker, because it is evidence, never the captain's instruction, and it is
// where private correspondence and credentials arrive. Claude Code wraps every
// large paste in a <pasted_content id=...> block, though, and the captain's own
// dictated messages (speech-to-text pastes them) arrive in exactly that wrapper:
// measured 2026-12-01, 12 of the 18 pastes in one crewmate session were his
// first-person instructions, including the reversal the review then missed. So
// a block is kept, inline, only when it is shaped like dictated prose - a few
// long lines, first or second person, and none of an email's headers,
// greeting, sign-off or quoting, nor a log's timestamps, JSON or code fences -
// and its turn's basis says so. Everything else is omitted. That is a
// heuristic, stated as one: an email pasted as one bare paragraph would pass. Injected <system-reminder> blocks are
// removed. Credentials are redacted (Slack, Anthropic/OpenAI, GitHub, JWTs,
// private keys, passwords, URL credentials); no-mistakes redacts again at
// capture, so this is defense in depth for the file on disk.
//
// OUTPUT. JSON Lines at --out (mode 0600), the format no-mistakes documents
// under `axi run --conversation`: one provenance line binding the file to the
// task and sessions, then one line per turn, oldest first. stdout gets one
// summary line of counts and never any turn text. Exit 0 with a file, exit 3
// when there is nothing to build (no meta, another harness, no transcript, no
// eligible turn), exit 1 on a real error. bin/fm-nm-attach.sh treats any
// non-zero exit as "run without a conversation".
//
// Usage:
//   fm-nm-conversation.mjs --task <id> --state <dir> --data <dir> --out <file>
//                          [--transcript <jsonl>]... [--projects <dir>]
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";

const args = { transcripts: [] };
for (let i = 2; i < process.argv.length; i++) {
  const a = process.argv[i];
  const v = process.argv[i + 1];
  if (a === "--help" || a === "-h") {
    const src = fs.readFileSync(new URL(import.meta.url), "utf8").split("\n");
    console.log(src.slice(1).filter((l) => l.startsWith("//")).map((l) => l.replace(/^\/\/ ?/, "")).join("\n"));
    process.exit(0);
  }
  if (v === undefined) die(`${a} needs a value`);
  if (a === "--transcript") args.transcripts.push(v);
  else if (["--task", "--state", "--data", "--out", "--projects"].includes(a)) args[a.slice(2)] = v;
  else die(`unknown argument: ${a}`);
  i++;
}
for (const k of ["task", "state", "data", "out"]) if (!args[k]) die(`--${k} is required`);

function die(msg, code = 1) {
  console.error(`fm-nm-conversation: ${msg}`);
  process.exit(code);
}
const nothing = (msg) => die(msg, 3);

const REDACTIONS = [
  /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----/g,
  /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*/g,
  /(api[_-]?key|access[_-]?token|secret[_-]?(?:key|token)?|password|passwd|bearer|authorization)\s*[:=]\s*['"]?[A-Za-z0-9_\-./+=]{12,}/gi,
  /\b(password|passwd|pwd|passphrase)\s*[:=]\s*['"]?[^\s'"]{4,}/gi,
  /\bpassword\s+is\s+['"][^'"\s]{4,}['"]/gi,
  /\bbearer\s+[A-Za-z0-9._~+/=-]{20,}/gi,
  /\bsk-[A-Za-z0-9_-]{20,}/g,
  /sk-[A-Za-z0-9]{20,}/g,
  /gh[pousr]_[A-Za-z0-9]{20,}/g,
  /github_pat_[A-Za-z0-9_]{20,}/g,
  /xox[abeprs]-[A-Za-z0-9-]{10,}/g,
  /xapp-[A-Za-z0-9-]{10,}/g,
  /https:\/\/hooks\.slack\.com\/services\/[A-Za-z0-9/_-]+/g,
  /AKIA[0-9A-Z]{16}/g,
  /eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/g,
  /[a-z][a-z0-9+.-]*:\/\/[^\s/:@]+:[^\s/@]+@/gi,
];

const counts = { redactions: 0, pasted_omitted: 0, pasted_kept_as_dictation: 0, reminders_removed: 0 };
function redact(text) {
  for (const re of REDACTIONS) {
    text = text.replace(re, () => {
      counts.redactions++;
      return "[REDACTED]";
    });
  }
  return text;
}

// Dictated prose, by shape; see the header for why and for its known limit.
function isDictation(block) {
  const lines = block.split("\n").filter((l) => l.trim());
  if (lines.length === 0 || lines.length > 8 || block.length / lines.length < 120) return false;
  if (/^\s*(From|To|Cc|Bcc|Subject|Sent|Date|Reply-To):/im.test(block)) return false;
  if (/wrote:\s*$/m.test(block) || /^\s*>/m.test(block)) return false;
  if (/^\s*(Hi|Hello|Dear|Hey)\b[^\n]{0,40},\s*$/im.test(block)) return false;
  if (/^\s*(Best|Best regards|Kind regards|Regards|Thanks|Thank you|Cheers|Sincerely)[,!.]?\s*$/im.test(block)) return false;
  if (/^\s*[[{]/m.test(block) || block.includes("```") || /^\s*[[(]?\d{2,4}[-:/]\d/m.test(block)) return false;
  return /\b(I|I'm|I've|I'd|we|let's|my|our|you)\b/i.test(block);
}

const PASTED_BLOCK = /<pasted_content id="?([^"> ]+)"?[^>]*>([\s\S]*?)<\/pasted_content id="?\1"?[^>]*>/g;
// The turn as typed: every closed paste wrapper replaced by what was pasted.
const unwrapPasted = (text) => text.replace(PASTED_BLOCK, (_m, _id, inner) => inner);

let dictated = false;
function stripPasted(text) {
  dictated = false;
  text = text.replace(PASTED_BLOCK, (m, _id, inner) => {
    if (isDictation(inner)) {
      counts.pasted_kept_as_dictation++;
      dictated = true;
      return inner;
    }
    counts.pasted_omitted++;
    return `[pasted material omitted: ${m.length} characters]`;
  });
  // An unterminated block is pasted material to the end of the turn.
  return text.replace(/<pasted_content[^>]*>[\s\S]*$/g, (m) => {
    counts.pasted_omitted++;
    return `[pasted material omitted: ${m.length} characters]`;
  });
}

function stripReminders(text) {
  return text.replace(/<system-reminder>[\s\S]*?<\/system-reminder>/g, () => {
    counts.reminders_removed++;
    return "";
  });
}

const normalize = (s) => s.replace(/\s+/g, " ").trim();
const digest = (s) => createHash("sha256").update(normalize(s)).digest("hex");

// Machine-shaped terminal input: slash commands and their output, shell
// escapes, interrupt notices, notifications that arrived as typed text.
const MACHINE_PREFIXES = ["<command-", "<local-command", "<bash-", "<task-notification", "<user-prompt-submit-hook", "[Request interrupted", "Caveat: "];
const FIRSTMATE_PREFIXES = ["[fm-from-firstmate]"];
// Automated notifications firstmate's own scripts type into the pane
// (bin/fm-worker-wake.sh, bin/fm-codex-relay.sh): pipeline state, never scope.
const NOTIFICATION_PREFIXES = ["[crewmate watcher-wake]", "[firstmate worker-wake]", "[firstmate wake relay]"];

function readMeta(file) {
  const meta = {};
  if (!fs.existsSync(file)) return null;
  for (const line of fs.readFileSync(file, "utf8").split("\n")) {
    const eq = line.indexOf("=");
    if (eq > 0) meta[line.slice(0, eq)] = line.slice(eq + 1);
  }
  return meta;
}

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return null;
  if (content.some((b) => b && b.type === "tool_result")) return null;
  const parts = content.filter((b) => b && b.type === "text" && typeof b.text === "string").map((b) => b.text);
  return parts.length ? parts.join("\n") : null;
}

const dropped = { assistant: 0, tool: 0, meta: 0, non_human: 0, machine: 0, notification: 0, sidechain: 0, pasted_only: 0, launch_brief: 0 };

// One candidate per human-origin record: {at, text, session}, plus
// {at, text, context, answer: true} per AskUserQuestion answer.
function candidates(file) {
  const out = [];
  const session = path.basename(file, ".jsonl");
  const askIds = new Set();
  for (const line of fs.readFileSync(file, "utf8").split("\n")) {
    if (!line.trim()) continue;
    let e;
    try {
      e = JSON.parse(line);
    } catch {
      continue;
    }
    if (e.type === "assistant") {
      dropped.assistant++;
      // Only the tool name and id are read, to recognise the answer later.
      const blocks = e.message && Array.isArray(e.message.content) ? e.message.content : [];
      for (const b of blocks) if (b && b.type === "tool_use" && b.name === "AskUserQuestion") askIds.add(b.id);
      continue;
    }
    let origin;
    let content;
    let at = e.timestamp;
    if (e.type === "user") {
      if (e.toolUseResult !== undefined) {
        const blocks = e.message && Array.isArray(e.message.content) ? e.message.content : [];
        const result = blocks.find((b) => b && b.type === "tool_result");
        const r = e.toolUseResult;
        if (result && askIds.has(result.tool_use_id) && !result.is_error && r && typeof r.answers === "object" && r.answers) {
          for (const [question, answer] of Object.entries(r.answers)) {
            if (typeof answer !== "string" || !answer.trim()) continue;
            const note = r.annotations && r.annotations[question] && r.annotations[question].notes;
            const text = typeof note === "string" && note.trim() ? `${answer}\nNote: ${note}` : answer;
            out.push({ at, text, context: question.slice(0, 2000), answer: true });
          }
          continue;
        }
        dropped.tool++;
        continue;
      }
      if (e.isSidechain) {
        dropped.sidechain++;
        continue;
      }
      if (e.isMeta) {
        dropped.meta++;
        continue;
      }
      origin = e.origin;
      content = e.message && e.message.content;
    } else if (e.type === "attachment" && e.attachment && e.attachment.type === "queued_command") {
      const a = e.attachment;
      if (a.isMeta) {
        dropped.meta++;
        continue;
      }
      if (a.commandMode !== "prompt") {
        dropped.machine++;
        continue;
      }
      origin = a.origin;
      content = a.prompt;
      at = a.timestamp || at;
    } else {
      continue;
    }
    if (!origin || origin.kind !== "human") {
      dropped.non_human++;
      continue;
    }
    const text = textOf(content);
    if (text === null) {
      dropped.tool++;
      continue;
    }
    out.push({ at, text, session });
  }
  return out;
}

function sessionStart(file) {
  for (const line of fs.readFileSync(file, "utf8").split("\n")) {
    if (!line.trim()) continue;
    try {
      const e = JSON.parse(line);
      if (e.timestamp) return Date.parse(e.timestamp) / 1000;
    } catch {
      // a partial line; keep looking
    }
  }
  return NaN;
}

const meta = readMeta(path.join(args.state, `${args.task}.meta`));
let transcripts = args.transcripts.map((t) => path.resolve(t));
if (transcripts.length === 0) {
  if (!meta) nothing(`no meta for ${args.task}`);
  if (meta.harness !== "claude") nothing(`harness ${meta.harness || "unknown"} has no supported transcript`);
  if (!meta.worktree) nothing("meta records no worktree");
  const projects = args.projects || path.join(process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), ".claude"), "projects");
  const dir = path.join(projects, meta.worktree.replace(/[^A-Za-z0-9]/g, "-"));
  if (!fs.existsSync(dir)) nothing(`no transcript directory for ${meta.worktree}`);
  // A pool worktree is reused across tasks, so only sessions begun after this
  // task was spawned are its own. 120s of slack covers clock skew between the
  // spawn stamp and the harness's first record.
  const spawned = Number(meta.spawned_at || 0);
  transcripts = fs
    .readdirSync(dir)
    .filter((f) => f.endsWith(".jsonl"))
    .map((f) => path.join(dir, f))
    .filter((f) => fs.statSync(f).isFile() && sessionStart(f) >= spawned - 120);
}
if (transcripts.length === 0) nothing("no session transcript for this task");

const ledgerFile = path.join(args.state, `${args.task}.sends`);
const ledger = new Set();
if (fs.existsSync(ledgerFile)) {
  for (const line of fs.readFileSync(ledgerFile, "utf8").split("\n")) {
    const sha = line.split("\t")[1];
    if (sha) ledger.add(sha.trim());
  }
}
const ledgerPresent = fs.existsSync(ledgerFile);

let briefLead = "";
const briefFile = path.join(args.data, args.task, "brief.md");
if (fs.existsSync(briefFile)) {
  briefLead = normalize(fs.readFileSync(briefFile, "utf8").split("\n").find((l) => l.trim()) || "");
}

const all = transcripts
  .flatMap(candidates)
  .sort((a, b) => String(a.at).localeCompare(String(b.at)));

const turns = [];
let unverified = 0;
let answers = 0;
let first = true;
for (const c of all) {
  const raw = c.text;
  const typed = unwrapPasted(raw);
  const lead = typed.trimStart();
  if (c.answer) {
    const text = redact(stripPasted(raw)).trim();
    const context = redact(c.context).trim();
    const turn = { kind: "turn", role: "captain", text, basis: "the captain's answer to the coding agent's AskUserQuestion prompt", context };
    if (c.at && !Number.isNaN(Date.parse(c.at))) turn.at = new Date(Date.parse(c.at)).toISOString().replace(/\.\d{3}Z$/, "Z");
    if (text) turns.push(turn);
    answers++;
    continue;
  }
  const isLaunch = first && briefLead.length >= 20 && normalize(raw).startsWith(briefLead);
  first = false;
  if (isLaunch) {
    dropped.launch_brief++;
    continue;
  }
  if (MACHINE_PREFIXES.some((p) => lead.startsWith(p))) {
    dropped.machine++;
    continue;
  }
  if (NOTIFICATION_PREFIXES.some((p) => lead.startsWith(p))) {
    dropped.notification++;
    continue;
  }
  let role = "captain";
  let basis;
  let body = raw;
  if (FIRSTMATE_PREFIXES.some((p) => lead.startsWith(p))) {
    role = "dispatcher";
    basis = "firstmate message marker";
    body = typed;
  } else if (ledger.has(digest(raw)) || ledger.has(digest(typed))) {
    role = "dispatcher";
    basis = "firstmate send ledger";
    body = typed;
  } else if (ledgerPresent) {
    basis = "typed in the crewmate window (origin=human); no firstmate send matched";
  } else {
    basis = "typed in the crewmate window (origin=human); unverified: no firstmate send ledger for this task";
  }
  const text = redact(stripReminders(stripPasted(body))).trim();
  if (dictated) basis += "; includes pasted text kept as the captain's own dictated prose (classified by shape)";
  if (!text || /^(\[pasted material omitted: \d+ characters\]\s*)+$/.test(text)) {
    dropped.pasted_only++;
    continue;
  }
  const prev = turns[turns.length - 1];
  if (prev && prev.role === role && prev.text === text) continue;
  if (basis.includes("unverified")) unverified++;
  const turn = { kind: "turn", role, text, basis };
  if (c.at && !Number.isNaN(Date.parse(c.at))) turn.at = new Date(Date.parse(c.at)).toISOString().replace(/\.\d{3}Z$/, "Z");
  turns.push(turn);
}
if (turns.length === 0) nothing("no captain or dispatcher turn in the transcripts");

const sessions = [...new Set(transcripts.map((t) => path.basename(t, ".jsonl")))];
const provenance = {
  kind: "provenance",
  producer: "firstmate bin/fm-nm-conversation.mjs",
  task: args.task,
  sessions: sessions.join(","),
  built_at: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"),
  dispatcher_ledger: ledgerPresent ? "present" : "absent",
  unverified_captain_turns: unverified,
  question_answers: answers,
  pasted_omitted: counts.pasted_omitted,
  pasted_kept_as_dictation: counts.pasted_kept_as_dictation,
  redactions: counts.redactions,
  dropped: Object.entries(dropped).map(([k, v]) => `${k}=${v}`).join(" "),
};
const body = [provenance, ...turns].map((l) => JSON.stringify(l)).join("\n") + "\n";
fs.writeFileSync(args.out, body, { mode: 0o600 });
const captain = turns.filter((t) => t.role === "captain").length;
console.log(
  `conversation: ${captain} captain and ${turns.length - captain} dispatcher turn(s) from ${sessions.length} session(s); ` +
    `${answers} of them answers to the coding agent's questions; ` +
    `${counts.redactions} credential(s) redacted, ${counts.pasted_omitted} pasted block(s) omitted, ${counts.pasted_kept_as_dictation} kept as dictation, ${unverified} unverified attribution(s); dropped ${provenance.dropped}`,
);
