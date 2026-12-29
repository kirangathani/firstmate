#!/usr/bin/env bash
# The fleet view never waits for GitHub, and never asks it more than once a
# round. docs/crowsnest.md "GitHub is read beside the view, not inside a
# refresh" owns why; this file is what keeps it from coming back a third time.
#
# Every GitHub read here takes 10 s, from a fake `gh` and from
# tests/fake-github.mjs, so a local half that waited for any of them would miss
# its deadline by seconds rather than by a margin a loaded machine could hide.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SNAPSHOT="$ROOT/bin/fm-crowsnest-snapshot.sh"
TUI="$ROOT/bin/fm-crowsnest-tui.mjs"
FIX="$ROOT/tests/fixtures/crowsnest-snapshot"
TMP_ROOT=$(fm_test_tmproot fm-crowsnest-github)
mkdir -p "$TMP_ROOT"
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
python3 -c 'import pty' 2>/dev/null || { echo "skip: python3 has no pty module"; exit 0; }

# The one stated limit: one GitHub request per round however many PRs are on
# screen, and within it one question per PR or branch.
MAX_REQUESTS_PER_ROUND=1

# --- the collector ----------------------------------------------------------

FAKEBIN="$TMP_ROOT/bin"
mkdir -p "$FAKEBIN"
GH_LOG="$TMP_ROOT/gh-calls.log"
: >"$GH_LOG"
# A gh that answers with the real bytes captured from GitHub, after 10 s.
cat >"$FAKEBIN/gh" <<SH
#!/usr/bin/env bash
echo "\$*" >> "$GH_LOG"
sleep "\${FM_FAKE_GH_SECS:-10}"
cat "$FIX/gh-pr-view-eln-141.json"
SH
cat >"$FAKEBIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 1
SH
cat >"$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$FAKEBIN/gh" "$FAKEBIN/no-mistakes" "$FAKEBIN/tmux"

HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/config"
PR141="https://github.com/kirangathani/eln/pull/141"
printf 'window=fm:1\nproject=/p/eln\nkind=ship\nmode=direct-PR\nspawned_at=1700000000\npr=%s\n' "$PR141" \
  >"$HOME_DIR/state/eln-a.meta"
jq -n --arg u "$PR141" '{tasks:[
  {id:"eln-a",kind:"ship",mode:"direct-PR",project:"/p/eln",
   paths:{worktree:{path:"/nonexistent/a"}},endpoint:{target:"fm:1",exists:true},pr:{url:$u}}
]}' >"$TMP_ROOT/fleet.json"

collect() {  # <facts-file-or-empty> -> snapshot on stdout
  PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" \
  FM_CROWSNEST_SNAPSHOT_DB="$TMP_ROOT/no.sqlite" \
  FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$TMP_ROOT/fleet.json" \
  FM_CROWSNEST_SNAPSHOT_NOW_EPOCH=1798513600 \
  FM_CROWSNEST_SNAPSHOT_PR_FACTS="$1" \
    "$SNAPSHOT" --json
}

test_the_local_half_never_waits_for_a_slow_gh() {
  local t0 t1 out
  : >"$GH_LOG"
  t0=$(date +%s)
  out=$(collect "$FIX/pr-facts-eln-141.json") || fail "the collector failed reading the shared answer"
  t1=$(date +%s)
  [ ! -s "$GH_LOG" ] || fail "the collector ran gh while reading the shared answer: $(cat "$GH_LOG")"
  [ $((t1 - t0)) -lt 8 ] || fail "the collector took $((t1 - t0))s with every gh read taking 10s"
  printf '%s' "$out" | jq -e '.agents[0].ci | .collection.ok and .total == 9 and .pr_state == "MERGED"' >/dev/null \
    || fail "the row did not draw GitHub's answer from the shared answer"
  pass "the collector draws GitHub from the shared answer and never waits for gh"
}

