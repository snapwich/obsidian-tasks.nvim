-- tests/integration_real/test_real_heading_path.lua
-- End-to-end coverage for `# nvim: group by heading path [from level N]`.
--
-- A child Neovim renders a dashboard over a real temp vault (REAL index, one
-- ripgrep walk at spawn) and is driven with type_keys + sleep (CLAUDE.md:
-- never nvim_buf_set_lines for edits).  Covers:
--   * render: group headers show the heading chain; a parent group comes
--     directly before its child groups, with and without
--     `# nvim: sort groups by priority`;
--   * group-top insert (ADR 0005): the task goes to the daily note under the
--     whole heading chain — created when missing, completed when partly there,
--     reused when there — and shows in the group where it was typed;
--   * anchored insert: the task goes after its anchor and keeps the group;
--   * a bad `from level` shows as a query error.
--
-- Helpers are copied from test_real_group_top_write.lua (tests stay
-- self-contained).

local T = MiniTest.new_set()

--- Equality with the context message in the failure report.
local function eq(actual, expected, msg)
  local ok, err = pcall(MiniTest.expect.equality, actual, expected)
  if not ok then
    error((msg and (tostring(msg) .. "\n") or "") .. tostring(err), 2)
  end
end

local cwd = vim.fn.getcwd()
local deps_dir = cwd .. "/.deps"

local DAILY_REL = "daily/2026-10-11.md"

--- Spawn a child Neovim over a temp vault and render `dashboard.md`.
---
--- @param opts table
---   files     { [rel] = lines }  notes to create in the vault
---   query     string[]           body of the ```tasks fence
---   daily     string[]|nil       an existing daily note (nil = missing)
---   resolver  boolean|nil        false → opts.daily_note = false
---   setup     table|nil          extra obsidian-tasks setup opts
---   no_trailing boolean|nil      true → the closing fence is the last line
---   daily_rel  string|nil        the resolver's path (default DAILY_REL)
---   dash_extra string[]|nil      lines appended to the dashboard note
local function spawn(opts)
  local child = MiniTest.new_child_neovim()
  child.start({ "--clean", "-n", "--headless" })
  child.lua(
    [[
    local cwd, deps_dir = ...
    vim.opt.rtp:prepend(deps_dir .. "/mini.nvim")
    vim.opt.rtp:prepend(cwd)
    local orig = vim.treesitter.start
    vim.treesitter.start = function(...) pcall(orig, ...) end
  ]],
    { cwd, deps_dir }
  )

  child.lua(
    [[(function(o)
    local files, query, daily, use_resolver, daily_rel, extra = o.files, o.query, o.daily, o.resolver, o.daily_rel, o.extra
    local vault = vim.fs.normalize(vim.fn.resolve(vim.fn.tempname()) .. "-vault")
    vim.fn.mkdir(vault .. "/.obsidian", "p")
    local function put(rel, lines)
      local p = vault .. "/" .. rel
      vim.fn.mkdir(vim.fs.dirname(p), "p")
      vim.fn.writefile(lines, p)
    end
    for rel, lines in pairs(files) do put(rel, lines) end
    if daily then put(daily_rel, daily) end
    _G._vault = vault
    _G._daily = vault .. "/" .. daily_rel

    local setup_opts = { global_filter = "#task" }
    if use_resolver == false then
      setup_opts.daily_note = false
    else
      setup_opts.daily_note = function() return _G._daily end
    end
    extra = extra or {}
    for k, v in pairs(extra) do
      if k ~= "__no_trailing" then setup_opts[k] = v end
    end
    require("obsidian-tasks").setup(setup_opts)

    _G._msgs = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level, o)
      _G._msgs[#_G._msgs + 1] = { msg = msg, level = level }
      return orig_notify(msg, level, o)
    end

    -- One real ripgrep walk, then a no-op refresh_all so the render's lazy
    -- walk cannot rerender at a random moment during the gesture.
    local index = require("obsidian-tasks.index")
    local ws = require("obsidian-tasks.util.obsidian").workspace_for_path(vault .. "/dashboard.md")
    local done = false
    index.refresh_all(ws, function() done = true end)
    vim.wait(5000, function() return done end)
    index.refresh_all = function(_, on_done) if on_done then on_done() end end

    local dash = vault .. "/dashboard.md"
    local fence = { "# Dashboard", "", "```tasks" }
    for _, q in ipairs(query) do fence[#fence + 1] = q end
    fence[#fence + 1] = "```"
    if not extra.__no_trailing then
      fence[#fence + 1] = ""
      fence[#fence + 1] = "Trailing prose."
    end
    for _, l in ipairs(o.dash_extra or {}) do fence[#fence + 1] = l end
    extra.__no_trailing = nil
    vim.fn.writefile(fence, dash)

    local render = require("obsidian-tasks.render.init")
    render.configure({ default_folded = false })
    vim.cmd("noswapfile edit " .. vim.fn.fnameescape(dash))
    local b = vim.api.nvim_get_current_buf()
    vim.b[b].obsidian_tasks_dashboard = true
    vim.bo[b].autoindent = false
    render.render_buffer(b, ws)
    vim.cmd("normal! zR")
    _G._b = b

    -- The group header label shown above 0-indexed *row* (nearest header at or
    -- above it), or nil when no header is above it.
    _G._header_above = function(row)
      local ns = require("obsidian-tasks.util.extmark").NS
      local best_row, best = -1, nil
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(b, ns, 0, -1, { details = true })) do
        if m[2] <= row and m[2] >= best_row then
          for _, chunks in ipairs(m[4].virt_lines or {}) do
            for _, c in ipairs(chunks) do
              if c[2] == "ObsidianTasksGroupHeader" then
                best_row, best = m[2], c[1]
              end
            end
          end
        end
      end
      return best
    end
  end)(...)]],
    {
      {
        files = opts.files or {},
        query = opts.query,
        daily = opts.daily,
        resolver = opts.resolver,
        daily_rel = opts.daily_rel or DAILY_REL,
        dash_extra = opts.dash_extra,
        extra = vim.tbl_extend("force", opts.setup or {}, { __no_trailing = opts.no_trailing or nil }),
      },
    }
  )
  return child
