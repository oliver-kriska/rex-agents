-- rex-agents command line. Run through the bin/rex-agents wrapper, which passes the
-- arguments in REX_AGENTS_ARGV (separated by \31) so they arrive exactly as typed:
--
--   rex-agents save                   record every pane's program (watch.lua does this continuously)
--   rex-agents revive [--pick|--dry-run] [--save-first] [--pause]
--                                     after a Rex server restart, retype each saved command into its pane
--   rex-agents template-save SESSION_ID [NAME] [--window WINDOW_ID] [--replace]
--                                     save a session's tabs (or one tab) as ~/.config/rex/templates/NAME.json
--   rex-agents template-open [NAME|--pick] [--fresh|--newest]
--                                     open a template as a new session (continues saved conversations unless --fresh;
--                                     --newest continues the conversations its panes went on to after it was saved)
--   rex-agents park SESSION_ID [NAME] [--replace] save conversations, then offer to close the session
--   rex-agents template-list
--   rex-agents closed [--json]         agents whose tab was closed, with their conversations, by session and tab
--   rex-agents reopen [KEY|--pick]    reopen one of those as a new tab (its session, or a new one with its name)
--   rex-agents pr NUMBER|LINK [--session ID] [--reopen|--old-pane] [--client CLIENT_ID]
--                                     go to the Claude session that made a GitHub PR; asks when it is not
--                                     sure or the session is not running. Without a terminal, --session picks
--                                     a listed one, --reopen resumes in a new tab, --old-pane in its old pane
--   rex-agents move-tab SESSION_ID WINDOW_ID NAME
--                                     move a tab, programs still running, to session NAME (Rex 1.0)
--   rex-agents agy-hook [install|uninstall|status]
--                                     the agy hook that reports agy conversations to Rex (agy_native_resume)
--   rex-agents tab-to-session SESSION_ID WINDOW_ID NAME
--                                     copy a tab into a new session NAME, resume commands typed but not run;
--                                     close the old tab yourself, then: rex-agents start-pending NAME
--   rex-agents start-pending NAME
--   rex-agents status [--json]        all recognised panes; hub names only when enabled
--   rex-agents verify [--against FILE]
--                                     check panes.json and the watcher; with FILE (a copy of panes.json
--                                     taken before a change), list missing entries and changed commands

local here = debug.getinfo(1, "S").source:match("^@?(.*)/[^/]+$") or "."
package.path = here .. "/../?.lua;" .. here .. "/?.lua;" .. package.path
local A = require("rex-agents.core")

local USAGE = [[
rex-agents: remember what runs in each Rex pane and bring it back.

  rex-agents setup [--dry-run] [--uninstall] [--force] [--server ENDPOINT]
  rex-agents save
  rex-agents revive [--pick|--dry-run|--only IDS] [--save-first] [--pause]
  rex-agents template-save SESSION_ID [NAME] [--window WINDOW_ID] [--replace]
  rex-agents template-open [NAME|--pick] [--fresh|--newest]
  rex-agents park SESSION_ID [NAME] [--replace]
  rex-agents template-list
  rex-agents closed [--json]
  rex-agents reopen [KEY|--pick]
  rex-agents pr NUMBER|LINK [--session ID] [--reopen|--old-pane] [--client CLIENT_ID]
  rex-agents move-tab SESSION_ID WINDOW_ID NAME
  rex-agents tab-to-session SESSION_ID WINDOW_ID NAME
  rex-agents start-pending NAME
  rex-agents agy-hook [install|uninstall|status]
  rex-agents status [--json]
  rex-agents verify [--against FILE]

Rex restores layouts and, on newer servers, supported programs with native resume hooks.
Only known programs are recorded: Claude Code, Amp, the Antigravity CLI (agy), and configured
viewers/labelled/services.
On native-capable servers ordinary Revive leaves Claude recovery to Rex, even when no record
is visible. status explains native observations; an empty list is not permission to retry.
Exception: Claude last seen on a server without native resume (an upgrade from preview.24 or
older) had no record to restore, so Revive brings it back (revive_pre_native_claude = false stops it).
Amp and agy fallback and parked templates remain available. The watcher never types.
Explicit revive (without --pick) starts all eligible commands.]]

