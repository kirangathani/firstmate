#!/usr/bin/env bash
# Behavior tests that drive the crowsnest through a REAL terminal.
#
# Every other assertion about this renderer calls render() directly, which is
# the right boundary for what it draws and no boundary at all for what happens
# when a key is pressed. The keyboard path only exists in watch mode: it opens
# /dev/tty, puts it in raw mode, and runs a command with the selected agent in
# its environment. None of that is reachable without a controlling terminal, so
# the parts of this view the captain actually touches had no test.
#
# The harness is a pseudo-terminal from python3's own `pty`, which is already on
# every machine that runs this suite. `node-pty` is deliberately not introduced:
# a dependency for one test file is a worse trade than twenty lines of stdlib.
#
# The child's stdin is reopened onto the snapshot FILE after the fork, because
# the two channels are separate by design (docs/crowsnest.md): the document
# arrives on stdin and the keys come from /dev/tty, which the fork has already
# made the slave side of this pty.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TUI="$ROOT/bin/fm-crowsnest-tui.mjs"
TMP_ROOT=$(fm_test_tmproot fm-crowsnest-tui-pty)
mkdir -p "$TMP_ROOT"

command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
python3 -c 'import pty' 2>/dev/null || { echo "skip: python3 has no pty module"; exit 0; }

# Where each PR cell is, from the renderer's own layout. Stdin is /dev/null for
# the reason tests/fm-crowsnest-tui.test.sh states at its own probe: importing this
# module by path runs its main(), which otherwise waits on stdin forever.
read -r PR_CELL CI_CELL <<EOF
$(node --input-type=module -e \
  'const c = { run: { present: true }, steps: ["intent","rebase","review","test","document","lint","push","pr","ci"].map((step) => ({ step })) }; const m = await import(process.argv[1]); process.stdout.write([...m.rowShape(c).prCells].sort((a,b)=>a-b).join(" "))' \
  "$TUI" 2>/dev/null </dev/null)
EOF
[ -n "$PR_CELL" ] && [ -n "$CI_CELL" ] || fail "the renderer states no PR cells to drive"

PR_URL="https://github.com/kirangathani/firstmate/pull/126"

cat >"$TMP_ROOT/drive.py" <<'PY'
"""Run the viewer on a pty, send keys, return what reached the screen.

argv: <snapshot-file> <tui> <marker-dir> <keys> -- <extra tui args...>
`keys` is a comma-separated list of right/left/down/enter/quit/refresh.
"""
import os, pty, select, sys, time

snap, tui, markers, keys = sys.argv[1:5]
extra = sys.argv[6:] if len(sys.argv) > 5 else []
KEY = {"right": b"\x1b[C", "left": b"\x1b[D", "down": b"\x1b[B",
       "enter": b"\r", "quit": b"q", "refresh": b"R"}

pid, fd = pty.fork()
if pid == 0:
    # The fork made the slave our controlling terminal, which is what the
    # viewer opens as /dev/tty for keys. stdin is then free to be the document.
    os.dup2(os.open(snap, os.O_RDONLY), 0)
    os.environ["TERM"] = "xterm-256color"
    os.execvp("node", ["node", tui, "--watch", "--cols", "200", "--rows", "60",
                       "--tick", "0"] + extra)

seen = b""
def pump(until, limit=15.0):
    global seen
    end = time.time() + limit
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                break
            if not chunk:
                break
            seen += chunk
        if until and until in seen:
            return True
    return False

pump(b"crowsnest", 15.0)
for k in keys.split(","):
    if not k:
        continue
    os.write(fd, KEY[k])
    # One frame's worth. The viewer repaints on every key, so this is enough
    # for the effect of that key to have reached the screen and for a command
    # it launched to have been started.
    pump(None, 0.6)
# A command the viewer ran in the background needs a moment to land its marker.
deadline = time.time() + 8
while time.time() < deadline and not os.listdir(markers):
    pump(None, 0.3)
os.write(fd, KEY["quit"])
pump(None, 1.0)
try:
    os.kill(pid, 9)
except ProcessLookupError:
    pass
os.waitpid(pid, 0)
sys.stdout.buffer.write(seen)
PY

snapshot() {  # <agents-json> -> file
  local f="$TMP_ROOT/snap.$$.$RANDOM.json"
  jq -n --argjson agents "$1" '{
    schema:"crowsnest-snapshot.v2", generated:"2026-09-24T10:15:00Z",
    generated_epoch:1790000000, fm_home:"/home/x/firstmate", agents:$agents
  }' >"$f"
  printf '%s\n' "$f"
}

