#!/usr/bin/env node
// fm-pr-facts.mjs - the one GitHub reader for this home's pull requests.
//
// bin/fm-pr-facts.sh is the command and owns the contract its callers use;
// this file is the implementation, and the fleet view imports it so its own
// 3 s read goes through the same lock, file and request as everyone else's.
// docs/crowsnest.md "GitHub is read beside the view, not inside a refresh"
// records why it exists and what it measured.
//
// ONE REQUEST. Every question goes into a single GraphQL query, one alias per
// PR or branch, so the cost of a round does not grow with the fleet: measured
// 2026-12-29, ten PRs and branch lookups across three repositories cost 1
// point and answered in 1.0 to 1.3 s. The account's 5,000 points an hour are
// shared with every worker and with firstmate.
//
// WHAT IS ASKED.
//   - Every PR recorded in this home: the `pr=` of every state/<id>.meta. One
//     the saved answer already shows MERGED is not asked again unless the read
//     is forced, because nothing about it can change. A CLOSED one is asked
//     again: it can be reopened, and then go green or merge.
//   - Anything an open caller registers in state/.pr-facts.targets.<pid>
//     (the fleet view's branch lookups and reported PRs). A file whose process
//     has gone is ignored.
//
// THE ANSWER, state/.pr-facts.json, schema fm-pr-facts.v1, written whole and
// renamed into place:
//   read_epoch   when GitHub last answered a whole round
//   round        the last attempt: {started, answered, ok, error, ms, aliases}
//   rate         {limit, remaining, used, cost, reset_epoch}, from the answer's
//                own rateLimit field, which costs nothing
//   min_interval_s, slowed   the spacing the rate rule imposes, and its words
//   prs          {"owner/repo#n": {read_epoch, hash, error, data}}. data is the
//                object `gh pr view --json statusCheckRollup,headRefOid,
//                headRefName,headRepository,headRepositoryOwner,createdAt,state`
//                prints, plus number, isDraft, merged, mergeable, baseRefName,
//                baseRefTip (the base branch's tip now) and each check's link
//                (detailsUrl or targetUrl), so a caller written against gh's
//                shape reads it unchanged
//   heads        {"owner/repo:branch": {read_epoch, hash, error, urls}}: the
//                PRs from that branch, newest first, as `gh pr list --head`
// Keys fold owner and repository to lower case, exactly as bin/fm-pr-lib.sh's
// fm_pr_github_slug_fold does. A key GitHub could not answer keeps its last
// data and read_epoch and carries the reason in `error`; a round that failed
// outright changes no data at all. A good answer is never replaced by a worse
// one, and never made to look newer than it is.
//
// ROUNDS AND THE LOCK. A read asks GitHub only when the saved answer is older
// than the caller's --max-age (and the rate rule's spacing). The asker holds
// state/.pr-facts.lock, created exclusively and holding its pid; a second
// caller waits for that round instead of starting another, up to
// ROUND_TIMEOUT_MS plus a margin. A lock whose pid is dead is taken over. A
// round gives up after ROUND_TIMEOUT_MS.
//
// THE RATE RULE (nextInterval). At SLOW_BELOW points left or more, no extra
// spacing. Below it, rounds are spaced so this home spends at most half of
// what is left before the allowance resets. At PAUSE_AT or fewer, no round
// until the reset. The saved answer says so in `slowed`.
//
// IPv4 ONLY. Measured 2026-12-29 on the captain's machine, every lookup of
// api.github.com waited 10 to 15 s on an IPv6 question that was never answered
// while the IPv4 one took 10 ms, and GitHub publishes no IPv6 address for it.
//
// Knobs (tests and measurement):
//   FM_PR_FACTS_URL      GraphQL endpoint, default https://api.github.com/graphql.
//                        When set, FM_PR_FACTS_TOKEN must be set too: the
//                        captain's token is never sent anywhere but GitHub.
//   FM_PR_FACTS_TOKEN    token to send; default GH_TOKEN, GITHUB_TOKEN, then
//                        `gh auth token`
//   FM_PR_FACTS_TIMEOUT_MS  the give-up time for one round (default 10000)
import fs from "node:fs";
import path from "node:path";
import http from "node:http";
import https from "node:https";
import crypto from "node:crypto";
import dns from "node:dns";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";

