// A stand-in for GitHub's GraphQL endpoint, for tests that must not reach the
// network. It answers the query bin/fm-pr-facts.mjs builds, from the query's
// own variables, and logs one line per request so a test can count them.
//
// argv: <port-file> <log-file>
// Behaviour is read from files beside the port file at each request, so a
// test can change it while the server runs:
//   <port-file>.delay_ms   milliseconds to wait before answering (default 0)
//   <port-file>.mode       ok | fail (HTTP 502) | alias-error (p0 errors)
//   <port-file>.remaining  the rateLimit.remaining to report (default 4900)
//   <port-file>.token      when present, a request bearing any other token is
//                          answered 401, as GitHub answers a revoked one
//   <port-file>.prs        JSON {"<owner>/<repo>#<n>": {state, headRefOid, checks}}
//                          overriding the default open PR with one green check
// Each log line is JSON: {at, aliases, auth}.
import fs from "node:fs";
import http from "node:http";

const [portFile, logFile] = process.argv.slice(2);
const read = (suffix, dflt) => {
  try { return fs.readFileSync(`${portFile}.${suffix}`, "utf8").trim(); } catch { return dflt; }
};

const prNode = (owner, repo, number, over = {}) => ({
  url: `https://github.com/${owner}/${repo}/pull/${number}`,
  number, state: over.state ?? "OPEN", isDraft: false, merged: over.state === "MERGED", mergeable: "MERGEABLE",
  createdAt: "2026-12-01T00:00:00Z", headRefOid: over.headRefOid ?? "a".repeat(40),
  headRefName: over.headRefName ?? `fm/task-${number}`, baseRefName: "main", baseRef: { target: { oid: "b".repeat(40) } },
  headRepository: { name: repo, nameWithOwner: `${owner}/${repo}` }, headRepositoryOwner: { login: owner },
  commits: { nodes: [{ commit: { statusCheckRollup: { contexts: { pageInfo: { hasNextPage: false }, nodes:
    over.checks ?? [{ __typename: "CheckRun", name: "test", status: "COMPLETED", conclusion: "SUCCESS",
      startedAt: "2026-12-01T00:01:00Z", detailsUrl: "https://example.invalid/run/1",
      checkSuite: { workflowRun: { workflow: { name: "CI" } } } }] } } } }] },
});

const server = http.createServer((req, res) => {
  let body = "";
  req.on("data", (d) => { body += d; });
  req.on("end", () => {
    let q = {};
    try { q = JSON.parse(body); } catch { /* answered as empty */ }
    const vars = q.variables ?? {};
    const aliases = [...new Set(Object.keys(vars).map((k) => k.slice(0, -1)))];
    fs.appendFileSync(logFile, JSON.stringify({ at: Date.now(), aliases, auth: req.headers.authorization ?? "" }) + "\n");
    const mode = read("mode", "ok");
    const want = read("token", "");
    if (want && req.headers.authorization !== `bearer ${want}`) {
      res.writeHead(401);
      res.end("{\"message\":\"Bad credentials\"}");
      return;
    }
    const delay = Number(read("delay_ms", "0"));
    let overrides = {};
    try { overrides = JSON.parse(read("prs", "{}")); } catch { /* defaults */ }
    setTimeout(() => {
      if (mode === "fail") { res.writeHead(502); res.end("{\"message\":\"Bad Gateway\"}"); return; }
      const data = { rateLimit: { limit: 5000, remaining: Number(read("remaining", "4900")), used: 1, cost: 1,
        resetAt: new Date(Date.now() + 1800000).toISOString() } };
      const errors = [];
      for (const a of aliases) {
        const owner = vars[`${a}o`], repo = vars[`${a}r`];
        if (mode === "alias-error" && a === "p0") { data[a] = null; errors.push({ path: [a], message: "Something went wrong" }); continue; }
        if (a.startsWith("p")) {
          const n = vars[`${a}n`];
          data[a] = { pullRequest: prNode(owner, repo, n, overrides[`${owner}/${repo}#${n}`.toLowerCase()]) };
        } else {
          data[a] = { pullRequests: { nodes: [] } };
        }
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify(errors.length ? { data, errors } : { data }));
    }, delay);
  });
});
server.listen(0, "127.0.0.1", () => fs.writeFileSync(portFile, String(server.address().port)));