ship() {  # <id> <pr-json> -> one agent
  jq -n --arg id "$1" --argjson pr "$2" '{
    id:$id, branch:("fm/"+$id), project:"/p/firstmate", worktree:"/wt",
    window:("firstmate:fm-"+$id), kind:"ship", mode:"no-mistakes", pipeline:true,
    run_number:3, endpoint_alive:true, captain_driving:false, pr:$pr,
    collection:{ok:true,reason:""},
    run:{present:true,id:"01K",status:"running"},
    steps:[{step:"building",status:"completed",findings:0,duration_ms:1000}],
    plan:["intent","rebase","review","test","document","lint","push","pr","ci"],
    active_steps:[],
    ci:{collection:{ok:true,reason:""},checks:[],total:12,passed:12,failed:0,
        pending:0,skipped:0,excused:0,excused_authority:[],head:"abc1234",
        pr_state:"OPEN",superseded:null}
  }'
}

# `right` this many times moves the stage cursor from the head (-1) onto cell N.
rights() {  # <cell-index>
  local n=$(( $1 + 1 )) out="" i
  for ((i = 0; i < n; i++)); do out="$out,right"; done
  printf '%s\n' "${out#,}"
}

# The two commands the viewer is given. `$FM_CROWSNEST_PR` must survive THIS shell
# untouched: it is expanded by the child the viewer launches, and that the
# viewer tells that child the right row is the whole thing under test.
# shellcheck disable=SC2016
pr_cmd() { printf 'printf "%%s" "$FM_CROWSNEST_PR" > %s/pr' "$1"; }
win_cmd() { printf 'printf window > %s/window' "$1"; }

drive() {  # <snapshot-file> <keys> <marker-dir> [tui args...]
  local snap=$1 keys=$2 markers=$3
  shift 3
  mkdir -p "$markers"
  python3 "$TMP_ROOT/drive.py" "$snap" "$TUI" "$markers" "$keys" -- "$@" 2>/dev/null
}

# --- enter on a PR cell runs the PR command, with that row's own url ---------

SNAP=$(snapshot "[$(ship alpha "$(jq -n --arg u "$PR_URL" '{url:$u,number:126}')")]")
M="$TMP_ROOT/m1"
out=$(drive "$SNAP" "$(rights "$PR_CELL"),enter" "$M" \
  --open-pr-cmd "$(pr_cmd "$M")" --open-cmd "$(win_cmd "$M")")
[ -f "$M/pr" ] || fail "enter on the push+PR cell did not run the PR command"
[ "$(cat "$M/pr")" = "$PR_URL" ] || fail "the PR command was not told this row's own PR url"
[ ! -f "$M/window" ] || fail "enter on the push+PR cell also opened the worker's window"
pass "enter on the push+PR cell runs the PR command with that row's own PR url, in a real terminal"

M="$TMP_ROOT/m2"
out=$(drive "$SNAP" "$(rights "$CI_CELL"),enter" "$M" \
  --open-pr-cmd "$(pr_cmd "$M")" --open-cmd "$(win_cmd "$M")")
[ -f "$M/pr" ] || fail "enter on the GITHUB CI cell did not run the PR command"
[ ! -f "$M/window" ] || fail "enter on the GITHUB CI cell also opened the worker's window"
pass "enter on the GITHUB CI cell opens the same PR, because those checks are that PR's"

# --- enter anywhere else still opens the worker's window ---------------------

M="$TMP_ROOT/m3"
out=$(drive "$SNAP" "enter" "$M" \
  --open-pr-cmd "$(pr_cmd "$M")" --open-cmd "$(win_cmd "$M")")
[ -f "$M/window" ] || fail "enter with the cursor on the head stopped opening the worker's window"
[ ! -f "$M/pr" ] || fail "enter with the cursor on the head opened the PR"
pass "enter with the cursor anywhere but a PR cell still opens the worker's window"

# --- a row with no PR says so, and runs nothing ------------------------------
#
# The failure this guards is silence: a key that looks like it did something
# and did not is worse than one that says it cannot.

NOPR=$(snapshot "[$(ship beta '{"url":null,"number":null}')]")
M="$TMP_ROOT/m4"
out=$(drive "$NOPR" "$(rights "$PR_CELL"),enter" "$M" \
  --open-pr-cmd "$(pr_cmd "$M")" --open-cmd "$(win_cmd "$M")")
