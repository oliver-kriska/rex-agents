-- rex-agents actions for init.lua:
--
--   require("rex-agents.actions"){}            -- default keys
--   require("rex-agents.actions"){ keys = { revive = "cmd+shift+b", open = false } }
--
-- Prompts run directly in actions (never under pcall or callbacks). Older servers/clients
-- use the existing floating CLI. Slow launches stay outside the action in that CLI.

local here = debug.getinfo(1, "S").source:match("^@?(.*)/[^/]+$") or "."

return function(opts)
  opts = opts or {}
  local home = os.getenv("HOME")
  local bin = opts.bin or (home .. "/.config/rex/bin/rex-agents")
  local keys = { revive = "cmd+shift+b", open = false }
  for k, v in pairs(opts.keys or {}) do keys[k] = v end

  local core
  local function A()
    if not core then
      package.path = here .. "/../?.lua;" .. package.path
      core = require("rex-agents.core")
    end
    return core
  end

  local function floating(ctx, label, argv)
    local cmd = { bin }
    for _, a in ipairs(argv) do cmd[#cmd + 1] = a end
    local _, err = rex.session.new_layer{
      session_id = ctx.session_id,
      bounds = { 0.12, 0.12, 0.76, 0.7 }, focus = true,
      layout = { block = {
        flavor = "com.superlogical.terminal.shell", label = label,
        options = { cwd = home, command = cmd },
      } },
    }
    if err then error(tostring(err), 0) end
  end

  -- Servers before preview.21 have no rex.ui. Actions check this before any slow work, so
  -- those servers get exactly the floating-pane behaviour of v0.1.
  local function has_ui() return type(rex.ui) == "table" and rex.ui.pick ~= nil and rex.ui.input ~= nil end

  local function prompt(kind, fields, fallback)
    if not has_ui() then return nil, fallback() end
    local answer, reason, detail = rex.ui[kind](fields)
    if answer ~= nil then return answer end
    if reason == "cancelled" or reason == "timeout" then return nil end
    if reason == "failed" then print("rex-agents prompt failed: " .. tostring(detail or reason)) end
    return nil, fallback()
  end

  local function notice(text, fallback)
    return prompt("pick", { title = text, items = { { id = "ok", title = "OK", icon = "terminal" } } }, fallback)
  end

  local function window_of(ctx)
    if ctx.window_id then return ctx.window_id end
    local v = rex.session.view{ session_id = ctx.session_id }
    for _, w in ipairs(v and v.windows or {}) do
      for _, l in ipairs(w.layers or {}) do
        for _, b in ipairs(l.blocks or {}) do
          if b.block_id == ctx.block_id then return w.window_id end
        end
      end
    end
  end

  local function tab_count(n)
    return n == 1 and "1 tab" or n .. " tabs"
  end

  local function save_or_confirm(sid, name, wid, view)
    local saved, conflict = A().template_save(sid, name, wid, view)
    if saved then return saved, view end
    local choice = prompt("pick", { title = "Replace " .. conflict.previous .. "?", items = {
      { id = "keep", title = "Keep existing template", icon = "folder" },
      { id = "replace", title = "Replace " .. tab_count(conflict.from) .. " with " .. tab_count(conflict.to),
        subtitle = "Save " .. conflict.name .. " and keep a backup of the previous template" },
    } }, function() error("Template exists. Use another name or run rex-agents template-save with --replace.", 0) end)
    if choice ~= "replace" then return nil end
    view = A().view(sid)
    if not view then error("session not found", 0) end
    saved = A().template_save(sid, name, wid, view, conflict)
    return saved, view
  end

  local function save_template(ctx, args, whole_session)
    A().reload_config()
    local wid
    if not whole_session then
      wid = window_of(ctx)
      if not wid then error("can't tell which tab this is", 0) end
    end
    local name = args and args.name ~= "" and args.name or nil
    if not name then
      local v = A().view(ctx.session_id)
      if not v then error("session not found", 0) end
      local title = whole_session and ("Save session as template (" .. tab_count(#v.windows) .. ")") or "Save tab as template"
      local fallback
      name, fallback = prompt("input", { title = title,
        value = A().template_default_name(v, wid), confirm = "Save" }, function()
          local r = A().template_save(ctx.session_id, nil, wid)
          if not r then return { message = "Template exists. Use another name or run rex-agents template-save with --replace." } end
          return { saved = r.saved, windows = r.windows }
        end)
      if name == nil then return fallback end
      if not name:match("%S") then return end
    end
    -- The prompt can stay open while tabs/panes change or the session disappears.
    -- template_save reads and validates the current view, including the original tab ID.
    local r = save_or_confirm(ctx.session_id, name, wid)
    if r then return { saved = r.saved, windows = r.windows } end
  end

  rex.action{
    name = "revive_agents", title = "Agents: Bring Back After Restart", category = "Agents",
    keywords = "restore resume revive restart reboot claude amp",
    description = "Lists the saved agents whose panes are now empty shells; enter retypes their commands",
    run = function(ctx)
      A().reload_config()
      local function fallback() floating(ctx, "revive", { "revive", "--save-first", "--pick", "--pause" }) end
      if not has_ui() then return fallback() end
      -- Use the watcher snapshot: a full save can take longer than the action's budget.
      -- The CLI rechecks that each selected pane is idle immediately before typing.
      local plan = A().revive_plan()
      local items = A().revive_items(plan)
      if #items == 0 then
        return notice(plan.skipped and #plan.skipped > 0
          and "No eligible programs. Run rex-agents status for recovery details."
          or "Nothing to bring back: every saved pane is running or gone.", fallback)
      end
      local withheld = #(plan.skipped or {})
      local title = "Bring back saved programs"
      if withheld > 0 then title = title .. (" (%d withheld; see rex-agents status)"):format(withheld) end
      local ids = prompt("pick", { title = title, multiple = true, items = items,
        confirm = "Start selected" }, fallback)
      if not ids or #ids == 0 then return end
      floating(ctx, "revive", { "revive", "--only", table.concat(ids, ","), "--linger" })
    end,
  }
  rex.action{
    name = "explain_withheld", title = "Agents: Explain Withheld Programs", category = "Agents",
    keywords = "why skipped revive native recovery status",
    description = "Show why Bring Back withheld a program, without starting it",
    run = function()
      local function fallback() return { message = "Run rex-agents status in your terminal for recovery details." } end
      if not has_ui() then return fallback() end
      A().reload_config()
      local items = {}
      for _, s in ipairs(A().revive_plan().skipped) do
        -- Prompts can appear on other clients. The CLI reason and command are not display fields.
        local title = s.location
        if s.label and s.label ~= "shell" then title = title .. " › " .. s.label end
        items[#items + 1] = { id = s.bid, title = title, subtitle = s.summary, icon = "terminal" }
      end
      if #items == 0 then return notice("No programs withheld by Bring Back.", fallback) end
      table.sort(items, function(a, b) return a.title < b.title or (a.title == b.title and a.id < b.id) end)
      local _, message = prompt("pick", { title = "Withheld programs", items = items, confirm = "Done" }, fallback)
      return message
    end,
  }
  rex.action{
    name = "open_project", title = "Agents: Open Project Template", category = "Agents",
    keywords = "template project session new start",
    description = "Pick a template from ~/.config/rex/templates and open it as a new session",
    run = function(ctx)
      A().reload_config()
      local function fallback() floating(ctx, "projects", { "template-open", "--pick" }) end
      if not has_ui() then return fallback() end
      local items, unreadable, newer = {}, {}, {}
      local available, closed = pcall(A().closed_conversations)
      for _, name in ipairs(A().template_names()) do
        local ok, t = pcall(A().load_template, name)
        local row = { id = name, title = name, icon = "folder" }
        if ok then
          row.detail = tab_count(#t.windows)
          if type(t.saved_at) == "string" and t.saved_at:match("^%d%d%d%d%-%d%d%-%d%d %d%d:%d%d$") then
            row.subtitle = "Saved " .. t.saved_at
          end
          local nok, n = pcall(A().template_newer, t, available and closed or {})
          if nok and #n > 0 then
            newer[name] = n
            row.subtitle = (row.subtitle and row.subtitle .. " · " or "")
              .. (#n == 1 and "1 pane went on in a newer conversation" or #n .. " panes went on in newer conversations")
          end
        else
          unreadable[name] = true
          row.subtitle = "Cannot read template"
        end
        items[#items + 1] = row
      end
      if #items == 0 then return notice("No templates yet. Save a session as a template first.", fallback) end
      local name = prompt("pick", { title = "Open project template", placeholder = "Filter templates", items = items }, fallback)
      if not name then return end
      if unreadable[name] then return notice("Cannot open this template. Check its JSON file.", function() end) end
      local modes = {
        { id = "continue", title = "Continue conversations", icon = "terminal" },
        { id = "fresh", title = "Fresh agents", icon = "plus" },
      }
      if newer[name] then
        local labels = {}
        for _, n in ipairs(newer[name]) do labels[#labels + 1] = n.label end
        table.insert(modes, 1, { id = "newest", title = "Continue newest conversations", icon = "terminal",
          subtitle = "Newer than the template: " .. table.concat(labels, ", ") })
        modes[2].subtitle = "As saved " .. tostring(A().load_template(name).saved_at or "")
      end
      local mode = prompt("pick", { title = "Open " .. name, items = modes }, fallback)
      if not mode then return end
      local argv = { "template-open", name, "--linger" }
      if mode == "fresh" then argv[#argv + 1] = "--fresh" end
      if mode == "newest" then argv[#argv + 1] = "--newest" end
      floating(ctx, "projects", argv)
    end,
  }
  rex.action{
    name = "save_session_template", title = "Agents: Save Session as Template", category = "Agents",
    description = "Saves every tab of this session, with the commands running now, to ~/.config/rex/templates",
    args = { name = "string?" },
    run = function(ctx, args) return save_template(ctx, args, true) end,
  }
  rex.action{
    name = "save_tab_template", title = "Agents: Save Tab as Template", category = "Agents",
    description = "Saves this tab, with the commands running now, to ~/.config/rex/templates",
    args = { name = "string?" },
    run = function(ctx, args) return save_template(ctx, args, false) end,
  }
  rex.action{
    name = "park_session", title = "Agents: Park Session (close, reopen later)", category = "Agents",
    keywords = "park close template save later continue resume",
    description = "Saves this session as a template that continues its conversations, then asks to close it",
    run = function(ctx)
      A().reload_config()
      if not has_ui() then return floating(ctx, "park", { "park", ctx.session_id }) end
      local v = A().view(ctx.session_id)
      if not v then error("session not found", 0) end
      local saved
      saved, v = save_or_confirm(ctx.session_id, nil, nil, v)
      if not saved then return end
      local busy = A().busy_claude(v)
      local choice = prompt("pick", { title = "Saved " .. saved.name .. ". Close session?", items = {
        { id = "keep", title = "Keep open", icon = "terminal" },
        { id = "close", title = #busy == 0 and "Close session" or
          (#busy == 1 and "Stop Claude turn and close" or ("Stop %d Claude turns and close"):format(#busy)), icon = "folder" },
      } }, function() floating(ctx, "park", { "park", ctx.session_id }) end)
      if choice == "close" then
        local ok, err = A().close_parked(ctx.session_id, v, busy)
        if not ok then return notice(tostring(err), function() return { message = tostring(err) } end) end
      end
    end,
  }

  rex.action{
    name = "reopen_closed", title = "Agents: Reopen Closed Agents", category = "Agents",
    keywords = "reopen closed tab restore undo conversation claude amp agy",
    description = "Lists agents whose tab was closed while their conversation is still saved; enter reopens them as a tab",
    run = function(ctx)
      A().reload_config()
      local function fallback() floating(ctx, "reopen", { "reopen", "--pick" }) end
      if not has_ui() then return fallback() end
      local items = {}
      for _, g in ipairs(A().closed_agents()) do
        local names = {}
        for _, p in ipairs(g.panes) do names[#names + 1] = (p.label and p.label ~= "shell") and p.label or p.kind end
        items[#items + 1] = { id = g.key, icon = "terminal", title = tostring(g.session or "?") .. " › " .. tostring(g.window or "tab"),
          subtitle = table.concat(names, ", "), detail = os.date("%b %d %H:%M", g.seen) }
      end
      if #items == 0 then return notice("No agents to reopen. For recent closes, try Rex Undo Close.", fallback) end
      local key = prompt("pick", { title = "Reopen closed agents", placeholder = "Filter sessions and tabs",
        items = items, confirm = "Reopen" }, fallback)
      if not key then return end
      floating(ctx, "reopen", { "reopen", key, "--linger" })
    end,
  }
  rex.action{
    name = "go_to_pr_session", title = "Agents: Go to PR Session", category = "Agents",
    keywords = "github pull request pr claude session find jump",
    description = "Shows the Claude session that made a GitHub pull request; asks first when it is not sure or the session is closed",
    args = { pr = "string?" },
    run = function(ctx, args)
      A().reload_config()
      local P = require("rex-agents.pr")
      local function say(text) return notice(text, function() return { message = text } end) end
      local function terminal() return { message = "Run in a terminal: rex-agents pr NUMBER" } end
      local text = args and args.pr ~= "" and args.pr or nil
      if not text then
        local answer
        text, answer = prompt("input", { title = "Go to the session that made a PR", placeholder = "Number or GitHub link",
          confirm = "Go" }, terminal)
        if text == nil then return answer end
        if not text:match("%S") then return end
      end
      local ref, bad = P.parse(text)
      if not ref then return say(bad) end
      local function in_terminal(...)
        local argv = { "pr", text, "--in", ctx.session_id, "--linger", ... }
        if ctx.client_id then argv[#argv + 1] = "--client"; argv[#argv + 1] = ctx.client_id end
        floating(ctx, "pr", argv)
      end
      local function fallback() return in_terminal() end -- it asks the same questions
      local prs = P.find(ref, 15) -- actions may run for 30 seconds
      if #prs == 0 then return say(P.not_found(ref)) end
      local pr = prs[1]
      if #prs > 1 then
        local items = {}
        for i, x in ipairs(prs) do
          items[i] = { id = tostring(i), icon = "folder", title = x.repo .. " #" .. ("%d"):format(x.number), detail = P.when(x.last) }
        end
        local id = prompt("pick", { title = "Which repository?", items = items }, fallback)
        if not id then return end
        pr = prs[tonumber(id)]
      end
      local s, why = P.creator(pr, P.created_at(pr))
      if not s then
        local items, by, world = {}, {}, P.world()
        for _, x in ipairs(pr.sessions) do
          P.place(P.describe(x), world)
          by[x.id] = x
          items[#items + 1] = { id = x.id, icon = "terminal", title = x.name, subtitle = x.note .. " · " .. x.folder, detail = P.when(x.used) }
        end
        if P.hint() then items[#items + 1] = { id = "none", icon = "folder", title = "None of these", subtitle = P.hint() } end
        local id = prompt("pick", { title = "Not sure: " .. why .. ". Choose one:", items = items, confirm = "Go" }, fallback)
        s = by[id or "none"]
        if not s then return end
      end
      P.place(P.describe(s), P.world()) -- again: the list can stay open for a while
      if s.state == "elsewhere" then return say(s.name .. " is running, but not in a tab of this Rex server.") end
      if s.state == "open" then
        P.focus(s.at)
        rex.client.queue("session.select", { session_id = s.at.session_id, window_id = s.at.window_id })
        return
      end
      local ok, reason = P.can_resume(s)
      if not ok then return say(s.name .. " is not running. " .. reason) end
      local choice = prompt("pick", { title = s.name .. ": " .. s.note, items = P.choices(s) },
        function() return in_terminal("--session", s.id) end)
      if choice == "pane" or choice == "tab" then in_terminal("--session", s.id, choice == "pane" and "--old-pane" or "--reopen") end
    end,
  }
  rex.action{
    name = "move_tab", title = "Agents: Move Tab to Session", category = "Agents",
    keywords = "move tab window session transfer split out",
    description = "Moves this tab, with its programs still running, to another session (created if needed)",
    args = { name = "string?" },
    run = function(ctx, args)
      local wid = window_of(ctx)
      if not wid then error("can't tell which tab this is", 0) end
      local name = args and args.name ~= "" and args.name or nil
      if not name then
        name = prompt("input", { title = "Move this tab to session", placeholder = "Session name", confirm = "Move" },
          function() return { message = "Use: rex-agents move-tab " .. ctx.session_id .. " " .. wid .. " NAME" } end)
        if type(name) ~= "string" or not name:match("%S") then return name end
      end
      local r, msg = A().move_tab(ctx.session_id, wid, name)
      if not r then return notice(msg, function() return { message = msg } end) end
    end,
  }

  -- The agy hook (rex-agents agy-hook install) reports "agy --conversation ID". This rule lets
  -- Rex restore it after a server restart; without it Rex keeps the report untrusted.
  local cok, cfg = pcall(function() A().reload_config(); return A().config end)
  if cok and type(rex.set) == "function" and type(rex.match) == "table" and rex.match.any then
    for _, program in ipairs(cfg.native_viewers) do
      rex.set("resume.trust.rex_agents_viewer_" .. program, { command = { program }, detect = true })
    end
  end
  if cok and cfg.agy and cfg.agy_native_resume and type(rex.set) == "function"
    and type(rex.match) == "table" and rex.match.uuid then
    rex.set("resume.trust.rex_agents_agy", { command = { "agy", "--conversation", rex.match.uuid } })
  end

  if keys.revive then rex.bind(keys.revive, "revive_agents") end
  if keys.open then rex.bind(keys.open, "open_project") end
end
