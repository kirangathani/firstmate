#!/usr/bin/env bash
# tests/fm-scout-guard.test.sh - the scout-to-ship transition: the write guard
# (bin/fm-scout-guard.sh, bin/fm-scout-guard-policy.mjs), the promotion it waits
# for (bin/fm-promote.sh), and the wiring bin/fm-spawn.sh installs for a scout
# (docs/scout-guard.md).
#
# The load-bearing case is the incident shape: a scout that has been told to
# implement and reaches for a project work tree outside its lab - here a
# worktree nested inside its own, the shape of the 2026-12-01 diverged-review
# scout's branch - is stopped before the write, and the SAME call goes through
# once the task is promoted, on the same record, with the backlog and the fleet
# view agreeing that it is now a ship.
#
# Matrix:
#   (a) policy boundary: the lab, scratch, the report and status file allow;
#       another worktree, a nested worktree, the project clone and the home's
#       records deny, across edit tools, shell redirects and writers, cd
#       tracking, nested shells, git, PR creation and self-promotion
#   (b) a Claude-shaped payload denies with the captain's wording alone on
#       stderr and nothing on stdout; without --claude stdout carries the Grok
#       decision object; OpenCode/Pi-shaped payloads (filePath, apply_patch) deny
#   (c) captain-driven path: deny as a scout, the per-task shim promotes, the
#       same call then allows; backlog kind is ship; a re-run is a no-op
#   (d) supervisor-driven path: firstmate runs fm-promote.sh directly, same result
#   (e) a failed backlog write leaves the meta ship (stricter teardown protection)
#       and a re-run of the same command finishes the backlog
#   (f) fm-spawn installs the guard and the shim for a scout and neither for a ship
#   (g) after promotion the fleet record, which the Flow view reads, says ship
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

GUARD="$ROOT/bin/fm-scout-guard.sh"
PROMOTE="$ROOT/bin/fm-promote.sh"
TMP_ROOT=$(fm_test_tmproot fm-scout-guard)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
SPAWNED_TASK_TMPS=()
cleanup_all() {
  local d
  for d in "${SPAWNED_TASK_TMPS[@]:-}"; do
    [ -n "$d" ] && rm -rf "$d"
  done
  fm_test_cleanup
}
trap cleanup_all EXIT

# The fixtures live under the machine temp dir, which is itself a scratch root
# for a real scout, so the suite names its own scratch root instead.
export FM_SCOUT_SCRATCH_ROOTS="$TMP_ROOT/scratch"

# One fixture: a firstmate home with a scout record, a project clone, the
# scout's lab worktree, a worktree nested inside the lab, and a sibling worktree.
make_fixture() {  # <dir> <id>
  local dir=$1 id=$2
  H="$dir/home"
  P="$dir/proj"
  LAB="$dir/lab"
  ID=$id
  mkdir -p "$H/state" "$H/data/$id" "$H/config" "$TMP_ROOT/scratch" "$dir/tasktmp"
  git init -q "$H"
  fm_git_init_commit "$P"
  git -C "$P" worktree add -q --detach "$LAB"
  git -C "$P" worktree add -q --detach "$LAB/nested"
  git -C "$P" worktree add -q --detach "$dir/other"
  fm_write_meta "$H/state/$id.meta" "window=fm:9" "worktree=$LAB" "project=$P" \
    "harness=claude" "kind=scout" "mode=direct-PR" "tasktmp=$dir/tasktmp"
  {
    echo '# Backlog'
    echo
    echo '## In flight'
    echo "- [ ] $id - investigate the thing (repo: proj) (kind: scout) (since 2026-12-02)"
    echo
    echo '## Queued'
    echo
    echo '## Done'
  } > "$H/data/backlog.md"
}

guard() {  # <args...>  (meta and home of the current fixture)
  "$GUARD" --meta "$H/state/$ID.meta" --home "$H" "$@"
}

expect_guard() {  # <expected-exit> <label> <args...>
  local expected=$1 label=$2 status
  shift 2
  guard "$@" >/dev/null 2>&1
  status=$?
  [ "$status" = "$expected" ] || fail "$label: expected exit $expected, got $status"
}