test_the_shared_answer_draws_exactly_what_gh_would() {
  local via_gh via_facts
  via_gh=$(FM_FAKE_GH_SECS=0 collect "" | jq -S '.agents[0].ci | del(.read)')
  via_facts=$(collect "$FIX/pr-facts-eln-141.json" | jq -S '.agents[0].ci | del(.read)')
  [ -n "$via_gh" ] && [ "$via_gh" = "$via_facts" ] \
    || fail "the same PR read two ways drew differently: $(diff <(printf '%s\n' "$via_gh") <(printf '%s\n' "$via_facts"))"
  pass "a PR read from the shared answer draws exactly what the same PR read through gh draws"
}

test_an_unanswered_pr_is_not_read_never_absent() {
  local out
  printf '{"schema":"fm-pr-facts.v1","read_epoch":0,"prs":{},"heads":{}}' >"$TMP_ROOT/empty-facts.json"
  out=$(collect "$TMP_ROOT/empty-facts.json")
  printf '%s' "$out" | jq -e '.agents[0] | .pr.url != null and .ci.collection.ok == false
    and .ci.collection.reason == "GitHub not read yet"' >/dev/null \
    || fail "a PR the answer does not hold yet was not drawn as not read: $(printf '%s' "$out" | jq -c '.agents[0].ci.collection')"
  printf '%s' "$out" | jq -e '.github_targets.prs == [{key:"kirangathani/eln#141",owner:"kirangathani",repo:"eln",number:141}]' >/dev/null \
    || fail "the snapshot did not list the PR for the reader to ask"
  pass "a PR the shared answer has not read yet is drawn as not read and listed for the reader"
}

test_the_local_half_never_waits_for_a_slow_gh
test_the_shared_answer_draws_exactly_what_gh_would
test_an_unanswered_pr_is_not_read_never_absent

# --- the viewer, in a real terminal -----------------------------------------

PORT_FILE="$TMP_ROOT/gh.port"
REQ_LOG="$TMP_ROOT/gh-requests.log"
: >"$REQ_LOG"
node "$ROOT/tests/fake-github.mjs" "$PORT_FILE" "$REQ_LOG" &
GH_PID=$!
trap 'kill "$GH_PID" 2>/dev/null; fm_test_cleanup; rm -rf "$TMP_ROOT"' EXIT
for _ in $(seq 50); do [ -s "$PORT_FILE" ] && break; sleep 0.1; done
[ -s "$PORT_FILE" ] || fail "the fake GitHub did not start"
FM_PR_FACTS_URL="http://127.0.0.1:$(cat "$PORT_FILE")/graphql"
export FM_PR_FACTS_URL FM_PR_FACTS_TOKEN=test-token

VSTATE="$TMP_ROOT/view-state"
mkdir -p "$VSTATE"
for n in 1 2 3 4 5; do
  printf 'pr=https://github.com/o/r/pull/%s\n' "$n" >"$VSTATE/t$n.meta"
done
# A collector that answers at once, naming its run in the row so the screen
# says which run it is showing.
COUNT="$TMP_ROOT/collector-runs"
printf '0' >"$COUNT"
cat >"$TMP_ROOT/collector.sh" <<SH
#!/usr/bin/env bash
n=\$(( \$(cat "$COUNT") + 1 ))
printf '%s' "\$n" > "$COUNT"
jq -n --arg id "localrun\$n" --argjson now "\$(date +%s)" '{schema:"crowsnest-snapshot.v2", generated:"x",
  generated_epoch:\$now, fm_home:"/h", omitted:[],
  github_targets:{prs:[], heads:[{key:"o/r:fm/x", owner:"o", repo:"r", branch:"fm/x"}]},
  agents:[{id:\$id, kind:"scout", pipeline:false, project:"/p/r", endpoint_alive:true,
    state:{state:"working", note:""}}]}'
SH
chmod +x "$TMP_ROOT/collector.sh"
"$TMP_ROOT/collector.sh" >"$TMP_ROOT/first.json"

