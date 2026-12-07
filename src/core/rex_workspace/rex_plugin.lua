-- Tx for Rex: "Tx: Threads…" lists every T3 thread in Rex's palette, grouped:
-- pinned threads first, then threads waiting on an approval or an answer, then working ones, then
-- finished ones nobody settled, then settled ones. Choosing a thread focuses
-- the tab that shows it, or opens a new tab running Tx on it.
--
-- `tx rex install` writes this file and loads it from Rex's init.lua:
--
--   dofile("/path/to/plugins/tx/init.lua").setup({ tx = "/path/to/tx" })
--
-- The list comes from `tx threads --json`, which reads T3's snapshot of every
-- project. A Tx tab tells Rex its thread with an OSC 7577 resume record whose
-- command holds FX_T3_THREAD=<id>, which is how a thread's tab is found.

local M = {}

local TERMINAL = "com.superlogical.terminal"
local SHELL = "com.superlogical.terminal.shell"

-- In display order, keyed as `tx threads --json` names them. `rex.ui.pick`
-- has no section headers, so each group gets a header row (id `group:<n>`)
-- followed by its threads, indented. Icons must be among the names Rex's
-- custom UI docs list.
M.groups = {
  { key = "pinned", title = "Pinned", icon = "star" },
  { key = "needs_input", title = "Needs input", icon = "person" },
  { key = "working", title = "Working", icon = "clock" },
  { key = "done", title = "Done", icon = "document" },
  { key = "settled", title = "Settled", icon = "tag" },
}

local function text(value)
  return type(value) == "string" and value or ""
end

local function group_index(key)
  for index, group in ipairs(M.groups) do
    if group.key == key then return index end
  end
  return #M.groups
end

-- The group a header row's id names, or nil for a thread's id.
function M.header_group(id)
  if type(id) ~= "string" then return nil end
  -- Rex's Lua rejects tonumber(nil), so a thread's id returns here.
  local digits = id:match("^group:(%d+)$")
  if digits == nil then return nil end
  return tonumber(digits)
end

-- The picker rows for `threads` (`tx threads --json`, already ordered by
-- group and newest first): each non-empty group's header, then its threads.
-- With `only_group`, just that group's threads and no headers.
function M.rows(threads, only_group)
  local counts = {}
  for _, thread in ipairs(threads) do
    local index = group_index(thread.group)
    counts[index] = (counts[index] or 0) + 1
  end
  local rows = {}
  for index, group in ipairs(M.groups) do
    if (only_group == nil or only_group == index) and (counts[index] or 0) > 0 then
      if only_group == nil then
        local count = counts[index]
        rows[#rows + 1] = {
          id = "group:" .. index,
          title = group.title,
          icon = group.icon,
          detail = count == 1 and "1 thread" or (count .. " threads"),
        }
      end
      for _, thread in ipairs(threads) do
        if group_index(thread.group) == index and text(thread.threadId) ~= "" then
          local title = text(thread.title) ~= "" and thread.title or "Untitled thread"
          -- Indented under its group's header.
          rows[#rows + 1] = { id = thread.threadId, title = (only_group == nil and "    " or "") .. title }
        end
      end
    end
  end
  return rows
end

function M.setup(opts)
  opts = opts or {}
  local tx = opts.tx or "tx"

  -- Every thread, or an error that says what went wrong and what to do.
  local function list_threads()
    -- Tx finds T3's token and data under HOME.
    local result, err = rex.exec({ tx, "threads", "--json" }, { env = { HOME = os.getenv("HOME") }, timeout = 20 })
    if result == nil then
      error("tx: couldn't run " .. tx .. " (" .. tostring(err) .. "). Run `tx rex install` again so the palette knows where Tx is.", 0)
    end
    if not result.ok then
      local why = text(result.stderr):gsub("^%s+", ""):gsub("%s+$", "")
      if why == "" then why = "tx: couldn't list T3 threads, and gave no reason. Check that T3 Code is running." end
      error(why, 0)
    end
    local ok, threads = pcall(rex.json.decode, result.stdout or "")
    if not ok or type(threads) ~= "table" then
      error("tx: `tx threads --json` printed something that isn't a thread list. Run `tx rex install` again to match this Tx.", 0)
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

  local function open_thread(ctx, thread)
    -- Rex's shell flavor takes the command as an argv list.
    -- FX_T3_SHOW_TAB makes that Tx ask the app to show its tab once it runs;
    -- the app may not know the tab yet when this action ends.
    local command = { "/usr/bin/env", "FX_T3_THREAD=" .. thread.threadId, "FX_T3_SHOW_TAB=1" }
    if opts.t3_url ~= nil then command[#command + 1] = "FX_T3_URL=" .. opts.t3_url end
    command[#command + 1] = tx
    local options = { command = command }
    if text(thread.projectRoot) ~= "" then options.cwd = thread.projectRoot end
    local title = text(thread.title) ~= "" and thread.title or "Thread"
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
    description = "Switch to a T3 thread, grouped by needs input, working, done, and settled.",
    keywords = "t3 thread threads switch tab",
    run = function(ctx)
      if ctx.session_id == nil then error("tx: run Threads from a Rex session.", 0) end
      local threads = list_threads()
      local rows = M.rows(threads)
      if #rows == 0 then error("tx: T3 has no threads yet. Send a prompt in Tx to start one.", 0) end
      local chosen, reason, detail = rex.ui.pick{ title = "Threads", placeholder = "Search threads", items = rows }
      -- A group's header opens a list of just that group.
      local group = M.header_group(chosen)
      if group ~= nil then
        chosen, reason, detail = rex.ui.pick{ title = "Threads · " .. M.groups[group].title, placeholder = "Search threads", items = M.rows(threads, group) }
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
      for _, thread in ipairs(threads) do
        if thread.threadId == chosen then
          open_thread(ctx, thread)
          return { opened = chosen }
        end
      end
      return nil
    end,
  }
end

return M
