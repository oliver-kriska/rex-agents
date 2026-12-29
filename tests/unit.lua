-- Unit tests for the pure helpers. Expected values come from the original Python version.
--   rex --autostart=false do tests/unit.lua [templates=DIR out=DIR]
-- With templates=DIR, each DIR/*.json is decoded and re-encoded into out=DIR for a diff.

local here = debug.getinfo(1, "S").source:match("^@?(.*)/[^/]+$") or "."
package.path = here .. "/../?.lua;" .. package.path
local A = require("rex-agents.core")

-- Rex can retain a stale scalar upvalue after a caught error; keep the shared counters in a table.
local results = { fails = 0, n = 0 }
local function eq(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= "table" then return a == b end
  if #a ~= #b then return false end
  for i = 1, #a do if not eq(a[i], b[i]) then return false end end
  return true
end
local function check(name, got, want)
  results.n = results.n + 1
  if not eq(got, want) then
    results.fails = results.fails + 1
    print("FAIL " .. name .. "\n  got:  " .. rex.json.encode(got) .. "\n  want: " .. rex.json.encode(want))
  end
end

-- Reload from a private file; classification and subprocess env requests must follow it.
do
  local tmp = assert(A.exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
  local path, snap, real_exec, real_print = A.paths.config, A.paths.snap, rex.exec, print
  A.paths.config, A.paths.snap = tmp .. "/config.lua", tmp .. "/panes.json"
  local logs, wanted = {}, {}
  _G.print = function(message)
    if tostring(message):find("keeping last good config", 1, true) then logs[#logs + 1] = message else real_print(message) end
  end
  rex.exec = function(argv, opts)
    if argv[1] ~= "osascript" then return real_exec(argv, opts) end
    wanted = {}
    for i, word in ipairs(argv) do if word == "--env" then wanted[#wanted + 1] = argv[i + 1] end end
    return { ok = true, stdout = '{"42":{"argv":["btop"],"env":{"HUB_NAME":"worker"}}}' }
  end
  local function reload(text)
    local f = assert(io.open(A.paths.config, "w")); f:write(text); f:close()
    return A.reload_config()
  end
  local first = 'return {hub=true, viewers={"btop"}, shells={"custom-shell"}, labelled={worker={cwd_suffix="/old",cmd={"worker"}}}}'
  reload(first)
  check("reload classifies original labelled cwd", A.classify({ label = "worker", cwd = "/old" }).kind, "labelled")
  local shell_set = A.SHELLS
  check("reload rebuilds shell classification", A.classify({ fg = "custom-shell", pid = 42 }), nil)
  check("reload rebuilds viewers", A.classify({ fg = "btop", pid = 42 }).kind, "btop")
  check("hub reload requests environment", wanted, { "CLAUDE_CODE_RELAUNCH_RESUME_HINT_FLAGS", "HUB_NAME" })
  check("unchanged config is not rebuilt", A.reload_config(), false)
  local second = first:gsub("hub=true", "hub=false"):gsub('"/old"', '"/new"')
  reload(second)
  reload(second .. "\n-- another edit")
  check("reload does not accumulate viewers or shells", { #A.config.viewers, #A.config.shells }, { 1, 8 })
  check("reload keeps exported shell set current", { A.SHELLS == shell_set, shell_set["custom-shell"] }, { true, true })
  check("old labelled cwd stops matching", A.classify({ label = "worker", cwd = "/old" }), nil)
  check("new labelled cwd matches", A.classify({ label = "worker", cwd = "/new" }).kind, "labelled")
  A.prefetch({ 42 }, true)
  check("hub opt-out removes env request", wanted, { "CLAUDE_CODE_RELAUNCH_RESUME_HINT_FLAGS" })
  for _, bad in ipairs({ 'return {', 'return {viewers={"other"}, resume_prompt=17}' }) do
    local changed, warning = reload(bad)
    check("invalid reload retains last good config", { changed, warning ~= nil, A.config.viewers[1] }, { false, true, "btop" })
    A.reload_config()
    reload(second)
    reload(bad)
  end
  check("warn once per distinct bad text", #logs, 2)
  local saved = {}
  for _, key in ipairs({ "snapshot", "labelled_processes", "watcher", "load_snap", "labelled_warnings" }) do saved[key] = A[key] end
  A.snapshot, A.labelled_processes, A.labelled_warnings = function() return {} end, function() return {}, {} end, function() return {} end
  A.watcher = function() end
  A.load_snap = function() return { panes = {} } end
  check("status exposes reload warning", A.status().warnings[1], A.config_warning)
  check("verify exposes reload warning", A.verify().warnings[1], A.config_warning)
  for key, value in pairs(saved) do A[key] = value end
  reload('return {pr_not_found_hint="Ask the finder."}')
  check("pr hint is read from the config file", require("rex-agents.pr").not_found({ number = 7 }),
    "No Claude session on this Mac mentions PR #7. Ask the finder.")
  check("pr hint must be text", select(2, reload("return {pr_not_found_hint=7}")):match("pr_not_found_hint must be a string") ~= nil, true)
  os.remove(A.paths.config)
  check("config deletion restores defaults", A.reload_config(), true)
  check("deletion clears additions and warning", { #A.config.viewers, #A.config.shells, A.config_warning == nil, shell_set["custom-shell"] == nil },
    { 0, 7, true, true })
  check("removed viewer no longer classifies", A.classify({ fg = "btop", pid = 42 }), nil)
  rex.exec, _G.print = real_exec, real_print
  A.paths.config, A.paths.snap = path, snap
  A.reload_config()
  A.exec({ "rm", "-rf", tmp })
end

local flags = {
  { { "--dangerously-load-development-channels", "server:amp-bridge" }, { "--dangerously-load-development-channels", "server:amp-bridge" } },
  { { "--dangerously-load-development-channels", "server:amp-bridge", "--resume", "abc" }, { "--dangerously-load-development-channels", "server:amp-bridge" } },
  { { "--model", "opus", "-c", "fix the bug" }, { "--model", "opus" } },
  { { "--resume", "--model", "x" }, { "--model", "x" } },
  { { "--add-dir", "/a", "/b", "--model=sonnet", "hello there" }, { "--add-dir", "/a", "/b", "--model=sonnet" } },
  { { "-p", "--print", "--session-id", "S", "--allowed-tools", "Bash", "Edit", "-r" }, { "--allowed-tools", "Bash", "Edit" } },
  { { "--permission-mode", "plan", "--from-pr=12", "prompt" }, { "--permission-mode", "plan" } },
}
for i, c in ipairs(flags) do check("claude_flags " .. i, A.claude_flags(c[1]), c[2]) end
check("add-dir keeps quoted paths", A.claude_flags({ "--add-dir", "/tmp/My Repo", "--model", "opus" }),
  { "--add-dir", "/tmp/My Repo", "--model", "opus" })

do
  local original, calls, failure = A.block_call, {}, nil
  A.block_call = function(_, method, p)
    calls[#calls + 1] = { method, p.parts or p.data }
    if method == "input" and failure then return nil, failure end
    return {}
  end
  A.type_into("s", "b", "echo 42")
  A.type_into("s", "b", "")
  check("native input submits together; staged commands only need Enter", calls,
    { { "input", { { paste = "echo 42" }, { key = "enter" } } }, { "input", { { key = "enter" } } } })
  calls, failure = {}, "timeout"
  check("ambiguous input fails without replay", { select(2, A.type_into("s", "b", "cmd")), #calls }, { "timeout", 1 })
  calls, failure = {}, "code=method_not_found"
  A.type_into("s", "b", "cmd")
  check("old servers receive one write", { #calls, calls[2] }, { 2, { "write", "cmd\r" } })
  A.block_call = original
end

-- Antigravity CLI (agy): flags kept for a restart, the open conversation, config switch
do
  local id1, id2 = "11111111-2222-3333-4444-555555555555", "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
  local cases = {
    { {}, {} },
    { { "--model", "gemini-3", "--mode=plan", "--add-dir", "/a" }, { "--model", "gemini-3", "--mode=plan", "--add-dir", "/a" } },
    { { "-model", "x", "--sandbox", "--dangerously-skip-permissions" }, { "-model", "x", "--sandbox", "--dangerously-skip-permissions" } },
    { { "--conversation", id1, "--effort", "high" }, { "--effort", "high" } },
    { { "-r", id1, "--resume=" .. id1, "-c", "--continue", "--new-project" }, {} },
    { { "-i", "first prompt", "--prompt-interactive=again", "--model", "m" }, { "--model", "m" } },
    { { "--model", "m", "a prompt", "--sandbox" }, { "--model", "m" } },
    { { "--print=false", "--model", "m" }, { "--model", "m" } },
  }
  for i, c in ipairs(cases) do check("agy_flags " .. i, A.agy_flags(c[1]), c[2]) end
  check("agy print mode is not a conversation", A.agy_flags({ "-p", "hello" }), nil)
  check("agy --print is not a conversation", A.agy_flags({ "--model", "m", "--print" }), nil)
  check("agy --prompt is not a conversation", A.agy_flags({ "--prompt" }), nil)
  check("agy subcommand is not a conversation", A.agy_flags({ "conversations", "list" }), nil)
  check("agy subcommand after flags", A.agy_flags({ "--model", "m", "mcp", "list" }), nil)

  local real_exec, real_argv, real_env, hub = A.exec, A.argv, A.proc_env, A.config.hub
  local lsof, stat = "", ""
  A.exec = function(argv)
    if argv[1] == "lsof" then return { ok = true, stdout = lsof } end
    if argv[1] == "stat" then return { ok = true, stdout = stat } end
    return real_exec(argv)
  end
  A.proc_env = function() return nil end
  local brain = "/Users/u/.gemini/antigravity-cli/brain/" -- no index there: the newest folder decides
  lsof = "p42\nn/Users/u/Projects\nn" .. brain .. id1 .. "\nn" .. brain .. id1 .. "/scratch\nn" .. brain .. id1 .. "/.user_uploaded/x.jpg\n"
  check("agy conversation from its brain folder", A.agy_conversation(42, { "agy" }), id1)
  lsof = "n" .. brain .. id1 .. "/scratch\nn" .. brain .. id2 .. "/scratch\n"
  stat = "100 " .. brain .. id1 .. "\n200 " .. brain .. id2 .. "\n"
  check("agy: the newest of several conversations", A.agy_conversation(42, { "agy" }), id2)
  -- agy's index names each subagent's parent
  do
    local id3 = "33333333-3333-4333-8333-333333333333"
    local tmp = assert(real_exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
    local db, b = tmp .. "/conversation_summaries.db", tmp .. "/brain/"
    local function sql(s)
      local r = real_exec({ "/usr/bin/sqlite3", db, s })
      assert(r.ok, r.stderr)
    end
    sql("CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, parent_conversation_id text NOT NULL DEFAULT '');"
      .. "INSERT INTO conversation_summaries VALUES ('" .. id1 .. "', ''), ('" .. id2 .. "', '" .. id1 .. "'), ('" .. id3 .. "', '" .. id2 .. "')")
    lsof = "n" .. b .. id1 .. "\nn" .. b .. id2 .. "\n"
    stat = "100 " .. b .. id1 .. "\n200 " .. b .. id2 .. "\n"
    check("agy: a newer subagent folder is not the pane's conversation", A.agy_conversation(42, { "agy" }), id1)
    lsof = "n" .. b .. id3 .. "\n"
    check("agy: a subagent's subagent leads to the main conversation", A.agy_conversation(42, { "agy" }), id1)
    sql("UPDATE conversation_summaries SET parent_conversation_id = '' WHERE conversation_id = '" .. id2 .. "'")
    lsof = "n" .. b .. id1 .. "\nn" .. b .. id2 .. "\n"
    check("agy: the newest of several main conversations", A.agy_conversation(42, { "agy" }), id2)
    sql("DELETE FROM conversation_summaries WHERE conversation_id = '" .. id2 .. "'")
    lsof = "n" .. b .. id3 .. "\n"
    check("agy: a parent missing from the index is not used", A.agy_conversation(42, { "agy" }), id3)
    sql("DROP TABLE conversation_summaries")
    lsof = "n" .. b .. id1 .. "\nn" .. b .. id2 .. "\n"
    check("agy: an index it cannot read falls back to the newest", A.agy_conversation(42, { "agy" }), id2)
    real_exec({ "rm", "-r", tmp })
  end
  lsof = "n/Users/u/brain/not-a-uuid\n"
  check("agy: started-with conversation as a last resort", A.agy_conversation(42, { "agy", "-r", id2 }), id2)
  check("agy: --conversation= form", A.agy_conversation(42, { "agy", "--conversation=" .. id1 }), id1)
  check("agy: nothing found", A.agy_conversation(42, { "agy", "--model", "m" }), nil)

  A.config.hub = false
  A.argv = function() return { "agy", "--model", "m", "-r", id1, "-i", "hi" } end
  lsof = "n" .. brain .. id2 .. "\n"
  local e = A.classify({ fg = "agy", pid = 42 })
  check("classify agy kind", e and e.kind, "agy")
  check("classify agy fresh", e and e.fresh, { "agy", "--model", "m" })
  check("classify agy revive", e and e.revive, { "agy", "--model", "m", "--conversation", id2 })
  lsof = ""
  A.argv = function() return { "agy" } end
  e = A.classify({ fg = "agy", pid = 42 })
  check("classify agy without a conversation starts a new one", e and { e.revive, e.note },
    { { "agy" }, "conversation not found, starts a new one" })
  A.argv = function() return { "agy", "-p", "one shot" } end
  check("classify agy print mode", A.classify({ fg = "agy", pid = 42 }), nil)
  check("agy is an agent kind", A.AGENT_KINDS.agy, true)
  check("agy is an agent program", A.agent_command("HUB_NAME=x agy --conversation " .. id1), true)
  A.config.agy = false
  A.argv = function() return { "agy" } end
  check("agy = false: not recorded", A.classify({ fg = "agy", pid = 42 }), nil)
  check("agy = false: not an agent program", A.agent_program("agy"), false)
  A.config.agy = true
  A.exec, A.argv, A.proc_env, A.config.hub = real_exec, real_argv, real_env, hub
end

-- Amp launch options, the agy native policy, closed agents, newer template conversations, move-tab
do
  local cases = {
    { { "--mode", "ultra", "--fast", "threads", "continue", "T-1" }, { "--mode", "ultra", "--fast" } },
    { { "-m", "low", "--model=openai/x", "--no-ide", "--label", "l", "--title", "t" }, { "-m", "low", "--model=openai/x", "--no-ide" } },
    { { "--dangerously-allow-all", "--visibility", "private", "--", "--mode", "x" }, { "--dangerously-allow-all", "--visibility", "private" } },
    { { "--fast=true", "--last" }, {} },
  }
  for i, c in ipairs(cases) do check("amp_flags " .. i, A.amp_flags(c[1]), c[2]) end

  local real_argv, real_env, hub = A.argv, A.proc_env, A.config.hub
  A.config.hub = false
  A.proc_env = function() return nil end
  A.argv = function() return { "amp", "--mode", "ultra", "threads", "continue", "T-01a05842-667a-70ab-89de-e50c2f667899" } end
  local e = A.classify({ fg = "amp", pid = 42 })
  check("amp keeps its mode", e and { e.fresh, e.revive }, { { "amp", "--mode", "ultra" },
    { "amp", "--mode", "ultra", "threads", "continue", "T-01a05842-667a-70ab-89de-e50c2f667899" } })
  local amp_argv = A.argv
  local wrapped = { fg = "node", pid = 42, process = { foreground = { program_path = "/bin/amp" }, child = { pid = 99 } } }
  A.argv = function() return { "node", "/bin/amp", "--no-tui" } end
  local runner = A.classify(wrapped)
  check("Rex program path identifies a Node wrapper", { runner.fresh, runner.agent_pid, runner.terminal_pid },
    { { "amp", "--no-tui" }, 42, 99 })
  A.argv = function() return { "node", "/other/script", "--no-tui" } end
  check("an unrelated Node script is not Amp", A.classify(wrapped), nil)
  A.argv = function() return { "renamed", "--no-tui" } end
  check("Rex identifies a renamed program", A.classify(wrapped).kind, "amp-runner")
  A.argv = amp_argv
  A.config.amp_flags = false
  e = A.classify({ fg = "amp", pid = 42 })
  check("amp_flags = false keeps the old commands", e and e.fresh, { "amp" })
  A.config.amp_flags = true
  A.argv, A.proc_env, A.config.hub = real_argv, real_env, hub

  local untrusted = { record = { trusted = false, program = "agy" } }
  check("untrusted agy report: Revive still brings agy back", A.native_recovery_reason({ kind = "agy" }, untrusted), nil)
  check("trusted agy report: Rex restores it", A.native_recovery_reason({ kind = "agy" },
    { record = { trusted = true, program = "agy" } }) ~= nil, true)
  check("saved untrusted agy report", A.native_recovery_reason({ kind = "agy", native = untrusted }, { state = "no_record" }), nil)
  check("untrusted Claude report still withholds", A.native_recovery_reason({ kind = "claude" }, untrusted) ~= nil, true)

  -- closed agents and newer conversations
  local tmp = assert(A.exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
  local saved = { load_snap = A.load_snap, live = A.live_block_ids, sessions = A.sessions, by_label = A.session_by_label,
    start = A.start_command, state = A.paths.state, snap = A.paths.snap, call = rex.call, live_hub = A.live_hub_names,
    load_template = A.load_template, last = A.paths.last_template }
  A.paths.state, A.paths.snap, A.paths.last_template = tmp, tmp .. "/panes.json", tmp .. "/last.json"
  local t0 = A.saved_epoch("2026-12-04 08:43")
  local c1, c2, c3 = "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222", "33333333-3333-3333-3333-333333333333"
  local function claude(id, extra)
    local x = { kind = "claude", fresh = { "claude" }, revive = { "claude", "--resume", id }, cwd = "/p/app",
      session = "Work", session_id = "session:w", window = "mobile", label = "server", seen = t0 + 100, missing_since = os.time() - 601 }
    for k, v in pairs(extra or {}) do x[k] = v end
    return x
  end
  local panes = {
    ["block:1"] = claude(c1),
    ["block:2"] = claude(c2, { label = "client", seen = t0 + 50 }),
    ["block:3"] = { kind = "claude", fresh = { "claude" }, revive = { "claude" }, session = "Work", window = "mobile", seen = t0 + 9 },
    ["block:4"] = claude(c3, { window = "other", seen = t0 + 200 }),
    ["block:5"] = claude(c3, { window = "live" }),
    ["block:6"] = { kind = "services", fresh = { "x" }, revive = { "y" }, session = "Work", window = "mobile", seen = t0 },
  }
  A.load_snap = function() local f = A.read_json(A.paths.snap); return f end
  A.write_json(A.paths.snap, { panes = panes }, "600")
  A.live_block_ids = function() return { ["block:5"] = true } end
  A.live_hub_names = function() return {} end
  check("conversation running elsewhere is not closed", #A.closed_agents(), 1)
  A.live_block_ids = function() return {}, false end
  check("incomplete session reads withhold all groups", #A.closed_agents(), 0)
  A.live_block_ids = function() return {} end
  A.write_json(A.paths.snap, { panes = { a = claude(c1, { agent_pid = 1 }), b = claude(c2, { terminal_pid = 1 }),
    c = claude(c3, { missing_since = os.time() }) } })
  check("held agent, live terminal and fresh legacy close all stay hidden", #A.closed_agents(), 0)
  A.write_json(A.paths.snap, { panes = { a = claude(c1, { window_id = "one" }), b = claude(c2, { window_id = "two" }) } })
  check("same label in distinct windows stays separate", #A.closed_agents(), 2)
  A.write_json(A.paths.snap, { panes = panes })
  local groups = A.closed_agents()
  check("closed agents by session and tab, newest first", { #groups, groups[1].window, groups[2].window, #groups[2].panes },
    { 2, "other", "mobile", 2 })
  check("closed group key is its first block", groups[2].key, "block:1")

  local tpl = { name = "Work", saved_at = "2026-12-04 08:43", windows = { { label = "mobile", layout = { split = {
    direction = "horizontal", before = { block = { label = "server", cwd = "/p/app", cmd = "claude", resume = "claude --resume " .. c3 } },
    after = { block = { label = "client", cwd = "/p/app", cmd = "claude", resume = "claude --resume " .. c2 } } } } } } }
  local newer = A.template_newer(tpl)
  check("newer conversation for the same tab, pane and folder", { #newer, newer[1].label, newer[1].resume },
    { 1, "server", "claude --resume " .. c1 })
  check("newest never borrows another project", #A.template_newer(tpl, { x = claude(c1, { session = "Other" }) }), 0)
  check("ambiguous project names don't select a conversation", #A.template_newer(tpl, {
    x = claude(c1), y = claude(c2, { session_id = "other", seen = t0 + 101 }) }), 0)
  tpl.saved_at = "2026-12-05 08:43"
  check("conversations older than the template are not newer", #A.template_newer(tpl), 0)
  tpl.saved_at = "2026-12-04 08:43"
  A.live_block_ids = function() return { ["block:9"] = true } end
  panes["block:9"] = claude(c1, { label = "elsewhere", revive = { "claude", "--model", "opus", "--resume", c1 } })
  A.write_json(A.paths.snap, { panes = panes }, "600")
  check("a newer conversation running now is left alone", #A.template_newer(tpl), 0)
  check("model changes don't make a running conversation closed", A.closed_conversations()["block:1"], nil)
  panes["block:9"] = nil
  A.write_json(A.paths.snap, { panes = panes }, "600")
  A.live_block_ids = function() return {} end

  local calls, launched = {}, {}
  rex.call = function(method, params)
    calls[#calls + 1] = { method, params }
    if method == "session.create" then
      local ids = {}
      local function count(n) if n.block then ids[#ids + 1] = "new:" .. #ids else count(n.split.before); count(n.split.after) end end
      for _, w in ipairs(params.initial_windows or {}) do count(w.layout) end
      return { session_id = "session:new", initial_windows = { { block_ids = ids } } }
    end
    if method == "session.new_window" then return { window_id = "window:n", block_ids = { "nb1", "nb2" } } end
    if method == "session.transfer_window" then
      if params.window_id == "window:bad" then return nil, "method not found" end
      return { revision = 1, to_revision = 1 }
    end
    return {}
  end
  A.start_command = function(_, bid, line) launched[#launched + 1] = bid .. " " .. line; return true end
  A.load_template = function() return tpl end
  A.session_by_label = function() return nil end
  A.template_open("work", false, true)
  check("--newest continues the newer conversation", launched, { "new:0 claude --resume " .. c1, "new:1 claude --resume " .. c2 })

  launched, calls = {}, {}
  A.sessions = function() return { { session_id = "session:w", label = "Work" } } end
  local r = A.reopen_closed("block:1")
  check("reopen adds a tab to the open session", { calls[1][1], calls[1][2].session_id, calls[1][2].window_label, r.panes },
    { "session.new_window", "session:w", "mobile", 2 })
  check("reopen starts both conversations", launched, { "nb1 claude --resume " .. c1, "nb2 claude --resume " .. c2 })
  check("reopened entries are forgotten", { A.load_snap().panes["block:1"], A.load_snap().panes["block:4"] ~= nil }, { nil, true })
  check("reopen of a group already reopened", select(2, A.reopen_closed("block:1")) ~= nil, true)
  A.sessions = function() return {} end
  calls = {}
  r = A.reopen_closed("block:4")
  check("reopen without its session creates one with its name", { calls[1][1], calls[1][2].label, r.new_session },
    { "session.create", "Work", true })
  check("reopening consumes older copies of the same conversation", #A.closed_agents(), 0)
  A.write_json(A.paths.snap, { panes = panes })
  local start = A.start_command
  A.start_command = function(sid, bid, line)
    if bid == "new:1" then return nil, "pane is busy" end
    return start(sid, bid, line)
  end
  r = A.reopen_closed("block:1")
  check("partial reopen retains just the busy pane", { r.panes, r.failed, A.load_snap().panes["block:1"] == nil,
    A.load_snap().panes["block:2"] ~= nil }, { 1, 1, true, true })
  A.start_command, launched = start, {}
  A.reopen_closed("block:2")
  check("retry submits only the failed conversation", launched, { "new:0 claude --resume " .. c2 })

  check("grid of 1", A.grid({ "a" }), "a")
  local g4 = A.grid({ "a", "b", "c", "d" })
  check("grid of 4 is two columns", { g4.split.direction, g4.split.before.split.direction }, { "horizontal", "vertical" })

  calls = {}
  A.session_by_label = function(n) if n == "Dest" then return { session_id = "session:d", label = "Dest" } end end
  r = A.move_tab("session:w", "window:1", "Dest")
  check("move-tab into an open session", { calls[1][1], calls[1][2].to_session_id, r.created }, { "session.transfer_window", "session:d", false })
  calls = {}
  local ok, msg = A.move_tab("session:w", "window:bad", "Brand new")
  check("failed move removes the session it made", { ok, calls[1][1], calls[3][1], msg:find("could not", 1, true) ~= nil },
    { nil, "session.create", "session.destroy", true })
  check("move-tab to its own session", select(2, A.move_tab("session:d", "window:1", "Dest")), "The tab is already in Dest.")

  -- agy hook in hooks.json
  local hooks = A.paths.agy_hooks
  A.paths.agy_hooks = tmp .. "/gemini/hooks.json"
  check("agy hook absent", A.agy_hook_state(), "absent")
  A.agy_hook_install(false)
  check("agy hook installed", A.agy_hook_state(), "installed")
  local f = assert(io.open(A.paths.agy_hooks, "w"))
  f:write('{"other":{"PreInvocation":[],"extra":{},"value":null}}'); f:close()
  A.agy_hook_install(false)
  A.agy_hook_install(true)
  check("hook edits preserve empty arrays, objects and null", A.read_file(A.paths.agy_hooks):gsub("%s", ""),
    '{"other":{"PreInvocation":[],"extra":{},"value":null}}')
  A.agy_hook_install(false)
  A.write_json(A.paths.agy_hooks, { hub = { Stop = { { type = "command", command = "hub" } } },
    ["rex-agents"] = A.read_json(A.paths.agy_hooks)["rex-agents"] }, "600")
  A.agy_hook_install(true)
  local after = A.read_json(A.paths.agy_hooks)
  check("uninstall keeps other hooks", { after["rex-agents"], after.hub.Stop[1].command }, { nil, "hub" })
  check("uninstall again", A.agy_hook_install(true), "not installed")
  A.paths.agy_hooks = hooks

  A.load_snap, A.live_block_ids, A.sessions, A.session_by_label, A.start_command = saved.load_snap, saved.live, saved.sessions, saved.by_label, saved.start
  A.paths.state, A.paths.snap, rex.call, A.live_hub_names = saved.state, saved.snap, saved.call, saved.live_hub
  A.load_template, A.paths.last_template = saved.load_template, saved.last
  A.exec({ "rm", "-rf", tmp })
end

do
  local hub, prompt = A.config.hub, A.config.resume_prompt
  local text = "Check the team's inbox; $(echo unsafe)"
  local id = "11111111-2222-3333-4444-555555555555"
  local entry = { kind = "claude", hub_name = "worker" }
  local argv = { "claude", "--model", "sonnet", "--resume", id }
  A.config.hub, A.config.resume_prompt = true, text
  check("resume prompt is one literal argument", A.split(A.join(A.resume_argv(entry, argv))),
    { "claude", "--model", "sonnet", "--resume", id, "--", text })
  check("saved launch flags drop the injected prompt", A.claude_flags({ "--model", "sonnet", "--resume", id, "--", text }),
    { "--model", "sonnet" })
  check("dash-prefixed prompt cannot become a saved flag", A.claude_flags({ "--resume", id, "--", "--version" }), {})
  check("fresh Claude gets no prompt", A.resume_argv(entry, { "claude", "--model", "sonnet" }), { "claude", "--model", "sonnet" })
  check("Amp gets no prompt", A.resume_argv({ kind = "amp", hub_name = "worker" }, argv), argv)
  check("invalid hub name gets no prompt", A.resume_argv({ kind = "claude", hub_name = "bad name" }, argv), argv)
  check("invalid conversation gets no prompt", A.resume_argv(entry, { "claude", "--resume", "--model" }), { "claude", "--resume", "--model" })
  A.config.hub = false
  check("hub disabled gets no prompt", A.resume_argv(entry, argv), argv)
  A.config.hub, A.config.resume_prompt = true, nil
  check("prompt defaults off", A.resume_argv(entry, argv), argv)
  A.config.hub, A.config.resume_prompt = hub, prompt
end

do
  local function entry(pids, at)
    return { kind = "claude", hub_name = "worker", pids = pids, published_at = at }
  end
  local scanned = { server = "s", blocks = { same = entry({ 10, 11 }), replaced = entry({ 20 }), old = entry({ 30 }) } }
  local current = { server = "s", blocks = {
    same = entry({ 10, 12 }, 100), replaced = entry({ 21 }, 101), old = entry({ 31 }, 99),
    unseen = entry({ 40 }, 102), closed = entry({ 50 }, 102),
  } }
  local merged = A.merge_names(scanned, current, 100, { same = true, replaced = true, old = true, unseen = true })
  check("same-second publication wins and unions same agent PIDs", merged.blocks.same.pids, { 10, 12, 11 })
  check("replacement never inherits old PID", merged.blocks.replaced.pids, { 21 })
  check("older publication loses to scan", merged.blocks.old.pids, { 30 })
  check("new unseen live block survives", merged.blocks.unseen.pids, { 40 })
  check("closed publication is dropped", merged.blocks.closed, nil)
  local next_scan = A.merge_names({ server = "s", blocks = { same = entry({ 10, 12 }) } }, merged, 103, { same = true })
  check("publication watermark survives intervening saves", next_scan.blocks.same.published_at, 100)
  local other = A.merge_names({ server = "other", blocks = {} }, current, 100, { unseen = true })
  check("other server publication is ignored", other.blocks.unseen, nil)
end

local quotes = {
  { "abc", "abc" }, { "a b", "'a b'" }, { "it's", "'it'\"'\"'s'" }, { "", "''" }, { "--x=y", "--x=y" },
  { "~/p", "'~/p'" }, { "a$b", "'a$b'" }, { "ü", "'ü'" }, { "/x/y-z_1.2@3%4+5=6:7,8", "/x/y-z_1.2@3%4+5=6:7,8" },
}
for _, c in ipairs(quotes) do check("quote " .. c[1], A.quote(c[1]), c[2]) end

check("split 1", A.split("--a 'b c' \"d\\\"e\" f\\ g"), { "--a", "b c", "d\"e", "f g" })
check("split 2", A.split(""), {})
check("split 3", A.split("x  y"), { "x", "y" })
check("split/join roundtrip", A.split(A.join({ "a b", "it's", "", "x" })), { "a b", "it's", "", "x" })

for _, c in ipairs({ { "My Project", "my-project" }, { "Shop - main", "shop-main" }, { "  ", "session" },
  { "sample_library", "sample-library" }, { "Čaj Ok", "aj-ok" } }) do
  check("slug " .. c[1], A.slug(c[1]), c[2])
end

check("window label default", A.is_default_window_label("Window 0a1b2c3d"), true)
check("window label custom", A.is_default_window_label("Review Board"), false)
check("window label upper hex", A.is_default_window_label("Window 0A1B2C3D"), false)

for _, r in ipairs({ 0.19999999999999996, 0.30000000000000004, 0.5, 0.75, 0.43000000000000005, 0.3 }) do
  check("ratio " .. r, tonumber(A.encode({ r }):match("%[%s*(.-)%s*%]")), r)
end
check("ratio text", A.encode({ 0.19999999999999996, 0.3, 0.5 }), "[\n  0.19999999999999996,\n  0.3,\n  0.5\n]")
check("int", A.encode({ seen = 1794817275 }), "{\n  \"seen\": 1794817275\n}")
check("empty array key", A.encode({ fresh = {} }), "{\n  \"fresh\": []\n}")
check("empty object", A.encode({ panes = {} }), "{\n  \"panes\": {}\n}")
check("escape", A.encode({ "a\"b\\c\nd\1" }), "[\n  \"a\\\"b\\\\c\\nd\\u0001\"\n]")
check("key order block", A.encode({ hold = true, resume = "r", cmd = "c", cwd = "~", label = "l" }),
  "{\n  \"label\": \"l\",\n  \"cwd\": \"~\",\n  \"cmd\": \"c\",\n  \"resume\": \"r\",\n  \"hold\": true\n}")
check("key order template", A.encode({ windows = { 1 }, saved_at = "s", name = "n" }),
  "{\n  \"name\": \"n\",\n  \"saved_at\": \"s\",\n  \"windows\": [\n    1\n  ]\n}")

-- template layouts translate into session.create layouts
local tpl = { split = { direction = "horizontal", ratio = 0.5,
  before = { block = { label = "mgr", cwd = "~/p", cmd = "claude", resume = "claude --resume X" } },
  after = { block = { label = "hub", cmd = "mix run", hold = true } } } }
local fresh, cont = A.rex_layout(tpl, true), A.rex_layout(tpl, false)
check("layout fresh cmd", fresh.split.before.block.options.initial_input, "claude\r")
check("layout continue cmd", cont.split.before.block.options.initial_input, "claude --resume X\r")
check("layout hold", cont.split.after.block.options.initial_input, "mix run")
check("layout cwd", fresh.split.before.block.options.cwd, os.getenv("HOME") .. "/p")
check("layout label", fresh.split.after.block.label, "hub")
check("has_resume", A.template_has_resume({ windows = { { layout = tpl } } }), true)

-- hub names
local configured_hub, configured_hub_env = A.config.hub, A.config.hub_env
A.config.hub = false
check("hub disabled prefix", A.hub_prefix({ kind = "claude", hub_name = "mgr" }), "")
check("hub disabled template", A.rex_layout({ block = { cmd = "claude", hub_name = "mgr" } }, true).block.options.initial_input, "claude\r")
-- Classify one-shot Amp invocations before considering runner mode.
local original_argv = A.argv
for _, arg in ipairs({ "-x", "--execute", "--execute=one shot", "--execute=" }) do
  A.argv = function() return { "amp", "--no-tui", arg, "prompt" } end
  check("skip Amp one-shot " .. arg, A.classify({ fg = "amp", pid = 1 }), nil)
end
A.argv = function() return { "amp", "--no-tui", "--execute-other=value" } end
check("unrelated flag does not exclude runner", A.classify({ fg = "amp", pid = 1 }).kind, "amp-runner")
A.argv = original_argv
A.config.hub = true
A.config.hub_env = false
check("hub prefix defaults off", A.hub_prefix({ kind = "claude", hub_name = "mgr" }), "")
check("template prefix defaults off", A.rex_layout({ block = { cmd = "amp", hub_name = "mgr" } }, true).block.options.initial_input, "amp\r")
A.config.hub_env = true
check("hub valid", A.hub_valid("worker-demo-2"), true)
check("hub valid upper/dot", A.hub_valid("A.b_c-1"), true)
check("hub invalid start", A.hub_valid("-x"), false)
check("hub invalid char", A.hub_valid("a b"), false)
check("hub invalid long", A.hub_valid(string.rep("a", 65)), false)
check("hub slug", A.hub_slug("Worker Demo 2"), "worker-demo-2")
check("hub slug edges", A.hub_slug("  --Review Board: iOS!! "), "review-board-ios")
check("hub slug long", #A.hub_slug(string.rep("ab ", 40)), 64)
check("hub slug long, cut on a dash", #A.hub_slug(string.rep("abc ", 20)), 63)
local BID = "block:00000000-0000-0000-0000-000000b92a10"
check("hub rule 1 user name", A.hub_pick({ kind = "claude", session = "Demo", label = "shell",
  _name = "demo manager", _name_source = "user" }, BID, {}), "demo-manager")
check("hub rule 1 skips derived", A.hub_pick({ kind = "claude", session = "Demo", label = "shell",
  _name = "rex-agents-e5", _name_source = "derived" }, BID, {}), "demo-claude-b92a10")
check("hub rule 2 label", A.hub_pick({ kind = "amp", session = "Review Board", label = "Review Board iOS" }, BID, {}), "review-board-ios")
check("hub rule 3", A.hub_pick({ kind = "amp-runner", session = "Shop - main", label = "shell" }, BID, {}), "shop-main-amp-runner-b92a10")
check("hub collision → session prefix", A.hub_pick({ kind = "claude", session = "Shop - main", label = "server" }, BID,
  { server = true }), "shop-main-server")
check("hub collision, prefix taken too", A.hub_pick({ kind = "claude", session = "Proj", label = "mgr" }, BID,
  { mgr = true, ["proj-mgr"] = true }), "proj-claude-b92a10")
check("hub rule 3 long session", #A.hub_pick({ kind = "claude", session = string.rep("x", 80) }, BID, {}) <= 64, true)
check("hub prefix", A.hub_prefix({ kind = "claude", hub_name = "mgr" }), "HUB_NAME=mgr ")
check("hub prefix not an agent", A.hub_prefix({ kind = "btop", hub_name = "mgr" }), "")
check("key order hub_name", A.encode({ hub_name = "h", hold = true, cmd = "c", label = "l" }),
  "{\n  \"label\": \"l\",\n  \"cmd\": \"c\",\n  \"hold\": true,\n  \"hub_name\": \"h\"\n}")
local htpl = { split = { direction = "horizontal", ratio = 0.5,
  before = { block = { cmd = "claude", resume = "claude --resume X", hub_name = "mgr" } },
  after = { block = { cmd = "amp", hub_name = "Bad Name!", hold = true } } } }
local hl = A.rex_layout(htpl, false)
check("layout hub resume", hl.split.before.block.options.initial_input, "HUB_NAME=mgr claude --resume X\r")
check("layout hub slugged + hold", hl.split.after.block.options.initial_input, "HUB_NAME=bad-name amp")
check("layout hub renamed", A.rex_layout(htpl, true, function(name) return "p-" .. name end).split.before.block.options.initial_input,
  "HUB_NAME=p-mgr claude\r")
A.config.hub, A.config.hub_env = configured_hub, configured_hub_env

-- repeated flag groups from Claude Code relaunches are dropped, order kept
check("dedupe flags", A.dedupe_flags({ "--model", "x", "--allowed-tools", "a", "--allowed-tools", "b",
  "--allowed-tools", "a", "--model", "x", "--verbose", "--verbose" }),
  { "--model", "x", "--allowed-tools", "a", "--allowed-tools", "b", "--verbose" })
check("dedupe keeps different values", A.dedupe_flags({ "--add-dir", "/a", "/b", "--add-dir", "/a" }),
  { "--add-dir", "/a", "/b", "--add-dir", "/a" })
check("claude flags dedupe", A.claude_flags({ "--resume", "id", "--model", "m", "--allowed-tools", "t",
  "--model", "m", "--allowed-tools", "t" }), { "--model", "m", "--allowed-tools", "t" })

-- sessions file with junk after the object
check("leading object", A.leading_json_object('{"a":"x}","b":{"c":1}}}\n'), '{"a":"x}","b":{"c":1}}')
check("leading object escaped quote", A.leading_json_object('{"a":"\\"}"}x'), '{"a":"\\"}"}')
check("leading object none", A.leading_json_object("nope"), nil)
local nested = [[{"outer":{"text":"{a} and \"}\\{\"","array":[{"s":"}"}]}}]]
check("leading object nested strings and braces", A.leading_json_object(nested .. "}junk"), nested)
check("labelled argv prefix", A.argv_prefix({ "/bin/hub", "start", "two words", "--debug" }, { "/bin/hub", "start", "two words" }), true)
check("labelled argv words stay whole", A.argv_prefix({ "/bin/hub", "start", "two", "words" }, { "/bin/hub", "start", "two words" }), false)
check("labelled argv argument prefix is not enough", A.argv_prefix({ "hub", "starter" }, { "hub", "start" }), false)
check("labelled bare executable", A.argv_prefix({ "/bin/hub", "start" }, { "hub", "start" }), true)
check("labelled absolute executable", A.argv_prefix({ "/other/hub", "start" }, { "/bin/hub", "start" }), false)
-- names.json: only running agents with a valid name, with their pids
local nd = A.names_doc({
  b1 = { kind = "claude", hub_name = "mgr", session = "S", session_id = "s1" },
  b2 = { kind = "labelled", hub_name = nil },
  b3 = { kind = "amp", hub_name = "amp-x", session = "S", session_id = "s1" },
  b4 = { kind = "claude", hub_name = "idle-one" },
}, { b1 = { 10, 11 }, b2 = { 12 }, b3 = { 13 } }, "inst", 99)
check("names version", nd.version, 1)
check("names b1", { nd.blocks.b1.hub_name, nd.blocks.b1.pids[1], nd.blocks.b1.pids[2] }, { "mgr", 10, 11 })
check("names skips non-agents and not running", { nd.blocks.b2 == nil, nd.blocks.b4 == nil, nd.blocks.b3 ~= nil }, { true, true, true })

-- Names without an environment prefix must survive launches and identify the live process.
do
  local saved = {}
  for k, v in pairs(A) do saved[k] = v end
  local tmp = assert(A.exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
  A.paths = { state = tmp, snap = tmp .. "/panes.json", names = tmp .. "/names.json", prev = tmp .. "/prev.json",
    idle = tmp .. "/idle.json", templates = tmp, last_template = tmp .. "/last.json" }
  A.config = { hub = true, hub_env = false, labelled = {}, services = { labels = {} }, keep_missing = 100 }
  local leaf = { block_id = "b", label = "worker", fg = "amp", pid = 42, cwd = "/tmp/project" }
  local view = { session_id = "s", label = "Project", windows = { { label = "Work", layout = leaf } } }
  local entry = { kind = "amp", revive = { "amp" }, hub_name = "saved-worker", session = "Project", window = "Work" }
  local function snapshot()
    A.write_json(A.paths.snap, { server = "instance", saved_at = os.time(), panes = { b = entry } }, "600")
  end
  snapshot()
  A.snapshot = function() return { view } end
  A.server_id = function() return "instance" end
  A.live_block_ids = function() return { b = true } end
  A.labelled_processes = function() return {}, {} end
  A.labelled_warnings = function() return {} end
  A.watcher = function() end
  A.prefetch_views = function() end
  local env
  A.classify = function()
    return { kind = "amp", revive = { "amp" }, _pids = { 42, 43 }, _env_hub = env }
  end
  A.pane_state = function() return "busy" end
  local function published(name, pids)
    A.write_json(A.paths.names, { version = 1, blocks = { b = { hub_name = name, pids = pids } } }, "600")
  end
  for _, case in ipairs({
    { "missing", nil, {}, "not published" },
    { "wrong pid", "saved-worker", { 99 }, "published for another process" },
    { "wrong name", "other", { 42 }, "published as other" },
    { "foreground", "saved-worker", { 42 }, "ok" },
    { "relaunched child", "saved-worker", { 43 }, "ok" },
  }) do
    if case[2] then published(case[2], case[3]) else os.remove(A.paths.names) end
    check("status publication " .. case[1], A.status().rows[1].state, case[4])
    local warnings = A.verify().warnings
    check("verify publication " .. case[1], case[4] == "ok" and #warnings == 0
      or case[4] ~= "ok" and (warnings[1] or ""):find(case[4], 1, true) ~= nil, true)
  end
  os.remove(A.paths.names)
  env = "saved-worker"
  check("legacy env still works without map", A.status().rows[1].state, "ok")
  env = "from-env"
  check("legacy env mismatch still reported", A.status().rows[1].state, "runs as from-env")
  A.save()
  check("rule zero keeps running env name", A.load_snap().panes.b.hub_name, "from-env")
  env = nil
  snapshot()
  A.pane_state = function() return "idle" end
  leaf.fg = "zsh"
  local typed = {}
  A.type_into = function(_, _, text) typed[#typed + 1] = text; return true end
  A.publish_started = function() end
  for _, enabled in ipairs({ false, true }) do
    A.config.hub_env = enabled
    typed = {}
    local plan = A.revive_plan()
    local prefix = enabled and "HUB_NAME=saved-worker " or ""
    check("revive line hub_env=" .. tostring(enabled), plan.todo[1].line, " " .. prefix .. "amp")
    A.revive(plan, { b = true }, function() end)
    check("start command text hub_env=" .. tostring(enabled), typed, { " " .. prefix .. "amp" })
  end
  A.pane_state = function() return "busy" end
  check("opt-in missing env stays pending", A.status().rows[1].state, "restart pending")
  local pending_warnings = {}
  for _, w in ipairs(A.verify().warnings) do
    if w:find("restart pending", 1, true) then pending_warnings[#pending_warnings + 1] = w end
  end
  check("opt-in pending is not a verify warning", pending_warnings, {})
  A.config.hub = false
  check("disabled hub ignores opt-in", A.hub_prefix(entry), "")
  A.exec({ "rm", "-rf", tmp })
  for k in pairs(A) do A[k] = nil end
  for k, v in pairs(saved) do A[k] = v end
end

-- save: skipped when the server changes during the scan; legacy alive_on ("PID@lstart") still
-- counts as the running server. Uses stubs, a scratch state dir, no Rex calls.
do
  local base = (os.getenv("TMPDIR") or "/tmp"):gsub("/$", "") .. "/rex-agents-unit.XXXXXX"
  local made = assert(A.exec({ "mktemp", "-d", base }))
  assert(made.ok, "unit temp directory")
  local tmp = made.stdout:gsub("%s+$", "")
  local saved = { snap = A.paths.snap, prev = A.paths.prev, names = A.paths.names, snapshot = A.snapshot, server_id = A.server_id,
    legacy = A.legacy_server_id, watcher = A.watcher, state = A.paths.state, idle = A.paths.idle }
  A.paths.state = tmp
  A.paths.snap, A.paths.prev = tmp .. "/panes.json", tmp .. "/panes.prev.json"
  A.paths.names, A.paths.idle = tmp .. "/names.json", tmp .. "/idle.json"
  A.watcher = function() return { label = "test", loaded = true, pid = 123 } end
  local first = A.verify()
  check("verify before first save is informational", { #first.errors, table.concat(first.info, "\n"):find("no save yet", 1, true) ~= nil }, { 0, true })
  check("verify against requires current snapshot", #A.verify(tmp .. "/previous.json").errors > 0, true)
  A.watcher = function() return { label = "test", loaded = false } end
  check("missing snapshot must not hide missing watcher", A.verify().errors[1], "watcher test is not loaded (run rex-agents setup)")
  A.watcher = function() return { label = "test", loaded = true } end
  check("missing snapshot must not hide stopped watcher", #A.verify().errors, 1)
  A.watcher = function() return nil end
  local broken = assert(io.open(A.paths.snap, "w")); broken:write("{broken"); broken:close()
  check("corrupt snapshot is still a problem", #A.verify().errors, 1)
  A.write_json(A.paths.snap, {})
  check("snapshot without panes is still a problem", #A.verify().errors, 1)
  local function idle_view()
    return { { session_id = "s", label = "S", windows = { { label = "W", layout = { block_id = "b1", fg = "zsh" } } } } }
  end
  A.snapshot = idle_view
  A.legacy_server_id = function() return "123@Mon Nov 16" end
  local function setup(alive_on)
    A.write_json(A.paths.snap, { server = alive_on, saved_at = 1, panes = {
      b1 = { kind = "amp", revive = { "amp" }, alive_on = alive_on, seen = os.time() } } })
  end
  local ids
  A.server_id = function() return table.remove(ids, 1) end

  setup("inst-A"); ids = { "inst-A", nil }
  check("save skipped when the server goes away", A.save().skipped ~= nil, true)
  check("previous save kept", A.read_json(A.paths.snap).panes.b1 ~= nil, true)

  setup("inst-A"); ids = { "inst-A", "inst-B" }
  check("save skipped when the server restarts", A.save().skipped ~= nil, true)

  for _, fg in ipairs({ "amp", "editor" }) do
    setup("inst-A"); ids = { "inst-A", "inst-A" }
    A.snapshot = function()
      local v = idle_view()
      v[1].windows[1].layout.fg = fg
      return v
    end
    A.save()
    local retained = A.load_snap().panes.b1
    check("unreadable foreground preserves previous agent: " .. fg, retained and retained.uncertain, true)
    A.snapshot = idle_view
    check("unconfirmed agent not eligible: " .. fg, #A.revive_plan().todo, 0)
  end
  setup("old"); ids = { "new", "new", "new", "new" }
  local scans = 0
  A.snapshot = function()
    scans = scans + 1
    if scans == 1 then A.write_json(A.paths.snap, { generation = 1, server = "new", panes = {} }) end
    return idle_view()
  end
  check("stale scan retries without resurrecting removed agent", { A.save().panes, scans }, { 0, 2 })
  A.snapshot = idle_view

  setup("inst-A"); ids = { "inst-A", "inst-A" }
  check("exited under this server is dropped", A.save().panes, 0)

  setup("123@Mon Nov 16"); ids = { "inst-A", "inst-A" }
  check("legacy alive_on of this server is dropped", A.save().panes, 0)

  setup("999@Sun Nov 15"); ids = { "inst-A", "inst-A" }
  check("legacy alive_on of an older server is kept", A.save().panes, 1)

  -- names.lock: a failed release must not block this process's later saves (its owner is alive,
  -- so the lock never expires), and a retry must never free a lock that is in use.
  -- luacheck: push ignore 122 (os.rename and io.open are replaced to inject failures)
  do
    local lock, real_rename, real_open, real_print = tmp .. "/names.lock", os.rename, io.open, print
    local logs, hub = {}, A.config.hub
    A.config.hub = false -- panes.json is then the last write before the release
    _G.print = function(line)
      if tostring(line):find("names.lock: ", 1, true) then logs[#logs + 1] = tostring(line) else real_print(line) end
    end
    local function sh(...) return A.exec({ ... }).ok end
    local function held() return sh("test", "-e", lock) end
    local function age() assert(sh("touch", "-t", "200001010000", lock)) end
    local function save()
      ids = { "inst-A", "inst-A" }
      return A.save()
    end
    local function rename_fails(from, to)
      if from == lock then return nil, "injected" end
      return real_rename(from, to)
    end
    local real_write, real_exec = A.write_json, rex.exec
    -- Run FN once a save has written panes.json, so only the release sees the injected failure.
    local function after_commit(fn)
      A.write_json = function(path, ...)
        real_write(path, ...)
        if path == A.paths.snap then fn() end
      end
    end
    local function open_fails(path, mode)
      if path == lock .. "/owner.json" and mode == "r" then return nil end
      return real_open(path, mode)
    end

    setup("inst-A")
    check("save leaves no lock", { save().panes, held() }, { 0, false })

    -- What blocked v0.4.1's watcher for days: one failed subprocess or read around the release.
    for _, case in ipairs({ "every subprocess times out", "one read fails" }) do
      setup("inst-A")
      after_commit(function()
        if case == "one read fails" then
          io.open = function(path, mode)
            if path == lock .. "/owner.json" then io.open = real_open; return nil end
            return real_open(path, mode)
          end
        else
          rex.exec = function() return { ok = false, code = -1, timed_out = true, stdout = "", stderr = "" } end
        end
      end)
      local saved_panes = save().panes
      A.write_json, rex.exec, io.open = real_write, real_exec, real_open
      check("release survives: " .. case, { saved_panes, held() }, { 0, false })
      if held() then age() end
      setup("inst-A")
      check("the next save works: " .. case, save().panes, 0)
      sh("rm", "-rf", lock)
    end

    setup("inst-A"); logs = {}
    os.rename = rename_fails
    check("failed rename keeps the save", { save().panes, held() }, { 0, true })
    os.rename = real_rename
    check("failed rename is logged", #logs == 1 and logs[1]:find("expires in 2 minutes", 1, true) ~= nil, true)
    check("failed rename leaves no owner", A.read_file(lock .. "/owner.json"), nil)
    age()
    check("so it expires for any process", { save().panes, held() }, { 0, false })

    local real_remove = os.remove
    local function remove_fails(path)
      if path == lock .. "/owner.json" then return nil, "injected" end
      return real_remove(path)
    end
    for _, case in ipairs({ "rename", "read" }) do
      setup("inst-A"); logs = {}
      if case == "rename" then os.rename, os.remove = rename_fails, remove_fails else io.open = open_fails end
      check("failed release (" .. case .. ") keeps the save", { save().panes, held() }, { 0, true })
      check("failed release (" .. case .. ") is logged", #logs == 1 and logs[1]:find("names.lock: release failed", 1, true) ~= nil, true)
      check("still failing (" .. case .. ") blocks and logs once", { save().skipped ~= nil, #logs }, { true, 1 })
      os.rename, os.remove, io.open = real_rename, real_remove, real_open
      check("next save (" .. case .. ") frees it", { save().panes, held() }, { 0, false })
      check("retry (" .. case .. ") is logged", #logs == 2 and logs[2]:find("released on retry", 1, true) ~= nil, true)
    end

    -- the lock left by a failed release was replaced by a live process's lock
    setup("inst-A")
    os.rename, os.remove = rename_fails, remove_fails
    save()
    os.rename, os.remove = real_rename, real_remove
    local other = A.read_json(lock .. "/owner.json")
    other.nonce = "other"
    A.write_json(lock .. "/owner.json", other, "600")
    local before = A.read_file(lock .. "/owner.json")
    age()
    check("retry leaves another live owner alone", { save().skipped ~= nil, A.read_file(lock .. "/owner.json") == before }, { true, true })
    assert(sh("rm", "-r", lock))
    check("and saving resumes after it", { save().panes, held() }, { 0, false })

    -- a save inside a save's commit: same process, lock in use
    setup("inst-A")
    local inner
    A.write_json = function(path, ...)
      if path == A.paths.snap and not inner then
        inner = {}
        age()
        local held_by = A.read_file(lock .. "/owner.json")
        inner = { save().skipped ~= nil, A.read_file(lock .. "/owner.json") == held_by }
      end
      return real_write(path, ...)
    end
    local outer = save()
    A.write_json = real_write
    check("a lock in use by this process is not taken, however old", inner, { true, true })
    check("the outer save completes", { outer.panes, held() }, { 0, false })

    -- v0.4.1 could die with only its temp file in the lock
    setup("inst-A")
    assert(sh("mkdir", lock) and sh("touch", lock .. "/owner.json.tmp-1-2"))
    check("a new ownerless lock is respected", save().skipped ~= nil, true)
    age()
    check("an abandoned one with a temp file expires", { save().panes, held() }, { 0, false })
    check("its contents are kept aside", sh("/bin/sh", "-c", 'test -e "$1".stale-*/owner.json.tmp-1-2', "sh", lock), true)

    -- a crash can leave owner.json empty
    setup("inst-A")
    assert(sh("mkdir", lock) and sh("touch", lock .. "/owner.json"))
    age()
    check("an empty owner file expires", { save().panes, held() }, { 0, false })

    -- another process replaces a dead lock between this one's checks and its move
    for _, case in ipairs({ "owned", "ownerless" }) do
      setup("inst-A")
      assert(sh("mkdir", lock))
      if case == "owned" then real_write(lock .. "/owner.json", { pid = 999999, started = "gone" }, "600") end
      age()
      rex.exec = function(argv, opts)
        if argv[1] == "/bin/zsh" then
          rex.exec = real_exec
          assert(sh("rm", "-r", lock) and sh("mkdir", lock))
          if case == "owned" then real_write(lock .. "/owner.json", { pid = 1, started = "live" }, "600") end
        end
        return real_exec(argv, opts)
      end
      check("a lock replaced meanwhile is left alone: " .. case, { save().skipped ~= nil, held() }, { true, true })
      rex.exec = real_exec
      assert(sh("rm", "-r", lock))
    end

    -- only one process at a time may clear a dead lock
    local unpack_all = rawget(table, "unpack") or unpack -- Rex and the standalone runner differ
    setup("inst-A")
    assert(sh("mkdir", lock)); age()
    rex.exec = function(argv, opts)
      if argv[1] ~= "/bin/zsh" then return real_exec(argv, opts) end
      local script = 'zmodload zsh/system; : >>| "$1"; zsystem flock "$1"; shift; "$@"'
      return real_exec({ "/bin/zsh", "-fc", script, "guard", tmp .. "/reclaim.guard", unpack_all(argv) }, opts)
    end
    check("a guarded lock is left alone", { save().skipped ~= nil, held() }, { true, true })
    rex.exec = real_exec
    check("and cleared once the guard is free", { save().panes, held() }, { 0, false })

    -- the Mac sleeps between creating the lock and recording its owner
    setup("inst-A")
    local real_time, slept = os.time, 0
    rex.exec = function(argv, opts)
      if argv[1] == "mkdir" and argv[2] == lock then slept = 300 end
      return real_exec(argv, opts)
    end
    os.time = function(...) return real_time(...) + slept end
    local late = save()
    os.time, rex.exec = real_time, real_exec
    check("no owner is recorded after a long sleep", { late.skipped ~= nil, A.read_file(lock .. "/owner.json") }, { true, nil })
    assert(sh("rmdir", lock))

    check("no staged or released leftovers", sh("/bin/sh", "-c", 'ls "$(dirname "$1")" | grep -E "names.lock.(owner|released)-"', "sh", lock), false)
    _G.print, A.config.hub = real_print, hub
  end
  -- luacheck: pop

  -- verify: an old save is a problem when a watcher should be saving
  local live_ids, stub_id = A.live_block_ids, A.server_id
  A.live_block_ids = function() return {} end
  A.server_id = function() return "inst-A" end
  for _, case in ipairs({ { 700, true, 1, 0 }, { 400, true, 0, 1 }, { 10, true, 0, 0 }, { 700, false, 0, 1 } }) do
    A.watcher = function() return case[2] and { label = "test", loaded = true, pid = 123 } or nil end
    A.write_json(A.paths.snap, { server = "inst-A", saved_at = os.time() - case[1], panes = {} })
    local r, old = A.verify(), { 0, 0 }
    for _, e in ipairs(r.errors) do if e:find("last save was", 1, true) then old[1] = old[1] + 1 end end
    for _, e in ipairs(r.warnings) do if e:find("last save was", 1, true) then old[2] = old[2] + 1 end end
    check(string.format("verify: save %d s old, watcher %s", case[1], tostring(case[2])), old, { case[3], case[4] })
  end
  A.watcher = function() return { label = "test", loaded = true, pid = 123 } end
  A.write_json(A.paths.snap, { server = "inst-A", saved_at = 1, panes = {} })
  check("verify: an old save is an error", #A.verify().errors, 1)
  A.note_idle()
  check("verify: no error when the watcher had nothing to save until now", #A.verify().errors, 0)
  A.write_json(A.paths.idle, { at = os.time(), server = "inst-B" })
  check("verify: an idle watcher on another server is no excuse", #A.verify().errors, 1)
  assert(os.remove(A.paths.idle))
  A.snapshot = function() return {} end
  check("verify: an old save without open sessions is no error", #A.verify().errors, 0)
  A.live_block_ids, A.server_id = live_ids, stub_id

  check("same_server plain", A.same_server("x", "x", {}), true)
  check("same_server other uuid", A.same_server("y", "x", {}), false)
  check("same_server nil", A.same_server(nil, "x", {}), false)

  local labelled = A.config.labelled
  A.config.labelled = { probe = { cmd = { "wrapper" }, running = { socket = tmp .. "/missing.sock" } } }
  check("socket override does not fall back to matching argv", A.labelled_running("probe", { probe = { 123 } }, {}, {}), nil)
  A.config.labelled.probe.running.socket = A.paths.snap
  check("existing regular file is not a running socket", A.labelled_running("probe"), nil)
  A.config.labelled = labelled

  A.paths.snap, A.paths.prev = saved.snap, saved.prev
  A.paths.names, A.paths.idle = saved.names, saved.idle
  A.paths.state = saved.state
  A.snapshot, A.server_id, A.legacy_server_id = saved.snapshot, saved.server_id, saved.legacy
  A.watcher = saved.watcher
  A.exec({ "rm", "-rf", tmp })
end

-- Native observations must not turn an empty/failed read into permission to relaunch Claude.
do
  local saved = {}
  for k, v in pairs(A) do saved[k] = v end
  local tmp = assert(A.exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
  A.paths = { state = tmp, snap = tmp .. "/panes.json", prev = tmp .. "/prev.json", names = tmp .. "/names.json" }
  A.config = { hub = false, labelled = {}, services = { labels = {} }, keep_missing = 100 }
  local server, running, kind = "one", true, "claude"
  local process = { foreground = { pid = 42, name = "claude-version" } }
  local record = { owner = { pid = 42, name = "claude-version" }, program = "claude", reported_at = "today",
    source = "detected", program_path = "/bin/claude",
    chosen = true, trusted = true, rule = "claude", command = { "claude", "secret-that-must-not-be-copied" } }
  local response, failure = { records = { record } }, nil
  A.block_call = function(_, method)
    if method == "process" then return process end
    return response, failure
  end
  local leaf = { block_id = "b", label = "worker", fg = "claude-version", pid = 42 }
  A.snapshot = function()
    leaf.native, leaf.process = nil, process
    return { { session_id = "s", label = "Project", windows = { { label = "Agents", layout = leaf } } } }
  end
  A.classify = function() if running then return { kind = kind, fresh = { kind }, revive = { kind, "--resume", "exact-id" } } end end
  A.server_id = function() return server end
  A.pane_state = function() return running and "busy" or "idle" end
  A.labelled_processes = function() return {}, {} end
  A.labelled_warnings = function() return {} end
  A.watcher = function() end
  A.save()
  check("native source does not replace legacy command", A.load_snap().panes.b.revive, { "claude", "--resume", "exact-id" })
  check("native metadata contains no reported command", A.read_file(A.paths.snap):find("secret-that-must-not-be-copied", 1, true), nil)
  check("native status shows live trust", A.status().rows[1].native.record.trusted, true)
  local meta = A.status().rows[1].native.record
  check("native status retains program identity", { meta.source, meta.program_path }, { "detected", "/bin/claude" })
  response, failure = nil, "timeout"
  A.save()
  check("API failure preserves positive evidence", { A.load_snap().panes.b.native.state, A.load_snap().panes.b.native.record.owner.pid },
    { "unavailable", 42 })
  running, leaf.fg, leaf.pid = false, "editor", 77
  process = { foreground = { pid = 77, name = "editor" } }
  A.save()
  check("temporary tool keeps the original native owner", A.load_snap().panes.b.native.record.owner.pid, 42)
  running, server, leaf.fg, leaf.pid = false, "two", "zsh", 99
  process = { foreground = { pid = 99, name = "zsh" } }
  A.save()
  check("restored shell API failure preserves historical evidence", A.load_snap().panes.b.native.record.owner.pid, 42)
  leaf.fg, leaf.pid = "sleep", 100
  process = { foreground = { pid = 100, name = "sleep" } }
  A.save()
  check("unknown startup child does not erase historical evidence", A.load_snap().panes.b.native.record.owner.pid, 42)
  leaf.fg, leaf.pid = "zsh", 99
  process = { foreground = { pid = 99, name = "zsh" } }
  response, failure = { records = {} }, nil
  A.save()
  check("restart empty read preserves historical evidence", A.load_snap().panes.b.native.record.owner.pid, 42)
  check("native-owned pane excluded from revive and notice count", #A.revive_plan().todo, 0)
  check("idle status explains native block", A.status().rows[1].recovery_blocked ~= nil, true)
  check("withheld pane prints its resume command", A.revive_plan().skipped[1].command, "claude --resume exact-id")
  check("status shows the withheld pane's resume command", A.status().rows[1].resume_command, "claude --resume exact-id")
  response, failure = nil, 'method not found: "program_resume_records" (status=404 code=method_not_found)'
  A.save()
  check("downgrade does not silently revive native-owned pane", #A.revive_plan().todo, 0)
  running, leaf.fg, leaf.pid = true, "claude-version", 777
  process = { foreground = { pid = 777, name = "claude-version" } }
  A.save(); A.save()
  check("replacement agent drops pre-restart native evidence", A.load_snap().panes.b.native.record, nil)
  running, server, leaf.fg, leaf.pid = false, "three", "zsh", 99
  process = { foreground = { pid = 99, name = "zsh" } }
  check("replacement conversation can recover on legacy server", #A.revive_plan().todo, 1)
  -- An old snapshot has no native field. Only a definitive unsupported method permits fallback.
  local function legacy()
    A.write_json(A.paths.snap, { server = "one", panes = { b = {
      kind = "claude", revive = { "claude", "--resume", "exact-id" }, alive_on = "one" } } })
  end
  legacy()
  local plan = A.revive_plan()
  check("legacy server keeps Claude recovery", #plan.todo, 1)
  local launched = {}
  A.start_command = function(_, _, line) launched[#launched + 1] = line; return true end
  A.revive(plan, { b = true }, function() end)
  check("legacy Claude executes", #launched, 1)
  check("legacy plan has no withheld command", #plan.skipped, 0)
  -- The printed command is the line Revive would type: cd, HUB_NAME and the rejoin prompt included.
  A.config.hub, A.config.hub_env, A.config.resume_prompt = true, true, "rejoin the hub"
  A.write_json(A.paths.snap, { server = "one", panes = { b = { kind = "claude", alive_on = "one",
    revive = { "claude", "--resume", "11111111-2222-3333-4444-555555555555" }, cwd = "/tmp/a b", hub_name = "worker-1" } } })
  local typed = A.revive_plan().todo[1].line
  check("manual command matches the typed line", " " .. A.manual_command(A.load_snap().panes.b), typed)
  check("manual command keeps cd and HUB_NAME", { typed:find(" cd '/tmp/a b' && ", 1, true) == 1,
    typed:find("HUB_NAME=worker-1 claude", 1, true) ~= nil }, { true, true })
  A.config.hub, A.config.hub_env, A.config.resume_prompt = false, nil, nil
  legacy()
  for _, case in ipairs({ "empty", "timeout", "malformed" }) do
    response, failure = case == "empty" and { records = {} } or case == "malformed" and { records = { bogus = true } } or nil, "timeout"
    launched = {}
    A.revive(plan, { b = true }, function() end)
    check("stale selection cannot bypass " .. case, #launched, 0)
    check("ordinary picker excludes " .. case, #A.revive_plan().todo, 0)
  end
  local reported = {}
  A.revive(plan, { b = true }, function(l) reported[#reported + 1] = l end)
  check("stale selection prints the command instead of typing it",
    { #launched, reported[#reported] }, { 0, "  run it yourself: claude --resume exact-id" })
  A.block_call = function(_, method) if method == "process" then return process end; return response, failure end
  running, leaf.fg, leaf.pid = true, "claude-version", 42
  process = { foreground = { pid = 42, name = "claude-version" } }
  for _, owner in ipairs({ { pid = 43, name = "claude-version" }, { pid = 42, name = "different" } }) do
    record.owner = owner
    response, failure = { records = { record } }, nil
    legacy(); A.save()
    check("stale PID/name does not become native evidence", A.load_snap().panes.b.native.record, nil)
  end
  record.owner, record.trusted = { pid = 42, name = "claude-version" }, false
  response = { records = { record } }
  A.save()
  check("untrusted report is retained too", A.load_snap().panes.b.native.record.trusted, false)
  local child, child_name = 43, "claude-child"
  local original_exec = rex.exec
  rex.exec = function(argv, opts)
    if argv[1] == "ps" and argv[5] == "comm=" then return { ok = true, stdout = child_name .. "\n" } end
    return original_exec(argv, opts)
  end
  A.argv = function() return { "claude" } end
  A.claude_child = function() return child end
  record.owner = { pid = 43, name = "claude-child" }
  legacy(); A.save()
  check("relaunched child native report is observed", A.load_snap().panes.b.native.record ~= nil, true)
  response = nil
  A.save()
  check("child evidence survives API failure on same foreground", A.load_snap().panes.b.native.record ~= nil, true)
  for _, mismatch in ipairs({ "pid", "name" }) do
    child, child_name = mismatch == "pid" and 44 or 43, mismatch == "name" and "other" or "claude-child"
    response = { records = { record } }
    legacy(); A.save()
    check("unrelated child report rejected: " .. mismatch, A.load_snap().panes.b.native.record, nil)
  end
  rex.exec, A.argv, A.claude_child = original_exec, saved.argv, saved.claude_child
  record.owner = { pid = 42, name = "claude-version" }
  A.save()
  running, leaf.fg, leaf.pid, response = false, "zsh", 99, { records = {} }
  A.save()
  check("observed exit clears native evidence with entry", A.load_snap().panes.b, nil)
  running, kind, leaf.fg, leaf.pid = true, "amp", "amp", 52
  A.save()
  running, server, leaf.fg = false, "three", "zsh"
  plan = A.revive_plan()
  check("Amp without reporting remains eligible", #plan.todo, 1)
  launched = {}
  A.revive(plan, { b = true }, function() end)
  check("Amp fallback executes", #launched, 1)
  -- A native service in one pane must veto the whole-session action, not just its own row.
  A.config.services = { action = "test_services", labels = { worker = true, sibling = true } }
  local snapshot = A.snapshot
  A.view = function(sid)
    if sid ~= "s" then return nil end
    return { session_id = sid, windows = { { layout = { before = {
      block_id = "b", label = "worker", native = { state = "reported", record = record } },
      after = { block_id = "idle", label = "sibling", fg = "zsh" } } } } }
  end
  A.snapshot = function() return { A.view("s") } end
  A.write_json(A.paths.snap, { panes = { idle = { kind = "services" } } })
  plan = A.revive_plan()
  check("native service blocks idle sibling and notice count", { #plan.services, plan.service_panes, #plan.skipped }, { 0, 0, 1 })
  check("session-wide service veto has no per-pane command", plan.skipped[1].command, nil)
  local result, reason = A.run_services("s")
  check("service execution rechecks native conflict", { result == nil, reason:find("session-wide services blocked", 1, true) ~= nil },
    { true, true })
  result, reason = A.run_services("gone")
  check("services cannot start without the target view", { result == nil, reason },
    { true, "session-wide services blocked: cannot inspect session" })
  A.view = function() return { session_id = "s", windows = { { layout = {
    block_id = "idle", fg = "zsh", native = { state = "unavailable" } } } } } end
  result, reason = A.run_services("s")
  check("services cannot start when native records are unreadable", { result == nil, reason },
    { true, "session-wide services blocked: idle: native resume records unavailable" })
  A.view = saved.view
  A.snapshot = snapshot
  running, kind, server, leaf.fg, leaf.pid = true, "services", "service-old", "claude-version", 42
  process, response = { foreground = { pid = 42, name = "claude-version" } }, { records = { record } }
  A.save()
  server, leaf.fg, leaf.pid, response = "service-new", "zsh", 99, { records = {} }
  A.save(); A.save()
  check("repeated service saves cannot erase pre-restart native evidence", #A.revive_plan().services, 0)
  check("native evidence retains its observation server", A.load_snap().panes.b.native.observed_on, "service-old")
  leaf.fg, leaf.pid = "sleep", 100
  A.save()
  check("service startup child does not erase historical evidence", A.load_snap().panes.b.native.record.owner.pid, 42)
  -- Publication must not carry another kind's ownership, even with matching process identity.
  A.config.hub = true
  kind, leaf.fg, leaf.pid = "amp", "amp", 777
  process, response = { foreground = { pid = 777, name = "amp" } }, { records = {} }
  A.prefetch = function() end
  A.raw_view = function() return { label = "Project", windows = {} } end
  A.classify = function() return { kind = kind, revive = { kind }, _pids = { 777 } } end
  local original_block = rex.block
  rex.block = { call = function(_, method) if method == "process" then return process end; return {} end }
  A.write_json(A.paths.snap, { panes = { b = { kind = "claude", alive_on = server,
    native = { record = record, observed_on = server, observed_process = { pid = 777, name = "amp" } } } } })
  check("replacement publication succeeds", A.publish_started("s", "b", "replacement"), nil)
  check("published Amp does not inherit native Claude evidence", A.load_snap().panes.b.native.record, nil)
  rex.block = original_block
  A.config.hub = false
  legacy()
  A.block_call = function() error("disconnected") end
  check("throwing API cannot enable Claude recovery", #A.revive_plan().todo, 0)
  A.exec({ "rm", "-rf", tmp })
  for k in pairs(A) do A[k] = nil end
  for k, v in pairs(saved) do A[k] = v end
end

-- A Claude pane last seen running on a server without program_resume_records (preview.24 or older)
-- has no record any later server could restore. After an upgrade Revive may bring it back, but
-- only once the new server reads an empty list for the pane and nothing was ever reported.
do
  local saved = {}
  for k, v in pairs(A) do saved[k] = v end
  local tmp = assert(A.exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
  A.paths = { state = tmp, snap = tmp .. "/panes.json", prev = tmp .. "/prev.json", names = tmp .. "/names.json" }
  A.config = { hub = false, labelled = {}, services = { labels = {} }, keep_missing = 100 }
  local unsupported = 'method not found: "program_resume_records" (status=404 code=method_not_found)'
  local server, running, response, failure = "old", true, nil, unsupported
  local process = { foreground = { pid = 42, name = "claude" } }
  A.block_call = function(_, method)
    if method == "process" then return process end
    return response, failure
  end
  local leaf = { block_id = "b", label = "worker", fg = "claude", pid = 42 }
  A.snapshot = function()
    leaf.native, leaf.process = nil, process
    return { { session_id = "s", label = "Project", windows = { { label = "Agents", layout = leaf } } } }
  end
  A.classify = function()
    if running then return { kind = "claude", fresh = { "claude" }, revive = { "claude", "--resume", "exact-id" } } end
  end
  A.server_id = function() return server end
  A.pane_state = function() return running and "busy" or "idle" end
  A.labelled_processes = function() return {}, {} end
  A.labelled_warnings = function() return {} end
  A.watcher = function() end
  local launched = {}
  A.start_command = function(_, _, line) launched[#launched + 1] = line; return true end
  local function run_on(name, r, f)
    running, server, leaf.fg, leaf.pid, response, failure = true, name, "claude", 42, r, f
    process = { foreground = { pid = 42, name = "claude" } }
  end
  local function idle_on(name, r, f)
    running, server, leaf.fg, leaf.pid, response, failure = false, name, "zsh", 99, r, f
    process = { foreground = { pid = 99, name = "zsh" } }
  end
  local function alive_state() return A.load_snap().panes.b.native.alive_state end

  run_on("old", nil, unsupported); A.save()
  check("running agent records its server's native support", alive_state(), "unsupported")
  failure = "timeout"; A.save()
  check("failed read while running keeps that server's answer", alive_state(), "unsupported")
  idle_on("new", { records = {} }, nil); A.save(); A.save()
  check("idle saves under a newer server keep where the agent last ran", alive_state(), "unsupported")
  check("current observation is still the new server's", A.load_snap().panes.b.native.state, "no_record")
  local plan = A.revive_plan()
  check("Claude from a pre-native server is eligible after upgrade", { #plan.todo, #plan.skipped }, { 1, 0 })
  local row = A.status().rows[1]
  check("status does not withhold it and says why", { row.recovery_blocked, row.pre_native, row.resume_command }, { nil, true, nil })
  launched = {}
  A.revive(plan, { b = true }, function() end)
  check("pre-native Claude executes", #launched, 1)

  response = { records = { { program = "claude", reported_at = "today", owner = { name = "other", pid = 123 } } } }
  check("unmatched owner is not an empty list", { A.native_resume("s", "b").state, #A.revive_plan().todo }, { "unmatched", 0 })
  local snapshot = A.load_snap()
  A.config.agy = false
  A.write_json(A.paths.snap, { panes = { b = { kind = "agy", revive = { "agy", "--conversation", "id" } } } })
  response = { records = {} }
  check("disabled agy stays out of revive even if saved", #A.revive_plan().todo, 0)
  A.write_json(A.paths.snap, snapshot)
  A.config.agy = nil

  response, failure = nil, "timeout"
  check("unreadable records still withhold it", #A.revive_plan().todo, 0)
  launched = {}
  A.revive(plan, { b = true }, function() end)
  check("stale selection rechecks an unreadable list", #launched, 0)
  check("a current report still withholds it", A.native_recovery_reason(A.load_snap().panes.b,
    { state = "reported", record = { owner = { pid = 99, name = "zsh" } } }) ~= nil, true)

  response, failure = { records = {} }, nil
  A.config.revive_pre_native_claude = false
  check("revive_pre_native_claude = false withholds it", #A.revive_plan().todo, 0)
  check("disabled fallback prints the command instead", A.status().rows[1].resume_command, "claude --resume exact-id")
  A.config.revive_pre_native_claude = nil

  -- An agent that last ran on a native server stays Rex's, even if the next read is empty.
  run_on("new", { records = {} }, nil); A.save()
  check("agent on a native server records it", alive_state(), "no_record")
  idle_on("newer", { records = {} }, nil); A.save()
  check("native-to-native restart keeps Claude withheld", #A.revive_plan().todo, 0)

  -- A v0.3.0 save has no alive_state; state is that server's answer if written under alive_on.
  A.write_json(A.paths.snap, { server = "old", panes = { b = { kind = "claude", revive = { "claude", "--resume", "exact-id" },
    alive_on = "old", native = { state = "unsupported" } } } })
  idle_on("new", { records = {} }, nil); A.save()
  check("first save after upgrade migrates a v0.3.0 entry", alive_state(), "unsupported")
  check("migrated entry is eligible", #A.revive_plan().todo, 1)
  -- Once a v0.3.0 save under the new server overwrote state, the evidence is gone.
  A.write_json(A.paths.snap, { server = "new", panes = { b = { kind = "claude", revive = { "claude", "--resume", "exact-id" },
    alive_on = "old", native = { state = "no_record" } } } })
  A.save()
  check("overwritten v0.3.0 evidence is not guessed", { alive_state(), #A.revive_plan().todo }, { nil, 0 })

  A.exec({ "rm", "-rf", tmp })
  for k in pairs(A) do A[k] = nil end
  for k, v in pairs(saved) do A[k] = v end
end

-- Selection is an allowlist, never an implicit "all"; order is independent of picker order.
do
  local plan = { todo = {
    { bid = "a", sid = "s", e = { session = "App", window = "Code", label = "worker", kind = "claude", cwd = os.getenv("HOME") .. "/app" },
      argv = { "claude" }, line = "claude" },
    { bid = "l", sid = "s", e = { session = "App", window = "Tools", kind = "labelled" },
      argv = { "db" }, line = "db", labelled = "db" },
    { bid = "b", sid = "s", e = { kind = "amp" }, argv = { "amp" }, line = "amp" },
  }, services = { "s", "other" }, service_entries = { s = { session = "App", cwd = "/tmp/app" } } }
  local items = A.revive_items(plan)
  check("native agent row", { items[1].id, items[1].title, items[1].subtitle, items[1].detail, items[1].selected },
    { "a", "App › worker", "~/app", "claude", true })
  check("native service group", { items[4].id, items[4].title, items[4].detail },
    { "services:s", "App › services (whole session)", "service" })
  local start, services, calls = A.start_command, A.run_services, {}
  local native, load_snap = A.native_resume, A.load_snap
  A.native_resume = function() return { state = "unsupported" } end
  A.load_snap = function() return { panes = {} } end
  A.start_command = function(_, bid) calls[#calls + 1] = bid; return true end
  A.run_services = function(sid) calls[#calls + 1] = "services:" .. sid; return "ok" end
  A.revive(plan, A.revive_selection(plan, "a,services:s,l,unknown"), function() end)
  check("only selected programs in dependency order", calls, { "l", "services:s", "a" })
  calls = {}
  A.revive(plan, A.revive_selection(plan, ""), function() end)
  check("empty only does nothing", calls, {})
  A.revive(plan, A.revive_selection(plan, "unknown"), function() end)
  check("unknown only does nothing", calls, {})
  A.start_command, A.run_services = start, services
  A.native_resume, A.load_snap = native, load_snap
  check("agent command with env", A.agent_command("HUB_NAME=worker /tmp/bin/claude --model sonnet"), true)
  check("viewer is not an agent command", A.agent_command("tail claude"), false)
  check("agent program by path", A.agent_program("/Users/x/.amp/bin/amp"), true)
  check("agent program by name", A.agent_program("claude"), true)
  check("other program is not an agent", A.agent_program("zsh"), false)
  check("missing program is not an agent", A.agent_program(nil), false)
end

-- Exercise the registered actions, not just a reason classifier. A cancelled prompt must
-- neither spawn a fallback terminal nor execute the confirmed action.
do
  local saved, original = {}, {}
  for k, v in pairs(A) do saved[k] = v end
  for k, v in pairs(rex) do original[k] = v end
  local actions, panes, writes, closed, asked, saves = {}, {}, {}, 0, {}, 0
  rex.action = function(action) actions[action.name] = action.run end
  rex.bind = function() end
  rex.session = { new_layer = function(spec) panes[#panes + 1] = spec.layout.block.options.command; return {} end }
  A.save = function() saves = saves + 1 end
  A.revive_plan = function() return { todo = { { bid = "b", e = { kind = "amp" } } }, services = {} } end
  A.template_names = function() return { "demo", "other" } end
  A.load_template = function()
    return { windows = { {}, {} }, saved_at = "2026-11-30 17:05" }
  end
  A.view = function() return { label = "Demo", windows = { { window_id = "w", label = "Work" } } } end
  A.template_save = function(_, name) writes[#writes + 1] = name or "Demo"; return { saved = "demo.json", windows = 1, name = name or "Demo" } end
  A.busy_claude = function() return {} end
  rex.call = function(method) assert(method == "session.destroy"); closed = closed + 1; return {} end
  require("rex-agents.actions"){ bin = "/test/rex-agents" }
  local ctx = { session_id = "s", window_id = "w" }
  for _, reason in ipairs({ "missing", "unsupported", "no_client", "busy", "failed", "cancelled", "timeout" }) do
    local function reject() return nil, reason, "test detail" end
    rex.ui = reason ~= "missing" and { pick = reject, input = reject } or nil
    panes, writes = {}, {}
    actions.revive_agents(ctx)
    actions.open_project(ctx)
    actions.park_session(ctx)
    actions.save_session_template(ctx, {})
    local cancelled = reason == "cancelled" or reason == "timeout"
    check("fallback terminal count: " .. reason, #panes, cancelled and 0 or 3)
    -- Without rex.ui, park goes straight to the floating CLI (which saves there), as in v0.1.
    local expected = (cancelled or reason == "missing") and 1 or 2
    check("cancelled park still saved; cancelled input did not: " .. reason, #writes, expected)
    check("fallback/cancel never closes", closed, 0)
  end
  local answers = { {} }
  local function answer(fields) asked[#asked + 1] = fields; return table.remove(answers, 1) end
  rex.ui = { pick = answer, input = answer }
  panes = {}
  actions.revive_agents(ctx)
  check("confirmed empty native selection", #panes, 0)
  answers = { { "b" } }
  actions.revive_agents(ctx)
  check("native selection runs noninteractive CLI", panes[1], { "/test/rex-agents", "revive", "--only", "b", "--linger" })
  check("native revive never waits for a full save", saves, 0)
  local eligible_plan = A.revive_plan
  A.revive_plan = function()
    local plan = eligible_plan()
    plan.skipped = { { bid = "withheld", location = "Demo › Work", label = "shell", summary = "Rex handles Claude recovery",
      reason = "private-path", command = "private-argv" } }
    return plan
  end
  answers, asked = { {} }, {}
  actions.revive_agents(ctx)
  check("mixed picker explains withheld panes", asked[1].title,
    "Bring back saved programs (1 withheld; see rex-agents status)")
  check("withheld pane cannot be selected", #asked[1].items, 1)
  answers, asked = { "withheld" }, {}
  actions.explain_withheld(ctx)
  local payload = rex.json.encode(asked[1])
  check("diagnostic shows only the public reason; selection cannot start a program",
    { asked[1].items[1].title, asked[1].items[1].subtitle, payload:find("private-", 1, true) ~= nil, #panes },
    { "Demo › Work", "Rex handles Claude recovery", false, 1 })
  A.revive_plan = eligible_plan
  answers, asked = { "demo", "fresh" }, {}
  local scans = 0
  A.closed_conversations = function() scans = scans + 1; return {} end
  actions.open_project(ctx)
  check("one session scan for two dated templates", scans, 1)
  check("template picker shows count and saved time", { asked[1].items[1].detail, asked[1].items[1].subtitle },
    { "2 tabs", "Saved 2026-11-30 17:05" })
  check("fresh mode passed to CLI", panes[2], { "/test/rex-agents", "template-open", "demo", "--linger", "--fresh" })
  answers = { "close" }
  actions.park_session(ctx)
  check("confirmed park closes", closed, 1)
  -- One busy conversation both before and after, but not the same one. A count or cwd
  -- comparison would destroy the session without acknowledging the new work.
  local conversation = "first"
  A.busy_claude = saved.busy_claude
  A.view = function() return { label = "Demo", windows = { { window_id = "w", label = "Work",
    layout = { block_id = "b", fg = "claude", pid = 7 } } } } end
  A.prefetch_views = function() end
  A.argv = function() return { "claude" } end
  A.claude_session_of = function() return { cwd = "/same", sessionId = conversation, status = "busy" } end
  asked = {}
  rex.ui.pick = function(fields)
    asked[#asked + 1] = fields
    conversation = "second"
    return #asked == 1 and "close" or "ok"
  end
  actions.park_session(ctx)
  check("busy close is explicit and refuses a changed conversation", { asked[1].items[1].id, asked[1].items[2].title,
    closed, #asked }, { "keep", "Stop Claude turn and close", 1, 2 })
  asked = {}
  actions.park_session(ctx)
  check("same acknowledged conversation can close", closed, 2)
  -- The prompt can outlive a foreground change. A shell can have a suspended job.
  local live_pid = assert(tonumber(A.exec({ "/bin/sh", "-c", "echo $PPID" }).stdout))
  local exited_pid = assert(tonumber(A.exec({ "/bin/sh", "-c", "echo $$" }).stdout))
  for _, case in ipairs({
    { "busy", live_pid, 0 }, { "lookup interrupted", live_pid, 0 }, { "exited", exited_pid, 1 },
  }) do
    local leaf = { block_id = "b", fg = "claude", pid = case[2] }
    A.view = function() return { label = "Demo", windows = { { label = "Work", window_id = "w", layout = leaf } } } end
    rex.ui.pick = function(fields)
      if #fields.items == 1 then return "ok" end
      leaf = { block_id = "b", fg = "zsh", pid = 8 }
      return "close"
    end
    rex.exec = function(argv, opts)
      if case[1] == "lookup interrupted" and argv[1] == "/bin/ps" then
        return { ok = false, code = -1, timed_out = true, stdout = "", stderr = "" }
      end
      return original.exec(argv, opts)
    end
    local prior = closed
    actions.park_session(ctx)
    check("park rechecks saved Claude behind shell: " .. case[1], closed - prior, case[3])
  end
  rex.exec = original.exec
  answers, asked, writes = { "My tab" }, {}, {}
  actions.save_tab_template(ctx, {})
  check("input prefilled from tab", asked[1].value, "Work")
  check("input names template", writes, { "My tab" })
  actions.save_session_template(ctx, { name = "explicit" })
  check("explicit name bypasses prompt", #asked, 1)

  -- Keep the real template writer: assert the saved file, not just a call argument.
  local tmp = assert(A.exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
  local templates = A.paths.templates
  A.paths.templates = tmp
  A.template_save = saved.template_save
  A.prefetch_views = function() end
  A.load_snap = function() return { panes = {} } end
  A.live_hub_names = function() return {} end
  local function view(label, cwd)
    return { label = "Demo", windows = { { window_id = "w", label = label,
      layout = { block_id = "b", cwd = cwd, fg = "zsh" } } } }
  end
  local current
  A.view = function() return current end
  local prior = closed
  for _, change in ipairs({ "new pane", "new foreground program" }) do
    current = view("Work", "/project")
    rex.ui.pick = function(fields)
      if #fields.items == 1 then return "ok" end
      current = view("Work", "/project")
      local leaf = current.windows[1].layout
      if change == "new pane" then leaf.block_id = "new" else leaf.fg, leaf.pid = "editor", 42 end
      return "close"
    end
    actions.park_session(ctx)
    check("park keeps session for " .. change .. " after save", closed, prior)
  end
  current = view("Work", "/project")
  current.windows[2] = { window_id = "w2", label = "Website", layout = { block_id = "b2", cwd = "/website", fg = "zsh" } }
  answers, asked = { "Project", "One tab" }, {}
  actions.save_session_template(ctx, {})
  actions.save_tab_template(ctx, {})
  check("session prompt counts all tabs", asked[1].title, "Save session as template (2 tabs)")
  check("tab prompt stays scoped to the current tab", asked[2].title, "Save tab as template")
  check("session saves both tabs", #A.read_json(A.template_path("Project")).windows, 2)
  check("tab saves only the current tab", #A.read_json(A.template_path("One tab")).windows, 1)
  local path, hub = A.template_path("Project"), A.config.hub
  A.config.hub = true
  local old = A.read_json(path)
  for i, w in ipairs(old.windows) do
    current.windows[i].layout.label = "logs"
    w.layout.block = { label = "logs", cmd = "tail " .. w.label, hub_name = "log" .. i, hold = i == 1 }
  end
  A.write_json(path, old)
  current.windows[1], current.windows[2] = current.windows[2], current.windows[1]
  actions.save_session_template(ctx, { name = "Project" })
  local wins = A.read_json(path).windows
  local web, work = wins[1].layout.block, wins[2].layout.block
  check("reordered tabs keep their own logs commands and names", { web.cmd, web.hub_name, web.hold, work.cmd, work.hub_name, work.hold },
    { "tail Website", "log2", nil, "tail Work", "log1", true })
  local prior_text = A.read_file(path)
  rex.ui.pick, answers, asked = answer, { "keep", "replace" }, {}
  actions.save_tab_template(ctx, { name = "Project" })
  check("tab replacement explains scope", asked[1].items[2].title, "Replace 2 tabs with 1 tab")
  check("decline keeps the session", A.read_file(path), prior_text)
  actions.save_tab_template(ctx, { name = "Project" })
  check("approve saves one tab with previous session backed up", { #A.read_json(path).windows, A.read_file(path .. ".bak") },
    { 1, prior_text })
  current.windows[2].layout = { direction = "horizontal", before = current.windows[2].layout,
    after = { block_id = "b3", label = "logs", cwd = "/second", fg = "zsh" } }
  actions.save_tab_template(ctx, { name = "Project" })
  local split = A.read_json(path).windows[1].layout.split
  check("ambiguous labels within one tab don't inherit commands", { split.before.block.cmd, split.after.block.cmd }, {})
  rex.ui.pick = function()
    A.write_json(path, { name = "Project", scope = "session", windows = wins, edited = true })
    return "replace"
  end
  local confirmed = pcall(actions.save_session_template, ctx, { name = "Project" })
  check("stale confirmation cannot overwrite a concurrent edit", { confirmed, A.read_json(path).edited }, { false, true })
  A.config.hub = hub
  for _, action in ipairs({ "save_session_template", "save_tab_template" }) do
    current = view("Before", "/before")
    rex.ui.input = function(fields)
      if action == "save_session_template" then check("singular session prompt", fields.title, "Save session as template (1 tab)") end
      current = view("After", "/after")
      return action
    end
    actions[action](ctx, {})
    local written = A.read_json(A.template_path(action))
    check(action .. " saves the post-prompt view", { written.windows[1].label, written.windows[1].layout.block.cwd }, { "After", "/after" })
  end
  for _, gone in ipairs({ "session", "tab" }) do
    current = view("Before", "/before")
    rex.ui.input = function()
      current = gone == "tab" and { label = "Demo", windows = {} } or nil
      return "gone-" .. gone
    end
    local ok, err = pcall(actions[gone == "tab" and "save_tab_template" or "save_session_template"], ctx, {})
    check("closed " .. gone .. " reports not found", { ok, tostring(err):find("not found", 1, true) ~= nil }, { false, true })
    check("closed " .. gone .. " writes no stale template", A.read_file(A.template_path("gone-" .. gone)), nil)
  end
  A.load_template = saved.load_template
  A.template_names = function() return { "missing", "save_session_template" } end
  local displayed = {}
  rex.ui.pick = function(fields) displayed[1] = fields; return nil, "cancelled" end
  actions.open_project(ctx)
  check("unreadable template does not hide its valid neighbor", { displayed[1].items[1].subtitle, displayed[1].items[2].detail },
    { "Cannot read template", "1 tab" })
  A.paths.templates = templates
  A.exec({ "rm", "-rf", tmp })
  for k in pairs(A) do A[k] = nil end
  for k, v in pairs(saved) do A[k] = v end
  for k in pairs(rex) do rex[k] = nil end
  for k, v in pairs(original) do rex[k] = v end
end

do
  local tmp = assert(A.exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
  local templates, last = A.paths.templates, A.paths.last_template
  A.paths.templates, A.paths.last_template = tmp .. "/templates", tmp .. "/last.json"
  for _, name in ipairs({ "alpha", "beta", "gamma" }) do A.write_json(A.template_path(name), {}) end
  A.write_json(A.paths.last_template, { name = "beta" }, "600")
  check("last-used first, remainder alphabetical", A.template_names(), { "beta", "alpha", "gamma" })
  A.write_json(A.paths.last_template, { name = "deleted" }, "600")
  check("deleted last-used ignored", A.template_names(), { "alpha", "beta", "gamma" })
  A.paths.templates, A.paths.last_template = templates, last
  A.exec({ "rm", "-rf", tmp })
end

-- restart notice: only after a real server change, once per server instance
check("notice after a restart", A.restart_notice_due("inst-A", "inst-B", nil), true)
check("notice: watcher restart only", A.restart_notice_due("inst-B", "inst-B", nil), false)
check("notice: already sent for this server", A.restart_notice_due("inst-A", "inst-B", { server = "inst-B" }), false)
check("notice: sent for an older server", A.restart_notice_due("inst-A", "inst-B", { server = "inst-A" }), true)
check("notice: no earlier save", A.restart_notice_due(nil, "inst-B", nil), false)
check("notice: server not answering", A.restart_notice_due("inst-A", nil, nil), false)
check("notice text", A.restart_message(3), "3 panes can be brought back — press ⌘⇧B")
check("notice text one", A.restart_message(1), "1 pane can be brought back — press ⌘⇧B")

-- rex-agents pr: which PR is meant, and which session made it
do
  local P = require("rex-agents.pr")
  for _, t in ipairs({ "123", "#123", " 123 " }) do check("pr number " .. t, P.parse(t), { number = 123 }) end
  for _, t in ipairs({ "https://github.com/Some-Org/a.repo/pull/123", "github.com/Some-Org/a.repo/pull/123/files",
    "  https://www.github.com/Some-Org/a.repo/pull/123/changes?x=1  ", "http://github.com/Some-Org/a.repo/pull/123#discussion_r9",
    "https://github.com/Some-Org/a.repo/pull/123/commits/abc", "https://github.com/Some-Org/a.repo/pull/123?diff=split" }) do
    check("pr link " .. t, P.parse(t), { number = 123, repo = "Some-Org/a.repo" })
  end
  for _, t in ipairs({ "", "abc", "0", "12 34", "#", "https://github.com/o/r/issues/123", "https://github.com/o/r/pull/12x",
    "https://example.com/o/r/pull/123", "1234567890123" }) do
    check("not a pr: " .. t, (P.parse(t)), nil)
  end
  check("epoch", P.epoch("2026-01-31T10:20:30Z"), 1769854830)
  check("epoch leap day", P.epoch("2024-02-29T00:00:00.500Z"), 1709164800.5)
  check("epoch rejects other text", P.epoch("yesterday"), nil)

  local tmp = assert(A.exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
  local projects, exec = A.paths.claude_projects, A.exec
  A.paths.claude_projects = tmp
  local function put(dir, id, lines)
    A.exec({ "mkdir", "-p", tmp .. "/" .. dir })
    local f = assert(io.open(tmp .. "/" .. dir .. "/" .. id .. ".jsonl", "w"))
    f:write('{"type":"user","cwd":"/w","sessionId":"', id, '"}\n')
    for _, l in ipairs(lines) do
      f:write(('{"type":"pr-link","sessionId":"%s","prNumber":%d,"prUrl":"u","prRepository":"%s","timestamp":"%s"}\n')
        :format(id, l[1], l[2], l[3]))
    end
    f:close()
  end
  put("a", "maker", { { 7, "o/r", "2026-01-31T10:20:32.000Z" }, { 7, "o/r", "2026-01-31T12:00:00.000Z" }, { 77, "o/r", "2026-01-31T10:00:00.000Z" } })
  put("b", "viewer", { { 7, "O/R", "2026-01-31T11:20:32.000Z" } })
  put("b", "other", { { 7, "o/two", "2026-02-01T00:00:00.000Z" } })
  put("b/viewer/subagents", "nested", { { 7, "o/r", "2026-01-31T10:20:31.000Z" } })
  local made = P.epoch("2026-01-31T10:20:30Z")
  for _, tool in ipairs({ "installed tools", "no ripgrep" }) do
    A.exec = tool == "no ripgrep" and function(argv, o)
      if argv[1] == "sh" then return { ok = false, code = 1, stdout = "", stderr = "" } end
      return exec(argv, o)
    end or exec
    local prs = P.find({ number = 7 })
    check(tool .. ": both repositories, newest first", { #prs, prs[1].repo }, { 2, "o/two" })
    prs = P.find({ number = 7, repo = "O/r" })
    check(tool .. ": a link means one repository", { #prs, #prs[1].sessions }, { 1, 2 })
    check(tool .. ": the maker", (P.creator(prs[1], made)).id, "maker")
    check(tool .. ": first record counts", prs[1].sessions[1].first, made + 2)
    check(tool .. ": no such PR", #P.find({ number = 8 }), 0)
  end
  A.exec = function(argv, o)
    if argv[1] ~= "rg" and argv[1] ~= "find" then return exec(argv, o) end
    local line = '{"type":"pr-link","sessionId":"maker","prNumber":7,"prRepository":"o/r","timestamp":"2026-01-31T10:20:32Z"}'
    return { ok = false, code = 2, stdout = tmp .. "/a/maker.jsonl:" .. line .. "\n", stderr = "x.jsonl: Permission denied" }
  end
  check("incomplete search: not sure", (P.creator(P.find({ number = 7 })[1], made)), nil)
  A.exec = exec
  local pr = { sessions = { { id = "x", first = made + 5 }, { id = "y", first = made + 50 } } }
  check("two close sessions: not sure", (P.creator(pr, made)), nil)
  check("no close session: not sure", (P.creator(pr, made - 3600)), nil)
  check("no creation time: not sure", { P.creator(pr, nil, "offline") }, { nil, "offline" })
  A.paths.claude_projects = projects
  A.exec({ "rm", "-rf", tmp })
end

-- re-encode real templates for a byte diff against the originals
if rex.args.templates then
  local r = A.exec({ "ls", "-1", rex.args.templates })
  for f in r.stdout:gmatch("[^\n]+") do
    if f:match("%.json$") then
      local t = A.read_json(rex.args.templates .. "/" .. f)
      local out = assert(io.open(rex.args.out .. "/" .. f, "w"))
      out:write(A.encode(t))
      out:close()
    end
  end
end

print(string.format("%d/%d passed", results.n - results.fails, results.n))
if results.fails > 0 then rex.stop(1) end
