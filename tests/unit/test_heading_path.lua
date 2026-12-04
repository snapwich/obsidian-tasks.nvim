-- tests/unit/test_heading_path.lua
-- `# nvim: group by heading path [from level N] [reverse]`: group a task by the
-- chain of headings above it ("AI prototyping > meeting with chris").
--
-- Covers:
--   index/heading.lua  parse level, M.push, M.path
--   index/nodes.lua    task.heading_path
--   query/parse.lua    the `# nvim:` directive
--   query/group.lua    segments and parts
--   query/run.lua      group order: a parent group comes first and stays with
--                      its children, in alphabetical and member order
--   render/group_top_write.lua  target + heading_path_levels
--   render/note_placement.lua   place_path (property: the re-indexed task has
--                               the target heading path)

local T = MiniTest.new_set()

local heading = require("obsidian-tasks.index.heading")
local nodes_mod = require("obsidian-tasks.index.nodes")
local qp = require("obsidian-tasks.query.parse")
local run_mod = require("obsidian-tasks.query.run")
local group_mod = require("obsidian-tasks.query.group")
local gtw = require("obsidian-tasks.render.group_top_write")
local placement = require("obsidian-tasks.render.note_placement")

local function eq(actual, expected, msg)
  MiniTest.expect.equality(actual, expected, msg)
end

