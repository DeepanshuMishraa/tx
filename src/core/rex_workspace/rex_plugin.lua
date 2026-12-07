-- Tx for Rex: "Tx: Threads…" lists the project's T3 threads in Rex's palette,
-- grouped: threads waiting on an approval or an answer first, then working
-- ones, then finished ones nobody settled, then settled ones. Choosing a thread focuses the
-- tab that shows it, or opens a new tab running Tx on it.
--
-- `tx rex install` writes this file and loads it from Rex's init.lua:
--
--   dofile("/path/to/plugins/tx/init.lua").setup({ tx = "/path/to/tx" })
--
-- A Tx tab tells Rex its thread with an OSC 7577 resume record whose command
-- holds FX_T3_THREAD=<id>, which is how a thread's tab is found.

local M = {}

local TERMINAL = "com.superlogical.terminal"
local SHELL = "com.superlogical.terminal.shell"

local DEFAULT_PATH = table.concat({
  (os.getenv("HOME") or "") .. "/.local/bin",
  "/opt/homebrew/bin",
  "/usr/local/bin",
  "/usr/bin",
  "/bin",
}, ":")

-- In display order. `rex.ui.pick` has no section headers, so each group
-- gets a header row (id `group:<n>`) followed by its threads, indented.
-- Icons must be among the names Rex's custom UI docs list.
M.groups = {
  { title = "Needs input", icon = "person" },
  { title = "Working", icon = "clock" },
  { title = "Done", icon = "star" },
  { title = "Settled", icon = "tag" },
}

-- The group a header row's id names, or nil for a thread's id.
function M.header_group(id)
  if type(id) ~= "string" then return nil end
  return tonumber(id:match("^group:(%d+)$"))
end

local BUSY = { queued = true, preparing = true, starting = true, running = true, waiting = true }

local function text(value)
  return type(value) == "string" and value or ""
end

-- 1 needs input, 2 working, 3 done, 4 settled. Only a pending approval or
-- question needs the person; `pendingRequestCount` comes from
-- `t3 thread show`, since `t3 thread list` doesn't report it. Matches
-- `thread_group.zig`.
function M.group_of(thread)
  if type(thread.pendingRequestCount) == "number" and thread.pendingRequestCount > 0 then return 1 end
  if thread.settled == true then return 4 end
  if BUSY[text(thread.status)] or thread.blockedOnThreadWait == true then return 2 end
  return 3
end

-- Seconds since the epoch for T3's UTC timestamps, such as
-- 2026-12-07T06:37:56.021Z; nil when it doesn't parse.
local function utc_seconds(stamp)
  local y, mo, d, h, mi, s = text(stamp):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if y == nil then return nil end
  local local_time = os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s, isdst = false })
  local now = os.time()
  local offset = os.time(os.date("!*t", now)) - now
  return local_time - offset
end

local function ago(stamp)
  local then_s = utc_seconds(stamp)
  if then_s == nil then return nil end
  local delta = math.max(0, os.time() - then_s)
  if delta < 60 then return "just now" end
  if delta < 3600 then return math.floor(delta / 60) .. "m ago" end
  if delta < 86400 then return math.floor(delta / 3600) .. "h ago" end
  return math.floor(delta / 86400) .. "d ago"
end