[ ! -f "$M/pr" ] || fail "a row with no PR still ran the PR command"
[ ! -f "$M/window" ] || fail "a row with no PR fell back to opening the window"
plain=$(printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g' | tr -d '\r')
assert_contains "$plain" "no PR recorded for this task yet" \
  "a row with no PR did not say so on the screen the captain was looking at"
pass "a row with no PR says so on screen and runs nothing, rather than swallowing the key"

# --- THE INVARIANT: a row can never show both a CI FAIL and an upstream wait --
#
# The captain asked for this one by name. The two contradict each other outright
# - a task whose checks have gone red has something to do, which is the opposite
# of purely waiting - and the gate behind the declaration already makes the pair
# unreachable: a red check refuses it, and the recheck drops a record whose
# checks went red afterwards (tests/fm-upstream-wait.test.sh asserts both).
#
# That is a claim about a PROCESS. This is a claim about a FRAME, and it is
# asserted separately because a record that survived a window it should not
# have, a hand-written document, or a recheck that could not reach GitHub all
# arrive at the renderer looking identical. It is driven through a real terminal
# for the same reason the cases above are: the frame the captain reads is the
# thing being claimed about.

# The renderer's own slots, read from it rather than written down, so a palette
# ruling moves these assertions with it.
read -r LILAC UNREADABLE FAILED <<EOF
$(node --input-type=module -e \
  'const m = await import(process.argv[1]);
   const slot = (p) => /\x1b\[([0-9;]*)m/.exec(p("x"))[1];
   process.stdout.write([slot(m.PAINT.upstream), slot(m.PAINT.unknown), slot(m.PAINT.failed)].join(" "))' \
  "$TUI" 2>/dev/null </dev/null)
EOF
[ -n "$LILAC" ] || fail "the renderer states no upstream-wait colour"
[ "$LILAC" != "$UNREADABLE" ] || fail "the upstream-wait colour is the unreadable colour"
[ "$LILAC" != "$FAILED" ] || fail "the upstream-wait colour is the failure colour"
pass "the upstream-wait colour is a slot of its own, distinct from the failure and unreadable colours"

waiting_ship() {  # <id> <ci-json> -> one agent carrying a standing upstream wait
  ship "$1" "$(jq -n --arg u "$PR_URL" '{url:$u,number:126}')" |
    jq --argjson ci "$2" '.upstream_wait = {
         waiting: true,
         action: "the no-mistakes maintainer has to merge PR 1104"
       } | .ci = ($ci + {collection:{ok:true,reason:""},checks:[],
         excused_authority:[], head:"abc1234", pr_state:"OPEN", superseded:null})'
}

GREEN_CI='{"total":12,"passed":12,"failed":0,"pending":0,"skipped":0,"excused":0}'
RED_CI='{"total":12,"passed":10,"failed":1,"pending":0,"skipped":1,"excused":0}'

# A frame with BOTH facts set. The record says waiting; the rollup says a check
# failed. The failure is the fact, and the record is the thing that has gone
# stale, so the row says exactly that and never paints the wait.
SNAP=$(snapshot "[$(waiting_ship contra "$RED_CI")]")
out=$(drive "$SNAP" "" "$TMP_ROOT/m5" --open-pr-cmd true)
plain=$(printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g' | tr -d '\r')
assert_contains "$plain" "FAIL" "the failure vanished from a row carrying an upstream wait"
assert_not_contains "$plain" "waiting on action from upstream" \
  "a row with a failing check still claimed to be waiting on upstream"
assert_contains "$plain" "upstream-wait record is stale" \
  "the row dropped the stale record without saying it had"
case $out in
  *$'\x1b['"$LILAC"m*) fail "a row with a failing check painted the upstream-wait colour" ;;
esac
assert_contains "$out" $'\x1b['"$UNREADABLE"m \
  "the stale record was not reported in the unreadable colour"
pass "a row can never show both a CI FAIL and waiting on action from upstream"

# The reverse, so the case above is not passing because nothing draws the wait
# at all: over checks that are all green it draws on the row AND on the CI box.
SNAP=$(snapshot "[$(waiting_ship lilac "$GREEN_CI")]")
out=$(drive "$SNAP" "" "$TMP_ROOT/m6" --open-pr-cmd true)
plain=$(printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g' | tr -d '\r')
assert_contains "$plain" "waiting on action from upstream: the no-mistakes maintainer has to merge PR 1104" \
  "the row did not name the action it is waiting on"
assert_contains "$plain" "action needed" "the CI box did not say the ball is upstream"
assert_contains "$plain" "from upstream" "the CI box's sentence was cut"
assert_contains "$plain" "12/12 passed" "the CI box stopped reporting the checks it knows about"
assert_not_contains "$plain" "upstream-wait record is stale" "a green row reported its record stale"
assert_contains "$out" $'\x1b['"$LILAC"m "the upstream wait was not drawn in its own colour"
pass "an upstream wait over all-green checks draws its own colour on the row and on the GITHUB CI box"

# Both standing declarations can hold at once, and each is its own sentence: the
# captain sitting in a window does not stop a PR waiting on a maintainer.
BOTH=$(snapshot "[$(waiting_ship both "$GREEN_CI" | jq '.captain_driving = true')]")
out=$(drive "$BOTH" "" "$TMP_ROOT/m7" --open-pr-cmd true)
plain=$(printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g' | tr -d '\r')
assert_contains "$plain" "captain driving directly in the window" \
  "the captain-driving marker was swallowed by the upstream wait"
assert_contains "$plain" "waiting on action from upstream" \
  "the upstream wait was swallowed by the captain-driving marker"
pass "a row the captain is driving AND that is waiting on upstream shows both, because both are true"

# --- a refresh key pressed while a refresh is running is not dropped ---------
#
# Refreshes never overlap, and the viewer used to drop a key that arrived during
# one. That collector started before the key, so its document can predate what
# the captain pressed refresh to see: on 2026-11-24 PR 139's record could land a
# second after a refresh began and the key would bring back the frame without
# it. A key during a refresh now stops that run and starts a fresh one at once,
# rather than queueing behind it (the cases after this one).
#
# The collector here counts its own runs and takes a second each, so the second
# key below lands while the first run is still going. The marker appears only
# when a second run starts, and the interval is far longer than the drive.
RSNAP=$(snapshot "[$(ship gamma "$(jq -n --arg u "$PR_URL" '{url:$u,number:126}')")]")
RDIR="$TMP_ROOT/refresh-runs"
M="$TMP_ROOT/m8"
mkdir -p "$RDIR"
# shellcheck disable=SC2016
RCMD=$(printf 'n=$(cat %s/count 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > %s/count; [ "$n" -lt 2 ] || : > %s/second; sleep 1; cat %s' \
  "$RDIR" "$RDIR" "$M" "$RSNAP")
out=$(drive "$RSNAP" "refresh,refresh" "$M" --refresh-cmd "$RCMD" --refresh-ms 600000)
[ -f "$M/second" ] || fail "a refresh key pressed during a running refresh was dropped"
pass "a refresh key pressed during a running refresh earns one follow-up refresh"

# --- a refresh key stops the run in flight rather than queueing behind it ----
#
# Waiting for the run in flight and then for a whole second one made a key cost
# two collector runs: 29 s on the captain's fleet on 2026-12-02, against 8 s
# for a key pressed while idle (docs/crowsnest.md "Cost"). The first run here
# would take 30 s and starts a child of its own, so stopping only the shell
# would leave that child behind. Both must be gone, its answer must never be
# drawn, and being stopped must never be reported as a failed refresh.
alive() {  # <pid-file> -> 0 while that process still exists, waiting up to 3 s
  local pid i
  pid=$(cat "$1" 2>/dev/null) || return 1
  [ -n "$pid" ] || return 1
  for i in 1 2 3 4 5 6; do
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.5
  done
  printf 'still alive after 3 s: pid %s from %s\n' "$pid" "$1"
  return 0
}
SDIR="$TMP_ROOT/stop-runs"
M="$TMP_ROOT/m9"
mkdir -p "$SDIR"
# shellcheck disable=SC2016
SCMD=$(printf 'n=$(cat %s/count 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > %s/count; echo $$ > %s/pid.$n; if [ "$n" = 1 ]; then sleep 30 & echo $! > %s/child.1; wait; echo never; exit 0; fi; : > %s/second; cat %s' \
  "$SDIR" "$SDIR" "$SDIR" "$SDIR" "$M" "$RSNAP")
out=$(drive "$RSNAP" "refresh,refresh" "$M" --refresh-cmd "$SCMD" --refresh-ms 600000)
[ -f "$M/second" ] || fail "the second refresh key did not start a fresh run"
! alive "$SDIR/pid.1" || fail "the refresh run in flight was not stopped by a refresh key"
! alive "$SDIR/child.1" || fail "a process the stopped refresh started was left running"
plain=$(printf '%s' "$out" | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g' | tr -d '\r')
assert_not_contains "$plain" "refresh failed" "stopping a superseded refresh was reported as a failure"
pass "a refresh key stops the refresh in flight, with every process it started, and starts a fresh one"

# Quitting stops the run in flight too: the collector is in a process group of
# its own, so nothing else would end it when the view goes away.
QDIR="$TMP_ROOT/quit-runs"
M="$TMP_ROOT/m10"
mkdir -p "$QDIR"
# shellcheck disable=SC2016
QCMD=$(printf 'echo $$ > %s/pid; : > %s/started; sleep 30' "$QDIR" "$M")
out=$(drive "$RSNAP" "refresh" "$M" --refresh-cmd "$QCMD" --refresh-ms 600000)
[ -f "$M/started" ] || fail "the refresh key did not start a run"
! alive "$QDIR/pid" || fail "quitting the view left its refresh run behind"
pass "quitting the view stops the refresh run in flight"

# --- the header says `refreshing` from the key until that run lands ----------
#
# A key used to change nothing on screen for the whole run, so the captain could
# not tell a slow refresh from a dropped key. The header line is row 1, and the
# viewer repaints a row only when it changes, so every repaint of row 1 is one
# header; this reads them in order.
headers() {  # <raw output> -> one header per line, R carrying the marker, - not
  printf '%s' "$1" | python3 -c '
import re, sys
d = sys.stdin.read()
for h in d.split("\x1b[1;1H")[1:]:
    h = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", h.split("\x1b[K")[0])
    print("R" if "refreshing" in h else "-")'
}
M="$TMP_ROOT/m11"
mkdir -p "$M"
# The run takes a second, then lands a marker half a second later from outside
# its own output, so the drive quits only after the landed frame was painted.
# shellcheck disable=SC2016
LCMD=$(printf 'sleep 1; cat %s; (sleep 0.5; : > %s/landed) >/dev/null 2>&1 &' "$RSNAP" "$M")
out=$(drive "$RSNAP" "refresh" "$M" --refresh-cmd "$LCMD" --refresh-ms 600000)
[ -f "$M/landed" ] || fail "the refresh run never landed"
seq=$(headers "$out" | uniq | tr -d '\n')
printf 'header sequence: %s\n' "$seq"
case $seq in
  -R-) ;;
  *) fail "the header did not show refreshing from the key until the run landed" ;;
esac
pass "the header says refreshing from a refresh key until the run it started lands"

# A timed refresh is the view's own cadence, not an answer to a key, so it
# carries no marker: the header is not to flash on every tick.
TDIR="$TMP_ROOT/tick-runs"
M="$TMP_ROOT/m12"
mkdir -p "$TDIR"
# shellcheck disable=SC2016
TCMD=$(printf 'n=$(cat %s/count 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > %s/count; [ "$n" -lt 2 ] || : > %s/second; sleep 0.3; cat %s' \
  "$TDIR" "$TDIR" "$M" "$RSNAP")
out=$(drive "$RSNAP" "" "$M" --refresh-cmd "$TCMD" --refresh-ms 500)
[ -f "$M/second" ] || fail "the timer did not run the collector twice"
assert_not_contains "$(headers "$out")" "R" "a timed refresh put the refreshing marker in the header"
pass "a timed refresh shows no refreshing marker"

# --- the normal entry point: repository sections, a saved bar colour, and the
# --- selection held on the same worker across a refresh that regroups it -------
#
# Driven through bin/fm-crowsnest.sh itself, the captain's own command, over a
# disposable home: the real collector reads a fixture fleet and a fixture
# no-mistakes database, and every outside tool is a fake on PATH, so nothing
# here reads the live fleet or its tmux server. `--open` runs in its dry-run
# mode, which names the window it would have opened.
FLOW="$ROOT/bin/fm-crowsnest.sh"
EP="$TMP_ROOT/entry"
mkdir -p "$EP/home/state" "$EP/home/config" "$EP/bin" "$EP/alpha" "$EP/beta"
for t in a1:alpha a2:alpha b1:beta; do
  printf 'window=fm:%s\nproject=%s\nkind=ship\nmode=no-mistakes\n' \
    "${t%%:*}" "$EP/${t#*:}" > "$EP/home/state/${t%%:*}.meta"
done
fleet() {  # <id...> -> the fleet document, in that wire order
  local id out=""
  for id in "$@"; do
    out="$out$(jq -n --arg id "$id" --arg p "$EP/$(sed -n 's/^project=.*\///p' "$EP/home/state/$id.meta")" \
      --arg m "$EP/home/state/$id.meta" '{id:$id,kind:"ship",mode:"no-mistakes",project:$p,
        paths:{worktree:{path:"/wt"},meta:{path:$m,present:true}},
        endpoint:{target:("fm:"+$id),exists:true},pr:{url:null}}'),"
  done
  printf '{"tasks":[%s]}\n' "${out%,}" > "$EP/fleet.json"
}
fleet a2 b1 a1
mv "$EP/fleet.json" "$EP/fleet-after.json"
fleet a1 b1 a2
sqlite3 "$EP/state.sqlite" <<SQL
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE, upstream_url TEXT NOT NULL,
  fork_url TEXT, default_branch TEXT NOT NULL DEFAULT 'main', created_at INTEGER NOT NULL);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, branch TEXT NOT NULL,
  head_sha TEXT NOT NULL, base_sha TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
  pr_url TEXT, error TEXT, awaiting_agent_since INTEGER, created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL, worktree_dir TEXT, no_mistakes_version TEXT, no_mistakes_build_sha TEXT);
CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL,
  step_order INTEGER NOT NULL, status TEXT NOT NULL DEFAULT 'pending', exit_code INTEGER,
  duration_ms INTEGER, log_path TEXT, findings_json TEXT, error TEXT, started_at INTEGER,
  completed_at INTEGER, last_activity_at INTEGER, last_activity TEXT, agent_pid INTEGER,
  auto_fix_limit INTEGER);
