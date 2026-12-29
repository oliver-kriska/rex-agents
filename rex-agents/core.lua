-- rex-agents core: remember what runs in each Rex pane and bring it back.
--
-- Works both from `rex do` scripts (cli.lua, watch.lua) and from init.lua actions.
-- Uses only rex.* calls, io and os: no io.popen / os.execute (Rex forbids them), no
-- rex.sleep / rex.args (missing in init.lua).

local M = {}

local T = "com.superlogical.terminal"
local SHELL_FLAVOR = "com.superlogical.terminal.shell"
local HOME = os.getenv("HOME") or ""

-- ---- paths and settings ----------------------------------------------------------------------

local function env(name, default)
  local v = os.getenv(name)
  if v == nil or v == "" then return default end
  return v
end

M.paths = {
  state = env("REX_AGENTS_STATE", env("XDG_STATE_HOME", HOME .. "/.local/state") .. "/rex-agents"),
  templates = env("REX_AGENTS_TEMPLATES", HOME .. "/.config/rex/templates"),
  claude_sessions = env("REX_AGENTS_CLAUDE_SESSIONS", HOME .. "/.claude/sessions"),
  claude_projects = env("REX_AGENTS_CLAUDE_PROJECTS", HOME .. "/.claude/projects"),
  config = env("REX_AGENTS_CONFIG", HOME .. "/.config/rex/rex-agents.local.lua"),
}
M.paths.snap = M.paths.state .. "/panes.json"
M.paths.prev = M.paths.state .. "/panes.prev.json"
M.paths.pending = M.paths.state .. "/pending.json"
M.paths.names = M.paths.state .. "/names.json"
M.paths.notified = M.paths.state .. "/notified.json"
M.paths.idle = M.paths.state .. "/idle.json"
M.paths.last_template = M.paths.state .. "/last-template.json"

local REX_APP_BIN = HOME .. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS"
M.PATH = table.concat({ HOME .. "/.local/bin", HOME .. "/.amp/bin", HOME .. "/bin", "/opt/homebrew/bin",
  "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin", REX_APP_BIN, os.getenv("PATH") or "" }, ":")

-- Defaults; ~/.config/rex/rex-agents.local.lua (a Lua file returning a table) adds to them.
local function default_config()
  return {
    shells = { "zsh", "-zsh", "bash", "-bash", "sh", "fish", "login" },
    hub = false,
    hub_env = false,
    -- programs restarted with the same arguments
    viewers = {},
    -- Explicit opt-in to Rex's automatic detection of argument-free viewers.
    native_viewers = {},
    -- panes known by label + cwd suffix, restarted with a fixed command:
    --   labelled = { hub = { cwd_suffix = "/app", cmd = { "mix", "run", "--no-halt" } } }
    labelled = {},
    -- service panes known by label. Revive runs `rex do -s SESSION <action>` once per session
    -- with an idle service pane. In templates each label's command is the string given, or
    -- the running program's arguments when the value is `true`.
    services = { labels = {}, action = nil },
    -- seconds a saved pane whose block is gone is kept (server still starting, session hidden)
    keep_missing = 7 * 86400,
    -- after a server restart, one macOS notification saying how many panes revive can bring back
    notify = true,
    -- Revive restarts Claude in a pane last seen running on a server without native resume
    -- (preview.24 or older): that server recorded nothing, so a newer server has nothing to restore
    revive_pre_native_claude = true,
    -- record and revive the Antigravity CLI (agy) like Amp: its open conversation, then --conversation ID
    agy = true,
    -- keep the options Amp was started with (--mode, --model, …) when it is started again
    amp_flags = true,
    -- trust the resume command that rex-agents' agy hook reports, so Rex itself restores agy
    -- (install the hook with: rex-agents agy-hook install)
    agy_native_resume = false,
    -- where to look when rex-agents pr finds no session or is not sure which one
    pr_not_found_hint = nil,
  }
end

local function set_of(list)
  local s = {}
  for _, v in ipairs(list) do s[v] = true end
  return s
end

local SHELLS, VIEWERS = {}, {}
local ENV_WANTED = { "CLAUDE_CODE_RELAUNCH_RESUME_HINT_FLAGS" }
local proc_cache = {}
M.SHELLS = SHELLS

local function config_text()
  local f = io.open(M.paths.config, "r")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

local function build_config(text)
  local config = default_config()
  if text then
    local chunk = assert((loadstring or load)(text, "@" .. M.paths.config))
    local extra = chunk()
    if type(extra) == "table" then
      for _, v in ipairs(extra.viewers or {}) do table.insert(config.viewers, v) end
      for _, v in ipairs(extra.native_viewers or {}) do
        assert(type(v) == "string" and v:match("^[%w][%w_-]*$"), "native_viewers requires bare program names")
        table.insert(config.native_viewers, v)
        table.insert(config.viewers, v)
      end
      for _, v in ipairs(extra.shells or {}) do table.insert(config.shells, v) end
      for k, v in pairs(extra.labelled or {}) do config.labelled[k] = v end
      if extra.services then
        for k, v in pairs(extra.services.labels or {}) do config.services.labels[k] = v end
        if extra.services.action then config.services.action = extra.services.action end
      end
      if extra.keep_missing then config.keep_missing = extra.keep_missing end
      if extra.notify ~= nil then config.notify = extra.notify end
      if extra.revive_pre_native_claude ~= nil then
        assert(type(extra.revive_pre_native_claude) == "boolean", "revive_pre_native_claude must be true or false")
        config.revive_pre_native_claude = extra.revive_pre_native_claude
      end
      for _, key in ipairs({ "amp_flags", "agy_native_resume" }) do
        if extra[key] ~= nil then
          assert(type(extra[key]) == "boolean", key .. " must be true or false")
          config[key] = extra[key]
        end
      end
      if extra.agy ~= nil then
        assert(type(extra.agy) == "boolean", "agy must be true or false")
        config.agy = extra.agy
      end
      config.hub = extra.hub == true
      config.hub_env = extra.hub_env == true
      if extra.resume_prompt ~= nil then
        assert(type(extra.resume_prompt) == "string", "resume_prompt must be a string")
        config.resume_prompt = extra.resume_prompt
      end
      if extra.pr_not_found_hint ~= nil then
        assert(type(extra.pr_not_found_hint) == "string", "pr_not_found_hint must be a string")
        config.pr_not_found_hint = extra.pr_not_found_hint
      end
    end
  end
  return config, set_of(config.shells), set_of(config.viewers)
end

local function apply_config(config, shells, viewers)
  M.config = config
  for k in pairs(SHELLS) do SHELLS[k] = nil end
  for k in pairs(VIEWERS) do VIEWERS[k] = nil end
  for k, v in pairs(shells) do SHELLS[k] = v end
  for k, v in pairs(viewers) do VIEWERS[k] = v end
  ENV_WANTED[2] = config.hub and "HUB_NAME" or nil
  proc_cache = {} -- cached environments may have been collected with a different allowlist
  M.config_warning = nil
end

local last_text, bad_texts = config_text(), {}
-- Initial loading remains strict, including for one-shot CLI commands.
do
  local ok, config, shells, viewers = pcall(build_config, last_text)
  if not ok then error("rex-agents config " .. M.paths.config .. ": " .. tostring(config), 0) end
  apply_config(config, shells, viewers)
end

function M.reload_config()
  local text = config_text()
  if text == last_text then return false, M.config_warning end
  last_text = text
  local valid, next_config, next_shells, next_viewers = pcall(build_config, text)
  if not valid then
    M.config_warning = "rex-agents config " .. M.paths.config .. ": " .. tostring(next_config) .. "; keeping last good config"
    if not bad_texts[text] then print(M.config_warning); bad_texts[text] = true end
    return false, M.config_warning
  end
  apply_config(next_config, next_shells, next_viewers)
  return true
end

-- ---- small helpers ---------------------------------------------------------------------------

-- In a table: Rex can restore an older value of a plain upvalue after a caught error.
local publication = { deadline = nil }
local function exec(argv, opts)
  opts = opts or {}
  opts.env = opts.env or {}
  opts.env.PATH = opts.env.PATH or M.PATH
  opts.timeout = opts.timeout or 30
  if publication.deadline then
    local remaining = publication.deadline - os.time()
    if remaining <= 0 then error("agent publication deadline reached", 0) end
    opts.timeout = math.min(opts.timeout, remaining)
  end
  return rex.exec(argv, opts)
end
M.exec = exec

local function basename(p) return (p:gsub("/+$", ""):match("([^/]+)$")) or p end
M.basename = basename

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