# Drives the viewer, timestamping when each named text first reaches the
# screen. argv: <first-frame> <tui> <out> <seconds> <key-at:key,...> -- <args>
cat >"$TMP_ROOT/drive.py" <<'PY'
import json, os, pty, select, sys, time
first, tui, outp, secs, plan = sys.argv[1:6]
extra = sys.argv[7:]
pid, fd = pty.fork()
if pid == 0:
    os.dup2(os.open(first, os.O_RDONLY), 0)
    os.environ["TERM"] = "xterm-256color"
    os.execvp("node", ["node", tui, "--watch", "--cols", "200", "--rows", "40"] + extra)
t0 = time.time()
keys = sorted((float(p.split(":")[0]), p.split(":")[1]) for p in plan.split(",") if p)
seen, events, sent = b"", {}, []
watch = [b"crowsnest", b"localrun2", b"GitHub not read yet"]
while time.time() - t0 < float(secs):
    while keys and time.time() - t0 >= keys[0][0]:
        os.write(fd, keys[0][1].encode()); sent.append([keys[0][1], time.time() - t0]); keys.pop(0)
    r, _, _ = select.select([fd], [], [], 0.05)
    if r:
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            break
        if not chunk:
            break
        seen += chunk
        for w in watch:
            if w not in events and w in seen:
                events[w] = time.time() - t0
os.write(fd, b"q")
end = time.time() + 5
done = False
while time.time() < end:
    p, _ = os.waitpid(pid, os.WNOHANG)
    if p:
        done = True
        break
    try:
        select.select([fd], [], [], 0.1) and os.read(fd, 65536)
    except OSError:
        pass
if not done:
    os.kill(pid, 9)
    os.waitpid(pid, 0)
json.dump({"events": {k.decode(): v for k, v in events.items()}, "sent": sent, "exited": done,
           "pid": pid}, open(outp, "w"))
PY

test_the_screen_never_waits_for_a_10s_github_read() {
  local res key_at shown
  printf '10000' >"$PORT_FILE.delay_ms"
  # The first frame was run 1, so the run r starts is run 2.
  printf '1' >"$COUNT"
  python3 "$TMP_ROOT/drive.py" "$TMP_ROOT/first.json" "$TUI" "$TMP_ROOT/r1.json" 6 "2.0:r" -- \
    --refresh-cmd "$TMP_ROOT/collector.sh" --refresh-ms 60000 --pr-facts "$VSTATE" 2>/dev/null
  res="$TMP_ROOT/r1.json"
  jq -e '.events["crowsnest"] != null' "$res" >/dev/null || fail "the view never drew"
  key_at=$(jq -r '.sent[0][1]' "$res")
  shown=$(jq -r '.events.localrun2 // empty' "$res")
  [ -n "$shown" ] || fail "the local refresh r asked for never reached the screen while GitHub was answering slowly"
  printf 'r at %ss, local frame at %ss\n' "$key_at" "$shown"
  awk -v k="$key_at" -v s="$shown" 'BEGIN { exit !(s - k < 2.0) }' \
    || fail "the local frame took more than 2s after r while every GitHub read took 10s"
  jq -e '.events["GitHub not read yet"] != null' "$res" >/dev/null \
    || fail "the header did not say GitHub had not answered yet"
  jq -e '.exited' "$res" >/dev/null || fail "the view did not exit on q"
  [ -z "$(find "$VSTATE" -name '.pr-facts.lock' -o -name '.pr-facts.targets.*')" ] \
    || fail "the view left its lock or its registered questions behind: $(ls -a "$VSTATE")"
  printf '0' >"$PORT_FILE.delay_ms"
  pass "the local half reaches the screen within 2s of r while every GitHub read takes 10s, and leaves nothing behind"
}