--- Index *lines* as the note at *path*: { task, path } items.
local function items_of(lines, path)
  local out = {}
  for _, n in ipairs(nodes_mod.tasks(nodes_mod.parse_lines(lines))) do
    out[#out + 1] = { task = n.task, path = path or "note.md" }
  end
  return out
end

local function make_index(items)
  return {
    tasks_in = function(path_filter)
      local i = 0
      return function()
        while true do
          i = i + 1
          local item = items[i]
          if not item then
            return nil
          end
          if path_filter == nil or path_filter(item.path) then
            return item.task, item.path
          end
        end
      end
    end,
  }
end

local function run(query, items)
  return run_mod.run(qp.parse(query), make_index(items))
end

local function names(result)
  local out = {}
  for _, g in ipairs(result.groups) do
    out[#out + 1] = g.name
  end
  return out
end

-- ── index/heading.lua ───────────────────────────────────────────────────────

T["heading"] = MiniTest.new_set()

T["heading"]["parse returns the text and the level"] = function()
  eq({ heading.parse("### Notes ##") }, { "Notes", 3 })
  eq({ heading.parse("# A") }, { "A", 1 })
  eq(heading.parse("####### seven"), nil)
end

T["heading"]["push closes headings at the new level or deeper"] = function()
  local s = heading.push({}, 2, "A")
  s = heading.push(s, 3, "B")
  s = heading.push(s, 4, "C")
  local s2 = heading.push(s, 3, "D")
  eq(s2, { { level = 2, text = "A" }, { level = 3, text = "D" } })
  -- The old stack is not changed (tasks share stacks).
  eq(#s, 3)
end

T["heading"]["path drops levels above from_level and empty headings"] = function()
  local s = { { level = 1, text = "Title" }, { level = 2, text = "" }, { level = 3, text = "B" } }
  eq(heading.path(s), { "Title", "B" })
  eq(heading.path(s, 2), { "B" })
  eq(heading.path(s, 4), {})
end

-- ── index/nodes.lua ─────────────────────────────────────────────────────────

T["nodes"] = MiniTest.new_set()

T["nodes"]["each task records the heading stack above it"] = function()
  local items = items_of({
    "- [ ] top",
    "# Title",
    "## AI",
    "- [ ] a",
    "### Meeting",
    "- [ ] b",
    "## Other",
    "- [ ] c",
    "```",
    "## not a heading",
    "```",
    "- [ ] d",
  })
  eq(items[1].task.heading_path, {})
  eq(heading.path(items[2].task.heading_path), { "Title", "AI" })
  eq(heading.path(items[3].task.heading_path), { "Title", "AI", "Meeting" })
  eq(heading.path(items[4].task.heading_path), { "Title", "Other" })
  eq(heading.path(items[5].task.heading_path), { "Title", "Other" })
  -- `heading` is unchanged: the nearest heading only.
  eq(items[3].task.heading, "Meeting")
end

-- ── query/parse.lua ─────────────────────────────────────────────────────────

T["parse"] = MiniTest.new_set()

T["parse"]["bare directive → from level 1"] = function()
  local ast = qp.parse("# nvim: group by heading path")
  eq(ast.errors, {})
  eq(ast.group_by, { { key = "heading path", reverse = false, from_level = 1 } })
end

T["parse"]["from level and reverse, any case"] = function()
  local ast = qp.parse("# NVIM: Group By Heading Path From Level 2 Reverse")
  eq(ast.errors, {})
  eq(ast.group_by, { { key = "heading path", reverse = true, from_level = 2 } })
  ast = qp.parse("# nvim: group by heading path reverse")
  eq(ast.group_by, { { key = "heading path", reverse = true, from_level = 1 } })
end

T["parse"]["keeps its place among plain group by lines"] = function()
  local ast = qp.parse("group by filename\n# nvim: group by heading path from level 2\ngroup by priority")
  eq(ast.errors, {})
  eq(ast.group_by[1].key, "filename")
  eq(ast.group_by[2].key, "heading path")
  eq(ast.group_by[3].key, "priority")
end

T["parse"]["a bad from level is a fatal parse error"] = function()
  for _, bad in ipairs({ "from level 0", "from level 7", "from level x", "from level", "from 2", "level 2" }) do
    local ast = qp.parse("# nvim: group by heading path " .. bad)
    eq(#ast.errors, 1, bad)
    eq(ast.errors[1].kind, "parse_error", bad)
    eq(#ast.group_by, 0, bad)
  end
end

T["parse"]["`heading pathx` is not the directive"] = function()
  local ast = qp.parse("# nvim: group by heading paths")
  eq(#ast.errors, 1)
  eq(#ast.group_by, 0)
end

T["parse"]["plain `group by heading path` (no # nvim:) is not accepted"] = function()
  local ast = qp.parse("group by heading path")
  eq(#ast.errors, 1)
end

--- The group_by keys of a parsed query, in order.
local function keys(query)
  local ast = qp.parse(query)
  eq(ast.errors, {})
  local out = {}
  for _, g in ipairs(ast.group_by) do
    out[#out + 1] = g.key
  end
  return out, ast
end

T["parse"]["replaces `group by heading` (the fallback for Obsidian), path line after"] = function()
  eq(keys("group by heading\n# nvim: group by heading path from level 2"), { "heading path" })
end

T["parse"]["replaces `group by heading`, path line before"] = function()
  eq(keys("# nvim: group by heading path\ngroup by heading"), { "heading path" })
end

T["parse"]["the path takes the position of `group by heading`"] = function()
  eq(
    keys("group by filename\ngroup by heading\ngroup by priority\n# nvim: group by heading path"),
    { "filename", "heading path", "priority" }
  )
  eq(keys("# nvim: group by heading path\ngroup by filename\ngroup by heading"), { "filename", "heading path" })
end

T["parse"]["the path keeps its own flags; `group by heading reverse` does not count"] = function()
  local _, ast = keys("group by heading reverse\n# nvim: group by heading path from level 2")
  eq(ast.group_by, { { key = "heading path", reverse = false, from_level = 2 } })
end

T["parse"]["every `group by heading` line goes; the path is at the first one"] = function()
  eq(
    keys("group by heading\ngroup by priority\ngroup by heading\n# nvim: group by heading path"),
    { "heading path", "priority" }
  )
end

T["parse"]["without the path, `group by heading` is unchanged"] = function()
  eq(keys("group by heading\ngroup by priority"), { "heading", "priority" })
end

T["parse"]["with the fallback line, the groups are the path groups"] = function()
  local items = items_of({ "# T", "## A", "- [ ] a", "### B", "- [ ] b" })
  local plain = run("# nvim: group by heading path from level 2", items)
  local fallback = run("group by heading\n# nvim: group by heading path from level 2", items)
  eq(names(fallback), names(plain))
end

T["parse"]["it counts as a group by for `sort groups by`"] = function()
  local ast = qp.parse("# nvim: sort groups by priority\n# nvim: group by heading path")
  eq(ast.errors, {})
end

T["parse"]["header summary names the directive and its level"] = function()
  local r = run("# nvim: group by heading path from level 2", {})
  eq(r.header_summary:find("grouped by heading path from level 2", 1, true) ~= nil, true)
  r = run("# nvim: group by heading path", {})
  eq(r.header_summary:find("grouped by heading path", 1, true) ~= nil, true)
  eq(r.header_summary:find("from level", 1, true), nil)
end

-- ── query/group.lua ─────────────────────────────────────────────────────────

T["group"] = MiniTest.new_set()

local NOTE = {
  "# Work log",
  "- [ ] under title",
  "## AI prototyping",
  "- [ ] ai",
  "### meeting with chris",
  "action item:",
  "- [ ] chris",
  "#### ",
  "- [ ] under empty heading",
  "## Other",
  "#### skipped a level",
  "- [ ] deep",
}

T["group"]["segment joins the path with ' > '; parts keep each heading"] = function()
  local items = items_of(NOTE)
  local m = group_mod.resolve_detailed(items[3].task, "note.md", { { key = "heading path", from_level = 1 } })
  eq(m, {
    {
      name = "Work log > AI prototyping > meeting with chris",
      segments = { "Work log > AI prototyping > meeting with chris" },
      parts = { { "Work log", "AI prototyping", "meeting with chris" } },
    },
  })
end

T["group"]["from level 2 drops the title; no heading at that level → (No heading)"] = function()
  local r = run("# nvim: group by heading path from level 2", items_of(NOTE))
  eq(names(r), {
    "(No heading)",
    "AI prototyping",
    "AI prototyping > meeting with chris",
    "Other > skipped a level",
  })
  -- The task under the empty `####` stays in its parent's group.
  eq(#r.groups[3].tasks, 2)
end

T["group"]["multi-key: one segment per key, parts per key"] = function()
  local items = items_of(NOTE, "folder/file.md")
  local m = group_mod.resolve_detailed(
    items[3].task,
    "folder/file.md",
    { { key = "filename" }, { key = "heading path", from_level = 2 } }
  )
  eq(m[1].name, "file / AI prototyping > meeting with chris")
  eq(m[1].parts, { { "file" }, { "AI prototyping", "meeting with chris" } })
end

T["group"]["a task with no stack falls back to its nearest heading"] = function()
  local task = require("obsidian-tasks.task.parse").parse("- [ ] x")
  task.heading = "Solo"
  eq(group_mod.resolve(task, "n.md", { { key = "heading path", from_level = 1 } }), { "Solo" })
  task.heading = nil
  eq(group_mod.resolve(task, "n.md", { { key = "heading path", from_level = 1 } }), { "(No heading)" })
end

-- ── query/run.lua: group order ──────────────────────────────────────────────

T["order"] = MiniTest.new_set()

-- "(" and digits sort before ">": a joined-name sort would put
-- "AI (phase 2)" between "AI" and "AI > meeting".
local FAMILY = {
  "## AI",
  "- [ ] ai 🔽",
  "### meeting",
  "- [ ] meeting 🔺",
  "### design",
  "- [ ] design",
  "## AI (phase 2)",
  "- [ ] phase2 ⏫",
  "## Zed",
  "- [ ] zed 🔼",
}

T["order"]["alphabetical: a parent comes first, then its children, one heading at a time"] = function()
  local r = run("# nvim: group by heading path", items_of(FAMILY))
  eq(names(r), { "AI", "AI > design", "AI > meeting", "AI (phase 2)", "Zed" })
end

T["order"]["alphabetical reverse: families reverse, a parent stays first"] = function()
  local r = run("# nvim: group by heading path reverse", items_of(FAMILY))
  eq(names(r), { "Zed", "AI (phase 2)", "AI", "AI > meeting", "AI > design" })
end

T["order"]["sort groups by priority: a family moves as one, parent first"] = function()
  -- AI's best task (meeting 🔺 highest) beats phase 2 (⏫ high) and Zed (🔼).
  -- Inside AI, the parent stays first even though its own task is low.
  local r = run("# nvim: group by heading path\n# nvim: sort groups by priority", items_of(FAMILY))
  eq(names(r), { "AI", "AI > meeting", "AI > design", "AI (phase 2)", "Zed" })
end

T["order"]["sort groups by priority reverse: lowest first at every level, parent still first"] = function()
  local r = run("# nvim: group by heading path\n# nvim: sort groups by priority reverse", items_of(FAMILY))
  eq(names(r), { "Zed", "AI (phase 2)", "AI", "AI > design", "AI > meeting" })
end

T["order"]["a family is ranked by the best task in the whole family"] = function()
  local items = items_of({
    "## Low parent",
    "- [ ] low 🔽",
    "### child",
    "- [ ] child 🔺",
    "## Mid",
    "- [ ] mid ⏫",
  })
  local r = run("# nvim: group by heading path\n# nvim: sort groups by priority", items)
  eq(names(r), { "Low parent", "Low parent > child", "Mid" })
end

T["order"]["a deeper key after the path: the parent's groups come before the child's"] = function()
  local items = items_of({
    "## A",
    "- [ ] a low 🔽",
    "### B",
    "- [ ] b high ⏫",
  })
  local r = run("# nvim: group by heading path\ngroup by priority", items)
  eq(names(r), { "A / Priority 5: Low", "A > B / Priority 2: High" })
  r = run("# nvim: group by heading path\ngroup by priority\n# nvim: sort groups by priority", items)
  eq(names(r), { "A / Priority 5: Low", "A > B / Priority 2: High" })
end

T["order"]["a key before the path: path order inside each value"] = function()
  local a = items_of({ "## A", "- [ ] a1", "### B", "- [ ] b1" }, "one.md")
  local b = items_of({ "## A", "- [ ] a2" }, "two.md")
  local all = { a[1], a[2], b[1] }
  local r = run("group by filename\n# nvim: group by heading path", all)
  eq(names(r), { "one / A", "one / A > B", "two / A" })
end

T["order"]["no heading path: the default order is unchanged (joined name)"] = function()
  -- Regression guard: the alphabetical path for other keys still compares the
  -- joined name, so existing dashboards keep their order.
  local items = items_of({ "## A / x", "- [ ] 1", "## A", "- [ ] 2", "## A b", "- [ ] 3" })
  local r = run("group by heading", items)
  eq(names(r), { "A", "A / x", "A b" })
end

-- ── render/group_top_write.lua ──────────────────────────────────────────────

T["target"] = MiniTest.new_set()

local HP = { key = "heading path", from_level = 2 }

T["target"]["heading path → daily note, the chain from parts"] = function()
  local t = gtw.target({ HP }, { "A > B" }, { { "A", "B" } })
  eq(t.kind, "daily")
  eq(t.in_section, true)
  eq(t.path_mode, true)
  eq(t.from_level, 2)
  eq(t.heading_path, { "A", "B" })
end

T["target"]["parts win over a segment whose heading contains ' > '"] = function()
  local t = gtw.target({ HP }, { "A > B > C" }, { { "A > B", "C" } })
  eq(t.heading_path, { "A > B", "C" })
end

T["target"]["no parts (linger-only group) → split on ' > '"] = function()
  local t = gtw.target({ HP }, { "A > B" }, nil)
  eq(t.heading_path, { "A", "B" })
end

T["target"]["(No heading) → no chain"] = function()
  local t = gtw.target({ HP }, { "(No heading)" }, { { "(No heading)" } })
  eq(t.in_section, true)
  eq(t.path_mode, true)
  eq(t.heading_path, nil)
end

T["target"]["filename + heading path → that file"] = function()
  local t = gtw.target({ { key = "filename" }, HP }, { "f", "A" }, { { "f" }, { "A" } })
  eq(t.kind, "file")
  eq(t.heading_path, { "A" })
end

T["target"]["heading_path_levels reads B's real levels, or nil when the chain differs"] = function()
  local lines = { "# T", "## A", "#### B", "- [ ] b" }
  eq(gtw.heading_path_levels(lines, 3, 2, { "A", "B" }), { 2, 4 })
  eq(gtw.heading_path_levels(lines, 3, 1, { "T", "A", "B" }), { 1, 2, 4 })
  eq(gtw.heading_path_levels(lines, 3, 2, { "A", "X" }), nil)
  eq(gtw.heading_path_levels(lines, 1, 2, { "A", "B" }), nil)
end

-- ── render/note_placement.lua: place_path ───────────────────────────────────

T["place_path"] = MiniTest.new_set()

local NEW = "- [ ] NEWTASK"

local function apply(lines, r)
  local out = {}
  for i = 1, r.row do
    out[#out + 1] = lines[i]
  end
  for _, l in ipairs(r.lines_to_insert) do
    out[#out + 1] = l
  end
  for i = r.row + 1, #lines do
    out[#out + 1] = lines[i]
  end
  return out
end

--- The heading path of NEWTASK after re-indexing *out*.
local function path_of_new(out, from_level)
  for _, n in ipairs(nodes_mod.tasks(nodes_mod.parse_lines(out))) do
    if n.task.raw_line == NEW then
      return heading.path(n.task.heading_path, from_level)
    end
  end
  return nil
end

local function place(lines, parts, from_level, levels)
  local r = placement.place_path(lines, parts, from_level, levels, { NEW })
  return r, r and apply(lines, r)
end

T["place_path"]["the whole chain exists → after the last item of its section"] = function()
  local lines = { "# Day", "## AI", "- [ ] a", "### meeting", "- [ ] m", "", "### other", "- [ ] o" }
  local r, out = place(lines, { "AI", "meeting" }, 2)
  eq(r.created_heading, false)
  eq(r.levels, { 2, 3 })
  eq(out, { "# Day", "## AI", "- [ ] a", "### meeting", "- [ ] m", NEW, "", "### other", "- [ ] o" })
end

T["place_path"]["a parent chain: the task goes in the parent's own section, not a child's"] = function()
  local lines = { "## AI", "- [ ] a", "### meeting", "- [ ] m" }
  local r, out = place(lines, { "AI" }, 2)
  eq(r.created_heading, false)
  eq(out, { "## AI", "- [ ] a", NEW, "### meeting", "- [ ] m" })
end

T["place_path"]["the same heading under another parent does not match"] = function()
  local lines = { "## Other", "### meeting", "- [ ] x" }
  local r, out = place(lines, { "AI", "meeting" }, 2)
  eq(r.created_heading, true)
  eq(out, { "## Other", "### meeting", "- [ ] x", "", "## AI", "### meeting", NEW })
end

T["place_path"]["part of the chain exists → the rest at the end of its subtree"] = function()
  local lines = { "## AI", "- [ ] a", "### design", "- [ ] d", "", "## Home", "- [ ] h" }
  local r, out = place(lines, { "AI", "meeting" }, 2)
  eq(r.created_heading, true)
  eq(r.levels, { 2, 3 })
  eq(out, { "## AI", "- [ ] a", "### design", "- [ ] d", "", "### meeting", NEW, "", "## Home", "- [ ] h" })
end

T["place_path"]["created levels copy task B's levels when the chain still holds"] = function()
  local lines = { "# Day" }
  local r, out = place(lines, { "AI", "meeting" }, 2, { 2, 4 })
  eq(r.levels, { 2, 4 })
  eq(out, { "# Day", "", "## AI", "#### meeting", NEW })
end

T["place_path"]["B's level that would nest under an open heading is moved"] = function()
  -- B had `### AI`; at the end of this note `## Other` is open, so `### AI`
  -- would become "Other > AI".  The nearest level that works is 2.
  local lines = { "## Other", "- [ ] o" }
  local r, out = place(lines, { "AI" }, 2, { 3 })
  eq(r.levels, { 2 })
  eq(path_of_new(out, 2), { "AI" })
end

T["place_path"]["from level 3: a level-2 heading in the note is not part of the chain"] = function()
  local lines = { "## Day section", "### AI", "- [ ] a" }
  local r, out = place(lines, { "AI" }, 3)
  eq(r.created_heading, false)
  eq(out, { "## Day section", "### AI", "- [ ] a", NEW })
end

T["place_path"]["a `#` line in a fence is not a heading"] = function()
  local lines = { "```tasks", "# nvim: group by heading path", "```", "## AI" }
  local r, out = place(lines, { "AI" }, 2)
  eq(r.created_heading, false)
  eq(out, { "```tasks", "# nvim: group by heading path", "```", "## AI", "", NEW })
end

T["place_path"]["no level can rebuild the chain → nil"] = function()
  -- Six parts from level 2 cannot fit in levels 2-6.
  eq(placement.place_path({}, { "a", "b", "c", "d", "e", "f" }, 2, nil, { NEW }), nil)
end

-- Property: for many notes and chains, the re-indexed task has the target path.
T["place_path"]["property: the new task always has the target heading path"] = function()
  local NOTES = {
    {},
    { "# Day" },
    { "# Day", "## AI", "- [ ] a" },
    { "## AI", "### meeting", "- [ ] m", "## Home" },
    { "## Other", "### meeting", "#### deep", "- [ ] x" },
    { "---", "title: x", "---", "## AI", "", "Prose." },
    { "## AI", "#### meeting", "- [ ] m", "### meeting" },
    { "### AI", "- [ ] a", "## Home", "- [ ] h" },
    { "## AI", "```", "## meeting", "```" },
    { "## AI", "- [ ] a", "```" },
  }
  local CHAINS = { { "AI" }, { "AI", "meeting" }, { "AI", "meeting", "deep" }, { "Home", "AI" } }
  local LEVELS = { false, { 2, 3, 4 }, { 4, 3, 2 }, { 6, 6, 6 } }
  local checked = 0
  for ni, note in ipairs(NOTES) do
    for ci, chain in ipairs(CHAINS) do
      for li, lv in ipairs(LEVELS) do
        for _, from_level in ipairs({ 1, 2, 3 }) do
          local levels = lv and vim.list_slice(lv, 1, #chain) or nil
          local r, out = place(note, chain, from_level, levels)
          local label = ("note %d chain %d levels %d from %d"):format(ni, ci, li, from_level)
          if r ~= nil then
            eq(path_of_new(out, from_level), chain, label)
            checked = checked + 1
          end
        end
      end
    end
  end
  eq(checked > 300, true)
end

return T