export const ROUND_TIMEOUT_MS = Number(process.env.FM_PR_FACTS_TIMEOUT_MS) || 10000;
export const SLOW_BELOW = 1000;
export const PAUSE_AT = 50;
const DEFAULT_URL = "https://api.github.com/graphql";
const SCHEMA = "fm-pr-facts.v1";
const nowEpoch = () => Math.floor(Date.now() / 1000);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export const factsPaths = (stateDir) => ({
  file: path.join(stateDir, ".pr-facts.json"),
  lock: path.join(stateDir, ".pr-facts.lock"),
  targetsPrefix: ".pr-facts.targets.",
});

export function parsePrUrl(url) {
  const m = /^https:\/\/github\.com\/([^/]+)\/([^/]+)\/pull\/([1-9][0-9]*)$/.exec(String(url ?? ""));
  if (!m) return null;
  return { key: `${m[1].toLowerCase()}/${m[2].toLowerCase()}#${m[3]}`, owner: m[1], repo: m[2], number: Number(m[3]) };
}

const PR_FIELDS = `url number state isDraft merged mergeable createdAt headRefOid headRefName baseRefName
  baseRef { target { oid } }
  headRepository { name nameWithOwner } headRepositoryOwner { login }
  commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) {
    pageInfo { hasNextPage }
    nodes { __typename
      ... on CheckRun { name status conclusion startedAt detailsUrl checkSuite { workflowRun { workflow { name } } } }
      ... on StatusContext { context state createdAt targetUrl } } } } } } }`;

// One request for every target, every value passed as a variable rather than
// spliced into the query text.
export function buildQuery(targets) {
  const vars = {};
  const decl = [];
  const parts = [];
  const aliases = [];
  (targets.prs ?? []).forEach((t, i) => {
    const a = `p${i}`;
    decl.push(`$${a}o: String!`, `$${a}r: String!`, `$${a}n: Int!`);
    Object.assign(vars, { [`${a}o`]: t.owner, [`${a}r`]: t.repo, [`${a}n`]: Number(t.number) });
    parts.push(`${a}: repository(owner: $${a}o, name: $${a}r) { pullRequest(number: $${a}n) { ...F } }`);
    aliases.push({ alias: a, kind: "pr", key: t.key });
  });
  (targets.heads ?? []).forEach((t, i) => {
    const a = `h${i}`;
    decl.push(`$${a}o: String!`, `$${a}r: String!`, `$${a}b: String!`);
    Object.assign(vars, { [`${a}o`]: t.owner, [`${a}r`]: t.repo, [`${a}b`]: t.branch });
    parts.push(`${a}: repository(owner: $${a}o, name: $${a}r) { pullRequests(headRefName: $${a}b, first: 5, ` +
      `states: [OPEN, CLOSED, MERGED], orderBy: {field: CREATED_AT, direction: DESC}) { nodes { ...F } } }`);
    aliases.push({ alias: a, kind: "head", key: t.key });
  });
  const query = `query${decl.length ? `(${decl.join(", ")})` : ""} {
  rateLimit { limit remaining used cost resetAt }
  ${parts.join("\n  ")}
}
fragment F on PullRequest { ${PR_FIELDS} }`;
  return { query, variables: vars, aliases };
}

// A GraphQL PullRequest in the shape `gh pr view --json` prints, which is gh's
// own flattening: the last commit's rollup contexts, each CheckRun carrying
// its workflow's name as `workflowName`, and a StatusContext's creation time
// as `startedAt` (captured from gh 2026-12-29, tests/fixtures/crowsnest-snapshot).
export function ghShape(pr) {
  const rollup = pr?.commits?.nodes?.[0]?.commit?.statusCheckRollup?.contexts;
  const checks = (rollup?.nodes ?? []).map((n) => n.__typename === "StatusContext"
    ? { __typename: "StatusContext", context: n.context ?? "", state: n.state ?? "", startedAt: n.createdAt ?? "",
        targetUrl: n.targetUrl ?? "" }
    : { __typename: "CheckRun", name: n.name ?? "", status: n.status ?? "", conclusion: n.conclusion ?? "",
        startedAt: n.startedAt ?? "", workflowName: n.checkSuite?.workflowRun?.workflow?.name ?? "",
        detailsUrl: n.detailsUrl ?? "" });
  return {
    shape: {
      number: pr?.number ?? 0,
      statusCheckRollup: checks,
      headRefOid: pr?.headRefOid ?? "",
      headRefName: pr?.headRefName ?? "",
      headRepository: { name: pr?.headRepository?.name ?? "", nameWithOwner: pr?.headRepository?.nameWithOwner ?? "" },
      headRepositoryOwner: { login: pr?.headRepositoryOwner?.login ?? "" },
      baseRefName: pr?.baseRefName ?? "",
      baseRefTip: pr?.baseRef?.target?.oid ?? "",
      createdAt: pr?.createdAt ?? "",
      state: pr?.state ?? "",
      isDraft: pr?.isDraft === true,
      merged: pr?.merged === true,
      mergeable: pr?.mergeable ?? "",
    },
    truncated: rollup?.pageInfo?.hasNextPage === true,
  };
}

