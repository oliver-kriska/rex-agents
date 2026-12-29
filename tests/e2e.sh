#!/bin/bash
# End-to-end test on a THROWAWAY Rex server. Never touches your own server:
#   - starts its own `rex server run` on a private socket, with its own state dir and config
#   - pins every rex call with -S (REX_SERVER alone falls back to the home server when the
#     named server is down)
#   - "restarts" by sending SIGTERM to that server's PID only, after checking its command line
#   - runs fake `claude` / `amp` / `agy` binaries (tests/fake.c), never the real ones
#
# Covers: save → server restart → revive; park → reopen with conversations; template round trip;
# HUB_NAME names (chosen once, kept across restart/revive/park, made unique on template-open).
# Usage: tests/e2e.sh            (needs cc, jq, python3 and fzf)
#        REX_BIN=/path/to/rex tests/e2e.sh   (test another Rex version)
#        REX_BIN=legacy-rex REX_UPGRADE_BIN=native-rex tests/e2e.sh   (also upgrade the server at the end)
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/rex-agents-e2e.XXXXXX")
SOCK="/tmp/rex-agents-e2e-$$.sock" # unix socket paths must stay short
HUB_SOCK="/tmp/rex-agents-hub-$$.sock"
URL="unix://$SOCK"
# REX_BIN picks the Rex binary (e.g. a downloaded preview not yet running as your server). The test
# server, every client call and bin/rex-agents (through $T/bin/rex, first on PATH) all use it.
REX=${REX_BIN:-$(command -v rex || echo "$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex")}
SERVER_PID=
EXTRA_PID=
WATCH_PID=

rx() { "$REX" --autostart=false -S "$URL" "$@"; }
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "ok - $*"; }

stop_server() {
  [ -n "$SERVER_PID" ] || return 0
  if ps -o command= -p "$SERVER_PID" | grep -q -- "--listen $URL"; then
    kill -TERM "$SERVER_PID"
    while kill -0 "$SERVER_PID" 2>/dev/null; do sleep 0.2; done
  fi
  SERVER_PID=
}
stop_extra() {
  [ -n "$EXTRA_PID" ] || return 0
  if ps -o comm= -p "$EXTRA_PID" | grep -Fq "$T/bin/hub-server"; then
    kill -TERM "$EXTRA_PID"
    wait "$EXTRA_PID" 2>/dev/null || true
  fi
  EXTRA_PID=
}
stop_watch() {
  [ -n "$WATCH_PID" ] || return 0
  kill -TERM "$WATCH_PID" 2>/dev/null || true
  wait "$WATCH_PID" 2>/dev/null || true
  WATCH_PID=
}
cleanup() { stop_watch; stop_extra; stop_server; rm -f "$SOCK" "$HUB_SOCK"; rm -rf "$T"; }
trap cleanup EXIT INT TERM

# ---- environment: fakes first on PATH, private dirs, a zsh that reads none of your rc files
mkdir -p "$T/bin" "$T/state" "$T/cfg" "$T/agents" "$T/templates" "$T/claude" "$T/amp/threads" "$T/agy/brain" "$T/zdot" "$T/w/dir with space" "$T/w/hub-live" "$T/w/plain"
cc -O0 -o "$T/bin/claude" "$ROOT/tests/fake.c"
cp "$T/bin/claude" "$T/bin/amp"
cp "$T/bin/claude" "$T/bin/agy"
cp "$T/bin/claude" "$T/bin/hub-server"
cp "$T/bin/claude" "$T/bin/btop"
ln -s "$REX" "$T/bin/rex"
cat > "$T/zdot/.zshrc" <<EOF
export PATH="$T/bin:\$PATH"
PROMPT='e2e %# '
EOF
: > "$T/zdot/.zprofile"
ln -s "$ROOT/rex-agents" "$T/cfg/rex-agents"
cat > "$T/cfg/init.lua" <<EOF
require("rex-agents.actions"){ bin = "$ROOT/bin/rex-agents" }
rex.action{ name = "e2e_ui_probe", title = "e2e ui probe", run = function()
  if not rex.ui then return { reason = "missing" } end
  local _, reason = rex.ui.pick{ title = "Test", items = { { id = "ok", title = "OK" } } }
  return { reason = reason }
end }
rex.action{ name = "e2e_services", title = "e2e services", run = function(ctx)
  local f = io.open("$T/services.txt", "a"); f:write(ctx.session_id, "\n"); f:close()
  local e = io.open("$T/events.txt", "a"); e:write("services\n"); e:close()
end }
EOF
cat > "$T/local.lua" <<EOF
return {
  hub = true,
  hub_env = true,
  pr_not_found_hint = "Ask the test finder.",
  viewers = { "btop" },
  labelled = { hub = { cwd_suffix = "/hub-live", cmd = { "$T/bin/hub-server", "start", "two words", "$T/ready" },
    ready = { path = "$T/ready", timeout = 5 } } },
  services = { labels = { iex = "iex -S mix phx.server" }, action = "e2e_services" },
}
EOF
unset REX_SESSION REX_BLOCK REX_CLIENT HUB_NAME
export ZDOTDIR="$T/zdot" PATH="$T/bin:$PATH" REX_SERVER="$URL" REX_AGENTS_SERVER="$URL" \
  REX_AGENTS_STATE="$T/agents" REX_AGENTS_TEMPLATES="$T/templates" REX_AGENTS_CLAUDE_SESSIONS="$T/claude" \
  REX_AGENTS_CONFIG="$T/local.lua" FAKE_AMP_DIR="$T/amp" FAKE_AGY_DIR="$T/agy" REX_AGENTS_WATCH_LABEL=- FAKE_EVENTS="$T/events.txt" \
  REX_AGENTS_CLAUDE_PROJECTS="$T/projects" REX_AGENTS_GH="$T/bin/gh"
RA="$ROOT/bin/rex-agents"

start_server() {
  "$REX" server run --listen "$URL" --state-dir "$T/state" --config "$T/cfg/init.lua" >>"$T/server.log" 2>&1 &
  SERVER_PID=$!
  i=0; until rx whoami >/dev/null 2>&1; do i=$((i + 1)); [ $i -lt 100 ] || fail "server did not start"; sleep 0.1; done
}

# pane output of session $1, pane labelled $2
pane() {
  b=$(rx block ls -s "$1" --json | jq -r --arg l "$2" '.blocks[] | select(.label == $l) | .block_id' | head -1)
  rx capture -s "$1" -b "$b" --trim --unwrap
}
wait_for() { # wait_for SESSION LABEL REGEX
  i=0; until pane "$1" "$2" | grep -Eq "$3"; do i=$((i + 1)); [ $i -lt 50 ] || { pane "$1" "$2" | tail -5; fail "$1/$2: no match for $3"; }; sleep 0.2; done
}

start_server
echo "# $("$REX" version | head -1)"

# Exercise both public lock users with real OS process identities, without any pane writes.
cat >"$T/locks.lua" <<'EOF'
package.path = rex.args.root .. "/?.lua;" .. package.path
local A = require("rex-agents.core")
local function run(argv)
  local r = assert(A.exec(argv)); assert(r.ok, r.stderr); return (r.stdout:gsub("%s+$", ""))
end
local pid = tonumber(run({ "/bin/sh", "-c", "printf '%s\n' \"$PPID\"" }))
local started = run({ "/usr/bin/env", "LC_ALL=C", "/bin/ps", "-p", tostring(pid), "-o", "lstart=" }):gsub("^%s+", "")
local dead = tonumber(run({ "/bin/sh", "-c", "printf '%s\n' \"$$\"" }))
A.snapshot = function() return { { windows = {} } } end
A.config.hub = false
A.config.labelled.lock_test = { ready = false }
A.pane_state = function() return "idle" end
A.labelled_running = function() return nil end
local lock, entered
local function inside()
  entered = true
  local owner = assert(A.read_json(lock .. "/owner.json"))
  assert(owner.pid == pid and owner.started == started, "lock records the wrong process identity")
  assert(run({ "/usr/bin/stat", "-f", "%Lp", lock .. "/owner.json" }) == "600")
end
local write = A.write_json
A.write_json = function(path, ...)
  if path == A.paths.snap then inside() end
  return write(path, ...)
end
rex.block.call = function() inside(); return true end
for _, name in ipairs({ "names.lock", "labelled-start.lock" }) do
  lock = A.paths.state .. "/" .. name
  for _, case in ipairs({ "live", "dead", "reused", "legacy", "fresh", "malformed" }) do
    run({ "mkdir", lock })
    if case == "live" or case == "dead" or case == "reused" or case == "fresh" then
      write(lock .. "/owner.json", { pid = case == "dead" and dead or pid,
        started = case == "reused" and "old process start time" or started }, "600")
    elseif case == "malformed" then
      write(lock .. "/owner.json", { pid = pid }, "600")
    end
    if case ~= "fresh" then run({ "touch", "-t", "200001010000", lock }) end
    local before = A.read_file(lock .. "/owner.json")
    entered = false
    if name == "names.lock" then
      local r = A.save()
      assert(entered and r.panes == 0 or not entered and r.skipped, "incorrect save result")
    else
      local r, err = A.start_command("unused", "unused", "never typed", "lock_test", true)
      assert(entered and r == true or not entered and err:find("locked"), "incorrect launch result")
    end
    local blocked = case == "live" or case == "fresh" or case == "malformed"
    assert(entered ~= blocked, name .. ": incorrect expiry for " .. case)
    if blocked then
      assert(A.read_file(lock .. "/owner.json") == before, "changed a protected owner")
      os.remove(lock .. "/owner.json")
      run({ "rmdir", lock })
    else
      assert(not A.exec({ "test", "-d", lock }).ok, "successful operation leaked lock")
    end
  end
  -- A release that fails once must not block this live process.
  local function use()
    if name == "names.lock" then return A.save().panes == 0 end
    return A.start_command("unused", "unused", "never typed", "lock_test", true) == true
  end
  local rename = os.rename
  os.rename = function(from, to)
    if from == lock then return nil, "injected" end
    return rename(from, to)
  end
  assert(use(), "a failed release must not fail the operation")
  os.rename = rename
  assert(A.exec({ "test", "-d", lock }).ok, "the injected failure did not leave the lock")
  run({ "touch", "-t", "200001010000", lock })
  assert(use(), name .. ": a failed release blocks its own process")
  assert(not A.exec({ "test", "-d", lock }).ok, "retried release leaked lock")
end
EOF
rx 'do' "$T/locks.lua" root="$ROOT" >/dev/null
ok "both locks: live owners protected, dead/reused PIDs and legacy locks expire, failed releases retried, owner identity and cleanup checked"

# ---- fixture
cat > "$T/fixture.lua" <<EOF
local W = "$T/w"
local function b(label, cwd, input)
  local o = { cwd = cwd }
  if input then o.initial_input = input .. "\r" end
  return { block = { flavor = "com.superlogical.terminal.shell", label = label, options = o } }
end
local function h(a, c) return { split = { direction = "horizontal", ratio = 0.5, before = a, after = c } } end
local function v(a, c) return { split = { direction = "vertical", ratio = 0.3, before = a, after = c } } end
assert(rex.call("session.create", { label = "Proj", initial_windows = {
  { window_label = "Agents", layout = h(
    v(b("mgr", W .. "/dir with space", "claude --dangerously-load-development-channels server:amp-bridge 'do the thing'"),
      v(b("amp", W .. "/plain", "amp"), b("runner", W .. "/plain", "amp --no-tui --runner-id r1"))),
    v(v(b("hub", W .. "/hub-live", "$T/bin/hub-server start 'two words' $T/ready"), b("iex", W .. "/plain", nil)),
      v(b("restarted", W .. "/plain", "CLAUDE_CODE_RELAUNCH_RESUME_HINT_FLAGS='--model opus --add-dir /tmp' claude --resume 11111111-2222-3333-4444-555555555555"),
        v(b("plain", W .. "/plain", nil), b("oneshot", W .. "/plain", "amp -x 'one shot'"))))) } } }))
assert(rex.call("session.create", { label = "Park Me", initial_windows = {
  { window_label = "Work", layout = h(b("busy", W .. "/plain", "FAKE_STATUS=busy claude --model opus"), b("thread", W .. "/plain", "amp")) } } }))
assert(rex.call("session.create", { label = "Hub Names", initial_windows = {
  { window_label = "Names", layout = h(
    h(b("named", W .. "/plain", "FAKE_NAME='worker demo 2' claude"), b("shell", W .. "/plain", "FAKE_NAME=auto-x FAKE_NAME_SOURCE=derived claude")),
    h(b("mgr", W .. "/plain", "claude"), b("envd", W .. "/plain", "HUB_NAME=from-env claude"))) } } }))
EOF
rx 'do' "$T/fixture.lua" >/dev/null
wait_for Proj mgr "^session "
wait_for Proj amp "^thread "
wait_for "Park Me" busy "^session "
wait_for "Hub Names" envd "^session "

# ---- save
"$RA" save | grep -q "saved 12 panes" || { jq -c "[.panes[].label]" "$T/agents/panes.json"; fail "expected 12 saved panes"; }
P="$T/agents/panes.json"
jq -e '[.panes[] | select(.label == "mgr")][0].revive | index("do the thing") == null and .[1] == "--dangerously-load-development-channels" and .[2] == "server:amp-bridge" and .[3] == "--resume"' "$P" >/dev/null \
  || fail "quoted prompt must be dropped, flags kept"
jq -e '[.panes[] | select(.label == "restarted")][0].fresh == ["claude","--model","opus","--add-dir","/tmp"]' "$P" >/dev/null || fail "/restart hint flags"
jq -e '[.panes[] | select(.label == "runner")][0].revive == ["amp","--no-tui","--runner-id","r1"]' "$P" >/dev/null || fail "amp runner"
jq -e '[.panes[] | select(.label == "oneshot" or .label == "plain")] | length == 0' "$P" >/dev/null || fail "one-shot amp and plain shells are not saved"
ok "save: 12 panes, exact argv, hint flags, runner, skips"