INSERT INTO repos VALUES ('ra','$EP/alpha','x',NULL,'main',1),('rb','$EP/beta','x',NULL,'main',1);
INSERT INTO runs VALUES ('RA1','ra','fm/a1','h','b','running',NULL,NULL,NULL,100,100,NULL,'v','ed1a908');
INSERT INTO step_results (id,run_id,step_name,step_order,status) VALUES
  ('1','RA1','intent',1,'completed'),('2','RA1','rebase',2,'completed'),('3','RA1','review',3,'running'),
  ('4','RA1','test',4,'pending'),('5','RA1','document',5,'pending'),('6','RA1','lint',6,'pending'),
  ('7','RA1','push',7,'pending'),('8','RA1','pr',8,'pending'),('9','RA1','ci',9,'pending');
SQL
# The data change the refresh must pick up: a2's first run, under the newer
# build's order and its extra stage, and a wire order that moves a2 to the top.
cat > "$EP/swap.sh" <<SH
#!/usr/bin/env bash
cp "$EP/fleet-after.json" "$EP/fleet.json"
sqlite3 "$EP/state.sqlite" "INSERT INTO runs VALUES ('RA2','ra','fm/a2','h','b','running',NULL,NULL,NULL,200,200,NULL,'v','77b9e26');
  INSERT INTO step_results (id,run_id,step_name,step_order,status) VALUES
  ('21','RA2','intent',1,'running'),('22','RA2','rebase',2,'pending'),('23','RA2','lint',3,'pending'),
  ('24','RA2','test',4,'pending'),('25','RA2','review',5,'pending'),('26','RA2','screenshots',6,'pending'),
  ('27','RA2','document',7,'pending'),('28','RA2','push',8,'pending'),('29','RA2','pr',9,'pending'),
  ('30','RA2','ci',10,'pending');"