const hashOf = (v) => crypto.createHash("sha1").update(JSON.stringify(v)).digest("hex").slice(0, 16);
const oneLine = (s) => String(s ?? "").replace(/[\t\r\n\x1f]+/g, " ").slice(0, 200);

export const emptyFacts = () => ({
  schema: SCHEMA, read_epoch: 0, round: null, rate: null, min_interval_s: 0, slowed: "", prs: {}, heads: {},
});

export function loadFacts(file) {
  try {
    const c = JSON.parse(fs.readFileSync(file, "utf8"));
    if (c?.schema === SCHEMA) return { ...emptyFacts(), ...c, prs: c.prs ?? {}, heads: c.heads ?? {} };
  } catch { /* absent or unreadable: nothing known yet */ }
  return emptyFacts();
}

function saveFacts(file, facts) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(facts));
  fs.renameSync(tmp, file);
}

// What the answer says, without when it was read, so a round that confirms
// what was already known is not mistaken for a change.
export const contentHash = (facts) => hashOf([
  Object.entries(facts.prs).map(([k, v]) => [k, v.hash, v.error]).sort(),
  Object.entries(facts.heads).map(([k, v]) => [k, v.hash, v.error]).sort(),
]);

const fresh = (value, when) => ({ read_epoch: when, hash: hashOf(value), error: "", ...(Array.isArray(value) ? { urls: value } : { data: value }) });
const kept = (old, why) => ({ read_epoch: 0, hash: "", ...(old ?? {}), error: oneLine(why) });
const TRUNCATED = "more than 100 checks; only the first 100 are counted";

// Fold one answer in. Every alias GitHub answered gets a fresh entry; one it
// could not answer keeps what it had and says why. Returns the number of
// aliases that failed.
export function applyAnswer(facts, aliases, body, when = nowEpoch()) {
  const data = body?.data ?? {};
  const errs = new Map();
  for (const e of body?.errors ?? []) {
    const a = Array.isArray(e?.path) ? e.path[0] : "";
    errs.set(a, oneLine(e?.message || e?.type || "GitHub reported an error"));
  }
  let failed = 0;
  const putPr = (key, pr) => {
    const { shape, truncated } = ghShape(pr);
    facts.prs[key] = fresh(shape, when);
    if (truncated) facts.prs[key].error = TRUNCATED;
  };
  for (const { alias, kind, key } of aliases) {
    const node = data[alias];
    const why = errs.get(alias);
    if (kind === "pr") {
      if (!node?.pullRequest) { facts.prs[key] = kept(facts.prs[key], why || "GitHub has no such pull request"); failed++; continue; }
      putPr(key, node.pullRequest);
    } else {
      const nodes = node?.pullRequests?.nodes;
      if (!Array.isArray(nodes)) { facts.heads[key] = kept(facts.heads[key], why || "GitHub could not list this branch's PRs"); failed++; continue; }
      const urls = [];
      for (const pr of nodes) {
        const p = parsePrUrl(pr?.url);
        if (!p) continue;
        urls.push(pr.url);
        putPr(p.key, pr);
      }
      facts.heads[key] = fresh(urls, when);
    }
  }
  const r = data.rateLimit;
  if (r) {
    facts.rate = { limit: r.limit, remaining: r.remaining, used: r.used, cost: r.cost,
      reset_epoch: Math.floor(Date.parse(r.resetAt) / 1000) || 0 };
  }
  return failed;
}

