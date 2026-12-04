-- lua/obsidian-tasks/render/note_placement.lua
-- Where a group-top insert goes inside its target note (plan D4, ADR 0005).
--
-- The target note is today's daily note, or the file of a filename group.  The
-- heading group decides the section:
--   • Heading exists → the LAST heading with that text (any level).  The
--     section runs to the next heading of ANY level: the index gives a task the
--     nearest ATX heading above it, so a task under a `###` subheading joins
--     the subheading's group, not ours.
--       – section has list items → after the last top-level item, its subtree
--         and its continuation (util/list_block rule);
--       – no list items → after the heading line, with one blank between.
--     Trailing prose and blank lines are not moved.
--   • Heading missing → end of file: a blank, the heading, the task.
--   • "(No heading)" (heading == nil) → the region between the frontmatter and
--     the first heading: after its last list item, else directly before the
--     first heading.  No headings → end of file.
--
-- M.append is the end-of-file rule for targets with no heading level (tags /
-- priority / status groups, a filename group, an ungrouped or zero-result
-- dashboard): directly after a last list item, else after one blank line.
--
-- Headings and list items come from util/md_structure.lua, the scan the
-- indexer uses too: a `# ...` line inside a fenced code block (a ```tasks query
-- block's comment lines) or inside the frontmatter is not a heading, and a list
-- item inside a fence is not a list item.  Nothing goes inside an unclosed
-- fence: it runs to the end of the note, so the note "ends" at its opening line
-- for every end-of-file rule, with a blank line between the task and it.
--
-- PURE: works on the note's lines (readfile form, no trailing-newline element),
-- no IO.  The caller writes the result as one count=0 apply_source_edit.

local M = {}

local list_block = require("obsidian-tasks.util.list_block")
local md_structure = require("obsidian-tasks.util.md_structure")

--- 0-indexed row of the first heading at or after *from*, before *to*.
--- @return integer|nil
local function next_heading(st, from, to)
  for row = from, to - 1 do
    if st.heading(row + 1) ~= nil then
      return row
    end
  end
  return nil
end

--- Insert row after the last top-level list item of the section [from, to), or
--- nil when the section has no list items.  The node parser runs on the whole
--- note (so fences and frontmatter are seen in context) and gives the depth; a
--- heading flushes its indent stack, so depth 0 == top-level in the section.
--- The continuation walk goes by indent only, so it can stop on a shallow line
--- INSIDE a fence that opens under the item; step past the rest of that fence.
--- @return integer|nil
local function after_last_item(st, lines, from, to)
  if to <= from then
    return nil
  end
  local last_root = nil
  for _, n in ipairs(require("obsidian-tasks.index.nodes").parse_lines(lines)) do
    local row = n.line_num - 1
    if n.kind ~= "blank" and n.depth == 0 and row >= from and row < to then
      last_root = row
    end
  end
  if last_root == nil then
    return nil
  end
  local row = list_block.continuation_end(lines, last_root, list_block.indent_of(lines[last_root + 1]))
  while row < to and st.code[row + 1] and st.code[row] do
    row = row + 1
  end
  return math.min(row, to)
end

--- Concatenate string arrays.
local function concat(...)
  local out = {}
  for _, t in ipairs({ ... }) do
    for _, l in ipairs(t) do
      out[#out + 1] = l
    end
  end
  return out
end

--- True when 0-indexed *row* exists and is not blank.
local function non_blank_at(lines, row)
  local l = lines[row + 1]
  return l ~= nil and not list_block.is_blank(l)
end

--- Compute the placement of *new_lines* in a note.
---
--- @param lines     string[]       the note's lines
--- @param heading   string|nil     target heading text; nil = "(No heading)"
--- @param level     integer|nil    level for a heading we must create (default 2)
--- @param new_lines string[]       the task line(s) to write, in order
--- @return { row: integer, lines_to_insert: string[], created_heading: boolean }
---   insert lines_to_insert before 0-indexed *row* (count = 0)
function M.place(lines, heading, level, new_lines)
  local st = md_structure.scan(lines)
  -- End of the note for placement: the opening line of an unclosed fence.
  local n = st.open_fence and (st.open_fence - 1) or #lines
  local tail = st.open_fence and { "" } or {}

  -- ── (No heading) ──────────────────────────────────────────────────────────
  if heading == nil then
    local from = st.body_start
    local first_h = next_heading(st, from, n)
    local to = first_h or n
    local row = after_last_item(st, lines, from, to)
    if row ~= nil then
      return { row = row, lines_to_insert = concat(new_lines), created_heading = false }
    end
    -- No list items in the region: directly before the first heading, or at
    -- end of file.  Keep a blank between the task and prose / the heading.
    local before = (to > from and non_blank_at(lines, to - 1)) and { "" } or {}
    local after = first_h and { "" } or tail
    return { row = to, lines_to_insert = concat(before, new_lines, after), created_heading = false }
  end

  -- ── heading exists: the LAST heading with that text ───────────────────────
  local h_row = nil
  for row = 0, n - 1 do
    if st.heading(row + 1) == heading then
      h_row = row
    end
  end

  if h_row ~= nil then
    local from = h_row + 1
    local to = next_heading(st, from, n) or n
    local row = after_last_item(st, lines, from, to)
    if row ~= nil then
      return { row = row, lines_to_insert = concat(new_lines), created_heading = false }
    end
    -- No list items: after the heading with one blank between; a blank after
    -- the task too when the next line is prose or a heading.
    local after = non_blank_at(lines, from) and { "" } or {}
    return { row = from, lines_to_insert = concat({ "" }, new_lines, after), created_heading = false }
  end

  -- ── heading missing: append blank + heading + task ────────────────────────
  local before = non_blank_at(lines, n - 1) and { "" } or {}
  local heading_line = string.rep("#", level or 2) .. " " .. heading
  return { row = n, lines_to_insert = concat(before, { heading_line }, new_lines, tail), created_heading = true }
end

--- True when the string lists *a* and *b* are equal on their first *k* items
--- and both have at least *k*.
local function prefix_equal(a, b, k)
  if #a < k or #b < k then
    return false
  end
  for i = 1, k do
    if a[i] ~= b[i] then
      return false
    end
  end
  return true
end

--- Compute the placement of *new_lines* for a `# nvim: group by heading path`
--- group (ADR 0005, extended): under the heading chain *parts* (outermost
--- first, non-empty), counted from heading level *from_level*.
---
--- The heading path of a line is computed with index/heading.lua, as the
--- indexer computes it, so the task joins the group where the user typed it:
---   • A heading whose path is *parts* exists → the LAST one.  Its section
---     runs to the next heading of ANY level; inside it, the same rule as
---     M.place (after the last top-level item, else after the heading).
---   • Else the LAST heading whose path is the longest prefix of *parts* → the
---     missing headings and the task go at the end of its subtree (before the
---     next heading at its level or above).
---   • No prefix exists → end of file: a blank, the headings, the task.
--- A created heading takes the level in *levels* (task B's real levels) when
--- the chain still comes out as *parts*, else the nearest level that does;
--- with no *levels*, one deeper than its parent (the first: `##`, or
--- *from_level* when deeper).
---
--- @param lines      string[]       the note's lines
--- @param parts      string[]       the heading chain, outermost first
--- @param from_level integer        the query's `from level` (1 = all)
--- @param levels     integer[]|nil  preferred level per part
--- @param new_lines  string[]       the task line(s) to write, in order
--- @return { row: integer, lines_to_insert: string[], created_heading: boolean, levels: integer[] }|nil
---   nil when no heading level can rebuild the chain
function M.place_path(lines, parts, from_level, levels, new_lines)
  local heading_mod = require("obsidian-tasks.index.heading")
  local st = md_structure.scan(lines)
  local n = st.open_fence and (st.open_fence - 1) or #lines
  local tail = st.open_fence and { "" } or {}

  -- Every heading before the end, with the stack and path after it.
  local records = {}
  local stack = {}
  for row = 0, n - 1 do
    local text, level = st.heading(row + 1)
    if text ~= nil then
      level = level or #(lines[row + 1]:match("^#+") or "#")
      stack = heading_mod.push(stack, level, text)
      records[#records + 1] = { row = row, level = level, stack = stack, path = heading_mod.path(stack, from_level) }
    end
  end

  -- Levels of the path entries of *stk* (the headings the path came from).
  local function path_levels(stk)
    local out = {}
    for _, h in ipairs(stk) do
      if h.level >= from_level and h.text ~= "" then
        out[#out + 1] = h.level
      end
    end
    return out
  end

  -- ── the whole chain exists: the LAST heading with that path ───────────────
  -- The LAST heading with the longest path that is a prefix of *parts*.
  local best_k, best = 0, nil
  for _, r in ipairs(records) do
    local k = #r.path
    if k > 0 and k <= #parts and k >= best_k and prefix_equal(r.path, parts, k) then
      best_k, best = k, r
    end
  end

  if best_k == #parts then
    local from = best.row + 1
    local to = next_heading(st, from, n) or n
    local placed_levels = path_levels(best.stack)
    local row = after_last_item(st, lines, from, to)
    if row ~= nil then
      return { row = row, lines_to_insert = concat(new_lines), created_heading = false, levels = placed_levels }
    end
    local after = non_blank_at(lines, from) and { "" } or {}
    return {
      row = from,
      lines_to_insert = concat({ "" }, new_lines, after),
      created_heading = false,
      levels = placed_levels,
    }
  end

  -- ── create the missing headings ───────────────────────────────────────────
  -- Insert row: the end of the subtree of the deepest heading that matches,
  -- else the end of the note.  The stack open at that row is the stack after
  -- the last heading above it.
  local row = n
  local open = stack
  local placed_levels = {}
  if best ~= nil then
    for _, r in ipairs(records) do
      if r.row > best.row and r.level <= best.level then
        row = r.row
        break
      end
    end
    open = best.stack
    for _, r in ipairs(records) do
      if r.row > best.row and r.row < row then
        open = r.stack
      end
    end
    placed_levels = path_levels(best.stack)
  end

  local heading_lines = {}
  local prev_level = placed_levels[#placed_levels]
  for j = best_k + 1, #parts do
    local pref = (levels and levels[j]) or (prev_level and prev_level + 1) or math.max(2, from_level)
    -- The nearest level to *pref* that rebuilds the chain up to part j.
    local chosen = nil
    for d = 0, 5 do
      for _, lv in ipairs({ pref + d, pref - d }) do
        if chosen == nil and lv >= 1 and lv <= 6 then
          local path = heading_mod.path(heading_mod.push(open, lv, parts[j]), from_level)
          if #path == j and prefix_equal(path, parts, j) then
            chosen = lv
          end
        end
      end
    end
    if chosen == nil then
      return nil
    end
    open = heading_mod.push(open, chosen, parts[j])
    heading_lines[#heading_lines + 1] = string.rep("#", chosen) .. " " .. parts[j]
    placed_levels[#placed_levels + 1] = chosen
    prev_level = chosen
  end

  local before = non_blank_at(lines, row - 1) and { "" } or {}
  local after
  if row < n then
    after = non_blank_at(lines, row) and { "" } or {}
  else
    after = tail
  end
  return {
    row = row,
    lines_to_insert = concat(before, heading_lines, new_lines, after),
    created_heading = true,
    levels = placed_levels,
  }
end

--- Compute an end-of-file placement of *new_lines* in a note.
---
--- The task joins a list that ends the file; after prose or a heading it gets
--- one blank line between.  A blank last line (or an empty file) needs none.
--- An unclosed fence is never entered: the task goes before it.
---
--- @param lines     string[]  the note's lines
--- @param new_lines string[]  the task line(s) to write, in order
--- @return { row: integer, lines_to_insert: string[], created_heading: boolean }
function M.append(lines, new_lines)
  local st = md_structure.scan(lines)
  local n = st.open_fence and (st.open_fence - 1) or #lines
  local tail = st.open_fence and { "" } or {}
  local last = lines[n]
  local before = (last ~= nil and not list_block.is_blank(last) and st.list_item(n) == nil) and { "" } or {}
  return { row = n, lines_to_insert = concat(before, new_lines, tail), created_heading = false }
end

return M
