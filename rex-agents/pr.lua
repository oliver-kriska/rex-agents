-- Find the Claude Code session that made a GitHub pull request, and its Rex pane.
--
-- Claude Code writes a "pr-link" record into a session's file when a PR comes up in it: also
-- when the session only looked at the PR. The session that made it has its first record within
-- seconds of the PR's creation, so that time (from gh) decides; anything else is "not sure".

local A = require("rex-agents.core")
local P = {}

P.CLOSE_BEFORE, P.CLOSE_AFTER = 30, 60 -- seconds around the PR's creation

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- "123", "#123", or a GitHub PR link with anything after the number.
function P.parse(text)
  local s = trim(tostring(text or ""))
  local n = s:match("^#?(%d+)$")
  local repo
  if not n then
    local rest = s:gsub("^[Hh][Tt][Tt][Pp][Ss]?://", ""):gsub("^[Ww][Ww][Ww]%.", "")
    local host, owner, name, num, tail = rest:match("^([%w%.]+)/([%w%-_%.]+)/([%w%-_%.]+)/pull/(%d+)(.*)$")
    if host and host:lower() == "github.com" and (tail == "" or tail:match("^[/?#]")) then
      repo, n = owner .. "/" .. name, num
    end
  end
  n = n and #n <= 9 and tonumber(n)
  if not n or n < 1 then return nil, "Not a PR number or GitHub PR link: " .. (s == "" and "(empty)" or s) end
  return { number = n, repo = repo }
end

-- UTC "2026-01-31T10:20:30.123Z" as epoch seconds.
function P.epoch(iso)
  local y, m, d, hh, mm, ss = tostring(iso or ""):match("^(%d+)%-(%d+)%-(%d+)T(%d+):(%d+):([%d%.]+)Z$")
  if not y then return nil end
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  if m <= 2 then y, m = y - 1, m + 12 end
  local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400)
    + math.floor((153 * (m - 3) + 2) / 5) + d - 1 - 719468
  return days * 86400 + tonumber(hh) * 3600 + tonumber(mm) * 60 + tonumber(ss)
end

