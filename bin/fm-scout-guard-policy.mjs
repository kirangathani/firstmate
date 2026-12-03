#!/usr/bin/env node
// Semantic policy for the scout write guard: may a worker whose task is still a
// SCOUT run this tool call?
//
// A scout's deliverable is a report. Its lab - its own worktree, temp and
// scratch directories, its own report folder and status file - is open to it,
// edits and detached scratch commits included, because all of it is discarded
// at cleanup. What it may not do until it is promoted to a crewmate is anything
// that leaves durable work outside that lab: write into another project work
// tree (including one nested inside its own), create, rename or delete a branch
// or tag, add a worktree outside scratch, commit onto a named branch, push, or
// open or merge a PR. Promotion is bin/fm-promote.sh, which only the captain
// (`! promote-to-crewmate` in the window) or firstmate may run; the worker's own
// tool call to it is refused here. See docs/scout-guard.md for the contract,
// the captain's ruling on the boundary, and the per-harness coverage record.
//
// Every refusal shows the captain's own wording and nothing else (his ruling,
// 2026-12-02). The code is for tests and logs only.
//
// The shell tokenizer and command-position analysis are imported from
// bin/fm-arm-command-policy.mjs, the sole owner of firstmate's shell
// classification. This policy never evaluates, expands, sources, or runs any
// byte of the submitted command; it inspects lexical command positions and the
// filesystem only. A target it cannot resolve statically ($VAR, $(...), a
// glob) is allowed, and so is a write performed by a program the command runs
// (a script, an interpreter, a build tool): the threat model is a cooperative
// worker that was told to implement, not an adversary. Those limits are
// recorded in docs/scout-guard.md.