-- The picker rows for `threads` (T3's `thread list --json`), subagent
-- threads left out: each non-empty group's header, then its threads, newest
-- first. With `only_group`, just that group's threads and no headers.
function M.rows(threads, only_group)
  local kept = {}
  for index, thread in ipairs(threads) do
    if type(thread) == "table" and text(thread.threadId) ~= "" and text(thread.parentThreadId) == "" then
      kept[#kept + 1] = { thread = thread, group = M.group_of(thread), order = index }
    end
  end
  -- T3 lists newest first, so the list order breaks ties.
  table.sort(kept, function(a, b)
    if a.group ~= b.group then return a.group < b.group end
    return a.order < b.order
  end)
  local counts = {}
  for _, entry in ipairs(kept) do counts[entry.group] = (counts[entry.group] or 0) + 1 end
  local rows = {}
  local last_group = nil
  for _, entry in ipairs(kept) do
    if only_group == nil or entry.group == only_group then
      local thread, group = entry.thread, M.groups[entry.group]
      if only_group == nil and entry.group ~= last_group then
        last_group = entry.group
        local count = counts[entry.group]
        rows[#rows + 1] = {
          id = "group:" .. entry.group,
          title = group.title,
          icon = group.icon,
          detail = count == 1 and "1 thread" or (count .. " threads"),
        }
      end
      local parts = {}
      if text(thread.model) ~= "" then parts[#parts + 1] = thread.model end
      local when = ago(thread.updatedAt)
      if when ~= nil then parts[#parts + 1] = when end
      local title = text(thread.title)
      rows[#rows + 1] = {
        id = thread.threadId,
        -- Indented under its group's header.
        title = (only_group == nil and "    " or "") .. (title ~= "" and title or "Untitled thread"),
        subtitle = table.concat(parts, " · "),
        detail = group.title,
      }
    end
  end
  return rows
end

function M.setup(opts)
  opts = opts or {}
  local tx = opts.tx or "tx"
  local t3 = opts.t3 or "t3"
  local env = { PATH = opts.path or DEFAULT_PATH }

  -- The folder Tx runs in, from the resume record a Tx pane reports, or nil.
  local function tx_dir(block_id)
    local ok, reply = pcall(rex.block.call, TERMINAL, "program_resume_records", { block_id = block_id })
    if not ok or type(reply) ~= "table" or type(reply.records) ~= "table" then return nil end
    for _, record in ipairs(reply.records) do
      if type(record.owner) == "table" and record.owner.name == "tx" and text(record.cwd) ~= "" then return record.cwd end
    end
    return nil
  end

  -- What the pane's program last reported as its folder, or nil.
  local function pane_dir(block_id)
    local ok, info = pcall(rex.block.call, TERMINAL, "process", { block_id = block_id })
    if ok and type(info) == "table" and type(info.foreground) == "table" and text(info.foreground.cwd) ~= "" then
      return info.foreground.cwd
    end
    return nil
  end

  local function saved_project()
    if opts.last_project == nil then return nil end
    local file = io.open(opts.last_project, "r")
    if file == nil then return nil end
    local dir = (file:read("*a") or ""):gsub("%s+$", "")
    file:close()
    return dir ~= "" and dir or nil
  end

  -- The project to list: the focused Tx pane's, else another Tx pane's in
  -- this session, else the project Tx last ran in, else the focused pane's
  -- folder. A plain shell is often in a folder that isn't the project.
  local function project_dir(ctx)
    if ctx.block_id ~= nil then
      local dir = tx_dir(ctx.block_id)
      if dir ~= nil then return dir end
    end
    local listed = rex.session.list_blocks{ session_id = ctx.session_id }
    if type(listed) == "table" and type(listed.blocks) == "table" then
      for _, block in ipairs(listed.blocks) do
        local dir = block.block_id ~= nil and tx_dir(block.block_id) or nil
        if dir ~= nil then return dir end
      end
    end
    return saved_project() or (ctx.block_id ~= nil and pane_dir(ctx.block_id) or nil)
  end

  -- Runs t3 and decodes its JSON; raises an error that says what went wrong
  -- and what to do, using t3's own explanation when it gives one.
  local function t3_json(argv, doing)
    local result, err = rex.exec(argv, { env = env, timeout = 15 })
    if result == nil then
      error("tx: couldn't run `" .. t3 .. "` to " .. doing .. " (" .. tostring(err) .. "). Install T3 Code and make sure its `t3` command is on PATH.", 0)
    end
    if not result.ok then
      local why = text(result.stderr):gsub("^%s+", ""):gsub("%s+$", "")
      if why == "" then why = text(result.stdout):gsub("^%s+", ""):gsub("%s+$", "") end
      if why == "" then why = "t3 exited with status " .. tostring(result.code or result.status or "?") .. " and gave no reason. Check that T3 Code is running." end
      error("tx: couldn't " .. doing .. ". " .. why, 0)
    end
    local ok, value = pcall(rex.json.decode, result.stdout or "")
    if not ok or type(value) ~= "table" then
      error("tx: couldn't " .. doing .. ": t3 printed something that isn't JSON. Update T3 Code and Tx so they match.", 0)
    end
    return value
  end

  local function list_threads(dir)
    local argv = { t3, "thread", "list", "--json" }
    if dir ~= nil and dir ~= "" then
      argv[#argv + 1] = "--project"
      argv[#argv + 1] = dir
    end
    local threads = t3_json(argv, "list T3 threads")
    -- Only unsettled threads can wait on the person; ask T3 which do.
    for _, thread in ipairs(threads) do
      if type(thread) == "table" and thread.settled ~= true and text(thread.threadId) ~= "" and text(thread.parentThreadId) == "" then
        local ok, shown = pcall(t3_json, { t3, "thread", "show", thread.threadId, "--json", "--messages", "1" }, "read a thread")
        if ok and type(shown.thread) == "table" then thread.pendingRequestCount = shown.thread.pendingRequestCount end
      end
    end
    return threads
  end

  -- The block whose Tx reported this thread and its window, or nil.
  local function thread_block(session_id, thread_id)
    local listed = rex.session.list_blocks{ session_id = session_id }
    if type(listed) ~= "table" or type(listed.blocks) ~= "table" then return nil end
    local needle = "FX_T3_THREAD=" .. thread_id
    for _, block in ipairs(listed.blocks) do
      if block.block_id ~= nil then
        local reply = rex.block.call(TERMINAL, "program_resume_records", { block_id = block.block_id })
        if type(reply) == "table" and type(reply.records) == "table" then
          for _, record in ipairs(reply.records) do
            for _, arg in ipairs(type(record.command) == "table" and record.command or {}) do
              if arg == needle then return block.block_id, block.window_id end
            end
          end
        end
      end
    end
    return nil
  end

  -- Shows `window_id` in the app. Moving the server's focus alone leaves
  -- the app on the tab it was showing.
  local function show_window(ctx, window_id)
    if window_id == nil then return end
    local ok, err = pcall(rex.client.queue, "session.select", { session_id = ctx.session_id, window_id = window_id })
    if not ok then rex.log("warn", "tx: couldn't switch to the thread's tab: " .. tostring(err)) end
  end

  local function open_thread(ctx, thread_id, title, dir)
    -- Rex's shell flavor takes the command as an argv list.
    local command = { "/usr/bin/env", "FX_T3_THREAD=" .. thread_id }
    if opts.t3_url ~= nil then command[#command + 1] = "FX_T3_URL=" .. opts.t3_url end
    command[#command + 1] = tx
    local options = { command = command }
    if dir ~= nil and dir ~= "" then options.cwd = dir end
    local created, err = rex.session.new_window{
      session_id = ctx.session_id,
      window_label = title,
      focus = true,
      layout = { block = { flavor = SHELL, label = title, options = options } },
    }
    if err ~= nil then error("tx: couldn't open a tab for the thread: " .. tostring(err), 0) end
    show_window(ctx, type(created) == "table" and created.window_id or nil)
  end

  rex.action{
    name = "tx_threads",
    title = "Tx: Threads…",
    description = "Switch to a T3 thread, grouped by needs input, working, and settled.",
    keywords = "t3 thread threads switch tab",
    args = { dir = "string?" },
    run = function(ctx, args)
      if ctx.session_id == nil then error("tx: run Threads from a Rex session.", 0) end
      local dir = (args and text(args.dir) ~= "" and args.dir) or project_dir(ctx)
      local threads = list_threads(dir)
      local rows = M.rows(threads)
      if #rows == 0 then error("tx: this project has no T3 threads yet. Send a prompt in Tx to start one.", 0) end
      -- Names the project, so a list from the wrong folder is easy to spot.
      local project = dir ~= nil and dir:match("([^/]+)/*$") or nil
      local title = project ~= nil and ("Threads · " .. project) or "Threads"
      local chosen, reason, detail = rex.ui.pick{ title = title, placeholder = "Search threads", items = rows }
      -- A group's header opens a list of just that group.
      local group = M.header_group(chosen)
      if group ~= nil then
        rows = M.rows(threads, group)
        chosen, reason, detail = rex.ui.pick{ title = title .. " · " .. M.groups[group].title, placeholder = "Search threads", items = rows }
      end
      if chosen == nil then
        if reason == "failed" and detail ~= nil then rex.log("warn", "tx: picker failed: " .. tostring(detail)) end
        return nil
      end
      local block_id, window_id = thread_block(ctx.session_id, chosen)
      if block_id ~= nil then
        rex.session.focus_block{ block_id = block_id }
        show_window(ctx, window_id)
        return { focused = block_id }
      end
      local tab_title = "Thread"
      for _, thread in ipairs(threads) do
        if thread.threadId == chosen and text(thread.title) ~= "" then tab_title = thread.title end
      end
      open_thread(ctx, chosen, tab_title, dir)
      return { opened = chosen }
    end,
  }
end

return M