# ---- hub names, chosen on the first save
hub() { jq -r --arg s "$1" --arg l "$2" '[.panes[] | select(.session == $s and .label == $l)][0].hub_name' "$P"; }
expect_hub() { got=$(hub "$1" "$2"); echo "$got" | grep -Eq "^$3\$" || fail "hub name of $1/$2: got $got, want $3"; }
expect_hub "Hub Names" named "worker-demo-2"            # 1: Claude session name you set
expect_hub "Hub Names" shell "hub-names-claude-[0-9a-z]{6}" # 3: derived name, generic label
expect_hub "Hub Names" mgr "mgr"                         # 2: label (sessions are named in order)
expect_hub Proj mgr "proj-mgr"                           #    taken → session name in front
expect_hub "Hub Names" envd "from-env"                   # 0: HUB_NAME it already runs with
expect_hub Proj amp "proj-amp-[0-9a-z]{6}"
expect_hub Proj runner "runner"
expect_hub "Park Me" busy "busy"
jq -e '[.panes[] | select(.kind == "services" or .kind == "labelled") | .hub_name] | all(. == null)' "$P" >/dev/null || fail "only agents get hub names"
jq -e '[.panes[].hub_name | select(.)] | length == (unique | length)' "$P" >/dev/null || fail "hub names must be unique"
jq -e '[.panes[] | keys[] | select(startswith("_"))] | length == 0' "$P" >/dev/null || fail "helper fields leaked into panes.json"
names() { jq -S '[.panes | to_entries[] | {b: .key, h: .value.hub_name}] | sort_by(.b)' "$P"; }
names >"$T/names1.json"
ok "hub names: session name, label, block id, collisions, env"

# ---- status: started by hand, so only the pane started with HUB_NAME has it
st() { "$RA" status --json | jq -r --arg s "$1" --arg l "$2" '[.panes[] | select(.session == $s and .label == $l)][0].state'; }
[ "$(st "Hub Names" envd)" = ok ] || fail "status: envd runs with its name"
[ "$(st Proj mgr)" = "restart pending" ] || { "$RA" status; fail "status: mgr is restart pending"; }
[ "$("$RA" status --json | jq '[.panes[]] | length')" = 12 ] || fail "status lists agents, labelled and services"
"$RA" status --json | jq -e '[.panes[] | select(.session_id == null or .block_id == null)] | length == 0' >/dev/null || fail "status rows carry session and block ids"
"$RA" status --json | jq -e '[.panes[] | .native.state == "unsupported" and .native_saved.state == "unsupported"] | all' >/dev/null \
  || fail "legacy status exposes current and saved native capability"
"$RA" status | grep -q "running agent(s) have no HUB_NAME yet" || fail "status footer"
"$RA" verify >/dev/null || { "$RA" verify; fail "verify after the first save"; }
cp "$P" "$T/before-restart.json"
ok "status: ok / restart pending; verify passes"
# ---- (a) restart the server: panes come back as empty shells under the same block IDs
OLD_SERVER=$(jq -r .server "$P")
stop_server
rm -f "$T/ready"
: >"$T/events.txt"
start_server

# The notice deliberately excludes shells still starting. Wait for this fixture's
# restored panes before asserting the count, rather than racing shell startup.
cat >"$T/restored.lua" <<EOF
package.path = "$ROOT/?.lua;" .. package.path
local A = require("rex-agents.core")
for bid, e in pairs(A.load_snap().panes) do
  if A.pane_state(e.session_id, bid) ~= "idle" then rex.stop(1) end
end
EOF
i=0; until rx 'do' "$T/restored.lua" >/dev/null 2>&1; do
  i=$((i + 1)); [ $i -lt 50 ] || fail "restored fixture shells did not become idle"; sleep 0.2
done

# ---- the watcher's notice after the restart: one per server instance, none with notify = false
cat >"$T/notify.sh" <<EOF
#!/bin/sh
printf '%s|%s\n' "\$1" "\$2" >>"$T/notified.txt"
EOF
chmod +x "$T/notify.sh"
: >"$T/notified.txt"
sed 's/^return {/return { notify = false,/' "$T/local.lua" >"$T/quiet.lua"
watch_once() { # watch_once CONFIG: run the watcher until it has decided on the notice, then stop it
  REX_AGENTS_CONFIG="$1" REX_AGENTS_NOTIFY_CMD="$T/notify.sh" "$REX" --autostart=false -S "$URL" 'do' "$ROOT/rex-agents/watch.lua" --all interval=3600 soon=3600 >"$T/watch.log" 2>&1 &
  W=$!
  i=0; until grep -q "restart notice: " "$T/watch.log"; do
    i=$((i + 1)); [ $i -lt 100 ] || { cat "$T/watch.log"; fail "watcher did not save"; }; sleep 0.2
  done
  kill -TERM "$W"; wait "$W" 2>/dev/null || true
}
as_before_restart() { jq --arg s "$OLD_SERVER" '.server = $s' "$P" >"$T/p.json" && mv "$T/p.json" "$P"; }
watch_once "$T/quiet.lua"
[ ! -s "$T/notified.txt" ] || fail "notify = false: no notification"
as_before_restart
watch_once "$T/local.lua"
[ "$(cat "$T/notified.txt")" = "rex-agents|12 panes can be brought back — press ⌘⇧B" ] || { cat "$T/notified.txt" "$T/watch.log"; fail "one notification after the restart, including services"; }
grep -q "restart notice: sent: 12 panes" "$T/watch.log" || fail "watcher logs the notice"
watch_once "$T/local.lua"
as_before_restart # a watcher that restarts before its own save under the new server: notified.json says done
watch_once "$T/local.lua"
[ "$(wc -l <"$T/notified.txt")" -eq 1 ] || { cat "$T/notified.txt"; fail "the notice must not repeat for the same server"; }
[ "$(stat -f %Lp "$T/agents/notified.json")" = 600 ] || fail "notified.json must be private"
ok "restart notice: once per server, nothing typed, off with notify = false"

# ---- saves that keep being skipped send one notification, then resume by themselves
"$RA" save >/dev/null
: >"$T/notified.txt"
mkdir "$T/agents/names.lock"
REX_AGENTS_CONFIG="$T/local.lua" REX_AGENTS_NOTIFY_CMD="$T/notify.sh" "$REX" --autostart=false -S "$URL" 'do' "$ROOT/rex-agents/watch.lua" --all interval=1 soon=3600 alert=3 >"$T/watch.log" 2>&1 &
WATCH_PID=$!
i=0; until [ -s "$T/notified.txt" ]; do
  i=$((i + 1)); [ $i -lt 150 ] || { cat "$T/watch.log"; fail "no notification for skipped saves"; }; sleep 0.2
done
MISSED=$(grep -c "another save or agent publication" "$T/watch.log")
i=0; until [ "$(grep -c "another save or agent publication" "$T/watch.log")" -ge $((MISSED + 2)) ]; do
  i=$((i + 1)); [ $i -lt 100 ] || { cat "$T/watch.log"; fail "watcher stopped trying to save"; }; sleep 0.2
done
[ "$(cat "$T/notified.txt")" = "rex-agents|Sessions not saved for 0 min — run rex-agents verify" ] || { cat "$T/notified.txt" "$T/watch.log"; fail "one notification for skipped saves"; }
GEN=$(jq .generation "$P")
rmdir "$T/agents/names.lock"
i=0; until [ "$(jq .generation "$P")" -gt "$GEN" ]; do
  i=$((i + 1)); [ $i -lt 100 ] || { cat "$T/watch.log"; fail "saving did not resume"; }; sleep 0.2
done
stop_watch
ok "skipped saves: one notification, and saving resumes"

"$RA" save >/dev/null
[ "$(jq '.panes | length' "$P")" = 12 ] || fail "restart must keep every saved pane"
[ "$(jq -r .server "$P")" != "$OLD_SERVER" ] || fail "server id must change on restart"
[ "$("$RA" revive --dry-run | grep -vc "^services:")" = 11 ] || fail "11 panes must be revivable after the restart"
names | diff - "$T/names1.json" >/dev/null || fail "hub names must survive the restart"
[ "$(st Proj mgr)" = "not running" ] || fail "status after restart: not running"
"$RA" verify --against "$T/before-restart.json" >/dev/null || { "$RA" verify --against "$T/before-restart.json"; fail "verify --against after restart"; }
ok "(a) restart: 12 panes kept, new server id, same hub names"

# ---- a shell inside a shell counts as busy: revive skips that pane
bid_of() { rx block ls -s "$1" --json | jq -r --arg l "$2" '.blocks[] | select(.label == $l) | .block_id' | head -1; }
# Exercise the real fzf in a test-server terminal, including its cursor-row fallback.
CONTROL=$(rx new Picker --json | jq -r .session_id)
picker() {
  PICKER=$(rx run -s "$CONTROL" --label picker --keep-open --json -- env \
    FZF_DEFAULT_OPTS='--bind=ctrl-a:deselect-all' "$RA" revive --pick --pause | jq -r '.block_ids[0]')
  wait_for "$CONTROL" picker 'revive>'
}
picker_done() {
  wait_for "$CONTROL" picker 'press any key'
  rx send-key -s "$CONTROL" -b "$PICKER" space
  rx block close -s "$CONTROL" "$PICKER"
}
picker
rx send-key -s "$CONTROL" -b "$PICKER" ctrl+a
rx send-key -s "$CONTROL" -b "$PICKER" enter
picker_done
[ ! -s "$T/events.txt" ] || fail "empty selection started a program or service"
[ "$("$RA" revive --dry-run | grep -vc '^services:')" = 11 ] || fail "empty selection revived a pane"
picker
rx send-key -s "$CONTROL" -b "$PICKER" esc
picker_done
[ ! -s "$T/events.txt" ] || fail "escape started a program or service"
picker
rx send-key -s "$CONTROL" -b "$PICKER" ctrl+a
rx send -s "$CONTROL" -b "$PICKER" 'services: Proj'
wait_for "$CONTROL" picker '1/12'
rx send-key -s "$CONTROL" -b "$PICKER" tab
rx send-key -s "$CONTROL" -b "$PICKER" enter
picker_done
[ "$(cat "$T/events.txt")" = services ] || fail "selecting the service row must run only that action"
[ "$("$RA" revive --dry-run | grep -vc '^services:')" = 11 ] || fail "service selection started an unselected agent"
: >"$T/events.txt"
UI_REASON=$(rx 'do' -s "$CONTROL" e2e_ui_probe | jq -r .reason)
case "$UI_REASON" in missing|no_client) ;; *) fail "unexpected headless UI reason: $UI_REASON" ;; esac
rx 'do' -s "$CONTROL" revive_agents >/dev/null
PICKER=$(bid_of "$CONTROL" revive)
wait_for "$CONTROL" revive 'revive>'
rx send-key -s "$CONTROL" -b "$PICKER" esc
wait_for "$CONTROL" revive 'press any key'
rx send-key -s "$CONTROL" -b "$PICKER" space
[ ! -s "$T/events.txt" ] || fail "native fallback cancellation started work"
ok "action falls back to real fzf with UI reason $UI_REASON"
cp "$P" "$T/before-invalid.json"
for arg in --dryrun --only --unknown; do
  if "$RA" revive --save-first "$arg" >"$T/invalid.txt" 2>&1; then fail "revive accepted $arg"; fi
done
cmp "$P" "$T/before-invalid.json" || fail "invalid arguments triggered a save"
"$RA" revive --only '' >/dev/null
"$RA" revive --only block:unknown >/dev/null
[ ! -s "$T/events.txt" ] || fail "empty/unknown --only started work"
PROJ_ID=$(rx ls --json | jq -r '.sessions[] | select(.label == "Proj") | .session_id')
"$RA" revive --only="services:$PROJ_ID" >/dev/null
[ "$(cat "$T/events.txt")" = services ] || fail "--only service selector started an agent"
: >"$T/events.txt"
rx kill "$CONTROL"
ok "picker: empty selection and Escape do nothing; services are explicitly selectable"

rx send -s Proj -b "$(bid_of Proj amp)" $'zsh\r'
i=0; until [ "$(rx block ls -s Proj --json >/dev/null; pane Proj amp | grep -c 'e2e %')" -ge 2 ] || [ $i -ge 50 ]; do i=$((i + 1)); sleep 0.2; done
"$RA" revive >"$T/revive0.txt"
[ "$(head -2 "$T/events.txt")" = "$(printf 'hub-server\nservices')" ] || { cat "$T/events.txt"; fail "hub ready, then services, before agents"; }
[ -e "$T/ready" ] || fail "hub readiness path was created"
grep -q "timed out" "$T/revive0.txt" && fail "hub readiness must succeed, not time out"
ok "revive order: waits for labelled readiness, then services, then agents"
grep -q "^skipped: Proj / Agents: pane is busy" "$T/revive0.txt" || { cat "$T/revive0.txt"; fail "nested shell must be skipped"; }
[ "$(grep -c '^started:' "$T/revive0.txt")" = 10 ] || { cat "$T/revive0.txt"; fail "expected 10 started next to the nested shell"; }
rx send -s Proj -b "$(bid_of Proj amp)" $'exit\r'
sleep 1
ok "revive re-checks each pane: a nested shell is skipped"