end

-- ── helpers ───────────────────────────────────────────────────────────────────

local function find_row(child, needle)
  return child.lua_get(
    [[(function(needle)
      for i, l in ipairs(vim.api.nvim_buf_get_lines(_G._b, 0, -1, false)) do
        if l:find(needle, 1, true) then return i - 1 end
      end
      return -1
    end)(...)]],
    { needle }
  )
end

--- 0-indexed row that shows *needle* under the group header "## <group>"
--- (a task can show in several groups: the global filter "#task" is a tag too).
local function find_row_in_group(child, needle, group)
  return child.lua_get(
    [[(function(needle, header)
      for i, l in ipairs(vim.api.nvim_buf_get_lines(_G._b, 0, -1, false)) do
        if l:find(needle, 1, true) and _G._header_above(i - 1) == header then return i - 1 end
      end
      return -1
    end)(...)]],
    { needle, "## " .. group }
  )
end

local function dash_lines(child)
  return child.lua_get("vim.api.nvim_buf_get_lines(_G._b, 0, -1, false)")
end

--- Lines of the vault file *rel*, or nil when it does not exist.
local function file_lines(child, rel)
  return child.lua_get(
    [[(function(rel)
      local p = _G._vault .. "/" .. rel
      if vim.fn.filereadable(p) == 0 then return vim.NIL end
      return vim.fn.readfile(p)
    end)(...)]],
    { rel }
  )
end

local function daily_lines(child)
  return file_lines(child, DAILY_REL)
end