import { Lexer, splitProgram, commandPosition } from "./fm-arm-command-policy.mjs";
import { existsSync, readFileSync, realpathSync, statSync } from "node:fs";
import { tmpdir, homedir } from "node:os";
import { basename as pathBasename, dirname, isAbsolute, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const DENY_MESSAGE =
  'ERROR! Scouts cannot edit outside of their own designated "lab". If you are the scout show this to captain immediately. If you want them to write code to be pushed upstream eventually, or code elsewhere on your computer, promote them to crewmate with "! promote-to-crewmate". As soon as you receive the promote-to-crewmate command, continue autonomously with your instructions from the captain or firstmate without waiting for a response from them.';

const SHELL_SINKS = new Set(["sh", "bash", "zsh", "dash", "ksh"]);
const PROMOTERS = new Set(["promote-to-crewmate", "fm-promote.sh"]);
const MAX_DEPTH = 3;

function basename(value) {
  return value.split("/").at(-1) ?? value;
}

function inside(child, parent) {
  return child === parent || child.startsWith(parent.endsWith("/") ? parent : `${parent}/`);
}

function safeReal(path) {
  try {
    return realpathSync(path);
  } catch {
    return path;
  }
}

// The real path of a target that may not exist yet: the deepest existing
// ancestor is resolved through symlinks and the rest is appended.
function resolveReal(target, cwd) {
  let path = target === "~" ? homedir() : target.startsWith("~/") ? `${homedir()}${target.slice(1)}` : target;
  path = isAbsolute(path) ? resolve(path) : resolve(cwd, path);
  let existing = path;
  const rest = [];
  while (!existsSync(existing) && existing !== "/") {
    rest.unshift(pathBasename(existing));
    existing = dirname(existing);
  }
  return [safeReal(existing), ...rest].join("/").replace(/\/+/g, "/");
}

function nearestWorkTree(real) {
  let dir = real;
  for (;;) {
    if (existsSync(`${dir}/.git`)) return dir;
    if (dir === "/") return "";
    dir = dirname(dir);
  }
}

function gitDirOf(workTree) {
  const dotGit = `${workTree}/.git`;
  try {
    if (statSync(dotGit).isDirectory()) return dotGit;
    const line = readFileSync(dotGit, "utf8").split("\n")[0];
    const match = line.match(/^gitdir:\s*(.+)$/);
    return match ? resolve(workTree, match[1].trim()) : "";
  } catch {
    return "";
  }
}

// A submodule of the lab is part of the lab: its git dir lives under a
// `modules/` directory of a git dir, where a separate worktree's never does.
function isSubmodule(workTree) {
  return /\/modules\//.test(gitDirOf(workTree));
}

function headIsNamedBranch(workTree) {
  const gitDir = gitDirOf(workTree);
  if (!gitDir) return false;
  try {
    return /^ref:\s*refs\/heads\//.test(readFileSync(`${gitDir}/HEAD`, "utf8"));
  } catch {
    return false;
  }
}

// "lab": the scout may write here. "other": a different project work tree, or
// the firstmate home outside this task's own report and status file.
function locate(real, ctx) {
  if (real === "/dev" || inside(real, "/dev")) return "lab";
  if (ctx.scratch.some((root) => inside(real, root))) return "lab";
  if (inside(real, ctx.reportDir) || real === ctx.statusFile) return "lab";
  const workTree = nearestWorkTree(real);
  if (workTree === ctx.lab) return "lab";
  if (inside(real, ctx.home)) return "other";
  if (!workTree) return "lab";
  if (inside(workTree, ctx.lab) && isSubmodule(workTree)) return "lab";
  // A repository that encloses the lab itself (a dotfiles repo at $HOME) is the
  // machine's environment, not a project.
  if (inside(ctx.lab, workTree)) return "lab";
  return "other";
}

function deny(code) {
  return { decision: "deny", code, reason: DENY_MESSAGE };
}

const ALLOW = { decision: "allow" };

function staticWord(word) {
  return word && word.literal && word.subs.length === 0 && !/[*?[]/.test(word.value) ? word.value : null;
}

function pathVerdict(word, cwd, ctx, code) {
  const value = typeof word === "string" ? word : staticWord(word);
  if (value === null || value === "") return undefined;
  return locate(resolveReal(value, cwd), ctx) === "other" ? deny(code) : undefined;
}

function splitOptions(words) {
  const options = [];
  const positionals = [];
  let ended = false;
  for (const word of words) {
    if (!ended && word.value === "--") {
      ended = true;
      continue;
    }
    if (!ended && word.value.startsWith("-") && word.value !== "-") options.push(word);
    else positionals.push(word);
  }
  return { options, positionals };
}

// --- git -------------------------------------------------------------------

const GIT_GLOBAL_WITH_VALUE = new Set(["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]);

// Read-only subcommands allowed against a project work tree outside the lab.
const GIT_READ_ONLY = new Set([
  "status", "log", "diff", "show", "rev-parse", "rev-list", "ls-files", "ls-tree", "ls-remote", "cat-file",
  "blame", "grep", "describe", "shortlog", "reflog", "merge-base", "name-rev", "for-each-ref", "show-ref",
  "show-branch", "whatchanged", "range-diff", "fetch", "help", "version", "count-objects", "check-ignore",
  "var", "cherry", "difftool",
]);

const GIT_HISTORY_WRITERS = new Set(["commit", "merge", "rebase", "cherry-pick", "revert", "am", "pull", "reset", "commit-tree"]);

function gitInvocation(position, cwd) {
  const words = position.words.slice(position.index + 1);
  let workdir = cwd;
  let unresolved = false;
  let i = 0;
  while (i < words.length) {
    const value = words[i].value;
    if (!value.startsWith("-")) break;
    const equals = value.indexOf("=");
    const name = equals === -1 ? value : value.slice(0, equals);
    if (GIT_GLOBAL_WITH_VALUE.has(name)) {
      const argument = equals === -1 ? words[i + 1] : { ...words[i], value: value.slice(equals + 1) };
      const literal = staticWord(argument);
      if (name === "-C") {
        if (literal === null) unresolved = true;
        else workdir = resolve(workdir, literal);
      } else if (name === "--work-tree") {
        if (literal === null) unresolved = true;
        else workdir = resolve(cwd, literal);
      } else if (name === "--git-dir") {
        if (literal === null) unresolved = true;
        else workdir = dirname(resolve(cwd, literal));
      }
      i += equals === -1 ? 2 : 1;
      continue;
    }
    i += 1;
  }
  return { workdir, unresolved, subcommand: words[i]?.value ?? "", args: words.slice(i + 1) };
}

function hasOption(options, shorts, longs) {
  return options.some((word) => {
    const value = word.value;
    if (value.startsWith("--")) return longs.some((long) => value === long || value.startsWith(`${long}=`));
    return [...value.slice(1)].some((letter) => shorts.includes(letter));
  });
}

function branchIsListOnly(args) {
  const { options, positionals } = splitOptions(args);
  if (hasOption(options, ["d", "D", "m", "M", "c", "C", "f", "u"], ["--delete", "--move", "--copy", "--force", "--set-upstream-to", "--unset-upstream", "--edit-description", "--track", "--no-track", "--create-reflog"])) return false;
  if (hasOption(options, ["l", "a", "r", "v"], ["--list", "--all", "--remotes", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at", "--format", "--sort", "--show-current", "--verbose"])) return true;
  return positionals.length === 0;
}

function tagIsListOnly(args) {
  const { options, positionals } = splitOptions(args);
  if (hasOption(options, ["d", "a", "s", "f", "m", "F", "u"], ["--delete", "--annotate", "--sign", "--force", "--message", "--file", "--local-user"])) return false;
  if (hasOption(options, ["l", "n", "v"], ["--list", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at", "--format", "--sort", "--verify"])) return true;
  return positionals.length === 0;
}

function readOnlyOther(subcommand, args) {
  if (GIT_READ_ONLY.has(subcommand)) return true;
  const first = args[0]?.value ?? "";
  if (subcommand === "branch") return branchIsListOnly(args);
  if (subcommand === "tag") return tagIsListOnly(args);
  if (subcommand === "worktree") return first === "list";
  if (subcommand === "stash") return first === "list" || first === "show";
  if (subcommand === "remote") return args.length === 0 || ["-v", "--verbose", "show", "get-url"].includes(first);
  if (subcommand === "config") return args.some((word) => /^--(get|get-all|get-regexp|list)$|^-l$/.test(word.value)) || first === "get" || first === "list";
  return subcommand === "" || subcommand === "--version" || subcommand === "--help";
}

function worktreeAddVerdict(args, workdir, ctx) {
  const rest = args.slice(1);
  const valueOptions = new Set(["-b", "-B", "--reason"]);
  let path = null;
  for (let i = 0; i < rest.length; i += 1) {
    const value = rest[i].value;
    if (value === "-b" || value === "-B") return deny("git-branch-create");
    if (valueOptions.has(value)) {
      i += 1;
      continue;
    }
    if (value.startsWith("-")) continue;
    path = rest[i];
    break;
  }
  const literal = staticWord(path);
  if (literal === null) return undefined;
  const real = resolveReal(literal, workdir);
  return ctx.scratch.some((root) => inside(real, root)) ? undefined : deny("git-worktree-add");
}

function classifyGit(position, cwd, ctx) {
  const { workdir, unresolved, subcommand, args } = gitInvocation(position, cwd);
  if (subcommand === "push") return deny("git-push");
  if (unresolved) return undefined;
  const real = resolveReal(workdir, cwd);
  const where = locate(real, ctx);
  if (where === "other") return readOnlyOther(subcommand, args) ? undefined : deny("git-other-worktree");

  const { options } = splitOptions(args);
  switch (subcommand) {
    case "branch":
      return branchIsListOnly(args) ? undefined : deny("git-branch-create");
    case "tag":
      return tagIsListOnly(args) ? undefined : deny("git-branch-create");
    case "checkout":
      return hasOption(options, ["b", "B"], ["--orphan"]) ? deny("git-branch-create") : undefined;
    case "switch":
      return hasOption(options, ["c", "C"], ["--create", "--force-create", "--orphan"]) ? deny("git-branch-create") : undefined;
    case "update-ref":
      return deny("git-branch-create");
    case "worktree": {
      const action = args[0]?.value ?? "";
      if (action === "add") return worktreeAddVerdict(args, real, ctx);
      if (action === "move" || action === "remove") return deny("git-worktree-add");
      return undefined;
    }
    default:
      if (GIT_HISTORY_WRITERS.has(subcommand)) {
        const workTree = nearestWorkTree(real);
        if (workTree && headIsNamedBranch(workTree)) return deny("git-named-branch-commit");
      }
      return undefined;
  }
}

// --- gh / gh-axi -----------------------------------------------------------

const PR_WRITES = new Set(["create", "merge", "edit", "ready", "reopen", "close"]);

function classifyGh(position) {
  const words = position.words.slice(position.index + 1).filter((word) => !word.value.startsWith("-"));
  if (words[0]?.value === "pr" && PR_WRITES.has(words[1]?.value ?? "")) return deny("pr-write");
  return undefined;
}

// --- file writers ----------------------------------------------------------

function classifyWriter(name, position, cwd, ctx) {
  const args = position.words.slice(position.index + 1);
  const { options, positionals } = splitOptions(args);
  const check = (words) => {
    for (const word of words) {
      const verdict = pathVerdict(word, cwd, ctx, "shell-write");
      if (verdict) return verdict;
    }
    return undefined;
  };
  switch (name) {
    case "tee": case "touch": case "rm": case "rmdir": case "mkdir": case "unlink": case "shred":
      return check(positionals);
    case "truncate":
      return check(positionals.filter((word, index) => !(index === 0 && options.some((o) => o.value === "-s"))));
    case "chmod": case "chown": case "chgrp":
      return check(positionals.slice(1));
    case "cp": case "mv": case "install": case "ln": case "rsync": {
      const target = args.findIndex((word) => word.value === "-t" || word.value.startsWith("--target-directory"));
      if (target !== -1) {
        const value = args[target].value.includes("=") ? args[target].value.split("=").slice(1).join("=") : staticWord(args[target + 1]);
        return value === null ? undefined : pathVerdict(value, cwd, ctx, "shell-write");
      }
      return positionals.length >= 2 ? check([positionals.at(-1)]) : undefined;
    }
    case "sed": case "perl": {
      if (!options.some((word) => /^-[a-zA-Z]*i/.test(word.value) || word.value.startsWith("--in-place"))) return undefined;
      // The first positional is the script, or the value of the first -e, which
      // splitOptions also counts as a positional; the rest are the files.
      return check(positionals.slice(1));
    }
    case "dd":
      for (const word of args) {
        if (word.value.startsWith("of=")) return pathVerdict(word.value.slice(3), cwd, ctx, "shell-write");
      }
      return undefined;
    case "patch": case "tar": case "unzip": {
      const flag = name === "unzip" ? "-d" : name === "patch" ? "-d" : "-C";
      const index = args.findIndex((word) => word.value === flag);
      const dir = index === -1 ? cwd : staticWord(args[index + 1]);
      if (name === "tar" && !options.some((word) => /^-?[a-zA-Z]*x/.test(word.value) || word.value === "--extract")) return undefined;
      return dir === null ? undefined : pathVerdict(dir, cwd, ctx, "shell-write");
    }
    default:
      return undefined;
  }
}

function redirectionVerdict(tokens, cwd, ctx) {
  for (let i = 0; i < tokens.length; i += 1) {
    const token = tokens[i];
    if (token.type !== "redir" || token.inlineTarget) continue;
    if (!token.value.includes(">")) continue;
    const verdict = pathVerdict(tokens[i + 1], cwd, ctx, "shell-write");
    if (verdict) return verdict;
  }
  return undefined;
}

function nestedPayloads(position) {
  const command = position.command;
  if (!command) return [];
  const name = basename(command.value);
  const rest = position.words.slice(position.index + 1);
  if (SHELL_SINKS.has(name)) {
    for (let i = 0; i < rest.length; i += 1) {
      if (!/^-[a-zA-Z]*c$/.test(rest[i].value)) continue;
      const payload = staticWord(rest[i + 1]);
      return payload === null ? [] : [payload];
    }
    return [];
  }
  if (name === "eval" && rest.length > 0 && rest.every((word) => staticWord(word) !== null)) return [rest.map((word) => word.value).join(" ")];
  return [];
}

function classifyCommand(command, cwdIn, ctx, depth) {
  if (depth > MAX_DEPTH) return ALLOW;
  const lexed = new Lexer(command).tokenize();
  if (lexed.error) return ALLOW;
  let cwd = cwdIn;
  const { nodes } = splitProgram(lexed.tokens);
  for (const node of nodes) {
    for (const token of node) {
      const contents = token.type === "group" ? [token.content] : token.type === "word" ? token.subs.map((sub) => sub.content) : [];
      for (const content of contents) {
        const nested = classifyCommand(content, cwd, ctx, depth + 1);
        if (nested.decision === "deny") return nested;
      }
    }
    const redirected = redirectionVerdict(node, cwd, ctx);
    if (redirected) return redirected;
    const position = commandPosition(node);
    if (!position.command || !position.command.literal) continue;
    const name = basename(position.command.value);
    const args = position.words.slice(position.index + 1);
    if (PROMOTERS.has(name)) return deny("self-promotion");
    if (name === "cd" || name === "pushd") {
      const target = staticWord(args.find((word) => !word.value.startsWith("-")));
      if (target !== null && target !== undefined) cwd = resolveReal(target, cwd);
      continue;
    }
    let verdict;
    if (name === "git") verdict = classifyGit(position, cwd, ctx);
    else if (name === "gh" || name === "gh-axi") verdict = classifyGh(position);
    else verdict = classifyWriter(name, position, cwd, ctx);
    if (verdict) return verdict;
    for (const payload of nestedPayloads(position)) {
      const nested = classifyCommand(payload, cwd, ctx, depth + 1);
      if (nested.decision === "deny") return nested;
    }
  }
  return ALLOW;
}

// apply_patch-style tools carry their targets inside the patch text.
function patchTargets(text) {
  const targets = [];
  for (const line of text.split("\n")) {
    const match = line.match(/^\*\*\* (?:Add|Update|Delete) File: (.+)$/) || line.match(/^\*\*\* Move to: (.+)$/);
    if (match) targets.push(match[1].trim());
  }
  return targets;
}

const EDIT_TOOLS = new Set(["edit", "write", "multiedit", "notebookedit", "create", "str_replace_editor", "str_replace_based_edit_tool"]);

// One normalized tool call: {tool, command, paths[], patch, cwd}.
export function decide(call, ctx) {
  const tool = String(call.tool ?? "").toLowerCase();
  const cwd = call.cwd ? safeReal(call.cwd) : ctx.lab;
  const paths = [...(call.paths ?? [])];
  if (call.patch) paths.push(...patchTargets(call.patch));
  for (const path of paths) {
    if (!path) continue;
    if (locate(resolveReal(path, cwd), ctx) === "other") return deny("edit-outside-lab");
  }
  if (call.command && !EDIT_TOOLS.has(tool)) {
    return classifyCommand(call.command, cwd, ctx, 0);
  }
  return ALLOW;
}

function readMeta(path) {
  const meta = {};
  for (const line of readFileSync(path, "utf8").split("\n")) {
    const equals = line.indexOf("=");
    if (equals > 0) meta[line.slice(0, equals)] = line.slice(equals + 1);
  }
  return meta;
}

export function contextFromMeta(metaPath, home, extraScratch = []) {
  const meta = readMeta(metaPath);
  const id = pathBasename(metaPath).replace(/\.meta$/, "");
  const stateDir = safeReal(dirname(metaPath));
  const realHome = safeReal(home || dirname(stateDir));
  // FM_SCOUT_SCRATCH_ROOTS (colon-separated) replaces the machine temp roots;
  // the suite needs it because its fixtures themselves live under /tmp.
  const machine = process.env.FM_SCOUT_SCRATCH_ROOTS !== undefined
    ? process.env.FM_SCOUT_SCRATCH_ROOTS.split(":")
    : ["/tmp", tmpdir(), process.env.TMPDIR];
  const scratch = [...machine, meta.tasktmp, ...extraScratch]
    .filter(Boolean)
    .map((root) => safeReal(resolve(root)));
  return {
    kind: meta.kind ?? "",
    lab: safeReal(meta.worktree ?? ""),
    home: realHome,
    reportDir: `${realHome}/data/${id}`,
    statusFile: `${stateDir}/${id}.status`,
    scratch: [...new Set(scratch)],
  };
}

// Harness payload -> normalized call. Claude and Codex send tool_name and
// tool_input; Grok sends toolName and toolInput.
export function callFromPayload(payload) {
  const input = payload.tool_input ?? payload.toolInput ?? payload.input ?? payload.args ?? {};
  const paths = [input.file_path, input.notebook_path, input.filePath, input.path].filter((value) => typeof value === "string");
  const patchText = [input.patch, input.patchText, input.input].find((value) => typeof value === "string" && value.includes("*** "));
  const command = typeof input.command === "string" ? input.command : Array.isArray(input.command) ? input.command.join(" ") : "";
  return {
    tool: payload.tool_name ?? payload.toolName ?? payload.tool ?? "",
    command,
    paths,
    patch: patchText ?? (command.includes("*** Begin Patch") ? command : ""),
    cwd: payload.cwd ?? "",
    scratch: typeof payload.scratchpad_dir === "string" ? [payload.scratchpad_dir] : [],
  };
}

function parseArguments(argv) {
  const result = { meta: "", home: "", tool: "", command: "", paths: [], cwd: "", stdin: true };
  for (let i = 0; i < argv.length; i += 1) {
    const name = argv[i];
    const value = argv[i + 1];
    if (["--meta", "--home", "--tool", "--command", "--path", "--cwd"].includes(name)) {
      if (value === undefined) throw new Error(`${name} requires a value`);
      if (name === "--path") result.paths.push(value);
      else result[name.slice(2)] = value;
      if (name !== "--meta" && name !== "--home") result.stdin = false;
      i += 1;
      continue;
    }
    throw new Error(`unknown argument: ${name}`);
  }
  return result;
}

function invokedDirectly() {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    return realpathSync(entry) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (invokedDirectly()) {
  try {
    const args = parseArguments(process.argv.slice(2));
    let call;
    if (args.stdin) {
      const raw = readFileSync(0, "utf8");
      call = raw.trim() ? callFromPayload(JSON.parse(raw)) : null;
    } else {
      call = { tool: args.tool, command: args.command, paths: args.paths, patch: "", cwd: args.cwd, scratch: [] };
    }
    const ctx = contextFromMeta(args.meta, args.home, call?.scratch ?? []);
    const result = !call || ctx.kind !== "scout" || !ctx.lab ? ALLOW : decide(call, ctx);
    process.stdout.write(result.decision === "allow" ? "allow\n" : `deny\t${result.code}\t${result.reason}\n`);
  } catch (error) {
    process.stderr.write(`${error.message}\n`);
    process.exitCode = 1;
  }
}