// The rate rule: the least spacing between rounds, in seconds, and its words.
export function nextInterval(rate, now = nowEpoch()) {
  if (!rate || typeof rate.remaining !== "number") return { s: 0, slowed: "" };
  const cost = Math.max(1, Number(rate.cost) || 1);
  const left = rate.remaining;
  const reset = rate.reset_epoch || now;
  const toReset = Math.max(1, reset - now);
  if (left <= PAUSE_AT) {
    const at = new Date(reset * 1000).toTimeString().slice(0, 5);
    return { s: toReset, slowed: `GitHub paused until ${at}: ${left} points left` };
  }
  if (left >= SLOW_BELOW) return { s: 0, slowed: "" };
  const s = Math.ceil((toReset * cost) / (left / 2));
  return { s, slowed: `GitHub slowed: ${left} points left, a read every ${s}s at most` };
}

const ipv4 = (host, opts, cb) => {
  if (typeof opts === "function") { cb = opts; opts = {}; }
  dns.lookup(host, { ...opts, family: 4 }, cb);
};

// POST one request over a kept-alive connection: a caller that lives, such as
// the fleet view, pays one lookup and one handshake for all its rounds.
export function makeTransport(url = process.env.FM_PR_FACTS_URL || DEFAULT_URL) {
  const u = new URL(url);
  const mod = u.protocol === "http:" ? http : https;
  const agent = new mod.Agent({ keepAlive: true, maxSockets: 1 });
  const send = (token, payload, timeoutMs = ROUND_TIMEOUT_MS) => new Promise((resolve) => {
    const body = JSON.stringify(payload);
    let settled = false;
    const done = (v) => { if (!settled) { settled = true; resolve(v); } };
    const req = mod.request(u, {
      method: "POST", agent, lookup: ipv4,
      headers: { authorization: `bearer ${token}`, "content-type": "application/json",
        "content-length": Buffer.byteLength(body), "user-agent": "fm-pr-facts" },
    }, (res) => {
      let text = "";
      res.setEncoding("utf8").on("data", (d) => { text += d; });
      res.on("end", () => {
        let json = null;
        try { json = JSON.parse(text); } catch { /* reported below */ }
        if (res.statusCode !== 200) {
          done({ ok: false, refused: res.statusCode === 401,
            error: res.statusCode === 401 ? "GitHub refused the token" : `GitHub answered HTTP ${res.statusCode}${json?.message ? `: ${oneLine(json.message)}` : ""}` });
        } else if (!json) done({ ok: false, error: "GitHub's answer could not be read" });
        else done({ ok: true, body: json });
      });
      res.on("error", (e) => done({ ok: false, error: oneLine(e.message) }));
    });
    req.setTimeout(timeoutMs, () => {
      req.destroy();
      done({ ok: false, error: `GitHub did not answer within ${Math.round(timeoutMs / 1000)}s` });
    });
    req.on("error", (e) => done({ ok: false, error: oneLine(e.message) }));
    req.end(body);
  });
  return { send, close: () => agent.destroy() };
}

export function resolveToken() {
  if (process.env.FM_PR_FACTS_URL) return process.env.FM_PR_FACTS_TOKEN || "";
  for (const v of ["FM_PR_FACTS_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"]) if (process.env[v]) return process.env[v];
  try {
    return execFileSync("gh", ["auth", "token"], { encoding: "utf8", timeout: 5000, stdio: ["ignore", "pipe", "ignore"] }).trim();
  } catch { return ""; }
}

const pidAlive = (pid) => {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try { process.kill(pid, 0); return true; } catch (e) { return e.code === "EPERM"; }
};

// The last `pr=` of every task record in this home.
export function recordedTargets(stateDir) {
  const prs = [];
  let names = [];
  try { names = fs.readdirSync(stateDir); } catch { return prs; }
  for (const n of names) {
    if (!n.endsWith(".meta") || n.startsWith(".")) continue;
    let text = "";
    try { text = fs.readFileSync(path.join(stateDir, n), "utf8"); } catch { continue; }
    let url = "";
    for (const line of text.split("\n")) if (line.startsWith("pr=")) url = line.slice(3).trim();
    const p = parsePrUrl(url);
    if (p) prs.push(p);
  }
  return prs;
}