local function msgs(child, level)
  local out = {}
  for _, m in ipairs(child.lua_get("_G._msgs")) do
    if level == nil or m.level == level then
      out[#out + 1] = m.msg
    end
  end
  return out
end

local function has_msg(child, needle, level)
  for _, m in ipairs(msgs(child, level)) do
    if m:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local INFO = vim.log.levels.INFO

--- Put the cursor on the row that shows *needle* (under the header "## <group>"
--- when *group* is given) and let CursorMoved fire.
local function on_task(child, needle, group)
  local row = group and find_row_in_group(child, needle, group) or find_row(child, needle)
  eq(row >= 0, true, needle .. " must be rendered: " .. vim.inspect(dash_lines(child)))
  child.api.nvim_win_set_cursor(0, { row + 1, 0 })
  vim.loop.sleep(50)
  child.type_keys("<Ignore>")
  vim.loop.sleep(50)
  return row
end

--- Put the cursor on the group top of "## <group>": the row that carries that
--- group header (a group header is a virtual line attached to the first task of
--- its group).  Use this when the task order inside the group is not fixed (the
--- sort breaks ties by index order, which is not stable across notes), so the
--- gesture always takes the group-top path and never an anchored insert.
local function on_group_top(child, group)
  local header = "## " .. group
  local row = child.lua_get(
    [[(function(header)
      local ns = require("obsidian-tasks.util.extmark").NS
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(_G._b, ns, 0, -1, { details = true })) do
        for _, chunks in ipairs(m[4].virt_lines or {}) do
          for _, c in ipairs(chunks) do
            if c[2] == "ObsidianTasksGroupHeader" and c[1] == header then return m[2] end
          end
        end
      end
      return -1
    end)(...)]],
    { header }
  )
  eq(row >= 0, true, header .. " must be rendered: " .. vim.inspect(dash_lines(child)))
  eq(
    child.lua_get("require('obsidian-tasks.render.managed').task_meta_for_row(_G._b, ...) ~= nil", { row }),
    true,
    "the group top of " .. header .. " must be a task row"
  )
  child.api.nvim_win_set_cursor(0, { row + 1, 0 })
  vim.loop.sleep(50)
  child.type_keys("<Ignore>")
  vim.loop.sleep(50)
  return row
end

local function settle()
  vim.loop.sleep(500)
end

--- The core invariant (plan "Core invariant"): after the rerender, the task
--- that shows *task_text* is a managed dashboard row under the group header
--- "## <group_path>" (nil = no header above it: ungrouped).  A task can show in
--- more than one group (tags), so one such row is enough.
local function assert_in_group(child, task_text, group_path)
  local row
  if group_path == nil then
    row = find_row(child, task_text)
  else
    row = find_row_in_group(child, task_text, group_path)
  end
  eq(
    row >= 0,
    true,
    ("%s must show under '## %s': %s"):format(task_text, tostring(group_path), vim.inspect(dash_lines(child)))
  )
  local managed =
    child.lua_get("require('obsidian-tasks.render.managed').task_meta_for_row(_G._b, ...) ~= nil", { row })
  eq(managed, true, task_text .. " must be a managed row (a rendered task), not note content")
  if group_path == nil then
    eq(child.lua_get("_G._header_above(...)", { row }), vim.NIL, task_text .. " must not be under a group header")
  end
end

local function cursor_line(child)
  return child.lua_get("vim.api.nvim_get_current_line()")
end

local function count(list, needle)
  local n = 0
  for _, l in ipairs(list or {}) do
    if l:find(needle, 1, true) then
      n = n + 1
    end
  end
  return n
end

local WORK = {
  "# Work log",
  "## AI prototyping",
  "- [ ] Plan prototype #task",
  "### meeting with chris",
  "action item:",
  "- [ ] Send notes to chris #task 🔺",
  "## Alpha",
  "- [ ] Alpha thing #task 🔼",
  "## Hiring",
  "- [ ] Review CV #task ⏫",
}

local QUERY = { "not done", "# nvim: group by heading path from level 2" }