SH
chmod +x "$EP/swap.sh"
# shellcheck disable=SC2016  # the fake's own script text, expanded when it runs
printf '#!/usr/bin/env bash\n[ "${1:-}" = --version ] && echo "no-mistakes version v (77b9e26) d"\nexit 0\n' > "$EP/bin/no-mistakes"
printf '#!/usr/bin/env bash\nexit 0\n' > "$EP/bin/tmux"
printf '#!/usr/bin/env bash\nexit 1\n' > "$EP/bin/gh"
chmod +x "$EP/bin/"*

cat >"$TMP_ROOT/drive-flow.py" <<'PY'
"""Run bin/fm-crowsnest.sh on a 200x60 pty, send keys, print the final screen.

argv: <fm-crowsnest.sh> <keys>; `swap` runs $DRIVE_SWAP and refreshes after it.
The screen is rebuilt from the viewer's own row writes (ESC[<row>;1H<line>),
the last write to each row winning, and printed one row per line.
"""
import fcntl, os, pty, re, select, struct, subprocess, sys, termios, time

flow, keys = sys.argv[1:3]
KEY = {"down": b"\x1b[B", "enter": b"\r", "colour": b"c", "repo": b"C", "refresh": b"R"}
pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"
    os.execvp(flow, [flow, "--no-ci", "--refresh-ms", "600000"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 60, 200, 0, 0))