test_github_requests_stay_one_per_round() {
  local res reqs rounds max_aliases
  : >"$REQ_LOG"
  find "$VSTATE" -name '.pr-facts.json' -delete
  python3 "$TMP_ROOT/drive.py" "$TMP_ROOT/first.json" "$TUI" "$TMP_ROOT/r2.json" 10 "" -- \
    --refresh-cmd "$TMP_ROOT/collector.sh" --refresh-ms 60000 --pr-facts "$VSTATE" 2>/dev/null
  reqs=$(wc -l <"$REQ_LOG" | tr -d ' ')
  # Ten seconds at one round every 3 s is four rounds at most.
  rounds=4
  printf 'requests in 10s: %s\n' "$reqs"
  [ "$reqs" -ge 2 ] || fail "the view asked GitHub $reqs times in 10s; it is not reading every 3s"
  [ "$reqs" -le $((rounds * MAX_REQUESTS_PER_ROUND)) ] \
    || fail "the view made $reqs GitHub requests in 10s, more than $MAX_REQUESTS_PER_ROUND per 3s round"
  # Five recorded PRs and one branch lookup: never more than one question each.
  max_aliases=$(jq -s 'map(.aliases | length) | max' "$REQ_LOG")
  [ "$max_aliases" -le 6 ] || fail "one request asked $max_aliases questions about five PRs and one branch"
  [ "$(jq -s 'map(.aliases | length) | min' "$REQ_LOG")" -ge 6 ] \
    || fail "a round left out a PR or the branch lookup"
  pass "the view asks GitHub once per 3s round, one question per PR, however many PRs there are"
}

test_two_open_views_share_each_round() {
  local reqs p1 p2
  : >"$REQ_LOG"
  find "$VSTATE" -name '.pr-facts.json' -delete
  python3 "$TMP_ROOT/drive.py" "$TMP_ROOT/first.json" "$TUI" "$TMP_ROOT/v1.json" 10 "" -- \
    --refresh-cmd "$TMP_ROOT/collector.sh" --refresh-ms 60000 --pr-facts "$VSTATE" 2>/dev/null &
  p1=$!
  sleep 1.5
  python3 "$TMP_ROOT/drive.py" "$TMP_ROOT/first.json" "$TUI" "$TMP_ROOT/v2.json" 8 "" -- \
    --refresh-cmd "$TMP_ROOT/collector.sh" --refresh-ms 60000 --pr-facts "$VSTATE" 2>/dev/null &
  p2=$!
  wait "$p1" "$p2"
  reqs=$(wc -l <"$REQ_LOG" | tr -d ' ')
  printf 'requests in 10s from two views: %s\n' "$reqs"
  [ "$reqs" -le $((4 * MAX_REQUESTS_PER_ROUND)) ] \
    || fail "two open views made $reqs GitHub requests in 10s; they did not share the rounds"
  pass "a second open view shares the first view's rounds instead of adding its own"
}

test_the_screen_never_waits_for_a_10s_github_read
test_github_requests_stay_one_per_round
test_two_open_views_share_each_round

test_the_header_says_how_old_github_is() {
  local out
  out=$(TUI_MJS="$TUI" node --input-type=module -e '
    const m = await import(process.env.TUI_MJS);
    const strip = (s) => s.replace(/\x1b\[[0-9;]*m/g, "");
    process.stdout.write(JSON.stringify([
      strip(m.githubHeader({ now: 100, read_epoch: 95 })),
      strip(m.githubHeader({ now: 100, read_epoch: 80 })),
      strip(m.githubHeader({ now: 100, read_epoch: 80, round: { ok: false, error: "GitHub answered HTTP 502" } })),
      strip(m.githubHeader({ now: 100, read_epoch: 0 })),
      strip(m.githubHeader({ now: 100, read_epoch: 99, slowed: "GitHub slowed: 500 points left, a read every 8s at most" })),
      strip(m.githubHeader(null)),
    ]));' </dev/null)
  printf '%s' "$out" | jq -e '.[0] == "" and .[1] == "GitHub 20s old"
    and .[2] == "GitHub 20s old: GitHub answered HTTP 502" and .[3] == "GitHub not read yet"
    and (.[4] | test("slowed: 500 points left")) and .[5] == ""' >/dev/null \
    || fail "the header's GitHub words are wrong: $out"
  pass "the header says how old GitHub is past 10s, why a round failed, and when reads are slowed"
}

test_the_header_says_how_old_github_is