--- The group header labels of the dashboard, top to bottom.
local function headers(child)
  return child.lua_get([[(function()
    local ns = require("obsidian-tasks.util.extmark").NS
    local found = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(_G._b, ns, 0, -1, { details = true })) do
      for _, chunks in ipairs(m[4].virt_lines or {}) do
        for _, c in ipairs(chunks) do
          if c[2] == "ObsidianTasksGroupHeader" then found[#found + 1] = { m[2], c[1] } end
        end
      end
    end
    table.sort(found, function(a, b) return a[1] < b[1] end)
    local out = {}
    for _, f in ipairs(found) do out[#out + 1] = f[2] end
    return out
  end)()]])
end

-- ── render ────────────────────────────────────────────────────────────────────

T["render: headers show the chain from level 2; a parent is directly above its child"] = function()
  local child = spawn({ files = { ["projects/work.md"] = WORK }, query = QUERY })
  eq(headers(child), {
    "## AI prototyping",
    "## AI prototyping > meeting with chris",
    "## Alpha",
    "## Hiring",
  })
  assert_in_group(child, "Plan prototype", "AI prototyping")
  assert_in_group(child, "Send notes to chris", "AI prototyping > meeting with chris")
  child.stop()
end

T["render: from level 1 keeps the note title in the chain"] = function()
  local child = spawn({
    files = { ["projects/work.md"] = WORK },
    query = { "not done", "# nvim: group by heading path" },
  })
  eq(headers(child), {
    "## Work log > AI prototyping",
    "## Work log > AI prototyping > meeting with chris",
    "## Work log > Alpha",
    "## Work log > Hiring",
  })
  child.stop()
end

T["render: sort groups by priority moves the family as one, parent first"] = function()
  -- The family's best task (🔺 in the child) puts the whole AI family first,
  -- although the parent's own task has no priority.  Then ⏫ Hiring, 🔼 Alpha.
  local child = spawn({
    files = { ["projects/work.md"] = WORK },
    query = { "not done", "# nvim: group by heading path from level 2", "# nvim: sort groups by priority" },
  })
  eq(headers(child), {
    "## AI prototyping",
    "## AI prototyping > meeting with chris",
    "## Hiring",
    "## Alpha",
  })
  child.stop()
end

T["render: with the `group by heading` fallback line, the groups are the path groups"] = function()
  local child = spawn({
    files = { ["projects/work.md"] = WORK },
    query = { "not done", "group by heading", "# nvim: group by heading path from level 2" },
  })
  eq(headers(child), {
    "## AI prototyping",
    "## AI prototyping > meeting with chris",
    "## Alpha",
    "## Hiring",
  })
  child.stop()
end

T["group top: with the fallback line, the task goes under the whole chain"] = function()
  local child = spawn({
    files = { ["projects/work.md"] = WORK },
    query = { "not done", "group by heading", "# nvim: group by heading path from level 2" },
  })
  on_group_top(child, "AI prototyping > meeting with chris")
  child.type_keys("O", "Call chris back", "<Esc>")
  settle()

  eq(daily_lines(child), { "## AI prototyping", "### meeting with chris", "- [ ] Call chris back #task" })
  assert_in_group(child, "Call chris back", "AI prototyping > meeting with chris")
  child.stop()
end

T["render: a bad from level is a query error"] = function()
  local child = spawn({
    files = { ["projects/work.md"] = WORK },
    query = { "not done", "# nvim: group by heading path from level 9" },
  })
  -- Error rows are virtual lines (render/draw.lua), in any namespace.
  local found = child.lua_get([[(function()
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(_G._b, -1, 0, -1, { details = true })) do
      for _, chunks in ipairs(m[4].virt_lines or {}) do
        for _, c in ipairs(chunks) do
          if c[1]:find("expected `from level <1-6>`", 1, true) and c[2] == "ObsidianTasksError" then return true end
        end
      end
    end
    return false
  end)()]])
  eq(found, true, vim.inspect(dash_lines(child)))
  eq(headers(child), {}, "no groups")
  child.stop()
end

-- ── group-top insert ──────────────────────────────────────────────────────────

T["group top: daily note missing → created with the whole chain at B's levels"] = function()
  local child = spawn({ files = { ["projects/work.md"] = WORK }, query = QUERY })
  on_group_top(child, "AI prototyping > meeting with chris")
  child.type_keys("O", "Call chris back", "<Esc>")
  settle()

  eq(daily_lines(child), { "## AI prototyping", "### meeting with chris", "- [ ] Call chris back #task" })
  eq(file_lines(child, "projects/work.md"), WORK, "the source note is not written")
  eq(
    has_msg(child, "added to " .. DAILY_REL .. " › ## AI prototyping › ### meeting with chris (created)", INFO),
    true,
    vim.inspect(msgs(child))
  )
  eq(cursor_line(child):find("Call chris back", 1, true) ~= nil, true, "cursor follows the new task")
  assert_in_group(child, "Call chris back", "AI prototyping > meeting with chris")
  child.stop()
end