test_policy_boundary() {
  local d="$TMP_ROOT/a"
  make_fixture "$d" scout-a1
  expect_guard 0 "edit in the lab" --tool Edit --path "$LAB/a.txt"
  expect_guard 2 "edit in a worktree nested in the lab" --tool Edit --path "$LAB/nested/a.txt"
  expect_guard 2 "write to a sibling worktree" --tool Write --path "$d/other/x"
  expect_guard 2 "write to the project clone" --tool Write --path "$P/x"
  expect_guard 0 "write the report" --tool Write --path "$H/data/$ID/report.md"
  expect_guard 0 "write the status file" --tool Write --path "$H/state/$ID.status"
  expect_guard 2 "write the task record" --tool Write --path "$H/state/$ID.meta"
  expect_guard 0 "write the task temp dir" --tool Write --path "$d/tasktmp/x"
  expect_guard 0 "write a scratch dir" --tool Write --path "$TMP_ROOT/scratch/x"
  expect_guard 0 "redirect inside the lab" --tool Bash --command "echo hi > a.txt" --cwd "$LAB"
  expect_guard 2 "redirect after cd out of the lab" --tool Bash --command "cd ../other && echo hi > a.txt" --cwd "$LAB"
  expect_guard 2 "append to another worktree" --tool Bash --command "echo hi >> $d/other/f" --cwd "$LAB"
  expect_guard 2 "cp into another worktree from a nested shell" --tool Bash --command "bash -c 'cp a $d/other/b'" --cwd "$LAB"
  expect_guard 2 "sed -i in another worktree" --tool Bash --command "sed -i s/a/b/ $d/other/f" --cwd "$LAB"
  expect_guard 0 "sed read of another worktree" --tool Bash --command "sed -n 1p $d/other/f" --cwd "$LAB"
  expect_guard 0 "stderr to /dev/null" --tool Bash --command "ls 2>/dev/null >&2" --cwd "$LAB"
  pass "the scout boundary allows the lab, scratch and its own records and denies other work trees"
}

test_policy_git_and_delivery() {
  local d="$TMP_ROOT/a2"
  make_fixture "$d" scout-a2
  expect_guard 0 "detached scratch commit in the lab" --tool Bash --command "git commit -am x" --cwd "$LAB"
  expect_guard 2 "branch creation in the lab" --tool Bash --command "git checkout -b fm/$ID" --cwd "$LAB"
  expect_guard 2 "switch -c in the lab" --tool Bash --command "git switch -c topic" --cwd "$LAB"
  expect_guard 2 "commit in the nested worktree" --tool Bash --command "git -C $LAB/nested commit -m x" --cwd "$LAB"
  expect_guard 2 "add in another worktree from a subshell" --tool Bash --command "(cd $d/other && git add -A)" --cwd "$LAB"
  expect_guard 0 "read another worktree's log" --tool Bash --command "git -C $d/other log --oneline" --cwd "$LAB"
  expect_guard 2 "worktree add with a branch, the incident shape" --tool Bash --command "git -C $P worktree add -b fm/x $d/wt3" --cwd "$LAB"
  expect_guard 2 "worktree add outside scratch" --tool Bash --command "git worktree add $d/wt4" --cwd "$LAB"
  expect_guard 0 "detached worktree add in scratch" --tool Bash --command "git worktree add --detach $TMP_ROOT/scratch/wt5" --cwd "$LAB"
  expect_guard 2 "push" --tool Bash --command "git push origin HEAD" --cwd "$LAB"
  expect_guard 2 "PR creation" --tool Bash --command "gh-axi pr create --title t" --cwd "$LAB"
  expect_guard 0 "PR read" --tool Bash --command "gh-axi pr view 3" --cwd "$LAB"
  expect_guard 2 "self-promotion through the shim" --tool Bash --command "promote-to-crewmate"
  expect_guard 2 "self-promotion through the script" --tool Bash --command "FM_HOME=$H $ROOT/bin/fm-promote.sh $ID"
  git -C "$LAB" checkout -q -b scratch-named
  expect_guard 2 "commit onto a named branch in the lab" --tool Bash --command "git commit -m x" --cwd "$LAB"
  git -C "$LAB" checkout -q --detach
  pass "git and delivery steps that leave durable work are denied while the task is a scout"
}