seen = b""
def pump(secs, until=None):
    global seen
    end = time.time() + secs
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                return
            if not chunk:
                return
            seen += chunk
            if until and until in seen:
                return
pump(20, b"crowsnest")
pump(1.0)
for k in [k for k in keys.split(",") if k]:
    if k == "swap":
        subprocess.run([os.environ["DRIVE_SWAP"]], check=True)
        mark = len(seen)
        os.write(fd, KEY["refresh"])
        end = time.time() + 20
        while time.time() < end:
            pump(0.5)
            if b"refreshing" in seen[mark:] and b"refreshing" not in seen[-4000:]:
                break
        pump(1.0)
        continue
    os.write(fd, KEY[k])
    pump(1.5)
os.write(fd, b"q")
pump(1.0)
try:
    os.kill(pid, 9)
except ProcessLookupError:
    pass
os.waitpid(pid, 0)
text = seen.decode("utf8", "replace")
screen = {}
for m in re.finditer(r"\x1b\[(\d+);1H(.*?)(?=\x1b\[K)", text, re.S):
    screen[int(m.group(1))] = m.group(2)
for row in sorted(screen):
    print(screen[row])
print("OPENED:" + ";".join(re.findall(r"action=\w+ target=\S+", text)))
PY

entry() {  # <keys>
  PATH="$EP/bin:$PATH" FM_HOME="$EP/home" FM_CROWSNEST_OPEN_DRY_RUN=1 DRIVE_SWAP="$EP/swap.sh" \
    FM_CROWSNEST_SNAPSHOT_DB="$EP/state.sqlite" FM_CROWSNEST_SNAPSHOT_FLEET_JSON="$EP/fleet.json" \
    python3 "$TMP_ROOT/drive-flow.py" "$FLOW" "$1" 2>/dev/null
}
strip() { sed 's/\x1b\[[0-9;]*m//g'; }

# Wire order a1 b1 a2: the frame groups alpha's two under one label, beta's
# under another. down selects the second ROW ON SCREEN, a2, and c colours it.
out=$(entry "down,colour")
plain=$(printf '%s\n' "$out" | strip)
printf '%s\n' "$plain" | grep -n -e '^── ' -e 'Agent [0-9]' | sed 's/ \{3,\}.*//'
order=$(printf '%s\n' "$plain" | grep -o -e '^── [a-z]*' -e 'Agent [0-9]  [a-z0-9]*' | tr '\n' '|')
[ "$order" = "── alpha|Agent 1  a1|Agent 2  a2|── beta|Agent 3  b1|" ] ||
  fail "the entry point did not group agents under their repositories: $order"
[ "$(jq -c . "$EP/home/config/crowsnest-bar-colours.json")" = '{"a2":"red"}' ] ||
  fail "c did not save the selected agent's colour: $(cat "$EP/home/config/crowsnest-bar-colours.json" 2>&1)"