// Everything to ask: recorded PRs plus every live caller's registered extras.
export function allTargets(stateDir, extra = null) {
  const prs = new Map(), heads = new Map();
  const add = (t) => {
    for (const p of t?.prs ?? []) if (p?.key) prs.set(p.key, p);
    for (const h of t?.heads ?? []) if (h?.key) heads.set(h.key, h);
  };
  add({ prs: recordedTargets(stateDir) });
  add(extra);
  const { targetsPrefix } = factsPaths(stateDir);
  let names = [];
  try { names = fs.readdirSync(stateDir); } catch { /* no state yet */ }
  for (const n of names) {
    if (!n.startsWith(targetsPrefix)) continue;
    if (!pidAlive(Number(n.slice(targetsPrefix.length)))) continue;
    try { add(JSON.parse(fs.readFileSync(path.join(stateDir, n), "utf8"))); } catch { /* being rewritten */ }
  }
  return { prs: [...prs.values()], heads: [...heads.values()] };
}

// A caller's standing extra questions, kept beside the answer while it lives.
export function registerTargets(stateDir, targets) {
  const file = path.join(stateDir, `${factsPaths(stateDir).targetsPrefix}${process.pid}`);
  fs.mkdirSync(stateDir, { recursive: true });
  const tmp = `${file}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify({ prs: targets?.prs ?? [], heads: targets?.heads ?? [] }));
  fs.renameSync(tmp, file);
  return () => { try { fs.unlinkSync(file); } catch { /* already gone */ } };
}

function takeLock(lock) {
  try {
    fs.mkdirSync(path.dirname(lock), { recursive: true });
    fs.writeFileSync(lock, String(process.pid), { flag: "wx" });
    return true;
  } catch { /* held */ }
  let holder = 0;
  try { holder = Number(fs.readFileSync(lock, "utf8").trim()); } catch { return false; }
  if (holder === process.pid || pidAlive(holder)) return false;
  // A dead holder's lock: remove it only if it is still that holder's.
  try { if (Number(fs.readFileSync(lock, "utf8").trim()) === holder) fs.unlinkSync(lock); } catch { /* raced */ }
  try { fs.writeFileSync(lock, String(process.pid), { flag: "wx" }); return true; } catch { return false; }
}
const dropLock = (lock) => {
  try { if (Number(fs.readFileSync(lock, "utf8").trim()) === process.pid) fs.unlinkSync(lock); } catch { /* gone */ }
};

let sharedTransport = null;
let cachedToken = null;

// One round, under the lock already held.
async function askGitHub(stateDir, facts, { force, extra, transport }) {
  const all = allTargets(stateDir, extra);
  const settled = (k) => facts.prs[k]?.data?.state === "MERGED";
  const targets = { prs: force ? all.prs : all.prs.filter((t) => !settled(t.key)), heads: all.heads };
  const started = Date.now();
  const n = targets.prs.length + targets.heads.length;
  let result;
  if (!n) result = { ok: true, idle: true };
  else {
    cachedToken ??= resolveToken();
    if (!cachedToken) { cachedToken = null; result = { ok: false, error: "no GitHub token (gh auth token gave none)" }; }
    else {
      const t = transport ?? (sharedTransport ??= makeTransport());
      const { query, variables, aliases } = buildQuery(targets);
      result = await t.send(cachedToken, { query, variables });
      // A refused token is forgotten, so the next round resolves it again: a
      // caller that lives, such as an open view, then recovers by itself once
      // `gh auth` is refreshed or switched rather than only on a restart.
      if (result.refused) cachedToken = null;
      if (result.ok) {
        if (!result.body?.data) result = { ok: false, error: oneLine(result.body?.errors?.[0]?.message || "GitHub answered nothing") };
        else result.failed = applyAnswer(facts, aliases, result.body, Math.floor(Date.now() / 1000));
      }
    }
  }
  const answered = Date.now();
  if (result.ok) facts.read_epoch = Math.floor(answered / 1000);
  const rule = nextInterval(facts.rate, Math.floor(answered / 1000));
  facts.min_interval_s = rule.s;
  facts.slowed = rule.slowed;
  facts.round = {
    started: Math.floor(started / 1000), started_ms: started, answered: Math.floor(answered / 1000), ok: !!result.ok,
    partial: (result.failed ?? 0) > 0, error: result.ok ? "" : result.error, ms: answered - started, aliases: n,
    asked: result.idle ? 0 : 1,
  };
  return facts;
}

// The contract bin/fm-pr-facts.sh exposes. Returns {facts, status} where
// status is 0 for an answer at most maxAge old from a complete round, 3 for
// an answer that is older than asked or partial (its round says why), and 4
// when nothing has ever been read.
//
// periodMs is for a caller that reads on a cadence, the fleet view: the answer
// counts as fresh while the round that produced it started less than about
// periodMs ago, whoever asked. Two views reading every 3 s therefore share
// each round rather than each asking on its own phase.
export async function readFacts(stateDir, { maxAge = 30, force = false, extra = null, transport = null,
  waitMs = ROUND_TIMEOUT_MS + 2000, periodMs = 0 } = {}) {
  const { file, lock } = factsPaths(stateDir);
  const stale = (f) => {
    if (force || !f.read_epoch) return true;
    if (nowEpoch() - f.read_epoch < (f.min_interval_s || 0)) return false;
    if (periodMs && f.round?.started_ms) return Date.now() - f.round.started_ms >= periodMs - 250;
    return nowEpoch() - f.read_epoch > maxAge;
  };
  let facts = loadFacts(file);
  if (stale(facts)) {
    const until = Date.now() + waitMs;
    const arrived = nowEpoch();
    for (;;) {
      if (takeLock(lock)) {
        try {
          facts = loadFacts(file);
          if (stale(facts)) {
            facts = await askGitHub(stateDir, facts, { force, extra, transport });
            saveFacts(file, facts);
          }
        } finally { dropLock(lock); }
        break;
      }
      // Somebody else is asking: wait for their round rather than start one,
      // and take any round answered since this caller arrived as its own.
      if (Date.now() > until) break;
      await sleep(100);
      if (!fs.existsSync(lock)) {
        facts = loadFacts(file);
        if (!stale(facts) || (facts.round?.answered ?? 0) >= arrived) break;
      }
    }
    facts = loadFacts(file);
  }
  const age = nowEpoch() - (facts.read_epoch || 0);
  const status = !facts.read_epoch ? 4
    : (age > Math.max(maxAge, facts.min_interval_s || 0) || facts.round?.partial || facts.round?.ok === false) ? 3 : 0;
  return { facts: { ...facts, age_s: facts.read_epoch ? age : null }, status };
}

export const closeTransport = () => { sharedTransport?.close(); sharedTransport = null; };
// For a caller leaving mid-round: the lock is released if it is this process's.
export const releaseLock = (stateDir) => dropLock(factsPaths(stateDir).lock);

async function cli(argv) {
  const opt = (name) => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : undefined; };
  const stateDir = opt("--state-dir");
  if (!stateDir) { process.stderr.write("fm-pr-facts: --state-dir is required\n"); return 2; }
  if (argv[0] === "read") {
    const maxAge = opt("--max-age") === undefined ? 30 : Number(opt("--max-age"));
    if (!Number.isFinite(maxAge) || maxAge < 0) { process.stderr.write("fm-pr-facts: --max-age needs seconds\n"); return 2; }
    const { facts, status } = await readFacts(stateDir, { maxAge, force: argv.includes("--force") });
    closeTransport();
    process.stdout.write(JSON.stringify(facts) + "\n");
    return status;
  }
  if (argv[0] === "soak") {
    // Measurement: read every --every seconds for SECONDS, as a view would.
    const secs = Number(argv[1]);
    const every = Number(opt("--every") || 3);
    const cpu0 = process.cpuUsage();
    const t0 = Date.now();
    let reads = 0;
    while (Date.now() - t0 < secs * 1000) {
      await readFacts(stateDir, { maxAge: every });
      reads++;
      await sleep(every * 1000);
    }
    closeTransport();
    const cpu = process.cpuUsage(cpu0);
    process.stdout.write(JSON.stringify({ reads, seconds: (Date.now() - t0) / 1000,
      cpu_ms: Math.round((cpu.user + cpu.system) / 1000), rate: loadFacts(factsPaths(stateDir).file).rate }) + "\n");
    return 0;
  }
  process.stderr.write("usage: fm-pr-facts.mjs (read [--max-age S] [--force] | soak SECONDS [--every S]) --state-dir DIR\n");
  return 2;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  process.exitCode = await cli(process.argv.slice(2));
}