local function starts_with(s, p) return s:sub(1, #p) == p end
local function ends_with(s, p) return p == "" or s:sub(-#p) == p end

local function split_ws(s)
  local out = {}
  for w in s:gmatch("%S+") do out[#out + 1] = w end
  return out
end

local function slice(t, i, j)
  local out = {}
  for k = i, j or #t do out[#out + 1] = t[k] end
  return out
end

local function concat(a, b)
  local out = {}
  for _, v in ipairs(a) do out[#out + 1] = v end
  for _, v in ipairs(b) do out[#out + 1] = v end
  return out
end

local function list_eq(a, b)
  if a == nil or b == nil then return a == b end
  if #a ~= #b then return false end
  for i = 1, #a do if a[i] ~= b[i] then return false end end
  return true
end

-- POSIX shell quoting, same output as Python's shlex.quote / shlex.join.
function M.quote(s)
  s = tostring(s)
  if s == "" then return "''" end
  if not s:find("[^%w@%%+=:,%./%-_]") then return s end
  return "'" .. s:gsub("'", "'\"'\"'") .. "'"
end

function M.join(argv)
  local out = {}
  for i, a in ipairs(argv) do out[i] = M.quote(a) end
  return table.concat(out, " ")
end

-- POSIX shell word splitting (quotes and backslashes), like Python's shlex.split.
function M.split(s)
  local out, cur, have, i, n = {}, {}, false, 1, #s
  while i <= n do
    local c = s:sub(i, i)
    if c == "'" then
      local j = s:find("'", i + 1, true)
      if not j then error("unterminated quote in: " .. s, 0) end
      cur[#cur + 1] = s:sub(i + 1, j - 1); have = true; i = j + 1
    elseif c == '"' then
      i = i + 1; have = true
      while i <= n and s:sub(i, i) ~= '"' do
        local d = s:sub(i, i)
        if d == "\\" and i < n and s:sub(i + 1, i + 1):find('[\\"$`\n]') then
          cur[#cur + 1] = s:sub(i + 1, i + 1); i = i + 2
        else
          cur[#cur + 1] = d; i = i + 1
        end
      end
      if i > n then error("unterminated quote in: " .. s, 0) end
      i = i + 1
    elseif c == "\\" and i < n then
      cur[#cur + 1] = s:sub(i + 1, i + 1); have = true; i = i + 2
    elseif c:find("%s") then
      if have then out[#out + 1] = table.concat(cur); cur = {}; have = false end
      i = i + 1
    else
      cur[#cur + 1] = c; have = true; i = i + 1
    end
  end
  if have then out[#out + 1] = table.concat(cur) end
  return out
end

-- Lowercase, runs of anything but a-z0-9 become "-" (template file names).
function M.slug(s)
  local r = tostring(s or ""):lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if r == "" then return "session" end
  return r
end

local function is_default_window_label(label)
  return label == nil or label:match("^Window [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]$") ~= nil
end
M.is_default_window_label = is_default_window_label

local function home_tilde(p)
  if p and HOME ~= "" and (p == HOME or starts_with(p, HOME .. "/")) then return "~" .. p:sub(#HOME + 1) end
  return p
end

local function expand_home(p)
  if p == "~" then return HOME end
  if p and starts_with(p, "~/") then return HOME .. p:sub(2) end
  return p
end
M.expand_home = expand_home

-- ---- JSON with a stable key order (templates are edited by hand) -----------------------------

local KEY_ORDER = {}
for i, k in ipairs({
  -- top level of panes.json and of a template
  "version", "server", "name", "saved_at", "panes", "windows", "blocks",
  -- a saved pane
  "kind", "fresh", "revive", "note", "session_id", "session", "window",
  -- a template block (label/cwd are also the next keys of a saved pane), window, split
  "label", "cwd", "cmd", "resume", "hold", "hub_name", "layout", "split", "block", "direction", "ratio", "before", "after",
  -- rest of a saved pane
  "seen", "alive_on",
}) do KEY_ORDER[k] = i end

local ARRAY_KEYS = set_of({ "fresh", "revive", "windows", "argv", "pids" })

local function num(x)
  if x == math.floor(x) and math.abs(x) < 2 ^ 53 then return string.format("%d", x) end
  for _, p in ipairs({ 15, 16, 17 }) do
    local s = string.format("%." .. p .. "g", x)
    if tonumber(s) == x then return s end
  end
  return string.format("%.17g", x)
end

local function str(s)
  return '"' .. s:gsub('[%c"\\]', function(c)
    local m = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t", ["\b"] = "\\b", ["\f"] = "\\f" }
    return m[c] or string.format("\\u%04x", c:byte())
  end) .. '"'
end

local function is_array(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  if n == 0 then return nil end
  for i = 1, n do if t[i] == nil then return false end end
  return true
end

local function encode(v, ind, key)
  local tv = type(v)
  if v == nil then return "null" end
  if tv == "boolean" then return v and "true" or "false" end
  if tv == "number" then return num(v) end
  if tv == "string" then return str(v) end
  if tv ~= "table" then error("can't encode " .. tv, 0) end
  local arr = is_array(v)
  if arr == nil then return ARRAY_KEYS[key] and "[]" or "{}" end
  local pad, inner = string.rep("  ", ind), string.rep("  ", ind + 1)
  local parts = {}
  if arr then
    for _, x in ipairs(v) do parts[#parts + 1] = inner .. encode(x, ind + 1, nil) end
    return "[\n" .. table.concat(parts, ",\n") .. "\n" .. pad .. "]"
  end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = tostring(k) end
  table.sort(keys, function(a, b)
    local oa, ob = KEY_ORDER[a] or 1000, KEY_ORDER[b] or 1000
    if oa ~= ob then return oa < ob end
    return a < b
  end)
  for _, k in ipairs(keys) do
    parts[#parts + 1] = inner .. str(k) .. ": " .. encode(v[k], ind + 1, k)
  end
  return "{\n" .. table.concat(parts, ",\n") .. "\n" .. pad .. "}"
end

function M.encode(v) return encode(v, 0, nil) end

local function read_file(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end
M.read_file = read_file

function M.read_json(path)
  local s = read_file(path)
  if not s then return nil end
  local v = rex.json.decode(s)
  return v
end

local function mkdir(dir)
  local r, err = exec({ "mkdir", "-p", "-m", "700", dir })
  if not r then error(err, 0) end
end

-- Write atomically: temp file in the same directory, then rename over the target.
local function write_file(path, text, mode)
  local dir = path:match("^(.*)/[^/]+$")
  mkdir(dir)
  local tmp = string.format("%s.tmp-%d-%d", path, os.time(), math.random(1, 1e9))
  local f = assert(io.open(tmp, "w"))
  if mode then
    local ok, r = pcall(exec, { "chmod", mode, tmp })
    if not ok or not r or not r.ok then
      f:close(); os.remove(tmp); error("cannot protect state file " .. path, 0)
    end
  end
  local written, why = f:write(text)
  local closed, problem = f:close()
  if not written or not closed then os.remove(tmp); error(why or problem, 0) end
  local ok, err = os.rename(tmp, path)
  if not ok then os.remove(tmp); error(err, 0) end
end

function M.write_json(path, data, mode)
  write_file(path, M.encode(data) .. "\n", mode)
end

-- ---- Rex -------------------------------------------------------------------------------------

function M.sessions()
  local r, err = rex.call("session.list")
  if not r then error("session.list: " .. tostring(err), 0) end
  return r.sessions or {}
end

-- A `rex do` script may only read or write a session it is attached to (init.lua actions
-- always may). Attach when a call is refused for that reason, then retry once. Attachments
-- last as long as the script.
local function not_attached(err) return err ~= nil and tostring(err):find("not attached", 1, true) ~= nil end

local function attach(sid)
  if not rex.session.attach or not sid then return nil end
  return rex.session.attach{ session_id = sid }
end

-- rex.call of a session method, attaching to the sessions SIDS and retrying once when refused.
local function session_call(method, params, sids)
  local r, err = rex.call(method, params)
  if r == nil and not_attached(err) then
    for _, sid in ipairs(sids) do attach(sid) end
    r, err = rex.call(method, params)
  end
  return r, err
end
M.session_call = session_call

function M.raw_view(sid)
  local v, err = rex.session.view{ session_id = sid }
  if v then return v end
  if not_attached(err) then
    local a = attach(sid)
    if a and a.view then return a.view end
  end
  return nil, err
end

-- rex.block.call on a terminal block of session SID, attaching first if needed.
function M.block_call(sid, method, args)
  args.session_id = sid
  local r, err = rex.block.call(T, method, args)
  if r == nil and not_attached(err) and attach(sid) then
    r, err = rex.block.call(T, method, args)
  end
  return r, err
end
local block_call = M.block_call

-- Observation only: never persist or execute the command supplied by a native report.
-- A successful empty read is not evidence that native startup finished or was allowed.
function M.native_resume(sid, bid, process)
  local ok, r, err = pcall(M.block_call, sid, "program_resume_records", { block_id = bid })
  if not ok or not r then
    local unsupported = ok and tostring(err):find('method not found: "program_resume_records"', 1, true)
      and tostring(err):find("code=method_not_found", 1, true)
    return { state = unsupported and "unsupported" or "unavailable" }
  end
  if type(r) ~= "table" or type(r.records) ~= "table" then return { state = "unavailable" } end
  local n = 0
  for k, record in pairs(r.records) do
    n = n + 1
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 or type(record) ~= "table"
      or type(record.owner) ~= "table" or type(record.owner.pid) ~= "number"
      or type(record.owner.name) ~= "string" or type(record.program) ~= "string"
      or type(record.reported_at) ~= "string" then return { state = "unavailable" } end
  end
  if n ~= #r.records then return { state = "unavailable" } end
  if n == 0 then return { state = "no_record" } end
  process = process or M.block_call(sid, "process", { block_id = bid })
  if not process then return { state = "unavailable" } end
  local owners = {}
  for _, p in ipairs(process.ancestors or {}) do owners[p.pid] = p.name end
  if process.foreground then owners[process.foreground.pid] = process.foreground.name end
  -- Claude /restart leaves the original process in the foreground. Only its
  -- session-bearing descendant may supply a child-owned Claude report.
  local fg = process.foreground
  for _, record in ipairs(r.records) do
    if record.program == "claude" and not owners[record.owner.pid] and fg and not SHELLS[fg.name] then
      local argv = M.argv(fg.pid)
      local child = argv and basename(argv[1]) == "claude" and M.claude_child(fg.pid)
      if child then
        local name = exec({ "ps", "-p", tostring(child), "-o", "comm=" })
        if name and name.ok then owners[child] = basename(name.stdout:gsub("%s+$", "")) end
      end
      break
    end
  end
  local selected
  for _, record in ipairs(r.records) do
    if record.owner.name ~= "" and owners[record.owner.pid] == record.owner.name then
      if not selected or record.chosen then selected = record end
      if record.chosen then break end
    end
  end
  if not selected then return { state = "unmatched" } end
  local owner_path = fg and fg.pid == selected.owner.pid and fg.program_path or nil
  return { state = "reported", record = { owner = { pid = selected.owner.pid, name = selected.owner.name }, program = selected.program,
    source = selected.source, program_path = selected.program_path or selected.owner.program_path or owner_path,
    reported_at = selected.reported_at, chosen = selected.chosen == true, trusted = selected.trusted == true,
    rule = selected.rule, untrusted_reason = selected.untrusted_reason } }
end

-- Read once per inspected leaf, only when a caller needs native ownership.
-- A picker selection gets a new observation at execution, outside this view.
local function leaf_native(sid, leaf)
  if not leaf.native then leaf.native = M.native_resume(sid, leaf.block_id, leaf.process) end
  return leaf.native
end

-- What the server a program last ran on (its alive_on) answered about native resume. KIND is set
-- only while the program runs. "unsupported" means that server could not record the program, so
-- no later server can restore it natively. A failed read while it runs keeps that server's earlier
-- answer. Saves from before alive_state existed hold the same answer in state when the entry was
-- written under alive_on (SNAP_SERVER is the server the previous save was taken under).
local function alive_native_state(current, previous, server, kind, snap_server)
  local before = previous and previous.native
  local known = before and before.alive_state
  if known == nil and before and previous.alive_on ~= nil and previous.alive_on == snap_server then known = before.state end
  if not kind then return known end
  if current.state ~= "unavailable" then return current.state end
  if previous and previous.alive_on == server and known ~= nil then return known end
  return current.state
end

-- Only process-based classification proves a replacement program. Label-based service
-- entries and unknown foreground children may still be running shell startup code.
local function native_observation(current, leaf, previous, server, kind, snap_server)
  local record = current.record
  local old = previous and previous.native and previous.native.record
  local observed_on = record and server
  local observed_process = record and { pid = leaf.pid, name = leaf.fg }
  local old_server = old and (previous.native.observed_on or previous.alive_on)
  local old_process = old and (previous.native.observed_process or old.owner)
  local replacement = kind and kind ~= "services" and kind ~= "labelled" and leaf.pid and leaf.fg and not SHELLS[leaf.fg]
  if not record and old and (((previous.uncertain or old_server ~= server) and not replacement)
    or (old_server == server and old_process.pid == leaf.pid and old_process.name == leaf.fg)) then
    record, observed_on, observed_process = old, old_server, old_process
  end
  return { state = current.state, record = record, observed_on = observed_on, observed_process = observed_process,
    alive_state = alive_native_state(current, previous, server, kind, snap_server) }
end

-- A Claude pane whose program last ran on a server without program_resume_records (preview.24 or
-- older) has no record that any later server could restore. After such an upgrade ordinary Revive
-- may bring it back, but only once this server answers with an empty list for the pane.
function M.pre_native_claude(entry, observation)
  return M.config.revive_pre_native_claude ~= false and entry.kind == "claude"
    and observation ~= nil and observation.state == "no_record"
    and type(entry.native) == "table" and entry.native.alive_state == "unsupported"
end

function M.native_recovery_reason(entry, observation)
  if entry.kind == "agy" and M.config.agy == false then return "agy is disabled", "agy is disabled" end
  if entry.uncertain then return "previous agent exit is unconfirmed", "Previous agent may still be running" end
  if observation and observation.state == "unmatched" then
    return "native record owner could not be confirmed", "Native recovery is unresolved"
  end
  local record = (observation and observation.record) or (entry.native and entry.native.record)
  -- Rex restores only a trusted record. For agy (reported by rex-agents' optional hook) an
  -- untrusted one means the trust rule is off, so Revive keeps bringing it back.
  if record and not (entry.kind == "agy" and record.trusted ~= true) then
    return "native resume was reported; restore outcome is unknown, ordinary Revive is disabled",
      "Native resume reported; outcome unknown"
  end
  if entry.kind == "claude" and (not observation or observation.state ~= "unsupported")
    and not M.pre_native_claude(entry, observation) then
    return "native Claude recovery is unresolved; ordinary Revive is disabled (see status)",
      "Rex handles Claude recovery"
  end
end

-- A service action can touch every configured service pane, including busy ones.
local function native_service_conflict(view, panes)
  for _, w in ipairs(view.windows) do
    for _, leaf in ipairs(M.leaves(w.layout)) do
      local e = panes[leaf.block_id] or {}
      if e.kind == "services" or M.config.services.labels[leaf.label] ~= nil then
        local observation = leaf_native(view.session_id, leaf)
        local reason = M.native_recovery_reason(e, observation)
          or (observation.state == "unavailable" and "native resume records unavailable")
        if reason then return "session-wide services blocked: " .. tostring(leaf.label or leaf.block_id) .. ": " .. reason end
      end
    end
  end
end

local function file_url_path(u)
  return (u:gsub("^file://[^/]*", ""):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function leaf_info(sid, id, labels)
  local info = { block_id = id, label = labels[id] }
  local pw = block_call(sid, "pwd", { block_id = id })
  if pw and pw.pwd then info.cwd = file_url_path(pw.pwd) end
  local pr = block_call(sid, "process", { block_id = id })
  if pr and pr.foreground then
    info.fg = pr.foreground.name
    info.argv0 = pr.foreground.argv0
    info.pid = pr.foreground.pid
    if not info.cwd then info.cwd = pr.foreground.cwd end
  end
  info.process = pr
  return info
end

local function walk(sid, n, labels)
  if n == nil then return nil end
  if n.block_id then return leaf_info(sid, n.block_id, labels) end
  local s = n.split
  if not s then return nil end
  return { direction = s.direction, ratio = s.ratio, before = walk(sid, s.before, labels), after = walk(sid, s.after, labels) }
end

-- { session_id, label, windows = { { window_id, label, layout } } }, tiled layers only.
function M.view(sid)
  local v = M.raw_view(sid)
  if not v then return nil end
  local ws = {}
  for _, w in ipairs(v.windows or {}) do
    for _, l in ipairs(w.layers or {}) do
      if l.kind == "tiled" then
        local labels = {}
        for _, b in ipairs(l.blocks or {}) do labels[b.block_id] = b.label end
        ws[#ws + 1] = { window_id = w.window_id, label = w.label, layout = walk(v.session_id or sid, l.layout, labels) }
      end
    end
  end
  return { session_id = v.session_id or sid, label = v.label, windows = ws }
end

function M.leaves(node, out)
  out = out or {}
  if not node then return out end
  if node.block_id then
    out[#out + 1] = node
  else
    M.leaves(node.before, out)
    M.leaves(node.after, out)
  end
  return out
end

-- Every session's tiled panes. Reads all foreground programs' argv in one go.
function M.snapshot()
  local out = {}
  for _, s in ipairs(M.sessions()) do
    local v = M.view(s.session_id)
    if v then out[#out + 1] = v end
  end
  M.prefetch_views(out)
  return out
end

-- Identity of the running server; changes when it restarts. Rex's instance_id; servers that don't
-- report one get "PID@lstart", the format earlier versions (and the Python one) stored.
function M.server_id()
  local st = rex.call("server.status")
  if type(st) ~= "table" then return nil end
  if type(st.instance_id) == "string" and st.instance_id ~= "" then return st.instance_id end
  return M.legacy_server_id(st)
end

-- "PID@lstart" of the server, to recognise alive_on values saved before instance_id was used.
function M.legacy_server_id(st)
  st = st or rex.call("server.status")
  local pid = type(st) == "table" and st.pid
  if not pid then return nil end
  local r = exec({ "ps", "-o", "lstart=", "-p", tostring(pid) })
  if not r or not r.ok then return nil end
  return string.format("%d@%s", pid, trim(r.stdout))
end

-- Whether a saved alive_on/server value means the server running now (SERVER), also in the legacy
-- format. LEGACY is computed only when needed and cached in the table CACHE.
function M.same_server(v, server, cache)
  if v == nil or server == nil then return false end
  if v == server then return true end
  if not v:find("@", 1, true) then return false end
  if cache.legacy == nil then cache.legacy = M.legacy_server_id() or false end
  return cache.legacy ~= false and v == cache.legacy
end

-- ---- processes -------------------------------------------------------------------------------

-- Exact argv comes from procargs.js (sysctl KERN_PROCARGS2 through osascript), one call for all
-- the panes of a snapshot. The only environment variables read are Claude Code's relaunch hint and
-- HUB_NAME; the rest of a process's environment is never read or stored.
local HERE = (debug.getinfo(1, "S").source:match("^@?(.*)/[^/]+$")) or "."
local PROCARGS = HERE .. "/procargs.js"

function M.prefetch(pids, keep)
  if not keep then proc_cache = {} end
  if #pids == 0 then return end
  local argv = { "osascript", "-l", "JavaScript", PROCARGS }
  for _, n in ipairs(ENV_WANTED) do argv[#argv + 1] = "--env"; argv[#argv + 1] = n end
  for _, p in ipairs(pids) do argv[#argv + 1] = tostring(p) end
  local r = exec(argv)
  if not r or not r.ok then return end
  local d = rex.json.decode(r.stdout)
  if type(d) ~= "table" then return end
  for pid, info in pairs(d) do proc_cache[tonumber(pid)] = info end
end

-- Read the argv of every foreground program in these views (from M.view / M.snapshot).
function M.prefetch_views(views)
  local pids = {}
  for _, v in ipairs(views) do
    for _, w in ipairs(v.windows) do
      for _, leaf in ipairs(M.leaves(w.layout)) do
        if leaf.pid and not SHELLS[leaf.fg] then pids[#pids + 1] = leaf.pid end
      end
    end
  end
  M.prefetch(pids)
end

local function procinfo(pid)
  pid = tonumber(pid)
  if proc_cache[pid] == nil then
    M.prefetch({ pid }, true)
    if proc_cache[pid] == nil then proc_cache[pid] = false end
  end
  return proc_cache[pid] or nil
end

-- argv of a process. Falls back to `ps`, which joins arguments with spaces (so a quoted prompt
-- comes back as several words), only when procargs.js can't read the process.
function M.argv(pid)
  local info = procinfo(pid)
  if info and info.argv and #info.argv > 0 then return info.argv end
  local r = exec({ "ps", "-ww", "-o", "args=", "-p", tostring(pid) })
  if not r or not r.ok then return nil end
  local a = split_ws(r.stdout)
  if #a == 0 then return nil end
  return a
end

function M.proc_env(pid, name)
  local info = procinfo(pid)
  return info and info.env and info.env[name] or nil
end

-- A bare executable matches its absolute argv[0] too; arguments must match whole words.
-- Never use the whitespace-split ps fallback for duplicate detection.
function M.argv_prefix(argv, cmd)
  if not argv or not cmd or #cmd == 0 or #argv < #cmd then return false end
  for i, word in ipairs(cmd) do
    local actual = argv[i]
    if i == 1 and not word:find("/", 1, true) then actual = basename(actual) end
    if actual ~= word then return false end
  end
  return true
end

-- Read exact argv only for possible matches. ps is a candidate filter, never the verdict.
-- Include parents so a match below a foreground wrapper can be attributed to its Rex pane.
function M.labelled_processes()
  local r, err = exec({ "ps", "-ww", "-axo", "pid=,ppid=,args=" })
  if not r or not r.ok then error("cannot check labelled processes: " .. tostring(err or (r and r.stderr)), 0) end
  local pids, parents = {}, {}
  for line in r.stdout:gmatch("[^\n]+") do
    local pid, parent, args = line:match("^%s*(%d+)%s+(%d+)%s+(.*)$")
    if pid then
      parents[tonumber(pid)] = tonumber(parent)
      for _, config in pairs(M.config.labelled) do
        if not config.running and args:find(basename(config.cmd[1]), 1, true) then
          pids[#pids + 1] = pid
          break
        end
      end
    end
  end
  local matches = {}
  if #pids == 0 then return matches, parents end
  local result, why = exec(concat({ "osascript", "-l", "JavaScript", PROCARGS }, pids))
  local data = result and result.ok and rex.json.decode(result.stdout)
  if type(data) ~= "table" then error("cannot read exact labelled argv: " .. tostring(why), 0) end
  for _, pid in ipairs(pids) do
    if not data[pid] then
      local alive = exec({ "ps", "-p", pid, "-o", "pid=" })
      if not alive or alive.ok then error("cannot rule out a labelled program at pid " .. pid .. ": argv unavailable", 0) end
    end
  end
  for pid, info in pairs(data) do
    for label, config in pairs(M.config.labelled) do
      if not config.running and M.argv_prefix(info.argv, config.cmd) then
        matches[label] = matches[label] or {}
        table.insert(matches[label], tonumber(pid))
      end
    end
  end
  for _, list in pairs(matches) do table.sort(list) end
  return matches, parents
end

function M.process_location(pid, parents, views)
  local ancestors = {}
  while pid and pid > 0 and not ancestors[pid] do
    ancestors[pid] = true
    pid = parents[pid]
  end
  for _, v in ipairs(views) do
    for _, w in ipairs(v.windows) do
      for _, leaf in ipairs(M.leaves(w.layout)) do
        if ancestors[leaf.pid] then return v, leaf end
      end
    end
  end
end

-- macOS nc -Uz connects but exits 1 even on success. Empty stdin without -z closes immediately
-- after connecting, sends no payload, and distinguishes a listener from a stale socket file.
function M.socket_answers(path)
  local r, err = exec({ "/usr/bin/nc", "-U", "-w", "1", expand_home(path) },
    { stdin = "", timeout = 2, stdout = false, stderr = false })
  if not r then error("socket probe failed: " .. tostring(err), 0) end
  return r.ok
end

function M.labelled_running(label, matches, parents, views)
  local running = M.config.labelled[label].running
  if running then
    if M.socket_answers(running.socket) then return "already running (" .. basename(running.socket) .. " answers)" end
    return nil -- this probe overrides argv, including while a wrapper starts its runtime
  end
  if not matches then matches, parents = M.labelled_processes() end
  local pid = matches[label] and matches[label][1]
  if not pid then return nil end
  local v, leaf = M.process_location(pid, parents, views or M.snapshot())
  return "already running (pid " .. pid .. (v and (", in " .. (v.label or v.session_id) .. " / " .. (leaf.label or leaf.block_id)) or "") .. ")"
end

-- Templates contain shell text, not argv. Guard only a complete command equal to the configured
-- argv; shell compositions and wrappers are not inferred to be the same program.
function M.labelled_command(text)
  local ok, argv = pcall(M.split, text)
  if not ok then return nil end
  for label, config in pairs(M.config.labelled) do
    if list_eq(argv, config.cmd) then return label end
  end
end

function M.labelled_warnings(views, snap, matches, parents)
  local warnings = {}
  for label, config in pairs(M.config.labelled) do
    local found = false
    for _, v in ipairs(views) do
      for _, w in ipairs(v.windows) do
        for _, leaf in ipairs(M.leaves(w.layout)) do
          if leaf.label == label and ends_with(leaf.cwd or "", config.cwd_suffix or "") then found = true end
        end
      end
    end
    if not found then warnings[#warnings + 1] = label .. ": configuration matches no pane" end
    for _, pid in ipairs(matches[label] or {}) do
      local v, leaf = M.process_location(pid, parents, views)
      if v and (leaf.label ~= label or not ends_with(leaf.cwd or "", config.cwd_suffix or "")) then
        warnings[#warnings + 1] = label .. ": runs in " .. (v.label or v.session_id) .. "/" .. (leaf.label or leaf.block_id) .. ", not in its labelled pane"
      end
    end
    for _, e in pairs(snap.panes) do
      if e.kind == "labelled" and e.label == label and not list_eq(e.revive, config.cmd) then
        warnings[#warnings + 1] = label .. ": saved revive differs from current config cmd (revive uses current config)"
      end
    end
  end
  table.sort(warnings)
  return warnings
end

-- ---- Claude Code -----------------------------------------------------------------------------

local C_VALUE = set_of({ "--model", "--permission-mode", "--settings", "--append-system-prompt", "--system-prompt",
  "--agent", "--effort", "--fallback-model", "--setting-sources", "--name", "-n",
  "--permission-prompt-tool", "--output-format", "--input-format", "--debug-file" })
local C_MULTI = set_of({ "--allowed-tools", "--allowedTools", "--disallowed-tools", "--disallowedTools", "--add-dir",
  "--mcp-config", "--plugin-dir", "--tools", "--betas", "--dangerously-load-development-channels", "--channels" })
local C_DROP_VALUE = set_of({ "--resume", "-r", "--session-id", "--from-pr" })
local C_DROP = set_of({ "--continue", "-c", "--fork-session", "-p", "--print" })

-- Launch flags without the conversation selector or a prompt.
function M.claude_flags(args)
  local out, i, n = {}, 1, #args
  while i <= n do
    local a = args[i]
    if a == "--" then break end -- all remaining arguments are positional prompt text
    local key = a:match("^([^=]*)")
    local has_eq = a:find("=", 1, true) ~= nil
    if C_DROP_VALUE[key] then
      if has_eq or i + 1 > n or starts_with(args[i + 1], "-") then i = i + 1 else i = i + 2 end
    elseif C_DROP[key] then
      i = i + 1
    elseif C_VALUE[key] and not has_eq then
      out[#out + 1] = a
      if args[i + 1] then out[#out + 1] = args[i + 1] end
      i = i + 2
    elseif C_MULTI[key] and not has_eq then
      out[#out + 1] = a
      i = i + 1
      while i <= n and not starts_with(args[i], "-") and (key == "--add-dir" or not args[i]:find("%s")) do
        out[#out + 1] = args[i]
        i = i + 1
      end
    else
      if starts_with(a, "-") then out[#out + 1] = a end
      -- anything else is a prompt: drop it
      i = i + 1
    end
  end
  return M.dedupe_flags(out)
end

-- Drop a flag group (a flag and the values after it) identical to an earlier one. Claude Code's
-- relaunch (/restart, auto-update) passes the original arguments again, so `--allowed-tools X`
-- groups repeat once per relaunch.
function M.dedupe_flags(flags)
  local groups, cur = {}, nil
  for _, a in ipairs(flags) do
    if starts_with(a, "-") or not cur then
      cur = { a }
      groups[#groups + 1] = cur
    else
      cur[#cur + 1] = a
    end
  end
  local out, seen = {}, {}
  for _, g in ipairs(groups) do
    local k = table.concat(g, "\0")
    if not seen[k] then
      seen[k] = true
      for _, a in ipairs(g) do out[#out + 1] = a end
    end
  end
  return out
end

-- Claude Code's sessions/<pid>.json. Claude Code has been seen leaving stray characters after the
-- object (a trailing "}"), which makes the whole file invalid JSON; only the leading object is read.
function M.leading_json_object(s)
  if type(s) ~= "string" then return nil end
  local start = s:find("{", 1, true)
  if not start then return nil end
  local depth, in_str, esc = 0, false, false
  for i = start, #s do
    local c = s:sub(i, i)
    if in_str then
      if esc then esc = false elseif c == "\\" then esc = true elseif c == '"' then in_str = false end
    elseif c == '"' then in_str = true
    elseif c == "{" then depth = depth + 1
    elseif c == "}" then
      depth = depth - 1
      if depth == 0 then return s:sub(start, i) end
    end
  end
  return nil
end

function M.claude_session(pid)
  local raw = read_file(M.paths.claude_sessions .. "/" .. tostring(pid) .. ".json")
  if not raw then return nil end
  local ok, d = pcall(rex.json.decode, raw)
  if ok and type(d) == "table" then return d end
  local obj = M.leading_json_object(raw)
  if not obj then return nil end
  ok, d = pcall(rex.json.decode, obj)
  return ok and type(d) == "table" and d or nil
end

-- The sessions file of a running Claude Code: its own, or its relaunched child's (see claude_child).
function M.claude_session_of(pid)
  local d = M.claude_session(pid)
  if type(d) == "table" and d.sessionId then return d, pid end
  local c = M.claude_child(pid)
  if c then return M.claude_session(c), c end
  return d, pid
end

-- After /restart or an auto-update, Claude Code keeps the first `claude` process (the pane's
-- foreground) and runs the new version as its child; only the child has a sessions file. Returns
-- the pid of the first descendant (two levels deep) that has one.
function M.claude_child(pid)
  local function children(p)
    local r = exec({ "pgrep", "-P", tostring(p) })
    local out = {}
    if r and r.ok then for c in r.stdout:gmatch("%d+") do out[#out + 1] = tonumber(c) end end
    return out
  end
  for _, c in ipairs(children(pid)) do
    local ok, d = pcall(M.claude_session, c)
    if ok and type(d) == "table" and d.sessionId then return c end
    for _, g in ipairs(children(c)) do
      local ok2, d2 = pcall(M.claude_session, g)
      if ok2 and type(d2) == "table" and d2.sessionId then return g end
    end
  end
  return nil
end

local function claude_entry(pid, argv)
  local ok, d = pcall(M.claude_session, pid)
  local child
  if not ok or type(d) ~= "table" or not d.sessionId then
    child = M.claude_child(pid)
    if child then
      pid, d = child, M.claude_session(child)
      argv = M.argv(child) or argv
    end
  end
  -- set by /restart: the flags the conversation was launched with (empty means "use argv")
  local hint = M.proc_env(pid, "CLAUDE_CODE_RELAUNCH_RESUME_HINT_FLAGS")
  local flags
  if hint ~= nil and hint:match("%S") then
    local ok2, v = pcall(M.split, hint)
    flags = ok2 and M.dedupe_flags(v) or M.claude_flags(slice(argv, 2))
  else
    flags = M.claude_flags(slice(argv, 2))
  end
  if type(d) ~= "table" then d = nil end
  local sid = d and d.sessionId
  if not sid then -- last resort: the conversation it was started with
    for i = 2, #argv - 1 do
      if (argv[i] == "--resume" or argv[i] == "-r") and argv[i + 1]:match("^%x+%-%x+%-%x+%-%x+%-%x+$") then sid = argv[i + 1] end
    end
  end
  local fresh = concat({ "claude" }, flags)
  return { kind = "claude", fresh = fresh, revive = sid and concat(fresh, { "--resume", sid }) or nil,
    note = (not sid) and "no session ID found" or nil,
    _name = d and d.name, _name_source = d and d.nameSource, _child = child }
end

-- ---- Amp -------------------------------------------------------------------------------------

local function amp_thread(pid, argv)
  local r = exec({ "lsof", "-p", tostring(pid), "-Fn" })
  local logs, ids = {}, {}
  if r and r.stdout then
    for line in r.stdout:gmatch("[^\n]+") do
      local path, id = line:match("^n(.*/threads/(T%-[0-9a-f%-]+)%.log)$")
      if path and #id == 38 and not ids[path] then
        ids[path] = id
        logs[#logs + 1] = path
      end
    end
  end
  if #logs == 1 then return ids[logs[1]] end
  if #logs > 1 then
    local st = exec(concat({ "stat", "-f", "%m %N" }, logs))
    local best, best_t = nil, -1
    for line in ((st and st.stdout) or ""):gmatch("[^\n]+") do
      local t, p = line:match("^(%d+) (.*)$")
      if t and ids[p] and tonumber(t) > best_t then best, best_t = ids[p], tonumber(t) end
    end
    return best or ids[logs[#logs]]
  end
  local m = table.concat(argv, " "):match("T%-[0-9a-f%-]+")
  if m and #m == 38 then return m end
  return nil
end

local function has(list, x)
  for _, v in ipairs(list) do if v == x then return true end end
  return false
end

-- Interactive Amp options kept for a restart (amp --help). Anything else, such as a prompt, a
-- thread ID, --last or a one-shot option, is left out.
local AMP_VALUE = set_of({ "--visibility", "--settings-file", "--log-level", "--log-file", "--mcp-config",
  "-m", "--mode", "--effort", "--features", "--model", "--executor", "--runner-dir" })
local AMP_FLAG = set_of({ "--notifications", "--no-notifications", "--color", "--no-color", "--ide", "--no-ide",
  "--fast", "--remote-control-terminal", "--no-remote-control-terminal", "--dangerously-allow-all" })

function M.amp_flags(args)
  local out, i, n = {}, 1, #args
  while i <= n do
    local a = args[i]
    if a == "--" then break end
    local key = a:match("^([^=]*)")
    local has_eq = a:find("=", 1, true) ~= nil
    if AMP_VALUE[key] then
      out[#out + 1] = a
      if not has_eq then
        if args[i + 1] then out[#out + 1] = args[i + 1] end
        i = i + 1
      end
    elseif AMP_FLAG[key] and not has_eq then
      out[#out + 1] = a
    end
    i = i + 1
  end
  return M.dedupe_flags(out)
end

local function amp_entry(pid, argv)
  local rest = slice(argv, 2)
  for _, arg in ipairs(rest) do
    if arg == "--execute" or arg == "-x" or starts_with(arg, "--execute=") then
      return nil -- one-shot executions are started by something else
    end
  end
  if has(rest, "--no-tui") then -- long-lived runner: start it again with the same arguments
    local a = concat({ "amp" }, rest)
    return { kind = "amp-runner", fresh = a, revive = a }
  end
  if rest[1] == "orb" and rest[2] == "provider" then
    local a = concat({ "amp" }, rest)
    return { kind = "amp-orb", fresh = a, revive = a }
  end
  local t = amp_thread(pid, argv)
  local fresh = concat({ "amp" }, M.config.amp_flags and M.amp_flags(rest) or {})
  return { kind = "amp", fresh = fresh, revive = t and concat(fresh, { "threads", "continue", t }) or fresh,
    note = (not t) and "thread not found, starts a new one" or nil }
end

-- ---- Antigravity CLI (agy) -------------------------------------------------------------------

-- agy parses flags like Go's flag package: one or two dashes, a value after "=" or as the next word.
local AGY_VALUE = set_of({ "add-dir", "agent", "effort", "log-file", "mode", "model", "project", "settings",
  "input-format", "output-format", "json-schema", "print-timeout" })
-- the conversation (Revive adds it back), the first prompt, and a new project on every launch
local AGY_DROP_VALUE = set_of({ "conversation", "r", "resume", "i", "prompt-interactive" })
local AGY_DROP = set_of({ "c", "continue", "new-project" })
local AGY_PRINT = set_of({ "p", "print", "prompt" })
local AGY_SUBCOMMANDS = set_of({ "acp", "agent", "agents", "changelog", "conversations", "help", "install", "mcp",
  "mic-serve", "models", "plugin", "plugins", "remote-control", "update", "usage" })
local UUID = "%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x"

-- The flags to start agy with again, or nil for print mode or a subcommand (not a conversation).
function M.agy_flags(args)
  local out, i, n = {}, 1, #args
  while i <= n do
    local a = args[i]
    if a == "--" then break end
    local name = a:match("^%-%-?([^=]+)")
    if not name then
      if AGY_SUBCOMMANDS[a] then return nil end
      break -- flags end at the first other word: a prompt, dropped with the rest
    end
    local has_eq = a:find("=", 1, true) ~= nil
    if AGY_PRINT[name] then
      if not a:match("=false$") then return nil end
      i = i + 1
    elseif AGY_DROP_VALUE[name] then
      i = i + (has_eq and 1 or 2)
    elseif AGY_DROP[name] then
      i = i + 1
    elseif AGY_VALUE[name] and not has_eq then
      out[#out + 1] = a
      if args[i + 1] then out[#out + 1] = args[i + 1] end
      i = i + 2
    else
      out[#out + 1] = a
      i = i + 1
    end
  end
  return M.dedupe_flags(out)
end

-- agy keeps its subagents' folders open too. Map each open conversation to the main one it belongs
-- to, from agy's own index; an ID the index doesn't know, or can't be asked about, is left out.
local function agy_main_conversations(dirs, ids)
  local quoted = {}
  for _, dir in ipairs(dirs) do quoted[#quoted + 1] = "'" .. ids[dir] .. "'" end -- ids match UUID
  local r = M.exec({ "/usr/bin/sqlite3", "-init", "/dev/null", "-batch", "-noheader", "-list", "-separator", " ",
    "-readonly", dirs[1]:match("^(.*)/brain/") .. "/conversation_summaries.db",
    "WITH RECURSIVE up(open, id, depth) AS ("
      .. "SELECT conversation_id, conversation_id, 0 FROM conversation_summaries WHERE conversation_id IN ("
      .. table.concat(quoted, ",") .. ") "
      .. "UNION ALL SELECT up.open, p.conversation_id, up.depth + 1 FROM up "
      .. "JOIN conversation_summaries c ON c.conversation_id = up.id "
      .. "JOIN conversation_summaries p ON p.conversation_id = c.parent_conversation_id WHERE up.depth < 16) "
      .. "SELECT open, id FROM up ORDER BY depth" }, { timeout = 5 })
  local main = {}
  for line in ((r and r.ok and r.stdout) or ""):gmatch("[^\n]+") do
    local open, id = line:match("^(" .. UUID .. ") (" .. UUID .. ")$")
    if open then main[open] = id end -- the deepest row comes last
  end
  return main
end

-- The conversation a running agy has open: its brain/<id> folder (the newest if several are
-- open), else the one it was started with. A subagent's folder counts as its main conversation.
function M.agy_conversation(pid, argv)
  local r = M.exec({ "lsof", "-p", tostring(pid), "-Fn" })
  local dirs, ids = {}, {}
  if r and r.stdout then
    for line in r.stdout:gmatch("[^\n]+") do
      local dir, id = line:match("^n(.*/brain/(" .. UUID .. "))$")
      if not dir then dir, id = line:match("^n(.*/brain/(" .. UUID .. "))/") end
      if dir and not ids[dir] then
        ids[dir] = id
        dirs[#dirs + 1] = dir
      end
    end
  end
  if #dirs > 0 then
    local main, first, same = agy_main_conversations(dirs, ids), nil, true
    for _, dir in ipairs(dirs) do
      ids[dir] = main[ids[dir]] or ids[dir]
      first = first or ids[dir]
      same = same and ids[dir] == first
    end
    if same then return first end
    local st = M.exec(concat({ "stat", "-f", "%m %N" }, dirs))
    local best, best_t = nil, -1
    for line in ((st and st.stdout) or ""):gmatch("[^\n]+") do
      local t, p = line:match("^(%d+) (.*)$")
      if t and ids[p] and tonumber(t) > best_t then best, best_t = ids[p], tonumber(t) end
    end
    return best or ids[dirs[#dirs]]
  end
  for i = 2, #argv do
    local name, v = argv[i]:match("^%-%-?([^=]+)=(.*)$")
    if not name then name, v = argv[i]:match("^%-%-?(.+)$"), argv[i + 1] end
    if (name == "conversation" or name == "r" or name == "resume") and v and v:match("^" .. UUID .. "$") then
      return v
    end
  end
  return nil
end

local function agy_entry(pid, argv)
  local flags = M.agy_flags(slice(argv, 2))
  if not flags then return nil end
  local id = M.agy_conversation(pid, argv)
  local fresh = concat({ "agy" }, flags)
  return { kind = "agy", fresh = fresh, revive = id and concat(fresh, { "--conversation", id }) or fresh,
    note = (not id) and "conversation not found, starts a new one" or nil }
end

-- ---- classify a pane -------------------------------------------------------------------------

-- What to retype in this pane, or nil for a shell / an unknown program.
function M.classify(leaf)
  local label, fg, pid = leaf.label, leaf.fg, leaf.pid
  if label and M.config.services.labels[label] ~= nil then
    return { kind = "services" }
  end
  local l = label and M.config.labelled[label]
  if l and ends_with(leaf.cwd or "", l.cwd_suffix or "") then
    -- long-running server known by its pane label (one per machine)
    return { kind = "labelled", fresh = l.cmd, revive = l.cmd }
  end
  if not pid or SHELLS[fg] then return nil end
  local argv = M.argv(pid)
  if not argv then return nil end
  local prog = basename(argv[1])
  local process = leaf.process and leaf.process.foreground
  local path = process and (process.program_path or process.invoked_path)
  -- Only strip a Node wrapper when Rex identifies the exact script that argv names.
  if prog == "node" and path and argv[2] == path and (M.agent_program(path) or VIEWERS[basename(path)]) then
    argv, prog = slice(argv, 2), basename(path)
  elseif path and not M.agent_program(prog) and not VIEWERS[prog] and prog ~= "node" then
    prog = basename(path)
  end
  local e
  if prog == "claude" then e = claude_entry(pid, argv)
  elseif prog == "amp" then e = amp_entry(pid, argv)
  elseif prog == "agy" and M.config.agy then e = agy_entry(pid, argv) end
  if e then
    if M.config.hub then e._env_hub = M.proc_env(pid, "HUB_NAME") end
    e._pids = { tonumber(pid), e._child } -- the agent's processes, for names.json
    e.agent_pid = tonumber(pid)
    e.terminal_pid = leaf.process and leaf.process.child and leaf.process.child.pid
    e._child = nil
    return e
  end
  if VIEWERS[prog] then
    local a = concat({ prog }, slice(argv, 2))
    return { kind = prog, fresh = a, revive = a }
  end
  return nil
end

-- ---- hub names -------------------------------------------------------------------------------
--
-- With hub enabled, every Claude Code / Amp pane gets a published name, retained across restarts
-- and revives. Only hub_env=true also supplies HUB_NAME on launch. The name is chosen once
-- and stored as hub_name in panes.json and in templates:
--   0. HUB_NAME the running program already has (only if no other pane has the same one)
--   1. the Claude Code session name, if you set it yourself (/rename): "worker demo 2" → worker-demo-2
--   2. the pane label, unless it is a generic one like "shell"
--   3. <session>-<kind>-<last 6 characters of the block ID>
-- Names must be unique among live panes; a taken one is tried again with the session name in front.

local AGENT_KINDS = set_of({ "claude", "amp", "amp-runner", "agy" })
M.AGENT_KINDS = AGENT_KINDS
local GENERIC_LABELS = set_of({ "shell", "terminal", "claude", "amp", "agy" })

-- The hub's rule: a letter or digit, then letters, digits, ".", "_" or "-"; at most 64.
function M.hub_valid(s)
  return type(s) == "string" and #s <= 64 and s:match("^[A-Za-z0-9][A-Za-z0-9._-]*$") ~= nil
end

function M.hub_slug(s)
  local r = tostring(s or ""):lower():gsub("[^a-z0-9._-]+", "-"):gsub("%-%-+", "-"):gsub("^[^a-z0-9]+", "")
  r = r:sub(1, 64):gsub("[-._]+$", "")
  return r
end

-- A new name for agent entry E in block BID, not in TAKEN (rules 1-3 above).
function M.hub_pick(e, bid, taken)
  local sess = M.hub_slug(e.session or "")
  local cands = {}
  if e._name and e._name_source == "user" then cands[#cands + 1] = M.hub_slug(e._name) end
  local l = e.label
  if l and l ~= "" and not GENERIC_LABELS[l:lower()] and not SHELLS[l] then cands[#cands + 1] = M.hub_slug(l) end
  local tries = {}
  for _, c in ipairs(cands) do
    if c ~= "" then
      tries[#tries + 1] = c
      if sess ~= "" and c ~= sess and not starts_with(c, sess .. "-") then tries[#tries + 1] = M.hub_slug(sess .. "-" .. c) end
    end
  end
  local tail = "-" .. M.hub_slug(e.kind) .. "-" .. (tostring(bid):gsub("[^%w]", "")):sub(-6):lower()
  local head = (sess ~= "" and sess or "pane"):sub(1, 64 - #tail):gsub("[-._]+$", "")
  local base = head .. tail
  tries[#tries + 1] = base
  for _, t in ipairs(tries) do
    if M.hub_valid(t) and not taken[t] then return t end
  end
  local i = 2
  while taken[base:sub(1, 60) .. "-" .. i] do i = i + 1 end
  return base:sub(1, 60) .. "-" .. i
end

-- Give every live agent entry in PANES a hub_name (see the rules above) and drop the helper
-- fields classify added. OLD is the previous save's panes; LIVE the block IDs on screen.
local function assign_hub_names(panes, live, old)
  if not M.config.hub then
    for _, e in pairs(panes) do e.hub_name, e._name, e._name_source, e._env_hub = nil, nil, nil, nil end
    return
  end
  local agents = {}
  for bid in pairs(live) do
    local e = panes[bid]
    if e and AGENT_KINDS[e.kind] then agents[#agents + 1] = bid end
  end
  table.sort(agents, function(a, b)
    local sa, sb = panes[a].session or "", panes[b].session or ""
    if sa ~= sb then return sa < sb end
    return a < b
  end)
  local env_count = {}
  for _, bid in ipairs(agents) do
    local n = panes[bid]._env_hub
    if n then env_count[n] = (env_count[n] or 0) + 1 end
  end
  local taken, rest, need = {}, {}, {}
  for _, bid in ipairs(agents) do -- 0: what the program runs with
    local e = panes[bid]
    local n = e._env_hub
    if M.hub_valid(n) and env_count[n] == 1 and not taken[n] then
      e.hub_name = n
      taken[n] = true
    else
      rest[#rest + 1] = bid
    end
  end
  for _, bid in ipairs(rest) do -- the name chosen before
    local e, prev = panes[bid], old[bid]
    local n = e.hub_name or (prev and prev.hub_name)
    if M.hub_valid(n) and not taken[n] then
      e.hub_name = n
      taken[n] = true
    else
      e.hub_name = nil
      need[#need + 1] = bid
    end
  end
  for _, bid in ipairs(need) do -- 1-3: a new one
    local n = M.hub_pick(panes[bid], bid, taken)
    panes[bid].hub_name = n
    taken[n] = true
  end
  for _, e in pairs(panes) do e._name, e._name_source, e._env_hub = nil, nil, nil end
end

-- names.json: a published, versioned map block ID → hub name of every agent RUNNING now, so a tool
-- inside an agent (the hub's MCP server) can find its name through $REX_BLOCK when HUB_NAME isn't
-- set. `pids` are the agent's processes (the pane's foreground program and, after a Claude Code
-- relaunch, its child); a reader should accept the name only if one of them is its ancestor, so a
-- nested agent started inside that pane doesn't take it. Format version 1 is kept stable; see README.
function M.names_doc(panes, pids, server, now)
  local blocks = {}
  for bid, p in pairs(pids) do
    local e = panes[bid]
    if e and AGENT_KINDS[e.kind] and M.hub_valid(e.hub_name) then
      blocks[bid] = { hub_name = e.hub_name, kind = e.kind, session = e.session, session_id = e.session_id, pids = p }
    end
  end
  return { version = 1, saved_at = now, server = server, blocks = blocks }
end

-- "HUB_NAME=<name> " for an agent entry, else "".
function M.hub_prefix(e)
  if M.config.hub and M.config.hub_env and e and AGENT_KINDS[e.kind] and M.hub_valid(e.hub_name) then
    return "HUB_NAME=" .. e.hub_name .. " "
  end
  return ""
end

-- Only generated, interactive Claude resumes get the optional one-turn wake-up prompt.
function M.resume_argv(e, argv)
  local prompt = M.config.resume_prompt
  if not M.config.hub or e.kind ~= "claude" or not M.hub_valid(e.hub_name)
    or not prompt or prompt == "" or not argv or basename(argv[1]) ~= "claude"
    or has(argv, "-p") or has(argv, "--print") then return argv end
  for i = 2, #argv - 1 do
    if argv[i] == "--resume" and argv[i + 1]:match("^%x+%-%x+%-%x+%-%x+%-%x+$") then
      return concat(argv, { "--", prompt }) -- even a prompt starting with '-' stays positional
    end
  end
  return argv
end

-- Block IDs of every pane in every session (tiled and floating), without reading the panes.
function M.live_block_ids()
  local ids, complete = {}, true
  for _, s in ipairs(M.sessions()) do
    local v = M.raw_view(s.session_id)
    if not v or not v.windows then complete = false end
    for _, w in ipairs(v and v.windows or {}) do
      for _, l in ipairs(w.layers or {}) do
        for _, b in ipairs(l.blocks or {}) do ids[b.block_id] = true end
      end
    end
  end
  return ids, complete
end

-- Names held by live agent panes (from the last save).
function M.live_hub_names(snap)
  if not M.config.hub then return {} end
  snap = snap or M.load_snap().panes
  local live, taken = M.live_block_ids(), {}
  for bid, e in pairs(snap) do
    if live[bid] and AGENT_KINDS[e.kind] and e.hub_name then taken[e.hub_name] = true end
  end
  local ok, names = pcall(M.read_json, M.paths.names)
  if ok and names and names.server == M.server_id() then
    for bid, e in pairs(names.blocks or {}) do
      if live[bid] and M.hub_valid(e.hub_name) then taken[e.hub_name] = true end
    end
  end
  return taken
end

-- ---- save ------------------------------------------------------------------------------------

function M.load_snap()
  local ok, d = pcall(M.read_json, M.paths.snap)
  if not ok or type(d) ~= "table" then return { panes = {} } end
  d.panes = d.panes or {}
  return d
end

local function process_start(pid)
  local r = exec({ "/bin/ps", "-p", tostring(pid), "-o", "lstart=" }, { env = { LC_ALL = "C" } })
  if r and r.ok and trim(r.stdout) ~= "" then return trim(r.stdout) end
  -- ps exits 1 without output for a missing PID. A killed or timed-out ps proves nothing.
  if r and r.code == 1 and not r.timed_out and r.stdout == "" and r.stderr == "" then return false end
  return nil -- unavailable is not proof that the owner died
end

local function lock_stat(path)
  local r = exec({ "/usr/bin/stat", "-f", "%i %m", path }, { timeout = 1 })
  if not r or not r.ok then return nil end
  local inode, modified = r.stdout:match("^(%d+) (%d+)")
  return inode, tonumber(modified)
end

local unreleased = {} -- lock path -> a finished lock this process could not release yet

local function lock_log(lock, message)
  print(string.format("%s %s: %s", os.date("%Y-%m-%d %H:%M:%S"), basename(lock.path), message))
end

-- Free a finished lock without a subprocess, which could time out and leave it behind. The nonce in
-- owner.json makes LOCK.owner unique: a match is this lock, not a later one of the same process.
-- A live owner's lock never expires, so a failed release must not be forgotten: it is kept and
-- tried again before this process's next acquisition.
local function release_lock(lock)
  local owner_file, raw = lock.path .. "/owner.json", nil
  for _ = 1, 3 do raw = raw or read_file(owner_file) end
  local retried, why = unreleased[lock.path], "cannot read owner.json"
  unreleased[lock.path] = nil
  if raw and raw ~= lock.owner then
    lock_log(lock, "not released, another owner holds it now")
    return
  end
  if raw then
    local moved = lock.path .. ".released-" .. lock.id
    local freed, problem = os.rename(lock.path, moved)
    if freed then
      os.remove(moved .. "/owner.json")
      os.remove(moved) -- an empty directory only; never removes unrelated contents
      if retried then lock_log(lock, "released on retry") end
      return
    end
    if os.remove(owner_file) then -- without an owner it expires, for other processes too
      lock_log(lock, "release failed (" .. tostring(problem) .. "); it expires in 2 minutes")
      return
    end
    why = problem
  end
  if not retried then
    lock_log(lock, "release failed (" .. tostring(why) .. "); retrying before the next use")
  end
  unreleased[lock.path] = lock
end

-- Check and move under a guard: otherwise two processes reclaiming the same dead lock could move
-- away the live one that replaced it. zsh does it all in one process with its own modules, so a
-- timeout stops everything at once and the kernel then frees the guard.
local RECLAIM = [==[
zmodload zsh/system && zmodload -F zsh/stat b:zstat && zmodload -F zsh/files b:zf_mv || exit 2
: >>| "$6" && zsystem flock -t 0 "$6" || exit 3
zstat -A inode +inode -- "$1" && [[ $inode[1] == "$2" ]] || exit 1
if [[ $3 == none ]]; then [[ ! -e "$1/owner.json" ]] || exit 1
else [[ -f "$1/owner.json" && "$(<"$1/owner.json")" == "$4" ]] || exit 1; fi
zf_mv -- "$1" "$5"
]==]

-- Move a lock aside when its owner is gone. Returns true when PATH is free again.
local function reclaim_lock(path, id)
  local inode, modified = lock_stat(path)
  if not modified or os.time() - modified < 120 then return false end
  local raw = read_file(path .. "/owner.json")
  if not raw then
    local exists = exec({ "test", "-e", path .. "/owner.json" })
    if not exists or exists.ok then return false end -- unreadable is not an ownerless lock
  elseif raw ~= "" then -- it is renamed into place complete, so an empty one is left from a crash
    local ok, owner = pcall(rex.json.decode, raw)
    if not ok or type(owner) ~= "table" or type(owner.pid) ~= "number" or owner.pid <= 0
      or owner.pid % 1 ~= 0 or type(owner.started) ~= "string" or owner.started == "" then return false end
    local started = process_start(owner.pid)
    if started == nil or started == owner.started then return false end
  end
  local moved = path .. ".stale-" .. id
  local r = exec({ "/bin/zsh", "-fc", RECLAIM, "reclaim", path, inode, raw and "owned" or "none",
    ((raw or ""):gsub("\n+$", "")), moved, M.paths.state .. "/reclaim.guard" }, { timeout = 5 })
  if not r or not r.ok then return false end
  if raw then os.remove(moved .. "/owner.json") end
  -- v0.4.1 and older could die leaving a temp file here. Unknown contents are kept, out of the way.
  if not os.remove(moved) then lock_log({ path = path }, "moved an abandoned lock to " .. moved) end
  return true
end

-- In a table: Rex can restore an older value of a plain upvalue after a caught error.
local self = { serial = 0 } -- pid of the Rex process executing this Lua; locks taken

local function acquire_lock(name)
  mkdir(M.paths.state)
  local path = M.paths.state .. "/" .. name
  if unreleased[path] then release_lock(unreleased[path]) end
  if not self.pid then
    -- The subprocess's parent is that Rex process, not the terminal shell.
    local p = exec({ "/bin/sh", "-c", "printf '%s\\n' \"$PPID\"" })
    self.pid = p and p.ok and tonumber(p.stdout) or nil
  end
  -- Read each time: ps prints local time, so a cached one looks like another process after travel.
  local started = self.pid and process_start(self.pid)
  if not started then error("cannot identify lock owner", 0) end
  self.serial = self.serial + 1
  local id = string.format("%d-%d-%d-%d", self.pid, os.time(), self.serial, math.random(1, 1e9))
  local lock = { path = path, id = id,
    owner = M.encode({ pid = self.pid, started = started, nonce = id }) .. "\n" }
  -- Written beside the lock and renamed into it: dying on the way leaves at worst an empty
  -- directory, which expires.
  local staged = path .. ".owner-" .. id
  local function take()
    local r = exec({ "mkdir", path })
    return r and r.ok
  end
  local ok, taken = pcall(function()
    write_file(staged, lock.owner, "600")
    local since = os.time()
    if not take() then
      if not reclaim_lock(path, id) then return false end
      since = os.time()
      if not take() then return false end
    end
    -- The Mac slept in between: the directory may have expired and be another process's now.
    if os.time() - since > 60 then return false end
    local placed, why = os.rename(staged, path .. "/owner.json")
    if not placed then
      os.remove(path)
      error("cannot record lock owner: " .. tostring(why), 0)
    end
    return true
  end)
  if not ok or not taken then os.remove(staged) end
  if not ok then error(taken, 0) end
  if not taken then return nil end
  unreleased[path] = nil
  return lock
end

-- Only commit sections hold this lock; process discovery must happen outside it.
local function with_names_lock(fn)
  local lock = acquire_lock("names.lock")
  if not lock then return nil end
  local ok, result = pcall(fn)
  release_lock(lock)
  if not ok then error(result, 0) end
  return result
end

-- Merge publications newer than this scan. PID overlap identifies the same running agent;
-- a new process in the same block must not inherit the old process's authority.
function M.merge_names(scanned, current, started, live)
  if not current or current.server ~= scanned.server then return scanned end
  for bid, newer in pairs(current.blocks or {}) do
    local older = scanned.blocks[bid]
    local same = false
    if older and older.kind == newer.kind and older.hub_name == newer.hub_name then
      for _, a in ipairs(older.pids) do
        for _, b in ipairs(newer.pids) do if a == b then same = true end end
      end
    end
    -- Carry the publication watermark through intervening full saves too.
    if same then older.published_at = newer.published_at end
    if live[bid] and (newer.published_at or 0) >= started then
      if same then
        local seen, union = {}, {}
        for _, list in ipairs({ newer.pids, older.pids }) do
          for _, pid in ipairs(list) do if not seen[pid] then seen[pid] = true; union[#union + 1] = pid end end
        end
        newer.pids = union
      end
      scanned.blocks[bid] = newer
    end
  end
  return scanned
end

-- Record every pane's program. Slow discovery never prevents a startup publication.
local function scan()
  local started = os.time()
  local old = M.load_snap()
  local server = M.server_id()
  local views = M.snapshot()
  if #views == 0 then
    return { skipped = "no sessions visible yet, kept the previous save", idle = true }
  end
  local now = os.time()
  local panes, live, count, legacy, pids = {}, {}, 0, {}, {}
  for _, v in ipairs(views) do
    for _, w in ipairs(v.windows) do
      for _, leaf in ipairs(M.leaves(w.layout)) do
        local bid = leaf.block_id
        live[bid] = true
        local e = M.classify(leaf)
        local prev = old.panes[bid]
        if e and e._pids then pids[bid], e._pids = e._pids, nil end
        if e then
          e.native = native_observation(leaf_native(v.session_id, leaf), leaf, prev and prev.kind == e.kind and prev or nil,
            server, e.kind, old.server)
          e.session_id, e.session, e.window, e.window_id = v.session_id, v.label, w.label, w.window_id
          e.label, e.cwd, e.seen, e.alive_on = leaf.label, leaf.cwd, now, server
          panes[bid] = e
        elseif prev then
          -- A foreground tool or failed process read is not an exit. Even a shell can
          -- be hiding a suspended agent. Preserve the command, but don't offer a second launch.
          local same = M.same_server(prev.alive_on, server, legacy)
          local uncertain = same and AGENT_KINDS[prev.kind] and (not SHELLS[leaf.fg]
            or (prev.agent_pid and process_start(prev.agent_pid) ~= false))
          if not same or uncertain then
            prev.uncertain, prev.missing_since = uncertain or nil, nil
            prev.native = native_observation(leaf_native(v.session_id, leaf), leaf, prev, server, nil, old.server)
            panes[bid] = prev
          end
        end
      end
    end
  end
  for bid, prev in pairs(old.panes) do
    -- block not visible right now (server still starting, session hidden): keep it for a while
    if not live[bid] and now - (prev.seen or 0) < M.config.keep_missing then
      prev.missing_since = prev.missing_since or now
      panes[bid] = prev
    end
  end
  -- If the server stopped or restarted while we looked, programs that were dying would look like
  -- programs you exited. Keep the previous save instead.
  if server and M.server_id() ~= server then
    return { skipped = "the Rex server stopped or restarted during the scan, kept the previous save" }
  end
  return with_names_lock(function()
    local latest = M.load_snap()
    if latest.generation ~= old.generation then return { stale = true } end
    local names
    if M.config.hub then
      local current = M.read_json(M.paths.names)
      -- Recheck only concurrently published blocks, not every pane's foreground process.
      local current_live, views_by_session = {}, {}
      if current and current.server == server then
        for bid, entry in pairs(current.blocks or {}) do
          if (entry.published_at or 0) >= started then
            local sid = entry.session_id
            if not views_by_session[sid] then views_by_session[sid] = M.raw_view(sid) or {} end
            for _, w in ipairs(views_by_session[sid].windows or {}) do
              for _, layer in ipairs(w.layers or {}) do
                for _, b in ipairs(layer.blocks or {}) do current_live[b.block_id] = true end
              end
            end
            if current_live[bid] and latest.server == server and latest.panes[bid] then
              panes[bid] = latest.panes[bid]
              live[bid] = true
            end
          end
        end
      end
      assign_hub_names(panes, live, latest.panes)
      names = M.merge_names(M.names_doc(panes, pids, server, os.time()), current, started, current_live)
    else
      assign_hub_names(panes, live, latest.panes)
    end
    for _ in pairs(panes) do count = count + 1 end
    local before = read_file(M.paths.snap)
    if before then write_file(M.paths.prev, before, "600") end
    M.write_json(M.paths.snap, { server = server or old.server, generation = (old.generation or 0) + 1, saved_at = os.time(), panes = panes }, "600")
    if names then M.write_json(M.paths.names, names, "600")
    else os.remove(M.paths.names) end -- opting out revokes an earlier map
    return { panes = count }
  end) or { skipped = "another save or agent publication is in progress" }
end

function M.save()
  local result = scan()
  if result.stale then result = scan() end
  if result.stale then return { skipped = "saved state changed during both scans; kept the newer save" } end
  return result
end

-- ---- status and verify -----------------------------------------------------------------------

-- The LaunchAgent that runs watch.lua: { label, loaded, pid }, or nil when the check is off
-- (REX_AGENTS_WATCH_LABEL=-, used by the tests).
function M.watcher()
  local label = env("REX_AGENTS_WATCH_LABEL", "com.rex-agents.watch")
  if label == "-" then return nil end
  local r = exec({ "launchctl", "list", label })
  if not r or not r.ok then return { label = label, loaded = false } end
  return { label = label, loaded = true, pid = tonumber(r.stdout:match('"PID"%s*=%s*(%d+)')) }
end

local function published_names()
  local ok, doc = pcall(M.read_json, M.paths.names)
  return ok and type(doc) == "table" and doc.version == 1 and type(doc.blocks) == "table" and doc.blocks or {}
end

local function hub_state(bid, name, classified, names)
  if not name then return "not saved yet" end
  local env_name = classified._env_hub
  if env_name == name then return "ok" end
  if env_name then return "runs as " .. env_name end
  if M.config.hub_env then return "restart pending" end
  local entry = names[bid]
  if type(entry) ~= "table" then return "not published" end
  if entry.hub_name ~= name then return "published as " .. tostring(entry.hub_name or "<missing name>") end
  for _, pid in ipairs(classified._pids or {}) do
    if has(entry.pids or {}, pid) then return "ok" end
  end
  return "published for another process"
end

-- One row per classified or saved pane, including missing and unresumable panes:
-- { session, session_id, window, label, block_id, kind, hub_name, env_hub, state }. state is
--   ok               matching environment name, or published name and live PID with hub_env=false
--   restart pending  hub_env=true but the agent runs without HUB_NAME
--   not published / published for another process / published as NAME: map mismatch
--   runs as NAME     it runs with another HUB_NAME (set by hand, or shared with another pane)
--   not saved yet    started since the last save
--   not running      the pane is an idle shell (⌘⇧B brings it back)
-- Reads the panes and the last save; changes nothing.
function M.status()
  local snap = M.load_snap()
  local names = M.config.hub and published_names() or {}
  local rows, seen = {}, {}
  local views = M.snapshot()
  local matches, parents = M.labelled_processes()
  for _, v in ipairs(views) do
    local service_conflict = native_service_conflict(v, snap.panes)
    for _, w in ipairs(v.windows) do
      for _, leaf in ipairs(M.leaves(w.layout)) do
        local bid = leaf.block_id
        local saved = snap.panes[bid]
        seen[bid] = true
        local classified = M.classify(leaf)
        local e = classified or saved
        if e then
          local hub, env_hub
          if M.config.hub then hub, env_hub = saved and saved.hub_name, classified and classified._env_hub end
          local pane = M.pane_state(v.session_id, bid)
          local reason
          if e.kind == "services" and not M.config.services.action then reason = "no services action configured"
          elseif e.kind == "labelled" and not M.config.labelled[e.label or leaf.label] then reason = "labelled configuration removed"
          elseif e.kind ~= "services" and (not e.revive or #e.revive == 0) then reason = e.note or "no revive command" end
          local state
          if reason then state = "cannot resume: " .. reason
          elseif e.kind == "labelled" then
            state = M.labelled_running(e.label or leaf.label, matches, parents, views) or (pane == "idle" and "not running" or ("pane is " .. pane))
          elseif pane == "idle" then state = "not running"
          elseif pane ~= "busy" then state = "pane is " .. pane
          elseif not classified then state = "busy (different program)"
          elseif not AGENT_KINDS[e.kind] or not M.config.hub then state = "running"
          else state = hub_state(bid, hub, classified, names) end
          local native = leaf_native(v.session_id, leaf)
          local blocked = pane == "idle" and ((e.kind == "services" and service_conflict)
            or M.native_recovery_reason(saved or e, native)) or nil
          local pre_native = pane == "idle" and not blocked and M.pre_native_claude(saved or e, native) or nil
          rows[#rows + 1] = { session = v.label, session_id = v.session_id, window = w.label, label = leaf.label,
            block_id = bid, kind = e.kind, hub_name = hub, env_hub = env_hub, state = state, reason = reason,
            native = native, native_saved = saved and saved.native, recovery_blocked = blocked, pre_native = pre_native,
            resume_command = blocked and M.manual_command(saved or e) or nil }
        end
      end
    end
  end
  for bid, e in pairs(snap.panes) do
    if not seen[bid] then
      rows[#rows + 1] = { session = e.session, session_id = e.session_id, window = e.window,
        label = e.label, block_id = bid, kind = e.kind, hub_name = M.config.hub and e.hub_name or nil,
        state = "pane missing", reason = e.note or "pane missing" }
    end
  end
  table.sort(rows, function(a, b)
    local ka = { a.session or "", a.window or "", a.label or "", a.block_id }
    local kb = { b.session or "", b.window or "", b.label or "", b.block_id }
    for i = 1, 4 do if ka[i] ~= kb[i] then return ka[i] < kb[i] end end
    return false
  end)
  local warnings = M.labelled_warnings(views, snap, matches, parents)
  if M.config_warning then warnings[#warnings + 1] = M.config_warning end
  return { rows = rows, saved_at = snap.saved_at, watcher = M.watcher(),
    hub_env = M.config.hub and M.config.hub_env,
    resume_prompt = M.config.hub and M.config.resume_prompt or nil,
    warnings = warnings }
end

-- Check panes.json, the watcher and (with AGAINST, a copy of panes.json taken before a change)
-- what changed. Returns { errors = {...}, warnings = {...}, info = {...} }; nothing is written.
function M.verify(against)
  local errors, warnings, info = {}, {}, {}
  local function err(f, ...) errors[#errors + 1] = string.format(f, ...) end
  local function warn(f, ...) warnings[#warnings + 1] = string.format(f, ...) end
  local function note(f, ...) info[#info + 1] = string.format(f, ...) end
  local function where(bid, e)
    return string.format("%s / %s / %s (%s)", e.session or "?", e.window or "?", e.label or "?", bid)
  end

  if M.config_warning then warn("%s", M.config_warning) end
  if M.config.hub then note("hub_env: %s", tostring(M.config.hub_env)) end
  if M.config.hub and M.config.resume_prompt and M.config.resume_prompt ~= "" then
    note("resume_prompt (one turn on eligible Claude restores): %s", M.quote(M.config.resume_prompt))
  end
  local w = M.watcher()
  if w then
    if not w.loaded then err("watcher %s is not loaded (run rex-agents setup)", w.label)
    elseif not w.pid then err("watcher %s is loaded but not running (see ~/Library/Logs/rex-agents.log)", w.label)
    else note("watcher %s running, pid %d", w.label, w.pid) end
  end
  local ok, snap = pcall(M.read_json, M.paths.snap)
  if ok and snap == nil and not against then
    -- Rex's io.open does not return the errno available in standalone Lua.
    local exists = exec({ "test", "-e", M.paths.snap })
    if exists and not exists.ok then
      note("no save yet; the watcher saves at startup and every 120 s while sessions are open (or run rex-agents save)")
      return { errors = errors, warnings = warnings, info = info }
    end
  end
  if not ok or type(snap) ~= "table" or type(snap.panes) ~= "table" then
    err("%s is missing or not valid JSON", M.paths.snap)
    return { errors = errors, warnings = warnings, info = info }
  end
  local live = M.live_block_ids()
  local views = M.snapshot()
  local matches, parents = M.labelled_processes()
  for _, warning in ipairs(M.labelled_warnings(views, snap, matches, parents)) do warn("%s", warning) end
  if M.config.hub then
    local names = published_names()
    for _, v in ipairs(views) do
      for _, window in ipairs(v.windows) do
        for _, leaf in ipairs(M.leaves(window.layout)) do
          local e = M.classify(leaf)
          local saved = snap.panes[leaf.block_id]
          if e and AGENT_KINDS[e.kind] and saved and saved.hub_name then
            local state = hub_state(leaf.block_id, saved.hub_name, e, names)
            -- With hub_env, a missing prefix is the long-standing "restart pending" state, not a fault.
            if state ~= "ok" and state ~= "restart pending" then warn("%s: %s", where(leaf.block_id, saved), state) end
          end
        end
      end
    end
  end
  local count, agents, holders, no_cmd = 0, 0, {}, 0
  for bid, e in pairs(snap.panes) do
    count = count + 1
    if e.native and e.native.record then
      note("native resume previously reported (%s); current restore outcome unknown: %s",
        e.native.record.trusted and "trusted at observation" or "not trusted at observation", where(bid, e))
    end
    for k in pairs(e) do
      if type(k) == "string" and k:sub(1, 1) == "_" then err("helper field %s left in %s", k, where(bid, e)) end
    end
    if not e.kind then
      err("no kind: %s", where(bid, e))
    elseif e.kind ~= "services" and (type(e.revive) ~= "table" or #e.revive == 0) then
      if not e.note then err("no revive command: %s", where(bid, e))
      elseif live[bid] then warn("open pane's agent can't be resumed (%s): %s", e.note, where(bid, e))
      else no_cmd = no_cmd + 1 end
    end
    if AGENT_KINDS[e.kind] and live[bid] then agents = agents + 1 end
    if M.config.hub and AGENT_KINDS[e.kind] then
      if e.hub_name ~= nil and not M.hub_valid(e.hub_name) then err("invalid hub name %q: %s", tostring(e.hub_name), where(bid, e)) end
      if live[bid] then
        if not e.hub_name then err("live agent without a hub name: %s", where(bid, e)) end
        if e.hub_name then
          holders[e.hub_name] = holders[e.hub_name] or {}
          table.insert(holders[e.hub_name], where(bid, e))
        end
      end
    elseif M.config.hub and e.hub_name ~= nil then
      err("hub name on a %s pane: %s", tostring(e.kind), where(bid, e))
    end
  end
  for name, list in pairs(holders) do
    if #list > 1 then err("hub name %s is used by %d live panes: %s", name, #list, table.concat(list, "; ")) end
  end
  local age = snap.saved_at and (os.time() - snap.saved_at)
  note("%d entries, %d live agents, last save %s", count, agents, age and (age .. " s ago") or "unknown")
  if no_cmd > 0 then note("%d closed panes can't be resumed (e.g. Claude Code without a session ID); kept up to %d days", no_cmd, math.floor(M.config.keep_missing / 86400)) end
  local ok_idle, idle = pcall(M.read_json, M.paths.idle)
  local idle_at = ok_idle and type(idle) == "table" and idle.server == M.server_id() and tonumber(idle.at) or 0
  if age and age > 600 and os.time() - idle_at > 600 and w and #views > 0 then
    err("last save was %d min ago, but the watcher should save every 2 min. If this Mac just woke up, check again in 2 minutes. "
      .. "Otherwise see ~/Library/Logs/rex-agents.log and restart the watcher: launchctl kickstart -k gui/$(id -u)/%s", math.floor(age / 60), w.label)
  elseif age and age > 300 then warn("last save was %d s ago (the watcher saves every 2 min)", age) end
  local server = M.server_id()
  if server and snap.server and not M.same_server(snap.server, server, {}) then
    warn("the last save is from before the Rex server restarted (%s, now %s)", snap.server, server)
  end

  if against then
    local ok2, old = pcall(M.read_json, against)
    if not ok2 or type(old) ~= "table" or type(old.panes) ~= "table" then
      err("%s is missing or not valid JSON", against)
    else
      -- what each live pane runs now, to tell an exited program from one no longer recognised
      local fg
      local function fg_of(bid)
        if not fg then
          fg = {}
          for _, sess in ipairs(M.sessions()) do
            local v = M.view(sess.session_id)
            for _, w2 in ipairs(v and v.windows or {}) do
              for _, leaf in ipairs(M.leaves(w2.layout)) do fg[leaf.block_id] = leaf.fg or "" end
            end
          end
        end
        return fg[bid]
      end
      local n_old, missing, added, changed = 0, 0, 0, 0
      for bid, o in pairs(old.panes) do
        n_old = n_old + 1
        local e = snap.panes[bid]
        if not e then
          missing = missing + 1
          local now_fg = live[bid] and fg_of(bid)
          if not live[bid] then
            warn("gone since %s, pane closed: %s %s", against, where(bid, o), tostring(o.kind))
          elseif now_fg == nil or SHELLS[now_fg] then
            warn("gone since %s, program exited: %s %s", against, where(bid, o), tostring(o.kind))
          else
            err("no longer recognised (pane runs %s): %s %s", now_fg, where(bid, o), tostring(o.kind))
          end
        elseif e.kind ~= o.kind then
          changed = changed + 1
          err("kind changed %s → %s: %s", tostring(o.kind), tostring(e.kind), where(bid, e))
        elseif (o.revive == nil or #o.revive == 0) and e.revive and #e.revive > 0 then
          note("now resumable: %s", where(bid, e))
        elseif M.join(e.revive or {}) ~= M.join(o.revive or {}) then
          changed = changed + 1
          err("revive command changed: %s\n    was: %s\n    now: %s", where(bid, e), M.join(o.revive or {}), M.join(e.revive or {}))
        end
      end
      for bid in pairs(snap.panes) do if not old.panes[bid] then added = added + 1 end end
      note("against %s: %d → %d entries, %d missing, %d new, %d changed", against, n_old, count, missing, added, changed)
    end
  end
  table.sort(errors)
  return { errors = errors, warnings = warnings, info = info }
end

-- ---- revive ----------------------------------------------------------------------------------

-- What a pane is doing now: "idle" (a shell at its prompt), "starting" (the shell isn't up yet),
-- "busy" (a program runs, or a shell inside another shell), or "gone".
function M.pane_state(sid, bid)
  local r = block_call(sid, "process", { block_id = bid })
  if not r then return "gone" end
  local fg = r.foreground
  if not fg then return "starting" end
  local name = tostring(fg.name or ""):gsub("^%-", "")
  if (name == "login" or name == "rex") and r.child and fg.pid == r.child.pid then return "starting" end
  if not SHELLS[fg.name] and not SHELLS[name] then return "busy" end
  for _, a in ipairs(r.ancestors or {}) do
    local an = tostring(a.name or ""):gsub("^%-", "")
    if SHELLS[an] and an ~= "login" then return "busy" end
  end
  return "idle"
end

-- Wait up to WAIT seconds (default 10) for a starting pane, then type TEXT + enter only if the pane
-- is an idle shell. Returns true, or nil and why not.
function M.type_if_idle(sid, bid, text, wait)
  local deadline = os.time() + (wait or 10)
  local st = M.pane_state(sid, bid)
  while st == "starting" and os.time() < deadline and rex.sleep do
    rex.sleep(0.3)
    st = M.pane_state(sid, bid)
  end
  if st ~= "idle" then return nil, "pane is " .. st end
  return M.type_into(sid, bid, text)
end

function M.type_into(sid, bid, text)
  local parts = {}
  if text ~= "" then parts[1] = { paste = text } end
  parts[#parts + 1] = { key = "enter" }
  local r, err = M.block_call(sid, "input", { block_id = bid, parts = parts })
  -- Never retry an ambiguous submission. Older Rex servers reject the method before writing.
  if r or not tostring(err):find("code=method_not_found", 1, true) then return r, err end
  return M.block_call(sid, "write", { block_id = bid, data = text .. "\r" })
end

function M.wait_ready(label)
  local config = M.config.labelled[label]
  local ready = config.ready
  if not ready then return end
  local path = ready ~= true and expand_home(ready.path) or nil
  local socket = config.running and expand_home(config.running.socket)
  local deadline = os.time() + (ready ~= true and ready.timeout or 30)
  repeat
    if ready == true then
      if M.labelled_running(label) then return end
    elseif socket == path then
      if M.socket_answers(path) then return end
    else
      local r = exec({ "test", "-e", path })
      if r and r.ok then return end
    end
    if os.time() >= deadline or not rex.sleep then break end
    rex.sleep(0.2)
  until false
  return label .. ": readiness timed out waiting for " .. (path or "running check") .. "; continuing"
end

-- A program name or path that runs Claude Code, Amp or the Antigravity CLI.
function M.agent_program(name)
  name = name and basename(name)
  return name == "claude" or name == "amp" or (name == "agy" and M.config.agy == true)
end

-- Template/pending commands may prefix the executable with environment assignments.
function M.agent_command(text)
  local words = M.split(text or "")
  for _, word in ipairs(words) do
    if not word:match("^[%a_][%w_]*=") then return M.agent_program(word) end
  end
  return false
end

-- Publish just this launch, not a full (potentially slow) scan of every session. The watcher
-- still reconciles the complete map. Fresh process reads avoid caching the shell's old argv.
-- Nine wall-clock seconds leave a margin for filesystem writes within the 10s target.
-- The watcher passes a shorter budget for agents started by hand.
function M.publish_started(sid, bid, requested_name, budget)
  if not M.config.hub then return end
  local deadline = os.time() + (budget or 9)
  local function publish()
    repeat
      local leaf = leaf_info(sid, bid, {})
      M.prefetch(leaf.pid and { leaf.pid } or {})
      local e = M.classify(leaf)
      if e and AGENT_KINDS[e.kind] then
        local v = M.raw_view(sid)
        if not v then return false end
        for _, w in ipairs(v.windows or {}) do
          for _, layer in ipairs(w.layers or {}) do
            for _, b in ipairs(layer.blocks or {}) do
              if b.block_id == bid then e.label, e.window, e.window_id = b.label, w.label, w.window_id end
            end
          end
        end
        e.session, e.session_id = v.label, sid
        local server = M.server_id()
        local native = leaf_native(sid, leaf)
        local done = with_names_lock(function()
          local doc = M.read_json(M.paths.names)
          if not doc or doc.server ~= server then doc = M.names_doc({}, {}, server, os.time()) end
          local snap = M.load_snap()
          local previous = snap.panes[bid] or doc.blocks[bid]
          local taken = {}
          for id, entry in pairs(doc.blocks) do if id ~= bid then taken[entry.hub_name] = true end end
          local name = e._env_hub or requested_name or (previous and previous.hub_name)
          if not M.hub_valid(name) or taken[name] then name = M.hub_pick(e, bid, taken) end
          e.hub_name = name
          doc.blocks[bid] = M.names_doc({ [bid] = e }, { [bid] = e._pids }, server, os.time()).blocks[bid]
          doc.blocks[bid].published_at = os.time()
          doc.saved_at = os.time()
          if os.time() >= deadline or M.server_id() ~= server then return false end
          e.cwd, e.seen, e.alive_on = leaf.cwd, os.time(), server
          local prev = snap.panes[bid]
          e.native = native_observation(native, leaf, prev and prev.kind == e.kind and prev or nil, server, e.kind, snap.server)
          e._pids, e._env_hub, e._name, e._name_source = nil, nil, nil, nil
          snap.panes[bid], snap.server = e, server
          M.write_json(M.paths.snap, snap, "600")
          M.write_json(M.paths.names, doc, "600")
          return true
        end)
        if done then return true end
      end
      if os.time() >= deadline or not rex.sleep then return false end
      rex.sleep(0.2)
    until false
  end
  publication.deadline = deadline
  local ok, result = pcall(publish)
  publication.deadline = nil
  if not ok or not result then
    return ("agent PID publication unconfirmed within %ds; watcher will retry"):format(budget or 10)
      .. (not ok and (": " .. tostring(result)) or "")
  end
end

-- Serialize labelled launches while they start. Expire abandoned locks after two minutes;
-- an unconfirmed launch warns but must not block every subsequent labelled launch indefinitely.
function M.start_command(sid, bid, text, label, hold, agent, hub_name)
  local function start()
    local deadline = os.time() + 10
    local state = M.pane_state(sid, bid)
    while state == "starting" and os.time() < deadline and rex.sleep do
      rex.sleep(0.3)
      state = M.pane_state(sid, bid)
    end
    if state ~= "idle" then return nil, "pane is " .. state end
    -- Check after waiting for the shell, not only when the picker or template was opened.
    if label then
      local reason = M.labelled_running(label)
      if reason then return nil, reason end
    end
    if hold then
      return block_call(sid, "write", { block_id = bid, data = text })
    end
    local ok, err = M.type_if_idle(sid, bid, text, 0)
    if ok and agent and not label then return ok, M.publish_started(sid, bid, hub_name) end
    if not ok or not label then return ok, err end
    local config = M.config.labelled[label]
    local ready = config.ready
    -- When readiness is the running probe, honor its timeout instead of failing at 10s first.
    if ready == true or (ready and config.running and expand_home(ready.path) == expand_home(config.running.socket)) then
      return ok, M.wait_ready(label)
    end
    deadline = os.time() + 10
    repeat
      if M.labelled_running(label) then return ok, M.wait_ready(label) end
      if os.time() >= deadline or not rex.sleep then break end
      rex.sleep(0.2)
    until false
    return ok, label .. ": launch not confirmed within 10s; continuing"
  end
  if not label then return start() end
  local lock = acquire_lock("labelled-start.lock")
  if not lock then return nil, "labelled launch locked: " .. M.paths.state .. "/labelled-start.lock" end
  local ok, result, detail = pcall(start)
  release_lock(lock)
  if not ok then return nil, tostring(result) end
  return result, detail
end

-- The line revive types for entry E running ARGV; the leading space keeps it out of shell history.
local function revive_line(e, argv)
  argv = M.resume_argv(e, argv)
  local cmd = M.hub_prefix(e) .. M.join(argv)
  return argv, e.cwd and (" cd " .. M.quote(e.cwd) .. " && " .. cmd) or (" " .. cmd)
end

-- The same line, for a person to run in a pane that Revive withholds; nil for services (their
-- action is session-wide) and entries without a command. Only printed, never executed.
function M.manual_command(e)
  if not e or e.kind == "services" then return nil end
  local argv = e.revive
  if e.kind == "labelled" then
    local config = M.config.labelled[e.label]
    argv = config and config.cmd
  end
  if not argv or #argv == 0 then return nil end
  local _, line = revive_line(e, argv)
  return trim(line)
end

-- What revive would do now: { todo = { {bid, sid, entry, line} }, services = { sid... } }.
function M.revive_plan()
  local snap = M.load_snap()
  local live, service_conflicts = {}, {}
  local views = M.snapshot()
  local matches, parents = M.labelled_processes()
  for _, v in ipairs(views) do
    service_conflicts[v.session_id] = native_service_conflict(v, snap.panes)
    for i, w in ipairs(v.windows) do
      local location = (v.label or "Session") .. " › " .. (w.label or ("Tab " .. i))
      for _, leaf in ipairs(M.leaves(w.layout)) do live[leaf.block_id] = { sid = v.session_id, leaf = leaf, location = location } end
    end
  end
  local todo, services, seen_sid, skipped, service_entries = {}, {}, {}, {}, {}
  local service_panes = 0
  for bid, e in pairs(snap.panes) do
    local l = live[bid]
    if l then
      if e.kind == "services" then
        if service_conflicts[l.sid] then
          skipped[#skipped + 1] = { bid = bid, label = e.label, location = l.location, reason = service_conflicts[l.sid],
            summary = "Native recovery blocks the session-wide services action" }
        elseif M.config.services.action and M.pane_state(l.sid, bid) == "idle" then
          service_panes = service_panes + 1
          if not seen_sid[l.sid] then
            seen_sid[l.sid] = true
            services[#services + 1] = l.sid
            service_entries[l.sid] = e
          end
        end
      elseif SHELLS[l.leaf.fg] and e.revive and #e.revive > 0 then
        local native, summary = M.native_recovery_reason(e, leaf_native(l.sid, l.leaf))
        local argv, reason, label = e.revive, native
        if e.kind == "labelled" then
          label = e.label
          local config = M.config.labelled[label]
          if not config then reason, summary = "labelled configuration removed", "Labelled configuration removed"
          else
            argv = config.cmd
            reason = reason or M.labelled_running(label, matches, parents, views)
          end
        end
        if reason then
          skipped[#skipped + 1] = { bid = bid, label = e.label, location = l.location, reason = reason,
            summary = summary or "Program is already running",
            command = native and reason == native and M.manual_command(e) or nil }
        else
          local line
          argv, line = revive_line(e, argv)
          todo[#todo + 1] = { bid = bid, sid = l.sid, e = e, line = line, labelled = label, argv = argv }
        end
      end
    end
  end
  table.sort(todo, function(a, b)
    if (a.labelled ~= nil) ~= (b.labelled ~= nil) then return a.labelled ~= nil end
    local ka = { a.e.session or "", a.e.window or "", a.bid }
    local kb = { b.e.session or "", b.e.window or "", b.bid }
    for i = 1, 3 do if ka[i] ~= kb[i] then return ka[i] < kb[i] end end
    return false
  end)
  table.sort(services)
  return { todo = todo, services = services, service_panes = service_panes, skipped = skipped,
    service_entries = service_entries }
end

-- Service actions are session-wide, not individual pane commands. Keep their selector IDs
-- distinct so neither picker nor --only pretends to offer per-pane service control.
function M.revive_items(plan)
  local items = {}
  for _, t in ipairs(plan.todo) do
    items[#items + 1] = { id = t.bid, title = (t.e.session or "") .. " › " .. (t.e.label or t.e.window or "pane"),
      subtitle = home_tilde(t.e.cwd), detail = t.e.kind, icon = t.labelled and "server" or "terminal", selected = true }
  end
  for _, sid in ipairs(plan.services) do
    local e = (plan.service_entries or {})[sid] or {}
    items[#items + 1] = { id = "services:" .. sid, title = (e.session or sid) .. " › services (whole session)",
      subtitle = home_tilde(e.cwd), detail = "service", icon = "server", selected = true }
  end
  return items
end

-- nil selects everything; an empty string selects nothing. Unknown IDs never broaden selection.
function M.revive_selection(plan, only)
  local chosen = {}
  if only ~= nil then
    for id in only:gmatch("[^,]+") do chosen[id] = true end
  else
    for _, t in ipairs(plan.todo) do chosen[t.bid] = true end
    for _, sid in ipairs(plan.services) do chosen["services:" .. sid] = true end
  end
  return chosen
end

function M.revive(plan, chosen, report)
  local function start(t)
    if not chosen[t.bid] then return end
    -- A picker can outlive a new native report or a server upgrade. Recheck before launch;
    -- templates intentionally use start_command directly on newly created blocks.
    local saved = M.load_snap().panes[t.bid] or t.e
    local observation = M.native_resume(t.sid, t.bid)
    local reason = M.native_recovery_reason(saved, observation)
      or M.native_recovery_reason(t.e, observation)
    if reason then
      report("skipped: " .. tostring(t.e.label or t.bid) .. ": " .. reason)
      local cmd = M.manual_command(t.e)
      if cmd then report("  run it yourself: " .. cmd) end
      return
    end
    local ok, err = M.start_command(t.sid, t.bid, t.line, t.labelled, false, AGENT_KINDS[t.e.kind])
    if not ok then
      report("skipped: " .. (t.e.session or "") .. " / " .. (t.e.window or "") .. ": " .. tostring(err))
    else
      report("started: " .. (t.e.session or "") .. " / " .. (t.e.window or "") .. " → " .. M.join(t.argv):sub(1, 80))
      if err then report("warning: " .. err) end
    end
  end
  for _, t in ipairs(plan.todo) do if t.labelled then start(t) end end
  for _, sid in ipairs(plan.services) do
    if chosen["services:" .. sid] then
      local out, err = M.run_services(sid)
      report("services: " .. tostring(out or err):sub(1, 200))
    end
  end
  for _, t in ipairs(plan.todo) do if not t.labelled then start(t) end end
end

-- ---- notice after a server restart ------------------------------------------------------------

-- Whether the restart notice is due: the save before the watcher started (PREV) was taken under
-- another server than the one running now (CUR), and no notice went out for CUR yet. NOTIFIED is
-- notified.json, which keeps a watcher that launchd restarts (or a second watcher) from repeating it.
function M.restart_notice_due(prev, cur, notified, cache)
  if prev == nil or cur == nil then return false end -- first install, or the server isn't answering
  if M.same_server(prev, cur, cache or {}) then return false end -- only the watcher restarted
  return not (type(notified) == "table" and notified.server == cur)
end

function M.restart_message(n)
  return string.format("%d %s can be brought back — press ⌘⇧B", n, n == 1 and "pane" or "panes")
end

-- Show a macOS notification. REX_AGENTS_NOTIFY_CMD replaces osascript (tests); it gets TITLE TEXT.
-- The texts travel as arguments of `on run argv`, so nothing in them is parsed as AppleScript.
function M.notify(title, text)
  local cmd = env("REX_AGENTS_NOTIFY_CMD", nil)
  local argv = cmd and { cmd, title, text } or { "osascript",
    "-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)", "-e", "end run",
    title, text }
  local r, err = exec(argv)
  if not r then return nil, err end
  if not r.ok then return nil, trim((r.stderr or "") ~= "" and r.stderr or ("exit " .. tostring(r.code))) end
  return true
end

-- The watcher found no sessions to save. verify must not call that a stuck watcher.
function M.note_idle() M.write_json(M.paths.idle, { at = os.time(), server = M.server_id() }, "600") end

-- Tell the user that the watcher has not managed to save for MINUTES. Returns done, what happened.
function M.missed_saves_notice(minutes)
  if M.config.notify == false then return true, "off (notify = false)" end
  local ok, err = M.notify("rex-agents", string.format("Sessions not saved for %d min — run rex-agents verify", minutes))
  if not ok then return false, "notify failed: " .. tostring(err) end
  return true, "sent"
end

-- Called by the watcher after each save until it returns non-nil. PREV is panes.json's server from
-- before the watcher's first save. Returns { count, sent, why } once decided, or nil to try again
-- after the next save (no save has happened under this server yet).
function M.restart_notice(prev)
  if M.config.notify == false then return { count = 0, why = "off (notify = false)" } end
  local cur = M.server_id()
  if cur == nil or M.load_snap().server ~= cur then return nil end -- the save under this server was skipped
  local okn, notified = pcall(M.read_json, M.paths.notified)
  if not M.restart_notice_due(prev, cur, okn and notified or nil) then
    return { count = 0, why = "not due (no server restart, or already sent for this server)" }
  end
  local plan = M.revive_plan()
  local n = #plan.todo + plan.service_panes
  -- recorded before notifying: a failing notifier must not make every watcher restart try again
  M.write_json(M.paths.notified, { server = cur, saved_at = os.time(), count = n }, "600")
  if n == 0 then return { count = 0, why = "nothing to bring back" } end
  local ok, err = M.notify("rex-agents", M.restart_message(n))
  if not ok then return { count = n, why = "notify failed: " .. tostring(err) } end
  return { count = n, sent = true, why = "sent: " .. M.restart_message(n) }
end

function M.revive_row(t, full)
  local e = t.e
  local command = M.join(t.argv or e.revive)
  return string.format("%-14s %-16s %s%s%s", (e.session or ""):sub(1, 14), (e.window or ""):sub(1, 16),
    full and command or command:sub(1, 110), M.hub_prefix(e) ~= "" and ("  [" .. e.hub_name .. "]") or "",
    e.note and ("  (" .. e.note .. ")") or "")
end

function M.run_services(sid)
  local action = M.config.services.action
  if not action then return nil, "no services action configured" end
  local view = M.view(sid)
  if not view then return nil, "session-wide services blocked: cannot inspect session" end
  local reason = native_service_conflict(view, M.load_snap().panes)
  if reason then return nil, reason end
  -- the same rex binary bin/rex-agents ran (PATH here prefers the installed app's)
  local argv = { env("REX_AGENTS_REX", "rex"), "--autostart=false" }
  local pin = os.getenv("REX_AGENTS_SERVER")
  if pin and pin ~= "" then argv[#argv + 1] = "-S"; argv[#argv + 1] = pin end -- never fall back to another server
  for _, a in ipairs({ "do", "-s", sid, action }) do argv[#argv + 1] = a end
  local r, err = exec(argv, { timeout = 120 })
  if not r then return nil, err end
  return trim(r.stdout ~= "" and r.stdout or r.stderr)
end

-- ---- templates -------------------------------------------------------------------------------

local function index_unique(index, key, item)
  if index[key] == nil then index[key] = item else index[key] = false end
end

local function tpl_blocks(node, out)
  if not node then return out end
  if node.block then
    if node.block.label then index_unique(out, node.block.label, node.block) end
  elseif node.split then
    tpl_blocks(node.split.before, out)
    tpl_blocks(node.split.after, out)
  end
  return out
end

local function services_cmd(leaf)
  local v = M.config.services.labels[leaf.label]
  if v == true then
    if not leaf.pid then return nil end
    local argv = M.argv(leaf.pid)
    if not argv then return nil end
    return M.join(concat({ basename(argv[1]) }, slice(argv, 2)))
  end
  if type(v) == "string" then return v end
  return nil
end

local function tpl_node(node, old_blocks, hub_for)
  if not node then return nil end
  if node.block_id then
    local e = M.classify(node)
    local cmd
    if e and e.kind == "services" then
      cmd = services_cmd(node)
    elseif e and e.fresh then
      cmd = M.join(e.fresh)
    end
    local b = { cwd = home_tilde(node.cwd), cmd = cmd }
    if e and e.revive and e.kind ~= "services" and not list_eq(e.revive, e.fresh) then
      b.resume = M.join(e.revive) -- same conversation; "cmd" starts a new one
    end
    local old = node.label and old_blocks[node.label]
    if e and AGENT_KINDS[e.kind] then b.hub_name = hub_for(node, e, old) end
    if old and not b.cmd and old.cmd then -- keep hand-written commands of labelled panes
      b.cmd = old.cmd
      if old.hold then b.hold = true end
      if M.config.hub then b.hub_name = old.hub_name end
    end
    if node.label and node.label ~= "shell" then b.label = node.label end
    return { block = b }
  end
  return { split = { direction = node.direction, ratio = node.ratio or 0.5,
    before = tpl_node(node.before, old_blocks, hub_for), after = tpl_node(node.after, old_blocks, hub_for) } }
end

function M.template_path(name) return M.paths.templates .. "/" .. M.slug(name) .. ".json" end

function M.load_template(name)
  local t = M.read_json(M.template_path(name))
  if type(t) ~= "table" then error("template not found: " .. tostring(name), 0) end
  if type(t.name) ~= "string" or type(t.windows) ~= "table" or #t.windows == 0 then
    error("invalid template: " .. tostring(name), 0)
  end
  return t
end

function M.template_names()
  local r = exec({ "ls", "-1", M.paths.templates })
  local out = {}
  if r and r.ok then
    for f in r.stdout:gmatch("[^\n]+") do
      if f:match("%.json$") then out[#out + 1] = f:sub(1, -6) end
    end
  end
  table.sort(out)
  local ok, last = pcall(M.read_json, M.paths.last_template)
  if ok and type(last) == "table" then
    for i, name in ipairs(out) do
      if name == last.name then table.remove(out, i); table.insert(out, 1, name); break end
    end
  end
  return out
end

function M.template_default_name(v, window_id)
  if not window_id then return v.label end
  for _, w in ipairs(v.windows) do
    if w.window_id == window_id then
      local name = w.label or v.label
      if not is_default_window_label(name) then return name end
      for _, leaf in ipairs(M.leaves(w.layout)) do if leaf.cwd then return basename(leaf.cwd) end end
      return v.label
    end
  end
end

-- Save a session (or one window of it) as ~/.config/rex/templates/NAME.json.
function M.template_save(sid, name, window_id, v, replace)
  v = v or M.view(sid)
  if not v then error("session " .. tostring(sid) .. " not found", 0) end
  local wins = {}
  for _, w in ipairs(v.windows) do
    if w.layout and (window_id == nil or w.window_id == window_id) then wins[#wins + 1] = w end
  end
  if #wins == 0 then
    if window_id then error("window " .. window_id .. " not found", 0) end
    error("session " .. tostring(v.label or sid) .. " has no tiled panes to save", 0)
  end
  if not name or name == "" then
    name = M.template_default_name(v, window_id)
  end
  local path = M.template_path(name)
  local before = read_file(path)
  local scope = window_id and "tab" or "session"
  if type(replace) == "table" and (replace.before ~= before or replace.to ~= #wins or replace.name ~= name) then
    error("Template or tab count changed. Save again to confirm.", 0)
  end
  local by_id, by_label, current = {}, {}, {}
  if before then
    local old = rex.json.decode(before)
    if type(old) ~= "table" or type(old.windows) ~= "table" then error("Cannot read existing template: " .. path, 0) end
    if not replace and (#old.windows > #wins or (old.scope and old.scope ~= scope) or (old.name and old.name ~= name)) then
      return nil, { name = name, previous = old.name or name, from = #old.windows, to = #wins, before = before }
    end
    for _, w in ipairs(old.windows) do
      if w.window_id then index_unique(by_id, w.window_id, w) end
      index_unique(by_label, w.label or "", w)
    end
  end
  for _, w in ipairs(wins) do index_unique(current, is_default_window_label(w.label) and "" or w.label, w) end
  M.prefetch_views({ v })
  -- hub name of an agent pane: a hand-written one in the old template wins, then what the program
  -- runs with, then the one the last save chose, else a new one
  local snap = M.load_snap().panes
  local taken = M.live_hub_names(snap)
  local function hub_for(node, e, previous)
    if not M.config.hub then return nil end
    if previous and previous.hub_name then return previous.hub_name end
    local name_from_env = node.pid and M.proc_env(node.pid, "HUB_NAME")
    if M.hub_valid(name_from_env) then return name_from_env end
    local s = snap[node.block_id]
    if s and M.hub_valid(s.hub_name) then return s.hub_name end
    local n = M.hub_pick({ kind = e.kind, label = node.label, session = v.label, _name = e._name,
      _name_source = e._name_source }, node.block_id, taken)
    taken[n] = true
    return n
  end
  local tw = {}
  for _, w in ipairs(wins) do
    local label = not is_default_window_label(w.label) and w.label or nil
    local previous = by_id[w.window_id] or (current[label or ""] and by_label[label or ""])
    local old_blocks, labels = {}, {}
    if previous then
      tpl_blocks(previous.layout, old_blocks)
      for _, leaf in ipairs(M.leaves(w.layout)) do
        if leaf.label then index_unique(labels, leaf.label, leaf) end
      end
      for key, unique in pairs(labels) do if not unique then old_blocks[key] = nil end end
    end
    tw[#tw + 1] = { label = label, window_id = w.window_id, layout = tpl_node(w.layout, old_blocks, hub_for) }
  end
  local tpl = { name = name, scope = scope, session_id = v.session_id or sid, saved_at = os.date("%Y-%m-%d %H:%M"), windows = tw }
  if read_file(path) ~= before then error("Template changed during save. Save again to confirm.", 0) end
  if before then write_file(path .. ".bak", before, "600") end
  M.write_json(path, tpl, "600")
  return { saved = home_tilde(path), windows = #tw, name = name }
end

-- HUB(name) → the name to use (template_open makes taken names unique); nil = use as written.
local function rex_layout(node, fresh, hub, launches)
  if node.block then
    local b = node.block
    local opts = {}
    if b.cwd then opts.cwd = expand_home(b.cwd) end
    local cmd
    if fresh then cmd = b.cmd else cmd = b.resume or b.cmd end
    local labelled = cmd and M.labelled_command(cmd)
    local hub_name
    if M.config.hub and cmd and b.hub_name then
      local n = hub and hub(b.hub_name) or b.hub_name
      if not M.hub_valid(n) then n = M.hub_slug(n) end
      if n ~= "" then
        hub_name = n
        if not fresh and b.resume and cmd == b.resume then
          local argv = M.split(cmd)
          local resumed = M.resume_argv({ kind = "claude", hub_name = n }, argv)
          if resumed ~= argv then cmd = M.join(resumed) end
        end
        if M.config.hub_env then cmd = "HUB_NAME=" .. n .. " " .. cmd end
      end
    end
    if launches then
      launches[#launches + 1] = { cmd = cmd, labelled = labelled, hold = b.hold, label = b.label, hub_name = hub_name }
    elseif cmd then opts.initial_input = b.hold and cmd or (cmd .. "\r") end -- hold: typed, not run
    local out = { flavor = SHELL_FLAVOR, options = opts }
    if b.label and b.label ~= "shell" then out.label = b.label end
    return { block = out }
  end
  local s = node.split
  return { split = { direction = s.direction, ratio = s.ratio or 0.5,
    before = rex_layout(s.before, fresh, hub, launches), after = rex_layout(s.after, fresh, hub, launches) } }
end
M.rex_layout = rex_layout

local function has_resume(node)
  if not node then return false end
  if node.block then return node.block.resume ~= nil end
  return node.split ~= nil and (has_resume(node.split.before) or has_resume(node.split.after))
end

function M.template_has_resume(tpl)
  for _, w in ipairs(tpl.windows or {}) do if has_resume(w.layout) then return true end end
  return false
end

function M.session_by_label(label)
  for _, s in ipairs(M.sessions()) do if s.label == label then return s end end
  return nil
end

-- HUB(name) for launches in session SESSION_LABEL: a name a live pane already uses gets the
-- session name in front (then -2, -3…).
local function hub_namer(session_label)
  local taken, sess = M.live_hub_names(), M.hub_slug(session_label or "")
  return function(n)
    if not M.hub_valid(n) then n = M.hub_slug(n) end
    if n == "" then return n end
    local t = n
    if taken[t] and sess ~= "" and not starts_with(t, sess .. "-") then t = M.hub_slug(sess .. "-" .. n) end
    local i = 2
    while taken[t] do t = n:sub(1, 60) .. "-" .. i; i = i + 1 end
    taken[t] = true
    return t
  end
end

-- Start what rex_layout collected: LAUNCHES[i][j] in block BLOCK_IDS[i][j] of session SID,
-- labelled programs first. Returns messages about warnings and skipped panes.
local function launch_all(sid, block_ids, launches)
  local messages = {}
  -- Do not put guarded commands in initial_input: another copy may start while the session opens.
  for _, labelled_first in ipairs({ true, false }) do
    for i, list in ipairs(launches) do
      for j, launch in ipairs(list) do
        if launch.cmd and (launch.labelled ~= nil) == labelled_first then
          local ok, detail = M.start_command(sid, block_ids[i][j],
            launch.cmd, launch.labelled, launch.hold, launch.agent or M.agent_command(launch.cmd), launch.hub_name)
          launch.started = not not ok
          if detail then messages[#messages + 1] = (launch.label or "pane") .. ": " .. (ok and "warning: " or "skipped: ") .. detail end
        end
      end
    end
  end
  return messages
end

-- Our generated resume commands end in the conversation selector. Flags like --model
-- change between launches and are not part of a conversation's identity.
local function conversation(argv)
  if type(argv) ~= "table" or #argv < 3 then return nil end
  local prog, selector = basename(argv[1]), argv[#argv - 1]
  if (prog == "claude" and selector == "--resume") or (prog == "agy" and selector == "--conversation")
    or (prog == "amp" and selector == "continue" and argv[#argv - 2] == "threads") then
    return prog .. ":" .. argv[#argv]
  end
end

-- Native Undo hides even the block from list_blocks. Its terminal and agent still
-- exist. Check once per picker, and read again when executing the selected action.
function M.closed_conversations()
  local snap = M.load_snap().panes
  local live, complete = M.live_block_ids()
  if complete == false then return {} end
  local running, closed, pids = {}, {}, nil
  for bid, e in pairs(snap) do
    local id = conversation(e.revive)
    if id and AGENT_KINDS[e.kind] and not (e.kind == "agy" and M.config.agy == false) then
      if not live[bid] and (e.agent_pid or e.terminal_pid) and not pids then
        local r = exec({ "/bin/ps", "-axo", "pid=" })
        if not r or not r.ok or not r.stdout:match("%d") then return {} end
        pids = {}
        for pid in r.stdout:gmatch("%d+") do pids[tonumber(pid)] = true end
      end
      -- Old snapshots have no PIDs. Rex can retain a close for at most 600s
      -- from removal, not from the last time the watcher saw the program.
      local unknown = not e.agent_pid and not e.terminal_pid and (not e.missing_since or os.time() - e.missing_since < 600)
      if live[bid] or unknown or (pids and (pids[e.agent_pid] or pids[e.terminal_pid])) then
        running[id] = true
      elseif type(e.fresh) == "table" and not list_eq(e.revive, e.fresh) then
        closed[bid] = e
      end
    end
  end
  for bid, e in pairs(closed) do if running[conversation(e.revive)] then closed[bid] = nil end end
  return closed
end

local function saved_epoch(s)
  local y, mo, d, h, mi = tostring(s or ""):match("^(%d+)%-(%d+)%-(%d+) (%d+):(%d+)$")
  if not y then return nil end
  return os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = 59 })
end
M.saved_epoch = saved_epoch

-- Panes of template TPL whose agent went on in another conversation after the template was saved:
-- a closed pane with the same tab label (when the template names its tab), pane label and folder
-- ran a different conversation of the same program later. A conversation running now is left out.
-- Returns { block = the template's block table, resume = newer command, seen, session, window }.
function M.template_newer(tpl, closed)
  local saved = saved_epoch(tpl.saved_at)
  if not saved then return {} end
  closed = closed or M.closed_conversations()
  local out, matches = {}, {}
  local function visit(node, window)
    if not node then return end
    if node.split then visit(node.split.before, window); visit(node.split.after, window); return end
    local b = node.block
    if not (b and b.resume and b.label) then return end
    local argv = M.split(b.resume)
    local original = conversation(argv)
    if not original then return end
    local best, ambiguous
    for _, e in pairs(closed) do
      local same = tpl.session_id and e.session_id == tpl.session_id
      local same_tab = e.window == window.label or (not window.label and is_default_window_label(e.window))
      if same and window.window_id and e.window_id then same_tab = window.window_id == e.window_id end
      if (same or (tpl.name and e.session == tpl.name)) and e.label == b.label and same_tab
        and e.cwd == expand_home(b.cwd or "") and e.revive[1] == argv[1] and (e.seen or 0) > saved then
        if best and (best.session_id ~= e.session_id or best.window_id ~= e.window_id) then return end
        if not best or e.seen > best.seen then best, ambiguous = e, false
        elseif e.seen == best.seen and M.join(e.revive) ~= M.join(best.revive) then ambiguous = true end
      end
    end
    if best and not ambiguous and conversation(best.revive) ~= original then
      index_unique(matches, conversation(best.revive), { block = b, label = b.label, resume = M.join(best.revive), seen = best.seen,
        session = best.session, window = best.window })
    end
  end
  for _, w in ipairs(tpl.windows or {}) do visit(w.layout, w) end
  for _, match in pairs(matches) do if match then out[#out + 1] = match end end
  return out
end

-- Open a template as a new session. Returns the session.create result, or nil + message.
-- NEWEST: continue the newer conversations template_newer finds instead of the saved ones.
function M.template_open(name, fresh, newest)
  local tpl = M.load_template(name)
  if M.session_by_label(tpl.name) then
    return nil, string.format("A session named %q is already open; switch to it with ⌘K.", tpl.name)
  end
  if newest and not fresh then
    for _, n in ipairs(M.template_newer(tpl)) do n.block.resume = n.resume end
  end
  local hub = hub_namer(tpl.name)
  local wins, launches = {}, {}
  for i, w in ipairs(tpl.windows or {}) do
    launches[i] = {}
    wins[#wins + 1] = { window_label = w.label, layout = rex_layout(w.layout, fresh, hub, launches[i]) }
  end
  local r, err = rex.call("session.create", { label = tpl.name, initial_windows = wins })
  if not r then error("session.create: " .. tostring(err), 0) end
  local ids = {}
  for i, w in ipairs(r.initial_windows) do ids[i] = w.block_ids end
  r.messages = launch_all(r.session_id, ids, launches)
  M.write_json(M.paths.last_template, { name = M.slug(name) }, "600")
  return r
end


-- ---- agy native resume hook ------------------------------------------------------------------

M.paths.agy_hooks = env("REX_AGENTS_AGY_HOOKS", HOME .. "/.gemini/config/hooks.json")
local AGY_HOOK_KEY = "rex-agents"

function M.agy_hook_script()
  local linked = HOME .. "/.config/rex/rex-agents/agy-resume-hook.sh"
  if read_file(linked) then return linked end
  return HERE .. "/agy-resume-hook.sh"
end

-- "installed", "absent", or "different" (our entry runs another command).
function M.agy_hook_state()
  local ok, d = pcall(M.read_json, M.paths.agy_hooks)
  local mine = ok and type(d) == "table" and d[AGY_HOOK_KEY]
  if not mine then return "absent" end
  local pre = type(mine) == "table" and mine.PreInvocation
  if type(pre) == "table" and pre[1] and pre[1].command == M.agy_hook_script() then return "installed" end
  return "different"
end

-- Add (or with REMOVE, take out) rex-agents' PreInvocation hook in agy's hooks.json. Other
-- hooks stay as they are; the file is backed up first.
function M.agy_hook_install(remove)
  local path = M.paths.agy_hooks
  local text = read_file(path)
  -- Rex decodes [] and {} to the same Lua value. Keep the rest of the file in JSON.
  local r = exec({ "/usr/bin/osascript", "-l", "JavaScript", "-e", [[
    ObjC.import('Foundation')
    function run(args) {
      const bytes = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile
      const hooks = JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(bytes, $.NSUTF8StringEncoding)))
      if (!hooks || typeof hooks !== 'object' || Array.isArray(hooks)) throw Error('Expected hooks object')
      const key = args[0]
      if (args[1] === '') {
        if (!(key in hooks)) return 'absent'
        delete hooks[key]
      } else hooks[key] = {PreInvocation: [{type: 'command', command: args[1], timeout: 5}]}
      return JSON.stringify(hooks, null, 2)
    }
  ]], AGY_HOOK_KEY, remove and "" or M.agy_hook_script() }, { stdin = text or "{}" })
  if not r or not r.ok or not r.stdout then error("cannot read " .. path .. "; fix it first", 0) end
  if trim(r.stdout) == "absent" then return "not installed" end
  if read_file(path) ~= text then error(path .. " changed; try again", 0) end
  if text then write_file(path .. ".before-rex-agents", text, "600") end
  write_file(path, r.stdout, "600")
  return remove and "removed" or "installed"
end

-- ---- closed agents ---------------------------------------------------------------------------

-- Agents whose tab was closed while panes.json still holds their conversation (for keep_missing),
-- grouped by the session and tab they were in, the most recently seen first. A conversation running
-- in another pane now is not listed. KEY is the group's first block ID.
function M.closed_agents(closed)
  closed = closed or M.closed_conversations()
  -- a conversation saved in several closed panes is offered once, from the pane that saw it last
  local latest = {}
  for bid, e in pairs(closed) do
    local cmd = conversation(e.revive)
    local best = latest[cmd]
    if not best or (e.seen or 0) > (closed[best].seen or 0) or ((e.seen or 0) == (closed[best].seen or 0) and bid < best) then
      latest[cmd] = bid
    end
  end
  local groups, by = {}, {}
  for bid, e in pairs(closed) do
    if latest[conversation(e.revive)] == bid then
      local k = tostring(e.session_id or e.session) .. "\0" .. tostring(e.window_id or e.window)
      local g = by[k]
      if not g then
        g = { session = e.session, session_id = e.session_id, window = e.window, panes = {}, seen = 0 }
        by[k] = g
        groups[#groups + 1] = g
      end
      g.panes[#g.panes + 1] = { block_id = bid, kind = e.kind, label = e.label, cwd = e.cwd, fresh = e.fresh,
        revive = e.revive, hub_name = e.hub_name, seen = e.seen }
      if (e.seen or 0) > g.seen then g.seen = e.seen or 0 end
    end
  end
  for _, g in ipairs(groups) do
    table.sort(g.panes, function(a, b) return a.block_id < b.block_id end) -- creation order
    g.key = g.panes[1].block_id
  end
  table.sort(groups, function(a, b) if a.seen ~= b.seen then return a.seen > b.seen end return a.key < b.key end)
  return groups
end

-- 1-3 panes side by side; more in two columns.
local function stack(nodes, direction)
  if #nodes == 1 then return nodes[1] end
  local half = math.floor(#nodes / 2)
  local before, after = {}, {}
  for i, x in ipairs(nodes) do if i <= half then before[#before + 1] = x else after[#after + 1] = x end end
  return { split = { direction = direction, ratio = half / #nodes,
    before = stack(before, direction), after = stack(after, direction) } }
end
function M.grid(nodes)
  if #nodes <= 3 then return stack(nodes, "horizontal") end
  local n, left, right = math.ceil(#nodes / 2), {}, {}
  for i, x in ipairs(nodes) do if i <= n then left[#left + 1] = x else right[#right + 1] = x end end
  return { split = { direction = "horizontal", ratio = n / #nodes,
    before = stack(left, "vertical"), after = stack(right, "vertical") } }
end

-- Reopen closed group KEY as a new tab with its conversations: in its session if that is still
-- open (or one with its name), else in a new session with its name.
function M.reopen_closed(key)
  local closed = M.closed_conversations()
  local g
  for _, x in ipairs(M.closed_agents(closed)) do if x.key == key then g = x end end
  if not g then return nil, "Nothing to reopen: those agents are open again or no longer saved." end
  local nodes = {}
  for _, p in ipairs(g.panes) do
    nodes[#nodes + 1] = { block = { label = p.label, cwd = p.cwd, cmd = M.join(p.fresh), resume = M.join(p.revive),
      hub_name = p.hub_name } }
  end
  local target
  for _, s in ipairs(M.sessions()) do if s.session_id == g.session_id then target = s end end
  if not target and g.session then target = M.session_by_label(g.session) end
  local launches = { {} }
  local layout = rex_layout(M.grid(nodes), false, hub_namer(target and target.label or g.session), launches[1])
  local label = (g.window and not is_default_window_label(g.window)) and g.window or nil
  local sid, ids
  if target then
    local r, err = session_call("session.new_window", { session_id = target.session_id, window_label = label, layout = layout },
      { target.session_id })
    if not r then error("session.new_window: " .. tostring(err), 0) end
    sid, ids = target.session_id, r.block_ids
  else
    local r, err = rex.call("session.create", { label = g.session, initial_windows = { { window_label = label, layout = layout } } })
    if not r then error("session.create: " .. tostring(err), 0) end
    sid, ids = r.session_id, r.initial_windows[1].block_ids
  end
  local messages = launch_all(sid, { ids }, launches)
  local started, submitted = 0, {}
  for i, launch in ipairs(launches[1]) do
    if launch.started then
      started = started + 1
      submitted[conversation(g.panes[i].revive)] = true
    end
  end
  local forgot = started == 0 or with_names_lock(function()
    local snap = M.load_snap()
    -- Consume older copies too, but never a new publication made during launch.
    for bid, old in pairs(closed) do
      local current, id = snap.panes[bid], conversation(old.revive)
      if submitted[id] and current and current.seen == old.seen and conversation(current.revive) == id then snap.panes[bid] = nil end
    end
    snap.generation = (snap.generation or 0) + 1
    M.write_json(M.paths.snap, snap, "600")
    return true
  end)
  if not forgot then messages[#messages + 1] = "panes.json is busy; check running agents before retrying" end
  if started < #nodes then messages[#messages + 1] = "Skipped conversations are still saved. Run rex-agents closed to retry." end
  return { session_id = sid, session = target and target.label or g.session, window = label, panes = started, failed = #nodes - started,
    new_session = target == nil, messages = messages }
end

-- The last saved pane of a Claude conversation: its entry and block ID, or nil.
function M.saved_claude(id)
  local saved, block
  for bid, e in pairs(M.load_snap().panes) do
    if e.kind == "claude" and conversation(e.revive) == "claude:" .. id
      and (not saved or (e.seen or 0) > (saved.seen or 0)) then saved, block = e, bid end
  end
  return saved, block
end

-- Continue one Claude conversation in the idle pane AT, or without AT in a new tab. Its last saved
-- command keeps its options. The caller has checked that the conversation is not running.
-- sid: where the new tab goes when the conversation's own session is gone.
function M.resume_claude(id, cwd, label, at, sid)
  local saved = M.saved_claude(id)
  local target = at
  if not target then
    local given
    for _, s in ipairs(M.sessions()) do
      if saved and s.session_id == saved.session_id then target = s end
      if s.session_id == sid then given = s end
    end
    target = target or given
    if not target then error("no Rex session to open the tab in; run this in a Rex pane", 0) end
  end
  local cmd = M.join(saved and saved.revive or { "claude", "--resume", id })
  local launches = { {} }
  -- The old pane keeps its hub name; a new tab gets a free one.
  local layout = rex_layout({ block = { label = saved and saved.label, cwd = cwd, cmd = cmd, resume = cmd,
    hub_name = saved and saved.hub_name } }, false, not at and hub_namer(target.label) or nil, launches[1])
  if at then
    launches[1][1].agent = M.agent_command(launches[1][1].cmd) -- not recognised behind "cd"
    launches[1][1].cmd = "cd " .. M.join({ cwd }) .. " && " .. launches[1][1].cmd
  else
    local r, err = session_call("session.new_window", { session_id = target.session_id, window_label = label, layout = layout },
      { target.session_id })
    if not r then error("session.new_window: " .. tostring(err), 0) end
    at = { session_id = target.session_id, window_id = r.window_id, block_id = r.block_ids[1], session = target.label, window = label }
  end
  at.messages = launch_all(at.session_id, { { at.block_id } }, launches)
  at.started = launches[1][1].started
  return at
end

-- ---- move a tab ------------------------------------------------------------------------------

-- Move tab WINDOW_ID of session SID, with its programs still running, to the session labelled NAME
-- (created when there is none). Needs session.transfer_window (Rex 1.0).
function M.move_tab(sid, window_id, name)
  if type(name) ~= "string" or not name:match("%S") then error("a session name is needed", 0) end
  local target, created = M.session_by_label(name), false
  if target and target.session_id == sid then return nil, "The tab is already in " .. name .. "." end
  if not target then
    local r, err = rex.call("session.create", { label = name })
    if not r then error("session.create: " .. tostring(err), 0) end
    target, created = { session_id = r.session_id, label = name }, true
  end
  local r, err = session_call("session.transfer_window", { session_id = sid, window_id = window_id,
    to_session_id = target.session_id, focus = true }, { sid, target.session_id })
  if not r then
    if created then session_call("session.destroy", { session_id = target.session_id }, { target.session_id }) end
    if tostring(err):find("method_not_found", 1, true) then
      return nil, "Rex could not move the tab: this Rex server is too old (needs session.transfer_window, Rex 1.0). "
        .. "rex-agents tab-to-session copies a tab instead."
    end
    return nil, "Rex could not move the tab: " .. tostring(err)
  end
  return { session = name, session_id = target.session_id, created = created }
end

-- Claude conversations in this session that are mid-turn (closing would cut the turn off).
function M.busy_claude(v)
  local busy = {}
  for _, w in ipairs(v.windows) do
    for _, leaf in ipairs(M.leaves(w.layout)) do
      if leaf.pid and not SHELLS[leaf.fg] then
        local argv = M.argv(leaf.pid)
        if argv and basename(argv[1]) == "claude" then
          local d = M.claude_session_of(leaf.pid)
          if type(d) == "table" and d.status == "busy" then
            busy[#busy + 1] = { bid = leaf.block_id, conversation = d.sessionId or leaf.pid, label = leaf.label or "Claude" }
          end
        end
      end
    end
  end
  return busy
end

-- Closing is destructive. A confirmation covers the saved panes and the busy conversations
-- we warned about, not new work that appeared while the prompt was open.
function M.close_parked(sid, before, busy)
  local current = M.view(sid)
  if not current then return nil, "Session no longer available." end
  local saved, acknowledged = {}, {}
  for _, w in ipairs(before.windows) do
    for _, leaf in ipairs(M.leaves(w.layout)) do saved[leaf.block_id] = leaf end
  end
  for _, w in ipairs(current.windows) do
    for _, leaf in ipairs(M.leaves(w.layout)) do
      local old = saved[leaf.block_id]
      -- Returning to the shell may mean the saved program was suspended, not that it exited.
      if not old or (not SHELLS[leaf.fg] and (leaf.pid ~= old.pid or leaf.fg ~= old.fg))
          or (SHELLS[leaf.fg] and not SHELLS[old.fg] and (not old.pid or process_start(old.pid) ~= false)) then
        return nil, "Panes changed. Park again to close."
      end
    end
  end
  M.prefetch_views({ current })
  for _, turn in ipairs(busy) do acknowledged[turn.bid] = turn.conversation end
  for _, turn in ipairs(M.busy_claude(current)) do
    if acknowledged[turn.bid] ~= turn.conversation then
      return nil, "Claude started working. Park again to close."
    end
  end
  return rex.call("session.destroy", { session_id = sid })
end

-- ---- tab-to-session / start-pending ----------------------------------------------------------

function M.load_pending()
  local ok, d = pcall(M.read_json, M.paths.pending)
  if ok and type(d) == "table" then return d end
  return {}
end

-- New session NAME with the tab's layout; each pane gets its resume command typed, not run.
function M.tab_to_session(sid, window_id, name)
  local v = M.view(sid)
  local w
  for _, x in ipairs(v and v.windows or {}) do if x.window_id == window_id then w = x end end
  if not w then error(string.format("window %s not found in %s", window_id, sid), 0) end
  local snap = M.load_snap().panes
  local order = {}
  local function build(n)
    if n.block_id then
      local e = snap[n.block_id] or {}
      local cmd = (e.revive and e.kind ~= "services") and (M.hub_prefix(e) .. M.join(e.revive)) or nil
      local labelled = cmd and M.labelled_command(cmd)
      if e.kind == "labelled" and M.config.labelled[e.label] then
        labelled, cmd = e.label, M.join(M.config.labelled[e.label].cmd)
      end
      local opts = { cwd = n.cwd or HOME }
      if cmd and not labelled then opts.initial_input = cmd end
      local b = { flavor = SHELL_FLAVOR, options = opts }
      if n.label and n.label ~= "shell" then b.label = n.label end
      order[#order + 1] = { old = n.block_id, label = n.label, cmd = cmd, labelled = labelled, staged = not labelled, hub_name = e.hub_name }
      return { block = b }
    end
    return { split = { direction = n.direction, ratio = n.ratio or 0.5, before = build(n.before), after = build(n.after) } }
  end
  local layout = build(w.layout)
  local r, err = rex.call("session.create", { label = name, initial_windows = { { window_label = w.label, layout = layout } } })
  if not r then error("session.create: " .. tostring(err), 0) end
  local ids = r.initial_windows[1].block_ids
  for i, o in ipairs(order) do o.new = ids[i] end
  local pend = M.load_pending()
  local keep = {}
  for _, o in ipairs(order) do if o.cmd then keep[#keep + 1] = o end end
  pend[name] = keep
  M.write_json(M.paths.pending, pend, "600")
  return { session = name, session_id = r.session_id, panes = order }
end

function M.start_pending(name)
  local pend = M.load_pending()
  local s = M.session_by_label(name)
  if not s then error("no session named " .. tostring(name), 0) end
  local started, left = {}, {}
  for _, o in ipairs(pend[name] or {}) do
    o.labelled = o.labelled or M.labelled_command(o.cmd)
  end
  for _, labelled_first in ipairs({ true, false }) do
    for _, o in ipairs(pend[name] or {}) do
      if (o.labelled ~= nil) == labelled_first then
        local ok, detail
        if o.labelled and not M.config.labelled[o.labelled] then detail = "labelled configuration removed"
        else
          if o.labelled and o.staged == false then o.cmd = M.join(M.config.labelled[o.labelled].cmd) end
          local text = o.staged == false and o.cmd or ""
          ok, detail = M.start_command(s.session_id, o.new, text, o.labelled, false, M.agent_command(o.cmd), o.hub_name)
        end
        o.error, o.warning = nil, nil
        if not ok then o.error = tostring(detail); left[#left + 1] = o
        else o.warning = detail end
        started[#started + 1] = o
      end
    end
  end
  pend[name] = (#left > 0) and left or nil -- keep the ones that failed for another try
  M.write_json(M.paths.pending, pend, "600")
  return started
end

return M