-- "FILE:{record}" lines as PRs, newest first: { repo, number, url, last, sessions = { { id, file, first, last } } }
function P.group(out, ref)
  local prs, by = {}, {}
  for line in out:gmatch("[^\n]+") do
    local file, json = line:match("^(.-%.jsonl):({.*)$")
    local ok, d = pcall(rex.json.decode, json or "")
    local at = ok and type(d) == "table" and P.epoch(d.timestamp)
    if at and d.type == "pr-link" and d.prNumber == ref.number and type(d.prRepository) == "string"
      and type(d.sessionId) == "string" and (not ref.repo or d.prRepository:lower() == ref.repo:lower()) then
      local k = d.prRepository:lower()
      local pr = by[k]
      if not pr then
        pr = { repo = d.prRepository, number = ref.number, sessions = {}, last = at, ids = {},
          url = "https://github.com/" .. d.prRepository .. "/pull/" .. ("%d"):format(ref.number) }
        by[k] = pr
        prs[#prs + 1] = pr
      end
      local s = pr.ids[d.sessionId]
      if not s then
        s = { id = d.sessionId, file = file, first = at, last = at }
        pr.ids[d.sessionId] = s
        pr.sessions[#pr.sessions + 1] = s
      end
      s.first, s.last, pr.last = math.min(s.first, at), math.max(s.last, at), math.max(pr.last, at)
    end
  end
  for _, pr in ipairs(prs) do
    pr.ids = nil
    table.sort(pr.sessions, function(a, b) if a.first ~= b.first then return a.first < b.first end return a.id < b.id end)
  end
  table.sort(prs, function(a, b) if a.last ~= b.last then return a.last > b.last end return a.repo < b.repo end)
  return prs
end

function P.find(ref, timeout)
  local root = A.paths.claude_projects
  local pattern = ('^\\{"type":"pr-link".*"prNumber":%d[,}]'):format(ref.number)
  local rg = A.exec({ "sh", "-c", "command -v rg" })
  local argv
  if rg and rg.ok then
    argv = { "rg", "--no-config", "-uu", "--no-heading", "--color=never", "-N", "-H", "--max-depth", "2",
      "-g", "*.jsonl", "-e", pattern, root }
  else -- much slower
    argv = { "find", root, "-mindepth", "2", "-maxdepth", "2", "-name", "*.jsonl", "-exec", "grep", "-HE", pattern, "{}", "+" }
  end
  local r, err = A.exec(argv, { timeout = timeout or 120 })
  if not r or r.timed_out then
    error("Searching the Claude sessions did not finish" .. (rg and rg.ok and "." or "; installing ripgrep (rg) makes it much faster.")
      .. (err and " " .. tostring(err) or ""), 0)
  end
  if r.stdout == "" and not r.ok and r.code ~= 1 then error("Could not search " .. root .. " " .. trim(r.stderr or ""), 0) end
  local prs = P.group(r.stdout, ref)
  -- An unreadable file may hold the real maker: then nothing is chosen automatically.
  if r.code == 2 or (r.stderr or ""):match("%S") then for _, pr in ipairs(prs) do pr.incomplete = true end end
  return prs
end

function P.created_at(pr)
  local r, err = A.exec({ os.getenv("REX_AGENTS_GH") or "gh", "pr", "view", ("%d"):format(pr.number), "-R", pr.repo, "--json", "createdAt" }, { timeout = 8 })
  if not r or not r.ok then
    local why = trim(tostring(r and r.stderr or err or "")):match("^[^\n]*")
    return nil, "gh could not tell when the PR was created" .. (why ~= "" and " (" .. why .. ")" or "")
  end
  local ok, d = pcall(rex.json.decode, r.stdout)
  local at = ok and type(d) == "table" and P.epoch(d.createdAt)
  if not at then return nil, "gh could not tell when the PR was created" end
  return at
end

-- The one session whose first record is close to the creation time; otherwise nil and why not.
function P.creator(pr, created, why)
  if pr.incomplete then return nil, "some Claude session files could not be read" end
  if not created then return nil, why end
  local close = {}
  for _, s in ipairs(pr.sessions) do
    if s.first >= created - P.CLOSE_BEFORE and s.first <= created + P.CLOSE_AFTER then close[#close + 1] = s end
  end
  if #close == 1 then return close[1] end
  return nil, #close == 0 and "no session mentions the PR from when it was created" or "several sessions mention the PR from when it was created"
end

-- Folder and name of a session, from its file. Claude resumes a session only from its first folder.
function P.describe(s)
  if s.name then return s end
  local r = A.exec({ "head", "-n", "60", s.file })
  for line in (r and r.stdout or ""):gmatch("[^\n]+") do
    local ok, d = pcall(rex.json.decode, line)
    if ok and type(d) == "table" and type(d.cwd) == "string" then s.cwd = d.cwd; break end
  end
  r = A.exec({ "grep", "-E", '^\\{"type":"(custom-title|ai-title)"', s.file })
  local custom, ai
  for line in (r and r.stdout or ""):gmatch("[^\n]+") do
    local ok, d = pcall(rex.json.decode, line)
    if ok and type(d) == "table" then custom, ai = d.customTitle or custom, d.aiTitle or ai end
  end
  r = A.exec({ "stat", "-f", "%m", s.file })
  s.used = tonumber(r and r.stdout and r.stdout:match("%d+")) or s.last
  s.name = custom or ai or s.id:sub(1, 8)
  local home = os.getenv("HOME") or ""
  s.folder = s.cwd or "unknown folder"
  if home ~= "" and (s.folder .. "/"):sub(1, #home + 1) == home .. "/" then s.folder = "~" .. s.folder:sub(#home + 1) end
  return s
end

function P.when(t) return os.date("%Y-%m-%d %H:%M", math.floor(t)) end

-- What runs where, read once for a whole list of sessions.
function P.world()
  local ps = A.exec({ "/bin/ps", "-axo", "pid=,ppid=,comm=" })
  if not ps or not ps.ok then error("could not list processes", 0) end
  local parent, claude = {}, {}
  for line in ps.stdout:gmatch("[^\n]+") do
    local pid, ppid, comm = line:match("^%s*(%d+)%s+(%d+)%s+(.-)%s*$")
    if pid then
      parent[tonumber(pid)] = tonumber(ppid)
      local name = comm:match("[^/]+$")
      if name == "claude" or name == "node" then claude[#claude + 1] = tonumber(pid) end
    end
  end
  -- A Claude that is just starting has no session record yet; its arguments name the conversation.
  local resumes = {}
  if #claude > 0 then
    local r = A.exec({ "/bin/ps", "-ww", "-o", "pid=,args=", "-p", table.concat(claude, ",") })
    for line in (r and r.stdout or ""):gmatch("[^\n]+") do
      local pid, args = line:match("^%s*(%d+)%s+(.*)$")
      if pid and args:find("claude", 1, true) then
        resumes[tonumber(pid)] = (args .. " "):match("%s%-%-resume[ =](%S+)") or (args .. " "):match("%s%-r (%S+)")
      end
    end
  end
  local by_pid, by_block, running = {}, {}, {}
  for _, x in ipairs(A.sessions()) do
    local v = A.view(x.session_id) or { windows = {} }
    for _, w in ipairs(v.windows) do
      for _, leaf in ipairs(A.leaves(w.layout)) do
        local at = { session_id = v.session_id, window_id = w.window_id, block_id = leaf.block_id, session = v.label, window = w.label }
        by_block[leaf.block_id] = at
        if leaf.pid then by_pid[tonumber(leaf.pid)] = at end
      end
    end
  end
  for _, pid in ipairs(claude) do
    local d = A.claude_session(pid)
    local id = d and d.sessionId or resumes[pid]
    if id then
      local p, depth, at = pid, 0, nil
      -- Claude may run in a child of the pane's program (see core's claude_child), or be suspended.
      while p and p > 1 and depth < 3 and not at do at, p, depth = by_pid[p], parent[p], depth + 1 end
      running[id] = at or running[id] or "elsewhere"
    end
  end
  return { running = running, by_block = by_block }
end

-- Sets s.state, s.at and s.note:
--   open       it runs in the pane s.at
--   elsewhere  it runs, but in no tab of this Rex server
--   pane       it does not run; its old pane s.at is an empty shell
--   closed     it does not run and its old pane cannot be used (s.note says why)
function P.place(s, world)
  local at = world.running[s.id]
  if at == "elsewhere" then s.state, s.note = "elsewhere", "running outside this Rex server"
  elseif at then s.state, s.at, s.note = "open", at, "open in " .. tostring(at.session) .. " › " .. tostring(at.window)
  else
    local _, bid = A.saved_claude(s.id)
    local old = bid and world.by_block[bid]
    local pane = old and A.pane_state(old.session_id, bid)
    if pane == "idle" then
      s.state, s.at, s.note = "pane", old, "not running; its pane in " .. tostring(old.session) .. " › " .. tostring(old.window) .. " is empty"
    else
      s.state, s.at = "closed", nil
      s.note = not bid and "not running" or not old and "not running; its pane was closed" or "not running; its pane is used by something else"
    end
  end
  return s
end

-- What can be done with a session that is not running.
function P.choices(s)
  local out = {}
  if s.state == "pane" then
    out[1] = { id = "pane", icon = "terminal", title = "Resume in its old pane",
      subtitle = tostring(s.at.session) .. " › " .. tostring(s.at.window) .. " · types there and presses Enter; clear unfinished text first" }
  end
  out[#out + 1] = { id = "tab", icon = "plus", title = "Resume in a new tab", subtitle = s.folder }
  out[#out + 1] = { id = "keep", icon = "folder", title = "Leave it closed" }
  return out
end

-- Make the pane active in its session. The app still has to show that session (session.select).
function P.focus(at)
  local r, err = A.session_call("session.focus_block", { session_id = at.session_id, block_id = at.block_id }, { at.session_id })
  if not r then error("session.focus_block: " .. tostring(err), 0) end
end

-- Where to look when the session is not found or not in the list (pr_not_found_hint), or nil.
function P.hint()
  local hint = A.config.pr_not_found_hint
  return type(hint) == "string" and hint:match("%S") and hint or nil
end

function P.not_found(ref)
  local hint = P.hint()
  return ("No Claude session on this Mac mentions PR %s#%d."):format(ref.repo or "", ref.number) .. (hint and " " .. hint or "")
end

function P.resume_command(s) return A.join({ "claude", "--resume", s.id }) end

function P.can_resume(s)
  if not s.cwd then return nil, "Its folder is not recorded." end
  local r = A.exec({ "test", "-d", s.cwd })
  if not r or not r.ok then return nil, "Its folder no longer exists: " .. s.folder end
  return true
end

return P