T["group top: parent in the daily note → the child heading is added in its subtree"] = function()
  local child = spawn({
    files = { ["projects/work.md"] = WORK },
    query = QUERY,
    daily = { "# 2026-10-11", "", "## AI prototyping", "- [ ] Earlier AI #task", "", "## notes", "text" },
  })
  on_group_top(child, "AI prototyping > meeting with chris")
  child.type_keys("O", "Call chris back", "<Esc>")
  settle()

  eq(daily_lines(child), {
    "# 2026-10-11",
    "",
    "## AI prototyping",
    "- [ ] Earlier AI #task",
    "",
    "### meeting with chris",
    "- [ ] Call chris back #task",
    "",
    "## notes",
    "text",
  })
  assert_in_group(child, "Call chris back", "AI prototyping > meeting with chris")
  assert_in_group(child, "Earlier AI", "AI prototyping")
  child.stop()
end

T["group top: whole chain in the daily note → after its last item, nothing created"] = function()
  local child = spawn({
    files = { ["projects/work.md"] = WORK },
    query = QUERY,
    daily = { "## AI prototyping", "### meeting with chris", "- [ ] Old chris item #task", "", "## notes" },
  })
  on_group_top(child, "AI prototyping > meeting with chris")
  child.type_keys("O", "Call chris back", "<Esc>")
  settle()

  eq(daily_lines(child), {
    "## AI prototyping",
    "### meeting with chris",
    "- [ ] Old chris item #task",
    "- [ ] Call chris back #task",
    "",
    "## notes",
  })
  eq(has_msg(child, "(created)"), false, "nothing was created")
  assert_in_group(child, "Call chris back", "AI prototyping > meeting with chris")
  child.stop()
end

T["group top: parent group → the parent's own section, above its child heading"] = function()
  local child = spawn({
    files = { ["projects/work.md"] = WORK },
    query = QUERY,
    daily = { "## AI prototyping", "- [ ] Earlier AI #task", "### meeting with chris", "- [ ] Old chris #task" },
  })
  on_group_top(child, "AI prototyping")
  child.type_keys("O", "Prototype idea", "<Esc>")
  settle()

  eq(daily_lines(child), {
    "## AI prototyping",
    "- [ ] Earlier AI #task",
    "- [ ] Prototype idea #task",
    "### meeting with chris",
    "- [ ] Old chris #task",
  })
  assert_in_group(child, "Prototype idea", "AI prototyping")
  child.stop()
end

T["group top: the same child heading under another parent is not reused"] = function()
  local child = spawn({
    files = { ["projects/work.md"] = WORK },
    query = QUERY,
    daily = { "## Other project", "### meeting with chris", "- [ ] Unrelated #task" },
  })
  on_group_top(child, "AI prototyping > meeting with chris")
  child.type_keys("O", "Call chris back", "<Esc>")
  settle()

  eq(daily_lines(child), {
    "## Other project",
    "### meeting with chris",
    "- [ ] Unrelated #task",
    "",
    "## AI prototyping",
    "### meeting with chris",
    "- [ ] Call chris back #task",
  })
  assert_in_group(child, "Call chris back", "AI prototyping > meeting with chris")
  assert_in_group(child, "Unrelated", "Other project > meeting with chris")
  child.stop()
end

T["group top: undo removes the created headings and the task"] = function()
  local child = spawn({ files = { ["projects/work.md"] = WORK }, query = QUERY })
  on_group_top(child, "AI prototyping > meeting with chris")
  child.type_keys("O", "Undo chris", "<Esc>")
  settle()
  eq(daily_lines(child), { "## AI prototyping", "### meeting with chris", "- [ ] Undo chris #task" })

  child.type_keys("u")
  settle()
  eq(daily_lines(child), {}, "undo removes only the written lines; the created note stays")
  eq(count(dash_lines(child), "Undo chris"), 0)
  child.stop()
end

-- ── anchored insert ───────────────────────────────────────────────────────────

T["anchored: o below a task → after the anchor in its note; same group"] = function()
  local child = spawn({ files = { ["projects/work.md"] = WORK }, query = QUERY })
  on_task(child, "Send notes to chris")
  child.type_keys("o", "Follow up with chris", "<Esc>")
  settle()

  local work = file_lines(child, "projects/work.md")
  eq(work[6], "- [ ] Send notes to chris #task 🔺")
  eq(work[7], "- [ ] Follow up with chris #task")
  eq(daily_lines(child), vim.NIL, "no daily note")
  assert_in_group(child, "Follow up with chris", "AI prototyping > meeting with chris")
  child.stop()
end

return T