local function args()
  local raw = os.getenv("REX_AGENTS_ARGV")
  local out = {}
  if raw and raw ~= "" then
    for a in (raw):gmatch("([^\31]*)\31") do out[#out + 1] = a end
  else -- `rex do cli.lua a1=save a2=--pick`
    local i = 1
    while rex.args and rex.args["a" .. i] ~= nil do
      out[#out + 1] = tostring(rex.args["a" .. i]); i = i + 1
    end
  end
  return out
end

local function flag(a, f)
  for _, x in ipairs(a) do if x == f then return true end end
  return false
end

-- positional arguments after the command, skipping --flags and the value of --window
local function positional(a)
  local out = {}
  for i = 2, #a do
    if not a[i]:match("^%-%-") and a[i - 1] ~= "--window" and a[i - 1] ~= "--only" then out[#out + 1] = a[i] end
  end
  return out
end

local function pause_key()
  io.write("\npress any key"); io.flush()
  A.exec({ "sh", "-c", "stty -icanon -echo </dev/tty; dd bs=1 count=1 </dev/tty >/dev/null 2>&1; stty icanon echo </dev/tty" },
    { timeout = 86400 })
end

local function fzf(rows, opts)
  local argv = { "fzf" }
  for _, o in ipairs(opts) do argv[#argv + 1] = o end
  local r, err = A.exec(argv, { stdin = table.concat(rows, "\n") .. "\n", timeout = 86400 })
  if not r then error("fzf: " .. tostring(err), 0) end
  if r.code ~= 0 then return nil end
  local out = {}
  for l in r.stdout:gmatch("[^\n]+") do out[#out + 1] = l end
  return out
end

local function cmd_save()
  local r = A.save()
  print(r.skipped or string.format("saved %d panes", r.panes))
end

local function cmd_revive(a)
  local pick, dry = flag(a, "--pick"), flag(a, "--dry-run") or flag(a, "--dry")
  local only, i = nil, 2
  while i <= #a do
    local x = a[i]
    if x == "--only" or x:match("^%-%-only=") then
      if only ~= nil then error("--only may only be supplied once", 0) end
      if x == "--only" then i = i + 1; only = a[i] else only = x:sub(8) end
      if only == nil or only:match("^%-%-") then error("--only requires comma-separated IDs (or an empty string)", 0) end
    elseif x ~= "--pick" and x ~= "--dry" and x ~= "--dry-run" and x ~= "--save-first" and x ~= "--pause" and x ~= "--linger" then
      error("unknown revive argument: " .. x, 0)
    end
    i = i + 1
  end
  if pick and dry then error("--pick cannot be combined with --dry-run", 0) end
  if only ~= nil and (pick or dry) then error("--only cannot be combined with --pick or --dry-run", 0) end
  if flag(a, "--save-first") then pcall(A.save) end
  local plan = A.revive_plan()
  for _, s in ipairs(plan.skipped) do
    print("skipped: " .. tostring(s.label) .. ": " .. s.reason)
    if s.command then print("  run it yourself: " .. s.command) end
  end
  if #plan.todo == 0 and #plan.services == 0 then
    print(#plan.skipped > 0 and "No eligible commands; see skipped reasons above and rex-agents status."
      or "Nothing to bring back: every saved pane is running or gone.")
    return
  end
  if dry then
    for _, t in ipairs(plan.todo) do print(A.revive_row(t, true)) end
    for _, s in ipairs(plan.services) do print("services: rex do -s " .. s .. " " .. tostring(A.config.services.action)) end
    return
  end
  local chosen = A.revive_selection(plan, only)
  if pick then
    local rows = {}
    for _, t in ipairs(plan.todo) do rows[#rows + 1] = t.bid .. "\t" .. A.revive_row(t) end
    for _, s in ipairs(plan.services) do
      local v = A.view(s)
      rows[#rows + 1] = "services:" .. s .. "\tservices: " .. (v and v.label or s) .. " → " .. A.config.services.action
    end
    local header = "tab: toggle · enter: start selected (none: cancel) · esc: cancel"
    if #plan.skipped > 0 then
      header = header .. ("\n%d withheld; run rex-agents status for recovery details"):format(#plan.skipped)
    end
    local sel = fzf(rows, { "--multi", "--reverse", "--with-nth=2..", "--delimiter=\t", "--bind=load:select-all",
      -- accept-non-empty still accepts the cursor row when no rows are marked.
      "--bind=enter:transform:[ \"$FZF_SELECT_COUNT\" -gt 0 ] && echo accept || echo abort",
      "--prompt=revive> ", "--header=" .. header })
    if not sel then return end
    chosen = {}
    for _, l in ipairs(sel) do chosen[l:match("^([^\t]*)")] = true end
  end
  A.revive(plan, chosen, print)
end

local function save_template(a, sid, name, win, view)
  local r, conflict = A.template_save(sid, name, win, view, flag(a, "--replace"))
  if not r then
    error(string.format("Replacing %q with %q (tabs: %d → %d) requires --replace. Otherwise choose another name.",
      conflict.previous, conflict.name, conflict.from, conflict.to), 0)
  end
  print(rex.json.encode({ saved = r.saved, windows = r.windows }))
  return r
end

local function cmd_template_save(a)
  local p = positional(a)
  local win
  for i, x in ipairs(a) do
    if x == "--window" then
      win = a[i + 1]
      if not win or win:match("^%-%-") then error("--window requires a window ID", 0) end
    elseif x:match("^%-%-") and x ~= "--replace" and x ~= "--linger" and x ~= "--pause" then
      error("unknown template-save argument: " .. x, 0)
    end
  end
  if not p[1] then error("usage: rex-agents template-save SESSION_ID [NAME] [--window WINDOW_ID] [--replace]", 0) end
  save_template(a, p[1], p[2], win)
end

local function cmd_template_open(a)
  local name = positional(a)[1]
  local fresh = flag(a, "--fresh")
  local newest = flag(a, "--newest")
  if flag(a, "--pick") or not name then
    local names = A.template_names()
    if #names == 0 then
      print('No templates yet. Run "Save Session as Template" in a session first.')
      rex.sleep(2)
      return
    end
    local rows, closed = {}, A.closed_conversations()
    for _, n in ipairs(names) do
      local ok, t = pcall(A.load_template, n)
      if ok and A.template_has_resume(t) then
        local newer = #A.template_newer(t, closed)
        if newer > 0 then
          rows[#rows + 1] = string.format("%s\tnewest\t%-24s continue newest conversations  (%d went on after %s)", n, n, newer, t.saved_at or "")
        end
        rows[#rows + 1] = string.format("%s\tcontinue\t%-24s continue conversations  (parked %s)", n, n, t.saved_at or "")
      end
      if ok then rows[#rows + 1] = string.format("%s\tfresh\t%-24s fresh agents", n, n) end
    end
    local sel = fzf(rows, { "--reverse", "--prompt=open project> ", "--with-nth=3..", "--delimiter=\t",
      "--header=enter: open as a new session · esc: cancel" })
    if not sel or not sel[1] then return end
    local mode
    name, mode = sel[1]:match("^([^\t]*)\t([^\t]*)")
    fresh, newest = mode == "fresh", mode == "newest"
  end
  local r, msg = A.template_open(name, fresh, newest)
  if not r then
    print(msg)
    rex.sleep(2.5)
    return
  end
  print(rex.json.encode(r))
  if flag(a, "--linger") then
    for _, message in ipairs(r.messages or {}) do print(message) end
  end
end

local function cmd_park(a)
  local p = positional(a)
  local sid, name = p[1], p[2]
  if not sid then error("usage: rex-agents park SESSION_ID [NAME] [--replace]", 0) end
  local v = A.view(sid)
  if not v then error("session " .. sid .. " not found", 0) end
  local r = save_template(a, sid, name, nil, v)
  local busy = A.busy_claude(v)
  if #busy > 0 then
    local labels = {}
    for _, turn in ipairs(busy) do labels[#labels + 1] = turn.label end
    print("\nStill working: " .. table.concat(labels, ", ") .. "\nClosing now cuts those turns off.")
  end
  print("\nReopen later with Agents: Open Project Template → " .. A.slug(r.name) .. " → continue conversations.")
  io.write(string.format("Close the %q session now? [y/N] ", v.label or sid)); io.flush()
  local ans = (io.read("*l") or ""):lower():gsub("%s", "")
  if ans == "y" or ans == "yes" then
    local ok, err = A.close_parked(sid, v, busy)
    if not ok then print(tostring(err)); rex.sleep(3); error("Park did not close the session", 0) end
  else
    print("left open")
    rex.sleep(1.5)
  end
end

local function cmd_move_tab(a)
  local p = positional(a)
  if not p[3] then error("usage: rex-agents move-tab SESSION_ID WINDOW_ID NAME", 0) end
  local r, msg = A.move_tab(p[1], p[2], p[3])
  if not r then error(msg, 0) end
  print(A.encode(r))
end

local function closed_row(g)
  local names = {}
  for _, p in ipairs(g.panes) do names[#names + 1] = (p.label and p.label ~= "shell") and p.label or p.kind end
  return string.format("%s › %s  (%s; seen %s)", tostring(g.session or "?"), tostring(g.window or "tab"),
    table.concat(names, ", "), os.date("%Y-%m-%d %H:%M", g.seen))
end

local function cmd_closed(a)
  local groups = A.closed_agents()
  if flag(a, "--json") then print(#groups == 0 and "[]" or A.encode(groups)); return end
  if #groups == 0 then print("No closed agents with saved conversations."); return end
  for _, g in ipairs(groups) do print(g.key .. "  " .. closed_row(g)) end
end

local function cmd_reopen(a)
  local key = positional(a)[1]
  if flag(a, "--pick") or not key then
    local rows = {}
    for _, g in ipairs(A.closed_agents()) do rows[#rows + 1] = g.key .. "\t" .. closed_row(g) end
    if #rows == 0 then print("No closed agents with saved conversations."); rex.sleep(2); return end
    local sel = fzf(rows, { "--reverse", "--prompt=reopen> ", "--with-nth=2..", "--delimiter=\t",
      "--header=enter: reopen as a tab · esc: cancel" })
    if not sel or not sel[1] then return end
    key = sel[1]:match("^([^\t]*)")
  end
  local r, msg = A.reopen_closed(key)
  if not r then print(msg); return end
  print(string.format("reopened %d %s in %s%s", r.panes, r.panes == 1 and "agent" or "agents", tostring(r.session),
    r.new_session and " (new session)" or ""))
  for _, m in ipairs(r.messages or {}) do print(m) end
  if r.failed > 0 then error(string.format("%d agents could not be reopened", r.failed), 0) end
end

local function cmd_agy_hook(a)
  local sub = positional(a)[1] or "status"
  if sub == "install" then print(A.agy_hook_install(false) .. ": " .. A.paths.agy_hooks)
  elseif sub == "uninstall" then print(A.agy_hook_install(true) .. ": " .. A.paths.agy_hooks)
  elseif sub == "status" then
    print("hook: " .. A.agy_hook_state() .. " (" .. A.paths.agy_hooks .. ")")
    print("agy_native_resume: " .. tostring(A.config.agy_native_resume))
  else error("usage: rex-agents agy-hook [install|uninstall|status]", 0) end
end

local function cmd_tab_to_session(a)
  local p = positional(a)
  if not p[3] then error("usage: rex-agents tab-to-session SESSION_ID WINDOW_ID NAME", 0) end
  print(A.encode(A.tab_to_session(p[1], p[2], p[3])))
end

local function cmd_start_pending(a)
  local name = positional(a)[1]
  if not name then error("usage: rex-agents start-pending NAME", 0) end
  for _, o in ipairs(A.start_pending(name)) do
    if o.error then
      print("failed " .. tostring(o.label) .. ": " .. o.error)
    else
      print("started " .. tostring(o.label) .. " → " .. o.cmd:sub(1, 90))
      if o.warning then print("warning: " .. o.warning) end
    end
  end
end

local function ago(t)
  if not t then return "never" end
  local d = os.time() - t
  if d < 120 then return d .. " s ago" end
  if d < 7200 then return math.floor(d / 60) .. " min ago" end
  return math.floor(d / 3600) .. " h ago"
end

local function watcher_line(w)
  if not w then return nil end
  if not w.loaded then return "watcher: not loaded" end
  if not w.pid then return "watcher: loaded, not running" end
  return "watcher: running (pid " .. w.pid .. ")"
end

local function cmd_status(a)
  local st = A.status()
  if flag(a, "--json") then
    local rows = {}
    for _, r in ipairs(st.rows) do
      rows[#rows + 1] = { session = r.session, session_id = r.session_id, window = r.window, label = r.label,
        block_id = r.block_id, kind = r.kind, hub_name = r.hub_name, env_hub = r.env_hub, state = r.state,
        pending = r.state == "restart pending", reason = r.reason,
        native = r.native, native_saved = r.native_saved, recovery_blocked = r.recovery_blocked,
        pre_native = r.pre_native, resume_command = r.resume_command }
    end
    local result = { panes = rows, saved_at = st.saved_at, watcher = st.watcher, warnings = st.warnings, resume_prompt = st.resume_prompt }
    if A.config.hub then result.hub_env = st.hub_env end
    print(A.encode(result))
    return
  end
  local function cut(s, n) s = tostring(s or ""); return #s > n and (s:sub(1, n - 1) .. "…") or s end
  local fmt = "%-18s %-14s %-12s %-10s " .. (A.config.hub and "%-28s " or "") .. "%s"
  local function row(session, window, label, kind, hub, state)
    if A.config.hub then print(string.format(fmt, session, window, label, kind, hub, state))
    else print(string.format(fmt, session, window, label, kind, state)) end
  end
  if A.config.hub then print("hub_env: " .. tostring(st.hub_env)) end
  if st.resume_prompt and st.resume_prompt ~= "" then
    print("resume_prompt (one turn on eligible Claude restores): " .. A.quote(st.resume_prompt))
  end
  row("SESSION", "TAB", "PANE", "KIND", "HUB NAME", "STATE")
  local pending, idle = 0, 0
  for _, r in ipairs(st.rows) do
    row(cut(r.session, 18), cut(r.window, 14), cut(r.label, 12), r.kind, r.hub_name or "-", r.state)
    if r.native and (r.recovery_blocked or r.native.state == "reported" or r.native.state == "unavailable" or r.native.state == "unmatched") then
      local record = r.native.record or (r.native_saved and r.native_saved.record)
      print("  native: " .. r.native.state .. (record and
        (record.trusted and " (trusted at observation)" or " (not trusted: " .. (record.untrusted_reason or "unknown") .. ")") or ""))
      if record and record.source then print("  source: " .. record.source) end
      if record and record.program_path then print("  program: " .. record.program_path) end
    end
    if r.recovery_blocked then print("  " .. r.recovery_blocked) end
    if r.pre_native then print("  last ran on a Rex server without native resume; Revive can bring it back") end
    if r.resume_command then print("  run it yourself: " .. r.resume_command) end
    if r.state == "restart pending" then pending = pending + 1 end
    if r.state == "not running" and not r.recovery_blocked then idle = idle + 1 end
  end
  print("")
  local foot = { "last save " .. ago(st.saved_at) }
  local w = watcher_line(st.watcher)
  if w then table.insert(foot, 1, w) end
  print(table.concat(foot, " · "))
  if pending > 0 then
    print(pending .. " running agent(s) have no HUB_NAME yet; they get it the next time rex-agents starts them"
      .. " (eligible Revive, or park → reopen). Native restart does not inject HUB_NAME or the rejoin prompt.")
  end
  if idle > 0 then print(idle .. " pane(s) are idle shells; ⌘⇧B brings them back.") end
  for _, warning in ipairs(st.warnings) do print("warning: " .. warning) end
end

local function cmd_verify(a)
  local against
  for i, x in ipairs(a) do if x == "--against" then against = a[i + 1] end end
  if against == nil and flag(a, "--against") then error("usage: rex-agents verify [--against FILE]", 0) end
  local r = A.verify(against)
  for _, l in ipairs(r.info) do print(l) end
  for _, l in ipairs(r.warnings) do print("warning: " .. l) end
  for _, l in ipairs(r.errors) do print("PROBLEM: " .. l) end
  if #r.errors > 0 then error(#r.errors .. " problem(s)", 0) end
  print("ok")
end

-- The session holding the pane this command runs in.
local function own_session()
  local block = os.getenv("REX_BLOCK")
  if not block or block == "" then return nil end
  for _, s in ipairs(A.sessions()) do
    local v = A.view(s.session_id)
    for _, w in ipairs(v and v.windows or {}) do
      for _, leaf in ipairs(A.leaves(w.layout)) do if leaf.block_id == block then return s.session_id end end
    end
  end
end

-- Show a session in the Rex app. Only one app is ever switched: the one named, or the only one.
local function show_in_app(at, client)
  if not client then
    local r = rex.call("client.list", { kinds = { "app" } })
    local open = {}
    for _, x in ipairs(r and r.clients or {}) do
      if x.connection_state ~= "lost" then open[#open + 1] = x.client_id end
    end
    if #open ~= 1 then
      return false, (#open == 0 and "No Rex app is connected" or "Several Rex apps are connected") ..
        "; open session " .. tostring(at.session) .. " yourself (its tab is already selected)."
    end
    client = open[1]
  end
  local r, err = rex.call("client.perform", { client_id = client, action = "session.select", session_id = at.session_id,
    args = { session_id = at.session_id, window_id = at.window_id } })
  if not r then return false, "The Rex app did not switch: " .. tostring(err) end
  return true
end

local function cmd_pr(a)
  local P = require("rex-agents.pr")
  local opt, text, i = {}, nil, 2
  while i <= #a do
    local x = a[i]
    if x == "--session" or x == "--client" or x == "--in" then
      i = i + 1
      if not a[i] or a[i]:match("^%-%-") then error(x .. " needs an ID", 0) end
      opt[x] = a[i]
    elseif x == "--reopen" or x == "--old-pane" or x == "--linger" then opt[x] = true
    elseif x:match("^%-%-") or text then error("unknown pr argument: " .. x, 0)
    else text = x end
    i = i + 1
  end
  if not text then error("usage: rex-agents pr NUMBER|LINK [--session ID] [--reopen|--old-pane] [--client CLIENT_ID]", 0) end
  local ref, bad = P.parse(text)
  if not ref then error(bad, 0) end
  local prs = P.find(ref)
  if #prs == 0 then error(P.not_found(ref), 0) end
  -- bin/rex-agents says whether someone can answer. Returns the chosen id, nil when cancelled.
  local fzf_found = os.getenv("REX_AGENTS_TTY") == "1" and A.exec({ "sh", "-c", "command -v fzf" })
  local can_ask = fzf_found and fzf_found.ok
  local function ask(title, items)
    local rows = {}
    for _, x in ipairs(items) do
      rows[#rows + 1] = x.id .. "\t" .. ((x.title .. (x.subtitle and "  (" .. x.subtitle .. ")" or "")):gsub("[\t\n]", " "))
    end
    local sel = fzf(rows, { "--reverse", "--prompt=pr> ", "--with-nth=2..", "--delimiter=\t", "--header=" .. title .. " · esc: cancel" })
    return sel and sel[1] and sel[1]:match("^([^\t]*)")
  end
  local function row(s) print(("  %s  %s  (%s; %s; last used %s)"):format(s.id, s.name, s.note, s.folder, P.when(s.used))) end

  local world, s
  if opt["--session"] then
    for _, pr in ipairs(prs) do for _, x in ipairs(pr.sessions) do if x.id == opt["--session"] then s = x end end end
    if not s then error("session " .. opt["--session"] .. " does not mention this PR", 0) end
  else
    local pr = prs[1]
    if #prs > 1 then
      if not can_ask then
        print(("PR #%d exists in several repositories. Use its link:"):format(ref.number))
        for _, x in ipairs(prs) do print("  " .. x.url .. "  (last mentioned " .. P.when(x.last) .. ")") end
        error("not sure which PR", 0)
      end
      local items = {}
      for k, x in ipairs(prs) do items[k] = { id = tostring(k), title = x.repo, subtitle = "last mentioned " .. P.when(x.last) } end
      local n = ask("Which repository?", items)
      if not n then return end
      pr = prs[tonumber(n)]
    end
    local why
    s, why = P.creator(pr, P.created_at(pr))
    if not s then
      world = P.world()
      for _, x in ipairs(pr.sessions) do P.place(P.describe(x), world) end
      print(("Not sure which session made %s#%d: %s."):format(pr.repo, ref.number, why))
      if not can_ask then
        print("Sessions that mention it:")
        for _, x in ipairs(pr.sessions) do row(x) end
        if P.hint() then print("Not in the list? " .. P.hint()) end
        error("choose one with --session ID", 0)
      end
      local items, by = {}, {}
      for k, x in ipairs(pr.sessions) do
        by[x.id] = x
        items[k] = { id = x.id, title = x.name, subtitle = x.note .. "; " .. x.folder .. "; last used " .. P.when(x.used) }
      end
      local id = ask("Sessions that mention it" .. (P.hint() and " · not in the list? " .. P.hint() or ""), items)
      if not id then return end
      s = by[id]
    end
  end
  -- Look again: a list can stay open for a while.
  P.place(P.describe(s), P.world())
  if s.state == "elsewhere" then
    row(s)
    error("That session is running, but not in a tab of this Rex server.", 0)
  end
  local at = s.at
  if s.state ~= "open" then
    local ok, why = P.can_resume(s)
    local how = opt["--old-pane"] and "pane" or opt["--reopen"] and "tab" or nil
    if not ok or not how then
      print("That session is not running:")
      row(s)
      if not ok then error(why, 0) end
      if not can_ask then
        print("Add --reopen to resume it in a new tab" .. (s.state == "pane" and ", --old-pane to resume it in its old pane" or "")
          .. ", or run it yourself: cd " .. A.join({ s.cwd }) .. " && " .. P.resume_command(s))
        return
      end
      how = ask(s.name .. ": " .. s.note, P.choices(s))
      if how ~= "pane" and how ~= "tab" then return end
      -- The question can stay open for a while: it may run by now, or its old pane may be in use.
      local old = s.at
      P.place(s, P.world())
      if s.state == "elsewhere" then error("That session is running now, but not in a tab of this Rex server.", 0) end
      if how == "pane" and s.state == "pane" and s.at.block_id ~= old.block_id then error("Its old pane changed; try again.", 0) end
    end
    if s.state == "open" then how, at = nil, s.at end
    if how == "pane" and s.state ~= "pane" then error("Its old pane cannot be used: " .. s.note, 0) end
    if how then
      at = A.resume_claude(s.id, s.cwd, s.name, how == "pane" and s.at or nil, opt["--in"] or own_session())
      for _, m in ipairs(at.messages) do print(m) end
      if not at.started then error("The conversation could not be started in " .. tostring(at.session), 0) end
      print("resumed in " .. tostring(at.session))
    end
  end
  P.focus(at)
  local shown, note = show_in_app(at, opt["--client"])
  print(("%s: %s › %s"):format(s.name, tostring(at.session), tostring(at.window or s.name)))
  if not shown then print(note) end
end

local a = args()
local c = a[1]
if not c or c == "-h" or c == "--help" or c == "help" then
  print(USAGE)
  return
end
local cmds = {
  save = cmd_save,
  revive = cmd_revive,
  ["template-save"] = cmd_template_save,
  ["template-open"] = cmd_template_open,
  park = cmd_park,
  ["template-list"] = function() for _, n in ipairs(A.template_names()) do print(n) end end,
  ["tab-to-session"] = cmd_tab_to_session,
  ["start-pending"] = cmd_start_pending,
  ["move-tab"] = cmd_move_tab,
  closed = cmd_closed,
  reopen = cmd_reopen,
  pr = cmd_pr,
  ["agy-hook"] = cmd_agy_hook,
  status = cmd_status,
  verify = cmd_verify,
}
local f = cmds[c]
if not f then error("unknown command: " .. c, 0) end
local ok, err = pcall(f, a)
if flag(a, "--pause") then pause_key() end
-- Native actions have already asked their questions. Leave output visible briefly, with no
-- second terminal prompt. Print errors before the pane closes too.
if flag(a, "--linger") then
  if not ok then print(tostring(err)) end
  rex.sleep(3)
end
if not ok then error(err, 0) end