assert_contains "$plain" "c bar colour" "the colour key is not named on screen"
assert_contains "$plain" "bar colour for a2: red" "the colour change was not confirmed on screen"
pass "the entry point groups agents by repository, and c colours and saves only the selected agent"

# Reopened: the saved colour is drawn on a2's block alone, and the state colours
# of every box are untouched. The bar is the first column of a2's box rows.
out=$(entry "")
a2=$(printf '%s\n' "$out" | strip | grep -n 'Agent 2  a2' | cut -d: -f1)
reds=$(printf '%s\n' "$out" | grep -n $'^\x1b\\[31m▌' | cut -d: -f1 | tr '\n' ' ')
printf 'a2 head row %s, red bar rows %s\n' "$a2" "$reds"
[ -n "$reds" ] || fail "the saved colour was not drawn after reopening"
for r in $reds; do
  [ "$r" -gt "$a2" ] && [ "$r" -le $((a2 + 11)) ] || fail "a red bar was drawn outside a2's block, row $r"
done
other=$(printf '%s\n' "$out" | grep -c $'▌')
nreds=$(printf '%s' "$reds" | wc -w | tr -d ' ')
[ "$other" = "$nreds" ] || fail "another agent wears a bar it was never given"
pass "the saved colour survives a restart and marks only its own agent's block"

# Selected a2, then the data changes under the open viewer: a2's run starts in
# the newer build's order, and the wire order moves a2 from the second row to
# the first. After the refresh the cursor is still on a2, its row shows its own
# run's stages, and enter opens a2's window.
out=$(entry "down,swap,enter")
plain=$(printf '%s\n' "$out" | strip)
printf 'after refresh: %s\n' "$(printf '%s\n' "$plain" | grep -o -e '^── [a-z]*' -e 'Agent [0-9]  [a-z0-9]*' | tr '\n' '|')"
sel=$(printf '%s\n' "$plain" | grep '▸' | head -1)
assert_contains "$sel" "a2" "the selection left a2 when a refresh regrouped the rows"
row=$(printf '%s\n' "$plain" | grep -A2 'Agent [0-9]  a2' | sed -n 3p)
assert_contains "$row" "screensh" "the refreshed row did not show its new run's extra stage"
assert_contains "$row" "lint" "the refreshed row lost a stage"
lint_at=$(printf '%s' "$row" | grep -bo 'lint' | head -1 | cut -d: -f1)
review_at=$(printf '%s' "$row" | grep -bo 'review' | head -1 | cut -d: -f1)
[ "$lint_at" -lt "$review_at" ] || fail "the refreshed row is not in its run's order: $row"
assert_contains "$(printf '%s\n' "$out" | tail -1)" "target=fm:a2" "enter after the refresh did not open a2"
pass "an open viewer picks up a new run on refresh, keeps the cursor on the same worker, and enter opens it"

# --- C: the whole repository section's colour ----------------------------------
#
# a2 wears its own red and a1 none, so alpha is mixed. C on a2 makes the whole
# section one colour, the first, because alpha has none of its own, and clears
# a2's single colour; the title and line take it, the count stays dim.
CF="$EP/home/config/crowsnest-bar-colours.json"
printf '{"a2":"red"}\n' > "$CF"
out=$(entry "down,repo")
plain=$(printf '%s\n' "$out" | strip)
[ "$(jq -c . "$CF")" = "{\"repo:$EP/alpha\":\"red\"}" ] ||
  fail "C did not save alpha's colour in place of a2's: $(cat "$CF")"
assert_contains "$plain" "C repo colour" "the repository colour key is not named on screen"
assert_contains "$plain" "repo colour for alpha: red" "the repository colour change was not confirmed on screen"
pass "C on a mixed section saves one colour for the repository and clears the single colour in it"

# Reopened: alpha's title, line and both bars are red; beta's are not.
out=$(entry "")
second=$(printf '%s\n' "$out" | strip | grep -n 'Agent 2  a' | cut -d: -f1)
b1=$(printf '%s\n' "$out" | strip | grep -n '^── beta' | cut -d: -f1)
reds=$(printf '%s\n' "$out" | grep -n $'^\x1b\\[31m▌' | cut -d: -f1 | tr '\n' ' ')
first=${reds%% *}
last=$(printf '%s' "$reds" | awk '{print $NF}')
[ -n "$first" ] && [ "$first" -lt "$second" ] && [ "$last" -gt "$second" ] && [ "$last" -lt "$b1" ] ||
  fail "alpha's two agents do not both wear red, or beta does: rows $reds, second head $second, beta $b1"
assert_contains "$out" $'\x1b[31m── alpha \x1b[0m\x1b[2m2 agents \x1b[0m\x1b[31m─' "alpha's title and line are not red with a dim count"
assert_contains "$out" $'\x1b[97m── beta ' "beta's title changed colour"
pass "a repository colour survives a restart on its title, its line and every bar in it"