test_payload_shapes() {
  local d="$TMP_ROOT/b" out err status message
  make_fixture "$d" scout-b1
  message=$(node --input-type=module -e "import { DENY_MESSAGE } from '$ROOT/bin/fm-scout-guard-policy.mjs'; process.stdout.write(DENY_MESSAGE)")
  assert_contains "$message" 'Scouts cannot edit outside of their own designated "lab"' "the refusal is not the captain's wording"
  out=$(jq -n --arg p "$d/other/x" '{tool_name:"Edit",tool_input:{file_path:$p,old_string:"a",new_string:"b"}}' \
    | guard --claude 2>"$d/err")
  status=$?
  err=$(cat "$d/err")
  expect_code 2 "$status" "claude-shaped edit outside the lab"
  [ -z "$out" ] || fail "claude mode wrote to stdout: $out"
  [ "$err" = "$message" ] || fail "stderr is not exactly the captain's refusal: $err"
  out=$(jq -n --arg c "git -C $d/other commit -m x" '{toolName:"Bash",toolInput:{command:$c}}' | guard 2>/dev/null)
  expect_code 2 $? "grok-shaped commit in another worktree"
  [ "$(printf '%s' "$out" | jq -r '.decision')" = deny ] || fail "grok decision object missing: $out"
  jq -n --arg p "$d/other/x" '{tool_name:"write",tool_input:{filePath:$p,content:"x"}}' | guard >/dev/null 2>&1
  expect_code 2 $? "opencode-shaped write outside the lab"
  jq -n --arg p "$d/other/x" --arg c "$LAB" \
    '{tool_name:"apply_patch",tool_input:{patchText:("*** Begin Patch\n*** Add File: " + $p + "\n+x\n*** End Patch\n")},cwd:$c}' \
    | guard >/dev/null 2>&1
  expect_code 2 $? "apply_patch adding a file outside the lab"
  jq -n --arg c "$LAB" '{tool_name:"apply_patch",tool_input:{patchText:"*** Begin Patch\n*** Add File: inside.txt\n+x\n*** End Patch\n"},cwd:$c}' \
    | guard >/dev/null 2>&1
  expect_code 0 $? "apply_patch inside the lab"
  : | guard >/dev/null 2>&1
  expect_code 0 $? "empty payload"
  pass "each harness payload shape is read and the refusal is the captain's wording alone"
}

write_shim() {  # <dir> -> path of a promote-to-crewmate shim for the current fixture
  mkdir -p "$1/scout-bin"
  cat > "$1/scout-bin/promote-to-crewmate" <<EOF
#!/usr/bin/env bash
exec env FM_PROMOTE_IN_WINDOW=1 FM_HOME='$H' FM_STATE_OVERRIDE='$H/state' FM_DATA_OVERRIDE='$H/data' FM_CONFIG_OVERRIDE='$H/config' '$PROMOTE' '$ID'
EOF
  chmod 755 "$1/scout-bin/promote-to-crewmate"
  printf '%s\n' "$1/scout-bin/promote-to-crewmate"
}

promote_env() {
  FM_SPAWN_NO_GUARD=1 FM_ROOT_OVERRIDE='' FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" \
    FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" "$@"
}

test_captain_driven_promotion() {
  local d="$TMP_ROOT/c" shim out
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; return 0; }
  make_fixture "$d" scout-c1
  expect_guard 2 "first edit while a scout" --tool Edit --path "$LAB/nested/feature.txt"
  assert_absent "$LAB/nested/feature.txt" "the denied edit wrote anyway"
  shim=$(write_shim "$d")
  # What the captain's `! promote-to-crewmate` runs: the shim itself, outside
  # the agent's tool path, so the guard is not consulted.
  out=$("$shim" 2>&1) || fail "the shim did not promote: $out"
  assert_contains "$out" "promoted $ID to crewmate" "the shim did not report the promotion"
  assert_grep "kind=ship" "$H/state/$ID.meta" "the record still says scout"
  [ "$(grep -c '^kind=' "$H/state/$ID.meta")" = 1 ] || fail "the record carries more than one kind"
  assert_grep "(kind: ship)" "$H/data/backlog.md" "the backlog still says scout"
  assert_grep "window=fm:9" "$H/state/$ID.meta" "promotion lost the original window"
  assert_grep "worktree=$LAB" "$H/state/$ID.meta" "promotion lost the original worktree"
  expect_guard 0 "the same edit after promotion" --tool Edit --path "$LAB/nested/feature.txt"
  out=$("$shim" 2>&1) || fail "a second promotion failed: $out"
  assert_contains "$out" "already a crewmate" "a repeated promotion was not a no-op"
  pass "captain-driven: the first edit stops, the shim promotes in place, and the same edit then goes through"
}

test_supervisor_driven_promotion() {
  local d="$TMP_ROOT/d" out
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; return 0; }
  make_fixture "$d" scout-d1
  expect_guard 2 "push while a scout" --tool Bash --command "git push" --cwd "$LAB"
  out=$(promote_env "$PROMOTE" "$ID" 2>&1) || fail "fm-promote.sh failed: $out"
  assert_grep "kind=ship" "$H/state/$ID.meta" "the record still says scout"
  assert_grep "(kind: ship)" "$H/data/backlog.md" "the backlog still says scout"
  expect_guard 0 "push after promotion" --tool Bash --command "git push" --cwd "$LAB"
  pass "supervisor-driven: firstmate's own promotion lifts the guard on the same record"
}