# ---- (b) revive everything
STAMP=$(python3 -c 'import time; print(time.monotonic())')
AMP_BID=$(bid_of Proj amp)
"$RA" revive --only "$AMP_BID,services:$PROJ_ID" >"$T/revive.txt"
assert_published() { # SESSION LABEL, measured from STAMP set before the launch CLI
  local bid pid
  bid=$(bid_of "$1" "$2")
  pid=$(rx block call -s "$1" -b "$bid" process | jq -r .foreground.pid)
  python3 - "$T/agents/names.json" "$bid" "$pid" "$STAMP" <<'PY'
import json, sys, time, os
path, bid, pid, start = sys.argv[1:]
with open(path) as f:
    entry = json.load(f)['blocks'].get(bid)
assert entry and int(pid) in entry['pids'], (bid, pid, entry)
elapsed = time.monotonic() - float(start)
assert elapsed < 10, elapsed
assert os.stat(path).st_mode & 0o777 == 0o600
print(f'ok - immediate names.json: {elapsed:.3f}s from CLI invocation (includes plan + verification), pid {pid}')
PY
}
assert_published Proj amp
[ "$(grep -c '^started:' "$T/revive.txt")" = 1 ] || { cat "$T/revive.txt"; fail "expected the skipped pane to start now"; }
grep -q "^services:" "$T/revive.txt" || fail "services action"
wait_for Proj mgr "argv: \[--dangerously-load-development-channels\] \[server:amp-bridge\] \[--resume\]"
wait_for Proj amp "argv: \[threads\] \[continue\] \[T-"
wait_for Proj runner "argv: \[--no-tui\] \[--runner-id\] \[r1\]"
wait_for Proj restarted "argv: \[--model\] \[opus\] \[--add-dir\] \[/tmp\] \[--resume\] \[11111111-2222-3333-4444-555555555555\]"
pane Proj plain | grep -q FAKE && fail "plain shell must stay empty"
wait_for Proj mgr "^hub=proj-mgr$"
wait_for Proj amp "^hub=proj-amp-"
wait_for Proj runner "^hub=runner$"
wait_for "Hub Names" named "^hub=worker-demo-2$"
wait_for "Hub Names" envd "^hub=from-env$"
wait_for "Hub Names" shell "^hub=hub-names-claude-"
CONTROL=$(rx new ServicesPicker --json | jq -r .session_id)
BEFORE=$(wc -l <"$T/services.txt")
picker
rx send-key -s "$CONTROL" -b "$PICKER" ctrl+a enter
picker_done
[ "$(wc -l <"$T/services.txt")" -eq "$BEFORE" ] || fail "services-only picker bypassed empty selection"
picker
rx send-key -s "$CONTROL" -b "$PICKER" enter
picker_done
[ "$(wc -l <"$T/services.txt")" -eq "$((BEFORE + 1))" ] || fail "selected services-only action did not run once"
rx kill "$CONTROL"
ok "services-only revive still asks; empty selection cancels, selected action runs once"
"$RA" revive --dry-run | grep -q "^services:" || true
"$RA" save >/dev/null
[ "$(jq -r '[.panes[] | select(.kind != "services")] | map(.alive_on) | unique | length' "$P")" = 1 ] || fail "revived panes are alive on the new server"
names | diff - "$T/names1.json" >/dev/null || fail "hub names must survive the revive"
ok "(b) revive: 10 + 1 commands typed into the right panes with their HUB_NAME, services action run"

# ---- status after the revive: every agent runs with its name
"$RA" status --json | jq -e '[.panes[] | select(.kind == "claude" or .kind == "amp" or .kind == "amp-runner") | select(.state != "ok")] | length == 0' >/dev/null \
  || { "$RA" status; fail "status after revive: all ok"; }
# verify finds what the manual checks looked for
mkdir -p "$T/bad"
jq '(.panes | to_entries | map(select(.value.session == "Proj" and (.value.label == "amp" or .value.label == "runner"))) | map(.key)) as $k
    | .panes[$k[0]].hub_name = "dup" | .panes[$k[1]].hub_name = "dup" | .panes[$k[0]]._env_hub = "x"' "$P" >"$T/bad/panes.json"
jq '(.panes | to_entries | map(select(.value.label == "mgr" and .value.session == "Proj")) | .[0].key) as $b
    | .panes[$b].revive = ["claude", "--model", "other"]
    | .panes["block:gone"] = {kind: "claude", label: "gone", session: "Proj", revive: ["claude"]}' "$P" >"$T/bad/old.json"
REX_AGENTS_STATE="$T/bad" "$RA" verify --against "$T/bad/old.json" >"$T/verify.txt" 2>&1 && fail "verify must fail on a bad panes.json"
grep -q "hub name dup is used by 2 live panes" "$T/verify.txt" || { cat "$T/verify.txt"; fail "verify: duplicate hub name"; }
grep -q "helper field _env_hub" "$T/verify.txt" || fail "verify: leaked helper field"
grep -q "revive command changed: Proj" "$T/verify.txt" || fail "verify: changed revive command"
grep -q "gone since .*pane closed" "$T/verify.txt" || fail "verify: closed pane is a warning"
REX_AGENTS_WATCH_LABEL=e2e-no-such-watcher "$RA" verify >"$T/verify.txt" 2>&1 && fail "verify must fail without the watcher"
grep -q "watcher e2e-no-such-watcher is not loaded" "$T/verify.txt" || fail "verify: watcher"
ok "status after revive: all ok; verify catches duplicates, leaked fields, changed commands, missing watcher"

# ---- (c) park and reopen
PARK=$(rx ls --json | jq -r '.sessions[] | select(.label == "Park Me") | .session_id')
# An idle Claude starts work while the terminal confirmation is visible. A stale yes must
# leave it running, with the saved template intact. No competing `rex do` or layout change.
mkfifo "$T/park-input"
"$RA" park "$PARK" <"$T/park-input" >"$T/park-race.txt" 2>&1 &
park_pid=$!
exec 3>"$T/park-input"
i=0; until grep -q '\[y/N\]' "$T/park-race.txt"; do
  i=$((i + 1)); [ "$i" -lt 100 ] || fail "park prompt did not appear"; sleep 0.1