# Each press moves the whole section on; past white it is none again.
printf '{"repo:%s/alpha":"white","b1":"cyan"}\n' "$EP" > "$CF"
entry "repo" >/dev/null
[ "$(jq -c . "$CF")" = '{"b1":"cyan"}' ] || fail "C past white did not return alpha to none: $(cat "$CF")"
pass "C past the last colour returns the section to none and leaves the other repository alone"

# A file that cannot be written: the colour still changes on screen, and the
# flash says it was not saved.
printf '{}\n' > "$CF"
chmod 555 "$EP/home/config"
out=$(entry "repo")
chmod 755 "$EP/home/config"
assert_contains "$(printf '%s\n' "$out" | strip)" "repo colour for alpha: red (not saved:" "an unwritable colours file was not reported"
assert_contains "$out" $'\x1b[31m── alpha ' "the colour did not change on screen when it could not be saved"
[ "$(jq -c . "$CF")" = '{}' ] || fail "an unwritable file was changed: $(cat "$CF")"
pass "a colours file that cannot be written leaves the colour on screen and says it was not saved"

# --- a zoom or resize redraws at the new width at once -------------------------
#
# The captain zooms the terminal out (ctrl and minus) to see more: the frame
# must follow the new size with no key press. At 120 columns an eleven-stage
# row has no room to spare and is drawn as it always was, `screensh…` cut; at
# 250 the box grows to its whole label and the arrows lengthen; back at 120 it
# is cut again.
cat >"$TMP_ROOT/resize.py" <<'PY'
"""Run the viewer on a pty, resize it twice, print each size's screen.

argv: <snapshot-file> <tui>. No key is sent between sizes.
"""
import fcntl, os, pty, re, select, struct, sys, termios, time

snap, tui = sys.argv[1:3]
pid, fd = pty.fork()
if pid == 0:
    os.dup2(os.open(snap, os.O_RDONLY), 0)
    os.environ["TERM"] = "xterm-256color"
    os.execvp("node", ["node", tui, "--watch", "--tick", "0"])
def size(cols):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 60, cols, 0, 0))
seen = b""
def pump(secs):
    global seen
    end = time.time() + secs
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                return
            if not chunk:
                return
            seen += chunk
size(120)
pump(3)
marks = []
for cols in (250, 120):
    marks.append(len(seen))
    size(cols)
    pump(1.5)
marks.append(len(seen))
os.write(fd, b"q")
pump(0.5)
try:
    os.kill(pid, 9)
except ProcessLookupError:
    pass
os.waitpid(pid, 0)
for i, b in enumerate(marks):
    # The screen as each size left it: the last write to each row wins. The
    # marks are byte offsets, so the bytes are cut before they are decoded.
    text = seen[:b].decode("utf8", "replace")
    screen = {}
    for m in re.finditer(r"\x1b\[(\d+);1H(.*?)(?=\x1b\[K)", text, re.S):
        screen[int(m.group(1))] = m.group(2)
    rows = [re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", screen[r]) for r in sorted(screen)]
    print(f"=== size {i}")
    print("\n".join(rows))
PY
st() { jq -n --arg s "$1" --arg st "$2" '{step:$s,status:$st,findings:0,duration_ms:70000}'; }
WIDE_STEPS=$(for s in intent rebase lint test review screenshots document push pr ci; do st "$s" completed; done | jq -s '[{step:"building",status:"completed",findings:0,duration_ms:60000}] + .')
WIDE=$(snapshot "[$(jq -n --argjson steps "$WIDE_STEPS" '{
  id:"wide-a1", branch:"fm/wide-a1", project:"/p/eln", worktree:"/wt", window:"eln:fm-wide-a1",
  kind:"ship", mode:"no-mistakes", pipeline:true, endpoint_alive:true, agent_alive:"alive",
  pr:{url:null,number:null}, collection:{ok:true,reason:""},
  run:{present:true,id:"01K",status:"running"}, steps:$steps, active_steps:[], plan:[],
  ci:{collection:{ok:false,reason:"skipped"},checks:[],total:0,passed:0,failed:0,pending:0}}')]")
out=$(python3 "$TMP_ROOT/resize.py" "$WIDE" "$TUI" 2>/dev/null)
part() { printf '%s\n' "$out" | awk -v n="=== size $1" '$0 == n {on = 1; next} /^=== size/ {on = 0} on'; }
assert_contains "$(part 0)" "screensh…" "at 120 columns the frame was not drawn as it always was"
assert_contains "$(part 1)" "│screenshots│" "a resize to 250 columns did not grow the box to its whole label"
assert_not_contains "$(part 1)" "screensh…" "a resize to 250 columns left the label cut"
assert_contains "$(part 1)" "─────────→" "a resize to 250 columns did not lengthen the arrows"
assert_contains "$(part 2)" "screensh…" "a resize back to 120 columns did not return to the narrow frame"
pass "a resize redraws at the new width with no key press, wide and back again"