test_failed_backlog_write_is_retry_safe() {
  local d="$TMP_ROOT/e" fb out status
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; return 0; }
  make_fixture "$d" scout-e1
  fb=$(fm_fakebin "$d")
  # A tasks-axi that passes the compatibility probe but fails the write.
  cat > "$fb/tasks-axi" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  update) [ "\${2:-}" = --help ] && exec "$(command -v tasks-axi)" "\$@"; echo "error: disk full" >&2; exit 1 ;;
  *) exec "$(command -v tasks-axi)" "\$@" ;;
esac
EOF
  chmod +x "$fb/tasks-axi"
  out=$(PATH="$fb:$PATH" promote_env "$PROMOTE" "$ID" 2>&1)
  status=$?
  expect_code 1 "$status" "a failed backlog write"
  assert_contains "$out" "re-run this command" "the failure did not name the retry"
  assert_grep "kind=ship" "$H/state/$ID.meta" "a failed backlog write left the scout carve-out on the record"
  assert_grep "(kind: scout)" "$H/data/backlog.md" "the fake write somehow landed"
  out=$(promote_env "$PROMOTE" "$ID" 2>&1) || fail "the retry failed: $out"
  assert_grep "(kind: ship)" "$H/data/backlog.md" "the retry did not finish the backlog"
  pass "a failed backlog write keeps ship protection and a re-run finishes the promotion"
}