done
sed -i '' 's/"status":"idle"/"status":"busy"/' "$T"/claude/*.json
echo y >&3; exec 3>&-
if wait "$park_pid"; then fail "park accepted stale confirmation"; fi
grep -q 'Claude started working' "$T/park-race.txt" && test -s "$T/templates/park-me.json" || fail "park race lost warning or template"
echo y | "$RA" park "$PARK" >"$T/park.txt"
grep -q "Reopen later with" "$T/park.txt" || fail "park hint"
grep -q "Still working" "$T/park.txt" || fail "park warns about a busy Claude turn"
rx ls --json | jq -e '[.sessions[] | select(.label == "Park Me")] | length == 0' >/dev/null || fail "park must close the session"
jq -e '.windows[0].layout.split.before.block.resume | test("^claude --model opus --resume ")' "$T/templates/park-me.json" >/dev/null || fail "template resume"
jq -e '.windows[0].layout.split.before.block.hub_name == "busy" and .windows[0].layout.split.after.block.hub_name == "thread"' "$T/templates/park-me.json" >/dev/null || fail "template hub names"
"$RA" template-open park-me >/dev/null
wait_for "Park Me" busy "argv: \[--model\] \[opus\] \[--resume\]"
wait_for "Park Me" thread "argv: \[threads\] \[continue\] \[T-"
wait_for "Park Me" busy "^hub=busy$"
"$RA" template-open park-me | grep -q "already open" || fail "already-open guard"
ok "(c) park + reopen: conversations continue, same hub names"
[ "$(jq -r .name "$T/agents/last-template.json")" = park-me ] || fail "last-used template not saved"
[ "$(stat -f %Lp "$T/agents/last-template.json")" = 600 ] || fail "last-used template must be private"

# ---- templates keep hand-written cmd/hold
PROJ=$(rx ls --json | jq -r '.sessions[] | select(.label == "Proj") | .session_id')
"$RA" template-save "$PROJ" >/dev/null
jq '(.. | objects | select(.label? == "oneshot")) |= (.cmd = "echo hold" | .hold = true)' "$T/templates/proj.json" >"$T/p.json" && mv "$T/p.json" "$T/templates/proj.json"
"$RA" template-save "$PROJ" >/dev/null
jq -e '[.. | objects | select(.label? == "oneshot")][0] | .cmd == "echo hold" and .hold == true' "$T/templates/proj.json" >/dev/null || fail "hold kept"
jq -e '[.. | objects | select(.label? == "iex")][0].cmd == "iex -S mix phx.server"' "$T/templates/proj.json" >/dev/null || fail "services cmd"
jq '(.. | objects | select(.label? == "mgr")) |= (.hub_name = "custom-mgr")' "$T/templates/proj.json" >"$T/p.json" && mv "$T/p.json" "$T/templates/proj.json"
"$RA" template-save "$PROJ" >/dev/null
jq -e '[.. | objects | select(.label? == "mgr")][0].hub_name == "custom-mgr"' "$T/templates/proj.json" >/dev/null || fail "hand-written hub name kept"
ok "templates: hand-written cmd/hold/hub_name kept, services command"

# ---- a template opened next to the session it was saved from: taken names get the new session's name
HUBS=$(rx ls --json | jq -r '.sessions[] | select(.label == "Hub Names") | .session_id')
"$RA" template-save "$HUBS" >/dev/null
jq '.name = "Hub Copy"' "$T/templates/hub-names.json" >"$T/h.json" && mv "$T/h.json" "$T/templates/hub-names.json"
"$RA" template-open hub-names --fresh >/dev/null
wait_for "Hub Copy" named "^hub=hub-copy-worker-demo-2$"
wait_for "Hub Copy" mgr "^hub=hub-copy-mgr$"
"$RA" save >/dev/null
# unique among live panes (the parked session's old blocks keep their names for a week; seen is older)
jq -e '([.panes[].seen] | max) as $m | [.panes[] | select(.seen == $m) | .hub_name | select(.)] | length == (unique | length)' "$P" >/dev/null \
  || { jq -c '[.panes[] | {session, label, hub_name, seen}]' "$P"; fail "hub names unique after template-open"; }
ok "template-open: taken hub names get the session name in front"

# ---- Claude Code relaunched itself (/restart, update): the session runs in a child process
cat > "$T/relaunch.lua" <<EOF
assert(rex.call("session.create", { label = "Relaunch", initial_windows = {
  { window_label = "R", layout = { block = { flavor = "com.superlogical.terminal.shell", label = "re",
    options = { cwd = "$T/w/plain", initial_input = "FAKE_RELAUNCH=1 CLAUDE_CODE_RELAUNCH_RESUME_HINT_FLAGS= claude --model opus --allowed-tools a --allowed-tools a\\r" } } } } } }))
EOF
rx 'do' "$T/relaunch.lua" >/dev/null
wait_for Relaunch re "^session "
SID=$(pane Relaunch re | sed -n 's/^session //p' | head -1)
"$RA" save >/dev/null
jq -e --arg s "$SID" '[.panes[] | select(.session == "Relaunch")][0].revive == ["claude","--model","opus","--allowed-tools","a","--resume",$s]' "$P" >/dev/null \
  || { jq -c '[.panes[] | select(.session == "Relaunch")]' "$P"; fail "relaunched claude: session from the child, flags deduped, empty hint ignored"; }
ok "relaunched Claude Code: session id from the child process, repeated flags dropped"

# ---- names.json: running agents by block, with their processes; a broken sessions file still reads
cat > "$T/broken.lua" <<EOF
assert(rex.call("session.create", { label = "Broken", initial_windows = {
  { window_label = "B", layout = { block = { flavor = "com.superlogical.terminal.shell", label = "brk",
    options = { cwd = "$T/w/plain", initial_input = "FAKE_BROKEN=1 claude --model opus\\r" } } } } } }))
EOF
rx 'do' "$T/broken.lua" >/dev/null
wait_for Broken brk "^session "
"$RA" save >/dev/null
jq -e '[.panes[] | select(.session == "Broken")][0].revive | index("--resume") != null' "$P" >/dev/null || fail "sessions file with a stray } must still give the session id"
N="$T/agents/names.json"
[ "$(stat -f %Lp "$N")" = 600 ] || fail "names.json must be private"
jq -e '.version == 1 and (.server | length) > 0 and (.blocks | length) > 0' "$N" >/dev/null || fail "names.json shape"
jq -e '[.blocks[].hub_name] | length == (unique | length)' "$N" >/dev/null || fail "names.json names unique"
RB=$(rx block ls -s Relaunch --json | jq -r '.blocks[0].block_id')
jq -e --arg b "$RB" '.blocks[$b].pids | length == 2' "$N" >/dev/null || { jq . "$N"; fail "relaunched claude lists both processes"; }
CHILD=$(jq -r --arg b "$RB" '.blocks[$b].pids[1]' "$N")
ps -o comm= -p "$CHILD" | grep -q claude || fail "second pid is the running child"
jq -e '[.blocks[] | select(.kind != "claude" and .kind != "amp" and .kind != "amp-runner")] | length == 0' "$N" >/dev/null || fail "names.json lists agents only"
ok "names.json: private, versioned, unique names, agent pids incl. the relaunched child; tolerant sessions parse"

# ---- tab-to-session + start-pending: the new session's blocks come from session.create (on
# preview.20 they start without an owner), and start-pending writes into them from another `rex do`
BRK=$(rx ls --json | jq -r '.sessions[] | select(.label == "Broken") | .session_id')
BWIN=$(rx window ls -s "$BRK" --json | jq -r '.windows[0].window_id')
"$RA" tab-to-session "$BRK" "$BWIN" Moved >/dev/null
wait_for Moved brk "claude --model opus --resume "
pane Moved brk | grep -q "^FAKE" && fail "tab-to-session must type the command, not run it"
STAMP=$(python3 -c 'import time; print(time.monotonic())')
"$RA" start-pending Moved | grep -q "^started brk" || fail "start-pending output"
assert_published Moved brk
wait_for Moved brk "argv: \[--model\] \[opus\] \[--resume\]"
jq -e '.Moved == null' "$T/agents/pending.json" >/dev/null || fail "start-pending clears what it started"
ok "tab-to-session + start-pending: typed into session.create blocks, then run"

# ---- labelled guard on template-open and pending starts, including commands in unlabelled panes
jq -n --arg cwd "$T/w/hub-live" --arg cmd "$T/bin/hub-server start 'two words' '$T/ready'" \
  '{name:"Guard", windows:[{label:"Work", layout:{block:{label:"hub", cwd:$cwd, cmd:$cmd}}}]}' >"$T/templates/guard.json"
"$RA" template-open guard >"$T/guard.txt"
grep -q "already running (pid .*in Proj / hub" "$T/guard.txt" || { cat "$T/guard.txt"; fail "template guard reports existing Rex location"; }
pane Guard hub | grep -q "hub-server" && fail "duplicate command must not even be staged"
"$RA" save >/dev/null
G=$(rx ls --json | jq -r '.sessions[] | select(.label == "Guard") | .session_id')
GW=$(rx window ls -s "$G" --json | jq -r '.windows[0].window_id')
"$RA" tab-to-session "$G" "$GW" PendingHub >/dev/null
"$RA" start-pending PendingHub >"$T/pending.txt"
grep -q "already running (pid" "$T/pending.txt" || { cat "$T/pending.txt"; fail "pending starts guard duplicates"; }
pane PendingHub hub | grep -q "hub-server" && fail "pending duplicate command must not be typed"
jq -e '.PendingHub | length == 1' "$T/agents/pending.json" >/dev/null || fail "skipped pending starts remain retryable"
ok "labelled duplicate guard: template-open and start-pending leave panes untouched"

# Move the test hub to an unlabelled pane on the private server.
rx send -s Proj -b "$(bid_of Proj hub)" $'\003'
sleep 0.5
rx send -s Proj -b "$(bid_of Proj plain)" "$T/bin/hub-server start 'two words' '$T/ready' --extra"$'\r'
wait_for Proj plain '^FAKE hub-server'
"$RA" save >/dev/null
jq -e '[.panes[] | select(.session == "Proj" and .label == "plain")] | length == 0' "$P" >/dev/null || fail "wrong-pane hub must not acquire a saved entry"
"$RA" status --json >"$T/status.json"
jq -e '.warnings | index("hub: runs in Proj/plain, not in its labelled pane") != null' "$T/status.json" >/dev/null || fail "status diagnoses wrong-pane hub"
"$RA" verify >"$T/verify.txt"
grep -q 'hub: runs in Proj/plain, not in its labelled pane' "$T/verify.txt" || fail "verify diagnoses wrong-pane hub"
"$RA" revive --dry-run >"$T/plan.txt"
grep -q '^skipped: hub: already running (pid .*in Proj / plain' "$T/plan.txt" || fail "revive excludes wrong-pane running hub"
# The picker uses plan.todo; assert that it has no labelled row rather than drive interactive fzf.
cat >"$T/plan.lua" <<EOF
package.path = "$ROOT/?.lua;" .. package.path
local A = require("rex-agents.core")
for _, t in ipairs(A.revive_plan().todo) do assert(not t.labelled, "duplicate offered to picker") end
EOF
rx 'do' "$T/plan.lua" >/dev/null
ok "wrong-pane hub: reported by status/verify, excluded from revive picker, not saved there"

# A process outside Rex still blocks a launch; a near-match argv must not block one.
rx send -s Proj -b "$(bid_of Proj plain)" $'\003'
sleep 0.5
"$T/bin/hub-server" start 'two words' "$T/ready" --external >"$T/external.txt" &
EXTRA_PID=$!
sleep 0.2
"$RA" start-pending PendingHub >"$T/pending.txt"
grep -q "already running (pid $EXTRA_PID)" "$T/pending.txt" || { cat "$T/pending.txt"; fail "machine-wide duplicate detection"; }
stop_extra
"$T/bin/hub-server" starter 'two words' "$T/ready" >"$T/external.txt" &
EXTRA_PID=$!
sleep 0.2
"$RA" start-pending PendingHub >"$T/pending.txt"
grep -q '^started hub' "$T/pending.txt" || { cat "$T/pending.txt"; fail "different whole argv word must not match"; }
wait_for PendingHub hub '^FAKE hub-server'
jq -e '.PendingHub == null' "$T/agents/pending.json" >/dev/null || fail "successful pending launch clears retry"
stop_extra
ok "machine-wide guard: matches extra argv, rejects partial argument matches, retries safely"

# Stale saved commands are warnings; revive plans use current config, never the stale argv.
rx send -s PendingHub -b "$(bid_of PendingHub hub)" $'\003'
sleep 0.5
"$RA" save >/dev/null
jq '(.panes[] | select(.kind == "labelled")).revive = ["obsolete-hub", "start"]' "$P" >"$T/p.json" && mv "$T/p.json" "$P"
"$RA" verify >"$T/verify.txt"
grep -q 'saved revive differs from current config cmd' "$T/verify.txt" || fail "verify stale labelled cmd"
"$RA" revive --dry-run >"$T/plan.txt"
grep -q 'obsolete-hub' "$T/plan.txt" && fail "stale labelled command offered for revive"
grep -q 'hub-server start' "$T/plan.txt" || fail "current labelled config not offered"
sed 's/labelled = {/labelled = { absent = { cmd = { "e2e-absent-program" } },/' "$T/local.lua" >"$T/absent.lua"
REX_AGENTS_CONFIG="$T/absent.lua" "$RA" verify >"$T/verify.txt"
grep -q 'absent: configuration matches no pane' "$T/verify.txt" || fail "verify orphan configuration"
"$RA" revive >"$T/multi-revive.txt"
[ "$(grep -c '^started:' "$T/multi-revive.txt")" -eq 1 ] || { cat "$T/multi-revive.txt"; fail "multiple saved hub panes must start just one program"; }
wait_for Guard hub '^FAKE hub-server'
grep -q 'already running (pid' "$T/multi-revive.txt" || fail "revive must recheck after the first labelled launch"
rx send -s Guard -b "$(bid_of Guard hub)" $'\003'
sleep 0.5
ok "verify: stale labelled commands and unmatched configuration; revive uses current command"

# A readiness timeout warns and continues to the next program; hold still only stages text.
sed "s@ready = { path = \"$T/ready\", timeout = 5 }@ready = { path = \"$T/never-ready\", timeout = 1 }@" "$T/local.lua" >"$T/timeout.lua"
jq --arg cwd "$T/w/plain" '.name = "Timeout" | .windows[0].layout = {split:{direction:"horizontal", before:.windows[0].layout,
  after:{split:{direction:"vertical", before:{block:{label:"viewer",cwd:$cwd,cmd:"btop"}},after:{block:{label:"held",cwd:$cwd,cmd:"echo HELD",hold:true}}}}}}' \
  "$T/templates/guard.json" >"$T/templates/timeout.json"
REX_AGENTS_CONFIG="$T/timeout.lua" "$RA" template-open timeout >"$T/timeout.txt"
grep -q 'readiness timed out.*continuing' "$T/timeout.txt" || { cat "$T/timeout.txt"; fail "readiness timeout reported"; }
wait_for Timeout viewer '^FAKE btop'
wait_for Timeout held 'echo HELD'
pane Timeout held | grep -q '^HELD$' && fail "held command must not run"
"$RA" save >/dev/null
"$RA" status --json >"$T/status.json"
jq -e '[.panes[] | select(.session == "Timeout" and .label == "viewer")][0] | .kind == "btop" and .state == "running"' "$T/status.json" >/dev/null || fail "viewer status"
jq '(.panes[] | select(.session == "Proj" and .label == "mgr")) |= (del(.revive) | .note = "no session ID found")' "$P" >"$T/bad/panes.json"
# The pane is stopped only in the private fixture so status must use its saved unresumable entry.
rx send -s Proj -b "$(bid_of Proj mgr)" $'\003'
sleep 0.5
REX_AGENTS_STATE="$T/bad" "$RA" status --json >"$T/status.json"
jq -e '[.panes[] | select(.session == "Proj" and .label == "mgr")][0].state == "cannot resume: no session ID found"' "$T/status.json" >/dev/null || fail "unresumable reason"
jq -e '[.panes[] | select(.state == "pane missing")] | length > 0' "$T/status.json" >/dev/null || fail "missing saved panes included"
ok "readiness timeout continues; held commands stay staged; status includes viewers, missing and unresumable panes"

# Two clients can open different templates together, but must not launch two copies of the hub.
rx send -s Timeout -b "$(bid_of Timeout hub)" $'\003'
sleep 0.5
jq '.name = "ConcurrentA"' "$T/templates/guard.json" >"$T/templates/concurrent-a.json"
jq '.name = "ConcurrentB"' "$T/templates/guard.json" >"$T/templates/concurrent-b.json"
BEFORE=$(grep -c '^hub-server$' "$T/events.txt")
"$RA" template-open concurrent-a >"$T/a.txt" &
A_PID=$!
"$RA" template-open concurrent-b >"$T/b.txt" &
B_PID=$!
wait "$A_PID"
wait "$B_PID"
sleep 2.5
[ "$(grep -c '^hub-server$' "$T/events.txt")" -eq "$((BEFORE + 1))" ] || { cat "$T/a.txt" "$T/b.txt"; fail "concurrent clients started duplicate hubs"; }
cat "$T/a.txt" "$T/b.txt" | grep -Eq 'already running|labelled launch locked' || fail "concurrent loser explains the skip"
ok "concurrent template clients start exactly one labelled program"

# A launcher that execs a different runtime cannot be found by its original argv.
# Python is only a test fixture; the production probe uses macOS nc with empty stdin.
PYTHON=$(command -v python3)
cat >"$T/listener.py" <<'PY'
import os, socket, sys, time
path, starts = sys.argv[1:3]
with open(starts, "a") as f:
    f.write("launch\n")
if len(sys.argv) > 3:
    sys.exit(0)  # the launcher ran, but no listening process ever appeared
time.sleep(1)
if os.path.exists(path):
    os.unlink(path)
server = socket.socket(socket.AF_UNIX)
server.bind(path)
server.listen(16)
print("SOCKET READY", flush=True)
while True:
    client, _ = server.accept()
    assert client.recv(1) == b"", "probe sent a payload"
    client.close()
PY
cat >"$T/bin/hub-wrapper" <<EOF
#!/bin/sh
exec "$PYTHON" -u "$T/listener.py" "\$@"
EOF
chmod +x "$T/bin/hub-wrapper"
cat >"$T/socket.lua" <<EOF
return { labelled = { socket_hub = {
  cmd = { "$T/bin/hub-wrapper", "$HUB_SOCK", "$T/socket-starts" },
  running = { socket = "$HUB_SOCK" }, ready = true,
} } }
EOF
jq -n --arg cwd "$T/w/plain" --arg cmd "$T/bin/hub-wrapper '$HUB_SOCK' '$T/socket-starts'" \
  '{name:"SocketHub",windows:[{label:"Work",layout:{block:{label:"socket_hub",cwd:$cwd,cmd:$cmd}}}]}' >"$T/templates/socket-hub.json"
REX_AGENTS_CONFIG="$T/socket.lua" "$RA" template-open socket-hub >"$T/socket.txt"
wait_for SocketHub socket_hub '^SOCKET READY'
grep -q 'not confirmed\|timed out' "$T/socket.txt" && fail "wrapper launch confirmed by socket"
[ ! -d "$T/agents/labelled-start.lock" ] || fail "socket-confirmed launch releases lock"
REX_AGENTS_CONFIG="$T/socket.lua" "$RA" save >/dev/null
REX_AGENTS_CONFIG="$T/socket.lua" "$RA" status --json | jq -e --arg msg "already running ($(basename "$HUB_SOCK") answers)" \
  '[.panes[] | select(.session == "SocketHub")][0].state == $msg' >/dev/null || fail "socket override status"
jq '.name = "SocketCopy"' "$T/templates/socket-hub.json" >"$T/templates/socket-copy.json"
REX_AGENTS_CONFIG="$T/socket.lua" "$RA" template-open socket-copy >"$T/socket.txt"
grep -q 'already running (.* answers)' "$T/socket.txt" || fail "socket blocks duplicate launch"
[ "$(wc -l <"$T/socket-starts")" -eq 1 ] || fail "wrapper launched twice"
pane SocketCopy socket_hub | grep -q hub-wrapper && fail "socket duplicate was typed"

# A closed listener leaves a socket file. It must fail both running and matching ready.path probes.
rx send -s SocketHub -b "$(bid_of SocketHub socket_hub)" $'\003'
sleep 0.5
[ -S "$HUB_SOCK" ] || fail "stale socket fixture must exist"
sed "s@ready = true@ready = { path = \"$HUB_SOCK\", timeout = 0 }@" "$T/socket.lua" >"$T/socket-path.lua"
cat >"$T/stale.lua" <<EOF
package.path = "$ROOT/?.lua;" .. package.path
local A = require("rex-agents.core")
assert(not A.labelled_running("socket_hub"), "stale socket marked running")
assert(A.wait_ready("socket_hub"):find("timed out"), "stale socket marked ready")
EOF
(REX_AGENTS_CONFIG="$T/socket-path.lua"; export REX_AGENTS_CONFIG; rx 'do' "$T/stale.lua" >/dev/null) # subshell: sh keeps assignments made before a function call
jq '.name = "SocketRestart"' "$T/templates/socket-hub.json" >"$T/templates/socket-restart.json"
# Fresh locks refuse a launch; abandoned ones recover without manual intervention.
mkdir "$T/agents/labelled-start.lock"
REX_AGENTS_CONFIG="$T/socket.lua" "$RA" template-open socket-restart >"$T/socket.txt"
grep -q 'labelled launch locked' "$T/socket.txt" || fail "fresh lock must not be removed"
touch -t 200001010000 "$T/agents/labelled-start.lock"
REX_AGENTS_CONFIG="$T/socket.lua" "$RA" save >/dev/null
REX_AGENTS_CONFIG="$T/socket.lua" "$RA" revive >"$T/socket.txt"
grep -q '^started:' "$T/socket.txt" || { cat "$T/socket.txt"; fail "expired lock permits stale socket restart"; }
[ "$(wc -l <"$T/socket-starts")" -eq 2 ] || fail "stale socket did not restart exactly once"
[ ! -d "$T/agents/labelled-start.lock" ] || fail "recovered lock released"
ok "wrapper argv: socket confirms launch, blocks duplicates, rejects stale files; expired locks recover"

# A wrapper that exits without listening must warn and release the lock, not wedge all launches.
sed "s@\"$T/socket-starts\"@\"$T/socket-starts\", \"--no-socket\"@; s@$HUB_SOCK@$HUB_SOCK.missing@g; s@ready = true@ready = false@" \
  "$T/socket.lua" >"$T/unconfirmed.lua"
jq --arg cmd "$T/bin/hub-wrapper '$HUB_SOCK.missing' '$T/socket-starts' --no-socket" \
  '.name = "Unconfirmed" | .windows[0].layout.block.cmd = $cmd' "$T/templates/socket-hub.json" >"$T/templates/unconfirmed.json"
REX_AGENTS_CONFIG="$T/unconfirmed.lua" "$RA" template-open unconfirmed >"$T/socket.txt"
grep -q 'launch not confirmed within 10s' "$T/socket.txt" || { cat "$T/socket.txt"; fail "unconfirmed launch warning"; }
[ ! -d "$T/agents/labelled-start.lock" ] || fail "unconfirmed launch leaked lock"
ok "unconfirmed wrapper launch warns and releases lock"

# No watcher or save call: startup publication must find the relaunched child's PID itself.
echo 'return {hub=true}' >"$T/no-env.lua"
mkdir -p "$T/slow-bin"
cat >"$T/slow-bin/claude" <<EOF
#!/bin/sh
sleep "\${FAKE_START_DELAY:-2}"
exec "$T/bin/claude" "\$@"
EOF
chmod +x "$T/slow-bin/claude"
jq -n --arg cwd "$T/w/plain" --arg cmd "FAKE_RELAUNCH=1 '$T/slow-bin/claude'" \
  '{name:"Immediate",windows:[{layout:{block:{label:"agent",cwd:$cwd,cmd:$cmd}}}]}' >"$T/templates/immediate.json"
STAMP=$(python3 -c 'import time; print(time.monotonic())')
REX_AGENTS_CONFIG="$T/no-env.lua" "$RA" template-open immediate >"$T/immediate.txt"
assert_published Immediate agent
IB=$(bid_of Immediate agent)
jq -e --arg b "$IB" '.blocks[$b].pids | length == 2' "$N" >/dev/null || fail "immediate publication omitted relaunched child"
CHILD=$(jq -r --arg b "$IB" '.blocks[$b].pids[1]' "$N")
ps -o comm= -p "$CHILD" | grep -q claude || fail "published child is not running"
jq --arg cmd "FAKE_START_DELAY=12 '$T/slow-bin/claude'" '.name = "Slow" | .windows[0].layout.block.cmd = $cmd' \
  "$T/templates/immediate.json" >"$T/templates/slow.json"
STAMP=$(python3 -c 'import time; print(time.monotonic())')
REX_AGENTS_CONFIG="$T/no-env.lua" "$RA" template-open slow >"$T/slow.txt"
python3 - "$STAMP" <<'PY'
import sys, time
elapsed = time.monotonic() - float(sys.argv[1])
assert 7 < elapsed < 10, elapsed
print(f'ok - unmatched agent returned in {elapsed:.3f}s; watcher retry warning follows')
PY
grep -q 'agent PID publication unconfirmed within 10s; watcher will retry' "$T/slow.txt" || fail "missing publication timeout warning"
SB=$(bid_of Slow agent)
jq -e --arg b "$SB" '.blocks[$b] == null' "$N" >/dev/null || fail "unconfirmed launch published a PID"

# --linger is the native action's floating CLI: its warning must be a readable output line.
jq '.name = "Slow Linger"' "$T/templates/slow.json" >"$T/templates/slow-linger.json"
REX_AGENTS_CONFIG="$T/no-env.lua" "$RA" template-open slow-linger --linger >"$T/slow-linger.txt"
grep -q '^agent: warning: agent PID publication unconfirmed' "$T/slow-linger.txt" || fail "floating CLI hid publication warning"

# Publication must not wait for conversation metadata: an MCP client can start before it exists.
jq '.name = "No Metadata" | .windows[0].layout.block.cmd = "FAKE_SESSION_DELAY=12 claude"' \
  "$T/templates/immediate.json" >"$T/templates/no-metadata.json"
STAMP=$(python3 -c 'import time; print(time.monotonic())')
"$RA" template-open no-metadata >/dev/null
assert_published "No Metadata" agent

# Concurrent launches and watcher-style saves must not overwrite each other's new rows.
for suffix in A B; do
  jq --arg name "Concurrent $suffix" '.name = $name' "$T/templates/immediate.json" >"$T/templates/concurrent-$suffix.json"
done
STAMP=$(python3 -c 'import time; print(time.monotonic())')
"$RA" template-open concurrent-A >"$T/concurrent-A.txt" &
LAUNCH_A=$!
"$RA" template-open concurrent-B >"$T/concurrent-B.txt" &
LAUNCH_B=$!
for _ in 1 2 3 4; do "$RA" save >/dev/null; sleep 0.2; done
wait "$LAUNCH_A"
wait "$LAUNCH_B"
assert_published "Concurrent A" agent
assert_published "Concurrent B" agent
[ ! -d "$T/agents/names.lock" ] || fail "publication leaked its lock"

# An agent typed by hand (not launched by rex-agents) is published by the watcher's
# process event within seconds, long before its next save (soon=3600 here).
HAND=$(rx new Hand --json | jq -r .session_id)
HB=$(rx block ls -s "$HAND" --json | jq -r '.blocks[0].block_id')
i=0; until rx block call -s "$HAND" -b "$HB" process | jq -e '.foreground.name' >/dev/null 2>&1; do
  i=$((i + 1)); [ $i -lt 50 ] || fail "hand-start shell did not start"; sleep 0.2
done
REX_AGENTS_CONFIG="$T/no-env.lua" "$REX" --autostart=false -S "$URL" 'do' "$ROOT/rex-agents/watch.lua" --all interval=3600 soon=3600 >"$T/hand-watch.log" 2>&1 &
HW=$!
i=0; until grep -q "saved .* (start)" "$T/hand-watch.log"; do
  i=$((i + 1)); [ $i -lt 100 ] || { cat "$T/hand-watch.log"; fail "hand-start watcher did not start"; }; sleep 0.2
done
STAMP=$(python3 -c 'import time; print(time.monotonic())')
rx send -s "$HAND" -b "$HB" "cd '$T/w/plain' && '$T/bin/claude'"$'\r'
i=0; until jq -e --arg b "$HB" '.blocks[$b].pids | length > 0' "$N" >/dev/null 2>&1; do
  i=$((i + 1)); [ $i -lt 50 ] || { cat "$T/hand-watch.log"; kill -TERM "$HW"; fail "hand-started agent not published within 10s"; }; sleep 0.2
done
python3 - "$STAMP" <<'PY'
import sys, time
elapsed = time.monotonic() - float(sys.argv[1])
assert elapsed < 6, elapsed
print(f'ok - hand-started agent published by the watcher in {elapsed:.3f}s')
PY
HPID=$(rx block call -s "$HAND" -b "$HB" process | jq -r .foreground.pid)
jq -e --arg b "$HB" --argjson p "$HPID" '.blocks[$b].pids | index($p)' "$N" >/dev/null || fail "hand-started agent published with the wrong PID"
grep -q "published $HB (agent started)" "$T/hand-watch.log" || fail "watcher did not log the hand-start publication"

# A failed hand-start publication is not retried for the same agent process: Claude Code's tools
# switch the pane's foreground away and back, and each retry blocked the watcher. Hold the names
# lock so the first try fails, then suspend and resume the agent: same PID, a new process event.
RETRY=$(rx new Retry --json | jq -r .session_id)
RB=$(rx block ls -s "$RETRY" --json | jq -r '.blocks[0].block_id')
i=0; until rx block call -s "$RETRY" -b "$RB" process | jq -e '.foreground.name' >/dev/null 2>&1; do
  i=$((i + 1)); [ $i -lt 50 ] || fail "retry shell did not start"; sleep 0.2
done
mkdir "$T/agents/names.lock"
rx send -s "$RETRY" -b "$RB" "cd '$T/w/plain' && '$T/bin/claude'"$'\r'
i=0; until grep -q "publish $RB skipped: agent PID publication unconfirmed within 3s" "$T/hand-watch.log"; do
  i=$((i + 1)); [ $i -lt 50 ] || { cat "$T/hand-watch.log"; rmdir "$T/agents/names.lock"; kill -TERM "$HW"; fail "held lock did not fail the hand-start publication"; }; sleep 0.2
done
rmdir "$T/agents/names.lock"
RPID=$(rx block call -s "$RETRY" -b "$RB" process | jq -r .foreground.pid)
rx send -s "$RETRY" -b "$RB" $'\x1a'
i=0; until [ "$(rx block call -s "$RETRY" -b "$RB" process | jq -r .foreground.name)" = zsh ]; do
  i=$((i + 1)); [ $i -lt 50 ] || { kill -TERM "$HW"; fail "agent did not suspend"; }; sleep 0.2
done
sleep 2 # Rex sends no process events for a foreground that switches away and back within ~1 s
rx send -s "$RETRY" -b "$RB" $'fg\r'
i=0; until [ "$(rx block call -s "$RETRY" -b "$RB" process | jq -r .foreground.pid)" = "$RPID" ]; do
  i=$((i + 1)); [ $i -lt 50 ] || { kill -TERM "$HW"; fail "agent did not resume"; }; sleep 0.2
done
sleep 4
[ "$(grep -c "$RB" "$T/hand-watch.log")" = 1 ] || { cat "$T/hand-watch.log"; kill -TERM "$HW"; fail "failed hand-start publication was retried for the same agent"; }
ok "failed hand-start publication is not retried for the same agent process"
kill -TERM "$HW"; wait "$HW" 2>/dev/null || true

# Freeze a scan after it captured its view, then publish a previously unseen agent.
# The hook is confined to this test process; production has no test-delay environment switch.
cat >"$T/slow-save.lua" <<EOF
package.path = "$ROOT/?.lua;" .. package.path
local A = require("rex-agents.core")
local snapshot = A.snapshot
local scans = 0
A.snapshot = function()
  local views = snapshot()
  scans = scans + 1
  if scans > 1 then return views end
  local f = assert(io.open("$T/scan-ready", "w")); f:close()
  rex.sleep(12)
  return views
end
assert(A.save().panes)
assert(scans == 2, "stale full scan must retry once")
EOF
rx 'do' "$T/slow-save.lua" >"$T/slow-save.txt" &
SCAN_PID=$!
for _ in $(seq 1 150); do [ ! -e "$T/scan-ready" ] || break; sleep 0.2; done
[ -e "$T/scan-ready" ] || fail "slow scan did not reach barrier"
[ ! -d "$T/agents/names.lock" ] || fail "slow scan holds the publication lock"
jq '.name = "During Scan" | .windows[0].layout.block.cmd = "claude"' "$T/templates/immediate.json" >"$T/templates/during-scan.json"
STAMP=$(python3 -c 'import time; print(time.monotonic())')
"$RA" template-open during-scan >"$T/during-scan.txt"
assert_published "During Scan" agent
DB=$(bid_of "During Scan" agent)
DP=$(jq -r --arg b "$DB" '.blocks[$b].pids[0]' "$N")
# A second full save must invalidate the older scan.
"$RA" save >/dev/null
wait "$SCAN_PID"
jq -e --arg b "$DB" --argjson pid "$DP" '.blocks[$b].pids | index($pid) != null' "$N" >/dev/null || fail "slow scan lost publication"
jq -e --arg b "$DB" '.panes[$b].revive[0] == "claude"' "$P" >/dev/null || fail "slow scan lost published pane"
ok "slow scan does not block publication; names and pane survive overlapping full saves"

# Real shell quoting and repeated save/revive cycles, with fake agents only.
cat >"$T/prompt.lua" <<'EOF'
return { hub = true, resume_prompt = "Check the team's inbox; $(echo unsafe)" }
EOF
RP="Check the team's inbox; \$(echo unsafe)"
jq '.name = "Resume Prompt" | .windows[0].layout.block = {
  label:"agent",cmd:"claude --model sonnet",resume:"claude --model sonnet --resume 11111111-2222-3333-4444-555555555555",hub_name:"prompt-worker"}' \
  "$T/templates/immediate.json" >"$T/templates/resume-prompt.json"
REX_AGENTS_CONFIG="$T/prompt.lua" "$RA" template-open resume-prompt >/dev/null
wait_for "Resume Prompt" agent '^session '
wait_for "Resume Prompt" agent '^hub=-$'
PB=$(bid_of "Resume Prompt" agent)
if pane "Resume Prompt" agent | grep -q 'HUB_NAME='; then fail "default hub_env typed an env prefix"; fi
jq -e --arg b "$PB" '.blocks[$b].hub_name == "prompt-worker"' "$N" >/dev/null || fail "no-prefix template lost requested name"
REX_AGENTS_CONFIG="$T/prompt.lua" "$RA" status --json | jq -e --arg b "$PB" \
  '.hub_env == false and ([.panes[] | select(.block_id == $b)][0].state == "ok")' >/dev/null || fail "no-prefix status is not published ok"
PSID=$(jq -r --arg b "$PB" '.blocks[$b].session_id' "$N")
cat >"$T/prompt-argv.lua" <<EOF
package.path = "$ROOT/?.lua;" .. package.path
local A = require("rex-agents.core")
local p = assert(A.block_call("$PSID", "process", { block_id = "$PB" }))
local argv = assert(A.argv(p.foreground.pid))
local text = "Check the team's inbox; \$(echo unsafe)"
assert(argv[#argv] == text and argv[#argv - 1] == "--", A.encode(argv))
local count = 0
for _, word in ipairs(argv) do if word == text then count = count + 1 end end
assert(count == 1, "resume prompt accumulated")
EOF
for _ in 1 2; do
  pane "Resume Prompt" agent | grep -Fq "[$RP]" || fail "resume prompt was not one literal argument"
  rx 'do' "$T/prompt-argv.lua" >/dev/null
  REX_AGENTS_CONFIG="$T/prompt.lua" "$RA" save >/dev/null
  jq -e --arg b "$PB" '.panes[$b].revive == ["claude","--model","sonnet","--resume","11111111-2222-3333-4444-555555555555"]' \
    "$P" >/dev/null || fail "saved argv retained resume prompt"
  REX_AGENTS_CONFIG="$T/prompt.lua" "$RA" template-save "$(jq -r --arg b "$PB" '.blocks[$b].session_id' "$N")" prompt-roundtrip >/dev/null
  if grep -Fq 'Check the team' "$T/templates/prompt-roundtrip.json"; then fail "template retained resume prompt"; fi
  PP=$(rx block call -s "Resume Prompt" -b "$PB" process | jq -r .foreground.pid)
  REX_AGENTS_CONFIG="$T/prompt.lua" "$RA" revive --only "$PB" >"$T/prompt-busy.txt"
  [ "$(rx block call -s "Resume Prompt" -b "$PB" process | jq -r .foreground.pid)" = "$PP" ] || fail "revive changed running pane"
  rx send-key -s "Resume Prompt" -b "$PB" ctrl+c
  sleep 0.3
  REX_AGENTS_CONFIG="$T/prompt.lua" "$RA" revive --dry-run >"$T/prompt-plan.txt"
  grep -Fq 'Check the team' "$T/prompt-plan.txt" || fail "dry run omitted resume prompt"
  if grep -q 'HUB_NAME=' "$T/prompt-plan.txt"; then fail "no-prefix revive plan leaked HUB_NAME"; fi
  STAMP=$(python3 -c 'import time; print(time.monotonic())')
  REX_AGENTS_CONFIG="$T/prompt.lua" "$RA" revive --only "$PB" >/dev/null
  assert_published "Resume Prompt" agent
  wait_for "Resume Prompt" agent '^session '
done
rx 'do' "$T/prompt-argv.lua" >/dev/null
REX_AGENTS_CONFIG="$T/prompt.lua" "$RA" status | grep -q '^resume_prompt ' || fail "status omitted resume prompt"
REX_AGENTS_CONFIG="$T/prompt.lua" "$RA" verify >"$T/prompt-verify.txt"
grep -q '^resume_prompt ' "$T/prompt-verify.txt" || fail "verify omitted resume prompt"
grep -q '^hub_env: false$' "$T/prompt-verify.txt" || fail "verify omitted hub_env setting"
PW=$(rx window ls -s "$PSID" --json | jq -r '.windows[0].window_id')
REX_AGENTS_CONFIG="$T/no-env.lua" "$RA" tab-to-session "$PSID" "$PW" NoEnvMoved >/dev/null
if pane NoEnvMoved agent | grep -q 'HUB_NAME='; then fail "no-prefix staged command leaked HUB_NAME"; fi
STAMP=$(python3 -c 'import time; print(time.monotonic())')
REX_AGENTS_CONFIG="$T/no-env.lua" "$RA" start-pending NoEnvMoved >"$T/no-env-pending.txt"
assert_published NoEnvMoved agent
wait_for NoEnvMoved agent '^hub=-$'
for mode in fresh off; do
  jq --arg name "Prompt $mode" '.name = $name' "$T/templates/resume-prompt.json" >"$T/templates/prompt-$mode.json"
  if [ "$mode" = fresh ]; then
    REX_AGENTS_CONFIG="$T/prompt.lua" "$RA" template-open "prompt-$mode" --fresh >/dev/null
  else
    "$RA" template-open "prompt-$mode" >/dev/null
  fi
  wait_for "Prompt $mode" agent '^session '
  if pane "Prompt $mode" agent | grep -Fq 'Check the team'; then fail "$mode received resume prompt"; fi
  if [ "$mode" = fresh ]; then
    wait_for "Prompt $mode" agent '^hub=-$'
    FB=$(bid_of "Prompt $mode" agent)
    jq -e --arg b "$FB" '.blocks[$b].hub_name == "prompt-fresh-prompt-worker"' "$N" >/dev/null || fail "no-prefix template lost collision-resolved name"
  fi
done
ok "no-prefix resume/template/pending launches: names and collisions preserved, prompt stays literal and never accumulates"

# Default config must ignore even previously saved hub names and template metadata.
echo 'return {}' >"$T/plain.lua"
REX_AGENTS_CONFIG="$T/plain.lua" "$RA" status >"$T/plain-status.txt"
if grep -Eq 'HUB NAME|HUB_NAME|restart pending|runs as' "$T/plain-status.txt"; then fail "hub leaked into default status"; fi
REX_AGENTS_CONFIG="$T/plain.lua" "$RA" status --json | jq -e '[.panes[] | has("hub_name") or has("env_hub")] | all(. == false)' >/dev/null || fail "hub leaked into default JSON"
REX_AGENTS_CONFIG="$T/plain.lua" "$RA" verify >"$T/plain-verify.txt" 2>&1 || true
if grep -qi 'hub name' "$T/plain-verify.txt"; then fail "hub validation without opt-in"; fi
REX_AGENTS_CONFIG="$T/plain.lua" "$RA" revive --dry-run >"$T/plain-plan.txt"
if grep -q HUB_NAME "$T/plain-plan.txt"; then fail "hub prefix in default revive"; fi
jq -n --arg cwd "$T/w/plain" '{name:"Plain",windows:[{layout:{block:{label:"agent",cwd:$cwd,cmd:"claude",hub_name:"ignored-name"}}}]}' >"$T/templates/plain.json"
REX_AGENTS_CONFIG="$T/plain.lua" "$RA" template-open plain >/dev/null
wait_for Plain agent '^hub=-$'
REX_AGENTS_CONFIG="$T/plain.lua" "$RA" save >/dev/null
[ ! -e "$N" ] || fail "opting out must remove names.json"
jq -e '[.panes[] | has("hub_name")] | all(. == false)' "$P" >/dev/null || fail "hub names saved without opt-in"
PLAIN=$(rx ls --json | jq -r '.sessions[] | select(.label == "Plain") | .session_id')
cp "$T/templates/plain.json" "$T/before-replace.json"
if REX_AGENTS_CONFIG="$T/plain.lua" "$RA" template-save "$PLAIN" plain >"$T/replace.txt" 2>&1; then fail "slug collision overwritten"; fi
grep -q -- '--replace' "$T/replace.txt" || fail "slug collision should explain how to replace"
cmp "$T/before-replace.json" "$T/templates/plain.json" || fail "conflict changed saved template"
REX_AGENTS_CONFIG="$T/plain.lua" "$RA" template-save "$PLAIN" plain --replace >/dev/null
cmp "$T/before-replace.json" "$T/templates/plain.json.bak" || fail "missing original template backup"
if grep -q hub_name "$T/templates/plain.json"; then fail "hub metadata saved without opt-in"; fi
ok "hub opt-out: commands, status, verify, revive, templates and names.json"

# The same watcher process must observe edits, survive bad text, and recover after repair.
mkdir "$T/reload-state"
echo 'return {notify=false, labelled={plain={cwd_suffix="/not-matching",cmd={"never-started"}}}}' >"$T/reload.lua"
REX_AGENTS_STATE="$T/reload-state" REX_AGENTS_CONFIG="$T/reload.lua" \
  "$REX" --autostart=false -S "$URL" 'do' "$ROOT/rex-agents/watch.lua" --all interval=1 soon=1 >"$T/reload-watch.log" 2>&1 &
WATCH_PID=$!
RPANES="$T/reload-state/panes.json"
i=0; until [ -f "$RPANES" ]; do
  i=$((i + 1)); [ "$i" -lt 100 ] || { cat "$T/reload-watch.log"; fail "reload watcher did not start"; }; sleep 0.2
done
jq -e '[.panes[] | select(.label == "plain" and .kind == "labelled")] | length == 0' "$RPANES" >/dev/null || fail "initial reload classification"
sed 's@/not-matching@/plain@' "$T/reload.lua" >"$T/reload-next.lua"
mv "$T/reload-next.lua" "$T/reload.lua"
i=0; until jq -e '[.panes[] | select(.label == "plain" and .kind == "labelled")] | length > 0' "$RPANES" >/dev/null; do
  i=$((i + 1)); [ "$i" -lt 100 ] || { cat "$T/reload-watch.log"; fail "watcher retained old cwd_suffix"; }; sleep 0.2
done
echo 'return {resume_prompt=23}' >"$T/reload.lua"
i=0; until grep -q 'keeping last good config' "$T/reload-watch.log"; do
  i=$((i + 1)); [ "$i" -lt 100 ] || fail "bad config warning missing"; sleep 0.2
done
SAVED=$(jq '.saved_at' "$RPANES")
i=0; until [ "$(jq '.saved_at' "$RPANES")" -gt "$SAVED" ]; do
  i=$((i + 1)); [ "$i" -lt 100 ] || fail "bad config stopped watcher saves"; sleep 0.2
done
jq -e '[.panes[] | select(.label == "plain" and .kind == "labelled")] | length > 0' "$RPANES" >/dev/null || fail "bad reload lost good config"
[ "$(grep -c 'keeping last good config' "$T/reload-watch.log")" -eq 1 ] || fail "bad config warning repeated"
if REX_AGENTS_CONFIG="$T/reload.lua" "$RA" status >"$T/bad-cli.txt" 2>&1; then fail "one-shot CLI accepted bad config"; fi
echo 'return {notify=false}' >"$T/reload.lua"
i=0; until jq -e '[.panes[] | select(.label == "plain" and .kind == "labelled")] | length == 0' "$RPANES" >/dev/null; do
  i=$((i + 1)); [ "$i" -lt 100 ] || fail "watcher failed to recover after config repair"; sleep 0.2
done
kill -0 "$WATCH_PID" || fail "watcher restarted or exited"
stop_watch
ok "watcher reload: same PID, changed classification, bad config retained/warned once, repair applied; CLI stays strict"

# ---- Antigravity CLI (agy): the conversation from its open brain/<id> folder, revived with
# --conversation ID and the same flags; print mode is not a conversation
AP="$T/agents/panes.json"
cat >"$T/agy.lua" <<EOF
local function b(label, cmd) return { block = { flavor = "com.superlogical.terminal.shell", label = label,
  options = { cwd = "$T/w/plain", initial_input = cmd .. "\r" } } } end
assert(rex.call("session.create", { label = "Agy", initial_windows = {
  { window_label = "G", layout = { split = { direction = "horizontal", ratio = 0.5,
    before = b("gy", "agy --model gm -i 'first prompt'"), after = b("gyp", "agy -p 'one shot'") } } } } }))
EOF
rx 'do' "$T/agy.lua" >/dev/null
wait_for Agy gy "^conversation "
wait_for Agy gyp "^FAKE agy"
GY_ID=$(pane Agy gy | sed -n 's/^conversation //p' | head -1)
"$RA" save >/dev/null
gy() { jq -c --arg f "$1" '[.panes[] | select(.session == "Agy" and .label == "gy")][0] | .[$f]' "$AP"; }
[ "$(gy kind)" = '"agy"' ] || { jq '.panes' "$AP"; fail "agy: recorded"; }
[ "$(gy fresh)" = '["agy","--model","gm"]' ] || fail "agy: flags kept, first prompt dropped: $(gy fresh)"
[ "$(gy revive)" = "[\"agy\",\"--model\",\"gm\",\"--conversation\",\"$GY_ID\"]" ] || fail "agy: revive continues the open conversation: $(gy revive)"
[ "$(gy hub_name)" = '"gy"' ] || fail "agy: hub name from the pane label: $(gy hub_name)"
jq -e '[.panes[] | select(.session == "Agy" and .label == "gyp")] | length == 0' "$AP" >/dev/null || fail "agy: print mode is not saved"
# a subagent's open folder is saved as the main conversation it belongs to
GY_MAIN=44444444-4444-4444-8444-444444444444
/usr/bin/sqlite3 "$T/agy/conversation_summaries.db" "CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, parent_conversation_id text NOT NULL DEFAULT '');
  INSERT INTO conversation_summaries VALUES ('$GY_MAIN', ''), ('$GY_ID', '$GY_MAIN')"
"$RA" save >/dev/null
[ "$(gy revive)" = "[\"agy\",\"--model\",\"gm\",\"--conversation\",\"$GY_MAIN\"]" ] || fail "agy: a subagent's folder is saved as its main conversation: $(gy revive)"
rm "$T/agy/conversation_summaries.db"
"$RA" save >/dev/null
rx send-key -s Agy -b "$(bid_of Agy gy)" ctrl+c
i=0; until [ "$("$RA" status --json | jq -r '[.panes[] | select(.session == "Agy" and .label == "gy")][0].state')" = "not running" ]; do
  i=$((i + 1)); [ $i -lt 100 ] || { "$RA" status; fail "agy: pane did not return to the shell"; }; sleep 0.2
done
"$RA" revive --only "$(bid_of Agy gy)" >"$T/agy-revive.txt"
[ "$(grep -c '^started:' "$T/agy-revive.txt")" = 1 ] || { cat "$T/agy-revive.txt"; fail "agy: Revive starts it"; }
wait_for Agy gy "argv: \[--model\] \[gm\] \[--conversation\] \[$GY_ID\]"
wait_for Agy gy "^hub=gy$"
ok "agy: flags and open conversation saved, print mode skipped, Revive continues it with its hub name"

# ---- A live agent tab and a spare tab to keep its session open during Move Tab and Undo.
cat >"$T/mover.lua" <<EOF
assert(rex.call("session.create", { label = rex.args.label, initial_windows = {
  { window_label = "keep", layout = { block = { flavor = "com.superlogical.terminal.shell", label = "stay",
      options = { cwd = "$T/w/plain" } } } },
  { window_label = "go", layout = { block = { flavor = "com.superlogical.terminal.shell", label = "mv",
      options = { cwd = "$T/w/plain", initial_input = "claude\r" } } } } } }))
EOF
live_tab() {
  rx 'do' "$T/mover.lua" label="$1" >/dev/null
  wait_for "$1" mv "^session "
  MSID=$(rx ls --json | jq -er --arg l "$1" '.sessions[] | select(.label == $l) | .session_id')
  MWIN=$(rx window ls -s "$MSID" --json | jq -er '.windows[1].window_id')
  MBID=$(bid_of "$MSID" mv)
  MPID=$(rx block call -s "$MSID" -b "$MBID" process | jq -e '.foreground | select(.name == "claude") | .pid')
}

# Exercise the refusal before any upgrade; run the native cases on the final server below.
if ! rx api ls 2>/dev/null | grep -q 'session\.transfer_window'; then
  live_tab Mover
  ! "$RA" move-tab "$MSID" "$MWIN" Dest >"$T/move.txt" 2>&1 || fail "move-tab on a server without transfer_window"
  grep -q "could not move the tab" "$T/move.txt" || { cat "$T/move.txt"; fail "move-tab explains the refusal"; }
  [ -z "$(rx ls --json | jq -r '.sessions[] | select(.label == "Dest") | .session_id')" ] || fail "move-tab removes the session it made"
  ok "move-tab: refused on a server without session.transfer_window, no empty session left"
fi

# ---- Reopen Closed Agents
cat >"$T/closer.lua" <<EOF
assert(rex.call("session.create", { label = "Closer", initial_windows = {
  { window_label = "C", layout = { split = { direction = "horizontal", ratio = 0.5,
    before = { block = { flavor = "com.superlogical.terminal.shell", label = "rc",
      options = { cwd = "$T/w/plain", initial_input = "claude --model opus\r" } } },
    after = { block = { flavor = "com.superlogical.terminal.shell", label = "rg",
      options = { cwd = "$T/w/plain", initial_input = "agy\r" } } } } } } } }))
EOF
rx 'do' "$T/closer.lua" >/dev/null
wait_for Closer rc "^session "
wait_for Closer rg "^conversation "
RC_ID=$(pane Closer rc | sed -n 's/^session //p' | head -1)
RG_ID=$(pane Closer rg | sed -n 's/^conversation //p' | head -1)
"$RA" save >/dev/null
CSID=$(rx ls --json | jq -r '.sessions[] | select(.label == "Closer") | .session_id')
printf 'if rex.session.attach then rex.session.attach{ session_id = "%s" } end\nassert(rex.call("session.destroy", { session_id = "%s" }))\n' "$CSID" "$CSID" >"$T/close.lua"
rx 'do' "$T/close.lua" >/dev/null
"$RA" save >/dev/null
KEY=$("$RA" closed --json | jq -r '.[] | select(.session == "Closer" and .window == "C") | .key')
[ -n "$KEY" ] || { "$RA" closed; fail "closed lists the closed tab"; }
[ "$("$RA" closed --json | jq --arg k "$KEY" '[.[] | select(.key == $k)][0].panes | length')" = 2 ] || fail "closed lists both agents"
"$RA" reopen "$KEY" >"$T/reopen.txt" || { cat "$T/reopen.txt"; fail "reopen"; }
grep -q "reopened 2 agents in Closer (new session)" "$T/reopen.txt" || { cat "$T/reopen.txt"; fail "reopen output"; }
wait_for Closer rc "argv: \[--model\] \[opus\] \[--resume\] \[$RC_ID\]"
wait_for Closer rg "argv: \[--conversation\] \[$RG_ID\]"
[ -z "$("$RA" closed --json | jq -r --arg k "$KEY" '.[] | select(.key == $k) | .key')" ] || fail "reopened agents leave the closed list"
ok "closed + reopen: a closed tab's Claude and agy conversations come back in a new tab"

# ---- Go to PR session: records written like Claude Code's, a fake gh for the creation time
cat >"$T/bin/gh" <<'EOF'
#!/bin/sh
[ "$3" != 99 ] || { echo "offline" >&2; exit 1; }
echo '{"createdAt":"2026-01-31T10:20:30Z"}'
EOF
chmod +x "$T/bin/gh"
mkdir -p "$T/projects/p"
pr_record() { # pr_record SESSION_ID NUMBER REPO TIME
  [ -f "$T/projects/p/$1.jsonl" ] || printf '{"type":"user","cwd":"%s","sessionId":"%s"}\n' "$T/w/dir with space" "$1" >"$T/projects/p/$1.jsonl"
  printf '{"type":"pr-link","sessionId":"%s","prNumber":%s,"prUrl":"x","prRepository":"%s","timestamp":"2026-01-31T%sZ"}\n' \
    "$1" "$2" "$3" "$4" >>"$T/projects/p/$1.jsonl"
}
live_tab Prs
PR_LIVE=$(pane Prs mv | sed -n 's/^session //p' | head -1)
PR_CLOSED=11111111-2222-4333-8444-555555555555
pr_record "$PR_LIVE" 7 o/r 10:20:32.100
pr_record "$PR_CLOSED" 7 o/r 11:00:00.000    # only looked at it
pr_record "$PR_CLOSED" 8 o/r 10:20:31.000
pr_record "$PR_LIVE" 9 o/r 12:00:00.000      # nobody close to the creation
pr_record "$PR_LIVE" 10 o/r 10:20:31.000
pr_record "$PR_CLOSED" 10 o/two 10:20:31.000 # same number, other repository
pr_record "$PR_LIVE" 99 o/r 10:20:31.000     # gh fails
printf '{"type":"custom-title","customTitle":"my work","sessionId":"%s"}\n' "$PR_CLOSED" >>"$T/projects/p/$PR_CLOSED.jsonl"
active_window() { rx api call -s "$MSID" session.view | jq -r .active_window_id; }
other_tab() { rx focus -s "$MSID" "$(rx window ls -s "$MSID" --json | jq -r '.windows[0].window_id')" >/dev/null; }
refused() { # refused REGEX ARGS...: the command fails, says REGEX and leaves the tab alone
  re=$1; shift; before=$(active_window)
  ! "$RA" pr "$@" >"$T/pr.txt" 2>&1 || { cat "$T/pr.txt"; fail "pr $*: should not go anywhere"; }
  grep -Eq "$re" "$T/pr.txt" || { cat "$T/pr.txt"; fail "pr $*: says why"; }
  [ "$(active_window)" = "$before" ] || fail "pr $*: tab changed"
}
for ref in 7 '#7' 'https://github.com/o/r/pull/7/files?x=1#discussion_r2'; do
  other_tab
  [ "$(active_window)" != "$MWIN" ] || fail "pr: test starts on the other tab"
  "$RA" pr "$ref" >"$T/pr.txt" 2>&1 || { cat "$T/pr.txt"; fail "pr $ref"; }
  [ "$(active_window)" = "$MWIN" ] || { cat "$T/pr.txt"; fail "pr $ref selects the session's tab"; }
  grep -q "No Rex app is connected" "$T/pr.txt" || { cat "$T/pr.txt"; fail "pr says when no app was switched"; }
done
other_tab
refused "Not sure which session.*no session mentions" 9
grep -q "$PR_LIVE" "$T/pr.txt" || fail "pr 9 lists the session that mentions it"
grep -q "Not in the list[?] Ask the test finder[.]" "$T/pr.txt" || fail "pr 9 shows the hint"
refused "Not sure which session.*offline" 99
refused "github.com/o/two/pull/10 " 10
refused "No Claude session on this Mac mentions PR #12[.] Ask the test finder[.]" 12
refused "Not a PR number" nonsense
refused "does not mention this PR" 7 --session nope
"$RA" pr 9 --session "$PR_LIVE" >/dev/null && [ "$(active_window)" = "$MWIN" ] || fail "pr --session goes to the chosen one"
other_tab
if rx api describe client.action >/dev/null 2>&1; then
  rx api call client.action "{\"action\":\"go_to_pr_session\",\"session_id\":\"$MSID\",\"args\":{\"pr\":\"7\"}}" >"$T/pr.txt" 2>&1 || { cat "$T/pr.txt"; fail "go_to_pr_session"; }
  [ "$(active_window)" = "$MWIN" ] || { cat "$T/pr.txt"; fail "go_to_pr_session selects the tab"; }
  jq -e --arg s "$MSID" --arg w "$MWIN" '[.. | objects | select(.session_id? == $s and .window_id? == $w)] | length > 0' "$T/pr.txt" >/dev/null \
    || { cat "$T/pr.txt"; fail "go_to_pr_session asks the calling app to switch"; }
fi
tabs() { rx window ls -s "$MSID" --json | jq '.windows | length'; }
n=$(tabs)
"$RA" pr 8 >"$T/pr.txt" || { cat "$T/pr.txt"; fail "pr on a closed session"; }
grep -q "session is not running" "$T/pr.txt" || { cat "$T/pr.txt"; fail "closed: says so"; }
grep -q "my work .*(not running; .*dir with space; last used 20" "$T/pr.txt" || { cat "$T/pr.txt"; fail "closed: name, folder, last use"; }
[ "$(tabs)" = "$n" ] || fail "a closed session is not opened without --reopen"
"$RA" pr 8 --reopen --in "$MSID" >"$T/pr.txt" || { cat "$T/pr.txt"; fail "pr --reopen"; }
[ "$(tabs)" = $((n + 1)) ] || fail "pr --reopen opens one tab"
PWIN=$(rx window ls -s "$MSID" --json | jq -r '.windows[-1] | .window_id')
i=0; until pgrep -f "^claude --resume $PR_CLOSED" >/dev/null; do i=$((i + 1)); [ $i -lt 50 ] || { cat "$T/pr.txt"; fail "pr --reopen resumes the conversation"; }; sleep 0.2; done
other_tab
"$RA" pr 8 --reopen --in "$MSID" >"$T/pr.txt" || { cat "$T/pr.txt"; fail "pr after reopening"; }
[ "$(tabs)" = $((n + 1)) ] && [ "$(active_window)" = "$PWIN" ] || { cat "$T/pr.txt"; fail "a running session is shown, not opened twice"; }
printf '{"type":"user","cwd":"%s","sessionId":"gone"}\n' "$T/w/no-such-folder" >"$T/projects/p/gone.jsonl"
pr_record gone 11 o/r 10:20:31.000
refused "folder no longer exists" 11 --reopen
ok "pr: number and link go to the maker's tab; unsure, unknown and ambiguous PRs change nothing; closed sessions reopen only when asked, once"

# In a terminal it asks (real fzf), and says where each session is.
ASK=$(rx new PrAsk --json | jq -r .session_id)
ask() { # ask LABEL ARGS...: run pr in a terminal of another session
  l=$1; shift
  PICKER=$(rx run -s "$ASK" --label "$l" --keep-open --json -- "$RA" pr "$@" | jq -r '.block_ids[0]')
  wait_for "$ASK" "$l" 'pr>'
}
closed_pid() { pgrep -f "^claude --resume $PR_CLOSED"; }
quit_closed() {
  "$RA" save >/dev/null
  kill -TERM "$(closed_pid)"
  i=0; while closed_pid >/dev/null; do i=$((i + 1)); [ $i -lt 50 ] || fail "fake claude did not stop"; sleep 0.1; done
}
back() { # back REASON: the conversation runs again
  i=0; until closed_pid >/dev/null; do i=$((i + 1)); [ $i -lt 50 ] || fail "$1"; sleep 0.2; done
}
other_tab
ask list 9
wait_for "$ASK" list 'open in Prs › go'
wait_for "$ASK" list 'not in the list[?] Ask the test finder'
rx send-key -s "$ASK" -b "$PICKER" enter
i=0; until [ "$(active_window)" = "$MWIN" ]; do i=$((i + 1)); [ $i -lt 50 ] || { pane "$ASK" list; fail "choosing a running session goes to it"; }; sleep 0.1; done
quit_closed
PBID=$(rx window ls -s "$MSID" --json >/dev/null; rx api call -s "$MSID" session.view | jq -r --arg w "$PWIN" '[.windows[] | select(.window_id == $w) | .. | objects | .block_id? // empty][0]')
"$RA" pr 8 >"$T/pr.txt"
grep -q "its pane in Prs › .* is empty" "$T/pr.txt" || { cat "$T/pr.txt"; fail "pr says where the old pane is"; }
grep -q -- "--old-pane" "$T/pr.txt" || { cat "$T/pr.txt"; fail "pr says the old pane is free"; }
ask esc 8
rx send-key -s "$ASK" -b "$PICKER" esc
sleep 1
! closed_pid >/dev/null || fail "esc resumed the conversation"
ask old 8
wait_for "$ASK" old 'Resume in its old pane'
rx send-key -s "$ASK" -b "$PICKER" enter
back "old pane: conversation resumed"
[ "$(tabs)" = $((n + 1)) ] || fail "old pane: no new tab"
rx capture -s "$MSID" -b "$PBID" --trim --unwrap | grep -c "argv: .*$PR_CLOSED" | grep -qx 2 || fail "old pane: resumed in the same pane"
quit_closed
rx send -s "$MSID" -b "$PBID" 'sleep 600'
rx send-key -s "$MSID" -b "$PBID" enter
i=0; until rx block call -s "$MSID" -b "$PBID" process | jq -e '.foreground.name == "sleep"' >/dev/null; do i=$((i + 1)); [ $i -lt 50 ] || fail "sleep did not start"; sleep 0.1; done
refused "pane is used by something else" 8 --old-pane
ask busy 8
wait_for "$ASK" busy 'Resume in a new tab'
! pane "$ASK" busy | grep -q 'old pane' || fail "a busy pane is not offered"
rx send-key -s "$ASK" -b "$PICKER" enter
back "busy pane: resumed in a new tab"
[ "$(tabs)" = $((n + 2)) ] || fail "busy pane: opens a new tab"
rx block call -s "$MSID" -b "$PBID" process | jq -e '.foreground.name == "sleep"' >/dev/null || fail "busy pane: left alone"
ok "pr asks in a terminal: running, old pane free, old pane busy, cancel"

# Resumed elsewhere while the question is open, and still starting (no session record yet).
quit_closed
ask stale 8
n=$(tabs)
LATE=$(rx run -s "$ASK" --label late --keep-open --json -- env FAKE_SESSION_DELAY=60 claude --resume "$PR_CLOSED" | jq -r '.block_ids[0]')
back "late: started elsewhere"
rx send-key -s "$ASK" -b "$PICKER" enter
wait_for "$ASK" stale 'my work: PrAsk'
[ "$(tabs) $(closed_pid | wc -l | tr -d ' ')" = "$n 1" ] || fail "stale question started a second copy"
"$RA" pr 8 --reopen --in "$MSID" >"$T/pr.txt" || { cat "$T/pr.txt"; fail "pr --reopen on a starting session"; }
[ "$(tabs) $(closed_pid | wc -l | tr -d ' ')" = "$n 1" ] || { cat "$T/pr.txt"; fail "a starting session was started twice"; }
rx block close -s "$ASK" "$LATE"
ok "pr: no second copy when resumed during the question or still starting"


# ---- upgrade from a server without native resume (REX_UPGRADE_BIN=preview.25 or newer, with a
# legacy REX_BIN): the old server recorded nothing for Claude, so Revive brings it back on the new
# server. A native-to-native restart afterwards keeps it withheld. Separate state dir.
if [ -n "${REX_UPGRADE_BIN:-}" ]; then
  mkdir "$T/up-state"
  UP="$T/up-state/panes.json"
  ura() { REX_AGENTS_STATE="$T/up-state" "$RA" "$@"; }
  cl_field() { jq -r --arg f "$1" '[.panes[] | select(.label == "cl")][0] | getpath($f | split("."))' "$UP"; }
  cl_status() { ura status --json | jq -r --arg f "$1" '[.panes[] | select(.label == "cl")][0] | getpath($f | split(".")) | tostring'; }
  wait_idle() {
    i=0; until [ "$(cl_status state)" = "not running" ]; do
      i=$((i + 1)); [ $i -lt 100 ] || { ura status; fail "upgrade: cl did not come back as an idle shell"; }; sleep 0.2
    done
  }
  cat >"$T/upgrade.lua" <<EOF
assert(rex.call("session.create", { label = "Upgrade", initial_windows = {
  { window_label = "U", layout = { split = { direction = "horizontal", ratio = 0.5,
    before = { block = { flavor = "com.superlogical.terminal.shell", label = "cl",
      options = { cwd = "$T/w/plain", initial_input = "claude\r" } } },
    after = { block = { flavor = "com.superlogical.terminal.shell", label = "ag",
      options = { cwd = "$T/w/plain", initial_input = "agy --mode plan\r" } } } } } } } }))
EOF
  rx 'do' "$T/upgrade.lua" >/dev/null
  wait_for Upgrade cl "^session "
  wait_for Upgrade ag "^conversation "
  AG_ID=$(pane Upgrade ag | sed -n 's/^conversation //p' | head -1)
  # agy has no native resume record on any server: Revive brings it back after every restart
  revive_agy() {
    i=0; until [ "$(ura status --json | jq -r '[.panes[] | select(.label == "ag")][0].state')" = "not running" ]; do
      i=$((i + 1)); [ $i -lt 100 ] || { ura status; fail "upgrade: ag did not come back as an idle shell ($1)"; }; sleep 0.2
    done
    ura revive --only "$(bid_of Upgrade ag)" >"$T/up-agy.txt"
    [ "$(grep -c '^started:' "$T/up-agy.txt")" = 1 ] || { cat "$T/up-agy.txt"; fail "upgrade: Revive starts agy ($1)"; }
    wait_for Upgrade ag "argv: \[--mode\] \[plan\] \[--conversation\] \[$AG_ID\]"
  }
  ura save >/dev/null
  [ "$(cl_field native.alive_state)" = unsupported ] || { cat "$UP"; fail "upgrade: legacy server saved as unsupported"; }
  stop_server
  REX=$REX_UPGRADE_BIN
  ln -sf "$REX" "$T/bin/rex" # bin/rex-agents reaches the server through this client
  start_server
  echo "# upgraded to $("$REX" version | head -1)"
  wait_idle
  ura save >/dev/null
  [ "$(cl_field native.alive_state)/$(cl_field native.state)" = unsupported/no_record ] || { cat "$UP"; fail "upgrade: evidence kept across the upgrade"; }
  [ "$(cl_status pre_native)/$(cl_status recovery_blocked)" = true/null ] || { ura status; fail "upgrade: status marks the pane eligible"; }
  ura status | grep -q "last ran on a Rex server without native resume" || fail "upgrade: text status explains it"
  ura revive --only "$(bid_of Upgrade cl)" >"$T/up-revive.txt"
  [ "$(grep -c '^started:' "$T/up-revive.txt")" = 1 ] || { cat "$T/up-revive.txt"; fail "upgrade: Revive starts Claude"; }
  wait_for Upgrade cl "argv: .*\[--resume\]"
  revive_agy "after the upgrade"
  ura save >/dev/null
  [ "$(cl_field native.alive_state)" = no_record ] || { cat "$UP"; fail "upgrade: running on the new server replaces the evidence"; }
  stop_server
  start_server
  wait_idle
  ura save >/dev/null
  ura revive --only "$(bid_of Upgrade cl)" >"$T/up-revive2.txt"
  ! grep -q '^started:' "$T/up-revive2.txt" || { cat "$T/up-revive2.txt"; fail "upgrade: native-to-native restart must withhold Claude"; }
  grep -q "run it yourself: " "$T/up-revive2.txt" || { cat "$T/up-revive2.txt"; fail "upgrade: withheld pane prints its command"; }
  revive_agy "after a native-to-native restart"
  ok "upgrade from a server without native resume: Claude revived once; native restart withholds it; agy revived with its conversation both times"

  # agy native resume through rex-agents' hook. Untrusted while agy_native_resume is off, so Revive
  # still brings agy back; trusted once it is on, so Rex restores agy itself and Revive withholds it.
  HOOK="$ROOT/rex-agents/agy-resume-hook.sh"
  cat >"$T/agyn.lua" <<EOF
assert(rex.call("session.create", { label = "AgyNative", initial_windows = {
  { window_label = "N", layout = { block = { flavor = "com.superlogical.terminal.shell", label = "an",
      options = { cwd = "$T/w/plain", initial_input = "FAKE_AGY_HOOK='$HOOK' agy\r" } } } } } }))
EOF
  rx 'do' "$T/agyn.lua" >/dev/null
  wait_for AgyNative an "^conversation "
  AN_ID=$(pane AgyNative an | sed -n 's/^conversation //p' | head -1)
  pane AgyNative an | grep -q "^hook ran" || fail "agy hook: ran"
  an_record() { jq -r '[.panes[] | select(.label == "an")][0].native.record | "\(.program)/\(.trusted)"' "$UP"; }
  an_idle() {
    i=0; until [ "$(ura status --json | jq -r '[.panes[] | select(.label == "an")][0].state')" = "not running" ]; do
      i=$((i + 1)); [ $i -lt 100 ] || { ura status; fail "agy hook: an did not come back as an idle shell ($1)"; }; sleep 0.2
    done
  }
  i=0; until ura save >/dev/null && [ "$(an_record)" = agy/false ]; do
    i=$((i + 1)); [ $i -lt 50 ] || { jq '.panes' "$UP"; fail "agy hook: Rex keeps an untrusted agy report"; }; sleep 0.2
  done
  stop_server
  start_server
  an_idle untrusted
  ura save >/dev/null
  ura revive --only "$(bid_of AgyNative an)" >"$T/an-revive.txt"
  [ "$(grep -c '^started:' "$T/an-revive.txt")" = 1 ] || { cat "$T/an-revive.txt"; fail "agy hook: untrusted report, Revive starts agy"; }
  wait_for AgyNative an "argv: \[--conversation\] \[$AN_ID\]"
  ok "agy hook: untrusted report kept, Revive continues the conversation"

  perl -0pi -e 's/^  hub = true,\n/  hub = true,\n  agy_native_resume = true,\n/m' "$T/local.lua"
  grep -q "agy_native_resume = true" "$T/local.lua" || fail "agy hook: config edit"
  sed -i '' 's/^  viewers =/  native_viewers =/' "$T/local.lua"
  stop_server
  start_server
  an_idle "rule loaded"
  printf '{"name":"ViewerNative","windows":[{"layout":{"block":{"label":"bt","cwd":"%s","cmd":"btop"}}}]}\n' "$T/w/plain" >"$T/templates/native.json"
  ura template-open native >/dev/null
  wait_for ViewerNative bt '^FAKE btop'
  i=0; until ura save >/dev/null && jq -e '.panes[] | select(.session == "ViewerNative") | .native.record.trusted' "$UP" >/dev/null; do
    i=$((i + 1)); [ $i -lt 15 ] || { jq '.panes[] | select(.session == "ViewerNative")' "$UP"; fail "native viewer detection"; }; sleep 0.2
  done
  rx send -s AgyNative -b "$(bid_of AgyNative an)" "FAKE_AGY_HOOK='$HOOK' agy --conversation $AN_ID"
  rx send-key -s AgyNative -b "$(bid_of AgyNative an)" enter
  wait_for AgyNative an "^hook ran"
  i=0; until ura save >/dev/null && [ "$(an_record)" = agy/true ]; do
    i=$((i + 1)); [ $i -lt 50 ] || { jq '.panes' "$UP"; fail "agy hook: the trust rule trusts the report"; }; sleep 0.2
  done
  stop_server
  start_server
  i=0; until [ "$(pane AgyNative an | grep -c "argv: \[--conversation\] \[$AN_ID\]")" -ge 1 ] \
    && [ "$(ura status --json | jq -r '[.panes[] | select(.label == "an")][0].state')" != "not running" ]; do
    i=$((i + 1)); [ $i -lt 100 ] || { pane AgyNative an | tail -5; ura status; fail "agy hook: Rex restores agy"; }; sleep 0.2
  done
  ura save >/dev/null
  ura revive --only "$(bid_of AgyNative an)" >"$T/an-revive2.txt"
  ! grep -q '^started:' "$T/an-revive2.txt" || { cat "$T/an-revive2.txt"; fail "agy hook: Revive leaves a trusted agy to Rex"; }
  ok "agy hook: with agy_native_resume Rex restores the agy conversation itself"
  rx block call -s ViewerNative -b "$(bid_of ViewerNative bt)" process | jq -e '.foreground.name == "btop"' >/dev/null || fail "Rex did not restore btop"
  ok "native viewer: Rex detects and restores argument-free btop"
fi

# Native transfer keeps the original scrollback, including the fake's startup banner.
rx api ls >"$T/api.txt"
if grep -q 'session\.transfer_window' "$T/api.txt"; then
  : >"$T/events.txt"
  live_tab NativeMover
  "$RA" move-tab "$MSID" "$MWIN" Dest >/dev/null || fail "move-tab"
  [ "$(bid_of Dest mv)" = "$MBID" ] || fail "move-tab changed the block ID"
  [ "$(rx block call -s Dest -b "$MBID" process | jq -r .foreground.pid)" = "$MPID" ] || fail "move-tab changed the live agent PID"
  [ "$(grep -c '^claude$' "$T/events.txt")" = 1 ] || fail "move-tab must not start the program again"
  [ "$(rx window ls -s "$MSID" --json | jq '.windows | length')" = 1 ] || fail "move-tab leaves the other tab"
  ok "move-tab: same block and foreground PID in the new session, one launch"
fi

# Undo belongs to the attached client: closing and undoing must share one rex do connection.
if grep -q 'client\.undo_close' "$T/api.txt"; then
  live_tab NativeUndo
  cat >"$T/undo.lua" <<EOF
package.path = "$ROOT/?.lua;" .. package.path
local A = require("rex-agents.core")
local sid, wid, bid = "$MSID", "$MWIN", "$MBID"
local function offered()
  for _, group in ipairs(A.closed_agents()) do
    for _, pane in ipairs(group.panes) do if pane.block_id == bid then return true end end
  end
  return false
end
local function close(seconds)
  assert(rex.call("session.close_window", { session_id = sid, window_id = wid, undoable_for_secs = seconds }))
end
A.save()
assert(A.load_snap().panes[bid], "Undo: fake agent not saved")
close(30)
assert(not offered(), "Undo: held agent offered for reopen")
local restored = assert(rex.call("client.undo_close", {}))
assert(restored.block_id == bid and restored.window_id == wid, "Undo: wrong block or window restored")
local process = assert(A.block_call(sid, "process", { block_id = bid }))
assert(process.foreground.pid == $MPID, "Undo: live agent PID changed")
close(1)
rex.sleep(1)
for _ = 1, 25 do
  if offered() then return end
  rex.sleep(0.2)
end
error("Undo: agent not offered after expiry")
EOF
  rx 'do' -s "$MSID" "$T/undo.lua" >/dev/null
  ok "native Undo: held agent hidden, same live PID restored, offered after expiry"
fi

"$REX" --autostart=false -S "$URL" 'do' "$ROOT/tests/unit.lua" >"$T/unit.txt" || { cat "$T/unit.txt"; fail "unit tests"; }
tail -1 "$T/unit.txt"
echo "all e2e checks passed"