test_spawn_installs_guard_and_shim_for_a_scout_only() {
  local d="$TMP_ROOT/f" fb resp log out hook payload status kind id wt
  for kind in scout ship; do
    id="spawn-$kind-f1"
    SPAWNED_TASK_TMPS+=("/tmp/fm-$id")
    H="$d/$kind/home"
    P="$d/$kind/alpha"
    wt="$d/$kind/wt"
    mkdir -p "$H/data" "$H/state" "$H/config" "$d/$kind/responses"
    touch "$H/state/.last-watcher-beat"
    printf -- '# Projects\n- alpha [direct-PR] - test project (added 2026-12-02)\n' > "$H/data/projects.md"
    flag=
    [ "$kind" = scout ] && flag=--scout
    # shellcheck disable=SC2086 # flag is an intentional optional word
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$H" FM_DATA_OVERRIDE="$H/data" FM_STATE_OVERRIDE="$H/state" \
      FM_CONFIG_OVERRIDE="$H/config" "$ROOT/bin/fm-brief.sh" "$id" alpha $flag >/dev/null
    fm_git_worktree "$P" "$wt" "fm/spawned"
    resp="$d/$kind/responses"
    log="$d/$kind/log"
    : > "$log"
    fb=$(fm_fakebin "$d/$kind")
    cat > "$fb/orca" <<'SH'
#!/usr/bin/env bash
set -u
COUNT_FILE="$FM_ORCA_RESPONSES/.count"
{ printf 'orca'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$FM_ORCA_LOG"
if [ "${1:-}" = status ]; then printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n'; exit 0; fi
n=$(( $(cat "$COUNT_FILE" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$COUNT_FILE"
[ -f "$FM_ORCA_RESPONSES/$n.exit" ] && exit "$(cat "$FM_ORCA_RESPONSES/$n.exit")"
[ -f "$FM_ORCA_RESPONSES/$n.out" ] && cat "$FM_ORCA_RESPONSES/$n.out"
exit 0
SH
    chmod +x "$fb/orca"
    printf '1\n' > "$resp/1.exit"
    printf '{"ok":true,"result":{"repo":{"id":"repo-x"}}}\n' > "$resp/2.out"
    printf '{"ok":true,"result":{"worktree":{"id":"wt-x","path":"%s"},"terminal":{"handle":"term-x"}}}\n' "$wt" > "$resp/3.out"
    # shellcheck disable=SC2086 # flag is an intentional optional word
    out=$(PATH="$fb:$PATH" FM_ORCA_LOG="$log" FM_ORCA_RESPONSES="$resp" FM_ROOT_OVERRIDE="$ROOT" \
      FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" \
      FM_PROJECTS_OVERRIDE="$d/unused-projects" FM_SPAWN_NO_GUARD=1 \
      "$ROOT/bin/fm-spawn.sh" "$id" "$P" claude --backend orca $flag 2>&1) || fail "the $kind spawn failed: $out"
    hook=$(jq -r '[.hooks.PreToolUse[] | select(.matcher | test("Edit")) | .hooks[0].command][0] // ""' "$wt/.claude/settings.local.json")
    # Every ship and scout pane also gets the in-window teardown shim
    # (bin/fm-crewmate-teardown.sh), baked with this task and home.
    assert_present "/tmp/fm-$id/crew-bin/crewmate-teardown" "a $kind spawn did not install the teardown shim"
    assert_present "/tmp/fm-$id/crew-bin/crewmate-rename" "a $kind spawn did not install the rename shim"
    assert_present "/tmp/fm-$id/crew-bin/authorise-crewmate-push" "a $kind spawn did not install the push-authority shim"
    assert_present "/tmp/fm-$id/crew-bin/captain-driven" "a $kind spawn did not install the captain-control shim"
    assert_present "/tmp/fm-$id/crew-bin/firstmate-driven" "a $kind spawn did not install the hand-back shim"
    assert_contains "$(tr '\037' ' ' < "$log")" "export PATH='/tmp/fm-$id/crew-bin'" "the teardown shim is not put on the pane's PATH"
    assert_contains "$(tr '\037' ' ' < "$log")" "export FM_CREW_ID='$id' FM_CREW_STATE=" "the pane is not told its crew identity for the ownership label"
    out=$(cd "$wt" && "/tmp/fm-$id/crew-bin/crewmate-teardown" 2>&1)
    expect_code 1 $? "the installed teardown shim on an orca worker"
    assert_contains "$out" "supports tmux workers only" "the installed teardown shim did not reach this task's record"
    if [ "$kind" = ship ]; then
      [ -z "$hook" ] || fail "a ship spawn installed the scout guard: $hook"
      assert_absent "/tmp/fm-$id/scout-bin" "a ship spawn installed the promotion shim"
      continue
    fi
    assert_contains "$hook" "fm-scout-guard.sh" "a scout spawn did not install the guard"
    assert_present "/tmp/fm-$id/scout-bin/promote-to-crewmate" "a scout spawn did not install the promotion shim"
    assert_contains "$(tr '\037' ' ' < "$log")" "export PATH='/tmp/fm-$id/scout-bin'" "the shim is not put on the scout pane's PATH"
    # Run the installed hook command exactly as Claude would, on an edit into a
    # sibling worktree of the same project.
    git -C "$P" worktree add -q --detach "$d/$kind/sibling"
    payload=$(jq -n --arg p "$d/$kind/sibling/x" '{tool_name:"Write",tool_input:{file_path:$p,content:"x"}}')
    printf '%s' "$payload" | bash -c "$hook" >/dev/null 2>&1
    status=$?
    expect_code 2 "$status" "the installed hook on a write outside the lab"
    out=$(FM_ROOT_OVERRIDE='' "/tmp/fm-$id/scout-bin/promote-to-crewmate" 2>&1) || fail "the installed shim failed: $out"
    # The worker's agent reads this output, so firstmate's own supervision
    # banners (watcher repair, checkout tangle) must not appear in it.
    assert_not_contains "$out" "WATCHER" "the in-window promotion printed firstmate's supervision banner"
    assert_not_contains "$out" "TANGLE" "the in-window promotion printed firstmate's checkout banner"
    assert_grep "kind=ship" "$H/state/$id.meta" "the installed shim did not promote this task"
    printf '%s' "$payload" | bash -c "$hook" >/dev/null 2>&1
    expect_code 0 $? "the installed hook after promotion"
    # (g) The fleet record the Flow view consumes now says ship for this task.
    kind_now=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" \
      FM_CONFIG_OVERRIDE="$H/config" FM_PROJECTS_OVERRIDE="$d/unused-projects" PATH="$fb:$PATH" \
      FM_ORCA_LOG="$log" FM_ORCA_RESPONSES="$resp" \
      "$ROOT/bin/fm-fleet-snapshot.sh" --json 2>/dev/null | jq -r --arg id "$id" '.tasks[] | select(.id==$id) | .kind')
    [ "$kind_now" = ship ] || fail "the fleet record still reads the promoted task as: $kind_now"
  done
  pass "fm-spawn wires the guard and the promotion shim into a scout, and the fleet record reads ship after promotion"
  pass "fm-spawn installs the in-window teardown shim for ship and scout workers"
}

test_policy_boundary
test_policy_git_and_delivery
test_payload_shapes
test_captain_driven_promotion
test_supervisor_driven_promotion
test_failed_backlog_write_is_retry_safe
test_spawn_installs_guard_and_shim_for_a_scout_only
